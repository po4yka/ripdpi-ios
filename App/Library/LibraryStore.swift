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

    func read() throws -> (LibrarySnapshot, Revision?) {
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

    func reset(_ expected: Recovery) throws {
        Self.mutations.lock()
        defer { Self.mutations.unlock() }
        // The key or file may have become available while the confirmation was on screen.
        do {
            _ = try read()
            throw LibraryError.changed
        } catch let current as Recovery {
            guard current == expected else { throw LibraryError.changed }
        }
        try Task.checkCancellation()
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            throw LibraryError.storage
        }
    }

    func write(_ state: LibrarySnapshot, replacing revision: Revision?) throws -> Revision {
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
            try replace(sealed, file)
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
