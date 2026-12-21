import Network
import XCTest
@testable import RIPDPI

final class DiagnosticsTests: XCTestCase {
    func testSOCKSNegotiation() async throws {
        let accepted = try await exchange(reply: [5, 0])
        XCTAssertEqual(accepted?.outcome, .accepted)
        XCTAssertNotNil(accepted?.milliseconds)
        let rejected = try await exchange(reply: [5, 255])
        XCTAssertEqual(rejected?.outcome, .rejected)
        let invalid = try await exchange(reply: [4, 0])
        XCTAssertEqual(invalid, ServerCheck(.invalidReply))
    }

    func testSilentServerAndCancellation() async throws {
        let timeout = try await exchange(reply: nil)
        XCTAssertEqual(timeout, ServerCheck(.timeout))
        let cancelled = try await exchange(reply: nil, cancel: true)
        XCTAssertNil(cancelled)
    }

    func testRejectsInvalidEndpoints() async {
        let host = await ServerCheck.run(server: "example.invalid", port: 1080)
        XCTAssertEqual(host, ServerCheck(.unavailable))
        for number in [-1, 0, 65_536] {
            let port = await ServerCheck.run(server: "127.0.0.1", port: number)
            XCTAssertEqual(port, ServerCheck(.unavailable))
        }
    }

    @MainActor
    func testReportContainsOnlyCurrentMetricsAndFixedLabels() {
        let stats = TunnelStats(receivedBytes: 99, sentBytes: 13, receivedPackets: 5, sentPackets: 1,
                                reconnects: 2, physicalFootprint: 450)
        let report = DiagnosticsView.report(link: .wifi, connected: true,
                                            check: ServerCheck(.accepted, milliseconds: 7), stats: stats)
        XCTAssertEqual(report, """
        RIPDPI
        network=wifi
        connected=true
        socks5=accepted
        handshake_ms=7
        received_bytes=99
        sent_bytes=13
        received_packets=5
        sent_packets=1
        reconnects=2
        extension_bytes=450
        """)
        let offline = DiagnosticsView.report(link: .offline, connected: false, check: nil, stats: stats)
        XCTAssertEqual(offline, "RIPDPI\nnetwork=offline\nconnected=false")
    }

    private func exchange(reply: [UInt8]?, cancel: Bool = false) async throws -> ServerCheck? {
        let ready = expectation(description: "Listening on loopback")
        let greeting = expectation(description: "SOCKS5 greeting received")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "diagnostics.loopback")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 3, maximumLength: 3) { data, _, _, error in
                XCTAssertNil(error)
                XCTAssertEqual(data, Data([5, 1, 0]))
                greeting.fulfill()
                if let reply {
                    connection.send(content: Data(reply), completion: .contentProcessed { _ in connection.cancel() })
                } else {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
                        XCTAssertNil(data)
                        connection.cancel()
                    }
                }
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let check = Task {
            await ServerCheck.run(server: "127.0.0.1", port: Int(port.rawValue),
                                  timeout: reply == nil && !cancel ? .seconds(1) : .seconds(10))
        }
        await fulfillment(of: [greeting], timeout: 5)
        if cancel { check.cancel() }
        return await check.value
    }
}
