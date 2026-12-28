import CryptoKit
import NetworkExtension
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
        try reader.removeSessions()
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

    func testSecretIsBoundToOneCanonicalIPv6Resolver() async throws {
        var value = profile
        value.dns = "2001:db8::53"
        var linked = try await store.store(secret, for: value)
        let data = try store.binding(for: linked).encoded()
        let binding = try ProfileSecretReader.Binding.decode(data)
        XCTAssertEqual(binding.dns, value.dns)
        XCTAssertTrue(try reader.read(binding) == secret)
        linked.dns = "2001:db8::54"
        XCTAssertThrowsError(try reader.read(store.binding(for: linked)))
        for dns in ["2001:DB8::53", "fd77::2", "64:ff9b::c000:201"] {
            linked.dns = dns
            XCTAssertThrowsError(try store.binding(for: linked).encoded())
        }
    }

    func testIPv6BindingRequiresCanonicalAddressDistinctFromDNS() throws {
        func encode(_ server: String) throws -> Data {
            try ProfileSecretReader.Binding(reference: UUID(), profileID: UUID(), revision: 1, server: server,
                                            port: 443, dns: "192.0.2.53").encoded()
        }
        let data = try encode("2001:db8::1")
        XCTAssertEqual(try ProfileSecretReader.Binding.decode(data).server, "2001:db8::1")
        for invalid in ["[2001:db8::1]", "2001:DB8::1", "64:ff9b::c000:235", "fe80::1%1", "fd77::4"] {
            XCTAssertThrowsError(try encode(invalid))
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

#if DEBUG
extension ProfileSecretStoreTests {
    func testTrojanValidationRejectsEmptyTruncatedAndAmbiguousValues() throws {
        for name in ["", "a..test", "-a.test", "cover.123", "127.1", "127.0.0.01", "256.1.1.1", "a\0.test", "a.test/path"] {
            XCTAssertThrowsError(try TrojanSecret(serverName: name, password: "x").encoded(), name)
        }
        XCTAssertNoThrow(try TrojanSecret(serverName: "192.0.2.8", password: "x").encoded())
        for value in ["", "x\0y", String(repeating: "x", count: ProfileSecretReader.limit)] {
            XCTAssertThrowsError(try TrojanSecret(serverName: "lab.test", password: value).encoded())
        }
    }

    @MainActor
    func testTrojanLibraryAndProviderKeepOnlyBoundReferencesAndRevokeOnDelete() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = Library(store: disk)
        try await library.load()
        var profile = self.profile
        profile.server = "relay.example"
        profile.dns = "2001:db8::53,192.0.2.53"
        let credentials = TrojanSecret(serverName: "lab.example", password: UUID().uuidString)
        try await library.saveTrojan(linked(profile), secret: credentials, credentials: store)
        let saved = try XCTUnwrap(library.selected)
        XCTAssertEqual(saved.transport, .trojan)
        XCTAssertTrue(saved.capabilities.required.contains(.credentials))
        XCTAssertTrue(saved.capabilities.available.contains(.credentials))
        let binding = try store.binding(for: saved)
        let config = try InstalledTunnel.configuration(for: saved, disconnectOnSleep: false)
        let installed = try XCTUnwrap(InstalledTunnel(config))
        XCTAssertTrue(installed.matches(saved))
        XCTAssertEqual(installed.server, "relay.example")
        XCTAssertEqual(binding.server, "relay.example")
        XCTAssertEqual(binding.dns, profile.dns)
        for changedDNS in ["192.0.2.53,2001:db8::53", "2001:db8::53,192.0.2.54", "2001:db8::53"] {
            var changed = saved
            changed.dns = changedDNS
            XCTAssertFalse(installed.matches(changed))
            XCTAssertThrowsError(try reader.read(store.binding(for: changed)))
        }
        var changedHost = saved
        changedHost.server = "other.example"
        XCTAssertFalse(installed.matches(changedHost))
        XCTAssertThrowsError(try reader.read(store.binding(for: changedHost)))
        XCTAssertFalse(installed.matches(profile))
        let options = try XCTUnwrap(config.providerConfiguration)
        let plist = try PropertyListSerialization.data(fromPropertyList: options, format: .xml, options: 0)
        for data in [plist, try JSONEncoder().encode(saved)] {
            XCTAssertNil(data.range(of: Data(credentials.password.utf8)))
            XCTAssertNil(data.range(of: Data(credentials.serverName.utf8)))
        }
        try await library.load()
        XCTAssertEqual(library.selected, saved)
        let provider = try ProfileSecretReader(probe: probe, accessGroup: reader.accessGroup)
        XCTAssertTrue(try TrojanSecret.resolve(binding, using: provider) == credentials)
        var wrong = saved
        wrong.secretReference = UUID()
        XCTAssertFalse(installed.matches(wrong))
        XCTAssertThrowsError(try TrojanSecret.resolve(store.binding(for: wrong), using: provider))
        config.providerConfiguration?.removeValue(forKey: "transport")
        XCTAssertNil(InstalledTunnel(config))
        do {
            try await library.save(profile)
            XCTFail("A regular edit must not downgrade a Trojan profile")
        } catch LibraryError.managed {}
        let broken = LibraryStore(directory: directory, account: probe.uuidString) { _, _ in throw LibraryError.storage }
        let otherWindow = Library(store: broken)
        try await otherWindow.load()
        do {
            try await otherWindow.deleteProfile(saved.id, credentials: store)
            XCTFail("The failed write must restore the credential")
        } catch LibraryError.storage {}
        XCTAssertTrue(try TrojanSecret.resolve(binding, using: provider) == credentials)
        try await library.deleteProfile(saved.id, credentials: store)
        XCTAssertThrowsError(try TrojanSecret.resolve(binding, using: provider))
        try await library.load()
        XCTAssertTrue(library.profiles.isEmpty)
    }

    @MainActor
    func testTrojanReviewBindsTheDirectDNSEndpointBeforeSaving() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = Library(store: disk)
        try await library.load()
        var draft = linked(profile)
        draft.dns = "direct+https://dns.example/dns-query|192.0.2.53"
        let review = try ProfileImport.validate(draft)
        let credentials = TrojanSecret(serverName: "relay.example", password: UUID().uuidString)
        try await library.saveTrojan(review, secret: credentials, credentials: store)
        XCTAssertEqual(library.selected, review)
        let binding = try store.binding(for: review)
        XCTAssertEqual(try ProfileSecretReader.Binding.decode(binding.encoded()), binding)
        XCTAssertTrue(try TrojanSecret.resolve(binding, using: reader) == credentials)
        for dns in ["direct+tls://dns.example|192.0.2.53", "direct+https://other.example/dns-query|192.0.2.53",
                    "192.0.2.53"] {
            draft.dns = dns
            XCTAssertThrowsError(try reader.read(store.binding(for: draft)))
        }
        draft.dns = "https://dns.example/dns-query|192.0.2.53"
        XCTAssertThrowsError(try store.binding(for: draft).encoded())
    }

    @MainActor
    func testFailedTrojanSaveDoesNotLeaveAKeychainItem() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString) { _, _ in throw LibraryError.storage }
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = Library(store: disk)
        try await library.load()
        do {
            try await library.saveTrojan(linked(profile), secret: .init(serverName: "lab.test", password: "value"),
                                         credentials: store)
            XCTFail("The encrypted write must fail")
        } catch LibraryError.storage {}
        XCTAssertEqual(SecItemCopyMatching(account(profile) as CFDictionary, nil), errSecItemNotFound)
        XCTAssertTrue(library.profiles.isEmpty)
    }

    func testCrashRecoveryUsesTheCommittedLibraryToDecideWhetherToRevoke() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        var linked = profile
        linked.transport = .trojan
        linked.secretReference = UUID()
        let value = try TrojanSecret(serverName: "edge.test", password: "private").encoded()
        let change = try store.change(for: linked, value: value)
        var snapshot = LibrarySnapshot()
        snapshot.profiles = [linked]
        let failing = LibraryStore(directory: directory, account: probe.uuidString) { _, _ in throw LibraryError.storage }
        do {
            _ = try await failing.write(snapshot, replacing: nil, session: change)
            XCTFail("The failing write must leave a recovery marker")
        } catch LibraryError.storage {}
        let marker = try Data(contentsOf: disk.pendingSession)
        XCTAssertNil(marker.range(of: Data(profile.server.utf8)))
        XCTAssertNil(marker.range(of: value))
        // Recreate the exact on-disk state after the app exits between Add and Replace.
        try change.insert()
        XCTAssertEqual(try reader.read(change.binding), value)
        _ = try await disk.read(sessions: reader)
        XCTAssertThrowsError(try reader.read(change.binding))
        let revision = try await disk.write(snapshot, replacing: nil, session: change)
        // A marker left after a successful commit must not revoke the active reference.
        try marker.write(to: disk.pendingSession)
        _ = try await disk.read(sessions: reader)
        XCTAssertEqual(try reader.read(change.binding), value)
        // A deletion committed before the process exits must finish revocation.
        let deletion = try store.change(for: linked, value: nil)
        _ = try await disk.write(LibrarySnapshot(), replacing: revision, session: deletion)
        try change.insert()
        try marker.write(to: disk.pendingSession)
        _ = try await disk.read(sessions: reader)
        XCTAssertThrowsError(try reader.read(change.binding))
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.pendingSession.path))
    }

    private func linked(_ profile: Profile) -> Profile {
        var copy = profile
        copy.transport = .trojan
        copy.secretReference = UUID()
        return copy
    }

    private func key(for disk: LibraryStore) throws -> SymmetricKey {
        var query = disk.keyQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        return SymmetricKey(data: try XCTUnwrap(result as? Data))
    }

    func testBatchRotationAndRemovalRecoverBeforeAndAfterCommit() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let old = linked(profile)
        let removed = linked(other)
        var before = LibrarySnapshot()
        before.profiles = [old, removed]
        let initial = try before.profiles.map { try store.change(for: $0, value: secret) }
        let revision = try await disk.write(before, replacing: nil, sessions: initial)
        var rotated = linked(old)
        rotated.revision += 1
        let added = linked(Profile(name: "New", server: "192.0.2.7", port: 443, dns: profile.dns))
        var after = LibrarySnapshot()
        after.profiles = [rotated, added]
        let credential = TrojanSecret(serverName: "new.example", password: UUID().uuidString)
        let value = try credential.encoded()
        let insertions = try after.profiles.map { try store.change(for: $0, value: value) }
        let changes = try before.profiles.map { try store.change(for: $0, value: nil) } + insertions
        let failing = LibraryStore(directory: directory, account: probe.uuidString) { _, _ in throw LibraryError.storage }
        do {
            _ = try await failing.write(after, replacing: revision, sessions: changes)
            XCTFail("The failed commit must roll back every insertion")
        } catch LibraryError.storage {}
        for item in initial { XCTAssertTrue(try reader.read(item.binding) == secret) }
        for item in insertions { XCTAssertThrowsError(try reader.read(item.binding)) }
        let marker = try Data(contentsOf: disk.pendingSession)
        let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: marker), using: key(for: disk))
        for field in [Data(credential.password.utf8), Data(credential.serverName.utf8), secret] {
            XCTAssertNil(plaintext.range(of: field))
        }
        XCTAssertFalse(String(describing: credential).contains(credential.password))
        XCTAssertFalse(String(reflecting: credential).contains(credential.serverName))

        // A crash after the first insertion leaves two versions for the same profile.
        try insertions[0].insert()
        XCTAssertTrue(try reader.read(initial[0].binding) == secret)
        XCTAssertTrue(try reader.read(insertions[0].binding) == value)
        let foreign = try ProfileSecretReader(probe: UUID(), accessGroup: reader.accessGroup)
        do {
            _ = try await disk.read(sessions: foreign)
            XCTFail("Another service must not consume the recovery journal")
        } catch LibraryError.storage {}
        let restored = try await disk.read(sessions: reader)
        XCTAssertEqual(restored.0, before)
        for item in initial { XCTAssertTrue(try reader.read(item.binding) == secret) }
        for item in insertions { XCTAssertThrowsError(try reader.read(item.binding)) }

        let lateError = LibraryStore(directory: directory, account: probe.uuidString) { bytes, file in
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            throw LibraryError.storage
        }
        let committed = try await lateError.write(after, replacing: revision, sessions: changes)
        for item in initial { XCTAssertThrowsError(try reader.read(item.binding)) }
        for item in insertions { XCTAssertTrue(try reader.read(item.binding) == value) }
        // Recreate the state just after the rename and before the last revocation.
        try initial[0].insert()
        try marker.write(to: disk.pendingSession, options: [.atomic, .completeFileProtection])
        let recovered = try await disk.read(sessions: reader)
        XCTAssertEqual(recovered.0, after)
        XCTAssertEqual(recovered.1, committed)
        XCTAssertThrowsError(try reader.read(initial[0].binding))
        for item in insertions { XCTAssertTrue(try reader.read(item.binding) == value) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.pendingSession.path))
        do {
            _ = try await failing.write(after, replacing: revision, sessions: changes)
            XCTFail("A second window must not replay a stale change")
        } catch LibraryError.changed {}
        for item in insertions { XCTAssertTrue(try reader.read(item.binding) == value) }
    }

    func testBatchRejectsDuplicateIncompleteForeignAndOccupiedBindingsBeforeMutation() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let first = linked(profile)
        let second = linked(other)
        var next = LibrarySnapshot()
        next.profiles = [first, second]
        let a = try store.change(for: first, value: secret)
        let b = try store.change(for: second, value: secret)
        let separate = try ProfileSecretReader(probe: UUID(), accessGroup: reader.accessGroup)
        defer { try? separate.removeSessions() }
        let foreign = try ProfileSecretStore(reader: separate).change(for: second, value: secret)
        for changes in [[], [a], [a, b, a], [a, foreign], [a, try store.change(for: second, value: nil)]] {
            do {
                _ = try await disk.write(next, replacing: nil, sessions: changes)
                XCTFail("A malformed batch must not modify the library")
            } catch LibraryError.changed {}
            XCTAssertThrowsError(try reader.read(a.binding))
            XCTAssertThrowsError(try reader.read(b.binding))
            XCTAssertThrowsError(try separate.read(foreign.binding))
        }
        try b.insert()
        do {
            _ = try await disk.write(next, replacing: nil, sessions: [a, b])
            XCTFail("An already occupied binding must survive")
        } catch LibraryError.storage {}
        XCTAssertTrue(try reader.read(b.binding) == secret)
        XCTAssertThrowsError(try reader.read(a.binding))
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.pendingSession.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.file.path))
    }

    func testRotationOfLegacyAccountCanRetryAfterAnInterruptedWrite() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        var old = try await store.store(secret, for: profile)
        old.transport = .trojan
        var snapshot = LibrarySnapshot()
        snapshot.profiles = [old]
        try await disk.seedLibrary(String(decoding: JSONEncoder().encode(snapshot), as: UTF8.self))
        let revision = try await disk.read().1
        var replacement = linked(old)
        replacement.revision += 1
        snapshot.profiles = [replacement]
        let removal = try store.change(for: old, value: nil)
        let value = Data(UUID().uuidString.utf8)
        let insertion = try store.change(for: replacement, value: value)
        let failing = LibraryStore(directory: directory, account: probe.uuidString) { _, _ in throw LibraryError.storage }
        do {
            _ = try await failing.write(snapshot, replacing: revision, sessions: [removal, insertion])
            XCTFail("A failed rotation must retain the legacy account")
        } catch LibraryError.storage {}
        XCTAssertTrue(try reader.read(removal.binding) == secret)
        // A process exit can leave the new account and the journal in place.
        try insertion.insert()
        _ = try await disk.write(snapshot, replacing: revision, sessions: [removal, insertion])
        XCTAssertTrue(try reader.read(insertion.binding) == value)
        XCTAssertThrowsError(try reader.read(removal.binding))
        XCTAssertEqual(SecItemCopyMatching(account(profile) as CFDictionary, nil), errSecItemNotFound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.pendingSession.path))
    }

    func testLegacySingleBindingJournalCannotRevokeAReplacement() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let legacy = try await store.store(secret, for: profile)
        let binding = try store.binding(for: legacy)
        _ = try await disk.write(LibrarySnapshot(), replacing: nil)
        let sealed = try AES.GCM.seal(binding.encoded(), using: key(for: disk))
        let marker = try XCTUnwrap(sealed.combined)
        try marker.write(to: disk.pendingSession, options: [.atomic, .completeFileProtection])
        _ = try await disk.read(sessions: reader)
        XCTAssertThrowsError(try reader.read(binding))
        let replacement = try await store.store(secret, for: profile)
        try marker.write(to: disk.pendingSession, options: [.atomic, .completeFileProtection])
        _ = try await disk.read(sessions: reader)
        XCTAssertTrue(try reader.read(store.binding(for: replacement)) == secret)
    }

    func testSessionResetOnlyClearsTheExactServiceAfterRevisionCheck() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        let separate = try ProfileSecretReader(probe: UUID(), accessGroup: reader.accessGroup)
        defer {
            try? separate.removeSessions()
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let saved = try await store.store(secret, for: profile)
        let binding = try store.binding(for: saved)
        let second = try await ProfileSecretStore(reader: separate).store(secret, for: other)
        let secondBinding = try store.binding(for: second)
        _ = try await disk.write(LibrarySnapshot(), replacing: nil)
        try Data([1]).write(to: disk.file)
        let first: LibraryStore.Recovery
        do { _ = try await disk.read(); return XCTFail("Damaged file was accepted") }
        catch let failure as LibraryStore.Recovery { first = failure }
        try Data([2]).write(to: disk.file)
        do { try await disk.reset(first, sessions: reader); XCTFail("Reset ignored the changed file") }
        catch LibraryError.changed {}
        XCTAssertNoThrow(try reader.read(binding))
        do { _ = try await disk.read(); XCTFail("Damaged file was accepted") }
        catch let failure as LibraryStore.Recovery { try await disk.reset(failure, sessions: reader) }
        XCTAssertThrowsError(try reader.read(binding))
        XCTAssertTrue(try separate.read(secondBinding) == secret)
    }
}
#endif

extension ProfileSecretStoreTests {
    @MainActor
    func testMixedImportCommitsOnlyAfterConfirmationAndRemovesItsKey() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = Library(store: disk, sessions: reader)
        try await library.load()
        let password = UUID().uuidString
        let link = "trojan://\(password)@192.0.2.8:443?sni=edge.example#West"
        let data = Data(("socks5://192.0.2.9:1080#East\n" + link).utf8)
        let batch = try ProfileImport.batch(data, dns: profile.dns)
        let target = try XCTUnwrap(batch.profiles.last)
        let binding = try store.binding(for: target)
        XCTAssertThrowsError(try reader.read(binding))
        var invalid = batch
        invalid.secrets.removeAll()
        do { try await library.importProfiles(invalid); XCTFail("Missing credentials") }
        catch LibraryError.profile {}
        XCTAssertTrue(library.profiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.file.path))
        try await library.importProfiles(batch)
        let reopened = Library(store: disk, sessions: reader)
        try await reopened.load()
        XCTAssertEqual(reopened.profiles, batch.profiles)
        XCTAssertEqual(reopened.selectedID, batch.profiles.first?.id)
        XCTAssertTrue(try TrojanSecret.resolve(binding, using: reader).password == password)
        let saved = try JSONEncoder().encode(reopened.profiles)
        for text in [password, "edge.example", "trojan://"] {
            XCTAssertNil(saved.range(of: Data(text.utf8)))
        }
        do { try await reopened.importProfiles(batch); XCTFail("Duplicate import") }
        catch LibraryError.duplicateProfile {}
        try await reopened.deleteProfile(target.id)
        XCTAssertThrowsError(try reader.read(binding))
        XCTAssertEqual(reopened.profiles.map(\.transport), [.socks5])
    }

    @MainActor
    func testSubscriptionKeepsUnchangedKeysAndRotatesAfterReview() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let password = UUID().uuidString
        let original = "trojan://\(password)@192.0.2.8:443?sni=edge.example"
        let replacement = "trojan://\(UUID().uuidString)@192.0.2.8:443?sni=next.example"
        let extra = "\nsocks5://192.0.2.9:1080#East"
        var body = original + "#West" + extra
        let library = Library(store: disk, sessions: reader) { _ in Data(body.utf8).base64EncodedData() }
        try await library.load()
        let add = try await library.previewSubscription(name: "Feed", url: "https://example.org/set", dns: profile.dns)
        let first = try XCTUnwrap(add.profiles.first)
        let binding = try store.binding(for: first)
        let id = try XCTUnwrap(first.subscriptionID)
        XCTAssertTrue(library.profiles.isEmpty)
        XCTAssertThrowsError(try reader.read(binding))
        try await library.apply(add) { _, _ in nil }
        XCTAssertTrue(try TrojanSecret.resolve(binding, using: reader).password == password)
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: first, disconnectOnSleep: false)
        let tunnel = TunnelController { [manager] }
        await tunnel.load()
        body = original + "#Renamed" + extra
        try await library.refresh(id, changeError: tunnel.changeError(for:replacingWith:))
        let renamed = try XCTUnwrap(library.selected)
        XCTAssertEqual(renamed.secretReference, first.secretReference)
        XCTAssertEqual(renamed.revision, first.revision)
        XCTAssertEqual(renamed.name, "Renamed")
        body = replacement + extra
        let preview = try await library.previewRefresh(id) { _, _ in nil }
        let updated = try XCTUnwrap(preview.profiles.first)
        let rotated = try store.binding(for: updated)
        XCTAssertEqual(updated.id, first.id)
        XCTAssertEqual(updated.revision, first.revision + 1)
        XCTAssertNotEqual(updated.secretReference, first.secretReference)
        XCTAssertThrowsError(try reader.read(rotated))
        do {
            try await library.apply(preview, changeError: tunnel.changeError(for:replacingWith:))
            XCTFail("Ignored a protected configuration")
        } catch LibraryError.blocked(let message) {
            XCTAssertEqual(message, String(localized: "Remove the VPN configuration in Settings before changing this profile."))
        }
        XCTAssertEqual(library.selected, renamed)
        XCTAssertTrue(try TrojanSecret.resolve(binding, using: reader).password == password)
        let disconnected = TunnelController { [] }
        await disconnected.load()
        try await library.apply(preview, changeError: disconnected.changeError(for:replacingWith:))
        XCTAssertThrowsError(try reader.read(binding))
        XCTAssertEqual(try TrojanSecret.resolve(rotated, using: reader).serverName, "next.example")
        XCTAssertEqual(library.selected, updated)
        body = replacement + "\ntrojan://bad@192.0.2.3:443?allowInsecure=1"
        do { try await library.refresh(id) { _, _ in nil }; XCTFail("Partial refresh") }
        catch LibraryError.blocked {}
        XCTAssertEqual(library.selected, updated)
        try await library.deleteSubscription(id)
        XCTAssertThrowsError(try reader.read(rotated))
        XCTAssertTrue(library.profiles.isEmpty)
        do { try await library.apply(preview) { _, _ in nil }; XCTFail("Stale preview") }
        catch LibraryError.changed {}
        XCTAssertThrowsError(try reader.read(rotated))
    }

    @MainActor
    func testSubscriptionTransportChangeRevokesOnlyRetiredCredentials() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        let socks = "socks5://192.0.2.1:443"
        let tls = "trojan://\(UUID().uuidString)@192.0.2.1:443?sni=edge.example"
        let removed = "trojan://\(UUID().uuidString)@192.0.2.2:443?sni=edge.example"
        var body = socks + "\n" + removed
        let library = Library(store: disk, sessions: reader) { _ in Data(body.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Feed", url: "https://example.org/set", dns: profile.dns)
        let first = try XCTUnwrap(library.selected)
        let old = try store.binding(for: XCTUnwrap(library.profiles.last))
        let id = try XCTUnwrap(first.subscriptionID)
        body = tls
        try await library.refresh(id) { _, _ in nil }
        let second = try XCTUnwrap(library.selected)
        let new = try store.binding(for: second)
        XCTAssertThrowsError(try reader.read(old))
        XCTAssertNoThrow(try reader.read(new))
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.revision, first.revision + 1)
        body = socks
        try await library.refresh(id) { _, _ in nil }
        XCTAssertThrowsError(try reader.read(new))
        XCTAssertEqual(library.selected?.revision, second.revision + 1)
        XCTAssertEqual(library.selected?.transport, .socks5)
        XCTAssertNil(library.selected?.secretReference)
    }
}

extension ProfileSecretStoreTests {
    @MainActor
    func testAutomaticRefreshRotatesTrojanKeysButRequiresReviewForADowngrade() async throws {
        let directory = URL.temporaryDirectory.appending(path: probe.uuidString)
        let disk = LibraryStore(directory: directory, account: probe.uuidString)
        defer {
            SecItemDelete(disk.keyQuery as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        var time = Date()
        let address = "192.0.2.8:443"
        var body = "trojan://\(UUID().uuidString)@\(address)?sni=first.example"
        let library = Library(store: disk, sessions: reader, now: { time }) { _ in Data(body.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Feed", url: "https://example.org/set", dns: profile.dns)
        let first = try XCTUnwrap(library.selected)
        let source = try XCTUnwrap(first.subscriptionID)
        let initial = try store.binding(for: first)
        try await library.setAutoRefresh(true, for: source)
        let tunnel = TunnelController { [] }
        body = "trojan://\(UUID().uuidString)@\(address)?sni=second.example"
        time.addTimeInterval(86_400)
        let success = await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertTrue(success)
        let second = try XCTUnwrap(library.selected)
        let rotated = try store.binding(for: second)
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.revision, first.revision + 1)
        XCTAssertThrowsError(try reader.read(initial))
        XCTAssertEqual(try TrojanSecret.resolve(rotated, using: reader).serverName, "second.example")
        let saved = try Data(contentsOf: disk.file)
        for endpoint in [address, "192.0.2.9:1080"] {
            body = "socks5://\(endpoint)"
            time.addTimeInterval(86_400)
            let accepted = await library.refreshDueSubscriptions(tunnel: tunnel)
            XCTAssertFalse(accepted)
            XCTAssertEqual(library.autoRefreshFailures, [source])
            XCTAssertEqual(library.selected, second)
            XCTAssertEqual(try Data(contentsOf: disk.file), saved)
            XCTAssertNoThrow(try reader.read(rotated))
        }
        let manual = try await library.previewRefresh(source, changeError: tunnel.changeError(for:replacingWith:))
        try await library.apply(manual, changeError: tunnel.changeError(for:replacingWith:))
        XCTAssertTrue(library.autoRefreshFailures.isEmpty)
        XCTAssertNil(library.selectedID)
        XCTAssertThrowsError(try reader.read(rotated))
    }
}
