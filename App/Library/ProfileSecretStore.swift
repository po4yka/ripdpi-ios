import Foundation
import Security

// Host-only prototype. A linked profile still fails the VPN and library capability checks.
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
