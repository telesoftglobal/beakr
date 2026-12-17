import Foundation
import CryptoKit
import Testing
import BeakrNetCore
import BeakrNetData

@Suite("Witness handoff storage exploration")
struct WitnessHandoffStorageExplorationTests {
    @Test("A retried message survives reopening, while a new message ID is a new record")
    func retriedMessageAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), host = NodeID()
        let context = ContextRecord(displayName: "Disposable handoff", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("channel.json")
        let channel = UUID()
        let id = UUID()
        let body = Data("synthetic witness object B".utf8)
        let record = ContextChannelRecord(networkID: network, sourceNodeID: host, channelID: channel,
            messageID: id, body: body, receivedAt: Date(timeIntervalSince1970: 0))

        let first = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await first.record(record, authenticatedPeer: host) == .inserted)
        // Model a lost receipt: reopen after the write, then repeat the same message.
        await first.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await reopened.record(record, authenticatedPeer: host) == .alreadyPresent)
        #expect(try await reopened.snapshot() == [record])

        let changed = ContextChannelRecord(networkID: network, sourceNodeID: host, channelID: channel,
            messageID: id, body: Data("different content".utf8), receivedAt: record.receivedAt)
        await #expect(throws: ContextChannelStoreError.conflict) {
            try await reopened.record(changed, authenticatedPeer: host)
        }
        let resentWithNewMessageID = ContextChannelRecord(networkID: network, sourceNodeID: host, channelID: channel,
            messageID: UUID(), body: body, receivedAt: record.receivedAt)
        #expect(try await reopened.record(resentWithNewMessageID, authenticatedPeer: host) == .inserted)
        #expect(try await reopened.snapshot().count == 2)
    }

    @Test("Signed synthetic object crosses the data codec and survives store reopening")
    func signedObjectThroughCodec() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), host = NodeID(), cohost = NodeID()
        let context = ContextRecord(displayName: "Disposable signed object", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("channel.json")
        let key = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let objectID = UUID()
        // The fixture signs exact bytes; it is not a proposed interoperable format.
        let object = Data((network.rawValue.uuidString + ":" + objectID.uuidString + ":synthetic").utf8)
        let signature = try key.signature(for: object)
        let payload = try JSONEncoder().encode([object, signature])
        let codec = DataCodec()
        let message = DataMessage(kind: .message,
            operation: .init(namespace: "test.witness", name: "deliver", version: 1),
            correlationID: DataCorrelationID(), body: payload)
        let now = Date(timeIntervalSince1970: 1_000)
        let envelope = try codec.makeEnvelope(for: message, networkID: network, sessionID: SessionID(),
            sourceNodeID: host, destinationNodeID: cohost, sequenceNumber: 1, createdAt: now,
            deliveryPolicy: .init(durability: .durable, expiresAt: now.addingTimeInterval(60)))
        let decoded = try codec.decode(envelope: envelope)
        let parts = try JSONDecoder().decode([Data].self, from: decoded.body)
        #expect(parts.count == 2)
        guard parts.count == 2 else { return }
        #expect(key.publicKey.isValidSignature(parts[1], for: parts[0]))
        #expect(!otherKey.publicKey.isValidSignature(parts[1], for: parts[0]))
        #expect(!key.publicKey.isValidSignature(parts[1], for: parts[0] + Data([0])))

        let record = ContextChannelRecord(networkID: network, sourceNodeID: host, channelID: UUID(),
            messageID: envelope.messageID.rawValue, body: decoded.body, receivedAt: now)
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await store.record(record, authenticatedPeer: host) == .inserted)
        await store.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        let stored = try #require(try await reopened.snapshot().first)
        let restoredParts = try JSONDecoder().decode([Data].self, from: stored.body)
        #expect(restoredParts == parts)
        #expect(key.publicKey.isValidSignature(restoredParts[1], for: restoredParts[0]))
    }


    @Test("Fixture rejects unauthorized and altered objects before a storage receipt")
    func receiverAcceptanceAndRetry() async throws {
        struct Claims: Codable {
            let network: NetworkID
            let objectID: UUID
            let body: String
        }
        struct FixtureObject: Codable {
            let claims: Data
            let signature: Data
        }
        struct FixtureReceipt: Equatable {
            let objectID: UUID
            let digest: Data
        }
        enum Rejection: Error { case unauthorized, wrongNetwork, invalidSignature }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), profile = NetworkProfileID(), host = NodeID()
        let context = ContextRecord(displayName: "Receiver fixture", knownNetworkIDs: [network], attachedProfileIDs: [profile])
        let url = root.appendingPathComponent("channel.json")
        let channel = UUID(), messageID = UUID(), objectID = UUID()
        let key = Curve25519.Signing.PrivateKey()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func object(_ claims: Claims, signedBy signer: Curve25519.Signing.PrivateKey) throws -> Data {
            let bytes = try encoder.encode(claims)
            return try encoder.encode(FixtureObject(claims: bytes, signature: signer.signature(for: bytes)))
        }
        func receive(_ body: Data, sender: NodeID, store: ContextChannelStore) async throws -> FixtureReceipt {
            guard sender == host else { throw Rejection.unauthorized }
            let item = try JSONDecoder().decode(FixtureObject.self, from: body)
            guard key.publicKey.isValidSignature(item.signature, for: item.claims) else { throw Rejection.invalidSignature }
            let claims = try JSONDecoder().decode(Claims.self, from: item.claims)
            guard claims.network == network else { throw Rejection.wrongNetwork }
            let record = ContextChannelRecord(networkID: network, sourceNodeID: sender, channelID: channel,
                messageID: messageID, body: body, receivedAt: Date(timeIntervalSince1970: 0))
            _ = try await store.record(record, authenticatedPeer: sender)
            return FixtureReceipt(objectID: claims.objectID, digest: Data(SHA256.hash(data: item.claims)))
        }
        let valid = try object(Claims(network: network, objectID: objectID, body: "synthetic"), signedBy: key)
        let wrongNetwork = try object(Claims(network: NetworkID(), objectID: objectID, body: "synthetic"), signedBy: key)
        let wrongSignature = try object(Claims(network: network, objectID: objectID, body: "synthetic"), signedBy: Curve25519.Signing.PrivateKey())
        let original = try JSONDecoder().decode(FixtureObject.self, from: valid)
        let alteredClaims = try encoder.encode(Claims(network: network, objectID: objectID, body: "altered"))
        let altered = try encoder.encode(FixtureObject(claims: alteredClaims, signature: original.signature))
        let store = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        await #expect(throws: Rejection.unauthorized) { try await receive(valid, sender: NodeID(), store: store) }
        await #expect(throws: Rejection.wrongNetwork) { try await receive(wrongNetwork, sender: host, store: store) }
        await #expect(throws: Rejection.invalidSignature) { try await receive(wrongSignature, sender: host, store: store) }
        await #expect(throws: Rejection.invalidSignature) { try await receive(altered, sender: host, store: store) }
        #expect(try await store.snapshot().isEmpty)
        let receipt = try await receive(valid, sender: host, store: store)
        #expect(receipt.objectID == objectID)
        await store.retire()
        let reopened = try ContextChannelStore.open(fileURL: url, context: context, profileID: profile, networkID: network)
        #expect(try await receive(valid, sender: host, store: reopened) == receipt)
        #expect(try await reopened.snapshot().count == 1)
    }


    @Test("Sender fixture retains an outstanding object until its matching receipt")
    func senderOutstandingReceipt() async throws {
        struct ReceiptClaims: Codable {
            let network: NetworkID
            let message: MessageID
            let objectID: UUID
            let digest: Data
        }
        struct Receipt {
            let claims: Data
            let signature: Data
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sender.json")
        let network = NetworkID(), host = NodeID(), cohost = NodeID()
        let key = Curve25519.Signing.PrivateKey()
        let objectID = UUID(), body = Data("synthetic witness object".utf8)
        let now = Date(timeIntervalSince1970: 1_000)
        let codec = DataCodec()
        let message = DataMessage(kind: .message,
            operation: .init(namespace: "test.witness", name: "deliver", version: 1),
            correlationID: DataCorrelationID(), body: body)
        let envelope = try codec.makeEnvelope(for: message, networkID: network, sessionID: SessionID(),
            sourceNodeID: host, destinationNodeID: cohost, sequenceNumber: 1, createdAt: now,
            deliveryPolicy: .init(durability: .durable, expiresAt: now.addingTimeInterval(60)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func makeReceipt(object: UUID, digest: Data, signer: Curve25519.Signing.PrivateKey) throws -> Receipt {
            let bytes = try encoder.encode(ReceiptClaims(network: network, message: envelope.messageID,
                objectID: object, digest: digest))
            return Receipt(claims: bytes, signature: try signer.signature(for: bytes))
        }
        func accept(_ receipt: Receipt, sender: NodeID, state: PersistentDataState) async throws -> Bool {
            guard sender == cohost, key.publicKey.isValidSignature(receipt.signature, for: receipt.claims) else { return false }
            let claims = try JSONDecoder().decode(ReceiptClaims.self, from: receipt.claims)
            guard claims.network == network, claims.message == envelope.messageID,
                  claims.objectID == objectID, claims.digest == Data(SHA256.hash(data: body)) else { return false }
            return try await state.removeOutgoing(matching: envelope) == .removed
        }
        let digest = Data(SHA256.hash(data: body))
        let valid = try makeReceipt(object: objectID, digest: digest, signer: key)
        let wrongObject = try makeReceipt(object: UUID(), digest: digest, signer: key)
        let wrongDigest = try makeReceipt(object: objectID, digest: Data(repeating: 0, count: 32), signer: key)
        let wrongKey = try makeReceipt(object: objectID, digest: digest, signer: Curve25519.Signing.PrivateKey())
        let sender = try await PersistentDataState.open(fileURL: url, now: now)
        try await sender.enqueue(envelope, now: now)
        await sender.retire()
        let reopened = try await PersistentDataState.open(fileURL: url, now: now)
        #expect(try await reopened.pending(now: now) == [envelope])
        #expect(try await !accept(wrongObject, sender: cohost, state: reopened))
        #expect(try await !accept(wrongDigest, sender: cohost, state: reopened))
        #expect(try await !accept(wrongKey, sender: cohost, state: reopened))
        #expect(try await !accept(valid, sender: NodeID(), state: reopened))
        #expect(try await reopened.pending(now: now) == [envelope])
        #expect(try await accept(valid, sender: cohost, state: reopened))
        #expect(try await !accept(valid, sender: cohost, state: reopened))
        await reopened.retire()
        let final = try await PersistentDataState.open(fileURL: url, now: now)
        #expect(try await final.pending(now: now).isEmpty)
        await final.retire()
    }


    @Test("Expiry evidence depends on recording the obligation before queue cleanup")
    func senderExpiryEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = NetworkID(), host = NodeID(), cohost = NodeID()
        let contextID = ContextID(), storeID = StoreID()
        let now = Date(timeIntervalSince1970: 1_000), expiry = Date(timeIntervalSince1970: 1_060)
        let message = DataMessage(kind: .message,
            operation: .init(namespace: "test.witness", name: "deliver", version: 1),
            correlationID: DataCorrelationID(), body: Data("synthetic object".utf8))
        let envelope = try DataCodec().makeEnvelope(for: message, networkID: network, sessionID: SessionID(),
            sourceNodeID: host, destinationNodeID: cohost, sequenceNumber: 1, createdAt: now,
            deliveryPolicy: .init(durability: .durable, expiresAt: expiry))

        let recordedURL = root.appendingPathComponent("recorded.json")
        let recorded = try await PersistentDataState.open(fileURL: recordedURL, now: now)
        try await recorded.enqueue(envelope, now: now)
        #expect(try await recorded.recordExpiryObligation(matching: envelope, contextID: contextID,
            messageStoreID: storeID, now: now) == .notExpired)
        #expect(try await recorded.recordExpiryObligation(matching: envelope, contextID: contextID,
            messageStoreID: storeID, now: expiry) == .recorded)
        await recorded.retire()
        let restored = try await PersistentDataState.open(fileURL: recordedURL, now: expiry)
        #expect(try await restored.pending(now: expiry).isEmpty)
        let obligations = await restored.recordedExpiryObligations()
        #expect(obligations.count == 1)
        #expect(obligations.first?.envelope == envelope)
        #expect(await restored.recordedDeliveryOutcomes().isEmpty)
        await restored.retire()

        let cleanedURL = root.appendingPathComponent("cleaned.json")
        let queued = try await PersistentDataState.open(fileURL: cleanedURL, now: now)
        try await queued.enqueue(envelope, now: now)
        await queued.retire()
        // Reopening after expiry filters the envelope before an obligation is recorded.
        let cleaned = try await PersistentDataState.open(fileURL: cleanedURL, now: expiry)
        #expect(try await cleaned.pending(now: expiry).isEmpty)
        #expect(await cleaned.recordedExpiryObligations().isEmpty)
        #expect(await cleaned.recordedDeliveryOutcomes().isEmpty)
        #expect(try await cleaned.recordExpiryObligation(matching: envelope, contextID: contextID,
            messageStoreID: storeID, now: expiry) == .missing)
        await cleaned.retire()
    }

}
