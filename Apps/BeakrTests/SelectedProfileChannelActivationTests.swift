import Foundation
import Testing
import BeakrNetCore
import BeakrNetAuthority
import BeakrNetSecurity
import BeakrNetHost
@testable import Beakr

private actor ChannelActivationTestGate {
    let entered = AsyncStream<Void>.makeStream()
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        entered.continuation.yield(())
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class ChannelActivationSelection {
    var isCurrent = true
}

@MainActor
struct SelectedProfileChannelActivationTests {
    @Test("Withdrawal reports an error after shutdown", .timeLimit(.minutes(1)))
    func withdrawalReportsFailureAfterShutdown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrWithdrawalFailure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Withdrawal failure")
        let peer = NodeID()
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let attachment = try #require(runtime.channelStoreAttachment)
        let ownership = try #require(runtime.lanOwnership)
        let reservation = try await ownership.reserveActivation()
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterStopAdmission: { await gate.wait() })
        let provision = try await manager.prepareReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation, drainResult: { _ in })
        let withdrawal = Task { try await manager.stopAndWithdrawLogicalChannelProvision(provision, peer: peer, attachment: attachment) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        await attachment.retire()
        await gate.release()
        do {
            _ = try await withdrawal.value
            Issue.record("Withdrawal from a retired attachment should fail")
        } catch let failure as ChannelProvisionWithdrawalFailure {
            #expect(failure.cause as? ApplicationChannelStoreAttachment.Failure == .retired)
        }
        #expect(try await manager.clearLogicalChannelProvision(ifWriter: provision.writer))
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("Withdrawal preserves a grant renewed during shutdown", .timeLimit(.minutes(1)))
    func withdrawalPreservesGrantRenewedDuringShutdown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrWithdrawalRace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Withdrawal race")
        let peer = NodeID()
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let attachment = try #require(runtime.channelStoreAttachment)
        let ownership = try #require(runtime.lanOwnership)
        let reservation = try await ownership.reserveActivation()
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterStopAdmission: { await gate.wait() })
        let original = try await manager.prepareReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation, drainResult: { _ in })
        let withdrawal = Task { try await manager.stopAndWithdrawLogicalChannelProvision(original, peer: peer, attachment: attachment) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        await #expect(throws: ApplicationLANRuntimeError.alreadyRunning) {
            try await manager.configureLogicalChannelProvision(nil)
        }
        let replacement = try await attachment.renewProvision(peer: peer)
        withdrawal.cancel()
        await gate.release()
        #expect(try await withdrawal.value == .replacedDuringStop)
        try await replacement.writer.state.attach(route: UUID())
        #expect(try await !manager.clearLogicalChannelProvision(ifProvisionID: replacement.id))
        #expect(try await manager.clearLogicalChannelProvision(ifProvisionID: original.id))
        #expect(try await attachment.withdraw(peer: peer, ifProvisionID: replacement.id))
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("Conditional withdrawal preserves a superseding grant", .timeLimit(.minutes(1)))
    func conditionalWithdrawalPreservesSupersedingGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrWithdrawOwner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Withdrawal fixture")
        let peer = NodeID()
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let attachment = try #require(runtime.channelStoreAttachment)
        let ownership = try #require(runtime.lanOwnership)
        let reservation = try await ownership.reserveActivation()
        let stops = AsyncStream<Void>.makeStream()
        let manager = ApplicationLANRuntimeManager(mailboxMetadataAttachment: { _, _ in stops.continuation.yield(()) })
        let original = try await manager.prepareReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation, drainResult: { _ in })
        let replacement = try await attachment.renewProvision(peer: peer)
        #expect(try await manager.stopAndWithdrawLogicalChannelProvision(original, peer: peer, attachment: attachment) == .stale)
        try await replacement.writer.state.attach(route: UUID())
        #expect(try await !manager.clearLogicalChannelProvision(ifProvisionID: replacement.id))
        #expect(try await manager.clearLogicalChannelProvision(ifProvisionID: original.id))
        try await manager.configureLogicalChannelProvision(replacement)
        #expect(try await !manager.clearLogicalChannelProvision(ifProvisionID: original.id))
        #expect(try await manager.stopAndWithdrawLogicalChannelProvision(original, peer: peer, attachment: attachment) == .stale)
        #expect(try await manager.stopAndWithdrawLogicalChannelProvision(replacement, peer: NodeID(), attachment: attachment) == .stale)
        #expect(try await manager.stopAndWithdrawLogicalChannelProvision(replacement, peer: peer, attachment: attachment) == .withdrawn)
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await replacement.writer.state.attach(route: UUID())
        }
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
        stops.continuation.finish()
        var events = stops.stream.makeAsyncIterator()
        #expect(await events.next() != nil)
        #expect(await events.next() == nil)
    }

    @Test("Copied activation can be claimed only once", .timeLimit(.minutes(1)))
    func copiedActivationCanBeClaimedOnlyOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrActivationClaim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Claim fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential)
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { _ in await gate.wait() })
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: peer, isCurrent: { true })
        let copy = operation
        let activation = Task { try await operation.activate(grant: .initial({ _ in })) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        do {
            _ = try await copy.activate(grant: .initial({ _ in }))
            Issue.record("A copied activation must not start a second attempt")
        } catch SelectedProfileChannelActivation.Failure.attemptAlreadyUsed {
        }
        await gate.release()
        do {
            _ = try await activation.value
            Issue.record("Startup without a revocation snapshot should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            #expect(cause as? ApplicationLANRuntimeError == .missingRevocationSnapshot)
            #expect(failures.isEmpty)
            #expect(!uncertain)
        }
        do {
            _ = try await operation.activate(grant: .initial({ _ in }))
            Issue.record("A completed activation must not be reused")
        } catch SelectedProfileChannelActivation.Failure.attemptAlreadyUsed {
        }
        let reservation = try await ownership.reserveActivation()
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("Startup rejects a provision superseded by direct renewal", .timeLimit(.minutes(1)))
    func startupRejectsSupersededProvision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrStaleStartup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Stale startup")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential)
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let attachment = try #require(runtime.channelStoreAttachment)
        let reservation = try await ownership.reserveActivation()
        let manager = ApplicationLANRuntimeManager()
        let original = try await manager.prepareReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation, drainResult: { _ in })
        let renewed = try await attachment.renewProvision(peer: peer)
        await #expect(throws: ApplicationChannelProvisionError.invalidAttachment) {
            try await manager.start(configuration: configuration, runtime: runtime, displayName: "Fixture",
                                    activationReservation: reservation)
        }
        #expect(await !manager.running())
        try await renewed.writer.state.attach(route: UUID())
        #expect(try await manager.clearLogicalChannelProvision(ifWriter: original.writer))
        #expect(try await attachment.withdraw(peer: peer, ifProvisionID: renewed.id))
        let next = try await ownership.reserveActivation()
        try await ownership.releaseActivation(next)
        try await profiles.stop()
    }

    @Test("Renewal during preparation preserves the newer grant", .timeLimit(.minutes(1)))
    func renewalDuringPreparationPreservesGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrPrepareRenewal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Preparation fixture")
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let attachment = try #require(runtime.channelStoreAttachment)
        let reservation = try await ownership.reserveActivation()
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { _ in await gate.wait() })
        let preparation = Task {
            try await manager.prepareReservedLogicalChannelProvision(
                peer: peer, profileRuntime: runtime, reservation: reservation, reportCleanup: true, drainResult: { _ in })
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let renewed = try await attachment.renewProvision(peer: peer)
        await gate.release()
        do {
            _ = try await preparation.value
            Issue.record("Superseded preparation should fail")
        } catch let failure as ApplicationChannelPreparationFailure {
            #expect(failure.cause as? ApplicationChannelProvisionError == .invalidAttachment)
            #expect(failure.withdrawalFailure as? ApplicationChannelProvisionError == .configurationInterrupted)
        }
        try await renewed.writer.state.attach(route: UUID())
        #expect(try await attachment.withdraw(peer: peer, ifProvisionID: renewed.id))
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("Direct renewal cannot be withdrawn by stale manager cleanup", .timeLimit(.minutes(1)))
    func directRenewalSurvivesStaleManagerCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrDirectRenewal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Renewal fixture")
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let attachment = try #require(runtime.channelStoreAttachment)
        let reservation = try await ownership.reserveActivation()
        let manager = ApplicationLANRuntimeManager()
        let original = try await manager.prepareReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation, drainResult: { _ in })
        let renewed = try await attachment.renewProvision(peer: peer)
        #expect(original.writer === renewed.writer)
        #expect(try await !manager.withdrawLogicalChannelProvision(original, peer: peer, attachment: attachment))
        try await renewed.writer.state.attach(route: UUID())
        #expect(try await manager.clearLogicalChannelProvision(ifWriter: original.writer))
        #expect(try await attachment.withdraw(peer: peer, ifProvisionID: renewed.id))
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("Stale provision cleanup cannot withdraw a renewed grant", .timeLimit(.minutes(1)))
    func staleProvisionCannotWithdrawRenewal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrProvisionOwner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Provision fixture")
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let attachment = try #require(runtime.channelStoreAttachment)
        let reservation = try await ownership.reserveActivation()
        let manager = ApplicationLANRuntimeManager()
        let original = try await manager.prepareReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation, drainResult: { _ in })
        #expect(try await manager.clearLogicalChannelProvision(ifWriter: original.writer))
        let renewed = try await manager.renewReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation)
        #expect(original.writer === renewed.writer)
        #expect(original.id != renewed.id)
        #expect(try await !manager.withdrawLogicalChannelProvision(original, peer: peer, attachment: attachment))
        let route = UUID()
        try await renewed.writer.state.attach(route: route)
        #expect(try await manager.withdrawLogicalChannelProvision(renewed, peer: peer, attachment: attachment))
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await renewed.writer.state.attach(route: UUID())
        }
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("A stale startup owner cannot stop another startup", .timeLimit(.minutes(1)))
    func staleStartupOwnerCannotStopAnotherStartup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrStartupOwner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Owner fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(beforeLANOwnership: { await gate.wait() })
        let owner = UUID()
        let startup = Task {
            try await manager.start(configuration: configuration, runtime: runtime, displayName: "Fixture",
                                    activationReservation: nil, startupOwner: owner)
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        await manager.stop(ifStartupOwner: UUID())
        await gate.release()
        await #expect(throws: ApplicationLANRuntimeError.missingRevocationSnapshot) { try await startup.value }
        #expect(await !manager.running())
        try await profiles.stop()
    }

    @Test("Lost reservation before handoff is reported during cleanup", .timeLimit(.minutes(1)))
    func lostReservationBeforeHandoffIsReported() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrLostHandoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Lost handoff")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let gate = ChannelActivationTestGate()
        let tokens = AsyncStream<ProfileLANOwnership.ActivationReservation>.makeStream()
        let manager = ApplicationLANRuntimeManager(beforeLANOwnership: { await gate.wait() })
        var operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: peer, isCurrent: { true }
        )
        operation.didReserve = { tokens.continuation.yield($0) }
        let activation = Task { @MainActor in try await operation.activate(grant: .initial({ _ in })) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        var reservations = tokens.stream.makeAsyncIterator()
        let reservation = try #require(await reservations.next())
        try await ownership.releaseActivation(reservation)
        await gate.release()
        do {
            _ = try await activation.value
            Issue.record("Startup with a released reservation should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            #expect(cause as? ProfileLANOwnershipError == .invalidActivationReservation)
            #expect(failures.contains { ($0 as? ProfileLANOwnershipError) == .invalidActivationReservation })
            #expect(!uncertain)
        }
        let next = try await ownership.reserveActivation()
        try await ownership.releaseActivation(next)
        try await profiles.stop()
        tokens.continuation.finish()
    }

    @Test("Reservation failure reports that LAN was stopped", .timeLimit(.minutes(1)))
    func reservationFailureReportsStoppedLAN() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrActivationReservation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Reservation fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")),
            networkID: network, authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let held = try await ownership.reserveActivation()
        let manager = ApplicationLANRuntimeManager()
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: NodeID(), isCurrent: { true }
        )
        do {
            _ = try await operation.activate(grant: .initial({ _ in }))
            Issue.record("A competing reservation should fail")
        } catch let SelectedProfileChannelActivation.Failure.stoppedBeforeReservation(cause) {
            #expect(cause as? ProfileLANOwnershipError == .lanAlreadyOwned)
        }
        #expect(await !manager.running())
        try await ownership.validateActivation(held)
        try await ownership.releaseActivation(held)

        var selectionChecks = 0
        let changedSelection = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: NodeID(), isCurrent: {
                selectionChecks += 1
                return selectionChecks == 1
            }
        )
        do {
            _ = try await changedSelection.activate(grant: .initial({ _ in }))
            Issue.record("A changed selection should fail after stop")
        } catch let SelectedProfileChannelActivation.Failure.stoppedBeforeReservation(cause) {
            guard case .selectionChanged = cause as? SelectedProfileChannelActivation.Failure else {
                Issue.record("Expected the changed selection as the cause")
                return
            }
        }
        let available = try await ownership.reserveActivation()
        try await ownership.releaseActivation(available)
        try await profiles.stop()
    }

    @Test("Selection change during preparation withdraws the new grant", .timeLimit(.minutes(1)))
    func selectionChangesDuringPreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrActivationSelection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Selection fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")),
            networkID: network, authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let gate = ChannelActivationTestGate()
        let captured = AsyncStream<LogicalChannelRouteProvision>.makeStream()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { provision in
            captured.continuation.yield(provision)
            await gate.wait()
        })
        let selection = ChannelActivationSelection()
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: peer, isCurrent: { selection.isCurrent }
        )
        let task = Task { @MainActor in try await operation.activate(grant: .initial({ _ in })) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        selection.isCurrent = false
        await gate.release()
        do {
            _ = try await task.value
            Issue.record("A changed selection should stop activation")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            guard case .selectionChanged = cause as? SelectedProfileChannelActivation.Failure else {
                Issue.record("Expected a selection change")
                return
            }
            #expect(failures.isEmpty)
            #expect(!uncertain)
        }
        var provisions = captured.stream.makeAsyncIterator()
        let provision = try #require(await provisions.next())
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await provision.writer.state.attach(route: UUID())
        }
        let reservation = try await ownership.reserveActivation()
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
        captured.continuation.finish()
    }

    @Test("Cancelled preparation reports successful withdrawal and releases the reservation",
          .timeLimit(.minutes(1)))
    func cancelledPreparation() async throws {
        try await exerciseInterruptedPreparation(interruption: .caller)
    }

    @Test("Lifecycle mutation drains real channel preparation before proceeding", .timeLimit(.minutes(1)))
    func mutationDrainsPreparation() async throws {
        try await exerciseInterruptedPreparation(interruption: .mutation)
    }

    @Test("Model network switch drains real channel preparation", .timeLimit(.minutes(1)))
    func modelSwitchDrainsPreparation() async throws {
        try await exerciseInterruptedPreparation(interruption: .modelSwitch)
    }

    @Test("Preparation reports withdrawal failure after attachment retirement", .timeLimit(.minutes(1)))
    func preparationReportsWithdrawalFailure() async throws {
        try await exerciseInterruptedPreparation(interruption: .retirement)
    }

    @Test("Cancelled reserved renewal withdraws the renewed grant", .timeLimit(.minutes(1)))
    func cancelledReservedRenewal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrRenewalCancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Renewal fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")),
            networkID: network, authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let attachment = try #require(runtime.channelStoreAttachment)
        let ownership = try #require(runtime.lanOwnership)
        let existing = try await attachment.provision(peer: peer, drainResult: { _ in })
        try await attachment.withdraw(peer: peer)
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { _ in await gate.wait() })
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: peer, isCurrent: { true }
        )
        let tasks = SelectedProfileActivationTaskCoordinator()
        let managed = ManagedSelectedProfileChannelActivation(tasks: tasks, operation: operation)
        let request = tasks.admission.makeRequest()
        let activation = Task { @MainActor in try await managed.activate(request: request, grant: .renew) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        activation.cancel()
        await gate.release()
        do {
            _ = try await activation.value
            Issue.record("Cancelled renewal should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            #expect(cause is CancellationError)
            #expect(failures.isEmpty)
            #expect(!uncertain)
        }
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await existing.writer.state.attach(route: UUID())
        }
        let reservation = try await ownership.reserveActivation()
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    @Test("Reserved renewal rejects a token released during preparation", .timeLimit(.minutes(1)))
    func reservedRenewalRejectsReleasedToken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrRenewalReservation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Renewal reservation")
        let peer = NodeID()
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let attachment = try #require(runtime.channelStoreAttachment)
        let ownership = try #require(runtime.lanOwnership)
        let existing = try await attachment.provision(peer: peer, drainResult: { _ in })
        try await attachment.withdraw(peer: peer)
        let reservation = try await ownership.reserveActivation()
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { _ in await gate.wait() })
        let renewal = Task {
            try await manager.renewReservedLogicalChannelProvision(
                peer: peer, profileRuntime: runtime, reservation: reservation
            )
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        try await ownership.releaseActivation(reservation)
        await gate.release()
        await #expect(throws: ProfileLANOwnershipError.invalidActivationReservation) { try await renewal.value }
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await existing.writer.state.attach(route: UUID())
        }
        let next = try await ownership.reserveActivation()
        try await ownership.releaseActivation(next)
        try await profiles.stop()
    }

    @Test("Cancelled reserved renewal preserves a newer grant", .timeLimit(.minutes(1)))
    func cancelledReservedRenewalPreservesNewerGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrRenewalReplacement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Renewal replacement")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential)
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let attachment = try #require(runtime.channelStoreAttachment)
        let ownership = try #require(runtime.lanOwnership)
        _ = try await attachment.provision(peer: peer, drainResult: { _ in })
        try await attachment.withdraw(peer: peer)
        let gate = ChannelActivationTestGate()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { _ in await gate.wait() })
        let operation = SelectedProfileChannelActivation(manager: manager, runtime: runtime,
            configuration: configuration, displayName: "Fixture", peer: peer, isCurrent: { true })
        let activation = Task { try await operation.activate(grant: .renew) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let replacement = try await attachment.renewProvision(peer: peer)
        activation.cancel()
        await gate.release()
        do {
            _ = try await activation.value
            Issue.record("Cancelled renewal should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            #expect(cause is CancellationError)
            #expect(failures.contains { ($0 as? ApplicationChannelProvisionError) == .configurationInterrupted })
            #expect(!uncertain)
        }
        try await replacement.writer.state.attach(route: UUID())
        #expect(try await attachment.withdraw(peer: peer, ifProvisionID: replacement.id))
        let reservation = try await ownership.reserveActivation()
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
    }

    private enum PreparationInterruption { case caller, mutation, modelSwitch, retirement }

    private func exerciseInterruptedPreparation(interruption: PreparationInterruption) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrActivationCancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID(), peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Cancel fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")),
            networkID: network, authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let gate = ChannelActivationTestGate()
        let captured = AsyncStream<LogicalChannelRouteProvision>.makeStream()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { provision in
            captured.continuation.yield(provision)
            await gate.wait()
        })
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: peer, isCurrent: { true }
        )
        let defaults = try #require(UserDefaults(suiteName: "BeakrActivationCancel-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(), profileRuntimeManager: profiles,
            lanRuntimeManager: manager, friendlyNameDefaults: defaults
        )
        let tasks = model.selectedProfileActivationTasks
        let managed = ManagedSelectedProfileChannelActivation(tasks: tasks, operation: operation)
        let request = tasks.admission.makeRequest()
        let task = Task { @MainActor in try await managed.activate(request: request, grant: .initial({ _ in })) }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let mutationStarted = AsyncStream<Void>.makeStream()
        var mutationFinished = false
        let mutation: Task<Void, any Error>?
        if interruption == .mutation || interruption == .modelSwitch {
            mutation = Task { @MainActor in
                mutationStarted.continuation.yield(())
                if interruption == .modelSwitch {
                    await model.switchNetwork(to: NetworkProfileID())
                } else {
                    let lease = try await tasks.beginMutation()
                    try tasks.endMutation(lease)
                }
                mutationFinished = true
            }
            var started = mutationStarted.stream.makeAsyncIterator()
            _ = await started.next()
            #expect(!mutationFinished)
        } else {
            mutation = nil
            if interruption == .retirement {
                let attachment = try #require(runtime.channelStoreAttachment)
                await attachment.retire()
            } else {
                task.cancel()
            }
        }
        await gate.release()
        do {
            _ = try await task.value
            Issue.record("Cancelled preparation should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            if interruption == .retirement {
                #expect(cause as? ApplicationChannelProvisionError == .invalidAttachment)
                #expect(failures.count == 1)
                #expect(failures.first as? ApplicationChannelStoreAttachment.Failure == .retired)
            } else {
                #expect(cause is CancellationError)
                #expect(failures.isEmpty)
            }
            #expect(!uncertain)
        }
        if let mutation {
            try await mutation.value
            #expect(mutationFinished)
            if interruption == .modelSwitch {
                #expect(model.statusMessage == "That network is no longer available on this device.")
            }
        }
        var provisions = captured.stream.makeAsyncIterator()
        let provision = try #require(await provisions.next())
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await provision.writer.state.attach(route: UUID())
        }
        let reservation = try await ownership.reserveActivation()
        try await ownership.releaseActivation(reservation)
        try await profiles.stop()
        captured.continuation.finish()
        mutationStarted.continuation.finish()
    }

    @Test("Failed reserved startup withdraws its grant and releases profile ownership",
          .timeLimit(.minutes(1)))
    func failedStartupCleansUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrActivationFailure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity()
        let authority = CredentialAuthority()
        let network = NetworkID()
        let peer = NodeID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Activation fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")),
            networkID: network, authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let ownership = try #require(runtime.lanOwnership)
        let attachment = try #require(runtime.channelStoreAttachment)
        let captured = AsyncStream<LogicalChannelRouteProvision>.makeStream()
        let manager = ApplicationLANRuntimeManager(afterChannelProvision: { provision in
            captured.continuation.yield(provision)
        })
        let operation = SelectedProfileChannelActivation(
            manager: manager, runtime: runtime, configuration: configuration,
            displayName: "Fixture", peer: peer, isCurrent: { true }
        )
        let tasks = SelectedProfileActivationTaskCoordinator()
        let managed = ManagedSelectedProfileChannelActivation(tasks: tasks, operation: operation)
        do {
            _ = try await managed.activate(request: tasks.admission.makeRequest(), grant: .initial({ _ in }))
            Issue.record("Startup without a revocation snapshot should fail")
        } catch let SelectedProfileChannelActivation.Failure.failed(cause, failures, uncertain) {
            #expect(cause as? ApplicationLANRuntimeError == .missingRevocationSnapshot)
            #expect(failures.isEmpty)
            #expect(!uncertain)
        }
        var capturedProvisions = captured.stream.makeAsyncIterator()
        let failedProvision = try #require(await capturedProvisions.next())
        await #expect(throws: LogicalDataChannelState.Failure.unauthorized) {
            try await failedProvision.writer.state.attach(route: UUID())
        }
        let reservation = try await ownership.reserveActivation()
        let renewed = try await manager.renewReservedLogicalChannelProvision(
            peer: peer, profileRuntime: runtime, reservation: reservation)
        await #expect(throws: ApplicationChannelProvisionError.alreadyConfigured) {
            try await operation.recoverOrdinaryMessaging()
        }
        try await manager.clearLogicalChannelProvision(ifWriter: renewed.writer)
        try await attachment.withdraw(peer: peer)
        try await ownership.releaseActivation(reservation)
        await #expect(throws: ApplicationLANRuntimeError.missingRevocationSnapshot) {
            try await operation.recoverOrdinaryMessaging()
        }
        #expect(await !manager.running())
        try await profiles.stop()
        captured.continuation.finish()
    }
}
