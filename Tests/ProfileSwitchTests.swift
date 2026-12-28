#if DEBUG
import NetworkExtension
import XCTest
@testable import RIPDPI

final class ProfileSwitchTests: XCTestCase {
    private let a = Profile(name: "First", server: "192.0.2.1", port: 1080, dns: "2001:db8::53,192.0.2.53")
    private let b = Profile(name: "Second", server: "192.0.2.2", port: 1080, dns: "192.0.2.54")
    private let journal = ProfileSwitch.Journal(directory: URL.temporaryDirectory.appending(path: UUID().uuidString))

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: journal.directory.path) {
            try FileManager.default.removeItem(at: journal.directory)
        }
    }

    private func plan() throws -> ProfileSwitch {
        try ProfileSwitch(previous: .init(a, disconnectOnSleep: true), candidate: .init(b, disconnectOnSleep: false))
    }

    func testInvalidCandidateAndSameProfileCannotStartSwitch() throws {
        let previous = try ProfileSwitch.Target(a, disconnectOnSleep: true)
        XCTAssertThrowsError(try ProfileSwitch(previous: previous, candidate: previous))
        var invalid = b
        invalid.port = 0
        XCTAssertThrowsError(try ProfileSwitch.Target(invalid, disconnectOnSleep: false))
    }

    @MainActor
    func testFailedBaselineAndJournalWriteLeaveCurrentConnectionAlone() async throws {
        let plan = try plan()
        var outcome = await plan.run(journal: journal, restoring: false) { _ in
            XCTFail("Changed configuration without a baseline")
        } verify: { _ in throw HTTPSCheck.Failure.mismatch }
        XCTAssertEqual(outcome, .rejected)
        XCTAssertFalse(journal.pending)

        // A regular file in the directory slot causes a real storage failure.
        try Data("keep".utf8).write(to: journal.directory)
        outcome = await plan.run(journal: journal, restoring: false) { _ in
            XCTFail("Changed configuration without a recovery record")
        } verify: { target in XCTAssertEqual(target.profile, a) }
        XCTAssertEqual(outcome, .rejected)
        XCTAssertEqual(try Data(contentsOf: journal.directory), Data("keep".utf8))
    }

    @MainActor
    func testCommitFollowsBodyVerificationAndClearsJournal() async throws {
        let plan = try plan()
        var events = [String]()
        let outcome = await plan.run(journal: journal, restoring: false) { target in
            XCTAssertTrue(journal.pending)
            events.append("start " + target.profile.name)
        } verify: { target in
            XCTAssertEqual(journal.pending, target == plan.candidate)
            events.append("verify " + target.profile.name)
        }
        XCTAssertEqual(events, ["verify First", "start Second", "verify Second"])
        XCTAssertEqual(outcome, .switched)
        XCTAssertFalse(journal.pending)
    }

    @MainActor
    func testStartOrPayloadFailureRestoresAndChecksOriginalSettings() async throws {
        let plan = try plan()
        for failStart in [true, false] {
            var starts = [ProfileSwitch.Target]()
            var checks = [Profile]()
            let outcome = await plan.run(journal: journal, restoring: false) { target in
                starts.append(target)
                if failStart && target.profile == b { throw URLError(.cannotConnectToHost) }
            } verify: { target in
                checks.append(target.profile)
                if target.profile == b { throw HTTPSCheck.Failure.mismatch }
            }
            XCTAssertEqual(starts, [plan.candidate, plan.previous])
            XCTAssertEqual(checks, failStart ? [a, a] : [a, b, a])
            XCTAssertEqual(outcome, .restored)
            XCTAssertFalse(journal.pending)
        }
    }

    @MainActor
    func testDoubleFailureKeepsOnlyReferencesAndFreshHostCanRestore() async throws {
        let plan = try plan()
        var starts = [Profile]()
        let result = await plan.run(journal: journal, restoring: false) { target in
            starts.append(target.profile)
        } verify: { _ in
            if !starts.isEmpty { throw HTTPSCheck.Failure.mismatch }
        }
        XCTAssertEqual(result, .unverified)
        XCTAssertEqual(starts, [b, a])
        let bytes = try Data(contentsOf: journal.file)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: [String: Any]])
        XCTAssertEqual(Set(root.keys), ["previous", "candidate"])
        for value in root.values { XCTAssertEqual(Set(value.keys), ["id", "revision", "disconnectOnSleep"]) }

        let reopened = ProfileSwitch.Journal(directory: journal.directory)
        let recovery = try reopened.read(in: [b, a])
        XCTAssertEqual(recovery.previous, plan.previous)
        XCTAssertEqual(recovery.candidate, plan.candidate)
        XCTAssertTrue(recovery.owns(plan.previous.installed))
        XCTAssertTrue(recovery.owns(plan.candidate.installed))
        XCTAssertFalse(recovery.owns(nil))
        XCTAssertFalse(recovery.owns(try ProfileSwitch.Target(a, disconnectOnSleep: false).installed))
        let recovered = await recovery.run(journal: reopened, restoring: true) { target in
            starts.append(target.profile)
        } verify: { target in XCTAssertEqual(target.profile, a) }
        XCTAssertEqual(starts, [b, a, a])
        XCTAssertEqual(recovered, .restored)
        XCTAssertFalse(journal.pending)
    }

    @MainActor func testInterruptedSwitchDefersDailyRefreshUntilRecoveryIsCleared() throws {
        try journal.save(plan())
        let controller = TunnelController(recoveryDirectory: journal.directory) { [] }
        XCTAssertTrue(controller.pendingRecovery)
        XCTAssertTrue(controller.defersSubscriptionRefresh)
        controller.forgetRecovery()
        XCTAssertFalse(controller.defersSubscriptionRefresh)
        XCTAssertFalse(journal.pending)
    }

    func testRecoveryRejectsAChangedTrojanCredentialEvenWithTheSameRevision() throws {
        var candidate = b
        candidate.transport = .trojan
        candidate.secretReference = UUID()
        let plan = try ProfileSwitch(previous: .init(a, disconnectOnSleep: true),
                                     candidate: .init(candidate, disconnectOnSleep: false))
        try journal.save(plan)
        let text = try String(contentsOf: journal.file, encoding: .utf8)
        XCTAssertFalse(text.contains(try XCTUnwrap(candidate.secretReference).uuidString))
        XCTAssertEqual(try journal.read(in: [a, candidate]).candidate, plan.candidate)
        candidate.secretReference = UUID()
        XCTAssertThrowsError(try journal.read(in: [a, candidate]))
        XCTAssertThrowsError(try journal.read(in: [a, b]))
    }

    func testRecoveryRejectsReplacedDeletedDuplicateAndDamagedReferences() throws {
        let plan = try plan()
        try journal.save(plan)
        XCTAssertThrowsError(try journal.save(plan))
        var newer = a
        newer.revision += 1
        newer.dns = "192.0.2.100"
        for profiles in [[newer, b], [b], [a, b, b], [a]] {
            XCTAssertThrowsError(try journal.read(in: profiles))
        }
        try Data("{}".utf8).write(to: journal.file)
        XCTAssertThrowsError(try journal.read(in: [a, b]))
        XCTAssertTrue(journal.pending)
    }

    @MainActor
    func testStopAtEveryBoundaryPreventsLaterStartsAndNeverCommits() async throws {
        let plan = try plan()
        for stopAt in 1...5 {
            var steps = 0
            func step() {
                steps += 1
                if steps == stopAt { withUnsafeCurrentTask { $0?.cancel() } }
            }
            let task = Task { @MainActor in
                await plan.run(journal: self.journal, restoring: false) { _ in
                    step()
                } verify: { target in
                    step()
                    if target == plan.candidate { throw HTTPSCheck.Failure.mismatch }
                }
            }
            let outcome = await task.value
            XCTAssertEqual(outcome, .stopped)
            XCTAssertEqual(steps, stopAt)
            XCTAssertEqual(journal.pending, stopAt > 1)
            try journal.clear()
        }
    }

    @MainActor
    func testStopWhileSystemStartIsSuspendedIgnoresLateAcknowledgement() async throws {
        let plan = try plan()
        for stopDuringRollback in [false, true] {
            var starts = [Profile]()
            var checks = [Profile]()
            let waiting = expectation(description: "Waiting for the system to acknowledge start")
            var reply: CheckedContinuation<Void, Never>?
            let operation = Task { @MainActor in
                await plan.run(journal: self.journal, restoring: false) { target in
                    starts.append(target.profile)
                    if target == plan.candidate && stopDuringRollback { throw URLError(.cannotConnectToHost) }
                    await withCheckedContinuation { continuation in
                        reply = continuation
                        waiting.fulfill()
                    }
                } verify: { target in checks.append(target.profile) }
            }
            await fulfillment(of: [waiting], timeout: 3)
            operation.cancel()
            try XCTUnwrap(reply).resume()
            let outcome = await operation.value
            XCTAssertEqual(outcome, .stopped)
            XCTAssertEqual(starts, stopDuringRollback ? [b, a] : [b])
            XCTAssertEqual(checks, [a])
            XCTAssertTrue(journal.pending)
            try journal.clear()
        }
    }

    @MainActor
    func testCandidateTimeoutRestoresOnlyAfterLateStartIsStoppedOrGraceExpires() async throws {
        let plan = try plan()
        for late in [false, true] {
            var intent = TunnelIntent.reconnect
            var failure = TunnelFailure()
            let timeout = ContinuousClock.now
            var starts = [Profile]()
            let outcome = await plan.run(journal: journal, restoring: false) { target in
                if target == plan.candidate {
                    starts.append(target.profile)
                    failure.beganStart()
                    intent.failedStart(candidateTimedOut: true, cancelled: false)
                    failure.cancelledStart(at: timeout)
                    throw URLError(.timedOut)
                }
                XCTAssertEqual(intent, .stoppingCandidate)
                let early = timeout + .seconds(1)
                XCTAssertFalse(intent.resumeAfterTimeout(status: .disconnected, failure: failure, at: early))
                if late {
                    XCTAssertTrue(intent.observe(from: .disconnected, to: .connecting, starting: true))
                    XCTAssertNil(failure.observe(from: .disconnected, to: .connecting, intent: intent))
                    XCTAssertFalse(intent.resumeAfterTimeout(status: .connecting, failure: failure, at: early))
                    XCTAssertTrue(intent.observe(from: .connecting, to: .connected))
                    XCTAssertNil(failure.observe(from: .connecting, to: .connected, intent: intent))
                    XCTAssertFalse(intent.resumeAfterTimeout(status: .connected, failure: failure, at: early))
                    XCTAssertNil(failure.observe(from: .connected, to: .disconnected, intent: intent))
                }
                let ready = late ? early : timeout + .seconds(5)
                guard intent.resumeAfterTimeout(status: .disconnected, failure: failure, at: ready) else {
                    throw LibraryError.changed
                }
                starts.append(target.profile)
            } verify: { target in XCTAssertEqual(target.profile, a) }
            XCTAssertEqual(intent, .reconnect)
            XCTAssertEqual(starts, [b, a])
            XCTAssertEqual(outcome, .restored)
            XCTAssertFalse(journal.pending)
        }
    }

    func testManualStopOrCancellationCannotBeReclassifiedAsCandidateTimeout() {
        let timeout = ContinuousClock.now
        var failure = TunnelFailure()
        failure.beganStart()
        failure.cancelledStart(at: timeout)
        var stopped = TunnelIntent.stop
        stopped.failedStart(candidateTimedOut: true, cancelled: false)
        var cancelled = TunnelIntent.reconnect
        cancelled.failedStart(candidateTimedOut: true, cancelled: true)
        var normalStart = TunnelIntent.connect
        normalStart.failedStart(candidateTimedOut: false, cancelled: false)
        var interrupted = TunnelIntent.reconnect
        interrupted.failedStart(candidateTimedOut: true, cancelled: false)
        XCTAssertEqual(interrupted, .stoppingCandidate)
        interrupted = .stop
        for var intent in [stopped, cancelled, normalStart, interrupted] {
            XCTAssertEqual(intent, .stop)
            XCTAssertFalse(intent.resumeAfterTimeout(status: .disconnected, failure: failure, at: timeout + .seconds(6)))
            XCTAssertEqual(intent, .stop)
        }
    }

    func testPendingStopRetriesOnSameStatusManagerReplacementOnlyDuringStart() {
        for status in [NEVPNStatus.connecting, .connected, .reasserting] {
            var intent = TunnelIntent.stop
            XCTAssertTrue(intent.observe(from: status, to: status, starting: true, managerChanged: true))
            XCTAssertEqual(intent, .stop)
            XCTAssertFalse(intent.observe(from: status, to: status, starting: true))
            XCTAssertFalse(intent.observe(from: status, to: status, managerChanged: true))
            intent = .reconnect
            XCTAssertFalse(intent.observe(from: status, to: status, starting: true, managerChanged: true))
            XCTAssertEqual(intent, .reconnect)
        }
    }

    func testBothDirectionsMustAdvanceOnTheSameWorkerWithoutReconnect() {
        func sample(_ sent: UInt64, _ received: UInt64, worker: UInt64? = 11, reconnects: UInt64 = 0) -> TunnelStats {
            TunnelStats(receivedBytes: received, sentBytes: sent, receivedPackets: 0, sentPackets: 0,
                        reconnects: reconnects, physicalFootprint: nil, workerID: worker)
        }
        let before = sample(50, 80)
        XCTAssertTrue(ProfileSwitch.progressed(from: before, to: sample(51, 81)))
        for after in [sample(50, 81), sample(51, 80), sample(51, 81, worker: 12),
                      sample(51, 81, reconnects: 1), sample(51, 81, worker: nil)] {
            XCTAssertFalse(ProfileSwitch.progressed(from: before, to: after))
        }
        XCTAssertFalse(ProfileSwitch.progressed(from: sample(0, 0, worker: 0), to: sample(1, 1, worker: 0)))
    }
}
#endif
