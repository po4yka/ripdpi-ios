import UniformTypeIdentifiers
import XCTest
@testable import RIPDPI

final class ShareInputTests: XCTestCase {
    private func item(_ providers: NSItemProvider...) -> NSExtensionItem {
        let item = NSExtensionItem()
        item.attachments = providers
        return item
    }

    private func text(_ value: String) -> NSItemProvider {
        NSItemProvider(item: value as NSString, typeIdentifier: UTType.plainText.identifier)
    }

    func testTextProviderAndStandaloneTextPreserveUTF8() async throws {
        let profile = "socks5://192.0.2.1:1080#Офис"
        let standalone = NSExtensionItem()
        standalone.attributedContentText = NSAttributedString(string: profile)
        for input in [item(text(profile)), standalone] {
            let data = try await ShareInput.read([input])
            XCTAssertEqual(data, Data(profile.utf8))
        }
    }

    func testHTTPSURLTakesPriorityOverDisplayText() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/feed?q=a%2Fb"))
        let provider = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.url.identifier)
        provider.registerItem(forTypeIdentifier: UTType.plainText.identifier) { completion, _, _ in
            completion?("Display text" as NSString, nil)
        }
        let data = try await ShareInput.read([item(provider)])
        XCTAssertEqual(data, Data(url.absoluteString.utf8))
    }

    func testRejectsEmptyOrMultipleItemsAndAttachments() async throws {
        let first = text("a")
        let second = text("b")
        for inputs in [[], [item()], [item(first), item(second)], [item(first, second)]] {
            do {
                _ = try await ShareInput.read(inputs)
                XCTFail("Expected exactly one item")
            } catch ImportInbox.Failure.invalid {}
        }
    }

    func testRejectsTextOverTheByteLimit() async throws {
        let limit = String(repeating: "я", count: ImportInbox.byteLimit / 2)
        let data = try await ShareInput.read([item(text(limit))])
        XCTAssertEqual(data.count, ImportInbox.byteLimit)
        do {
            _ = try await ShareInput.read([item(text(limit + "x"))])
            XCTFail("Accepted an extra byte")
        } catch ImportInbox.Failure.invalid {}
    }

    func testLocalFileRequiresAnAllowedExtension() async throws {
        let data = Data("socks5://192.0.2.1:1080".utf8)
        for suffix in ["txt", "CONF", "json", "png"] {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + suffix)
            defer { try? FileManager.default.removeItem(at: file) }
            try data.write(to: file)
            let provider = NSItemProvider(item: file as NSURL, typeIdentifier: UTType.fileURL.identifier)
            do {
                let received = try await ShareInput.read([item(provider)])
                XCTAssertNotEqual(suffix, "png")
                XCTAssertEqual(received, data)
            } catch ImportInbox.Failure.invalid {
                XCTAssertEqual(suffix, "png")
            }
        }
    }
}
