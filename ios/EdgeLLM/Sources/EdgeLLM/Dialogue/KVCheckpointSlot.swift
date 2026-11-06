import Foundation

/// The KV checkpoints of one runtime cache slot (a backend and model profile): a dialogue and a
/// diary-prefix checkpoint for each character. A session restores and saves only its own
/// character's files, so a switch neither restores another conversation's context, which native
/// prefix matching would discard after paying for the read, nor overwrites the context the
/// previous character returns to.
public struct KVCheckpointSlot: Sendable {
    public static let charactersDirectoryName = "Characters"
    private let url: URL

    /// Opens the slot at `url`. Builds before per-character checkpoints kept one dialogue and one
    /// diary-prefix file at the slot root for every character; their owner is unknown, so they are
    /// removed here, once per preparation, and never restored. Nothing to remove is no error.
    public static func prepare(_ url: URL) throws -> Self {
        for name in [KVCheckpointStore.sessionDirectoryName, KVCheckpointStore.diaryPrefixDirectoryName] {
            try KVCheckpointStore(filesIn: url.appendingPathComponent(name, isDirectory: true)).remove()
        }
        return Self(url: url)
    }

    public func dialogue(of owner: DialogueCharacterID) throws -> KVCheckpointStore {
        try store(KVCheckpointStore.sessionDirectoryName, of: owner)
    }

    /// The prefix holds only the diary instruction; its identity carries that prompt's digest.
    public func diaryPrefix(of owner: DialogueCharacterID) throws -> KVCheckpointStore {
        try store(KVCheckpointStore.diaryPrefixDirectoryName, of: owner)
    }

    private func store(_ name: String, of owner: DialogueCharacterID) throws -> KVCheckpointStore {
        try KVCheckpointStore(directory: url.appendingPathComponent(Self.charactersDirectoryName, isDirectory: true)
            .appendingPathComponent(owner.value, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true))
    }
}
