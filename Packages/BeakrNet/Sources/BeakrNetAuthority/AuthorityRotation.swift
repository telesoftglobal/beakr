import CryptoKit
import Foundation
import BeakrNetCore
import SQLite3

/// Unintegrated experiment; callers must independently trust the expected key,
/// network and environment. A signature alone does not establish freshness.
struct ExperimentalAuthorityIdentity: Codable, Sendable {
    struct Claims: Codable, Sendable {
        let version: Int
        let networkID: NetworkID
        let environment: String
        let publicKey: Data
    }
    let claims: Claims
    let signature: Data

    static func issue(authority: CredentialAuthority, networkID: NetworkID, environment: String) throws -> Self {
        guard !environment.isEmpty else { throw Failure.invalid }
        let claims = Claims(version: 1, networkID: networkID, environment: environment,
                            publicKey: authority.publicKeyRepresentation)
        let key = try P256.Signing.PrivateKey(rawRepresentation: authority.privateKeyRepresentation)
        return Self(claims: claims, signature: try key.signature(for: transcript(claims)).derRepresentation)
    }

    func verify(expectedKey: Data, networkID: NetworkID, environment: String) throws {
        guard claims.version == 1, !environment.isEmpty, claims.networkID == networkID,
              claims.environment == environment, claims.publicKey == expectedKey,
              let key = try? P256.Signing.PublicKey(x963Representation: expectedKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(signature, for: try Self.transcript(claims)) else { throw Failure.invalid }
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data("beakr.experimental.authority-identity.v1\n".utf8) + (try encoder.encode(claims))
    }

    enum Failure: Error { case invalid }
}

/// Prototype only: authorization policy and durable baseline storage are separate.
struct ExperimentalIdentityTransition: Codable, Sendable {
    struct Claims: Codable, Sendable {
        let version: Int
        let operationID: UUID
        let networkID: NetworkID
        let environment: String
        let oldDigest: Data
        let newDigest: Data
        let oldGeneration: UInt64
        let newGeneration: UInt64
    }
    let claims: Claims
    let signature: Data

    static func issue(authority: CredentialAuthority, claims: Claims) throws -> Self {
        let key = try P256.Signing.PrivateKey(rawRepresentation: authority.privateKeyRepresentation)
        return Self(claims: claims, signature: try key.signature(for: transcript(claims)).derRepresentation)
    }

    func verify(expectedKey: Data, networkID: NetworkID, environment: String,
                oldDigest: Data, oldGeneration: UInt64) throws {
        let (next, overflow) = oldGeneration.addingReportingOverflow(1)
        guard !overflow, claims.version == 1, !environment.isEmpty,
              claims.networkID == networkID, claims.environment == environment,
              oldDigest.count == 32, claims.oldDigest == oldDigest,
              claims.newDigest.count == 32, claims.newDigest != oldDigest,
              claims.oldGeneration == oldGeneration, claims.newGeneration == next,
              let key = try? P256.Signing.PublicKey(x963Representation: expectedKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(signature, for: try Self.transcript(claims)) else {
            throw ExperimentalAuthorityIdentity.Failure.invalid
        }
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data("beakr.experimental.identity-transition.v1\n".utf8) + (try encoder.encode(claims))
    }
}

/// In-process model only. It is not a durable or independently trusted witness.
actor ExperimentalIdentityWitness {
    enum Failure: Error { case conflict }
    private var expectedKey: Data
    private let networkID: NetworkID
    private let environment: String
    private var oldDigest: Data
    private var generation: UInt64
    private var pending: (operationID: UUID, newDigest: Data)?
    private var lastFinalized: (operationID: UUID, digest: Data, key: Data)?

    init(expectedKey: Data, networkID: NetworkID, environment: String, oldDigest: Data, generation: UInt64) {
        self.expectedKey = expectedKey; self.networkID = networkID; self.environment = environment
        self.oldDigest = oldDigest; self.generation = generation
    }

    func admit(_ transition: ExperimentalIdentityTransition) throws -> UUID {
        try transition.verify(expectedKey: expectedKey, networkID: networkID, environment: environment,
                              oldDigest: oldDigest, oldGeneration: generation)
        let operation = transition.claims.operationID
        let digest = transition.claims.newDigest
        if let pending {
            guard pending.operationID == operation, pending.newDigest == digest else { throw Failure.conflict }
        } else {
            pending = (operation, digest)
        }
        return operation
    }

    func finalize(operationID: UUID, identity: Data, newKey: Data) throws {
        if pending == nil, let lastFinalized,
           lastFinalized.operationID == operationID, lastFinalized.key == newKey,
           Data(SHA256.hash(data: identity)) == lastFinalized.digest { return }
        guard let pending, pending.operationID == operationID,
              Data(SHA256.hash(data: identity)) == pending.newDigest else { throw Failure.conflict }
        let record = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: identity)
        try record.verify(expectedKey: newKey, networkID: networkID, environment: environment)
        let (nextGeneration, overflow) = generation.addingReportingOverflow(1)
        guard !overflow else { throw Failure.conflict }
        oldDigest = pending.newDigest
        expectedKey = newKey
        generation = nextGeneration
        lastFinalized = (operationID, pending.newDigest, newKey)
        self.pending = nil
    }
}

/// In-memory authentication experiment; challenges do not survive restart.
struct ExperimentalWitnessRequest: Codable, Sendable {
    struct Claims: Codable, Sendable {
        let version: Int
        let witnessID: UUID
        let networkID: NetworkID
        let environment: String
        let challenge: UUID
        let operationID: UUID
        let transitionDigest: Data
    }
    let claims: Claims
    let signature: Data

    static func issue(authority: CredentialAuthority, claims: Claims) throws -> Self {
        let key = try P256.Signing.PrivateKey(rawRepresentation: authority.privateKeyRepresentation)
        return Self(claims: claims, signature: try key.signature(for: transcript(claims)).derRepresentation)
    }

    func verify(expectedKey: Data, witnessID: UUID, networkID: NetworkID, environment: String,
                transition: ExperimentalIdentityTransition) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = Data(SHA256.hash(data: try encoder.encode(transition)))
        guard claims.version == 1, claims.witnessID == witnessID, claims.networkID == networkID,
              claims.environment == environment, claims.operationID == transition.claims.operationID,
              claims.transitionDigest == digest,
              let key = try? P256.Signing.PublicKey(x963Representation: expectedKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(signature, for: try Self.transcript(claims)) else {
            throw ExperimentalAuthorityIdentity.Failure.invalid
        }
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data("beakr.experimental.witness-request.v1\n".utf8) + (try encoder.encode(claims))
    }
}

actor ExperimentalWitnessChallengeGate {
    enum Failure: Error { case unknownChallenge, conflict }
    private var issued = Set<UUID>()
    private let expectedKey: Data
    private let witnessID: UUID
    private let networkID: NetworkID
    private let environment: String
    private let baselineDigest: Data
    private let baselineGeneration: UInt64
    private var pending: (operationID: UUID, digest: Data)?
    init(expectedKey: Data, witnessID: UUID, networkID: NetworkID, environment: String,
         baselineDigest: Data, baselineGeneration: UInt64) {
        self.expectedKey = expectedKey; self.witnessID = witnessID
        self.networkID = networkID; self.environment = environment
        self.baselineDigest = baselineDigest; self.baselineGeneration = baselineGeneration
    }
    func issue() -> UUID {
        let challenge = UUID()
        issued.insert(challenge)
        return challenge
    }
    func verifyAndAdmit(_ request: ExperimentalWitnessRequest, transition: ExperimentalIdentityTransition) throws {
        guard issued.contains(request.claims.challenge) else { throw Failure.unknownChallenge }
        try request.verify(expectedKey: expectedKey, witnessID: witnessID, networkID: networkID,
                           environment: environment, transition: transition)
        try transition.verify(expectedKey: expectedKey, networkID: networkID, environment: environment,
                              oldDigest: baselineDigest, oldGeneration: baselineGeneration)
        if let pending {
            guard pending.operationID == transition.claims.operationID,
                  pending.digest == transition.claims.newDigest else { throw Failure.conflict }
        } else {
            pending = (transition.claims.operationID, transition.claims.newDigest)
        }
        issued.remove(request.claims.challenge)
    }
}

/// File experiment only. The caller supplies a trusted baseline and must
/// coordinate access and provide any required durability guarantees.
enum ExperimentalIdentityFiles {
    enum Baseline { case current(Data), pending(old: Data, new: Data), finalized(Data) }
    enum Failure: Error { case invalidRecord }

    static func stage(identity: Data, transition: ExperimentalIdentityTransition, directory: URL,
                      afterIdentity: () throws -> Void = {}) throws {
        try identity.write(to: directory.appendingPathComponent("identity.pending"), options: .atomic)
        try afterIdentity()
        try JSONEncoder().encode(transition).write(to: directory.appendingPathComponent("transition.json"), options: .atomic)
    }

    static func recover(directory: URL, baseline: Baseline, oldKey: Data, newKey: Data,
                        networkID: NetworkID, environment: String, generation: UInt64) throws -> Data {
        let currentURL = directory.appendingPathComponent("identity.json")
        let current = try Data(contentsOf: currentURL)
        let digest = Data(SHA256.hash(data: current))
        switch baseline {
        case .current(let expected):
            guard digest == expected else { throw Failure.invalidRecord }
            let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: current)
            try identity.verify(expectedKey: oldKey, networkID: networkID, environment: environment)
            return current
        case .finalized(let expected):
            guard digest == expected else { throw Failure.invalidRecord }
            let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: current)
            try identity.verify(expectedKey: newKey, networkID: networkID, environment: environment)
            return current
        case .pending(let old, let new):
            let bytes = try Data(contentsOf: directory.appendingPathComponent("transition.json"))
            let transition = try JSONDecoder().decode(ExperimentalIdentityTransition.self, from: bytes)
            try transition.verify(expectedKey: oldKey, networkID: networkID, environment: environment,
                                  oldDigest: old, oldGeneration: generation)
            guard transition.claims.newDigest == new else { throw Failure.invalidRecord }
            if digest == new {
                let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: current)
                try identity.verify(expectedKey: newKey, networkID: networkID, environment: environment)
                return current
            }
            guard digest == old else { throw Failure.invalidRecord }
            let currentIdentity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: current)
            try currentIdentity.verify(expectedKey: oldKey, networkID: networkID, environment: environment)
            let staged = try Data(contentsOf: directory.appendingPathComponent("identity.pending"))
            guard Data(SHA256.hash(data: staged)) == new else { throw Failure.invalidRecord }
            let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: staged)
            try identity.verify(expectedKey: newKey, networkID: networkID, environment: environment)
            try staged.write(to: currentURL, options: .atomic)
            return staged
        }
    }
}

/// Package-only bridge for the disposable subprocess fixture.
package enum ExperimentalIdentityProcessFixture {
    package struct Input: Codable {
        package let directory: URL
        package let identity: Data
        package let transition: Data
        package let oldDigest: Data
        package let newDigest: Data
        package let oldKey: Data
        package let newKey: Data
        package let networkID: NetworkID
        package let environment: String
        package let generation: UInt64
        package let nowMilliseconds: Int64
        package let expiresAtMilliseconds: Int64
        package let instanceEpoch: UUID?

        package init(directory: URL, identity: Data, transition: Data, oldDigest: Data, newDigest: Data,
                     oldKey: Data, newKey: Data, networkID: NetworkID, environment: String, generation: UInt64,
                     nowMilliseconds: Int64 = 0, expiresAtMilliseconds: Int64 = 1_000, instanceEpoch: UUID? = nil) {
            self.directory = directory; self.identity = identity; self.transition = transition
            self.oldDigest = oldDigest; self.newDigest = newDigest; self.oldKey = oldKey; self.newKey = newKey
            self.networkID = networkID; self.environment = environment; self.generation = generation
            self.nowMilliseconds = nowMilliseconds; self.expiresAtMilliseconds = expiresAtMilliseconds
            self.instanceEpoch = instanceEpoch
        }
    }

    package static func stage(_ input: Input, afterIdentity: () throws -> Void) throws {
        let transition = try JSONDecoder().decode(ExperimentalIdentityTransition.self, from: input.transition)
        try ExperimentalIdentityFiles.stage(identity: input.identity, transition: transition,
                                            directory: input.directory, afterIdentity: afterIdentity)
    }

    package static func recover(_ input: Input) throws -> Data {
        try ExperimentalIdentityFiles.recover(directory: input.directory,
            baseline: .pending(old: input.oldDigest, new: input.newDigest), oldKey: input.oldKey,
            newKey: input.newKey, networkID: input.networkID, environment: input.environment, generation: input.generation)
    }

    private struct WitnessState: Codable {
        var oldDigest: Data
        var generation: UInt64
        var authorityKey: Data
        let networkID: NetworkID
        let environment: String
        var operationID: UUID?
        var successorDigest: Data?
        var lastOperationID: UUID?
        var lastDigest: Data?
        var lastKey: Data?
    }

    private struct TransactionEnrollment: Codable {
        let witnessID: UUID
        let networkID: NetworkID
        let environment: String
        let authorityKey: Data
        let baselineDigest: Data
        let baselineGeneration: UInt64
    }

    /// Disposable local model; the caller creates an empty, private directory.
    package static func initializeWitness(_ input: Input) throws {
        let state = WitnessState(oldDigest: input.oldDigest, generation: input.generation,
                                 authorityKey: input.oldKey, networkID: input.networkID, environment: input.environment)
        try JSONEncoder().encode(state).write(to: input.directory.appendingPathComponent("witness.json"),
                                              options: .withoutOverwriting)
    }

    package static func admitWitness(_ input: Input, beforeWrite: () throws -> Void = {},
                                     afterWrite: () throws -> Void = {}) throws {
        let lease = try AuthorityLedgerLease(lockURL: input.directory.appendingPathComponent("witness.lock"))
        defer { withExtendedLifetime(lease) {} }
        let stateURL = input.directory.appendingPathComponent("witness.json")
        var state = try JSONDecoder().decode(WitnessState.self, from: Data(contentsOf: stateURL))
        let transition = try JSONDecoder().decode(ExperimentalIdentityTransition.self, from: input.transition)
        try transition.verify(expectedKey: state.authorityKey, networkID: state.networkID, environment: state.environment,
                              oldDigest: state.oldDigest, oldGeneration: state.generation)
        if let operation = state.operationID {
            guard operation == transition.claims.operationID, state.successorDigest == transition.claims.newDigest else {
                throw ExperimentalIdentityWitness.Failure.conflict
            }
            return
        }
        guard state.successorDigest == nil else { throw ExperimentalIdentityWitness.Failure.conflict }
        state.operationID = transition.claims.operationID
        state.successorDigest = transition.claims.newDigest
        try beforeWrite()
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        try afterWrite()
    }

    package static func finalizeWitness(_ input: Input) throws {
        let lease = try AuthorityLedgerLease(lockURL: input.directory.appendingPathComponent("witness.lock"))
        defer { withExtendedLifetime(lease) {} }
        let stateURL = input.directory.appendingPathComponent("witness.json")
        var state = try JSONDecoder().decode(WitnessState.self, from: Data(contentsOf: stateURL))
        let transition = try JSONDecoder().decode(ExperimentalIdentityTransition.self, from: input.transition)
        let operation = transition.claims.operationID
        let digest = Data(SHA256.hash(data: input.identity))
        if state.operationID == nil, state.lastOperationID == operation,
           state.lastDigest == digest, state.lastKey == input.newKey { return }
        guard state.operationID == operation, state.successorDigest == digest else {
            throw ExperimentalIdentityWitness.Failure.conflict
        }
        let identity = try JSONDecoder().decode(ExperimentalAuthorityIdentity.self, from: input.identity)
        try identity.verify(expectedKey: input.newKey, networkID: state.networkID, environment: state.environment)
        let (next, overflow) = state.generation.addingReportingOverflow(1)
        guard !overflow else { throw ExperimentalIdentityWitness.Failure.conflict }
        state.oldDigest = digest
        state.generation = next
        state.authorityKey = input.newKey
        state.operationID = nil
        state.successorDigest = nil
        state.lastOperationID = operation
        state.lastDigest = digest
        state.lastKey = input.newKey
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
    }

    /// Disposable transaction experiment, not an authenticated witness store.
    package static func challengeTransaction(_ input: Input, mode: String,
                                             beforeCommit: () throws -> Void = {},
                                             afterCommit: () throws -> Void = {}) throws {
        enum Failure: Error { case database, invalidInput, conflict, expired }
        let request = try JSONDecoder().decode(ExperimentalWitnessRequest.self, from: input.identity)
        let challenge = request.claims.challenge
        let transition = try JSONDecoder().decode(ExperimentalIdentityTransition.self, from: input.transition)
        var database: OpaquePointer?
        guard sqlite3_open(input.directory.appendingPathComponent("challenge-fixture.sqlite").path, &database) == SQLITE_OK,
              let database else { if let database { sqlite3_close(database) }; throw Failure.database }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5_000)
        func execute(_ sql: String) throws {
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
        }
        func scalar(_ sql: String) throws -> Int64 {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Failure.database }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Failure.database }
            return sqlite3_column_int64(statement, 0)
        }
        func textValue(_ sql: String) throws -> String {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Failure.database }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw Failure.database }
            return String(cString: value)
        }
        // UUIDs and hex digests are canonical alphabets, not arbitrary SQL input.
        let challengeID = challenge.uuidString.lowercased()
        let epoch = input.instanceEpoch?.uuidString.lowercased() ?? "fixture-default"
        let operation = transition.claims.operationID.uuidString.lowercased()
        let digest = transition.claims.newDigest.map { String(format: "%02x", $0) }.joined()
        if mode == "init" {
            let enrollment = TransactionEnrollment(witnessID: request.claims.witnessID, networkID: input.networkID,
                environment: input.environment, authorityKey: input.oldKey,
                baselineDigest: input.oldDigest, baselineGeneration: input.generation)
            let encoded = try JSONEncoder().encode(enrollment).base64EncodedString()
            try execute("CREATE TABLE enrollment (value TEXT NOT NULL); CREATE TABLE challenges (id TEXT PRIMARY KEY, used INTEGER NOT NULL, expires INTEGER NOT NULL, epoch TEXT NOT NULL); CREATE TABLE pending (singleton INTEGER PRIMARY KEY CHECK(singleton=1), operation TEXT NOT NULL, digest TEXT NOT NULL); CREATE TABLE clock (singleton INTEGER PRIMARY KEY CHECK(singleton=1), observed INTEGER NOT NULL); CREATE TABLE instance (singleton INTEGER PRIMARY KEY CHECK(singleton=1), epoch TEXT NOT NULL); CREATE TABLE epoch_history (epoch TEXT PRIMARY KEY); INSERT INTO enrollment VALUES ('\(encoded)'); INSERT INTO clock VALUES (1, \(input.nowMilliseconds)); INSERT INTO instance VALUES (1, '\(epoch)'); INSERT INTO epoch_history VALUES ('\(epoch)')")
            return
        }
        if mode == "restart" {
            guard input.instanceEpoch != nil else { throw Failure.invalidInput }
            try execute("BEGIN IMMEDIATE")
            var restarted = false
            defer { if !restarted { _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil) } }
            guard try textValue("SELECT epoch FROM instance WHERE singleton=1") != epoch else { throw Failure.conflict }
            try execute("INSERT INTO epoch_history VALUES ('\(epoch)')")
            try execute("UPDATE instance SET epoch='\(epoch)' WHERE singleton=1")
            try execute("COMMIT")
            restarted = true
            return
        }
        if mode == "issue" {
            guard input.expiresAtMilliseconds > input.nowMilliseconds else { throw Failure.invalidInput }
            try execute("BEGIN IMMEDIATE")
            var issued = false
            defer { if !issued { _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil) } }
            guard try textValue("SELECT epoch FROM instance WHERE singleton=1") == epoch else { throw Failure.conflict }
            guard input.nowMilliseconds >= (try scalar("SELECT observed FROM clock WHERE singleton=1")) else { throw Failure.conflict }
            try execute("UPDATE clock SET observed=\(input.nowMilliseconds) WHERE singleton=1")
            try execute("INSERT INTO challenges VALUES ('\(challengeID)', 0, \(input.expiresAtMilliseconds), '\(epoch)')")
            try execute("COMMIT")
            issued = true
            return
        }
        guard mode == "admit" || mode == "replace-enrollment" else { throw Failure.invalidInput }
        try execute("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil) } }
        if mode == "replace-enrollment" {
            // Test-only mutation to exercise concurrent enrollment changes.
            let enrollment = TransactionEnrollment(witnessID: request.claims.witnessID, networkID: input.networkID,
                environment: input.environment, authorityKey: input.oldKey,
                baselineDigest: input.oldDigest, baselineGeneration: input.generation)
            let encoded = try JSONEncoder().encode(enrollment).base64EncodedString()
            try execute("UPDATE enrollment SET value='\(encoded)'")
            try beforeCommit()
            try execute("COMMIT")
            committed = true
            try afterCommit()
            return
        }
        guard let enrollmentData = Data(base64Encoded: try textValue("SELECT value FROM enrollment LIMIT 1")) else { throw Failure.invalidInput }
        guard try textValue("SELECT epoch FROM instance WHERE singleton=1") == epoch else { throw Failure.conflict }
        let enrollment = try JSONDecoder().decode(TransactionEnrollment.self, from: enrollmentData)
        try request.verify(expectedKey: enrollment.authorityKey, witnessID: enrollment.witnessID,
                           networkID: enrollment.networkID, environment: enrollment.environment, transition: transition)
        try transition.verify(expectedKey: enrollment.authorityKey, networkID: enrollment.networkID,
                              environment: enrollment.environment, oldDigest: enrollment.baselineDigest,
                              oldGeneration: enrollment.baselineGeneration)
        guard input.nowMilliseconds >= (try scalar("SELECT observed FROM clock WHERE singleton=1")) else { throw Failure.conflict }
        try execute("UPDATE clock SET observed=\(input.nowMilliseconds) WHERE singleton=1")
        try execute("UPDATE challenges SET used=2 WHERE id='\(challengeID)' AND epoch='\(epoch)' AND used=0 AND expires <= \(input.nowMilliseconds)")
        if sqlite3_changes(database) == 1 {
            try execute("COMMIT")
            committed = true
            throw Failure.expired
        }
        try execute("UPDATE challenges SET used=1 WHERE id='\(challengeID)' AND epoch='\(epoch)' AND used=0 AND expires > \(input.nowMilliseconds)")
        guard sqlite3_changes(database) == 1 else { throw Failure.conflict }
        let count = try scalar("SELECT COUNT(*) FROM pending")
        if count == 0 {
            try execute("INSERT INTO pending VALUES (1, '\(operation)', '\(digest)')")
        } else {
            guard try scalar("SELECT COUNT(*) FROM pending WHERE operation='\(operation)' AND digest='\(digest)'") == 1 else { throw Failure.conflict }
        }
        try beforeCommit()
        try execute("COMMIT")
        committed = true
        try afterCommit()
    }
}

public struct AuthorityRotationStatement: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let generation: UInt64
    public let environment: String
    public let previousAuthorityID: AuthorityID
    public let nextAuthorityID: AuthorityID
    public let nextAuthorityPublicKey: Data
    public let issuedAtMilliseconds: Int64
    public let overlapEndsAtMilliseconds: Int64
    public let previousAuthoritySignature: Data

    public init(
        version: Int = Self.currentVersion,
        generation: UInt64,
        environment: String,
        previousAuthorityID: AuthorityID,
        nextAuthorityID: AuthorityID,
        nextAuthorityPublicKey: Data,
        issuedAtMilliseconds: Int64,
        overlapEndsAtMilliseconds: Int64,
        previousAuthoritySignature: Data
    ) {
        self.version = version
        self.generation = generation
        self.environment = environment
        self.previousAuthorityID = previousAuthorityID
        self.nextAuthorityID = nextAuthorityID
        self.nextAuthorityPublicKey = nextAuthorityPublicKey
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.overlapEndsAtMilliseconds = overlapEndsAtMilliseconds
        self.previousAuthoritySignature = previousAuthoritySignature
    }
}

public extension CredentialAuthority {
    func issueRotationStatement(
        nextAuthorityPublicKey: Data,
        generation: UInt64,
        environment: String,
        overlapDuration: TimeInterval,
        now: Date = Date()
    ) throws -> AuthorityRotationStatement {
        guard generation > 0,
              !environment.isEmpty,
              overlapDuration > 0,
              overlapDuration <= AuthorityRotationVerifier.maximumOverlapDuration,
              (try? P256.Signing.PublicKey(x963Representation: nextAuthorityPublicKey)) != nil else {
            throw AuthorityRotationError.invalidStatement
        }
        let issuedAt = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
        let overlapEnds = Int64(
            ((now.timeIntervalSince1970 + overlapDuration) * 1_000).rounded(.down)
        )
        let unsigned = AuthorityRotationStatement(
            generation: generation,
            environment: environment,
            previousAuthorityID: authorityID,
            nextAuthorityID: CredentialVerifier.authorityID(for: nextAuthorityPublicKey),
            nextAuthorityPublicKey: nextAuthorityPublicKey,
            issuedAtMilliseconds: issuedAt,
            overlapEndsAtMilliseconds: overlapEnds,
            previousAuthoritySignature: Data()
        )
        let key = try P256.Signing.PrivateKey(rawRepresentation: privateKeyRepresentation)
        return AuthorityRotationStatement(
            generation: unsigned.generation,
            environment: unsigned.environment,
            previousAuthorityID: unsigned.previousAuthorityID,
            nextAuthorityID: unsigned.nextAuthorityID,
            nextAuthorityPublicKey: unsigned.nextAuthorityPublicKey,
            issuedAtMilliseconds: unsigned.issuedAtMilliseconds,
            overlapEndsAtMilliseconds: unsigned.overlapEndsAtMilliseconds,
            previousAuthoritySignature: try key.signature(
                for: AuthorityRotationTranscript.data(for: unsigned)
            ).derRepresentation
        )
    }
}

public enum AuthorityRotationVerifier {
    public static let maximumOverlapDuration: TimeInterval = 90 * 24 * 60 * 60

    public static func verify(
        _ statement: AuthorityRotationStatement,
        trustedPreviousAuthorityPublicKey: Data,
        environment: String,
        now: Date = Date(),
        allowedClockSkew: TimeInterval = 60
    ) throws {
        guard statement.version == AuthorityRotationStatement.currentVersion else {
            throw AuthorityRotationError.unsupportedVersion
        }
        guard statement.environment == environment else {
            throw AuthorityRotationError.wrongEnvironment
        }
        guard statement.previousAuthorityID == CredentialVerifier.authorityID(
            for: trustedPreviousAuthorityPublicKey
        ) else {
            throw AuthorityRotationError.wrongPreviousAuthority
        }
        guard statement.nextAuthorityID == CredentialVerifier.authorityID(
            for: statement.nextAuthorityPublicKey
        ),
              statement.nextAuthorityID != statement.previousAuthorityID,
              (try? P256.Signing.PublicKey(
                x963Representation: statement.nextAuthorityPublicKey
              )) != nil else {
            throw AuthorityRotationError.invalidNextAuthority
        }
        let (overlap, overflow) = statement.overlapEndsAtMilliseconds
            .subtractingReportingOverflow(statement.issuedAtMilliseconds)
        guard !overflow, statement.generation > 0,
              overlap > 0,
              overlap <= Int64(maximumOverlapDuration * 1_000) else {
            throw AuthorityRotationError.invalidStatement
        }
        let nowMilliseconds = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
        guard statement.issuedAtMilliseconds <= nowMilliseconds + Int64(allowedClockSkew * 1_000) else {
            throw AuthorityRotationError.issuedInFuture
        }
        guard statement.overlapEndsAtMilliseconds > nowMilliseconds - Int64(allowedClockSkew * 1_000) else {
            throw AuthorityRotationError.transitionExpired
        }
        guard let key = try? P256.Signing.PublicKey(
            x963Representation: trustedPreviousAuthorityPublicKey
        ),
              let signature = try? P256.Signing.ECDSASignature(
                derRepresentation: statement.previousAuthoritySignature
              ),
              key.isValidSignature(signature, for: AuthorityRotationTranscript.data(for: statement)) else {
            throw AuthorityRotationError.invalidSignature
        }
    }
}

public struct AuthorityTrustState: Codable, Equatable, Sendable {
    public let generation: UInt64
    public let environment: String
    public let currentAuthorityPublicKey: Data
    public let previousAuthorityPublicKey: Data?
    public let previousAuthorityRetiresAtMilliseconds: Int64?

    public init(
        generation: UInt64 = 0,
        environment: String,
        currentAuthorityPublicKey: Data,
        previousAuthorityPublicKey: Data? = nil,
        previousAuthorityRetiresAtMilliseconds: Int64? = nil
    ) throws {
        guard !environment.isEmpty,
              (try? P256.Signing.PublicKey(x963Representation: currentAuthorityPublicKey)) != nil,
              (previousAuthorityPublicKey == nil) == (previousAuthorityRetiresAtMilliseconds == nil),
              previousAuthorityPublicKey.flatMap({ try? P256.Signing.PublicKey(x963Representation: $0) })
                != nil || previousAuthorityPublicKey == nil else {
            throw AuthorityRotationError.invalidTrustState
        }
        self.generation = generation
        self.environment = environment
        self.currentAuthorityPublicKey = currentAuthorityPublicKey
        self.previousAuthorityPublicKey = previousAuthorityPublicKey
        self.previousAuthorityRetiresAtMilliseconds = previousAuthorityRetiresAtMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case generation, environment, currentAuthorityPublicKey
        case previousAuthorityPublicKey, previousAuthorityRetiresAtMilliseconds
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            generation: values.decode(UInt64.self, forKey: .generation),
            environment: values.decode(String.self, forKey: .environment),
            currentAuthorityPublicKey: values.decode(Data.self, forKey: .currentAuthorityPublicKey),
            previousAuthorityPublicKey: values.decodeIfPresent(Data.self, forKey: .previousAuthorityPublicKey),
            previousAuthorityRetiresAtMilliseconds: values.decodeIfPresent(
                Int64.self, forKey: .previousAuthorityRetiresAtMilliseconds
            )
        )
    }

    public func applying(
        _ statement: AuthorityRotationStatement,
        now: Date = Date(),
        allowedClockSkew: TimeInterval = 60
    ) throws -> AuthorityTrustState {
        guard generation < UInt64.max, statement.generation == generation + 1 else {
            throw AuthorityRotationError.nonSequentialGeneration
        }
        try AuthorityRotationVerifier.verify(
            statement,
            trustedPreviousAuthorityPublicKey: currentAuthorityPublicKey,
            environment: environment,
            now: now,
            allowedClockSkew: allowedClockSkew
        )
        return try AuthorityTrustState(
            generation: statement.generation,
            environment: environment,
            currentAuthorityPublicKey: statement.nextAuthorityPublicKey,
            previousAuthorityPublicKey: currentAuthorityPublicKey,
            previousAuthorityRetiresAtMilliseconds: statement.overlapEndsAtMilliseconds
        )
    }

    public func trustedAuthorityPublicKeys(at date: Date = Date()) -> [Data] {
        var keys = [currentAuthorityPublicKey]
        let milliseconds = Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
        if let previousAuthorityPublicKey,
           let retirement = previousAuthorityRetiresAtMilliseconds,
           milliseconds < retirement {
            keys.append(previousAuthorityPublicKey)
        }
        return keys
    }

    public func publicKey(for authorityID: AuthorityID, at date: Date = Date()) -> Data? {
        trustedAuthorityPublicKeys(at: date).first {
            CredentialVerifier.authorityID(for: $0) == authorityID
        }
    }
}

public extension AuthorityTrustState {
    func verify(
        _ credential: NodeCredential,
        networkID: NetworkID,
        environment: String,
        revokedCredentialIDs: Set<UUID> = [],
        now: Date = Date(),
        allowedClockSkew: TimeInterval = 60
    ) throws {
        guard let key = publicKey(for: credential.claims.issuerID, at: now) else {
            throw CredentialVerificationError.wrongIssuer
        }
        try CredentialVerifier.verify(
            credential,
            trustedAuthorityPublicKey: key,
            networkID: networkID,
            environment: environment,
            revokedCredentialIDs: revokedCredentialIDs,
            now: now,
            allowedClockSkew: allowedClockSkew
        )
    }

    func verify(
        _ snapshot: CredentialRevocationSnapshot,
        now: Date = Date(),
        allowedClockSkew: TimeInterval = 60
    ) throws -> Set<UUID> {
        guard let key = publicKey(for: snapshot.claims.issuerID, at: now) else {
            throw RevocationVerificationError.wrongIssuer
        }
        return try RevocationVerifier.verify(
            snapshot,
            trustedAuthorityPublicKey: key,
            now: now,
            allowedClockSkew: allowedClockSkew
        )
    }

    func verify(
        _ response: CertificateEnrollmentResponse,
        for request: CertificateEnrollmentRequest,
        at date: Date = Date()
    ) throws {
        guard let key = publicKey(for: response.authorityID, at: date) else {
            throw CertificateEnrollmentResponseError.wrongIssuer
        }
        try CertificateEnrollmentResponseVerifier.verify(
            response,
            for: request,
            trustedAuthorityPublicKey: key
        )
    }
}

public enum AuthorityRotationError: Error, Equatable, Sendable {
    case unsupportedVersion
    case wrongEnvironment
    case wrongPreviousAuthority
    case invalidNextAuthority
    case invalidStatement
    case issuedInFuture
    case transitionExpired
    case invalidSignature
    case nonSequentialGeneration
    case invalidTrustState
}

private enum AuthorityRotationTranscript {
    private static let domain = Data("BeakrNet authority rotation v1\0".utf8)

    static func data(for statement: AuthorityRotationStatement) -> Data {
        var data = domain
        append(UInt64(statement.version), to: &data)
        append(statement.generation, to: &data)
        append(statement.environment, to: &data)
        append(statement.previousAuthorityID.rawValue.uuidString.lowercased(), to: &data)
        append(statement.nextAuthorityID.rawValue.uuidString.lowercased(), to: &data)
        append(statement.nextAuthorityPublicKey, to: &data)
        append(UInt64(bitPattern: statement.issuedAtMilliseconds), to: &data)
        append(UInt64(bitPattern: statement.overlapEndsAtMilliseconds), to: &data)
        return data
    }

    private static func append(_ value: String, to data: inout Data) {
        append(Data(value.utf8), to: &data)
    }

    private static func append(_ value: Data, to data: inout Data) {
        append(UInt64(value.count), to: &data)
        data.append(value)
    }

    private static func append(_ value: UInt64, to data: inout Data) {
        var bigEndian = value.bigEndian
        data.append(withUnsafeBytes(of: &bigEndian) { Data($0) })
    }
}
