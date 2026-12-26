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
