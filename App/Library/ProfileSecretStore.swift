import Foundation
import Security

// Only the host writes and revokes session credentials.
actor ProfileSecretStore {
    typealias Failure = ProfileSecretReader.Failure
    private let reader: ProfileSecretReader

    init() throws {
        reader = try ProfileSecretReader()
    }

    init(reader: ProfileSecretReader) {
        self.reader = reader
    }

    func store(_ secret: Data, for profile: Profile) throws -> Profile {
        guard !secret.isEmpty, secret.count <= ProfileSecretReader.limit,
              profile.secretReference == nil, profile.capabilities.reason == nil else { throw Failure.invalid }
        var linked = profile
        linked.secretReference = UUID()
        var item = try reader.query(binding(for: linked))
        item[kSecValueData as String] = secret
        try Task.checkCancellation()
        // Service and account permit only one active secret. Never replace an existing item.
        try reader.check(SecItemAdd(item as CFDictionary, nil))
        return linked
    }

    struct Change: Sendable {
        let reader: ProfileSecretReader
        let binding: ProfileSecretReader.Binding
        let newValue: Data?

        // Add before the file commit and revoke after it. A crash can leave
        // an orphan, but it cannot leave a committed profile without its key.
        func apply(replace: () throws -> Void) throws {
            let query = try reader.query(binding)
            if let newValue {
                var item = query
                item[kSecValueData as String] = newValue
                try reader.check(SecItemAdd(item as CFDictionary, nil))
                do { try replace() }
                catch {
                    try reader.removeSession(binding)
                    throw error
                }
            } else {
                // Fail before the file commit if the Keychain is locked.
                do { _ = try reader.read(binding) }
                catch Failure.missing { return try replace() }
                try replace()
                try reader.removeSession(binding)
            }
        }
    }

    nonisolated func change(for profile: Profile, value: Data?) throws -> Change {
        try Change(reader: reader, binding: binding(for: profile), newValue: value)
    }

    func read(for profile: Profile) throws -> Data {
        try reader.read(binding(for: profile))
    }

    func revoke(for profile: Profile) throws -> Profile {
        let request = try reader.query(binding(for: profile))
        try Task.checkCancellation()
        // Match the binding in the delete itself. A stale caller cannot remove a newer item.
        try reader.check(SecItemDelete(request as CFDictionary))
        var unlinked = profile
        unlinked.secretReference = nil
        return unlinked
    }

    nonisolated func binding(for profile: Profile) throws -> ProfileSecretReader.Binding {
        guard let reference = profile.secretReference else { throw Failure.missing }
        return .init(reference: reference, profileID: profile.id, revision: profile.revision,
                     server: profile.server, port: profile.port, dns: profile.dns)
    }
}

extension ProfileSecretReader {
    func removeSession(_ binding: Binding) throws {
        let status = SecItemDelete(try query(binding) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    func removeSessions() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: false
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}
