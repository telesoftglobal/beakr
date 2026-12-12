import Foundation
import BeakrNetCore
import BeakrNetAuthority
import BeakrNetSecurity
import Testing
@testable import Beakr

actor ActivationTaskTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    let entered = AsyncStream<Void>.makeStream()

    func wait() async {
        entered.continuation.yield(())
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor SilentActivationTestLAN: ApplicationLANRuntimeManaging {
    private(set) var stopCount = 0
    private var stopGate: ActivationTaskTestGate?
    func start(configuration: DevelopmentAuthorityConfiguration,
               runtime: ApplicationProfileRuntime, displayName: String) async throws {}
    func stop() async {
        stopCount += 1
        if let stopGate { await stopGate.wait() }
    }
    func setStopGate(_ gate: ActivationTaskTestGate?) { stopGate = gate }
}

private struct ObservationFixtureTrust: NodeTrustBootstrapping {
    func enrollAndRecover(using configuration: DevelopmentAuthorityConfiguration,
                          profile: NetworkProfile, revocationSnapshotURL: URL) async throws {}
}

private actor GatedObservationLAN: ApplicationLANRuntimeManaging {
    let gate: ActivationTaskTestGate
    init(gate: ActivationTaskTestGate) { self.gate = gate }
    func start(configuration: DevelopmentAuthorityConfiguration,
               runtime: ApplicationProfileRuntime, displayName: String) async throws {}
    func stop() async {}
    func localNetworkAvailabilityUpdates() async -> AsyncStream<Bool> {
        await gate.wait()
        return AsyncStream { $0.yield(true) }
    }
}

@MainActor
struct SelectedProfileActivationTaskCoordinatorTests {
    @Test("Selected-profile activation requires a ready selected profile")
    func modelActivationRequiresReadySelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrActivationMissingSelection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrActivationMissingSelection-\(UUID().uuidString)"))
        let manager = ApplicationLANRuntimeManager()
        let model = NodeBootstrapModel(identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(), trustBootstrapper: ObservationFixtureTrust(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: manager, friendlyNameDefaults: defaults)
        do {
            _ = try await model.activateSelectedProfileChannel(peer: NodeID(), grant: .initial({ _ in }))
            Issue.record("Activation without a selected profile should fail")
        } catch NodeBootstrapModel.ChannelActivationFailure.selectedProfileUnavailable {
        }
        #expect(await !manager.running())
    }

    @Test("Cancelled stream registration cannot install a LAN observer", .timeLimit(.minutes(1)))
    func cancelledStreamRegistrationCannotInstallObserver() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrObservationCancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Observation fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")), networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: credential)
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let gate = ActivationTaskTestGate()
        let defaults = try #require(UserDefaults(suiteName: "BeakrObservationCancel-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(), trustBootstrapper: ObservationFixtureTrust(),
            profileRuntimeManager: profiles, lanRuntimeManager: GatedObservationLAN(gate: gate), friendlyNameDefaults: defaults)
        let startup = Task { @MainActor in
            await model.startLANRuntime(configuration: configuration, runtime: runtime, forceRestart: false)
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        startup.cancel()
        await gate.release()
        await startup.value
        #expect(model.localNetworkObservationTask == nil)
        _ = await model.applicationWillTerminate()
        try await profiles.stop()
    }

    @Test("Mutation cancels an activation and waits for its cleanup", .timeLimit(.minutes(1)))
    func mutationDrainsRunningActivation() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let working = ActivationTaskTestGate()
        let cleanup = ActivationTaskTestGate()
        var mutationFinished = false
        let cancelled = AsyncStream<Bool>.makeStream()
        let cancellationStarted = AsyncStream<Void>.makeStream()
        let request = coordinator.admission.makeRequest()
        let activation = Task { @MainActor in
            try await coordinator.run(request: request) {
                await withTaskCancellationHandler {
                    await working.wait()
                    cancelled.continuation.yield(Task.isCancelled)
                    await cleanup.wait()
                } onCancel: {
                    cancellationStarted.continuation.yield(())
                }
            }
        }
        var workingEntered = working.entered.stream.makeAsyncIterator()
        _ = await workingEntered.next()
        let mutation = Task { @MainActor in
            let lease = try await coordinator.beginMutation()
            mutationFinished = true
            return lease
        }
        var cancellationSignal = cancellationStarted.stream.makeAsyncIterator()
        _ = await cancellationSignal.next()
        await working.release()
        var cancellation = cancelled.stream.makeAsyncIterator()
        #expect(await cancellation.next() == true)
        var cleanupEntered = cleanup.entered.stream.makeAsyncIterator()
        _ = await cleanupEntered.next()
        #expect(!mutationFinished)
        let duringDrain = coordinator.admission.makeRequest()
        #expect(throws: SelectedProfileActivationAdmission.Failure.busy) {
            try coordinator.admission.beginActivation(duringDrain)
        }
        await cleanup.release()
        let lease = try await mutation.value
        try await activation.value
        try coordinator.endMutation(lease)
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try coordinator.admission.beginActivation(duringDrain)
        }
        cancellationStarted.continuation.finish()
        cancelled.continuation.finish()
    }

    @Test("Shutdown cannot seal while another mutation holds admission", .timeLimit(.minutes(1)))
    func shutdownCannotSealWhileMutationIsHeld() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let gate = ActivationTaskTestGate()
        let cancelled = AsyncStream<Void>.makeStream()
        let activation = Task { @MainActor in
            try await coordinator.run(request: coordinator.admission.makeRequest()) {
                await withTaskCancellationHandler { await gate.wait() } onCancel: { cancelled.continuation.yield(()) }
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let mutation = Task { @MainActor in try await coordinator.beginMutation() }
        var cancellation = cancelled.stream.makeAsyncIterator()
        _ = await cancellation.next()
        await gate.release()
        try await activation.value
        let waitingLease = try await mutation.value
        let terminalLease = try await coordinator.beginMutation()
        #expect(!coordinator.sealForShutdown(terminalLease))
        try coordinator.endMutation(waitingLease)
        #expect(coordinator.sealForShutdown(terminalLease))
        await #expect(throws: SelectedProfileActivationTaskCoordinator.Failure.shutdown) { try await coordinator.beginMutation() }
        cancelled.continuation.finish()
    }

    @Test("Network switch waits for managed activation cleanup", .timeLimit(.minutes(1)))
    func switchDrainsManagedActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrSwitchDrain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        let defaults = try #require(UserDefaults(suiteName: "BeakrSwitchDrain-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: profiles,
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        let gate = ActivationTaskTestGate()
        let cancellation = AsyncStream<Void>.makeStream()
        let initialStatus = model.statusMessage
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) {
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    cancellation.continuation.yield(())
                }
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        var switchFinished = false
        let switching = Task { @MainActor in
            await model.switchNetwork(to: NetworkProfileID())
            switchFinished = true
        }
        var cancelled = cancellation.stream.makeAsyncIterator()
        _ = await cancelled.next()
        #expect(!switchFinished)
        #expect(model.statusMessage == initialStatus)
        await gate.release()
        try await activation.value
        await switching.value
        #expect(switchFinished)
        #expect(model.statusMessage == "That network is no longer available on this device.")
        cancellation.continuation.finish()
    }

    @Test("Backgrounding drains managed activation", .timeLimit(.minutes(1)))
    func backgroundDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .background)
    }

    @Test("Forgetting drains managed activation", .timeLimit(.minutes(1)))
    func forgettingDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .forget)
    }

    @Test("Termination drains managed activation", .timeLimit(.minutes(1)))
    func terminationDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .terminate)
    }

    @Test("Reentrant termination reports incomplete until retried outside activation", .timeLimit(.minutes(1)))
    func reentrantTerminationDoesNotReportCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrTermination-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrTermination-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        var completedInsideActivation: Bool?
        try await model.selectedProfileActivationTasks.run(
            request: model.selectedProfileActivationAdmission.makeRequest()
        ) {
            completedInsideActivation = await model.applicationWillTerminate()
            #expect(Task.isCancelled)
        }
        #expect(completedInsideActivation == false)
        #expect(await model.applicationWillTerminate())
    }

    @Test("Termination seals admission before waiting for LAN shutdown", .timeLimit(.minutes(1)))
    func terminationSealsBeforeLANStopReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrTerminationSeal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrTerminationSeal-\(UUID().uuidString)"))
        let lan = SilentActivationTestLAN()
        let gate = ActivationTaskTestGate()
        await lan.setStopGate(gate)
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: lan, friendlyNameDefaults: defaults
        )
        let termination = Task { @MainActor in await model.applicationWillTerminate() }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        await #expect(throws: SelectedProfileActivationTaskCoordinator.Failure.shutdown) {
            try await model.selectedProfileActivationTasks.beginMutation()
        }
        var ran = false
        do {
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) { ran = true }
            Issue.record("Activation entered while shutdown was stopping LAN")
        } catch SelectedProfileActivationTaskCoordinator.Failure.shutdown {
            #expect(!ran)
        }
        await gate.release()
        #expect(await termination.value)
    }

    @Test("Termination retries after an admitted mutation finishes", .timeLimit(.minutes(1)))
    func terminationWaitsForExistingMutationByRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrTerminationMutation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrTerminationMutation-\(UUID().uuidString)"))
        let lan = SilentActivationTestLAN()
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: lan, friendlyNameDefaults: defaults
        )
        let mutation = try await model.selectedProfileActivationTasks.beginMutation()
        #expect(await !model.applicationWillTerminate())
        #expect(await lan.stopCount == 0)
        try model.selectedProfileActivationTasks.endMutation(mutation)
        #expect(await model.applicationWillTerminate())
        #expect(await lan.stopCount == 1)
    }

    @Test("Termination from a runtime transition reports incomplete", .timeLimit(.minutes(1)))
    func transitionTerminationReportsIncomplete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrTransitionTermination-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrTransitionTermination-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(), friendlyNameDefaults: defaults
        )
        var result: Bool?
        await model.queueRuntimeTransition { model in result = await model.applicationWillTerminate() }
        #expect(result == false)
        #expect(await model.applicationWillTerminate())
        var activationRan = false
        do {
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) { activationRan = true }
            Issue.record("Shutdown should keep channel activation admission closed")
        } catch SelectedProfileActivationTaskCoordinator.Failure.shutdown {
            #expect(!activationRan)
        }
        await #expect(throws: SelectedProfileActivationTaskCoordinator.Failure.shutdown) {
            try await model.selectedProfileActivationTasks.beginMutation()
        }
        let status = model.statusMessage
        await model.deleteArchivedContext(ContextID())
        #expect(model.statusMessage == status)
    }

    @Test("Reentrant backgrounding automatically checkpoints after activation cleanup", .timeLimit(.minutes(1)))
    func reentrantBackgroundCancelsActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrBackground-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrBackground-\(UUID().uuidString)"))
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Background fixture")
        let permissions = SharedStatusPermissionCoordinator()
        _ = try await permissions.store(profile: profile, rootURL: root)
        let permissionURL = root.appendingPathComponent(StatusPermissionOperation.read.filename)
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults, statusPermissions: permissions
        )
        var cancelled = false
        try await model.selectedProfileActivationTasks.run(
            request: model.selectedProfileActivationAdmission.makeRequest()
        ) {
            await model.applicationDidEnterBackground()
            cancelled = Task.isCancelled
        }
        #expect(cancelled)
        var checkpointed = false
        for _ in 0..<200 {
            let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: permissionURL)) as? [String: Any])
            if document["sessionOpen"] as? Bool == false { checkpointed = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(checkpointed)
    }

    @Test("Background from a runtime transition retries after the transition returns", .timeLimit(.minutes(1)))
    func transitionBackgroundRetriesAfterReturn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrTransitionBackground-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrTransitionBackground-\(UUID().uuidString)"))
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Transition background")
        let permissions = SharedStatusPermissionCoordinator()
        _ = try await permissions.store(profile: profile, rootURL: root)
        let permissionURL = root.appendingPathComponent(StatusPermissionOperation.read.filename)
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(), friendlyNameDefaults: defaults, statusPermissions: permissions
        )
        let gate = ActivationTaskTestGate()
        let transition = Task { @MainActor in
            await model.queueRuntimeTransition { model in
                await model.applicationDidEnterBackground()
                await gate.wait()
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let before = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: permissionURL)) as? [String: Any])
        #expect(before["sessionOpen"] as? Bool == true)
        await gate.release()
        await transition.value
        var checkpointed = false
        for _ in 0..<200 {
            let document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: permissionURL)) as? [String: Any])
            if document["sessionOpen"] as? Bool == false { checkpointed = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(checkpointed)
    }

    @Test("Foreground during a background drain preserves the pending checkpoint", .timeLimit(.minutes(1)))
    func foregroundDuringBackgroundDrain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrBackgroundRace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrBackgroundRace-\(UUID().uuidString)"))
        let profile = try NetworkProfile(networkID: NetworkID(), localNodeID: NodeID(), displayName: "Background race")
        let permissions = SharedStatusPermissionCoordinator()
        _ = try await permissions.store(profile: profile, rootURL: root)
        let permissionURL = root.appendingPathComponent(StatusPermissionOperation.read.filename)
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(), friendlyNameDefaults: defaults, statusPermissions: permissions
        )
        let cleanup = ActivationTaskTestGate()
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) {
                await model.applicationDidEnterBackground()
                await cleanup.wait()
            }
        }
        var cleanupEntered = cleanup.entered.stream.makeAsyncIterator()
        _ = await cleanupEntered.next()
        let started = AsyncStream<Void>.makeStream()
        let background = Task { @MainActor in
            started.continuation.yield(())
            await model.applicationDidEnterBackground()
        }
        var backgroundStarted = started.stream.makeAsyncIterator()
        _ = await backgroundStarted.next()
        let secondStarted = AsyncStream<Void>.makeStream()
        let secondBackground = Task { @MainActor in
            secondStarted.continuation.yield(())
            await model.applicationDidEnterBackground()
        }
        var secondSignal = secondStarted.stream.makeAsyncIterator()
        _ = await secondSignal.next()
        let foregroundStarted = AsyncStream<Void>.makeStream()
        var foregroundFinished = false
        let foreground = Task { @MainActor in
            foregroundStarted.continuation.yield(())
            await model.applicationBecameActive()
            foregroundFinished = true
        }
        var foregroundSignal = foregroundStarted.stream.makeAsyncIterator()
        _ = await foregroundSignal.next()
        #expect(!foregroundFinished)
        await cleanup.release()
        try await activation.value
        await background.value
        await secondBackground.value
        await foreground.value
        let foregroundDocument = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: permissionURL)) as? [String: Any])
        #expect(foregroundDocument["sessionOpen"] as? Bool == true)
        await model.applicationDidEnterBackground()
        let backgroundDocument = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: permissionURL)) as? [String: Any])
        #expect(backgroundDocument["sessionOpen"] as? Bool == false)
        started.continuation.finish()
        secondStarted.continuation.finish()
        foregroundStarted.continuation.finish()
    }

    @Test("Reentrant foreground does not wait for its own activation", .timeLimit(.minutes(1)))
    func reentrantForegroundDoesNotWaitForItself() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrForegroundReentry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrForegroundReentry-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(), configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(), friendlyNameDefaults: defaults
        )
        let gate = ActivationTaskTestGate()
        var foregroundReturned = false
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) {
                await model.applicationDidEnterBackground()
                await gate.wait()
                await model.applicationBecameActive()
                foregroundReturned = true
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let started = AsyncStream<Void>.makeStream()
        let background = Task { @MainActor in
            started.continuation.yield(())
            await model.applicationDidEnterBackground()
        }
        var backgroundStarted = started.stream.makeAsyncIterator()
        _ = await backgroundStarted.next()
        await gate.release()
        try await activation.value
        await background.value
        #expect(foregroundReturned)
        started.continuation.finish()
    }

    @Test("Deletion drains managed activation", .timeLimit(.minutes(1)))
    func deletionDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .delete)
    }

    @Test("Configuration changes drain managed activation", .timeLimit(.minutes(1)))
    func configurationDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .configuration)
    }

    @Test("Startup drains managed activation", .timeLimit(.minutes(1)))
    func startupDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .startup)
    }

    @Test("Credential recovery drains managed activation", .timeLimit(.minutes(1)))
    func credentialRecoveryDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .credential)
    }

    @Test("Network creation drains managed activation", .timeLimit(.minutes(1)))
    func creationDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .creation)
    }

    @Test("Network renaming drains managed activation", .timeLimit(.minutes(1)))
    func renameDrainsManagedActivation() async throws {
        try await lifecycleDrainsManagedActivation(mode: .rename)
    }

    private enum LifecycleMode {
        case background, forget, terminate, delete, configuration, startup, credential, creation, rename
    }

    private func lifecycleDrainsManagedActivation(mode: LifecycleMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrLifecycleDrain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        let defaults = try #require(UserDefaults(suiteName: "BeakrLifecycleDrain-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: profiles,
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        model.authorityPort = "invalid"
        let gate = ActivationTaskTestGate()
        let cancellation = AsyncStream<Void>.makeStream()
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) {
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: {
                    cancellation.continuation.yield(())
                }
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        var lifecycleFinished = false
        let lifecycle = Task { @MainActor in
            switch mode {
            case .background: await model.applicationDidEnterBackground()
            case .forget: await model.forgetJoinedNetwork(NetworkProfileID())
            case .terminate: await model.applicationWillTerminate()
            case .delete: await model.deleteOwnedNetwork(NetworkProfileID())
            case .configuration: await model.saveDevelopmentConfiguration()
            case .startup: await model.start()
            case .credential: await model.enrollAndRecoverTrust()
            case .creation: await model.createNetwork()
            case .rename: await model.renameOwnedNetwork(NetworkProfileID(), to: "Fixture")
            }
            lifecycleFinished = true
        }
        var cancelled = cancellation.stream.makeAsyncIterator()
        _ = await cancelled.next()
        #expect(!lifecycleFinished)
        await gate.release()
        try await activation.value
        await lifecycle.value
        #expect(lifecycleFinished)
        if case .forget = mode {
            #expect(model.statusMessage == "That network is no longer available on this device.")
        }
        if case .delete = mode {
            #expect(model.statusMessage == "Only the device that created this network can delete it.")
        }
        cancellation.continuation.finish()
    }

    @Test("Queued activation is invalidated by reentrant revocation removal", .timeLimit(.minutes(1)))
    func queuedActivationCannotBlockRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrRevocationQueue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        let defaults = try #require(UserDefaults(suiteName: "BeakrRevocationQueue-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: profiles,
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        let gate = ActivationTaskTestGate()
        let queued = AsyncStream<Void>.makeStream()
        let outcomes = AsyncStream<Bool>.makeStream()
        let first = Task { @MainActor in
            await model.queueRuntimeTransition { model in
                await gate.wait()
                await model.removeRevokedActiveNetwork()
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let request = model.selectedProfileActivationAdmission.makeRequest()
        let second = Task { @MainActor in
            queued.continuation.yield(())
            await model.queueRuntimeTransition { model in
                do {
                    try await model.selectedProfileActivationTasks.run(request: request) {
                        outcomes.continuation.yield(false)
                    }
                } catch SelectedProfileActivationAdmission.Failure.staleRequest {
                    outcomes.continuation.yield(true)
                } catch {
                    outcomes.continuation.yield(false)
                }
            }
        }
        var waiting = queued.stream.makeAsyncIterator()
        _ = await waiting.next()
        await gate.release()
        await first.value
        await second.value
        var results = outcomes.stream.makeAsyncIterator()
        #expect(await results.next() == true)
        #expect(model.state == .needsConfiguration)
        queued.continuation.finish()
        outcomes.continuation.finish()
    }

    @Test("An expired transition context does not block independent activation", .timeLimit(.minutes(1)))
    func staleTransitionChildCanActivate() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let oldChildGate = ActivationTaskTestGate()
        let laterTransitionGate = ActivationTaskTestGate()
        var oldChild: Task<Bool, Never>?
        await coordinator.withRuntimeTransition {
            oldChild = Task { @MainActor in
                await oldChildGate.wait()
                do {
                    try await coordinator.run(request: coordinator.admission.makeRequest()) {}
                    return true
                } catch { return false }
            }
        }
        let child = try #require(oldChild)
        var childEntered = oldChildGate.entered.stream.makeAsyncIterator()
        _ = await childEntered.next()
        let laterTransition = Task { @MainActor in
            await coordinator.withRuntimeTransition { await laterTransitionGate.wait() }
        }
        var laterEntered = laterTransitionGate.entered.stream.makeAsyncIterator()
        _ = await laterEntered.next()
        await oldChildGate.release()
        #expect(await child.value)
        await laterTransitionGate.release()
        await laterTransition.value
    }

    @Test("A runtime transition cannot await an activation it owns", .timeLimit(.minutes(1)))
    func transitionRejectsManagedActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrTransitionActivation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrTransitionActivation-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        var rejected = false
        var operationRan = false
        await model.queueRuntimeTransition { model in
            do {
                try await model.selectedProfileActivationTasks.run(
                    request: model.selectedProfileActivationAdmission.makeRequest()
                ) { operationRan = true }
            } catch SelectedProfileActivationTaskCoordinator.Failure.activationInsideRuntimeTransition {
                rejected = true
            } catch {
                Issue.record("Unexpected activation failure: \(error)")
            }
        }
        #expect(rejected)
        #expect(!operationRan)
        try await model.selectedProfileActivationTasks.run(
            request: model.selectedProfileActivationAdmission.makeRequest()
        ) { operationRan = true }
        #expect(operationRan)
    }

    @Test("Queued restart does not wait inside the transition for activation cleanup", .timeLimit(.minutes(1)))
    func queuedRestartDoesNotWaitForActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrRestartAdmission-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrRestartAdmission-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        let gate = ActivationTaskTestGate()
        let cancelled = AsyncStream<Void>.makeStream()
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) {
                await withTaskCancellationHandler {
                    await gate.wait()
                } onCancel: { cancelled.continuation.yield(()) }
            }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        var rejected = false
        await model.queueRuntimeTransition { model in
            do {
                let lease = try await model.selectedProfileActivationTasks.beginRuntimeRestartMutation()
                try model.selectedProfileActivationTasks.endMutation(lease)
            } catch SelectedProfileActivationTaskCoordinator.Failure.runtimeTransitionWouldWaitForActivation {
                rejected = true
            } catch {
                Issue.record("Unexpected restart admission failure: \(error)")
            }
        }
        #expect(rejected)
        var cancellations = cancelled.stream.makeAsyncIterator()
        _ = await cancellations.next()
        await gate.release()
        try await activation.value
        cancelled.continuation.finish()
    }

    @Test("Interrupted LAN restart reports an actionable failure", .timeLimit(.minutes(1)))
    func interruptedRestartReportsFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrRestartStatus-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = NodeIdentity(), authority = CredentialAuthority(), network = NetworkID()
        let profile = try NetworkProfile(networkID: network, localNodeID: identity.nodeID, displayName: "Restart fixture")
        let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
            networkID: network, environment: "test", validity: 3_600, serviceScopes: ["lan"], now: Date())
        let configuration = DevelopmentAuthorityConfiguration(
            controlPlaneURL: try #require(URL(string: "https://authority.example")),
            networkID: network, authorityPublicKey: authority.publicKeyRepresentation, credential: credential
        )
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(profile)
        let runtime = try await profiles.start(profile: profile)
        let defaults = try #require(UserDefaults(suiteName: "BeakrRestartStatus-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: profiles, lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        let gate = ActivationTaskTestGate()
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) { await gate.wait() }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        await model.queueRuntimeTransition { model in
            await model.startLANRuntime(configuration: configuration, runtime: runtime, forceRestart: true)
        }
        #expect(model.activeNetworkConnectivity == .failed)
        #expect(model.statusMessage.contains("Reconnect to retry"))
        await gate.release()
        try await activation.value
        try await profiles.stop()
    }

    @Test("Reentrant revocation waits for cleanup and excludes another mutation", .timeLimit(.minutes(1)))
    func reentrantRevocationHandoff() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let cleanup = ActivationTaskTestGate()
        let revocation = ActivationTaskTestGate()
        let deferred = AsyncStream<Bool>.makeStream()
        let callbackCancelled = AsyncStream<Bool>.makeStream()
        let activation = Task { @MainActor in
            try await coordinator.run(request: coordinator.admission.makeRequest()) {
                let accepted = coordinator.deferRevocationIfReentrant {
                    callbackCancelled.continuation.yield(Task.isCancelled)
                    do {
                        let nested = try await coordinator.beginMutation()
                        await revocation.wait()
                        try coordinator.endMutation(nested)
                    } catch {
                        Issue.record("Deferred revocation could not acquire its nested mutation")
                    }
                }
                deferred.continuation.yield(accepted && Task.isCancelled)
                await cleanup.wait()
            }
        }
        var deferredResult = deferred.stream.makeAsyncIterator()
        #expect(await deferredResult.next() == true)
        var cleanupEntered = cleanup.entered.stream.makeAsyncIterator()
        _ = await cleanupEntered.next()
        var mutationFinished = false
        let competingStarted = AsyncStream<Void>.makeStream()
        let competing = Task { @MainActor in
            competingStarted.continuation.yield(())
            let lease = try await coordinator.beginMutation()
            mutationFinished = true
            return lease
        }
        var started = competingStarted.stream.makeAsyncIterator()
        _ = await started.next()
        await cleanup.release()
        var revocationEntered = revocation.entered.stream.makeAsyncIterator()
        _ = await revocationEntered.next()
        var callbackState = callbackCancelled.stream.makeAsyncIterator()
        #expect(await callbackState.next() == false)
        #expect(!mutationFinished)
        let request = coordinator.admission.makeRequest()
        #expect(throws: SelectedProfileActivationAdmission.Failure.busy) {
            try coordinator.admission.beginActivation(request)
        }
        await revocation.release()
        try await activation.value
        let lease = try await competing.value
        #expect(mutationFinished)
        try coordinator.endMutation(lease)
        #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try coordinator.admission.beginActivation(request)
        }
        deferred.continuation.finish()
        callbackCancelled.continuation.finish()
        competingStarted.continuation.finish()
    }

    @Test("Queued revocation returns before independently running activation cleans up", .timeLimit(.minutes(1)))
    func queuedRevocationDefersRunningActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrQueuedRemoval-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "BeakrQueuedRemoval-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: ApplicationProfileRuntimeManager(applicationRoot: root),
            lanRuntimeManager: SilentActivationTestLAN(), friendlyNameDefaults: defaults
        )
        let gate = ActivationTaskTestGate()
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) { await gate.wait() }
        }
        var entered = gate.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        let initialState = model.state
        await model.queueRuntimeTransition { model in
            await model.removeRevokedActiveNetwork()
        }
        #expect(model.state == initialState)
        let request = model.selectedProfileActivationAdmission.makeRequest()
        #expect(throws: SelectedProfileActivationAdmission.Failure.busy) {
            try model.selectedProfileActivationAdmission.beginActivation(request)
        }
        await gate.release()
        try await activation.value
        #expect(model.state == .needsConfiguration)
        #expect(model.statusMessage.contains("Membership has been revoked"))
    }

    @Test("A queued revocation during a deferred callback is also drained", .timeLimit(.minutes(1)))
    func revocationDuringDeferredCallbackIsDrained() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let firstCallback = ActivationTaskTestGate()
        var secondRan = false
        let activation = Task { @MainActor in
            try await coordinator.run(request: coordinator.admission.makeRequest()) {
                _ = coordinator.deferRevocationIfReentrant { await firstCallback.wait() }
            }
        }
        var entered = firstCallback.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        await coordinator.withRuntimeTransition {
            #expect(coordinator.deferRevocationIfReentrant { secondRan = true })
        }
        #expect(!secondRan)
        await firstCallback.release()
        try await activation.value
        #expect(secondRan)
        let lease = try await coordinator.beginMutation()
        try coordinator.endMutation(lease)
    }

    @Test("Model defers reentrant revocation until activation cleanup", .timeLimit(.minutes(1)))
    func modelDefersReentrantRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrDeferredRevocation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        let defaults = try #require(UserDefaults(suiteName: "BeakrDeferredRevocation-\(UUID().uuidString)"))
        let model = NodeBootstrapModel(
            identityLoader: KeychainNodeIdentityLoader(),
            configurationStore: DevelopmentAuthorityConfigurationStore(),
            trustBootstrapper: DevelopmentNodeTrustBootstrapper(),
            profileRuntimeManager: profiles,
            lanRuntimeManager: SilentActivationTestLAN(),
            friendlyNameDefaults: defaults
        )
        let cleanup = ActivationTaskTestGate()
        let initialState = model.state
        let activation = Task { @MainActor in
            try await model.selectedProfileActivationTasks.run(
                request: model.selectedProfileActivationAdmission.makeRequest()
            ) {
                await model.removeRevokedActiveNetwork()
                await cleanup.wait()
            }
        }
        var entered = cleanup.entered.stream.makeAsyncIterator()
        _ = await entered.next()
        #expect(model.state == initialState)
        await cleanup.release()
        try await activation.value
        #expect(model.state == .needsConfiguration)
        #expect(model.statusMessage.contains("Membership has been revoked"))
    }

    @Test("A child of an old activation cannot cancel a later activation", .timeLimit(.minutes(1)))
    func staleActivationChildCannotCancelNewActivation() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let oldChildGate = ActivationTaskTestGate()
        let newActivationGate = ActivationTaskTestGate()
        var oldChild: Task<Bool, Never>?
        try await coordinator.run(request: coordinator.admission.makeRequest()) {
            oldChild = Task { @MainActor in
                await oldChildGate.wait()
                return coordinator.cancelActivationIfReentrant()
            }
        }
        let child = try #require(oldChild)
        var oldChildEntered = oldChildGate.entered.stream.makeAsyncIterator()
        _ = await oldChildEntered.next()
        var newActivationWasCancelled = false
        let activation = Task { @MainActor in
            try await coordinator.run(request: coordinator.admission.makeRequest()) {
                await newActivationGate.wait()
                newActivationWasCancelled = Task.isCancelled
            }
        }
        var newActivationEntered = newActivationGate.entered.stream.makeAsyncIterator()
        _ = await newActivationEntered.next()
        await oldChildGate.release()
        #expect(await child.value == false)
        await newActivationGate.release()
        try await activation.value
        #expect(!newActivationWasCancelled)
    }

    @Test("Activation cannot wait for its own lifecycle mutation")
    func reentrantMutationFailsWithoutWaiting() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let results = AsyncStream<Bool>.makeStream()
        try await coordinator.run(request: coordinator.admission.makeRequest()) {
            do {
                let lease = try await coordinator.beginMutation()
                try coordinator.endMutation(lease)
                results.continuation.yield(false)
            } catch SelectedProfileActivationTaskCoordinator.Failure.reentrantMutation {
                results.continuation.yield(true)
            } catch {
                results.continuation.yield(false)
            }
        }
        var values = results.stream.makeAsyncIterator()
        #expect(await values.next() == true)
        results.continuation.finish()
    }

    @Test("Mutation invalidates activation waiting outside the coordinator")
    func queuedActivationDoesNotBlockMutation() async throws {
        let coordinator = SelectedProfileActivationTaskCoordinator()
        let queued = coordinator.admission.makeRequest()
        let lease = try await coordinator.beginMutation()
        await #expect(throws: SelectedProfileActivationAdmission.Failure.staleRequest) {
            try await coordinator.run(request: queued) {}
        }
        try coordinator.endMutation(lease)
    }
}
