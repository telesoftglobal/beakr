import Foundation
import Observation
import BeakrNetCore
import BeakrNetData
import BeakrNetHost

enum MessageDeliveryState: String, Codable, Equatable, Sendable {
    case sending
    case queued
    case sent
    case delivered
    case failed
    case cancelled
}

struct OutgoingMessage: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let destination: UUID
    let body: String
    var state: MessageDeliveryState
    var deliveredAt: Date? = nil
    var openedAt: Date? = nil
    var provenance: OutgoingMessageProvenance? = nil
    var deliveryAttemptCount: Int? = nil
    var lastDeliveryFailure: String? = nil
}

nonisolated struct OutgoingMessageProvenance: Codable, Equatable, Sendable {
    let storageMessageID: UUID
    let correlationID: UUID
    let networkID: UUID
    let profileID: UUID
    let sourceDeviceID: UUID
    let destinationDeviceID: UUID
    let sessionID: UUID
    let envelopeCreatedAt: Date
    let queuedAt: Date
    let authorityID: UUID
    let authorityEndpoint: String
    let localCredentialID: UUID
    var wasSubmitted: Bool? = nil
}

nonisolated protocol OutgoingProvenanceMessagingService: HostMessagingService {
    func sendWithProvenance(_ request: HostMessageRequest) async throws -> OutgoingMessageProvenance
}

nonisolated struct MessageReadReceipt: Codable, Equatable, Sendable {
    let messageID: UUID
    let openedAt: Date
}

nonisolated struct LiveReadReceipt: Equatable, Sendable {
    let receipt: MessageReadReceipt
    let peerID: UUID
    let networkID: UUID
    let localNodeID: UUID
    let attachmentID: UUID
}

nonisolated enum LiveReadReceiptEvent: Sendable {
    case observation(LiveReadReceipt)
    case overflow(attachmentID: UUID)
}

nonisolated struct IncomingMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let source: UUID?
    let body: String
    let receivedAt: Date
    let isRestored: Bool
    let provenance: MessageProvenance?
    let attachmentID: UUID?

    init(
        id: UUID,
        source: UUID?,
        body: String,
        receivedAt: Date,
        isRestored: Bool,
        provenance: MessageProvenance?,
        attachmentID: UUID? = nil
    ) {
        self.id = id
        self.source = source
        self.body = body
        self.receivedAt = receivedAt
        self.isRestored = isRestored
        self.provenance = provenance
        self.attachmentID = attachmentID
    }

    init(id: UUID, source: UUID?, body: String, receivedAt: Date, isRestored: Bool) {
        self.init(
            id: id,
            source: source,
            body: body,
            receivedAt: receivedAt,
            isRestored: isRestored,
            provenance: nil
        )
    }

    var subject: String {
        body.split(whereSeparator: \Character.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "No Subject"
    }

    var preview: String {
        let nonemptyLines = body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let remaining = nonemptyLines.dropFirst().joined(separator: " ")
        return remaining.isEmpty ? body : remaining
    }
}

nonisolated struct MessageProvenance: Codable, Equatable, Sendable {
    let storageMessageID: UUID
    let correlationID: UUID
    let networkID: UUID
    let profileID: UUID
    let sourceDeviceID: UUID
    let destinationDeviceID: UUID
    let sessionID: UUID
    let envelopeCreatedAt: Date
    let receivedAt: Date
    let authorityID: UUID
    let authorityEndpoint: String
    let localCredentialID: UUID
}

nonisolated struct MessageProvenanceContext: Equatable, Sendable {
    let profileID: UUID
    let authorityID: UUID
    let authorityEndpoint: String
    let localCredentialID: UUID
}

struct MessageRecipient: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String

    var address: UUID { id }
}

nonisolated enum MessageFlagColor: String, CaseIterable, Codable, Equatable, Sendable {
    case red
    case orange
    case yellow
    case green
    case blue
    case purple
    case gray
}

nonisolated struct ContextMailboxMetadata: Codable, Equatable, Sendable {
    var outgoingMessages: [OutgoingMessage]
    var recipients: [MessageRecipient]
    var removedRecipientIDs: Set<UUID>
    var readMessageIDs: Set<UUID>
    var flaggedMessageIDs: Set<UUID>
    var messageFlagColors: [UUID: MessageFlagColor]
    var sentReadReceiptIDs: Set<UUID>
    var trashedMessageIDs: Set<UUID>

    private enum CodingKeys: String, CodingKey {
        case outgoingMessages
        case recipients
        case removedRecipientIDs
        case readMessageIDs
        case flaggedMessageIDs
        case messageFlagColors
        case sentReadReceiptIDs
        case trashedMessageIDs
    }

    init(
        outgoingMessages: [OutgoingMessage],
        recipients: [MessageRecipient],
        removedRecipientIDs: Set<UUID>,
        readMessageIDs: Set<UUID>,
        flaggedMessageIDs: Set<UUID>,
        messageFlagColors: [UUID: MessageFlagColor] = [:],
        sentReadReceiptIDs: Set<UUID>,
        trashedMessageIDs: Set<UUID> = []
    ) {
        self.outgoingMessages = outgoingMessages
        self.recipients = recipients
        self.removedRecipientIDs = removedRecipientIDs
        self.readMessageIDs = readMessageIDs
        self.flaggedMessageIDs = flaggedMessageIDs
        self.messageFlagColors = messageFlagColors
        self.sentReadReceiptIDs = sentReadReceiptIDs
        self.trashedMessageIDs = trashedMessageIDs
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outgoingMessages = try container.decode([OutgoingMessage].self, forKey: .outgoingMessages)
        recipients = try container.decode([MessageRecipient].self, forKey: .recipients)
        removedRecipientIDs = try container.decode(Set<UUID>.self, forKey: .removedRecipientIDs)
        readMessageIDs = try container.decode(Set<UUID>.self, forKey: .readMessageIDs)
        flaggedMessageIDs = try container.decode(Set<UUID>.self, forKey: .flaggedMessageIDs)
        messageFlagColors = try container.decodeIfPresent(
            [UUID: MessageFlagColor].self,
            forKey: .messageFlagColors
        ) ?? Dictionary(uniqueKeysWithValues: flaggedMessageIDs.map { ($0, .orange) })
        sentReadReceiptIDs = try container.decode(Set<UUID>.self, forKey: .sentReadReceiptIDs)
        trashedMessageIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .trashedMessageIDs) ?? []
    }

    static let empty = ContextMailboxMetadata(
        outgoingMessages: [],
        recipients: [],
        removedRecipientIDs: [],
        readMessageIDs: [],
        flaggedMessageIDs: [],
        sentReadReceiptIDs: [],
        trashedMessageIDs: []
    )
}

nonisolated enum ContextMailboxMetadataStore {
    private struct Document: Codable {
        static let currentFormatVersion = 1
        let formatVersion: Int
        let metadata: ContextMailboxMetadata
    }

    static func load(from fileURL: URL) throws -> ContextMailboxMetadata {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .empty }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let document = try decoder.decode(Document.self, from: Data(contentsOf: fileURL))
        guard document.formatVersion == Document.currentFormatVersion else {
            throw ContextMailboxMetadataError.unsupportedFormatVersion(document.formatVersion)
        }
        return document.metadata
    }

    static func save(_ metadata: ContextMailboxMetadata, to fileURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Document(
            formatVersion: Document.currentFormatVersion,
            metadata: metadata
        ))
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }
}

nonisolated enum ContextMailboxMetadataError: Error, Equatable, Sendable {
    case unsupportedFormatVersion(Int)
}

nonisolated struct InboxPersistenceFailure: Sendable {
    let message: String
    let attachmentID: UUID
}

/// Attachment-bound store snapshots. This adapter is not yet wired to the UI.
actor InboxSnapshotObserver {
    enum Status: Equatable, Sendable {
        case stopped(UUID)
        case starting(UUID)
        case current(UUID)
        case persistenceUncertain(UUID)
        case capacityExceeded(UUID)
        case retired(UUID)
        case observationEnded(UUID)
    }
    struct Update: Sendable {
        let attachmentID: UUID
        let snapshot: IncomingResultsSnapshot
        let overflowed: Bool
    }
    private var generation = UUID()
    private var owner: PersistentDataState?
    private var observationID: UUID?
    private var task: Task<Void, Never>?
    private var latestUpdate: Update?
    private var continuation: AsyncStream<Update>.Continuation?
    private(set) var status: Status?
    private let beforePublish: @Sendable () async -> Void
    private let afterRegistration: @Sendable () async -> Void
    private let beforeClose: @Sendable () async -> Void

    init(beforePublish: @escaping @Sendable () async -> Void = {},
         afterRegistration: @escaping @Sendable () async -> Void = {},
         beforeClose: @escaping @Sendable () async -> Void = {}) {
        self.beforePublish = beforePublish
        self.afterRegistration = afterRegistration
        self.beforeClose = beforeClose
    }

    func attach(state: PersistentDataState, attachmentID: UUID) async throws -> AsyncStream<Update> {
        let previous = invalidate()
        let current = UUID()
        generation = current
        status = .starting(attachmentID)
        await close(previous)
        guard generation == current, !Task.isCancelled else {
            if generation == current { status = .stopped(attachmentID) }
            throw CancellationError()
        }
        let observation: IncomingResultsObservation
        do { observation = try await state.observeIncomingResults() }
        catch {
            if generation == current {
                switch error {
                case DataPersistenceError.observationCapacityExceeded: status = .capacityExceeded(attachmentID)
                case DataPersistenceError.retired: status = .retired(attachmentID)
                default: status = .observationEnded(attachmentID)
                }
            }
            throw error
        }
        await afterRegistration()
        guard generation == current, !Task.isCancelled else {
            await state.closeIncomingResultsObservation(observation.id)
            if generation == current { status = .stopped(attachmentID) }
            throw CancellationError()
        }
        let (stream, continuation) = AsyncStream<Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.cancel(generation: current) }
        }
        self.owner = state
        observationID = observation.id
        self.continuation = continuation
        task = Task { [weak self] in
            await self?.publish(observation.snapshot, overflowed: false, attachmentID: attachmentID, generation: current)
            var terminal: Status = .observationEnded(attachmentID)
            for await _ in observation.changes {
                guard !Task.isCancelled else { break }
                do {
                    let overflowed = try await state.incomingObservationOverflowed(observation.id)
                    let snapshot = try await state.incomingResultsSnapshot()
                    await self?.publish(snapshot, overflowed: overflowed, attachmentID: attachmentID, generation: current)
                } catch DataPersistenceError.retired { terminal = .retired(attachmentID); break }
                catch { break }
            }
            if !Task.isCancelled {
                do { _ = try await state.incomingResultsSnapshot() }
                catch DataPersistenceError.retired { terminal = .retired(attachmentID) }
                catch { terminal = .observationEnded(attachmentID) }
            }
            await self?.finish(generation: current, state: state, observationID: observation.id, status: terminal)
        }
        return stream
    }

    func latest() -> Update? { latestUpdate }

    func stop() async {
        if let attachment = status?.attachmentID { status = .stopped(attachment) }
        let previous = invalidate()
        await close(previous)
    }

    private func invalidate() -> (PersistentDataState, UUID)? {
        generation = UUID()
        task?.cancel()
        task = nil
        continuation?.finish()
        continuation = nil
        latestUpdate = nil
        let oldOwner = owner
        let oldObservationID = observationID
        owner = nil
        observationID = nil
        if let oldOwner, let oldObservationID { return (oldOwner, oldObservationID) }
        return nil
    }

    private func close(_ previous: (PersistentDataState, UUID)?) async {
        guard let (owner, id) = previous else { return }
        await beforeClose()
        await owner.closeIncomingResultsObservation(id)
    }

    private func cancel(generation: UUID) async {
        guard self.generation == generation else { return }
        await stop()
    }

    private func publish(_ snapshot: IncomingResultsSnapshot, overflowed: Bool,
                         attachmentID: UUID, generation: UUID) async {
        await beforePublish()
        guard self.generation == generation, !Task.isCancelled else { return }
        let update = Update(attachmentID: attachmentID, snapshot: snapshot, overflowed: overflowed)
        status = snapshot.persistenceUncertain ? .persistenceUncertain(attachmentID) : .current(attachmentID)
        latestUpdate = update
        continuation?.yield(update)
    }

    private func finish(generation: UUID, state: PersistentDataState, observationID: UUID, status: Status) async {
        await state.closeIncomingResultsObservation(observationID)
        guard self.generation == generation else { return }
        self.status = status
        self.generation = UUID()
        continuation?.finish()
        continuation = nil
        latestUpdate = nil
        owner = nil
        self.observationID = nil
        task = nil
    }
}

private extension InboxSnapshotObserver.Status {
    var attachmentID: UUID {
        switch self {
        case .stopped(let id), .starting(let id), .current(let id), .persistenceUncertain(let id),
             .capacityExceeded(let id), .retired(let id), .observationEnded(let id): return id
        }
    }
}

enum InboxReplayDiagnostic: Hashable, Sendable {
    case partialMatch, conflict, retainedUnknown, absenceUnknown, uncertain, superseded, capacityExceeded
}

enum InboxMutationError: Error {
    case staleAttachment
}

struct InboxAttachmentToken: Equatable, Sendable {
    fileprivate let epoch: UUID
}

struct InboxReplayDiagnosticSnapshot: Sendable {
    let attachmentID: UUID
    let generation: UUID
    let profileID: UUID
    let networkID: NetworkID?
    let counts: [InboxReplayDiagnostic: UInt64]
}

enum InboxReplayDiagnosticAvailability: Sendable {
    case unavailable
    case active(InboxReplayDiagnosticSnapshot)
    case retired(attachmentID: UUID, generation: UUID, profileID: UUID, networkID: NetworkID?)
}

enum InboxReplayObservationError: Error, Equatable {
    case unavailable, scopeChanged, capacityExceeded, unknownObservation
}

struct InboxReplayObservationState: Sendable {
    let availability: InboxReplayDiagnosticAvailability
    let revision: UUID
    let overflowed: Bool
}

struct InboxReplayObservation: Sendable {
    let id: UUID
    let initial: InboxReplayObservationState
    let changes: AsyncStream<UUID>
}

actor ApplicationMessageInbox {
    private let codec = DataCodec()
    private let loadRecordedResults: @Sendable (PersistentDataState) async -> [StoredDataResult]
    private let afterPersist: (@Sendable () async -> Void)?
    private let onReplayDiagnostic: @Sendable (InboxReplayDiagnostic) -> Void
    private let beforeReplayClassification: (@Sendable () async -> Void)?
    private let betweenReplayInspections: (@Sendable () async -> Void)?
    private let afterHistoryMutation: (@Sendable () async -> Void)?
    private let beforeHistoryMutation: (@Sendable () async -> Void)?

    init(afterPersist: (@Sendable () async -> Void)? = nil,
         onReplayDiagnostic: @escaping @Sendable (InboxReplayDiagnostic) -> Void = { _ in },
         beforeReplayClassification: (@Sendable () async -> Void)? = nil,
         betweenReplayInspections: (@Sendable () async -> Void)? = nil,
         afterHistoryMutation: (@Sendable () async -> Void)? = nil,
         beforeHistoryMutation: (@Sendable () async -> Void)? = nil,
         loadRecordedResults: @escaping @Sendable (PersistentDataState) async -> [StoredDataResult] = { await $0.recordedResults() }) {
        self.afterPersist = afterPersist
        self.onReplayDiagnostic = onReplayDiagnostic
        self.beforeReplayClassification = beforeReplayClassification
        self.betweenReplayInspections = betweenReplayInspections
        self.afterHistoryMutation = afterHistoryMutation
        self.beforeHistoryMutation = beforeHistoryMutation
        self.loadRecordedResults = loadRecordedResults
    }

    private var continuations: [UUID: AsyncStream<IncomingMessage>.Continuation] = [:]
    private var failureContinuations: [UUID: AsyncStream<InboxPersistenceFailure>.Continuation] = [:]
    private var receiptContinuations: [UUID: AsyncStream<LiveReadReceiptEvent>.Continuation] = [:]
    private var knownReceipts: [LiveReadReceipt] = []
    private var receiptOverflow = false
    private let maximumLiveReceipts = 64
    private var dataState: PersistentDataState?
    private var knownMessageIDs: Set<MessageID> = []
    private var pendingRecords: [MessageID: Task<Bool, Never>] = [:]
    private var attachmentGeneration = UUID()
    private var attachmentEpoch = UUID()
    private var provenanceContext: MessageProvenanceContext?
    private(set) var replayClassificationsInFlight = 0
    private let maximumReplayClassifications = 8
    private(set) var replayDiagnosticCounts: [InboxReplayDiagnostic: UInt64] = [:]
    private var replayScope = UUID()
    private var replayDiagnosticAvailability: InboxReplayDiagnosticAvailability = .unavailable
    private var retiringReplayScope: (attachmentID: UUID, generation: UUID)?
    private struct ReplayObserver {
        let continuation: AsyncStream<UUID>.Continuation
        var overflowed = false
    }
    private var replayObservers: [UUID: ReplayObserver] = [:]
    private let maximumReplayObservers = 16
    private var replayRevision = UUID()

    func replayDiagnostics() -> InboxReplayDiagnosticAvailability {
        guard case .active(let snapshot) = replayDiagnosticAvailability else { return replayDiagnosticAvailability }
        return .active(InboxReplayDiagnosticSnapshot(attachmentID: snapshot.attachmentID, generation: snapshot.generation,
            profileID: snapshot.profileID, networkID: snapshot.networkID, counts: replayDiagnosticCounts))
    }

    func observeReplayDiagnostics(attachmentID: UUID, generation: UUID) throws -> InboxReplayObservation {
        guard case .active(let snapshot) = replayDiagnosticAvailability else { throw InboxReplayObservationError.unavailable }
        guard snapshot.attachmentID == attachmentID, snapshot.generation == generation else { throw InboxReplayObservationError.scopeChanged }
        guard replayObservers.count < maximumReplayObservers else { throw InboxReplayObservationError.capacityExceeded }
        let id = UUID()
        let (stream, continuation) = AsyncStream<UUID>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.closeReplayObservation(id) } }
        replayObservers[id] = ReplayObserver(continuation: continuation)
        return InboxReplayObservation(id: id, initial: InboxReplayObservationState(
            availability: replayDiagnostics(), revision: replayRevision, overflowed: false), changes: stream)
    }

    func inspectReplayObservation(_ id: UUID) throws -> InboxReplayObservationState {
        guard let observer = replayObservers[id] else { throw InboxReplayObservationError.unknownObservation }
        return InboxReplayObservationState(availability: replayDiagnostics(), revision: replayRevision, overflowed: observer.overflowed)
    }

    func closeReplayObservation(_ id: UUID) {
        replayObservers.removeValue(forKey: id)?.continuation.finish()
    }

    private func notifyReplayObservers() {
        replayRevision = UUID()
        for id in Array(replayObservers.keys) {
            guard var observer = replayObservers[id] else { continue }
            switch observer.continuation.yield(replayRevision) {
            case .dropped: observer.overflowed = true
            case .terminated: replayObservers.removeValue(forKey: id); continue
            case .enqueued: break
            @unknown default: observer.overflowed = true
            }
            replayObservers[id] = observer
        }
    }

    private func finishReplayObservations() {
        let observers = replayObservers.values
        replayObservers.removeAll()
        for observer in observers { observer.continuation.finish() }
    }

    func retireReplayDiagnostics(attachmentID: UUID, generation: UUID) {
        guard case .active(let snapshot) = replayDiagnosticAvailability,
              snapshot.attachmentID == attachmentID, snapshot.generation == generation else { return }
        replayScope = UUID()
        replayDiagnosticCounts.removeAll()
        replayDiagnosticAvailability = .retired(attachmentID: attachmentID, generation: generation,
                                                  profileID: snapshot.profileID, networkID: snapshot.networkID)
        notifyReplayObservers()
        finishReplayObservations()
    }

    /// Close this scope even when an admitted attachment has not reached the inbox yet.
    func beginReplayDiagnosticsRetirement(attachmentID: UUID, generation: UUID) {
        retiringReplayScope = (attachmentID, generation)
        retireReplayDiagnostics(attachmentID: attachmentID, generation: generation)
    }

    func updates() -> AsyncStream<IncomingMessage> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<IncomingMessage>.makeStream()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    func persistenceFailures() -> AsyncStream<InboxPersistenceFailure> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<InboxPersistenceFailure>.makeStream()
        failureContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeFailureContinuation(id) }
        }
        return stream
    }

    func readReceiptUpdates() -> AsyncStream<LiveReadReceiptEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<LiveReadReceiptEvent>.makeStream(bufferingPolicy: .bufferingNewest(65))
        guard receiptContinuations.count < 16 else {
            continuation.yield(.overflow(attachmentID: attachmentGeneration))
            continuation.finish()
            return stream
        }
        receiptContinuations[id] = continuation
        for receipt in knownReceipts { continuation.yield(.observation(receipt)) }
        if receiptOverflow { continuation.yield(.overflow(attachmentID: attachmentGeneration)) }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeReceiptContinuation(id) }
        }
        return stream
    }

    @discardableResult
    func record(_ envelope: BeakrNetEnvelope) async -> Bool {
        if knownMessageIDs.contains(envelope.messageID) {
            scheduleReplayDiagnostic(envelope)
            return true
        }
        if let pending = pendingRecords[envelope.messageID] { return await pending.value }
        let generation = attachmentGeneration
        let pending = Task { await self.persistAndPublish(envelope, generation: generation) }
        pendingRecords[envelope.messageID] = pending
        let saved = await pending.value
        if attachmentGeneration == generation { pendingRecords.removeValue(forKey: envelope.messageID) }
        return saved
    }

    private func scheduleReplayDiagnostic(_ envelope: BeakrNetEnvelope) {
        guard case .active = replayDiagnosticAvailability else { return }
        guard let state = dataState, let context = provenanceContext else {
            recordReplayDiagnostic(.retainedUnknown)
            return
        }
        guard replayClassificationsInFlight < maximumReplayClassifications else {
            recordReplayDiagnostic(.capacityExceeded)
            return
        }
        replayClassificationsInFlight += 1
        let scope = replayScope
        Task { await classifyReplay(envelope, state: state, context: context, scope: scope) }
    }

    private func classifyReplay(_ envelope: BeakrNetEnvelope, state: PersistentDataState,
                                context: MessageProvenanceContext, scope: UUID) async {
        defer { replayClassificationsInFlight -= 1 }
        if let beforeReplayClassification { await beforeReplayClassification() }
        let classification: InboxReplayDiagnostic
        do {
            let snapshot = try await state.inspectIncomingResult(envelope.messageID)
            if let betweenReplayInspections { await betweenReplayInspections() }
            let current = try await state.inspectIncomingResult(envelope.messageID)
            guard replayScope == scope, dataState === state else { return }
            if snapshot.revision != current.revision {
                classification = .superseded
            } else if snapshot.persistenceUncertain || current.persistenceUncertain {
                classification = .uncertain
            } else if let result = snapshot.result {
                if let metadata = result.applicationMetadata,
                   let provenance = try? JSONDecoder().decode(MessageProvenance.self, from: metadata),
                   let saved = result.response, let message = try? codec.decode(envelope: envelope) {
                    let matches = saved == message && provenance.storageMessageID == envelope.messageID.rawValue
                        && provenance.correlationID == message.correlationID.rawValue
                        && provenance.profileID == context.profileID && provenance.networkID == envelope.networkID.rawValue
                        && provenance.sessionID == envelope.sessionID.rawValue
                        && provenance.sourceDeviceID == envelope.sourceNodeID.rawValue
                        && provenance.destinationDeviceID == envelope.destinationNodeID.rawValue
                    classification = matches ? .partialMatch : .conflict
                } else {
                    classification = .retainedUnknown
                }
            } else {
                classification = .absenceUnknown
            }
        } catch {
            guard replayScope == scope, dataState === state else { return }
            classification = .uncertain
        }
        recordReplayDiagnostic(classification)
    }

    private func recordReplayDiagnostic(_ value: InboxReplayDiagnostic) {
        let previous = replayDiagnosticCounts[value, default: 0]
        replayDiagnosticCounts[value] = previous == UInt64.max ? previous : previous + 1
        if previous != UInt64.max { notifyReplayObservers() }
        onReplayDiagnostic(value)
    }

    private func persistAndPublish(_ envelope: BeakrNetEnvelope, generation: UUID) async -> Bool {
        guard attachmentGeneration == generation else { return false }
        guard let message = try? codec.decode(envelope: envelope),
              message.operation.namespace == "beakr",
              message.operation.name == "text-message" || message.operation.name == "read-receipt" else { return false }
        guard !knownMessageIDs.contains(envelope.messageID) else {
            scheduleReplayDiagnostic(envelope)
            return true
        }
        guard let dataState else {
            reportPersistenceFailure("A received message could not be saved because mailbox storage is not ready.", attachmentID: generation)
            return false
        }
        let receivedAt = Date()
        let provenance = provenanceContext.map {
            MessageProvenance(
                storageMessageID: envelope.messageID.rawValue,
                correlationID: message.correlationID.rawValue,
                networkID: envelope.networkID.rawValue,
                profileID: $0.profileID,
                sourceDeviceID: envelope.sourceNodeID.rawValue,
                destinationDeviceID: envelope.destinationNodeID.rawValue,
                sessionID: envelope.sessionID.rawValue,
                envelopeCreatedAt: envelope.createdAt,
                receivedAt: receivedAt,
                authorityID: $0.authorityID,
                authorityEndpoint: $0.authorityEndpoint,
                localCredentialID: $0.localCredentialID
            )
        }
        do {
            try await dataState.record(StoredDataResult(
                messageID: envelope.messageID,
                idempotencyKey: message.idempotencyKey,
                response: message,
                completedAt: receivedAt,
                applicationMetadata: provenance.flatMap { try? JSONEncoder().encode($0) }
            ))
        } catch {
            reportPersistenceFailure("A received message could not be saved. Check available storage and try again.", attachmentID: generation)
            return false
        }
        if let afterPersist { await afterPersist() }
        // An old profile's successful write must not publish into a newly attached inbox.
        guard attachmentGeneration == generation else { return true }
        knownMessageIDs.insert(envelope.messageID)
        process(
            message,
            source: envelope.sourceNodeID.rawValue,
            receivedAt: receivedAt,
            isRestored: false,
            storageMessageID: envelope.messageID,
            provenance: provenance
        )
        return true
    }

    @discardableResult
    func attach(_ dataState: PersistentDataState, context: MessageProvenanceContext, attachmentID: UUID = UUID(),
                networkID: NetworkID? = nil, diagnosticGeneration: UUID = UUID()) async -> InboxAttachmentToken {
        finishReplayObservations()
        replayRevision = UUID()
        let generation = attachmentID
        attachmentGeneration = generation
        attachmentEpoch = UUID()
        let token = InboxAttachmentToken(epoch: attachmentEpoch)
        pendingRecords.removeAll()
        self.dataState = dataState
        provenanceContext = context
        knownMessageIDs.removeAll()
        replayScope = diagnosticGeneration
        replayDiagnosticCounts.removeAll()
        if let retiring = retiringReplayScope, retiring.attachmentID == attachmentID, retiring.generation == diagnosticGeneration {
            replayScope = UUID()
            replayDiagnosticAvailability = .retired(attachmentID: attachmentID, generation: diagnosticGeneration,
                                                    profileID: context.profileID, networkID: networkID)
        } else {
            replayDiagnosticAvailability = .active(InboxReplayDiagnosticSnapshot(attachmentID: attachmentID,
                generation: diagnosticGeneration, profileID: context.profileID, networkID: networkID, counts: [:]))
        }
        retiringReplayScope = nil
        knownReceipts.removeAll()
        receiptOverflow = false
        let results = await loadRecordedResults(dataState)
        guard attachmentGeneration == generation, attachmentEpoch == token.epoch else { return token }
        for result in results {
            guard let message = result.response,
                  message.operation.namespace == "beakr",
                  knownMessageIDs.insert(result.messageID).inserted else { continue }
            process(
                message,
                source: result.applicationMetadata
                    .flatMap { try? JSONDecoder().decode(MessageProvenance.self, from: $0) }?
                    .sourceDeviceID,
                receivedAt: result.completedAt,
                isRestored: true,
                storageMessageID: result.messageID,
                provenance: result.applicationMetadata.flatMap { try? JSONDecoder().decode(MessageProvenance.self, from: $0) }
            )
        }
        return token
    }

    func clearHistory(expectedAttachmentID: UUID? = nil, token: InboxAttachmentToken? = nil) async throws {
        if let expectedAttachmentID, expectedAttachmentID != attachmentGeneration { throw InboxMutationError.staleAttachment }
        if let token, token.epoch != attachmentEpoch { throw InboxMutationError.staleAttachment }
        let state = dataState
        knownMessageIDs.removeAll()
        knownReceipts.removeAll()
        if let beforeHistoryMutation { await beforeHistoryMutation() }
        do { try await state?.clearRecordedResults() }
        catch {
            if let afterHistoryMutation { await afterHistoryMutation() }
            throw error
        }
        if let afterHistoryMutation { await afterHistoryMutation() }
    }

    func delete(correlationID: UUID, expectedAttachmentID: UUID? = nil, token: InboxAttachmentToken? = nil) async throws {
        if let expectedAttachmentID, expectedAttachmentID != attachmentGeneration { throw InboxMutationError.staleAttachment }
        if let token, token.epoch != attachmentEpoch { throw InboxMutationError.staleAttachment }
        let generation = attachmentGeneration
        let epoch = attachmentEpoch
        guard let dataState else { return }
        guard let result = await dataState.recordedResults().first(where: {
            $0.response?.correlationID.rawValue == correlationID
        }) else { return }
        if let beforeHistoryMutation { await beforeHistoryMutation() }
        do { try await dataState.removeRecordedResult(result.messageID) }
        catch {
            if let afterHistoryMutation { await afterHistoryMutation() }
            throw error
        }
        if let afterHistoryMutation { await afterHistoryMutation() }
        if attachmentGeneration == generation, attachmentEpoch == epoch, self.dataState === dataState { knownMessageIDs.remove(result.messageID) }
    }

    private func removeContinuation(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func removeFailureContinuation(_ id: UUID) {
        failureContinuations.removeValue(forKey: id)
    }

    private func removeReceiptContinuation(_ id: UUID) {
        receiptContinuations.removeValue(forKey: id)
    }

    private func process(
        _ message: DataMessage,
        source: UUID?,
        receivedAt: Date,
        isRestored: Bool,
        storageMessageID: MessageID,
        provenance: MessageProvenance?
    ) {
        switch message.operation.name {
        case "text-message":
            guard let body = String(data: message.body, encoding: .utf8) else { return }
            let incoming = IncomingMessage(
                id: message.correlationID.rawValue,
                source: source,
                body: body,
                receivedAt: receivedAt,
                isRestored: isRestored,
                provenance: provenance,
                attachmentID: attachmentGeneration
            )
            for continuation in continuations.values { continuation.yield(incoming) }
        case "read-receipt":
            // Persisted source fields are not yet verified historical route evidence.
            guard !isRestored, let provenance,
                  let receipt = try? JSONDecoder().decode(MessageReadReceipt.self, from: message.body) else { return }
            let observation = LiveReadReceipt(receipt: receipt, peerID: provenance.sourceDeviceID,
                networkID: provenance.networkID, localNodeID: provenance.destinationDeviceID,
                attachmentID: attachmentGeneration)
            guard !knownReceipts.contains(observation) else { return }
            if knownReceipts.count < maximumLiveReceipts {
                knownReceipts.append(observation)
                for continuation in receiptContinuations.values {
                    if case .dropped = continuation.yield(.observation(observation)) { receiptOverflow = true }
                    if receiptOverflow { continuation.yield(.overflow(attachmentID: attachmentGeneration)) }
                }
            } else {
                receiptOverflow = true
                for continuation in receiptContinuations.values {
                    continuation.yield(.overflow(attachmentID: attachmentGeneration))
                }
            }
        default:
            break
        }
    }

    private func reportPersistenceFailure(_ message: String, attachmentID: UUID) {
        let failure = InboxPersistenceFailure(message: message, attachmentID: attachmentID)
        for continuation in failureContinuations.values { continuation.yield(failure) }
    }
}

nonisolated struct ApplicationDeliveryUpdate: Sendable {
    let correlationID: UUID
    let deliveredAt: Date
    let attachmentID: UUID?
}

nonisolated struct DeliveryCommitDiagnostic: Equatable, Sendable {
    enum Status: Equatable, Sendable { case outcomeCapacity, storageFailure, committed, overflow }
    let correlationID: UUID
    let attachmentID: UUID
    let status: Status
}

actor ApplicationDeliveryUpdates {
    private struct Key: Hashable { let correlationID: UUID; let attachmentID: UUID? }
    private var continuations: [UUID: AsyncStream<ApplicationDeliveryUpdate>.Continuation] = [:]
    private var deliveredCorrelationIDs: [Key: Date] = [:]
    private var diagnosticContinuations: [UUID: (UUID, AsyncStream<DeliveryCommitDiagnostic>.Continuation)] = [:]
    private var outstandingDiagnostics: [Key: DeliveryCommitDiagnostic] = [:]
    private var diagnosticAttachments: Set<UUID> = []
    private var diagnosticOverflow: Set<UUID> = []
    private let diagnosticLimit = 64

    func activateDiagnostics(attachmentID: UUID) -> Bool {
        guard !diagnosticAttachments.contains(attachmentID), diagnosticAttachments.count < 16 else { return false }
        diagnosticAttachments.insert(attachmentID)
        return true
    }

    func retireDiagnostics(attachmentID: UUID) {
        diagnosticAttachments.remove(attachmentID)
        diagnosticOverflow.remove(attachmentID)
        outstandingDiagnostics = outstandingDiagnostics.filter { $0.key.attachmentID != attachmentID }
        let ids = diagnosticContinuations.filter { $0.value.0 == attachmentID }.map(\.key)
        for id in ids { diagnosticContinuations.removeValue(forKey: id)?.1.finish() }
    }

    func diagnostics(attachmentID: UUID) -> AsyncStream<DeliveryCommitDiagnostic> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<DeliveryCommitDiagnostic>.makeStream(bufferingPolicy: .bufferingNewest(65))
        guard diagnosticAttachments.contains(attachmentID), diagnosticContinuations.count < 16 else {
            continuation.yield(.init(correlationID: UUID(), attachmentID: attachmentID, status: .overflow))
            continuation.finish()
            return stream
        }
        diagnosticContinuations[id] = (attachmentID, continuation)
        for diagnostic in outstandingDiagnostics.values where diagnostic.attachmentID == attachmentID {
            continuation.yield(diagnostic)
        }
        if diagnosticOverflow.contains(attachmentID) {
            continuation.yield(.init(correlationID: UUID(), attachmentID: attachmentID, status: .overflow))
        }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeDiagnosticContinuation(id) }
        }
        return stream
    }

    func recordDiagnostic(correlationID: UUID, attachmentID: UUID?, status: DeliveryCommitDiagnostic.Status) {
        guard let attachmentID, diagnosticAttachments.contains(attachmentID) else { return }
        let diagnostic = DeliveryCommitDiagnostic(correlationID: correlationID, attachmentID: attachmentID, status: status)
        let key = Key(correlationID: correlationID, attachmentID: attachmentID)
        if status == .committed {
            outstandingDiagnostics.removeValue(forKey: key)
        } else if outstandingDiagnostics[key] != nil || outstandingDiagnostics.keys.filter({ $0.attachmentID == attachmentID }).count < diagnosticLimit {
            outstandingDiagnostics[key] = diagnostic
        } else {
            diagnosticOverflow.insert(attachmentID)
        }
        for (scope, continuation) in diagnosticContinuations.values where scope == attachmentID {
            if case .dropped = continuation.yield(diagnostic) { diagnosticOverflow.insert(attachmentID) }
            if diagnosticOverflow.contains(attachmentID) {
                continuation.yield(.init(correlationID: UUID(), attachmentID: attachmentID, status: .overflow))
            }
        }
    }

    func updates() -> AsyncStream<ApplicationDeliveryUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ApplicationDeliveryUpdate>.makeStream()
        continuations[id] = continuation
        for (key, deliveredAt) in deliveredCorrelationIDs {
            continuation.yield(ApplicationDeliveryUpdate(correlationID: key.correlationID, deliveredAt: deliveredAt,
                                                         attachmentID: key.attachmentID))
        }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    func recordDelivered(correlationID: UUID, deliveredAt: Date = Date(), attachmentID: UUID? = nil) {
        deliveredCorrelationIDs[Key(correlationID: correlationID, attachmentID: attachmentID)] = deliveredAt
        let update = ApplicationDeliveryUpdate(correlationID: correlationID, deliveredAt: deliveredAt,
                                               attachmentID: attachmentID)
        for continuation in continuations.values { continuation.yield(update) }
    }

    private func removeContinuation(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func removeDiagnosticContinuation(_ id: UUID) {
        diagnosticContinuations.removeValue(forKey: id)
    }
}

enum BeakrMessagingSetupError: Error {
    case notConfigured
}

enum IncomingSnapshotApplyResult: Equatable {
    case applied
    case staleAttachment
    case persistenceUncertain
    case ambiguousCorrelation
}

actor UnconfiguredHostMessagingService: HostMessagingService {
    func send(_ request: HostMessageRequest) async throws {
        throw BeakrMessagingSetupError.notConfigured
    }

    func cancel(correlationID: DataCorrelationID) async throws {
        throw BeakrMessagingSetupError.notConfigured
    }
}

@MainActor
@Observable
final class MessageComposerModel {
    var destinationID: UUID?
    var messageText = ""
    private(set) var outgoingMessages: [OutgoingMessage] = []
    private(set) var incomingMessages: [IncomingMessage] = []
    private(set) var recipients: [MessageRecipient] = []
    private(set) var statusMessage = "Messages are stored securely and delivered over the active network."
    private(set) var receivedFeedbackSequence = 0
    private(set) var communicationActivitySequence = 0
    private(set) var mailboxPersistenceError: String?
    private(set) var deliveryConfirmationWarnings: Set<UUID> = []
    private(set) var deliveryDiagnosticOverflow = false
    private(set) var readReceiptObservationOverflow = false

    private var messagingService: any HostMessagingService
    private let inbox: ApplicationMessageInbox?
    private let deliveryUpdates: ApplicationDeliveryUpdates?
    private let loadPendingEnvelopes: @Sendable (PersistentDataState) async throws -> [BeakrNetEnvelope]
    private var mailboxMetadataURL: URL?
    private var removedRecipientIDs: Set<UUID> = []
    private var activeRecipientIDs: Set<UUID> = []
    private(set) var onlineRecipientIDs: Set<UUID> = []
    private(set) var readMessageIDs: Set<UUID> = []
    private(set) var flaggedMessageIDs: Set<UUID> = []
    private(set) var messageFlagColors: [UUID: MessageFlagColor] = [:]
    private(set) var trashedMessageIDs: Set<UUID> = []
    private var sentReadReceiptIDs: Set<UUID> = []
    private var replyMessage: IncomingMessage?
    var hasReplyContext: Bool { replyMessage != nil }
    private var mailboxGeneration = UUID()
    private var mailboxEpoch = UUID()
    private var inboxAttachmentToken: InboxAttachmentToken?
    private let beforeInboxDeletion: (@Sendable () async -> Void)?
    private var deliveryDiagnosticTask: Task<Void, Never>?
    private var pendingReadReceipts: [LiveReadReceipt] = []
    private let maximumPendingReadReceipts = 64

    init(
        messagingService: any HostMessagingService,
        inbox: ApplicationMessageInbox? = nil,
        deliveryUpdates: ApplicationDeliveryUpdates? = nil,
        mailboxMetadataURL: URL? = nil,
        beforeInboxDeletion: (@Sendable () async -> Void)? = nil,
        loadPendingEnvelopes: @escaping @Sendable (PersistentDataState) async throws -> [BeakrNetEnvelope] = { try await $0.pending() }
    ) {
        self.loadPendingEnvelopes = loadPendingEnvelopes
        self.messagingService = messagingService
        self.inbox = inbox
        self.beforeInboxDeletion = beforeInboxDeletion
        self.deliveryUpdates = deliveryUpdates
        attachMailboxMetadata(fileURL: mailboxMetadataURL)
    }

    func attachMailboxMetadata(fileURL: URL?, attachmentID: UUID = UUID()) {
        deliveryDiagnosticTask?.cancel()
        deliveryConfirmationWarnings.removeAll()
        deliveryDiagnosticOverflow = false
        pendingReadReceipts.removeAll()
        readReceiptObservationOverflow = false
        mailboxGeneration = attachmentID
        mailboxEpoch = UUID()
        inboxAttachmentToken = nil
        if let deliveryUpdates, fileURL != nil {
            deliveryDiagnosticTask = Task { [weak self] in
                let stream = await deliveryUpdates.diagnostics(attachmentID: attachmentID)
                for await diagnostic in stream {
                    guard !Task.isCancelled else { return }
                    self?.acceptDeliveryCommitDiagnostic(diagnostic)
                }
            }
        }
        clearReplyContext()
        mailboxMetadataURL = fileURL
        incomingMessages = []
        let metadata: ContextMailboxMetadata
        do {
            metadata = try fileURL.map(ContextMailboxMetadataStore.load) ?? .empty
            mailboxPersistenceError = nil
        } catch {
            metadata = .empty
            mailboxPersistenceError = "Mailbox metadata could not be opened."
        }
        outgoingMessages = metadata.outgoingMessages
        recipients = metadata.recipients
        removedRecipientIDs = metadata.removedRecipientIDs
        readMessageIDs = metadata.readMessageIDs
        flaggedMessageIDs = metadata.flaggedMessageIDs
        messageFlagColors = metadata.messageFlagColors
        sentReadReceiptIDs = metadata.sentReadReceiptIDs
        trashedMessageIDs = metadata.trashedMessageIDs
        destinationID = nil
        messageText = ""
    }

    func bindInboxAttachment(_ token: InboxAttachmentToken, attachmentID: UUID) {
        guard mailboxGeneration == attachmentID else { return }
        inboxAttachmentToken = token
    }

    /// Applies positive queue or durable delivery evidence to this attachment.
    func reconcileQueuedMessages(state: PersistentDataState, attachmentID: UUID) async {
        guard mailboxGeneration == attachmentID else { return }
        let candidates = outgoingMessages.filter { [.sending, .queued, .sent, .cancelled].contains($0.state) }
        guard !candidates.isEmpty, let pending = try? await loadPendingEnvelopes(state) else { return }
        let codec = DataCodec()
        let queuedIDs = Set(pending.compactMap { envelope -> UUID? in
            guard let message = try? codec.decode(envelope: envelope),
                  message.kind == .message,
                  message.operation.namespace == "beakr",
                  message.operation.name == "text-message" else { return nil }
            return message.correlationID.rawValue
        })
        let outcomes = await state.recordedDeliveryOutcomes()
        guard mailboxGeneration == attachmentID else { return }
        var changed = false
        for index in outgoingMessages.indices {
            let current = outgoingMessages[index]
            guard let original = candidates.first(where: { $0.id == current.id }),
                  current.state == original.state else { continue }
            let matching = outcomes.filter {
                $0.correlationID.rawValue == current.id && $0.destinationNodeID.rawValue == current.destination &&
                (current.provenance == nil || current.provenance?.storageMessageID == $0.messageID.rawValue)
            }
            if matching.count == 1, let outcome = matching.first,
               current.provenance != nil || !queuedIDs.contains(current.id) {
                outgoingMessages[index].state = .delivered
                outgoingMessages[index].deliveredAt = outcome.deliveredAt
                changed = true
            } else if current.state == .sending, queuedIDs.contains(current.id) {
                outgoingMessages[index].state = .queued
                changed = true
            }
        }
        if changed { persistOutgoingMessages() }
    }

    func replaceMessagingService(_ service: any HostMessagingService) {
        messagingService = service
    }

    func observeIncomingMessages() async {
        guard let inbox else { return }
        for await message in await inbox.updates() {
            acceptIncomingMessage(message)
        }
    }

    func acceptIncomingMessage(_ message: IncomingMessage) {
        guard message.attachmentID == mailboxGeneration,
              !incomingMessages.contains(where: { $0.id == message.id }) else { return }
        incomingMessages.insert(message, at: 0)
        if !message.isRestored {
            receivedFeedbackSequence += 1
            communicationActivitySequence += 1
        }
    }

    /// Callers must serialize updates for an attachment. Snapshot replacement
    /// reconciles state only; live feedback remains a separate event path.
    @discardableResult
    func replaceIncomingSnapshot(_ update: InboxSnapshotObserver.Update) -> IncomingSnapshotApplyResult {
        guard update.attachmentID == mailboxGeneration else { return .staleAttachment }
        guard !update.snapshot.persistenceUncertain else { return .persistenceUncertain }
        var byCorrelation: [UUID: MessageID] = [:]
        var messages: [IncomingMessage] = []
        for result in update.snapshot.results {
            guard let message = result.response, message.operation.namespace == "beakr",
                  message.operation.name == "text-message",
                  let body = String(data: message.body, encoding: .utf8) else { continue }
            let correlation = message.correlationID.rawValue
            if let existing = byCorrelation[correlation], existing != result.messageID { return .ambiguousCorrelation }
            byCorrelation[correlation] = result.messageID
            let provenance = result.applicationMetadata.flatMap { try? JSONDecoder().decode(MessageProvenance.self, from: $0) }
            messages.append(IncomingMessage(id: correlation, source: provenance?.sourceDeviceID, body: body,
                receivedAt: result.completedAt, isRestored: true, provenance: provenance, attachmentID: update.attachmentID))
        }
        incomingMessages = Array(messages.reversed())
        return .applied
    }

    func observeMailboxPersistenceFailures() async {
        guard let inbox else { return }
        for await failure in await inbox.persistenceFailures() {
            acceptMailboxPersistenceFailure(failure)
        }
    }

    func acceptMailboxPersistenceFailure(_ failure: InboxPersistenceFailure) {
        guard failure.attachmentID == mailboxGeneration else { return }
        mailboxPersistenceError = failure.message
        statusMessage = failure.message
    }

    func observeDeliveryUpdates() async {
        guard let deliveryUpdates else { return }
        for await update in await deliveryUpdates.updates() { acceptDeliveryUpdate(update) }
    }

    func acceptDeliveryCommitDiagnostic(_ diagnostic: DeliveryCommitDiagnostic) {
        guard diagnostic.attachmentID == mailboxGeneration else { return }
        if diagnostic.status == .overflow {
            deliveryDiagnosticOverflow = true
            deliveryConfirmationWarnings.removeAll()
            return
        }
        guard !deliveryDiagnosticOverflow else { return }
        guard
              outgoingMessages.contains(where: { $0.id == diagnostic.correlationID }) else { return }
        switch diagnostic.status {
        case .outcomeCapacity, .storageFailure:
            deliveryConfirmationWarnings.insert(diagnostic.correlationID)
        case .committed:
            deliveryConfirmationWarnings.remove(diagnostic.correlationID)
        case .overflow:
            break
        }
    }

    func acceptDeliveryUpdate(_ update: ApplicationDeliveryUpdate) {
        guard update.attachmentID == nil || update.attachmentID == mailboxGeneration else { return }
        if updateMessage(id: update.correlationID, state: .delivered, deliveredAt: update.deliveredAt) {
            statusMessage = "Message delivered."
            communicationActivitySequence += 1
        }
    }

    func observeReadReceipts() async {
        guard let inbox else { return }
        for await event in await inbox.readReceiptUpdates() {
            switch event {
            case .observation(let observation): acceptReadReceipt(observation)
            case .overflow(let attachmentID):
                if attachmentID == mailboxGeneration { readReceiptObservationOverflow = true }
            }
        }
    }

    func acceptReadReceipt(_ observation: LiveReadReceipt) {
        let receipt = observation.receipt
        guard observation.attachmentID == mailboxGeneration,
              let index = outgoingMessages.firstIndex(where: { $0.id == receipt.messageID }),
              outgoingMessages[index].destination == observation.peerID,
              outgoingMessages[index].openedAt == nil else { return }
        guard let provenance = outgoingMessages[index].provenance else {
            if pendingReadReceipts.contains(observation) { return }
            guard pendingReadReceipts.count < maximumPendingReadReceipts else {
                readReceiptObservationOverflow = true
                return
            }
            pendingReadReceipts.append(observation)
            return
        }
        guard
              provenance.correlationID == receipt.messageID,
              provenance.networkID == observation.networkID,
              provenance.destinationDeviceID == observation.peerID,
              provenance.sourceDeviceID == observation.localNodeID else { return }
        outgoingMessages[index].openedAt = receipt.openedAt
        if outgoingMessages[index].deliveredAt == nil {
            outgoingMessages[index].deliveredAt = receipt.openedAt
            outgoingMessages[index].state = .delivered
        }
        persistOutgoingMessages()
        statusMessage = "Message opened."
        communicationActivitySequence += 1
    }

    static func unconfigured() -> MessageComposerModel {
        MessageComposerModel(messagingService: UnconfiguredHostMessagingService())
    }

    var canSend: Bool {
        guard let destinationID else { return false }
        return activeRecipientIDs.contains(destinationID) &&
            !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var addressableRecipients: [MessageRecipient] {
        recipients.filter { activeRecipientIDs.contains($0.id) }
    }

    func isAddressable(_ id: UUID) -> Bool {
        activeRecipientIDs.contains(id)
    }

    func outgoingMessages(forKnownNetworkIDs networkIDs: [NetworkID]) -> [OutgoingMessage] {
        let rawNetworkIDs = Set(networkIDs.map(\.rawValue))
        return outgoingMessages.filter { message in
            guard let networkID = message.provenance?.networkID else { return false }
            return rawNetworkIDs.contains(networkID)
        }
    }

    func prepareReply(to message: IncomingMessage) {
        replyMessage = message
        destinationID = message.source.flatMap { activeRecipientIDs.contains($0) ? $0 : nil }
        messageText = ""
    }

    func discardDraft() {
        clearReplyContext()
        destinationID = nil
        messageText = ""
    }

    func clearReplyContext() {
        replyMessage = nil
    }

    func prepareForward(body: String) {
        clearReplyContext()
        destinationID = nil
        messageText = "---------- Forwarded message ----------\n\(body)"
    }

    func prepareResend(to destination: UUID, body: String) {
        clearReplyContext()
        destinationID = activeRecipientIDs.contains(destination) ? destination : nil
        messageText = body
    }

    func synchronizeRecipients(with members: [NetworkMemberSummary]) {
        activeRecipientIDs = Set(members.map(\.id))
        if let destinationID, !activeRecipientIDs.contains(destinationID) {
            self.destinationID = nil
        }
        var changed = false
        for member in members where !removedRecipientIDs.contains(member.id) {
            if let index = recipients.firstIndex(where: { $0.id == member.id }) {
                if !member.isPlaceholderName, recipients[index].name != member.displayName {
                    recipients[index].name = member.displayName
                    changed = true
                }
            } else {
                recipients.append(MessageRecipient(id: member.id, name: member.displayName))
                changed = true
            }
        }
        if changed { persistRecipients() }
    }

    func synchronizeOnlineRecipients(with ids: Set<UUID>) {
        onlineRecipientIDs = ids
    }

    @discardableResult
    func addRecipient(name: String, addressText: String) -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAddress = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, let address = UUID(uuidString: normalizedAddress) else {
            statusMessage = "Enter a friendly name and a valid recipient address."
            return false
        }
        removedRecipientIDs.remove(address)
        if let index = recipients.firstIndex(where: { $0.id == address }) {
            recipients[index].name = trimmedName
        } else {
            recipients.append(MessageRecipient(id: address, name: trimmedName))
        }
        persistRecipients()
        statusMessage = "Recipient saved."
        return true
    }

    func renameRecipient(id: UUID, name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              let index = recipients.firstIndex(where: { $0.id == id }) else { return }
        recipients[index].name = name
        persistRecipients()
    }

    func removeRecipient(id: UUID) {
        recipients.removeAll { $0.id == id }
        removedRecipientIDs.insert(id)
        if destinationID == id { destinationID = nil }
        persistRecipients()
    }

    func displayName(for address: UUID) -> String {
        recipients.first(where: { $0.id == address })?.name ?? address.uuidString
    }

    var unreadIncomingCount: Int {
        incomingMessages.lazy.filter { !self.readMessageIDs.contains($0.id) }.count
    }

    func isRead(_ messageID: UUID) -> Bool { readMessageIDs.contains(messageID) }
    func isFlagged(_ messageID: UUID) -> Bool { flaggedMessageIDs.contains(messageID) }
    func flagColor(for messageID: UUID) -> MessageFlagColor? { messageFlagColors[messageID] }

    func setRead(_ isRead: Bool, messageID: UUID) {
        if isRead { readMessageIDs.insert(messageID) }
        else { readMessageIDs.remove(messageID) }
        persistMailboxMetadata()
    }

    func openIncomingMessage(_ message: IncomingMessage) async {
        let generation = mailboxGeneration
        setRead(true, messageID: message.id)
        guard !sentReadReceiptIDs.contains(message.id), let source = message.source else { return }
        let receipt = MessageReadReceipt(messageID: message.id, openedAt: Date())
        guard let body = try? JSONEncoder().encode(receipt) else { return }
        do {
            try await messagingService.send(HostMessageRequest(
                destination: NodeID(rawValue: source),
                message: DataMessage(
                    kind: .message,
                    operation: DataOperation(namespace: "beakr", name: "read-receipt", version: 1),
                    correlationID: DataCorrelationID(),
                    idempotencyKey: DataIdempotencyKey(),
                    body: body
                )
            ))
            guard mailboxGeneration == generation else { return }
            sentReadReceiptIDs.insert(message.id)
            persistMailboxMetadata()
            communicationActivitySequence += 1
        } catch {
            guard mailboxGeneration == generation else { return }
            statusMessage = "The opened receipt will be retried when this message is opened again."
        }
    }

    func toggleFlag(messageID: UUID) {
        setFlag(flaggedMessageIDs.contains(messageID) ? nil : .orange, messageID: messageID)
    }

    func setFlag(_ color: MessageFlagColor?, messageID: UUID) {
        if let color {
            flaggedMessageIDs.insert(messageID)
            messageFlagColors[messageID] = color
        } else {
            flaggedMessageIDs.remove(messageID)
            messageFlagColors.removeValue(forKey: messageID)
        }
        persistMailboxMetadata()
    }

    func deleteMessageHistory() async {
        let generation = mailboxGeneration
        let epoch = mailboxEpoch
        let token = inboxAttachmentToken
        do {
            if let inbox {
                guard let token else { throw InboxMutationError.staleAttachment }
                if let beforeInboxDeletion { await beforeInboxDeletion() }
                try await inbox.clearHistory(expectedAttachmentID: generation, token: token)
            }
            guard mailboxGeneration == generation, mailboxEpoch == epoch else { return }
            outgoingMessages.removeAll { $0.state == .sent || $0.state == .delivered || $0.state == .failed }
            persistOutgoingMessages()
            incomingMessages.removeAll()
            readMessageIDs.removeAll()
            flaggedMessageIDs.removeAll()
            messageFlagColors.removeAll()
            trashedMessageIDs.formIntersection(outgoingMessages.map(\.id))
            persistMailboxMetadata()
            statusMessage = "Message history deleted. Queued messages were preserved."
        } catch {
            guard mailboxGeneration == generation, mailboxEpoch == epoch else { return }
            statusMessage = "Some stored message history could not be deleted."
        }
    }

    func deleteQueuedMessages() async {
        let generation = mailboxGeneration
        let service = messagingService
        let queuedIDs = outgoingMessages
            .filter { $0.state == .queued || $0.state == .sending }
            .map(\.id)
        var deletedIDs: Set<UUID> = []
        for id in queuedIDs {
            guard mailboxGeneration == generation else { return }
            do {
                try await service.cancel(correlationID: DataCorrelationID(rawValue: id))
                deletedIDs.insert(id)
            } catch {
                continue
            }
        }
        guard mailboxGeneration == generation else { return }
        for id in deletedIDs { updateMessage(id: id, state: .cancelled) }
        trashedMessageIDs.formUnion(deletedIDs)
        persistMailboxMetadata()
        if deletedIDs.count == queuedIDs.count {
            statusMessage = queuedIDs.isEmpty ? "There are no queued messages to move." : "Queued messages moved to Trash."
        } else {
            statusMessage = "Some queued messages could not be deleted."
        }
    }

    func deleteIncomingMessage(id: UUID) async {
        guard incomingMessages.contains(where: { $0.id == id }) else { return }
        trashedMessageIDs.insert(id)
        persistMailboxMetadata()
        statusMessage = "Message moved to Trash."
    }

    func deleteOutgoingMessage(id: UUID) async {
        let generation = mailboxGeneration
        guard let message = outgoingMessages.first(where: { $0.id == id }) else { return }
        if message.state == .queued || message.state == .sending {
            do {
                try await messagingService.cancel(correlationID: DataCorrelationID(rawValue: id))
                guard mailboxGeneration == generation else { return }
                updateMessage(id: id, state: .cancelled)
            } catch {
                guard mailboxGeneration == generation else { return }
                statusMessage = "The queued message could not be cancelled."
                return
            }
        }
        trashedMessageIDs.insert(id)
        persistMailboxMetadata()
        statusMessage = "Message moved to Trash."
    }

    func restoreMessage(id: UUID) {
        guard trashedMessageIDs.remove(id) != nil else { return }
        persistMailboxMetadata()
        statusMessage = "Message restored."
    }

    func permanentlyDeleteIncomingMessage(id: UUID) async {
        let generation = mailboxGeneration
        let epoch = mailboxEpoch
        let token = inboxAttachmentToken
        do {
            if let inbox {
                guard let token else { throw InboxMutationError.staleAttachment }
                if let beforeInboxDeletion { await beforeInboxDeletion() }
                try await inbox.delete(correlationID: id, expectedAttachmentID: generation, token: token)
            }
            guard mailboxGeneration == generation, mailboxEpoch == epoch else { return }
            incomingMessages.removeAll { $0.id == id }
            trashedMessageIDs.remove(id)
            readMessageIDs.remove(id)
            flaggedMessageIDs.remove(id)
            messageFlagColors.removeValue(forKey: id)
            persistMailboxMetadata()
            statusMessage = "Message permanently deleted."
        } catch {
            guard mailboxGeneration == generation, mailboxEpoch == epoch else { return }
            statusMessage = "The message could not be permanently deleted."
        }
    }

    func permanentlyDeleteOutgoingMessage(id: UUID) {
        guard trashedMessageIDs.contains(id) else { return }
        outgoingMessages.removeAll { $0.id == id }
        trashedMessageIDs.remove(id)
        persistMailboxMetadata()
        statusMessage = "Message permanently deleted."
    }

    func send() async {
        let trimmedMessage = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let destinationUUID = destinationID, !trimmedMessage.isEmpty else {
            statusMessage = "Choose a network device and enter a message."
            return
        }

        let generation = mailboxGeneration
        let repliedMessage = replyMessage.flatMap { $0.source == destinationUUID ? $0 : nil }
        let correlationID = DataCorrelationID()
        let outgoing = OutgoingMessage(
            id: correlationID.rawValue,
            destination: destinationUUID,
            body: trimmedMessage,
            state: .sending
        )
        outgoingMessages.insert(outgoing, at: 0)
        persistOutgoingMessages()

        do {
            let request = HostMessageRequest.text(
                    destination: NodeID(rawValue: destinationUUID),
                    body: trimmedMessage,
                    correlationID: correlationID
            )
            var wasSubmitted: Bool?
            if let provenanceService = messagingService as? any OutgoingProvenanceMessagingService {
                let provenance = try await provenanceService.sendWithProvenance(request)
                guard mailboxGeneration == generation, !trashedMessageIDs.contains(correlationID.rawValue) else { return }
                wasSubmitted = provenance.wasSubmitted
                if let index = outgoingMessages.firstIndex(where: { $0.id == correlationID.rawValue }) {
                    outgoingMessages[index].provenance = provenance
                    outgoingMessages[index].deliveryAttemptCount = (outgoingMessages[index].deliveryAttemptCount ?? 0) + 1
                }
            } else {
                try await messagingService.send(request)
                guard mailboxGeneration == generation, !trashedMessageIDs.contains(correlationID.rawValue) else { return }
                if let index = outgoingMessages.firstIndex(where: { $0.id == correlationID.rawValue }) {
                    outgoingMessages[index].deliveryAttemptCount = (outgoingMessages[index].deliveryAttemptCount ?? 0) + 1
                }
            }
            let acceptedState: MessageDeliveryState = (wasSubmitted ?? onlineRecipientIDs.contains(destinationUUID)) ? .sent : .queued
            updateMessage(id: correlationID.rawValue, state: acceptedState)
            messageText = ""
            statusMessage = acceptedState == .sent
                ? "Message sent. Waiting for delivery confirmation."
                : "Message queued for delivery when a route is available."
            let deferredReceipts = pendingReadReceipts.filter { $0.receipt.messageID == correlationID.rawValue }
            pendingReadReceipts.removeAll { $0.receipt.messageID == correlationID.rawValue }
            for observation in deferredReceipts { acceptReadReceipt(observation) }
            // Queue admission, not composer presentation or eventual delivery,
            // establishes that the original message has been read.
            if mailboxGeneration == generation, let repliedMessage {
                clearReplyContext()
                await openIncomingMessage(repliedMessage)
            }
        } catch HostCancellationError.cancelled {
            guard mailboxGeneration == generation else { return }
            updateMessage(id: correlationID.rawValue, state: .cancelled)
            if messageText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedMessage { messageText = "" }
            statusMessage = "Message cancelled locally."
        } catch BeakrMessagingSetupError.notConfigured {
            guard mailboxGeneration == generation else { return }
            recordDeliveryFailure(id: correlationID.rawValue, error: "Messaging is not configured.")
            updateMessage(id: correlationID.rawValue, state: .failed)
            statusMessage = "Messaging is not implemented in this build."
        } catch {
            guard mailboxGeneration == generation else { return }
            recordDeliveryFailure(id: correlationID.rawValue, error: String(describing: error))
            updateMessage(id: correlationID.rawValue, state: .failed)
            let nsError = error as NSError
            BeakrDiagnosticLog.emit("queue admission failed: \(nsError.domain) \(nsError.code) \(nsError.localizedDescription)", level: .failure, logger: BeakrDiagnosticLog.delivery)
            if let runtimeError = error as? ApplicationLANRuntimeError {
                switch runtimeError {
                case .notRunning:
                    statusMessage = "Messaging is not running for the active network. Retry Device Setup."
                case .missingMembershipSnapshot:
                    statusMessage = "The selected device is not in the active network membership. Refresh the network or choose a current device."
                case .localMembershipRemoved:
                    statusMessage = "Membership has been revoked for this device. A new invitation is required to rejoin this network."
                case .missingRevocationSnapshot:
                    statusMessage = "Network trust information is unavailable. Retry Device Setup."
                case .alreadyRunning:
                    statusMessage = "Messaging is already starting. Try again in a moment."
                case .diagnosticCapacity:
                    statusMessage = "Messaging diagnostics are unavailable. Try again later."
                }
            } else {
                statusMessage = "The message could not be queued. Try again after checking network setup."
            }
        }
    }

    private func recordDeliveryFailure(id: UUID, error: String) {
        guard let index = outgoingMessages.firstIndex(where: { $0.id == id }) else { return }
        outgoingMessages[index].deliveryAttemptCount = (outgoingMessages[index].deliveryAttemptCount ?? 0) + 1
        outgoingMessages[index].lastDeliveryFailure = error
        persistOutgoingMessages()
    }

    @discardableResult
    private func updateMessage(id: UUID, state: MessageDeliveryState, deliveredAt: Date? = nil) -> Bool {
        guard let index = outgoingMessages.firstIndex(where: { $0.id == id }) else { return false }
        guard outgoingMessages[index].state != state ||
                (state == .delivered && outgoingMessages[index].deliveredAt == nil) else { return false }
        guard outgoingMessages[index].state != .delivered || state == .delivered else { return false }
        outgoingMessages[index].state = state
        if state == .delivered {
            outgoingMessages[index].deliveredAt = deliveredAt ?? outgoingMessages[index].deliveredAt ?? Date()
        }
        persistOutgoingMessages()
        return true
    }

    private func persistRecipients() {
        persistMailboxMetadata()
    }

    private func persistMailboxMetadata() {
        guard let mailboxMetadataURL else { return }
        do {
            try ContextMailboxMetadataStore.save(currentMailboxMetadata, to: mailboxMetadataURL)
            mailboxPersistenceError = nil
        } catch {
            mailboxPersistenceError = "Mailbox metadata could not be saved."
            statusMessage = "Mailbox metadata could not be saved. Check available storage."
        }
    }

    private func persistOutgoingMessages() {
        persistMailboxMetadata()
    }

    private var currentMailboxMetadata: ContextMailboxMetadata {
        ContextMailboxMetadata(
            outgoingMessages: outgoingMessages,
            recipients: recipients,
            removedRecipientIDs: removedRecipientIDs,
            readMessageIDs: readMessageIDs,
            flaggedMessageIDs: flaggedMessageIDs,
            messageFlagColors: messageFlagColors,
            sentReadReceiptIDs: sentReadReceiptIDs,
            trashedMessageIDs: trashedMessageIDs
        )
    }
}
