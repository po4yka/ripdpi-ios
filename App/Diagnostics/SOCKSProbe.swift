import Foundation
import Network

struct SOCKSProbe: Sendable {
    typealias Outcome = ServerCheck.Outcome

    let server: NWEndpoint.Host
    let port: NWEndpoint.Port
    let timeout: Duration

    func openControl() -> NWConnection {
        let connection = NWConnection(host: server, port: port, using: .tcp)
        connection.start(queue: .global(qos: .userInitiated))
        return connection
    }

    func check(
        _ connection: NWConnection, watching control: NWConnection? = nil,
        _ operation: @escaping @Sendable () async throws -> Void
    ) async -> Outcome {
        do {
            try await perform(connection, watching: control, operation)
            return .accepted
        } catch {
            return error as? Outcome ?? .unavailable
        }
    }

    // Cancelling the socket also releases any outstanding Network.framework completion.
    func perform<T: Sendable>(
        _ connection: NWConnection, watching control: NWConnection? = nil,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            // The UDP association ends on EOF, a socket error or unexpected TCP data.
            if let control {
                group.addTask {
                    try await withTaskCancellationHandler {
                        _ = try await control.readProbe(count: 1)
                        throw Outcome.invalidReply
                    } onCancel: {
                        control.cancel()
                    }
                }
            }
            group.addTask {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await operation()
                } onCancel: {
                    connection.cancel()
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Outcome.timeout
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    static func greet(_ connection: NWConnection) async throws {
        try await connection.sendProbe(Data([5, 1, 0]))
        let method = try await connection.readProbe(count: 2)
        guard method == Data([5, 0]) else {
            throw method == Data([5, 255]) ? Outcome.rejected : Outcome.invalidReply
        }
    }

    static func dnsDestination(_ address: String) -> Data? {
        if let ip = IPv4Address(address) { return Data([1]) + ip.rawValue + Data([0, 53]) }
        if let ip = IPv6Address(address) { return Data([4]) + ip.rawValue + Data([0, 53]) }
        return nil
    }

    func connect(_ connection: NWConnection, to destination: Data) async throws {
        try await connection.sendProbe(Data([5, 1, 0]) + destination)
        _ = try await reply(connection)
    }

    func associate(_ connection: NWConnection) async throws -> NWEndpoint.Port {
        let peer: Data
        switch server {
        case .ipv4(let ip): peer = ip.rawValue
        case .ipv6(let ip): peer = ip.rawValue
        default: throw Outcome.unavailable
        }
        let request = Data([5, 3, 0, peer.count == 16 ? 4 : 1]) + Data(count: peer.count + 2)
        try await connection.sendProbe(request)
        let (kind, address, port) = try await reply(connection)
        guard port != 0, let relay = NWEndpoint.Port(rawValue: port) else { throw Outcome.invalidReply }
        // Match the tunnel's route policy. Never resolve a relay name or contact a different host.
        switch kind {
        case 1 where address == peer || address == Data(repeating: 0, count: 4):
            return relay
        case 4 where address == peer || address == Data(repeating: 0, count: 16):
            return relay
        case 3:
            guard let host = String(data: address, encoding: .utf8) else { throw Outcome.invalidReply }
            let aliases = ["localhost", "localhost.", "0.0.0.0"]
            let samePeer = !host.contains("%") && !host.utf8.contains(0) &&
                (IPv6Address(host)?.rawValue == peer || peer.count == 4 && peer.map(String.init).joined(separator: ".") == host)
            let unspecified = host.allSatisfy { "0:.".contains($0) }
                && IPv6Address(host)?.rawValue == Data(repeating: 0, count: 16)
            guard unspecified || samePeer || aliases.contains(host.lowercased()) else { throw Outcome.relayMismatch }
            return relay
        default:
            throw Outcome.relayMismatch
        }
    }

    private func reply(_ connection: NWConnection) async throws -> (UInt8, Data, UInt16) {
        let header = try await connection.readProbe(count: 4)
        guard header[0] == 5, header[2] == 0, header[1] <= 8 else { throw Outcome.invalidReply }
        guard header[1] == 0 else { throw Outcome.denied }
        let length: Int
        switch header[3] {
        case 1: length = 4
        case 4: length = 16
        case 3:
            length = Int(try await connection.readProbe(count: 1)[0])
            guard length > 0 else { throw Outcome.invalidReply }
        default: throw Outcome.invalidReply
        }
        let bound = try await connection.readProbe(count: length + 2)
        return (header[3], bound.prefix(length), UInt16(bound[length]) << 8 | UInt16(bound[length + 1]))
    }

    func query(_ datagrams: NWConnection, destination: Data) async throws {
        // UDP ASSOCIATE envelope, transaction ID, standard recursive query for the root SOA.
        let envelope = Data([0, 0, 0]) + destination
        let id = Data([UInt8.random(in: 0...255), UInt8.random(in: 0...255)])
        let question = Data([0, 0, 6, 0, 1])
        let request = envelope + id + Data([1, 0, 0, 1, 0, 0, 0, 0, 0, 0]) + question
        try await datagrams.sendProbe(request)
        let datagram = try await datagrams.readProbe(count: nil)
        guard datagram.starts(with: envelope + id) else { throw Outcome.invalidReply }
        let response = Data(datagram.dropFirst(envelope.count))
        guard response.count >= 17, response[2] & 0xF8 == 0x80, response[4] == 0, response[5] == 1,
              response[12..<17] == question else { throw Outcome.invalidReply }
        guard response[2] & 0x02 == 0, response[3] & 0x0F == 0,
              response[6] != 0 || response[7] != 0 else { throw Outcome.dnsFailure }
        // A root SOA query has one SOA answer. Name offsets are relative to the DNS header.
        guard response[6] == 0, response[7] == 1 else { throw Outcome.invalidReply }
        let offset: Int
        if response.dropFirst(17).starts(with: [0xC0, 12]) { offset = 19 }
        else if response.dropFirst(17).first == 0 { offset = 18 }
        else { throw Outcome.invalidReply }
        guard response.count >= offset + 10, response[offset..<(offset + 4)] == question.dropFirst() else {
            throw Outcome.invalidReply
        }
        let length = Int(response[offset + 8]) << 8 | Int(response[offset + 9])
        var cursor = offset + 10
        let end = cursor + length
        guard length >= 22, end <= response.count else { throw Outcome.invalidReply }
        var names = [12: 1, 17: 1] // Question and answer owner both name the root.
        // MNAME and RNAME must fit before the five 32-bit fields.
        try consumeName(response, cursor: &cursor, end: end - 20, names: &names)
        try consumeName(response, cursor: &cursor, end: end - 20, names: &names)
        guard cursor == end - 20 else { throw Outcome.invalidReply }
    }

    private func consumeName(_ packet: Data, cursor: inout Int, end: Int, names: inout [Int: Int]) throws {
        // Only permit pointers to known label boundaries in completed names. This excludes cycles.
        let start = cursor
        var labels: [Int] = []
        while cursor < end {
            let label = cursor
            let byte = Int(packet[cursor])
            cursor += 1
            if (1...63).contains(byte) {
                guard cursor + byte < end, cursor + byte - start < 255 else { throw Outcome.invalidReply }
                labels.append(label)
                cursor += byte
                continue
            }
            let suffix: Int
            if byte == 0 {
                suffix = 1
            } else {
                guard byte >= 0xC0, cursor < end,
                      let size = names[((byte & 0x3F) << 8) + Int(packet[cursor])] else {
                    throw Outcome.invalidReply
                }
                suffix = size
                cursor += 1
            }
            guard label - start + suffix <= 255 else { throw Outcome.invalidReply }
            names[label] = suffix
            for previous in labels { names[previous] = label - previous + suffix }
            return
        }
        throw Outcome.invalidReply
    }
}

private extension NWConnection {
    func sendProbe(_ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func readProbe(count: Int?) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            let completed: @Sendable (Data?, ContentContext?, Bool, NWError?) -> Void = { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, count == nil || data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: ServerCheck.Outcome.invalidReply) }
            }
            if let count {
                receive(minimumIncompleteLength: count, maximumLength: count, completion: completed)
            } else {
                receiveMessage(completion: completed)
            }
        }
    }
}
