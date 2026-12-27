import RipdpiKit

final class PacketTunnelProvider: RipdpiPacketTunnelProvider {
    override func trojanCredentials(for configuration: TunnelConfiguration) throws -> TrojanCredentials {
        #if DEBUG
        guard let reference = configuration.trojan else { throw RipdpiError.invalidConfiguration }
        let binding = ProfileSecretReader.Binding(
            reference: reference.id, profileID: reference.profileID, revision: reference.revision,
            server: configuration.server, port: Int(configuration.port), dns: configuration.dns
        )
        let secret = try TrojanSecret.resolve(binding, using: ProfileSecretReader())
        return try TrojanCredentials(serverName: secret.serverName, password: secret.password)
        #else
        throw RipdpiError.invalidConfiguration
        #endif
    }
}
