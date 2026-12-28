import Foundation
import NetworkExtension
import Observation
import RipdpiConfiguration

enum LibraryError: LocalizedError, Equatable {
    case name, profile, url, duplicate, duplicateProfile, download, format, capacity, storage, changed, managed
    case locked, keyMissing, damaged, incompatible
    case blocked(String)

    var errorDescription: String? {
        switch self {
        case .blocked(let reason): reason
        case .name: String(localized: "Enter a name of up to 80 characters.")
        case .profile: String(localized: "Check the profile address, port and DNS server.")
        case .url: String(localized: "Enter an HTTPS URL without credentials or a fragment.")
        case .duplicate: String(localized: "This subscription already exists.")
        case .duplicateProfile: String(localized: "The library already contains this server and port.")
        case .download: String(localized: "Could not download the subscription.")
        case .format: String(localized: "Use a valid list of supported SOCKS5 or Trojan profiles.")
        case .capacity: String(localized: "The subscription or library is too large.")
        case .storage: String(localized: "Could not access the library. Try again.")
        case .keyMissing: String(localized: "The library key is missing. Your saved profiles cannot be decrypted.")
        case .damaged: String(localized: "The library is damaged and cannot be opened.")
        case .incompatible: String(localized: "Update the app to open this version of the library.")
        case .locked: String(localized: "Unlock the device and try to open the library again.")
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

struct DNSInput: Equatable {
    enum Mode: String, CaseIterable {
        case plain, doh = "DoH", dot = "DoT", doq = "DoQ"

        var scheme: String? {
            switch self {
            case .plain: nil
            case .doh: "https"
            case .dot: "tls"
            case .doq: "quic"
            }
        }
    }

    var mode = Mode.plain
    var host = ""
    var addresses: String
    var trojanOnly = false

    init(_ value: String = "") {
        addresses = value
        guard let separator = value.firstIndex(of: "|"), ServerResolution.canonicalDNS(value) == value else { return }
        let direct = value.hasPrefix("direct+")
        let endpoint = value[..<separator].dropFirst(direct ? "direct+".count : 0)
        guard let url = URL(string: String(endpoint)), let name = url.host,
              let selected = Mode.allCases.first(where: { $0.scheme == url.scheme }) else { return }
        mode = selected
        trojanOnly = direct && mode != .doq
        host = name
        addresses = String(value[value.index(after: separator)...])
    }

    func direct(trojan: Bool? = nil) -> Bool {
        mode == .doq || (mode != .plain && (trojan ?? trojanOnly))
    }

    func value(trojan: Bool? = nil) throws -> String {
        let ips = addresses.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ips.contains("|") else { throw ProfileImportError.invalidDNS }
        guard let scheme = mode.scheme else { return ips }
        guard let name = ServerResolution.canonicalHostname(host.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ProfileImportError.invalidDNSName
        }
        let prefix = direct(trojan: trojan) ? "direct+" : ""
        let path = mode == .doh ? "/dns-query" : ""
        return "\(prefix)\(scheme)://\(name)\(path)|\(ips)"
    }
}

struct Profile: Identifiable, Codable, Equatable {
    enum Origin: String, Codable { case manual, imported, subscription }
    enum Transport: String, Codable { case socks5, trojan }
    enum RoutePolicy: String, Codable { case defaultRoutes }

    var id: UUID
    var name: String
    var server: String
    var port: Int
    var dns: String
    var subscriptionID: UUID?
    var schemaVersion: Int = 2
    var revision: UInt64 = 1
    var origin: Origin
    var transport: Transport = .socks5
    var routePolicy: RoutePolicy = .defaultRoutes
    var secretReference: UUID?

    var endpoint: String { Self.endpoint(server, port) }
    var usesDirectDNS: Bool { dns.hasPrefix("direct+") }

    static func endpoint(_ server: String, _ port: Int) -> String { server.contains(":") ? "[\(server)]:\(port)" : "\(server):\(port)" }

    init(id: UUID = UUID(), name: String, server: String, port: Int, dns: String, subscriptionID: UUID? = nil) {
        self.id = id
        self.name = name
        self.server = server
        self.port = port
        self.dns = dns
        self.subscriptionID = subscriptionID
        origin = subscriptionID == nil ? .manual : .subscription
    }

    static func displayDNS(_ dns: String) -> String {
        let fields = DNSInput(dns)
        let addresses = fields.addresses.replacingOccurrences(of: ",", with: ", ")
        guard fields.mode != .plain else { return addresses }
        let route = fields.direct() ? String(localized: "Direct") : "SOCKS5"
        return "\(fields.mode.rawValue) · \(route) · \(fields.host) · \(addresses)"
    }

    static func validDNS(_ dns: String) -> Bool {
        ServerResolution.canonicalDNS(dns) == dns
    }

    func validatedProtocol() throws -> NETunnelProviderProtocol {
        guard schemaVersion == 2, revision > 0, (origin == .subscription) == (subscriptionID != nil) else {
            throw LibraryError.profile
        }
        let config = NETunnelProviderProtocol()
        config.serverAddress = server
        config.providerConfiguration = ["port": port, "dns": dns]
        switch transport {
        case .socks5:
            guard secretReference == nil else { throw LibraryError.profile }
        case .trojan:
            guard let secretReference else { throw LibraryError.profile }
            config.providerConfiguration?["transport"] = transport.rawValue
            config.providerConfiguration?["profileID"] = id.uuidString
            config.providerConfiguration?["profileRevision"] = String(revision)
            config.providerConfiguration?["secretReference"] = secretReference.uuidString
        }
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
    fileprivate var dailyRefresh: Bool?
    var autoRefresh: Bool { dailyRefresh == true }
    var host: String { ProfileImport.displayHost(url) }
}

struct SubscriptionPreview: Identifiable, CustomStringConvertible {
    var description: String { "SubscriptionPreview(\(profiles.count) profiles)" }
    fileprivate let changes: [ProfileSecretStore.Change]
    let id = UUID()
    let adding: Bool
    let previous: [Profile]
    let profiles: [Profile]
    fileprivate let source: Subscription
    fileprivate let revision: LibraryStore.Revision?
    var name: String { source.name }
    var host: String { source.host }

    fileprivate var requiresTransportReview: Bool {
        let protected = Set(previous.filter { $0.transport == .trojan }.map(\.id))
        guard !protected.isEmpty else { return false }
        let retained = Set(profiles.filter { $0.transport == .trojan }.map(\.id))
        guard !protected.isSubset(of: retained) else { return false }
        let existing = Set(previous.filter { $0.transport == .socks5 }.map(\.id))
        return profiles.contains { $0.transport == .socks5 && !existing.contains($0.id) }
    }
}

struct LibrarySnapshot: Codable, Equatable {
    var version = 2
    var profiles: [Profile] = []
    var subscriptions: [Subscription] = []
    var selectedID: UUID?

    // Only the next explicit mutation commits a migration. Leave the authenticated source untouched on load.
    static func decode(_ data: Data) throws -> Self {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys).isSubset(of: ["version", "profiles", "subscriptions", "selectedID"]),
              var entries = root["profiles"] as? [[String: Any]],
              let sources = root["subscriptions"] as? [[String: Any]],
              entries.count <= SubscriptionFeed.profileLimit, sources.count <= SubscriptionFeed.profileLimit else {
            throw LibraryError.incompatible
        }
        let version = root["version"] ?? 1
        guard let number = version as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number == 1 || number == 2 else { throw LibraryError.incompatible }
        let legacy = number == 1
        let sourceFields: Set<String> = ["id", "name", "url", "dns", "updatedAt"]
        for source in sources {
            let keys = Set(source.keys)
            if keys == sourceFields { continue }
            guard !legacy, keys == sourceFields.union(["dailyRefresh"]),
                  let value = source["dailyRefresh"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID()
            else { throw LibraryError.incompatible }
        }
        var fields: Set<String> = ["id", "name", "server", "port", "dns", "subscriptionID"]
        if !legacy { fields.formUnion(["schemaVersion", "revision", "origin", "transport", "routePolicy", "secretReference"]) }
        for index in entries.indices {
            guard Set(entries[index].keys).isSubset(of: fields) else { throw LibraryError.incompatible }
            if legacy {
                entries[index]["schemaVersion"] = 2
                entries[index]["revision"] = 1
                entries[index]["origin"] = entries[index]["subscriptionID"] == nil ? "manual" : "subscription"
                entries[index]["transport"] = "socks5"
                entries[index]["routePolicy"] = "defaultRoutes"
            }
        }
        root["version"] = 2
        root["profiles"] = entries
        let migrated = legacy ? try JSONSerialization.data(withJSONObject: root) : data
        let state = try JSONDecoder().decode(Self.self, from: migrated)
        try state.validate()
        return state
    }

    private func validate() throws {
        var ids = Set<UUID>()
        var sources = [UUID: Subscription]()
        var urls = Set<URL>()
        for source in subscriptions {
            guard sources.updateValue(source, forKey: source.id) == nil,
                  urls.insert(source.url).inserted, try libraryName(source.name) == source.name,
                  try SubscriptionFeed.storedAddress(source.url.absoluteString) == source.url,
                  Profile.validDNS(source.dns) else { throw LibraryError.incompatible }
        }
        var owners = Set<UUID>()
        for profile in profiles {
            guard ids.insert(profile.id).inserted, try libraryName(profile.name) == profile.name else {
                throw LibraryError.incompatible
            }
            if let id = profile.subscriptionID {
                guard sources[id]?.dns == profile.dns else { throw LibraryError.incompatible }
                owners.insert(id)
            }
            _ = try profile.validatedProtocol()
        }
        guard owners.count == sources.count, selectedID.map(ids.contains) ?? true else {
            throw LibraryError.incompatible
        }
    }
}

@MainActor @Observable
final class Library {
    private let store: LibraryStore
    private let parser = SubscriptionFeed()
    private let sessions: ProfileSecretReader?
    private var revision: LibraryStore.Revision?
    private var recovery: LibraryStore.Recovery?
    private(set) var busy = false
    var recoveryReason: LibraryError? { recovery?.reason }
    var canReset: Bool { recovery != nil && updating.isEmpty }

    private let fetch: (URL) async throws -> Data
    private let now: () -> Date
    private var state = LibrarySnapshot()
    private var loaded = false
    private var updating = Set<URL>()
    private var retryAfter = [UUID: Date]()
    @ObservationIgnored private var refreshingDue = false
    @ObservationIgnored private var opening: Task<Void, Error>?

    var profiles: [Profile] { state.profiles }
    var subscriptions: [Subscription] { state.subscriptions }
    var selectedID: UUID? { state.selectedID }
    var selected: Profile? { profiles.first { $0.id == selectedID } }

    convenience init(store: LibraryStore = LibraryStore(), sessions: ProfileSecretReader? = nil,
                     fetch: @escaping (URL) async throws -> Data = SubscriptionFeed.fetch) {
        self.init(store: store, sessions: sessions, now: Date.init, fetch: fetch)
    }

    init(store: LibraryStore, sessions: ProfileSecretReader? = nil, now: @escaping () -> Date,
         fetch: @escaping (URL) async throws -> Data = SubscriptionFeed.fetch) {
        self.store = store
        self.sessions = sessions
        self.now = now
        self.fetch = fetch
    }

    func ensureLoaded() async throws {
        if !loaded { try await load() }
    }

    func load() async throws {
        try Task.checkCancellation()
        if let opening { return try await opening.value }
        guard !busy, updating.isEmpty else { throw LibraryError.changed }
        busy = true
        loaded = false
        recovery = nil
        // A background launch and the first scene can open the same library together.
        let task = Task {
            defer {
                opening = nil
                busy = false
            }
            do {
                (state, revision) = try await store.read(sessions: sessions)
                loaded = true
            } catch let failure as LibraryStore.Recovery {
                recovery = failure
                throw failure.reason
            }
        }
        opening = task
        try await task.value
    }

    func resetAfterConfirmation(sessions: ProfileSecretReader? = nil) async throws {
        guard !busy, !loaded, updating.isEmpty, let recovery else { throw LibraryError.changed }
        busy = true
        defer { busy = false }
        try await store.reset(recovery, sessions: sessions ?? self.sessions)
        self.recovery = nil
        state = LibrarySnapshot()
        retryAfter.removeAll()
        revision = nil
        loaded = true
    }

    func isRefreshing(_ profile: Profile) -> Bool {
        guard let id = profile.subscriptionID,
              let source = subscriptions.first(where: { $0.id == id }) else { return false }
        return isRefreshing(source)
    }

    func isRefreshing(_ source: Subscription) -> Bool {
        updating.contains(source.url)
    }

    var autoRefreshFailures: Set<UUID> { Set(retryAfter.keys) }

    private func dueDate(_ source: Subscription) -> Date {
        max(source.updatedAt.addingTimeInterval(24 * 60 * 60), retryAfter[source.id] ?? .distantPast)
    }

    var nextAutoRefresh: Date? {
        guard loaded else { return nil }
        return subscriptions.filter(\.autoRefresh).map(dueDate).min()
    }

    func setAutoRefresh(_ enabled: Bool, for id: UUID) async throws {
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else { throw LibraryError.changed }
        let source = subscriptions[index]
        guard source.autoRefresh != enabled else { return }
        if enabled { _ = try SubscriptionFeed.address(source.url.absoluteString) }
        var next = state
        next.subscriptions[index].dailyRefresh = enabled ? true : nil
        try await commit(next)
        retryAfter[id] = nil
    }

    @discardableResult
    func refreshDueSubscriptions(tunnel: TunnelController) async -> Bool {
        guard loaded, !busy, !refreshingDue, !tunnel.defersSubscriptionRefresh, !Task.isCancelled else { return false }
        let deadline = now()
        let due = subscriptions.filter { $0.autoRefresh && dueDate($0) <= deadline }
        guard !due.isEmpty else { return true }
        refreshingDue = true
        defer { refreshingDue = false }
        await tunnel.load()
        var success = true
        for source in due {
            guard loaded, !tunnel.defersSubscriptionRefresh, !Task.isCancelled else { return false }
            guard subscriptions.contains(source) else { continue }
            do {
                let preview = try await prepare(source, adding: false, recheckWith: tunnel,
                                                changeError: tunnel.changeError(for:replacingWith:))
                guard !tunnel.defersSubscriptionRefresh else { return false }
                guard !preview.requiresTransportReview else { throw LibraryError.managed }
                try await apply(preview, changeError: tunnel.changeError(for:replacingWith:))
            } catch {
                guard !Task.isCancelled, !tunnel.defersSubscriptionRefresh else { return false }
                success = false
                if subscriptions.contains(source) { retryAfter[source.id] = now().addingTimeInterval(60 * 60) }
            }
        }
        return success
    }

    func select(_ id: UUID) async throws {
        guard profiles.contains(where: { $0.id == id }) else { throw LibraryError.changed }
        var next = state
        next.selectedID = id
        try await commit(next)
    }

    #if DEBUG
    func saveTrojan(_ profile: Profile, serverName: String, password: String) async throws {
        try await saveTrojan(profile, secret: .init(serverName: serverName, password: password),
                             credentials: sessionStore())
    }

    func saveTrojan(_ profile: Profile, secret: TrojanSecret, credentials: ProfileSecretStore) async throws {
        guard profile.transport == .trojan, profile.origin == .manual, profile.subscriptionID == nil,
              profile.revision == 1, profile.capabilities.reason == nil else { throw LibraryError.profile }
        guard !profiles.contains(where: { $0.id == profile.id }) else { throw LibraryError.changed }
        var linked = profile
        linked.name = try libraryName(profile.name)
        var next = state
        next.profiles.append(linked)
        try await commit(next, changes: [credentials.change(for: linked, value: secret.encoded())])
    }
    #endif

    func save(_ profile: Profile) async throws {
        guard profile.transport == .socks5 else { throw LibraryError.managed }
        guard profile.subscriptionID == nil else { throw LibraryError.managed }
        var profile = profile
        profile.name = try libraryName(profile.name)
        _ = try profile.validatedProtocol()
        var next = state
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            let old = profiles[index]
            guard old.subscriptionID == nil, old.transport == .socks5 else { throw LibraryError.managed }
            profile.origin = old.origin
            profile.revision = old.revision
            if old.endpoint != profile.endpoint || old.dns != profile.dns {
                guard old.revision < UInt64.max else { throw LibraryError.capacity }
                profile.revision += 1
            }
            next.profiles[index] = profile
        } else {
            next.profiles.append(profile)
        }
        try await commit(next)
    }

    private func sessionStore() throws -> ProfileSecretStore {
        if let sessions { return ProfileSecretStore(reader: sessions) }
        return try ProfileSecretStore()
    }

    func importProfiles(_ profiles: [Profile]) async throws {
        try await importProfiles(ProfileBatch(profiles: profiles))
    }

    func importProfiles(_ batch: ProfileBatch, credentials: ProfileSecretStore? = nil) async throws {
        let profiles = batch.profiles
        guard !profiles.isEmpty else { throw LibraryError.format }
        guard profiles.count <= SubscriptionFeed.profileLimit - state.profiles.count else { throw LibraryError.capacity }
        var next = state
        var endpoints = Set(state.profiles.map(\.endpoint))
        var ids = Set(state.profiles.map(\.id))
        var secrets = batch.secrets
        var changes: [ProfileSecretStore.Change] = []
        let vault = try secrets.isEmpty ? nil : (credentials ?? sessionStore())
        for var profile in profiles {
            try Task.checkCancellation()
            guard profile.subscriptionID == nil else { throw LibraryError.managed }
            guard ids.insert(profile.id).inserted, endpoints.insert(profile.endpoint).inserted else {
                throw LibraryError.duplicateProfile
            }
            profile.name = try libraryName(profile.name)
            profile.origin = .imported
            profile.revision = 1
            _ = try profile.validatedProtocol()
            if profile.transport == .trojan {
                guard let vault, let secret = secrets.removeValue(forKey: profile.id) else { throw LibraryError.profile }
                changes.append(try vault.change(for: profile, value: secret.encoded()))
            }
            next.profiles.append(profile)
        }
        guard secrets.isEmpty else { throw LibraryError.profile }
        try await commit(next, changes: changes)
    }

    func deleteProfile(_ id: UUID, credentials: ProfileSecretStore? = nil) async throws {
        guard let profile = profiles.first(where: { $0.id == id }) else { throw LibraryError.changed }
        guard profile.subscriptionID == nil else { throw LibraryError.managed }
        var next = state
        next.profiles.removeAll { $0.id == id }
        if profile.transport == .trojan {
            let vault = try credentials ?? sessionStore()
            try await commit(next, changes: [vault.change(for: profile, value: nil)])
        } else {
            try await commit(next)
        }
    }

    func addSubscription(name: String, url: String, dns: String) async throws {
        let preview = try await previewSubscription(name: name, url: url, dns: dns)
        try await apply(preview) { _, _ in nil }
    }

    func previewSubscription(name: String, url: String, dns: String) async throws -> SubscriptionPreview {
        guard let dns = ServerResolution.canonicalDNS(dns) else { throw LibraryError.profile }
        let url = try SubscriptionFeed.address(url)
        guard !subscriptions.contains(where: { $0.url == url }) else { throw LibraryError.duplicate }
        let source = Subscription(id: UUID(), name: try libraryName(name), updatedAt: now(), url: url, dns: dns)
        return try await prepare(source, adding: true) { _, _ in nil }
    }

    func refresh(_ id: UUID, changeError: ([Profile], [Profile]) -> String?) async throws {
        let preview = try await previewRefresh(id, changeError: changeError)
        try await apply(preview, changeError: changeError)
    }

    func previewRefresh(_ id: UUID, changeError: ([Profile], [Profile]) -> String?) async throws -> SubscriptionPreview {
        guard let source = subscriptions.first(where: { $0.id == id }) else { throw LibraryError.changed }
        return try await prepare(source, adding: false, changeError: changeError)
    }

    func deleteSubscription(_ id: UUID) async throws {
        guard subscriptions.contains(where: { $0.id == id }) else { throw LibraryError.changed }
        var next = state
        next.subscriptions.removeAll { $0.id == id }
        let revoked = profiles.filter { $0.subscriptionID == id && $0.transport == .trojan }
        next.profiles.removeAll { $0.subscriptionID == id }
        if revoked.isEmpty {
            try await commit(next)
        } else {
            let vault = try sessionStore()
            try await commit(next, changes: revoked.map { try vault.change(for: $0, value: nil) })
        }
        retryAfter[id] = nil
    }

    private func prepare(_ source: Subscription, adding: Bool, recheckWith tunnel: TunnelController? = nil,
                         changeError: ([Profile], [Profile]) -> String?) async throws -> SubscriptionPreview {
        guard loaded else { throw LibraryError.storage }
        // A legacy URL can remain readable without permission to fetch it.
        guard try SubscriptionFeed.address(source.url.absoluteString) == source.url else { throw LibraryError.url }
        let expected = revision
        guard !busy, updating.insert(source.url).inserted else { throw LibraryError.changed }
        defer { updating.remove(source.url) }
        let old = profiles.filter { $0.subscriptionID == source.id }
        // Validate the current VPN snapshot before contacting the source, then check the parsed replacement.
        if let reason = changeError(old, old) { throw LibraryError.blocked(reason) }
        try Task.checkCancellation()
        let content = try await fetch(source.url)
        try Task.checkCancellation()
        let (imported, changes) = try await parser.prepare(content, source: source.id, dns: source.dns,
                                                           previous: old, sessions: sessions)
        try Task.checkCancellation()
        guard expected == revision, !busy else { throw LibraryError.changed }
        if let tunnel {
            guard !tunnel.defersSubscriptionRefresh else { throw LibraryError.changed }
            await tunnel.load()
            try Task.checkCancellation()
            guard expected == revision, !busy else { throw LibraryError.changed }
        }
        guard profiles.count - old.count + imported.count <= SubscriptionFeed.profileLimit else {
            throw LibraryError.capacity
        }
        if let reason = changeError(old, imported) { throw LibraryError.blocked(reason) }
        return SubscriptionPreview(changes: changes, adding: adding, previous: old, profiles: imported,
                                   source: source, revision: expected)
    }

    func apply(_ preview: SubscriptionPreview, changeError: ([Profile], [Profile]) -> String?) async throws {
        let source = preview.source
        guard loaded, !busy, preview.revision == revision, updating.insert(source.url).inserted else {
            throw LibraryError.changed
        }
        defer { updating.remove(source.url) }
        try Task.checkCancellation()
        if let reason = changeError(preview.previous, preview.profiles) { throw LibraryError.blocked(reason) }
        var refreshed = source
        refreshed.updatedAt = now()
        var next = state
        if preview.adding {
            guard !subscriptions.contains(where: { $0.url == source.url }) else { throw LibraryError.duplicate }
            next.subscriptions.append(refreshed)
        } else {
            guard let index = subscriptions.firstIndex(of: source) else { throw LibraryError.changed }
            next.subscriptions[index] = refreshed
        }
        let offset = profiles.firstIndex { $0.subscriptionID == source.id } ?? profiles.count
        next.profiles.removeAll { $0.subscriptionID == source.id }
        next.profiles.insert(contentsOf: preview.profiles, at: offset)
        try await commit(next, changes: preview.changes)
        retryAfter[source.id] = nil
    }

    private func commit(_ candidate: LibrarySnapshot, changes: [ProfileSecretStore.Change] = []) async throws {
        guard loaded else { throw LibraryError.storage }
        guard !busy else { throw LibraryError.changed }
        guard candidate.profiles.count <= SubscriptionFeed.profileLimit else { throw LibraryError.capacity }
        busy = true
        defer { busy = false }
        var next = candidate
        if profiles.isEmpty {
            next.selectedID = next.profiles.first?.id
        } else if !next.profiles.contains(where: { $0.id == next.selectedID }) {
            next.selectedID = nil
        }
        do {
            revision = try await store.write(next, replacing: revision, sessions: changes, recoveryReader: sessions)
        } catch LibraryError.keyMissing {
            // The store verified the revision before requesting the existing key.
            // Recovery rechecks both again after the user confirms a reset.
            loaded = false
            if let revision { recovery = .init(reason: .keyMissing, revision: revision) }
            throw LibraryError.keyMissing
        }
        // After the atomic write, publish the committed state even if the caller cancelled.
        state = next
    }
}
