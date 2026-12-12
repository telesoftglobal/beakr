import Foundation
import BeakrNetCore

/// Process-local channel state. The caller must authenticate the peer and bind each
/// event to its actual route generation before calling this actor.
public actor LogicalDataChannelState {
    public enum ChannelStatus: Equatable, Sendable {
        case opening, open, suspended, reconciling, closing, closed, closedUnconfirmed
    }

    public enum Failure: Error, Equatable, Sendable {
        case unauthorized, wrongNetwork, wrongPeer, staleRoute, unavailable, submissionUncertain, capacity, unknownChannel, invalidState, tooLarge
    }

    public struct Incoming: Equatable, Sendable {
        public let response: LogicalDataChannelMessage?
        public let data: Data?
        public init(response: LogicalDataChannelMessage? = nil, data: Data? = nil) {
            self.response = response
            self.data = data
        }
    }

    /// A process-local delivery commitment, not a durable delivery receipt.
    public struct CommittedData: Equatable, Sendable {
        public let channelID: UUID
        public let messageID: UUID
        public let body: Data
    }

    private struct Channel {
        let creator: NodeID
        let openRequest: UUID
        var status: ChannelStatus
        var pendingRequest: UUID?
        var closeRequest: UUID?
        var seenMessages: Set<UUID> = []
    }

    public let networkID: NetworkID
    public let localNodeID: NodeID
    public let peerNodeID: NodeID
    private let maximumActive = 2
    private let maximumRetained = 64
    private let maximumMessages = 64
    private let maximumCommitted = 64
    private let maximumCommittedBytes = 128 * 1_024
    private var channels: [UUID: Channel] = [:]
    private var committed: [CommittedData] = []
    private var committedBytes = 0
    private var route: UUID?
    private var granted = false
    private var submissions: Set<UUID> = []
    private let maximumSubmissions = 64

    public init(networkID: NetworkID, localNodeID: NodeID, peerNodeID: NodeID) {
        self.networkID = networkID
        self.localNodeID = localNodeID
        self.peerNodeID = peerNodeID
    }

    /// This test-slice grant applies to this network and peer only. Withdrawing it
    /// closes local channels immediately; a remote close is not implied.
    public func setGranted(_ value: Bool) {
        granted = value
        if !value {
            for id in Array(channels.keys) where channels[id]?.status != .closed {
                channels[id]?.status = .closedUnconfirmed; channels[id]?.pendingRequest = nil
            }
        }
    }

    /// The caller supplies a fresh route token only after authentication and
    /// capability negotiation. Tokens are local, not sent over the wire.
    public func attach(route: UUID) throws {
        guard granted, localNodeID != peerNodeID else { throw Failure.unauthorized }
        if self.route == route { return }
        guard self.route == nil else { throw Failure.invalidState }
        self.route = route
    }

    public func disconnect(route: UUID) throws {
        guard self.route == route else { throw Failure.staleRoute }
        self.route = nil
        for id in Array(channels.keys) {
            guard let state = channels[id]?.status else { continue }
            switch state {
            case .open, .reconciling: channels[id]?.status = .suspended; channels[id]?.pendingRequest = nil
            case .opening, .closing: channels[id]?.status = .closedUnconfirmed; channels[id]?.pendingRequest = nil
            case .suspended, .closed, .closedUnconfirmed: break
            }
        }
    }

    /// Admission is serialized with grant withdrawal and route disconnection.
    /// An admitted transport send may finish after either event; it is not a receipt.
    func admitSubmission(route: UUID, message: LogicalDataChannelMessage? = nil) throws -> UUID {
        try check(route: route)
        if let message {
            switch message {
            case .open(let id, let request):
                guard let channel = channels[id], channel.creator == localNodeID,
                      channel.status == .opening, channel.pendingRequest == request else { throw Failure.invalidState }
            case .data(let id, _, _):
                guard channels[id]?.status == .open else { throw Failure.invalidState }
            case .close(let id, let request):
                guard let channel = channels[id], channel.creator == localNodeID,
                      channel.status == .closing, channel.pendingRequest == request else { throw Failure.invalidState }
            case .reconcile(let id, let request):
                guard let channel = channels[id], channel.status == .reconciling,
                      channel.pendingRequest == request else { throw Failure.invalidState }
            case .opened, .closed, .reconciled, .rejected:
                break
            }
        }
        guard submissions.count < maximumSubmissions else { throw Failure.capacity }
        let token = UUID()
        submissions.insert(token)
        return token
    }

    func finishSubmission(_ token: UUID) {
        submissions.remove(token)
    }

    var inFlightSubmissionCount: Int { submissions.count }

    public func open(route: UUID) throws -> (UUID, LogicalDataChannelMessage) {
        try check(route: route)
        guard channels.count < maximumRetained, activeCount < maximumActive else { throw Failure.capacity }
        let id = UUID(), request = UUID()
        channels[id] = Channel(creator: localNodeID, openRequest: request, status: .opening, pendingRequest: request)
        return (id, .open(channel: id, request: request))
    }

    public func send(_ body: Data, channel id: UUID, route: UUID) throws -> LogicalDataChannelMessage {
        try check(route: route)
        guard body.count <= LogicalDataChannelCodec.maximumBodyBytes else { throw Failure.tooLarge }
        guard let channel = channels[id] else { throw Failure.unknownChannel }
        guard channel.status == .open else { throw Failure.invalidState }
        return .data(channel: id, message: UUID(), body: body)
    }

    public func close(channel id: UUID, route: UUID) throws -> LogicalDataChannelMessage {
        try check(route: route)
        guard var channel = channels[id] else { throw Failure.unknownChannel }
        guard channel.status == .open, channel.creator == localNodeID else { throw Failure.invalidState }
        let request = UUID()
        channel.status = .closing; channel.pendingRequest = request; channel.closeRequest = request
        channels[id] = channel
        return .close(channel: id, request: request)
    }

    public func reconcile(channel id: UUID, route: UUID) throws -> LogicalDataChannelMessage {
        try check(route: route)
        guard var channel = channels[id] else { throw Failure.unknownChannel }
        guard channel.status == .suspended else { throw Failure.invalidState }
        let request = UUID()
        channel.status = .reconciling; channel.pendingRequest = request
        channels[id] = channel
        return .reconcile(channel: id, request: request)
    }

    /// A failed or timed-out reconciliation closes locally without claiming that
    /// the peer has closed. The caller owns deadlines and message submission.
    public func reconciliationFailed(channel id: UUID, route: UUID) throws {
        try check(route: route)
        guard var channel = channels[id] else { throw Failure.unknownChannel }
        guard channel.status == .reconciling else { throw Failure.invalidState }
        channel.status = .closedUnconfirmed; channel.pendingRequest = nil
        channels[id] = channel
    }

    /// Local submission failure is ambiguous; stop using the instance locally.
    public func submissionFailed(channel id: UUID, request: UUID, route: UUID) throws {
        try check(route: route)
        guard var channel = channels[id] else { throw Failure.unknownChannel }
        guard (channel.status == .opening || channel.status == .closing), channel.pendingRequest == request else { throw Failure.invalidState }
        channel.status = .closedUnconfirmed; channel.pendingRequest = nil
        channels[id] = channel
    }

    public func status(channel: UUID) -> ChannelStatus? { channels[channel]?.status }

    /// Point-in-time process-local states for this network and peer. This is
    /// bounded by the retained-channel limit and does not imply remote receipt.
    public func channelStatuses() -> [UUID: ChannelStatus] {
        channels.mapValues(\.status)
    }

    /// A point-in-time, peer-scoped list for caller-driven reconciliation.
    /// A route or channel can change immediately after this snapshot.
    public func suspendedChannels() -> Set<UUID> {
        Set(channels.compactMap { id, channel in channel.status == .suspended ? id : nil })
    }

    /// Local callers may inspect committed items even after grant withdrawal or
    /// route shutdown. Removal is explicit and does not imply durable storage.
    public func committedData() -> [CommittedData] { committed }

    @discardableResult
    public func removeCommittedData(channel: UUID, message: UUID) -> Bool {
        guard let index = committed.firstIndex(where: { $0.channelID == channel && $0.messageID == message }) else { return false }
        committedBytes -= committed[index].body.count
        committed.remove(at: index)
        return true
    }

    public func receive(_ message: LogicalDataChannelMessage, network: NetworkID, peer: NodeID, route: UUID) throws -> Incoming {
        guard network == networkID else { throw Failure.wrongNetwork }
        guard peer == peerNodeID else { throw Failure.wrongPeer }
        try check(route: route)
        switch message {
        case .open(let id, let request):
            if let channel = channels[id] {
                guard channel.creator == peerNodeID, channel.openRequest == request, channel.status == .open else {
                    return Incoming(response: .rejected(channel: id, request: request, reason: .conflict))
                }
                return Incoming(response: .opened(channel: id, request: request))
            }
            guard channels.count < maximumRetained, activeCount < maximumActive else {
                return Incoming(response: .rejected(channel: id, request: request, reason: .capacity))
            }
            channels[id] = Channel(creator: peerNodeID, openRequest: request, status: .open)
            return Incoming(response: .opened(channel: id, request: request))
        case .opened(let id, let request):
            guard var channel = channels[id], channel.creator == localNodeID,
                  channel.status == .opening, channel.pendingRequest == request else { throw Failure.invalidState }
            channel.status = .open; channel.pendingRequest = nil; channels[id] = channel
            return Incoming()
        case .data(let id, let messageID, let body):
            guard body.count <= LogicalDataChannelCodec.maximumBodyBytes else { throw Failure.tooLarge }
            guard var channel = channels[id] else { throw Failure.unknownChannel }
            guard channel.status == .open else { throw Failure.invalidState }
            if channel.seenMessages.contains(messageID) { return Incoming() }
            guard channel.seenMessages.count < maximumMessages, committed.count < maximumCommitted,
                  body.count <= maximumCommittedBytes - committedBytes else { throw Failure.capacity }
            // No suspension: permission, route, deduplication and local commitment
            // are serialized against withdrawal and disconnect by this actor.
            channel.seenMessages.insert(messageID)
            committed.append(CommittedData(channelID: id, messageID: messageID, body: body))
            committedBytes += body.count
            channels[id] = channel
            return Incoming(data: body)
        case .close(let id, let request):
            guard var channel = channels[id], channel.creator == peerNodeID else {
                return Incoming(response: .rejected(channel: id, request: request, reason: .unknown))
            }
            if channel.status == .closed, channel.closeRequest == request {
                return Incoming(response: .closed(channel: id, request: request))
            }
            guard channel.status == .open else { return Incoming(response: .rejected(channel: id, request: request, reason: .conflict)) }
            channel.status = .closed; channel.closeRequest = request; channels[id] = channel
            return Incoming(response: .closed(channel: id, request: request))
        case .closed(let id, let request):
            guard var channel = channels[id], channel.creator == localNodeID,
                  channel.status == .closing, channel.pendingRequest == request else { throw Failure.invalidState }
            channel.status = .closed; channel.pendingRequest = nil; channels[id] = channel
            return Incoming()
        case .reconcile(let id, let request):
            guard var channel = channels[id], channel.status == .suspended || channel.status == .reconciling else {
                return Incoming(response: .rejected(channel: id, request: request, reason: .unknown))
            }
            // Concurrent reconciliation is resolved by retaining our pending request.
            if channel.status == .suspended { channel.status = .open }
            channels[id] = channel
            return Incoming(response: .reconciled(channel: id, request: request))
        case .reconciled(let id, let request):
            guard var channel = channels[id], channel.status == .reconciling,
                  channel.pendingRequest == request else { throw Failure.invalidState }
            channel.status = .open; channel.pendingRequest = nil; channels[id] = channel
            return Incoming()
        case .rejected(let id, let request, _):
            guard var channel = channels[id], channel.pendingRequest == request else { throw Failure.invalidState }
            channel.status = .closedUnconfirmed; channel.pendingRequest = nil; channels[id] = channel
            return Incoming()
        }
    }

    private var activeCount: Int { channels.values.filter { $0.status != .closed && $0.status != .closedUnconfirmed }.count }
    private func check(route value: UUID) throws {
        guard granted else { throw Failure.unauthorized }
        guard let route else { throw Failure.unavailable }
        guard route == value else { throw Failure.staleRoute }
    }
}
