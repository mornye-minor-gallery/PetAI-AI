import Foundation

public enum DenseMemoryRetrieverError: Error, Equatable, Sendable {
  case emptyQuery
  case invalidSearchLimit
  case invalidMinimumSimilarity
  case invalidQueryDimension(expected: Int, actual: Int)
  case nonFiniteQueryEmbedding(index: Int)
}

extension DenseMemoryRetrieverError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .emptyQuery:
      "Dense memory search requires a non-empty query."
    case .invalidSearchLimit:
      "Dense memory search topK must be greater than zero."
    case .invalidMinimumSimilarity:
      "Dense memory search minimum similarity must be finite and between -1 and 1."
    case .invalidQueryDimension(let expected, let actual):
      "Dense memory search expected a \(expected)-value query embedding, but received \(actual)."
    case .nonFiniteQueryEmbedding(let index):
      "Dense memory query embedding contains a non-finite value at index \(index)."
    }
  }
}

public struct DenseMemoryRetriever: MemoryRetrieving {
  private let candidateLoader: any MemorySearchCandidateLoading
  private let embedder: any TextEmbeddingProviding

  public init(
    candidateLoader: any MemorySearchCandidateLoading,
    embedder: any TextEmbeddingProviding
  ) {
    self.candidateLoader = candidateLoader
    self.embedder = embedder
  }

  public func search(
    _ request: MemorySearchRequest
  ) async throws -> [RetrievedMemoryObservation] {
    guard request.topK > 0 else {
      throw DenseMemoryRetrieverError.invalidSearchLimit
    }
    guard
      request.minimumSimilarity.isFinite,
      (-1...1).contains(request.minimumSimilarity)
    else {
      throw DenseMemoryRetrieverError.invalidMinimumSimilarity
    }
    let query = request.query.trimmingCharacters(
      in: .whitespacesAndNewlines
    )
    guard !query.isEmpty else {
      throw DenseMemoryRetrieverError.emptyQuery
    }

    let queryVector: [Float]
    do {
      queryVector = try await embedder.embedQuery(query)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw MemorySearchFailure.embeddingFailed
    }
    guard queryVector.count == embedder.dimension else {
      throw DenseMemoryRetrieverError.invalidQueryDimension(
        expected: embedder.dimension,
        actual: queryVector.count
      )
    }
    if let index = queryVector.firstIndex(where: { !$0.isFinite }) {
      throw DenseMemoryRetrieverError.nonFiniteQueryEmbedding(
        index: index
      )
    }
    do {
      return try await candidateLoader.rankedObservations(in: request.scope, modelID: embedder.modelID) {
        try Self.rank($0, query: queryVector, request: request)
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let failure as MemorySearchFailure {
      throw failure
    } catch {
      throw MemorySearchFailure.storeReadFailed
    }
  }

  private static func rank(
    _ candidates: [MemorySearchCandidate],
    query: [Float],
    request: MemorySearchRequest
  ) throws -> [MemorySearchHit] {
    var scoredCandidates: [ScoredCandidate] = []
    scoredCandidates.reserveCapacity(candidates.count)
    for candidate in candidates
    where
      !request.excludedObservationIDs.contains(candidate.observationID)
      && !request.excludedTurnIDs.contains(candidate.turnID)
      && !request.excludedSessionIDs.contains(candidate.sessionID)
    {
      let score: Float
      do {
        score = try EmbeddingVectorMath.cosineSimilarity(query, candidate.vector)
      } catch {
        throw MemorySearchFailure.scoringFailed
      }
      guard score >= request.minimumSimilarity else {
        continue
      }
      scoredCandidates.append(ScoredCandidate(candidate: candidate, score: score))
    }

    scoredCandidates.sort { left, right in
      if left.score != right.score {
        return left.score > right.score
      }
      if left.candidate.occurredAtKey != right.candidate.occurredAtKey {
        return left.candidate.occurredAtKey > right.candidate.occurredAtKey
      }
      return left.candidate.observationID < right.candidate.observationID
    }

    var seenTexts: Set<String> = []
    let deduplicated = scoredCandidates.filter { scored in
      seenTexts.insert(normalizedText(scored.candidate.rawText)).inserted
    }

    return deduplicated
      .prefix(request.topK)
      .map { MemorySearchHit(observationID: $0.candidate.observationID, score: $0.score) }
  }

  private static func normalizedText(_ text: String) -> String {
    text
      .precomposedStringWithCompatibilityMapping
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
  }
}

private struct ScoredCandidate {
  let candidate: MemorySearchCandidate
  let score: Float
}
