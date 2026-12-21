import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct MobileImportApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

struct ProbeView: View {
    @State private var selections: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var busy = false
    @State private var lines: [String] = []

    var body: some View {
        NavigationStack {
            VStack {
                PhotosPicker(selection: $selections, maxSelectionCount: 12,
                             matching: .images, preferredItemEncoding: .current,
                             photoLibrary: .shared()) {
                    Label("Select Photos", systemImage: "photo.on.rectangle")
                }
                Button("Inspect selected picker files") {
                    run { await inspectSelections(originals: false) }
                }.disabled(selections.isEmpty)
                Button("Compare with Photos originals (requires access)") {
                    run { await inspectSelections(originals: true) }
                }.disabled(selections.isEmpty)
                Button("Select Files") { showFiles = true }
                ScrollView {
                    Text(lines.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("probe.results")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .disabled(busy)
            .navigationTitle("Original import probe")
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image, .rawImage],
                          allowsMultipleSelection: true) { result in
                run(reportName: "files-results.txt") {
                    do {
                        for url in try result.get() {
                            do {
                                let value = try await Task.detached {
                                    let stage = try StagedFile.coordinatedCopy(url, securityScoped: true)
                                    return try Classification.inspect(stage.url)
                                }.value
                                lines.append("Files: \(value)")
                            } catch { lines.append("Files failure: \(error)") }
                        }
                    } catch { lines.append("Picker failure: \(error)") }
                }
            }
            .fileDialogDefaultDirectory(URL.documentsDirectory)
            .task {
                if ProcessInfo.processInfo.arguments.contains("--self-test") {
                    busy = true
                    lines = await SelfTest.run()
                    busy = false
                } else if ProcessInfo.processInfo.arguments.contains("--files-fixture") {
                    do { lines = ["Files fixture: \(try SelfTest.seedFilesFixture())"] }
                    catch { lines = ["FAIL Files fixture: \(error)"] }
                }
            }
        }
    }

    private func run(reportName: String = "picker-results.txt", _ operation: @escaping @MainActor () async -> Void) {
        busy = true
        lines = []
        Task {
            await operation()
            do {
                let remaining = try FileManager.default.contentsOfDirectory(atPath: StagedFile.root.path)
                lines.append("Stage directories remaining: \(remaining.count)")
            } catch { lines.append("Stage cleanup inspection failed: \(error)") }
            try? lines.joined(separator: "\n").appending("\n").write(
                to: URL.documentsDirectory.appending(path: reportName),
                atomically: true, encoding: .utf8)
            busy = false
        }
    }

    private func inspectSelections(originals: Bool) async {
        let initial = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let status = originals && initial == .notDetermined ?
            await PHPhotoLibrary.requestAuthorization(for: .readWrite) : initial
        lines.append("PhotoKit read status: \(status.rawValue)")
        for (index, item) in selections.enumerated() {
            lines.append("Item \(index + 1) advertised: \(item.supportedContentTypes.map(\.identifier))")
            var candidate: Classification?
            do {
                guard let stage = try await item.loadTransferable(type: StagedFile.self)
                else { throw ProbeError.missing }
                let value = try Classification.inspect(stage.url)
                candidate = value
                lines.append("Picker candidate (original unproven): \(value)")
            } catch { lines.append("Picker failure: \(error)") }
            guard originals else { continue }
            do {
                guard status == .authorized || status == .limited,
                      let id = item.itemIdentifier,
                      let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
                      let resource = OriginalResource.choose(PHAssetResource.assetResources(for: asset))
                else { throw ProbeError.noOriginal }
                let verified = try await OriginalResource.transfer(resource)
                lines.append("Original resource: \(verified)")
                lines.append("Picker equals original: \(candidate?.hash == verified.hash)")
            } catch { lines.append("Original failure: \(error)") }
        }
    }
}
