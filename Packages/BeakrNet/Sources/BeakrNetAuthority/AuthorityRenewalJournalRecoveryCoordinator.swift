import Foundation
import BeakrNetCore

/// Storage must enforce exclusive ownership and protect checkpoint state.
/// Finalization must compare the complete expected pending state atomically.
protocol AuthorityRenewalRecoveryStorage: Sendable {
    func checkpoint() async throws -> AuthorityRenewalCheckpoint
    func currentJournal() async throws -> Data?
    func pendingArtifact() async throws -> Data?
    /// Retain exactly these bytes, or succeed if identical bytes are already staged.
    /// Never overwrite a conflicting or incomplete artifact.
    func stageArtifact(_ bytes: Data) async throws
    /// Atomically change the protected checkpoint only if it still matches expected.
    func begin(expected: AuthorityRenewalCheckpoint, pending: AuthorityRenewalCheckpoint) async throws
    func installJournal(_ bytes: Data) async throws
    func finalize(expected: AuthorityRenewalCheckpoint, digest: Data) async throws
}

/// Isolated coordinator; no production storage adapter is connected.
actor AuthorityRenewalJournalRecoveryCoordinator {
    enum Failure: Error, Equatable { case busy, inconsistentDecision }
    private let storage: any AuthorityRenewalRecoveryStorage
    private let networkID: NetworkID
    private let environment: String
    private let authorityPublicKey: Data
    private var busy = false

    init(storage: any AuthorityRenewalRecoveryStorage, networkID: NetworkID,
         environment: String, authorityPublicKey: Data) {
        self.storage = storage
        self.networkID = networkID
        self.environment = environment
        self.authorityPublicKey = authorityPublicKey
    }

    /// Stage before committing pending state. On an ambiguous failure after
    /// begin, callers must inspect/recover the checkpoint before retrying.
    func begin(proposed: Data) async throws {
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        let checkpoint = try await storage.checkpoint()
        let current = try await storage.currentJournal()
        try Task.checkCancellation()
        let pending = try AuthorityRenewalJournalRecovery.prepare(checkpoint: checkpoint, current: current,
            proposed: proposed, networkID: networkID, environment: environment, authorityPublicKey: authorityPublicKey)
        try await storage.stageArtifact(proposed)
        try Task.checkCancellation()
        try await storage.begin(expected: checkpoint, pending: pending)
        try Task.checkCancellation()
    }

    /// Performs at most one durable transition; callers retry until ready.
    /// Cancellation or another error can be reported after storage committed,
    /// so callers must inspect the checkpoint instead of assuming no change.
    func resume() async throws -> Bool {
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        let checkpoint = try await storage.checkpoint()
        let current = try await storage.currentJournal()
        let pending = try await storage.pendingArtifact()
        try Task.checkCancellation()
        let decision = try AuthorityRenewalJournalRecovery.decide(checkpoint: checkpoint, current: current,
            pending: pending, networkID: networkID, environment: environment, authorityPublicKey: authorityPublicKey)
        switch decision {
        case .ready:
            return true
        case .install(let bytes):
            try await storage.installJournal(bytes)
            try Task.checkCancellation()
            return false
        case .finalize:
            guard case .pending(_, let digest) = checkpoint else { throw Failure.inconsistentDecision }
            try await storage.finalize(expected: checkpoint, digest: digest)
            try Task.checkCancellation()
            return false
        }
    }
}
