import Foundation
import CryptoKit
import Testing
import BeakrNetCore
import BeakrNetData

// A disposable model of proposed obligations; it is not production storage or a protocol.
private struct HandoffFixture: Codable {
    enum Status: String, Codable { case outstanding, satisfied, revoked }
    let objectID: UUID
    let digest: Data
    var states: [UUID: Status]
    mutating func accept(recipient: UUID, object: UUID, digest: Data) -> Bool {
        guard object == objectID, digest == self.digest, states[recipient] == .outstanding else { return false }
        states[recipient] = .satisfied
        return true
    }
    mutating func revoke(_ recipient: UUID) {
        if states[recipient] == .outstanding { states[recipient] = .revoked }
    }
}

@Suite("Disposable two-recipient witness model")
struct WitnessTwoRecipientModelTests {
    @Test("Independent obligations survive attempt expiry, forwarding and revocation")
    func twoRecipients() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("fixture.json")
        let network = NetworkID(), host = NodeID(), first = NodeID(), second = NodeID()
        let objectID = UUID(), body = Data("synthetic witness object".utf8)
        let digest = Data(SHA256.hash(data: body))
        var fixture = HandoffFixture(objectID: objectID, digest: digest,
            states: [first.rawValue: .outstanding, second.rawValue: .outstanding])
        func save(_ value: HandoffFixture) throws { try JSONEncoder().encode(value).write(to: url, options: .atomic) }
        func reload() throws -> HandoffFixture { try JSONDecoder().decode(HandoffFixture.self, from: Data(contentsOf: url)) }
        try save(fixture)
        let acceptedFirst = fixture.accept(recipient: first.rawValue, object: objectID, digest: digest)
        let duplicateFirst = fixture.accept(recipient: first.rawValue, object: objectID, digest: digest)
        let wrongObject = fixture.accept(recipient: second.rawValue, object: UUID(), digest: digest)
        #expect(acceptedFirst && !duplicateFirst && !wrongObject)
        try save(fixture)

        let now = Date(timeIntervalSince1970: 1_000), expiry = Date(timeIntervalSince1970: 1_060)
        let data = DataMessage(kind: .message, operation: .init(namespace: "test.witness", name: "deliver", version: 1),
            correlationID: DataCorrelationID(), body: body)
        let codec = DataCodec(), session = SessionID()
        let attempt = try codec.makeEnvelope(for: data, networkID: network, sessionID: session, sourceNodeID: host,
            destinationNodeID: second, sequenceNumber: 1, createdAt: now,
            deliveryPolicy: .init(durability: .durable, expiresAt: expiry))
        let queue = try await PersistentDataState.open(fileURL: root.appendingPathComponent("queue.json"), now: now)
        try await queue.enqueue(attempt, now: now)
        #expect(try await queue.pending(now: expiry).isEmpty)
        fixture = try reload()
        #expect(fixture.states[first.rawValue] == .satisfied)
        #expect(fixture.states[second.rawValue] == .outstanding)
        let retry = try codec.makeEnvelope(for: data, networkID: network, sessionID: session, sourceNodeID: host,
            destinationNodeID: second, sequenceNumber: 2, createdAt: expiry,
            deliveryPolicy: .init(durability: .durable, expiresAt: expiry.addingTimeInterval(60)))
        #expect(retry.messageID != attempt.messageID)
        try await queue.enqueue(retry, now: expiry)
        #expect(try codec.decode(envelope: retry).body == body)

        // Model a verified copy forwarded by another authorized co-host. Object-level
        // deduplication here is fixture behavior, not a property of ContextChannelStore.
        let forwarded = try codec.makeEnvelope(for: data, networkID: network, sessionID: SessionID(), sourceNodeID: first,
            destinationNodeID: second, sequenceNumber: 1, createdAt: expiry,
            deliveryPolicy: .init(durability: .durable, expiresAt: expiry.addingTimeInterval(60)))
        #expect(forwarded.messageID != retry.messageID)
        #expect(try codec.decode(envelope: forwarded).body == body)
        var received: [UUID: Data] = [:]
        for candidate in [retry, forwarded] {
            let receivedBody = try codec.decode(envelope: candidate).body
            if let existing = received[objectID] { #expect(existing == receivedBody) }
            else { received[objectID] = receivedBody }
        }
        #expect(received.count == 1)
        let acceptedSecond = fixture.accept(recipient: second.rawValue, object: objectID, digest: digest)
        #expect(acceptedSecond)
        try save(fixture)
        #expect(try reload().states[second.rawValue] == .satisfied)

        var revoked = HandoffFixture(objectID: objectID, digest: digest,
            states: [first.rawValue: .satisfied, second.rawValue: .outstanding])
        revoked.revoke(second.rawValue)
        let acceptedAfterRevocation = revoked.accept(recipient: second.rawValue, object: objectID, digest: digest)
        #expect(!acceptedAfterRevocation)
        try save(revoked)
        #expect(try reload().states[second.rawValue] == .revoked)
        await queue.retire()
    }

    @Test("A saved recipient plan can reconstruct missing obligations after reopening")
    func interruptedObligationCreation() throws {
        struct Plan: Codable {
            let objectID: UUID
            let body: Data
            let recipients: [UUID]
        }
        struct State: Codable {
            var plan: Plan
            var obligations: [UUID: HandoffFixture.Status]
            mutating func recover() {
                for recipient in plan.recipients where obligations[recipient] == nil {
                    obligations[recipient] = .outstanding
                }
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("interrupted-fixture.json")
        let first = UUID(), second = UUID()
        let plan = Plan(objectID: UUID(), body: Data("synthetic object".utf8), recipients: [first, second])
        func save(_ value: State) throws { try JSONEncoder().encode(value).write(to: url, options: .atomic) }
        func reopen() throws -> State { try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) }

        // Simulate a stop after the object and recipient plan, but before obligations.
        try save(State(plan: plan, obligations: [:]))
        var recovered = try reopen()
        #expect(recovered.obligations.isEmpty)
        recovered.recover()
        #expect(recovered.obligations[first] == .outstanding)
        #expect(recovered.obligations[second] == .outstanding)
        try save(recovered)

        // Repeating recovery must preserve completed and revoked states.
        recovered.obligations[first] = .satisfied
        recovered.obligations[second] = .revoked
        try save(recovered)
        var again = try reopen()
        again.recover()
        #expect(again.obligations[first] == .satisfied)
        #expect(again.obligations[second] == .revoked)
        #expect(again.plan.objectID == plan.objectID && again.plan.body == plan.body)

        // A saved object without a recipient plan does not identify missing work.
        let noRecipients = Plan(objectID: plan.objectID, body: plan.body, recipients: [])
        var incomplete = State(plan: noRecipients, obligations: [:])
        incomplete.recover()
        #expect(incomplete.obligations.isEmpty)
    }


    @Test("Recovery accepts only an authentic plan for the expected network and assignments")
    func authenticatedRecipientPlan() throws {
        struct Assignment: Codable, Equatable { let node: UUID; let assignment: UUID }
        struct Claims: Codable {
            let version: Int
            let network: UUID
            let object: UUID
            let digest: Data
            let assignments: [Assignment]
        }
        struct SignedPlan: Codable { let claims: Data; let signature: Data }
        let network = UUID(), object = UUID(), digest = Data(SHA256.hash(data: Data("object".utf8)))
        let assignments = [Assignment(node: UUID(), assignment: UUID()), Assignment(node: UUID(), assignment: UUID())]
        let key = Curve25519.Signing.PrivateKey()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let claims = Claims(version: 1, network: network, object: object, digest: digest, assignments: assignments)
        let bytes = try encoder.encode(claims)
        let signed = SignedPlan(claims: bytes, signature: try key.signature(for: bytes))
        func accepted(_ plan: SignedPlan, expectedNetwork: UUID, active: [Assignment]) throws -> Bool {
            guard key.publicKey.isValidSignature(plan.signature, for: plan.claims) else { return false }
            let decoded = try JSONDecoder().decode(Claims.self, from: plan.claims)
            return decoded.version == 1 && decoded.network == expectedNetwork && decoded.object == object &&
                decoded.digest == digest && decoded.assignments == active
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("plan.json")
        try encoder.encode(signed).write(to: url, options: .atomic)
        let restored = try JSONDecoder().decode(SignedPlan.self, from: Data(contentsOf: url))
        #expect(try accepted(restored, expectedNetwork: network, active: assignments))
        #expect(try !accepted(restored, expectedNetwork: UUID(), active: assignments))
        #expect(try !accepted(restored, expectedNetwork: network, active: [assignments[0]]))
        let reassigned = [assignments[0], Assignment(node: assignments[1].node, assignment: UUID())]
        #expect(try !accepted(restored, expectedNetwork: network, active: reassigned))
        let changed = Claims(version: 1, network: network, object: object, digest: digest, assignments: [assignments[0]])
        let tampered = SignedPlan(claims: try encoder.encode(changed), signature: signed.signature)
        #expect(try !accepted(tampered, expectedNetwork: network, active: [assignments[0]]))
        let otherKey = Curve25519.Signing.PrivateKey()
        let forged = SignedPlan(claims: bytes, signature: try otherKey.signature(for: bytes))
        #expect(try !accepted(forged, expectedNetwork: network, active: assignments))
    }

}
