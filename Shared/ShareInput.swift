import Foundation
import UniformTypeIdentifiers

enum ShareInput {
    static func read(_ items: [Any]) async throws -> Data {
        guard items.count == 1, let item = items.first as? NSExtensionItem else { throw ImportInbox.Failure.invalid }
        let attachments = item.attachments ?? []
        if attachments.isEmpty, let text = item.attributedContentText?.string { return try bytes(text) }
        guard attachments.count == 1, let provider = attachments.first else { throw ImportInbox.Failure.invalid }
        // A browser can advertise the same link as a URL and as its display text.
        let preferred = [UTType.fileURL, .url, .plainText].first(where: {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        })
        if let type = preferred ?? (provider.registeredTypeIdentifiers.contains(UTType.text.identifier) ? .text : nil) {
            let value = try await provider.loadItem(forTypeIdentifier: type.identifier, options: nil)
            if let url = value as? URL {
                if url.isFileURL { return try file(url) }
                guard type == .url else { throw ImportInbox.Failure.invalid }
                return try bytes(url.absoluteString)
            }
            guard type.conforms(to: .text) else { throw ImportInbox.Failure.invalid }
            if let text = value as? String { return try bytes(text) }
            if let data = value as? Data, !data.isEmpty, data.count <= ImportInbox.byteLimit {
                return data
            }
            throw ImportInbox.Failure.invalid
        }
        guard let identifier = provider.registeredTypeIdentifiers.first(where: {
            UTType($0)?.conforms(to: .json) == true || UTType($0)?.preferredFilenameExtension == "conf" ||
                ($0 == UTType.data.identifier && supported((provider.suggestedName as NSString?)?.pathExtension))
        }) else { throw ImportInbox.Failure.invalid }
        return try await withCheckedThrowingContinuation { continuation in
            // The provider removes this temporary file when the callback returns.
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                continuation.resume(with: Result {
                    guard let url, error == nil else { throw ImportInbox.Failure.invalid }
                    return try file(url)
                })
            }
        }
    }

    private static func bytes(_ value: String) throws -> Data {
        guard !value.isEmpty, value.utf8.count <= ImportInbox.byteLimit else { throw ImportInbox.Failure.invalid }
        return Data(value.utf8)
    }

    private static func supported(_ pathExtension: String?) -> Bool {
        guard let pathExtension else { return false }
        return ["txt", "json", "conf"].contains(pathExtension.lowercased())
    }

    private static func file(_ url: URL) throws -> Data {
        guard supported(url.pathExtension) else { throw ImportInbox.Failure.invalid }
        return try SharedProfileFile.read(url)
    }
}
