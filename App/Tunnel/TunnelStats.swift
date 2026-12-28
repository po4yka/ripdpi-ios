import Foundation
import NetworkExtension

struct TunnelStats: Decodable {
    let receivedBytes: UInt64
    let sentBytes: UInt64
    let receivedPackets: UInt64
    let sentPackets: UInt64
    let reconnects: UInt64
    let physicalFootprint: UInt64?
    // Older installed providers omit these counters.
    var stalePackets: UInt64?
    var stopFailures: UInt64?
    var queueDrops: UInt64?
    var workerID: UInt64?
    var udpFailure: WorkerFailure?
    var dnsFailure: WorkerFailure?
    var dnsResolverIndex: Int?
    var dnsSwitches: UInt64?

    var lastUDPFailure: WorkerFailure.Event? {
        (workerID ?? 0) > 0 ? udpFailure?.event(in: 1...5) : nil
    }

    var lastDNSFailure: WorkerFailure.Event? {
        (workerID ?? 0) > 0 ? dnsFailure?.event(in: 6...8) : nil
    }

    static func read(_ session: NETunnelProviderSession) async throws -> Self {
        let (stream, reply) = AsyncStream<Data>.makeStream()
        try session.sendProviderMessage(Data("stats".utf8)) { data in
            if let data { reply.yield(data) }
            reply.finish()
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            reply.finish()
        }
        defer { timeout.cancel() }
        for await data in stream {
            return try JSONDecoder().decode(Self.self, from: data)
        }
        throw URLError(.cannotLoadFromNetwork)
    }
}

struct WorkerFailure: Decodable {
    enum Reason: UInt32 {
        case denied = 1, relayMismatch, setupTimeout, setupFailed, controlClosed
        case noDNSReply, serverFailure, refused
    }

    private let code: UInt32?
    private let atMillis: UInt64?
    private let count: UInt64?

    struct Event {
        let reason: Reason
        let time: Date
        let count: UInt64
    }

    func event(in range: ClosedRange<UInt32>) -> Event? {
        guard let code, range.contains(code), let reason = Reason(rawValue: code),
              let atMillis, (1...253_402_300_799_999).contains(atMillis),
              let count, count > 0 else { return nil }
        return Event(reason: reason, time: Date(timeIntervalSince1970: Double(atMillis) / 1000), count: count)
    }
}
