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

        func preflight() throws {
            if let newValue {
                guard !newValue.isEmpty, newValue.count <= ProfileSecretReader.limit else { throw Failure.invalid }
            }
            do {
                _ = try reader.read(binding)
                if newValue != nil { throw Failure.occupied }
            } catch Failure.missing {
                // An already revoked item does not block deletion.
            }
        }

        func insert() throws {
            guard let newValue else { throw Failure.invalid }
            var item = try reader.query(binding, versioned: true)
            item[kSecValueData as String] = newValue
            try reader.check(SecItemAdd(item as CFDictionary, nil))
        }
    }

    nonisolated func change(for profile: Profile, value: Data?) throws -> Change {
        try Change(reader: reader, binding: binding(for: profile), newValue: value)
    }

    func read(for profile: Profile) throws -> Data {
        try reader.read(binding(for: profile))
    }

    func revoke(for profile: Profile) throws -> Profile {
        try Task.checkCancellation()
        guard try reader.removeSession(binding(for: profile)) else { throw Failure.missing }
        var unlinked = profile
        unlinked.secretReference = nil
        return unlinked
    }

    nonisolated func binding(for profile: Profile) throws -> ProfileSecretReader.Binding {
        guard let binding = ProfileSecretReader.Binding(profile) else { throw Failure.missing }
        return binding
    }
}

extension ProfileSecretReader.Binding {
    init?(_ profile: Profile) {
        guard let reference = profile.secretReference else { return nil }
        self.init(reference: reference, profileID: profile.id, revision: profile.revision,
                  server: profile.server, port: profile.port, dns: profile.dns)
    }
}

extension ProfileSecretReader {
    @discardableResult
    func removeSession(_ binding: Binding) throws -> Bool {
        // Match the full binding on each delete, including legacy accounts.
        var removed = false
        for versioned in [true, false] {
            let status = SecItemDelete(try query(binding, versioned: versioned) as CFDictionary)
            if status == errSecItemNotFound { continue }
            try check(status)
            removed = true
        }
        return removed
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

extension ProfileSecretReader.Failure: LocalizedError {
    var errorDescription: String? {
        self == .locked ? LibraryError.locked.localizedDescription : LibraryError.storage.localizedDescription
    }
}
