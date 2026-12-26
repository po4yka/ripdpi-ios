import Foundation

private final class NoSubscriptionRedirects: NSObject, URLSessionTaskDelegate {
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
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(from: url, delegate: NoSubscriptionRedirects())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
                throw LibraryError.download
            }
            guard http.expectedContentLength <= byteLimit else { throw LibraryError.capacity }
            var data = Data()
            for try await byte in stream {
                guard data.count < byteLimit else { throw LibraryError.capacity }
                data.append(byte)
            }
            return data
        } catch let failure as LibraryError {
            throw failure
        } catch {
            try Task.checkCancellation()
            throw LibraryError.download
        }
    }

    func parse(_ data: Data, source: UUID, dns: String, previous: [Profile] = []) throws -> [Profile] {
        guard data.count <= Self.byteLimit else { throw LibraryError.capacity }
        guard let content = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !content.isEmpty else { throw LibraryError.format }

        var ids = [String: UUID]()
        for profile in previous { ids["\(profile.server):\(profile.port)"] = profile.id }
        var seen = Set<String>()
        var profiles: [Profile] = []
        func append(_ server: String, _ port: Int, _ label: String?) throws {
            try Task.checkCancellation()
            guard profiles.count < Self.profileLimit else { throw LibraryError.capacity }
            let endpoint = "\(server):\(port)"
            guard seen.insert(endpoint).inserted else { throw LibraryError.format }
            let profile = Profile(id: ids[endpoint] ?? UUID(), name: try libraryName(label ?? endpoint),
                                  server: server, port: port, dns: dns, subscriptionID: source)
            _ = try profile.validatedProtocol()
            profiles.append(profile)
        }

        if content.hasPrefix("{") {
            try parseOutbounds(data, append: append)
        } else {
            var text = content
            if !text.lowercased().hasPrefix("socks5://") {
                var encoded = text.filter { !$0.isWhitespace }
                    .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
                guard let decoded = Data(base64Encoded: encoded),
                      let list = String(data: decoded, encoding: .utf8) else { throw LibraryError.format }
                text = list
            }
            for line in text.split(whereSeparator: \.isNewline) {
                let raw = line.trimmingCharacters(in: .whitespaces)
                if raw.isEmpty { continue }
                guard let parts = URLComponents(string: raw),
                      parts.scheme?.lowercased() == "socks5", parts.user == nil, parts.password == nil,
                      parts.query == nil, parts.path.isEmpty,
                      let server = parts.host, let port = parts.port else { throw LibraryError.format }
                try append(server, port, parts.fragment)
            }
        }
        guard !profiles.isEmpty else { throw LibraryError.format }
        return profiles
    }

    private func parseOutbounds(_ data: Data, append: (String, Int, String?) throws -> Void) throws {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root.count == 1, let outbounds = root["outbounds"] as? [[String: Any]] else {
            throw LibraryError.format
        }
        let supported: Set<String> = ["type", "tag", "server", "server_port", "version"]
        for entry in outbounds {
            guard supported.isSuperset(of: entry.keys),
                  entry["type"] as? String == "socks",
                  entry["version"] == nil || entry["version"] as? String == "5",
                  entry["tag"] == nil || entry["tag"] is String,
                  let server = entry["server"] as? String,
                  let number = entry["server_port"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let port = UInt16(exactly: number.doubleValue), port > 0 else { throw LibraryError.format }
            try append(server, Int(port), entry["tag"] as? String)
        }
    }
}
