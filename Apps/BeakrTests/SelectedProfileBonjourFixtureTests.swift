import Foundation
import Darwin
import Network
import CryptoKit
import Security
import Testing
import BeakrNetAuthority
import BeakrNetCore
import BeakrNetControl
import BeakrNetData
import BeakrNetEnrollment
import BeakrNetHost
import BeakrNetSecurity
@testable import Beakr

private actor ContextChannelFixtureTransport: ProfileAuthenticatedPeerTransport {
    nonisolated let id = TransportID()
    nonisolated let peerNodeID: NodeID
    nonisolated let kind = TransportKind.local
    nonisolated var revocationConsumerID: TransportID { id }
    nonisolated let capabilities = TransportCapabilities(preservesOrder: true, supportsImmediateDelivery: true,
        supportsQueuedDelivery: true, supportsBackgroundDelivery: false)
    let incoming: AsyncStream<BeakrNetEnvelope>
    let outgoing: AsyncStream<BeakrNetEnvelope>.Continuation
    init(incoming: AsyncStream<BeakrNetEnvelope>, outgoing: AsyncStream<BeakrNetEnvelope>.Continuation, peerNodeID: NodeID = NodeID()) {
        self.incoming = incoming; self.outgoing = outgoing; self.peerNodeID = peerNodeID
    }
    func installRevocationSnapshot(_ snapshot: CredentialRevocationSnapshot) {}
    func send(_ envelope: BeakrNetEnvelope) { outgoing.yield(envelope) }
    func receive() async -> BeakrNetEnvelope? { var iterator = incoming.makeAsyncIterator(); return await iterator.next() }
    func close() { outgoing.finish() }
}

private final class ContextChannelFixtureConnection: BonjourConnection, @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var wasCancelled = false
    private var sentFrames: [Data] = []
    var cancelled: Bool { lock.withLock { wasCancelled } }
    var frames: [Data] { lock.withLock { sentFrames } }
    private let incoming: AsyncStream<Data>?
    private let outgoing: AsyncStream<Data>.Continuation?
    private let socket: NetworkBonjourConnection?
    private let useSocketCertificate: Bool
    private let certificate: BonjourPeerCertificate
    init(incoming: AsyncStream<Data>, outgoing: AsyncStream<Data>.Continuation, certificate: BonjourPeerCertificate) {
        self.incoming = incoming; self.outgoing = outgoing; self.certificate = certificate; self.socket = nil; self.useSocketCertificate = false
    }
    init(socket: NetworkBonjourConnection, certificate: BonjourPeerCertificate, useSocketCertificate: Bool) {
        self.incoming = nil; self.outgoing = nil; self.certificate = certificate; self.socket = socket; self.useSocketCertificate = useSocketCertificate
    }
    func start(stateHandler: @escaping @Sendable (BonjourConnectionState) -> Void) { stateHandler(.ready) }
    func sendFrame(_ data: Data) async throws {
        lock.withLock { sentFrames.append(data) }
        if let socket { try await socket.sendFrame(data) }
        else { outgoing?.yield(data) }
    }
    func receiveFrame(maximumBytes: Int) async throws -> Data {
        if let socket { return try await socket.receiveFrame(maximumBytes: maximumBytes) }
        guard let incoming else { throw BonjourConnectionIOError.connectionClosed }
        var iterator = incoming.makeAsyncIterator()
        guard let data = await iterator.next() else { throw BonjourConnectionIOError.connectionClosed }
        guard data.count <= maximumBytes else { throw BonjourConnectionIOError.frameTooLarge(maximumBytes: maximumBytes, actualBytes: data.count) }
        return data
    }
    func peerCertificate() throws -> BonjourPeerCertificate {
        if useSocketCertificate, let socket { return try socket.peerCertificate() }
        return certificate
    }
    func cancel() { lock.withLock { wasCancelled = true }; outgoing?.finish(); socket?.cancel() }
}

private final class CapabilitySilentConnection: BonjourConnection, @unchecked Sendable {
    let base: ContextChannelFixtureConnection
    init(base: ContextChannelFixtureConnection) { self.base = base }
    var id: UUID { base.id }
    func start(stateHandler: @escaping @Sendable (BonjourConnectionState) -> Void) { base.start(stateHandler: stateHandler) }
    func sendFrame(_ data: Data) async throws {
        if let envelope = try? JSONDecoder().decode(BeakrNetEnvelope.self, from: data),
           envelope.payloadType == LogicalChannelCapabilityCodec.payloadType { return }
        try await base.sendFrame(data)
    }
    func receiveFrame(maximumBytes: Int) async throws -> Data { try await base.receiveFrame(maximumBytes: maximumBytes) }
    func peerCertificate() throws -> BonjourPeerCertificate { try base.peerCertificate() }
    func cancel() { base.cancel() }
}

private enum ContextChannelSocketEvent: Sendable {
    case listening(NWEndpoint.Port), accepted(NetworkBonjourConnection), ready(Bool), failed, timeout
}

private struct ContextChannelTLSOptions: @unchecked Sendable {
    let left: SecIdentity
    let right: SecIdentity
    let anchor: SecCertificate
}

#if os(macOS)
private struct ContextChannelTLSFixture: @unchecked Sendable {
    let left: SecIdentity
    let right: SecIdentity
    let outsider: SecIdentity
    let anchor: SecCertificate
    let leftDER: Data
    let rightDER: Data
    let outsiderDER: Data

    init(root: URL, leftNode: NodeIdentity, rightNode: NodeIdentity, outsiderNode: NodeIdentity) throws {
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        func run(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/openssl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            let errors = Pipe(); process.standardError = errors
            try process.run(); process.waitUntilExit()
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            try #require(process.terminationStatus == 0, "Disposable certificate generation failed: \(message)")
        }
        try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "2", "-subj", "/CN=Beakr disposable \(UUID())",
                 "-addext", "basicConstraints=critical,CA:TRUE", "-keyout", path("ca.key"), "-out", path("ca.pem")])
        func certificate(_ name: String) throws -> (SecIdentity, Data) {
            let node = name == "left" ? leftNode : (name == "right" ? rightNode : outsiderNode)
            let key = try P256.Signing.PrivateKey(rawRepresentation: node.privateKeyRepresentation)
            try Data(key.pemRepresentation.utf8).write(to: URL(fileURLWithPath: path("\(name).key")))
            try run(["req", "-new", "-key", path("\(name).key"), "-subj", "/CN=\(name)", "-out", path("\(name).csr")])
            try Data("basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\n".utf8)
                .write(to: URL(fileURLWithPath: path("\(name).ext")))
            try run(["x509", "-req", "-in", path("\(name).csr"), "-CA", path("ca.pem"), "-CAkey", path("ca.key"),
                     "-CAcreateserial", "-sha256", "-extfile", path("\(name).ext"), "-out", path("\(name).pem"), "-days", "2"])
            try run(["x509", "-in", path("\(name).pem"), "-outform", "DER", "-out", path("\(name).der")])
            let password = UUID().uuidString
            try run(["pkcs12", "-export", "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1",
                     "-inkey", path("\(name).key"), "-in", path("\(name).pem"), "-certfile", path("ca.pem"),
                     "-passout", "pass:\(password)", "-out", path("\(name).p12")])
            var imported: CFArray?
            let status = SecPKCS12Import(try Data(contentsOf: URL(fileURLWithPath: path("\(name).p12"))) as CFData,
                [kSecImportExportPassphrase: password, kSecImportToMemoryOnly: true] as CFDictionary, &imported)
            try #require(status == errSecSuccess)
            let values = try #require(imported as? [[String: Any]])
            let value = try #require(values.first?[kSecImportItemIdentity as String])
            try #require(CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID())
            return (unsafeDowncast(value as AnyObject, to: SecIdentity.self), try Data(contentsOf: URL(fileURLWithPath: path("\(name).der"))))
        }
        try run(["x509", "-in", path("ca.pem"), "-outform", "DER", "-out", path("ca.der")])
        anchor = try #require(SecCertificateCreateWithData(nil, try Data(contentsOf: URL(fileURLWithPath: path("ca.der"))) as CFData))
        (left, leftDER) = try certificate("left")
        (right, rightDER) = try certificate("right")
        (outsider, outsiderDER) = try certificate("outsider")
    }
}
#endif

private func contextChannelConnections(
    socket: Bool, leftCertificate: BonjourPeerCertificate, rightCertificate: BonjourPeerCertificate, tls: ContextChannelTLSOptions? = nil
) async throws -> (ContextChannelFixtureConnection, ContextChannelFixtureConnection) {
    guard socket else {
        let left = AsyncStream<Data>.makeStream(), right = AsyncStream<Data>.makeStream()
        return (ContextChannelFixtureConnection(incoming: left.stream, outgoing: right.continuation, certificate: rightCertificate),
                ContextChannelFixtureConnection(incoming: right.stream, outgoing: left.continuation, certificate: leftCertificate))
    }
    let (events, continuation) = AsyncStream<ContextChannelSocketEvent>.makeStream()
    let parameters = try tls.map { try LANTLSConfiguration.parameters(localIdentity: $0.right, role: .acceptor,
        trustPolicy: .production(authorityCertificates: [$0.anchor])) } ?? NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    listener.stateUpdateHandler = { state in
        if case .ready = state, let port = listener.port { continuation.yield(.listening(port)) }
        if case .failed = state { continuation.yield(.failed) }
    }
    listener.newConnectionHandler = { continuation.yield(.accepted(NetworkBonjourConnection(connection: $0))) }
    listener.start(queue: DispatchQueue(label: "Beakr.Tests.ChannelLoopback"))
    let timeout = Task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { continuation.yield(.timeout) } }
    var left: NetworkBonjourConnection?, right: NetworkBonjourConnection?
    var leftReady = false, rightReady = false, succeeded = false
    defer {
        timeout.cancel(); listener.cancel()
        listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil
        continuation.finish()
        if !succeeded { left?.cancel(); right?.cancel() }
    }
    for await event in events {
        switch event {
        case .listening(let port):
            let clientParameters = try tls.map { try LANTLSConfiguration.parameters(localIdentity: $0.left, role: .initiator,
                trustPolicy: .production(authorityCertificates: [$0.anchor])) } ?? NWParameters.tcp
            let connection = NetworkBonjourConnection(connection: NWConnection(host: "127.0.0.1", port: port, using: clientParameters))
            left = connection
            connection.start { state in
                if state == .ready { continuation.yield(.ready(true)) }
                if case .failed = state { continuation.yield(.failed) }
            }
        case .accepted(let connection):
            right = connection
            connection.start { state in
                if state == .ready { continuation.yield(.ready(false)) }
                if case .failed = state { continuation.yield(.failed) }
            }
        case .ready(let isLeft):
            if isLeft { leftReady = true } else { rightReady = true }
            if leftReady && rightReady {
                let leftSocket = try #require(left), rightSocket = try #require(right)
                succeeded = true
                return (ContextChannelFixtureConnection(socket: leftSocket, certificate: rightCertificate, useSocketCertificate: tls != nil),
                        ContextChannelFixtureConnection(socket: rightSocket, certificate: leftCertificate, useSocketCertificate: tls != nil))
            }
        case .failed, .timeout: throw BonjourConnectionIOError.connectionClosed
        }
    }
    throw BonjourConnectionIOError.connectionClosed
}

private actor ContextChannelDrainResults {
    private(set) var results: [LogicalChannelStoreWriter.DrainResult] = []
    func record(_ result: LogicalChannelStoreWriter.DrainResult) { results.append(result) }
    func clear() { results.removeAll() }
    var savedCount: Int {
        results.reduce(0) { total, result in
            if case .saved(let count) = result { return total + count }
            return total
        }
    }
    var hasFailure: Bool {
        results.contains { if case .failed = $0 { return true }; return false }
    }
}

private final class ContextChannelSilentDiscovery: BonjourBrowsing, BonjourListening, BonjourConnectionFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var listenerHandler: (@Sendable (BonjourListenerEvent) -> Void)?
    func start(eventHandler: @escaping @Sendable (BonjourBrowserEvent) -> Void) {}
    func start(eventHandler: @escaping @Sendable (BonjourListenerEvent) -> Void) { lock.withLock { listenerHandler = eventHandler } }
    func cancel() { lock.withLock { listenerHandler = nil } }
    func accept(_ connection: any BonjourConnection) { lock.withLock { listenerHandler }?(.connection(connection)) }
    func makeConnection(to endpointID: BonjourEndpointID) throws -> any BonjourConnection {
        throw BonjourConnectionIOError.connectionClosed
    }
}

private final class ContextChannelControllerCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ProfileLANConnectionController?
    private var sessionResolver: (@Sendable (NodeID) async -> SessionID?)?
    private var peerResolver: ProfileAcceptedPeerResolver?
    func set(_ controller: ProfileLANConnectionController, session: @escaping @Sendable (NodeID) async -> SessionID?, peer: @escaping ProfileAcceptedPeerResolver) {
        lock.withLock { value = controller; sessionResolver = session; peerResolver = peer }
    }
    func get() -> ProfileLANConnectionController? { lock.withLock { value } }
    func session() -> (@Sendable (NodeID) async -> SessionID?)? { lock.withLock { sessionResolver } }
    func peer() -> ProfileAcceptedPeerResolver? { lock.withLock { peerResolver } }
}

private struct ContextChannelSnapshotRequester: RevocationSnapshotRequesting {
    func fetchSnapshot(after generatedAtMilliseconds: Int64?) async throws -> CredentialRevocationSnapshot? { nil }
}

private struct EmptyLANMembershipRequester: ProfileMembershipSnapshotRequesting {
    func fetchSnapshot(after generation: UInt64?) async throws -> ProfileMembershipSnapshot? { nil }
}
private struct FixedIdentityLoader: NodeIdentityLoading {
    let nodeID: NodeID
    func loadNodeID(profileID: NetworkProfileID) throws -> NodeID? { nodeID }
    func loadOrCreateNodeID(profileID: NetworkProfileID) throws -> NodeID { nodeID }
}

private struct FixedAuthorityConfigurationStore: DevelopmentAuthorityConfigurationStoring {
    let configuration: DevelopmentAuthorityConfiguration
    func load(profile: NetworkProfile) throws -> DevelopmentAuthorityConfiguration? { configuration }
    func save(_ configuration: DevelopmentAuthorityConfiguration, profile: NetworkProfile) throws {}
    func delete(profile: NetworkProfile) throws {}
}

private struct PreloadedFixtureTrust: NodeTrustBootstrapping {
    func enrollAndRecover(using configuration: DevelopmentAuthorityConfiguration,
                          profile: NetworkProfile, revocationSnapshotURL: URL) async throws {}
}

/// Supplies the fixture's already-open disposable runtime to a model without
/// reopening or transferring ownership of its Context during setup.
private struct PreopenedProfileFixture: ApplicationProfileRuntimeManaging {
    let manager: ApplicationProfileRuntimeManager
    let runtime: ApplicationProfileRuntime
    func activeProfile() async throws -> NetworkProfile? { try await manager.activeProfile() }
    func profiles() async throws -> [NetworkProfile] { try await manager.profiles() }
    func activate(_ profileID: NetworkProfileID) async throws { throw TestProfileRuntimeError.unavailable }
    func add(_ profile: NetworkProfile) async throws { throw TestProfileRuntimeError.unavailable }
    func addAndActivate(_ profile: NetworkProfile) async throws { throw TestProfileRuntimeError.unavailable }
    func rename(_ profileID: NetworkProfileID, to displayName: String) async throws { throw TestProfileRuntimeError.unavailable }
    func runtimePaths(for profile: NetworkProfile) async throws -> ProfileRuntimePaths { runtime.paths }
    func start(profile: NetworkProfile) async throws -> ApplicationProfileRuntime {
        guard profile == runtime.profile else { throw TestProfileRuntimeError.unavailable }
        return runtime
    }
    func checkpoint(lifecycle: HostLifecycleState) async throws { try await manager.checkpoint(lifecycle: lifecycle) }
    func stop() async throws { try await manager.stop() }
    func delete(profile: NetworkProfile) async throws { throw TestProfileRuntimeError.unavailable }
}

/// Supplies the signed evidence required by production membership recovery, without network I/O.
private enum TestProfileRuntimeError: Error {
    case unavailable
}

private struct NonOwningNetworkCreator: AuthoritativeNetworkCreating {
    func create(displayName: String, hostname: String, port: UInt16) async throws
        -> CreatedAuthoritativeNetwork {
        throw BeakrMessagingSetupError.notConfigured
    }

    func restore(profile: NetworkProfile) async throws -> (any ApplicationAuthorityRunning)? { nil }

    func owns(profile: NetworkProfile) async throws -> Bool { false }

    func authorityCertificateDER(profile: NetworkProfile) async throws -> Data {
        throw BeakrMessagingSetupError.notConfigured
    }

    func rename(profile: NetworkProfile, to displayName: String) async throws {
        throw BeakrMessagingSetupError.notConfigured
    }

    func delete(profile: NetworkProfile) async throws {
        throw BeakrMessagingSetupError.notConfigured
    }
}

@MainActor
struct SelectedProfileBonjourFixtureTests {
    @Test("Hosted tests suppress normal application startup")
    func hostedTestStartupIsIsolated() {
        #expect(BeakrTestHostIsolation.isEnabled)
        #expect(BeakrTestHostIsolation.didSuppressStartup)
    }

    @Test("Selected-profile channel actions use Bonjour and mutual TLS",
          .enabled(if: ProcessInfo.processInfo.environment["BEAKR_ISOLATED_TEST_HOST"] == "1" &&
                   Bundle.main.bundleIdentifier == "net.beakr.fixture.Beakr" &&
                   FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/openssl")),
          .timeLimit(.minutes(2)))
    func selectedProfileChannelsOverBonjour() async throws {
        try await exerciseChannelManagers(socket: true, useTLS: true, useModelActivation: true, useAccessActions: true, useBonjour: true)
    }
    private func exerciseChannelManagers(socket: Bool, useTLS: Bool, useActivationOperation: Bool = false,
                                         useModelActivation: Bool = false, useModelWithdrawal: Bool = false,
                                         useAccessActions: Bool = false, useBonjour: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BeakrChannelRegistry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), leftIdentity = NodeIdentity(), rightIdentity = NodeIdentity(), outsider = NodeIdentity()
        let leftNode = leftIdentity.nodeID, rightNode = rightIdentity.nodeID
        let authority = CredentialAuthority(), now = Date()
        let leftProfile = try NetworkProfile(networkID: network, localNodeID: leftNode, displayName: "Left")
        let rightProfile = try NetworkProfile(networkID: network, localNodeID: rightNode, displayName: "Right")
        let leftManager = ApplicationProfileRuntimeManager(applicationRoot: root.appendingPathComponent("left"))
        let rightRoot = root.appendingPathComponent("right")
        let rightManager = ApplicationProfileRuntimeManager(applicationRoot: rightRoot)
        try await leftManager.addAndActivate(leftProfile); try await rightManager.addAndActivate(rightProfile)
        let leftRuntime = try await leftManager.start(profile: leftProfile)
        let rightRuntime = try await rightManager.start(profile: rightProfile)
        let leftAttachment = try #require(leftRuntime.channelStoreAttachment)
        let rightAttachment = try #require(rightRuntime.channelStoreAttachment)
        let leftOwnership = try #require(leftRuntime.lanOwnership)
        let rightOwnership = try #require(rightRuntime.lanOwnership)
        let leftReservation: ProfileLANOwnership.ActivationReservation?
        let rightReservation: ProfileLANOwnership.ActivationReservation?
        if useActivationOperation || useModelActivation {
            leftReservation = nil
            rightReservation = nil
        } else {
            leftReservation = try await leftOwnership.reserveActivation()
            rightReservation = try await rightOwnership.reserveActivation()
            await #expect(throws: ProfileLANOwnershipError.lanStillOwned) { try await leftManager.stop() }
            await #expect(throws: ProfileLANOwnershipError.lanStillOwned) { try await rightManager.stop() }
        }
        let outcomes = ContextChannelDrainResults()
        let replyOutcomes = ContextChannelDrainResults()
        await #expect(throws: ApplicationChannelStoreAttachment.Failure.wrongScope) {
            _ = try await leftAttachment.provision(peer: leftNode, drainResult: { _ in })
        }
        let snapshot = try authority.issueRevocationSnapshot(revocations: [], now: now)
        let leftCredential = try authority.issue(nodeID: leftNode, nodePublicKey: leftIdentity.publicKeyRepresentation,
            networkID: network, environment: "runtime-test", validity: 3_600, serviceScopes: ["lan"], now: now)
        let rightCredential = try authority.issue(nodeID: rightNode, nodePublicKey: rightIdentity.publicKeyRepresentation,
            networkID: network, environment: "runtime-test", validity: 3_600, serviceScopes: ["lan"], now: now)
        let leftCertificate: Data, rightCertificate: Data, tlsOptions: ContextChannelTLSOptions?
        let outsiderTLSOptions: ContextChannelTLSOptions?, outsiderCertificate: Data
        #if os(macOS)
        if useTLS {
            let fixture = try ContextChannelTLSFixture(root: root, leftNode: leftIdentity, rightNode: rightIdentity, outsiderNode: outsider)
            leftCertificate = fixture.leftDER; rightCertificate = fixture.rightDER
            tlsOptions = ContextChannelTLSOptions(left: fixture.left, right: fixture.right, anchor: fixture.anchor)
            outsiderCertificate = fixture.outsiderDER
            outsiderTLSOptions = ContextChannelTLSOptions(left: fixture.outsider, right: fixture.right, anchor: fixture.anchor)
        } else {
            leftCertificate = Data("runtime-left-certificate".utf8); rightCertificate = Data("runtime-right-certificate".utf8)
            tlsOptions = nil; outsiderTLSOptions = nil; outsiderCertificate = Data("outsider".utf8)
        }
        #else
        leftCertificate = Data("runtime-left-certificate".utf8); rightCertificate = Data("runtime-right-certificate".utf8)
        tlsOptions = nil; outsiderTLSOptions = nil; outsiderCertificate = Data("outsider".utf8)
        #endif
        let capabilities = TransportCapabilities(maximumEnvelopeBytes: 512_000, preservesOrder: true,
            supportsImmediateDelivery: true, supportsQueuedDelivery: true, supportsBackgroundDelivery: false)
        func configuration(_ identity: NodeIdentity, _ credential: NodeCredential, _ certificate: Data) -> LANTransportConfiguration {
            LANTransportConfiguration(identity: identity, credential: credential, trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                networkID: network, environment: "runtime-test", revocationSnapshot: snapshot, localCertificateDER: certificate,
                localCertificatePublicKey: identity.publicKeyRepresentation, capabilities: capabilities, now: { now })
        }
        let signer = try ProfileMembershipAuthority(privateKeyRepresentation: authority.privateKeyRepresentation)
        let membership = try signer.sign(.init(networkID: network, generation: 1,
            generatedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), records: [
                .init(credential: leftCredential, certificatePublicKey: leftIdentity.publicKeyRepresentation, sessionID: SessionID()),
                .init(credential: rightCredential, certificatePublicKey: rightIdentity.publicKeyRepresentation, sessionID: SessionID())
            ]))
        for runtime in [leftRuntime, rightRuntime] {
            try FileManager.default.createDirectory(at: runtime.paths.revocationSnapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try CredentialFiles.saveRevocationSnapshot(snapshot, to: runtime.paths.revocationSnapshotURL)
            try ProfileMembershipWireCodec.encode(membership).write(to: runtime.paths.membershipSnapshotURL, options: .atomic)
        }
        @Sendable func trust(for runtime: ApplicationProfileRuntime) async throws -> ProfileTrustMaintenanceController {
            let distributor = RevocationSnapshotDistributor(trustedAuthorityPublicKey: authority.publicKeyRepresentation)
            let directory = try await ProfileMembershipDirectory.open(fileURL: runtime.paths.membershipSnapshotURL,
                networkID: network, environment: "runtime-test", trustedAuthorityPublicKey: authority.publicKeyRepresentation,
                revokedCredentialIDs: [])
            return ProfileTrustMaintenanceController(revocationRefresh: RevocationRefreshController(distributor: distributor,
                requester: ContextChannelSnapshotRequester(), store: FileRevocationSnapshotStore(fileURL: runtime.paths.revocationSnapshotURL),
                policy: try .init()), revocations: distributor, membershipDirectory: directory,
                membershipRefresh: ProfileMembershipRefreshController(directory: directory, requester: EmptyLANMembershipRequester(), policy: try .init()))
        }
        let leftCapture = ContextChannelControllerCapture(), rightCapture = ContextChannelControllerCapture()
        let leftConfig = configuration(leftIdentity, leftCredential, leftCertificate)
        let rightConfig = configuration(rightIdentity, rightCredential, rightCertificate)
        let leftDiscovery = ContextChannelSilentDiscovery(), rightDiscovery = ContextChannelSilentDiscovery()
        let nonce = Data(repeating: 0, count: 32)
        let serviceType = "_beakrtest._tcp"
        let leftLAN = ApplicationLANRuntimeManager(
            runtimeFactoryOverride: { registry, sessionID, acceptedPeer in
                let controller = ProfileLANConnectionController(registry: registry, configuration: leftConfig)
                leftCapture.set(controller, session: sessionID, peer: acceptedPeer)
                if useBonjour, let tlsOptions {
                    let endpoints = NetworkBonjourEndpointRegistry()
                    let browser = NetworkBonjourBrowser(serviceType: serviceType, registry: endpoints)
                    let factory = NetworkBonjourConnectionFactory(registry: endpoints, contextualParameters: { _, _, _ in
                        try LANTLSConfiguration.parameters(localIdentity: tlsOptions.left, role: .initiator,
                            trustPolicy: .production(authorityCertificates: [tlsOptions.anchor]))
                    })
                    let listener = try NetworkBonjourListener(
                        parameters: LANTLSConfiguration.parameters(localIdentity: tlsOptions.left, role: .acceptor,
                            trustPolicy: .production(authorityCertificates: [tlsOptions.anchor])),
                        serviceName: "fixture-\(leftNode.rawValue.uuidString)", serviceType: serviceType,
                        metadata: BonjourDiscoveryMetadata(networkID: network, nodeIDHint: leftNode, advertisementNonce: nonce))
                    return ProfileBonjourRuntimeService.make(localNodeID: leftNode, networkID: network, localAdvertisementNonce: nonce,
                        browser: browser, connectionFactory: factory, listener: listener, connections: controller,
                        sessionID: sessionID, acceptedPeer: acceptedPeer,
                        bonjourDiagnosticSink: { print("Bonjour fixture left: \($0)") },
                        diagnosticSink: { print("Bonjour runtime left: \($0)") })
                }
                return ProfileBonjourRuntimeService.make(localNodeID: leftNode, networkID: network, localAdvertisementNonce: nonce,
                    browser: leftDiscovery, connectionFactory: leftDiscovery, listener: leftDiscovery, connections: controller,
                    sessionID: sessionID, acceptedPeer: acceptedPeer)
            }, startupTrustMaintenanceOverride: useModelActivation ? nil : try await trust(for: leftRuntime),
            startupTrustMaintenanceFactory: useModelActivation ? { runtime in try await trust(for: runtime) } : nil)
        let rightLAN = ApplicationLANRuntimeManager(
            runtimeFactoryOverride: { registry, sessionID, acceptedPeer in
                let controller = ProfileLANConnectionController(registry: registry, configuration: rightConfig)
                rightCapture.set(controller, session: sessionID, peer: acceptedPeer)
                if useBonjour, let tlsOptions {
                    let endpoints = NetworkBonjourEndpointRegistry()
                    let browser = NetworkBonjourBrowser(serviceType: serviceType, registry: endpoints)
                    let factory = NetworkBonjourConnectionFactory(registry: endpoints, contextualParameters: { _, _, _ in
                        try LANTLSConfiguration.parameters(localIdentity: tlsOptions.right, role: .initiator,
                            trustPolicy: .production(authorityCertificates: [tlsOptions.anchor]))
                    })
                    let listener = try NetworkBonjourListener(
                        parameters: LANTLSConfiguration.parameters(localIdentity: tlsOptions.right, role: .acceptor,
                            trustPolicy: .production(authorityCertificates: [tlsOptions.anchor])),
                        serviceName: "fixture-\(rightNode.rawValue.uuidString)", serviceType: serviceType,
                        metadata: BonjourDiscoveryMetadata(networkID: network, nodeIDHint: rightNode, advertisementNonce: nonce))
                    return ProfileBonjourRuntimeService.make(localNodeID: rightNode, networkID: network, localAdvertisementNonce: nonce,
                        browser: browser, connectionFactory: factory, listener: listener, connections: controller,
                        sessionID: sessionID, acceptedPeer: acceptedPeer,
                        bonjourDiagnosticSink: { print("Bonjour fixture right: \($0)") },
                        diagnosticSink: { print("Bonjour runtime right: \($0)") })
                }
                return ProfileBonjourRuntimeService.make(localNodeID: rightNode, networkID: network, localAdvertisementNonce: nonce,
                    browser: rightDiscovery, connectionFactory: rightDiscovery, listener: rightDiscovery, connections: controller,
                    sessionID: sessionID, acceptedPeer: acceptedPeer)
            }, startupTrustMaintenanceOverride: useModelActivation ? nil : try await trust(for: rightRuntime),
            startupTrustMaintenanceFactory: useModelActivation ? { runtime in try await trust(for: runtime) } : nil)
        let endpoint = try #require(URL(string: "https://authority.example"))
        let leftDevelopment = DevelopmentAuthorityConfiguration(controlPlaneURL: endpoint, networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: leftCredential)
        let rightDevelopment = DevelopmentAuthorityConfiguration(controlPlaneURL: endpoint, networkID: network,
            authorityPublicKey: authority.publicKeyRepresentation, credential: rightCredential)
        let leftProvision: LogicalChannelRouteProvision
        let rightProvision: LogicalChannelRouteProvision
        var modelPair: (NodeBootstrapModel, NodeBootstrapModel)?
        if useModelActivation {
            let leftDefaults = try #require(UserDefaults(suiteName: "BeakrModelLeft-\(UUID().uuidString)"))
            let rightDefaults = try #require(UserDefaults(suiteName: "BeakrModelRight-\(UUID().uuidString)"))
            let leftModel = NodeBootstrapModel(identityLoader: FixedIdentityLoader(nodeID: leftNode),
                configurationStore: FixedAuthorityConfigurationStore(configuration: leftDevelopment),
                trustBootstrapper: PreloadedFixtureTrust(),
                profileRuntimeManager: PreopenedProfileFixture(manager: leftManager, runtime: leftRuntime),
                lanRuntimeManager: leftLAN, networkCreator: NonOwningNetworkCreator(), friendlyNameDefaults: leftDefaults)
            let rightModel = NodeBootstrapModel(identityLoader: FixedIdentityLoader(nodeID: rightNode),
                configurationStore: FixedAuthorityConfigurationStore(configuration: rightDevelopment),
                trustBootstrapper: PreloadedFixtureTrust(),
                profileRuntimeManager: PreopenedProfileFixture(manager: rightManager, runtime: rightRuntime),
                lanRuntimeManager: rightLAN, networkCreator: NonOwningNetworkCreator(), friendlyNameDefaults: rightDefaults)
            await leftModel.start(); await rightModel.start()
            try #require(leftModel.state == .ready && rightModel.state == .ready)
            await leftModel.applicationBecameActive(); await rightModel.applicationBecameActive()
            if useAccessActions {
                try #require(leftModel.networkMembers.contains { $0.id == rightNode.rawValue })
                try #require(rightModel.networkMembers.contains { $0.id == leftNode.rawValue })
                await leftModel.grantLocalChannels(to: rightNode.rawValue)
                await rightModel.grantLocalChannels(to: leftNode.rawValue)
                try #require(leftModel.localChannelGrantStatus == .granted(rightNode.rawValue))
                try #require(rightModel.localChannelGrantStatus == .granted(leftNode.rawValue))

                if useBonjour {
                    do {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
                    while ContinuousClock.now < deadline {
                        if let route = await leftLAN.logicalChannelRoute(for: rightNode),
                           await route.logicalChannelCapabilityStatus() == .available(2) { break }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let route = try #require(await leftLAN.logicalChannelRoute(for: rightNode))
                    try #require(await route.logicalChannelCapabilityStatus() == .available(2))
                    let before = try #require(await leftLAN.logicalChannelStatuses(for: rightNode))
                    await leftModel.performLocalChannelAction(.open, peerID: rightNode.rawValue)
                    try #require(leftModel.localChannelActionStatus == .openSubmitted)
                    let first = try #require(Set(leftModel.localChannelStatuses.keys).subtracting(before.keys).first)
                    await leftModel.performLocalChannelAction(.open, peerID: rightNode.rawValue)
                    try #require(leftModel.localChannelActionStatus == .openSubmitted)
                    let second = try #require(Set(leftModel.localChannelStatuses.keys).subtracting(before.keys).first { $0 != first })
                    let openDeadline = ContinuousClock.now.advanced(by: .seconds(10))
                    while ContinuousClock.now < openDeadline {
                        let statuses = await leftLAN.logicalChannelStatuses(for: rightNode)
                        if statuses?[first] == .open && statuses?[second] == .open { break }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let statuses = try #require(await leftLAN.logicalChannelStatuses(for: rightNode))
                    try #require(statuses[first] == .open && statuses[second] == .open)
                    await leftModel.performLocalChannelAction(.send(first, "Bonjour first"), peerID: rightNode.rawValue)
                    try #require(leftModel.localChannelActionStatus == .dataSubmitted)
                    await leftModel.performLocalChannelAction(.send(second, "Bonjour second"), peerID: rightNode.rawValue)
                    try #require(leftModel.localChannelActionStatus == .dataSubmitted)
                    let receiveDeadline = ContinuousClock.now.advanced(by: .seconds(10))
                    while ContinuousClock.now < receiveDeadline {
                        await rightModel.refreshLocalSavedChannelItems(for: leftNode.rawValue)
                        if rightModel.localSavedChannelItems.count == 2 { break }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    #expect(Set(rightModel.localSavedChannelItems.map(\.body)) == Set([Data("Bonjour first".utf8), Data("Bonjour second".utf8)]))
                    #expect(await leftModel.applicationWillTerminate())
                    #expect(await rightModel.applicationWillTerminate())
                    try await leftManager.stop(); try await rightManager.stop()
                    let contexts = try PersistentContextRegistry.open(fileURL: rightRoot.appendingPathComponent("contexts.json"), contextsRootURL: rightRoot.appendingPathComponent("Contexts", isDirectory: true))
                    let context = try #require(await contexts.context(networkID: network))
                    let store = try ContextChannelStore.open(fileURL: await contexts.channelRecordsURL(for: context), context: context, profileID: rightProfile.id, networkID: network)
                    let records = try await store.snapshot()
                    #expect(Set(records.map(\.channelID)) == Set([first, second]))
                    #expect(Set(records.map(\.body)) == Set([Data("Bonjour first".utf8), Data("Bonjour second".utf8)]))
                    await store.retire()
                    return
                    } catch {
                        _ = await leftModel.applicationWillTerminate()
                        _ = await rightModel.applicationWillTerminate()
                        try? await leftManager.stop()
                        try? await rightManager.stop()
                        throw error
                    }
                }

            }
        }
    }
}
