import Foundation
import SQLite3
import Testing
@testable import EdgeLLM

// Dense search reads full records only for the memories it returns (#370). These tests hold it to the
// result of ranking fully read records: same memories, scores, order and ranks on any database the store
// writes, including equal scores, equal times, near-equal times, repeated text and exclusions.

private struct EquivalenceClassifier: MemoryObservationClassifying {
    let version = "equivalence-gate-v1"
    func evaluate(_ text: String) async throws -> MemoryGateDecision {
        MemoryGateDecision(label: .preference,
            regex: MemoryRegexGateResult(preferenceHit: true, eventHit: false),
            preferenceScore: nil, eventScore: nil, preferenceThreshold: 0.08, eventThreshold: 0.08,
            classifierVersion: version, embeddingModelID: nil)
    }
}

/// A few directions shared by many texts, so equal scores are common.
private struct PooledEmbedder: TextEmbeddingProviding {
    let modelID = "equivalence-embedding-v1"
    let dimension = 4
    static let pool: [[Float]] = [[1, 0, 0, 0], [0.6, 0.8, 0, 0], [0, 1, 0, 0], [0.5, 0.5, 0.5, 0.5],
                                  [-1, 0, 0, 0], [0.2, -0.3, 0.9, 0.1]]
    static func index(_ text: String) -> Int {
        Int(text.unicodeScalars.reduce(UInt32(0)) { $0 &+ $1.value } % UInt32(pool.count))
    }
    func embedQuery(_ text: String) async throws -> [Float] { Self.pool[Self.index(text)] }
    func embedDocument(_ text: String) async throws -> [Float] { Self.pool[Self.index(text)] }
}

private struct Generator {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(bound))
    }
}

private let equivalenceTexts = ["나는 고양이를 좋아해", "나는  고양이를 좋아해", "내일 시험이 있어", "커피는 라떼만 마셔",
    "주말에 등산 갔어", "동생 생일이 다음 주야", "비 오는 날이 좋아", "요즘 피아노를 배워", "ｶﾌｪ 라떼"]

/// The ranking that dense search had when it read every record in full.
private func rankFullRecords(_ observations: [MemoryObservation], vectors: [String: [Float]], query: [Float],
                             request: MemorySearchRequest) throws -> [RetrievedMemoryObservation] {
    var scored: [(MemoryObservation, Float)] = []
    for observation in observations {
        guard let vector = vectors[observation.id],
              !request.excludedObservationIDs.contains(observation.id),
              !request.excludedTurnIDs.contains(observation.turnID),
              !request.excludedSessionIDs.contains(observation.sessionID) else { continue }
        let score = try EmbeddingVectorMath.cosineSimilarity(query, vector)
        if score >= request.minimumSimilarity { scored.append((observation, score)) }
    }
    scored.sort { left, right in
        if left.1 != right.1 { return left.1 > right.1 }
        if left.0.occurredAt != right.0.occurredAt { return left.0.occurredAt > right.0.occurredAt }
        return left.0.id < right.0.id
    }
    var seen: Set<String> = []
    return scored.filter {
        seen.insert($0.0.rawText.precomposedStringWithCompatibilityMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")).inserted
    }.prefix(request.topK).enumerated().map { RetrievedMemoryObservation(observation: $1.0, score: $1.1, rank: $0 + 1) }
}

private func storedVectors(at url: URL, modelID: String) throws -> [String: [Float]] {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        throw SQLiteObservationStoreError.invalidStoredValue(column: "database")
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    sqlite3_prepare_v2(database, "SELECT observation_id, dimension, vector FROM observation_embeddings WHERE model_id = ?;",
                       -1, &statement, nil)
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_text(statement, 1, modelID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    var vectors: [String: [Float]] = [:]
    while sqlite3_step(statement) == SQLITE_ROW {
        let id = String(cString: sqlite3_column_text(statement, 0))
        let dimension = Int(sqlite3_column_int(statement, 1))
        let bytes = sqlite3_column_blob(statement, 2)!
        vectors[id] = (0..<dimension).map {
            Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
        }
    }
    return vectors
}

@Test(arguments: [UInt64(370), 371, 372])
func denseSearchMatchesRankingFullyReadRecords(seed: UInt64) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dense-equivalence-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("edgemem.sqlite3")
    let store = SQLiteObservationStore(databaseURL: url)
    let embedder = PooledEmbedder()
    let engine = MemoryEngine(store: store, classifier: EquivalenceClassifier(), embedder: embedder,
                              securityRequirement: .allowsUnencryptedAppPrivatePrototype)
    try await engine.prepare()
    var random = Generator(state: seed)
    let scopes = [MemoryScope(userID: "local-user", characterID: "elena"),
                  MemoryScope(userID: "local-user", characterID: "lucia")]
    // Equal times, and times a millisecond apart, decide order whenever scores are equal.
    let base = Date(timeIntervalSince1970: 1_762_000_000)
    let times = [base, base, base.addingTimeInterval(0.001), base.addingTimeInterval(0.002), base.addingTimeInterval(60),
                 base.addingTimeInterval(86_400.5)]
    var written: [MemoryObservation] = []
    for index in 0..<240 {
        let scope = scopes[random.next(scopes.count)]
        let text = equivalenceTexts[random.next(equivalenceTexts.count)] + (random.next(3) == 0 ? " \(index)" : "")
        let result = try await engine.remember(MemoryWriteRequest(sourceMessageID: "turn-\(index)",
            sessionID: "session-\(random.next(4))", scope: scope, rawText: text, occurredAt: times[random.next(times.count)]))
        if let observation = result.observation { written.append(observation) }
    }
    for observation in written where random.next(8) == 0 {
        try await engine.deleteObservation(observationID: observation.id, in: observation.scope)
    }
    let vectors = try storedVectors(at: url, modelID: embedder.modelID)
    let retriever = DenseMemoryRetriever(candidateLoader: store, embedder: embedder)
    var compared = 0
    for _ in 0..<60 {
        let scope = scopes[random.next(scopes.count)]
        let query = equivalenceTexts[random.next(equivalenceTexts.count)]
        let active = try await store.activeObservations(in: scope)
        let request = MemorySearchRequest(scope: scope, query: query, topK: [1, 3, 5, 500][random.next(4)],
            minimumSimilarity: [-1, 0, 0.3, 0.6, 1][random.next(5)],
            excludedObservationIDs: Set(active.filter { _ in random.next(10) == 0 }.map(\.id)),
            excludedTurnIDs: Set(active.filter { _ in random.next(10) == 0 }.map(\.turnID)),
            excludedSessionIDs: random.next(3) == 0 ? ["session-\(random.next(4))"] : [])
        let expected = try rankFullRecords(active, vectors: vectors, query: try await embedder.embedQuery(query),
                                           request: request)
        #expect(try await retriever.search(request) == expected)
        compared += expected.count
    }
    #expect(compared > 100)
    await engine.close()
}

@Test
func storeRanksLeanCandidatesAndReadsOnlyTheChosenRecords() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("dense-lean-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("edgemem.sqlite3")
    let store = SQLiteObservationStore(databaseURL: url)
    let embedder = PooledEmbedder()
    let engine = MemoryEngine(store: store, classifier: EquivalenceClassifier(), embedder: embedder,
                              securityRequirement: .allowsUnencryptedAppPrivatePrototype)
    try await engine.prepare()
    let scope = MemoryScope(userID: "local-user", characterID: "elena")
    let first = Date(timeIntervalSince1970: 1_762_000_000)
    var observations: [MemoryObservation] = []
    for (index, text) in ["나는 고양이를 좋아해", "내일 시험이 있어", "커피는 라떼만 마셔"].enumerated() {
        let result = try await engine.remember(MemoryWriteRequest(sourceMessageID: "turn-\(index)", sessionID: "session",
            scope: scope, rawText: text, occurredAt: first.addingTimeInterval(Double(index) * 0.001)))
        observations.append(try #require(result.observation))
    }
    // Compare with the records as stored: the store keeps times to the millisecond.
    let stored = Dictionary(uniqueKeysWithValues: try await store.activeObservations(in: scope).map { ($0.id, $0) })
    // A record the ranking passes over is never read in full, so a broken time on it does not fail the search.
    try execute("UPDATE observations SET created_at = 'not a date' WHERE id = '\(observations[1].id)';", at: url)

    let written = observations
    let retrieved = try await store.rankedObservations(in: scope, modelID: embedder.modelID) { candidates in
        #expect(Set(candidates.map(\.observationID)) == Set(written.map(\.id)))
        let keys = candidates.sorted { $0.occurredAtKey < $1.occurredAtKey }.map(\.observationID)
        #expect(keys == written.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.observationID, $0) })
        #expect(byID[written[2].id]?.rawText == "커피는 라떼만 마셔")
        #expect(byID[written[2].id]?.vector == PooledEmbedder.pool[PooledEmbedder.index("커피는 라떼만 마셔")])
        return [MemorySearchHit(observationID: written[2].id, score: 0.9),
                MemorySearchHit(observationID: written[0].id, score: 0.5)]
    }
    #expect(retrieved == [RetrievedMemoryObservation(observation: try #require(stored[observations[2].id]), score: 0.9, rank: 1),
                          RetrievedMemoryObservation(observation: try #require(stored[observations[0].id]), score: 0.5, rank: 2)])
    await engine.close()
}

private func execute(_ sql: String, at url: URL) throws {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK else { throw SQLiteObservationStoreError.invalidStoredValue(column: "database") }
    defer { sqlite3_close(database) }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw SQLiteObservationStoreError.invalidStoredValue(column: "update")
    }
}
