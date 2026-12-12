import Foundation
import Testing
import BeakrNetCore
import BeakrNetData

@Suite("Durable application Data state")
struct DataPersistenceTests {
    @Test("Incoming record outcome distinguishes retained replay, conflict and eviction")
    func incomingRecordOutcomes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try await PersistentDataState.open(fileURL: root.appendingPathComponent("data.json"), maximumIncoming: 1)
        let first = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil,
                                     completedAt: Date(timeIntervalSince1970: 1_000), applicationMetadata: Data("a".utf8))
        let conflict = StoredDataResult(messageID: first.messageID, idempotencyKey: nil, response: nil,
                                        completedAt: first.completedAt, applicationMetadata: Data("b".utf8))
        let second = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: first.completedAt)
        #expect(try await state.recordWithOutcome(first) == .inserted)
        let snapshot = try await state.incomingResultsSnapshot()
        #expect(try await state.recordWithOutcome(first) == .alreadyPresent)
        #expect(try await state.incomingResultsSnapshot().revision == snapshot.revision)
        await #expect(throws: DataPersistenceError.capacityExceeded) { try await state.recordWithOutcome(conflict) }
        #expect(try await state.incomingResultsSnapshot().results == [first])
        #expect(try await state.recordWithOutcome(second) == .inserted)
        #expect(try await state.recordWithOutcome(first) == .inserted)
        #expect(try await state.incomingResultsSnapshot().results == [first])
        try await state.record(first)
        #expect(try await state.incomingResultsSnapshot().results == [first])
        await state.retire()
    }

    @Test("Failed incoming record outcome does not report an insertion")
    func incomingRecordOutcomeWriteFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store"), backup = root.appendingPathComponent("backup")
        let state = try await PersistentDataState.open(fileURL: directory.appendingPathComponent("data.json"))
        let first = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        let second = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        #expect(try await state.recordWithOutcome(first) == .inserted)
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocked".utf8).write(to: directory)
        await #expect(throws: (any Error).self) { try await state.recordWithOutcome(second) }
        #expect(try await state.incomingResultsSnapshot().results == [first])
        #expect(try await state.incomingResultsSnapshot().persistenceUncertain)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        #expect(try await state.recordWithOutcome(second) == .inserted)
        #expect(try await state.incomingResultsSnapshot().persistenceUncertain)
        await state.retire()
    }

    @Test("Incoming observations bound buffering, signal overflow and end on retirement")
    func incomingObservationBoundaries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let state = try await PersistentDataState.open(fileURL: url)
        let observation = try await state.observeIncomingResults()
        var changes = observation.changes.makeAsyncIterator()
        #expect(observation.snapshot.results.isEmpty)
        let first = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        let second = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        try await state.record(first)
        try await state.record(second)
        #expect(try await state.incomingObservationOverflowed(observation.id))
        let latest = try #require(await changes.next())
        let current = try await state.incomingResultsSnapshot()
        #expect(latest == current.revision)
        #expect(current.results == [first, second])
        #expect(try await state.incomingObservationOverflowed(observation.id))
        var extra: [IncomingResultsObservation] = []
        for _ in 0..<15 { extra.append(try await state.observeIncomingResults()) }
        await #expect(throws: DataPersistenceError.observationCapacityExceeded) { try await state.observeIncomingResults() }
        await state.closeIncomingResultsObservation(observation.id)
        await #expect(throws: DataPersistenceError.unknownObservation) { try await state.incomingObservationOverflowed(observation.id) }
        let replacement = try await state.observeIncomingResults()
        await state.closeIncomingResultsObservation(observation.id)
        #expect(try await !state.incomingObservationOverflowed(replacement.id))
        for item in extra { await state.closeIncomingResultsObservation(item.id) }
        var replacementChanges = replacement.changes.makeAsyncIterator()
        await state.retire()
        #expect(await replacementChanges.next() == nil)
        await #expect(throws: DataPersistenceError.retired) { try await state.observeIncomingResults() }
    }

    @Test("Cancelling an incoming observer releases its subscription")
    func incomingObservationCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try await PersistentDataState.open(fileURL: root.appendingPathComponent("state.json"))
        let observation = try await state.observeIncomingResults()
        let consumer = Task { () -> IncomingResultsRevision? in
            var iterator = observation.changes.makeAsyncIterator()
            return await iterator.next()
        }
        consumer.cancel()
        #expect(await consumer.value == nil)
        var removed = false
        for _ in 0..<10_000 {
            do { _ = try await state.incomingObservationOverflowed(observation.id) }
            catch DataPersistenceError.unknownObservation { removed = true; break }
            await Task.yield()
        }
        #expect(removed)
        await state.retire()
    }

    @Test("Incoming observations do not track another actor on the same path")
    func incomingObservationDoesNotFenceOtherActor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let first = try await PersistentDataState.open(fileURL: url)
        let second = try await PersistentDataState.open(fileURL: url)
        let observation = try await first.observeIncomingResults()
        let result = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        try await second.record(result)
        let unchanged = try await first.incomingResultsSnapshot()
        #expect(unchanged.revision == observation.snapshot.revision)
        #expect(unchanged.results.isEmpty)
        #expect(try await !first.incomingObservationOverflowed(observation.id))
        let reopened = try await PersistentDataState.open(fileURL: url)
        #expect(try await reopened.incomingResultsSnapshot().results.map(\.messageID) == [result.messageID])
        await first.closeIncomingResultsObservation(observation.id)
        await first.retire()
        await second.retire()
        await reopened.retire()
    }

    @Test("Incoming snapshot revisions track direct mutations and actor lifetimes")
    func incomingSnapshotRevisions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let state = try await PersistentDataState.open(fileURL: url, maximumIncoming: 1)
        let first = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        let second = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
        let initial = try await state.incomingResultsSnapshot()
        let absent = try await state.inspectIncomingResult(first.messageID)
        #expect(absent.revision == initial.revision)
        #expect(absent.result == nil && !absent.persistenceUncertain)
        try await state.record(first)
        let added = try await state.incomingResultsSnapshot()
        let inspected = try await state.inspectIncomingResult(first.messageID)
        #expect(inspected.revision == added.revision && inspected.result == first)
        #expect(added.revision != initial.revision)
        #expect(added.results == [first])
        try await state.record(first)
        #expect(try await state.incomingResultsSnapshot().revision == added.revision)
        #expect(try await !state.removeRecordedResult(MessageID()))
        #expect(try await state.incomingResultsSnapshot().revision == added.revision)
        try await state.record(second)
        let evicted = try await state.incomingResultsSnapshot()
        #expect(try await state.inspectIncomingResult(first.messageID).result == nil)
        #expect(evicted.revision != added.revision)
        #expect(evicted.results == [second])
        #expect(try await state.removeRecordedResult(second.messageID))
        let removed = try await state.incomingResultsSnapshot()
        #expect(removed.revision != evicted.revision)
        try await state.clearRecordedResults()
        let cleared = try await state.incomingResultsSnapshot()
        #expect(cleared.revision != removed.revision)
        #expect(!cleared.persistenceUncertain)
        let other = try await PersistentDataState.open(fileURL: url)
        #expect(try await other.incomingResultsSnapshot().revision.epoch != cleared.revision.epoch)
        await state.retire()
        await #expect(throws: DataPersistenceError.retired) { try await state.inspectIncomingResult(first.messageID) }
        await #expect(throws: DataPersistenceError.retired) { try await state.incomingResultsSnapshot() }
        await other.retire()
    }

    @Test("Incoming persistence errors invalidate revision and remain uncertain")
    func incomingSnapshotPersistenceUncertainty() async throws {
        for operation in 0..<3 {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let directory = root.appendingPathComponent("store")
            let backup = root.appendingPathComponent("backup")
            let state = try await PersistentDataState.open(fileURL: directory.appendingPathComponent("state.json"))
            let first = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
            let second = StoredDataResult(messageID: MessageID(), idempotencyKey: nil, response: nil, completedAt: Date())
            try await state.record(first)
            let before = try await state.incomingResultsSnapshot()
            let observation = try await state.observeIncomingResults()
            var changes = observation.changes.makeAsyncIterator()
            try FileManager.default.moveItem(at: directory, to: backup)
            try Data("blocked".utf8).write(to: directory)
            switch operation {
            case 0: await #expect(throws: (any Error).self) { try await state.record(second) }
            case 1: await #expect(throws: (any Error).self) { try await state.removeRecordedResult(first.messageID) }
            default: await #expect(throws: (any Error).self) { try await state.clearRecordedResults() }
            }
            let failed = try await state.incomingResultsSnapshot()
            #expect(failed.revision != before.revision)
            #expect(failed.persistenceUncertain)
            let inspection = try await state.inspectIncomingResult(first.messageID)
            #expect(inspection.revision == failed.revision && inspection.persistenceUncertain)
            #expect(inspection.result == (operation == 0 ? first : nil))
            #expect(await changes.next() == failed.revision)
            #expect(failed.results == (operation == 0 ? [first] : []))
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.moveItem(at: backup, to: directory)
            try await state.record(second)
            #expect(try await state.incomingResultsSnapshot().persistenceUncertain)
            await state.retire()
        }
    }

    @Test("Failed acknowledgement persistence keeps the outgoing envelope retryable")
    func failedAcknowledgementIsRetryable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let url = directory.appendingPathComponent("state.json")
        let backup = root.appendingPathComponent("backup")
        let state = try await PersistentDataState.open(fileURL: url)
        let envelope = makeEnvelope()
        try await state.enqueue(envelope)
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocked".utf8).write(to: directory)
        await #expect(throws: (any Error).self) {
            try await state.acknowledge(envelope.messageID)
        }
        #expect(try await state.pending() == [envelope])
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        let reopened = try await PersistentDataState.open(fileURL: url)
        #expect(try await reopened.pending() == [envelope])
        #expect(try await state.acknowledge(envelope.messageID))
        let completed = try await PersistentDataState.open(fileURL: url)
        #expect(try await completed.pending().isEmpty)
    }

    @Test("Failed admission never becomes pending or leaks into a later successful save")
    func failedEnqueueIsNotAccepted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let url = directory.appendingPathComponent("state.json")
        let backup = root.appendingPathComponent("preserved-store")
        let state = try await PersistentDataState.open(fileURL: url)
        let accepted = makeEnvelope()
        let rejected = makeEnvelope()
        try await state.enqueue(accepted)

        // Preserve the original file, then obstruct its parent with a regular file.
        // This reliably fails writes without depending on filesystem permissions.
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocked".utf8).write(to: directory)
        await #expect(throws: (any Error).self) { try await state.enqueue(rejected) }
        #expect(try await state.pending() == [accepted])
        await #expect(throws: (any Error).self) { try await state.enqueue(rejected) }

        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        let later = makeEnvelope()
        try await state.enqueue(later)
        let reopened = try await PersistentDataState.open(fileURL: url)
        #expect(try await reopened.pending() == [accepted, later])

        // Explicit retry after storage recovers accepts the same identity exactly once.
        try await state.enqueue(rejected)
        try await state.enqueue(rejected)
        let retried = try await PersistentDataState.open(fileURL: url)
        #expect(try await retried.pending() == [accepted, later, rejected])
    }

    @Test("Failed incoming persistence restores results, eviction order and idempotency indexes")
    func failedIncomingWriteIsRetryable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let url = directory.appendingPathComponent("state.json")
        let backup = root.appendingPathComponent("backup")
        let state = try await PersistentDataState.open(fileURL: url, maximumIncoming: 1)
        let accepted = StoredDataResult(messageID: MessageID(), idempotencyKey: DataIdempotencyKey(),
                                       response: nil, completedAt: Date(timeIntervalSince1970: 1_000))
        let retried = StoredDataResult(messageID: MessageID(), idempotencyKey: DataIdempotencyKey(),
                                      response: nil, completedAt: Date(timeIntervalSince1970: 1_001))
        let acceptedKey = try #require(accepted.idempotencyKey)
        let retriedKey = try #require(retried.idempotencyKey)
        try await state.record(accepted)
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocked".utf8).write(to: directory)
        for _ in 0..<2 {
            await #expect(throws: (any Error).self) { try await state.record(retried) }
            #expect(await state.recordedResults() == [accepted])
            #expect(await state.result(for: acceptedKey) == accepted)
            #expect(await state.result(for: retriedKey) == nil)
        }
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        let untouched = try await PersistentDataState.open(fileURL: url)
        #expect(await untouched.recordedResults() == [accepted])
        try await state.record(retried)
        try await state.record(retried)
        let recovered = try await PersistentDataState.open(fileURL: url, maximumIncoming: 1)
        #expect(await recovered.recordedResults() == [retried])
        #expect(await recovered.result(for: acceptedKey) == nil)
        #expect(await recovered.result(for: retriedKey) == retried)
    }

    @Test("Outgoing envelopes and incoming idempotency results survive restart")
    func restartRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("data-state.json")
        let now = Date(timeIntervalSince1970: 1_000)
        let envelope = makeEnvelope(expiresAt: now.addingTimeInterval(60))
        let key = DataIdempotencyKey()
        let response = DataMessage(
            kind: .response,
            operation: .init(namespace: "com.example", name: "write", version: 1),
            correlationID: DataCorrelationID(),
            body: Data("ok".utf8)
        )

        let first = try await PersistentDataState.open(fileURL: url, now: now)
        try await first.enqueue(envelope, now: now)
        try await first.record(.init(messageID: envelope.messageID, idempotencyKey: key, response: response, completedAt: now))

        let restored = try await PersistentDataState.open(fileURL: url, now: now)
        #expect(try await restored.pending(now: now) == [envelope])
        #expect(await restored.result(for: envelope.messageID)?.response == response)
        #expect(await restored.result(for: key)?.messageID == envelope.messageID)
        #expect(try await restored.acknowledge(envelope.messageID))
        #expect(try await restored.pending(now: now).isEmpty)
        #expect(try await restored.removeRecordedResult(envelope.messageID))

        let afterDeletion = try await PersistentDataState.open(fileURL: url, now: now)
        #expect(await afterDeletion.result(for: envelope.messageID) == nil)
        #expect(await afterDeletion.result(for: key) == nil)
    }

    @Test("Expired outgoing work is removed during restart")
    func restartExpiry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("data-state.json")
        let start = Date(timeIntervalSince1970: 1_000)
        let first = try await PersistentDataState.open(fileURL: url, now: start)
        try await first.enqueue(makeEnvelope(expiresAt: start.addingTimeInterval(1)), now: start)

        let restored = try await PersistentDataState.open(fileURL: url, now: start.addingTimeInterval(2))
        #expect(try await restored.pending(now: start.addingTimeInterval(2)).isEmpty)
    }

    @Test("Read-only result access does not rewrite runtime state")
    func readOnlyResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("data-state.json")
        let now = Date(timeIntervalSince1970: 1_000)
        let state = try await PersistentDataState.open(fileURL: url, now: now)
        let result = StoredDataResult(
            messageID: MessageID(),
            idempotencyKey: DataIdempotencyKey(),
            response: DataMessage(
                kind: .response,
                operation: .init(namespace: "com.example", name: "read", version: 1),
                correlationID: DataCorrelationID(),
                body: Data("preserved".utf8)
            ),
            completedAt: now
        )
        try await state.record(result)
        let dataBeforeRead = try Data(contentsOf: url)

        let results = try PersistentDataState.readRecordedResults(fileURL: url)

        #expect(results == [result])
        #expect(try Data(contentsOf: url) == dataBeforeRead)
    }

    @Test("Snapshot inspection preserves files and validates versions, bounds and network evidence")
    func inspectLegacySnapshots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let now = Date(timeIntervalSince1970: 1_000)
        let state = try await PersistentDataState.open(fileURL: url, now: now)
        let operation = DataOperation(namespace: "beakr", name: "text-message", version: 1)
        let message = DataMessage(kind: .message, operation: operation, correlationID: DataCorrelationID(), body: Data("test".utf8))
        let expired = try makeTypedEnvelope(message, now: now)
        try await state.enqueue(expired, now: now)
        try await state.record(.init(messageID: MessageID(), idempotencyKey: DataIdempotencyKey(),
                                     response: nil, completedAt: now))
        try await state.record(.init(messageID: MessageID(), idempotencyKey: DataIdempotencyKey(),
                                     response: nil, completedAt: now))
        let versionOne = try Data(contentsOf: url)
        let first = try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test)
        #expect(first.formatVersion == 1)
        #expect(first.outgoingCount == 1 && first.incomingCount == 2 && first.deliveryOutcomeCount == 0)
        #expect(try Data(contentsOf: url) == versionOne)
        #expect(throws: DataSnapshotInspectionError.networkMismatch) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: NetworkID())
        }
        #expect(try Data(contentsOf: url) == versionOne)

        let delivered = try makeTypedEnvelope(message, now: now)
        try await state.enqueue(delivered, now: now)
        let ack = DeliveryAcknowledgement(networkID: delivered.networkID, sessionID: delivered.sessionID,
                                          messageID: delivered.messageID)
        #expect(try await state.commitDeliveryOutcome(ack, expectedPeer: delivered.destinationNodeID,
                                                     deliveredAt: now) != nil)
        let versionTwo = try Data(contentsOf: url)
        let second = try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test)
        #expect(second.formatVersion == 2)
        #expect(second.outgoingCount == 1 && second.incomingCount == 2 && second.deliveryOutcomeCount == 1)
        #expect(try Data(contentsOf: url) == versionTwo)
        #expect(throws: DataPersistenceError.capacityExceeded) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test, maximumIncoming: 1)
        }
        #expect(try Data(contentsOf: url) == versionTwo)

        var document = try #require(JSONSerialization.jsonObject(with: versionTwo) as? [String: Any])
        let outgoing = try #require(document["outgoing"] as? [[String: Any]])
        document["outgoing"] = outgoing + outgoing
        let duplicate = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try duplicate.write(to: url)
        #expect(throws: DataSnapshotInspectionError.duplicateIdentifier) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test)
        }
        #expect(try Data(contentsOf: url) == duplicate)
        document["outgoing"] = []
        let outcomeOnly = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try outcomeOnly.write(to: url)
        #expect(throws: DataSnapshotInspectionError.networkMismatch) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: NetworkID())
        }
        #expect(try Data(contentsOf: url) == outcomeOnly)
        document["formatVersion"] = 99
        let unsupported = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        try unsupported.write(to: url)
        #expect(throws: DataPersistenceError.unsupportedFormatVersion(99)) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test)
        }
        #expect(try Data(contentsOf: url) == unsupported)
        let corrupt = Data("{".utf8)
        try corrupt.write(to: url)
        #expect(throws: (any Error).self) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test)
        }
        #expect(try Data(contentsOf: url) == corrupt)
    }

    @Test("Snapshot inspection enforces its byte limit without changing the file")
    func inspectionByteLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("state.json")
        var data = Data(#"{"formatVersion":1,"outgoing":[],"incoming":[]}"#.utf8)
        // Exercise more than one read and keep the JSON valid.
        data.append(Data(repeating: 0x20, count: 70_000))
        try data.write(to: url)
        let exact = try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test,
                                                            maximumSnapshotBytes: data.count)
        #expect(exact.formatVersion == 1)
        let underLimit = try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test,
                                                                 maximumSnapshotBytes: data.count + 1)
        #expect(underLimit == exact)
        #expect(throws: DataSnapshotInspectionError.snapshotTooLarge(maximumBytes: data.count - 1)) {
            try PersistentDataState.inspectSnapshot(fileURL: url, expectedNetworkID: .test,
                                                    maximumSnapshotBytes: data.count - 1)
        }
        #expect(try Data(contentsOf: url) == data)
    }

    @Test("Outgoing capacity is bounded without evicting durable work")
    func capacityBound() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = try await PersistentDataState.open(fileURL: directory.appendingPathComponent("state.json"), maximumOutgoing: 1)
        try await state.enqueue(makeEnvelope())
        await #expect(throws: DataPersistenceError.capacityExceeded) {
            try await state.enqueue(makeEnvelope(id: MessageID()))
        }
    }

    @Test("A mutation retry after dispatcher restart returns the durable response once")
    func dispatcherRestartDeduplication() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let now = Date(timeIntervalSince1970: 1_000)
        let operation = DataOperation(namespace: "com.example", name: "write", version: 1)
        let correlation = DataCorrelationID()
        let key = DataIdempotencyKey()
        let request = DataMessage(kind: .request, operation: operation, correlationID: correlation, idempotencyKey: key)
        let response = DataMessage(kind: .response, operation: operation, correlationID: correlation, body: Data("ok".utf8))
        let firstHandler = PersistenceHandler(response: response)
        let firstState = try await PersistentDataState.open(fileURL: url, now: now)
        let firstDispatcher = DataDispatcher(
            supportedOperations: [operation], persistentState: firstState,
            handler: firstHandler, clock: { now }
        )
        let firstEnvelope = try makeTypedEnvelope(request, now: now)
        #expect(await firstDispatcher.dispatch(firstEnvelope) == .handled(response: response))
        #expect(await firstHandler.count == 1)

        let secondHandler = PersistenceHandler(response: response)
        let restored = try await PersistentDataState.open(fileURL: url, now: now)
        let secondDispatcher = DataDispatcher(
            supportedOperations: [operation], persistentState: restored,
            handler: secondHandler, clock: { now }
        )
        let retriedEnvelope = try makeTypedEnvelope(request, id: MessageID(), now: now)
        #expect(await secondDispatcher.dispatch(retriedEnvelope) == .handled(response: response))
        #expect(await secondHandler.count == 0)
    }

    private func makeEnvelope(id: MessageID = MessageID(), expiresAt: Date? = nil) -> BeakrNetEnvelope {
        BeakrNetEnvelope(
            messageID: id,
            networkID: .test,
            sessionID: SessionID(),
            sourceNodeID: NodeID(),
            destinationNodeID: NodeID(),
            sequenceNumber: 1,
            channel: .data,
            deliveryPolicy: .init(durability: .durable, expiresAt: expiresAt),
            payloadType: DataMessage.payloadType,
            payload: Data(),
            createdAt: expiresAt.map { $0.addingTimeInterval(-60) } ?? Date(timeIntervalSince1970: 1_000)
        )
    }

    private func makeTypedEnvelope(_ message: DataMessage, id: MessageID = MessageID(), now: Date) throws -> BeakrNetEnvelope {
        try DataCodec().makeEnvelope(
            for: message, networkID: .test, sessionID: SessionID(), sourceNodeID: NodeID(), destinationNodeID: NodeID(),
            messageID: id, sequenceNumber: 1, createdAt: now,
            deliveryPolicy: .init(durability: .durable, expiresAt: now.addingTimeInterval(60))
        )
    }
}

private actor PersistenceHandler: DataMessageHandler {
    private(set) var count = 0
    let response: DataMessage?

    init(response: DataMessage?) { self.response = response }

    func handle(_ message: DataMessage, envelope: BeakrNetEnvelope) async throws -> DataMessage? {
        count += 1
        return response
    }
}
