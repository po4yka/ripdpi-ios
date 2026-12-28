import NetworkExtension
import Security
import XCTest
@testable import RIPDPI

final class LibraryTests: XCTestCase {
    private let parser = SubscriptionFeed()
    private let dns = "192.0.2.53"
    private let address = "https://example.org/feed?token=private-test-token"
    private let feed = "socks5://192.0.2.10:1080#Alpha\nsocks5://192.0.2.20:1080#Beta"
    private let store = LibraryStore(
        directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
        account: UUID().uuidString
    )

    override func tearDownWithError() throws {
        let result = SecItemDelete(store.keyQuery as CFDictionary)
        XCTAssertTrue(result == errSecSuccess || result == errSecItemNotFound)
        let directory = store.file.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testImportFormatsAndLabels() async throws {
        let source = UUID()
        for data in [Data(feed.utf8), Data(feed.utf8).base64EncodedData()] {
            let profiles = try await parser.parse(data, source: source, dns: dns).profiles
            XCTAssertEqual(profiles.map(\.name), ["Alpha", "Beta"])
            XCTAssertEqual(profiles.map(\.server), ["192.0.2.10", "192.0.2.20"])
            XCTAssertTrue(profiles.allSatisfy { $0.port == 1080 && $0.dns == dns && $0.subscriptionID == source })
        }
        let json = #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":2080,"tag":"Site A","version":"5"}]}"#
        let list = try await parser.parse(Data(json.utf8), source: source, dns: dns).profiles
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.name, "Site A")
        XCTAssertEqual(list.first?.port, 2080)
    }

    func testRejectInvalidOrUnsupportedProfilesWithoutPartialImport() async throws {
        for value in [
            "", "https://example.org", "socks5://192.0.2.1:1080?udp=false", "socks5://name:secret@192.0.2.1:1080",
            "socks5://hostname:1080", "socks5://192.0.2.53:1080", "socks5://192.0.2.1:0", "socks5://10.77.0.1:1080",
            feed + "\nsocks5://192.0.2.10:1080", feed + "\ninvalid",
            #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":true}]}"#,
            #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1,"version":"4"}]}"#,
            #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1,"password":"secret"}]}"#
        ] {
            do {
                _ = try await parser.parse(Data(value.utf8), source: UUID(), dns: dns)
                XCTFail("An unsupported profile was accepted")
            } catch is LibraryError {}
        }
        let oversized = Data(count: SubscriptionFeed.byteLimit + 1)
        do {
            _ = try await parser.parse(oversized, source: UUID(), dns: dns)
            XCTFail("An oversized subscription was accepted")
        } catch {
            XCTAssertEqual(error as? LibraryError, .capacity)
        }
        for url in ["http://example.org", "https://user:password@example.org", "https://example.org#fragment", "https://"] {
            XCTAssertThrowsError(try SubscriptionFeed.address(url))
        }
    }

    @MainActor func testSaveSelectAndDeleteAfterRestart() async throws {
        let library = Library(store: store)
        var first = Profile(name: "Home", server: "192.0.2.2", port: 1080, dns: dns)
        let second = Profile(name: "Office", server: "192.0.2.3", port: 2080, dns: dns)
        await expect(.storage) { try await library.save(first) }
        try await library.load()
        try await library.save(first)
        try await library.save(second)
        XCTAssertEqual(library.selected, first)
        first.name = "Updated"
        try await library.save(first)
        try await library.select(second.id)
        let reopened = Library(store: store)
        try await reopened.load()
        XCTAssertEqual(reopened.profiles, [first, second])
        XCTAssertEqual(reopened.selected, second)
        try await reopened.deleteProfile(second.id)
        XCTAssertNil(reopened.selectedID)
        XCTAssertEqual(reopened.profiles, [first])
        await expect(.changed) { try await reopened.select(second.id) }
    }

    @MainActor func testKeyLossNeverReplacesTheLibrary() async throws {
        let library = Library(store: store)
        try await library.load()
        var profile = Profile(name: "Private endpoint", server: "192.0.2.8", port: 1080, dns: dns)
        try await library.save(profile)
        let before = try Data(contentsOf: store.file)
        XCTAssertNil(before.range(of: Data(profile.name.utf8)))
        XCTAssertEqual(SecItemDelete(store.keyQuery as CFDictionary), errSecSuccess)
        profile.name = "Do not persist"
        await expect(.keyMissing) { try await library.save(profile) }
        XCTAssertEqual(library.selected?.name, "Private endpoint")
        XCTAssertEqual(library.recoveryReason, .keyMissing)
        XCTAssertTrue(library.canReset)
        await expect(.storage) { try await library.deleteProfile(profile.id) }
        XCTAssertEqual(try Data(contentsOf: store.file), before)
        XCTAssertTrue(library.canReset)
        try await library.resetAfterConfirmation()
        XCTAssertNil(library.recoveryReason)
        XCTAssertFalse(library.canReset)
        XCTAssertTrue(library.profiles.isEmpty)
        try await library.save(profile)
        try await library.load()
        XCTAssertEqual(library.selected, profile)
    }

    @MainActor func testMissingKeyRecoveryRequiresTheSameFileOnConfirmation() async throws {
        let library = Library(store: store)
        try await library.load()
        let profile = Profile(name: "Home", server: "192.0.2.2", port: 1080, dns: dns)
        try await library.save(profile)
        XCTAssertEqual(SecItemDelete(store.keyQuery as CFDictionary), errSecSuccess)
        await expect(.keyMissing) { try await library.select(profile.id) }
        XCTAssertEqual(library.recoveryReason, .keyMissing)
        var replacement = try Data(contentsOf: store.file)
        replacement[0] ^= 1
        try replacement.write(to: store.file)
        await expect(.changed) { try await library.resetAfterConfirmation() }
        XCTAssertEqual(try Data(contentsOf: store.file), replacement)
        await expect(.keyMissing) { try await library.load() }
        XCTAssertTrue(library.canReset)
    }

    @MainActor func testRefreshPreservesIdentityAndFailureRetainsOldState() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Network", url: address, dns: dns)
        let id = try XCTUnwrap(library.subscriptions.first?.id)
        let beta = try XCTUnwrap(library.profiles.last)
        try await library.select(beta.id)
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: beta, disconnectOnSleep: false)
        var managers = [manager]
        let tunnel = TunnelController { managers }
        await tunnel.load()
        XCTAssertEqual(tunnel.configuredProfileID, beta.id)
        await expect(.managed) { try await library.deleteProfile(beta.id) }
        await expect(.managed) { try await library.save(beta) }
        XCTAssertNil(try Data(contentsOf: store.file).range(of: Data("private-test-token".utf8)))

        let invalid = Library(store: store) { _ in Data("socks5://192.0.2.4:1080\ninvalid".utf8) }
        try await invalid.load()
        do {
            try await invalid.refresh(id, changeError: tunnel.changeError(for:replacingWith:))
            XCTFail("Partial refresh succeeded")
        } catch {
            XCTAssertEqual(error as? LibraryError, .format)
        }
        XCTAssertEqual(invalid.subscriptions, library.subscriptions)
        XCTAssertEqual(invalid.profiles, library.profiles)
        let next = Library(store: store) { _ in Data("socks5://192.0.2.20:1080#Renamed".utf8) }
        try await next.load()
        XCTAssertEqual(next.selected, beta)
        try await next.refresh(id, changeError: tunnel.changeError(for:replacingWith:))
        XCTAssertEqual(next.profiles.count, 1)
        XCTAssertEqual(next.selectedID, beta.id)
        XCTAssertEqual(next.selected?.name, "Renamed")
        XCTAssertNotNil(tunnel.changeError(for: next.profiles))
        managers.removeAll()
        await tunnel.load()
        XCTAssertNil(tunnel.changeError(for: next.profiles))
        try await next.deleteSubscription(id)
        XCTAssertTrue(next.profiles.isEmpty)
        XCTAssertTrue(next.subscriptions.isEmpty)
        XCTAssertNil(next.selected)
    }

    @MainActor func testInvalidDNSDoesNotConsumeSubscriptionURL() async throws {
        let library = Library(store: store) { _ in
            XCTFail("Invalid DNS must fail before making a request")
            return Data()
        }
        try await library.load()
        for invalid in ["", "127.0.0.1", "example.org", "10.77.0.1", "169.254.1.1", "::", "::1", "ff02::1",
                        "fe80::1", "fd77::1", "::ffff:192.0.2.53", "2001:db8::53%en0", "[2001:db8::53]",
                        "192.0.2.53,", "192.0.2.53,fd77::2", "192.0.2.53,64:ff9b::c000:235"] {
            do {
                try await library.addSubscription(name: "Home", url: address, dns: invalid)
                XCTFail("Invalid resolver accepted")
            } catch {
                XCTAssertEqual(error as? LibraryError, .profile)
            }
        }
        XCTAssertTrue(library.subscriptions.isEmpty)
    }

    @MainActor func testRefreshRetainsProfilesIfTunnelNowUsesOne() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Home", url: address, dns: dns)
        let source = try XCTUnwrap(library.subscriptions.first)
        let profile = try XCTUnwrap(library.selected)
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        var reads = 0
        let tunnel = TunnelController {
            reads += 1
            return reads == 1 ? [] : [manager]
        }
        await tunnel.load()
        let next = Library(store: store) { _ in
            await tunnel.load()
            return Data("socks5://192.0.2.3:1080".utf8)
        }
        try await next.load()
        await expect(.blocked(String(localized: "Remove the VPN configuration in Settings before changing this profile."))) {
            try await next.refresh(source.id) { original, replacement in
                XCTAssertTrue(next.isRefreshing(profile))
                return tunnel.changeError(for: original, replacingWith: replacement)
            }
        }
        XCTAssertEqual(tunnel.configuredProfileID, profile.id)
        try await next.load()
        XCTAssertEqual(next.profiles, library.profiles)
        XCTAssertEqual(next.subscriptions, [source])
        XCTAssertFalse(next.isRefreshing(try XCTUnwrap(next.selected)))
    }

    @MainActor func testRefreshRequiresKnownVPNAndCannotChangeOrRemoveInstalledEndpoint() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Home", url: address, dns: dns)
        let source = try XCTUnwrap(library.subscriptions.first)
        let profile = try XCTUnwrap(library.selected)
        let original = try Data(contentsOf: store.file)
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        let tunnel = TunnelController { [manager] }
        let denied = Library(store: store) { _ in
            XCTFail("A refresh must check the VPN settings before a download")
            return Data()
        }
        try await denied.load()
        await expect(.blocked(String(localized: "Check the VPN configurations in Settings before continuing."))) {
            try await denied.refresh(source.id, changeError: tunnel.changeError(for:replacingWith:))
        }
        await tunnel.load()
        for feed in ["socks5://192.0.2.10:1081", "socks5://192.0.2.20:1080"] {
            let next = Library(store: store) { _ in Data(feed.utf8) }
            try await next.load()
            await expect(.blocked(String(localized: "Remove the VPN configuration in Settings before changing this profile."))) {
                try await next.refresh(source.id, changeError: tunnel.changeError(for:replacingWith:))
            }
            XCTAssertEqual(next.selected, profile)
            XCTAssertEqual(next.profiles, library.profiles)
            XCTAssertEqual(next.subscriptions, [source])
            XCTAssertFalse(next.isRefreshing(profile))
            XCTAssertEqual(try Data(contentsOf: store.file), original)
        }
    }

    @MainActor func testDeletionDuringFetchCannotResurrectSubscription() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Network", url: address, dns: dns)
        let id = try XCTUnwrap(library.subscriptions.first?.id)
        weak var refreshing: Library?
        let second = Library(store: store) { [feed] _ in
            try await refreshing?.deleteSubscription(id)
            return Data(feed.utf8)
        }
        refreshing = second
        try await second.load()
        let tunnel = TunnelController { [] }
        await tunnel.load()
        do {
            try await second.refresh(id, changeError: tunnel.changeError(for:replacingWith:))
            XCTFail("Deleted subscription returned")
        } catch {
            XCTAssertEqual(error as? LibraryError, .changed)
        }
        try await library.load()
        XCTAssertTrue(library.profiles.isEmpty)
        XCTAssertTrue(library.subscriptions.isEmpty)
    }

    @MainActor func testSceneAndBackgroundLaunchCanOpenTheLibraryTogether() async throws {
        let writer = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await writer.load()
        try await writer.addSubscription(name: "Set", url: address, dns: dns)
        let id = try XCTUnwrap(writer.subscriptions.first?.id)
        try await writer.setAutoRefresh(true, for: id)
        let library = Library(store: store)
        let scene = Task { @MainActor in try await library.load() }
        let background = Task { @MainActor in try await library.ensureLoaded() }
        try await scene.value
        try await background.value
        XCTAssertFalse(library.busy)
        XCTAssertEqual(library.profiles, writer.profiles)
        XCTAssertEqual(library.nextAutoRefresh, writer.nextAutoRefresh)
    }

    @MainActor func testChangingOnlyDNSPriorityPersistsOneNewRevision() async throws {
        let library = Library(store: store)
        try await library.load()
        var saved = Profile(name: "Relay", server: "proxy.example", port: 1080, dns: "192.0.2.53,2001:db8::53")
        try await library.save(saved)
        saved.dns = "192.0.2.53, 2001:0DB8::53"
        try await library.save(ProfileImport.validate(saved))
        XCTAssertEqual(library.selected?.revision, 1)
        saved.dns = "2001:db8::53,192.0.2.53"
        try await library.save(saved)
        try await library.load()
        XCTAssertEqual(library.selected?.id, saved.id)
        XCTAssertEqual(library.selected?.revision, 2)
        XCTAssertEqual(library.selected?.dns, saved.dns)
    }

    @MainActor func testEncryptedDNSChangesRevisionAndSurvivesSubscriptionRefresh() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        var profile = Profile(name: "Relay", server: "proxy.example", port: 1080, dns: "tls://dns.example|192.0.2.53")
        try await library.save(profile)
        profile.dns = "https://dns.example/dns-query|192.0.2.53"
        try await library.save(profile)
        let direct = "direct+quic://dns.example|2001:db8::53,192.0.2.53"
        let preview = try await library.previewSubscription(name: "Set", url: address, dns: direct)
        XCTAssertTrue(ImportReview.subscription(preview).requiresDirectDNSConsent)
        try await library.apply(preview) { _, _ in nil }
        let saved = library.profiles
        XCTAssertEqual(saved.first?.revision, 2)
        XCTAssertEqual(saved.map(\.dns), [profile.dns, direct, direct])
        try await library.load()
        try await library.refresh(try XCTUnwrap(library.subscriptions.first?.id)) { _, _ in nil }
        XCTAssertEqual(library.profiles, saved)
    }

    func testSavedManualResolverMustBeCanonical() throws {
        var profile = Profile(name: "Local", server: "relay.example", port: 1080, dns: "2001:db8::53")
        func load(_ profile: Profile) throws -> LibrarySnapshot {
            try LibrarySnapshot.decode(JSONEncoder().encode(LibrarySnapshot(profiles: [profile])))
        }
        XCTAssertEqual(try load(profile).profiles, [profile])
        profile.dns = "2001:0DB8::53"
        XCTAssertThrowsError(try load(profile))
    }

    @MainActor func testSavedDNSMustBeCanonicalForSubscriptionAndProfiles() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Set", url: address, dns: "2001:DB8:0:0::53")
        let snapshot = try await store.read().0
        let encoded = try JSONEncoder().encode(snapshot)
        let json = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(json.contains("2001:db8::53"))
        let invalid = json.replacingOccurrences(of: "2001:db8::53", with: "2001:0DB8::53")
        XCTAssertThrowsError(try LibrarySnapshot.decode(Data(invalid.utf8)))
    }

    @MainActor func testInvalidAutomaticRefreshConsentNeverAuthorizesARequest() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try await library.load()
        try await library.addSubscription(name: "Set", url: address, dns: dns)
        let snapshot = try await store.read().0
        let encoded = try JSONEncoder().encode(snapshot)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var sources = try XCTUnwrap(root["subscriptions"] as? [[String: Any]])
        for value: Any in [1, "true", NSNull()] {
            sources[0]["dailyRefresh"] = value
            root["subscriptions"] = sources
            let data = try JSONSerialization.data(withJSONObject: root)
            XCTAssertThrowsError(try LibrarySnapshot.decode(data))
        }
    }

    @MainActor func testDailyRefreshRequiresPerSourceConsentAndUsesTheLastSuccessfulUpdate() async throws {
        var time = Date(timeIntervalSinceReferenceDate: 10_000)
        var paths: [String] = []
        let library = Library(store: store, now: { time }) { [feed] url in
            paths.append(url.path)
            return Data(feed.utf8)
        }
        try await library.ensureLoaded()
        let resolvers = "2001:db8::53,192.0.2.54"
        try await library.addSubscription(name: "First", url: address, dns: "2001:0DB8::53, 192.0.2.54")
        try await library.addSubscription(name: "Second", url: "https://example.org/other", dns: dns)
        let source = try XCTUnwrap(library.subscriptions.first)
        XCTAssertEqual(library.selected?.dns, resolvers)
        let selected = try XCTUnwrap(library.selected)
        XCTAssertFalse(source.autoRefresh)
        XCTAssertNil(library.nextAutoRefresh)
        try await library.setAutoRefresh(true, for: source.id)
        let next = Library(store: store, now: { time }) { url in
            paths.append(url.path)
            return Data("socks5://192.0.2.10:1080#Renamed".utf8)
        }
        try await next.ensureLoaded()
        XCTAssertEqual(next.subscriptions.map(\.autoRefresh), [true, false])
        XCTAssertEqual(next.profiles.map(\.dns), [resolvers, resolvers, dns, dns])
        XCTAssertEqual(next.nextAutoRefresh, time.addingTimeInterval(86_400))
        let tunnel = TunnelController { [] }
        time.addTimeInterval(86_399)
        await next.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertEqual(paths, ["/feed", "/other"])
        time.addTimeInterval(1)
        let success = await next.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertTrue(success)
        XCTAssertEqual(next.selectedID, selected.id)
        XCTAssertEqual(next.selected?.name, "Renamed")
        XCTAssertEqual(next.selected?.dns, resolvers)
        XCTAssertEqual(next.selected?.revision, selected.revision)
        XCTAssertEqual(next.subscriptions.first?.updatedAt, time)
        XCTAssertEqual(next.profiles.count, 3)
        await next.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertEqual(paths, ["/feed", "/other", "/feed"])
        time.addTimeInterval(300)
        try await next.refresh(source.id, changeError: tunnel.changeError(for:replacingWith:))
        XCTAssertEqual(next.nextAutoRefresh, time.addingTimeInterval(86_400))
        try await next.setAutoRefresh(false, for: source.id)
        try await library.load()
        XCTAssertNil(library.nextAutoRefresh)
        XCTAssertEqual(library.subscriptions.map(\.autoRefresh), [false, false])
        XCTAssertNil(try Data(contentsOf: store.file).range(of: Data("private-test-token".utf8)))
    }

    @MainActor func testBusyVPNDefersRefreshWithoutRecordingADownloadFailure() async throws {
        var time = Date()
        var reads = 0
        let library = Library(store: store, now: { time }) { [feed] _ in
            reads += 1
            return Data(feed.utf8)
        }
        try await library.load()
        try await library.addSubscription(name: "Proxy", url: address, dns: dns)
        try await library.setAutoRefresh(true, for: XCTUnwrap(library.subscriptions.first?.id))
        time.addTimeInterval(86_400)
        var loading = true
        var tunnel: TunnelController!
        tunnel = TunnelController {
            if loading {
                loading = false
                let result = await library.refreshDueSubscriptions(tunnel: tunnel)
                XCTAssertFalse(result)
                XCTAssertTrue(library.autoRefreshFailures.isEmpty)
                XCTAssertEqual(library.nextAutoRefresh, time)
            }
            return []
        }
        defer { tunnel = nil }
        await tunnel.load()
        XCTAssertFalse(loading)
        XCTAssertEqual(reads, 1)
        let result = await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertTrue(result)
        XCTAssertEqual(reads, 2)
    }

    @MainActor func testAutomaticRefreshChecksVPNBeforeDownloadAndAgainBeforeReplacingProfiles() async throws {
        var time = Date()
        var downloads = 0
        let library = Library(store: store, now: { time }) { [feed] _ in
            downloads += 1
            return Data((downloads == 1 ? feed : "socks5://192.0.2.7:3128").utf8)
        }
        try await library.load()
        try await library.addSubscription(name: "Set", url: address, dns: dns)
        let profile = try XCTUnwrap(library.selected)
        let id = try XCTUnwrap(profile.subscriptionID)
        try await library.setAutoRefresh(true, for: id)
        let original = try Data(contentsOf: store.file)
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        var reads = 0
        let tunnel = TunnelController {
            reads += 1
            if reads == 1 { throw LibraryError.storage }
            return reads == 2 ? [] : [manager]
        }
        time.addTimeInterval(86_400)
        let unavailable = await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertFalse(unavailable)
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(library.autoRefreshFailures, [id])
        XCTAssertEqual(library.nextAutoRefresh, time.addingTimeInterval(3_600))
        time.addTimeInterval(3_600)
        let installed = await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertFalse(installed)
        XCTAssertEqual(downloads, 2)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(library.selected, profile)
        XCTAssertEqual(try Data(contentsOf: store.file), original)
    }

    @MainActor func testFailedAutomaticRefreshDoesNotStarveAnotherFeedOrRetryImmediately() async throws {
        var time = Date()
        var broken = false
        var requests = 0
        let library = Library(store: store, now: { time }) { [feed] url in
            requests += 1
            if broken && url.path == "/feed" { return Data("invalid".utf8) }
            return Data(feed.utf8)
        }
        try await library.load()
        try await library.addSubscription(name: "First", url: address, dns: dns)
        try await library.addSubscription(name: "Second", url: "https://example.org/other", dns: dns)
        for source in library.subscriptions { try await library.setAutoRefresh(true, for: source.id) }
        let first = try XCTUnwrap(library.subscriptions.first)
        let tunnel = TunnelController { [] }
        broken = true
        time.addTimeInterval(86_400)
        let success = await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertFalse(success)
        XCTAssertEqual(library.subscriptions.map(\.updatedAt), [first.updatedAt, time])
        XCTAssertEqual(library.autoRefreshFailures, [first.id])
        time.addTimeInterval(3_599)
        await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertEqual(requests, 4)
        broken = false
        time.addTimeInterval(1)
        let recovered = await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertTrue(recovered)
        XCTAssertEqual(requests, 5)
        XCTAssertTrue(library.autoRefreshFailures.isEmpty)
        XCTAssertEqual(library.subscriptions.first?.updatedAt, time)
    }

    @MainActor func testRevokingConsentAndCancellingDuringDownloadPreventAutomaticCommit() async throws {
        var time = Date()
        let tunnel = TunnelController { [] }
        var downloads = 0
        weak var current: Library?
        var task: Task<Bool, Never>?
        let library = Library(store: store, now: { time }) { [feed] _ in
            downloads += 1
            if downloads == 1 { return Data(feed.utf8) }
            let active = try XCTUnwrap(current)
            let source = try XCTUnwrap(active.subscriptions.first)
            XCTAssertTrue(active.isRefreshing(source))
            let duplicate = await active.refreshDueSubscriptions(tunnel: tunnel)
            XCTAssertFalse(duplicate)
            if downloads == 2 { try await active.setAutoRefresh(false, for: source.id) }
            else { task?.cancel() }
            return Data("socks5://192.0.2.7:3128".utf8)
        }
        current = library
        try await library.load()
        try await library.addSubscription(name: "Set", url: address, dns: dns)
        let original = library.profiles
        let source = try XCTUnwrap(library.subscriptions.first)
        try await library.setAutoRefresh(true, for: source.id)
        time.addTimeInterval(86_400)
        await library.refreshDueSubscriptions(tunnel: tunnel)
        XCTAssertNil(library.nextAutoRefresh)
        XCTAssertEqual(library.profiles, original)
        try await library.setAutoRefresh(true, for: source.id)
        let saved = try Data(contentsOf: store.file)
        task = Task { @MainActor in await library.refreshDueSubscriptions(tunnel: tunnel) }
        let result = await task?.value
        XCTAssertEqual(result, false)
        XCTAssertEqual(downloads, 3)
        XCTAssertEqual(try Data(contentsOf: store.file), saved)
        XCTAssertFalse(library.isRefreshing(source))
        XCTAssertTrue(library.autoRefreshFailures.isEmpty)
        XCTAssertEqual(library.profiles, original)
    }

    func testExactSubscriptionLimits() async throws {
        var bytes = Data(feed.utf8)
        bytes.append(Data(repeating: 32, count: SubscriptionFeed.byteLimit - bytes.count))
        let padded = try await parser.parse(bytes, source: UUID(), dns: dns).profiles
        XCTAssertEqual(padded.count, 2)

        let links = (1...1_000).map { "socks5://192.0.2.20:\($0)" }.joined(separator: "\n")
        let profiles = try await parser.parse(Data(links.utf8), source: UUID(), dns: dns).profiles
        XCTAssertEqual(profiles.count, 1_000)
        let tooMany = links + "\nsocks5://192.0.2.20:1001"
        do {
            _ = try await parser.parse(Data(tooMany.utf8), source: UUID(), dns: dns)
            XCTFail("The profile count exceeded the limit")
        } catch {
            XCTAssertEqual(error as? LibraryError, .capacity)
        }
    }

    @MainActor func testDamagedLibraryCanOnlyResetTheConfirmedRevision() async throws {
        let library = Library(store: store)
        try await library.load()
        let first = Profile(name: "First", server: "192.0.2.2", port: 1080, dns: dns)
        try await library.save(first)
        let intact = try Data(contentsOf: store.file)
        await expect(.changed) { try await library.resetAfterConfirmation() }

        var damaged = intact
        damaged[0] ^= 1
        try damaged.write(to: store.file)
        await expect(.damaged) { try await library.load() }
        XCTAssertTrue(library.canReset)
        XCTAssertEqual(try Data(contentsOf: store.file), damaged)

        damaged[1] ^= 1
        try damaged.write(to: store.file)
        await expect(.changed) { try await library.resetAfterConfirmation() }
        XCTAssertEqual(try Data(contentsOf: store.file), damaged)
        await expect(.damaged) { try await library.load() }
        try intact.write(to: store.file)
        await expect(.changed) { try await library.resetAfterConfirmation() }
        try await library.load()
        XCTAssertEqual(library.selected, first)
        XCTAssertFalse(library.canReset)
    }

    @MainActor func testLegacySnapshotOpensAndNewerVersionCannotBeReset() async throws {
        let profile = Profile(name: "Legacy", server: "192.0.2.2", port: 1080, dns: dns)
        try await store.seedLibrary("""
        {"profiles":[{"id":"\(profile.id)","name":"Legacy","server":"192.0.2.2","port":1080,"dns":"\(dns)"}],
         "subscriptions":[],"selectedID":"\(profile.id)"}
        """)
        let library = Library(store: store)
        try await library.load()
        XCTAssertEqual(library.selected, profile)
        try await store.seedLibrary(#"{"version":3,"profiles":[],"subscriptions":[]}"#)
        let before = try Data(contentsOf: store.file)
        await expect(.incompatible) { try await library.load() }
        XCTAssertFalse(library.canReset)
        await expect(.changed) { try await library.resetAfterConfirmation() }
        XCTAssertEqual(try Data(contentsOf: store.file), before)
    }

    @MainActor func testStaleWriterCannotReplaceNewerLibrary() async throws {
        let first = Library(store: store)
        let second = Library(store: store)
        try await first.load()
        try await second.load()
        let saved = Profile(name: "First", server: "192.0.2.2", port: 1080, dns: dns)
        let stale = Profile(name: "Second", server: "192.0.2.3", port: 1080, dns: dns)
        try await first.save(saved)
        await expect(.changed) { try await second.save(stale) }
        XCTAssertTrue(second.profiles.isEmpty)
        XCTAssertFalse(second.busy)
        try await second.load()
        XCTAssertEqual(second.profiles, [saved])
    }

    @MainActor func testCancelledMutationLeavesSelectionAndFileUnchanged() async throws {
        let library = Library(store: store)
        try await library.load()
        let profile = Profile(name: "Keep", server: "192.0.2.2", port: 1080, dns: dns)
        try await library.save(profile)
        let before = try Data(contentsOf: store.file)
        let task = Task { @MainActor in try await library.deleteProfile(profile.id) }
        task.cancel()
        do {
            try await task.value
            XCTFail("The cancelled deletion succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(library.busy)
        XCTAssertEqual(library.selected, profile)
        XCTAssertEqual(try Data(contentsOf: store.file), before)
    }

    @MainActor private func expect(_ expected: LibraryError, file: StaticString = #filePath, line: UInt = #line,
                                   _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LibraryError, expected, file: file, line: line)
        }
    }
}

extension LibraryTests {
    @MainActor func testBackgroundRefreshUsesHostIdentifierAndDefersOverdueRequests() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let request = RefreshDelegate.request(for: now.addingTimeInterval(-60), now: now)
        let allowed = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        XCTAssertEqual(allowed, [request.identifier])
        XCTAssertEqual(request.earliestBeginDate, now.addingTimeInterval(900))
        let later = now.addingTimeInterval(86400)
        XCTAssertEqual(RefreshDelegate.request(for: later, now: now).earliestBeginDate, later)
    }
}
