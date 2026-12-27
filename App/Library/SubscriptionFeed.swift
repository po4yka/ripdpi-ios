import Foundation

private final class NoDownloadRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor SubscriptionFeed {
    static let profileLimit = 1_000
    static let byteLimit = 512 * 1024

    static func address(_ input: String) throws -> URL {
        let url = try storedAddress(input)
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let authority = value.dropFirst(8).prefix(while: { $0 != "/" && $0 != "?" })
        guard !authority.contains("%") else { throw LibraryError.url }
        let suffix = authority.lastIndex(of: "]").map { authority[authority.index(after: $0)...] } ?? authority
        if let separator = suffix.lastIndex(of: ":") {
            // An overflowing explicit port can otherwise appear as an absent port.
            let digits = suffix[suffix.index(after: separator)...]
            guard let port = url.port, digits == String(port) else { throw LibraryError.url }
        }
        return url
    }

    // Keep previously accepted subscriptions readable even if the address now needs correction.
    static func storedAddress(_ input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 4096,
              let components = URLComponents(string: value, encodingInvalidCharacters: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.fragment == nil,
              (1...65535).contains(components.port ?? 443),
              let url = components.url else { throw LibraryError.url }
        return url
    }

    static func fetch(_ url: URL) async throws -> Data {
        try await fetch(url, limit: byteLimit)
    }

    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        guard try address(url.absoluteString) == url else { throw LibraryError.url }
        guard (1...byteLimit).contains(limit) else { throw LibraryError.capacity }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(from: url, delegate: NoDownloadRedirects())
            return try await read(stream, response: response, from: url, limit: limit)
        } catch let failure as LibraryError {
            throw failure
        } catch {
            try Task.checkCancellation()
            throw LibraryError.download
        }
    }

    static func read(_ stream: URLSession.AsyncBytes, response: URLResponse, from url: URL, limit: Int) async throws -> Data {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.value(forHTTPHeaderField: "Content-Range") == nil else {
            throw LibraryError.download
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        let length = encoding == nil || encoding == "identity" ? http.expectedContentLength : -1
        guard length <= limit else { throw LibraryError.capacity }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw LibraryError.capacity }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard !data.isEmpty, length < 0 || length == data.count else { throw LibraryError.download }
        return data
    }

    func parse(_ data: Data, source: UUID, dns: String, previous: [Profile] = []) throws -> [Profile] {
        do {
            return try ProfileImport.subscriptionProfiles(data, source: source, dns: dns, previous: previous)
        } catch let reason as ProfileImportError {
            throw LibraryError.blocked(reason.localizedDescription)
        }
    }
}
