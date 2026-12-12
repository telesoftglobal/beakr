import Foundation
import OSLog
import Network
import BeakrNetAuthority
import BeakrNetCore
import BeakrNetControl
import BeakrNetData
import BeakrNetHost
import BeakrNetSecurity

struct ApplicationChannelPreparationFailure: Error {
    let cause: any Error
    let withdrawalFailure: (any Error)?
}

/// Closes admission before waiting for admitted local work.
/// Operations must not include network I/O; shutdown waits for them to finish.
actor LocalWorkFence {
    private var open = true
    private var inFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func perform(_ operation: @Sendable () async -> Void) async -> Bool {
        guard open else { return false }
        inFlight += 1
        await operation()
        inFlight -= 1
        if inFlight == 0 {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
        return true
    }

    func performResult<Value: Sendable>(_ operation: @Sendable () async -> Value) async -> Value? {
        guard open else { return nil }
        inFlight += 1
        let result = await operation()
        inFlight -= 1
        if inFlight == 0 {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
        return result
    }

    func closeAndDrain() async {
        open = false
        guard inFlight > 0 else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func isOpen() -> Bool { open }
}

/// Labels remain searchable in exported logs; severity drives Xcode's filtering.
nonisolated enum BeakrDiagnosticLevel: Sendable {
    case debug, info, failure, retry, recovered
}

nonisolated enum BeakrDiagnosticLog {
    static let connectivity = Logger(subsystem: "net.beakr.app", category: "Connectivity")
    static let enrollment = Logger(subsystem: "net.beakr.app", category: "Enrollment")
    static let runtime = Logger(subsystem: "net.beakr.app", category: "Runtime")
    static let delivery = Logger(subsystem: "net.beakr.app", category: "Delivery")
    static let runID = UUID()
    static let lifecycleJournal = RuntimeTraceJournal { event in
        // Only fixed stage/outcome labels and numeric timing are public.
        // Correlation/profile/peer identifiers stay private in persisted logs.
        guard let data = try? JSONEncoder().encode(event),
              let encoded = String(data: data, encoding: .utf8) else { return }
        let duration = event.durationMilliseconds.map { String($0) } ?? "unavailable"
        let parent = event.context.parentOperationID?.uuidString ?? "none"
        runtime.debug("[LIFECYCLE] \(beakrConsolePlatformPrefix(), privacy: .public) pid=\(ProcessInfo.processInfo.processIdentifier) run=\(event.context.runID.uuidString, privacy: .public) operation=\(event.context.operationID.uuidString, privacy: .public) parent=\(parent, privacy: .public) generation=\(event.context.generation) sequence=\(event.sequence) stage=\(event.stage.rawValue, privacy: .public) outcome=\(event.outcome.rawValue, privacy: .public) elapsedMs=\(event.elapsedMilliseconds) durationMs=\(duration, privacy: .public) event=\(encoded, privacy: .private)")
    }

    static func emit(_ message: String, level: BeakrDiagnosticLevel = .debug, logger: Logger) {
        // Diagnostic details may include device names, URLs, or error descriptions.
        // Keep those private in persisted logs; markers remain public and filterable.
        switch level {
        case .debug: logger.debug("[TRACE] \(message, privacy: .private)")
        case .info: logger.info("[INFO] \(message, privacy: .private)")
        case .failure: logger.error("🔴 [FAIL] \(message, privacy: .private)")
        case .retry: logger.notice("[RETRY] \(message, privacy: .private)")
        case .recovered: logger.notice("[RECOVERED] \(message, privacy: .private)")
        }
    }
}

// Runtime-scoped, so late callbacks cannot affect a different selected network.
nonisolated final class PeerTLSHealthMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var failedEndpoints: Set<BonjourEndpointID> = []
    private var subscribers: [UUID: AsyncStream<Int>.Continuation] = [:]

    func observe(endpoint: BonjourEndpointID, trusted: Bool) {
        lock.withLock {
            if trusted { failedEndpoints.remove(endpoint) }
            else { failedEndpoints.insert(endpoint) }
            for subscriber in subscribers.values { subscriber.yield(failedEndpoints.count) }
        }
    }

    func updates() -> AsyncStream<Int> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            subscribers[id] = continuation
            continuation.yield(failedEndpoints.count)
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { _ = self.subscribers.removeValue(forKey: id) }
        }
        return stream
    }
}

private actor LocalNetworkInfoReport {
    private(set) var address: String?
    func update(_ address: String?) { self.address = address }
}

/// Each runtime owns its monitor so callbacks from a stopped runtime cannot
/// overwrite the next runtime's permission state.
nonisolated final class LocalNetworkPermissionMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var deniedComponents: Set<String> = []
    private var continuations: [UUID: AsyncStream<Bool>.Continuation] = [:]

    var isDenied: Bool { lock.withLock { !deniedComponents.isEmpty } }

    func observe(_ diagnostic: BonjourDiagnostic) {
        lock.withLock {
            let wasDenied = !deniedComponents.isEmpty
            switch diagnostic {
            case .permissionDenied(let component): deniedComponents.insert(component)
            case .browserState(.ready): deniedComponents.remove("browser")
            case .listenerState(.ready): deniedComponents.remove("listener")
            default: return
            }
            let denied = !deniedComponents.isEmpty
            if denied != wasDenied {
                for continuation in continuations.values { continuation.yield(denied) }
            }
        }
    }

    func updates() -> AsyncStream<Bool> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            continuations[id] = continuation
            continuation.yield(!deniedComponents.isEmpty)
        }
        continuation.onTermination = { [weak self] _ in
            self?.removeContinuation(id)
        }
        return stream
    }

    private func removeContinuation(_ id: UUID) {
        lock.withLock { _ = continuations.removeValue(forKey: id) }
    }
}

enum ApplicationLANRuntimeError: Error, Equatable {
    case missingRevocationSnapshot
    case missingMembershipSnapshot
    case localMembershipRemoved
    case alreadyRunning
    case notRunning
    case diagnosticCapacity
}

enum ApplicationChannelProvisionError: Error, Equatable { case invalidAttachment, alreadyConfigured, configurationInterrupted }

enum ApplicationLogicalChannelAvailability: Equatable {
    case routeUnavailable, negotiating, available(UInt16), unavailable
}

enum ApplicationChannelReconciliationResult: Equatable {
    case routeUnavailable
    case attempted([UUID: AuthenticatedTransportRouteOwner.ReconciliationSubmission], ownerCurrent: Bool)
    case failed(LogicalDataChannelState.Failure, ownerCurrent: Bool)
    case unclassifiedFailure(ownerCurrent: Bool)
}

enum ChannelProvisionWithdrawalOutcome: Equatable {
    case stale
    case replacedDuringStop
    case withdrawn
}

struct ChannelProvisionWithdrawalFailure: Error {
    /// LAN has stopped; the provision remains configured for explicit recovery.
    let cause: any Error
}

actor ApplicationLANRuntimeManager: ApplicationLANRuntimeManaging, OutgoingProvenanceMessagingService {
    static let remembersPreviouslyConnectedDevicesKey = "net.beakr.settings.remembersPreviouslyConnectedDevices"
    private let inbox: ApplicationMessageInbox
    private var logicalChannelProvision: LogicalChannelRouteProvision?
    private let runtimeFactoryOverride: (@Sendable (ProfileConnectionRegistry, @escaping @Sendable (NodeID) async -> SessionID?, @escaping ProfileAcceptedPeerResolver) throws -> ProfileBonjourRuntimeService)?
    private let deliveryUpdates: ApplicationDeliveryUpdates
    private let mailboxMetadataAttachment: @MainActor @Sendable (URL?, UUID) -> Void
    private let mailboxInboxAttachment: @MainActor @Sendable (InboxAttachmentToken, UUID) -> Void
    private let mailboxQueueReconciliation: @MainActor @Sendable (PersistentDataState, UUID) async -> Void
    private var runtime: ProfileBonjourRuntimeService?
    private var acknowledgementFence: LocalWorkFence?
    private var diagnosticAttachmentID: UUID?
    private var inboxDiagnosticGeneration: UUID?
    private var attachmentFence: LocalWorkFence?
    private var trustPreparationFence: LocalWorkFence?
    private let beforeInboxAttachment: @Sendable () async -> Void
    private let replayDiagnosticsStopping: @Sendable (UUID, UUID) -> Void
    private let startupTrustMaintenanceOverride: ProfileTrustMaintenanceController?
    private let startupTrustMaintenanceFactory: (@Sendable (ApplicationProfileRuntime) async throws -> ProfileTrustMaintenanceController)?
    private let beforeMembershipRestoreActivation: (@Sendable () async -> Void)?
    private let beforeLANOwnership: (@Sendable () async -> Void)?
    private let afterChannelProvision: (@Sendable (LogicalChannelRouteProvision) async -> Void)?
    private let afterStopAdmission: (@Sendable () async -> Void)?
    private var isStarting = false
    private var startupOwner: UUID?
    private var isConfiguringChannelProvision = false
    private var startupWaiters: [CheckedContinuation<Void, Never>] = []
    private var ownedLAN: (ProfileLANOwnership, ProfileLANOwnership.LANLease)?
    private var isStopping = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var lifecycleGeneration: UInt64 = 0
    private var lifecycleTrace: RuntimeLifecycleTrace?
    private var tlsHealthMonitor = PeerTLSHealthMonitor()
    private var permissionMonitor = LocalNetworkPermissionMonitor()
    private var routePolicy: ProfileRoutePolicyController?
    private var trustMaintenance: ProfileTrustMaintenanceController?
    private var membership: ProfileMembershipDirectory?
    private var messaging: PersistentHostMessagingService?
    private var connections: ProfileConnectionRegistry?
    private let statusPermissions: SharedStatusPermissionCoordinator?
    private var sharedStatus: SharedStatusRuntime?
    private var statusPeersTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?
    private var deliveryTask: Task<Void, Never>?
    private var networkInfoTask: Task<Void, Never>?
    private var provenanceContext: MessageProvenanceContext?
    private var memberMetadataURL: URL?
    private var memberMetadata: [UUID: NetworkMemberMetadata] = [:]
    private var disconnectDiagnostics: PeerDisconnectDiagnosticTracker?
    private var remembersPreviouslyConnectedDevices: Bool

    init(
        inbox: ApplicationMessageInbox = ApplicationMessageInbox(),
        logicalChannelProvision: LogicalChannelRouteProvision? = nil,
        runtimeFactoryOverride: (@Sendable (ProfileConnectionRegistry, @escaping @Sendable (NodeID) async -> SessionID?, @escaping ProfileAcceptedPeerResolver) throws -> ProfileBonjourRuntimeService)? = nil,
        deliveryUpdates: ApplicationDeliveryUpdates = ApplicationDeliveryUpdates(),
        statusPermissions: SharedStatusPermissionCoordinator? = nil,
        mailboxMetadataAttachment: @escaping @MainActor @Sendable (URL?, UUID) -> Void = { _, _ in },
        mailboxInboxAttachment: @escaping @MainActor @Sendable (InboxAttachmentToken, UUID) -> Void = { _, _ in },
        mailboxQueueReconciliation: @escaping @MainActor @Sendable (PersistentDataState, UUID) async -> Void = { _, _ in },
        acknowledgementFence: LocalWorkFence? = nil,
        attachmentFence: LocalWorkFence? = nil,
        trustPreparationFence: LocalWorkFence? = nil,
        trustMaintenance: ProfileTrustMaintenanceController? = nil,
        messaging: PersistentHostMessagingService? = nil,
        provenanceContext: MessageProvenanceContext? = nil,
        startupTrustMaintenanceOverride: ProfileTrustMaintenanceController? = nil,
        startupTrustMaintenanceFactory: (@Sendable (ApplicationProfileRuntime) async throws -> ProfileTrustMaintenanceController)? = nil,
        beforeMembershipRestoreActivation: (@Sendable () async -> Void)? = nil,
        beforeLANOwnership: (@Sendable () async -> Void)? = nil,
        afterChannelProvision: (@Sendable (LogicalChannelRouteProvision) async -> Void)? = nil,
        afterStopAdmission: (@Sendable () async -> Void)? = nil,
        beforeInboxAttachment: @escaping @Sendable () async -> Void = {},
        replayDiagnosticsStopping: @escaping @Sendable (UUID, UUID) -> Void = { _, _ in }
    ) {
        self.logicalChannelProvision = logicalChannelProvision
        self.runtimeFactoryOverride = runtimeFactoryOverride
        self.attachmentFence = attachmentFence
        self.trustPreparationFence = trustPreparationFence
        self.trustMaintenance = trustMaintenance
        self.messaging = messaging
        self.provenanceContext = provenanceContext
        self.beforeInboxAttachment = beforeInboxAttachment
        self.replayDiagnosticsStopping = replayDiagnosticsStopping
        self.startupTrustMaintenanceOverride = startupTrustMaintenanceOverride
        self.startupTrustMaintenanceFactory = startupTrustMaintenanceFactory
        self.beforeMembershipRestoreActivation = beforeMembershipRestoreActivation
        self.beforeLANOwnership = beforeLANOwnership
        self.afterChannelProvision = afterChannelProvision
        self.afterStopAdmission = afterStopAdmission
        self.acknowledgementFence = acknowledgementFence
        self.statusPermissions = statusPermissions
        self.inbox = inbox
        self.deliveryUpdates = deliveryUpdates
        self.mailboxMetadataAttachment = mailboxMetadataAttachment
        self.mailboxInboxAttachment = mailboxInboxAttachment
        self.mailboxQueueReconciliation = mailboxQueueReconciliation
        self.remembersPreviouslyConnectedDevices = UserDefaults.standard.object(
            forKey: Self.remembersPreviouslyConnectedDevicesKey
        ) as? Bool ?? true
    }

    /// Configure the next LAN start after an explicit peer grant. Existing
    /// registries and routes retain their original provision until stopped.
    func configureLogicalChannelProvision(_ provision: LogicalChannelRouteProvision?) throws {
        guard runtime == nil, !isStarting, !isStopping, !isConfiguringChannelProvision else { throw ApplicationLANRuntimeError.alreadyRunning }
        logicalChannelProvision = provision
    }

    /// Clears a stopped provision as part of a selected-profile transition.
    func clearStoppedChannelProvision() async throws {
        try configureLogicalChannelProvision(nil)
    }

    /// Clears only the specified stopped provision. A delayed cleanup cannot
    /// remove a replacement writer installed by a later workflow.
    @discardableResult
    func clearLogicalChannelProvision(ifWriter writer: LogicalChannelStoreWriter) throws -> Bool {
        guard runtime == nil, !isStarting, !isStopping, !isConfiguringChannelProvision else {
            throw ApplicationLANRuntimeError.alreadyRunning
        }
        guard logicalChannelProvision?.writer === writer else { return false }
        logicalChannelProvision = nil
        return true
    }

    /// Clears only the exact stopped configuration. A renewed provision may
    /// reuse the same writer, so callers holding a provision should prefer its ID.
    @discardableResult
    func clearLogicalChannelProvision(ifProvisionID id: UUID) throws -> Bool {
        guard runtime == nil, !isStarting, !isStopping, !isConfiguringChannelProvision else {
            throw ApplicationLANRuntimeError.alreadyRunning
        }
        try Task.checkCancellation()
        guard logicalChannelProvision?.id == id else { return false }
        logicalChannelProvision = nil
        return true
    }

    /// Keep configuration admission closed through withdrawal. A renewed
    /// provision can reuse its predecessor's writer, so compare provision IDs.
    func withdrawLogicalChannelProvision(
        _ provision: LogicalChannelRouteProvision,
        peer: NodeID,
        attachment: ApplicationChannelStoreAttachment
    ) async throws -> Bool {
        guard runtime == nil, !isStarting, !isStopping, !isConfiguringChannelProvision else {
            throw ApplicationLANRuntimeError.alreadyRunning
        }
        guard logicalChannelProvision?.id == provision.id else { return false }
        isConfiguringChannelProvision = true
        defer { isConfiguringChannelProvision = false }
        guard await attachment.owns(provision.writer) else { throw ApplicationChannelProvisionError.invalidAttachment }
        guard try await attachment.withdraw(peer: peer, ifProvisionID: provision.id) else { return false }
        logicalChannelProvision = nil
        return true
    }

    /// Stops and withdraws only the exact configured grant. Configuration and
    /// startup admission remain closed until local withdrawal has completed.
    /// A replacement during stop is reported separately because LAN was stopped.
    func stopAndWithdrawLogicalChannelProvision(
        _ provision: LogicalChannelRouteProvision,
        peer: NodeID,
        attachment: ApplicationChannelStoreAttachment
    ) async throws -> ChannelProvisionWithdrawalOutcome {
        guard !isStarting, !isStopping, !isConfiguringChannelProvision else {
            throw ApplicationLANRuntimeError.alreadyRunning
        }
        guard logicalChannelProvision?.id == provision.id else { return .stale }
        try Task.checkCancellation()
        isConfiguringChannelProvision = true
        defer { isConfiguringChannelProvision = false }
        guard await attachment.owns(provision, peer: peer) else { return .stale }
        try Task.checkCancellation()
        await stop()
        let withdrawn: Bool
        do {
            withdrawn = try await attachment.withdraw(peer: peer, ifProvisionID: provision.id)
        } catch {
            throw ChannelProvisionWithdrawalFailure(cause: error)
        }
        guard withdrawn else { return .replacedDuringStop }
        logicalChannelProvision = nil
        return .withdrawn
    }

    /// Prepares one explicit grant for the next LAN start. A failed preparation
    /// withdraws its grant but retains the attachment and its committed queue.
    func prepareLogicalChannelProvision(
        peer: NodeID,
        profileRuntime: ApplicationProfileRuntime,
        drainResult: @escaping @Sendable (LogicalChannelStoreWriter.DrainResult) async -> Void
    ) async throws -> LogicalChannelRouteProvision {
        try await installLogicalChannelProvision(peer: peer, profileRuntime: profileRuntime) { attachment in
            try await attachment.provision(peer: peer, drainResult: drainResult)
        }
    }

    /// Prepares under a reservation held by the caller through startup handoff.
    func prepareReservedLogicalChannelProvision(
        peer: NodeID,
        profileRuntime: ApplicationProfileRuntime,
        reservation: ProfileLANOwnership.ActivationReservation,
        reportCleanup: Bool = false,
        drainResult: @escaping @Sendable (LogicalChannelStoreWriter.DrainResult) async -> Void
    ) async throws -> LogicalChannelRouteProvision {
        try await installLogicalChannelProvision(peer: peer, profileRuntime: profileRuntime, reservation: reservation,
                                                 reportCleanup: reportCleanup) { attachment in
            try await attachment.provision(peer: peer, drainResult: drainResult)
        }
    }

    /// Explicitly renews the same peer's retained grant and original callback.
    /// This configures a future LAN start; it does not start LAN.
    func renewLogicalChannelProvision(
        peer: NodeID,
        profileRuntime: ApplicationProfileRuntime
    ) async throws -> LogicalChannelRouteProvision {
        try await installLogicalChannelProvision(peer: peer, profileRuntime: profileRuntime) { attachment in
            try await attachment.renewProvision(peer: peer)
        }
    }

    func renewReservedLogicalChannelProvision(
        peer: NodeID,
        profileRuntime: ApplicationProfileRuntime,
        reservation: ProfileLANOwnership.ActivationReservation,
        reportCleanup: Bool = false
    ) async throws -> LogicalChannelRouteProvision {
        try await installLogicalChannelProvision(peer: peer, profileRuntime: profileRuntime, reservation: reservation,
                                                 reportCleanup: reportCleanup) { attachment in
            try await attachment.renewProvision(peer: peer)
        }
    }

    private func installLogicalChannelProvision(
        peer: NodeID,
        profileRuntime: ApplicationProfileRuntime,
        reservation: ProfileLANOwnership.ActivationReservation? = nil,
        reportCleanup: Bool = false,
        makeProvision: (ApplicationChannelStoreAttachment) async throws -> LogicalChannelRouteProvision
    ) async throws -> LogicalChannelRouteProvision {
        guard runtime == nil, !isStarting, !isStopping, !isConfiguringChannelProvision else {
            throw ApplicationLANRuntimeError.alreadyRunning
        }
        guard logicalChannelProvision == nil else { throw ApplicationChannelProvisionError.alreadyConfigured }
        guard let attachment = profileRuntime.channelStoreAttachment else { throw ApplicationChannelProvisionError.invalidAttachment }
        try Task.checkCancellation()
        isConfiguringChannelProvision = true
        defer { isConfiguringChannelProvision = false }
        let generation = lifecycleGeneration
        if let reservation {
            guard let ownership = profileRuntime.lanOwnership else { throw ApplicationChannelProvisionError.invalidAttachment }
            try await ownership.validateActivation(reservation)
            try Task.checkCancellation()
        }
        let matchingProfile = await attachment.belongs(to: profileRuntime.profile)
        try Task.checkCancellation()
        guard matchingProfile else { throw ApplicationChannelProvisionError.invalidAttachment }
        guard runtime == nil, !isStarting, !isStopping, lifecycleGeneration == generation else {
            throw ApplicationChannelProvisionError.configurationInterrupted
        }
        let provision = try await makeProvision(attachment)
        do {
            if let afterChannelProvision { await afterChannelProvision(provision) }
            try Task.checkCancellation()
            let owned = await attachment.owns(provision)
            try Task.checkCancellation()
            guard owned else { throw ApplicationChannelProvisionError.invalidAttachment }
            if let reservation {
                guard let ownership = profileRuntime.lanOwnership else { throw ApplicationChannelProvisionError.invalidAttachment }
                try await ownership.validateActivation(reservation)
                try Task.checkCancellation()
            }
            guard runtime == nil, !isStarting, !isStopping, lifecycleGeneration == generation else {
                throw ApplicationChannelProvisionError.configurationInterrupted
            }
            logicalChannelProvision = provision
            return provision
        } catch {
            let cause = error
            var withdrawalFailure: (any Error)?
            do {
                if try await !attachment.withdraw(peer: peer, ifProvisionID: provision.id) {
                    withdrawalFailure = ApplicationChannelProvisionError.configurationInterrupted
                }
            }
            catch { withdrawalFailure = error }
            if reportCleanup {
                throw ApplicationChannelPreparationFailure(cause: cause, withdrawalFailure: withdrawalFailure)
            }
            throw cause
        }
    }

    /// Starts ordinary messaging only when no channel provision is configured.
    /// The check and startup admission occur within this manager's actor.
    func startOrdinaryMessaging(
        configuration: DevelopmentAuthorityConfiguration,
        runtime applicationRuntime: ApplicationProfileRuntime,
        displayName: String,
        startupOwner: UUID? = nil
    ) async throws {
        try await start(configuration: configuration, runtime: applicationRuntime, displayName: displayName,
                        activationReservation: nil, requiresNoChannelProvision: true, startupOwner: startupOwner)
    }

    func start(
        configuration: DevelopmentAuthorityConfiguration,
        runtime applicationRuntime: ApplicationProfileRuntime,
        displayName: String
    ) async throws {
        try await start(configuration: configuration, runtime: applicationRuntime,
                        displayName: displayName, activationReservation: nil)
    }

    /// On a successful handoff, the manager owns the resulting lease and drains it
    /// on startup failure or stop. Before handoff, the caller owns the reservation.
    func start(
        configuration: DevelopmentAuthorityConfiguration,
        runtime applicationRuntime: ApplicationProfileRuntime,
        displayName: String,
        activationReservation: ProfileLANOwnership.ActivationReservation?,
        requiresNoChannelProvision: Bool = false,
        startupOwner: UUID? = nil,
        onReservationHandoff: (@Sendable () -> Void)? = nil
    ) async throws {
        guard runtime == nil, !isStarting, !isStopping, !isConfiguringChannelProvision else { throw ApplicationLANRuntimeError.alreadyRunning }
        if requiresNoChannelProvision, logicalChannelProvision != nil { throw ApplicationChannelProvisionError.alreadyConfigured }
        try ProfileConfigurationValidator.validate(profile: applicationRuntime.profile, configuration: configuration)
        guard activationReservation == nil || applicationRuntime.lanOwnership != nil else {
            throw ApplicationChannelProvisionError.invalidAttachment
        }
        isStarting = true
        self.startupOwner = startupOwner ?? UUID()
        do {
            if let beforeLANOwnership { await beforeLANOwnership() }
            // A stopped or cancelled startup must leave a pending reservation
            // with its caller rather than consuming it during shutdown.
            guard !isStopping, !Task.isCancelled else { throw CancellationError() }
            if let ownership = applicationRuntime.lanOwnership {
                let lease: ProfileLANOwnership.LANLease
                if let activationReservation {
                    lease = try await ownership.handoffActivationToLAN(activationReservation)
                } else {
                    lease = try await ownership.acquireLAN()
                }
                ownedLAN = (ownership, lease)
                if activationReservation != nil { onReservationHandoff?() }
            }
            guard !isStopping, !Task.isCancelled else { throw CancellationError() }
            if let logicalChannelProvision {
                guard let attachment = applicationRuntime.channelStoreAttachment,
                      await attachment.owns(logicalChannelProvision) else {
                    throw ApplicationChannelProvisionError.invalidAttachment
                }
            }
            guard !isStopping, !Task.isCancelled else { throw CancellationError() }
            try await startOwned(configuration: configuration, runtime: applicationRuntime, displayName: displayName)
            finishStarting()
        } catch {
            finishStarting()
            if !isStopping { await stop() }
            throw error
        }
    }

    private func finishStarting() {
        isStarting = false
        let waiters = startupWaiters
        startupWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func startOwned(
        configuration: DevelopmentAuthorityConfiguration,
        runtime applicationRuntime: ApplicationProfileRuntime,
        displayName: String
    ) async throws {
        let startID = UUID()
        let startBegan = ContinuousClock.now
        let profileID = applicationRuntime.profile.id.rawValue
        let trace: @Sendable (String) -> Void = { event in
            BeakrDiagnosticLog.emit("profile=\(profileID) start=\(startID) elapsed=\(startBegan.duration(to: .now)) \(event)", logger: BeakrDiagnosticLog.runtime)
        }
        trace("begin")
        defer { trace("return cancelled=\(Task.isCancelled)") }
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        let trustPreparationFence = self.trustPreparationFence ?? LocalWorkFence()
        self.trustPreparationFence = trustPreparationFence
        let attachmentFence = self.attachmentFence ?? LocalWorkFence()
        self.attachmentFence = attachmentFence
        if let previousFence = acknowledgementFence {
            await previousFence.closeAndDrain()
            guard lifecycleGeneration == generation else { throw CancellationError() }
            acknowledgementFence = nil
        }
        let lifecycleTrace = RuntimeLifecycleDiagnostics.current ?? RuntimeLifecycleTrace(
            context: RuntimeTraceContext(runID: BeakrDiagnosticLog.runID,
                                         profileID: applicationRuntime.profile.id.rawValue,
                                         networkID: applicationRuntime.profile.networkID.rawValue,
                                         generation: 0),
            journal: BeakrDiagnosticLog.lifecycleJournal
        )
        self.lifecycleTrace = lifecycleTrace
        let provenanceContext = MessageProvenanceContext(
            profileID: applicationRuntime.profile.id.rawValue,
            authorityID: configuration.credential.claims.issuerID.rawValue,
            authorityEndpoint: configuration.controlPlaneURL.absoluteString,
            localCredentialID: configuration.credential.claims.credentialID
        )
        let memberMetadataURL = applicationRuntime.mailboxMetadataURL?
            .deletingLastPathComponent()
            .appendingPathComponent("network-members.json")
        let memberMetadata: [UUID: NetworkMemberMetadata]
        if remembersPreviouslyConnectedDevices {
            do {
                memberMetadata = try memberMetadataURL.map(NetworkMemberMetadataStore.load) ?? [:]
            } catch {
                memberMetadata = [:]
                BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Members] saved member metadata could not be opened: \(error)", level: .failure, logger: BeakrDiagnosticLog.runtime)
            }
        } else {
            memberMetadata = [:]
        }
        self.provenanceContext = provenanceContext
        let attachmentID = UUID()
        let inboxGeneration = UUID()
        diagnosticAttachmentID = attachmentID
        inboxDiagnosticGeneration = inboxGeneration
        guard await deliveryUpdates.activateDiagnostics(attachmentID: attachmentID) else {
            diagnosticAttachmentID = nil
            inboxDiagnosticGeneration = nil
            throw ApplicationLANRuntimeError.diagnosticCapacity
        }
        guard lifecycleGeneration == generation, !Task.isCancelled, !isStopping else {
            await deliveryUpdates.retireDiagnostics(attachmentID: attachmentID)
            if diagnosticAttachmentID == attachmentID { diagnosticAttachmentID = nil; inboxDiagnosticGeneration = nil }
            throw CancellationError()
        }
        let attached = await attachmentFence.perform { [mailboxMetadataAttachment, mailboxInboxAttachment, mailboxQueueReconciliation, inbox, beforeInboxAttachment] in
            await mailboxMetadataAttachment(applicationRuntime.mailboxMetadataURL, attachmentID)
            await beforeInboxAttachment()
            let token = await inbox.attach(applicationRuntime.dataState, context: provenanceContext, attachmentID: attachmentID,
                                           networkID: applicationRuntime.profile.networkID, diagnosticGeneration: inboxGeneration)
            await mailboxInboxAttachment(token, attachmentID)
            await mailboxQueueReconciliation(applicationRuntime.dataState, attachmentID)
        }
        guard attached, lifecycleGeneration == generation, !Task.isCancelled else { throw CancellationError() }
        let snapshotStore = FileRevocationSnapshotStore(
            fileURL: applicationRuntime.paths.revocationSnapshotURL
        )
        guard let revocationSnapshot = try snapshotStore.loadSnapshot() else {
            throw ApplicationLANRuntimeError.missingRevocationSnapshot
        }
        let revoked = try RevocationVerifier.verify(
            revocationSnapshot,
            trustedAuthorityPublicKey: configuration.authorityPublicKey
        )
        let distributor = RevocationSnapshotDistributor(
            trustedAuthorityPublicKey: configuration.authorityPublicKey
        )
        // Runtime startup may continue from already verified, signed trust state.
        // Bound authority reconciliation so an offline authority does not leave
        // peer discovery waiting on the shared URL session's long timeout.
        _ = try await distributor.publish(revocationSnapshot)
        guard lifecycleGeneration == generation, !isStopping, !Task.isCancelled else { throw CancellationError() }
        let beforeActivation = beforeMembershipRestoreActivation
        let membershipResult: Result<ProfileMembershipDirectory, any Error>? = await trustPreparationFence.performResult {
            do {
                return .success(try await ProfileMembershipDirectory.open(
                    fileURL: applicationRuntime.paths.membershipSnapshotURL,
                    networkID: applicationRuntime.profile.networkID,
                    environment: configuration.credential.claims.environment,
                    trustedAuthorityPublicKey: configuration.authorityPublicKey,
                    revokedCredentialIDs: revoked,
                    beforeRestoreActivation: beforeActivation
                ))
            } catch { return .failure(error) }
        }
        guard let membershipResult else { throw CancellationError() }
        let membership = try membershipResult.get()
        guard lifecycleGeneration == generation, !isStopping, !Task.isCancelled else { throw CancellationError() }
        let trustMaintenance: ProfileTrustMaintenanceController
        if let startupTrustMaintenanceFactory {
            trustMaintenance = try await startupTrustMaintenanceFactory(applicationRuntime)
            guard lifecycleGeneration == generation, !isStopping, !Task.isCancelled else { throw CancellationError() }
        } else if let startupTrustMaintenanceOverride {
            trustMaintenance = startupTrustMaintenanceOverride
        } else {
            let authorityTransport = try configuration.makeTransport(profileID: applicationRuntime.profile.id, requestTimeout: 2)
            let membershipRefresh = ProfileMembershipRefreshController(
                directory: membership,
                requester: ProfileMembershipNetworkClient(transport: authorityTransport),
                policy: try ProfileMembershipRefreshPolicy(),
                eventSink: { diagnostic in
                    let level: BeakrDiagnosticLevel
                    switch diagnostic {
                    case .failed: level = .retry
                    case .activated: level = .info
                    case .started, .unchanged: level = .debug
                    }
                    switch diagnostic {
                    case .started: lifecycleTrace.record(.membershipRefresh, .began)
                    case .activated: lifecycleTrace.record(.membershipRefresh, .completed, state: "activated")
                    case .unchanged: lifecycleTrace.record(.membershipRefresh, .completed, state: "unchanged")
                    case .failed: lifecycleTrace.record(.membershipRefresh, .failed, reason: .trustRefreshFailed)
                    }
                    BeakrDiagnosticLog.emit("membership \(diagnostic)", level: level, logger: BeakrDiagnosticLog.runtime)
                }
            )
            let revocationRefresh = RevocationRefreshController(
                distributor: distributor,
                requester: RevocationSnapshotNetworkClient(transport: authorityTransport),
                store: snapshotStore,
                policy: try RevocationRefreshPolicy(),
                eventSink: { diagnostic in
                    let level: BeakrDiagnosticLevel
                    switch diagnostic {
                    case .failed: level = .retry
                    case .activated(_, let failedConsumers):
                        level = failedConsumers == 0 ? .info : .failure
                    case .started, .persisted, .unchanged: level = .debug
                    }
                    switch diagnostic {
                    case .started: lifecycleTrace.record(.revocationRefresh, .began)
                    case .persisted: break
                    case .activated(_, let failedConsumers):
                        lifecycleTrace.record(.revocationRefresh, failedConsumers == 0 ? .completed : .failed,
                                              count: failedConsumers, state: "activated")
                    case .unchanged: lifecycleTrace.record(.revocationRefresh, .completed, state: "unchanged")
                    case .failed: lifecycleTrace.record(.revocationRefresh, .failed, reason: .trustRefreshFailed)
                    }
                    BeakrDiagnosticLog.emit("revocations \(diagnostic)", level: level, logger: BeakrDiagnosticLog.runtime)
                }
            )
            trustMaintenance = ProfileTrustMaintenanceController(
                revocationRefresh: revocationRefresh,
                revocations: distributor,
                membershipDirectory: membership,
                membershipRefresh: membershipRefresh
            )
        }
        self.trustMaintenance = trustMaintenance
        defer {
            if self.runtime == nil, self.trustMaintenance === trustMaintenance {
                self.trustMaintenance = nil
            }
        }
        let restoredMembership = await membership.generation() != nil
        guard lifecycleGeneration == generation, !isStopping, !Task.isCancelled else { throw CancellationError() }
        let trustBegan = lifecycleTrace.instant()
        lifecycleTrace.record(.trustPreparation, .began)
        trace("trust-refresh-begin cachedMembership=\(restoredMembership) requestTimeoutSeconds=2 order=revocations,membership")
        let initialMaintenance = await trustMaintenance.refreshNow(
            revocationTrigger: .startup,
            membershipTrigger: .startup
        )
        guard lifecycleGeneration == generation, !isStopping, !Task.isCancelled else { throw CancellationError() }
        lifecycleTrace.record(.trustPreparation, .completed, since: trustBegan)
        trace("trust-refresh-end")
        trace("trust-cache-check-begin")
        BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Trust] revocations=\(initialMaintenance.revocations) membership=\(initialMaintenance.membership)", level: .debug, logger: BeakrDiagnosticLog.runtime)
        if !restoredMembership {
            switch initialMaintenance.membership {
            case .activated:
                break
            case .unchanged, .failed:
                throw ApplicationLANRuntimeError.missingMembershipSnapshot
            }
        }

        // A manual restart is also the user's explicit authority reconciliation.
        // Continue to use cached signed state when the authority is temporarily
        // unavailable, but never restart routes after a newer signed snapshot has
        // removed this device.
        guard await membership.sessionID(for: applicationRuntime.profile.localNodeID) != nil else {
            throw ApplicationLANRuntimeError.localMembershipRemoved
        }

        guard let currentRevocationSnapshot = try snapshotStore.loadSnapshot() else {
            throw ApplicationLANRuntimeError.missingRevocationSnapshot
        }

        trace("trust-cache-check-end localMembershipPresent=true")
        guard lifecycleGeneration == generation, !Task.isCancelled else { throw CancellationError() }
        let acknowledgementFence = LocalWorkFence()
        self.acknowledgementFence = acknowledgementFence
        let routePolicy = ProfileRoutePolicyController()
        let disconnectDiagnostics = PeerDisconnectDiagnosticTracker()
        self.disconnectDiagnostics = disconnectDiagnostics
        let permissionStore = try? await statusPermissions?.store(
            profile: applicationRuntime.profile, rootURL: applicationRuntime.paths.rootURL
        )
        if let permissionStore, let snapshot = await membership.serviceAuthorizationSnapshot() {
            await permissionStore.reconcile(snapshot)
        }
        let sharedStatus = SharedStatusRuntime(
            profileID: profileID, networkID: applicationRuntime.profile.networkID,
            localNodeID: applicationRuntime.profile.localNodeID,
            permissions: permissionStore, persistentPermissions: true,
            authorizationSnapshot: { await membership.serviceAuthorizationSnapshot() },
            events: { event in
                BeakrDiagnosticLog.emit("[STATUS] runtime=\(event.runtimeID) request=\(String(describing: event.correlationID?.rawValue)) stage=\(event.stage.rawValue) outcome=\(event.outcome.rawValue) elapsed=\(String(describing: event.elapsed)) failure=\(String(describing: event.failure))", level: .debug, logger: BeakrDiagnosticLog.runtime)
            },
            sample: { [weak self] in
                guard let self else { throw SharedStatusError.unavailable }
                return try await self.sharedStatusSnapshot(profileID: profileID)
            }
        )
        let connections = ProfileConnectionRegistry(
            networkID: applicationRuntime.profile.networkID,
            localNodeID: applicationRuntime.profile.localNodeID,
            revocations: distributor,
            routePolicy: routePolicy,
            incomingEnvelopeSink: { [inbox] envelope in
                BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Delivery] received \(envelope.messageID.rawValue)", level: .debug, logger: BeakrDiagnosticLog.runtime)
                return await inbox.record(envelope)
            },
            deliveryAcknowledgementSink: { [deliveryUpdates, acknowledgementFence] acknowledgement in
                _ = await acknowledgementFence.perform {
                    await ApplicationDeliveryPipeline.acknowledge(
                        acknowledgement, state: applicationRuntime.dataState, deliveryUpdates: deliveryUpdates,
                        attachmentID: attachmentID
                    )
                }
            },
            deliveryAcknowledgementCommit: { [deliveryUpdates, acknowledgementFence] acknowledgement, envelope in
                await acknowledgementFence.performResult {
                    await ApplicationDeliveryPipeline.commitAcknowledgement(
                        acknowledgement, envelope: envelope, state: applicationRuntime.dataState,
                        deliveryUpdates: deliveryUpdates, attachmentID: attachmentID
                    )
                } ?? .failed
            },
            peerLifecycleSink: { peerNodeID, notice in
                disconnectDiagnostics.recordLifecycleNotice(notice, from: peerNodeID)
                trace("peer-lifecycle peer=\(peerNodeID.rawValue) state=\(notice.state.rawValue) reason=\(notice.reason.rawValue)")
            },
            peerDiagnosticSink: { peers in
                lifecycleTrace.observePeers(Set(peers.map { $0.rawValue }))
            },
            authenticatedApplicationSink: { envelope, peer, route in
                await sharedStatus.receive(envelope, peer: peer, route: route)
            },
            peerRouteEnded: { peer, routeID in
                Task { await sharedStatus.routeEnded(peer: peer, routeID: routeID) }
            },
            logicalChannelProvision: logicalChannelProvision
        )
        await sharedStatus.configure(
            resolve: { [weak connections] peer in
                guard let connections,
                      let session = await membership.connectionSessionID(
                        localNodeID: applicationRuntime.profile.localNodeID, peerNodeID: peer
                      ), let route = await connections.applicationRoute(for: peer),
                      route.sessionID == session else { return nil }
                return route
            },
            submit: { [weak connections] envelope, routeID in
                guard let connections else { return .routeUnavailable }
                return await connections.submit(envelope, expectedRouteID: routeID)
            },
            nextSequence: { [weak connections] peer in await connections?.nextSequenceNumber(for: peer) ?? 0 }
        )
        let monitorPermissions = try? await statusPermissions?.store(
            profile: applicationRuntime.profile, rootURL: applicationRuntime.paths.rootURL, operation: .monitor
        )
        await sharedStatus.configureMonitoring(permissions: monitorPermissions)
        let messaging = PersistentHostMessagingService(
            state: applicationRuntime.dataState,
            uncertainty: applicationRuntime.cancellationUncertainty,
            contextProvider: { destination in
                guard let sessionID = await membership.connectionSessionID(
                    localNodeID: applicationRuntime.profile.localNodeID,
                    peerNodeID: destination
                ) else {
                    throw ApplicationLANRuntimeError.missingMembershipSnapshot
                }
                let sequenceNumber = await connections.nextSequenceNumber(for: destination)
                return HostDeliveryContext(
                    networkID: applicationRuntime.profile.networkID,
                    sessionID: sessionID,
                    sourceNodeID: applicationRuntime.profile.localNodeID,
                    sequenceNumber: sequenceNumber
                )
            },
            submit: { envelope in
                let result = await connections.submit(envelope)
                BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Delivery] submit \(envelope.messageID.rawValue): \(result)", level: .debug, logger: BeakrDiagnosticLog.runtime)
                return result
            },
            admittedSubmit: { envelope, admission in
                await connections.submit(envelope, admission: admission)
            },
            cancelSession: { envelope in
                await connections.cancelPendingDelivery(matching: envelope)
            }
        )
        var generator = SystemRandomNumberGenerator()
        let advertisementNonce = Data(
            (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        )
        let tlsHealthMonitor = PeerTLSHealthMonitor()
        self.tlsHealthMonitor = tlsHealthMonitor
        let permissionMonitor = LocalNetworkPermissionMonitor()
        self.permissionMonitor = permissionMonitor
        let sessionID: @Sendable (NodeID) async -> SessionID? = { nodeID in
            await trustMaintenance.connectionSessionID(localNodeID: applicationRuntime.profile.localNodeID, peerNodeID: nodeID)
        }
        let acceptedPeer = membership.acceptedPeerResolver { await trustMaintenance.recoverUnknownPeer() }
        let runtime: ProfileBonjourRuntimeService
        if let runtimeFactoryOverride {
            runtime = try runtimeFactoryOverride(connections, sessionID, acceptedPeer)
        } else {
            runtime = try AppleProfileLANRuntimeFactory.make(
                profile: applicationRuntime.profile,
                keychainBaseService: "net.beakr.app",
                environment: configuration.credential.claims.environment,
                trustedAuthorityPublicKey: configuration.authorityPublicKey,
                revocationSnapshot: currentRevocationSnapshot,
                registry: connections,
                advertisementNonce: advertisementNonce,
                displayName: Self.validBonjourDisplayName(displayName),
                sessionID: sessionID,
                acceptedPeer: acceptedPeer,
                tlsHealthSink: { endpoint, trusted in tlsHealthMonitor.observe(endpoint: endpoint, trusted: trusted) },
                tlsDiagnosticSink: { diagnostic in
                    BeakrDiagnosticLog.emit(diagnostic, level: diagnostic.hasPrefix("tls-connection-attempt") ? .debug : .failure,
                                            logger: BeakrDiagnosticLog.connectivity)
                },
                bonjourDiagnosticSink: { diagnostic in
                    permissionMonitor.observe(diagnostic)
                    switch diagnostic {
                    case .reconnectScheduled(_, let delay):
                        lifecycleTrace.record(.retryScheduled, .waiting,
                                              scheduledDelay: delay)
                    case .connectionState(let id, let connectionState):
                        switch connectionState {
                        case .preparing: lifecycleTrace.record(.connectionAttempt, .began, subjectID: id)
                        case .ready: lifecycleTrace.record(.connectionAttempt, .ready, subjectID: id)
                        case .failed: lifecycleTrace.record(.connectionAttempt, .failed, subjectID: id, reason: .connectionFailed)
                        default: break
                        }
                    case .browserState(.ready): lifecycleTrace.record(.browser, .ready)
                    case .listenerState(.ready): lifecycleTrace.record(.listener, .ready)
                    case .permissionDenied: lifecycleTrace.record(.discoveryStart, .denied, reason: .permissionDenied)
                    case .staleCallbackIgnored: lifecycleTrace.record(.observation, .stale)
                    case .connectionCreationFailed: lifecycleTrace.record(.connectionAttempt, .failed)
                    default: break
                    }
                    let level: BeakrDiagnosticLevel
                    switch diagnostic {
                    case .reconnectScheduled: level = .retry
                    case .permissionDenied, .connectionCreationFailed: level = .failure
                    default: level = .debug
                    }
                    BeakrDiagnosticLog.emit("bonjour \(diagnostic)", level: level, logger: BeakrDiagnosticLog.runtime)
                },
                transportDiagnosticSink: { diagnostic in
                    switch diagnostic {
                    case .authenticating(let id, _):
                        lifecycleTrace.record(.authentication, .began, subjectID: id)
                    case .authenticated(let id, _):
                        lifecycleTrace.record(.authentication, .completed, subjectID: id)
                    case .authenticationFailed(let id, _):
                        lifecycleTrace.record(.authentication, .failed, subjectID: id, reason: .authenticationRejected)
                    default: break
                    }
                    let level: BeakrDiagnosticLevel
                    switch diagnostic {
                    case .authenticationFailed, .permissionDenied: level = .failure
                    case .authenticated, .peerRevoked: level = .info
                    case .authenticating, .pathLost: level = .debug
                    }
                    BeakrDiagnosticLog.emit("transport \(diagnostic)", level: level, logger: BeakrDiagnosticLog.runtime)
                    if case .peerRevoked(let peer) = diagnostic {
                        Task { await sharedStatus.authorizationEnded(peer: peer) }
                    }
                    if let event = disconnectDiagnostics.observe(diagnostic) {
                        trace(event)
                    }
                },
                runtimeDiagnosticSink: { trace("runtime \($0)") }
            )
        }
        await routePolicy.setAllRoutesPermitted(true)
        await routePolicy.setLANPermitted(true)
        try Task.checkCancellation()
        let discoveryBegan = lifecycleTrace.instant()
        lifecycleTrace.record(.discoveryStart, .began)
        trace("discovery-listener-start-begin")
        await runtime.start()
        guard lifecycleGeneration == generation, !Task.isCancelled else {
            await runtime.stop()
            throw CancellationError()
        }
        lifecycleTrace.record(.discoveryStart, .completed, since: discoveryBegan)
        trace("discovery-listener-start-end")
        self.routePolicy = routePolicy
        self.membership = membership
        self.messaging = messaging
        self.connections = connections
        self.runtime = runtime
        self.sharedStatus = sharedStatus
        statusPeersTask = Task {
            for await _ in await connections.peerNodeIDUpdates() {
                guard !Task.isCancelled else { return }
                await sharedStatus.revalidate()
            }
        }
        self.memberMetadataURL = memberMetadataURL
        self.memberMetadata = memberMetadata
        if !remembersPreviouslyConnectedDevices, let memberMetadataURL {
            do {
                try NetworkMemberMetadataStore.save([:], to: memberMetadataURL)
            } catch {
                BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Members] saved member metadata could not be cleared: \(error)", level: .failure, logger: BeakrDiagnosticLog.runtime)
            }
        }
        // Diagnostic reports travel on authenticated, ephemeral Control traffic.
        // A separate path monitor avoids depending on any visible SwiftUI view.
        networkInfoTask = Task {
            await withTaskGroup(of: Void.self) { group in
                let report = LocalNetworkInfoReport()
                group.addTask {
                    for await path in CurrentInternetRouteProbe.updates() {
                        let snapshot = await AppleNetworkSnapshot.capture(path: path, includesWiFiName: false)
                        guard !Task.isCancelled else { return }
                        await report.update(snapshot.localIPv4Address)
                        await connections.publishNetworkInfo(PeerNetworkInfo(ipv4Address: snapshot.localIPv4Address))
                    }
                }
                group.addTask {
                    #if DEBUG && os(macOS)
                    // Bounded acceptance trace on the existing timer: 11 samples
                    // over about five minutes, with no additional monitoring task.
                    let resourceTraceID = UUID().uuidString
                    var resourceTraceTick = 0
                    #endif
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(5)) }
                        catch { return }
                        await connections.publishNetworkInfo(PeerNetworkInfo(ipv4Address: await report.address))
                        #if DEBUG && os(macOS)
                        if resourceTraceTick <= 60 {
                            if resourceTraceTick.isMultiple(of: 6) {
                                let snapshot = await runtime.resourceSnapshot()
                                guard !Task.isCancelled else { return }
                                // Only counts and a fresh trace ID are public; no
                                // profile IDs, peer addresses or credentials.
                                let line = "[RESOURCES] trace=\(resourceTraceID) sample=\(resourceTraceTick / 6 + 1)/11 discoveryConnections=\(snapshot.discovery.connections) activeTransports=\(snapshot.transports.activeTransports) pendingHandshakes=\(snapshot.transports.pendingHandshakes) reconnectTasks=\(snapshot.discovery.reconnectTasks) discoveryLossTasks=\(snapshot.discovery.discoveryLossTasks) connectionAttemptTasks=\(snapshot.discovery.connectionAttemptTasks)"
                                BeakrDiagnosticLog.runtime.notice("\(line, privacy: .public)")
                            }
                            resourceTraceTick += 1
                        }
                        #endif
                    }
                }
                await group.waitForAll()
            }
        }
        let retryBegan = lifecycleTrace.instant()
        lifecycleTrace.record(.pendingRetry, .began)
        trace("pending-retry-begin")
        try await performStartupStep(generation: generation) {
            try await messaging.retryPending()
        }
        lifecycleTrace.record(.pendingRetry, .completed, since: retryBegan)
        trace("pending-retry-end")
        // Existing owner snapshots are counts of work, not atomic global state.
        let resources = try await performStartupStep(generation: generation) {
            await runtime.resourceSnapshot()
        }
        lifecycleTrace.record(.resources, .changed, count: resources.discovery.connections, state: "discoveryConnections")
        lifecycleTrace.record(.resources, .changed, count: resources.transports.activeTransports, state: "activeTransports")
        lifecycleTrace.record(.resources, .changed, count: resources.transports.pendingHandshakes, state: "pendingHandshakes")
        lifecycleTrace.record(.resources, .changed, count: resources.discovery.reconnectTasks, state: "reconnectTasks")
        lifecycleTrace.record(.resources, .changed, count: resources.discovery.connectionAttemptTasks, state: "connectionAttemptTasks")
        lifecycleTrace.record(.resources, .changed, count: resources.discovery.discoveryLossTasks, state: "discoveryLossTasks")
        deliveryTask = Task { [weak self, messaging] in
            await ApplicationDeliveryPipeline.runRetries(messaging: messaging) { [weak self] in
                await sharedStatus.revalidate()
                return await self?.running() == true
            }
        }

        maintenanceTask = Task { [weak self, trustMaintenance] in
            while !Task.isCancelled {
                do {
                    let nextAttempt = await trustMaintenance.nextScheduledAttempt()
                    try await Task.sleep(for: .seconds(max(1, nextAttempt.timeIntervalSinceNow)))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                _ = await trustMaintenance.refreshNow(
                    revocationTrigger: .scheduled,
                    membershipTrigger: .scheduled
                )
                await sharedStatus.revalidate()
                guard await self?.running() == true else { return }
            }
        }
    }

    /// A stopped startup must not continue after a suspended startup step resumes.
    func performStartupStep<Value: Sendable>(generation: UInt64, operation: @Sendable () async throws -> Value) async throws -> Value {
        let value = try await operation()
        guard lifecycleGeneration == generation, !isStopping, !Task.isCancelled else { throw CancellationError() }
        return value
    }

    func stop() async {
        await stop(reason: .runtimeStopping)
    }

    /// A delayed activation cleanup must not stop a replacement startup.
    func stop(ifStartupOwner owner: UUID) async {
        guard startupOwner == owner, !isStopping else { return }
        await stop(reason: .runtimeStopping)
    }

    func stop(reason: PeerLifecycleReason) async {
        if isStopping {
            await withCheckedContinuation { stopWaiters.append($0) }
            return
        }
        isStopping = true
        startupOwner = nil
        defer {
            isStopping = false
            let waiters = stopWaiters
            stopWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        if let afterStopAdmission { await afterStopAdmission() }
        lifecycleGeneration &+= 1
        // Close trust admission before suspending in the remaining shutdown work.
        let maintenance = trustMaintenance
        await maintenance?.closeAdmissions()
        if let attachmentID = diagnosticAttachmentID, let generation = inboxDiagnosticGeneration {
            await inbox.beginReplayDiagnosticsRetirement(attachmentID: attachmentID, generation: generation)
            replayDiagnosticsStopping(attachmentID, generation)
        }
        maintenanceTask?.cancel()
        maintenanceTask = nil
        await messaging?.stopAdmissions()
        deliveryTask?.cancel()
        await maintenance?.closeAndDrain()
        if trustMaintenance === maintenance { trustMaintenance = nil }
        if let fence = trustPreparationFence {
            await fence.closeAndDrain()
            if trustPreparationFence === fence { trustPreparationFence = nil }
        }
        if let fence = attachmentFence {
            await fence.closeAndDrain()
            if attachmentFence === fence { attachmentFence = nil }
        }
        if let fence = acknowledgementFence {
            await fence.closeAndDrain()
            if acknowledgementFence === fence { acknowledgementFence = nil }
        }
        if let attachmentID = diagnosticAttachmentID {
            diagnosticAttachmentID = nil
            if let generation = inboxDiagnosticGeneration {
                inboxDiagnosticGeneration = nil
                await inbox.retireReplayDiagnostics(attachmentID: attachmentID, generation: generation)
            }
            await deliveryUpdates.retireDiagnostics(attachmentID: attachmentID)
        }
        let status = sharedStatus
        sharedStatus = nil
        statusPeersTask?.cancel()
        statusPeersTask = nil
        await status?.invalidate()
        // Close before route teardown, which is not a remote peer outage.
        lifecycleTrace?.close(.stopped)
        lifecycleTrace = nil
        let stopID = UUID()
        BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Runtime Stop] time=\(beakrConsoleTime()) stop=\(stopID) begin", level: .debug, logger: BeakrDiagnosticLog.runtime)
        defer { BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Runtime Stop] time=\(beakrConsoleTime()) stop=\(stopID) end", level: .debug, logger: BeakrDiagnosticLog.runtime) }
        networkInfoTask?.cancel()
        networkInfoTask = nil
        deliveryTask?.cancel()
        deliveryTask = nil
        await mailboxMetadataAttachment(nil, UUID())
        if isStarting { await withCheckedContinuation { startupWaiters.append($0) } }
        guard let runtime else {
            if let (owner, lease) = ownedLAN {
                ownedLAN = nil
                await owner.releaseLAN(lease)
            }
            return
        }
        if let connections {
            let submitted = await connections.notifyPeers(PeerLifecycleNotice(reason: reason))
            BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Runtime Stop] time=\(beakrConsoleTime()) stop=\(stopID) lifecycle-notice reason=\(reason.rawValue) submitted=\(submitted)", level: .debug, logger: BeakrDiagnosticLog.runtime)
        }
        if let routePolicy {
            await routePolicy.setLANPermitted(false)
            await routePolicy.setAllRoutesPermitted(false)
        }
        disconnectDiagnostics?.beginLocalShutdown()
        await runtime.stop()
        self.runtime = nil
        routePolicy = nil
        trustMaintenance = nil
        membership = nil
        messaging = nil
        connections = nil
        provenanceContext = nil
        memberMetadataURL = nil
        memberMetadata = [:]
        disconnectDiagnostics = nil
        if let (owner, lease) = ownedLAN {
            ownedLAN = nil
            await owner.releaseLAN(lease)
        }
    }

    func peerTLSFailureUpdates() -> AsyncStream<Int> { tlsHealthMonitor.updates() }

    func localNetworkPermissionDenied() -> Bool { permissionMonitor.isDenied }

    func localNetworkPermissionUpdates() -> AsyncStream<Bool> { permissionMonitor.updates() }

    func localNetworkAvailable() async -> Bool {
        await LocalNetworkPathObserver().currentAvailability()
    }

    func localNetworkAvailabilityUpdates() -> AsyncStream<Bool> {
        LocalNetworkPathObserver().updates
    }

    func send(_ request: HostMessageRequest) async throws {
        _ = try await sendWithProvenance(request)
    }

    func sendWithProvenance(_ request: HostMessageRequest) async throws -> OutgoingMessageProvenance {
        guard let messaging else { throw ApplicationLANRuntimeError.notRunning }
        guard let provenanceContext else { throw ApplicationLANRuntimeError.notRunning }
        let outcome = try await messaging.sendRecordingOutcome(request)
        let envelope = outcome.envelope
        return OutgoingMessageProvenance(
            storageMessageID: envelope.messageID.rawValue,
            correlationID: request.message.correlationID.rawValue,
            networkID: envelope.networkID.rawValue,
            profileID: provenanceContext.profileID,
            sourceDeviceID: envelope.sourceNodeID.rawValue,
            destinationDeviceID: envelope.destinationNodeID.rawValue,
            sessionID: envelope.sessionID.rawValue,
            envelopeCreatedAt: envelope.createdAt,
            queuedAt: Date(),
            authorityID: provenanceContext.authorityID,
            authorityEndpoint: provenanceContext.authorityEndpoint,
            localCredentialID: provenanceContext.localCredentialID,
            wasSubmitted: outcome.submission == .submitted
        )
    }

    func cancel(correlationID: DataCorrelationID) async throws {
        guard let messaging else { throw ApplicationLANRuntimeError.notRunning }
        try await messaging.cancel(correlationID: correlationID)
    }

    func running() -> Bool { runtime != nil }

    /// The returned owner remains responsible for channel admission; a caller
    /// must handle route loss or capability changes after this lookup.
    func logicalChannelRoute(for peer: NodeID) async -> AuthenticatedTransportRouteOwner? {
        guard runtime != nil, !isStopping, let connections else { return nil }
        let generation = lifecycleGeneration
        let owner = await connections.logicalChannelRoute(for: peer)
        guard runtime != nil, !isStopping, lifecycleGeneration == generation, self.connections === connections else { return nil }
        return owner
    }

    /// Process-local channel states for the provisioned peer, including when
    /// that peer has no route. Nil means there is no active matching provision.
    func logicalChannelStatuses(for peer: NodeID) async -> [UUID: LogicalDataChannelState.ChannelStatus]? {
        guard runtime != nil, !isStopping, let provision = logicalChannelProvision else { return nil }
        let generation = lifecycleGeneration
        let state = provision.writer.state
        guard await state.peerNodeID == peer else { return nil }
        let statuses = await state.channelStatuses()
        guard runtime != nil, !isStopping, lifecycleGeneration == generation,
              logicalChannelProvision?.writer === provision.writer else { return nil }
        return statuses
    }

    /// Attempts reconciliation on the currently selected peer route. Submission
    /// results do not confirm remote acceptance; the route may change afterward.
    func reconcileSuspendedChannels(for peer: NodeID) async -> ApplicationChannelReconciliationResult {
        guard let owner = await logicalChannelRoute(for: peer) else { return .routeUnavailable }
        do {
            let results = try await owner.reconcileSuspendedLogicalDataChannels()
            let current = await logicalChannelRoute(for: peer) === owner
            return .attempted(results, ownerCurrent: current)
        } catch let failure as LogicalDataChannelState.Failure {
            let current = await logicalChannelRoute(for: peer) === owner
            return .failed(failure, ownerCurrent: current)
        } catch {
            let current = await logicalChannelRoute(for: peer) === owner
            return .unclassifiedFailure(ownerCurrent: current)
        }
    }

    /// A missing or ambiguous route is distinct from an unsuccessful capability
    /// exchange. Silence does not identify an older peer or prove a downgrade.
    func logicalChannelAvailability(for peer: NodeID) async -> ApplicationLogicalChannelAvailability {
        guard let owner = await logicalChannelRoute(for: peer) else { return .routeUnavailable }
        let status = await owner.logicalChannelCapabilityStatus()
        guard await logicalChannelRoute(for: peer) === owner else { return .routeUnavailable }
        switch status {
        case .inactive: return .routeUnavailable
        case .negotiating: return .negotiating
        case .available(let version): return .available(version)
        case .unavailable: return .unavailable
        }
    }

    func sharedStatusRuntime(profileID: UUID) -> SharedStatusRuntime? {
        guard runtime != nil, sharedStatus?.profileID == profileID else { return nil }
        return sharedStatus
    }

    private func sharedStatusSnapshot(profileID: UUID) async throws -> SharedStatusSnapshot {
        guard let status = sharedStatus, status.profileID == profileID,
              let connections, runtime != nil else { throw SharedStatusError.invalidated }
        let count = await connections.peerCount()
        guard sharedStatus === status else { throw SharedStatusError.invalidated }
        return SharedStatusSnapshot(schemaVersion: 1, sampledAt: Date(),
                                    applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown",
                                    runtimeState: .running, authenticatedPeerCount: count)
    }

    func authenticatedPeerIDs() async -> Set<UUID> {
        guard let connections else { return [] }
        return Set(await connections.peerNodeIDs().map(\.rawValue))
    }

    func authenticatedPeerIDUpdates() async -> AsyncStream<Set<UUID>> {
        guard let connections else {
            return AsyncStream { continuation in
                continuation.yield([])
                continuation.finish()
            }
        }
        let nodeUpdates = await connections.peerNodeIDUpdates()
        return AsyncStream { continuation in
            let forwardingTask = Task {
                for await nodeIDs in nodeUpdates {
                    guard !Task.isCancelled else { break }
                    continuation.yield(Set(nodeIDs.map(\.rawValue)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in forwardingTask.cancel() }
        }
    }

    func memberSummaries() async -> [NetworkMemberSummary] {
        guard let membership else { return [] }
        let names = await runtime?.discoveredDisplayNames() ?? [:]
        let addresses = await runtime?.peerIPAddresses() ?? [:]
        let reportedAddresses = await connections?.peerReportedIPv4Addresses() ?? [:]
        let authenticatedIDs = await authenticatedPeerIDs()
        let nodeIDs = await membership.memberNodeIDs()
        let credentialIDs = await membership.memberCredentialIDs()
        let memberIDs = Set(nodeIDs.map(\.rawValue))
        var metadataChanged = false

        for id in memberMetadata.keys where !memberIDs.contains(id) {
            memberMetadata.removeValue(forKey: id)
            metadataChanged = true
        }

        let now = Date()
        let summaries = nodeIDs.map { nodeID in
            let id = nodeID.rawValue
            let authenticatedName = authenticatedIDs.contains(id) ? names[nodeID] : nil
            if remembersPreviouslyConnectedDevices, authenticatedIDs.contains(id) {
                var metadata = memberMetadata[id] ?? NetworkMemberMetadata(
                    id: id,
                    displayName: nil,
                    lastSeen: nil
                )
                if let authenticatedName, metadata.displayName != authenticatedName {
                    metadata.displayName = authenticatedName
                    metadataChanged = true
                }
                if metadata.lastSeen.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
                    metadata.lastSeen = now
                    metadataChanged = true
                }
                memberMetadata[id] = metadata
            }

            let knownMetadata = memberMetadata[id]
            let displayName = authenticatedName ?? knownMetadata?.displayName
            return NetworkMemberSummary(
                id: id,
                displayName: displayName ?? "Network Device \(id.uuidString.suffix(8))",
                isPlaceholderName: displayName == nil,
                lastSeen: knownMetadata?.lastSeen,
                deviceIPAddress: authenticatedIDs.contains(id) ? reportedAddresses[nodeID] : nil,
                connectionIPAddress: authenticatedIDs.contains(id) ? addresses[nodeID] : nil,
                credentialID: credentialIDs[nodeID]
            )
        }

        if remembersPreviouslyConnectedDevices, metadataChanged, let memberMetadataURL {
            do {
                try NetworkMemberMetadataStore.save(memberMetadata, to: memberMetadataURL)
            } catch {
                BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Members] member metadata could not be saved: \(error)", level: .failure, logger: BeakrDiagnosticLog.runtime)
            }
        }
        return summaries
    }

    func setRemembersPreviouslyConnectedDevices(_ enabled: Bool) async {
        guard remembersPreviouslyConnectedDevices != enabled else { return }
        remembersPreviouslyConnectedDevices = enabled
        guard !enabled else { return }
        memberMetadata.removeAll()
        guard let memberMetadataURL else { return }
        do {
            try NetworkMemberMetadataStore.save([:], to: memberMetadataURL)
        } catch {
            BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Members] saved member metadata could not be cleared: \(error)", level: .failure, logger: BeakrDiagnosticLog.runtime)
        }
    }

    func forgetRememberedDevice(_ id: UUID) async -> Bool {
        let authenticatedIDs = await authenticatedPeerIDs()
        guard !authenticatedIDs.contains(id), memberMetadata.removeValue(forKey: id) != nil else {
            return false
        }
        if let memberMetadataURL {
            do {
                try NetworkMemberMetadataStore.save(memberMetadata, to: memberMetadataURL)
            } catch {
                BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Members] member metadata could not be saved after forgetting a device: \(error)", level: .failure, logger: BeakrDiagnosticLog.runtime)
            }
        }
        return true
    }

    func refreshMemberSummaries() async -> [NetworkMemberSummary] {
        guard let trustMaintenance else { return [] }
        _ = await trustMaintenance.refreshNow(
            revocationTrigger: .manual,
            membershipTrigger: .manual
        )
        await sharedStatus?.revalidate()
        return await memberSummaries()
    }

    func networkDisplayName() async -> String? {
        await membership?.networkDisplayName()
    }

    private static func validBonjourDisplayName(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= BonjourDiscoveryMetadata.maximumDisplayNameUTF8Length else { return nil }
        return trimmed
    }

}

private nonisolated final class LocalNetworkPathObserver: @unchecked Sendable {
    private func makeMonitor() -> NWPathMonitor {
        NWPathMonitor(prohibitedInterfaceTypes: [.cellular])
    }

    func currentAvailability() async -> Bool {
        let monitor = makeMonitor()
        let queue = DispatchQueue(label: "net.beakr.local-network-path-probe")
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                monitor.pathUpdateHandler = { path in
                    monitor.cancel()
                    continuation.resume(returning: path.status == .satisfied)
                }
                monitor.start(queue: queue)
            }
        } onCancel: {
            monitor.cancel()
        }
    }

    var updates: AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = makeMonitor()
            let queue = DispatchQueue(label: "net.beakr.local-network-path-monitor")
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied)
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: queue)
        }
    }
}

nonisolated private final class PeerDisconnectDiagnosticTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var peerByConnectionID: [UUID: NodeID] = [:]
    private var lifecycleReasonByPeer: [NodeID: PeerLifecycleReason] = [:]
    private var localShutdownIsInProgress = false

    func beginLocalShutdown() {
        lock.lock()
        localShutdownIsInProgress = true
        lock.unlock()
    }

    func recordLifecycleNotice(_ notice: PeerLifecycleNotice, from peer: NodeID) {
        lock.lock()
        lifecycleReasonByPeer[peer] = notice.reason
        lock.unlock()
    }

    func observe(_ diagnostic: LANTransportDiagnostic) -> String? {
        lock.lock()
        defer { lock.unlock() }

        switch diagnostic {
        case .authenticated(let connectionID, let peerNodeID):
            peerByConnectionID[connectionID] = peerNodeID
            lifecycleReasonByPeer.removeValue(forKey: peerNodeID)
            return nil
        case .authenticationFailed(let connectionID, _):
            peerByConnectionID.removeValue(forKey: connectionID)
            return nil
        case .pathLost(let connectionID, _):
            guard let peerNodeID = peerByConnectionID.removeValue(forKey: connectionID) else {
                return nil
            }
            guard !localShutdownIsInProgress else { return nil }
            if let reason = lifecycleReasonByPeer.removeValue(forKey: peerNodeID) {
                return "peer-disconnected peer=\(peerNodeID.rawValue) classification=announced reason=\(reason.rawValue)"
            }
            return "peer-disconnected peer=\(peerNodeID.rawValue) classification=abrupt-or-unannounced"
        case .authenticating, .permissionDenied, .peerRevoked:
            return nil
        }
    }
}

nonisolated func beakrConsoleTime() -> String {
    let components = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
    return String(
        format: "%02d:%02d:%02d",
        components.hour ?? 0,
        components.minute ?? 0,
        components.second ?? 0
    )
}

nonisolated func beakrConsolePlatformPrefix() -> String {
    #if os(macOS)
    "[macOS]"
    #else
    "[iOS]"
    #endif
}

/// Shared production delivery operations, independently exercisable without
/// starting discovery, trust services, or a live network profile.
nonisolated enum ApplicationDeliveryPipeline {
    static func commitAcknowledgement(
        _ acknowledgement: DeliveryAcknowledgement,
        envelope: BeakrNetEnvelope,
        state: PersistentDataState,
        deliveryUpdates: ApplicationDeliveryUpdates,
        attachmentID: UUID? = nil
    ) async -> AcknowledgementCommitDisposition {
        guard envelope.deliveryPolicy.durability == .durable,
              let message = try? DataCodec().decode(envelope: envelope),
              message.kind == .message,
              message.operation.namespace == "beakr",
              message.operation.name == "text-message" else { return .notHandled }
        do {
            guard let outcome = try await state.commitDeliveryOutcome(
                acknowledgement, expectedPeer: envelope.destinationNodeID
            ) else { return .failed }
            await deliveryUpdates.recordDelivered(correlationID: outcome.correlationID.rawValue, deliveredAt: outcome.deliveredAt,
                                                  attachmentID: attachmentID)
            await deliveryUpdates.recordDiagnostic(correlationID: outcome.correlationID.rawValue, attachmentID: attachmentID,
                                                   status: .committed)
            return .committed
        } catch DataPersistenceError.capacityExceeded {
            await deliveryUpdates.recordDiagnostic(correlationID: message.correlationID.rawValue, attachmentID: attachmentID,
                                                   status: .outcomeCapacity)
            BeakrDiagnosticLog.emit("delivery outcome commit failed: capacity exceeded", level: .failure, logger: BeakrDiagnosticLog.delivery)
            return .failed
        } catch {
            await deliveryUpdates.recordDiagnostic(correlationID: message.correlationID.rawValue, attachmentID: attachmentID,
                                                   status: .storageFailure)
            BeakrDiagnosticLog.emit("delivery outcome commit failed: \(error)", level: .failure, logger: BeakrDiagnosticLog.delivery)
            return .failed
        }
    }

    static func acknowledge(
        _ acknowledgement: DeliveryAcknowledgement,
        state: PersistentDataState,
        deliveryUpdates: ApplicationDeliveryUpdates,
        attachmentID: UUID? = nil
    ) async {
        let pending = try? await state.pending()
        let correlationID = pending?
            .first(where: { $0.messageID == acknowledgement.messageID })
            .flatMap { try? DataCodec().decode(envelope: $0).correlationID.rawValue }
        let removed = (try? await state.acknowledge(
            acknowledgement.messageID
        )) ?? false
        if removed, let correlationID {
            await deliveryUpdates.recordDelivered(correlationID: correlationID, attachmentID: attachmentID)
        }
        BeakrDiagnosticLog.emit("\(beakrConsolePlatformPrefix()) [Beakr Delivery] acknowledged \(acknowledgement.messageID.rawValue), removed=\(removed)", level: .debug, logger: BeakrDiagnosticLog.runtime)
    }

    static func runRetries(
        messaging: PersistentHostMessagingService,
        isRunning: @escaping @Sendable () async -> Bool
    ) async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(2))
                try await messaging.retryPending()
            } catch is CancellationError {
                return
            } catch {
                // A missing or changing LAN route is expected while peers appear,
                // disappear, or reconnect. The durable queue remains authoritative.
            }
            guard await isRunning() else { return }
        }
    }
}
