#if os(macOS)
    import AppKit

    /// Runs the promised writes of one Library drag in order. A multi-photo drop can ask for several
    /// files at once, but each render must claim the export job gate alone, so a write starts only
    /// after the write before it has finished.
    @MainActor
    final class LibraryPhotoPromiseWriter {
        private var tail: Task<Void, Never>?

        func enqueue(
            _ write: @escaping @MainActor @Sendable () async throws -> Void,
            completion: @escaping @Sendable (Error?) -> Void
        ) {
            let previous = tail
            tail = Task { @MainActor in
                await previous?.value
                do {
                    try await write()
                    completion(nil)
                } catch {
                    completion(error)
                }
            }
        }
    }

    /// The file promise for one dragged photo. AppKit asks for the file name on the main actor, and it
    /// calls `writePromiseTo` on a background queue only after a destination accepts the drop. The
    /// render and the write then run on the main actor, one promise at a time, through the writer.
    @MainActor
    final class LibraryPhotoPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
        private let fileName: String
        private let writer: LibraryPhotoPromiseWriter
        private let render: @MainActor @Sendable (URL) async throws -> Void

        init(
            fileName: String,
            writer: LibraryPhotoPromiseWriter,
            render: @escaping @MainActor @Sendable (URL) async throws -> Void
        ) {
            self.fileName = fileName
            self.writer = writer
            self.render = render
            super.init()
        }

        func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String
        ) -> String {
            fileName
        }

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            writePromiseTo url: URL,
            completionHandler: @escaping @Sendable (Error?) -> Void
        ) {
            Task { @MainActor in
                writer.enqueue({ try await self.render(url) }, completion: completionHandler)
            }
        }
    }
#endif
