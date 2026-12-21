import Foundation
import Network

struct ServerCheck: Equatable, Sendable {
    enum Outcome: String, Sendable {
        case accepted, rejected, invalidReply, unavailable, timeout
    }

    let outcome: Outcome
    let milliseconds: Int?

    init(_ outcome: Outcome, milliseconds: Int? = nil) {
        self.outcome = outcome
        self.milliseconds = milliseconds
    }

    static func run(server: String, port: Int, timeout: Duration = .seconds(6)) async -> ServerCheck? {
        guard !Task.isCancelled else { return nil }
        guard let ip = IPv4Address(server), let number = UInt16(exactly: port), number != 0,
              let endpoint = NWEndpoint.Port(rawValue: number) else { return ServerCheck(.unavailable) }

        let connection = NWConnection(host: .ipv4(ip), port: endpoint, using: .tcp)
        let (responses, events) = AsyncStream.makeStream(of: ServerCheck.self, bufferingPolicy: .bufferingOldest(1))
        let deadline = Task {
            try await Task.sleep(for: timeout)
            events.yield(ServerCheck(.timeout))
        }
        defer {
            deadline.cancel()
            events.finish()
            connection.cancel()
        }

        let start = ProcessInfo.processInfo.systemUptime
        connection.start(queue: .global(qos: .userInitiated))
        connection.send(content: Data([5, 1, 0]), completion: .contentProcessed { error in
            guard error == nil else {
                events.yield(ServerCheck(.unavailable))
                return
            }
            connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, error in
                guard error == nil else {
                    events.yield(ServerCheck(.unavailable))
                    return
                }
                guard let data, data.count == 2, data.first == 5 else {
                    events.yield(ServerCheck(.invalidReply))
                    return
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                events.yield(ServerCheck(data.last == 0 ? .accepted : .rejected,
                                         milliseconds: Int((elapsed * 1000).rounded())))
            }
        })

        var iterator = responses.makeAsyncIterator()
        let response = await iterator.next()
        return Task.isCancelled ? nil : response
    }
}
