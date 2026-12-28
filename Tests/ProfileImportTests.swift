import NetworkExtension
import XCTest
@testable import RIPDPI

final class ProfileImportTests: XCTestCase {
    private let dns = "192.0.2.53"
    private let endpoint = "192.0.2.10:1080"
    private var link: String { "socks5://" + endpoint }

    private struct Example: Decodable {
        let id: String
        let input: String
        let schemaVersion: Int
        let required: Set<ProfileCapabilities.Feature>
        let available: Set<ProfileCapabilities.Feature>
        let reason: String?
    }

    func testCapabilityContract() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "profile-capabilities", withExtension: "json"))
        let examples = try JSONDecoder().decode([Example].self, from: Data(contentsOf: url))
        XCTAssertFalse(examples.isEmpty)
        for example in examples {
            let capabilities: ProfileCapabilities
            do {
                let profiles = try parse(example.input)
                capabilities = try XCTUnwrap(profiles.first).capabilities
            } catch let reason as ProfileImportError {
                capabilities = ProfileCapabilities(reason: reason)
            }
            XCTAssertEqual(capabilities.schemaVersion, example.schemaVersion, example.id)
            XCTAssertEqual(capabilities.reason?.rawValue, example.reason, example.id)
            XCTAssertEqual(capabilities.required, example.required, example.id)
            XCTAssertEqual(capabilities.available, example.available, example.id)
        }
    }

    func testInvalidSavedProfileNeverAdvertisesFullSupport() {
        var profile = Profile(name: "Test", server: "192.0.2.10", port: 1080, dns: dns)
        profile.revision = 0
        XCTAssertEqual(profile.capabilities.reason, .unsupportedField)
        profile.revision = 1
        profile.origin = .subscription
        XCTAssertEqual(profile.capabilities.reason, .unsupportedField)
        profile.origin = .manual
        profile.secretReference = UUID()
        XCTAssertEqual(profile.capabilities.reason, .credentials)
        profile.secretReference = nil
        profile.dns = profile.server
        XCTAssertEqual(profile.capabilities.reason, .invalidDNS)
        XCTAssertTrue(profile.capabilities.available.isEmpty)
    }

    func testHTTPSNeedsNoResolverAndNeverExposesCredentialsInPreview() throws {
        let data = Data(" https://feed.example/private/file?token=hidden\n".utf8)
        let address = try XCTUnwrap(ProfileImport.subscriptionURL(data))
        guard case .subscription(let parsed) = try ProfileImport.parse(data, dns: "") else { return XCTFail() }
        XCTAssertEqual(parsed, address)
        XCTAssertEqual(ProfileImport.displayHost(parsed), "feed.example")
        XCTAssertEqual(parsed.query, "token=hidden")
        for input in ["http://example.org", "https://example.org#frag", "https://name:token@example.org",
                      "https://%65xample.org", "https://example.org:", "https://example.org:0",
                      "https://example.org:65536", "https://example.org:9999999999999999999999/feed",
                      "https://[2001:db8::1]:9999999999999999999999/feed", "https://example.org\n" + link] {
            XCTAssertThrowsError(try ProfileImport.subscriptionURL(Data(input.utf8)))
        }
        XCTAssertNil(try ProfileImport.subscriptionURL(Data(link.utf8)))
        XCTAssertEqual(try SubscriptionFeed.address("https://[2001:db8::1]:8443/feed").port, 8443)
        XCTAssertEqual(try SubscriptionFeed.address("https://[2001:db8::1]/feed").path, "/feed")
    }

    func testManualPlainBase64AndSubscriptionInputsAgree() async throws {
        let source = UUID()
        let text = link + "#Paris%20%26%20Rome"
        let plain = try XCTUnwrap(parse(text).first)
        let encoded = Data(text.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let outbound = #"{"outbounds":[{"type":"socks","server":"192.0.2.10","server_port":1080,"tag":"Paris & Rome"}]}"#
        var manual = Profile(name: " Paris & Rome ", server: "192.0.2.10", port: 1080, dns: dns)
        manual = try ProfileImport.validate(manual)
        let remote = try await SubscriptionFeed().parse(Data(text.utf8), source: source, dns: dns).profiles
        for item in [plain, try XCTUnwrap(parse(encoded).first), try XCTUnwrap(parse(outbound).first),
                     try XCTUnwrap(remote.first)] {
            XCTAssertEqual(item.endpoint, endpoint)
            XCTAssertEqual(item.name, manual.name)
            XCTAssertEqual(item.dns, dns)
            XCTAssertEqual(item.capabilities, manual.capabilities)
        }
        XCTAssertEqual(plain.origin, .imported)
        XCTAssertEqual(manual.origin, .manual)
        XCTAssertEqual(remote.first?.origin, .subscription)
    }

    func testServerNamesAreCanonicalAcrossManualTextJSONAndSubscriptions() async throws {
        let host = "ReLay.Example."
        let uri = "socks5://\(host):1080"
        let expected = "relay.example:1080"
        let outbound = #"{"outbounds":[{"type":"socks","server":"\#(host)","server_port":1080}]}"#
        let manual = try ProfileImport.validate(Profile(name: "Manual", server: host, port: 1080, dns: dns))
        let source = UUID()
        let feed = SubscriptionFeed()
        let original = try await feed.parse(Data(uri.utf8), source: source, dns: dns)
        let updated = try await feed.parse(Data("socks5://relay.example:1080".utf8), source: source,
                                           dns: dns, previous: original.profiles)
        XCTAssertEqual(original.profiles, updated.profiles)
        for profile in [manual, try XCTUnwrap(parse(uri).first), try XCTUnwrap(parse(outbound).first),
                        try XCTUnwrap(original.profiles.first)] {
            XCTAssertEqual(profile.endpoint, expected)
            XCTAssertNil(profile.capabilities.reason)
            XCTAssertTrue(profile.capabilities.required.contains(.serverName))
            XCTAssertTrue(profile.capabilities.available.contains(.serverName))
        }
        XCTAssertThrowsError(try parse(uri + "\nsocks5://relay.example:1080")) {
            XCTAssertEqual($0 as? ProfileImportError, .duplicateEndpoint)
        }
    }

    func testIPv6ServerIdentityAcrossManualJSONLinksAndSubscriptionRefresh() async throws {
        let raw = "2001:0DB8:0000:0000:0000:0000:0000:0005"
        let expected = "[2001:db8::5]:1080"
        let uri = "socks5://[\(raw)]:1080"
        let outbound = #"{"outbounds":[{"type":"socks","server":"\#(raw)","server_port":1080}]}"#
        let manual = try ProfileImport.validate(Profile(name: "Manual", server: raw, port: 1080, dns: dns))
        let feed = SubscriptionFeed()
        let source = UUID()
        let original = try await feed.parse(Data(uri.utf8).base64EncodedData(), source: source, dns: dns)
        let refreshed = try await feed.parse(Data("socks5://\(expected)".utf8), source: source, dns: dns,
                                             previous: original.profiles)
        XCTAssertEqual(original.profiles, refreshed.profiles)
        for item in [manual, try XCTUnwrap(parse(uri).first), try XCTUnwrap(parse(outbound).first),
                     try XCTUnwrap(original.profiles.first)] {
            XCTAssertEqual(item.server, "2001:db8::5")
            XCTAssertEqual(item.endpoint, expected)
            XCTAssertEqual(try item.validatedProtocol().serverAddress, item.server)
            XCTAssertTrue(item.capabilities.required.contains(.ipv6Server))
            XCTAssertTrue(item.capabilities.available.contains(.ipv6Server))
            XCTAssertFalse(item.capabilities.required.contains(.serverName))
        }
        XCTAssertThrowsError(try parse(uri + "\nsocks5://" + expected)) {
            XCTAssertEqual($0 as? ProfileImportError, .duplicateEndpoint)
        }
    }

    func testIPv6ResolverIdentityAcrossManualImportAndSubscriptionRefresh() throws {
        let raw = "2001:0DB8:0000:0000:0000:0000:0000:0053"
        let expected = "2001:db8::53"
        let manual = try ProfileImport.validate(Profile(name: "Manual", server: "relay.example", port: 1080, dns: raw))
        XCTAssertEqual(manual.dns, expected)
        let outbound = #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1080}]}"#
        XCTAssertEqual(try parse(outbound, resolver: raw).first?.dns, expected)
        let source = UUID()
        let links = Data((link + "\nsocks5://[2001:db8::5]:1080").utf8)
        let initial = try ProfileImport.batch(links, dns: raw, source: source).profiles
        XCTAssertEqual(initial.map(\.dns), [expected, expected])
        let same = try ProfileImport.batch(links, dns: "2001:DB8::53", source: source, previous: initial).profiles
        XCTAssertEqual(same, initial)
        let changed = try ProfileImport.batch(links, dns: dns, source: source, previous: same).profiles
        XCTAssertEqual(changed.map(\.id), initial.map(\.id))
        XCTAssertEqual(changed.map(\.revision), initial.map { $0.revision + 1 })
    }

    func testEncryptedDNSFieldsAndImportKeepRouteAndAddressPriority() throws {
        let addresses = "2001:db8::53,192.0.2.53"
        let outbound = #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1080}]}"#
        for (endpoint, mode) in [("https://dns.example/dns-query", DNSInput.Mode.doh),
                                 ("tls://dns.example", .dot), ("direct+quic://dns.example", .doq)] {
            let expected = endpoint + "|" + addresses
            var fields = DNSInput()
            fields.mode = mode
            fields.host = " DNS.EXAMPLE. "
            fields.addresses = "2001:0DB8::53, 192.0.2.53"
            let input = try fields.value(trojan: false)
            let saved = try ProfileImport.validate(Profile(name: "East", server: "proxy.example", port: 1080, dns: input))
            XCTAssertEqual(saved.dns, expected)
            XCTAssertEqual(try DNSInput(saved.dns).value(), expected)
            XCTAssertTrue(Profile.displayDNS(saved.dns).contains(mode.rawValue))
            XCTAssertEqual(try parse(outbound, resolver: input).first?.dns, expected)
            let batch = try ProfileImport.batch(Data(link.utf8), dns: input)
            XCTAssertEqual(batch.profiles.first?.dns, expected)
            XCTAssertEqual(ImportReview.batch(batch).requiresDirectDNSConsent, mode == .doq)
            XCTAssertEqual(ImportReview.save(saved, replacing: nil).requiresDirectDNSConsent, mode == .doq)
        }
    }

    func testDNSInputRejectsEmbeddedRoutesAndMixedTransportDowngrades() throws {
        var fields = DNSInput()
        fields.addresses = "direct+quic://dns.example|192.0.2.53"
        XCTAssertThrowsError(try fields.value())
        fields.addresses = dns
        fields.mode = .doh
        for host in ["", "https://dns.example", "dns.example/path", "dns.example:443", "user@dns.example",
                     "dns.example?token=x", "192.0.2.53", "dns.example|192.0.2.1"] {
            fields.host = host
            XCTAssertThrowsError(try fields.value()) { XCTAssertEqual($0 as? ProfileImportError, .invalidDNSName) }
        }
        let trojan = "trojan://secret@relay.example:443"
        let mixed = Data((link + "\n" + trojan).utf8)
        for endpoint in ["https://dns.example/dns-query", "tls://dns.example"] {
            let proxied = endpoint + "|" + dns
            let direct = "direct+" + proxied
            for value in [proxied, direct] {
                XCTAssertThrowsError(try ProfileImport.batch(mixed, dns: value)) {
                    XCTAssertEqual($0 as? ProfileImportError, .dnsRoute)
                }
            }
            let batch = try ProfileImport.batch(Data(trojan.utf8), dns: direct)
            XCTAssertTrue(ImportReview.batch(batch).requiresDirectDNSConsent)
            XCTAssertEqual(try DNSInput(proxied).value(trojan: true), direct)
            XCTAssertEqual(try DNSInput(direct).value(), direct)
            XCTAssertEqual(try DNSInput(direct).value(trojan: false), proxied)
        }
        XCTAssertThrowsError(try parse(link, resolver: "tls://dns.example|192.0.2.53,64:ff9b::c000:20a"))
    }

    func testResolverListPreservesPriorityAcrossManualEntryAndImport() throws {
        let input = "2001:DB8::53, 192.0.2.53 ,2001:db8::54"
        let expected = "2001:db8::53,192.0.2.53,2001:db8::54"
        let manual = try ProfileImport.validate(Profile(name: "Manual", server: "proxy.example", port: 1080, dns: input))
        XCTAssertEqual(manual.dns, expected)
        XCTAssertEqual(Profile.displayDNS(manual.dns), "2001:db8::53, 192.0.2.53, 2001:db8::54")
        let outbound = #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1080}]}"#
        XCTAssertEqual(try parse(outbound, resolver: input).first?.dns, expected)
        let source = UUID()
        let data = Data(link.utf8)
        let saved = try ProfileImport.batch(data, dns: input, source: source).profiles
        let same = try ProfileImport.batch(data, dns: expected, source: source, previous: saved).profiles
        XCTAssertEqual(saved, same)
        let ordered = "192.0.2.53,2001:db8::53,2001:db8::54"
        let changed = try ProfileImport.batch(data, dns: ordered, source: source, previous: same).profiles
        XCTAssertEqual(changed.map(\.id), saved.map(\.id))
        XCTAssertEqual(changed.map(\.dns), [ordered])
        XCTAssertEqual(changed.map(\.revision), saved.map { $0.revision + 1 })
    }

    func testInvalidFallbackRejectsEntireImport() {
        let mixed = link + "\nsocks5://192.0.2.8:1080"
        for resolvers in ["192.0.2.53,192.0.2.8", "192.0.2.53,64:ff9b::c000:208",
                          "2001:db8::53,2001:0DB8::53", "192.0.2.53,64:ff9b::c000:235",
                          "192.0.2.53,,192.0.2.54", "192.0.2.53,127.0.0.1",
                          "192.0.2.53,192.0.2.54,192.0.2.55,192.0.2.56"] {
            XCTAssertThrowsError(try parse(mixed, resolver: resolvers), resolvers) {
                XCTAssertEqual($0 as? ProfileImportError, .invalidDNS)
            }
        }
    }

    func testIPv6RejectsAmbiguousLinksUnsafeAddressesAndResolverCollisions() {
        for endpoint in ["2001:db8::5:1080", "[2001:db8::5]1080", "[2001:db8::5]:1080:10",
                         "[2001:db8::5]:01080", "[2001:db8::5]:65536", "[2001:db8::5]:0",
                         "[192.0.2.10]:1080", "[relay.example]:1080", "[2001:db8::5%25en0]:1080"] {
            XCTAssertThrowsError(try parse(link + "\nsocks5://" + endpoint), endpoint)
            XCTAssertThrowsError(try parse("trojan://private@" + endpoint + "?sni=edge.example"), endpoint)
        }
        for address in ["::", "::1", "fe80::1", "ff02::1", "fd77::7", "::ffff:192.0.2.1",
                        "2001:db8::5%en0", "2001:db8::1::2"] {
            let profile = Profile(name: "Invalid", server: address, port: 1080, dns: dns)
            XCTAssertThrowsError(try ProfileImport.validate(profile), address)
            XCTAssertThrowsError(try parse("socks5://[\(address)]:1080"), address)
        }
        for (server, resolver) in [("[64:ff9b::c000:235]", dns), ("192.0.2.53", "64:ff9b::c000:235"),
                                   ("[2001:db8::5]", "2001:0DB8:0:0::5")] {
            XCTAssertThrowsError(try parse("socks5://\(server):1080", resolver: resolver)) {
                XCTAssertEqual($0 as? ProfileImportError, .invalidDNS)
            }
        }
    }

    func testTrojanIPv6NeedsAnExplicitTLSIdentityAndPreservesItAcrossRefresh() throws {
        let uri = "trojan://private@[2001:DB8::5]:443"
        XCTAssertThrowsError(try parse(uri)) {
            XCTAssertEqual($0 as? ProfileImportError, .missingTLSName)
            XCTAssertFalse($0.localizedDescription.contains("private"))
        }
        let source = UUID()
        let links = link + "\n" + uri + "?sni=edge.example"
        let batch = try ProfileImport.batch(Data(links.utf8), dns: dns, source: source)
        let profile = try XCTUnwrap(batch.profiles.last)
        XCTAssertEqual(profile.endpoint, "[2001:db8::5]:443")
        XCTAssertEqual(profile.transport, .trojan)
        XCTAssertEqual(batch.secrets[profile.id], TrojanSecret(serverName: "edge.example", password: "private"))
        let refreshed = try ProfileImport.batch(Data(links.lowercased().utf8).base64EncodedData(), dns: dns,
                                                 source: source, previous: batch.profiles)
        XCTAssertEqual(refreshed.profiles.last?.id, profile.id)
        XCTAssertEqual(refreshed.secrets, batch.secrets)
    }

    func testTrojanDomainIsDefaultTLSNameAndExplicitNameStaysPrivate() throws {
        let uri = "trojan://private@ReLay.Example.:443"
        for (suffix, tlsName) in [("", "relay.example"), ("?sni=edge.example", "edge.example")] {
            let bytes = try ProfileInput.text([uri + suffix])
            guard case .profiles(let imported) = try ProfileImport.parse(bytes, dns: dns) else { return XCTFail() }
            let subscription = try ProfileImport.batch(bytes.base64EncodedData(), dns: dns, source: UUID())
            for batch in [imported, subscription] {
                let relay = try XCTUnwrap(batch.profiles.first)
                XCTAssertEqual(relay.endpoint, "relay.example:443")
                XCTAssertEqual(relay.transport, .trojan)
                XCTAssertEqual(batch.secrets[relay.id]?.serverName, tlsName)
                let encoded = try JSONEncoder().encode(relay)
                XCTAssertNil(encoded.range(of: Data("edge.example".utf8)))
                XCTAssertNil(encoded.range(of: Data("private".utf8)))
            }
        }
    }

    func testLongServerNameKeepsTheEntireEndpointAndOnlyShortensTheDefaultLabel() throws {
        let label = String(repeating: "a", count: 63)
        let host = [label, label, label, String(repeating: "b", count: 61)].joined(separator: ".")
        let uri = "trojan://fixture@\(host).:443"
        let batch = try ProfileImport.batch(Data(uri.utf8), dns: dns)
        let relay = try XCTUnwrap(batch.profiles.first)
        XCTAssertEqual(relay.server, host)
        XCTAssertEqual(batch.secrets[relay.id]?.serverName, host)
        XCTAssertLessThanOrEqual(relay.name.unicodeScalars.count, 80)
        XCTAssertThrowsError(try parse(uri + "#" + String(repeating: "x", count: 81)))
        XCTAssertThrowsError(try parse("socks5://\(host)x:1080"))
    }

    func testInvalidServerNamesAreRejectedBeforeTheyCanBeSavedOrResolved() {
        for name in ["localhost", "localhost.", "proxy", "proxy..example", "proxy.example..", ".example",
                     "proxy-.example", "-proxy.example", "proxy_.example", "пример.рф", "proxy.123",
                     "proxy%2Eexample", "proxy.example/path", "proxy example.org", "0x7f.0x01",
                     String(repeating: "a", count: 64) + ".example"] {
            let manual = Profile(name: "Manual", server: name, port: 1080, dns: dns)
            XCTAssertThrowsError(try ProfileImport.validate(manual), name)
            for prefix in ["socks5://", "trojan://private@"] {
                XCTAssertThrowsError(try parse(prefix + name + ":443"), name) { error in
                    XCTAssertFalse(error.localizedDescription.contains("private"))
                }
            }
        }
    }

    func testUnsupportedSettingsFailBeforeResolverAndRedactInput() throws {
        for (input, reason) in [
            (link + "#One\n" + link + "#Two", ProfileImportError.duplicateEndpoint),
            (link + "\nvless://private@relay.example:443?type=xhttp", .xhttp),
            ("socks5://name:private@" + endpoint, .credentials),
            (link + "?private=value", .unsupportedField),
            (link + "?udp=false", .udpDisabled), ("trojan://private@example.org", .invalidPort),
            ("unsupported://private@example.org", .unsupportedProtocol)
        ] {
            XCTAssertThrowsError(try parse(input, resolver: "")) { error in
                XCTAssertEqual(error as? ProfileImportError, reason)
                for value in ["private", "relay.example", self.endpoint] {
                    XCTAssertFalse(error.localizedDescription.contains(value))
                }
            }
        }
    }

    func testRejectAmbiguousAddressesPortsAndJSON() throws {
        for input in ["socks5://", link + "/", "socks5://192.0.2.10:001", "socks5://192.0.2.10:+1",
                      "socks5://192.0.2.10:65536", "socks5://192.000.2.10:1080", "socks5://%3192.0.2.10:1080",
                      "socks5://10.77.0.1:1080", link + "#bad%FF", link + "#abc%0Ddef",
                      "<html>Example</html>", "{}", "socks5://" + endpoint + "\nhttps://example.org"] {
            XCTAssertThrowsError(try parse(input))
        }
        let prefix = #"{"outbounds":[{"type":"socks","server":"192.0.2.10","server_port":"#
        for suffix in ["true", "1.0", "1.25", "1e2", "0", "65536", "1,", #"1,"server_port":2"#,
                       #"1,"version":"4""#, #"1,"password":null"#, #"1,"unsupported":42"#] {
            XCTAssertThrowsError(try parse(prefix + suffix + "}]}"))
        }
        let value = try parse(prefix + #"65535,"tag":"A: B, \"C\""}]}"#)
        XCTAssertEqual(value.first?.name, "A: B, \"C\"")
        XCTAssertEqual(value.first?.port, 65535)
    }

    func testBoundedImportAndNoRecursiveSubscription() async throws {
        var data = Data(link.utf8)
        data.append(Data(repeating: 32, count: SubscriptionFeed.byteLimit - data.count))
        guard case .profiles(let batch) = try ProfileImport.parse(data, dns: dns) else { return XCTFail() }
        XCTAssertEqual(batch.profiles.count, 1)
        data.append(32)
        XCTAssertThrowsError(try ProfileImport.parse(data, dns: dns)) {
            XCTAssertEqual($0 as? LibraryError, .capacity)
        }
        do {
            _ = try await SubscriptionFeed().parse(Data("https://other.example/token".utf8), source: UUID(), dns: dns)
            XCTFail("Accepted a nested subscription")
        } catch let error as LibraryError {
            XCTAssertFalse(error.localizedDescription.contains("other.example"))
        }
    }

    func testTrojanLinksSeparateCredentialsFromTheImportedProfile() throws {
        let address = "192.0.2.8:443"
        let raw = "TrOjAn://pass+%40%2F%3A%23%252F%20%C3%A9@\(address)?sni=edge%2Eexample&type=tcp&security=tls#Lab%20One"
        let batch = try ProfileImport.batch(Data(raw.utf8), dns: dns)
        let profile = try XCTUnwrap(batch.profiles.first)
        XCTAssertEqual(profile.endpoint, address)
        XCTAssertEqual(profile.origin, .imported)
        XCTAssertEqual(profile.transport, .trojan)
        XCTAssertEqual(profile.name, "Lab One")
        XCTAssertNotNil(profile.secretReference)
        XCTAssertNil(profile.subscriptionID)
        let expected = TrojanSecret(serverName: "edge.example", password: "pass+@/:#%2F é")
        XCTAssertTrue(batch.secrets[profile.id] == expected)
        XCTAssertNoThrow(try ProfileImport.validate(profile))
        #if DEBUG
        XCTAssertNil(profile.capabilities.reason)
        #else
        XCTAssertEqual(profile.capabilities.reason, .unsupportedProtocol)
        #endif
        let encoded = try JSONEncoder().encode(profile)
        for value in [expected.serverName, "pass+", "trojan://"] {
            XCTAssertNil(encoded.range(of: Data(value.utf8)))
            XCTAssertFalse(String(reflecting: batch).contains(value))
        }
        guard case .profiles(let parsed) = try ProfileImport.parse(Data(raw.utf8), dns: dns) else {
            return XCTFail("The link must not start a download")
        }
        XCTAssertEqual(parsed.profiles.first?.transport, .trojan)
        XCTAssertEqual(parsed.secrets.values.first, expected)
    }

    func testTrojanTLSDefaultsAliasesAndPrivateLabels() throws {
        let base = "trojan://fixture-pw@192.0.2.8:443"
        let plain = try ProfileImport.batch(Data(base.utf8), dns: dns)
        XCTAssertEqual(plain.secrets.values.first?.serverName, "192.0.2.8")
        for option in ["sni", "peer", "serverName"] {
            let value = base + "?\(option)=edge.example&type=original&allowInsecure=0&udp=true#Tokyo"
            let result = try ProfileImport.batch(Data(value.utf8), dns: dns)
            XCTAssertEqual(result.secrets.values.first?.serverName, "edge.example")
            XCTAssertEqual(result.profiles.first?.name, "Tokyo")
        }
        for label in ["", "#", "#fixture-pw", "#edge.example", "#trojan%3A%2F%2Ffixture-pw%40192.0.2.8%3A443"] {
            let data = Data((base + "?sni=edge.example" + label).utf8)
            XCTAssertEqual(try ProfileImport.batch(data, dns: dns).profiles.first?.name, "192.0.2.8:443")
        }
    }

    func testNamesNeverEchoShareURLsOrEncodedCredentials() throws {
        let hidden = "trojan%3A%2F%2FPrivate42%40192.0.2.8%3A443"
        let list = link + "#" + hidden + "\ntrojan://a%40b@192.0.2.8:443#a%2540b"
        let batch = try ProfileImport.batch(Data(list.utf8), dns: dns, source: UUID())
        XCTAssertEqual(batch.profiles.map(\.name), [endpoint, "192.0.2.8:443"])
        XCTAssertTrue(batch.secrets.values.first?.password == "a@b")
        let outbound = #"{"outbounds":[{"type":"socks","server":"192.0.2.10","server_port":1080,"tag":"\#(hidden)"}]}"#
        XCTAssertEqual(try parse(outbound).first?.name, endpoint)
        XCTAssertEqual(try parse(link + "#https://feed.example/private").first?.name, endpoint)
        XCTAssertEqual(try parse(link + "#North%20%26%20South%20100%25").first?.name, "North & South 100%")
        let embedded = "trojan://a%40b@192.0.2.8:443#%25%20a%2540b"
        XCTAssertEqual(try ProfileImport.batch(Data(embedded.utf8), dns: dns).profiles.first?.name, "192.0.2.8:443")
    }

    func testTrojanEscapedDelimitersRemainPasswordBytesAndNeverSetOptions() throws {
        let raw = "trojan://x%3Fsni%3Dbad%26security%3Dnone%23y@192.0.2.8:443?sni=edge.example"
        let batch = try ProfileImport.batch(Data(raw.utf8), dns: dns)
        XCTAssertTrue(batch.secrets.values.first == TrojanSecret(serverName: "edge.example", password: "x?sni=bad&security=none#y"))
    }

    func testMixedSubscriptionKeepsIdentityAndNeverDropsCredentials() throws {
        let trojan = "trojan://fixture-pw@192.0.2.8:443?sni=edge.example#East"
        let list = Data((link + "\r\n" + trojan + "\n").utf8)
        let encoded = list.base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let source = UUID()
        let first = try ProfileImport.batch(list, dns: dns, source: source)
        XCTAssertEqual(first.profiles.map(\.transport), [.socks5, .trojan])
        XCTAssertTrue(first.profiles.allSatisfy { $0.origin == .subscription && $0.subscriptionID == source })
        let relay = try XCTUnwrap(first.profiles.last)
        XCTAssertEqual(Set(first.secrets.keys), [relay.id])
        XCTAssertNil(first.profiles.first?.secretReference)
        let second = try ProfileImport.batch(Data(encoded.utf8), dns: dns, source: source, previous: first.profiles)
        XCTAssertEqual(second.profiles.map(\.id), first.profiles.map(\.id))
        XCTAssertEqual(second.profiles.map(\.revision), first.profiles.map(\.revision))
        XCTAssertTrue(second.secrets == first.secrets)
        XCTAssertNotEqual(second.profiles.last?.secretReference, relay.secretReference)
        let changed = try ProfileImport.batch(list, dns: "192.0.2.54", source: source, previous: first.profiles)
        XCTAssertEqual(changed.profiles.last?.revision, relay.revision + 1)
        let different = try ProfileImport.batch(list, dns: dns, source: UUID(), previous: first.profiles)
        XCTAssertNotEqual(different.profiles.last?.id, relay.id)
        for extra in ["socks5://192.0.2.8:443", "https://example.org/feed", trojan + "#Again",
                      "trojan://pw@192.0.2.9:443?insecure=1"] {
            XCTAssertThrowsError(try ProfileImport.batch(list + Data(extra.utf8), dns: dns, source: source))
        }
    }

    func testTrojanRejectsInsecureAmbiguousAndUnsupportedOptionsBeforeDNS() throws {
        let base = "trojan://fixture-pw@192.0.2.8:443?"
        for query in ["type=ws", "type=grpc", "security=none", "security=reality", "allowInsecure=1",
                      "insecure=true", "insecure=maybe", "udp=0", "sni=a.test&peer=b.test", "sni=a.test&%73ni=b.test",
                      "sni=", "sni", "sni=a..test", "sni=%FF", "sni=%00.test", "type=tcp&type=tcp",
                      "sni=a.test&", "insecure=0&allowInsecure=0", "host=other", "fp=chrome", "password=secret", "path=/",
                      "sni=edge.example%26insecure%3D1", "security=tls%26allowInsecure%3D1", "%69nsecure=true"] {
            let data = Data((link + "\n" + base + query).utf8)
            XCTAssertThrowsError(try ProfileImport.batch(data, dns: "")) { error in
                XCTAssertEqual(error as? ProfileImportError, query == "udp=0" ? .udpDisabled : .unsupportedField)
                XCTAssertFalse(error.localizedDescription.contains("fixture-pw"))
                XCTAssertFalse(error.localizedDescription.contains(query))
            }
        }
    }

    func testTrojanRejectsMalformedAuthoritiesCredentialsAndResolvers() throws {
        let oversized = String(repeating: "a", count: ProfileSecretReader.limit)
        for value in ["@192.0.2.8:443", "192.0.2.8:443", "a@b@192.0.2.8:443", "a%ZZ@192.0.2.8:443",
                      "user:pass@192.0.2.8:443", "a?insecure=true@192.0.2.8:443", "a#tag@192.0.2.8:443",
                      "a%FF@192.0.2.8:443", "%20@192.0.2.8:443", "a%00@192.0.2.8:443",
                      "a%0A@192.0.2.8:443", "a/b@192.0.2.8:443", "a@192.0.2.8:443/path",
                      "a@relay..example:443", "a@[2001:db8::1:443?sni=edge.example", "a@%3192.0.2.8:443",
                      "a@127.1:443", "a@192.0.2.8:0443", "a@192.0.2.8:65536", "a@192.0.2.8:0",
                      "a@192.0.2.8", "a@192.0.2.8:443#bad%FF", "\(oversized)@192.0.2.8:443"] {
            XCTAssertThrowsError(try ProfileImport.batch(Data(("trojan://" + value).utf8), dns: dns))
        }
        for value in ["", "192.0.2.8", "127.0.0.1"] {
            let data = Data("trojan://fixture-pw@192.0.2.8:443".utf8)
            XCTAssertThrowsError(try ProfileImport.batch(data, dns: value)) {
                XCTAssertEqual($0 as? ProfileImportError, .invalidDNS)
            }
        }
    }

    private func parse(_ input: String, resolver: String? = nil) throws -> [Profile] {
        guard case .profiles(let batch) = try ProfileImport.parse(Data(input.utf8), dns: resolver ?? dns) else {
            throw LibraryError.format
        }
        return batch.profiles
    }
}
