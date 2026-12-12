#if os(macOS)
import Foundation
import Testing
import BeakrNetAuthority
@testable import BeakrNetHost

@Suite("Embedded dynamic authority endpoints", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["BEAKRNET_RUN_ENDPOINT_INTEGRATION"] == "1"))
struct EmbeddedAuthorityEndpointIntegrationTests {
    #if DEBUG
    @Test("Embedded authority stop drains suspended startup", .timeLimit(.minutes(2)),
          arguments: [false, true])
    func stopDrainsSuspendedStartup(afterListenerCreation: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("beakr-authority-start-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let openssl = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BEAKRNET_OPENSSL"]
                          ?? "/opt/homebrew/bin/openssl")
        let password = UUID().uuidString
        let bundle = try await NetworkBootstrap.create(
            at: root.appendingPathComponent("authority"), displayName: "Startup", environment: "test",
            serviceScopes: ["lan"], credentialValidity: 3600,
            controlPlaneURL: URL(string: "https://localhost:443"),
            tlsConfiguration: .init(openSSLExecutableURL: openssl, serverHostname: "localhost",
                                    pkcs12Password: password),
            persistInitialNodePrivateKey: false, persistAuthorityPrivateKey: false,
            persistCertificateAuthorityPrivateKey: false
        )
        let node = try EmbeddedAuthorityNode(
            bundleURL: bundle.bundleURL, openSSLExecutableURL: openssl, listenOnLAN: false,
            authorityPrivateKeyRepresentation: bundle.authorityPrivateKeyRepresentation,
            certificateAuthorityPrivateKeyPEM: try #require(bundle.certificateAuthorityPrivateKeyPEM)
        )
        let gate = AuthorityRenameGate()
        if afterListenerCreation {
            await node.setBeforeListenerStartForTesting { await gate.pause() }
        } else {
            await node.setBeforeStartupCheckpointForTesting { await gate.pause() }
        }
        let start = Task { try await node.start(pkcs12Password: password) }
        await gate.waitForEntry()
        let stop = Task {
            await node.stop()
            await gate.markStopped()
        }
        var stopping = false
        for _ in 0..<1_000 {
            if await node.isStoppingForTesting() { stopping = true; break }
            await Task.yield()
        }
        #expect(stopping)
        stop.cancel()
        #expect(!(await gate.stopped))
        await #expect(throws: EmbeddedAuthorityNodeError.alreadyRunning) {
            try await node.start(pkcs12Password: password)
        }
        await gate.release()
        await #expect(throws: CancellationError.self) { try await start.value }
        await stop.value
        #expect(await gate.stopped)
        #expect(!(await node.isRunning()))
    }

    @Test("Embedded authority stop drains admitted administration", .timeLimit(.minutes(2)))
    func stopDrainsAdmittedRename() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("beakr-authority-stop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let openssl = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BEAKRNET_OPENSSL"]
                          ?? "/opt/homebrew/bin/openssl")
        let password = UUID().uuidString
        let bundle = try await NetworkBootstrap.create(
            at: root.appendingPathComponent("authority"), displayName: "Before", environment: "test",
            serviceScopes: ["lan"], credentialValidity: 3600,
            controlPlaneURL: URL(string: "https://localhost:443"),
            tlsConfiguration: .init(openSSLExecutableURL: openssl, serverHostname: "localhost",
                                    pkcs12Password: password),
            persistInitialNodePrivateKey: false, persistAuthorityPrivateKey: false,
            persistCertificateAuthorityPrivateKey: false
        )
        let node = try EmbeddedAuthorityNode(
            bundleURL: bundle.bundleURL, openSSLExecutableURL: openssl, listenOnLAN: false,
            authorityPrivateKeyRepresentation: bundle.authorityPrivateKeyRepresentation,
            certificateAuthorityPrivateKeyPEM: try #require(bundle.certificateAuthorityPrivateKeyPEM)
        )
        let gate = AuthorityRenameGate()
        await node.setBeforeRenameForTesting { await gate.pause() }
        try await node.start(pkcs12Password: password)
        let rename = Task { try await node.renameNetwork(to: "First") }
        await gate.waitForEntry()
        let secondRename = Task { try await node.renameNetwork(to: "After Stop") }
        await gate.waitForEntries(2)
        let invalidRename = Task { try await node.renameNetwork(to: "") }
        await gate.waitForEntries(3)
        let cancelledRename = Task { try await node.renameNetwork(to: "Cancelled Caller") }
        await gate.waitForEntries(4)
        cancelledRename.cancel()
        let stop = Task {
            await node.stop()
            await gate.markStopped()
        }
        var closed = false
        for _ in 0..<1_000 {
            do {
                _ = try await node.pendingEnrollmentRequests()
                await Task.yield()
            } catch EmbeddedAuthorityNodeError.notRunning {
                closed = true
                break
            }
        }
        #expect(closed)
        stop.cancel()
        #expect(!(await gate.stopped))
        let secondStop = Task { await node.stop() }
        await #expect(throws: EmbeddedAuthorityNodeError.alreadyRunning) {
            try await node.start(pkcs12Password: password)
        }
        await #expect(throws: EmbeddedAuthorityNodeError.notRunning) {
            try await node.renameNetwork(to: "Rejected")
        }
        await gate.release()
        try await rename.value
        #expect(!(await gate.stopped))
        await gate.release()
        try await secondRename.value
        #expect(!(await gate.stopped))
        await gate.release()
        await #expect(throws: ProfileMembershipVerificationError.invalidNetworkDisplayName) {
            try await invalidRename.value
        }
        #expect(!(await gate.stopped))
        await gate.release()
        await #expect(throws: CancellationError.self) { try await cancelledRename.value }
        await stop.value
        await secondStop.value
        #expect(!(await node.isRunning()))
        let authority = try CredentialAuthority(privateKeyRepresentation: bundle.authorityPrivateKeyRepresentation)
        let reopened = try await AuthorityTrustStateCoordinator.open(
            authority: authority, networkID: bundle.manifest.profile.networkID, environment: "test",
            ledgerURL: bundle.bundleURL.appendingPathComponent(NetworkBootstrap.trustLedgerFilename)
        )
        #expect(await reopened.membershipSnapshot().claims.networkDisplayName == "After Stop")
    }
    #endif

    @Test("Two loopback authorities route independently and restart using signed bound ports",
          .timeLimit(.minutes(2)))
    func independentEndpoints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("beakr-endpoints-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let openssl = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BEAKRNET_OPENSSL"]
                          ?? "/opt/homebrew/bin/openssl")
        let password = UUID().uuidString
        func fixture(_ name: String) async throws -> (NetworkBootstrapResult, EmbeddedAuthorityNode) {
            let result = try await NetworkBootstrap.create(
                at: root.appendingPathComponent(name), displayName: name, environment: "test",
                serviceScopes: ["lan"], credentialValidity: 3600,
                controlPlaneURL: URL(string: "https://localhost:443"),
                tlsConfiguration: .init(openSSLExecutableURL: openssl, serverHostname: "localhost",
                                        pkcs12Password: password),
                persistInitialNodePrivateKey: false, persistAuthorityPrivateKey: false,
                persistCertificateAuthorityPrivateKey: false
            )
            let node = try EmbeddedAuthorityNode(
                bundleURL: result.bundleURL, openSSLExecutableURL: openssl, listenOnLAN: false,
                authorityPrivateKeyRepresentation: result.authorityPrivateKeyRepresentation,
                certificateAuthorityPrivateKeyPEM: try #require(result.certificateAuthorityPrivateKeyPEM)
            )
            return (result, node)
        }
        let (firstBundle, first) = try await fixture("first")
        let (secondBundle, second) = try await fixture("second")
        do {
            try await first.start(pkcs12Password: password)
            try await second.start(pkcs12Password: password)
            let firstRecord = try #require(await first.currentEndpointRecord())
            let secondRecord = try #require(await second.currentEndpointRecord())
            #expect(firstRecord.claims.port != secondRecord.claims.port)
            #expect(try await first.createInvitation().controlPlaneURL.port == Int(firstRecord.claims.port))
            func client(_ bundle: NetworkBootstrapResult, record: SignedAuthorityEndpoint) async throws
                -> (ProfileMembershipNetworkClient, PersistentAuthorityEndpointCache) {
                let key = try CredentialAuthority(privateKeyRepresentation: bundle.authorityPrivateKeyRepresentation)
                let cache = try PersistentAuthorityEndpointCache.open(
                    fileURL: bundle.bundleURL.appendingPathComponent("client-endpoint.json"),
                    trustedAuthorityPublicKey: key.publicKeyRepresentation,
                    networkID: bundle.manifest.profile.networkID, environment: "test"
                )
                try await cache.accept(record)
                return (ProfileMembershipNetworkClient(transport: DiscoveredAuthorityHTTPTransport(
                    cache: cache,
                    trustedAuthorityCertificateDER: try NetworkBootstrap.loadCertificateAuthorityDER(from: bundle.bundleURL)
                )), cache)
            }
            let (firstClient, firstCache) = try await client(firstBundle, record: firstRecord)
            let (secondClient, _) = try await client(secondBundle, record: secondRecord)
            #expect(try await firstClient.fetchSnapshot(after: nil)?.claims.networkID == firstBundle.manifest.profile.networkID)
            #expect(try await secondClient.fetchSnapshot(after: nil)?.claims.networkID == secondBundle.manifest.profile.networkID)
            let lifecycle = EndpointBrowserLifecycleProbe()
            let registry = AuthorityEndpointCacheRegistry { cache, _ in
                let source = AsyncStream<AuthorityEndpointBrowserEvent>.makeStream()
                let id = UUID()
                return AuthorityEndpointDiscovery(cache: cache, events: source.stream, start: {
                    lifecycle.started(id)
                    source.continuation.yield(.candidates([firstRecord, secondRecord], truncated: false))
                }, cancel: {
                    lifecycle.cancelled(id)
                    source.continuation.finish()
                })
            }
            let key = try CredentialAuthority(privateKeyRepresentation: firstBundle.authorityPrivateKeyRepresentation)
            let cacheURL = root.appendingPathComponent("request-scoped.json")
            let scoped = try AuthorityDiscoveryHTTPTransport(
                registry: registry, cacheURL: cacheURL, publicKey: key.publicKeyRepresentation,
                networkID: firstBundle.manifest.profile.networkID, environment: "test",
                certificate: NetworkBootstrap.loadCertificateAuthorityDER(from: firstBundle.bundleURL)
            )
            let scopedClient = ProfileMembershipNetworkClient(transport: scoped)
            #expect(try await scopedClient.fetchSnapshot(after: nil)?.claims.networkID == firstBundle.manifest.profile.networkID)
            #expect(lifecycle.allStartedAreCancelled)
            let rebound = try AuthorityDiscoveryHTTPTransport(
                registry: registry, cacheURL: cacheURL, publicKey: key.publicKeyRepresentation,
                networkID: secondBundle.manifest.profile.networkID, environment: "test",
                certificate: NetworkBootstrap.loadCertificateAuthorityDER(from: firstBundle.bundleURL)
            )
            await #expect(throws: AuthorityDiscoveryHTTPError.cacheBindingMismatch) {
                try await ProfileMembershipNetworkClient(transport: rebound).fetchSnapshot(after: nil)
            }
            let scopedWrongAnchor = try AuthorityDiscoveryHTTPTransport(
                registry: registry, cacheURL: cacheURL, publicKey: key.publicKeyRepresentation,
                networkID: firstBundle.manifest.profile.networkID, environment: "test",
                certificate: NetworkBootstrap.loadCertificateAuthorityDER(from: secondBundle.bundleURL)
            )
            await #expect(throws: (any Error).self) {
                try await ProfileMembershipNetworkClient(transport: scopedWrongAnchor).fetchSnapshot(after: nil)
            }
            #expect(lifecycle.allStartedAreCancelled)
            let wrongAnchorClient = ProfileMembershipNetworkClient(transport: DiscoveredAuthorityHTTPTransport(
                cache: firstCache,
                trustedAuthorityCertificateDER: try NetworkBootstrap.loadCertificateAuthorityDER(from: secondBundle.bundleURL)
            ))
            await #expect(throws: (any Error).self) {
                try await wrongAnchorClient.fetchSnapshot(after: nil)
            }
            await first.stop()
            #expect(await first.currentEndpointRecord() == nil)
            #expect(try await secondClient.fetchSnapshot(after: nil) != nil)
            try await first.start(pkcs12Password: password)
            let restarted = try #require(await first.currentEndpointRecord())
            #expect(restarted.claims.generation >= firstRecord.claims.generation)
            if restarted.claims.port != firstRecord.claims.port {
                #expect(restarted.claims.generation > firstRecord.claims.generation)
            }
            try await firstCache.accept(restarted)
            #expect(try await firstClient.fetchSnapshot(after: nil)?.claims.networkID == firstBundle.manifest.profile.networkID)
        } catch {
            await first.stop()
            await second.stop()
            throw error
        }
        await first.stop()
        await second.stop()
    }
}

#if DEBUG
private actor AuthorityRenameGate {
    private(set) var stopped = false
    func markStopped() { stopped = true }
    private var entered = 0
    private var entryWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForEntry() async { await waitForEntries(1) }

    func waitForEntries(_ count: Int) async {
        if entered >= count { return }
        await withCheckedContinuation { entryWaiters.append((count, $0)) }
    }

    func pause() async {
        entered += 1
        let ready = entryWaiters.filter { $0.0 <= entered }
        entryWaiters.removeAll { $0.0 <= entered }
        for (_, waiter) in ready { waiter.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func release() {
        guard !releaseWaiters.isEmpty else { return }
        releaseWaiters.removeFirst().resume()
    }
}
#endif

private final class EndpointBrowserLifecycleProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: Set<UUID> = []
    private var cancellations: Set<UUID> = []
    func started(_ id: UUID) { lock.withLock { _ = starts.insert(id) } }
    func cancelled(_ id: UUID) { lock.withLock { _ = cancellations.insert(id) } }
    var allStartedAreCancelled: Bool {
        lock.withLock { !starts.isEmpty && starts.isSubset(of: cancellations) }
    }
}
#endif
