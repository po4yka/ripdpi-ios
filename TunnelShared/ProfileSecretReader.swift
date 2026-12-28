import CryptoKit
import Foundation
import Network
import RipdpiConfiguration
import Security

struct ProfileSecretReader: Sendable {
    enum Failure: Error, Equatable { case invalid, accessDenied, occupied, missing, locked, storage }

    // A reference is valid only for one exact set of tunnel settings. No credential fields.
    struct Binding: Codable, Hashable, Sendable {
        let reference: UUID
        let profileID: UUID
        let revision: UInt64
        let server: String
        let port: Int
        let dns: String

        func encoded() throws -> Data {
            guard revision > 0, (1...65535).contains(port),
                  !TunnelConfiguration.conflicts(server: server, dns: dns),
                  IPv4Address(server) != nil || TunnelConfiguration.canonicalHostname(server) == server ||
                      TunnelConfiguration.canonicalIPv6(server) == server,
                  TunnelConfiguration.canonicalDNS(dns) == dns,
                  TunnelConfiguration.supportsDNS(dns, trojan: true) else { throw Failure.invalid }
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
        do { return try read(binding, versioned: true) }
        catch Failure.missing { return try read(binding, versioned: false) }
    }

    private func read(_ binding: Binding, versioned: Bool) throws -> Data {
        var request = try query(binding, versioned: versioned)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        try Task.checkCancellation()
        try check(SecItemCopyMatching(request as CFDictionary, &result))
        guard let secret = result as? Data, !secret.isEmpty, secret.count <= Self.limit else {
            throw Failure.storage
        }
        return secret
    }

    func query(_ binding: Binding, versioned: Bool = false) throws -> [String: Any] {
        // Keep both the opaque reference and the server address out of searchable metadata.
        let digest = Data(SHA256.hash(data: try binding.encoded()))
        // The account participates in Keychain uniqueness. Keep both revisions
        // readable until the encrypted library commits a credential rotation.
        let account = versioned ? digest.base64EncodedString() : binding.profileID.uuidString
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrGeneric as String: digest,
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

// The TLS identity and password stay together in the session Keychain item.
// A new identity requires a new reference. The user cannot supply a custom CA.
struct TrojanSecret: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "TrojanSecret(redacted)" }
    var debugDescription: String { description }

    let serverName: String
    let password: String

    func encoded() throws -> Data {
        let labels = serverName.split(separator: ".", omittingEmptySubsequences: false)
        // Network.framework can accept shortened IPv4 literals such as 127.1.
        // Match the four decimal octets that the TLS client accepts.
        let ipv4 = labels.count == 4 && labels.allSatisfy { label in
            guard let octet = UInt8(label) else { return false }
            return String(octet) == label
        }
        guard (1...253).contains(serverName.utf8.count), !password.isEmpty, !password.utf8.contains(0),
              password.utf8.count <= ProfileSecretReader.limit, labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                      label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) ||
                          (48...57).contains($0) || $0 == 45 }
              }), ipv4 || (IPv4Address(serverName) == nil && labels.last?.contains(where: { $0.isLetter }) == true)
        else { throw ProfileSecretReader.Failure.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(self)
        guard data.count <= ProfileSecretReader.limit else { throw ProfileSecretReader.Failure.invalid }
        return data
    }

    static func resolve(_ binding: ProfileSecretReader.Binding, using reader: ProfileSecretReader) throws -> Self {
        let data = try reader.read(binding)
        guard let credentials = try? JSONDecoder().decode(Self.self, from: data),
              try credentials.encoded() == data else { throw ProfileSecretReader.Failure.invalid }
        return credentials
    }
}
