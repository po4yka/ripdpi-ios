import Foundation
import Network
import RipdpiConfiguration

struct ServerCheck: Equatable, Sendable {
    enum Outcome: String, Sendable, Error {
        case accepted, rejected, invalidReply, unavailable, timeout, denied, relayMismatch, dnsFailure
    }

    let outcome: Outcome
    let milliseconds: Int?
    var connect: Outcome?
    var associate: Outcome?
    var dns: Outcome?
    var dnsAttempt: Int?

    init(_ outcome: Outcome, milliseconds: Int? = nil) {
        self.outcome = outcome
        self.milliseconds = milliseconds
    }

    static func plainResolvers(_ dns: String) -> [String] {
        let addresses = TunnelConfiguration.dnsAddresses(dns)
        return addresses.joined(separator: ",") == dns ? addresses : []
    }

    // Exclude all configured resolvers before selecting the server for the whole check.
    static func run(server: String, port: Int, dns: String? = nil, includeDNS: Bool = false,
                    timeout: Duration = .seconds(6)) async -> ServerCheck? {
        guard !Task.isCancelled else { return nil }
        guard let number = UInt16(exactly: port), number != 0, let endpoint = NWEndpoint.Port(rawValue: number)
        else { return ServerCheck(.unavailable) }
        let resolver = dns.flatMap(ServerResolution.canonicalDNS)
        guard dns == nil || resolver != nil else { return ServerCheck(.unavailable) }
        let address: String
        if let host = ServerResolution.canonicalHostname(server) {
            do {
                let choices = try await ServerResolution().routes(server: host + ".", dns: resolver)
                address = try await TunnelConfiguration.preferredAddress(choices.map(\.address), port: number, dns: resolver)
            } catch { return Task.isCancelled ? nil : ServerCheck(.unavailable) }
        } else { address = server }
        guard !Task.isCancelled else { return nil }
        if let resolver, ServerResolution.conflicts(server: address, dns: resolver) { return ServerCheck(.unavailable) }
        let ip: NWEndpoint.Host
        if let v4 = IPv4Address(address) {
            ip = .ipv4(v4)
        } else if let v6 = IPv6Address(address),
                  address == "::1" || ServerResolution.canonicalIPv6(address, dns: resolver) != nil {
            ip = .ipv6(v6)
        } else { return ServerCheck(.unavailable) }

        let probe = SOCKSProbe(server: ip, port: endpoint, timeout: timeout)
        let resolvers = resolver.map(plainResolvers) ?? []
        guard includeDNS, !resolvers.isEmpty else { return await attempt(probe, resolver: nil) }
        var last: ServerCheck?
        for (index, address) in resolvers.enumerated() {
            guard var result = await attempt(probe, resolver: address) else { return nil }
            if resolvers.count > 1, result.connect != nil { result.dnsAttempt = index + 1 }
            last = result
            guard let dns = result.dns, dns != .accepted else { break }
        }
        return Task.isCancelled ? nil : last
    }

    private static func attempt(_ probe: SOCKSProbe, resolver: String?) async -> ServerCheck? {
        guard !Task.isCancelled else { return nil }
        let control = probe.openControl()
        defer { control.cancel() }
        let start = ContinuousClock.now
        let greeting = await probe.check(control) { try await SOCKSProbe.greet(control) }
        guard !Task.isCancelled else { return nil }
        let elapsed = start.duration(to: .now).components
        let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        var result = ServerCheck(greeting, milliseconds: greeting == .accepted || greeting == .rejected ? ms : nil)
        guard greeting == .accepted, let resolver else { return result }
        guard let destination = SOCKSProbe.dnsDestination(resolver) else { return ServerCheck(.unavailable) }

        result.connect = await probe.check(control) { try await probe.connect(control, to: destination) }
        control.cancel()
        guard !Task.isCancelled else { return nil }

        // A TCP refusal does not imply a UDP refusal. Use a fresh SOCKS control connection.
        let association = probe.openControl()
        defer { association.cancel() }
        do {
            let relay = try await probe.perform(association) {
                try await SOCKSProbe.greet(association)
                return try await probe.associate(association)
            }
            guard !Task.isCancelled else { return nil }
            result.associate = .accepted
            let datagrams = NWConnection(host: probe.server, port: relay, using: .udp)
            datagrams.start(queue: .global(qos: .userInitiated))
            defer { datagrams.cancel() }
            result.dns = await probe.check(datagrams, watching: association) {
                try await probe.query(datagrams, destination: destination)
            }
        } catch {
            result.associate = error as? Outcome ?? .unavailable
        }
        return Task.isCancelled ? nil : result
    }
}
