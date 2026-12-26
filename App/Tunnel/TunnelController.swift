import Foundation
import NetworkExtension
import Observation
import RipdpiConfiguration

@MainActor @Observable
final class TunnelController {
    private(set) var status: NEVPNStatus = .invalid
    private(set) var configuredProfileID: UUID?
    private(set) var busy = false
    private(set) var stats: TunnelStats?
    var error: String?

    #if targetEnvironment(simulator)
    let supported = false
    #else
    let supported = true
    #endif

    @ObservationIgnored private var manager: NETunnelProviderManager?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var sampling: UUID?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        guard supported else { return }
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

    func load() async {
        guard supported, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await readPreferences()
        } catch {
            self.error = String(localized: "Could not read the VPN configuration.")
        }
    }

    func connect(_ profile: Profile, disconnectOnSleep: Bool) async {
        guard supported, !busy else { return }
        guard let config = try? InstalledTunnel.configuration(for: profile, disconnectOnSleep: disconnectOnSleep),
              let requested = InstalledTunnel(config) else {
            error = String(localized: "Check the profile address, port and DNS server.")
            return
        }
        busy = true
        stopRequested = false
        error = nil
        defer { busy = false }
        do {
            try await readPreferences()
            guard !stopRequested, !Task.isCancelled else { return }
            guard status.permitsConfigurationChange else {
                error = String(localized: "Disconnect before changing the VPN configuration.")
                return
            }
            let target = manager ?? NETunnelProviderManager()
            if !target.isEnabled || target.isOnDemandEnabled ||
                InstalledTunnel(target.protocolConfiguration) != requested {
                target.protocolConfiguration = config
                target.localizedDescription = "RIPDPI"
                target.isOnDemandEnabled = false
                target.isEnabled = true
                try await target.saveToPreferences()
                try await target.loadFromPreferences()
                adopt(target)
            }
            guard !stopRequested, !Task.isCancelled else { return }
            guard InstalledTunnel(target.protocolConfiguration) == requested else {
                error = String(localized: "The VPN configuration changed. Select the profile again.")
                return
            }
            try await start(target)
        } catch {
            await recover()
        }
    }

    func disconnect() {
        stopRequested = true
        if InstalledTunnel.owned(manager?.protocolConfiguration) != nil {
            manager?.connection.stopVPNTunnel()
        }
        updateStatus()
    }

    func reconnect() async {
        guard supported, !busy, let manager, manager.connection.status == .connected,
              let previous = InstalledTunnel(manager.protocolConfiguration) else { return }
        busy = true
        stopRequested = false
        error = nil
        defer { busy = false }
        manager.connection.stopVPNTunnel()
        do {
            let deadline = ContinuousClock.now + .seconds(15)
            while manager.connection.status != .disconnected {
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
            guard let current = self.manager, InstalledTunnel(current.protocolConfiguration) == previous else {
                error = String(localized: "The VPN configuration changed. Select the profile again.")
                return
            }
            try await start(current)
        } catch {
            await recover()
        }
    }

    func removeConfiguration() async {
        guard supported, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await readPreferences()
            guard let manager else { return }
            guard status.permitsConfigurationChange else {
                error = String(localized: "Disconnect before removing the VPN configuration.")
                return
            }
            try await manager.removeFromPreferences()
            adopt(nil)
        } catch {
            self.error = String(localized: "Could not remove the VPN configuration.")
        }
    }

    func refreshStats() async {
        guard sampling == nil, let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { return }
        let request = UUID()
        sampling = request
        let snapshot = try? await TunnelStats.read(session)
        guard sampling == request else { return }
        sampling = nil
        stats = session.status == .connected ? snapshot : nil
    }

    private func start(_ target: NETunnelProviderManager) async throws {
        guard target.isEnabled, target.connection.status == .disconnected,
              let config = InstalledTunnel.owned(target.protocolConfiguration) else {
            throw URLError(.cannotConnectToHost)
        }
        _ = try TunnelConfiguration(config)
        try target.connection.startVPNTunnel()
        let deadline = ContinuousClock.now + .seconds(5)
        while target.connection.status == .disconnected && !stopRequested && !Task.isCancelled {
            guard ContinuousClock.now < deadline else {
                target.connection.stopVPNTunnel()
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        updateStatus()
    }

    private func readPreferences() async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let owned = managers.filter { InstalledTunnel.owned($0.protocolConfiguration) != nil }
        guard owned.count < 2 else { throw URLError(.cannotParseResponse) }
        adopt(owned.first)
    }

    private func adopt(_ target: NETunnelProviderManager?) {
        manager = InstalledTunnel.owned(target?.protocolConfiguration) == nil ? nil : target
        configuredProfileID = InstalledTunnel.profileID(target?.protocolConfiguration)
        sampling = nil
        stats = nil
        updateStatus()
    }

    private func updateStatus() {
        let previous = status
        status = manager?.connection.status ?? .invalid
        if status != .connected {
            stats = nil
            sampling = nil
        }
        if !busy && (status == .connecting || status == .connected) && status != previous {
            stopRequested = false
        }
        if !stopRequested && !busy && status == .disconnected && (previous == .connecting || previous == .reasserting) {
            error = String(localized: "The tunnel could not connect.")
        }
    }

    private func recover() async {
        do {
            try await readPreferences()
        } catch {
            self.error = String(localized: "Could not read the VPN configuration.")
            return
        }
        if !stopRequested && !Task.isCancelled {
            error = String(localized: "Could not start the VPN. Check the system configuration and try again.")
        }
    }
}

extension NEVPNStatus {
    var permitsConfigurationChange: Bool { self == .invalid || self == .disconnected }
}
