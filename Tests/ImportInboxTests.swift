import XCTest
@testable import RIPDPI

final class ImportInboxTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var directory: URL { root.appending(path: "ImportInbox") }
    private var pending: URL { directory.appending(path: "pending") }
    private let bytes = Data("https://example.org/feed?token=private".utf8)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testOnePendingItemAcrossProcessesAndOneConsumption() throws {
        let writer = ImportInbox(container: root)
        let reader = ImportInbox(container: root)
        XCTAssertNil(try reader.take())
        try writer.put(bytes)
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: pending.path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
        #endif
        XCTAssertThrowsError(try writer.put(Data([7]))) {
            XCTAssertEqual($0 as? ImportInbox.Failure, .occupied)
        }
        XCTAssertEqual(try reader.take(), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertNil(try writer.take())
    }

    func testSizeLimitAppliesOnBothSides() throws {
        let inbox = ImportInbox(container: root)
        XCTAssertEqual(ImportInbox.byteLimit, SubscriptionFeed.byteLimit)
        let limit = Data(repeating: 0x41, count: ImportInbox.byteLimit)
        XCTAssertThrowsError(try inbox.put(Data()))
        XCTAssertThrowsError(try inbox.put(limit + Data([0])))
        try inbox.put(limit)
        XCTAssertEqual(try inbox.take(), limit)
        try Data(repeating: 0x41, count: ImportInbox.byteLimit + 1024).write(to: pending)
        XCTAssertThrowsError(try inbox.take())
        XCTAssertNil(try inbox.take())
    }

    func testClockRollbackExpiryAndAbandonedWriteNeverImportOldData() throws {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        let inbox = ImportInbox(container: root) { time }
        try inbox.put(bytes)
        time.addTimeInterval(-1)
        XCTAssertNil(try inbox.take())
        try inbox.put(bytes)
        time.addTimeInterval(ImportInbox.lifetime)
        XCTAssertNil(try inbox.take())
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        try inbox.put(bytes)
        time.addTimeInterval(ImportInbox.lifetime + 1)
        try inbox.put(Data([8]))
        XCTAssertEqual(try inbox.take(), Data([8]))
        let staging = directory.appending(path: "staging")
        try bytes.write(to: staging)
        XCTAssertNil(try inbox.take())
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testModifiedOrTruncatedPayloadFailsClosed() throws {
        let inbox = ImportInbox(container: root)
        for truncate in [false, true] {
            try inbox.put(bytes)
            var data = try Data(contentsOf: pending)
            if truncate { data.removeLast() }
            else { data[data.count / 2] ^= 1 }
            try data.write(to: pending)
            XCTAssertThrowsError(try inbox.take()) {
                XCTAssertEqual($0 as? ImportInbox.Failure, .invalid)
            }
            XCTAssertNil(try inbox.take())
        }
    }

    func testSymbolicAndHardLinksCannotReadOrDestroyTheirTarget() throws {
        let inbox = ImportInbox(container: root)
        try inbox.put(bytes)
        let other = root.appending(path: "other")
        try FileManager.default.moveItem(at: pending, to: other)
        let original = try Data(contentsOf: other)
        try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: other)
        XCTAssertThrowsError(try inbox.take())
        XCTAssertEqual(try Data(contentsOf: other), original)
        try FileManager.default.linkItem(at: other, to: pending)
        XCTAssertThrowsError(try inbox.take())
        XCTAssertEqual(try Data(contentsOf: other), original)
        XCTAssertNil(try inbox.take())
    }

    func testInboxDirectoryCannotBeRedirected() throws {
        let other = root.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: other)
        let inbox = ImportInbox(container: root)
        XCTAssertThrowsError(try inbox.put(bytes))
        XCTAssertThrowsError(try inbox.take())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    func testConcurrentConsumersCannotBothReceiveTheMessage() async throws {
        let inbox = ImportInbox(container: root)
        try inbox.put(bytes)
        let received = await withTaskGroup(of: Data?.self) { group in
            for _ in 0..<8 { group.addTask { try? inbox.take() } }
            var results = [Data]()
            for await item in group {
                if let item { results.append(item) }
            }
            return results
        }
        XCTAssertEqual(received, [bytes])
        XCTAssertNil(try inbox.take())
    }

    func testRestartAfterClaimNeverReplaysTheInterruptedRead() throws {
        let writer = ImportInbox(container: root)
        try writer.put(bytes)
        let claimed = directory.appending(path: "consuming")
        try FileManager.default.moveItem(at: pending, to: claimed)
        let reader = ImportInbox(container: root)
        XCTAssertNil(try reader.take())
        XCTAssertFalse(FileManager.default.fileExists(atPath: claimed.path))
        try writer.put(Data([1]))
        XCTAssertEqual(try reader.take(), Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claimed.path))
    }

    func testCancellationBeforeClaimLeavesPendingItemIntact() async throws {
        let inbox = ImportInbox(container: root)
        try inbox.put(bytes)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try inbox.take()
        }
        do {
            _ = try await task.value
            XCTFail("Read cancelled before the claim")
        } catch is CancellationError {}
        XCTAssertEqual(try inbox.take(), bytes)
        XCTAssertNil(try inbox.take())
    }
}
