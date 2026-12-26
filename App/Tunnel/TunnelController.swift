import Foundation
import NetworkExtension
import Observation

// A disconnected status can be an intermediate step in a user-requested restart.
// A subsequent cancellation must survive status notifications and preference reloads.
enum TunnelIntent {
    case idle, connect, reconnect, stop

    // Return true if the same connection advances despite a pending Stop.
    @discardableResult
    mutating func observe(from previous: NEVPNStatus, to status: NEVPNStatus, starting: Bool = false) -> Bool {
        guard previous != status, status == .connecting || status == .connected || status == .reasserting else {
            return false
        }
        if previous.permitsConfigurationChange && !(self == .stop && starting) {
            self = .idle
        }
        return self == .stop
    }

    mutating func finishStart(cancelled: Bool) {
        if self == .connect || self == .reconnect { self = cancelled ? .stop : .idle }
    }
}

// Preferences can return a new manager for the same system configuration.
// A different object must match a unique, intact snapshot on both reads.
struct TunnelStopTarget {
    private weak var original: NETunnelProviderManager?
    private let installed: InstalledTunnel?

    init(_ manager: NETunnelProviderManager, configurations: [VPNConfiguration]) {
        original = manager
        installed = Self.uniqueProfile(manager, in: configurations)
    }

    func matches(_ manager: NETunnelProviderManager, configurations: [VPNConfiguration]) -> Bool {
        guard InstalledTunnel.owned(manager.protocolConfiguration) != nil else { return false }
        if manager === original { return installed == nil || InstalledTunnel(manager.protocolConfiguration) == installed }
        guard let installed else { return false }
        return Self.uniqueProfile(manager, in: configurations) == installed
    }

    private static func uniqueProfile(_ manager: NETunnelProviderManager, in entries: [VPNConfiguration]) -> InstalledTunnel? {
        guard entries.count == 1, let entry = entries.first, entry.manager === manager,
              entry.stillMatchesManager() else { return nil }
        return entry.installed
    }
}

// A preferences reload can replace the manager without changing the connection.
// Keep a pending disconnect reason independent of statistics and diagnostics.
struct TunnelFailure {
    private(set) var id: UUID?
    private(set) var awaitingStart = false
    private var connecting = false
    private var lateStartDeadline: ContinuousClock.Instant?

    mutating func beganStart() {
        id = nil
        awaitingStart = true
        connecting = true
        lateStartDeadline = nil
    }

    mutating func cancelledStart(at now: ContinuousClock.Instant = .now) {
        // Only the first acknowledgement can belong to the cancelled start.
        // Do not suppress a later connection from iOS Settings indefinitely.
        lateStartDeadline = now + .seconds(5)
    }

    func protectsStop(starting: Bool, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let lateStartDeadline else { return starting }
        return awaitingStart && now < lateStartDeadline
    }

    mutating func observe(from previous: NEVPNStatus, to status: NEVPNStatus, intent: TunnelIntent) -> NEVPNStatus? {
        guard previous != status else { return nil }
        id = nil
        awaitingStart = false
        switch status {
        case .connecting: connecting = true
        case .disconnecting: break
        case .disconnected:
            defer { connecting = false }
            guard !previous.permitsConfigurationChange, intent != .stop,
                  intent != .reconnect || connecting else { return nil }
            id = UUID()
            return connecting ? .connecting : previous
        default: connecting = false
        }
        return nil
    }
}

struct TunnelSamples {
    private(set) var sessionID = UUID()
    private(set) var stats: TunnelStats?
    private(set) var unavailable = false
    private var request: UUID?
    private var reconnects: UInt64?
    private var workerID: UInt64?

    mutating func begin() -> UUID? {
        guard request == nil else { return nil }
        request = UUID()
        return request
    }

    mutating func finish(_ id: UUID, snapshot: TunnelStats?, cancelled: Bool = false) {
        guard request == id else { return }
        request = nil
        guard !cancelled else { return }
        // A short reassertion can begin and end between two status notifications.
        if let snapshot {
            // The provider can also restart with the same reconnect count.
            if let reconnects, reconnects != snapshot.reconnects || workerID != snapshot.workerID {
                sessionID = UUID()
            }
            reconnects = snapshot.reconnects
            workerID = snapshot.workerID
        }
        stats = snapshot
        unavailable = snapshot == nil
    }
}

@MainActor @Observable
final class TunnelController {
    private(set) var status: NEVPNStatus = .invalid
    private(set) var configurations: [VPNConfiguration] = []
    private(set) var configurationKnown = false
    private(set) var busy = false
    private var samples = TunnelSamples()
    var stats: TunnelStats? { samples.stats }
    var statsUnavailable: Bool { samples.unavailable || (!configurationKnown && status == .connected) }
    var sessionID: UUID { samples.sessionID }
    var samplingSession: UUID? { configurationKnown && !busy && status == .connected ? sessionID : nil }
    var error: String?

    #if targetEnvironment(simulator)
    let supported = false
    #else
    let supported = true
    #endif

    @ObservationIgnored private var manager: NETunnelProviderManager?
    @ObservationIgnored private var stopTarget: TunnelStopTarget?
    private var intent = TunnelIntent.idle
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var failure = TunnelFailure()
    private var stopRequested: Bool { intent == .stop }
    var connecting: Bool { intent == .connect }
    var reconnecting: Bool { intent == .reconnect }
    @ObservationIgnored private var reloadRequested = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    private let loadManagers: (@MainActor () async throws -> [NETunnelProviderManager])?

    init(loadManagers: (@MainActor () async throws -> [NETunnelProviderManager])? = nil) {
        self.loadManagers = loadManagers
        configurationKnown = !supported && loadManagers == nil
        guard supported, loadManagers == nil else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStatus() }
            },
            center.addObserver(forName: .NEVPNConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.busy { self.reloadRequested = true }
                    else { Task { await self.load() } }
                }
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
        guard supported, !busy, !Task.isCancelled else { return }
        await start(.connect) {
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
        if let manager, InstalledTunnel.owned(manager.protocolConfiguration) != nil {
            stopTarget = TunnelStopTarget(manager, configurations: configurations)
            manager.connection.stopVPNTunnel()
        }
        updateStatus()
    }

    func reconnect(_ profile: Profile, disconnectOnSleep: Bool) async {
        guard supported, !busy, !stopRequested, !Task.isCancelled, configurationKnown, !needsRepair, let entry = current,
              entry.manager.connection.status == .connected, let previous = entry.installed,
              previous.matches(profile), entry.stillMatchesManager() else { return }
        await start(.reconnect) {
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
        guard samplingSession != nil, let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected, let request = samples.begin() else { return }
        let snapshot = try? await TunnelStats.read(session)
        let cancelled = Task.isCancelled || samplingSession == nil || manager?.connection !== session ||
            session.status != .connected
        samples.finish(request, snapshot: snapshot, cancelled: cancelled)
    }

    private func start(_ action: TunnelIntent, operation: () async throws -> Void) async {
        starting = true
        intent = action
        stopTarget = nil
        failure = TunnelFailure()
        error = nil
        defer {
            intent.finishStart(cancelled: Task.isCancelled)
            starting = false
        }
        await perform(operation)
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
        failure.beganStart()
        do { try manager.connection.startVPNTunnel() }
        catch {
            failure = TunnelFailure()
            throw error
        }
        do {
            let deadline = ContinuousClock.now + .seconds(5)
            // Stop can arrive before iOS acknowledges start. Wait for the transition
            // so the old disconnected status cannot swallow a user's cancellation.
            while manager.connection.status == .disconnected && failure.awaitingStart {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
        } catch {
            if !stopRequested && !Task.isCancelled {
                self.error = String(localized: "The tunnel could not connect.")
            }
            intent = .stop
            failure.cancelledStart()
            if stopTarget == nil { stopTarget = TunnelStopTarget(manager, configurations: configurations) }
            manager.connection.stopVPNTunnel()
            throw error
        }
        updateStatus()
        if !stopRequested && status == .invalid {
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
        if reloadRequested { try? await readPreferences() }
    }

    private func readPreferences() async throws {
        samples = TunnelSamples()
        defer { updateStatus() }
        while true {
            reloadRequested = false
            do {
                let managers: [NETunnelProviderManager]
                if let loadManagers { managers = try await loadManagers() }
                else { managers = try await NETunnelProviderManager.loadAllFromPreferences() }
                // A newer notification invalidates this snapshot, including for a pending start.
                if reloadRequested { continue }
                let previous = current?.installed
                configurations = managers.compactMap(VPNConfiguration.init)
                if current?.installed != previous { failure = TunnelFailure() }
                if !configurationKnown { error = nil }
                configurationKnown = true
                return
            } catch {
                if reloadRequested { continue }
                // Retain the previous connection only so that Stop is still available.
                configurations = []
                configurationKnown = false
                failure = TunnelFailure()
                self.error = String(localized: "Could not read the VPN configuration.")
                throw error
            }
        }
    }

    private func updateStatus() {
        let previous = status
        let previousManager = manager
        for index in configurations.indices {
            configurations[index].status = configurations[index].manager.connection.status
        }
        if configurationKnown { manager = current?.manager }
        status = manager?.connection.status ?? .invalid
        if status != previous || manager !== previousManager { samples = TunnelSamples() }
        let retryStop = intent.observe(from: previous, to: status, starting: failure.protectsStop(starting: starting))
        let cause = failure.observe(from: previous, to: status, intent: intent)
        if retryStop, let manager, stopTarget?.matches(manager, configurations: configurations) == true {
            manager.connection.stopVPNTunnel()
        }
        guard let cause, configurationKnown, let generation = failure.id, let connection = manager?.connection else { return }
        Task {
            var reason: Error?
            do { try await connection.fetchLastDisconnectError() } catch { reason = error }
            guard generation == failure.id, !stopRequested, status == .disconnected, configurationKnown else { return }
            if let message = Self.disconnectMessage(after: cause, failure: reason as NSError?) {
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
