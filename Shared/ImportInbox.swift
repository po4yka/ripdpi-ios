import CryptoKit
import Darwin
import Foundation

// Both targets read security-scoped documents without loading an unbounded file into memory.
enum SharedProfileFile {
    enum Failure: Error { case file, size }

    static func read(_ url: URL) throws -> Data {
        try Task.checkCancellation()
        guard url.isFileURL, ["", "localhost"].contains(url.host ?? "") else { throw Failure.file }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var error: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { file in
            result = Result {
                let fd = file.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { return -1 }
                    return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                }
                guard fd >= 0 else { throw Failure.file }
                defer { Darwin.close(fd) }
                return try contents(fd, limit: ImportInbox.byteLimit)
            }
        }
        try Task.checkCancellation()
        guard error == nil, let result else { throw Failure.file }
        do { return try result.get() }
        catch let failure as Failure { throw failure }
        catch { throw Failure.file }
    }

    fileprivate static func contents(_ fd: Int32, limit: Int) throws -> Data {
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size > 0 else {
            throw Failure.file
        }
        guard before.st_size <= limit else { throw Failure.size }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var data = Data()
        while let part = try handle.read(upToCount: limit + 1 - data.count), !part.isEmpty {
            data.append(part)
            guard data.count <= limit else { throw Failure.size }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, data.count == before.st_size, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw Failure.file }
        return data
    }
}

struct ImportInbox {
    enum Failure: Error { case unavailable, invalid, occupied }

    static let byteLimit = 512 * 1024
    static let lifetime: TimeInterval = 5 * 60

    private static var shared: Self? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "ImportGroupIdentifier") as? String,
              group.hasPrefix("group."),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        return Self(container: container)
    }

    static func put(_ data: Data) throws {
        guard let shared else { throw Failure.unavailable }
        try shared.put(data)
    }

    static func take() throws -> Data? {
        try shared?.take()
    }

    private let directory: URL
    private let now: () -> Date

    init(container: URL, now: @escaping () -> Date = Date.init) {
        directory = container.appending(path: "ImportInbox", directoryHint: .notDirectory)
        self.now = now
    }

    func put(_ data: Data) throws {
        guard !data.isEmpty, data.count <= Self.byteLimit else { throw Failure.invalid }
        try withLock { folder in
            guard try pending(in: folder, consume: false) == nil else { throw Failure.occupied }
            var time = now().timeIntervalSince1970.bitPattern.bigEndian
            var message = withUnsafeBytes(of: &time) { Data($0) }
            message.append(data)
            // The group is the trust boundary. The digest detects corruption, not the sender's identity.
            message.append(contentsOf: SHA256.hash(data: message))
            let staging = directory.appending(path: "staging")
            defer { unlinkat(folder, "staging", 0) }
            try message.write(to: staging, options: [.withoutOverwriting, .completeFileProtection])
            try Task.checkCancellation()
            guard renameatx_np(folder, "staging", folder, "pending", UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.unavailable
            }
        }
    }

    func take() throws -> Data? {
        var info = stat()
        if lstat(directory.path, &info) != 0, errno == ENOENT { return nil }
        return try withLock { try pending(in: $0, consume: true) }
    }

    // O_EXLOCK serializes independent processes. Never wait for a suspended extension.
    private func withLock<T>(_ operation: (Int32) throws -> T) throws -> T {
        do {
            try Task.checkCancellation()
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw Failure.unavailable }
            let folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { throw Failure.unavailable }
            defer { Darwin.close(folder) }
            let lock = Darwin.openat(folder, "lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw Failure.unavailable }
            defer { Darwin.close(lock) }
            var info = stat()
            guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw Failure.unavailable
            }
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            // A previous process exited before publication or during consumption. Never replay either file.
            for name in ["staging", "consuming"] {
                guard unlinkat(folder, name, 0) == 0 || errno == ENOENT else { throw Failure.unavailable }
            }
            return try operation(folder)
        } catch let failure as Failure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw Failure.unavailable }
    }

    private func pending(in folder: Int32, consume: Bool) throws -> Data? {
        var expected = stat()
        guard fstatat(folder, "pending", &expected, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        var name = "pending"
        func remove() throws {
            var current = stat()
            guard fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  expected.st_dev == current.st_dev, expected.st_ino == current.st_ino,
                  unlinkat(folder, name, 0) == 0 else { throw Failure.unavailable }
        }
        let header = MemoryLayout<UInt64>.size
        let digest = SHA256.Digest.byteCount
        let maximum = header + Self.byteLimit + digest
        guard expected.st_mode & S_IFMT == S_IFREG, expected.st_nlink == 1,
              expected.st_size > header + digest, expected.st_size <= maximum else {
            try remove()
            throw Failure.invalid
        }
        let fd = Darwin.openat(folder, "pending", O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == expected.st_dev, opened.st_ino == expected.st_ino,
              opened.st_nlink == 1, opened.st_size == expected.st_size else { throw Failure.invalid }
        // Claim only after a successful open. An inaccessible protected file remains pending.
        if consume {
            try Task.checkCancellation()
            guard renameatx_np(folder, name, folder, "consuming", UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.unavailable
            }
            name = "consuming"
        }
        let data = try SharedProfileFile.contents(fd, limit: maximum)
        guard data.count == expected.st_size, data.suffix(digest).elementsEqual(SHA256.hash(data: data.dropLast(digest))) else {
            try remove()
            throw Failure.invalid
        }
        let bits = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let age = now().timeIntervalSince1970 - Double(bitPattern: UInt64(bigEndian: bits))
        guard age >= 0, age < Self.lifetime else {
            try remove()
            return nil
        }
        try Task.checkCancellation()
        if consume { try remove() }
        return Data(data.dropFirst(header).dropLast(digest))
    }
}
