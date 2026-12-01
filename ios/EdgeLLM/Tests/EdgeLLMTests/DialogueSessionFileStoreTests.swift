import Foundation
import XCTest
@testable import EdgeLLM

final class DialogueSessionFileStoreTests: XCTestCase {
    private func temporaryStore() -> DialogueSessionFileStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("petai-chat-test-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return DialogueSessionFileStore(fileURL: directory.appendingPathComponent("recent-turns.json"))
    }

    func testCharacterStoresKeepRecentTurnsAndSummariesSeparate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("character-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let elena = try DialogueSessionFileStore.character("elena", in: root)
        let lucia = try DialogueSessionFileStore.character("lucia", in: root)
        var first = RoutedPersonaSessionContext(maximumTurnCount: 20)
        try elena.recordHomeLine(in: &first, id: "elena-home", text: "엘레나의 말")
        let firstEntries = first.recentEntries
        try elena.compact(in: &first, retaining: firstEntries,
            summary: "엘레나 요약", modelIdentifier: "test-model")
        var second = RoutedPersonaSessionContext(maximumTurnCount: 20)
        try lucia.recordHomeLine(in: &second, id: "lucia-home", text: "루시아의 말")
        let secondEntries = second.recentEntries
        try lucia.compact(in: &second, retaining: secondEntries,
            summary: "루시아 요약", modelIdentifier: "test-model")
        XCTAssertEqual(try elena.load()?.recentEntries.map(\.id), ["elena-home"])
        XCTAssertEqual(try lucia.load()?.recentEntries.map(\.id), ["lucia-home"])
        XCTAssertEqual(try elena.load()?.summary, "엘레나 요약")
        XCTAssertEqual(try lucia.load()?.summary, "루시아 요약")
    }

    func testFirstCharacterAdoptsExistingRecentTurnsWithoutOverwritingThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("character-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("recent-turns.json")
        var session = RoutedPersonaSessionContext(maximumTurnCount: 20)
        try DialogueSessionFileStore(fileURL: legacy).recordHomeLine(in: &session, id: "old", text: "기존 대화")
        let elena = try DialogueSessionFileStore.character("elena", in: root, legacyFileURL: legacy)
        XCTAssertEqual(try elena.load()?.recentEntries.map(\.id), ["old"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertNil(try DialogueSessionFileStore.character("lucia", in: root, legacyFileURL: legacy).load())
    }

    func testCharacterStoreRejectsCheckpointBelongingToAnotherCharacter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("character-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let elena = try DialogueSessionFileStore.character("elena", in: root)
        let lucia = try DialogueSessionFileStore.character("lucia", in: root)
        try elena.save(RoutedPersonaSessionContext())
        try FileManager.default.createDirectory(at: lucia.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: elena.fileURL, to: lucia.fileURL)
        XCTAssertThrowsError(try lucia.load())
    }

    func testExportEnumerationFindsBothCharacterStoresAndMigratesLegacy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("character-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("recent-turns.json")
        try DialogueSessionFileStore(fileURL: legacy).save(RoutedPersonaSessionContext())
        try DialogueSessionFileStore.character("lucia", in: root).save(RoutedPersonaSessionContext())
        XCTAssertEqual(try DialogueSessionFileStore.existingCharacterIDs(in: root, legacyFileURL: legacy),
                       ["elena", "lucia"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testCollisionKeepsScopedHistoryAndArchivesLegacyAfterRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("character-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("recent-turns.json")
        var legacySession = RoutedPersonaSessionContext()
        try DialogueSessionFileStore(fileURL: legacy).recordHomeLine(
            in: &legacySession, id: "legacy", text: "기존 대화")
        let originalLegacy = try Data(contentsOf: legacy)
        let scoped = try DialogueSessionFileStore.character("elena", in: root)
        var scopedSession = RoutedPersonaSessionContext()
        try scoped.recordHomeLine(in: &scopedSession, id: "scoped", text: "캐릭터 대화")

        XCTAssertEqual(try DialogueSessionFileStore.existingCharacterIDs(in: root, legacyFileURL: legacy), ["elena"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        let recovered = try DialogueSessionFileStore.character("elena", in: root, legacyFileURL: legacy)
        let loaded = try recovered.loadArchivingConflictingLegacy()
        XCTAssertEqual(loaded.session?.recentEntries.map(\.id), ["scoped"])
        XCTAssertNil(loaded.archiveError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("recent-turns.legacy-") }
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archives.first)), originalLegacy)
        let reopened = try DialogueSessionFileStore.character("elena", in: root, legacyFileURL: legacy)
        XCTAssertEqual(try reopened.load()?.recentEntries.map(\.id), ["scoped"])
    }

    func testCollisionWithUnreadableScopedHistoryPreservesBothFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("character-chat-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("recent-turns.json")
        try DialogueSessionFileStore(fileURL: legacy).save(.init())
        let scoped = try DialogueSessionFileStore.character("elena", in: root)
        try scoped.save(.init())
        let unreadable = Data("invalid checkpoint".utf8)
        try unreadable.write(to: scoped.fileURL)

        let collided = try DialogueSessionFileStore.character("elena", in: root, legacyFileURL: legacy)
        XCTAssertThrowsError(try collided.loadArchivingConflictingLegacy())
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: scoped.fileURL), unreadable)
    }

    func testHomeLineIsDurableBeforeTheNextRequest() throws {
        let store = temporaryStore()
        var session = RoutedPersonaSessionContext(maximumTurnCount: 20)
        XCTAssertEqual(try store.recordHomeLine(in: &session, id: "home-1", text: "밤에 안 잤구나?"), .committed)
        let restored = try XCTUnwrap(store.load())
        XCTAssertEqual(try restored.snapshot(requestID: "reply").history,
            [.init(role: .assistant, text: "밤에 안 잤구나?")])
        XCTAssertEqual(restored.chatTurns.count, 0)
    }

    func testExistingVersionTwoHistoryCanAddHomeLine() throws {
        let store = temporaryStore()
        let turn = ChatTurn(requestID: "request-1", userMessage: "안녕", assistantMessage: "반가워", status: .completed)
        let old = DialogueSessionCheckpoint(version: 2, maximumTurnCount: 20,
            turns: turn.visibleMessages, completedUserMessages: 1, completedMessages: 2,
            worldInfoState: .init(), worldInfoText: .init(), chatTurns: [turn],
            visibleUserMessages: 1, visibleMessages: 2)
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: store.fileURL)
        var restored = try XCTUnwrap(store.load())
        try store.recordHomeLine(in: &restored, id: "home-1", text: "밤에 안 잤구나?")
        let reopened = try XCTUnwrap(store.load())
        XCTAssertEqual(reopened.turns.map(\.text), ["안녕", "반가워", "밤에 안 잤구나?"])
    }

    func testFailedHomeLineSaveDoesNotChangeInMemorySession() throws {
        let store = temporaryStore()
        try FileManager.default.createDirectory(at: store.fileURL, withIntermediateDirectories: true)
        var session = RoutedPersonaSessionContext(maximumTurnCount: 20)
        XCTAssertThrowsError(try store.recordHomeLine(in: &session, id: "home-1", text: "밤에 안 잤구나?"))
        XCTAssertTrue(session.recentEntries.isEmpty)
    }

    func testAcceptedUserMessageSurvivesRestartWithoutUnfinishedAnswer() throws {
        let store = temporaryStore()
        var session = RoutedPersonaSessionContext(maximumTurnCount: 20)
        _ = try session.beginRequest(requestID: "pending", userMessage: "게임하자")
        try store.save(session)
        try session.appendAssistantText(requestID: "pending", text: "응, 좋아")

        let restored = try XCTUnwrap(store.load())
        XCTAssertEqual(restored.chatTurns.count, 1)
        XCTAssertEqual(restored.chatTurns[0].userMessage, "게임하자")
        XCTAssertEqual(restored.chatTurns[0].assistantMessage, "")
        XCTAssertEqual(restored.chatTurns[0].status, .cancelled)
        XCTAssertEqual(restored.completedMessages, 0)
        XCTAssertEqual(try restored.snapshot(requestID: "next").history.count, 1)
    }

    func testTerminalSaveRestoresPartialCancelAndKeepsOnlyTwentyRequests() throws {
        let store = temporaryStore()
        var session = RoutedPersonaSessionContext(maximumTurnCount: 20)
        for index in 0..<22 {
            let id = "request-\(index)"
            _ = try store.beginRequest(in: &session, requestID: id, userMessage: "질문 \(index)")
            if index == 21 {
                try session.appendAssistantText(requestID: id, text: "부분 답변")
                try store.finishRequest(in: &session, requestID: id, status: .cancelled)
            } else {
                try store.finishRequest(in: &session, requestID: id,
                    status: .completed, assistantMessage: "답변 \(index)")
            }
        }

        let restored = try XCTUnwrap(store.load())
        XCTAssertEqual(restored.chatTurns.count, 20)
        XCTAssertEqual(restored.chatTurns.first?.userMessage, "질문 2")
        XCTAssertEqual(restored.chatTurns.last?.assistantMessage, "부분 답변")
        XCTAssertEqual(restored.chatTurns.last?.status, .cancelled)
        XCTAssertEqual(restored.visibleUserMessages, 22)
        XCTAssertEqual(restored.completedUserMessages, 21)
    }

    func testAdmissionAtCapacityPersistsTheNewWindow() throws {
        let store = temporaryStore()
        var session = RoutedPersonaSessionContext(maximumTurnCount: 3)
        for index in 1...3 {
            let id = "turn-\(index)"
            _ = try store.beginRequest(in: &session, requestID: id, userMessage: "질문 \(index)")
            try store.finishRequest(in: &session, requestID: id,
                status: .completed, assistantMessage: "답변 \(index)")
        }

        let current = try store.beginRequest(in: &session,
            requestID: "turn-4", userMessage: "질문 4")
        XCTAssertEqual(current.history.map(\.text), ["질문 2", "답변 2", "질문 3", "답변 3"])
        let restored = try XCTUnwrap(store.load())
        XCTAssertEqual(restored.chatTurns.map(\.requestID), ["turn-2", "turn-3", "turn-4"])
        XCTAssertEqual(restored.chatTurns.last?.status, .cancelled)
    }

    func testCorruptFileFailsInsteadOfStartingEmptyConversation() throws {
        let store = temporaryStore()
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: store.fileURL)

        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(try Data(contentsOf: store.fileURL), Data("invalid".utf8))
    }

    func testSemanticallyInvalidCompletedTurnIsRejected() throws {
        let store = temporaryStore()
        let invalid = DialogueSessionCheckpoint(version: 2, maximumTurnCount: 20,
            turns: [.init(role: .user, text: "게임하자")],
            completedUserMessages: 1, completedMessages: 2,
            worldInfoState: .init(), worldInfoText: .init(),
            chatTurns: [.init(requestID: "bad", userMessage: "게임하자", status: .completed)],
            visibleUserMessages: 1, visibleMessages: 2)
        try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try JSONEncoder().encode(invalid).write(to: store.fileURL)

        XCTAssertThrowsError(try store.load())
    }

    func testFailedAcceptanceDoesNotEnterInMemoryHistory() throws {
        let store = temporaryStore()
        try FileManager.default.createDirectory(at: store.fileURL, withIntermediateDirectories: true)
        var session = RoutedPersonaSessionContext(maximumTurnCount: 3)
        for index in 1...3 {
            XCTAssertTrue(session.appendExchange(userMessage: "질문 \(index)", assistantMessage: "답변 \(index)"))
        }

        XCTAssertThrowsError(try store.beginRequest(in: &session,
            requestID: "not-accepted", userMessage: "게임하자"))
        XCTAssertEqual(session.chatTurns.map(\.userMessage), ["질문 1", "질문 2", "질문 3"])
        XCTAssertEqual(session.visibleUserMessages, 3)
    }

    func testFailedTerminalSaveKeepsActiveTurnForDiskRecovery() throws {
        let store = temporaryStore()
        var session = RoutedPersonaSessionContext()
        _ = try store.beginRequest(in: &session, requestID: "pending", userMessage: "게임하자")
        try session.appendAssistantText(requestID: "pending", text: "좋아")
        let invalidStore = DialogueSessionFileStore(fileURL: store.fileURL.appendingPathComponent("nested"))

        XCTAssertThrowsError(try invalidStore.finishRequest(in: &session,
            requestID: "pending", status: .completed, assistantMessage: "좋아"))
        XCTAssertEqual(session.chatTurns.last?.status, .inProgress)
        XCTAssertEqual(session.completedMessages, 0)
        let recovered = try XCTUnwrap(store.load())
        XCTAssertEqual(recovered.chatTurns.last?.status, .cancelled)
        XCTAssertEqual(recovered.chatTurns.last?.assistantMessage, "")
    }

    func testSaveExcludesDirectoryFromBackupAndRemoveIsIdempotent() throws {
        let store = temporaryStore()
        XCTAssertNil(try store.load())
        try store.save(RoutedPersonaSessionContext())
        XCTAssertEqual(try store.fileURL.deletingLastPathComponent()
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try store.remove()
        try store.remove()
        XCTAssertNil(try store.load())
    }
}
