import Foundation

/// A registry read can overlap a short, process-local bootstrap reservation.
/// Retry only that conflict; retain all other errors and cancellation.
@MainActor
func retryProfileRegistryRead<Value>(
    attempts: Int = 11,
    delay: Duration = .milliseconds(100),
    operation: () async throws -> Value
) async throws -> Value {
    precondition(attempts > 0)
    for attempt in 0..<attempts {
        try Task.checkCancellation()
        do {
            return try await operation()
        } catch RuntimeOwnershipError.alreadyReserved where attempt + 1 < attempts {
            try await Task.sleep(for: delay)
        }
    }
    throw RuntimeOwnershipError.alreadyReserved
}
