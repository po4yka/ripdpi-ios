import Security
import XCTest
@testable import RIPDPI

final class LibraryTests: XCTestCase {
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
        if FileManager.default.fileExists(atPath: store.directory.path) {
            try FileManager.default.removeItem(at: store.directory)
        }
    }

    func testImportFormatsAndLabels() throws {
        let source = UUID()
        for data in [Data(feed.utf8), Data(feed.utf8).base64EncodedData()] {
            let profiles = try SubscriptionFeed.parse(data, source: source, dns: dns)
            XCTAssertEqual(profiles.map(\.name), ["Alpha", "Beta"])
            XCTAssertEqual(profiles.map(\.server), ["192.0.2.10", "192.0.2.20"])
            XCTAssertTrue(profiles.allSatisfy { $0.port == 1080 && $0.dns == dns && $0.subscriptionID == source })
        }
        let json = #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":2080,"tag":"Site A","version":"5"}]}"#
        let list = try SubscriptionFeed.parse(Data(json.utf8), source: source, dns: dns)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.name, "Site A")
        XCTAssertEqual(list.first?.port, 2080)
    }

    func testRejectInvalidOrUnsupportedProfilesWithoutPartialImport() {
        for value in [
            "", "https://example.org", "socks5://192.0.2.1:1080?udp=false", "socks5://name:secret@192.0.2.1:1080",
            "socks5://hostname:1080", "socks5://192.0.2.53:1080", "socks5://192.0.2.1:0", "socks5://10.77.0.1:1080",
            feed + "\nsocks5://192.0.2.10:1080", feed + "\ninvalid",
            #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":true}]}"#,
            #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1,"version":"4"}]}"#,
            #"{"outbounds":[{"type":"socks","server":"192.0.2.9","server_port":1,"password":"secret"}]}"#
        ] {
            XCTAssertThrowsError(try SubscriptionFeed.parse(Data(value.utf8), source: UUID(), dns: dns))
        }
        let oversized = Data(count: SubscriptionFeed.byteLimit + 1)
        XCTAssertThrowsError(try SubscriptionFeed.parse(oversized, source: UUID(), dns: dns)) {
            XCTAssertEqual($0 as? LibraryError, .capacity)
        }
        for url in ["http://example.org", "https://user:password@example.org", "https://example.org#fragment", "https://"] {
            XCTAssertThrowsError(try SubscriptionFeed.address(url))
        }
    }

    @MainActor func testSaveSelectAndDeleteAfterRestart() async throws {
        let library = Library(store: store)
        var first = Profile(name: "Home", server: "192.0.2.2", port: 1080, dns: dns)
        let second = Profile(name: "Office", server: "192.0.2.3", port: 2080, dns: dns)
        XCTAssertThrowsError(try library.save(first))
        try library.load()
        try library.save(first)
        try library.save(second)
        XCTAssertEqual(library.selected, first)
        first.name = "Updated"
        try library.save(first)
        try library.select(second.id)
        let reopened = Library(store: store)
        try reopened.load()
        XCTAssertEqual(reopened.profiles, [first, second])
        XCTAssertEqual(reopened.selected, second)
        try reopened.deleteProfile(second.id)
        XCTAssertNil(reopened.selectedID)
        XCTAssertEqual(reopened.profiles, [first])
        XCTAssertThrowsError(try reopened.select(second.id))
    }

    @MainActor func testKeyLossNeverReplacesTheLibrary() async throws {
        let library = Library(store: store)
        try library.load()
        var profile = Profile(name: "Private endpoint", server: "192.0.2.8", port: 1080, dns: dns)
        try library.save(profile)
        let before = try Data(contentsOf: store.file)
        XCTAssertNil(before.range(of: Data(profile.name.utf8)))
        XCTAssertEqual(SecItemDelete(store.keyQuery as CFDictionary), errSecSuccess)
        profile.name = "Do not persist"
        XCTAssertThrowsError(try library.save(profile))
        XCTAssertEqual(library.selected?.name, "Private endpoint")
        XCTAssertThrowsError(try library.load())
        XCTAssertThrowsError(try library.deleteProfile(profile.id))
        XCTAssertEqual(try Data(contentsOf: store.file), before)
    }

    @MainActor func testRefreshPreservesIdentityAndFailureRetainsOldState() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try library.load()
        try await library.addSubscription(name: "Network", url: address, dns: dns)
        let id = try XCTUnwrap(library.subscriptions.first?.id)
        let beta = try XCTUnwrap(library.profiles.last)
        try library.select(beta.id)
        XCTAssertThrowsError(try library.deleteProfile(beta.id))
        XCTAssertThrowsError(try library.save(beta))
        XCTAssertNil(try Data(contentsOf: store.file).range(of: Data("private-test-token".utf8)))

        let invalid = Library(store: store) { _ in Data("socks5://192.0.2.4:1080\ninvalid".utf8) }
        try invalid.load()
        do {
            try await invalid.refresh(id)
            XCTFail("Partial refresh succeeded")
        } catch {
            XCTAssertEqual(error as? LibraryError, .format)
        }
        XCTAssertEqual(invalid.subscriptions, library.subscriptions)
        XCTAssertEqual(invalid.profiles, library.profiles)
        let next = Library(store: store) { _ in Data("socks5://192.0.2.20:1080#Renamed".utf8) }
        try next.load()
        XCTAssertEqual(next.selected, beta)
        try await next.refresh(id)
        XCTAssertEqual(next.profiles.count, 1)
        XCTAssertEqual(next.selectedID, beta.id)
        XCTAssertEqual(next.selected?.name, "Renamed")
        try next.deleteSubscription(id)
        XCTAssertTrue(next.profiles.isEmpty)
        XCTAssertTrue(next.subscriptions.isEmpty)
        XCTAssertNil(next.selected)
    }

    @MainActor func testInvalidDNSDoesNotConsumeSubscriptionURL() async throws {
        let library = Library(store: store) { _ in
            XCTFail("Invalid DNS must fail before making a request")
            return Data()
        }
        try library.load()
        for invalid in ["", "127.0.0.1", "example.org", "10.77.0.1", "169.254.1.1"] {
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
        try library.load()
        try await library.addSubscription(name: "Home", url: address, dns: dns)
        let source = try XCTUnwrap(library.subscriptions.first)
        let next = Library(store: store) { _ in Data("socks5://192.0.2.3:1080".utf8) }
        try next.load()
        do {
            let profile = try XCTUnwrap(next.selected)
            try await next.refresh(source.id) {
                XCTAssertTrue(next.isRefreshing(profile))
                return false
            }
            XCTFail("The session now owns a profile")
        } catch {
            XCTAssertEqual(error as? LibraryError, .changed)
        }
        try next.load()
        XCTAssertEqual(next.profiles, library.profiles)
        XCTAssertEqual(next.subscriptions, [source])
        XCTAssertFalse(next.isRefreshing(try XCTUnwrap(next.selected)))
    }

    @MainActor func testDeletionDuringFetchCannotResurrectSubscription() async throws {
        let library = Library(store: store) { [feed] _ in Data(feed.utf8) }
        try library.load()
        try await library.addSubscription(name: "Network", url: address, dns: dns)
        let id = try XCTUnwrap(library.subscriptions.first?.id)
        weak var refreshing: Library?
        let second = Library(store: store) { [feed] _ in
            try await MainActor.run { try refreshing?.deleteSubscription(id) }
            return Data(feed.utf8)
        }
        refreshing = second
        try second.load()
        do {
            try await second.refresh(id)
            XCTFail("Deleted subscription returned")
        } catch {
            XCTAssertEqual(error as? LibraryError, .changed)
        }
        try library.load()
        XCTAssertTrue(library.profiles.isEmpty)
        XCTAssertTrue(library.subscriptions.isEmpty)
    }
}
