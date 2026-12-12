import Foundation
import BeakrNetCore

struct CredentialRenewalStoredState: Equatable, Sendable {
    let credential: NodeCredential
    let trust: CredentialRenewalPublishedTrust
}

/// A production adapter must hold exclusive ownership, compare the complete
/// expected state, and revalidate authorization at the actual write boundary.
/// The validation callback must run in the calling task immediately before the
/// write, not in a detached task; cancellation after a write can be ambiguous.
/// The callback alone cannot make cancellation atomic with a write or exclude
/// changes by nonparticipating writers. A failed call may already have committed.
protocol CredentialRenewalStepStorage: Sendable {
    func read() async throws -> CredentialRenewalStoredState
    func apply(_ step: CredentialRenewalInstallationState.Step, expected: CredentialRenewalStoredState,
               replacement: NodeCredential, target: CredentialRenewalPublishedTrust,
               validateAtCommit: @Sendable (CredentialRenewalStoredState) throws -> Void) async throws
}

/// Unconnected admission prototype. The pending-state reader must examine
/// durable state while this same lease is held and throw if it cannot decide.
enum CredentialTrustOrdinaryAccess {
    enum Failure: Error, Equatable { case recoveryRequired }

    static func perform<T: Sendable>(lockRoot: URL, profileID: NetworkProfileID,
                                     hasPendingRenewal: @Sendable () async throws -> Bool,
                                     operation: @Sendable () async throws -> T) async throws -> T {
        try await CredentialTrustMutationLease.withAsyncLease(lockRoot: lockRoot, profileID: profileID) {
            guard try await !hasPendingRenewal() else { throw Failure.recoveryRequired }
            try Task.checkCancellation()
            return try await operation()
        }
    }
}

/// Internal prototype. Its storage contract is not implemented by the app.
actor CredentialRenewalInstallationCoordinator {
    enum Failure: Error, Equatable { case busy, stateChanged }
    private let storage: any CredentialRenewalStepStorage
    private var busy = false

    init(storage: any CredentialRenewalStepStorage) { self.storage = storage }

    /// Executes at most one step and returns true only when already complete.
    func resume(response: CredentialRenewalResponse, request: CredentialRenewalRequest,
                previous: CredentialRenewalPublishedTrust, target: CredentialRenewalPublishedTrust,
                authorityPublicKey: Data, now: @Sendable () -> Date) async throws -> Bool {
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        let current = try await storage.read()
        try Task.checkCancellation()
        let step = try CredentialRenewalInstallationState.nextStep(response: response, request: request,
            currentCredential: current.credential, current: current.trust, previous: previous,
            target: target, authorityPublicKey: authorityPublicKey, now: now())
        guard step != .complete else { return true }
        try await storage.apply(step, expected: current, replacement: response.replacement, target: target) { latest in
            try Task.checkCancellation()
            guard latest == current else { throw Failure.stateChanged }
            let verifiedStep = try CredentialRenewalInstallationState.nextStep(response: response, request: request,
                currentCredential: latest.credential, current: latest.trust, previous: previous,
                target: target, authorityPublicKey: authorityPublicKey, now: now())
            guard verifiedStep == step else { throw Failure.stateChanged }
        }
        try Task.checkCancellation()
        return false
    }
}

/// Bridges the recovery flow to step storage. The adapter remains internal and
/// must only be used with storage that satisfies the commit-time contract.
struct CredentialRenewalStepInstaller: CredentialRenewalInstalling {
    enum Failure: Error { case inconsistentReplacement, incomplete }
    let storage: any CredentialRenewalStepStorage

    func currentTrust() async throws -> CredentialRenewalPublishedTrust { try await storage.read().trust }

    func install(_ credential: NodeCredential, trust: CredentialRenewalPublishedTrust,
                 replacing baseline: CredentialRenewalPublishedTrust, request: CredentialRenewalRequest,
                 response: CredentialRenewalResponse, authorityPublicKey: Data,
                 now: @Sendable () -> Date) async throws {
        guard credential == response.replacement else { throw Failure.inconsistentReplacement }
        let coordinator = CredentialRenewalInstallationCoordinator(storage: storage)
        for _ in 0..<4 {
            try Task.checkCancellation()
            if try await coordinator.resume(response: response, request: request, previous: baseline,
                target: trust, authorityPublicKey: authorityPublicKey, now: now) { return }
        }
        throw Failure.incomplete
    }
}
