#if os(macOS)
import AppKit
import Foundation
import UniformTypeIdentifiers

/// The AppKit side of a library drop: reads the drag pasteboard and redeems `NSFilePromiseReceiver`
/// promises (Apple Photos). The portable staging and result types live in `Models/ImageDrop.swift`.
///
/// File promises stay on the main actor because `NSFilePromiseReceiver` is an AppKit object
/// without Sendable semantics. Once a promise is redeemed, only its resulting URLs enter the
/// ordinary library import path.
extension ImageDrop {
    enum Payload {
        case urls([URL])
        case promises([NSFilePromiseReceiver])
        case image(data: Data, name: String)
    }

    /// SwiftUI's item providers cannot redeem file promises, so advertise the promise identifiers
    /// explicitly and let the drop delegate inspect the AppKit drag pasteboard.
    static let acceptedTypes: [UTType] = {
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.compactMap { UTType($0) }
        return [.fileURL, .image] + promiseTypes
    }()

    private static let imageDataTypes: [NSPasteboard.PasteboardType] = [.tiff, .png]

    static func canAccept(_ pasteboard: NSPasteboard) -> Bool {
        payload(from: pasteboard) != nil
    }

    /// Promises intentionally win over URLs. Photos may publish a derivative `file-url` beside a
    /// promise; opening that URL would import the wrong asset or fail inside the app sandbox.
    static func payload(from pasteboard: NSPasteboard) -> Payload? {
        if let receivers = pasteboard.readObjects(
            forClasses: [NSFilePromiseReceiver.self]
        ) as? [NSFilePromiseReceiver], !receivers.isEmpty {
            return .promises(receivers)
        }

        let fileOptions: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self], options: fileOptions
        ) as? [URL], !urls.isEmpty {
            return .urls(urls)
        }

        for type in imageDataTypes {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                let extensionName = UTType(type.rawValue)?.preferredFilenameExtension ?? "img"
                return .image(data: data, name: "Dropped Image.\(extensionName)")
            }
        }
        return nil
    }

    /// Redeem every promised file into the supplied app-writable directory. The reader callback is
    /// deliberately scheduled on `.main`: AppKit's promise receiver invokes the callback on the
    /// supplied queue, and a private queue violates Swift 6's main-actor isolation here.
    static func receive(
        _ receivers: [NSFilePromiseReceiver],
        into directory: URL
    ) async -> PromiseReceiveResult {
        let expected = receivers.reduce(0) {
            $0 + max($1.fileTypes.count, $1.fileNames.count)
        }
        guard expected > 0 else { return PromiseReceiveResult(urls: [], failures: []) }

        let expectedNames = receivers.flatMap(\.fileNames)
        let stream = AsyncStream<(URL?, String?)> { continuation in
            for receiver in receivers {
                receiver.receivePromisedFiles(
                    atDestination: directory,
                    options: [:],
                    operationQueue: .main
                ) { url, error in
                    continuation.yield((error == nil ? url : nil, error?.localizedDescription))
                }
            }
        }

        var urls: [URL] = []
        var failures: [String] = []
        var received = 0
        for await (url, errorDescription) in stream {
            let fallbackName = "Promised item \(received + 1)"
            let name = expectedNames.indices.contains(received)
                ? expectedNames[received]
                : fallbackName
            if let url {
                urls.append(url)
            } else {
                let reason = errorDescription ?? "The promised file could not be redeemed."
                failures.append("\(name): \(reason)")
            }
            received += 1
            if received == expected { break }
        }
        return PromiseReceiveResult(urls: urls, failures: failures)
    }
}

extension AppViewModel {
    /// Routes what a Mac drop delivered: URLs and image data open through the shared library entry
    /// points, and file promises are redeemed here before the shared import sees their files.
    func handleDrop(_ payload: ImageDrop.Payload) {
        guard requirePortableLibrary() else { return }
        switch payload {
        case .urls(let urls):
            libraryMediaWorkflow.handleDroppedURLs(urls)
        case .image(let data, let name):
            openImage(data: data, name: name)
        case .promises(let receivers):
            importDroppedItems { directory in
                await ImageDrop.receive(receivers, into: directory)
            }
        }
    }
}
#endif
