import Foundation
import NetworkExtension
import RipdpiConfiguration

struct InstalledTunnel: Equatable {
    let secretReference: UUID?
    let revision: UInt64
    let id: UUID
    let server: String
    let port: UInt16
    let dns: String
    let disconnectOnSleep: Bool

    init?(_ config: NEVPNProtocol?) {
        guard let tunnel = Self.owned(config), let id = Self.profileID(tunnel),
              let endpoint = try? TunnelConfiguration(tunnel) else { return nil }
        if let value = tunnel.providerConfiguration?["profileRevision"] {
            guard let raw = value as? String, let revision = UInt64(raw), revision > 0,
                  String(revision) == raw else { return nil }
            self.revision = revision
        } else {
            revision = 1
        }
        secretReference = endpoint.trojan?.id
        self.id = id
        server = endpoint.server
        port = endpoint.port
        dns = endpoint.dns
        disconnectOnSleep = tunnel.disconnectOnSleep
    }

    func matches(_ profile: Profile) -> Bool {
        secretReference == profile.secretReference && (secretReference != nil) == (profile.transport == .trojan) &&
            id == profile.id && revision == profile.revision && server == profile.server && Int(port) == profile.port && dns == profile.dns
    }

    static var providerID: String? { Bundle.main.bundleIdentifier.map { $0 + ".PacketTunnel" } }

    static func configuration(for profile: Profile, disconnectOnSleep: Bool) throws -> NETunnelProviderProtocol {
        if let reason = profile.capabilities.reason { throw reason }
        let result = try profile.validatedProtocol()
        result.providerConfiguration?["profileRevision"] = String(profile.revision)
        result.providerBundleIdentifier = providerID
        result.providerConfiguration?["profileID"] = profile.id.uuidString
        result.disconnectOnSleep = disconnectOnSleep
        return result
    }

    static func owned(_ config: NEVPNProtocol?) -> NETunnelProviderProtocol? {
        guard let providerID, let tunnel = config as? NETunnelProviderProtocol,
              tunnel.providerBundleIdentifier == providerID else { return nil }
        return tunnel
    }

    static func profileID(_ config: NEVPNProtocol?) -> UUID? {
        guard let id = owned(config)?.providerConfiguration?["profileID"] as? String else { return nil }
        return UUID(uuidString: id)
    }
}

// Keep the exact manager that the user selected. Separate entries can share a profile ID
// or have no valid profile at all. An ID expires on the next preferences read.
struct VPNConfiguration: Identifiable, Equatable {
    let id = UUID()
    let manager: NETunnelProviderManager
    let name: String
    let installed: InstalledTunnel?
    var status: NEVPNStatus
    private let server: String?
    private let options: NSDictionary?
    private let disconnectOnSleep: Bool
    private let enabled: Bool
    private let onDemand: Bool

    init?(_ manager: NETunnelProviderManager) {
        guard let config = InstalledTunnel.owned(manager.protocolConfiguration) else { return nil }
        self.manager = manager
        name = manager.localizedDescription ?? "RIPDPI"
        installed = InstalledTunnel(config)
        status = manager.connection.status
        server = config.serverAddress
        options = config.providerConfiguration as NSDictionary?
        disconnectOnSleep = config.disconnectOnSleep
        enabled = manager.isEnabled
        onDemand = manager.isOnDemandEnabled
    }

    func stillMatchesManager() -> Bool {
        guard let current = InstalledTunnel.owned(manager.protocolConfiguration) else { return false }
        return manager.isEnabled == enabled && manager.isOnDemandEnabled == onDemand &&
            current.serverAddress == server && (current.providerConfiguration as NSDictionary?) == options &&
            current.disconnectOnSleep == disconnectOnSleep && (manager.localizedDescription ?? "RIPDPI") == name
    }
}

// The app selection can differ from the configuration that iOS starts from Settings.
enum ProfileUse: Equatable {
    case active, installed, next, differentRevision

    static func state(of profile: Profile, selectedID: UUID?, known: Bool,
                      configurations: [VPNConfiguration]) -> Self? {
        guard known, configurations.count <= 1 else { return nil }
        if let entry = configurations.first {
            guard let installed = entry.installed, entry.stillMatchesManager() else { return nil }
            if installed.id == profile.id {
                guard installed.matches(profile) else { return .differentRevision }
                return entry.status == .connected ? .active : .installed
            }
        }
        return profile.id == selectedID ? .next : nil
    }
}
