import Foundation
import UniformTypeIdentifiers

/// Owns the active-photo “Save as Look/LUT” confirmation and save flow.
///
/// The coordinator snapshots the document and resolved Look when presented. Conversion and file
/// writing never call back into `AppViewModel`, so cancellation or failure cannot touch the active
/// document or its undo history. A successful save only publishes a file for the Look browser.
@MainActor
@Observable
final class LookSaveCoordinator {
    var isSheetPresented = false
    private(set) var isConverting = false
    private(set) var conversion: LookLUTConversion?
    var name = ""
    var allowsApproximateSave = false
    private(set) var saveError: String?

    @ObservationIgnored var onStatus: ((String) -> Void)?
    @ObservationIgnored var onError: ((String) -> Void)?
    @ObservationIgnored var onSaved: ((URL) -> Void)?
    @ObservationIgnored var libraryFolder: (() -> URL?)?
    /// Canonical app-owned fallback used when the user has not selected an external Look folder.
    @ObservationIgnored var canonicalLibraryFolder: (() -> URL?)?

    @ObservationIgnored private var document = EditDocument()
    @ObservationIgnored private var lut: CubeLUT?
    @ObservationIgnored private var conversionTask: Task<Void, Never>?
    @ObservationIgnored private let sheets: any SheetPresenting
    @ObservationIgnored private let fileDialog: (any FileDialogProviding)?

    /// The space Save as Look samples in and stamps: `WorkingSpace.current` (Display P3);
    /// tests may choose another space.
    @ObservationIgnored let authoringSpace: WorkingSpace

    init(
        authoringSpace: WorkingSpace = .current,
        sheets: any SheetPresenting,
        fileDialog: (any FileDialogProviding)? = nil
    ) {
        self.authoringSpace = authoringSpace
        self.sheets = sheets
        self.fileDialog = fileDialog
    }

    /// Present the sheet named after the source photo (`"<photo> Look"`), or `"Look"` without one.
    func present(document: EditDocument, lut: CubeLUT?, sourceURL: URL?) {
        let suggested = sourceURL.map { $0.deletingPathExtension().lastPathComponent + " Look" } ?? "Look"
        present(document: document, lut: lut, suggestedName: suggested)
    }

    func present(document: EditDocument, lut: CubeLUT?, suggestedName: String = "Look") {
        conversionTask?.cancel()
        self.document = document
        self.lut = lut
        self.conversion = nil
        self.allowsApproximateSave = false
        self.saveError = nil
        self.name = LookNameValidator.validate(suggestedName) ?? "Look"
        self.isSheetPresented = true
        self.isConverting = true

        conversionTask = Task { [document, lut, authoringSpace] in
            do {
                let result = try await Self.convert(document: document, lut: lut, space: authoringSpace)
                guard !Task.isCancelled else { return }
                self.conversion = result
                self.isConverting = false
            } catch is CancellationError {
                // Dismissing the sheet is a normal user action, not an error.
            } catch {
                guard !Task.isCancelled else { return }
                self.isConverting = false
                self.saveError = error.localizedDescription
                self.onError?("Save Look failed: \(error.localizedDescription)")
            }
        }
    }

    @concurrent private static func convert(
        document: EditDocument, lut: CubeLUT?, space: WorkingSpace
    ) async throws -> LookLUTConversion {
        try LookLUTConverter.convert(document: document, lut: lut, space: space)
    }

    func dismiss() {
        conversionTask?.cancel()
        conversionTask = nil
        isSheetPresented = false
        isConverting = false
    }

    /// Cancel conversion and wait for the detached LUT conversion before its source fixture is
    /// removed. Dismissing the sheet remains the non-awaiting UI action.
    func shutdown() async {
        let current = conversionTask
        current?.cancel()
        if let current { await current.value }
        conversionTask = nil
        isConverting = false
        isSheetPresented = false
    }

    /// Present the destination panel after the user has reviewed the support matrix.
    @discardableResult
    func saveDialog() -> Task<Void, Never> {
        Task { [weak self] in await self?.runSaveDialog() }
    }

    private func runSaveDialog() async {
        guard let conversion else { return }
        guard conversion.verification.passed || allowsApproximateSave else {
            saveError = "This Look is approximate even at \(conversion.size)³ (maximum channel error "
                + String(format: "%.3f", conversion.verification.maxAbsoluteChannelError)
                + "). Confirm the approximation before saving."
            return
        }
        guard let validName = LookNameValidator.validate(name) else {
            saveError = "Enter a Look name without path separators or control characters."
            return
        }

        let folder = libraryFolder?() ?? canonicalLibraryFolder?()
        let destination: URL?
        if let fileDialog {
            destination = await fileDialog.chooseSaveFile(
                title: "Save Look", suggestedName: validName + ".cube",
                allowedContentTypes: [UTType(filenameExtension: "cube")].compactMap { $0 },
                startingAt: folder
            )
        } else {
            destination = await sheets.chooseSaveURL(
                SaveURLRequest(
                    title: "Save Look", suggestedName: validName + ".cube", directoryURL: folder,
                    allowedContentTypes: [UTType(filenameExtension: "cube")].compactMap { $0 })
            )
        }
        guard let destination else { return }
        let access = SecurityScopedResourceAccess.systemGranted(for: destination)
        defer { access.release() }

        do {
            try performSave(name: validName, to: destination)
            onStatus?("Saved Look: \(destination.lastPathComponent)")
            onSaved?(destination)
            dismiss()
        } catch {
            saveError = error.localizedDescription
            onError?("Save Look failed: \(error.localizedDescription)")
        }
    }

    /// Save into the app-owned My Looks folder for platforms whose document picker exports
    /// existing documents rather than choosing a new destination. The same validated writer and
    /// publication callback serve the Mac and mobile workflows.
    @discardableResult
    func saveToLibrary() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, let conversion = self.conversion else { return }
            guard conversion.verification.passed || self.allowsApproximateSave else {
                self.saveError = "Confirm the measured approximation before saving this Look."
                return
            }
            guard let validName = LookNameValidator.validate(self.name),
                  let folder = self.canonicalLibraryFolder?() else {
                self.saveError = "Choose a valid Look name and a writable My Looks folder."
                return
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = Self.availableDestination(named: validName, in: folder)
                try self.performSave(name: validName, to: destination)
                self.onStatus?("Saved Look: \(destination.lastPathComponent)")
                self.onSaved?(destination)
                self.dismiss()
            } catch {
                self.saveError = error.localizedDescription
                self.onError?("Save Look failed: \(error.localizedDescription)")
            }
        }
    }

    private static func availableDestination(named name: String, in folder: URL) -> URL {
        let initial = folder.appendingPathComponent(name).appendingPathExtension("cube")
        guard FileManager.default.fileExists(atPath: initial.path) else { return initial }
        var suffix = 2
        while true {
            let candidate = folder.appendingPathComponent("\(name) \(suffix)").appendingPathExtension("cube")
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            suffix += 1
        }
    }

    /// Panel-free save seam used by automated coverage and by alternate UI surfaces.
    func performSave(name rawName: String, to destination: URL) throws {
        guard let conversion else { throw LookSaveError.notReady }
        guard conversion.verification.passed || allowsApproximateSave else {
            throw LookSaveError.approximationNotConfirmed
        }
        guard let name = LookNameValidator.validate(rawName) else {
            throw LookSaveError.invalidName
        }
        guard destination.pathExtension.lowercased() == "cube" else {
            throw LookSaveError.invalidDestination
        }

        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue,
              fm.isWritableFile(atPath: parent.path) else {
            throw LookSaveError.invalidDestination
        }
        guard !fm.fileExists(atPath: destination.path) else {
            throw LookSaveError.nameCollision
        }

        do {
            try CubeLUT.write(text: conversion.cubeText(title: name), to: destination)
        } catch {
            throw LookSaveError.writeFailed(error.localizedDescription)
        }
    }

    enum LookSaveError: LocalizedError, Sendable {
        case notReady
        case invalidName
        case invalidDestination
        case nameCollision
        case approximationNotConfirmed
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .notReady: return "The Look is still being prepared."
            case .invalidName: return "Enter a valid Look name."
            case .invalidDestination: return "Choose a writable folder and save the Look as a .cube file."
            case .nameCollision: return "A Look with that filename already exists. Choose a different name or destination."
            case .approximationNotConfirmed:
                return "This Look is approximate. Confirm the measured conversion quality before saving."
            case .writeFailed(let detail): return "The Look could not be written: \(detail)"
            }
        }
    }

    /// Test seam for installing a precomputed conversion without presenting a panel.
    func setConversion(_ conversion: LookLUTConversion, name: String = "Look") {
        self.conversion = conversion
        self.name = name
        self.allowsApproximateSave = false
        self.isConverting = false
        self.saveError = nil
    }
}
