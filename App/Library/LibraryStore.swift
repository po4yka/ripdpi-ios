import CryptoKit
import Foundation
import Security

struct LibraryStore {
    let directory: URL
    let account: String

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Library"), account: String = "profiles-v1") {
        self.directory = directory
        self.account = account
    }

    var file: URL { directory.appending(path: "library-v1") }

    var keyQuery: [String: Any] {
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
        guard create, status == errSecItemNotFound else { throw LibraryError.storage }
        let newKey = SymmetricKey(size: .bits256)
        var item = keyQuery
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = newKey.withUnsafeBytes { Data($0) }
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw LibraryError.storage }
        return newKey
    }

    func read() throws -> LibrarySnapshot {
        let encrypted: Data
        do {
            encrypted = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return LibrarySnapshot()
        } catch {
            throw LibraryError.storage
        }
        do {
            let box = try AES.GCM.SealedBox(combined: encrypted)
            let data = try AES.GCM.open(box, using: key(create: false))
            return try JSONDecoder().decode(LibrarySnapshot.self, from: data)
        } catch {
            throw LibraryError.storage
        }
    }

    func write(_ state: LibrarySnapshot) throws {
        do {
            var folder = directory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let data = try JSONEncoder().encode(state)
            let key = try key(create: !FileManager.default.fileExists(atPath: file.path))
            guard let sealed = try AES.GCM.seal(data, using: key).combined else { throw LibraryError.storage }
            try sealed.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            throw LibraryError.storage
        }
    }
}
