import CryptoKit
import Foundation
import Network
import Security

struct ProfileSecretReader: Sendable {
    enum Failure: Error, Equatable { case invalid, accessDenied, occupied, missing, locked, storage }

    // A reference is valid only for one exact set of tunnel settings. No credential fields.
    struct Binding: Codable, Equatable, Sendable {
        let reference: UUID
        let profileID: UUID
        let revision: UInt64
        let server: String
        let port: Int
        let dns: String

        func encoded() throws -> Data {
            guard revision > 0, (1...65535).contains(port), server != dns,
                  IPv4Address(server) != nil, IPv4Address(dns) != nil else { throw Failure.invalid }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try encoder.encode(self)
        }

        static func decode(_ data: Data) throws -> Self {
            guard data.count <= 1_024, let value = try? JSONDecoder().decode(Self.self, from: data),
                  try value.encoded() == data else { throw Failure.invalid }
            return value
        }
    }

    static let limit = 4 * 1024
    let accessGroup: String
    let service: String

    init() throws {
        let bundle = Bundle.main
        accessGroup = try Self.sessionGroup(bundle.object(forInfoDictionaryKey: "SessionKeychainGroup") as? String,
                                            bundleID: bundle.bundleIdentifier)
        service = "RIPDPI.ProfileSecret.v1"
    }

    // An isolated probe cannot read, overwrite or delete a real session.
    init(probe: UUID, accessGroup: String) throws {
        guard !accessGroup.isEmpty else { throw Failure.accessDenied }
        self.accessGroup = accessGroup
        service = "RIPDPI.ProfileSecretProbe.v1." + probe.uuidString
    }

    static func sessionGroup(_ group: String?, bundleID: String?) throws -> String {
        guard let bundleID, !bundleID.isEmpty, let group else { throw Failure.accessDenied }
        let suffix = ".PacketTunnel"
        let host = bundleID.hasSuffix(suffix) ? String(bundleID.dropLast(suffix.count)) : bundleID
        let prefix = group.prefix(while: { $0 != "." })
        guard !host.isEmpty, prefix.utf8.count == 10,
              prefix.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
              group == "\(prefix).\(host).sessions" else { throw Failure.accessDenied }
        return group
    }

    func read(_ binding: Binding) throws -> Data {
        var request = try query(binding)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        try Task.checkCancellation()
        try check(SecItemCopyMatching(request as CFDictionary, &result))
        guard let secret = result as? Data, !secret.isEmpty, secret.count <= Self.limit else {
            throw Failure.storage
        }
        return secret
    }

    func query(_ binding: Binding) throws -> [String: Any] {
        // Keep both the opaque reference and the server address out of searchable metadata.
        let digest = SHA256.hash(data: try binding.encoded())
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: binding.profileID.uuidString,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrGeneric as String: Data(digest),
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
    }

    func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw Failure.missing
        case errSecDuplicateItem: throw Failure.occupied
        case errSecInteractionNotAllowed: throw Failure.locked
        case errSecMissingEntitlement: throw Failure.accessDenied
        default: throw Failure.storage
        }
    }
}
