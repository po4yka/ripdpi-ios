import Darwin
import Foundation
import Network
import NetworkExtension

/// A diagnostic lookup. Never install these routes in an active tunnel.
actor ServerResolution {
    enum Failure: Error, Equatable {
        case invalidServer, invalidDNS, unavailable, unsafeAddress, networkChanged
    }

    struct Route: Sendable {
        let address: String
        let prefixLength: Int
        fileprivate let request: UUID

        var ipv4Route: NEIPv4Route? {
            guard prefixLength == 32 else { return nil }
            return NEIPv4Route(destinationAddress: address, subnetMask: "255.255.255.255")
        }

        var ipv6Route: NEIPv6Route? {
            guard prefixLength == 128 else { return nil }
            return NEIPv6Route(destinationAddress: address, networkPrefixLength: 128)
        }
    }

    typealias Lookup = @Sendable (String) async -> [String]
    private let lookup: Lookup
    private var request = UUID()

    init(lookup: @escaping Lookup = { await ServerResolution.systemLookup($0) }) {
        self.lookup = lookup
    }

    // Invalidate even if the new path has the same interface type.
    func networkChanged() {
        request = UUID()
    }

    func validate(_ route: Route) throws {
        try Task.checkCancellation()
        guard request == route.request else { throw Failure.networkChanged }
    }

    func resolve(server: String, dns: String? = nil, excluding attempted: Set<String> = []) async throws -> Route {
        try Task.checkCancellation()
        let current = UUID()
        request = current

        var blocked = Set(attempted.compactMap(Self.addressKey))
        if let dns {
            guard let key = Self.addressKey(dns) else { throw Failure.invalidDNS }
            blocked.insert(key)
        }

        // Reject URLs, user info, scopes and ambiguous numeric forms before any lookup.
        if Self.isLiteral(server) {
            guard let key = Self.addressKey(server), !blocked.contains(key) else { throw Failure.unsafeAddress }
        } else if !Self.isHostname(server) {
            throw Failure.invalidServer
        }

        // Respect system order and DNS expiry. Never reuse a result across attempts.
        let answers = await lookup(server)
        try Task.checkCancellation()
        guard current == request else { throw Failure.networkChanged }
        guard !answers.isEmpty else { throw Failure.unavailable }
        for answer in answers {
            guard let key = Self.addressKey(answer), !blocked.contains(key) else { continue }
            return Route(address: answer, prefixLength: answer.contains(":") ? 128 : 32, request: current)
        }
        throw Failure.unsafeAddress
    }

    private static func isHostname(_ value: String) -> Bool {
        guard value.utf8.count <= 254 else { return false }
        let host = value.hasSuffix(".") ? value.dropLast() : value[...]
        if host.lowercased() == "localhost" { return true }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2,
              labels.last?.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }) == true else {
            return false
        }
        var numeric = in_addr()
        guard inet_aton(String(host), &numeric) == 0 else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    private static func isLiteral(_ value: String) -> Bool {
        // Darwin accepts scoped IPv6 and decimal octets with leading zeros in inet_pton.
        guard value.utf8.count < INET6_ADDRSTRLEN,
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) ||
                  (97...102).contains($0) || $0 == 46 || $0 == 58 }) else { return false }
        if value.contains(".") {
            guard let suffix = value.split(separator: ":").last,
                  let v4 = IPv4Address(String(suffix)),
                  v4.rawValue.map({ String($0) }).joined(separator: ".") == suffix else { return false }
        }
        var storage = in6_addr()
        return inet_pton(value.contains(":") ? AF_INET6 : AF_INET, value, &storage) == 1
    }

    // Compare binary addresses, including IPv4 targets under the well-known NAT64 prefix.
    // Keep the original synthesized address for the actual host route.
    private static func addressKey(_ value: String) -> Data? {
        guard isLiteral(value) else { return nil }
        if let ip = IPv4Address(value) { return ipv4Key(ip) }
        guard let ip = IPv6Address(value), !ip.isAny, !ip.isLoopback, !ip.isLinkLocal, !ip.isMulticast,
              !ip.isIPv4Mapped, !ip.isIPv4Compatabile, !ip.is6to4,
              !ip.rawValue.starts(with: [0xfd, 0x77, 0, 0, 0, 0, 0, 0]) else { return nil }
        if ip.rawValue.starts(with: [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]) {
            guard let embedded = IPv4Address(Data(ip.rawValue.suffix(4))) else { return nil }
            return ipv4Key(embedded)
        }
        return ip.rawValue
    }

    private static func ipv4Key(_ ip: IPv4Address) -> Data? {
        guard let first = ip.rawValue.first, (1..<224).contains(first), first != 127,
              !ip.isLinkLocal, !ip.rawValue.starts(with: [10, 77, 0]) else { return nil }
        return ip.rawValue
    }

    // Use Darwin for CNAME traversal, network-specific DNS64 synthesis and address ordering.
    // getaddrinfo blocks, so keep it off the cooperative executor and the main thread.
    private static func systemLookup(_ server: String) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(server, nil, &hints, &result) == 0, let head = result else {
                    continuation.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(head) }
                var addresses: [String] = []
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                var cursor = result
                while let item = cursor?.pointee {
                    cursor = item.ai_next
                    guard item.ai_family == AF_INET || item.ai_family == AF_INET6,
                          let address = item.ai_addr,
                          getnameinfo(address, item.ai_addrlen, &buffer, socklen_t(buffer.count),
                                      nil, 0, NI_NUMERICHOST) == 0 else { continue }
                    addresses.append(String(cString: buffer))
                }
                continuation.resume(returning: addresses)
            }
        }
    }
}
