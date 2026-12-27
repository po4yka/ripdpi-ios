import Foundation

/// An explicit download through the current system route. It cannot attest which interface carried it.
struct HTTPSCheck {
    enum Failure: Error, Equatable {
        case invalidTarget, invalidBody, mismatch, unavailable
    }

    let url: URL
    private let expected: Data

    init(address: String, expectedText: String) throws {
        guard let url = try? SubscriptionFeed.address(address), url.query == nil else {
            throw Failure.invalidTarget
        }
        guard (1...4096).contains(expectedText.utf8.count) else { throw Failure.invalidBody }
        self.url = url
        expected = Data(expectedText.utf8)
    }

    func verify(_ bytes: Data) throws -> Int {
        try Task.checkCancellation()
        guard bytes == expected else { throw Failure.mismatch }
        return bytes.count
    }

    func run() async throws -> Int {
        do {
            let bytes = try await SubscriptionFeed.fetch(url, limit: expected.count)
            return try verify(bytes)
        } catch LibraryError.capacity {
            throw Failure.mismatch
        } catch let failure as Failure {
            throw failure
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }
}
