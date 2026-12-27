import Foundation
import Network

enum ProfileImportError: String, LocalizedError {
    case unsupportedProtocol, xhttp, shadowsocks2022, credentials, udpDisabled, unsupportedField
    case hostname, ipv6, invalidAddress, invalidPort, duplicateEndpoint, invalidDNS

    var errorDescription: String? {
        switch self {
        case .unsupportedProtocol: String(localized: "This iOS version supports SOCKS5 only.")
        case .xhttp: String(localized: "VLESS over xHTTP is unavailable in this iOS version.")
        case .shadowsocks2022: String(localized: "Shadowsocks 2022 is unavailable in this iOS version.")
        case .credentials: String(localized: "This version cannot use SOCKS5 credentials. Choose a server without authentication.")
        case .udpDisabled: String(localized: "The tunnel needs UDP. This profile disables it.")
        case .unsupportedField: String(localized: "The profile contains unsupported settings. Nothing was imported.")
        case .hostname: String(localized: "Server names are unavailable. Enter the server’s IPv4 address.")
        case .ipv6: String(localized: "An IPv6 server address is unavailable. Use an IPv4 server.")
        case .invalidAddress: String(localized: "Enter a valid IPv4 server address.")
        case .invalidDNS: String(localized: "Enter a valid IPv4 DNS address that differs from the server address.")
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

    init(schemaVersion: Int = 2, reason: ProfileImportError?, transport: Profile.Transport = .socks5) {
        self.schemaVersion = schemaVersion
        self.reason = reason
        var features: Set<Feature> = [.tcp, .udp, .dns]
        if transport == .trojan { features.insert(.credentials) }
        switch reason {
        case .credentials: features.insert(.credentials)
        case .hostname: features.insert(.serverName)
        case .ipv6: features.insert(.ipv6Server)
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
    var capabilities: ProfileCapabilities {
        let reason: ProfileImportError?
        if schemaVersion != 2 || revision == 0 || (origin == .subscription) != (subscriptionID != nil) {
            reason = .unsupportedField
        } else if transport == .trojan && (secretReference == nil || origin != .manual) { reason = .unsupportedField }
        else if transport == .socks5 && secretReference != nil { reason = .credentials }
        else if let endpointError = ProfileImport.endpointError(server, port) { reason = endpointError }
        else if !Self.validDNS(dns) || server == dns { reason = .invalidDNS }
        else { reason = nil }
        #if !DEBUG
        if transport == .trojan { return ProfileCapabilities(schemaVersion: schemaVersion, reason: .unsupportedProtocol, transport: transport) }
        #endif
        return ProfileCapabilities(schemaVersion: schemaVersion, reason: reason, transport: transport)
    }
}

enum ProfileImport {
    case profiles([Profile])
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
        return .profiles(try profiles(content, dns: dns, source: nil, previous: []))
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
        if let issue = profile.capabilities.reason { throw issue }
        _ = try profile.validatedProtocol()
        return profile
    }

    fileprivate static func endpointError(_ server: String, _ port: Int) -> ProfileImportError? {
        guard (1...65535).contains(port) else { return .invalidPort }
        if server.contains(":") { return .ipv6 }
        if server.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }) {
            return .hostname
        }
        guard let address = IPv4Address(server), address.rawValue.map({ String($0) }).joined(separator: ".") == server,
              let first = address.rawValue.first, (1..<224).contains(first), server != "10.77.0.1" else {
            return .invalidAddress
        }
        return nil
    }

    static func subscriptionProfiles(_ data: Data, source: UUID, dns: String, previous: [Profile]) throws -> [Profile] {
        try profiles(text(data), dns: dns, source: source, previous: previous)
    }

    private static func profiles(_ content: String, dns: String, source: UUID?, previous: [Profile]) throws -> [Profile] {
        var prior = [String: Profile]()
        for profile in previous where profile.subscriptionID == source { prior[profile.endpoint] = profile }
        var seen = Set<String>()
        var result: [Profile] = []

        func append(_ server: String, _ port: Int, _ label: String?) throws {
            try Task.checkCancellation()
            guard result.count < SubscriptionFeed.profileLimit else { throw LibraryError.capacity }
            var profile = Profile(name: "", server: server, port: port, dns: dns, subscriptionID: source)
            if let issue = endpointError(server, port) { throw issue }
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
            profile.name = try libraryName(label ?? profile.endpoint)
            result.append(profile)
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
        guard !result.isEmpty else { throw LibraryError.format }
        // Diagnose unsupported options before requesting a resolver from the user.
        for profile in result {
            try Task.checkCancellation()
            _ = try validate(profile)
        }
        return result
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

    private typealias Append = (String, Int, String?) throws -> Void

    private static func parseLink(_ raw: String, append: Append) throws {
        guard let scheme = raw.range(of: "://") else { throw LibraryError.format }
        let kind = raw[..<scheme.lowerBound].lowercased()
        guard kind == "socks5" else {
            if kind == "vless", URLComponents(string: raw)?.queryItems?.contains(where: {
                $0.name == "type" && $0.value == "xhttp"
            }) == true { throw ProfileImportError.xhttp }
            throw ProfileImportError.unsupportedProtocol
        }
        let parts = raw[scheme.upperBound...].split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let authority = parts.first else { throw LibraryError.format }
        if authority.contains("@") { throw ProfileImportError.credentials }
        if authority.contains("?") {
            if URLComponents(string: raw)?.queryItems?.contains(where: {
                $0.name == "udp" && ["0", "false"].contains($0.value?.lowercased() ?? "")
            }) == true { throw ProfileImportError.udpDisabled }
            throw ProfileImportError.unsupportedField
        }
        guard !authority.contains("/"), !authority.contains("%") else { throw LibraryError.format }
        if authority.hasPrefix("[") { throw ProfileImportError.ipv6 }
        guard let colon = authority.lastIndex(of: ":") else { throw ProfileImportError.invalidPort }
        let digits = authority[authority.index(after: colon)...]
        guard digits.utf8.count <= 5, let port = Int(digits), digits == String(port) else { throw ProfileImportError.invalidPort }
        var label: String?
        if parts.count == 2 {
            guard let decoded = parts[1].removingPercentEncoding else { throw LibraryError.format }
            label = decoded
        }
        try append(String(authority[..<colon]), port, label)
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
            try append(server, Int(port), entry["tag"] as? String)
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
