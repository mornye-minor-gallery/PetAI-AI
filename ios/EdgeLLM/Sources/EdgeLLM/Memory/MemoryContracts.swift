import Foundation

public struct MemoryStoreSecurityPolicy: Equatable, Sendable {
    public let requiresDatabaseEncryption: Bool
    public let applicationSandboxOnly: Bool
    public let excludedFromCloudBackup: Bool

    public init(
        requiresDatabaseEncryption: Bool,
        applicationSandboxOnly: Bool,
        excludedFromCloudBackup: Bool
    ) {
        self.requiresDatabaseEncryption = requiresDatabaseEncryption
        self.applicationSandboxOnly = applicationSandboxOnly
        self.excludedFromCloudBackup = excludedFromCloudBackup
    }

    public static let encryptedOnDeviceOnly = MemoryStoreSecurityPolicy(
        requiresDatabaseEncryption: true,
        applicationSandboxOnly: true,
        excludedFromCloudBackup: true
    )

    public static let appPrivatePrototype = MemoryStoreSecurityPolicy(
        requiresDatabaseEncryption: false,
        applicationSandboxOnly: true,
        excludedFromCloudBackup: true
    )
}

public enum MemoryStoreSecurityRequirement: Equatable, Sendable {
    case encryptedOnDeviceOnly
    case allowsUnencryptedAppPrivatePrototype

    func accepts(_ policy: MemoryStoreSecurityPolicy) -> Bool {
        guard
            policy.applicationSandboxOnly,
            policy.excludedFromCloudBackup
        else {
            return false
        }

        switch self {
        case .encryptedOnDeviceOnly:
            return policy.requiresDatabaseEncryption
        case .allowsUnencryptedAppPrivatePrototype:
            return true
        }
    }
}

public protocol MemoryObservationClassifying: Sendable {
    var version: String { get }

    func evaluate(_ text: String) async throws -> MemoryGateDecision
}

public protocol MemoryObservationStoring: Sendable {
    var securityPolicy: MemoryStoreSecurityPolicy { get }

    func initialize() async throws
    /// Commits the whole write or throws without retaining a partial write.
    func saveMemory(_ write: MemoryPreparedWrite) async throws -> MemoryRememberResult
    func activeObservations(in scope: MemoryScope) async throws
        -> [MemoryObservation]
    func markDeleted(
        observationID: String,
        in scope: MemoryScope
    ) async throws
    func close() async
}

public protocol MemorySearchCandidateLoading: Sendable {
    /// Hands `rank` every active memory in `scope` that has a `modelID` vector, then returns the hits it chose,
    /// read in full, in its order. Both reads see the same memories: no write lands between them.
    func rankedObservations(
        in scope: MemoryScope,
        modelID: String,
        rank: @Sendable ([MemorySearchCandidate]) throws -> [MemorySearchHit]
    ) async throws -> [RetrievedMemoryObservation]
}

public protocol MemoryRetrieving: Sendable {
    /// An empty result is successful. Search failures propagate to the caller.
    func search(_ request: MemorySearchRequest) async throws
        -> [RetrievedMemoryObservation]
}
