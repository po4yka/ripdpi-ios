import NetworkExtension
import XCTest
@testable import RIPDPI

final class TunnelTests: XCTestCase {
    private let profile = Profile(name: "Office", server: "192.0.2.1", port: 1080, dns: "192.0.2.53")

    func testSelectionIsSeparateFromInstalledAndActiveRevisions() throws {
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        var saved = try XCTUnwrap(VPNConfiguration(manager))
        let next = Profile(name: "Next", server: "192.0.2.2", port: 1080, dns: profile.dns)
        func state(_ item: Profile) -> ProfileUse? {
            ProfileUse.state(of: item, selectedID: next.id, known: true, configurations: [saved])
        }
        for status in [NEVPNStatus.connecting, .disconnecting, .disconnected, .reasserting] {
            saved.status = status
            XCTAssertEqual(state(profile), .installed)
            XCTAssertEqual(state(next), .next)
        }
        saved.status = .connected
        XCTAssertEqual(state(profile), .active)
        XCTAssertEqual(state(next), .next)
        var newer = profile
        newer.revision += 1
        XCTAssertEqual(state(newer), .differentRevision)
        XCTAssertNil(ProfileUse.state(of: next, selectedID: next.id, known: false, configurations: [saved]))
        XCTAssertNil(ProfileUse.state(of: next, selectedID: next.id, known: true, configurations: [saved, saved]))
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: next, disconnectOnSleep: false)
        XCTAssertNil(state(profile))
        XCTAssertNil(state(next))
    }

    func testProviderRoundTripAndOwnership() throws {
        let config = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: true)
        XCTAssertEqual(config.providerBundleIdentifier, try XCTUnwrap(Bundle.main.bundleIdentifier) + ".PacketTunnel")
        let installed = try XCTUnwrap(InstalledTunnel(config))
        XCTAssertEqual(installed.id, profile.id)
        XCTAssertEqual(installed.server, "192.0.2.1")
        XCTAssertEqual(installed.port, 1080)
        XCTAssertEqual(installed.dns, "192.0.2.53")
        XCTAssertTrue(installed.disconnectOnSleep)
        XCTAssertEqual(Set(config.providerConfiguration?.keys.map { $0 } ?? []), ["port", "dns", "profileID", "profileRevision"])

        config.providerBundleIdentifier = "example.other.PacketTunnel"
        XCTAssertNil(InstalledTunnel.owned(config))
        XCTAssertNil(InstalledTunnel.profileID(config))
        XCTAssertNil(InstalledTunnel(config))
    }

    func testInstalledProfileRevisionIsStrictAndLegacyDefaultsToOne() throws {
        var next = profile
        next.revision = 2
        let config = try InstalledTunnel.configuration(for: next, disconnectOnSleep: false)
        XCTAssertTrue(try XCTUnwrap(InstalledTunnel(config)).matches(next))
        XCTAssertFalse(try XCTUnwrap(InstalledTunnel(config)).matches(profile))
        for invalid: Any in ["", "0", "-1", "01", "18446744073709551616", true] {
            config.providerConfiguration?["profileRevision"] = invalid
            XCTAssertNil(InstalledTunnel(config))
        }
        config.providerConfiguration?.removeValue(forKey: "profileRevision")
        XCTAssertTrue(try XCTUnwrap(InstalledTunnel(config)).matches(profile))
        next.secretReference = UUID()
        XCTAssertThrowsError(try InstalledTunnel.configuration(for: next, disconnectOnSleep: false))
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

    func testReconnectCanBeCancelledDuringStopAndPreferenceReload() {
        var request = TunnelIntent.reconnect
        request.observe(from: .connected, to: .disconnecting)
        XCTAssertEqual(request, .reconnect)
        request.observe(from: .disconnecting, to: .disconnected)
        XCTAssertEqual(request, .reconnect)
        request.observe(from: .disconnected, to: .disconnected)
        XCTAssertEqual(request, .reconnect)
        request.finishStart(cancelled: true)
        XCTAssertEqual(request, .stop)
        request.observe(from: .disconnected, to: .disconnected)
        request.finishStart(cancelled: false)
        XCTAssertEqual(request, .stop)
        request.observe(from: .disconnected, to: .connecting)
        XCTAssertEqual(request, .idle)
    }

    func testSuccessfulReconnectEndsAtNewConnection() {
        var request = TunnelIntent.reconnect
        request.observe(from: .connected, to: .disconnected)
        XCTAssertEqual(request, .reconnect)
        request.observe(from: .disconnected, to: .connected)
        XCTAssertEqual(request, .idle)
    }

    func testStopSurvivesALateStartUntilTheOperationCompletes() {
        for status in [NEVPNStatus.connecting, .connected, .reasserting] {
            var request = TunnelIntent.stop
            XCTAssertTrue(request.observe(from: .disconnected, to: status, starting: true))
            XCTAssertFalse(request.observe(from: status, to: status, starting: true))
            request.finishStart(cancelled: false)
            XCTAssertEqual(request, .stop)
            request.observe(from: status, to: .disconnected)
            XCTAssertFalse(request.observe(from: .disconnected, to: status))
            XCTAssertEqual(request, .idle)
        }
        var stopping = TunnelIntent.stop
        XCTAssertTrue(stopping.observe(from: .connecting, to: .connected))
        XCTAssertTrue(stopping.observe(from: .connected, to: .reasserting))
        XCTAssertFalse(stopping.observe(from: .reasserting, to: .disconnecting))
    }

    @MainActor
    func testStopFollowsOnlyTheSameUnambiguousOwnedProfileAcrossReload() throws {
        let old = NETunnelProviderManager()
        let replacement = NETunnelProviderManager()
        for manager in [old, replacement] {
            manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        }
        let before = try XCTUnwrap(VPNConfiguration(old))
        let after = try XCTUnwrap(VPNConfiguration(replacement))
        let target = TunnelStopTarget(old, configurations: [before])
        XCTAssertTrue(target.matches(replacement, configurations: [after]))
        XCTAssertFalse(target.matches(replacement, configurations: [before, after]))
        XCTAssertFalse(TunnelStopTarget(old, configurations: [before, after]).matches(replacement, configurations: [after]))
        XCTAssertFalse(TunnelStopTarget(old, configurations: []).matches(replacement, configurations: [after]))
        replacement.protocolConfiguration?.disconnectOnSleep = true
        XCTAssertFalse(target.matches(replacement, configurations: [after]))
        XCTAssertFalse(target.matches(replacement, configurations: [try XCTUnwrap(VPNConfiguration(replacement))]))
        var another = profile
        another.id = UUID()
        replacement.protocolConfiguration = try InstalledTunnel.configuration(for: another, disconnectOnSleep: false)
        XCTAssertFalse(target.matches(replacement, configurations: [try XCTUnwrap(VPNConfiguration(replacement))]))
        (old.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier = "other.provider"
        XCTAssertFalse(target.matches(old, configurations: [before]))
    }

    func testCancelledStartRetriesStopOnlyForTheFirstLateAcknowledgement() {
        let timeout = ContinuousClock.now
        var failure = TunnelFailure()
        failure.beganStart()
        failure.cancelledStart(at: timeout)
        var request = TunnelIntent.stop
        request.finishStart(cancelled: false)
        XCTAssertNil(failure.observe(from: .disconnected, to: .disconnected, intent: request))
        let late = timeout + .seconds(1)
        XCTAssertTrue(request.observe(from: .disconnected, to: .connecting,
                                      starting: failure.protectsStop(starting: false, at: late)))
        XCTAssertNil(failure.observe(from: .disconnected, to: .connecting, intent: request))
        XCTAssertNil(failure.observe(from: .connecting, to: .disconnected, intent: request))
        XCTAssertFalse(request.observe(from: .disconnected, to: .connecting,
                                       starting: failure.protectsStop(starting: false, at: late)))
        XCTAssertEqual(request, .idle)
    }

    func testExpiredCancelledStartDoesNotStopIndependentSettingsConnection() {
        let timeout = ContinuousClock.now
        var failure = TunnelFailure()
        failure.beganStart()
        failure.cancelledStart(at: timeout)
        var request = TunnelIntent.stop
        let expired = failure.protectsStop(starting: false, at: timeout + .seconds(5))
        XCTAssertFalse(request.observe(from: .disconnected, to: .connected, starting: expired))
        XCTAssertEqual(request, .idle)
        XCTAssertFalse(request.observe(from: .connected, to: .reasserting))
    }

    func testFastFailurePreservesStartCauseAcrossDisconnectingAndReload() throws {
        var failure = TunnelFailure()
        failure.beganStart()
        XCTAssertNil(failure.observe(from: .disconnected, to: .disconnected, intent: .connect))
        XCTAssertTrue(failure.awaitingStart)
        XCTAssertNil(failure.observe(from: .disconnected, to: .connecting, intent: .idle))
        XCTAssertFalse(failure.awaitingStart)
        XCTAssertNil(failure.observe(from: .connecting, to: .disconnecting, intent: .idle))
        XCTAssertEqual(failure.observe(from: .disconnecting, to: .disconnected, intent: .idle), .connecting)
        let pending = try XCTUnwrap(failure.id)
        XCTAssertNil(failure.observe(from: .disconnected, to: .disconnected, intent: .idle))
        XCTAssertEqual(failure.id, pending)
        failure.beganStart()
        XCTAssertNil(failure.id)
        XCTAssertNil(failure.observe(from: .disconnected, to: .disconnecting, intent: .reconnect))
        XCTAssertEqual(failure.observe(from: .disconnecting, to: .disconnected, intent: .reconnect), .connecting)
        XCTAssertNotEqual(failure.id, pending)
    }

    func testDeliberateStopAndFirstHalfOfReconnectDoNotReportFailures() {
        var failure = TunnelFailure()
        XCTAssertNil(failure.observe(from: .connected, to: .disconnecting, intent: .reconnect))
        XCTAssertNil(failure.observe(from: .disconnecting, to: .disconnected, intent: .reconnect))
        failure.beganStart()
        XCTAssertNil(failure.observe(from: .disconnected, to: .connecting, intent: .stop))
        XCTAssertNil(failure.observe(from: .connecting, to: .disconnected, intent: .stop))
        XCTAssertNil(failure.id)
        XCTAssertFalse(failure.awaitingStart)
    }

    func testLateStatisticsCannotOverwriteTheNewSession() throws {
        var samples = TunnelSamples()
        let previous = try XCTUnwrap(samples.begin())
        XCTAssertNil(samples.begin())
        samples = TunnelSamples()
        let current = try XCTUnwrap(samples.begin())
        let snapshot = TunnelStats(receivedBytes: 12, sentBytes: 0, receivedPackets: 1,
                                   sentPackets: 0, reconnects: 1, physicalFootprint: nil)
        samples.finish(previous, snapshot: snapshot)
        XCTAssertNil(samples.stats)
        XCTAssertNil(samples.begin())
        samples.finish(current, snapshot: snapshot)
        XCTAssertEqual(samples.stats?.receivedBytes, 12)
        let cancelled = try XCTUnwrap(samples.begin())
        samples.finish(cancelled, snapshot: nil, cancelled: true)
        XCTAssertFalse(samples.unavailable)
        XCTAssertEqual(samples.stats?.receivedBytes, 12)
        XCTAssertNotNil(samples.begin())
    }

    func testPathRestartInvalidatesDiagnosticsEvenAfterAMissingSample() throws {
        var samples = TunnelSamples()
        let initial = samples.sessionID
        for count: UInt64? in [0, nil, 1, 1] {
            let previous = samples.sessionID
            let snapshot = count.map { TunnelStats(receivedBytes: 1, sentBytes: 0, receivedPackets: 1,
                                                   sentPackets: 0, reconnects: $0, physicalFootprint: nil) }
            let request = try XCTUnwrap(samples.begin())
            samples.finish(request, snapshot: snapshot)
            XCTAssertEqual(samples.unavailable, count == nil)
            XCTAssertEqual(samples.stats?.reconnects, count)
            if count == 1 {
                XCTAssertNotEqual(samples.sessionID, initial)
                if previous != initial { XCTAssertEqual(samples.sessionID, previous) }
            } else {
                XCTAssertEqual(samples.sessionID, initial)
            }
        }
    }

    func testNewWorkerInvalidatesSessionWithUnchangedReconnectCount() throws {
        var samples = TunnelSamples()
        var snapshot = TunnelStats(receivedBytes: 1, sentBytes: 0, receivedPackets: 1,
                                   sentPackets: 0, reconnects: 0, physicalFootprint: nil, workerID: 123)
        let first = try XCTUnwrap(samples.begin())
        samples.finish(first, snapshot: snapshot)
        let original = samples.sessionID
        snapshot.workerID = 456
        let second = try XCTUnwrap(samples.begin())
        samples.finish(second, snapshot: snapshot)
        XCTAssertNotEqual(samples.sessionID, original)
        XCTAssertEqual(samples.stats?.workerID, 456)
        let restarted = samples.sessionID
        let third = try XCTUnwrap(samples.begin())
        samples.finish(third, snapshot: snapshot)
        XCTAssertEqual(samples.sessionID, restarted)
    }

    func testInstalledIPv6ResolverMustMatchTheCanonicalProfile() throws {
        var saved = profile
        saved.dns = "2001:db8::53"
        let config = try InstalledTunnel.configuration(for: saved, disconnectOnSleep: true)
        let installed = try XCTUnwrap(InstalledTunnel(config))
        XCTAssertTrue(installed.matches(saved))
        XCTAssertFalse(installed.matches(profile))
        config.providerConfiguration?["dns"] = "2001:0DB8::53"
        XCTAssertNil(InstalledTunnel(config))
        config.providerConfiguration?["dns"] = saved.dns
        config.serverAddress = saved.dns
        XCTAssertNil(InstalledTunnel(config))
    }

    func testInstalledResolverListKeepsOrderAndRejectsFallbackRouteConflicts() throws {
        var saved = profile
        saved.dns = "192.0.2.53,2001:db8::53"
        let config = try InstalledTunnel.configuration(for: saved, disconnectOnSleep: false)
        let installed = try XCTUnwrap(InstalledTunnel(config))
        XCTAssertEqual(config.providerConfiguration?["dns"] as? String, saved.dns)
        XCTAssertTrue(installed.matches(saved))
        saved.dns = "2001:db8::53,192.0.2.53"
        XCTAssertFalse(installed.matches(saved))
        config.serverAddress = "2001:db8::53"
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

    func testInstalledProfileRequiresMatchingEndpointAndDNS() throws {
        let config = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: true)
        let installed = try XCTUnwrap(InstalledTunnel(config))
        var changed = profile
        changed.name = "Renamed locally"
        XCTAssertTrue(installed.matches(changed))
        changed.server = "192.0.2.3"
        XCTAssertFalse(installed.matches(changed))
        changed = profile
        changed.port += 1
        XCTAssertFalse(installed.matches(changed))
        changed = profile
        changed.dns = "192.0.2.54"
        XCTAssertFalse(installed.matches(changed))
        changed = profile
        changed.id = UUID()
        XCTAssertFalse(installed.matches(changed))
    }

    @MainActor
    func testSubscriptionMayRenameButCannotReplaceOrRemoveInstalledProfile() async throws {
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        let controller = TunnelController { [manager] }
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [profile]))
        await controller.load()
        var renamed = profile
        renamed.name = "Updated label"
        XCTAssertNil(controller.changeError(for: [profile], replacingWith: [renamed]))
        XCTAssertNotNil(controller.changeError(for: [profile]))
        var changed = profile
        changed.id = UUID()
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [changed]))
        changed = profile
        changed.server = "192.0.2.3"
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [changed]))
        changed = profile
        changed.port += 1
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [changed]))
        changed = profile
        changed.dns = "192.0.2.54"
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [changed]))
        XCTAssertNotNil(controller.changeError(for: [changed], replacingWith: [profile]))
        manager.protocolConfiguration?.serverAddress = "192.0.2.4"
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [profile]))
    }

    @MainActor
    func testPreferencesFailureInvalidatesProfileAndBlocksChangesUntilRetry() async throws {
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: true)
        var attempts = 0
        let controller = TunnelController {
            attempts += 1
            switch attempts {
            case 1, 3: throw URLError(.cannotLoadFromNetwork)
            case 2: return [manager]
            default: return []
            }
        }
        XCTAssertFalse(controller.configurationKnown)
        XCTAssertNotNil(controller.changeError(for: [profile]))
        await controller.load()
        XCTAssertFalse(controller.configurationKnown)
        XCTAssertNotNil(controller.changeError(for: [profile]))
        await controller.load()
        XCTAssertTrue(controller.configurationKnown)
        XCTAssertEqual(controller.configuredProfileID, profile.id)
        XCTAssertNotNil(controller.changeError(for: [profile]))
        var other = profile
        other.id = UUID()
        XCTAssertNil(controller.changeError(for: [other]))
        await controller.load()
        XCTAssertFalse(controller.configurationKnown)
        XCTAssertNil(controller.configuredProfileID)
        XCTAssertTrue(controller.configurations.isEmpty)
        XCTAssertNotNil(controller.changeError(for: [other]))
        await controller.load()
        XCTAssertTrue(controller.configurationKnown)
        XCTAssertNil(controller.error)
        XCTAssertNil(controller.changeError(for: [profile]))
    }

    @MainActor
    func testNotificationsDuringLoadCoalesceAndUseLatestSnapshot() async throws {
        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        var reads = 0
        weak var loading: TunnelController?
        let controller = TunnelController {
            reads += 1
            if reads == 1 {
                XCTAssertTrue(loading?.busy == true)
                XCTAssertEqual(loading?.changeError(for: [self.profile], replacingWith: [self.profile]),
                               String(localized: "Wait for the VPN settings to finish updating."))
                await loading?.load()
                await loading?.load()
                return [manager]
            }
            XCTAssertNil(loading?.configuredProfileID, "Do not publish a superseded snapshot")
            XCTAssertFalse(loading?.configurationKnown ?? true)
            return []
        }
        loading = controller
        await controller.load()
        XCTAssertEqual(reads, 2)
        XCTAssertNil(controller.configuredProfileID)
        XCTAssertTrue(controller.configurationKnown)
        XCTAssertFalse(controller.busy)
    }

    @MainActor
    func testDuplicateAndMalformedManagersKeepDistinctRemovalIdentities() async throws {
        let first = NETunnelProviderManager()
        let duplicate = NETunnelProviderManager()
        let broken = NETunnelProviderManager()
        let foreign = NETunnelProviderManager()
        for manager in [first, duplicate, broken, foreign] {
            manager.protocolConfiguration = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: false)
        }
        (broken.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?["profileID"] = "unknown"
        (foreign.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier = "another.provider"
        let controller = TunnelController { [foreign, first, duplicate, broken] }
        await controller.load()
        XCTAssertTrue(controller.needsRepair)
        XCTAssertNotNil(controller.changeError(for: [profile]))
        XCTAssertNotNil(controller.changeError(for: [profile], replacingWith: [profile]))
        let entries = controller.configurations
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(Set(entries.map(\.id)).count, 3)
        XCTAssertTrue(entries.allSatisfy { $0.manager !== foreign })
        let damaged = try XCTUnwrap(entries.first(where: { $0.manager === broken }))
        XCTAssertNil(damaged.installed)
        XCTAssertTrue(damaged.stillMatchesManager())
        broken.protocolConfiguration?.serverAddress = "192.0.2.10"
        XCTAssertFalse(damaged.stillMatchesManager())
        let chosen = try XCTUnwrap(entries.first(where: { $0.manager === duplicate }))
        XCTAssertTrue(chosen.stillMatchesManager())
        duplicate.isOnDemandEnabled = true
        XCTAssertFalse(chosen.stillMatchesManager())
        duplicate.isOnDemandEnabled = false
        duplicate.protocolConfiguration?.disconnectOnSleep = true
        XCTAssertFalse(chosen.stillMatchesManager())
        (first.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier = "another.provider"
        XCTAssertFalse(try XCTUnwrap(entries.first(where: { $0.manager === first })).stillMatchesManager())
        await controller.load()
        XCTAssertTrue(Set(controller.configurations.map(\.id)).isDisjoint(with: entries.map(\.id)))
    }

    @MainActor
    func testDisconnectDetailsDoNotExposeProviderMessages() async {
        let networkError = NSError(domain: NEVPNConnectionErrorDomain, code: NEVPNConnectionError.noNetworkAvailable.rawValue)
        let providerError = NSError(domain: "provider", code: 1, userInfo: [NSLocalizedDescriptionKey: "secret"])
        XCTAssertNil(TunnelController.disconnectMessage(after: .disconnecting, failure: nil))
        XCTAssertEqual(TunnelController.disconnectMessage(after: .connected, failure: networkError),
                       String(localized: "The VPN disconnected because the network is unavailable."))
        XCTAssertEqual(TunnelController.disconnectMessage(after: .connected, failure: providerError),
                       String(localized: "The VPN disconnected unexpectedly."))
        XCTAssertEqual(TunnelController.disconnectMessage(after: .connecting, failure: nil),
                       String(localized: "The tunnel could not connect."))
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testSimulatorNeverReportsAVirtualConnection() async {
        let controller = TunnelController()
        XCTAssertFalse(controller.supported)
        await controller.load()
        await controller.connect(profile, disconnectOnSleep: false)
        await controller.reconnect(profile, disconnectOnSleep: true)
        await controller.refreshStats()
        XCTAssertEqual(controller.status, .invalid)
        XCTAssertNil(controller.configuredProfileID)
        XCTAssertNil(controller.stats)
        XCTAssertFalse(controller.busy)
    }
    #endif
}
