import Foundation
import Network
import NetworkExtension
import Observation

// A disconnected status can be an intermediate step in a user-requested restart.
// A subsequent cancellation must survive status notifications and preference reloads.
enum TunnelIntent {
    case idle, connect, reconnect, stop, stoppingCandidate

    mutating func failedStart(candidateTimedOut: Bool, cancelled: Bool) {
        self = candidateTimedOut && self != .stop && !cancelled ? .stoppingCandidate : .stop
    }

    mutating func resumeAfterTimeout(status: NEVPNStatus, failure: TunnelFailure,
                                     at now: ContinuousClock.Instant = .now) -> Bool {
        guard self == .stoppingCandidate, status == .disconnected,
              !failure.protectsStop(starting: false, at: now) else { return false }
        self = .reconnect
        return true
    }

    // Return true if the same connection advances despite a pending Stop.
    @discardableResult
    mutating func observe(from previous: NEVPNStatus, to status: NEVPNStatus, starting: Bool = false,
                          managerChanged: Bool = false) -> Bool {
        // A reload can replace the stopped manager while the new object still reports
        // the same active status. The caller must check the exact stop target again.
        guard previous != status || (managerChanged && (self == .stoppingCandidate || (self == .stop && starting))),
              status == .connecting || status == .connected || status == .reasserting else {
            return false
        }
        if self == .stoppingCandidate { return true }
        if previous.permitsConfigurationChange && !(self == .stop && starting) {
            self = .idle
        }
        return self == .stop
    }

    mutating func finishStart(cancelled: Bool) {
        if self == .stoppingCandidate { self = .stop }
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
            guard !previous.permitsConfigurationChange, intent != .stop, intent != .stoppingCandidate,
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
    #if DEBUG
    private let switchJournal: ProfileSwitch.Journal
    private var switchTask: Task<ProfileSwitch.Outcome, Never>?
    private(set) var switchResult: ProfileSwitch.Outcome?
    private(set) var pendingRecovery: Bool
    var switching: Bool { switchTask != nil }
    var reconnecting: Bool { intent == .reconnect || switching }
    #else
    var reconnecting: Bool { intent == .reconnect }
    #endif
    @ObservationIgnored private var reloadRequested = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    private let loadManagers: (@MainActor () async throws -> [NETunnelProviderManager])?

    var defersSubscriptionRefresh: Bool {
        #if DEBUG
        busy || switching || pendingRecovery
        #else
        busy
        #endif
    }

    init(recoveryDirectory: URL? = nil, loadManagers: (@MainActor () async throws -> [NETunnelProviderManager])? = nil) {
        #if DEBUG
        let journal = recoveryDirectory.map { ProfileSwitch.Journal(directory: $0) } ?? ProfileSwitch.Journal()
        switchJournal = journal
        pendingRecovery = journal.pending
        #endif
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
        #if DEBUG
        switchTask?.cancel()
        #endif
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
            guard try await waitForDisconnect(entry.manager) else { return }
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

    private func waitForDisconnect(_ target: NETunnelProviderManager) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(15)
        while target.connection.status != .disconnected {
            updateStatus()
            guard !stopRequested else { return false }
            guard status != .invalid, ContinuousClock.now < deadline else {
                error = String(localized: "The VPN did not disconnect in time.")
                return false
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        updateStatus()
        return true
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

    @discardableResult
    private func configureAndStart(_ profile: Profile, disconnectOnSleep: Bool, candidate: Bool = false) async throws -> Bool {
        guard configurationKnown, !needsRepair else {
            error = String(localized: "Check the VPN configurations in Settings before continuing.")
            return false
        }
        guard let config = try? InstalledTunnel.configuration(for: profile, disconnectOnSleep: disconnectOnSleep),
              let requested = InstalledTunnel(config) else {
            error = String(localized: "Check the profile address, port and DNS server.")
            return false
        }
        let target = manager ?? NETunnelProviderManager()
        guard target.connection.status.permitsConfigurationChange else {
            error = String(localized: "Disconnect before changing the VPN configuration.")
            return false
        }
        if !target.isEnabled || target.isOnDemandEnabled || InstalledTunnel(target.protocolConfiguration) != requested {
            target.protocolConfiguration = config
            target.localizedDescription = "RIPDPI"
            target.isOnDemandEnabled = false
            target.isEnabled = true
            try await target.saveToPreferences()
            try await readPreferences()
        }
        guard !stopRequested, !Task.isCancelled else { return false }
        guard !needsRepair, let manager, manager.isEnabled, !manager.isOnDemandEnabled,
              manager.connection.status == .disconnected, InstalledTunnel(manager.protocolConfiguration) == requested else {
            error = String(localized: "The VPN configuration changed. Select the profile again.")
            return false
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
            if !candidate && !stopRequested && !Task.isCancelled {
                self.error = String(localized: "The tunnel could not connect.")
            }
            intent.failedStart(candidateTimedOut: candidate && (error as? URLError)?.code == .timedOut,
                               cancelled: Task.isCancelled)
            failure.cancelledStart()
            if stopTarget == nil { stopTarget = TunnelStopTarget(manager, configurations: configurations) }
            manager.connection.stopVPNTunnel()
            throw error
        }
        updateStatus()
        if !stopRequested && status == .invalid {
            error = String(localized: "The tunnel could not connect.")
        }
        return !stopRequested && status != .invalid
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
        #if DEBUG
        if status != previous { switchResult = nil }
        #endif
        let retryStop = intent.observe(from: previous, to: status, starting: failure.protectsStop(starting: starting),
                                       managerChanged: manager !== previousManager)
        let cause = failure.observe(from: previous, to: status, intent: intent)
        if retryStop, let manager, stopTarget?.matches(manager, configurations: configurations) == true {
            manager.connection.stopVPNTunnel()
        }
        #if DEBUG
        // A switch handles its own failures, including the intentional stop before rollback.
        if switching { return }
        #endif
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

#if DEBUG
extension TunnelController {
    func switchPlan(in library: Library, candidateID: UUID?, disconnectOnSleep: Bool) throws -> ProfileSwitch {
        guard supported, configurationKnown, !busy, !needsRepair, !library.busy, !stopRequested || status == .disconnected,
              let entry = current,
              entry.stillMatchesManager(), entry.manager.isEnabled, !entry.manager.isOnDemandEnabled else {
            throw LibraryError.changed
        }
        let plan: ProfileSwitch
        if pendingRecovery {
            plan = try switchJournal.read(in: library.profiles)
        } else {
            guard status == .connected, let previous = activeProfile(in: library.profiles),
                  let installed = entry.installed, let candidate = library.profiles.first(where: { $0.id == candidateID })
            else { throw LibraryError.changed }
            plan = try ProfileSwitch(previous: .init(previous, disconnectOnSleep: installed.disconnectOnSleep),
                                     candidate: .init(candidate, disconnectOnSleep: disconnectOnSleep))
        }
        guard plan.owns(entry.installed), !library.isRefreshing(plan.previous.profile),
              !library.isRefreshing(plan.candidate.profile) else { throw LibraryError.changed }
        return plan
    }

    func forgetRecovery() {
        guard !busy else { return }
        do {
            try switchJournal.clear()
            pendingRecovery = false
        } catch { self.error = LibraryError.storage.localizedDescription }
    }

    func switchProfile(_ plan: ProfileSwitch, in library: Library, check: HTTPSCheck, restoring: Bool) async {
        guard restoring == pendingRecovery, !Task.isCancelled,
              let currentPlan = try? switchPlan(in: library, candidateID: plan.candidate.profile.id,
                                                disconnectOnSleep: plan.candidate.installed.disconnectOnSleep),
              currentPlan.previous == plan.previous, currentPlan.candidate == plan.candidate else {
            error = String(localized: "Could not prepare the profile switch. Check the profiles and VPN settings.")
            return
        }
        await start(.reconnect) {
            switchResult = nil
            let task = Task { @MainActor in
                await plan.run(journal: switchJournal, restoring: restoring) { target in
                    try await self.activate(target, for: plan)
                } verify: { target in
                    try await self.verify(target, check: check)
                }
            }
            switchTask = task
            let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            switchTask = nil
            pendingRecovery = switchJournal.pending
            if task.isCancelled || Task.isCancelled || outcome == .stopped {
                // Stop can arrive during a preference load or before start is acknowledged.
                // Cancellation of the parent task does not call the Stop button handler.
                stopSwitch(plan)
                return
            }
            switch outcome {
            case .switched, .restored:
                guard !stopRequested, status == .connected else { return }
                switchResult = outcome
                error = nil
            case .rejected:
                error = String(localized: "Could not prepare the profile switch. Check the profiles and VPN settings.")
            case .unverified:
                stopSwitch(plan)
                error = String(localized: "The profile switch failed. VPN protection is not confirmed. Restore the previous profile in Diagnostics.")
            case .stopped: break
            }
        }
    }

    private func stopSwitch(_ plan: ProfileSwitch) {
        // If a read failed the controller retains the last manager for Stop only.
        guard !needsRepair, let manager, current?.stillMatchesManager() != false,
              plan.owns(InstalledTunnel(manager.protocolConfiguration)) else { return }
        disconnect()
    }

    private func activate(_ target: ProfileSwitch.Target, for plan: ProfileSwitch) async throws {
        // A disconnected status can still predate the start request for B. Keep
        // stopping late acknowledgements until the same grace period as Stop ends.
        if intent == .stoppingCandidate {
            guard target == plan.previous else { throw LibraryError.changed }
            while failure.protectsStop(starting: false) {
                try Task.checkCancellation()
                updateStatus()
                if !failure.awaitingStart { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await readPreferences()
        try Task.checkCancellation()
        guard !stopRequested, !needsRepair, let entry = current, entry.stillMatchesManager(),
              plan.owns(entry.installed), entry.manager.isEnabled, !entry.manager.isOnDemandEnabled else {
            throw LibraryError.changed
        }
        if intent == .stoppingCandidate && entry.installed != plan.candidate.installed { throw LibraryError.changed }
        if entry.installed == target.installed && entry.manager.connection.status == .connected { return }
        if entry.manager.connection.status != .disconnected {
            entry.manager.connection.stopVPNTunnel()
            guard try await waitForDisconnect(entry.manager) else { throw URLError(.timedOut) }
            try await readPreferences()
            try Task.checkCancellation()
        }
        guard !stopRequested, !needsRepair, current?.installed == entry.installed, current?.stillMatchesManager() == true,
              manager?.connection.status == .disconnected, manager?.isEnabled == true,
              manager?.isOnDemandEnabled == false else { throw LibraryError.changed }
        if intent == .stoppingCandidate {
            guard intent.resumeAfterTimeout(status: status, failure: failure) else {
                throw LibraryError.changed
            }
            stopTarget = nil
        }
        // Do not verify an unrelated connection if iOS changed the manager
        // before this operation could submit its own start request.
        guard try await configureAndStart(target.profile, disconnectOnSleep: target.installed.disconnectOnSleep,
                                          candidate: target == plan.candidate) else { throw LibraryError.changed }
        let deadline = ContinuousClock.now + .seconds(20)
        while manager?.connection.status != .connected {
            try Task.checkCancellation()
            updateStatus()
            guard !stopRequested, status == .connecting || status == .reasserting,
                  ContinuousClock.now < deadline else { throw URLError(.cannotConnectToHost) }
            try await Task.sleep(for: .milliseconds(100))
        }
        updateStatus()
    }

    private func verify(_ target: ProfileSwitch.Target, check: HTTPSCheck) async throws {
        guard !stopRequested, configurationKnown, !needsRepair, let entry = current,
              entry.installed == target.installed, entry.stillMatchesManager(),
              let session = entry.manager.connection as? NETunnelProviderSession,
              session.status == .connected else { throw LibraryError.changed }
        let generation = sessionID
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        var paths = monitor.makeAsyncIterator()
        guard await paths.next()?.status == .satisfied else { throw URLError(.notConnectedToInternet) }
        var changed = false
        let watch = Task { @MainActor in
            if await paths.next() != nil { changed = true }
        }
        defer { watch.cancel() }
        let before = try await TunnelStats.read(session)
        try Task.checkCancellation()
        guard !changed, sessionID == generation, session.status == .connected else { throw LibraryError.changed }
        _ = try await check.run()
        let after = try await TunnelStats.read(session)
        guard !changed, !reloadRequested, !stopRequested, sessionID == generation, session.status == .connected,
              entry.stillMatchesManager(), ProfileSwitch.progressed(from: before, to: after) else {
            throw LibraryError.changed
        }
    }
}
#endif
