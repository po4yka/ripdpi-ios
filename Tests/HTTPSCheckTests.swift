import Network
import XCTest
@testable import RIPDPI

final class HTTPSCheckTests: XCTestCase {
    func testOnlyAnExplicitHTTPSRequestAndBoundedExpectationAreAllowed() throws {
        for target in ["http://example.org", "https://test@example.org", "https://example.org/?token=value",
                       "https://example.org/#anchor", "https://example.org:99999", "file:///tmp/a"] {
            XCTAssertThrowsError(try HTTPSCheck(address: target, expectedText: "ok")) {
                XCTAssertEqual($0 as? HTTPSCheck.Failure, .invalidTarget)
            }
        }
        let target = "https://example.org/response.txt"
        let text = String(repeating: "я", count: 2048)
        let check = try HTTPSCheck(address: target, expectedText: text)
        XCTAssertEqual(try check.verify(Data(text.utf8)), 4096)
        for invalid in ["", text + "x"] {
            XCTAssertThrowsError(try HTTPSCheck(address: target, expectedText: invalid))
        }
        for body in [String(text.dropLast()), text + " ", String(repeating: "а", count: 2048)] {
            XCTAssertThrowsError(try check.verify(Data(body.utf8))) {
                XCTAssertEqual($0 as? HTTPSCheck.Failure, .mismatch)
            }
        }
    }

    func testCompleteBodyAndChunkedTransferMatchExactly() async throws {
        let check = try HTTPSCheck(address: "https://example.org/test", expectedText: "ok\n")
        for message in ["Content-Length: 3\r\n\r\nok\n",
                        "Transfer-Encoding: chunked\r\n\r\n2\r\nok\r\n1\r\n\n\r\n0\r\n\r\n"] {
            let bytes = try await receive("200 OK\r\n" + message)
            XCTAssertEqual(try check.verify(bytes), 3)
        }
    }

    func testEarlyClosePartialContentAndOverlongTransfersFail() async throws {
        for message in ["200 OK\r\nContent-Length: 3\r\n\r\n",
                        "200 OK\r\nContent-Length: 3\r\n\r\nok",
                        "200 OK\r\nContent-Length: 0\r\n\r\n",
                        "200 OK\r\nContent-Length: 4\r\n\r\nlong",
                        "200 OK\r\nContent-Range: bytes 0-1/5\r\nContent-Length: 2\r\n\r\nok",
                        "206 Partial Content\r\nContent-Length: 2\r\n\r\nok",
                        "200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nlong\r\n0\r\n\r\n"] {
            do {
                _ = try await receive(message)
                XCTFail("Accepted an incomplete or oversized transfer")
            } catch {
                XCTAssertTrue(error is LibraryError || error is URLError, "\(error)")
            }
        }
    }

    func testCancelledCheckNeverPublishesAMatch() async throws {
        let check = try HTTPSCheck(address: "https://example.invalid/test", expectedText: "ok")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await check.run()
        }
        do {
            _ = try await task.value
            XCTFail("Accepted a cancelled request")
        } catch is CancellationError {}
    }

    // Exercise URLSession framing over a real local socket. No TLS trust exception is installed.
    private func receive(_ message: String) async throws -> Data {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "Loopback ready")
        let queue = DispatchQueue(label: "RIPDPI.download.test")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case .failed(let error) = state { XCTFail("Local listener failed: \(error)") }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { request, _, _, error in
                guard request != nil, error == nil else { return connection.cancel() }
                let reply = Data(("HTTP/1.1 " + message).utf8)
                connection.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/test"))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        return try await SubscriptionFeed.read(stream, response: response, from: url, limit: 3)
    }
}
