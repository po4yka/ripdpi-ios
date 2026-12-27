import Foundation
import UniformTypeIdentifiers

enum ShareInput {
    static func read(_ items: [Any]) async throws -> Data {
        try Task.checkCancellation()
        guard items.count == 1, let item = items.first as? NSExtensionItem else { throw ImportInbox.Failure.invalid }
        let attachments = item.attachments ?? []
        if attachments.isEmpty, let text = item.attributedContentText?.string { return try bytes(text) }
        guard attachments.count == 1, let provider = attachments.first else { throw ImportInbox.Failure.invalid }

        let request = ProviderRequest()
        let data = try await request.load { request in
            // A browser can advertise the same link as a URL and as its display text.
            if let type = [UTType.fileURL, .url].first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) {
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                    request.finish {
                        guard let url = value as? URL, error == nil else { throw ImportInbox.Failure.invalid }
                        if url.isFileURL { return try file(url) }
                        guard type == .url else { throw ImportInbox.Failure.invalid }
                        return try bytes(url.absoluteString)
                    }
                }
                return nil
            }

            let name = (provider.suggestedName as NSString?)?.pathExtension.lowercased() ?? ""
            let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            // Files may supply a generic public.data or a text UTI and a temporary name without an extension.
            if let type = types.first(where: { isFileType($0, suffix: name) }) {
                return provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                    request.finish {
                        guard let url, error == nil else { throw ImportInbox.Failure.invalid }
                        // The system removes the temporary file when this callback returns.
                        if !name.isEmpty { return try file(url, suggestedExtension: name) }
                        if type.conforms(to: .json) { return try file(url, suggestedExtension: "json") }
                        if type.preferredFilenameExtension == "conf" { return try file(url, suggestedExtension: "conf") }
                        return try file(url)
                    }
                }
            }
            guard let type = types.first(where: { $0.conforms(to: .plainText) || $0 == .text }) else {
                request.finish { throw ImportInbox.Failure.invalid }
                return nil
            }
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                request.finish {
                    guard error == nil else { throw ImportInbox.Failure.invalid }
                    if let url = value as? URL { return try file(url) }
                    if let text = value as? String { return try bytes(text) }
                    if let data = value as? Data, !data.isEmpty, data.count <= ImportInbox.byteLimit { return data }
                    throw ImportInbox.Failure.invalid
                }
            }
            return nil
        }
        try Task.checkCancellation()
        return data
    }

    private static func isFileType(_ type: UTType, suffix: String) -> Bool {
        if type == .data || type.conforms(to: .json) || type.preferredFilenameExtension == "conf" { return true }
        return supported(suffix) && (type.conforms(to: .plainText) || type == .text)
    }

    private static func bytes(_ value: String) throws -> Data {
        guard !value.isEmpty, value.utf8.count <= ImportInbox.byteLimit else { throw ImportInbox.Failure.invalid }
        return Data(value.utf8)
    }

    private static func supported(_ pathExtension: String) -> Bool {
        ["txt", "json", "conf"].contains(pathExtension.lowercased())
    }

    private static func file(_ url: URL, suggestedExtension: String? = nil) throws -> Data {
        guard supported(suggestedExtension ?? url.pathExtension) else { throw ImportInbox.Failure.invalid }
        return try SharedProfileFile.read(url)
    }

    // A provider can return after the sheet closes or never call its completion handler.
    // The lock protects the continuation and the provider's progress, never file I/O or callbacks.
    private final class ProviderRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, Error>?
        private var progress: Progress?
        private var cancelled = false

        func load(_ start: (ProviderRequest) -> Progress?) async throws -> Data {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let active = lock.withLock {
                        guard !cancelled else { return false }
                        self.continuation = continuation
                        return true
                    }
                    guard active else { return continuation.resume(throwing: CancellationError()) }
                    if let progress = start(self) {
                        let cancel = lock.withLock {
                            if self.continuation != nil { self.progress = progress }
                            return cancelled
                        }
                        if cancel { progress.cancel() }
                    }
                }
            } onCancel: {
                let (continuation, progress) = self.lock.withLock {
                    self.cancelled = true
                    defer { self.continuation = nil; self.progress = nil }
                    return (self.continuation, self.progress)
                }
                continuation?.resume(throwing: CancellationError())
                progress?.cancel()
            }
        }

        func finish(_ read: () throws -> Data) {
            guard lock.withLock({ continuation != nil }) else { return }
            let result = Result { try read() }
            let pending = lock.withLock {
                defer { continuation = nil; progress = nil }
                return continuation
            }
            pending?.resume(with: result)
        }
    }
}
