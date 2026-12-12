import Foundation

/// Process-local admission for a selected-profile channel activation. Lifecycle
/// callers must hold their mutation leases until all nested work has drained.
@MainActor
final class SelectedProfileActivationAdmission {
    enum Failure: Error, Equatable {
        case busy
        case staleRequest
        case invalidLease
    }

    struct Request: Hashable {
        fileprivate let owner: UUID
        fileprivate let generation: UUID
    }

    struct MutationLease: Hashable {
        fileprivate let owner: UUID
        fileprivate let id: UUID
    }

    struct ActivationLease: Hashable {
        fileprivate let owner: UUID
        fileprivate let id: UUID
    }

    private let owner = UUID()
    private var generation = UUID()
    private var mutations: Set<MutationLease> = []
    private var activation: ActivationLease?

    /// A request can be captured before entering the runtime transition queue.
    /// Mutations and explicit invalidation make it stale without waiting for it.
    func makeRequest() -> Request {
        Request(owner: owner, generation: generation)
    }

    func invalidateRequests() {
        generation = UUID()
    }

    func beginMutation() throws -> MutationLease {
        guard activation == nil else { throw Failure.busy }
        invalidateRequests()
        let lease = MutationLease(owner: owner, id: UUID())
        mutations.insert(lease)
        return lease
    }

    /// Reserves a mutation while a managed activation is being cancelled. The
    /// caller must drain that activation before performing lifecycle side effects.
    fileprivate func reserveMutationForDrain() -> MutationLease {
        invalidateRequests()
        let lease = MutationLease(owner: owner, id: UUID())
        mutations.insert(lease)
        return lease
    }

    /// Nested work has a separate lease, so releasing its parent cannot admit
    /// activation before the nested operation has finished.
    func beginNestedMutation(_ parent: MutationLease) throws -> MutationLease {
        guard parent.owner == owner, mutations.contains(parent) else { throw Failure.invalidLease }
        let lease = MutationLease(owner: owner, id: UUID())
        mutations.insert(lease)
        return lease
    }

    func endMutation(_ lease: MutationLease) throws {
        guard lease.owner == owner, mutations.remove(lease) != nil else { throw Failure.invalidLease }
        // A request captured while mutation was suspended did not observe a
        // stable lifecycle state, even after that mutation has completed.
        invalidateRequests()
    }

    fileprivate func isOnlyMutation(_ lease: MutationLease) -> Bool {
        lease.owner == owner && mutations.count == 1 && mutations.contains(lease) && activation == nil
    }

    func beginActivation(_ request: Request) throws -> ActivationLease {
        guard request.owner == owner, request.generation == generation else { throw Failure.staleRequest }
        guard mutations.isEmpty, activation == nil else { throw Failure.busy }
        // A request is single-use, including after its activation ends.
        invalidateRequests()
        let lease = ActivationLease(owner: owner, id: UUID())
        activation = lease
        return lease
    }

    func endActivation(_ lease: ActivationLease) throws {
        guard lease.owner == owner, activation == lease else { throw Failure.invalidLease }
        activation = nil
        invalidateRequests()
    }
}

/// Owns only the activation task admitted by this instance. An activation must
/// finish its own resource cleanup before its operation returns.
@MainActor
final class SelectedProfileActivationTaskCoordinator {
    enum Failure: Error, Equatable {
        case reentrantMutation, activationInsideRuntimeTransition, runtimeTransitionWouldWaitForActivation, shutdown
    }

    @TaskLocal private static var activationOwner: UUID?
    @TaskLocal private static var deferredMutationOwner: UUID?
    @TaskLocal private static var runtimeTransitionOwner: UUID?

    let admission: SelectedProfileActivationAdmission
    private var activeTask: Task<Void, Never>?
    private var isShutdown = false
    private var activeActivationContext: UUID?
    private var runtimeTransitionContexts: [UUID: Task<Void, Never>] = [:]
    private var deferredRevocation: (@MainActor () async -> Void)?
    private var deferredRevocationLease: SelectedProfileActivationAdmission.MutationLease?
    private var deferredContext: UUID?

    init(admission: SelectedProfileActivationAdmission? = nil) {
        self.admission = admission ?? SelectedProfileActivationAdmission()
    }

    func withRuntimeTransition(_ operation: () async -> Void) async {
        let context = UUID()
        let completion = AsyncStream<Void>.makeStream()
        runtimeTransitionContexts[context] = Task { for await _ in completion.stream {} }
        defer {
            completion.continuation.finish()
            runtimeTransitionContexts.removeValue(forKey: context)
        }
        await Self.$runtimeTransitionOwner.withValue(context) { await operation() }
    }

    private var isInsideRuntimeTransition: Bool {
        guard let context = Self.runtimeTransitionOwner else { return false }
        return runtimeTransitionContexts[context] != nil
    }

    var isExecutingRuntimeTransition: Bool { isInsideRuntimeTransition }
    var currentRuntimeTransitionCompletion: Task<Void, Never>? {
        guard let context = Self.runtimeTransitionOwner else { return nil }
        return runtimeTransitionContexts[context]
    }
    var isExecutingManagedActivation: Bool {
        guard let context = activeActivationContext else { return false }
        return Self.activationOwner == context
    }

    var currentActivationCompletion: Task<Void, Never>? { activeTask }

    func run(
        request: SelectedProfileActivationAdmission.Request,
        operation: @escaping @MainActor () async -> Void
    ) async throws {
        guard !isShutdown else { throw Failure.shutdown }
        try Task.checkCancellation()
        let lease = try admission.beginActivation(request)
        if isInsideRuntimeTransition {
            try admission.endActivation(lease)
            throw Failure.activationInsideRuntimeTransition
        }
        let context = UUID()
        activeActivationContext = context
        let task = Task { @MainActor in
            await Self.$activationOwner.withValue(context) {
                await operation()
            }
            // The operation must have finished withdrawal, provision cleanup,
            // and ownership release before it returns here.
            try? self.admission.endActivation(lease)
            while let deferred = self.deferredRevocation,
                  let mutation = self.deferredRevocationLease {
                self.deferredRevocation = nil
                self.deferredRevocationLease = nil
                // Revocation must not inherit the cancelled activation task.
                let context = UUID()
                self.deferredContext = context
                let action = Task.detached { @MainActor in
                    await Self.$deferredMutationOwner.withValue(context) {
                        await deferred()
                    }
                }
                await action.value
                self.deferredContext = nil
                try? self.admission.endMutation(mutation)
            }
            self.activeActivationContext = nil
            self.activeTask = nil
        }
        activeTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Marks mutation pending before cancellation, so no new activation can enter
    /// while the running activation drains. A queued activation has no task here;
    /// invalidating its request avoids waiting behind its own predecessor.
    func beginMutation() async throws -> SelectedProfileActivationAdmission.MutationLease {
        guard !isShutdown else { throw Failure.shutdown }
        guard activeActivationContext == nil || Self.activationOwner != activeActivationContext else {
            throw Failure.reentrantMutation
        }
        if let deferredContext, Self.deferredMutationOwner == deferredContext {
            return try admission.beginMutation()
        }
        guard let task = activeTask else { return try admission.beginMutation() }
        let lease = admission.reserveMutationForDrain()
        task.cancel()
        await task.value
        if isShutdown {
            try admission.endMutation(lease)
            throw Failure.shutdown
        }
        return lease
    }

    /// Seal only when the shutdown lease is the sole admitted mutation. This
    /// check and the seal occur without suspension on the main actor.
    func sealForShutdown(_ lease: SelectedProfileActivationAdmission.MutationLease) -> Bool {
        guard !isShutdown, admission.isOnlyMutation(lease) else { return false }
        isShutdown = true
        return true
    }

    /// A queued LAN restart must not wait for an activation whose cleanup may
    /// need that same queue. Its caller can abandon the restart and retry later.
    func beginRuntimeRestartMutation() async throws -> SelectedProfileActivationAdmission.MutationLease {
        guard !isShutdown else { throw Failure.shutdown }
        if isInsideRuntimeTransition, let task = activeTask {
            admission.invalidateRequests()
            task.cancel()
            throw Failure.runtimeTransitionWouldWaitForActivation
        }
        return try await beginMutation()
    }

    /// A lifecycle request made by the activation cannot drain itself. Cancel
    /// it so its operation can unwind. This does not perform the lifecycle
    /// action, which requires a separate handoff after cleanup.
    func cancelActivationIfReentrant() -> Bool {
        guard let context = activeActivationContext, Self.activationOwner == context,
              let task = activeTask else { return false }
        task.cancel()
        return true
    }

    /// Neither the activation nor a runtime transition can wait for activation
    /// cleanup that may need that transition. Hold admission and defer removal
    /// until the activation operation has returned from its cleanup.
    func deferRevocationIfReentrant(_ action: @escaping @MainActor () async -> Void) -> Bool {
        let isCurrentActivation = activeActivationContext != nil && Self.activationOwner == activeActivationContext
        guard (isCurrentActivation || isInsideRuntimeTransition),
              let task = activeTask else { return false }
        if deferredRevocation == nil {
            deferredRevocationLease = admission.reserveMutationForDrain()
            deferredRevocation = action
        }
        task.cancel()
        return true
    }

    func endMutation(_ lease: SelectedProfileActivationAdmission.MutationLease) throws {
        try admission.endMutation(lease)
    }
}
