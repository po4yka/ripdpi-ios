import Foundation
import NetworkExtension
import RipdpiConfiguration

struct InstalledTunnel: Equatable {
    let id: UUID
    let server: String
    let port: UInt16
    let dns: String
    let disconnectOnSleep: Bool

    init?(_ config: NEVPNProtocol?) {
        guard let tunnel = Self.owned(config), let id = Self.profileID(tunnel),
              let endpoint = try? TunnelConfiguration(tunnel) else { return nil }
        self.id = id
        server = endpoint.server
        port = endpoint.port
        dns = endpoint.dns
        disconnectOnSleep = tunnel.disconnectOnSleep
    }

    static var providerID: String? { Bundle.main.bundleIdentifier.map { $0 + ".PacketTunnel" } }

    static func configuration(for profile: Profile, disconnectOnSleep: Bool) throws -> NETunnelProviderProtocol {
        let result = try profile.validatedProtocol()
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
