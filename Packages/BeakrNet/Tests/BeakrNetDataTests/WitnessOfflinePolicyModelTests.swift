import Foundation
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
}
