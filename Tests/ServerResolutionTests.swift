import NetworkExtension
import XCTest
@testable import RIPDPI

final class ServerResolutionTests: XCTestCase {
    private func expect(_ failure: ServerResolution.Failure, _ operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected a resolution error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ServerResolution.Failure, failure, file: file, line: line)
        }
    }

    func testSystemResolverWithLocalhostAndNumericInput() async throws {
        let resolver = ServerResolution()
        await expect(.unsafeAddress) { _ = try await resolver.resolve(server: "localhost") }
        let route = try await resolver.resolve(server: "192.0.2.10")
        XCTAssertEqual(route.address, "192.0.2.10")
        XCTAssertEqual(route.prefixLength, 32)
        XCTAssertEqual(route.ipv4Route?.destinationAddress, route.address)
        XCTAssertEqual(route.ipv4Route?.destinationSubnetMask, "255.255.255.255")
        XCTAssertNil(route.ipv6Route)
    }

    func testRejectsInvalidInputBeforeSystemLookup() async {
        let resolver = ServerResolution { _ in
            XCTFail("Invalid input reached the resolver")
            return []
        }
        for input in ["", " ", "example.org ", "user:pass@example.org", "https://example.org/path",
                      "example.org?q=1", "socks5://192.0.2.1", "example.org:443", "a.b\0.example",
                      "example..org", ".example.org", "bad-.example", "_invalid.example", "пример.рф",
                      "1.2.3.4.", "012.0.0.1", "0x7f.0.0.0x1", "127.1", "2130706433", "1.2.3.256",
                      "fe80::1%en0", "2001:db8::1%4", "64:ff9b::192.00.2.1", "192.0.002.001",
                      "[2001:db8::1]", String(repeating: "a", count: 64) + ".example"] {
            await expect(.invalidServer) { _ = try await resolver.resolve(server: input) }
        }
        for dns in ["resolver.example", "127.0.0.1", "fd77::1", "0.0.0.0", "fe80::8"] {
            await expect(.invalidDNS) { _ = try await resolver.resolve(server: "proxy.example", dns: dns) }
        }
    }

    func testTunnelSubnetsLoopbackAndResolverAliasesNeverGetAnExclusion() async {
        let resolver = ServerResolution { _ in
            XCTFail("Unsafe literal reached the resolver")
            return []
        }
        for input in ["0.0.0.0", "0.0.0.1", "127.0.0.2", "169.254.9.1", "224.1.1.1", "255.255.255.255",
                      "10.77.0.1", "10.77.0.200", "::", "::1", "fe80::1", "ff02::1", "fd77::1", "fd77::1234",
                      "::ffff:192.0.2.9", "::192.0.2.9", "64:ff9b::a4d:1", "64:ff9b::7f00:1",
                      "64:ff9b::c000:209", "192.0.2.9"] {
            await expect(.unsafeAddress) { _ = try await resolver.resolve(server: input, dns: "192.0.2.9") }
        }
        await expect(.unsafeAddress) {
            _ = try await resolver.resolve(server: "2001:DB8::5", dns: "2001:db8:0:0:0:0:0:5")
        }
    }

    func testIPv6ResolverBlocksBothSpellingsAndNAT64Aliases() async throws {
        let resolver = ServerResolution { _ in
            ["2001:DB8:0:0::53", "192.0.2.53", "64:ff9b::c000:235", "192.0.2.8"]
        }
        let native = try await resolver.routes(server: "proxy.example", dns: "2001:db8::53")
        XCTAssertEqual(native.map(\.address), ["192.0.2.53", "64:ff9b::c000:235", "192.0.2.8"])
        let translated = try await resolver.routes(server: "proxy.example", dns: "64:ff9b::192.0.2.53")
        XCTAssertEqual(translated.map(\.address), ["2001:db8::53", "192.0.2.8"])
    }

    func testAllResolversStayInsideTheTunnelAcrossFamiliesAndAliases() async throws {
        let dns = "192.0.2.53, 2001:DB8::54,64:ff9b::c000:237"
        let resolver = ServerResolution { _ in
            ["2001:db8::54", "64:ff9b::c000:235", "192.0.2.55", "192.0.2.8", "2001:db8::8"]
        }
        let routes = try await resolver.routes(server: "relay.example", dns: dns)
        XCTAssertEqual(routes.map(\.address), ["192.0.2.8", "2001:db8::8"])
        let legacy = ServerResolution { _ in ["10.77.0.2", "192.0.2.7"] }
        let eligible = try await legacy.routes(server: "relay.example", dns: "192.0.2.53,10.77.0.2")
        XCTAssertEqual(eligible.map(\.address), ["192.0.2.7"])
        let literal = ServerResolution { _ in
            XCTFail("Unsafe lookup")
            return []
        }
        await expect(.unsafeAddress) { _ = try await literal.resolve(server: "192.0.2.55", dns: dns) }
        for invalid in ["192.0.2.53,", "192.0.2.53,64:ff9b::c000:235", "192.0.2.53,fd77::9"] {
            await expect(.invalidDNS) { _ = try await literal.resolve(server: "relay.example", dns: invalid) }
        }
    }

    func testEncryptedDNSBlocksBootstrapAndGatewayAliasesBeforeLookupOrRouteSelection() async throws {
        let dns = "https://dns.example/dns-query|192.0.2.53,2001:db8::54"
        let blocked = ["192.0.2.53", "64:ff9b::c000:235", "2001:DB8:0:0::54", "10.77.0.2", "64:ff9b::a4d:2"]
        let resolver = ServerResolution { host in
            XCTAssertEqual(host, "relay.example")
            return blocked + ["2001:db8::9", "192.0.2.9"]
        }
        let routes = try await resolver.routes(server: "relay.example", dns: dns)
        XCTAssertEqual(routes.map(\.address), ["2001:db8::9", "192.0.2.9"])
        let literal = ServerResolution { _ in
            XCTFail("Invalid server or DNS reached the resolver")
            return []
        }
        for address in blocked {
            await expect(.unsafeAddress) { _ = try await literal.resolve(server: address, dns: dns) }
        }
        for invalid in ["tls://dns.example|10.77.0.2", "direct+quic://dns.example|", "http://dns.example|192.0.2.53"] {
            await expect(.invalidDNS) { _ = try await literal.resolve(server: "relay.example", dns: invalid) }
        }
    }

    func testMixedAnswersKeepBothFamiliesAndSkipTheResolver() async throws {
        let resolver = ServerResolution { _ in ["2001:db8::5", "192.0.2.53", "10.77.0.99", "192.0.2.6"] }
        let results = try await resolver.routes(server: "relay.example.", dns: "192.0.2.53")
        XCTAssertEqual(results.map(\.address), ["2001:db8::5", "192.0.2.6"])
        let v6 = ServerResolution { _ in ["2001:db8::5", "2001:DB8:0:0::5", "64:ff9b::c000:235"] }
        let routes = try await v6.routes(server: "relay.example", dns: "192.0.2.53")
        XCTAssertEqual(routes.map(\.address), ["2001:db8::5"])
        await v6.networkChanged()
        await expect(.networkChanged) { try await v6.validate(routes[0]) }
    }

    func testOnlySelectedAddressGetsAHostRouteAndRetrySkipsDuplicates() async throws {
        let resolver = ServerResolution { _ in
            ["bad", "::1", "fd77::1", "192.0.2.9", "64:ff9b::c000:209", "2001:db8::7", "2001:DB8::7", "192.0.2.8"]
        }
        let first = try await resolver.resolve(server: "proxy.example.", dns: "192.0.2.9")
        XCTAssertEqual(first.address, "2001:db8::7")
        XCTAssertEqual(first.prefixLength, 128)
        XCTAssertNil(first.ipv4Route)
        XCTAssertEqual(first.ipv6Route?.destinationAddress, first.address)
        XCTAssertEqual(first.ipv6Route?.destinationNetworkPrefixLength, 128)
        let second = try await resolver.resolve(server: "proxy.example.", dns: "192.0.2.9", excluding: [first.address])
        XCTAssertEqual(second.address, "192.0.2.8")
        try await resolver.validate(second)
        await expect(.networkChanged) { try await resolver.validate(first) }
    }

    func testPreservesSynthesizedAddressAndNeverCachesAnAnswer() async throws {
        actor Answers {
            var values = [["64:ff9b::c000:201"], ["2001:db8::7"], []]
            func next() -> [String] { values.removeFirst() }
        }
        let answers = Answers()
        let resolver = ServerResolution { _ in await answers.next() }
        let first = try await resolver.resolve(server: "proxy.example")
        XCTAssertEqual(first.ipv6Route?.destinationAddress, "64:ff9b::c000:201")
        await resolver.networkChanged()
        await expect(.networkChanged) { try await resolver.validate(first) }
        let second = try await resolver.resolve(server: "proxy.example")
        XCTAssertEqual(second.address, "2001:db8::7")
        await expect(.unavailable) { _ = try await resolver.resolve(server: "proxy.example") }
        await expect(.networkChanged) { try await resolver.validate(second) }
    }

    func testNetworkChangeWhileLookupIsInFlightInvalidatesTheResponse() async {
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let (answers, reply) = AsyncStream.makeStream(of: [String].self)
        let resolver = ServerResolution { _ in
            signal.yield()
            signal.finish()
            for await values in answers { return values }
            return []
        }
        let task = Task { try await resolver.resolve(server: "proxy.example") }
        for await _ in started { break }
        await resolver.networkChanged()
        reply.yield(["192.0.2.8"])
        reply.finish()
        await expect(.networkChanged) { _ = try await task.value }
    }

    func testCancelledLookupDoesNotProduceARoute() async {
        let resolver = ServerResolution { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return ["192.0.2.8"]
        }
        let task = Task { try await resolver.resolve(server: "proxy.example") }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
