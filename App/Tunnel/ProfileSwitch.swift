#if DEBUG
import CryptoKit
import Foundation

// An interrupted switch requires explicit recovery. Never reconnect on launch:
// the user could have stopped the VPN in Settings while the app was closed.
struct ProfileSwitch {
    struct Target: Equatable {
        let profile: Profile
        let installed: InstalledTunnel

        init(_ profile: Profile, disconnectOnSleep: Bool) throws {
            let config = try InstalledTunnel.configuration(for: profile, disconnectOnSleep: disconnectOnSleep)
            guard let installed = InstalledTunnel(config), installed.matches(profile) else { throw LibraryError.profile }
            self.profile = profile
            self.installed = installed
        }
    }

    // Resolve references against the protected library. Do not store an endpoint,
    // a secret reference, a test URL or any part of the downloaded response.
    private struct Reference: Codable {
        let id: UUID
        let revision: UInt64
        let credentialID: Data?
        let disconnectOnSleep: Bool

        init(_ target: Target) {
            id = target.profile.id
            revision = target.profile.revision
            credentialID = Self.digest(target.profile)
            disconnectOnSleep = target.installed.disconnectOnSleep
        }

        private static func digest(_ profile: Profile) -> Data? {
            profile.secretReference.map { Data(SHA256.hash(data: Data($0.uuidString.utf8))) }
        }

        func resolve(in profiles: [Profile]) throws -> Target {
            let matches = profiles.filter { $0.id == id }
            guard matches.count == 1, let profile = matches.first, profile.revision == revision,
                  Self.digest(profile) == credentialID else {
                throw LibraryError.changed
            }
            return try Target(profile, disconnectOnSleep: disconnectOnSleep)
        }
    }

    private struct Record: Codable {
        let previous: Reference
        let candidate: Reference
    }

    struct Journal {
        var directory = URL.applicationSupportDirectory.appending(path: "Switch")
        var file: URL { directory.appending(path: "pending-v1") }
        var pending: Bool { FileManager.default.fileExists(atPath: file.path) }

        func save(_ plan: ProfileSwitch) throws {
            guard !pending else { throw LibraryError.changed }
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let record = Record(previous: Reference(plan.previous), candidate: Reference(plan.candidate))
            try JSONEncoder().encode(record).write(to: file, options: [.atomic, .completeFileProtection])
        }

        func read(in profiles: [Profile]) throws -> ProfileSwitch {
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
            return try ProfileSwitch(previous: record.previous.resolve(in: profiles),
                                     candidate: record.candidate.resolve(in: profiles))
        }

        func clear() throws {
            if pending { try FileManager.default.removeItem(at: file) }
        }
    }

    enum Outcome: Equatable { case rejected, switched, restored, unverified, stopped }
    let previous: Target
    let candidate: Target

    init(previous: Target, candidate: Target) throws {
        guard previous.profile.id != candidate.profile.id else { throw LibraryError.changed }
        self.previous = previous
        self.candidate = candidate
    }

    func owns(_ installed: InstalledTunnel?) -> Bool {
        installed == previous.installed || installed == candidate.installed
    }

    // Packet counters are supporting evidence only. Other applications can also
    // send data during the request. Never accept a response from a stale worker.
    static func progressed(from start: TunnelStats, to end: TunnelStats) -> Bool {
        (start.workerID ?? 0) > 0 && start.workerID == end.workerID && start.reconnects == end.reconnects &&
            end.sentBytes > start.sentBytes && end.receivedBytes > start.receivedBytes
    }

    @MainActor
    func run(journal: Journal, restoring: Bool,
             activate: (Target) async throws -> Void,
             verify: (Target) async throws -> Void) async -> Outcome {
        if !restoring {
            do {
                try Task.checkCancellation()
                try await verify(previous)
                try Task.checkCancellation()
                try journal.save(self)
            } catch { return Task.isCancelled ? .stopped : .rejected }
        }

        for target in restoring ? [previous] : [candidate, previous] {
            do {
                try Task.checkCancellation()
                try await activate(target)
                try Task.checkCancellation()
                try await verify(target)
                try Task.checkCancellation()
            } catch {
                if Task.isCancelled { return .stopped }
                continue
            }
            // A cleanup failure must not start another tunnel.
            do { try journal.clear() } catch { return .unverified }
            return target == candidate ? .switched : .restored
        }
        return .unverified
    }
}
#endif
