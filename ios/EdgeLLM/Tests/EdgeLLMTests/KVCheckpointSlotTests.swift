import Foundation
import Testing
@testable import EdgeLLM

/// A session restores and saves only its own character's checkpoints. With one file per slot, the
/// first turn after a switch recomputed the whole input against another conversation's KV, and the
/// new character's save left nothing to restore on the way back.
struct KVCheckpointSlotTests {
    private let elena = try! DialogueCharacterID("elena")
    private let lucia = try! DialogueCharacterID("lucia")

    /// A slot inside a fresh cache root, laid out as the runtime's backend and model profile.
    private func makeSlotURL() -> (root: URL, slot: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (root, root.appendingPathComponent("gpu/gemma-e2b-ctx4096", isDirectory: true))
    }

    /// What a session's state transfer writes: one recognizable byte value.
    private func save(_ value: UInt8, to store: KVCheckpointStore) throws {
        var bytes = [UInt8](repeating: value, count: 64)
        try store.save(identity: "model") { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
    }

    private func restoredValues(from store: KVCheckpointStore) throws -> Set<UInt8> {
        var bytes = [UInt8](repeating: 0, count: 64)
        try store.restore(identity: "model") { io in
            try bytes.withUnsafeMutableBytes { try io($0.baseAddress, $0.count) }
            try io(nil, 0)
        }
        return Set(bytes)
    }

    /// The one place the layout is pinned; data deletion and the removal of older shared files find
    /// these directories by name.
    @Test func eachCharacterKeepsItsCheckpointsInItsOwnDirectory() throws {
        let (root, url) = makeSlotURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = try KVCheckpointSlot.prepare(url)
        #expect(try slot.dialogue(of: elena).fileURL.path
            == url.appendingPathComponent("Characters/elena/Session/latest.kv").path)
        #expect(try slot.diaryPrefix(of: elena).fileURL.path
            == url.appendingPathComponent("Characters/elena/DiaryPrefix/latest.kv").path)
    }

    @Test func anotherCharactersSessionFindsNothingToRestore() throws {
        let (root, url) = makeSlotURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = try KVCheckpointSlot.prepare(url)
        try save(7, to: slot.dialogue(of: elena))
        try save(7, to: slot.diaryPrefix(of: elena))
        #expect(!(try slot.dialogue(of: lucia).exists))
        #expect(!(try slot.diaryPrefix(of: lucia).exists))
    }

    @Test func returningToACharacterRestoresWhatItLeftWhileAnotherSaved() throws {
        let (root, url) = makeSlotURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = try KVCheckpointSlot.prepare(url)
        let elenaDialogue = try slot.dialogue(of: elena)
        try save(7, to: elenaDialogue)
        try save(5, to: slot.diaryPrefix(of: elena))
        let saved = try Data(contentsOf: elenaDialogue.fileURL)
        try save(9, to: slot.dialogue(of: lucia))
        try save(9, to: slot.diaryPrefix(of: lucia))
        #expect(try Data(contentsOf: elenaDialogue.fileURL) == saved)
        #expect(try restoredValues(from: slot.dialogue(of: elena)) == [7])
        #expect(try restoredValues(from: slot.diaryPrefix(of: elena)) == [5])
        #expect(try restoredValues(from: slot.dialogue(of: lucia)) == [9])
    }

    /// Older builds kept one dialogue and one diary-prefix file at the slot root for every character.
    /// Their owner is unknown, so no session may restore them.
    @Test func preparingTheSlotRemovesTheFilesOlderBuildsSharedAmongCharacters() throws {
        let (root, url) = makeSlotURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = ["Session/latest.kv", "Session/latest.kv.tmp", "DiaryPrefix/latest.kv", "DiaryPrefix/latest.kv.tmp"]
        let kept = ["Characters/elena/Session/latest.kv", "Characters/elena/DiaryPrefix/latest.kv", "Compiled/model.bin"]
        for path in shared + kept {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("context".utf8).write(to: file)
        }
        _ = try KVCheckpointSlot.prepare(url)
        for path in shared {
            #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent(path).path), "\(path)")
        }
        for path in kept {
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent(path).path), "\(path)")
        }
    }

    /// The next model load prepares the slot again; the same character still finds its context.
    @Test func preparingTheSlotAgainKeepsEachCharactersCheckpoints() throws {
        let (root, url) = makeSlotURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let slot = try KVCheckpointSlot.prepare(url)
        try save(7, to: slot.dialogue(of: elena))
        try save(5, to: slot.diaryPrefix(of: elena))
        let reopened = try KVCheckpointSlot.prepare(url)
        #expect(try restoredValues(from: reopened.dialogue(of: elena)) == [7])
        #expect(try restoredValues(from: reopened.diaryPrefix(of: elena)) == [5])
    }
}
