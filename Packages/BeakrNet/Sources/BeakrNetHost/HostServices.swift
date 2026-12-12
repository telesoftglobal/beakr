import Foundation
import BeakrBlackboard
import BeakrNetCore
import BeakrNetControl
import BeakrNetData
import BeakrNetTransfer

/// Resolves a caller once while an admitted transport send may remain in flight.
private final class ChannelSubmissionCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    init(_ continuation: CheckedContinuation<Void, any Error>) { self.continuation = continuation }

    func resolve(_ result: Result<Void, any Error>) {
        let pending = lock.withLock {
            let value = continuation
            continuation = nil
            return value
        }
        pending?.resume(with: result)
    }
}

public protocol HostDataLifecycleService: Sendable {
    func open() async throws
    func restorePending() async throws
    func reconcileExpired() async throws
    func checkpoint() async throws
    func setAdmissionPermitted(_ permitted: Bool) async
    func pendingCount() async -> Int
}

public protocol HostBlackboardLifecycleService: Sendable {
    func open() async throws
    func checkpoint() async throws
}

public protocol HostTransferLifecycleService: Sendable {
    func open() async throws
    func garbageCollectExpired() async throws
    func checkpoint() async throws
    func setAdmissionPermitted(_ permitted: Bool) async
    func activeCount() async -> Int
}

public protocol HostTrustLifecycleService: Sendable {
    func restore() async throws
    func renewCredentialIfNeeded() async throws
    func refreshRevocations() async throws
    func checkpoint() async throws
}

public protocol HostRoutePolicySink: Sendable {
    func setAllRoutesPermitted(_ permitted: Bool) async
    func setLANPermitted(_ permitted: Bool) async
}

/// Composes protocol-specific authorities without making any repository subordinate to a UI lifecycle.
public actor CompositeHostRecoveryService: HostRecoveryService {
    private let data: any HostDataLifecycleService
    private let blackboard: any HostBlackboardLifecycleService
    private let transfers: any HostTransferLifecycleService
    private let trust: any HostTrustLifecycleService
    private let routes: any HostRoutePolicySink

    public init(data: any HostDataLifecycleService, blackboard: any HostBlackboardLifecycleService,
                transfers: any HostTransferLifecycleService, trust: any HostTrustLifecycleService,
                routes: any HostRoutePolicySink) {
        self.data = data; self.blackboard = blackboard; self.transfers = transfers
        self.trust = trust; self.routes = routes
    }

    public func openRepositories() async throws {
        try await data.open(); try await blackboard.open(); try await transfers.open()
    }
    public func restorePendingWork() async throws { try await data.restorePending() }
    public func restoreTrustState() async throws {
        try await trust.restore()
        try await trust.renewCredentialIfNeeded()
        try await trust.refreshRevocations()
    }
    public func reconcileExpiredWork() async throws {
        try await data.reconcileExpired(); try await transfers.garbageCollectExpired()
    }
    public func checkpoint() async throws {
        try await data.checkpoint(); try await blackboard.checkpoint()
        try await transfers.checkpoint(); try await trust.checkpoint()
    }
    public func setRoutesPermitted(_ permitted: Bool) async { await routes.setAllRoutesPermitted(permitted) }
    public func setLANPermitted(_ permitted: Bool) async { await routes.setLANPermitted(permitted) }
    public func setNewDurableWorkPermitted(_ permitted: Bool) async { await data.setAdmissionPermitted(permitted) }
    public func setNewTransfersPermitted(_ permitted: Bool) async { await transfers.setAdmissionPermitted(permitted) }
    public func pendingMessageCount() async -> Int { await data.pendingCount() }
    public func activeTransferCount() async -> Int { await transfers.activeCount() }
}

/// Lifecycle adapter for an already-open, atomically persisted Data repository.
public actor ProfileDataLifecycleService: HostDataLifecycleService {
    public typealias PendingRestorer = @Sendable () async throws -> Void

    private let state: PersistentDataState
    private let restorePendingAction: PendingRestorer
    private let now: @Sendable () -> Date
    public private(set) var admissionPermitted = false

    public init(
        state: PersistentDataState,
        now: @escaping @Sendable () -> Date = Date.init,
        restorePending: @escaping PendingRestorer
    ) {
        self.state = state
        self.now = now
        restorePendingAction = restorePending
    }

    public func open() async throws {}
    public func restorePending() async throws { try await restorePendingAction() }
    public func reconcileExpired() async throws { _ = try await state.pending(now: now()) }
    public func checkpoint() async throws { _ = try await state.pending(now: now()) }
    public func setAdmissionPermitted(_ permitted: Bool) { admissionPermitted = permitted }
    public func pendingCount() async -> Int { (try? await state.pending(now: now()).count) ?? 0 }
}

/// Blackboard writes are persisted atomically by the repository itself.
public actor ProfileBlackboardLifecycleService: HostBlackboardLifecycleService {
    private let repository: PersistentBlackboardRepository

    public init(repository: PersistentBlackboardRepository) { self.repository = repository }
    public func open() async throws { _ = await repository.fileURL }
    public func checkpoint() async throws { _ = await repository.fileURL }
}

/// Lifecycle and admission boundary around profile-owned transfer staging.
public actor ProfileTransferLifecycleService: HostTransferLifecycleService {
    private let store: TransferStagingStore
    private let now: @Sendable () -> Date
    public private(set) var admissionPermitted = false

    public init(store: TransferStagingStore, now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.now = now
    }

    public func open() async throws { _ = await store.rootURL }
    public func garbageCollectExpired() async throws { try await store.garbageCollect(now: now()) }
    public func checkpoint() async throws { try await store.garbageCollect(now: now()) }
    public func setAdmissionPermitted(_ permitted: Bool) { admissionPermitted = permitted }
    public func activeCount() async -> Int { await store.activeTransferCount() }
}

public struct ProfileHostServices: Sendable {
    public let coordinator: BeakrNetHostCoordinator
    public let recovery: CompositeHostRecoveryService
    public let data: ProfileDataLifecycleService
    public let blackboard: ProfileBlackboardLifecycleService
    public let transfers: ProfileTransferLifecycleService

    public static func make(
        runtime: ProfileRuntimeRepositories,
        trust: any HostTrustLifecycleService,
        routes: any HostRoutePolicySink,
        now: @escaping @Sendable () -> Date = Date.init,
        restorePendingData: @escaping ProfileDataLifecycleService.PendingRestorer
    ) -> ProfileHostServices {
        let data = ProfileDataLifecycleService(
            state: runtime.dataState,
            now: now,
            restorePending: restorePendingData
        )
        let blackboard = ProfileBlackboardLifecycleService(repository: runtime.blackboardRepository)
        let transfers = ProfileTransferLifecycleService(store: runtime.transferStore, now: now)
        let recovery = CompositeHostRecoveryService(
            data: data,
            blackboard: blackboard,
            transfers: transfers,
            trust: trust,
            routes: routes
        )
        return ProfileHostServices(
            coordinator: BeakrNetHostCoordinator(recovery: recovery),
            recovery: recovery,
            data: data,
            blackboard: blackboard,
            transfers: transfers
        )
    }
}

/// Explicit authenticated-trust operations used by the host recovery sequence.
/// There are intentionally no default no-op implementations.
public actor AuthenticatedTrustLifecycleService: HostTrustLifecycleService {
    public typealias Operation = @Sendable () async throws -> Void

    private let restoreAction: Operation
    private let renewalAction: Operation
    private let revocationAction: Operation
    private let checkpointAction: Operation

    public init(
        restore: @escaping Operation,
        renewCredentialIfNeeded: @escaping Operation,
        refreshRevocations: @escaping Operation,
        checkpoint: @escaping Operation
    ) {
        restoreAction = restore
        renewalAction = renewCredentialIfNeeded
        revocationAction = refreshRevocations
        checkpointAction = checkpoint
    }

    public func restore() async throws { try await restoreAction() }
    public func renewCredentialIfNeeded() async throws { try await renewalAction() }
    public func refreshRevocations() async throws { try await revocationAction() }
    public func checkpoint() async throws { try await checkpointAction() }
}

public protocol HostManagedRoute: Sendable {
    var id: TransportID { get }
    var kind: TransportKind { get }
    func setPermitted(_ permitted: Bool) async
}

/// Applies host lifecycle and local-network permission to registered transport
/// owners. Registration is advisory: this type never authenticates or selects a route.
public actor ProfileRoutePolicyController: HostRoutePolicySink {
    private var routes: [TransportID: any HostManagedRoute] = [:]
    private var allRoutesPermitted = false
    private var lanPermitted = false

    public init() {}

    public func register(_ route: any HostManagedRoute) async {
        routes[route.id] = route
        await route.setPermitted(isPermitted(kind: route.kind))
    }

    public func unregister(_ transportID: TransportID) {
        routes.removeValue(forKey: transportID)
    }

    public func setAllRoutesPermitted(_ permitted: Bool) async {
        allRoutesPermitted = permitted
        await applyPolicy()
    }

    public func setLANPermitted(_ permitted: Bool) async {
        lanPermitted = permitted
        await applyPolicy()
    }

    public func routeCount() -> Int { routes.count }

    private func applyPolicy() async {
        for route in routes.values {
            await route.setPermitted(isPermitted(kind: route.kind))
        }
    }

    private func isPermitted(kind: TransportKind) -> Bool {
        allRoutesPermitted && (kind != .local || lanPermitted)
    }
}

/// Owns the route-candidate registration for a transport that has already
/// completed its transport-specific authentication.
public actor AuthenticatedTransportRouteOwner: HostManagedRoute {
    public nonisolated let id: TransportID
    public nonisolated let kind: TransportKind

    private let transport: any BeakrNetTransport
    private let coordinator: PeerRouteCoordinator
    private let driver: SessionDeliveryDriver
    private let incomingEnvelopeSink: ProfileConnectionRegistry.IncomingEnvelopeSink
    private let deliveryAcknowledgementSink: ProfileConnectionRegistry.DeliveryAcknowledgementSink
    private let deliveryAcknowledgementCommit: ProfileConnectionRegistry.DeliveryAcknowledgementCommit
    private let peerLifecycleSink: ProfileConnectionRegistry.PeerLifecycleSink
    private let peerNetworkInfoChanged: @Sendable () async -> Void
    private var reportedNetworkInfo: (info: PeerNetworkInfo, receivedAt: Date)?
    private var activeGeneration: UInt64?
    private var receiveTask: Task<Void, Never>?
    private let capabilityContext: LogicalChannelCapabilityNegotiator.Context?
    private var capabilityNegotiator: LogicalChannelCapabilityNegotiator?
    private let logicalChannelState: LogicalDataChannelState?
    private let logicalChannelDataSink: @Sendable (UUID, Data) async -> Void
    private var logicalChannelRoute: UUID?

    public init(
        transport: any BeakrNetTransport,
        coordinator: PeerRouteCoordinator,
        driver: SessionDeliveryDriver,
        incomingEnvelopeSink: @escaping ProfileConnectionRegistry.IncomingEnvelopeSink = { _ in false },
        deliveryAcknowledgementSink: @escaping ProfileConnectionRegistry.DeliveryAcknowledgementSink = { _ in },
        deliveryAcknowledgementCommit: @escaping ProfileConnectionRegistry.DeliveryAcknowledgementCommit = { _, _ in .notHandled },
        peerLifecycleSink: @escaping ProfileConnectionRegistry.PeerLifecycleSink = { _, _ in },
        peerNetworkInfoChanged: @escaping @Sendable () async -> Void = {},
        capabilitySession: BeakrNetSession? = nil,
        logicalChannelState: LogicalDataChannelState? = nil,
        logicalChannelDataSink: @escaping @Sendable (UUID, Data) async -> Void = { _, _ in }
    ) async {
        id = await transport.id
        kind = await transport.kind
        self.transport = transport
        self.coordinator = coordinator
        self.driver = driver
        self.incomingEnvelopeSink = incomingEnvelopeSink
        self.deliveryAcknowledgementSink = deliveryAcknowledgementSink
        self.deliveryAcknowledgementCommit = deliveryAcknowledgementCommit
        self.peerLifecycleSink = peerLifecycleSink
        self.peerNetworkInfoChanged = peerNetworkInfoChanged
        self.logicalChannelState = logicalChannelState
        self.logicalChannelDataSink = logicalChannelDataSink
        if let session = capabilitySession {
            capabilityContext = await LogicalChannelCapabilityNegotiator.Context(
                networkID: session.networkID, sessionID: session.id,
                localNodeID: session.localNodeID, remoteNodeID: session.remoteNodeID)
        } else {
            capabilityContext = nil
        }
    }

    public func setPermitted(_ permitted: Bool) async {
        if permitted {
            guard activeGeneration == nil else { return }
            let generation = await coordinator.beginCandidate(
                transportID: id,
                kind: kind,
                capabilities: await transport.capabilities
            )
            guard await coordinator.candidateAuthenticated(
                transportID: id,
                generation: generation
            ), await coordinator.candidateReady(
                transportID: id,
                generation: generation
            ) else {
                _ = await coordinator.removeCandidate(
                    transportID: id,
                    generation: generation,
                    reason: .authenticationRejected
                )
                return
            }
            await driver.register(transport, generation: generation)
            activeGeneration = generation
            let negotiator = capabilityContext.map { LogicalChannelCapabilityNegotiator(transport: transport, context: $0) }
            capabilityNegotiator = negotiator
            let channelRoute = UUID()
            logicalChannelRoute = channelRoute
            await negotiator?.start()
            guard activeGeneration == generation else { await negotiator?.close(); return }
            let transportID = id
            receiveTask = Task { [transport, driver, incomingEnvelopeSink, deliveryAcknowledgementSink, deliveryAcknowledgementCommit, peerLifecycleSink] in
                while !Task.isCancelled, let envelope = await transport.receive() {
                    guard let result = try? await driver.receive(
                        envelope,
                        receivedOn: transportID,
                        generation: generation
                    ) else { continue }

                    if negotiator != nil, envelope.payloadType == LogicalChannelCapabilityCodec.payloadType {
                        if result.acceptance == .accepted || result.acceptance == .duplicate,
                           self.activeGeneration == generation {
                            await negotiator?.receive(envelope)
                        }
                        continue
                    }

                    if let state = self.logicalChannelState, envelope.payloadType == LogicalDataChannelCodec.payloadType {
                        guard result.acceptance == .accepted || result.acceptance == .duplicate,
                              self.activeGeneration == generation,
                              let binding = await negotiator?.channelBinding(),
                              let context = self.capabilityContext,
                              state.networkID == context.networkID, state.localNodeID == context.localNodeID,
                              state.peerNodeID == context.remoteNodeID,
                              let frame = try? LogicalDataChannelCodec().decode(envelope: envelope),
                              frame.binding == binding else { continue }
                        do {
                            try await state.attach(route: channelRoute)
                            guard self.activeGeneration == generation, self.logicalChannelRoute == channelRoute else {
                                try? await state.disconnect(route: channelRoute)
                                continue
                            }
                            let message = frame.message
                            let outcome = try await state.receive(message, network: envelope.networkID,
                                peer: envelope.sourceNodeID, route: channelRoute)
                            guard self.activeGeneration == generation, !Task.isCancelled else { continue }
                            if let data = outcome.data, case .data(let channel, _, _) = message {
                                await self.logicalChannelDataSink(channel, data)
                            }
                            if let response = outcome.response, self.activeGeneration == generation {
                                try await self.submitChannelWithDeadline(response, state: state, route: channelRoute,
                                    context: context, generation: generation, binding: binding)
                            }
                        } catch { continue }
                        continue
                    }

                    if envelope.payloadType == DeliveryAcknowledgement.payloadType {
                        guard let acknowledgement = try? JSONDecoder().decode(
                            DeliveryAcknowledgement.self,
                            from: envelope.payload
                        ) else { continue }
                        let processed = await driver.acknowledgeAfterCommit(
                            acknowledgement, outerEnvelope: envelope, acceptance: result.acceptance,
                            receivedOn: transportID, generation: generation, commit: deliveryAcknowledgementCommit
                        )
                        if case .legacyAccepted = processed {
                            await deliveryAcknowledgementSink(acknowledgement)
                        }
                        continue
                    }

                    if envelope.payloadType == ControlMessageType.peerNetworkInfo.rawValue {
                        if result.acceptance == .accepted,
                           case .peerNetworkInfo(let header, let info) = try? ControlCodec().decode(envelope: envelope),
                           header.context == ControlContext(networkID: envelope.networkID, sourceNodeID: envelope.sourceNodeID, destinationNodeID: envelope.destinationNodeID, sessionID: envelope.sessionID),
                           self.activeGeneration == generation {
                            let changed = self.reportedNetworkInfo?.info != info
                                || self.peerReportedIPv4Address() != info.ipv4Address
                            self.reportedNetworkInfo = (info, Date())
                            if changed { await self.peerNetworkInfoChanged() }
                        }
                        continue
                    }

                    if envelope.payloadType == ControlMessageType.peerLifecycle.rawValue,
                       case .peerLifecycle(_, let notice) = try? ControlCodec().decode(envelope: envelope) {
                        await peerLifecycleSink(envelope.sourceNodeID, notice)
                        continue
                    }

                    // Session replay acceptance precedes application persistence. A
                    // duplicate may be a retry of an earlier failed save, so it must
                    // revisit the idempotent sink before we can acknowledge it.
                    guard result.acceptance == .accepted || result.acceptance == .duplicate,
                          await incomingEnvelopeSink(envelope),
                          self.activeGeneration == generation,
                          !Task.isCancelled else { continue }
                    if let acknowledgement = result.acknowledgement,
                       let payload = try? JSONEncoder().encode(acknowledgement) {
                        let acknowledgementEnvelope = BeakrNetEnvelope(
                            networkID: acknowledgement.networkID,
                            sessionID: acknowledgement.sessionID,
                            sourceNodeID: envelope.destinationNodeID,
                            destinationNodeID: envelope.sourceNodeID,
                            sequenceNumber: envelope.sequenceNumber,
                            channel: .control,
                            deliveryPolicy: DeliveryPolicy(durability: .ephemeral),
                            payloadType: DeliveryAcknowledgement.payloadType,
                            payload: payload
                        )
                        try? await transport.send(acknowledgementEnvelope)
                    }
                }
                if self.activeGeneration == generation {
                    await negotiator?.close()
                    try? await self.logicalChannelState?.disconnect(route: channelRoute)
                }
            }
        } else if let generation = activeGeneration {
            activeGeneration = nil
            let negotiator = capabilityNegotiator
            capabilityNegotiator = nil
            let channelRoute = logicalChannelRoute
            logicalChannelRoute = nil
            await negotiator?.close()
            if let channelRoute { try? await logicalChannelState?.disconnect(route: channelRoute) }
            reportedNetworkInfo = nil
            receiveTask?.cancel()
            receiveTask = nil
            await driver.unregister(transportID: id, generation: generation)
            _ = await coordinator.removeCandidate(
                transportID: id,
                generation: generation,
                reason: .withdrawn
            )
        }
    }

    public func peerReportedIPv4Address(now: Date = Date()) -> String? {
        guard activeGeneration != nil, let report = reportedNetworkInfo,
              now.timeIntervalSince(report.receivedAt) < 20 else { return nil }
        return report.info.ipv4Address
    }

    public func generation() -> UInt64? { activeGeneration }

    public func logicalChannelCapabilityStatus() async -> LogicalChannelCapabilityStatus {
        guard let generation = activeGeneration, let capabilityNegotiator else { return .inactive }
        let status = await capabilityNegotiator.status
        guard activeGeneration == generation, self.capabilityNegotiator === capabilityNegotiator else { return .inactive }
        return status
    }

    public func openLogicalDataChannel() async throws -> UUID {
        let (state, route, generation, context, binding) = try await channelAdmission()
        let (channel, message) = try await state.open(route: route)
        guard case .open(_, let request) = message else { throw LogicalDataChannelState.Failure.invalidState }
        expirePendingChannel(channel, request: request, state: state, route: route, generation: generation)
        do { try await submitChannelWithDeadline(message, state: state, route: route, context: context, generation: generation, binding: binding) }
        catch { try? await state.submissionFailed(channel: channel, request: request, route: route); throw error }
        let status = await state.status(channel: channel)
        guard status == .opening || status == .open else { throw LogicalDataChannelState.Failure.unavailable }
        return channel
    }

    public func sendLogicalData(_ body: Data, channel: UUID) async throws {
        let (state, route, generation, context, binding) = try await channelAdmission()
        let message = try await state.send(body, channel: channel, route: route)
        try await submitChannelWithDeadline(message, state: state, route: route, context: context, generation: generation, binding: binding)
    }

    public func closeLogicalDataChannel(_ channel: UUID) async throws {
        let (state, route, generation, context, binding) = try await channelAdmission()
        let message = try await state.close(channel: channel, route: route)
        guard case .close(_, let request) = message else { throw LogicalDataChannelState.Failure.invalidState }
        expirePendingChannel(channel, request: request, state: state, route: route, generation: generation)
        do { try await submitChannelWithDeadline(message, state: state, route: route, context: context, generation: generation, binding: binding) }
        catch { try? await state.submissionFailed(channel: channel, request: request, route: route); throw error }
        let status = await state.status(channel: channel)
        guard status == .closing || status == .closed else { throw LogicalDataChannelState.Failure.unavailable }
    }

    public enum ReconciliationSubmission: Equatable, Sendable {
        case submitted
        case failed(LogicalDataChannelState.Failure)
        case unclassifiedFailure
    }

    /// Attempts each currently suspended channel once on this route. Results are
    /// local submission outcomes; neither submission nor an empty snapshot is
    /// evidence that a peer accepted reconciliation. The snapshot may go stale.
    public func reconcileSuspendedLogicalDataChannels() async throws -> [UUID: ReconciliationSubmission] {
        let (state, route, generation, _, _) = try await channelAdmission()
        let channels = await state.suspendedChannels().sorted { $0.uuidString < $1.uuidString }
        var results: [UUID: ReconciliationSubmission] = [:]
        for channel in channels {
            guard activeGeneration == generation, logicalChannelRoute == route else {
                results[channel] = .failed(.staleRoute)
                continue
            }
            do {
                try await reconcileLogicalDataChannel(channel)
                results[channel] = .submitted
            } catch let failure as LogicalDataChannelState.Failure {
                results[channel] = .failed(failure)
            } catch {
                results[channel] = .unclassifiedFailure
            }
        }
        return results
    }

    public func reconcileLogicalDataChannel(_ channel: UUID) async throws {
        let (state, route, generation, context, binding) = try await channelAdmission()
        let message = try await state.reconcile(channel: channel, route: route)
        Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard self.activeGeneration == generation, self.logicalChannelRoute == route else { return }
            try? await state.reconciliationFailed(channel: channel, route: route)
        }
        do {
            try await submitChannelWithDeadline(message, state: state, route: route, context: context, generation: generation, binding: binding)
        } catch {
            try? await state.reconciliationFailed(channel: channel, route: route)
            throw error
        }
        let status = await state.status(channel: channel)
        guard status == .reconciling || status == .open else { throw LogicalDataChannelState.Failure.unavailable }
    }

    private func channelAdmission() async throws -> (LogicalDataChannelState, UUID, UInt64, LogicalChannelCapabilityNegotiator.Context, Data) {
        guard let generation = activeGeneration, let route = logicalChannelRoute,
              let state = logicalChannelState, let context = capabilityContext,
              state.networkID == context.networkID, state.localNodeID == context.localNodeID,
              state.peerNodeID == context.remoteNodeID,
              let negotiator = capabilityNegotiator, let binding = await negotiator.channelBinding(),
              activeGeneration == generation else { throw LogicalDataChannelState.Failure.unavailable }
        try await state.attach(route: route)
        guard activeGeneration == generation, logicalChannelRoute == route else {
            try? await state.disconnect(route: route)
            throw LogicalDataChannelState.Failure.staleRoute
        }
        return (state, route, generation, context, binding)
    }

    private func expirePendingChannel(_ channel: UUID, request: UUID, state: LogicalDataChannelState, route: UUID, generation: UInt64) {
        Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard self.activeGeneration == generation, self.logicalChannelRoute == route else { return }
            try? await state.submissionFailed(channel: channel, request: request, route: route)
        }
    }

    private func submitChannelMessage(_ message: LogicalDataChannelMessage,
                                      state: LogicalDataChannelState, route: UUID,
                                      context: LogicalChannelCapabilityNegotiator.Context, generation: UInt64, binding: Data) async throws {
        guard activeGeneration == generation else { throw LogicalDataChannelState.Failure.staleRoute }
        let envelope = try logicalChannelEnvelope(message, context: context, binding: binding)
        let token = try await state.admitSubmission(route: route, message: message)
        do {
            try await transport.send(envelope)
            await state.finishSubmission(token)
        } catch {
            await state.finishSubmission(token)
            throw error
        }
    }

    /// A timeout bounds the caller's wait, not the lifetime or outcome of an
    /// already admitted send. The actor's admission limit bounds such sends.
    private func submitChannelWithDeadline(_ message: LogicalDataChannelMessage,
                                      state: LogicalDataChannelState, route: UUID,
                                      context: LogicalChannelCapabilityNegotiator.Context, generation: UInt64, binding: Data) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let completion = ChannelSubmissionCompletion(continuation)
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                completion.resolve(.failure(LogicalDataChannelState.Failure.submissionUncertain))
            }
            Task {
                defer { deadline.cancel() }
                do {
                    try await self.submitChannelMessage(message, state: state, route: route, context: context, generation: generation, binding: binding)
                    completion.resolve(.success(()))
                } catch { completion.resolve(.failure(error)) }
            }
        }
    }

    private func logicalChannelEnvelope(_ message: LogicalDataChannelMessage,
                                        context: LogicalChannelCapabilityNegotiator.Context, binding: Data) throws -> BeakrNetEnvelope {
        BeakrNetEnvelope(networkID: context.networkID, sessionID: context.sessionID,
            sourceNodeID: context.localNodeID, destinationNodeID: context.remoteNodeID, sequenceNumber: 0,
            channel: .data, representation: .full, deliveryPolicy: DeliveryPolicy(durability: .ephemeral),
            payloadType: LogicalDataChannelCodec.payloadType, payload: try LogicalDataChannelCodec().encode(message, binding: binding))
    }
}
