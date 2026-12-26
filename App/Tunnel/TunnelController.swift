import Foundation
import NetworkExtension
import Observation

// A disconnected status can be an intermediate step in a user-requested restart.
// A subsequent cancellation must survive status notifications and preference reloads.
enum TunnelIntent {
    case idle, reconnect, stop

    mutating func observe(from previous: NEVPNStatus, to status: NEVPNStatus) {
        if previous.permitsConfigurationChange && (status == .connecting || status == .connected) {
            self = .idle
        }
    }

    mutating func finishReconnect(cancelled: Bool) {
        if self == .reconnect { self = cancelled ? .stop : .idle }
    }
}

@MainActor @Observable
final class TunnelController {
    private(set) var status: NEVPNStatus = .invalid
    private(set) var configurations: [VPNConfiguration] = []
    private(set) var configurationKnown = false
    private(set) var busy = false
    private(set) var stats: TunnelStats?
    private(set) var statsUnavailable = false
    private(set) var sessionID = UUID()
    var error: String?

    #if targetEnvironment(simulator)
    let supported = false
    #else
    let supported = true
    #endif

    @ObservationIgnored private var manager: NETunnelProviderManager?
    private var intent = TunnelIntent.idle
    private var stopRequested: Bool { intent == .stop }
    var reconnecting: Bool { intent == .reconnect }
    @ObservationIgnored private var reloadRequested = false
    @ObservationIgnored private var sampling: UUID?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    private let loadManagers: (@MainActor () async throws -> [NETunnelProviderManager])?

    init(loadManagers: (@MainActor () async throws -> [NETunnelProviderManager])? = nil) {
        self.loadManagers = loadManagers
        configurationKnown = !supported && loadManagers == nil
        guard supported, loadManagers == nil else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateStatus() }
            },
            center.addObserver(forName: .NEVPNConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.load() }
            }
        ]
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    var needsRepair: Bool {
        configurations.count > 1 || configurations.contains { $0.installed == nil }
    }

    private var current: VPNConfiguration? {
        configurations.first { !$0.status.permitsConfigurationChange } ?? configurations.first
    }

    var configuredProfileID: UUID? { current?.installed?.id }

    func activeProfile(in profiles: [Profile]) -> Profile? {
        guard configurationKnown, active, let installed = current?.installed else { return nil }
        return profiles.first(where: installed.matches)
    }

    func changeError(for profiles: [Profile], replacingWith replacement: [Profile] = []) -> String? {
        if busy { return String(localized: "Wait for the VPN settings to finish updating.") }
        if !configurationKnown || needsRepair || current?.stillMatchesManager() == false {
            return String(localized: "Check the VPN configurations in Settings before continuing.")
        }
        if let installed = current?.installed, let prior = profiles.first(where: { $0.id == installed.id }),
           !installed.matches(prior) || !replacement.contains(where: installed.matches) {
            return String(localized: "Remove the VPN configuration in Settings before changing this profile.")
        }
        return nil
    }

    func load() async {
        guard supported || loadManagers != nil else { return }
        if busy {
            reloadRequested = true
            return
        }
        await perform { try await readPreferences() }
    }

    func connect(_ profile: Profile, disconnectOnSleep: Bool) async {
        guard supported, !busy else { return }
        intent = .idle
        error = nil
        await perform {
            try await readPreferences()
            guard !stopRequested, !Task.isCancelled else { return }
            guard status.permitsConfigurationChange else {
                error = String(localized: "Disconnect before changing the VPN configuration.")
                return
            }
            try await configureAndStart(profile, disconnectOnSleep: disconnectOnSleep)
        }
    }

    func disconnect() {
        intent = .stop
        if InstalledTunnel.owned(manager?.protocolConfiguration) != nil {
            manager?.connection.stopVPNTunnel()
        }
        updateStatus()
    }

    func reconnect(_ profile: Profile, disconnectOnSleep: Bool) async {
        guard supported, !busy, !stopRequested, !Task.isCancelled, configurationKnown, !needsRepair, let entry = current,
              entry.manager.connection.status == .connected, let previous = entry.installed,
              previous.matches(profile), entry.stillMatchesManager() else { return }
        error = nil
        await perform {
            intent = .reconnect
            defer { intent.finishReconnect(cancelled: Task.isCancelled) }
            entry.manager.connection.stopVPNTunnel()
            let deadline = ContinuousClock.now + .seconds(15)
            while entry.manager.connection.status != .disconnected {
                updateStatus()
                guard !stopRequested else { return }
                guard status != .invalid, ContinuousClock.now < deadline else {
                    error = String(localized: "The VPN did not disconnect in time.")
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            updateStatus()
            guard !stopRequested, !Task.isCancelled else { return }
            try await readPreferences()
            guard !stopRequested, !Task.isCancelled else { return }
            guard current?.installed == previous, status == .disconnected,
                  manager?.isEnabled == true, manager?.isOnDemandEnabled == false else {
                error = String(localized: "The VPN configuration changed. Select the profile again.")
                return
            }
            try await configureAndStart(profile, disconnectOnSleep: disconnectOnSleep)
        }
    }

    func removeConfiguration(id: UUID) async {
        guard supported, !busy else { return }
        guard configurationKnown, let entry = configurations.first(where: { $0.id == id }) else {
            error = String(localized: "The VPN configuration changed. Select the profile again.")
            return
        }
        error = nil
        await perform {
            // Reload this manager by its system identity. Never substitute a duplicate.
            reloadRequested = true
            do {
                try await entry.manager.loadFromPreferences()
                guard !Task.isCancelled else { return }
                guard entry.stillMatchesManager() else {
                    error = String(localized: "The VPN configuration changed. Select the profile again.")
                    return
                }
                guard entry.status.permitsConfigurationChange,
                      entry.manager.connection.status.permitsConfigurationChange else {
                    error = String(localized: "Disconnect before removing the VPN configuration.")
                    return
                }
                try await entry.manager.removeFromPreferences()
            } catch {
                if !Task.isCancelled { self.error = String(localized: "Could not remove the VPN configuration.") }
            }
        }
    }

    func refreshStats() async {
        guard configurationKnown, sampling == nil, let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { return }
        let request = UUID()
        sampling = request
        let snapshot = try? await TunnelStats.read(session)
        guard sampling == request else { return }
        sampling = nil
        guard !Task.isCancelled else { return }
        stats = session.status == .connected ? snapshot : nil
        statsUnavailable = session.status == .connected && snapshot == nil
    }

    private func configureAndStart(_ profile: Profile, disconnectOnSleep: Bool) async throws {
        guard configurationKnown, !needsRepair else {
            error = String(localized: "Check the VPN configurations in Settings before continuing.")
            return
        }
        guard let config = try? InstalledTunnel.configuration(for: profile, disconnectOnSleep: disconnectOnSleep),
              let requested = InstalledTunnel(config) else {
            error = String(localized: "Check the profile address, port and DNS server.")
            return
        }
        let target = manager ?? NETunnelProviderManager()
        guard target.connection.status.permitsConfigurationChange else {
            error = String(localized: "Disconnect before changing the VPN configuration.")
            return
        }
        if !target.isEnabled || target.isOnDemandEnabled || InstalledTunnel(target.protocolConfiguration) != requested {
            target.protocolConfiguration = config
            target.localizedDescription = "RIPDPI"
            target.isOnDemandEnabled = false
            target.isEnabled = true
            try await target.saveToPreferences()
            try await readPreferences()
        }
        guard !stopRequested, !Task.isCancelled else { return }
        guard !needsRepair, let manager, manager.isEnabled, !manager.isOnDemandEnabled,
              manager.connection.status == .disconnected, InstalledTunnel(manager.protocolConfiguration) == requested else {
            error = String(localized: "The VPN configuration changed. Select the profile again.")
            return
        }
        try manager.connection.startVPNTunnel()
        do {
            let deadline = ContinuousClock.now + .seconds(5)
            while manager.connection.status == .disconnected && !stopRequested {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled { intent = .stop }
            manager.connection.stopVPNTunnel()
            throw error
        }
        updateStatus()
        if !stopRequested && (status == .invalid || status == .disconnecting) {
            error = String(localized: "The tunnel could not connect.")
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await operation()
        } catch {
            if configurationKnown {
                reloadRequested = true
                if !stopRequested && !Task.isCancelled {
                    self.error = String(localized: "Could not start the VPN. Check the system configuration and try again.")
                }
            }
        }
        // Coalesce notifications while a save, removal or load is in progress.
        while reloadRequested {
            reloadRequested = false
            do { try await readPreferences() } catch { continue }
        }
    }

    private func readPreferences() async throws {
        defer {
            sampling = nil
            stats = nil
            statsUnavailable = !configurationKnown && status == .connected
            sessionID = UUID()
            updateStatus()
        }
        do {
            let managers: [NETunnelProviderManager]
            if let loadManagers { managers = try await loadManagers() }
            else { managers = try await NETunnelProviderManager.loadAllFromPreferences() }
            configurations = managers.compactMap(VPNConfiguration.init)
            if !configurationKnown { error = nil }
            configurationKnown = true
        } catch {
            // Retain the previous connection only so that Stop is still available.
            configurations = []
            configurationKnown = false
            self.error = String(localized: "Could not read the VPN configuration.")
            throw error
        }
    }

    private func updateStatus() {
        let previous = status
        for index in configurations.indices {
            configurations[index].status = configurations[index].manager.connection.status
        }
        if configurationKnown { manager = current?.manager }
        status = manager?.connection.status ?? .invalid
        if status != previous { sessionID = UUID() }
        if status != .connected {
            stats = nil
            sampling = nil
            statsUnavailable = false
        }
        intent.observe(from: previous, to: status)
        guard intent == .idle, status == .disconnected, !previous.permitsConfigurationChange,
              let connection = manager?.connection else { return }
        let generation = sessionID
        Task {
            var failure: Error?
            do { try await connection.fetchLastDisconnectError() } catch { failure = error }
            guard generation == sessionID, !stopRequested, status == .disconnected else { return }
            if let message = Self.disconnectMessage(after: previous, failure: failure as NSError?) {
                error = message
            }
        }
    }

    static func disconnectMessage(after previous: NEVPNStatus, failure: NSError?) -> String? {
        if let failure, failure.domain == NEVPNConnectionErrorDomain {
            switch NEVPNConnectionError(rawValue: failure.code) {
            case .noNetworkAvailable, .unrecoverableNetworkChange:
                return String(localized: "The VPN disconnected because the network is unavailable.")
            case .pluginFailed:
                return String(localized: "The VPN extension stopped unexpectedly.")
            case .configurationFailed, .configurationNotFound:
                return String(localized: "The VPN configuration is unavailable.")
            default: break
            }
        }
        if previous == .disconnecting && failure == nil { return nil }
        if previous == .connecting { return String(localized: "The tunnel could not connect.") }
        return String(localized: "The VPN disconnected unexpectedly.")
    }
}

extension NEVPNStatus {
    var permitsConfigurationChange: Bool { self == .invalid || self == .disconnected }
}
