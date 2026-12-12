import Foundation
import BeakrNetCore
import BeakrNetHost

private final class ActivationHandoffReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var handedOff = false

    func record() { lock.withLock { handedOff = true } }
    var wasHandedOff: Bool { lock.withLock { handedOff } }
}

/// Executes one explicitly authorized, process-local peer activation. Create a
/// fresh value for each attempt; copies share a single claim and startup identity.
/// The caller must serialize selected-profile and configuration changes for the
/// whole operation, and must not release the profile reservation itself.
@MainActor
struct SelectedProfileChannelActivation {
    enum Grant {
        case initial(@Sendable (LogicalChannelStoreWriter.DrainResult) async -> Void)
        case renew
    }

    enum Failure: Error {
        case missingAttachment
        case selectionChanged
        case attemptAlreadyUsed
        case provisionChangedDuringCleanup
        /// Activation stopped the LAN runtime but did not acquire a reservation.
        /// Ordinary messaging requires an explicit, selection-checked recovery.
        case stoppedBeforeReservation(cause: any Error)
        /// A false uncertainty flag means the attempted withdrawal outcome was
        /// reported, not necessarily that it succeeded; inspect cleanupFailures.
        case failed(cause: any Error, cleanupFailures: [any Error], preparationCleanupUncertain: Bool)
    }

    let manager: ApplicationLANRuntimeManager
    let runtime: ApplicationProfileRuntime
    let configuration: DevelopmentAuthorityConfiguration
    let displayName: String
    let peer: NodeID
    let isCurrent: @MainActor () -> Bool
    // Fixture observation only; production callers must not release this token.
    var didReserve: (@Sendable (ProfileLANOwnership.ActivationReservation) -> Void)? = nil
    let attempt = SelectedProfileActivationAttempt()

    /// A successful return means LAN startup completed locally. It is neither
    /// evidence of channel capability nor a remote delivery acknowledgement.
    func activate(grant: Grant) async throws -> LogicalChannelRouteProvision {
        guard attempt.claim() else { throw Failure.attemptAlreadyUsed }
        guard let ownership = runtime.lanOwnership,
              let attachment = runtime.channelStoreAttachment else { throw Failure.missingAttachment }
        try checkCurrent()
        await manager.stop()
        let reservation: ProfileLANOwnership.ActivationReservation
        do {
            try checkCurrent()
            reservation = try await ownership.reserveActivation()
            didReserve?(reservation)
        } catch {
            throw Failure.stoppedBeforeReservation(cause: error)
        }
        var provision: LogicalChannelRouteProvision?
        var preparationAttempted = false
        var startupAttempted = false
        let handoff = ActivationHandoffReceipt()
        do {
            try checkCurrent()
            preparationAttempted = true
            switch grant {
            case .initial(let drainResult):
                provision = try await manager.prepareReservedLogicalChannelProvision(
                    peer: peer, profileRuntime: runtime, reservation: reservation,
                    reportCleanup: true, drainResult: drainResult
                )
            case .renew:
                provision = try await manager.renewReservedLogicalChannelProvision(
                    peer: peer, profileRuntime: runtime, reservation: reservation, reportCleanup: true
                )
            }
            try checkCurrent()
            startupAttempted = true
            try await manager.start(configuration: configuration, runtime: runtime,
                                    displayName: displayName, activationReservation: reservation,
                                    startupOwner: attempt.startupOwner,
                                    onReservationHandoff: { handoff.record() })
            try checkCurrent()
            guard let provision else { throw Failure.missingAttachment }
            return provision
        } catch {
            var cleanupFailures: [any Error] = []
            if startupAttempted { await manager.stop(ifStartupOwner: attempt.startupOwner) }
            if let provision {
                do {
                    if try await !manager.withdrawLogicalChannelProvision(provision, peer: peer, attachment: attachment) {
                        cleanupFailures.append(Failure.provisionChangedDuringCleanup)
                    }
                } catch {
                    cleanupFailures.append(error)
                }
            }
            do {
                try await ownership.releaseActivation(reservation)
            } catch ProfileLANOwnershipError.invalidActivationReservation where handoff.wasHandedOff {
                // The manager consumed the reservation; it owns the LAN lease.
            } catch {
                cleanupFailures.append(error)
            }
            if let preparationFailure = error as? ApplicationChannelPreparationFailure {
                if let withdrawalFailure = preparationFailure.withdrawalFailure {
                    cleanupFailures.append(withdrawalFailure)
                }
                throw Failure.failed(cause: preparationFailure.cause, cleanupFailures: cleanupFailures,
                                     preparationCleanupUncertain: false)
            }
            // A failure within provision creation itself may have occurred
            // before the manager obtained a provision to withdraw.
            throw Failure.failed(cause: error, cleanupFailures: cleanupFailures,
                                 preparationCleanupUncertain: preparationAttempted && provision == nil)
        }
    }

    /// Undo a completed local start if its caller cannot finish publishing it.
    /// A replacement runtime or grant is never stopped or withdrawn here.
    func abandon(_ provision: LogicalChannelRouteProvision, cause: any Error) async -> Failure {
        await manager.stop(ifStartupOwner: attempt.startupOwner)
        var failures: [any Error] = []
        if let attachment = runtime.channelStoreAttachment {
            do {
                if try await !manager.withdrawLogicalChannelProvision(provision, peer: peer, attachment: attachment) {
                    failures.append(Failure.provisionChangedDuringCleanup)
                }
            } catch { failures.append(error) }
        } else {
            failures.append(Failure.missingAttachment)
        }
        return .failed(cause: cause, cleanupFailures: failures, preparationCleanupUncertain: false)
    }

    /// Explicitly retry ordinary messaging after failed activation cleanup.
    /// A configured channel provision makes this fail rather than silently
    /// reusing or clearing a grant belonging to another operation.
    func recoverOrdinaryMessaging() async throws {
        try checkCurrent()
        let startupOwner = UUID()
        try await manager.startOrdinaryMessaging(
            configuration: configuration, runtime: runtime, displayName: displayName, startupOwner: startupOwner
        )
        do {
            try checkCurrent()
        } catch {
            await manager.stop(ifStartupOwner: startupOwner)
            throw error
        }
    }

    private func checkCurrent() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw Failure.selectionChanged }
    }
}

@MainActor
final class SelectedProfileActivationAttempt {
    let startupOwner = UUID()
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

/// Runs the concrete activation under lifecycle admission. The caller remains
/// responsible for selecting the profile and supplying its currentness check.
@MainActor
struct ManagedSelectedProfileChannelActivation {
    enum Failure: Error { case missingResult }

    let tasks: SelectedProfileActivationTaskCoordinator
    let operation: SelectedProfileChannelActivation

    func activate(
        request: SelectedProfileActivationAdmission.Request,
        grant: SelectedProfileChannelActivation.Grant
    ) async throws -> LogicalChannelRouteProvision {
        var result: Result<LogicalChannelRouteProvision, any Error>?
        try await tasks.run(request: request) {
            do {
                result = .success(try await operation.activate(grant: grant))
            } catch {
                result = .failure(error)
            }
        }
        guard let result else { throw Failure.missingResult }
        return try result.get()
    }
}
