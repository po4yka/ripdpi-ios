import Foundation
import Network
import RipdpiConfiguration

enum ProfileImportError: String, LocalizedError {
    case unsupportedProtocol, xhttp, shadowsocks2022, credentials, udpDisabled, unsupportedField
    case hostname, ipv6, missingTLSName, invalidAddress, invalidPort, duplicateEndpoint, invalidDNS, dnsRoute, invalidDNSName

    var errorDescription: String? {
        switch self {
        case .unsupportedProtocol: String(localized: "This protocol is unavailable in this version.")
        case .xhttp: String(localized: "VLESS over xHTTP is unavailable in this iOS version.")
        case .shadowsocks2022: String(localized: "Shadowsocks 2022 is unavailable in this iOS version.")
        case .credentials: String(localized: "This version cannot use SOCKS5 credentials. Choose a server without authentication.")
        case .udpDisabled: String(localized: "The tunnel needs UDP. This profile disables it.")
        case .unsupportedField: String(localized: "The profile contains unsupported settings. Nothing was imported.")
        case .hostname, .invalidAddress: String(localized: "Enter a valid server name or IP address.")
        case .ipv6: String(localized: "Enter a valid IPv6 server address. Use brackets in links.")
        case .missingTLSName: String(localized: "Specify a TLS server name in the Trojan link for an IPv6 address.")
        case .invalidDNS: String(localized: "Enter one to three distinct DNS addresses. Separate them with commas and omit the proxy address.")
        case .invalidDNSName: String(localized: "Enter the DNS server name from its TLS certificate. Omit the scheme, port and path.")
        case .dnsRoute: String(localized: "DoH and DoT use the proxy for SOCKS5 and a direct connection for Trojan. Choose the matching DNS route or import the transports separately.")
        case .invalidPort: String(localized: "Enter a port from 1 to 65535.")
        case .duplicateEndpoint: String(localized: "The import contains the same server and port more than once.")
        }
    }
}

struct ProfileCapabilities: Equatable {
    enum Feature: String, Codable {
        case tcp, udp, dns, ipv6Traffic, credentials, serverName, ipv6Server, xhttp, shadowsocks2022
    }

    let schemaVersion: Int
    let required: Set<Feature>
    let available: Set<Feature>
    let reason: ProfileImportError?

    init(schemaVersion: Int = 2, reason: ProfileImportError?, transport: Profile.Transport = .socks5,
         server: String? = nil) {
        self.schemaVersion = schemaVersion
        self.reason = reason
        var features: Set<Feature> = [.tcp, .udp, .dns]
        if transport == .trojan { features.insert(.credentials) }
        if let server {
            if server.contains(":") { features.insert(.ipv6Server) }
            else if ServerResolution.canonicalHostname(server) != nil { features.insert(.serverName) }
        }
        switch reason {
        case .credentials: features.insert(.credentials)
        case .hostname: features.insert(.serverName)
        case .ipv6: features.insert(.ipv6Server)
        case .missingTLSName: features.formUnion([.ipv6Server, .credentials])
        case .xhttp: features.insert(.xhttp)
        case .shadowsocks2022: features.insert(.shadowsocks2022)
        default: break
        }
        required = features
        switch reason {
        case nil: available = features.union([.ipv6Traffic])
        case .udpDisabled: available = [.tcp]
        default: available = []
        }
    }
}

extension Profile {
    fileprivate var importIssue: ProfileImportError? {
        if schemaVersion != 2 || revision == 0 || (origin == .subscription) != (subscriptionID != nil) {
            return .unsupportedField
        }
        if transport == .trojan && secretReference == nil { return .unsupportedField }
        if transport == .socks5 && secretReference != nil { return .credentials }
        if let issue = ProfileImport.endpointError(server, port) { return issue }
        if !Self.validDNS(dns) || ServerResolution.conflicts(server: server, dns: dns) { return .invalidDNS }
        if !TunnelConfiguration.supportsDNS(dns, trojan: transport == .trojan) { return .dnsRoute }
        return nil
    }

    var capabilities: ProfileCapabilities {
        #if DEBUG
        let reason = importIssue
        #else
        let reason = transport == .trojan ? ProfileImportError.unsupportedProtocol : importIssue
        #endif
        return ProfileCapabilities(schemaVersion: schemaVersion, reason: reason, transport: transport, server: server)
    }
}

struct ProfileBatch: Equatable, CustomStringConvertible {
    var profiles: [Profile]
    var secrets: [UUID: TrojanSecret] = [:]

    var description: String { "ProfileBatch(\(profiles.count) profiles)" }
}

enum ProfileImport {
    case profiles(ProfileBatch)
    case subscription(URL)

    static func displayHost(_ url: URL) -> String {
        url.host(percentEncoded: true) ?? ""
    }

    static func subscriptionURL(_ data: Data) throws -> URL? {
        try subscriptionURL(text(data))
    }

    private static func subscriptionURL(_ value: String) throws -> URL? {
        let prefix = value.prefix(8).lowercased()
        guard prefix == "https://" || prefix.hasPrefix("http://") else { return nil }
        return try SubscriptionFeed.address(value)
    }

    static func parse(_ data: Data, dns: String) throws -> ProfileImport {
        let content = try text(data)
        if let url = try subscriptionURL(content) { return .subscription(url) }
        return .profiles(try collect(content, dns: dns, source: nil, previous: []))
    }

    private static func text(_ data: Data) throws -> String {
        try Task.checkCancellation()
        guard data.count <= SubscriptionFeed.byteLimit else { throw LibraryError.capacity }
        guard let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { throw LibraryError.format }
        return value
    }

    static func validate(_ profile: Profile) throws -> Profile {
        var profile = profile
        profile.name = try libraryName(profile.name)
        profile.server = canonicalServer(profile.server)
        profile.dns = ServerResolution.canonicalDNS(profile.dns) ?? profile.dns
        if let issue = profile.importIssue { throw issue }
        _ = try profile.validatedProtocol()
        return profile
    }

    private static func canonicalServer(_ server: String) -> String {
        if server.contains(":") { return ServerResolution.canonicalIPv6(server) ?? server }
        return ServerResolution.canonicalHostname(server) ?? server
    }

    fileprivate static func endpointError(_ server: String, _ port: Int) -> ProfileImportError? {
        guard (1...65535).contains(port) else { return .invalidPort }
        if server.contains(":") { return ServerResolution.canonicalIPv6(server) == nil ? .ipv6 : nil }
        if server.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }) {
            return ServerResolution.canonicalHostname(server) == nil ? .hostname : nil
        }
        guard let address = IPv4Address(server), address.rawValue.map({ String($0) }).joined(separator: ".") == server,
              let first = address.rawValue.first, (1..<224).contains(first), server != "10.77.0.1" else {
            return .invalidAddress
        }
        return nil
    }

    static func batch(_ data: Data, dns: String, source: UUID? = nil, previous: [Profile] = []) throws -> ProfileBatch {
        try collect(text(data), dns: dns, source: source, previous: previous)
    }

    private static func collect(_ content: String, dns: String, source: UUID?, previous: [Profile]) throws -> ProfileBatch {
        let dns = ServerResolution.canonicalDNS(dns) ?? dns
        var prior = [String: Profile]()
        for profile in previous where profile.subscriptionID == source { prior[profile.endpoint] = profile }
        var seen = Set<String>()
        var result = ProfileBatch(profiles: [])

        func append(_ server: String, _ port: Int, _ label: String?, _ secret: TrojanSecret?) throws {
            try Task.checkCancellation()
            guard result.profiles.count < SubscriptionFeed.profileLimit else { throw LibraryError.capacity }
            if let issue = endpointError(server, port) { throw issue }
            let host = canonicalServer(server)
            var profile = Profile(name: "", server: host, port: port, dns: dns, subscriptionID: source)
            guard seen.insert(profile.endpoint).inserted else { throw ProfileImportError.duplicateEndpoint }
            if let old = prior[profile.endpoint] {
                profile.id = old.id
                profile.revision = old.revision
                if old.dns != dns {
                    guard old.revision < .max else { throw LibraryError.capacity }
                    profile.revision += 1
                }
            }
            if source == nil { profile.origin = .imported }
            profile.name = try displayName(label, endpoint: profile.endpoint, secret: secret)
            if let secret {
                guard (try? secret.encoded()) != nil else { throw ProfileImportError.unsupportedField }
                profile.transport = .trojan
                profile.secretReference = UUID()
                result.secrets[profile.id] = secret
            }
            result.profiles.append(profile)
        }

        if content.hasPrefix("{") {
            try parseOutbounds(Data(content.utf8), append: append)
        } else {
            let list = content.contains("://") ? content : try decodeList(content)
            for line in list.split(whereSeparator: \.isNewline) {
                let raw = line.trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty else { continue }
                try parseLink(raw, append: append)
            }
        }
        guard !result.profiles.isEmpty else { throw LibraryError.format }
        // Diagnose unsupported options before requesting a resolver from the user.
        for profile in result.profiles {
            try Task.checkCancellation()
            _ = try validate(profile)
        }
        return result
    }

    private static func displayName(_ label: String?, endpoint: String, secret: TrojanSecret?) throws -> String {
        let fallback = endpoint.count > 80 ? String(endpoint.prefix(79)) + "…" : endpoint
        guard let label else { return fallback }
        // A tag can repeat a share link, even on another transport. Decode only for
        // inspection so ordinary names retain their literal percent signs.
        func privateValue(_ value: String) -> Bool {
            if value.contains("://") { return true }
            guard let secret else { return false }
            return value.contains(secret.password) || value.range(of: secret.serverName, options: .caseInsensitive) != nil
        }
        if privateValue(label) || label.removingPercentEncoding.map(privateValue) == true { return fallback }
        return try libraryName(label)
    }

    private static func decodeList(_ text: String) throws -> String {
        let encoded = text.filter { !$0.isWhitespace }
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        guard padding.isEmpty || !encoded.contains("=") else { throw LibraryError.format }
        let padded = encoded + padding
        guard let data = Data(base64Encoded: padded), data.base64EncodedString() == padded,
              let list = String(data: data, encoding: .utf8) else { throw LibraryError.format }
        return list
    }

    private typealias Append = (String, Int, String?, TrojanSecret?) throws -> Void

    private static func parseLink(_ raw: String, append: Append) throws {
        guard let scheme = raw.range(of: "://") else { throw LibraryError.format }
        let kind = raw[..<scheme.lowerBound].lowercased()
        guard kind == "socks5" || kind == "trojan" else {
            if kind == "vless", URLComponents(string: raw)?.queryItems?.contains(where: {
                $0.name == "type" && $0.value == "xhttp"
            }) == true { throw ProfileImportError.xhttp }
            throw ProfileImportError.unsupportedProtocol
        }
        let parts = raw[scheme.upperBound...].split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard var authority = parts.first else { throw LibraryError.format }
        var label: String?
        if parts.count == 2 {
            guard let decoded = parts[1].removingPercentEncoding else { throw LibraryError.format }
            if kind != "trojan" || !decoded.isEmpty { label = decoded }
        }
        var password: String?
        var tlsName: String?
        if kind == "trojan" {
            if let mark = authority.firstIndex(of: "?") {
                tlsName = try trojanOptions(authority[authority.index(after: mark)...])
                authority = authority[..<mark]
            }
            guard let at = authority.firstIndex(of: "@") else { throw LibraryError.format }
            let user = authority[..<at]
            guard user.utf8.count <= ProfileSecretReader.limit * 3, !user.contains(":"),
                  user.rangeOfCharacter(from: .urlUserAllowed.union(CharacterSet(charactersIn: "%")).inverted) == nil,
                  let decoded = user.removingPercentEncoding, decoded.contains(where: { !$0.isWhitespace }),
                  decoded.rangeOfCharacter(from: .controlCharacters) == nil else { throw LibraryError.format }
            password = decoded
            if label?.contains(user) == true { label = nil }
            authority = authority[authority.index(after: at)...]
            guard !authority.contains("@"), parts.last?.contains("#") != true else { throw LibraryError.format }
        } else if authority.contains("@") { throw ProfileImportError.credentials }
        else if authority.contains("?") {
            if URLComponents(string: raw)?.queryItems?.contains(where: {
                $0.name == "udp" && ["0", "false"].contains($0.value?.lowercased() ?? "")
            }) == true { throw ProfileImportError.udpDisabled }
            throw ProfileImportError.unsupportedField
        }
        guard !authority.contains("/"), !authority.contains("%") else { throw LibraryError.format }
        guard let colon = authority.lastIndex(of: ":") else { throw ProfileImportError.invalidPort }
        let digits = authority[authority.index(after: colon)...]
        guard digits.utf8.count <= 5, let port = Int(digits), digits == String(port) else { throw ProfileImportError.invalidPort }
        let host = authority[..<colon]
        let server: String
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"),
                  let address = ServerResolution.canonicalIPv6(String(host.dropFirst().dropLast())) else {
                throw ProfileImportError.ipv6
            }
            guard password == nil || tlsName != nil else { throw ProfileImportError.missingTLSName }
            server = address
        } else {
            guard !host.contains(":") else { throw ProfileImportError.ipv6 }
            server = String(host)
        }
        let secret = password.map { TrojanSecret(serverName: tlsName ?? ServerResolution.canonicalHostname(server) ?? server,
                                                 password: $0) }
        try append(server, port, label, secret)
    }

    private static func trojanOptions(_ query: Substring) throws -> String? {
        var seen = Set<String>()
        var tlsName: String?
        for option in query.split(separator: "&", omittingEmptySubsequences: false) {
            let pair = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let key = pair[0].removingPercentEncoding,
                  let value = pair[1].removingPercentEncoding, !value.isEmpty,
                  seen.insert(key == "allowInsecure" ? "insecure" : key).inserted else {
                throw ProfileImportError.unsupportedField
            }
            switch key {
            case "sni", "serverName", "peer":
                guard tlsName == nil else { throw ProfileImportError.unsupportedField }
                tlsName = value
            case "security" where value.lowercased() == "tls": break
            case "type" where ["tcp", "original", "none"].contains(value.lowercased()): break
            case "allowInsecure", "insecure":
                guard ["0", "false"].contains(value.lowercased()) else { throw ProfileImportError.unsupportedField }
            case "udp":
                guard ["1", "true"].contains(value.lowercased()) else { throw ProfileImportError.udpDisabled }
            default: throw ProfileImportError.unsupportedField
            }
        }
        return tlsName
    }

    private static func parseOutbounds(_ data: Data, append: Append) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outbounds = root["outbounds"] as? [[String: Any]] else { throw LibraryError.format }
        guard root.count == 1 else { throw ProfileImportError.unsupportedField }
        guard outbounds.count <= SubscriptionFeed.profileLimit else { throw LibraryError.capacity }
        let keys: Set<String> = ["type", "tag", "server", "server_port", "version"]
        for entry in outbounds {
            guard let type = entry["type"] as? String else { throw LibraryError.format }
            if type == "vless", (entry["transport"] as? [String: Any])?["type"] as? String == "xhttp" {
                throw ProfileImportError.xhttp
            }
            if type == "shadowsocks", let method = entry["method"] as? String, method.hasPrefix("2022-") {
                throw ProfileImportError.shadowsocks2022
            }
            guard type == "socks", entry["version"] == nil || entry["version"] as? String == "5" else {
                throw ProfileImportError.unsupportedProtocol
            }
            if entry["username"] != nil || entry["password"] != nil { throw ProfileImportError.credentials }
            if entry["udp"] as? Bool == false || entry["network"] as? String == "tcp" {
                throw ProfileImportError.udpDisabled
            }
            guard keys.isSuperset(of: entry.keys) else { throw ProfileImportError.unsupportedField }
            guard entry["tag"] == nil || entry["tag"] is String,
                  let server = entry["server"] as? String,
                  let number = entry["server_port"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number), let port = UInt16(exactly: number.int64Value) else {
                throw LibraryError.format
            }
            try append(server, Int(port), entry["tag"] as? String, nil)
        }
        // Foundation collapses duplicate keys and accepts trailing commas. Every accepted
        // value is a scalar apart from the root outbounds array and its objects.
        guard uniqueFields(data, count: 1 + outbounds.reduce(0) { $0 + $1.count }) else { throw LibraryError.format }
    }

    private static func uniqueFields(_ data: Data, count: Int) -> Bool {
        var fields = 0
        var quoted = false
        var escaped = false
        var comma = false
        for byte in data {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 9, 10, 13, 32: continue
            case 34: quoted = true
            case 58: fields += 1
            case 93, 125: if comma { return false }
            default: break
            }
            comma = byte == 44
        }
        return fields == count
    }
}
