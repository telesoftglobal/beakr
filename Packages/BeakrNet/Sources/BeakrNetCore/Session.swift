import Foundation

public enum SessionState: Codable, Equatable, Sendable {
    case establishing
    case active
    case suspended
    case ended
}

public struct TransportBinding: Codable, Equatable, Sendable {
    public let transportID: TransportID
    public let kind: TransportKind
    public let boundAt: Date

    public init(transportID: TransportID, kind: TransportKind, boundAt: Date = Date()) {
        self.transportID = transportID
        self.kind = kind
        self.boundAt = boundAt
    }
}

public enum SessionAcceptance: Equatable, Sendable {
    case accepted
    case duplicate
    case wrongNetwork
    case wrongSession
    case wrongSource
    case wrongDestination
}

public enum SessionQueueAdmission: Equatable, Sendable {
    case queued
    case alreadyQueued
    case conflictingMessageID
    case wrongSession
}

public enum SessionAttemptAdmission: Equatable, Sendable {
    case recorded(attemptCount: Int)
    case missing
    case conflictingMessageID
}

public actor BeakrNetSession {
    public let id: SessionID
    public let networkID: NetworkID
    public let localNodeID: NodeID
    public let remoteNodeID: NodeID

    public private(set) var state: SessionState
    public private(set) var transportBindings: [TransportID: TransportBinding]
    public private(set) var lastActivityAt: Date
    public private(set) var diagnosticHistory: [SessionDiagnosticEvent]

    private var receivedMessageIDs: Set<MessageID>
    private var pendingDeliveries: [MessageID: PendingDelivery]

    public init(
        id: SessionID = SessionID(),
        networkID: NetworkID,
        localNodeID: NodeID,
        remoteNodeID: NodeID,
        state: SessionState = .establishing,
        now: Date = Date()
    ) {
        self.id = id
        self.networkID = networkID
        self.localNodeID = localNodeID
        self.remoteNodeID = remoteNodeID
        self.state = state
        self.transportBindings = [:]
        self.lastActivityAt = now
        self.receivedMessageIDs = []
        self.pendingDeliveries = [:]
        self.diagnosticHistory = []
    }

    public func bind(
        transportID: TransportID,
        kind: TransportKind,
        now: Date = Date()
    ) {
        let binding = TransportBinding(
            transportID: transportID,
            kind: kind,
            boundAt: now
        )
        transportBindings[transportID] = binding
        state = .active
        lastActivityAt = now
        diagnosticHistory.append(.transportBound(binding))
        diagnosticHistory.append(.stateChanged(.active))
    }

    public func unbind(transportID: TransportID, now: Date = Date()) {
        transportBindings.removeValue(forKey: transportID)
        if transportBindings.isEmpty, state != .ended {
            state = .suspended
            diagnosticHistory.append(.stateChanged(.suspended))
        }
        lastActivityAt = now
        diagnosticHistory.append(.transportUnbound(transportID: transportID))
    }

    public func end(now: Date = Date()) {
        transportBindings.removeAll()
        state = .ended
        lastActivityAt = now
        diagnosticHistory.append(.stateChanged(.ended))
    }

    @discardableResult
    public func queueForDelivery(_ envelope: BeakrNetEnvelope, now: Date = Date()) throws -> SessionQueueAdmission {
        guard envelope.networkID == networkID,
              envelope.sessionID == id,
              envelope.sourceNodeID == localNodeID,
              envelope.destinationNodeID == remoteNodeID else { return .wrongSession }
        if let pending = pendingDeliveries[envelope.messageID] {
            return pending.envelope == envelope ? .alreadyQueued : .conflictingMessageID
        }
        try envelope.validate(now: now)

        pendingDeliveries[envelope.messageID] = PendingDelivery(envelope: envelope)
        diagnosticHistory.append(
            .deliveryQueued(
                messageID: envelope.messageID,
                sequenceNumber: envelope.sequenceNumber
            )
        )
        return .queued
    }

    public func recordDeliveryAttempt(
        for messageID: MessageID,
        now: Date = Date()
    ) {
        guard var pending = pendingDeliveries[messageID] else { return }
        pending.recordAttempt(at: now)
        pendingDeliveries[messageID] = pending
        diagnosticHistory.append(
            .deliveryAttempted(messageID: messageID, attempt: pending.attemptCount)
        )
        lastActivityAt = now
    }

    /// Compares and updates the pending envelope in one session actor turn.
    public func recordDeliveryAttempt(matching envelope: BeakrNetEnvelope, now: Date = Date()) -> SessionAttemptAdmission {
        guard var pending = pendingDeliveries[envelope.messageID] else { return .missing }
        guard pending.envelope == envelope else { return .conflictingMessageID }
        pending.recordAttempt(at: now)
        pendingDeliveries[envelope.messageID] = pending
        diagnosticHistory.append(.deliveryAttempted(messageID: envelope.messageID, attempt: pending.attemptCount))
        lastActivityAt = now
        return .recorded(attemptCount: pending.attemptCount)
    }

    @discardableResult
    public func acknowledge(_ acknowledgement: DeliveryAcknowledgement) -> Bool {
        guard acknowledgement.networkID == networkID,
              acknowledgement.sessionID == id,
              pendingDeliveries.removeValue(forKey: acknowledgement.messageID) != nil else {
            return false
        }
        diagnosticHistory.append(.deliveryAcknowledged(messageID: acknowledgement.messageID))
        return true
    }

    /// Finalizes only the pending envelope that was validated before a commit.
    public func acknowledge(_ acknowledgement: DeliveryAcknowledgement, matching envelope: BeakrNetEnvelope) -> Bool {
        guard pendingDeliveries[acknowledgement.messageID]?.envelope == envelope else { return false }
        return acknowledge(acknowledgement)
    }

    public func pendingDelivery(for messageID: MessageID) -> PendingDelivery? {
        pendingDeliveries[messageID]
    }

    public func allPendingDeliveries() -> [PendingDelivery] {
        pendingDeliveries.values.sorted {
            $0.envelope.sequenceNumber < $1.envelope.sequenceNumber
        }
    }

    @discardableResult
    public func removePendingDelivery(
        for messageID: MessageID,
        reason: PendingDeliveryRemovalReason
    ) -> Bool {
        guard pendingDeliveries.removeValue(forKey: messageID) != nil else { return false }
        diagnosticHistory.append(.deliveryRemoved(messageID: messageID, reason: reason))
        return true
    }

    @discardableResult
    public func cancelPendingDelivery(matching envelope: BeakrNetEnvelope) -> Bool {
        guard pendingDeliveries[envelope.messageID]?.envelope == envelope else { return false }
        return removePendingDelivery(for: envelope.messageID, reason: .cancelled)
    }

    @discardableResult
    public func expirePendingDelivery(matching envelope: BeakrNetEnvelope) -> Bool {
        guard pendingDeliveries[envelope.messageID]?.envelope == envelope else { return false }
        return removePendingDelivery(for: envelope.messageID, reason: .expired)
    }

    public func accept(_ envelope: BeakrNetEnvelope, now: Date = Date()) throws -> SessionAcceptance {
        guard envelope.networkID == networkID else { return .wrongNetwork }
        guard envelope.sessionID == id else { return .wrongSession }
        guard envelope.sourceNodeID == remoteNodeID else { return .wrongSource }
        guard envelope.destinationNodeID == localNodeID else { return .wrongDestination }
        try envelope.validate(now: now)
        guard receivedMessageIDs.insert(envelope.messageID).inserted else {
            diagnosticHistory.append(.duplicateRejected(messageID: envelope.messageID))
            return .duplicate
        }

        lastActivityAt = now
        diagnosticHistory.append(
            .envelopeAccepted(
                messageID: envelope.messageID,
                sequenceNumber: envelope.sequenceNumber
            )
        )
        return .accepted
    }
}
