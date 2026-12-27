import Security
import XCTest
@testable import RIPDPI

final class ProfileSecretStoreTests: XCTestCase {
    private let probe = UUID()
    private var reader: ProfileSecretReader!
    private var store: ProfileSecretStore!
    private let profile = Profile(name: "East", server: "192.0.2.1", port: 1080, dns: "192.0.2.53")
    private let other = Profile(name: "West", server: "192.0.2.1", port: 1080, dns: "192.0.2.53")
    private let secret = Data(UUID().uuidString.utf8)

    override func setUpWithError() throws {
        #if targetEnvironment(simulator)
        // The simulator can lack a signed app identifier. Discover the actual private
        // group with a disposable item, then pass it explicitly to both probe instances.
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "RIPDPI.TestGroup",
            kSecAttrAccount as String: probe.uuidString
        ]
        var item = query
        item[kSecValueData as String] = Data([1])
        item[kSecReturnAttributes as String] = true
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var result: CFTypeRef?
        XCTAssertEqual(SecItemAdd(item as CFDictionary, &result), errSecSuccess)
        defer { XCTAssertEqual(SecItemDelete(query as CFDictionary), errSecSuccess) }
        let attributes = try XCTUnwrap(result as? [String: Any])
        let group = try XCTUnwrap(attributes[kSecAttrAccessGroup as String] as? String)
        query[kSecAttrAccessGroup as String] = group
        #else
        let group = try ProfileSecretReader().accessGroup
        #endif
        reader = try ProfileSecretReader(probe: probe, accessGroup: group)
        store = ProfileSecretStore(reader: reader)
    }

    private func account(_ profile: Profile) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: reader.service,
            kSecAttrAccessGroup as String: reader.accessGroup,
            kSecAttrAccount as String: profile.id.uuidString
        ]
    }

    override func tearDownWithError() throws {
        guard reader != nil else { return }
        for value in [profile, other] {
            let status = SecItemDelete(account(value) as CFDictionary)
            XCTAssertTrue(status == errSecSuccess || status == errSecItemNotFound)
        }
    }

    private func expect(_ failure: ProfileSecretStore.Failure, file: StaticString = #filePath, line: UInt = #line,
                        operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Unexpected Keychain success", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ProfileSecretStore.Failure, failure, file: file, line: line)
        }
    }

    func testKeychainRoundTripAndProtectionWithoutVPNAccess() async throws {
        let linked = try await store.store(secret, for: profile)
        let reference = try XCTUnwrap(linked.secretReference)
        XCTAssertNotEqual(reference, linked.id)
        let encoded = try JSONEncoder().encode(linked)
        XCTAssertNil(encoded.range(of: secret))
        XCTAssertEqual(linked.capabilities.reason, .credentials)
        XCTAssertThrowsError(try linked.validatedProtocol())
        XCTAssertThrowsError(try InstalledTunnel.configuration(for: linked, disconnectOnSleep: false))

        var query = account(profile)
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertNotEqual(attributes[kSecAttrSynchronizable as String] as? Bool, true)
        XCTAssertNil(attributes[kSecValueData as String])
        let independent = try ProfileSecretReader(probe: probe, accessGroup: reader.accessGroup)
        let request = try store.binding(for: linked).encoded()
        let binding = try ProfileSecretReader.Binding.decode(request)
        XCTAssertEqual(binding.reference, reference)
        XCTAssertEqual(try independent.query(binding)[kSecAttrAccessGroup as String] as? String, reader.accessGroup)
        XCTAssertEqual(attributes[kSecAttrAccessGroup as String] as? String, reader.accessGroup)
        XCTAssertNil(request.range(of: secret))
        XCTAssertTrue(try independent.read(binding) == secret)
        var renamed = try JSONDecoder().decode(Profile.self, from: encoded)
        renamed.name = "Home"
        let recovered = try await ProfileSecretStore(reader: independent).read(for: renamed)
        XCTAssertTrue(recovered == secret)
        let unlinked = try await store.revoke(for: renamed)
        XCTAssertNil(unlinked.secretReference)
        XCTAssertThrowsError(try independent.read(binding)) {
            XCTAssertEqual($0 as? ProfileSecretStore.Failure, .missing)
        }
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, nil), errSecItemNotFound)
        await expect(.missing) { _ = try await self.store.read(for: linked) }
        await expect(.missing) { _ = try await self.store.revoke(for: linked) }
    }

    func testDuplicateAndStaleHandlesCannotOverwriteOrRevokeNewItem() async throws {
        let original = try await store.store(secret, for: profile)
        let next = Data(UUID().uuidString.utf8)
        await expect(.occupied) { _ = try await ProfileSecretStore(reader: self.reader).store(next, for: self.profile) }
        await expect(.invalid) { _ = try await self.store.store(next, for: original) }
        let unchanged = try await store.read(for: original)
        XCTAssertTrue(unchanged == secret)
        let unlinked = try await store.revoke(for: original)
        let replacement = try await store.store(next, for: unlinked)
        XCTAssertNotEqual(original.secretReference, replacement.secretReference)
        await expect(.missing) { _ = try await self.store.read(for: original) }
        await expect(.missing) { _ = try await self.store.revoke(for: original) }
        let current = try await store.read(for: replacement)
        XCTAssertTrue(current == next)
    }

    func testReferenceCannotMoveBetweenProfilesOrNetworkSettings() async throws {
        let original = try await store.store(secret, for: profile)
        let secondSecret = Data(UUID().uuidString.utf8)
        let second = try await store.store(secondSecret, for: other)
        var wrongOwner = second
        wrongOwner.secretReference = original.secretReference
        var wrongEndpoint = original
        wrongEndpoint.server = "192.0.2.2"
        var wrongPort = original
        wrongPort.port += 1
        var wrongResolver = original
        wrongResolver.dns = "192.0.2.54"
        var stale = original
        stale.revision += 1
        for changed in [wrongOwner, wrongEndpoint, wrongPort, wrongResolver, stale] {
            await expect(.missing) { _ = try await self.store.read(for: changed) }
            await expect(.missing) { _ = try await self.store.revoke(for: changed) }
        }
        let firstValue = try await store.read(for: original)
        let secondValue = try await store.read(for: second)
        XCTAssertTrue(firstValue == secret)
        XCTAssertTrue(secondValue == secondSecret)
    }

    func testInvalidInputOrCancellationCannotCreateAnItem() async throws {
        for invalid in [Data(), Data(count: ProfileSecretReader.limit + 1)] {
            await expect(.invalid) { _ = try await self.store.store(invalid, for: self.profile) }
        }
        var invalid = profile
        invalid.port = 0
        await expect(.invalid) { _ = try await self.store.store(self.secret, for: invalid) }
        await expect(.missing) { _ = try await self.store.read(for: self.profile) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await self.store.store(self.secret, for: self.profile)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled insert succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(SecItemCopyMatching(account(profile) as CFDictionary, nil), errSecItemNotFound)
    }

    func testLibraryRejectsSessionAndExtensionGroups() {
        let host = "com.example.ripdpi"
        let group = "AB1234CDEF." + host
        XCTAssertTrue(LibraryStore.isPrivateGroup(group, bundleID: host))
        for value in [nil, "", host, group + ".sessions", group + ".PacketTunnel", group + ".ShareExtension"] {
            XCTAssertFalse(LibraryStore.isPrivateGroup(value, bundleID: host))
        }
    }

    func testRequiresTheDedicatedGroupForHostAndPacketTunnel() throws {
        let host = "com.example.ripdpi"
        let group = "AB1234CDEF." + host + ".sessions"
        for id in [host, host + ".PacketTunnel"] {
            XCTAssertEqual(try ProfileSecretReader.sessionGroup(group, bundleID: id), group)
            for invalid in [nil, "", host + ".sessions", "AB1234CDEF." + host,
                            "group." + host + ".imports", group + ".other", "$(AppIdentifierPrefix)" + host + ".sessions"] {
                XCTAssertThrowsError(try ProfileSecretReader.sessionGroup(invalid, bundleID: id)) {
                    XCTAssertEqual($0 as? ProfileSecretStore.Failure, .accessDenied)
                }
            }
        }
        XCTAssertThrowsError(try ProfileSecretReader.sessionGroup(group, bundleID: host + ".ShareExtension"))
        XCTAssertThrowsError(try ProfileSecretReader(probe: probe, accessGroup: ""))
        XCTAssertThrowsError(try reader.check(errSecMissingEntitlement)) {
            XCTAssertEqual($0 as? ProfileSecretStore.Failure, .accessDenied)
        }
        XCTAssertThrowsError(try reader.check(errSecInteractionNotAllowed)) {
            XCTAssertEqual($0 as? ProfileSecretStore.Failure, .locked)
        }
    }

    func testWrongGroupCannotReadOrRevokeAndBindingRejectsExtraFields() async throws {
        let linked = try await store.store(secret, for: profile)
        let binding = try store.binding(for: linked)
        let foreign = try ProfileSecretReader(probe: probe, accessGroup: "ZZ00000000.com.example.unrelated.sessions")
        let foreignStore = ProfileSecretStore(reader: foreign)
        XCTAssertThrowsError(try foreign.read(binding)) {
            XCTAssertTrue([ProfileSecretStore.Failure.missing, .accessDenied].contains($0 as? ProfileSecretStore.Failure))
        }
        do {
            _ = try await foreignStore.revoke(for: linked)
            XCTFail("A different group revoked a secret")
        } catch ProfileSecretStore.Failure.missing {
            // Some Keychain implementations hide inaccessible items.
        } catch ProfileSecretStore.Failure.accessDenied {}
        XCTAssertTrue(try reader.read(binding) == secret)
        let data = try binding.encoded()
        var malformed = linked
        malformed.server = "user:password@192.0.2.1"
        XCTAssertThrowsError(try store.binding(for: malformed).encoded())
        var extended = Data(data.dropLast())
        extended.append(Data(#","password":"unexpected"}"#.utf8))
        for invalid in [Data(), Data(count: 1_025), extended] {
            XCTAssertThrowsError(try ProfileSecretReader.Binding.decode(invalid))
        }
    }
}
