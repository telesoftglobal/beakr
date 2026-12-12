import Testing
@testable import Beakr

@MainActor
struct SelectedProfileActivationAdmissionTests {
    @Test("Mutation invalidates a queued activation without waiting for it")
    func queuedActivationBecomesStale() throws {
        let admission = SelectedProfileActivationAdmission()
        let queued = admission.makeRequest()
        let mutation = try admission.beginMutation()
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(queued)
        }
        try admission.endMutation(mutation)
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(queued)
        }
        let activation = try admission.beginActivation(admission.makeRequest())
        try admission.endActivation(activation)
    }

    @Test("Nested mutation retains admission until its own cleanup")
    func nestedMutationRetainsAdmission() throws {
        let admission = SelectedProfileActivationAdmission()
        let parent = try admission.beginMutation()
        let child = try admission.beginNestedMutation(parent)
        try admission.endMutation(parent)
        let request = admission.makeRequest()
        #expect(throws: SelectedProfileActivationAdmission.Failure.busy) {
            try admission.beginActivation(request)
        }
        try admission.endMutation(child)
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(request)
        }
        let fresh = admission.makeRequest()
        let activation = try admission.beginActivation(fresh)
        #expect(throws: SelectedProfileActivationAdmission.Failure.busy) {
            try admission.beginMutation()
        }
        let duringActivation = admission.makeRequest()
        try admission.endActivation(activation)
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(duringActivation)
        }
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(fresh)
        }
    }

    @Test("Stale and foreign leases cannot release another operation")
    func invalidLeasesFailClosed() throws {
        let admission = SelectedProfileActivationAdmission()
        let other = SelectedProfileActivationAdmission()
        let foreign = try other.beginMutation()
        #expect(throws: SelectedProfileActivationAdmission.Failure.invalidLease) {
            try admission.beginNestedMutation(foreign)
        }
        #expect(throws: SelectedProfileActivationAdmission.Failure.invalidLease) {
            try admission.endMutation(foreign)
        }
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(other.makeRequest())
        }
        let request = admission.makeRequest()
        admission.invalidateRequests()
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try admission.beginActivation(request)
        }
        try other.endMutation(foreign)
        #expect(throws: SelectedProfileActivationAdmission.Failure.invalidLease) {
            try other.endMutation(foreign)
        }
    }
}
