import CryptoKit
import Foundation
import SQLite3
import BeakrNetCore
import BeakrNetAuthority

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

