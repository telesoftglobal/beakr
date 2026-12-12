#if DEBUG
import Foundation
import Observation
import SwiftUI
import BeakrNetAuthority
import BeakrNetCore
import BeakrNetData
import BeakrNetHost
import BeakrNetSecurity

/// Disposable UI fixture. It is only reachable through the isolated test host.
@MainActor
struct ChannelGrantModelUITestFixture: View {
    @State private var fixture: ChannelGrantModelFixture?
    @State private var failure: String?
    @State private var gateArmed = false
    @State private var cancellationObserved = false
    @State private var exchangeResult: String?
    @State private var storeResult: String?
    @State private var withdrawalResult: String?
    @State private var reconnectResult: String?
    @State private var reconnectReady = false
    @State private var reconciliationGateArmed = false
    @State private var reconciliationGateEntered = false
    @State private var reconciliationCancelled = false
    @State private var lifecycleResult: String?
    @State private var userConnectionResult: String?
    @State private var userTrafficResult: String?
    @State private var peerRestartResult: String?
    @State private var savedReadArmed = false
    @State private var savedReadHeld = false
    @State private var savedReadFinished = false
    @State private var channelActionArmed = false
    @State private var channelActionHeld = false
    @State private var channelActionCancelled = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Isolated channel model fixture").accessibilityIdentifier("channelModelUIFixture")
                if let fixture {
                    Text(fixture.model.profileID == fixture.firstProfile.id.rawValue ? "Fixture profile one" : "Fixture profile two")
                        .accessibilityIdentifier("fixtureSelectedProfile")
                    LocalChannelGrantControls(bootstrap: fixture.model)
                    Button("Hold Fixture Saved Read") {
                        Task { await fixture.savedReadGate.arm(); savedReadArmed = true }
                    }
                    if savedReadArmed { Text("Fixture saved read armed") }
                    if savedReadHeld { Text("Fixture saved read held") }
                    if savedReadFinished { Text("Fixture saved read finished") }
                    Button("Release Fixture Saved Read") { Task { await fixture.savedReadGate.release() } }
                        .task { for await _ in fixture.savedReadGate.arrivals.stream { savedReadHeld = true } }
                        .task { for await _ in fixture.savedReadGate.completions.stream { savedReadFinished = true } }
                    Button("Hold Fixture Channel Action") {
                        Task { await fixture.channelActionGate.arm(); channelActionArmed = true }
                    }
                    if channelActionArmed { Text("Fixture channel action armed") }
                    if channelActionHeld { Text("Fixture channel action held") }
                    if channelActionCancelled { Text("Fixture channel action cancelled") }
                    Button("Release Fixture Channel Action") { Task { await fixture.channelActionGate.release() } }
                        .task { for await _ in fixture.channelActionGate.arrivals.stream { channelActionHeld = true } }
                        .task { for await _ in fixture.channelActionGate.cancellations.stream { channelActionCancelled = true } }
                    Button("Hold Fixture Restoration") {
                        Task { await fixture.reconciliationGate.arm(); reconciliationGateArmed = true }
                    }
                    if reconciliationGateArmed { Text("Fixture restoration gate armed") }
                    if reconciliationGateEntered { Text("Fixture restoration result held") }
                    if reconciliationCancelled { Text("Fixture restoration cancellation observed") }
                    Button("Release Fixture Restoration") { Task { await fixture.reconciliationGate.release() } }
                        .task {
                            for await _ in fixture.reconciliationGate.arrivals.stream { reconciliationGateEntered = true }
                        }
                        .task {
                            for await _ in fixture.reconciliationGate.cancellations.stream { reconciliationCancelled = true }
                        }
                    Button("Background Fixture Model") {
                        Task { await fixture.model.applicationDidEnterBackground(); lifecycleResult = "Fixture background completed" }
                    }
                    Button("Terminate Fixture Model") {
                        Task {
                            lifecycleResult = await fixture.model.applicationWillTerminate()
                                ? "Fixture termination completed" : "Fixture termination failed"
                        }
                    }
                    if let lifecycleResult { Text(lifecycleResult).accessibilityIdentifier("channelFixtureLifecycleResult") }
                    if let peerModel = fixture.peerModel {
                        Divider()
                        Text("Fixture peer controls")
                        LocalChannelGrantControls(bootstrap: peerModel)
                        Button("Connect Fixture Peers") {
                            Task {
                                do { try await fixture.connect(); userConnectionResult = "Fixture peers connected" }
                                catch { userConnectionResult = "Fixture connection failed: \(error)" }
                            }
                        }
                        if let userConnectionResult { Text(userConnectionResult).accessibilityIdentifier("channelFixtureConnectionResult") }
                        Button("Verify User Channel Traffic") {
                            Task {
                                do { try await fixture.verifyUserTraffic(); userTrafficResult = "User channel traffic verified" }
                                catch { userTrafficResult = "User channel traffic failed: \(error)" }
                            }
                        }
                        Button("Send Fixture Binary") {
                            Task {
                                do { try await fixture.sendBinary(); userTrafficResult = "Fixture binary sent" }
                                catch { userTrafficResult = "Fixture binary failed: \(error)" }
                            }
                        }
                        if let userTrafficResult { Text(userTrafficResult).accessibilityIdentifier("channelFixtureUserTrafficResult") }
                        Button("Reopen User Channel Store") {
                            Task {
                                do { try await fixture.reopenUserStore(); storeResult = "User channel store verified" }
                                catch { storeResult = "User channel store failed: \(error)" }
                            }
                        }
                        Button("Restart Fixture Receiver") {
                            Task {
                                do { try await fixture.restartReceiver(); peerRestartResult = "Fixture receiver restarted" }
                                catch { peerRestartResult = "Fixture receiver restart failed: \(error)" }
                            }
                        }
                        if let peerRestartResult { Text(peerRestartResult).accessibilityIdentifier("channelFixtureRestartResult") }
                        Button("Exchange Fixture Channels") {
                            exchangeResult = nil
                            Task {
                                do { try await fixture.exchange(); exchangeResult = "Fixture channels exchanged" }
                                catch { exchangeResult = "Fixture exchange failed: \(error)" }
                            }
                        }
                        if let exchangeResult { Text(exchangeResult).accessibilityIdentifier("channelFixtureExchangeResult") }
                        Button("Reconnect Fixture Channels") {
                            reconnectResult = nil
                            reconnectReady = false
                            Task {
                                do { try await fixture.reconnect(); reconnectResult = "Fixture reconciliation verified" }
                                catch { reconnectResult = "Fixture reconciliation failed: \(error)" }
                            }
                        }
                        if reconnectReady { Text("Fixture replacement route ready") }
                        Button("Continue Fixture Reconnect") { Task { await fixture.reconnectGate.release() } }
                            .task {
                                for await _ in fixture.reconnectGate.arrivals.stream { reconnectReady = true }
                            }
                        if let reconnectResult { Text(reconnectResult).accessibilityIdentifier("channelFixtureReconnectResult") }
                        Button("Check Fixture Withdrawal") {
                            withdrawalResult = nil
                            Task {
                                do { try await fixture.checkWithdrawal(); withdrawalResult = "Fixture withdrawal verified" }
                                catch { withdrawalResult = "Fixture withdrawal failed: \(error)" }
                            }
                        }
                        if let withdrawalResult { Text(withdrawalResult).accessibilityIdentifier("channelFixtureWithdrawalResult") }
                        Button("Reopen Fixture Store") {
                            storeResult = nil
                            Task {
                                do { try await fixture.reopenStore(); storeResult = "Fixture store verified" }
                                catch { storeResult = "Fixture store failed: \(error)" }
                            }
                        }
                        if let storeResult { Text(storeResult).accessibilityIdentifier("channelFixtureStoreResult") }
                    }
                    Button("Hold Next Fixture Grant") {
                        Task { await fixture.gate.arm(); gateArmed = true }
                    }
                    if gateArmed { Text("Fixture grant gate armed") }
                    if cancellationObserved { Text("Fixture grant cancellation observed") }
                    Button("Switch Fixture Profile") { Task { await fixture.model.switchNetwork(to: fixture.secondProfile.id) } }
                    Button("Release Fixture Grant") { Task { await fixture.gate.release() } }
                        .task {
                            for await _ in fixture.gate.cancellations.stream { cancellationObserved = true }
                        }
                } else if let failure {
                    Text(failure).accessibilityIdentifier("channelModelFixtureFailure")
                } else {
                    ProgressView("Preparing fixture…")
                }
            }
            .padding()
        }
        .task {
            do { fixture = try await ChannelGrantModelFixture.make() }
            catch { failure = "Fixture setup failed: \(error)" }
        }
    }
}

@MainActor
@Observable
private final class ChannelGrantModelFixture {
    let model: NodeBootstrapModel
    let firstProfile: NetworkProfile
    let secondProfile: NetworkProfile
    let gate: ChannelGrantFixtureGate
    let reconnectGate: ChannelGrantFixtureGate
    let reconciliationGate: ChannelGrantFixtureGate
    let savedReadGate: ChannelGrantFixtureGate
    let channelActionGate: ChannelGrantFixtureGate
    var peerModel: NodeBootstrapModel?
    let link: ChannelGrantFixtureLink?
    let localProfiles: ApplicationProfileRuntimeManager
    let restartPeer: (@MainActor () async throws -> NodeBootstrapModel)?

    init(model: NodeBootstrapModel, firstProfile: NetworkProfile, secondProfile: NetworkProfile, gate: ChannelGrantFixtureGate, reconnectGate: ChannelGrantFixtureGate, reconciliationGate: ChannelGrantFixtureGate, savedReadGate: ChannelGrantFixtureGate, channelActionGate: ChannelGrantFixtureGate, peerModel: NodeBootstrapModel?, link: ChannelGrantFixtureLink?, localProfiles: ApplicationProfileRuntimeManager, restartPeer: (@MainActor () async throws -> NodeBootstrapModel)?) {
        self.model = model
        self.firstProfile = firstProfile
        self.secondProfile = secondProfile
        self.gate = gate
        self.reconnectGate = reconnectGate
        self.reconciliationGate = reconciliationGate
        self.savedReadGate = savedReadGate
        self.channelActionGate = channelActionGate
        self.peerModel = peerModel
        self.link = link
        self.localProfiles = localProfiles
        self.restartPeer = restartPeer
    }

    func exchange() async throws {
        guard let link else { throw FixtureError.missingConfiguration }
        try await link.exchange()
    }

    func connect() async throws {
        guard let link else { throw FixtureError.missingConfiguration }
        try await link.connect()
    }

    func verifyUserTraffic() async throws {
        guard let link else { throw FixtureError.missingConfiguration }
        try await link.verifyUserTraffic()
    }

    func sendBinary() async throws {
        guard let link else { throw FixtureError.missingConfiguration }
        try await link.sendBinary()
    }

    func reopenUserStore() async throws {
        guard let link, let peerModel else { throw FixtureError.missingConfiguration }
        guard await model.applicationWillTerminate(), await peerModel.applicationWillTerminate() else { throw FixtureError.shutdown }
        try await localProfiles.stop()
        try await link.reopenUserStore()
    }

    func restartReceiver() async throws {
        guard let peerModel, let link, let restartPeer else { throw FixtureError.missingConfiguration }
        guard await peerModel.applicationWillTerminate() else { throw FixtureError.shutdown }
        try await link.stopPeerProfile()
        self.peerModel = try await restartPeer()
    }

    func checkWithdrawal() async throws {
        guard let link else { throw FixtureError.missingConfiguration }
        try await link.checkWithdrawal()
    }

    func reconnect() async throws {
        guard let link else { throw FixtureError.missingConfiguration }
        await reconnectGate.arm()
        try await link.reconnect()
    }

    func reopenStore() async throws {
        guard let link, let peerModel else { throw FixtureError.missingConfiguration }
        guard await model.applicationWillTerminate(), await peerModel.applicationWillTerminate() else { throw FixtureError.shutdown }
        try await localProfiles.stop()
        try await link.reopenStore()
    }

    static func make() async throws -> ChannelGrantModelFixture {
        guard BeakrTestHostIsolation.isChannelModelUIFixture else { throw FixtureError.notIsolated }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrChannelUI-\(UUID().uuidString)")
        let identity = NodeIdentity(), peer = NodeIdentity(), authority = CredentialAuthority(), now = Date()
        let sessions = [identity.nodeID: SessionID(), peer.nodeID: SessionID()]
        guard let endpoint = URL(string: "https://authority.example") else { throw FixtureError.endpoint }
        let first = try NetworkProfile(networkID: NetworkID(), localNodeID: identity.nodeID, displayName: "Fixture One")
        let second = try NetworkProfile(networkID: NetworkID(), localNodeID: identity.nodeID, displayName: "Fixture Two")
        let snapshot = try authority.issueRevocationSnapshot(revocations: [], now: now)
        let capabilities = TransportCapabilities(maximumEnvelopeBytes: 512_000, preservesOrder: true,
            supportsImmediateDelivery: true, supportsQueuedDelivery: true, supportsBackgroundDelivery: false)
        var configurations: [NetworkProfileID: DevelopmentAuthorityConfiguration] = [:]
        var lanConfigurations: [NetworkID: LANTransportConfiguration] = [:]
        var peerCredentials: [NetworkID: NodeCredential] = [:]
        for profile in [first, second] {
            let credential = try authority.issue(nodeID: identity.nodeID, nodePublicKey: identity.publicKeyRepresentation,
                networkID: profile.networkID, environment: "development", validity: 3_600, serviceScopes: ["lan"], now: now)
            let peerCredential = try authority.issue(nodeID: peer.nodeID, nodePublicKey: peer.publicKeyRepresentation,
                networkID: profile.networkID, environment: "development", validity: 3_600, serviceScopes: ["lan"], now: now)
            configurations[profile.id] = DevelopmentAuthorityConfiguration(controlPlaneURL: endpoint,
                networkID: profile.networkID, authorityPublicKey: authority.publicKeyRepresentation, credential: credential)
            peerCredentials[profile.networkID] = peerCredential
            lanConfigurations[profile.networkID] = LANTransportConfiguration(identity: identity, credential: credential,
                trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: profile.networkID,
                environment: "development", revocationSnapshot: snapshot, localCertificateDER: Data("fixture".utf8),
                localCertificatePublicKey: identity.publicKeyRepresentation, capabilities: capabilities, now: { now })
        }
        let profiles = ApplicationProfileRuntimeManager(applicationRoot: root)
        try await profiles.addAndActivate(first)
        try await profiles.add(second)
        let selected = ChannelGrantFixtureConfiguration(values: lanConfigurations, initial: first.networkID)
        let discovery = ChannelGrantFixtureDiscovery()
        let localCapture = ChannelGrantFixtureCapture()
        let manager = ApplicationLANRuntimeManager(
            runtimeFactoryOverride: { registry, sessionID, acceptedPeer in
                guard let configuration = selected.current() else { throw FixtureError.missingConfiguration }
                let controller = ProfileLANConnectionController(registry: registry, configuration: configuration)
                localCapture.set(controller, session: sessionID)
                return ProfileBonjourRuntimeService.make(localNodeID: identity.nodeID, networkID: configuration.networkID,
                    localAdvertisementNonce: Data(repeating: 0, count: 32), browser: discovery,
                    connectionFactory: discovery, listener: discovery, connections: controller,
                    sessionID: sessionID, acceptedPeer: acceptedPeer)
            },
            startupTrustMaintenanceFactory: { runtime in
                selected.select(runtime.profile.networkID)
                let distributor = RevocationSnapshotDistributor(trustedAuthorityPublicKey: authority.publicKeyRepresentation)
                let directory = try await ProfileMembershipDirectory.open(fileURL: runtime.paths.membershipSnapshotURL,
                    networkID: runtime.profile.networkID, environment: "development",
                    trustedAuthorityPublicKey: authority.publicKeyRepresentation, revokedCredentialIDs: [])
                return ProfileTrustMaintenanceController(revocationRefresh: RevocationRefreshController(distributor: distributor,
                    requester: ChannelGrantFixtureRevocations(), store: FileRevocationSnapshotStore(fileURL: runtime.paths.revocationSnapshotURL),
                    policy: try .init()), revocations: distributor, membershipDirectory: directory,
                    membershipRefresh: ProfileMembershipRefreshController(directory: directory,
                        requester: ChannelGrantFixtureMembership(), policy: try .init()))
            }
        )
        guard let defaults = UserDefaults(suiteName: "BeakrChannelUI-\(UUID().uuidString)") else { throw FixtureError.defaults }
        let model = NodeBootstrapModel(identityLoader: ChannelGrantFixtureIdentity(nodeID: identity.nodeID),
            configurationStore: ChannelGrantFixtureConfigurations(values: configurations),
            trustBootstrapper: ChannelGrantFixtureTrust(authority: authority, peers: peerCredentials, sessions: sessions),
            profileRuntimeManager: profiles, lanRuntimeManager: manager,
            networkCreator: ChannelGrantFixtureCreator(), friendlyNameDefaults: defaults)
        let gate = ChannelGrantFixtureGate()
        let reconnectGate = ChannelGrantFixtureGate()
        let reconciliationGate = ChannelGrantFixtureGate()
        let savedReadGate = ChannelGrantFixtureGate()
        let channelActionGate = ChannelGrantFixtureGate()
        model.afterChannelActivationStartup = { await gate.waitIfArmed() }
        model.afterChannelReconciliationResult = { await reconciliationGate.waitIfArmed() }
        model.afterChannelSavedItemsRead = { await savedReadGate.waitIfArmed() }
        model.afterChannelActionResult = { await channelActionGate.waitIfArmed() }
        model.afterChannelSavedItemsRefresh = { Task { await savedReadGate.finishHeldRead() } }
        await model.start()
        guard model.state == .ready else { throw FixtureError.startup(model.statusMessage) }
        await model.applicationBecameActive()
        var peerModel: NodeBootstrapModel?
        var link: ChannelGrantFixtureLink?
        var restartPeer: (@MainActor () async throws -> NodeBootstrapModel)?
        if ProcessInfo.processInfo.environment["BEAKR_CHANNEL_TWO_NODE_UI_FIXTURE"] == "1" {
            guard let localConfiguration = configurations[first.id], let peerCredential = peerCredentials[first.networkID] else {
                throw FixtureError.missingConfiguration
            }
            let peerProfile = try NetworkProfile(networkID: first.networkID, localNodeID: peer.nodeID, displayName: "Fixture Peer")
            let peerProfiles = ApplicationProfileRuntimeManager(applicationRoot: root.appendingPathComponent("peer"))
            try await peerProfiles.addAndActivate(peerProfile)
            let peerConfiguration = DevelopmentAuthorityConfiguration(controlPlaneURL: endpoint, networkID: first.networkID,
                authorityPublicKey: authority.publicKeyRepresentation, credential: peerCredential)
            let peerLANConfiguration = LANTransportConfiguration(identity: peer, credential: peerCredential,
                trustedAuthorityPublicKey: authority.publicKeyRepresentation, networkID: first.networkID,
                environment: "development", revocationSnapshot: snapshot, localCertificateDER: Data("fixture-peer".utf8),
                localCertificatePublicKey: peer.publicKeyRepresentation, capabilities: capabilities, now: { now })
            let peerDiscovery = ChannelGrantFixtureDiscovery()
            let peerCapture = ChannelGrantFixtureCapture()
            func makePeerManager() -> ApplicationLANRuntimeManager {
                ApplicationLANRuntimeManager(runtimeFactoryOverride: { registry, sessionID, acceptedPeer in
                let controller = ProfileLANConnectionController(registry: registry, configuration: peerLANConfiguration)
                peerCapture.set(controller, session: sessionID)
                return ProfileBonjourRuntimeService.make(localNodeID: peer.nodeID, networkID: first.networkID,
                    localAdvertisementNonce: Data(repeating: 0, count: 32), browser: peerDiscovery,
                    connectionFactory: peerDiscovery, listener: peerDiscovery, connections: controller,
                    sessionID: sessionID, acceptedPeer: acceptedPeer)
            }, startupTrustMaintenanceFactory: { runtime in
                let distributor = RevocationSnapshotDistributor(trustedAuthorityPublicKey: authority.publicKeyRepresentation)
                let directory = try await ProfileMembershipDirectory.open(fileURL: runtime.paths.membershipSnapshotURL,
                    networkID: first.networkID, environment: "development",
                    trustedAuthorityPublicKey: authority.publicKeyRepresentation, revokedCredentialIDs: [])
                return ProfileTrustMaintenanceController(revocationRefresh: RevocationRefreshController(distributor: distributor,
                    requester: ChannelGrantFixtureRevocations(), store: FileRevocationSnapshotStore(fileURL: runtime.paths.revocationSnapshotURL),
                    policy: try .init()), revocations: distributor, membershipDirectory: directory,
                    membershipRefresh: ProfileMembershipRefreshController(directory: directory,
                        requester: ChannelGrantFixtureMembership(), policy: try .init()))
                })
            }
            let peerManager = makePeerManager()
            guard let peerDefaults = UserDefaults(suiteName: "BeakrChannelUI-Peer-\(UUID().uuidString)") else { throw FixtureError.defaults }
            let makePeer: @MainActor (ApplicationLANRuntimeManager) async throws -> NodeBootstrapModel = { peerManager in
                let other = NodeBootstrapModel(identityLoader: ChannelGrantFixtureIdentity(nodeID: peer.nodeID),
                    configurationStore: ChannelGrantFixtureConfigurations(values: [peerProfile.id: peerConfiguration]),
                    trustBootstrapper: ChannelGrantFixtureTrust(authority: authority,
                        peers: [first.networkID: localConfiguration.credential], sessions: sessions),
                    profileRuntimeManager: peerProfiles, lanRuntimeManager: peerManager,
                    networkCreator: ChannelGrantFixtureCreator(), friendlyNameDefaults: peerDefaults)
                await other.start()
                guard other.state == .ready else { throw FixtureError.startup(other.statusMessage) }
                await other.applicationBecameActive()
                return other
            }
            let other = try await makePeer(peerManager)
            restartPeer = { try await makePeer(makePeerManager()) }
            peerModel = other
            link = ChannelGrantFixtureLink(local: localCapture, remote: peerCapture, localManager: manager,
                peerManager: peerManager, localIdentity: identity, peerIdentity: peer, peerProfiles: peerProfiles,
                peerProfile: peerProfile, peerRoot: root.appendingPathComponent("peer"), localProfile: first, localRoot: root,
                reconnectGate: reconnectGate)
        }
        return ChannelGrantModelFixture(model: model, firstProfile: first, secondProfile: second, gate: gate, reconnectGate: reconnectGate, reconciliationGate: reconciliationGate, savedReadGate: savedReadGate, channelActionGate: channelActionGate, peerModel: peerModel, link: link, localProfiles: profiles, restartPeer: restartPeer)
    }

    private enum FixtureError: Error { case notIsolated, defaults, startup(String), endpoint, missingConfiguration, shutdown }
}

private final class ChannelGrantFixtureCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var controller: ProfileLANConnectionController?
    private var resolver: (@Sendable (NodeID) async -> SessionID?)?
    func set(_ controller: ProfileLANConnectionController, session: @escaping @Sendable (NodeID) async -> SessionID?) {
        lock.withLock { self.controller = controller; resolver = session }
    }
    func get() -> (ProfileLANConnectionController, @Sendable (NodeID) async -> SessionID?)? {
        lock.withLock {
            guard let controller, let resolver else { return nil }
            return (controller, resolver)
        }
    }
}

private final class ChannelGrantFixtureConnection: BonjourConnection, @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var sentFrames: [Data] = []
    var frames: [Data] { lock.withLock { sentFrames } }
    private let incoming: AsyncStream<Data>
    private let outgoing: AsyncStream<Data>.Continuation
    private let certificate: BonjourPeerCertificate
    init(incoming: AsyncStream<Data>, outgoing: AsyncStream<Data>.Continuation, certificate: BonjourPeerCertificate) {
        self.incoming = incoming; self.outgoing = outgoing; self.certificate = certificate
    }
    func start(stateHandler: @escaping @Sendable (BonjourConnectionState) -> Void) { stateHandler(.ready) }
    func sendFrame(_ data: Data) async throws { lock.withLock { sentFrames.append(data) }; outgoing.yield(data) }
    func receiveFrame(maximumBytes: Int) async throws -> Data {
        var iterator = incoming.makeAsyncIterator()
        guard let data = await iterator.next() else { throw BonjourConnectionIOError.connectionClosed }
        guard data.count <= maximumBytes else {
            throw BonjourConnectionIOError.frameTooLarge(maximumBytes: maximumBytes, actualBytes: data.count)
        }
        return data
    }
    func peerCertificate() throws -> BonjourPeerCertificate { certificate }
    func cancel() { outgoing.finish() }
}

@MainActor
private final class ChannelGrantFixtureLink {
    private let local: ChannelGrantFixtureCapture
    private let remote: ChannelGrantFixtureCapture
    private let localManager: ApplicationLANRuntimeManager
    private let peerManager: ApplicationLANRuntimeManager
    private let localIdentity: NodeIdentity
    private let peerIdentity: NodeIdentity
    private let peerProfiles: ApplicationProfileRuntimeManager
    private let peerProfile: NetworkProfile
    private let peerRoot: URL
    private let localProfile: NetworkProfile
    private let localRoot: URL
    private let reconnectGate: ChannelGrantFixtureGate
    private var connections: [ChannelGrantFixtureConnection] = []
    private var expected: [(channel: UUID, message: UUID, body: Data)] = []
    private var expectedReplies: [(channel: UUID, message: UUID, body: Data)] = []
    private var lastRoute: AuthenticatedTransportRouteOwner?
    private var lastOpenChannel: UUID?
    private var userReceiver: ProfilePeerConnection?

    init(local: ChannelGrantFixtureCapture, remote: ChannelGrantFixtureCapture, localManager: ApplicationLANRuntimeManager,
         peerManager: ApplicationLANRuntimeManager,
         localIdentity: NodeIdentity, peerIdentity: NodeIdentity, peerProfiles: ApplicationProfileRuntimeManager,
         peerProfile: NetworkProfile, peerRoot: URL, localProfile: NetworkProfile, localRoot: URL,
         reconnectGate: ChannelGrantFixtureGate) {
        self.local = local; self.remote = remote; self.localManager = localManager
        self.peerManager = peerManager
        self.localIdentity = localIdentity; self.peerIdentity = peerIdentity
        self.peerProfiles = peerProfiles; self.peerProfile = peerProfile; self.peerRoot = peerRoot
        self.localProfile = localProfile; self.localRoot = localRoot
        self.reconnectGate = reconnectGate
    }

    func exchange() async throws {
        guard let (localController, resolver) = local.get(), let (remoteController, _) = remote.get(),
              let session = await resolver(peerIdentity.nodeID) else { throw Failure.notReady }
        connections.forEach { $0.cancel() }
        let left = AsyncStream<Data>.makeStream(), right = AsyncStream<Data>.makeStream()
        let client = ChannelGrantFixtureConnection(incoming: left.stream, outgoing: right.continuation,
            certificate: BonjourPeerCertificate(derRepresentation: Data("fixture-peer".utf8), publicKeyRepresentation: peerIdentity.publicKeyRepresentation))
        let server = ChannelGrantFixtureConnection(incoming: right.stream, outgoing: left.continuation,
            certificate: BonjourPeerCertificate(derRepresentation: Data("fixture".utf8), publicKeyRepresentation: localIdentity.publicKeyRepresentation))
        connections = [client, server]
        let nonce = Data(repeating: 0, count: 32)
        async let leftPeer = localController.authenticateAndAdmit(connection: client, role: .initiator,
            expectedPeerNodeID: peerIdentity.nodeID, advertisementNonce: nonce, sessionID: session)
        async let rightPeer = remoteController.authenticateAndAdmit(connection: server, role: .acceptor,
            expectedPeerNodeID: localIdentity.nodeID, advertisementNonce: nonce, sessionID: session)
        let (admitted, receiver) = try await (leftPeer, rightPeer)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await admitted.routeOwner.logicalChannelCapabilityStatus() != .available(2), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await admitted.routeOwner.logicalChannelCapabilityStatus() == .available(2) else { throw Failure.notReady }
        let first = try await admitted.routeOwner.openLogicalDataChannel()
        let second = try await admitted.routeOwner.openLogicalDataChannel()
        lastRoute = admitted.routeOwner
        lastOpenChannel = second
        guard first != second else { throw Failure.notReady }
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < openDeadline {
            if let statuses = await localManager.logicalChannelStatuses(for: peerIdentity.nodeID),
               statuses[first] == .open, statuses[second] == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let statuses = await localManager.logicalChannelStatuses(for: peerIdentity.nodeID),
              statuses[first] == .open, statuses[second] == .open else { throw Failure.notReady }
        try await admitted.routeOwner.sendLogicalData(Data("fixture first".utf8), channel: first)
        try await admitted.routeOwner.sendLogicalData(Data("fixture second".utf8), channel: second)
        try await receiver.routeOwner.sendLogicalData(Data("fixture reply".utf8), channel: second)
        try await admitted.routeOwner.closeLogicalDataChannel(first)
        let closeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < closeDeadline {
            let localStatuses = await localManager.logicalChannelStatuses(for: peerIdentity.nodeID)
            let peerStatuses = await peerManager.logicalChannelStatuses(for: localIdentity.nodeID)
            if localStatuses?[first] == .closed, peerStatuses?[first] == .closed,
               localStatuses?[second] == .open, peerStatuses?[second] == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let localStatuses = await localManager.logicalChannelStatuses(for: peerIdentity.nodeID)
        let peerStatuses = await peerManager.logicalChannelStatuses(for: localIdentity.nodeID)
        guard localStatuses?[first] == .closed, peerStatuses?[first] == .closed,
              localStatuses?[second] == .open, peerStatuses?[second] == .open else { throw Failure.notReady }
        try await admitted.routeOwner.sendLogicalData(Data("fixture after close".utf8), channel: second)
        try await receiver.routeOwner.sendLogicalData(Data("fixture reply after close".utf8), channel: second)
        let messages = client.frames.compactMap { try? JSONDecoder().decode(BeakrNetEnvelope.self, from: $0) }
            .filter { envelope in
                guard let decoded = try? LogicalDataChannelCodec().decode(envelope: envelope),
                      case .data(let channel, _, _) = decoded.message else { return false }
                return channel == first || channel == second
            }
        guard messages.count == 3 else { throw Failure.notReady }
        let replies = server.frames.compactMap { try? JSONDecoder().decode(BeakrNetEnvelope.self, from: $0) }
            .filter { envelope in
                guard let decoded = try? LogicalDataChannelCodec().decode(envelope: envelope),
                      case .data(let channel, _, _) = decoded.message else { return false }
                return channel == second
            }
        guard replies.count == 2 else { throw Failure.notReady }
        let receiveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < receiveDeadline {
            let accepted = await receiver.session.diagnosticHistory
            let acceptedReplies = await admitted.session.diagnosticHistory
            if messages.allSatisfy({ message in
                accepted.contains { if case .envelopeAccepted(let id, _) = $0 { return id == message.messageID }; return false }
            }) && replies.allSatisfy({ message in
                acceptedReplies.contains { if case .envelopeAccepted(let id, _) = $0 { return id == message.messageID }; return false }
            }) {
                for message in messages {
                    let decoded = try LogicalDataChannelCodec().decode(envelope: message)
                    guard case .data(let channel, let id, let body) = decoded.message else { throw Failure.notReady }
                    expected.append((channel, id, body))
                }
                for reply in replies {
                    let decoded = try LogicalDataChannelCodec().decode(envelope: reply)
                    guard case .data(let channel, let id, let body) = decoded.message else { throw Failure.notReady }
                    expectedReplies.append((channel, id, body))
                }
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure.notReady
    }

    func connect() async throws {
        guard let (localController, resolver) = local.get(), let (remoteController, _) = remote.get(),
              let session = await resolver(peerIdentity.nodeID) else { throw Failure.notReady }
        let left = AsyncStream<Data>.makeStream(), right = AsyncStream<Data>.makeStream()
        let client = ChannelGrantFixtureConnection(incoming: left.stream, outgoing: right.continuation,
            certificate: BonjourPeerCertificate(derRepresentation: Data("fixture-peer".utf8), publicKeyRepresentation: peerIdentity.publicKeyRepresentation))
        let server = ChannelGrantFixtureConnection(incoming: right.stream, outgoing: left.continuation,
            certificate: BonjourPeerCertificate(derRepresentation: Data("fixture".utf8), publicKeyRepresentation: localIdentity.publicKeyRepresentation))
        connections = [client, server]
        let nonce = Data(repeating: 0, count: 32)
        async let leftPeer = localController.authenticateAndAdmit(connection: client, role: .initiator,
            expectedPeerNodeID: peerIdentity.nodeID, advertisementNonce: nonce, sessionID: session)
        async let rightPeer = remoteController.authenticateAndAdmit(connection: server, role: .acceptor,
            expectedPeerNodeID: localIdentity.nodeID, advertisementNonce: nonce, sessionID: session)
        let (admitted, receiver) = try await (leftPeer, rightPeer)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await admitted.routeOwner.logicalChannelCapabilityStatus() != .available(2), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await admitted.routeOwner.logicalChannelCapabilityStatus() == .available(2) else { throw Failure.notReady }
        userReceiver = receiver
    }

    func verifyUserTraffic() async throws {
        guard let receiver = userReceiver, let client = connections.first else { throw Failure.notReady }
        let messages = client.frames.compactMap { try? JSONDecoder().decode(BeakrNetEnvelope.self, from: $0) }
            .compactMap { envelope -> (BeakrNetEnvelope, UUID, Data)? in
                guard let decoded = try? LogicalDataChannelCodec().decode(envelope: envelope),
                      case .data(let channel, _, let body) = decoded.message else { return nil }
                return (envelope, channel, body)
            }
        guard messages.count == 2, Set(messages.map { $0.1 }).count == 2,
              messages.allSatisfy({ $0.2 == Data("fixture user text".utf8) }) else { throw Failure.unexpectedRecords }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let accepted = await receiver.session.diagnosticHistory
            if messages.allSatisfy({ message in
                accepted.contains { if case .envelopeAccepted(let id, _) = $0 { return id == message.0.messageID }; return false }
            }) {
                for message in messages {
                    let decoded = try LogicalDataChannelCodec().decode(envelope: message.0)
                    guard case .data(let channel, let id, let body) = decoded.message else { throw Failure.notReady }
                    expected.append((channel, id, body))
                }
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure.notReady
    }

    func sendBinary() async throws {
        guard let route = await localManager.logicalChannelRoute(for: peerIdentity.nodeID),
              let statuses = await localManager.logicalChannelStatuses(for: peerIdentity.nodeID),
              let channel = statuses.first(where: { $0.value == .open })?.key else { throw Failure.notReady }
        try await route.sendLogicalData(Data([0xff, 0xfe]), channel: channel)
    }

    func checkWithdrawal() async throws {
        guard let lastRoute, let lastOpenChannel,
              await localManager.logicalChannelRoute(for: peerIdentity.nodeID) == nil,
              await peerManager.logicalChannelRoute(for: localIdentity.nodeID) == nil else { throw Failure.notReady }
        do {
            try await lastRoute.sendLogicalData(Data("fixture withdrawn send".utf8), channel: lastOpenChannel)
            throw Failure.unexpectedSend
        } catch LogicalDataChannelState.Failure.unavailable {
        } catch LogicalDataChannelState.Failure.unauthorized {
        }
    }

    func reconnect() async throws {
        guard let channel = lastOpenChannel, let oldRoute = lastRoute, connections.count == 2,
              let (localController, resolver) = local.get(), let (remoteController, _) = remote.get(),
              let session = await resolver(peerIdentity.nodeID) else { throw Failure.notReady }
        await localController.connectionEnded(connections[0].id)
        await remoteController.connectionEnded(connections[1].id)
        guard await localManager.logicalChannelRoute(for: peerIdentity.nodeID) == nil,
              await localManager.logicalChannelStatuses(for: peerIdentity.nodeID)?[channel] == .suspended,
              await peerManager.logicalChannelStatuses(for: localIdentity.nodeID)?[channel] == .suspended else { throw Failure.notReady }
        do {
            try await oldRoute.sendLogicalData(Data("fixture stale route".utf8), channel: channel)
            throw Failure.unexpectedSend
        } catch LogicalDataChannelState.Failure.unavailable {
        }
        let left = AsyncStream<Data>.makeStream(), right = AsyncStream<Data>.makeStream()
        let client = ChannelGrantFixtureConnection(incoming: left.stream, outgoing: right.continuation,
            certificate: BonjourPeerCertificate(derRepresentation: Data("fixture-peer".utf8), publicKeyRepresentation: peerIdentity.publicKeyRepresentation))
        let server = ChannelGrantFixtureConnection(incoming: right.stream, outgoing: left.continuation,
            certificate: BonjourPeerCertificate(derRepresentation: Data("fixture".utf8), publicKeyRepresentation: localIdentity.publicKeyRepresentation))
        connections = [client, server]
        let nonce = Data(repeating: 0, count: 32)
        async let leftPeer = localController.authenticateAndAdmit(connection: client, role: .initiator,
            expectedPeerNodeID: peerIdentity.nodeID, advertisementNonce: nonce, sessionID: session)
        async let rightPeer = remoteController.authenticateAndAdmit(connection: server, role: .acceptor,
            expectedPeerNodeID: localIdentity.nodeID, advertisementNonce: nonce, sessionID: session)
        let (admitted, receiver) = try await (leftPeer, rightPeer)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await admitted.routeOwner.logicalChannelCapabilityStatus() != .available(2), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await admitted.routeOwner.logicalChannelCapabilityStatus() == .available(2) else { throw Failure.notReady }
        await reconnectGate.waitIfArmed()
        let reconcileDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < reconcileDeadline {
            if await localManager.logicalChannelStatuses(for: peerIdentity.nodeID)?[channel] == .open,
               await peerManager.logicalChannelStatuses(for: localIdentity.nodeID)?[channel] == .open { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard await localManager.logicalChannelStatuses(for: peerIdentity.nodeID)?[channel] == .open,
              await peerManager.logicalChannelStatuses(for: localIdentity.nodeID)?[channel] == .open else { throw Failure.notReady }
        try await admitted.routeOwner.sendLogicalData(Data("fixture after reconnect".utf8), channel: channel)
        guard let message = client.frames.compactMap({ try? JSONDecoder().decode(BeakrNetEnvelope.self, from: $0) }).first(where: { envelope in
            guard let decoded = try? LogicalDataChannelCodec().decode(envelope: envelope),
                  case .data(let dataChannel, _, _) = decoded.message else { return false }
            return dataChannel == channel
        }) else { throw Failure.notReady }
        let receiveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < receiveDeadline {
            if await receiver.session.diagnosticHistory.contains(where: {
                if case .envelopeAccepted(let id, _) = $0 { return id == message.messageID }; return false
            }) {
                let decoded = try LogicalDataChannelCodec().decode(envelope: message)
                guard case .data(let dataChannel, let id, let body) = decoded.message else { throw Failure.notReady }
                expected.append((dataChannel, id, body))
                lastRoute = admitted.routeOwner
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure.notReady
    }

    func reopenStore() async throws {
        guard expected.count == 7, Set(expected.map(\.channel)).count == 4 else { throw Failure.unexpectedRecords }
        try await peerProfiles.stop()
        let contexts = try PersistentContextRegistry.open(fileURL: peerRoot.appendingPathComponent("contexts.json"),
            contextsRootURL: peerRoot.appendingPathComponent("Contexts", isDirectory: true))
        guard let context = await contexts.context(networkID: peerProfile.networkID) else { throw Failure.unexpectedRecords }
        let store = try ContextChannelStore.open(fileURL: await contexts.channelRecordsURL(for: context),
            context: context, profileID: peerProfile.id, networkID: peerProfile.networkID)
        let records = try await store.snapshot()
        await store.retire()
        guard records.count == expected.count, expected.allSatisfy({ item in
            records.contains { $0.channelID == item.channel && $0.messageID == item.message && $0.body == item.body &&
                $0.networkID == peerProfile.networkID && $0.sourceNodeID == localIdentity.nodeID }
        }) else { throw Failure.unexpectedRecords }
        guard expectedReplies.count == 4, Set(expectedReplies.map(\.channel)).count == 2 else { throw Failure.unexpectedRecords }
        let localContexts = try PersistentContextRegistry.open(fileURL: localRoot.appendingPathComponent("contexts.json"),
            contextsRootURL: localRoot.appendingPathComponent("Contexts", isDirectory: true))
        guard let localContext = await localContexts.context(networkID: localProfile.networkID) else { throw Failure.unexpectedRecords }
        let localStore = try ContextChannelStore.open(fileURL: await localContexts.channelRecordsURL(for: localContext),
            context: localContext, profileID: localProfile.id, networkID: localProfile.networkID)
        let replyRecords = try await localStore.snapshot()
        await localStore.retire()
        guard replyRecords.count == expectedReplies.count, expectedReplies.allSatisfy({ item in
            replyRecords.contains { $0.channelID == item.channel && $0.messageID == item.message && $0.body == item.body &&
                $0.networkID == localProfile.networkID && $0.sourceNodeID == peerIdentity.nodeID }
        }) else { throw Failure.unexpectedRecords }
    }

    func reopenUserStore() async throws {
        guard expected.count == 2, Set(expected.map(\.channel)).count == 2 else { throw Failure.unexpectedRecords }
        try await peerProfiles.stop()
        let contexts = try PersistentContextRegistry.open(fileURL: peerRoot.appendingPathComponent("contexts.json"),
            contextsRootURL: peerRoot.appendingPathComponent("Contexts", isDirectory: true))
        guard let context = await contexts.context(networkID: peerProfile.networkID) else { throw Failure.unexpectedRecords }
        let store = try ContextChannelStore.open(fileURL: await contexts.channelRecordsURL(for: context),
            context: context, profileID: peerProfile.id, networkID: peerProfile.networkID)
        let records = try await store.snapshot()
        await store.retire()
        guard records.count == 2, expected.allSatisfy({ item in
            records.contains { $0.channelID == item.channel && $0.messageID == item.message && $0.body == item.body &&
                $0.networkID == peerProfile.networkID && $0.sourceNodeID == localIdentity.nodeID }
        }) else { throw Failure.unexpectedRecords }
    }

    func stopPeerProfile() async throws { try await peerProfiles.stop() }
    private enum Failure: Error { case notReady, unexpectedRecords, unexpectedSend }
}

private actor ChannelGrantFixtureGate {
    let cancellations = AsyncStream<Void>.makeStream()
    let arrivals = AsyncStream<Void>.makeStream()
    let completions = AsyncStream<Void>.makeStream()
    private var heldReadReleased = false
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?
    func arm() { armed = true }
    func waitIfArmed() async {
        guard armed else { return }
        armed = false
        arrivals.continuation.yield(())
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation = $0 }
        } onCancel: {
            cancellations.continuation.yield(())
        }
    }
    func release() {
        if continuation != nil { heldReadReleased = true }
        continuation?.resume(); continuation = nil
    }
    func finishHeldRead() {
        guard heldReadReleased else { return }
        heldReadReleased = false
        completions.continuation.yield(())
    }
}

private final class ChannelGrantFixtureConfiguration: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [NetworkID: LANTransportConfiguration]
    private var selected: NetworkID
    init(values: [NetworkID: LANTransportConfiguration], initial: NetworkID) { self.values = values; selected = initial }
    func select(_ network: NetworkID) { lock.withLock { selected = network } }
    func current() -> LANTransportConfiguration? { lock.withLock { values[selected] } }
}

private final class ChannelGrantFixtureDiscovery: BonjourBrowsing, BonjourListening, BonjourConnectionFactory, @unchecked Sendable {
    func start(eventHandler: @escaping @Sendable (BonjourBrowserEvent) -> Void) {}
    func start(eventHandler: @escaping @Sendable (BonjourListenerEvent) -> Void) {}
    func cancel() {}
    func makeConnection(to endpointID: BonjourEndpointID) throws -> any BonjourConnection { throw BonjourConnectionIOError.connectionClosed }
}
private struct ChannelGrantFixtureRevocations: RevocationSnapshotRequesting {
    func fetchSnapshot(after generatedAtMilliseconds: Int64?) async throws -> CredentialRevocationSnapshot? { nil }
}
private struct ChannelGrantFixtureMembership: ProfileMembershipSnapshotRequesting {
    func fetchSnapshot(after generation: UInt64?) async throws -> ProfileMembershipSnapshot? { nil }
}
private struct ChannelGrantFixtureIdentity: NodeIdentityLoading {
    let nodeID: NodeID
    func loadNodeID(profileID: NetworkProfileID) throws -> NodeID? { nodeID }
    func loadOrCreateNodeID(profileID: NetworkProfileID) throws -> NodeID { nodeID }
}
private struct ChannelGrantFixtureConfigurations: DevelopmentAuthorityConfigurationStoring {
    let values: [NetworkProfileID: DevelopmentAuthorityConfiguration]
    func load(profile: NetworkProfile) throws -> DevelopmentAuthorityConfiguration? { values[profile.id] }
    func save(_ configuration: DevelopmentAuthorityConfiguration, profile: NetworkProfile) throws {}
    func delete(profile: NetworkProfile) throws {}
}
private struct ChannelGrantFixtureTrust: NodeTrustBootstrapping {
    let authority: CredentialAuthority
    let peers: [NetworkID: NodeCredential]
    let sessions: [NodeID: SessionID]
    func enrollAndRecover(using configuration: DevelopmentAuthorityConfiguration, profile: NetworkProfile,
                          revocationSnapshotURL: URL) async throws {
        guard let peer = peers[profile.networkID] else { throw FixtureError.missingPeer }
        let now = Date()
        let records = try [configuration.credential, peer].map {
            guard let session = sessions[$0.claims.nodeID] else { throw FixtureError.missingPeer }
            return ProfileMembershipRecord(credential: $0, certificatePublicKey: $0.claims.nodePublicKey, sessionID: session)
        }
        let claims = ProfileMembershipClaims(networkID: profile.networkID, networkDisplayName: profile.displayName,
            generation: 1, generatedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), records: records)
        let membership = try ProfileMembershipAuthority(privateKeyRepresentation: authority.privateKeyRepresentation).sign(claims)
        try FileManager.default.createDirectory(at: revocationSnapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ProfileMembershipWireCodec.encode(membership).write(to: revocationSnapshotURL.deletingLastPathComponent().appendingPathComponent("membership.json"), options: .atomic)
        try CredentialFiles.saveRevocationSnapshot(authority.issueRevocationSnapshot(revocations: [], now: now), to: revocationSnapshotURL)
    }
    private enum FixtureError: Error { case missingPeer }
}
private struct ChannelGrantFixtureCreator: AuthoritativeNetworkCreating {
    func create(displayName: String, hostname: String, port: UInt16) async throws -> CreatedAuthoritativeNetwork { throw FixtureError.unavailable }
    func restore(profile: NetworkProfile) async throws -> (any ApplicationAuthorityRunning)? { nil }
    func owns(profile: NetworkProfile) async throws -> Bool { false }
    func authorityCertificateDER(profile: NetworkProfile) async throws -> Data { throw FixtureError.unavailable }
    func rename(profile: NetworkProfile, to displayName: String) async throws { throw FixtureError.unavailable }
    func delete(profile: NetworkProfile) async throws { throw FixtureError.unavailable }
    private enum FixtureError: Error { case unavailable }
}
#endif
