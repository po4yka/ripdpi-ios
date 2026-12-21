import NetworkExtension
import XCTest
@testable import RIPDPI

final class TunnelTests: XCTestCase {
    private let profile = Profile(name: "Office", server: "192.0.2.1", port: 1080, dns: "192.0.2.53")

    func testProviderRoundTripAndOwnership() throws {
        let config = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: true)
        XCTAssertEqual(config.providerBundleIdentifier, try XCTUnwrap(Bundle.main.bundleIdentifier) + ".PacketTunnel")
        let installed = try XCTUnwrap(InstalledTunnel(config))
        XCTAssertEqual(installed.id, profile.id)
        XCTAssertEqual(installed.server, "192.0.2.1")
        XCTAssertEqual(installed.port, 1080)
        XCTAssertEqual(installed.dns, "192.0.2.53")
        XCTAssertTrue(installed.disconnectOnSleep)
        XCTAssertEqual(Set(config.providerConfiguration?.keys.map { $0 } ?? []), ["port", "dns", "profileID"])

        config.providerBundleIdentifier = "example.other.PacketTunnel"
        XCTAssertNil(InstalledTunnel.owned(config))
        XCTAssertNil(InstalledTunnel.profileID(config))
        XCTAssertNil(InstalledTunnel(config))
    }

    func testReconnectRequiresTheSameProfileAndSettings() throws {
        let config = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        let saved = try XCTUnwrap(InstalledTunnel(config))
        config.disconnectOnSleep = true
        XCTAssertNotEqual(InstalledTunnel(config), saved)
        config.disconnectOnSleep = false
        config.providerConfiguration?["port"] = 1081
        XCTAssertNotEqual(InstalledTunnel(config), saved)
        config.providerConfiguration?["profileID"] = "invalid"
        XCTAssertNil(InstalledTunnel(config))
    }

    func testInvalidDNSCannotReplaceAnInstalledProfile() throws {
        var invalid = profile
        invalid.dns = invalid.server
        XCTAssertThrowsError(try InstalledTunnel.configuration(for: invalid, disconnectOnSleep: true))
        let installed = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        installed.providerConfiguration?["dns"] = "127.0.0.1"
        XCTAssertNil(InstalledTunnel(installed))
    }

    func testOnlyIdleConnectionsAllowConfigurationChanges() {
        XCTAssertTrue(NEVPNStatus.invalid.permitsConfigurationChange)
        XCTAssertTrue(NEVPNStatus.disconnected.permitsConfigurationChange)
        for state in [NEVPNStatus.connected, .connecting, .disconnecting, .reasserting] {
            XCTAssertFalse(state.permitsConfigurationChange)
        }
    }

    func testStatisticsWithoutFootprintAndMalformedCounters() throws {
        let snapshot = #"{"receivedBytes":512,"sentBytes":100,"receivedPackets":8,"sentPackets":2,"reconnects":1}"#
        let stats = try JSONDecoder().decode(TunnelStats.self, from: Data(snapshot.utf8))
        XCTAssertEqual(stats.receivedBytes, 512)
        XCTAssertEqual(stats.sentPackets, 2)
        XCTAssertEqual(stats.reconnects, 1)
        XCTAssertNil(stats.physicalFootprint)
        let malformed = snapshot.replacingOccurrences(of: "512", with: "-1")
        XCTAssertThrowsError(try JSONDecoder().decode(TunnelStats.self, from: Data(malformed.utf8)))
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testSimulatorNeverReportsAVirtualConnection() async {
        let controller = TunnelController()
        XCTAssertFalse(controller.supported)
        await controller.load()
        await controller.connect(profile, disconnectOnSleep: false)
        await controller.reconnect()
        await controller.refreshStats()
        XCTAssertEqual(controller.status, .invalid)
        XCTAssertNil(controller.configuredProfileID)
        XCTAssertNil(controller.stats)
        XCTAssertFalse(controller.busy)
    }
    #endif
}
