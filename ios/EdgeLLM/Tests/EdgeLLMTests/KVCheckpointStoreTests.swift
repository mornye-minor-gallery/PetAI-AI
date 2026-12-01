import Foundation
import Testing
@testable import EdgeLLM

struct KVCheckpointStoreTests {
    @Test func multiChunkModelIdentityMatchesIndependentDigest() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0xa5, count: 2 * 1024 * 1024 + 17).write(to: url)
        // Python hashlib over the same bytes; crosses two full read boundaries.
        #expect(try KVCheckpointStore.modelIdentity(at: url) ==
            "b3a820b5f06b74f17d7a159b51633d2191b463ee4dcee22a3f18722540adf4f1")
        try Data().write(to: url)
        #expect(try KVCheckpointStore.modelIdentity(at: url) ==
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        try FileManager.default.removeItem(at: url)
        #expect(throws: (any Error).self) { try KVCheckpointStore.modelIdentity(at: url) }
    }

    @Test func identityBindsEngineGenerationModelAndContextCapacity() {
        let a = KVCheckpointStore.identity(modelIdentity: "a", contextTokens: 4096)
        #expect(a == "app-kv-v4:cpu:cpu-kv2-prefix-cursor1:a:4096")
        #expect(a != KVCheckpointStore.identity(modelIdentity: "a", contextTokens: 4096, backend: "gpu"))
        #expect(a != KVCheckpointStore.identity(modelIdentity: "a", contextTokens: 4096, engineIdentity: "next"))
        #expect(a != KVCheckpointStore.identity(modelIdentity: "b", contextTokens: 4096))
        #expect(a != KVCheckpointStore.identity(modelIdentity: "a", contextTokens: 8192))
    }
    @Test func rejectsCacheWrittenBeforePrefixCursorFixBeforeNativeRestore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KVCheckpointStore(directory: root)
        try store.save(identity: "app-kv-v3:a:4096") { io in try io(nil, 0) }
        #expect(throws: KVCheckpointError.self) {
            try store.restore(identity: KVCheckpointStore.identity(modelIdentity: "a", contextTokens: 4096)) { _ in
                Issue.record("A cache potentially overwritten at the wrong position must never reach native restore")
            }
        }
    }
    @Test func existenceAndIdempotentRemovalIncludeTemporaryFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KVCheckpointStore(directory: root)
        #expect(!store.exists)
        try Data("previous".utf8).write(to: store.fileURL)
        try Data("interrupted write".utf8).write(to: store.temporaryURL)
        #expect(store.exists)
        try store.remove()
        #expect(!store.exists)
        #expect(!FileManager.default.fileExists(atPath: store.temporaryURL.path))
        try store.remove() // Idempotent deletion.
    }
    @Test func priorCursorRevisionIsRejectedBeforeNativeRestore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KVCheckpointStore(directory: root)
        try store.save(identity: "app-kv-v3:model:8192") { io in try io(nil, 0) }
        #expect(throws: KVCheckpointError.self) {
            try store.restore(identity: KVCheckpointStore.identity(modelIdentity: "model", contextTokens: 8192)) { _ in
                Issue.record("old engine state must not reach native restore")
            }
        }
    }
    @Test func modelIdentitySurvivesFileRecreation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("model")
        try Data("abc".utf8).write(to: model)
        let first = try KVCheckpointStore.modelIdentity(at: model)
        #expect(first == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(first == (try KVCheckpointStore.modelIdentity(at: model)))
        let store = try KVCheckpointStore(directory: root.appendingPathComponent("cache"))
        var bytes = [UInt8](repeating: 7, count: 64)
        try store.save(identity: first) { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
        try Data("abc".utf8).write(to: model, options: .atomic)
        #expect(first == (try KVCheckpointStore.modelIdentity(at: model)))
        let reopened = try KVCheckpointStore(directory: root.appendingPathComponent("cache"))
        bytes = [UInt8](repeating: 0, count: 64)
        try reopened.restore(identity: KVCheckpointStore.modelIdentity(at: model)) { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
        #expect(bytes.allSatisfy { $0 == 7 })
    }

    @Test func streamedRoundTripAndFailedWritePreservesPreviousFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KVCheckpointStore(directory: root)
        var bytes = [UInt8](repeating: 7, count: 65536)
        try store.save(identity: "model") { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
        let saved = try Data(contentsOf: store.fileURL)
        #expect(throws: KVCheckpointError.self) {
            try store.save(identity: "model") { io in
                try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
                throw KVCheckpointError.invalidData
            }
        }
        #expect(try Data(contentsOf: store.fileURL) == saved)
        #expect(!FileManager.default.fileExists(atPath: store.temporaryURL.path))
        bytes = [UInt8](repeating: 0, count: bytes.count)
        try store.restore(identity: "model") { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
        #expect(bytes.allSatisfy { $0 == 7 })
    }

    @Test func rejectsWrongIdentityTruncationCorruptionAndTrailingBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KVCheckpointStore(directory: root)
        var bytes = [UInt8](repeating: 7, count: 64)
        try store.save(identity: "model") { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
        #expect(throws: KVCheckpointError.self) {
            try store.restore(identity: "other") { _ in Issue.record("identity must be checked before native restore") }
        }
        let valid = try Data(contentsOf: store.fileURL)
        var corrupt = valid
        corrupt[corrupt.count - 33] ^= 1
        for invalid in [Data(valid.dropLast()), corrupt, valid + Data([0])] {
            try invalid.write(to: store.fileURL)
            #expect(throws: KVCheckpointError.self) {
                try store.restore(identity: "model") { io in
                    try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
                    try io(nil, 0)
                }
            }
        }
    }

    @Test func requiresFinalizationBeforePublishing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try KVCheckpointStore(directory: root)
        #expect(throws: KVCheckpointError.self) { try store.save(identity: "model") { _ in } }
        #expect(!store.exists)
    }

    @Test func removeAllErasesEverySlotAndOlderLayoutButKeepsCompileCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try KVCheckpointStore.removeAll(under: root) // Nothing has been cached yet.
        // Both backends and models, the backend-only layout before 2026-10-17 and the oldest root layout.
        let checkpoints = ["cpu/gemma-e2b-ctx4096/Session/latest.kv", "cpu/gemma-e2b-ctx4096/DiaryPrefix/latest.kv",
                           "gpu/gemma-e4b-ctx4096/Session/latest.kv.tmp", "gpu/gemma-e4b-ctx4096/DiaryPrefix/latest.kv",
                           "cpu/Session/latest.kv", "Session/latest.kv", "DiaryPrefix/latest.kv"]
        // A checkpoint-shaped path inside Compiled shows the walk never enters the compile cache.
        let compiled = ["cpu/gemma-e2b-ctx4096/Compiled/model.bin", "cpu/gemma-e2b-ctx4096/Compiled/Session/latest.kv"]
        for path in checkpoints + compiled {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("recalled memory".utf8).write(to: url)
        }
        try KVCheckpointStore.removeAll(under: root)
        for path in checkpoints {
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), "\(path)")
        }
        for path in compiled {
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), "\(path)")
        }
    }

    @Test func removeAllErasesEveryCharactersCheckpointsAndKeepsCompileCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // Each character's dialogue and diary prefix, in both backends, an interrupted write among them.
        let checkpoints = ["gpu/gemma-e2b-ctx4096/Characters/elena/Session/latest.kv",
                           "gpu/gemma-e2b-ctx4096/Characters/elena/DiaryPrefix/latest.kv",
                           "gpu/gemma-e2b-ctx4096/Characters/lucia/Session/latest.kv.tmp",
                           "gpu/gemma-e2b-ctx4096/Characters/lucia/DiaryPrefix/latest.kv",
                           "cpu/gemma-e4b-ctx4096/Characters/leona/Session/latest.kv"]
        let compiled = "gpu/gemma-e2b-ctx4096/Compiled/model.bin"
        for path in checkpoints + [compiled] {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("recalled memory".utf8).write(to: url)
        }
        try KVCheckpointStore.removeAll(under: root)
        for path in checkpoints {
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), "\(path)")
        }
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(compiled).path))
    }

    @Test func removeAllNeverFollowsSymbolicLinksOutOfRoot() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside/Session/latest.kv")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a cache slot".utf8).write(to: outside)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("cpu"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"),
                                                   withDestinationURL: base.appendingPathComponent("outside"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("cpu/Session"),
                                                   withDestinationURL: outside.deletingLastPathComponent())
        try KVCheckpointStore.removeAll(under: root)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }
}
