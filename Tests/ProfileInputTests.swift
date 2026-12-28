import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest
@testable import RIPDPI

final class ProfileInputTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let link = "socks5://192.0.2.15:1080#Office"

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testFilePasteAndScannedTextPreserveTheSameBytes() async throws {
        let bytes = Data(link.utf8)
        for name in ["feed.txt", "config.CONF", "profiles.json"] {
            let file = directory.appending(path: name)
            try bytes.write(to: file)
            let loaded = try await ProfileInput.readFile(file)
            XCTAssertEqual(loaded, bytes)
        }
        XCTAssertEqual(try ProfileInput.text([link]), bytes)
        XCTAssertEqual(try scanned(bytes), bytes)
    }

    func testTrojanQRCodePasteAndFileReachTheSamePrivateReview() async throws {
        let uri = "trojan://Private%40Pass@ReLay.example.:443?sni=edge.example#Lab"
        let bytes = Data(uri.utf8)
        let file = directory.appending(path: "feed.txt")
        try bytes.write(to: file)
        let loaded = try await ProfileInput.readFile(file)
        for source in [try scanned(bytes), try ProfileInput.text([uri]), loaded] {
            XCTAssertNil(try ProfileImport.subscriptionURL(source))
            let batch = try ProfileImport.batch(source, dns: "192.0.2.53")
            let review = ImportReview.batch(batch)
            XCTAssertEqual(review.profiles.count, 1)
            let profile = try XCTUnwrap(review.profiles.first)
            XCTAssertEqual(profile.name, "Lab")
            XCTAssertEqual(profile.endpoint, "relay.example:443")
            XCTAssertEqual(profile.transport, .trojan)
            XCTAssertEqual(profile.origin, .imported)
            XCTAssertEqual(batch.secrets[profile.id], TrojanSecret(serverName: "edge.example", password: "Private@Pass"))
            let encoded = String(decoding: try JSONEncoder().encode(review.profiles), as: UTF8.self)
            for sensitive in ["Private", "edge.example", "trojan://"] {
                XCTAssertFalse(encoded.contains(sensitive))
            }
        }
    }

    func testScannedProfileNeedsReviewForDirectDNS() throws {
        let value = "direct+quic://dns.example|2001:db8::53,192.0.2.53"
        let batch = try ProfileImport.batch(scanned(Data(link.utf8)), dns: value)
        XCTAssertEqual(batch.profiles.first?.dns, value)
        XCTAssertTrue(ImportReview.batch(batch).requiresDirectDNSConsent)
    }

    func testIPv6TrojanQRCodeKeepsBracketsOnlyInTheDisplayedEndpoint() throws {
        let bytes = Data("trojan://private@[2001:DB8::8]:443?sni=edge.example#Lab".utf8)
        let batch = try ProfileImport.batch(scanned(bytes), dns: "2001:0DB8::53, 192.0.2.54")
        let profile = try XCTUnwrap(ImportReview.batch(batch).profiles.first)
        XCTAssertEqual(profile.dns, "2001:db8::53,192.0.2.54")
        XCTAssertEqual(profile.server, "2001:db8::8")
        XCTAssertEqual(profile.endpoint, "[2001:db8::8]:443")
        XCTAssertEqual(batch.secrets[profile.id], TrojanSecret(serverName: "edge.example", password: "private"))
        let saved = try JSONEncoder().encode(profile)
        XCTAssertNil(saved.range(of: Data("private".utf8)))
        XCTAssertNil(saved.range(of: Data("edge.example".utf8)))
    }

    private func scanned(_ bytes: Data) throws -> Data {
        let qr = CIFilter.qrCodeGenerator()
        qr.message = bytes
        let code = try XCTUnwrap(qr.outputImage)
        let extent = code.extent.insetBy(dx: -6, dy: -6)
        let image = code.composited(over: CIImage(color: .white).cropped(to: extent))
            .transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let photo = directory.appending(path: "qr.png")
        try CIContext().writePNGRepresentation(of: image, to: photo, format: .RGBA8,
                                               colorSpace: CGColorSpaceCreateDeviceRGB())
        return try ProfileInput.qrCode(in: photo)
    }

    func testDamagedPhotoAndImageWithoutACodeAreRejected() throws {
        let file = directory.appending(path: "photo.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: file)
        XCTAssertThrowsError(try ProfileInput.qrCode(in: file)) {
            XCTAssertEqual($0 as? ProfileInput.Failure, .qr)
        }
        let blank = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 256, height: 256))
        try CIContext().writePNGRepresentation(of: blank, to: file, format: .RGBA8,
                                               colorSpace: CGColorSpaceCreateDeviceRGB())
        XCTAssertThrowsError(try ProfileInput.qrCode(in: file)) {
            XCTAssertEqual($0 as? ProfileInput.Failure, .qr)
        }
    }

    func testPasteRejectsEmptyOrMultipleItemsAndCountsBytes() throws {
        for values in [[], [""], [link, link]] {
            XCTAssertThrowsError(try ProfileInput.text(values))
        }
        let limit = String(repeating: "я", count: SubscriptionFeed.byteLimit / 2)
        XCTAssertEqual(try ProfileInput.text([limit]).count, SubscriptionFeed.byteLimit)
        XCTAssertThrowsError(try ProfileInput.text([limit + "X"])) {
            XCTAssertEqual($0 as? ProfileInput.Failure, .size)
        }
    }

    func testCannotReadNonFilesInvalidImagesOrEmptyFiles() async throws {
        let file = directory.appending(path: "empty.txt")
        try Data().write(to: file)
        let invalid = directory.appending(path: "private.png")
        try Data(link.utf8).write(to: invalid)
        XCTAssertThrowsError(try ProfileInput.qrCode(in: invalid))
        let folder = directory.appending(path: "folder.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let remote = try XCTUnwrap(URL(string: "https://example.test/subscription.txt"))
        for url in [remote, folder, invalid, file, directory.appending(path: "missing.txt")] {
            do {
                _ = try await ProfileInput.readFile(url)
                XCTFail("Unexpected file accepted")
            } catch {
                XCTAssertEqual(error as? ProfileInput.Failure, .file)
                XCTAssertFalse(error.localizedDescription.contains("private.png"))
            }
        }
    }

    func testFileSizeLimitAndCancellationKeepSourceIntact() async throws {
        let file = directory.appending(path: "feed.txt")
        let limit = Data(repeating: 65, count: SubscriptionFeed.byteLimit)
        try limit.write(to: file)
        let loaded = try await ProfileInput.readFile(file)
        XCTAssertEqual(loaded, limit)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProfileInput.readFile(file)
        }
        do {
            _ = try await task.value
            XCTFail("Unexpected import after cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: file), limit)
        try (limit + Data([66])).write(to: file)
        do {
            _ = try await ProfileInput.readFile(file)
            XCTFail("Oversized file accepted")
        } catch {
            XCTAssertEqual(error as? ProfileInput.Failure, .size)
        }
    }
}
