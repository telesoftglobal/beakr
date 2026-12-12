import Foundation
import BeakrNetCore

enum RuntimeOwnershipError: Error, Equatable {
    case invalidApplicationRoot
    case unavailableRootIdentity
    case alreadyReserved
    case invalidBootstrapLease
    case applicationRootChanged
}

/// A single profile lifetime's admission state. Callers must retain the LAN token
/// until startup and shutdown work have drained, and hold retirement through release.
enum ProfileLANOwnershipError: Error, Equatable {
    case lanAlreadyOwned
    case lanStillOwned
    case retiringOrRetired
    case invalidRetirement
    case invalidActivationReservation
    case maintenanceAlreadyOwned
    case maintenanceStillOwned
    case invalidMaintenanceLease
    case maintenanceAdmissionClosed
    case invalidMaintenanceDrain
}

actor ProfileLANOwnership {
    struct LANLease: Hashable, Sendable { fileprivate let id: UUID }
    struct ActivationReservation: Hashable, Sendable { fileprivate let id: UUID }
    struct Retirement: Hashable, Sendable { fileprivate let id: UUID }
    struct MaintenanceLease: Hashable, Sendable { fileprivate let id: UUID }
    struct MaintenanceDrain: Hashable, Sendable { fileprivate let id: UUID }

    private enum State { case active, retiring(UUID), retired }
    private var state: State = .active
    private var lanLease: LANLease?
    private var activationReservation: ActivationReservation?
    private var maintenanceLease: MaintenanceLease?
    private var maintenanceDrain: MaintenanceDrain?

    /// A maintenance operation may coexist with LAN, but profile retirement
    /// must wait for it to drain. This is not a trust-storage writer lock.
    func acquireMaintenance() throws -> MaintenanceLease {
        try Task.checkCancellation()
        guard case .active = state else { throw ProfileLANOwnershipError.retiringOrRetired }
        guard maintenanceDrain == nil else { throw ProfileLANOwnershipError.maintenanceAdmissionClosed }
        guard maintenanceLease == nil else { throw ProfileLANOwnershipError.maintenanceAlreadyOwned }
        let lease = MaintenanceLease(id: UUID())
        maintenanceLease = lease
        return lease
    }

    func releaseMaintenance(_ lease: MaintenanceLease) throws {
        guard maintenanceLease == lease else { throw ProfileLANOwnershipError.invalidMaintenanceLease }
        maintenanceLease = nil
    }

    /// Close admission before cancelling and awaiting the separately managed task.
    /// This token does not cancel or wait for that task by itself.
    func beginMaintenanceDrain() throws -> MaintenanceDrain {
        guard case .active = state else { throw ProfileLANOwnershipError.retiringOrRetired }
        guard maintenanceDrain == nil else { throw ProfileLANOwnershipError.maintenanceAdmissionClosed }
        let drain = MaintenanceDrain(id: UUID())
        maintenanceDrain = drain
        return drain
    }

    /// Reopen only when abandoning shutdown while the profile is still active.
    func cancelMaintenanceDrain(_ drain: MaintenanceDrain) throws {
        guard case .active = state, maintenanceDrain == drain else {
            throw ProfileLANOwnershipError.invalidMaintenanceDrain
        }
        maintenanceDrain = nil
    }

    /// Verify the same admission closure still owns the drain and that no
    /// maintenance lease from another coordinator remains active.
    func validateMaintenanceDrain(_ drain: MaintenanceDrain) throws {
        guard case .active = state, maintenanceDrain == drain else {
            throw ProfileLANOwnershipError.invalidMaintenanceDrain
        }
        guard maintenanceLease == nil else { throw ProfileLANOwnershipError.maintenanceStillOwned }
    }

    /// Hold the profile lifetime through the entire operation, including
    /// cancellation cleanup. Work spawned by the operation must be drained
    /// before it returns.
    func withMaintenance<Value: Sendable>(
        _ operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        let lease = try acquireMaintenance()
        defer { try? releaseMaintenance(lease) }
        try Task.checkCancellation()
        let result = try await operation()
        try Task.checkCancellation()
        return result
    }

    func acquireLAN() throws -> LANLease {
        guard case .active = state else { throw ProfileLANOwnershipError.retiringOrRetired }
        guard lanLease == nil, activationReservation == nil else { throw ProfileLANOwnershipError.lanAlreadyOwned }
        let lease = LANLease(id: UUID())
        lanLease = lease
        return lease
    }

    func releaseLAN(_ lease: LANLease) {
        if lanLease == lease { lanLease = nil }
    }

    /// Reserves the stopped profile while preparing a channel activation.
    /// The owner must release the reservation or hand it off to LAN startup.
    func reserveActivation() throws -> ActivationReservation {
        try Task.checkCancellation()
        guard case .active = state else { throw ProfileLANOwnershipError.retiringOrRetired }
        guard lanLease == nil, activationReservation == nil else { throw ProfileLANOwnershipError.lanAlreadyOwned }
        let reservation = ActivationReservation(id: UUID())
        activationReservation = reservation
        return reservation
    }

    func releaseActivation(_ reservation: ActivationReservation) throws {
        guard activationReservation == reservation else { throw ProfileLANOwnershipError.invalidActivationReservation }
        activationReservation = nil
    }

    func validateActivation(_ reservation: ActivationReservation) throws {
        guard case .active = state, activationReservation == reservation, lanLease == nil else {
            throw ProfileLANOwnershipError.invalidActivationReservation
        }
    }

    /// Replaces the reservation with a LAN lease in one actor turn, leaving no
    /// interval in which profile retirement can acquire ownership.
    func handoffActivationToLAN(_ reservation: ActivationReservation) throws -> LANLease {
        try Task.checkCancellation()
        guard case .active = state, activationReservation == reservation, lanLease == nil else {
            throw ProfileLANOwnershipError.invalidActivationReservation
        }
        let lease = LANLease(id: UUID())
        lanLease = lease
        activationReservation = nil
        return lease
    }

    func beginRetirement() throws -> Retirement {
        guard case .active = state else { throw ProfileLANOwnershipError.retiringOrRetired }
        guard maintenanceLease == nil else { throw ProfileLANOwnershipError.maintenanceStillOwned }
        guard lanLease == nil, activationReservation == nil else { throw ProfileLANOwnershipError.lanStillOwned }
        let retirement = Retirement(id: UUID())
        state = .retiring(retirement.id)
        return retirement
    }

    /// Validate the drain and enter retirement in the same actor turn.
    func beginRetirement(afterMaintenanceDrain drain: MaintenanceDrain) throws -> Retirement {
        try validateMaintenanceDrain(drain)
        return try beginRetirement()
    }

    func finishRetirement(_ retirement: Retirement) throws {
        guard case .retiring(let id) = state, id == retirement.id else {
            throw ProfileLANOwnershipError.invalidRetirement
        }
        state = .retired
    }

    func cancelRetirement(_ retirement: Retirement) throws {
        guard case .retiring(let id) = state, id == retirement.id else {
            throw ProfileLANOwnershipError.invalidRetirement
        }
        state = .active
    }
}

/// Experimental process-local task owner. Operations must drain work they spawn
/// before returning.
actor ProfileMaintenanceTaskCoordinator {
    enum Failure: Error, Equatable { case busy, draining, reentrantDrain }

    @TaskLocal private static var operationOwner: UUID?
    private let id = UUID()
    private let ownership: ProfileLANOwnership
    private var active: (id: UUID, task: Task<Void, any Error>)?
    private var drainTask: Task<ProfileLANOwnership.MaintenanceDrain, any Error>?

    init(ownership: ProfileLANOwnership) { self.ownership = ownership }

    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        guard drainTask == nil else { throw Failure.draining }
        guard active == nil else { throw Failure.busy }
        try Task.checkCancellation()
        let id = UUID()
        let ownership = self.ownership
        let owner = self.id
        let task = Task {
            try await Self.$operationOwner.withValue(owner) {
                try await ownership.withMaintenance(operation)
            }
        }
        active = (id, task)
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        if active?.id == id { active = nil }
        try result.get()
    }

    /// Close coordinator and ownership admission before cancelling the task.
    /// A failed ownership seal leaves this coordinator closed, rather than
    /// allowing work to start during an uncertain shutdown.
    func drain() async throws -> ProfileLANOwnership.MaintenanceDrain {
        guard Self.operationOwner != id else { throw Failure.reentrantDrain }
        if let drainTask {
            let token = try await drainTask.value
            try await ownership.validateMaintenanceDrain(token)
            return token
        }
        let ownership = self.ownership
        let maintenance = active?.task
        let task = Task {
            let token: ProfileLANOwnership.MaintenanceDrain
            do {
                token = try await ownership.beginMaintenanceDrain()
            } catch {
                maintenance?.cancel()
                if let maintenance { _ = await maintenance.result }
                throw error
            }
            maintenance?.cancel()
            if let maintenance { _ = await maintenance.result }
            return token
        }
        drainTask = task
        let token = try await task.value
        try await ownership.validateMaintenanceDrain(token)
        return token
    }

    /// Callers must still finish or cancel retirement and coordinate LAN work.
    func beginRetirement() async throws -> ProfileLANOwnership.Retirement {
        let token = try await drain()
        return try await ownership.beginRetirement(afterMaintenanceDrain: token)
    }
}

/// Coordinates only callers using this shared actor in the current process.
/// It does not protect against filesystem replacement or uncooperative writers.
actor RuntimeOwnershipCoordinator {
    static let shared = RuntimeOwnershipCoordinator()

    struct Lease: Hashable, Sendable {
        fileprivate let id: UUID
    }

    struct BootstrapLease: Hashable, Sendable {
        fileprivate let id: UUID
    }

    private struct RootIdentity: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    private struct ContextKey: Hashable {
        let root: RootIdentity
        let contextID: ContextID
    }

    private struct ProfileKey: Hashable {
        let root: RootIdentity
        let profileID: NetworkProfileID
    }

    private struct Reservation {
        let context: ContextKey
        let profile: ProfileKey
    }

    private var contexts: Set<ContextKey> = []
    private var profiles: Set<ProfileKey> = []
    private var leases: [UUID: Reservation] = [:]
    private var bootstrapByRoot: [RootIdentity: UUID] = [:]
    private var bootstrapRoots: [UUID: RootIdentity] = [:]

    private init() {}

    /// Concurrent bootstrap for an existing root is rejected; callers may retry after release.
    func acquireBootstrap(applicationRoot: URL) throws -> BootstrapLease {
        let root = try Self.identity(of: applicationRoot)
        guard bootstrapByRoot[root] == nil else { throw RuntimeOwnershipError.alreadyReserved }
        let lease = BootstrapLease(id: UUID())
        bootstrapByRoot[root] = lease.id
        bootstrapRoots[lease.id] = root
        return lease
    }

    /// Reserve the runtime pair while still holding bootstrap ownership.
    func acquire(applicationRoot: URL, contextID: ContextID, profileID: NetworkProfileID,
                 bootstrap: BootstrapLease) throws -> Lease {
        guard let reservedRoot = bootstrapRoots[bootstrap.id] else {
            throw RuntimeOwnershipError.invalidBootstrapLease
        }
        guard try Self.identity(of: applicationRoot) == reservedRoot else {
            throw RuntimeOwnershipError.applicationRootChanged
        }
        return try reserve(root: reservedRoot, contextID: contextID, profileID: profileID)
    }

    func releaseBootstrap(_ lease: BootstrapLease) {
        guard let root = bootstrapRoots.removeValue(forKey: lease.id) else { return }
        guard bootstrapByRoot[root] == lease.id else { return }
        bootstrapByRoot.removeValue(forKey: root)
    }

    /// The root must already exist. Both reservations succeed together or neither does.
    func acquire(applicationRoot: URL, contextID: ContextID, profileID: NetworkProfileID) throws -> Lease {
        let root = try Self.identity(of: applicationRoot)
        return try reserve(root: root, contextID: contextID, profileID: profileID)
    }

    private func reserve(root: RootIdentity, contextID: ContextID, profileID: NetworkProfileID) throws -> Lease {
        let context = ContextKey(root: root, contextID: contextID)
        let profile = ProfileKey(root: root, profileID: profileID)
        guard !contexts.contains(context), !profiles.contains(profile) else {
            throw RuntimeOwnershipError.alreadyReserved
        }
        let lease = Lease(id: UUID())
        contexts.insert(context)
        profiles.insert(profile)
        leases[lease.id] = Reservation(context: context, profile: profile)
        return lease
    }

    /// An old or already released token cannot release a different reservation.
    func release(_ lease: Lease) {
        guard let reservation = leases.removeValue(forKey: lease.id) else { return }
        contexts.remove(reservation.context)
        profiles.remove(reservation.profile)
    }

    private static func identity(of root: URL) throws -> RootIdentity {
        guard root.isFileURL else { throw RuntimeOwnershipError.invalidApplicationRoot }
        let resolved = root.standardizedFileURL.resolvingSymlinksInPath()
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: resolved.path)
        } catch {
            throw RuntimeOwnershipError.invalidApplicationRoot
        }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw RuntimeOwnershipError.invalidApplicationRoot
        }
        guard let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw RuntimeOwnershipError.unavailableRootIdentity
        }
        return RootIdentity(device: device.uint64Value, inode: inode.uint64Value)
    }
}
