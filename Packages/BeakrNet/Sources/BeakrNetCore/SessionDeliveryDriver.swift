import Foundation

/// Shared across one envelope's captured attempts. Closing it does not abort a send already admitted.
public final class DeliveryAttemptAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed = true
    public init() {}
    public func close() { lock.withLock { allowed = false } }
    public func reopen() { lock.withLock { allowed = true } }
    public var isAllowed: Bool { lock.withLock { allowed } }
}

public struct SessionDeliveryRetryPolicy: Equatable, Sendable {
    public let permitsEphemeralRetry: Bool

    public init(permitsEphemeralRetry: Bool = false) {
        self.permitsEphemeralRetry = permitsEphemeralRetry
    }
}

public enum SessionDeliveryOutcome: Equatable, Sendable {
    case sent(route: RouteSnapshot, attemptCount: Int)
    case ambiguousFailure(route: RouteSnapshot, attemptCount: Int)
    case expired
    case routeUnavailable
    case staleRouteGeneration(route: RouteSnapshot)
    case cancelled
    case admissionRejected(SessionQueueAdmission)
    case attemptRejected(SessionAttemptAdmission)
}

public enum AcknowledgementCommitDisposition: Equatable, Sendable {
    case committed
    case notHandled
    case failed
}

public enum AcknowledgementProcessingResult: Equatable, Sendable {
    case committed
    case legacyAccepted
    case rejected
}

public struct IncomingDeliveryResult: Equatable, Sendable {
    public let acceptance: SessionAcceptance
    public let acknowledgement: DeliveryAcknowledgement?

    public init(acceptance: SessionAcceptance, acknowledgement: DeliveryAcknowledgement?) {
        self.acceptance = acceptance
        self.acknowledgement = acknowledgement
    }
}

public enum SessionDeliveryDiagnosticEvent: Equatable, Sendable {
    case attempt(messageID: MessageID, transportID: TransportID, generation: UInt64, attempt: Int)
    case sendSucceeded(messageID: MessageID, transportID: TransportID, generation: UInt64)
    case sendFailedAmbiguously(messageID: MessageID, transportID: TransportID, generation: UInt64)
    case staleRouteGeneration(transportID: TransportID, generation: UInt64)
    case routeUnavailable(messageID: MessageID)
    case expired(messageID: MessageID)
    case acknowledgementAccepted(messageID: MessageID, transportID: TransportID, generation: UInt64)
    case acknowledgementRejected(messageID: MessageID, transportID: TransportID, generation: UInt64)
}

/// Drives logical-session delivery across authenticated route handoffs.
/// Transports never own replay state; every retry uses the session's immutable envelope.
public actor SessionDeliveryDriver {
    public typealias Clock = @Sendable () -> Date
    public typealias EventSink = @Sendable (SessionDeliveryDiagnosticEvent) -> Void

    private struct RegisteredTransport: Sendable {
        let generation: UInt64
        let transport: any BeakrNetTransport
    }

    private let session: BeakrNetSession
    private let coordinator: PeerRouteCoordinator
    private let clock: Clock
    private let eventSink: EventSink
    private var transports: [TransportID: RegisteredTransport] = [:]
    private var acknowledgementsInProgress: Set<MessageID> = []

    public private(set) var diagnosticHistory: [SessionDeliveryDiagnosticEvent] = []

    public init(
        session: BeakrNetSession,
        coordinator: PeerRouteCoordinator,
        clock: @escaping Clock = Date.init,
        eventSink: @escaping EventSink = { _ in }
    ) {
        self.session = session
        self.coordinator = coordinator
        self.clock = clock
        self.eventSink = eventSink
    }

    public func register(_ transport: any BeakrNetTransport, generation: UInt64) async {
        transports[await transport.id] = RegisteredTransport(generation: generation, transport: transport)
    }

    public func unregister(transportID: TransportID, generation: UInt64) {
        guard transports[transportID]?.generation == generation else { return }
        transports.removeValue(forKey: transportID)
    }

    public func deliver(
        _ envelope: BeakrNetEnvelope,
        retryPolicy: SessionDeliveryRetryPolicy = SessionDeliveryRetryPolicy(),
        admission: DeliveryAttemptAdmission? = nil
    ) async throws -> SessionDeliveryOutcome {
        guard admission?.isAllowed != false else { return .cancelled }
        let now = clock()
        let queueAdmission = try await session.queueForDelivery(envelope, now: now)
        switch queueAdmission {
        case .queued, .alreadyQueued:
            break
        case .conflictingMessageID, .wrongSession:
            return .admissionRejected(queueAdmission)
        }

        while true {
            if admission?.isAllowed == false {
                _ = await session.cancelPendingDelivery(matching: envelope)
                return .cancelled
            }
            if isExpired(envelope, at: clock()) {
                await expire(envelope)
                return .expired
            }

            let envelopeSize = try JSONEncoder().encode(envelope).count
            guard let route = await coordinator.route(for: envelope, envelopeSizeBytes: envelopeSize) else {
                emit(.routeUnavailable(messageID: envelope.messageID))
                return .routeUnavailable
            }
            guard let registered = transports[route.transportID], registered.generation == route.generation else {
                emit(.staleRouteGeneration(transportID: route.transportID, generation: route.generation))
                return .staleRouteGeneration(route: route)
            }

            let attemptAdmission = await session.recordDeliveryAttempt(matching: envelope, now: clock())
            let attemptCount: Int
            switch attemptAdmission {
            case .recorded(let count):
                attemptCount = count
            case .missing, .conflictingMessageID:
                return .attemptRejected(attemptAdmission)
            }
            if admission?.isAllowed == false {
                _ = await session.cancelPendingDelivery(matching: envelope)
                return .cancelled
            }
            emit(.attempt(
                messageID: envelope.messageID,
                transportID: route.transportID,
                generation: route.generation,
                attempt: attemptCount
            ))

            do {
                try await registered.transport.send(envelope)
                emit(.sendSucceeded(
                    messageID: envelope.messageID,
                    transportID: route.transportID,
                    generation: route.generation
                ))
                return .sent(route: route, attemptCount: attemptCount)
            } catch {
                emit(.sendFailedAmbiguously(
                    messageID: envelope.messageID,
                    transportID: route.transportID,
                    generation: route.generation
                ))
                guard await coordinator.markRouteUnhealthy(route) else {
                    emit(.staleRouteGeneration(transportID: route.transportID, generation: route.generation))
                    return .staleRouteGeneration(route: route)
                }
                if envelope.deliveryPolicy.durability == .ephemeral && !retryPolicy.permitsEphemeralRetry {
                    return .ambiguousFailure(route: route, attemptCount: attemptCount)
                }
            }
        }
    }

    public func cancelPendingDelivery(matching envelope: BeakrNetEnvelope) async {
        _ = await session.cancelPendingDelivery(matching: envelope)
    }

    public func acknowledge(
        _ acknowledgement: DeliveryAcknowledgement,
        receivedOn transportID: TransportID,
        generation: UInt64
    ) async -> Bool {
        guard await coordinator.isAuthenticatedRoute(transportID: transportID, generation: generation) else {
            emit(.acknowledgementRejected(
                messageID: acknowledgement.messageID,
                transportID: transportID,
                generation: generation
            ))
            return false
        }
        let accepted = await session.acknowledge(acknowledgement)
        emit(accepted
            ? .acknowledgementAccepted(messageID: acknowledgement.messageID, transportID: transportID, generation: generation)
            : .acknowledgementRejected(messageID: acknowledgement.messageID, transportID: transportID, generation: generation))
        return accepted
    }

    /// Validates the authenticated peer and pending envelope before a durable commit.
    /// A route change after validation does not revoke a commit already admitted.
    public func acknowledgeAfterCommit(
        _ acknowledgement: DeliveryAcknowledgement,
        outerEnvelope: BeakrNetEnvelope,
        acceptance: SessionAcceptance,
        receivedOn transportID: TransportID,
        generation: UInt64,
        commit: @Sendable (DeliveryAcknowledgement, BeakrNetEnvelope) async -> AcknowledgementCommitDisposition
    ) async -> AcknowledgementProcessingResult {
        guard acknowledgementsInProgress.insert(acknowledgement.messageID).inserted else { return .rejected }
        defer { acknowledgementsInProgress.remove(acknowledgement.messageID) }
        guard acceptance == .accepted || acceptance == .duplicate,
              await coordinator.isAuthenticatedRoute(transportID: transportID, generation: generation),
              outerEnvelope.channel == .control,
              outerEnvelope.payloadType == DeliveryAcknowledgement.payloadType,
              (try? JSONDecoder().decode(DeliveryAcknowledgement.self, from: outerEnvelope.payload)) == acknowledgement,
              outerEnvelope.networkID == acknowledgement.networkID,
              outerEnvelope.sessionID == acknowledgement.sessionID,
              outerEnvelope.sourceNodeID == session.remoteNodeID,
              outerEnvelope.destinationNodeID == session.localNodeID,
              acknowledgement.networkID == session.networkID,
              acknowledgement.sessionID == session.id,
              let pending = await session.pendingDelivery(for: acknowledgement.messageID),
              pending.envelope.destinationNodeID == session.remoteNodeID else { return .rejected }
        switch await commit(acknowledgement, pending.envelope) {
        case .failed:
            return .rejected
        case .committed:
            if await session.acknowledge(acknowledgement, matching: pending.envelope) {
                emit(.acknowledgementAccepted(messageID: acknowledgement.messageID, transportID: transportID, generation: generation))
            }
            return .committed
        case .notHandled:
            guard await session.acknowledge(acknowledgement, matching: pending.envelope) else { return .rejected }
            emit(.acknowledgementAccepted(messageID: acknowledgement.messageID, transportID: transportID, generation: generation))
            return .legacyAccepted
        }
    }

    public func receive(
        _ envelope: BeakrNetEnvelope,
        receivedOn transportID: TransportID,
        generation: UInt64
    ) async throws -> IncomingDeliveryResult? {
        guard await coordinator.isAuthenticatedRoute(transportID: transportID, generation: generation) else {
            return nil
        }
        let acceptance = try await session.accept(envelope, now: clock())
        let acknowledgement: DeliveryAcknowledgement?
        switch acceptance {
        case .accepted, .duplicate:
            acknowledgement = envelope.payloadType == DeliveryAcknowledgement.payloadType
                ? nil
                : DeliveryAcknowledgement(
                    networkID: envelope.networkID,
                    sessionID: envelope.sessionID,
                    messageID: envelope.messageID
                )
        case .wrongNetwork, .wrongSession, .wrongSource, .wrongDestination:
            acknowledgement = nil
        }
        return IncomingDeliveryResult(acceptance: acceptance, acknowledgement: acknowledgement)
    }

    private func isExpired(_ envelope: BeakrNetEnvelope, at date: Date) -> Bool {
        guard let expiresAt = envelope.deliveryPolicy.expiresAt else { return false }
        return expiresAt <= date
    }

    private func expire(_ envelope: BeakrNetEnvelope) async {
        _ = await session.expirePendingDelivery(matching: envelope)
        emit(.expired(messageID: envelope.messageID))
    }

    private func emit(_ event: SessionDeliveryDiagnosticEvent) {
        diagnosticHistory.append(event)
        eventSink(event)
    }
}
