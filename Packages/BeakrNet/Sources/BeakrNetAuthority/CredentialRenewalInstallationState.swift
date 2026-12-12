import Foundation
import BeakrNetCore

/// Classifies an interrupted installation against its retained baseline and
/// verified target. This does not authenticate either state or authorize writes.
enum CredentialRenewalInstallationState {
    enum Outcome: Equatable { case resume, complete }
    enum Step: Equatable { case installMembership, installRevocations, installCredential, complete }
    enum Failure: Error, Equatable { case invalidTransition, unexpectedStoredValue }

    /// Revalidate the signed target at the time recovery is considered; a
    /// caller must still recheck it at the actual storage commit boundary.
    static func verifyAndClassify(response: CredentialRenewalResponse, request: CredentialRenewalRequest,
                                  currentCredential: NodeCredential, current: CredentialRenewalPublishedTrust,
                                  previous: CredentialRenewalPublishedTrust, target: CredentialRenewalPublishedTrust,
                                  authorityPublicKey: Data, now: Date) throws -> Outcome {
        let replacement = try CredentialRenewalInstallationVerifier.verify(response: response, request: request,
            membership: target.membership, revocations: target.revocations,
            previousMembership: previous.membership, previousRevocations: previous.revocations,
            trustedAuthorityPublicKey: authorityPublicKey, now: now)
        return try classify(currentCredential: currentCredential, current: current,
                            previousCredential: request.credential, previous: previous,
                            replacement: replacement, target: target)
    }

    /// Plans a single step only. The owner must enforce exclusive access and
    /// revalidate fresh authorization and the current baseline at commit.
    static func nextStep(response: CredentialRenewalResponse, request: CredentialRenewalRequest,
                         currentCredential: NodeCredential, current: CredentialRenewalPublishedTrust,
                         previous: CredentialRenewalPublishedTrust, target: CredentialRenewalPublishedTrust,
                         authorityPublicKey: Data, now: Date) throws -> Step {
        let outcome = try verifyAndClassify(response: response, request: request,
            currentCredential: currentCredential, current: current, previous: previous,
            target: target, authorityPublicKey: authorityPublicKey, now: now)
        if outcome == .complete { return .complete }
        if current.membership != target.membership { return .installMembership }
        if current.revocations != target.revocations { return .installRevocations }
        return .installCredential
    }

    static func classify(currentCredential: NodeCredential, current: CredentialRenewalPublishedTrust,
                         previousCredential: NodeCredential, previous: CredentialRenewalPublishedTrust,
                         replacement: NodeCredential, target: CredentialRenewalPublishedTrust) throws -> Outcome {
        guard previousCredential != replacement,
              previousCredential.claims.nodeID == replacement.claims.nodeID,
              previousCredential.claims.networkID == replacement.claims.networkID else {
            throw Failure.invalidTransition
        }
        guard currentCredential == previousCredential || currentCredential == replacement,
              current.membership == previous.membership || current.membership == target.membership,
              current.revocations == previous.revocations || current.revocations == target.revocations else {
            throw Failure.unexpectedStoredValue
        }
        return currentCredential == replacement && current == target ? .complete : .resume
    }
}
