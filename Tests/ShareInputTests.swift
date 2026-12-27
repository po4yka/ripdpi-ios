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

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func document(_ url: URL, type: UTType, suggestedName: String?) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = suggestedName
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            done(url, false, nil)
            return nil
        }
        return provider
    }

    func testFilesProviderThroughInboxAndParserUsesDeclaredTypeOrOriginalName() async throws {
        let root = try temporaryDirectory()
        let writer = ImportInbox(container: root)
        let reader = ImportInbox(container: root)
        let link = "socks5://192.0.2.1:1080#Office"
        let json = #"{"outbounds":[{"type":"socks","server":"192.0.2.1","server_port":1080,"tag":"Office"}]}"#
        for (type, name, contents) in [
            (UTType.data, "Office.CONF" as String?, link),
            (.plainText, "Office.txt", link),
            (.json, nil, json)
        ] {
            let file = root.appending(path: UUID().uuidString)
            try Data(contents.utf8).write(to: file)
            let provider = document(file, type: type, suggestedName: name)
            try writer.put(try await ShareInput.read([item(provider)]))
            let data = try XCTUnwrap(reader.take())
            guard case .profiles(let batch) = try ProfileImport.parse(data, dns: "192.0.2.53") else {
                return XCTFail("Unexpected subscription")
            }
            XCTAssertEqual(batch.profiles.map(\.name), ["Office"])
            XCTAssertEqual(batch.profiles.map(\.endpoint), ["192.0.2.1:1080"])
            XCTAssertNil(try reader.take())
        }
    }

    func testGenericProviderCannotDisguiseAnUnsupportedFileAsText() async throws {
        let root = try temporaryDirectory()
        let file = root.appending(path: "temporary.txt")
        try Data("socks5://192.0.2.1:1080".utf8).write(to: file)
        let provider = document(file, type: .data, suggestedName: "image.png")
        do {
            _ = try await ShareInput.read([item(provider)])
            XCTFail("The original extension was ignored")
        } catch ImportInbox.Failure.invalid {}
    }

    func testSharedTrojanLinkIsConsumedOnceAndKeepsCredentialsOutOfProfiles() async throws {
        let inbox = ImportInbox(container: try temporaryDirectory())
        let link = try XCTUnwrap(URL(string: "trojan://pass%40word@192.0.2.1:443?sni=edge.example#Office"))
        let provider = NSItemProvider(item: link as NSURL, typeIdentifier: UTType.url.identifier)
        try inbox.put(try await ShareInput.read([item(provider)]))
        let data = try XCTUnwrap(inbox.take())
        XCTAssertNil(try inbox.take())
        guard case .profiles(let batch) = try ProfileImport.parse(data, dns: "192.0.2.53") else {
            return XCTFail("Unexpected subscription")
        }
        let saved = try XCTUnwrap(batch.profiles.first)
        XCTAssertEqual(saved.name, "Office")
        XCTAssertEqual(saved.transport, .trojan)
        XCTAssertTrue(batch.secrets[saved.id]?.password == "pass@word")
        let encoded = try JSONEncoder().encode(saved)
        XCTAssertNil(encoded.range(of: Data("pass@word".utf8)))
        XCTAssertNil(encoded.range(of: Data("edge.example".utf8)))
    }

    func testExpiredURLIsNotDeliveredForParsing() async throws {
        let root = try temporaryDirectory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let writer = ImportInbox(container: root) { now }
        let reader = ImportInbox(container: root) { now.addingTimeInterval(ImportInbox.lifetime) }
        let address = try XCTUnwrap(URL(string: "https://example.test/feed?q=a%2Fb"))
        let provider = NSItemProvider(item: address as NSURL, typeIdentifier: UTType.url.identifier)
        let bytes = try await ShareInput.read([item(provider)])
        try writer.put(bytes)
        XCTAssertNil(try reader.take())
        XCTAssertNil(try writer.take())
        try writer.put(bytes)
        guard case .subscription(let url) = try ProfileImport.parse(XCTUnwrap(writer.take()), dns: "") else {
            return XCTFail("Expected a subscription")
        }
        XCTAssertEqual(url, address)
    }

    func testCancellingDelayedProviderFinishesBeforeItsCallbackAndNeverPublishes() async throws {
        let inbox = ImportInbox(container: try temporaryDirectory())
        let started = expectation(description: "Requested text")
        let cancelled = expectation(description: "Cancelled without waiting for the provider")
        let returned = expectation(description: "Provider returned after cancellation")
        let release = DispatchSemaphore(value: 0)
        let provider = NSItemProvider()
        provider.registerItem(forTypeIdentifier: UTType.plainText.identifier) { completion, _, _ in
            DispatchQueue.global().async {
                started.fulfill()
                _ = release.wait(timeout: .now() + 10)
                completion?("socks5://192.0.2.1:1080" as NSString, nil)
                returned.fulfill()
            }
        }
        let input = item(provider)
        let task = Task {
            do {
                try inbox.put(try await ShareInput.read([input]))
                XCTFail("Published the cancelled item")
            } catch is CancellationError {
                cancelled.fulfill()
            } catch {
                XCTFail("Expected cancellation")
            }
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 3)
        release.signal()
        await fulfillment(of: [returned], timeout: 3)
        await task.value
        XCTAssertNil(try inbox.take())
    }
}
