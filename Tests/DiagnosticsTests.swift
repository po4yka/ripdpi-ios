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
        let unsupported = try await exchange(reply: [5, 2])
        XCTAssertEqual(unsupported, ServerCheck(.invalidReply))
        let invalid = try await exchange(reply: [4, 0])
        XCTAssertEqual(invalid, ServerCheck(.invalidReply))
    }

    func testSilentServerAndCancellation() async throws {
        let timeout = try await exchange(reply: nil)
        XCTAssertEqual(timeout, ServerCheck(.timeout))
        let cancelled = try await exchange(reply: nil, cancel: true)
        XCTAssertNil(cancelled)
    }

    func testEncryptedDNSChecksOnlyTheSOCKSGreeting() async throws {
        let addresses = "192.0.2.53,2001:db8::54"
        XCTAssertEqual(ServerCheck.plainResolvers(addresses), ["192.0.2.53", "2001:db8::54"])
        for method in ["https://dns.example/dns-query", "tls://dns.example", "direct+quic://dns.example"] {
            let dns = method + "|" + addresses
            XCTAssertTrue(ServerCheck.plainResolvers(dns).isEmpty)
            let result = try await exchange(reply: [5, 0], dns: dns)
            XCTAssertEqual(result?.outcome, .accepted)
            XCTAssertNil(result?.connect)
            XCTAssertNil(result?.associate)
            XCTAssertNil(result?.dns)
            XCTAssertNil(result?.dnsAttempt)
        }
    }

    func testRejectsInvalidEndpoints() async {
        let host = await ServerCheck.run(server: "example.invalid", port: 1080)
        XCTAssertEqual(host, ServerCheck(.unavailable))
        for (server, dns) in [("127.0.0.1", "https://dns.example/dns-query|192.0.2.53"),
                              ("192.0.2.53", "192.0.2.53"), ("64:ff9b::c000:235", "192.0.2.53"),
                              ("192.0.2.53", "64:ff9b::c000:235"), ("2001:db8::53", "2001:DB8:0:0::53"),
                              ("192.0.2.53", "2001:db8::1,64:ff9b::c000:235"),
                              ("192.0.2.53", "tls://dns.example|2001:db8::1,64:ff9b::c000:235"),
                              ("10.77.0.2", "direct+quic://dns.example|192.0.2.53")] {
            let result = await ServerCheck.run(server: server, port: 1080, dns: dns, includeDNS: false)
            XCTAssertEqual(result, ServerCheck(.unavailable))
        }
        for dns in ["::", "::1", "fe80::1%1", "ff02::1", "[2001:db8::53]", "dns.example",
                    "192.0.2.53,::1", "192.0.2.53,64:ff9b::c000:235"] {
            let result = await ServerCheck.run(server: "127.0.0.1", port: 1080, dns: dns, includeDNS: true)
            XCTAssertEqual(result, ServerCheck(.unavailable))
        }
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
        let unknown = DiagnosticsView.report(link: .wifi, connected: nil, check: nil, stats: stats)
        XCTAssertEqual(unknown, "RIPDPI\nnetwork=wifi\nconnected=unknown")
        let offline = DiagnosticsView.report(link: .offline, connected: false, check: nil, stats: stats)
        XCTAssertEqual(offline, "RIPDPI\nnetwork=offline\nconnected=false")
    }

    @MainActor
    func testWorkerEventsAreIndependentOfManualChecksAndRedacted() throws {
        let sample = """
        {"receivedBytes":10,"sentBytes":15,"receivedPackets":1,"sentPackets":2,"reconnects":3,
         "workerID":99887766,"dnsResolverIndex":1,"dnsSwitches":7,
         "udpFailure":{"code":2,"atMillis":1700000000000,"count":4},
         "dnsFailure":{"code":7,"atMillis":1700000000123,"count":1,"message":"secret.example"}}
        """
        let stats = try JSONDecoder().decode(TunnelStats.self, from: Data(sample.utf8))
        XCTAssertEqual(stats.lastUDPFailure?.time, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(stats.lastDNSFailure?.reason, .serverFailure)
        var check = ServerCheck(.accepted)
        check.associate = .accepted
        check.dnsAttempt = 3
        let report = DiagnosticsView.report(link: .wifi, connected: true, check: check, stats: stats)
        XCTAssertTrue(report.contains("socks5_udp=accepted"))
        XCTAssertTrue(report.contains("socks5_dns_attempt=3"))
        XCTAssertTrue(report.contains("tunnel_dns_resolver=2\ntunnel_dns_switches=7"))
        XCTAssertTrue(report.hasSuffix("tunnel_udp=relayMismatch\ntunnel_udp_failures=4\ntunnel_dns=serverFailure\ntunnel_dns_failures=1"))
        for secret in ["99887766", "1700000000", "secret.example"] { XCTAssertFalse(report.contains(secret)) }
        for status: Bool? in [nil, false] {
            XCTAssertFalse(DiagnosticsView.report(link: .wifi, connected: status, check: nil, stats: stats).contains("tunnel_"))
        }
        var invalid = stats
        for index in [Int.min, -1, 3, Int.max] {
            invalid.dnsResolverIndex = index
            let redacted = DiagnosticsView.report(link: .wifi, connected: true, check: nil, stats: invalid)
            XCTAssertFalse(redacted.contains("tunnel_dns_resolver="))
            XCTAssertFalse(redacted.contains("tunnel_dns_switches="))
        }
    }

    func testIncompleteOrUnknownWorkerEventsCannotBecomeFailures() throws {
        for fields in [
            #""workerID":0,"udpFailure":{"code":1,"atMillis":1,"count":1}"#,
            #""udpFailure":{"code":1,"atMillis":1,"count":1}"#,
            #""workerID":1,"udpFailure":{"code":6,"atMillis":1,"count":2},"dnsFailure":{"code":2,"atMillis":1,"count":4}"#,
            #""workerID":1,"udpFailure":{"code":100,"atMillis":1,"count":2},"dnsFailure":{"code":7,"count":1}"#,
            #""workerID":1,"udpFailure":{"code":1,"atMillis":1,"count":0},"dnsFailure":{"code":8,"atMillis":0,"count":1}"#
        ] {
            let sample = """
            {"receivedBytes":10,"sentBytes":15,"receivedPackets":1,"sentPackets":2,"reconnects":0,\(fields)}
            """
            let stats = try JSONDecoder().decode(TunnelStats.self, from: Data(sample.utf8))
            XCTAssertNil(stats.lastUDPFailure)
            XCTAssertNil(stats.lastDNSFailure)
            XCTAssertEqual(stats.receivedBytes, 10)
        }
    }

    func testPathChangeDiscardsTheOldResultAndLateCompletion() throws {
        var state = DiagnosticCheckState()
        state.start(includeDNS: true)
        let interrupted = try XCTUnwrap(state.request)
        state.reset()
        state.start(includeDNS: false)
        let current = try XCTUnwrap(state.request)
        state.finish(ServerCheck(.accepted), for: interrupted)
        XCTAssertEqual(state.request, current)
        XCTAssertNil(state.result)
        state.finish(ServerCheck(.rejected), for: current)
        XCTAssertEqual(state.result?.outcome, .rejected)
        XCTAssertNotNil(state.checkedAt)
        state.reset()
        XCTAssertNil(state.request)
        XCTAssertNil(state.result)
        XCTAssertNil(state.checkedAt)
    }

    @MainActor
    func testProviderCountersAndRouteReport() throws {
        let sample = """
        {"receivedBytes":10,"sentBytes":15,"receivedPackets":1,"sentPackets":2,
         "reconnects":3,"stalePackets":4,"stopFailures":5,"queueDrops":6}
        """
        let stats = try JSONDecoder().decode(TunnelStats.self, from: Data(sample.utf8))
        var check = ServerCheck(.accepted)
        check.connect = .denied
        check.associate = .accepted
        check.dns = .dnsFailure
        let report = DiagnosticsView.report(link: .cellular, connected: true, check: check, stats: stats)
        XCTAssertEqual(report, """
        RIPDPI
        network=cellular
        connected=true
        socks5=accepted
        socks5_tcp_dns=denied
        socks5_udp=accepted
        socks5_dns=dnsFailure
        received_bytes=10
        sent_bytes=15
        received_packets=1
        sent_packets=2
        reconnects=3
        queue_drops=6
        stale_packets=4
        stop_failures=5
        """)
    }

    func testDNSRouteOnLoopback() async throws {
        let result = try await dnsExchange(.success)
        XCTAssertEqual(result.outcome, .accepted)
        XCTAssertEqual(result.connect, .accepted)
        XCTAssertEqual(result.associate, .accepted)
        XCTAssertEqual(result.dns, .accepted)
        XCTAssertNil(result.dnsAttempt)
    }

    func testDNSCheckUsesTheFirstUsableUDPReplyAndReportsItsTCPResult() async throws {
        let first = try await dnsExchange(.success, backups: [.servfail])
        XCTAssertEqual(first.dnsAttempt, 1)
        XCTAssertEqual(first.dns, .accepted)
        let second = try await dnsExchange(.servfail, backups: [.tcpRefused, .success], attempts: 2)
        XCTAssertEqual(second.dnsAttempt, 2)
        XCTAssertEqual(second.connect, .denied)
        XCTAssertEqual(second.associate, .accepted)
        XCTAssertEqual(second.dns, .accepted)
        let third = try await dnsExchange(.silent, ipv6: true, ipv6DNS: true, backups: [.wrongID, .success], attempts: 3)
        XCTAssertEqual(third.dnsAttempt, 3)
        XCTAssertEqual(third.dns, .accepted)
    }

    func testDNSCheckStopsAfterAllResolversFailOrAnAssociationIsUnsafe() async throws {
        let exhausted = try await dnsExchange(.wrongPort, backups: [.servfail], attempts: 2)
        XCTAssertEqual(exhausted.dnsAttempt, 2)
        XCTAssertEqual(exhausted.dns, .dnsFailure)
        let mismatch = try await dnsExchange(.otherRelay, backups: [.success])
        XCTAssertEqual(mismatch.dnsAttempt, 1)
        XCTAssertEqual(mismatch.associate, .relayMismatch)
        XCTAssertNil(mismatch.dns)
    }

    func testCancellationDuringDNSDoesNotStartAnotherAttempt() async throws {
        let cancelled = try await dnsSequence([.silent, .success], attempts: 1, cancel: true)
        XCTAssertNil(cancelled)
    }

    func testIPv6ProxyUsesMatchingUDPRelayAndKeepsIPv4DNSDestination() async throws {
        let result = try await dnsExchange(.success, ipv6: true)
        XCTAssertEqual(result.connect, .accepted)
        XCTAssertEqual(result.associate, .accepted)
        XCTAssertEqual(result.dns, .accepted)
        for mode in [RouteReply.otherRelay, .invalidIPv6Alias] {
            let mismatch = try await dnsExchange(mode, ipv6: true)
            XCTAssertEqual(mismatch.associate, .relayMismatch)
            XCTAssertNil(mismatch.dns)
        }
    }

    func testIPv6ResolverThroughBothProxyFamilies() async throws {
        for ipv6 in [false, true] {
            let result = try await dnsExchange(.expandedUnspecified, ipv6: ipv6, ipv6DNS: true)
            XCTAssertEqual(result.outcome, .accepted)
            XCTAssertEqual(result.connect, .accepted)
            XCTAssertEqual(result.associate, .accepted)
            XCTAssertEqual(result.dns, .accepted)
        }
    }

    func testIPv6ResolverRejectsUnrelatedAndMalformedAnswers() async throws {
        for mode in [RouteReply.wrongResolver, .wrongPort, .wrongFamily, .wrongID, .truncatedRecord,
                     .cyclicPointer, .servfail] {
            let result = try await dnsExchange(mode, ipv6: true, ipv6DNS: true)
            XCTAssertEqual(result.associate, .accepted)
            XCTAssertEqual(result.dns, mode == .servfail ? .dnsFailure : .invalidReply, "\(mode)")
        }
    }

    func testUDPRemainsIndependentOfTCPRefusal() async throws {
        let result = try await dnsExchange(.tcpRefused)
        XCTAssertEqual(result.connect, .denied)
        XCTAssertEqual(result.associate, .accepted)
        XCTAssertEqual(result.dns, .accepted)
    }

    func testExpandedUnspecifiedRelayAndCompressedSOANames() async throws {
        let result = try await dnsExchange(.expandedUnspecified)
        XCTAssertEqual(result.associate, .accepted)
        XCTAssertEqual(result.dns, .accepted)
    }

    func testControlMustRemainOpenAndSilentUntilDNSAnswer() async throws {
        for mode in [RouteReply.closedControl, .unexpectedControl] {
            let result = try await dnsExchange(mode)
            XCTAssertEqual(result.associate, .accepted)
            XCTAssertTrue(result.dns == .invalidReply || result.dns == .unavailable, "\(mode): \(result)")
        }
    }

    func testDeniedOrOffRouteUDPStopsBeforeDNS() async throws {
        for mode in [RouteReply.udpDenied, .otherRelay] {
            let result = try await dnsExchange(mode)
            XCTAssertEqual(result.connect, .accepted)
            XCTAssertEqual(result.associate, mode == .udpDenied ? .denied : .relayMismatch)
            XCTAssertNil(result.dns)
        }
    }

    func testRejectsUnrelatedOrMalformedDNSAnswers() async throws {
        for mode in [RouteReply.wrongResolver, .wrongID, .truncatedAnswer, .truncatedRecord, .servfail,
                     .wrongAnswerCount, .overlongLabel, .cyclicPointer, .extraSOAByte] {
            let result = try await dnsExchange(mode)
            XCTAssertEqual(result.associate, .accepted)
            XCTAssertEqual(result.dns, mode == .servfail ? .dnsFailure : .invalidReply, "\(mode)")
        }
    }

    private enum RouteReply {
        case success, tcpRefused, udpDenied, otherRelay, invalidIPv6Alias, wrongResolver, wrongID, truncatedAnswer, truncatedRecord, servfail
        case expandedUnspecified, closedControl, unexpectedControl, wrongAnswerCount, overlongLabel, cyclicPointer, extraSOAByte
        case wrongPort, wrongFamily, silent
    }

    private func dnsExchange(_ mode: RouteReply, ipv6: Bool = false, ipv6DNS: Bool = false,
                             backups: [RouteReply] = [], attempts: Int = 1) async throws -> ServerCheck {
        let result = try await dnsSequence([mode] + backups, attempts: attempts, ipv6: ipv6, ipv6DNS: ipv6DNS)
        return try XCTUnwrap(result)
    }

    private func dnsSequence(_ modes: [RouteReply], attempts: Int, ipv6: Bool = false, ipv6DNS: Bool = false,
                             cancel: Bool = false) async throws -> ServerCheck? {
        let queue = DispatchQueue(label: "diagnostics.dns")
        let local = NWEndpoint.hostPort(host: ipv6 ? .ipv6(.loopback) : .ipv4(.loopback), port: .any)
        let tcp = NWParameters.tcp
        tcp.requiredLocalEndpoint = local
        let udp = NWParameters.udp
        udp.requiredLocalEndpoint = local
        let control = try NWListener(using: tcp)
        let relay = try NWListener(using: udp)
        defer { control.cancel(); relay.cancel() }
        let ready = expectation(description: "SOCKS5 and UDP relay ready")
        ready.expectedFulfillmentCount = 2
        let commands = expectation(description: "CONNECT and ASSOCIATE received")
        commands.expectedFulfillmentCount = attempts * 2
        let waiting = cancel ? expectation(description: "First UDP request received") : nil
        let v4 = ("192.0.2.53", Data([1, 192, 0, 2, 53, 0, 53]))
        let v6 = ("2001:DB8:0:0::53", Data([4, 0x20, 0x01, 0x0d, 0xb8]) + Data(count: 11) + Data([0x53, 0, 53]))
        let resolvers = [ipv6DNS ? v6 : v4, ipv6DNS ? v4 : v6,
                         ("192.0.2.54", Data([1, 192, 0, 2, 54, 0, 53]))].prefix(modes.count)
        final class SequenceState {
            var control = 0
            var queries = 0
        }
        let state = SequenceState()
        for listener in [control, relay] {
            listener.stateUpdateHandler = { state in
                if case .ready = state { ready.fulfill() }
                if case let .failed(error) = state { XCTFail("Listener failed: \(error)") }
            }
        }

        relay.newConnectionHandler = { connection in
            let index = state.queries
            guard index < attempts else { connection.cancel(); return XCTFail("Unexpected DNS query") }
            state.queries += 1
            let envelope = Data([0, 0, 0]) + resolvers[index].1
            let mode = modes[index]
            connection.start(queue: queue)
            connection.receiveMessage { data, _, _, error in
                XCTAssertNil(error)
                guard let data, data.count == envelope.count + 17 else { return XCTFail("Invalid DNS datagram") }
                XCTAssertEqual(data.prefix(envelope.count), envelope)
                XCTAssertEqual(data.suffix(15), Data([1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 6, 0, 1]))
                if mode == .silent {
                    waiting?.fulfill()
                    connection.cancel()
                    return
                }
                var response = data
                response[envelope.count + 2] = 0x81
                response[envelope.count + 3] = mode == .servfail ? 0x82 : 0x80
                response[envelope.count + 7] = mode == .wrongAnswerCount ? 2 : 1
                if mode == .wrongID { response[envelope.count] ^= 1 }
                if mode == .wrongResolver { response[envelope.count - 3] ^= 1 }
                if mode == .wrongPort { response[envelope.count - 1] ^= 1 }
                if mode == .wrongFamily { response[3] = 1 }
                if mode != .truncatedAnswer {
                    // MNAME starts at DNS offset 29. RNAME may refer to that prior name.
                    let names: [UInt8]
                    switch mode {
                    case .expandedUnspecified: names = [1, 97, 0, 0xC0, 29]
                    case .overlongLabel: names = [63, 0]
                    case .cyclicPointer: names = [0xC0, 29, 0]
                    case .extraSOAByte: names = [0, 0, 0]
                    default: names = [0, 0]
                    }
                    response += Data([0xC0, 12, 0, 6, 0, 1, 0, 0, 0, 30, 0, UInt8(names.count + 20)])
                    response += Data(names) + Data(repeating: 0, count: mode == .truncatedRecord ? 19 : 20)
                }
                let answer = response
                let delay = mode == .closedControl || mode == .unexpectedControl ? 100 : 0
                queue.asyncAfter(deadline: .now() + .milliseconds(delay)) {
                    connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }

        control.newConnectionHandler = { connection in
            let index = state.control / 2
            guard index < attempts else { connection.cancel(); return XCTFail("Unexpected SOCKS connection") }
            state.control += 1
            let resolver = resolvers[index].1
            let mode = modes[index]
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 3, maximumLength: 3) { bytes, _, _, _ in
                XCTAssertEqual(bytes, Data([5, 1, 0]))
                connection.send(content: Data([5, 0]), completion: .contentProcessed { error in
                    XCTAssertNil(error)
                })
                connection.receive(minimumIncompleteLength: 3, maximumLength: 3) { request, _, _, _ in
                    guard let request, request.count == 3, let port = relay.port?.rawValue else {
                        return XCTFail("Missing SOCKS request or relay")
                    }
                    let destination: Data
                    let reply: Data
                    if request[1] == 1 {
                        XCTAssertEqual(request, Data([5, 1, 0]))
                        destination = resolver
                        reply = Data([5, mode == .tcpRefused ? 5 : 0, 0, 1, 0, 0, 0, 0, 0, 0])
                    } else {
                        XCTAssertEqual(request, Data([5, 3, 0]))
                        destination = ipv6 ? Data([4]) + Data(count: 18) : Data([1]) + Data(count: 6)
                        var address = mode == .otherRelay ? Data([1, 127, 0, 0, 2]) : Data([1, 0, 0, 0, 0])
                        if ipv6 {
                            address = Data([4]) + Data(count: 15) + Data([mode == .otherRelay ? 2 : 1])
                        }
                        if mode == .expandedUnspecified || mode == .invalidIPv6Alias {
                            let host = Data((mode == .invalidIPv6Alias ? "0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.1" : "0:0:0:0:0:0:0:0").utf8)
                            address = Data([3, UInt8(host.count)]) + host
                        }
                        var association = Data([5, mode == .udpDenied ? 7 : 0, 0]) + address
                        association += Data([UInt8(port >> 8), UInt8(port & 0xff)])
                        if mode == .unexpectedControl { association.append(1) }
                        reply = association
                    }
                    connection.receive(minimumIncompleteLength: destination.count,
                                       maximumLength: destination.count) { bytes, _, _, _ in
                        XCTAssertEqual(bytes, destination)
                        commands.fulfill()
                        connection.send(content: reply, completion: .contentProcessed { _ in
                            if request[1] == 3 && mode == .closedControl {
                                connection.cancel()
                                return
                            }
                            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                                connection.cancel()
                            }
                        })
                    }
                }
            }
        }
        relay.start(queue: queue)
        control.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(control.port)
        let check = Task {
            await ServerCheck.run(server: ipv6 ? "::1" : "127.0.0.1", port: Int(port.rawValue),
                                  dns: resolvers.map { $0.0 }.joined(separator: ","), includeDNS: true,
                                  timeout: modes.contains(.silent) && !cancel ? .seconds(1) : .seconds(6))
        }
        if let waiting {
            await fulfillment(of: [waiting], timeout: 5)
            check.cancel()
        }
        let result = await check.value
        await fulfillment(of: [commands], timeout: 5)
        return result
    }

    private func exchange(reply: [UInt8]?, cancel: Bool = false, dns: String? = nil) async throws -> ServerCheck? {
        let ready = expectation(description: "Listening on loopback")
        let greeting = expectation(description: "SOCKS5 greeting received")
        let closed = dns == nil ? nil : expectation(description: "Closed without sending a proxy command")
        let parameters = NWParameters.tcp
        let host: NWEndpoint.Host = dns == nil ? .ipv4(.loopback) : .ipv6(.loopback)
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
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
                if let reply, let closed {
                    connection.send(content: Data(reply), completion: .contentProcessed { error in
                        XCTAssertNil(error)
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
                            XCTAssertTrue(data?.isEmpty ?? true, "Unexpected command after the greeting")
                            connection.cancel()
                            closed.fulfill()
                        }
                    })
                } else if let reply {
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
            await ServerCheck.run(server: dns == nil ? "127.0.0.1" : "::1", port: Int(port.rawValue),
                                  dns: dns, includeDNS: dns != nil,
                                  timeout: reply == nil && !cancel ? .seconds(1) : .seconds(10))
        }
        await fulfillment(of: [greeting], timeout: 5)
        if cancel { check.cancel() }
        if let closed { await fulfillment(of: [closed], timeout: 5) }
        return await check.value
    }
}
