import Foundation
import CryptoKit
import Testing

// A policy illustration only: callers supply already-verified evidence.
private enum FixtureEvidence { case lastKnownValid, recentlyCheckedValid, revoked, conflict }
private enum FixturePolicy { case lastKnown, requireRecentCheck }
private enum FixtureDecision: Equatable { case allow, hold, reject }

private func fixtureForwardingDecision(_ evidence: FixtureEvidence, policy: FixturePolicy) -> FixtureDecision {
    switch evidence {
    case .revoked, .conflict: return .reject
    case .recentlyCheckedValid: return .allow
    case .lastKnownValid: return policy == .lastKnown ? .allow : .hold
    }
}

private func fixtureReady(assignmentMatches: Bool, accepted: Bool, handoffComplete: Bool,
                          evidence: FixtureEvidence, policy: FixturePolicy) -> Bool {
    assignmentMatches && accepted && handoffComplete &&
        fixtureForwardingDecision(evidence, policy: policy) == .allow
}

@Suite("Disposable offline witness policy model")
struct WitnessOfflinePolicyModelTests {
    @Test("Offline forwarding follows the configured evidence policy")
    func forwarding() {
        #expect(fixtureForwardingDecision(.lastKnownValid, policy: .lastKnown) == .allow)
        #expect(fixtureForwardingDecision(.lastKnownValid, policy: .requireRecentCheck) == .hold)
        #expect(fixtureForwardingDecision(.recentlyCheckedValid, policy: .requireRecentCheck) == .allow)
        for policy in [FixturePolicy.lastKnown, .requireRecentCheck] {
            #expect(fixtureForwardingDecision(.revoked, policy: policy) == .reject)
            #expect(fixtureForwardingDecision(.conflict, policy: policy) == .reject)
        }
    }

    @Test("New assignment needs acceptance and handoff scoped to that assignment")
    func assignmentReadiness() {
        #expect(!fixtureReady(assignmentMatches: false, accepted: true, handoffComplete: true,
                              evidence: .lastKnownValid, policy: .lastKnown))
        #expect(!fixtureReady(assignmentMatches: true, accepted: false, handoffComplete: true,
                              evidence: .lastKnownValid, policy: .lastKnown))
        #expect(!fixtureReady(assignmentMatches: true, accepted: true, handoffComplete: false,
                              evidence: .lastKnownValid, policy: .lastKnown))
        #expect(fixtureReady(assignmentMatches: true, accepted: true, handoffComplete: true,
                             evidence: .lastKnownValid, policy: .lastKnown))
        #expect(!fixtureReady(assignmentMatches: true, accepted: true, handoffComplete: true,
                              evidence: .revoked, policy: .lastKnown))
        #expect(!fixtureReady(assignmentMatches: true, accepted: true, handoffComplete: true,
                              evidence: .lastKnownValid, policy: .requireRecentCheck))
    }

    @Test("Only a matching authenticated revocation closes the modeled obligation")
    func rejectedDelivery() throws {
        struct Revocation: Codable { let network: UUID; let assignment: UUID }
        struct SignedRevocation { let bytes: Data; let signature: Data }
        struct Rejection { let network: UUID; let assignment: UUID; let object: UUID; let recipient: UUID; let proof: SignedRevocation }
        enum Obligation: Equatable { case outstanding, closedByRevocation }
        let authority = Curve25519.Signing.PrivateKey()
        let network = UUID(), assignment = UUID(), object = UUID(), recipient = UUID()
        let encoder = JSONEncoder()
        func proof(_ record: Revocation, signer: Curve25519.Signing.PrivateKey) throws -> SignedRevocation {
            let bytes = try encoder.encode(record)
            return SignedRevocation(bytes: bytes, signature: try signer.signature(for: bytes))
        }
        let validProof = try proof(Revocation(network: network, assignment: assignment), signer: authority)
        let valid = Rejection(network: network, assignment: assignment, object: object, recipient: recipient, proof: validProof)
        func apply(_ rejection: Rejection, to obligation: inout Obligation) throws {
            guard obligation == .outstanding, rejection.network == network, rejection.assignment == assignment,
                  rejection.object == object, rejection.recipient == recipient,
                  authority.publicKey.isValidSignature(rejection.proof.signature, for: rejection.proof.bytes) else { return }
            let record = try JSONDecoder().decode(Revocation.self, from: rejection.proof.bytes)
            guard record.network == network, record.assignment == assignment else { return }
            obligation = .closedByRevocation
        }
        var obligation = Obligation.outstanding
        let forgedProof = try proof(Revocation(network: network, assignment: assignment), signer: Curve25519.Signing.PrivateKey())
        try apply(Rejection(network: network, assignment: assignment, object: object, recipient: recipient, proof: forgedProof), to: &obligation)
        #expect(obligation == .outstanding)
        try apply(Rejection(network: network, assignment: UUID(), object: object, recipient: recipient, proof: validProof), to: &obligation)
        #expect(obligation == .outstanding)
        try apply(Rejection(network: network, assignment: assignment, object: UUID(), recipient: recipient, proof: validProof), to: &obligation)
        #expect(obligation == .outstanding)
        try apply(valid, to: &obligation)
        #expect(obligation == .closedByRevocation)
        try apply(valid, to: &obligation)
        #expect(obligation == .closedByRevocation)
    }

}
