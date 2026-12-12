import Foundation
import BeakrNetCore
import BeakrNetData

public struct HostDeliveryContext: Equatable, Sendable {
    public let networkID: NetworkID
    public let sessionID: SessionID
    public let sourceNodeID: NodeID
    public let sequenceNumber: UInt64

    public init(networkID: NetworkID, sessionID: SessionID, sourceNodeID: NodeID, sequenceNumber: UInt64) {
        self.networkID = networkID
        self.sessionID = sessionID
        self.sourceNodeID = sourceNodeID
        self.sequenceNumber = sequenceNumber
    }
}

public enum HostDeliveryAttempt: Equatable, Sendable {
    case submitted
    case routeUnavailable
}

public struct HostSendOutcome: Sendable {
    public let envelope: BeakrNetEnvelope
    public let submission: HostDeliveryAttempt
}

public enum HostCancellationError: Error, Equatable, Sendable {
    case admissionCapacity
    case cancellationInProgress
    case duplicateCorrelation
    case cancelled
    case alreadyDelivered
    case unresolved
}

/// Bounded process-local uncertainty shared by services using the same Data actor.
public final class HostCancellationUncertainty: @unchecked Sendable {
    private let lock = NSLock()
    private let dataState: PersistentDataState
    private let maximumEntries: Int
    private var messages: Set<MessageID> = []
    private var correlations: Set<DataCorrelationID> = []
    private var overflow = false

    public init(dataState: PersistentDataState, maximumEntries: Int = 8_192) {
        precondition(maximumEntries > 0)
        self.dataState = dataState
        self.maximumEntries = maximumEntries
    }

    fileprivate func matches(_ state: PersistentDataState) -> Bool { dataState === state }
    fileprivate func blocks(correlation: DataCorrelationID) -> Bool {
        lock.withLock { overflow || correlations.contains(correlation) }
    }
    fileprivate func blocks(message: MessageID, correlation: DataCorrelationID?) -> Bool {
        lock.withLock { overflow || messages.contains(message) || correlation.map { correlations.contains($0) } == true }
    }
    fileprivate var isOverflow: Bool { lock.withLock { overflow } }
    fileprivate func retain(message: MessageID?, correlation: DataCorrelationID) -> Bool {
        lock.withLock {
            guard (correlations.contains(correlation) || correlations.count < maximumEntries),
                  ((message.map { messages.contains($0) } ?? true) || messages.count < maximumEntries) else {
                overflow = true
                return false
            }
            correlations.insert(correlation)
            if let message { messages.insert(message) }
            return true
        }
    }
}

/// Persists a stable Data envelope before attempting delivery. A missing route is a normal
/// offline state: the unchanged envelope remains authoritative in `PersistentDataState`.
public actor PersistentHostMessagingService: HostMessagingService {
    public typealias ContextProvider = @Sendable (NodeID) async throws -> HostDeliveryContext
    public typealias Submit = @Sendable (BeakrNetEnvelope) async throws -> HostDeliveryAttempt
    public typealias AdmittedSubmit = @Sendable (BeakrNetEnvelope, DeliveryAttemptAdmission) async throws -> HostDeliveryAttempt
    public typealias Clock = @Sendable () -> Date

    private let state: PersistentDataState
    private let contextProvider: ContextProvider
    private let submit: Submit
    private let admittedSubmit: AdmittedSubmit?
    private let cancelSession: @Sendable (BeakrNetEnvelope) async -> Void
    private let clock: Clock
    private let messageLifetime: TimeInterval
    private let codec: DataCodec
    private let beforeInitialSubmission: @Sendable () async -> Void
    private let beforeCancellationRemoval: @Sendable (BeakrNetEnvelope) async -> Void
    private let onCancellationDrain: @Sendable () -> Void
    private let uncertainty: HostCancellationUncertainty
    private let uncertaintyBound: Bool
    private var retryAdmissionOpen = true
    private let sendAdmission = DataEnqueueAdmission()
    private var attemptAdmissions: [MessageID: DeliveryAttemptAdmission] = [:]
    private var activeOperations = 0
    private var cancelling: Set<MessageID> = []
    private var cancellationAdmissionOpen = true
    private var activeCancellations = 0
    private var cancellationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private final class PendingSend {
        let enqueueAdmission = DataEnqueueAdmission(closedError: .messageCancelled)
        let attemptAdmission = DeliveryAttemptAdmission()
        var enqueued = false
    }
    private var pendingSends: [DataCorrelationID: PendingSend] = [:]
    private var cancellingCorrelations: Set<DataCorrelationID> = []
    private var cancellationWaiters: [DataCorrelationID: [CheckedContinuation<Void, Never>]] = [:]
    private let maximumAttemptAdmissions: Int

    public init(
        state: PersistentDataState,
        messageLifetime: TimeInterval = 30 * 24 * 60 * 60,
        codec: DataCodec = DataCodec(),
        clock: @escaping Clock = Date.init,
        maximumAttemptAdmissions: Int = 8_192,
        uncertainty: HostCancellationUncertainty? = nil,
        contextProvider: @escaping ContextProvider,
        beforeInitialSubmission: @escaping @Sendable () async -> Void = {},
        beforeCancellationRemoval: @escaping @Sendable (BeakrNetEnvelope) async -> Void = { _ in },
        onCancellationDrain: @escaping @Sendable () -> Void = {},
        submit: @escaping Submit,
        admittedSubmit: AdmittedSubmit? = nil,
        cancelSession: @escaping @Sendable (BeakrNetEnvelope) async -> Void = { _ in }
    ) {
        precondition(messageLifetime > 0 && maximumAttemptAdmissions > 0)
        self.state = state
        self.messageLifetime = messageLifetime
        self.maximumAttemptAdmissions = maximumAttemptAdmissions
        let selectedUncertainty = uncertainty ?? HostCancellationUncertainty(dataState: state, maximumEntries: maximumAttemptAdmissions)
        self.uncertainty = selectedUncertainty
        self.uncertaintyBound = selectedUncertainty.matches(state)
        self.codec = codec
        self.clock = clock
        self.contextProvider = contextProvider
        self.beforeInitialSubmission = beforeInitialSubmission
        self.beforeCancellationRemoval = beforeCancellationRemoval
        self.onCancellationDrain = onCancellationDrain
        self.submit = submit
        self.admittedSubmit = admittedSubmit
        self.cancelSession = cancelSession
    }

    public func send(_ request: HostMessageRequest) async throws {
        _ = try await sendRecordingEnvelope(request)
    }

    /// Sends while returning the exact durable envelope, allowing an application to
    /// persist diagnostic provenance without reconstructing routing decisions.
    public func sendRecordingEnvelope(_ request: HostMessageRequest) async throws -> BeakrNetEnvelope {
        try await sendRecordingOutcome(request).envelope
    }

    public func sendRecordingOutcome(_ request: HostMessageRequest) async throws -> HostSendOutcome {
        activeOperations += 1
        defer { finishOperation() }
        let correlation = request.message.correlationID
        guard uncertaintyBound, !uncertainty.blocks(correlation: correlation) else { throw HostCancellationError.unresolved }
        guard !cancellingCorrelations.contains(correlation) else { throw HostCancellationError.cancellationInProgress }
        guard pendingSends[correlation] == nil else { throw HostCancellationError.duplicateCorrelation }
        guard pendingSends.count < maximumAttemptAdmissions else { throw HostCancellationError.admissionCapacity }
        let pendingSend = PendingSend()
        pendingSends[correlation] = pendingSend
        defer { pendingSends.removeValue(forKey: correlation) }
        let now = clock()
        let context = try await contextProvider(request.destination)
        let envelope = try codec.makeEnvelope(
            for: request.message,
            networkID: context.networkID,
            sessionID: context.sessionID,
            sourceNodeID: context.sourceNodeID,
            destinationNodeID: request.destination,
            sequenceNumber: context.sequenceNumber,
            createdAt: now,
            deliveryPolicy: DeliveryPolicy(
                durability: .durable,
                priority: 0,
                expiresAt: now.addingTimeInterval(messageLifetime)
            )
        )
        guard attemptAdmissions.count < maximumAttemptAdmissions else { throw HostCancellationError.admissionCapacity }
        let admission = pendingSend.attemptAdmission
        attemptAdmissions[envelope.messageID] = admission
        while true {
            do {
                try await state.enqueue(envelope, now: now, admission: sendAdmission,
                                        messageAdmission: pendingSend.enqueueAdmission)
                pendingSend.enqueued = true
                break
            } catch DataPersistenceError.messageCancelled {
                await waitForCancellation(correlation)
                guard uncertaintyBound, !uncertainty.blocks(correlation: correlation) else { throw HostCancellationError.unresolved }
                guard pendingSend.enqueueAdmission.isOpen else { throw HostCancellationError.cancelled }
            }
        }
        await beforeInitialSubmission()
        if !admission.isAllowed {
            await waitForCancellation(correlation)
            guard uncertaintyBound, !uncertainty.blocks(correlation: correlation) else { throw HostCancellationError.unresolved }
            guard admission.isAllowed else { throw HostCancellationError.cancelled }
        }
        guard retryAdmissionOpen, admission.isAllowed else { return HostSendOutcome(envelope: envelope, submission: .routeUnavailable) }
        // Once persisted, a submission failure or shutdown leaves the outcome
        // uncertain and the durable envelope available for a later retry.
        let result = (try? await submit(envelope, admission: admission)) ?? .routeUnavailable
        if !admission.isAllowed {
            await waitForCancellation(correlation)
            guard uncertaintyBound, !uncertainty.blocks(correlation: correlation) else { throw HostCancellationError.unresolved }
            guard admission.isAllowed else { throw HostCancellationError.cancelled }
        }
        return HostSendOutcome(envelope: envelope, submission: retryAdmissionOpen && admission.isAllowed ? result : .routeUnavailable)
    }

    public func cancel(correlationID: DataCorrelationID) async throws {
        activeOperations += 1
        defer { finishOperation() }
        guard cancellationAdmissionOpen else { throw HostCancellationError.unresolved }
        guard uncertaintyBound, !uncertainty.blocks(correlation: correlationID) else { throw HostCancellationError.unresolved }
        guard cancellingCorrelations.insert(correlationID).inserted else { throw HostCancellationError.cancellationInProgress }
        activeCancellations += 1
        defer { finishCancellationDrain() }
        defer { finishCancellation(correlationID) }
        let pendingSend = pendingSends[correlationID]
        var removedPendingSend = false
        var unresolved = false
        var removedAny = false
        var matchedAny = false
        pendingSend?.enqueueAdmission.close()
        pendingSend?.attemptAdmission.close()
        do {
            let pending = try await state.pending(now: clock())
            for envelope in pending {
                guard let message = try? codec.decode(envelope: envelope),
                      message.correlationID == correlationID else { continue }
                matchedAny = true
                guard cancelling.insert(envelope.messageID).inserted else { throw HostCancellationError.cancellationInProgress }
                do {
                    let admission = try attemptAdmission(for: envelope.messageID)
                    guard admission.isAllowed || admission === pendingSend?.attemptAdmission else {
                        cancelling.remove(envelope.messageID)
                        continue
                    }
                    admission.close()
                    do {
                        await beforeCancellationRemoval(envelope)
                        switch try await state.removeOutgoing(matching: envelope) {
                        case .removed:
                            removedAny = true
                            if admission === pendingSend?.attemptAdmission { removedPendingSend = true }
                            await cancelSession(envelope)
                        case .missing:
                            if await state.recordedDeliveryOutcomes().contains(where: { $0.messageID == envelope.messageID && $0.correlationID == correlationID }) {
                                throw HostCancellationError.alreadyDelivered
                            }
                            unresolved = true
                            retainUnresolved(messageID: envelope.messageID, correlationID: correlationID)
                            throw HostCancellationError.unresolved
                        case .conflict:
                            unresolved = true
                            retainUnresolved(messageID: envelope.messageID, correlationID: correlationID)
                            throw HostCancellationError.unresolved
                        }
                    } catch {
                        if !unresolved && !removedAny { admission.reopen() }
                        if removedAny && !unresolved {
                            unresolved = true
                            retainUnresolved(messageID: envelope.messageID, correlationID: correlationID)
                        }
                        throw error
                    }
                    cancelling.remove(envelope.messageID)
                } catch {
                    cancelling.remove(envelope.messageID)
                    throw error
                }
            }
            if await state.recordedDeliveryOutcomes().contains(where: { $0.correlationID == correlationID }) {
                throw HostCancellationError.alreadyDelivered
            }
            if !matchedAny && (pendingSend == nil || pendingSend?.enqueued == true) {
                unresolved = true
                retainUnresolved(messageID: nil, correlationID: correlationID)
                throw HostCancellationError.unresolved
            }
        } catch {
            if !removedPendingSend && !unresolved {
                pendingSend?.enqueueAdmission.reopen()
                pendingSend?.attemptAdmission.reopen()
            }
            throw error
        }
    }

    public func retryPending() async throws {
        activeOperations += 1
        defer { finishOperation() }
        try Task.checkCancellation()
        guard retryAdmissionOpen, uncertaintyBound, !uncertainty.isOverflow else { return }
        for envelope in try await state.pending(now: clock()) {
            try Task.checkCancellation()
            guard retryAdmissionOpen else { return }
            guard uncertaintyBound, !uncertainty.isOverflow else { return }
            let correlation = (try? codec.decode(envelope: envelope))?.correlationID
            if uncertainty.blocks(message: envelope.messageID, correlation: correlation) { continue }
            let admission = try attemptAdmission(for: envelope.messageID)
            guard admission.isAllowed else { continue }
            // Admission is decided on this actor before submission suspends. A
            // shutdown can close admission while an earlier submission is in flight.
            _ = try await submit(envelope, admission: admission)
        }
    }

    /// Closes admission and drains admitted cancellation operations, not network sends.
    public func stopAdmissions() async {
        sendAdmission.close()
        retryAdmissionOpen = false
        cancellationAdmissionOpen = false
        if activeCancellations > 0 {
            onCancellationDrain()
            await withCheckedContinuation { cancellationDrainWaiters.append($0) }
        }
    }

    private func attemptAdmission(for messageID: MessageID) throws -> DeliveryAttemptAdmission {
        if let existing = attemptAdmissions[messageID] { return existing }
        guard attemptAdmissions.count < maximumAttemptAdmissions else { throw HostCancellationError.admissionCapacity }
        let admission = DeliveryAttemptAdmission()
        attemptAdmissions[messageID] = admission
        return admission
    }

    private func retainUnresolved(messageID: MessageID?, correlationID: DataCorrelationID) {
        guard uncertainty.retain(message: messageID, correlation: correlationID) else {
            retryAdmissionOpen = false
            sendAdmission.close()
            for admission in attemptAdmissions.values { admission.close() }
            return
        }
    }

    private func finishCancellationDrain() {
        activeCancellations -= 1
        if activeCancellations == 0 {
            let waiters = cancellationDrainWaiters
            cancellationDrainWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private func submit(_ envelope: BeakrNetEnvelope, admission: DeliveryAttemptAdmission) async throws -> HostDeliveryAttempt {
        guard admission.isAllowed else { return .routeUnavailable }
        if let admittedSubmit { return try await admittedSubmit(envelope, admission) }
        return try await submit(envelope)
    }

    private func finishOperation() {
        activeOperations -= 1
        if activeOperations == 0 { attemptAdmissions.removeAll() }
    }

    private func waitForCancellation(_ correlation: DataCorrelationID) async {
        while cancellingCorrelations.contains(correlation) {
            await withCheckedContinuation { cancellationWaiters[correlation, default: []].append($0) }
        }
    }

    private func finishCancellation(_ correlation: DataCorrelationID) {
        cancellingCorrelations.remove(correlation)
        for waiter in cancellationWaiters.removeValue(forKey: correlation) ?? [] { waiter.resume() }
    }
}

public extension HostMessageRequest {
    static func text(destination: NodeID, body: String,
                     correlationID: DataCorrelationID = DataCorrelationID(),
                     deadline: Date? = nil) -> HostMessageRequest {
        HostMessageRequest(
            destination: destination,
            message: DataMessage(
                kind: .message,
                operation: DataOperation(namespace: "beakr", name: "text-message", version: 1),
                correlationID: correlationID,
                idempotencyKey: DataIdempotencyKey(),
                deadline: deadline,
                body: Data(body.utf8)
            )
        )
    }
}
