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

    // A marker contains only an encrypted binding. The committed library decides
    // whether a credential must survive an interrupted add or deletion.
    private func recoverSession(in state: LibrarySnapshot, sessions: ProfileSecretReader?) throws {
        guard FileManager.default.fileExists(atPath: pendingSession.path) else { return }
        do {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: pendingSession))
            let binding = try ProfileSecretReader.Binding.decode(AES.GCM.open(sealed, using: key(create: false)))
            if !state.profiles.contains(where: { $0.id == binding.profileID && $0.secretReference == binding.reference }) {
                let reader = try sessions ?? ProfileSecretReader()
                try reader.removeSession(binding)
            }
            try FileManager.default.removeItem(at: pendingSession)
        } catch {
            throw LibraryError.storage
        }
    }

    private func snapshot() throws -> (LibrarySnapshot, Revision?) {
        guard let encrypted = try contents() else { return (LibrarySnapshot(), nil) }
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
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(state)
        guard try LibrarySnapshot.decode(data) == state else { throw LibraryError.incompatible }
        Self.mutations.lock()
        defer { Self.mutations.unlock() }
        try Task.checkCancellation()
        let current = try contents().map { SHA256.hash(data: $0) }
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
            if FileManager.default.fileExists(atPath: pendingSession.path) {
                try recoverSession(in: snapshot().0, sessions: session?.reader)
            }
            if let session {
                guard let marker = try AES.GCM.seal(session.binding.encoded(), using: key).combined else {
                    throw LibraryError.storage
                }
                try marker.write(to: pendingSession, options: [.atomic, .completeFileProtection])
                try session.apply { try replace(sealed, file) }
                // A leftover marker is safe. The next read or write verifies it again.
                try? FileManager.default.removeItem(at: pendingSession)
            } else { try replace(sealed, file) }
            return SHA256.hash(data: sealed)
        } catch let error as LibraryError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch CocoaError.fileWriteNoPermission {
            throw LibraryError.locked
        } catch {
            throw LibraryError.storage
        }
    }
}
