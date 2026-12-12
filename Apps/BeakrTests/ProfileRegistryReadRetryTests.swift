import Testing
@testable import Beakr

@MainActor
struct ProfileRegistryReadRetryTests {
    @Test("A transient reservation conflict is retried")
    func transientConflict() async throws {
        var calls = 0
        let value = try await retryProfileRegistryRead(attempts: 3, delay: .zero) {
            calls += 1
            if calls < 3 { throw RuntimeOwnershipError.alreadyReserved }
            return 42
        }
        #expect(value == 42)
        #expect(calls == 3)
    }

    @Test("Other failures are not retried")
    func unrelatedFailure() async {
        var calls = 0
        await #expect(throws: RuntimeOwnershipError.invalidApplicationRoot) {
            try await retryProfileRegistryRead(attempts: 3, delay: .zero) {
                calls += 1
                throw RuntimeOwnershipError.invalidApplicationRoot
            } as Int
        }
        #expect(calls == 1)
    }

    @Test("A persistent reservation conflict remains an error")
    func persistentConflict() async {
        var calls = 0
        await #expect(throws: RuntimeOwnershipError.alreadyReserved) {
            try await retryProfileRegistryRead(attempts: 3, delay: .zero) {
                calls += 1
                throw RuntimeOwnershipError.alreadyReserved
            } as Int
        }
        #expect(calls == 3)
    }
}
