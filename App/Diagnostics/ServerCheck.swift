import Foundation
import Network

struct ServerCheck: Equatable, Sendable {
    enum Outcome: String, Sendable, Error {
        case accepted, rejected, invalidReply, unavailable, timeout, denied, relayMismatch, dnsFailure
    }

    let outcome: Outcome
    let milliseconds: Int?
    var connect: Outcome?
    var associate: Outcome?
    var dns: Outcome?

    init(_ outcome: Outcome, milliseconds: Int? = nil) {
        self.outcome = outcome
        self.milliseconds = milliseconds
    }

    // Only an explicit route check supplies a resolver. An ordinary check ends at the greeting.
    static func run(server: String, port: Int, dns: String? = nil, timeout: Duration = .seconds(6)) async -> ServerCheck? {
        guard !Task.isCancelled else { return nil }
        let address: String
        if let host = ServerResolution.canonicalHostname(server) {
            do {
                address = try await ServerResolution().resolve(server: host + ".", dns: dns, ipv4Only: true).address
            } catch { return Task.isCancelled ? nil : ServerCheck(.unavailable) }
        } else { address = server }
        guard !Task.isCancelled else { return nil }
        guard let ip = IPv4Address(address), let number = UInt16(exactly: port), number != 0,
              let endpoint = NWEndpoint.Port(rawValue: number) else { return ServerCheck(.unavailable) }
        let resolver = dns.flatMap { IPv4Address($0) }
        if dns != nil && (resolver == nil || resolver == ip) { return ServerCheck(.unavailable) }

        let probe = SOCKSProbe(server: ip, port: endpoint, timeout: timeout)
        let control = probe.openControl()
        defer { control.cancel() }
        let start = ContinuousClock.now
        let greeting = await probe.check(control) { try await SOCKSProbe.greet(control) }
        guard !Task.isCancelled else { return nil }
        let elapsed = start.duration(to: .now).components
        let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        var result = ServerCheck(greeting, milliseconds: greeting == .accepted || greeting == .rejected ? ms : nil)
        guard greeting == .accepted, let resolver else { return result }

        result.connect = await probe.check(control) { try await probe.connect(control, to: resolver) }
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
            let datagrams = NWConnection(host: .ipv4(ip), port: relay, using: .udp)
            datagrams.start(queue: .global(qos: .userInitiated))
            defer { datagrams.cancel() }
            result.dns = await probe.check(datagrams, watching: association) {
                try await probe.query(datagrams, resolver: resolver)
            }
        } catch {
            result.associate = error as? Outcome ?? .unavailable
        }
        return Task.isCancelled ? nil : result
    }
}
