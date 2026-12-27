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
        let remote = try await SubscriptionFeed().parse(Data(text.utf8), source: source, dns: dns)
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

    func testUnsupportedSettingsFailBeforeResolverAndRedactInput() throws {
        for (input, reason) in [
            (link + "#One\n" + link + "#Two", ProfileImportError.duplicateEndpoint),
            (link + "\nvless://private@relay.example:443?type=xhttp", .xhttp),
            ("socks5://name:private@" + endpoint, .credentials),
            (link + "?private=value", .unsupportedField),
            (link + "?udp=false", .udpDisabled), ("trojan://private@example.org", .unsupportedProtocol)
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
        guard case .profiles(let profiles) = try ProfileImport.parse(data, dns: dns) else { return XCTFail() }
        XCTAssertEqual(profiles.count, 1)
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

    private func parse(_ input: String, resolver: String? = nil) throws -> [Profile] {
        guard case .profiles(let profiles) = try ProfileImport.parse(Data(input.utf8), dns: resolver ?? dns) else {
            throw LibraryError.format
        }
        return profiles
    }
}
