import Foundation
import Darwin
import CryptoKit
import Testing
import BeakrNetCore
import BeakrNetSecurity
@testable import BeakrNetAuthority
@testable import BeakrNetExperimentalSupport

@Suite("Experimental witness and identity")
struct ExperimentalWitnessTests {
    @Test("Experimental authority identity rejects altered or unexpected claims")
    func experimentalAuthorityIdentityValidation() throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let identity = try ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test")
        let encoded = try JSONEncoder().encode(identity)
        let decoded = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: encoded)
        try decoded.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "test")
        #expect(throws: (any Error).self) {
            try decoded.verify(expectedKey: authority.publicKeyRepresentation, networkID: NetworkID(), environment: "test")
        }
        #expect(throws: (any Error).self) {
            try decoded.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "other")
        }
        #expect(throws: (any Error).self) {
            try decoded.verify(expectedKey: CredentialAuthority().publicKeyRepresentation, networkID: network, environment: "test")
        }
        let changed = ExperimentalAuthorityIdentity(
            claims: .init(version: 1, networkID: network, environment: "other", publicKey: authority.publicKeyRepresentation),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try changed.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "other")
        }
        let otherNetwork = NetworkID()
        let changedNetwork = ExperimentalAuthorityIdentity(
            claims: .init(version: 1, networkID: otherNetwork, environment: "test", publicKey: authority.publicKeyRepresentation),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try changedNetwork.verify(expectedKey: authority.publicKeyRepresentation, networkID: otherNetwork, environment: "test")
        }
        let otherKey = CredentialAuthority().publicKeyRepresentation
        let changedKey = ExperimentalAuthorityIdentity(
            claims: .init(version: 1, networkID: network, environment: "test", publicKey: otherKey),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try changedKey.verify(expectedKey: otherKey, networkID: network, environment: "test")
        }
        let unsupported = ExperimentalAuthorityIdentity(
            claims: .init(version: 2, networkID: network, environment: "test", publicKey: authority.publicKeyRepresentation),
            signature: identity.signature
        )
        #expect(throws: (any Error).self) {
            try unsupported.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "test")
        }
    }

    @Test("File-backed identity staging survives modeled interruptions")
    func fileBackedIdentityUpdateModel() throws {
        typealias Failure = ExperimentalIdentityFiles.Failure
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldAuthority = CredentialAuthority()
        let newAuthority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: oldAuthority, networkID: network, environment: "test"))
        let new = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: newAuthority, networkID: network, environment: "test"))
        let oldDigest = Data(SHA256.hash(data: old))
        let newDigest = Data(SHA256.hash(data: new))
        let transition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1
        ))
        let currentURL = root.appendingPathComponent("identity.json")
        let stagedURL = root.appendingPathComponent("identity.pending")
        let transitionURL = root.appendingPathComponent("transition.json")

        // Baseline state is simulated independently in memory. Atomic writes here
        // do not prove power-loss durability or atomic baseline persistence.
        func restart(pending: Bool, finalized: Bool) throws -> Data {
            let baseline: ExperimentalIdentityFiles.Baseline = finalized ? .finalized(newDigest) :
                (pending ? .pending(old: oldDigest, new: newDigest) : .current(oldDigest))
            return try ExperimentalIdentityFiles.recover(directory: root, baseline: baseline,
                oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
        }

        try old.write(to: currentURL, options: .atomic)
        #expect(try restart(pending: false, finalized: false) == old)
        try ExperimentalIdentityFiles.stage(identity: new, transition: transition, directory: root)
        #expect(try restart(pending: false, finalized: false) == old)
        #expect(try restart(pending: true, finalized: false) == new)
        #expect(try restart(pending: true, finalized: false) == new)
        #expect(try restart(pending: false, finalized: true) == new)
        try old.write(to: currentURL, options: .atomic)
        #expect(throws: Failure.self) { try restart(pending: false, finalized: true) }
        try FileManager.default.removeItem(at: transitionURL)
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        try encoder.encode(transition).write(to: transitionURL, options: .atomic)
        try FileManager.default.removeItem(at: stagedURL)
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        try Data("corrupt".utf8).write(to: stagedURL, options: .atomic)
        #expect(throws: Failure.self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        try new.write(to: stagedURL, options: .atomic)
        try Data("corrupt".utf8).write(to: transitionURL, options: .atomic)
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)
        // Even an authorized digest must not make malformed promoted bytes a valid identity.
        let malformed = Data("not-an-identity".utf8)
        let malformedDigest = Data(SHA256.hash(data: malformed))
        let malformedTransition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: malformedDigest, oldGeneration: 0, newGeneration: 1))
        try malformed.write(to: currentURL, options: .atomic)
        try encoder.encode(malformedTransition).write(to: transitionURL, options: .atomic)
        #expect(throws: (any Error).self) {
            try ExperimentalIdentityFiles.recover(directory: root,
                baseline: .pending(old: oldDigest, new: malformedDigest),
                oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
        }
        #expect(try Data(contentsOf: currentURL) == malformed)
        for baseline in [ExperimentalIdentityFiles.Baseline.current(malformedDigest), .finalized(malformedDigest)] {
            #expect(throws: (any Error).self) {
                try ExperimentalIdentityFiles.recover(directory: root, baseline: baseline,
                    oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                    networkID: network, environment: "test", generation: 0)
            }
        }
        #expect(try Data(contentsOf: currentURL) == malformed)
        try old.write(to: currentURL, options: .atomic)
        let wrongSigner = CredentialAuthority()
        let wrongTransition = try ExperimentalIdentityTransition.issue(authority: wrongSigner, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
        try ExperimentalIdentityFiles.stage(identity: new, transition: wrongTransition, directory: root)
        #expect(throws: (any Error).self) {
            try ExperimentalIdentityFiles.recover(directory: root, baseline: .pending(old: oldDigest, new: newDigest),
                oldKey: wrongSigner.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0)
        }
        #expect(try Data(contentsOf: currentURL) == old)

        #if os(macOS)
        // A separate process stages fixture bytes and signals after both writes.
        // The parent then terminates it; the baseline is still simulated here.
        let sourceIdentity = root.appendingPathComponent("source-identity")
        let sourceTransition = root.appendingPathComponent("source-transition")
        let readyURL = root.appendingPathComponent("child-ready")
        try new.write(to: sourceIdentity)
        try encoder.encode(transition).write(to: sourceTransition)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        child.arguments = ["-MFile::Copy=copy", "-e", "copy($ARGV[0],$ARGV[2]) or exit 2; copy($ARGV[1],$ARGV[3]) or exit 3; open(my $f,'>',$ARGV[4]) or exit 4; print $f 'ready'; close($f) or exit 5; sleep 30;", sourceIdentity.path, sourceTransition.path, stagedURL.path, transitionURL.path, readyURL.path]
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), child.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), child.isRunning else { throw Failure.invalidRecord }
        child.terminate()
        child.waitUntilExit()
        #expect(try restart(pending: true, finalized: false) == new)

        try old.write(to: currentURL, options: .atomic)
        try FileManager.default.removeItem(at: transitionURL)
        try FileManager.default.removeItem(at: readyURL)
        let interrupted = Process()
        interrupted.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        interrupted.arguments = ["-MFile::Copy=copy", "-e", "copy($ARGV[0],$ARGV[1]) or exit 2; open(my $f,'>',$ARGV[2]) or exit 3; print $f 'ready'; close($f) or exit 4; sleep 30;", sourceIdentity.path, stagedURL.path, readyURL.path]
        try interrupted.run()
        defer { if interrupted.isRunning { interrupted.terminate(); interrupted.waitUntilExit() } }
        let earlyDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), interrupted.isRunning, Date() < earlyDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), interrupted.isRunning else { throw Failure.invalidRecord }
        interrupted.terminate()
        interrupted.waitUntilExit()
        #expect(throws: (any Error).self) { try restart(pending: true, finalized: false) }
        #expect(try Data(contentsOf: currentURL) == old)

        #endif
    }

    #if os(macOS)
    @Test("Swift subprocess witness fixture", .enabled(if: ProcessInfo.processInfo.environment["BEAKR_IDENTITY_FIXTURE_HELPER"] != nil, "Run Scripts/test-identity-process-fixture.sh to enable this fixture"))
    func fileBackedIdentitySubprocesses() throws {
        typealias Failure = ExperimentalIdentityFiles.Failure
        let helperPath = try #require(ProcessInfo.processInfo.environment["BEAKR_IDENTITY_FIXTURE_HELPER"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldAuthority = CredentialAuthority()
        let newAuthority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: oldAuthority, networkID: network, environment: "test"))
        let new = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: newAuthority, networkID: network, environment: "test"))
        let oldDigest = Data(SHA256.hash(data: old))
        let newDigest = Data(SHA256.hash(data: new))
        let transition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1
        ))
        let currentURL = root.appendingPathComponent("identity.json")
        let stagedURL = root.appendingPathComponent("identity.pending")
        let transitionURL = root.appendingPathComponent("transition.json")
        let readyURL = root.appendingPathComponent("child-ready")
        let input = ExperimentalIdentityProcessFixture.Input(
            directory: root, identity: new, transition: try encoder.encode(transition),
            oldDigest: oldDigest, newDigest: newDigest, oldKey: oldAuthority.publicKeyRepresentation,
            newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
        let inputURL = root.appendingPathComponent("helper-input.json")
        try encoder.encode(input).write(to: inputURL)
        func launch(_ mode: String) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helperPath)
            process.arguments = [mode, inputURL.path, readyURL.path]
            try process.run()
            return process
        }
        for mode in ["stage-partial", "stage"] {
            try old.write(to: currentURL, options: .atomic)
            try? FileManager.default.removeItem(at: stagedURL)
            try? FileManager.default.removeItem(at: transitionURL)
            try? FileManager.default.removeItem(at: readyURL)
            let writer = try launch(mode)
            defer { if writer.isRunning { writer.terminate(); writer.waitUntilExit() } }
            let limit = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: readyURL.path), writer.isRunning, Date() < limit {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard FileManager.default.fileExists(atPath: readyURL.path), writer.isRunning else { throw Failure.invalidRecord }
            writer.terminate()
            writer.waitUntilExit()
            let reader = try launch("recover")
            reader.waitUntilExit()
            #expect(reader.terminationStatus == (mode == "stage" ? 0 : 1))
            #expect(try Data(contentsOf: currentURL) == (mode == "stage" ? new : old))
            if mode == "stage" {
                let retry = try launch("recover")
                retry.waitUntilExit()
                #expect(retry.terminationStatus == 0)
                #expect(try Data(contentsOf: currentURL) == new)
            }
        }

        let witnessRoot = root.appendingPathComponent("witness", isDirectory: true)
        try FileManager.default.createDirectory(at: witnessRoot, withIntermediateDirectories: true)
        let rivalTransition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
            newDigest: Data(SHA256.hash(data: Data("rival".utf8))), oldGeneration: 0, newGeneration: 1))
        func witnessInput(_ candidate: ExperimentalIdentityTransition) throws -> ExperimentalIdentityProcessFixture.Input {
            .init(directory: witnessRoot, identity: new, transition: try encoder.encode(candidate),
                  oldDigest: oldDigest, newDigest: candidate.claims.newDigest,
                  oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                  networkID: network, environment: "test", generation: 0)
        }
        let firstURL = root.appendingPathComponent("witness-first.json")
        let rivalURL = root.appendingPathComponent("witness-rival.json")
        try encoder.encode(witnessInput(transition)).write(to: firstURL)
        try encoder.encode(witnessInput(rivalTransition)).write(to: rivalURL)
        func witnessProcess(_ mode: String, input: URL) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helperPath)
            process.arguments = [mode, input.path, readyURL.path]
            try process.run()
            return process
        }
        let initializer = try witnessProcess("witness-init", input: firstURL)
        initializer.waitUntilExit()
        #expect(initializer.terminationStatus == 0)
        let witnessStateURL = witnessRoot.appendingPathComponent("witness.json")
        let initialState = try Data(contentsOf: witnessStateURL)
        let duplicateInitializer = try witnessProcess("witness-init", input: rivalURL)
        duplicateInitializer.waitUntilExit()
        #expect(duplicateInitializer.terminationStatus == 1)
        #expect(try Data(contentsOf: witnessStateURL) == initialState)
        let attacker = CredentialAuthority()
        let forged = try ExperimentalIdentityTransition.issue(authority: attacker, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
            newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
        let forgedInput = ExperimentalIdentityProcessFixture.Input(
            directory: witnessRoot, identity: new, transition: try encoder.encode(forged),
            oldDigest: oldDigest, newDigest: newDigest, oldKey: attacker.publicKeyRepresentation,
            newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
        let forgedURL = root.appendingPathComponent("witness-forged.json")
        try encoder.encode(forgedInput).write(to: forgedURL)
        let forgedClient = try witnessProcess("witness-admit", input: forgedURL)
        forgedClient.waitUntilExit()
        #expect(forgedClient.terminationStatus == 1)
        #expect(try Data(contentsOf: witnessStateURL) == initialState)
        try? FileManager.default.removeItem(at: readyURL)
        let stopped = try witnessProcess("witness-before", input: firstURL)
        defer { if stopped.isRunning { stopped.terminate(); stopped.waitUntilExit() } }
        let witnessDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), stopped.isRunning, Date() < witnessDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), stopped.isRunning else { throw Failure.invalidRecord }
        stopped.terminate()
        stopped.waitUntilExit()
        let client1 = try witnessProcess("witness-admit", input: firstURL)
        let client2 = try witnessProcess("witness-admit", input: rivalURL)
        client1.waitUntilExit()
        client2.waitUntilExit()
        guard (client1.terminationStatus == 0) != (client2.terminationStatus == 0) else { throw Failure.invalidRecord }
        let winningURL = client1.terminationStatus == 0 ? firstURL : rivalURL
        let losingURL = client1.terminationStatus == 0 ? rivalURL : firstURL
        let winnerRetry = try witnessProcess("witness-admit", input: winningURL)
        winnerRetry.waitUntilExit()
        #expect(winnerRetry.terminationStatus == 0)
        let loserRetry = try witnessProcess("witness-admit", input: losingURL)
        loserRetry.waitUntilExit()
        #expect(loserRetry.terminationStatus == 1)

        let afterRoot = root.appendingPathComponent("witness-after", isDirectory: true)
        try FileManager.default.createDirectory(at: afterRoot, withIntermediateDirectories: true)
        let afterInput = ExperimentalIdentityProcessFixture.Input(
            directory: afterRoot, identity: new, transition: try encoder.encode(transition),
            oldDigest: oldDigest, newDigest: newDigest, oldKey: oldAuthority.publicKeyRepresentation,
            newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
        let afterURL = root.appendingPathComponent("witness-after-input.json")
        try encoder.encode(afterInput).write(to: afterURL)
        let afterInitializer = try witnessProcess("witness-init", input: afterURL)
        afterInitializer.waitUntilExit()
        #expect(afterInitializer.terminationStatus == 0)
        try? FileManager.default.removeItem(at: readyURL)
        let stoppedAfter = try witnessProcess("witness-after", input: afterURL)
        defer { if stoppedAfter.isRunning { stoppedAfter.terminate(); stoppedAfter.waitUntilExit() } }
        let afterDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), stoppedAfter.isRunning, Date() < afterDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), stoppedAfter.isRunning else { throw Failure.invalidRecord }
        stoppedAfter.terminate()
        stoppedAfter.waitUntilExit()
        let afterRetry = try witnessProcess("witness-admit", input: afterURL)
        afterRetry.waitUntilExit()
        #expect(afterRetry.terminationStatus == 0)
        let afterRivalInput = ExperimentalIdentityProcessFixture.Input(
            directory: afterRoot, identity: new, transition: try encoder.encode(rivalTransition),
            oldDigest: oldDigest, newDigest: rivalTransition.claims.newDigest,
            oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
            networkID: network, environment: "test", generation: 0)
        let afterRivalURL = root.appendingPathComponent("witness-after-rival.json")
        try encoder.encode(afterRivalInput).write(to: afterRivalURL)
        let afterConflict = try witnessProcess("witness-admit", input: afterRivalURL)
        afterConflict.waitUntilExit()
        #expect(afterConflict.terminationStatus == 1)
        let pendingStateURL = afterRoot.appendingPathComponent("witness.json")
        let pendingBytes = try Data(contentsOf: pendingStateURL)
        let invalidFinalize = try witnessProcess("witness-finalize", input: afterRivalURL)
        invalidFinalize.waitUntilExit()
        #expect(invalidFinalize.terminationStatus == 1)
        #expect(try Data(contentsOf: pendingStateURL) == pendingBytes)
        let finalizer = try witnessProcess("witness-finalize", input: afterURL)
        finalizer.waitUntilExit()
        #expect(finalizer.terminationStatus == 0)
        let finalizationRetry = try witnessProcess("witness-finalize", input: afterURL)
        finalizationRetry.waitUntilExit()
        #expect(finalizationRetry.terminationStatus == 0)
        let oldTransitionRetry = try witnessProcess("witness-admit", input: afterURL)
        oldTransitionRetry.waitUntilExit()
        #expect(oldTransitionRetry.terminationStatus == 1)
        let nextTransition = try ExperimentalIdentityTransition.issue(authority: newAuthority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: newDigest,
            newDigest: Data(SHA256.hash(data: Data("next".utf8))), oldGeneration: 1, newGeneration: 2))
        let nextInput = ExperimentalIdentityProcessFixture.Input(
            directory: afterRoot, identity: new, transition: try encoder.encode(nextTransition),
            oldDigest: newDigest, newDigest: nextTransition.claims.newDigest,
            oldKey: newAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
            networkID: network, environment: "test", generation: 1)
        let nextURL = root.appendingPathComponent("witness-next.json")
        try encoder.encode(nextInput).write(to: nextURL)
        let nextClient = try witnessProcess("witness-admit", input: nextURL)
        nextClient.waitUntilExit()
        #expect(nextClient.terminationStatus == 0)

        let transactionRoot = root.appendingPathComponent("transaction", isDirectory: true)
        try FileManager.default.createDirectory(at: transactionRoot, withIntermediateDirectories: true)
        let transactionWitnessID = UUID()
        func transactionInput(_ challenge: UUID, _ candidate: ExperimentalIdentityTransition,
                              signer: CredentialAuthority? = nil, now: Int64 = 0, expires: Int64 = 1_000,
                              directory: URL? = nil, epoch: UUID? = nil) throws -> URL {
            let transitionEncoder = JSONEncoder()
            transitionEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let request = try ExperimentalWitnessRequest.issue(authority: signer ?? oldAuthority, claims: .init(
                version: 1, witnessID: transactionWitnessID, networkID: network, environment: "test",
                challenge: challenge, operationID: candidate.claims.operationID,
                transitionDigest: Data(SHA256.hash(data: try transitionEncoder.encode(candidate)))))
            let input = ExperimentalIdentityProcessFixture.Input(
                directory: directory ?? transactionRoot, identity: try encoder.encode(request),
                transition: try encoder.encode(candidate), oldDigest: oldDigest, newDigest: candidate.claims.newDigest,
                oldKey: oldAuthority.publicKeyRepresentation, newKey: newAuthority.publicKeyRepresentation,
                networkID: network, environment: "test", generation: 0,
                nowMilliseconds: now, expiresAtMilliseconds: expires, instanceEpoch: epoch)
            let url = root.appendingPathComponent("transaction-\(UUID().uuidString).json")
            try encoder.encode(input).write(to: url)
            return url
        }
        func runTransaction(_ mode: String, _ input: URL) throws -> Int32 {
            let process = try witnessProcess(mode, input: input)
            process.waitUntilExit()
            return process.terminationStatus
        }
        func terminateAt(_ mode: String, _ input: URL) throws {
            try? FileManager.default.removeItem(at: readyURL)
            let process = try witnessProcess(mode, input: input)
            defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
            let deadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: readyURL.path), process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard FileManager.default.fileExists(atPath: readyURL.path), process.isRunning else { throw Failure.invalidRecord }
            process.terminate()
            process.waitUntilExit()
        }
        let beforeInput = try transactionInput(UUID(), transition)
        #expect(try runTransaction("transaction-init", beforeInput) == 0)
        #expect(try runTransaction("transaction-issue", beforeInput) == 0)
        try terminateAt("transaction-before", beforeInput)
        #expect(try runTransaction("transaction-admit", beforeInput) == 0)
        #expect(try runTransaction("transaction-admit", beforeInput) == 1)
        let committedInput = try transactionInput(UUID(), transition)
        #expect(try runTransaction("transaction-issue", committedInput) == 0)
        try terminateAt("transaction-after", committedInput)
        #expect(try runTransaction("transaction-admit", committedInput) == 1)
        let retryInput = try transactionInput(UUID(), transition)
        #expect(try runTransaction("transaction-issue", retryInput) == 0)
        #expect(try runTransaction("transaction-admit", retryInput) == 0)
        let conflictChallenge = UUID()
        let conflictInput = try transactionInput(conflictChallenge, rivalTransition)
        let conflictRetry = try transactionInput(conflictChallenge, transition)
        #expect(try runTransaction("transaction-issue", conflictInput) == 0)
        #expect(try runTransaction("transaction-admit", conflictInput) == 1)
        #expect(try runTransaction("transaction-admit", conflictRetry) == 0)
        let forgedChallenge = UUID()
        let forgedRequest = try transactionInput(forgedChallenge, transition, signer: CredentialAuthority())
        let validRequest = try transactionInput(forgedChallenge, transition)
        #expect(try runTransaction("transaction-issue", validRequest) == 0)
        #expect(try runTransaction("transaction-admit", forgedRequest) == 1)
        #expect(try runTransaction("transaction-admit", validRequest) == 0)
        let forgedTransition = try ExperimentalIdentityTransition.issue(authority: CredentialAuthority(), claims: transition.claims)
        let transitionChallenge = UUID()
        let forgedTransitionInput = try transactionInput(transitionChallenge, forgedTransition)
        let validTransitionInput = try transactionInput(transitionChallenge, transition)
        #expect(try runTransaction("transaction-issue", validTransitionInput) == 0)
        #expect(try runTransaction("transaction-admit", forgedTransitionInput) == 1)
        #expect(try runTransaction("transaction-admit", validTransitionInput) == 0)
        let raceInput = try transactionInput(UUID(), transition)
        #expect(try runTransaction("transaction-issue", raceInput) == 0)
        let racer1 = try witnessProcess("transaction-admit", input: raceInput)
        let racer2 = try witnessProcess("transaction-admit", input: raceInput)
        racer1.waitUntilExit()
        racer2.waitUntilExit()
        #expect((racer1.terminationStatus == 0) != (racer2.terminationStatus == 0))

        let unobservedChallenge = UUID()
        let unobservedIssue = try transactionInput(unobservedChallenge, transition, now: 0, expires: 1_000)
        let unobservedEarlier = try transactionInput(unobservedChallenge, transition, now: 999, expires: 1_000)
        let unobservedAtExpiry = try transactionInput(unobservedChallenge, transition, now: 1_000, expires: 1_000)
        #expect(try runTransaction("transaction-issue", unobservedIssue) == 0)
        let expiryChallenge = UUID()
        let issueExpiry = try transactionInput(expiryChallenge, transition, now: 0, expires: 1_000)
        let atExpiry = try transactionInput(expiryChallenge, transition, now: 1_000, expires: 1_000)
        let beforeExpiry = try transactionInput(expiryChallenge, transition, now: 999, expires: 1_000)
        #expect(try runTransaction("transaction-issue", issueExpiry) == 0)
        #expect(try runTransaction("transaction-admit", atExpiry) == 1)
        // Once expiry has been observed, a fresh process cannot revive it
        // merely by supplying an earlier synthetic time.
        #expect(try runTransaction("transaction-admit", beforeExpiry) == 1)
        #expect(try runTransaction("transaction-admit", issueExpiry) == 1)
        // A committed later observation blocks clock rollback even for a
        // different challenge whose expiry has not yet been observed.
        #expect(try runTransaction("transaction-admit", unobservedEarlier) == 1)
        #expect(try runTransaction("transaction-admit", unobservedAtExpiry) == 1)
        let usableChallenge = UUID()
        let usableIssue = try transactionInput(usableChallenge, transition, now: 1_000, expires: 2_000)
        let usableBeforeExpiry = try transactionInput(usableChallenge, transition, now: 1_999, expires: 2_000)
        #expect(try runTransaction("transaction-issue", usableIssue) == 0)
        #expect(try runTransaction("transaction-admit", usableBeforeExpiry) == 0)
        #expect(try runTransaction("transaction-admit", usableIssue) == 1)

        // The enrollment writer holds the transaction while an admission
        // starts. The admission must verify against the committed new key.
        let contextRoot = root.appendingPathComponent("transaction-context", isDirectory: true)
        try FileManager.default.createDirectory(at: contextRoot, withIntermediateDirectories: true)
        let contextChallenge = UUID()
        func contextInput(_ signer: CredentialAuthority) throws -> URL {
            let candidate = try ExperimentalIdentityTransition.issue(authority: signer, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
            let requestEncoder = JSONEncoder()
            requestEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let request = try ExperimentalWitnessRequest.issue(authority: signer, claims: .init(
                version: 1, witnessID: transactionWitnessID, networkID: network, environment: "test",
                challenge: contextChallenge, operationID: candidate.claims.operationID,
                transitionDigest: Data(SHA256.hash(data: try requestEncoder.encode(candidate)))))
            let input = ExperimentalIdentityProcessFixture.Input(
                directory: contextRoot, identity: try encoder.encode(request), transition: try encoder.encode(candidate),
                oldDigest: oldDigest, newDigest: newDigest, oldKey: signer.publicKeyRepresentation,
                newKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test", generation: 0)
            let url = root.appendingPathComponent("context-\(UUID().uuidString).json")
            try encoder.encode(input).write(to: url)
            return url
        }
        let staleContext = try contextInput(oldAuthority)
        let newContext = try contextInput(newAuthority)
        #expect(try runTransaction("transaction-init", staleContext) == 0)
        #expect(try runTransaction("transaction-issue", staleContext) == 0)
        try? FileManager.default.removeItem(at: readyURL)
        let enrollmentWriter = try witnessProcess("transaction-replace-enrollment", input: newContext)
        defer { if enrollmentWriter.isRunning { enrollmentWriter.terminate(); enrollmentWriter.waitUntilExit() } }
        let contextDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: readyURL.path), enrollmentWriter.isRunning, Date() < contextDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard FileManager.default.fileExists(atPath: readyURL.path), enrollmentWriter.isRunning else { throw Failure.invalidRecord }
        let staleClient = try witnessProcess("transaction-admit", input: staleContext)
        enrollmentWriter.waitUntilExit()
        staleClient.waitUntilExit()
        #expect(enrollmentWriter.terminationStatus == 0)
        #expect(staleClient.terminationStatus == 1)
        #expect(try runTransaction("transaction-admit", newContext) == 0)

        let epochRoot = root.appendingPathComponent("transaction-epoch", isDirectory: true)
        try FileManager.default.createDirectory(at: epochRoot, withIntermediateDirectories: true)
        let firstEpoch = UUID()
        let secondEpoch = UUID()
        let firstChallenge = UUID()
        let firstEpochInput = try transactionInput(firstChallenge, transition, directory: epochRoot, epoch: firstEpoch)
        #expect(try runTransaction("transaction-init", firstEpochInput) == 0)
        #expect(try runTransaction("transaction-issue", firstEpochInput) == 0)
        #expect(try runTransaction("transaction-admit", firstEpochInput) == 0)
        let abandonedChallenge = UUID()
        let oldEpochInput = try transactionInput(abandonedChallenge, transition, directory: epochRoot, epoch: firstEpoch)
        let sameChallengeNewEpoch = try transactionInput(abandonedChallenge, transition, directory: epochRoot, epoch: secondEpoch)
        #expect(try runTransaction("transaction-issue", oldEpochInput) == 0)
        #expect(try runTransaction("transaction-restart", sameChallengeNewEpoch) == 0)
        #expect(try runTransaction("transaction-restart", sameChallengeNewEpoch) == 1)
        #expect(try runTransaction("transaction-restart", oldEpochInput) == 1)
        #expect(try runTransaction("transaction-admit", oldEpochInput) == 1)
        #expect(try runTransaction("transaction-admit", sameChallengeNewEpoch) == 1)
        let freshEpochInput = try transactionInput(UUID(), transition, directory: epochRoot, epoch: secondEpoch)
        #expect(try runTransaction("transaction-issue", freshEpochInput) == 0)
        #expect(try runTransaction("transaction-admit", freshEpochInput) == 0)
        #expect(try runTransaction("transaction-admit", freshEpochInput) == 1)
    }
    #endif

    @Test("Pending identity update resumes only with the expected replacement")
    func pendingIdentityUpdateRecoveryModel() throws {
        enum Failure: Error { case missingReplacement, unexpectedReplacement }
        enum Baseline { case current(Data), pending(old: Data, new: Data, transition: ExperimentalIdentityTransition), finalized(Data) }
        let oldAuthority = CredentialAuthority()
        let newAuthority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let old = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: oldAuthority, networkID: network, environment: "test"))
        let new = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: newAuthority, networkID: network, environment: "test"))
        let oldDigest = Data(SHA256.hash(data: old))
        let newDigest = Data(SHA256.hash(data: new))

        let claims = ExperimentalIdentityTransition.Claims(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1
        )
        let transition = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: claims)
        try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                              environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        let invalidClaims: [ExperimentalIdentityTransition.Claims] = [
            .init(version: 2, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1),
            .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 2),
            .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: Data([0]), oldGeneration: 0, newGeneration: 1),
            .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                  oldDigest: oldDigest, newDigest: oldDigest, oldGeneration: 0, newGeneration: 1)
        ]
        for invalid in invalidClaims {
            let signed = try ExperimentalIdentityTransition.issue(authority: oldAuthority, claims: invalid)
            #expect(throws: (any Error).self) {
                try signed.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 0)
            }
        }
        let altered = ExperimentalIdentityTransition(
            claims: .init(version: 1, operationID: claims.operationID, networkID: network, environment: "test",
                          oldDigest: oldDigest, newDigest: Data(repeating: 0, count: 32), oldGeneration: 0, newGeneration: 1),
            signature: transition.signature
        )
        #expect(throws: (any Error).self) {
            try altered.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                               environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 1)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: newAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: NetworkID(),
                                  environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "other", oldDigest: oldDigest, oldGeneration: 0)
        }
        #expect(throws: (any Error).self) {
            try transition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                  environment: "test", oldDigest: oldDigest, oldGeneration: .max)
        }
        let changedOperation = ExperimentalIdentityTransition(
            claims: .init(version: 1, operationID: UUID(), networkID: network, environment: "test",
                          oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1),
            signature: transition.signature
        )
        #expect(throws: (any Error).self) {
            try changedOperation.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                        environment: "test", oldDigest: oldDigest, oldGeneration: 0)
        }

        // This model assumes the pending baseline was independently authorized
        // and atomically stored; it does not implement either guarantee.
        func recover(_ baseline: Baseline, current: Data, staged: Data?) throws -> Data {
            switch baseline {
            case .current(let expected), .finalized(let expected):
                guard Data(SHA256.hash(data: current)) == expected else { throw Failure.unexpectedReplacement }
                return current
            case .pending(let expectedOld, let expectedNew, let pendingTransition):
                try pendingTransition.verify(expectedKey: oldAuthority.publicKeyRepresentation, networkID: network,
                                             environment: "test", oldDigest: expectedOld, oldGeneration: 0)
                guard pendingTransition.claims.newDigest == expectedNew else { throw Failure.unexpectedReplacement }
                let currentDigest = Data(SHA256.hash(data: current))
                if currentDigest == expectedNew { return current }
                guard currentDigest == expectedOld else { throw Failure.unexpectedReplacement }
                guard let staged else { throw Failure.missingReplacement }
                guard Data(SHA256.hash(data: staged)) == expectedNew else { throw Failure.unexpectedReplacement }
                return staged
            }
        }

        #expect(try recover(.current(oldDigest), current: old, staged: new) == old)
        #expect(try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: old, staged: new) == new)
        #expect(try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: new, staged: nil) == new)
        #expect(try recover(.finalized(newDigest), current: new, staged: nil) == new)
        #expect(throws: Failure.self) { try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: old, staged: nil) }
        #expect(throws: Failure.self) { try recover(.pending(old: oldDigest, new: newDigest, transition: transition), current: old, staged: old) }
        #expect(throws: (any Error).self) { try recover(.pending(old: oldDigest, new: newDigest, transition: altered), current: old, staged: new) }
        #expect(throws: Failure.self) { try recover(.finalized(newDigest), current: old, staged: nil) }
        let replacement = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: new)
        try replacement.verify(expectedKey: newAuthority.publicKeyRepresentation, networkID: network, environment: "test")
    }

    @Test("Witness challenge model rejects a forged request and challenge replay")
    func witnessChallengeModel() async throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let witnessID = UUID()
        let transition = try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: Data(SHA256.hash(data: Data("old".utf8))),
            newDigest: Data(SHA256.hash(data: Data("new".utf8))), oldGeneration: 0, newGeneration: 1))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = Data(SHA256.hash(data: try encoder.encode(transition)))
        let gate = ExperimentalWitnessChallengeGate(expectedKey: authority.publicKeyRepresentation,
            witnessID: witnessID, networkID: network, environment: "test",
            baselineDigest: transition.claims.oldDigest, baselineGeneration: 0)
        let challenge = await gate.issue()
        let claims = ExperimentalWitnessRequest.Claims(version: 1, witnessID: witnessID, networkID: network,
            environment: "test", challenge: challenge, operationID: transition.claims.operationID, transitionDigest: digest)
        let request = try ExperimentalWitnessRequest.issue(authority: authority, claims: claims)
        let forged = try ExperimentalWitnessRequest.issue(authority: CredentialAuthority(), claims: claims)
        await #expect(throws: (any Error).self) {
            try await gate.verifyAndAdmit(forged, transition: transition)
        }
        let wrongWitness = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: UUID(), networkID: network, environment: "test", challenge: challenge,
            operationID: transition.claims.operationID, transitionDigest: digest))
        await #expect(throws: (any Error).self) {
            try await gate.verifyAndAdmit(wrongWitness, transition: transition)
        }
        let badTransition = try ExperimentalIdentityTransition.issue(authority: CredentialAuthority(), claims: transition.claims)
        let badDigest = Data(SHA256.hash(data: try encoder.encode(badTransition)))
        let signedBadRequest = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: challenge,
            operationID: badTransition.claims.operationID, transitionDigest: badDigest))
        await #expect(throws: (any Error).self) {
            try await gate.verifyAndAdmit(signedBadRequest, transition: badTransition)
        }
        try await gate.verifyAndAdmit(request, transition: transition)
        await #expect(throws: ExperimentalWitnessChallengeGate.Failure.self) {
            try await gate.verifyAndAdmit(request, transition: transition)
        }
        let fresh = await gate.issue()
        let conflicting = try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test",
            oldDigest: transition.claims.oldDigest, newDigest: Data(SHA256.hash(data: Data("other".utf8))),
            oldGeneration: 0, newGeneration: 1))
        let conflictingRequest = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: fresh,
            operationID: conflicting.claims.operationID,
            transitionDigest: Data(SHA256.hash(data: try encoder.encode(conflicting)))))
        await #expect(throws: ExperimentalWitnessChallengeGate.Failure.self) {
            try await gate.verifyAndAdmit(conflictingRequest, transition: conflicting)
        }
        let retry = try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
            version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: fresh,
            operationID: transition.claims.operationID, transitionDigest: digest))
        try await gate.verifyAndAdmit(retry, transition: transition)
    }

    @Test("Authenticated witness admission serializes competing requests")
    func witnessChallengeConcurrency() async throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let witnessID = UUID()
        let oldDigest = Data(SHA256.hash(data: Data("old".utf8)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func transition(_ value: String) throws -> ExperimentalIdentityTransition {
            try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: Data(SHA256.hash(data: Data(value.utf8))), oldGeneration: 0, newGeneration: 1))
        }
        func request(_ transition: ExperimentalIdentityTransition, challenge: UUID) throws -> ExperimentalWitnessRequest {
            try ExperimentalWitnessRequest.issue(authority: authority, claims: .init(
                version: 1, witnessID: witnessID, networkID: network, environment: "test", challenge: challenge,
                operationID: transition.claims.operationID,
                transitionDigest: Data(SHA256.hash(data: try encoder.encode(transition)))))
        }
        let first = try transition("first")
        let second = try transition("second")
        let sharedGate = ExperimentalWitnessChallengeGate(expectedKey: authority.publicKeyRepresentation,
            witnessID: witnessID, networkID: network, environment: "test", baselineDigest: oldDigest, baselineGeneration: 0)
        let shared = await sharedGate.issue()
        let sameRequest = try request(first, challenge: shared)
        async let sameA: Void? = try? sharedGate.verifyAndAdmit(sameRequest, transition: first)
        async let sameB: Void? = try? sharedGate.verifyAndAdmit(sameRequest, transition: first)
        let sameResults = await (sameA, sameB)
        #expect((sameResults.0 == nil) != (sameResults.1 == nil))

        let competingGate = ExperimentalWitnessChallengeGate(expectedKey: authority.publicKeyRepresentation,
            witnessID: witnessID, networkID: network, environment: "test", baselineDigest: oldDigest, baselineGeneration: 0)
        let firstRequest = try await request(first, challenge: competingGate.issue())
        let secondRequest = try await request(second, challenge: competingGate.issue())
        async let firstResult: Void? = try? competingGate.verifyAndAdmit(firstRequest, transition: first)
        async let secondResult: Void? = try? competingGate.verifyAndAdmit(secondRequest, transition: second)
        let competingResults = await (firstResult, secondResult)
        #expect((competingResults.0 == nil) != (competingResults.1 == nil))
    }

    @Test("A modeled witness admits only one competing successor")
    func witnessCompetingSuccessorsModel() async throws {
        let authority = CredentialAuthority()
        let network = NetworkID()
        let oldDigest = Data(SHA256.hash(data: Data("old".utf8)))
        func transition(_ value: String) throws -> ExperimentalIdentityTransition {
            try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
                version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: oldDigest,
                newDigest: Data(SHA256.hash(data: Data(value.utf8))), oldGeneration: 0, newGeneration: 1))
        }
        let first = try transition("first")
        let second = try transition("second")
        let witness = ExperimentalIdentityWitness(expectedKey: authority.publicKeyRepresentation,
            networkID: network, environment: "test", oldDigest: oldDigest, generation: 0)
        async let firstResult: UUID? = try? witness.admit(first)
        async let secondResult: UUID? = try? witness.admit(second)
        let results = await (firstResult, secondResult)
        #expect((results.0 == nil) != (results.1 == nil))
        let winner = results.0 == nil ? second : first
        let loser = results.0 == nil ? first : second
        #expect(try await witness.admit(winner) == winner.claims.operationID)
        await #expect(throws: ExperimentalIdentityWitness.Failure.self) { try await witness.admit(loser) }
        let changedRetry = try ExperimentalIdentityTransition.issue(authority: authority, claims: .init(
            version: 1, operationID: winner.claims.operationID, networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: loser.claims.newDigest, oldGeneration: 0, newGeneration: 1))
        await #expect(throws: ExperimentalIdentityWitness.Failure.self) { try await witness.admit(changedRetry) }
    }

    @Test("Modeled witness finalization advances the authority baseline")
    func witnessFinalizationModel() async throws {
        let old = CredentialAuthority()
        let replacement = CredentialAuthority()
        let network = NetworkID()
        let oldDigest = Data(SHA256.hash(data: Data("old".utf8)))
        let identity = try JSONEncoder().encode(ExperimentalAuthorityIdentity.issue(
            authority: replacement, networkID: network, environment: "test"))
        let newDigest = Data(SHA256.hash(data: identity))
        let operation = UUID()
        let transition = try ExperimentalIdentityTransition.issue(authority: old, claims: .init(
            version: 1, operationID: operation, networkID: network, environment: "test",
            oldDigest: oldDigest, newDigest: newDigest, oldGeneration: 0, newGeneration: 1))
        let witness = ExperimentalIdentityWitness(expectedKey: old.publicKeyRepresentation,
            networkID: network, environment: "test", oldDigest: oldDigest, generation: 0)
        _ = try await witness.admit(transition)
        await #expect(throws: ExperimentalIdentityWitness.Failure.self) {
            try await witness.finalize(operationID: UUID(), identity: identity, newKey: replacement.publicKeyRepresentation)
        }
        try await witness.finalize(operationID: operation, identity: identity, newKey: replacement.publicKeyRepresentation)
        try await witness.finalize(operationID: operation, identity: identity, newKey: replacement.publicKeyRepresentation)
        await #expect(throws: (any Error).self) { _ = try await witness.admit(transition) }
        let next = try ExperimentalIdentityTransition.issue(authority: replacement, claims: .init(
            version: 1, operationID: UUID(), networkID: network, environment: "test", oldDigest: newDigest,
            newDigest: Data(SHA256.hash(data: Data("next".utf8))), oldGeneration: 1, newGeneration: 2))
        #expect(try await witness.admit(next) == next.claims.operationID)
    }

    @Test("Baseline enrollment requires an explicit new authority and independent witness")
    func baselineEnrollmentLifecycleModel() throws {
        enum Failure: Error { case missingBaseline, mismatch, notNew }
        struct Baseline: Equatable { let digest: Data; let generation: UInt64 }
        let authority = CredentialAuthority()
        let network = NetworkID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let first = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test"))
        let replacement = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: CredentialAuthority(), networkID: network, environment: "test"))
        let initial = Baseline(digest: Data(SHA256.hash(data: first)), generation: 0)
        let latest = Baseline(digest: Data(SHA256.hash(data: replacement)), generation: 1)

        // The witness is supplied by the fixture; this does not implement a
        // durable, authenticated, independently administered witness.
        func admit(record: Data, local: Baseline?, witness: Baseline?, explicitlyNew: Bool) throws -> Baseline {
            guard let local else {
                guard explicitlyNew, witness == nil else { throw Failure.missingBaseline }
                return Baseline(digest: Data(SHA256.hash(data: record)), generation: 0)
            }
            guard !explicitlyNew else { throw Failure.notNew }
            guard let witness else { throw Failure.missingBaseline }
            guard local == witness, Data(SHA256.hash(data: record)) == local.digest else { throw Failure.mismatch }
            return local
        }

        #expect(try admit(record: first, local: nil, witness: nil, explicitlyNew: true) == initial)
        #expect(throws: Failure.self) { try admit(record: first, local: nil, witness: nil, explicitlyNew: false) }
        #expect(throws: Failure.self) { try admit(record: first, local: nil, witness: latest, explicitlyNew: true) }
        #expect(throws: Failure.self) { try admit(record: first, local: initial, witness: initial, explicitlyNew: true) }
        #expect(try admit(record: replacement, local: latest, witness: latest, explicitlyNew: false) == latest)
        #expect(throws: Failure.self) { try admit(record: first, local: initial, witness: latest, explicitlyNew: false) }
        // If all independent evidence rolls back together, freshness is unknowable.
        #expect(try admit(record: first, local: initial, witness: initial, explicitlyNew: false) == initial)
    }

    @Test("Identity baseline gates disposable ledger restart")
    func identityBaselineGatesRestart() async throws {
        enum FixtureError: Error { case missingBaseline, changedRecord }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let location = AuthorityOwnershipLocation(authoritiesRoot: root, profileID: NetworkProfileID())
        try FileManager.default.createDirectory(at: location.bundleURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = CredentialAuthority()
        let network = NetworkID()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let recordURL = location.bundleURL.appendingPathComponent("identity.json")
        let ledgerURL = location.bundleURL.appendingPathComponent(NetworkBootstrap.trustLedgerFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let earlier = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test"))
        let current = try encoder.encode(ExperimentalAuthorityIdentity.issue(authority: authority, networkID: network, environment: "test"))
        let baseline = Data(SHA256.hash(data: current))
        try current.write(to: recordURL)

        func open(baseline: Data?) async throws {
            guard let baseline else { throw FixtureError.missingBaseline }
            let bytes = try Data(contentsOf: recordURL)
            guard Data(SHA256.hash(data: bytes)) == baseline else { throw FixtureError.changedRecord }
            let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: bytes)
            try identity.verify(expectedKey: authority.publicKeyRepresentation, networkID: network, environment: "test")
            _ = try await AuthorityTrustStateCoordinator.open(
                authority: authority, networkID: network, environment: "test", ledgerURL: ledgerURL, now: now
            )
        }

        try await open(baseline: baseline)
        let ledger = try Data(contentsOf: ledgerURL)
        try await open(baseline: baseline)
        await #expect(throws: FixtureError.self) { try await open(baseline: nil) }
        try FileManager.default.removeItem(at: recordURL)
        await #expect(throws: (any Error).self) { try await open(baseline: baseline) }
        try Data("tampered".utf8).write(to: recordURL)
        await #expect(throws: FixtureError.self) { try await open(baseline: baseline) }
        #expect(earlier != current)
        try earlier.write(to: recordURL)
        await #expect(throws: FixtureError.self) { try await open(baseline: baseline) }
        #expect(try Data(contentsOf: ledgerURL) == ledger)
        // A baseline rolled back with the record cannot establish freshness.
        try await open(baseline: Data(SHA256.hash(data: earlier)))
        #expect(try Data(contentsOf: ledgerURL) == ledger)
    }

}
