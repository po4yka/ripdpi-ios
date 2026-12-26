import Foundation
import Network
import NetworkExtension
import Observation
import RipdpiConfiguration

enum LibraryError: LocalizedError, Equatable {
    case name, profile, url, duplicate, download, format, capacity, storage, changed, managed

    var errorDescription: String? {
        switch self {
        case .name: String(localized: "Enter a name of up to 80 characters.")
        case .profile: String(localized: "Check the SOCKS5 address, port and DNS address.")
        case .url: String(localized: "Enter an HTTPS URL without credentials or a fragment.")
        case .duplicate: String(localized: "This subscription already exists.")
        case .download: String(localized: "Could not download the subscription.")
        case .format: String(localized: "The subscription must contain only compatible SOCKS5 profiles.")
        case .capacity: String(localized: "The subscription or library is too large.")
        case .storage: String(localized: "Unlock the device and try to open the library again.")
        case .changed: String(localized: "The library changed. Try again.")
        case .managed: String(localized: "Manage this profile through its subscription.")
        }
    }
}

func libraryName(_ input: String) throws -> String {
    let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.unicodeScalars.count <= 80,
          name.rangeOfCharacter(from: .controlCharacters) == nil else { throw LibraryError.name }
    return name
}

struct Profile: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var server: String
    var port: Int
    var dns: String
    var subscriptionID: UUID? = nil

    static func validDNS(_ dns: String) -> Bool {
        guard let address = IPv4Address(dns), let first = address.rawValue.first,
              (1..<224).contains(first), first != 127, dns != "10.77.0.1",
              !dns.hasPrefix("169.254.") else { return false }
        return address.rawValue.map { String($0) }.joined(separator: ".") == dns
    }

    func validatedProtocol() throws -> NETunnelProviderProtocol {
        let config = NETunnelProviderProtocol()
        config.serverAddress = server
        config.providerConfiguration = ["port": port, "dns": dns]
        guard (try? TunnelConfiguration(config)) != nil else { throw LibraryError.profile }
        return config
    }
}

struct Subscription: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    var updatedAt: Date
    fileprivate let url: URL
    fileprivate let dns: String
}

struct LibrarySnapshot: Codable {
    var profiles: [Profile] = []
    var subscriptions: [Subscription] = []
    var selectedID: UUID?
}

@MainActor @Observable
final class Library {
    private let store: LibraryStore
    private let fetch: (URL) async throws -> Data
    private var state = LibrarySnapshot()
    private var loaded = false
    private var updating = Set<URL>()

    var profiles: [Profile] { state.profiles }
    var subscriptions: [Subscription] { state.subscriptions }
    var selectedID: UUID? { state.selectedID }
    var selected: Profile? { profiles.first { $0.id == selectedID } }

    init(store: LibraryStore = LibraryStore(), fetch: @escaping (URL) async throws -> Data = SubscriptionFeed.fetch) {
        self.store = store
        self.fetch = fetch
    }

    func load() throws {
        loaded = false
        state = try store.read()
        loaded = true
    }

    func isRefreshing(_ profile: Profile) -> Bool {
        guard let id = profile.subscriptionID,
              let source = subscriptions.first(where: { $0.id == id }) else { return false }
        return updating.contains(source.url)
    }

    func select(_ id: UUID) throws {
        guard profiles.contains(where: { $0.id == id }) else { throw LibraryError.changed }
        var next = state
        next.selectedID = id
        try commit(next)
    }

    func save(_ profile: Profile) throws {
        guard profile.subscriptionID == nil else { throw LibraryError.managed }
        var profile = profile
        profile.name = try libraryName(profile.name)
        _ = try profile.validatedProtocol()
        var next = state
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            guard profiles[index].subscriptionID == nil else { throw LibraryError.managed }
            next.profiles[index] = profile
        } else {
            next.profiles.append(profile)
        }
        try commit(next)
    }

    func deleteProfile(_ id: UUID) throws {
        guard let profile = profiles.first(where: { $0.id == id }) else { throw LibraryError.changed }
        guard profile.subscriptionID == nil else { throw LibraryError.managed }
        var next = state
        next.profiles.removeAll { $0.id == id }
        try commit(next)
    }

    func addSubscription(name: String, url: String, dns: String) async throws {
        guard Profile.validDNS(dns) else { throw LibraryError.profile }
        let url = try SubscriptionFeed.address(url)
        guard !subscriptions.contains(where: { $0.url == url }) else { throw LibraryError.duplicate }
        let source = Subscription(id: UUID(), name: try libraryName(name), updatedAt: Date(), url: url, dns: dns)
        try await update(source, adding: true)
    }

    func refresh(_ id: UUID, canReplace: () -> Bool = { true }) async throws {
        guard let source = subscriptions.first(where: { $0.id == id }) else { throw LibraryError.changed }
        try await update(source, adding: false, canReplace: canReplace)
    }

    func deleteSubscription(_ id: UUID) throws {
        guard subscriptions.contains(where: { $0.id == id }) else { throw LibraryError.changed }
        var next = state
        next.subscriptions.removeAll { $0.id == id }
        next.profiles.removeAll { $0.subscriptionID == id }
        try commit(next)
    }

    private func update(_ source: Subscription, adding: Bool, canReplace: () -> Bool = { true }) async throws {
        guard loaded else { throw LibraryError.storage }
        guard updating.insert(source.url).inserted else { throw LibraryError.changed }
        defer { updating.remove(source.url) }
        let content = try await fetch(source.url)
        try Task.checkCancellation()
        guard canReplace() else { throw LibraryError.changed }
        var refreshed = source
        refreshed.updatedAt = Date()
        var next = state
        if adding {
            guard !subscriptions.contains(where: { $0.url == source.url }) else { throw LibraryError.duplicate }
            next.subscriptions.append(refreshed)
        } else {
            guard let index = subscriptions.firstIndex(of: source) else { throw LibraryError.changed }
            next.subscriptions[index] = refreshed
        }
        let old = profiles.filter { $0.subscriptionID == source.id }
        let imported = try SubscriptionFeed.parse(content, source: source.id, dns: source.dns, previous: old)
        let offset = profiles.firstIndex { $0.subscriptionID == source.id } ?? profiles.count
        next.profiles.removeAll { $0.subscriptionID == source.id }
        next.profiles.insert(contentsOf: imported, at: offset)
        try Task.checkCancellation()
        try commit(next)
    }

    private func commit(_ candidate: LibrarySnapshot) throws {
        guard loaded else { throw LibraryError.storage }
        guard candidate.profiles.count <= SubscriptionFeed.profileLimit else { throw LibraryError.capacity }
        var next = candidate
        if profiles.isEmpty {
            next.selectedID = next.profiles.first?.id
        } else if !next.profiles.contains(where: { $0.id == next.selectedID }) {
            next.selectedID = nil
        }
        try store.write(next)
        state = next
    }
}
