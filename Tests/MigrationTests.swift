import CryptoKit
import Security
import XCTest
@testable import RIPDPI

extension LibraryStore {
    // Use the production key and an independent payload. Changes to Codable must not change the v1 fixtures.
    func seedLibrary(_ json: String) throws {
        if !FileManager.default.fileExists(atPath: file.path) {
            _ = try write(LibrarySnapshot(), replacing: nil)
        }
        let key = try testKey()
        let sealed = try AES.GCM.seal(Data(json.utf8), using: key)
        try XCTUnwrap(sealed.combined).write(to: file, options: [.atomic, .completeFileProtection])
    }

    fileprivate func payload() throws -> Data {
        let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        return try AES.GCM.open(sealed, using: testKey())
    }

    private func testKey() throws -> SymmetricKey {
        var query = keyQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        return SymmetricKey(data: try XCTUnwrap(result as? Data))
    }
}

final class MigrationTests: XCTestCase {
    private let dns = "192.0.2.53"
    private let store = LibraryStore(
        directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
        account: UUID().uuidString
    )
    private let source = UUID()
    private let local = UUID()
    private let managed = UUID()

    private var legacy: String {
        """
        {"version":1,"profiles":[
          {"id":"\(managed)","name":"East","server":"192.0.2.9","port":80,"dns":"\(dns)","subscriptionID":"\(source)"},
          {"id":"\(local)","name":"West","server":"192.0.2.9","port":80,"dns":"\(dns)"}
         ],"selectedID":"\(local)","subscriptions":[
          {"id":"\(source)","name":"Set","updatedAt":12345,"url":"https://example.org/old?token=secret","dns":"\(dns)"}
         ]}
        """
    }

    override func tearDownWithError() throws {
        let status = SecItemDelete(store.keyQuery as CFDictionary)
        XCTAssertTrue(status == errSecSuccess || status == errSecItemNotFound)
        let directory = store.file.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    @MainActor func testVersionOneMigratesOnFirstSaveAndPreservesSelectionAndOwnership() async throws {
        try await store.seedLibrary(legacy)
        let original = try Data(contentsOf: store.file)
        let library = Library(store: store)
        try await library.load()
        XCTAssertEqual(try Data(contentsOf: store.file), original)
        XCTAssertEqual(library.profiles.map(\.id), [managed, local])
        XCTAssertEqual(library.profiles.map(\.origin), [.subscription, .manual])
        XCTAssertEqual(library.profiles.map(\.subscriptionID), [source, nil])
        XCTAssertEqual(library.selectedID, local)
        XCTAssertEqual(library.subscriptions.first?.host, "example.org")
        var changed = try XCTUnwrap(library.selected)
        changed.name = "Home"
        try await library.save(changed)
        let raw = try await store.payload()
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(payload["version"] as? Int, 2)
        let profiles = try XCTUnwrap(payload["profiles"] as? [[String: Any]])
        XCTAssertEqual(profiles.map { $0["schemaVersion"] as? Int }, [2, 2])
        XCTAssertEqual(profiles.map { $0["revision"] as? Int }, [1, 1])
        XCTAssertEqual(profiles.map { $0["transport"] as? String }, ["socks5", "socks5"])
        XCTAssertEqual(profiles.map { $0["routePolicy"] as? String }, ["defaultRoutes", "defaultRoutes"])
        XCTAssertNil(try Data(contentsOf: store.file).range(of: Data("token=secret".utf8)))
        try await library.load()
        XCTAssertEqual(library.profiles.map(\.id), [managed, local])
        XCTAssertEqual(library.selectedID, local)
        XCTAssertEqual(library.selected?.name, "Home")
        XCTAssertEqual(library.profiles.first?.subscriptionID, source)
        changed.port = 443
        try await library.save(changed)
        try await library.load()
        XCTAssertEqual(library.selected?.revision, 2)
    }

    @MainActor func testLegacyAddressesRemainRemovableButCannotBeFetched() async throws {
        for host in ["%65xample.org", "example.org:"] {
            try await store.seedLibrary(legacy.replacingOccurrences(of: "example.org", with: host))
            let library = Library(store: store) { _ in
                XCTFail("Fetched an unsafe legacy URL")
                return Data()
            }
            try await library.load()
            XCTAssertEqual(library.selectedID, local)
            try await library.select(managed)
            try await library.load()
            XCTAssertEqual(library.selectedID, managed)
            do {
                _ = try await library.previewRefresh(source) { _, _ in nil }
                XCTFail("Accepted an unsafe legacy URL")
            } catch { XCTAssertEqual(error as? LibraryError, .url) }
            try await library.deleteSubscription(source)
            XCTAssertTrue(library.subscriptions.isEmpty)
            XCTAssertEqual(library.profiles.map(\.id), [local])
        }
    }

    @MainActor func testInterruptedOrOutOfSpaceMigrationLeavesLegacyFileIntact() async throws {
        try await store.seedLibrary(legacy)
        let original = try Data(contentsOf: store.file)
        for interrupted in [false, true] {
            let failing = await LibraryStore(directory: store.directory, account: store.account) { data, file in
                if interrupted {
                    try data.prefix(16).write(to: file.appendingPathExtension("partial"))
                    throw CancellationError()
                }
                throw CocoaError(.fileWriteOutOfSpace)
            }
            let library = Library(store: failing)
            try await library.load()
            do {
                try await library.select(managed)
                XCTFail("The failed migration was committed")
            } catch {
                if interrupted { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? LibraryError, .storage) }
            }
            XCTAssertEqual(library.selectedID, local)
            XCTAssertEqual(try Data(contentsOf: store.file), original)
            try await library.load()
            XCTAssertEqual(library.selectedID, local)
        }
    }

    @MainActor func testInvalidLegacyAndFutureRecordsNeverReplaceOrResetTheOriginal() async throws {
        for input in [
            legacy.replacingOccurrences(of: managed.uuidString, with: local.uuidString),
            legacy.replacingOccurrences(of: "\"selectedID\":\"\(local)\"", with: "\"selectedID\":\"\(UUID())\""),
            legacy.replacingOccurrences(of: "\"subscriptionID\":\"\(source)\"", with: "\"subscriptionID\":\"\(UUID())\""),
            legacy.replacingOccurrences(of: "\"version\":1", with: "\"version\":true"),
            legacy.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            legacy.replacingOccurrences(of: "\"port\":80", with: "\"port\":80,\"password\":\"private\"")
        ] {
            try await store.seedLibrary(input)
            let original = try Data(contentsOf: store.file)
            let library = Library(store: store)
            do {
                try await library.load()
                XCTFail("Accepted an invalid snapshot")
            } catch { XCTAssertEqual(error as? LibraryError, .incompatible) }
            XCTAssertFalse(library.canReset)
            XCTAssertEqual(try Data(contentsOf: store.file), original)
        }
    }

    @MainActor func testLocalImportIsAtomicAndRejectsDuplicatesAndUnexpectedSecrets() async throws {
        let library = Library(store: store)
        try await library.load()
        let first = Profile(name: "First", server: "192.0.2.1", port: 1080, dns: dns)
        let second = Profile(name: "Second", server: "192.0.2.2", port: 1080, dns: dns)
        try await library.importProfiles([first])
        let original = try Data(contentsOf: store.file)
        var invalid = first
        invalid.secretReference = UUID()
        XCTAssertThrowsError(try invalid.validatedProtocol())
        invalid.id = UUID()
        invalid.port += 1
        let duplicate = Profile(name: "Other", server: first.server, port: first.port, dns: "192.0.2.55")
        for batch in [[second, duplicate], [second, second], [second, invalid], Array(repeating: second, count: 1_000)] {
            do {
                try await library.importProfiles(batch)
                XCTFail("Accepted a conflicting batch")
            } catch { XCTAssertTrue(error is LibraryError) }
            XCTAssertEqual(try Data(contentsOf: store.file), original)
            XCTAssertEqual(library.profiles.map(\.id), [first.id])
        }
        try await library.importProfiles([second])
        try await library.load()
        XCTAssertEqual(library.profiles.map(\.id), [first.id, second.id])
        XCTAssertEqual(library.profiles.map(\.origin), [.imported, .imported])
        XCTAssertEqual(library.selectedID, first.id)
    }

    @MainActor func testPreviewWritesOnlyAfterApplyAndCannotOverwriteNewerLibrary() async throws {
        var downloads = 0
        let library = Library(store: store) { _ in
            downloads += 1
            return Data("socks5://192.0.2.1:1080#Server".utf8)
        }
        try await library.load()
        let preview = try await library.previewSubscription(name: "Set", url: "https://example.org/t?secret", dns: dns)
        XCTAssertEqual(preview.host, "example.org")
        XCTAssertTrue(preview.adding)
        XCTAssertTrue(library.profiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.file.path))
        try await library.apply(preview) { _, _ in nil }
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(library.profiles, preview.profiles)
        let id = try XCTUnwrap(library.subscriptions.first?.id)
        let update = try await library.previewRefresh(id) { _, _ in nil }
        XCTAssertFalse(update.adding)
        XCTAssertEqual(update.previous, preview.profiles)
        let original = try Data(contentsOf: store.file)
        do {
            try await library.apply(update) { _, _ in "VPN changed" }
            XCTFail("Bypassed the final VPN check")
        } catch { XCTAssertEqual(error as? LibraryError, .blocked("VPN changed")) }
        XCTAssertEqual(try Data(contentsOf: store.file), original)
        try await library.deleteSubscription(id)
        do {
            try await library.apply(update) { _, _ in nil }
            XCTFail("A stale preview recreated the subscription")
        } catch { XCTAssertEqual(error as? LibraryError, .changed) }
        XCTAssertTrue(library.profiles.isEmpty)
        XCTAssertEqual(downloads, 2)
    }
}
