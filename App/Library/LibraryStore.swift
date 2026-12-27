import CryptoKit
import Foundation
import Security

actor LibraryStore {
    typealias Revision = SHA256.Digest

    struct Recovery: Error, Equatable {
        let reason: LibraryError
        let revision: Revision
    }

    // A second window can open a separate store actor for the same library.
    private static let mutations = NSLock()
    private let replace: @Sendable (Data, URL) throws -> Void
    let directory: URL
    let account: String

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Library"), account: String = "profiles-v1",
         replace: @escaping @Sendable (Data, URL) throws -> Void = {
             try $0.write(to: $1, options: [.atomic, .completeFileProtection])
         }) {
        self.directory = directory
        self.account = account
        self.replace = replace
    }

    nonisolated var file: URL { directory.appending(path: "library-v1") }

    nonisolated var keyQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "RIPDPI.ProfileKey",
            kSecAttrAccount as String: account
        ]
        // An unscoped query also searches the session group. Keep the library key host-only.
        #if !targetEnvironment(simulator)
        query[kSecAttrAccessGroup as String] = Bundle.main.object(forInfoDictionaryKey: "LibraryKeychainGroup") as? String ?? ""
        #endif
        return query
    }

    static func isPrivateGroup(_ value: String?, bundleID: String?) -> Bool {
        guard let value, let bundleID, !bundleID.isEmpty else { return false }
        let prefix = value.prefix(while: { $0 != "." })
        return prefix.utf8.count == 10 && prefix.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) }
            && value == "\(prefix).\(bundleID)"
    }

    private func key(create: Bool) throws -> SymmetricKey {
        var query = keyQuery
        #if !targetEnvironment(simulator)
        guard Self.isPrivateGroup(query[kSecAttrAccessGroup as String] as? String, bundleID: Bundle.main.bundleIdentifier) else {
            throw LibraryError.storage
        }
        #endif
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecSuccess, let bytes = value as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard status == errSecItemNotFound else { throw keychainError(status) }
        guard create else { throw LibraryError.keyMissing }
        let newKey = SymmetricKey(size: .bits256)
        var item = keyQuery
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = newKey.withUnsafeBytes { Data($0) }
        let result = SecItemAdd(item as CFDictionary, nil)
        guard result == errSecSuccess else { throw keychainError(result) }
        return newKey
    }

    private func keychainError(_ status: OSStatus) -> LibraryError {
        status == errSecInteractionNotAllowed ? .locked : .storage
    }

    private func contents() throws -> Data? {
        do {
            return try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch CocoaError.fileReadNoPermission {
            throw LibraryError.locked
        } catch {
            throw LibraryError.storage
        }
    }

    nonisolated var pendingSession: URL { directory.appending(path: "session-change") }

    func read(sessions: ProfileSecretReader? = nil) throws -> (LibrarySnapshot, Revision?) {
        Self.mutations.lock()
        defer { Self.mutations.unlock() }
        let result = try snapshot()
        try recoverSession(in: result.0, sessions: sessions)
        return result
    }

    private typealias Binding = ProfileSecretReader.Binding

    private struct SessionJournal: Codable {
        let service: String
        let accessGroup: String
        let bindings: [Binding]
    }

    // Only bindings enter the encrypted journal. The file on disk determines
    // which side of an interrupted rotation is still in use.
    private func recoverSession(in state: LibrarySnapshot, sessions: ProfileSecretReader?) throws {
        guard FileManager.default.fileExists(atPath: pendingSession.path) else { return }
        do {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: pendingSession))
            let data = try AES.GCM.open(sealed, using: key(create: false))
            let active = Set(state.profiles.compactMap(Binding.init))
            if let legacy = try? Binding.decode(data) {
                if !active.contains(legacy) {
                    let reader = try sessions ?? ProfileSecretReader()
                    try reader.removeSession(legacy)
                }
            } else {
                let journal = try JSONDecoder().decode(SessionJournal.self, from: data)
                let reader = try sessions ?? ProfileSecretReader()
                guard journal.service == reader.service, journal.accessGroup == reader.accessGroup else {
                    throw LibraryError.storage
                }
                for binding in journal.bindings where !active.contains(binding) {
                    try reader.removeSession(binding)
                }
            }
            try FileManager.default.removeItem(at: pendingSession)
        } catch {
            throw LibraryError.storage
        }
    }

    private func replaceLibrary(_ sealed: Data, key: SymmetricKey, previous: LibrarySnapshot, next: LibrarySnapshot,
                                changes: [ProfileSecretStore.Change]) throws {
        let before = Set(previous.profiles.compactMap(Binding.init))
        let after = Set(next.profiles.compactMap(Binding.init))
        guard let reader = changes.first?.reader else {
            guard before == after else { throw LibraryError.changed }
            return try replace(sealed, file)
        }
        var additions = after.subtracting(before)
        var removals = before.subtracting(after)
        for change in changes {
            guard change.reader.service == reader.service, change.reader.accessGroup == reader.accessGroup,
                  (change.newValue == nil ? removals.remove(change.binding) : additions.remove(change.binding)) != nil
            else { throw LibraryError.changed }
            try change.preflight()
        }
        guard additions.isEmpty, removals.isEmpty else { throw LibraryError.changed }
        let journal = SessionJournal(service: reader.service, accessGroup: reader.accessGroup, bindings: changes.map(\.binding))
        let data = try JSONEncoder().encode(journal)
        guard let marker = try AES.GCM.seal(data, using: key).combined else { throw LibraryError.storage }
        try marker.write(to: pendingSession, options: [.atomic, .completeFileProtection])
        var inserted: [Binding] = []
        do {
            for change in changes where change.newValue != nil {
                try Task.checkCancellation()
                try change.insert()
                inserted.append(change.binding)
            }
            try Task.checkCancellation()
        } catch {
            for binding in inserted { _ = try? reader.removeSession(binding) }
            throw error
        }
        do {
            try replace(sealed, file)
        } catch {
            // A late I/O error can follow the atomic rename. If the file cannot
            // be read, leave recovery to the journal instead of guessing.
            if try contents() != sealed {
                for binding in inserted { _ = try? reader.removeSession(binding) }
                throw error
            }
        }
        // Never report a failed save after the atomic file replacement. The next
        // read or write retries any unfinished revocations before removing the journal.
        do {
            for change in changes where change.newValue == nil {
                try reader.removeSession(change.binding)
            }
            try FileManager.default.removeItem(at: pendingSession)
        } catch { return }
    }

    private func snapshot() throws -> (LibrarySnapshot, Revision?) {
        try snapshot(from: contents())
    }

    private func snapshot(from bytes: Data?) throws -> (LibrarySnapshot, Revision?) {
        guard let encrypted = bytes else { return (LibrarySnapshot(), nil) }
        let revision = SHA256.hash(data: encrypted)
        let data: Data
        do {
            let key = try key(create: false)
            data = try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: key)
        } catch LibraryError.keyMissing {
            throw Recovery(reason: .keyMissing, revision: revision)
        } catch let error as LibraryError {
            throw error
        } catch {
            throw Recovery(reason: .damaged, revision: revision)
        }
        try Task.checkCancellation()
        guard let snapshot = try? LibrarySnapshot.decode(data) else { throw LibraryError.incompatible }
        try Task.checkCancellation()
        return (snapshot, revision)
    }

    func reset(_ expected: Recovery, sessions: ProfileSecretReader? = nil) throws {
        Self.mutations.lock()
        defer { Self.mutations.unlock() }
        // The key or file may have become available while the confirmation was on screen.
        do {
            _ = try snapshot()
            throw LibraryError.changed
        } catch let current as Recovery {
            guard current == expected else { throw LibraryError.changed }
        }
        try Task.checkCancellation()
        do {
            // Compare the file revision under the same lock before removing any credentials.
            try sessions?.removeSessions()
            if FileManager.default.fileExists(atPath: pendingSession.path) {
                try FileManager.default.removeItem(at: pendingSession)
            }
            try FileManager.default.removeItem(at: file)
        } catch {
            throw LibraryError.storage
        }
    }

    func write(_ state: LibrarySnapshot, replacing revision: Revision?,
               session: ProfileSecretStore.Change? = nil) throws -> Revision {
        try write(state, replacing: revision, sessions: session.map { [$0] } ?? [])
    }

    func write(_ state: LibrarySnapshot, replacing revision: Revision?,
               sessions: [ProfileSecretStore.Change], recoveryReader: ProfileSecretReader? = nil) throws -> Revision {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(state)
        guard try LibrarySnapshot.decode(data) == state else { throw LibraryError.incompatible }
        Self.mutations.lock()
        defer { Self.mutations.unlock() }
        try Task.checkCancellation()
        let encrypted = try contents()
        let current = encrypted.map { SHA256.hash(data: $0) }
        guard current == revision else { throw LibraryError.changed }
        do {
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let key = try key(create: current == nil)
            guard let sealed = try AES.GCM.seal(data, using: key).combined else { throw LibraryError.storage }
            try Task.checkCancellation()
            let previous = try snapshot(from: encrypted).0
            try recoverSession(in: previous, sessions: sessions.first?.reader ?? recoveryReader)
            try replaceLibrary(sealed, key: key, previous: previous, next: state, changes: sessions)
            return SHA256.hash(data: sealed)
        } catch let error as LibraryError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch ProfileSecretReader.Failure.locked {
            throw LibraryError.locked
        } catch CocoaError.fileWriteNoPermission {
            throw LibraryError.locked
        } catch {
            throw LibraryError.storage
        }
    }
}
