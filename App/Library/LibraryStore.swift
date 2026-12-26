import CryptoKit
import Foundation
import Security

actor LibraryStore {
    typealias Revision = SHA256.Digest

    struct Recovery: Error, Equatable {
        let reason: LibraryError
        let revision: Revision
    }

    let directory: URL
    let account: String

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Library"), account: String = "profiles-v1") {
        self.directory = directory
        self.account = account
    }

    nonisolated var file: URL { directory.appending(path: "library-v1") }

    nonisolated var keyQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "RIPDPI.ProfileKey",
            kSecAttrAccount as String: account
        ]
    }

    private func key(create: Bool) throws -> SymmetricKey {
        var query = keyQuery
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
        // The original v1 payload had no version field. Never reset a newer, authenticated format.
        guard let snapshot = try? JSONDecoder().decode(LibrarySnapshot.self, from: data),
              snapshot.version == nil || snapshot.version == 1 else { throw LibraryError.incompatible }
        return (snapshot, revision)
    }

    func reset(_ expected: Recovery) throws {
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
        let current = try contents().map { SHA256.hash(data: $0) }
        guard current == revision else { throw LibraryError.changed }
        do {
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let data = try JSONEncoder().encode(state)
            let key = try key(create: current == nil)
            guard let sealed = try AES.GCM.seal(data, using: key).combined else { throw LibraryError.storage }
            try Task.checkCancellation()
            try sealed.write(to: file, options: [.atomic, .completeFileProtection])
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
