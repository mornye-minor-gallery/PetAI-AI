import Foundation
#if os(Android)
import Crypto
#else
import CryptoKit
#endif
#if os(Android)
import Android
#else
import Darwin
#endif

/// One latest native text-session cache of one character in a runtime cache slot
/// (`KVCheckpointSlot`), not another dialogue archive. The authoritative recent turns remain
/// in DialogueSessionFileStore. All input is resubmitted after restore and native
/// token-prefix matching governs reuse.
public struct KVCheckpointStore: Sendable {
    /// Every runtime cache layout, old ones included, keeps dialogue and diary-prefix
    /// checkpoints in directories with these names; `removeAll(under:)` finds them by name.
    public static let sessionDirectoryName = "Session"
    public static let diaryPrefixDirectoryName = "DiaryPrefix"

    public let fileURL: URL
    public var temporaryURL: URL { URL(fileURLWithPath: fileURL.path + ".tmp") }
    public var exists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    public init(directory: URL) throws {
        // Android callers supply an app-private cache/no-backup directory;
        // Apple's resource attribute does not configure Android backup rules.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
#if !os(Android)
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
#endif
#if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: directory.path)
#endif
        self.init(filesIn: directory)
        // Atomic rename keeps the last completed file authoritative after a kill.
        if FileManager.default.fileExists(atPath: temporaryURL.path) {
            try FileManager.default.removeItem(at: temporaryURL)
        }
    }

    /// Names the files in `directory` without creating or cleaning anything: for removal.
    init(filesIn directory: URL) {
        fileURL = directory.appendingPathComponent("latest.kv")
    }

    public static func deviceLocal() throws -> Self {
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        return try Self(directory: caches.appendingPathComponent("LiteRTLM/Session", isDirectory: true))
    }

    public func remove() throws {
        for url in [fileURL, temporaryURL] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Removes the checkpoint files of every slot below `root`: every character's, other
    /// backends and models, and layouts older builds left there. Each file holds the token
    /// IDs of a whole context. Directories stay, so an open store can save again.
    public static func removeAll(under root: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return }
        var directories = [root]
        while let directory = directories.popLast() {
            if [sessionDirectoryName, diaryPrefixDirectoryName].contains(directory.lastPathComponent) {
                try Self(filesIn: directory).remove()
            }
            for child in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                // The LiteRT-LM compile cache holds no conversation content, is costly
                // to rebuild and stays in use by the live engine.
                guard child.lastPathComponent != "Compiled" else { continue }
                // The type comes from lstat, so a link never leads the walk out of root.
                if try manager.attributesOfItem(atPath: child.path)[.type] as? FileAttributeType == .typeDirectory {
                    directories.append(child)
                }
            }
        }
    }

    public static func modelIdentity(at url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        func consumeChunk() throws -> Bool {
            guard let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty else { return false }
            digest.update(data: chunk)
            return true
        }
        while true {
#if canImport(ObjectiveC)
            // Foundation read buffers can survive until the enclosing task's
            // pool drains. Release each chunk before the next read so model
            // verification does not consume the headroom checked before loading.
            let hasChunk = try autoreleasepool(invoking: consumeChunk)
#else
            let hasChunk = try consumeChunk()
#endif
            if !hasChunk { break }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func identity(modelIdentity: String, contextTokens: Int,
                                backend: String = "cpu", engineIdentity: String = "cpu-kv2-prefix-cursor1") -> String {
        // Rebuild disposable KV after the prefix-cursor fix: old snapshots may
        // contain a suffix written over retained prefix state. User data stays.
        ["app-kv-v4", backend, engineIdentity, modelIdentity, String(contextTokens)].joined(separator: ":")
    }

    public typealias Transfer = (UnsafeMutableRawPointer?, Int) throws -> Void

    public func save(identity: String, transfer: (Transfer) throws -> Void) throws {
        let file = try KVCheckpointFile(url: temporaryURL, reading: false)
        defer {
            file.close()
            try? FileManager.default.removeItem(at: temporaryURL)
        }
        try file.header(identity)
        try transfer(file.transfer)
        guard file.finished else { throw KVCheckpointError.invalidData }
        try file.synchronizeAndClose()
        guard rename(temporaryURL.path, fileURL.path) == 0 else { throw KVCheckpointError.io(errno) }
    }

    public func restore(identity: String, transfer: (Transfer) throws -> Void) throws {
        let file = try KVCheckpointFile(url: fileURL, reading: true)
        defer { file.close() }
        try file.header(identity)
        try transfer(file.transfer)
        guard file.finished else { throw KVCheckpointError.invalidData }
    }
}

public enum KVCheckpointError: Error {
    case invalidData, io(Int32)
}

private final class KVCheckpointFile {
    private var descriptor: Int32
    private let reading: Bool
    private var digest = SHA256()
    private(set) var finished = false

    init(url: URL, reading: Bool) throws {
        self.reading = reading
        descriptor = KVFileSystem.open(url.path, reading ? O_RDONLY | O_NOFOLLOW : O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw KVCheckpointError.io(errno) }
    }

    func close() {
        if descriptor >= 0 { _ = KVFileSystem.close(descriptor); descriptor = -1 }
    }

    func synchronizeAndClose() throws {
        guard fsync(descriptor) == 0 else { throw KVCheckpointError.io(errno) }
        let result = KVFileSystem.close(descriptor)
        descriptor = -1
        guard result == 0 else { throw KVCheckpointError.io(errno) }
    }

    func header(_ identity: String) throws {
        let expected = Array(("PetAI-KV-v2\n" + identity + "\n").utf8)
        var bytes = expected
        try bytes.withUnsafeMutableBytes { try bytesIO($0.baseAddress!, $0.count) }
        guard bytes == expected else { throw KVCheckpointError.invalidData }
    }

    func transfer(_ pointer: UnsafeMutableRawPointer?, _ size: Int) throws {
        guard descriptor >= 0, !finished, size >= 0 else { throw KVCheckpointError.invalidData }
        if let pointer, size > 0 {
            try bytesIO(pointer, size)
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: pointer, count: size))
        } else if pointer == nil, size == 0 {
            let expected = Array(digest.finalize())
            var bytes = expected
            try bytes.withUnsafeMutableBytes { try bytesIO($0.baseAddress!, $0.count) }
            guard bytes == expected else { throw KVCheckpointError.invalidData }
            if reading {
                var extra: UInt8 = 0
                var count: Int
                repeat { count = KVFileSystem.read(descriptor, &extra, 1) } while count < 0 && errno == EINTR
                guard count == 0 else { throw KVCheckpointError.invalidData }
            }
            finished = true
        } else {
            throw KVCheckpointError.invalidData
        }
    }

    private func bytesIO(_ pointer: UnsafeMutableRawPointer, _ size: Int) throws {
        var offset = 0
        while offset < size {
            let count = reading ? KVFileSystem.read(descriptor, pointer + offset, size - offset)
                                : KVFileSystem.write(descriptor, pointer + offset, size - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                if count == 0 { throw KVCheckpointError.invalidData }
                throw KVCheckpointError.io(errno)
            }
            offset += count
        }
    }
}
