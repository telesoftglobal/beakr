import Foundation
import BeakrNetCore

/// A received item. The route owner is responsible for authenticating the peer
/// and authorizing the channel before supplying this record.
public struct ContextChannelRecord: Codable, Equatable, Sendable {
    public let networkID: NetworkID
    public let sourceNodeID: NodeID
    public let channelID: UUID
    public let messageID: UUID
    public let body: Data
    public let receivedAt: Date

    public init(networkID: NetworkID, sourceNodeID: NodeID, channelID: UUID,
                messageID: UUID, body: Data, receivedAt: Date) {
        self.networkID = networkID; self.sourceNodeID = sourceNodeID
        self.channelID = channelID; self.messageID = messageID
        self.body = body; self.receivedAt = receivedAt
    }
}

public enum ContextChannelStoreError: Error, Equatable, Sendable {
    case contextMismatch, storeMismatch, networkMismatch, peerMismatch, profileNotAttached
    case unsupportedVersion, invalidSnapshot, capacity, tooLarge, conflict, retired, persistenceUncertain
}

public enum ContextChannelStoreResult: Equatable, Sendable { case inserted, alreadyPresent }

/// A single-owner snapshot writer. Callers must hold the Context ownership lease
/// until retirement and must not open another writer for the same file.
public actor ContextChannelStore {
    private struct Snapshot: Codable {
        let version: Int
        let contextID: ContextID
        let storeID: StoreID
        let records: [ContextChannelRecord]
    }
    private struct Key: Hashable {
        let network: NetworkID
        let source: NodeID
        let channel: UUID
        let message: UUID
        init(_ record: ContextChannelRecord) {
            network = record.networkID; source = record.sourceNodeID
            channel = record.channelID; message = record.messageID
        }
    }

    private let fileURL: URL
    private let contextID: ContextID
    private let storeID: StoreID
    private let networkID: NetworkID
    private let maximumRecords: Int
    private let maximumBodyBytes: Int
    private let maximumTotalBodyBytes: Int
    private let maximumSnapshotBytes: Int
    private var records: [ContextChannelRecord]
    private var retired = false
    private var uncertain = false

    private init(fileURL: URL, context: ContextRecord, networkID: NetworkID, maximumRecords: Int,
                 maximumBodyBytes: Int, maximumTotalBodyBytes: Int, maximumSnapshotBytes: Int,
                 records: [ContextChannelRecord]) {
        self.fileURL = fileURL; contextID = context.id; storeID = context.messageStoreID
        self.networkID = networkID; self.maximumRecords = maximumRecords
        self.maximumBodyBytes = maximumBodyBytes; self.maximumTotalBodyBytes = maximumTotalBodyBytes
        self.maximumSnapshotBytes = maximumSnapshotBytes; self.records = records
    }

    /// The Context and profile association must come from trusted local ownership,
    /// not from received data. This method does not acquire a filesystem lease.
    public static func open(fileURL: URL, context: ContextRecord, profileID: NetworkProfileID,
                            networkID: NetworkID, maximumRecords: Int = 1024,
                            maximumBodyBytes: Int = 8192, maximumTotalBodyBytes: Int = 1_048_576,
                            maximumSnapshotBytes: Int = 2_097_152) throws -> ContextChannelStore {
        precondition(maximumRecords > 0 && maximumBodyBytes > 0 && maximumTotalBodyBytes > 0 && maximumSnapshotBytes > 0 && maximumSnapshotBytes < Int.max)
        guard context.attachedProfileIDs.contains(profileID) else { throw ContextChannelStoreError.profileNotAttached }
        guard context.knownNetworkIDs.contains(networkID) else { throw ContextChannelStoreError.networkMismatch }
        var records: [ContextChannelRecord] = []
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var bytes = Data()
            while let chunk = try handle.read(upToCount: min(65536, maximumSnapshotBytes - bytes.count + 1)), !chunk.isEmpty {
                guard chunk.count <= maximumSnapshotBytes - bytes.count else { throw ContextChannelStoreError.tooLarge }
                bytes.append(chunk)
            }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: bytes)
            guard snapshot.version == 1 else { throw ContextChannelStoreError.unsupportedVersion }
            guard snapshot.contextID == context.id else { throw ContextChannelStoreError.contextMismatch }
            guard snapshot.storeID == context.messageStoreID else { throw ContextChannelStoreError.storeMismatch }
            records = snapshot.records
            guard records.count <= maximumRecords,
                  Set(records.map(Key.init)).count == records.count,
                  records.allSatisfy({ context.knownNetworkIDs.contains($0.networkID) && $0.body.count <= maximumBodyBytes }),
                  records.reduce(0, { $0 + $1.body.count }) <= maximumTotalBodyBytes else { throw ContextChannelStoreError.invalidSnapshot }
        }
        return ContextChannelStore(fileURL: fileURL, context: context, networkID: networkID,
            maximumRecords: maximumRecords, maximumBodyBytes: maximumBodyBytes,
            maximumTotalBodyBytes: maximumTotalBodyBytes, maximumSnapshotBytes: maximumSnapshotBytes, records: records)
    }

    public func snapshot() throws -> [ContextChannelRecord] {
        guard !retired else { throw ContextChannelStoreError.retired }
        guard !uncertain else { throw ContextChannelStoreError.persistenceUncertain }
        return records
    }

    /// The trusted route supplies its authenticated peer separately from the record.
    /// A successful write is not a remote receipt or a power-loss durability claim.
    public func record(_ item: ContextChannelRecord, authenticatedPeer: NodeID) throws -> ContextChannelStoreResult {
        guard !retired else { throw ContextChannelStoreError.retired }
        guard !uncertain else { throw ContextChannelStoreError.persistenceUncertain }
        guard item.networkID == networkID else { throw ContextChannelStoreError.networkMismatch }
        guard item.sourceNodeID == authenticatedPeer else { throw ContextChannelStoreError.peerMismatch }
        guard item.body.count <= maximumBodyBytes else { throw ContextChannelStoreError.tooLarge }
        if let existing = records.first(where: { Key($0) == Key(item) }) {
            guard existing.body == item.body else { throw ContextChannelStoreError.conflict }
            return .alreadyPresent
        }
        guard records.count < maximumRecords,
              item.body.count <= maximumTotalBodyBytes - records.reduce(0, { $0 + $1.body.count }) else { throw ContextChannelStoreError.capacity }
        let next = records + [item]
        let bytes = try JSONEncoder().encode(Snapshot(version: 1, contextID: contextID, storeID: storeID, records: next))
        guard bytes.count <= maximumSnapshotBytes else { throw ContextChannelStoreError.capacity }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: fileURL, options: .atomic)
        } catch {
            uncertain = true
            throw error
        }
        records = next
        return .inserted
    }

    /// Serialized with record(): earlier actor operations finish first; later writes fail.
    public func retire() { retired = true }
}
