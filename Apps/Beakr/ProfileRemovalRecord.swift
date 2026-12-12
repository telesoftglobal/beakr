import Foundation
import BeakrNetCore

/// Parsed evidence only. This record never authorizes cleanup or network admission.
nonisolated struct ProfileRemovalRecord: Codable, Equatable, Sendable {
    enum Disposition: String, Codable, Sendable { case retainContext, deleteContext }
    enum ArchiveReason: String, Codable, Sendable { case none, membershipRevoked }
    enum Phase: String, Codable, Sendable { case prepared, profileRemoved, contextResolved, completed }
    enum Scope: String, Codable, Sendable { case profileCredentials, profileData }

    struct ContextBinding: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case absent, present }
        let kind: Kind
        let contextID: UUID?
        let storeID: UUID?
        let networkID: UUID?
        let attachedProfileID: UUID?
    }

    let version: Int
    let operationID: UUID
    let storageDomainID: UUID
    let profileID: UUID
    let networkID: UUID
    let nodeID: UUID
    let context: ContextBinding
    let disposition: Disposition
    let archiveReason: ArchiveReason
    let scopes: [Scope]
    let phase: Phase
    let revision: UInt64
    let completed: Bool
}

nonisolated enum ProfileRemovalRecordError: Error, Equatable {
    case tooLarge
    case malformed
    case noncanonical
    case unsupportedVersion(Int)
    case slotMismatch
    case domainMismatch
    case invalidBinding
    case invalidScope
    case invalidProgress
}

/// An observation is supplied by the caller under its own coordination; unknown is not absent.
nonisolated enum ProfileRemovalObserved<Value: Sendable>: Sendable {
    case present(Value)
    case absent
    case unknown
}

nonisolated enum ProfileRemovalBindingAssessment: Equatable {
    case consistent
    case conflict
    case unknown
}

nonisolated enum ProfileRemovalTransitionError: Error, Equatable {
    case invalidRecord
    case staleRevision
    case revisionExhausted
    case identityOrScopeChanged
    case invalidPhase
}

/// Pure comparison only: callers must independently coordinate and persist changes.
nonisolated enum ProfileRemovalTransitionValidator {
    static func validate(from current: ProfileRemovalRecord, to proposed: ProfileRemovalRecord,
                         expectedRevision: UInt64) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        for record in [current, proposed] {
            do {
                _ = try ProfileRemovalRecordReader.parse(encoder.encode(record),
                    expectedOperationID: record.operationID, expectedStorageDomainID: record.storageDomainID)
            } catch { throw ProfileRemovalTransitionError.invalidRecord }
        }
        guard current.revision == expectedRevision else { throw ProfileRemovalTransitionError.staleRevision }
        guard current.revision < UInt64.max else { throw ProfileRemovalTransitionError.revisionExhausted }
        guard proposed.revision == current.revision + 1 else { throw ProfileRemovalTransitionError.staleRevision }
        guard current.version == proposed.version, current.operationID == proposed.operationID,
              current.storageDomainID == proposed.storageDomainID, current.profileID == proposed.profileID,
              current.networkID == proposed.networkID, current.nodeID == proposed.nodeID,
              current.context == proposed.context, current.disposition == proposed.disposition,
              current.archiveReason == proposed.archiveReason, current.scopes == proposed.scopes else {
            throw ProfileRemovalTransitionError.identityOrScopeChanged
        }
        switch (current.phase, proposed.phase) {
        case (.prepared, .profileRemoved), (.profileRemoved, .contextResolved), (.contextResolved, .completed):
            break
        default:
            throw ProfileRemovalTransitionError.invalidPhase
        }
    }
}

nonisolated enum ProfileRemovalRecordReader {
    static let maximumBytes = 16 * 1_024

    static func read(at url: URL, expectedOperationID: UUID, expectedStorageDomainID: UUID) throws -> ProfileRemovalRecord {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maximumBytes {
            let chunk = try handle.read(upToCount: min(4_096, maximumBytes + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return try parse(data, expectedOperationID: expectedOperationID, expectedStorageDomainID: expectedStorageDomainID)
    }

    static func parse(_ data: Data, expectedOperationID: UUID, expectedStorageDomainID: UUID) throws -> ProfileRemovalRecord {
        guard data.count <= maximumBytes else { throw ProfileRemovalRecordError.tooLarge }
        let record: ProfileRemovalRecord
        do { record = try JSONDecoder().decode(ProfileRemovalRecord.self, from: data) }
        catch { throw ProfileRemovalRecordError.malformed }
        guard record.version == 1 else { throw ProfileRemovalRecordError.unsupportedVersion(record.version) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard try encoder.encode(record) == data else { throw ProfileRemovalRecordError.noncanonical }
        guard record.operationID == expectedOperationID else { throw ProfileRemovalRecordError.slotMismatch }
        guard record.storageDomainID == expectedStorageDomainID else { throw ProfileRemovalRecordError.domainMismatch }
        switch record.context.kind {
        case .absent:
            guard record.context.contextID == nil, record.context.storeID == nil,
                  record.context.networkID == nil, record.context.attachedProfileID == nil else {
                throw ProfileRemovalRecordError.invalidBinding
            }
        case .present:
            guard record.context.contextID != nil, record.context.storeID != nil,
                  record.context.networkID == record.networkID,
                  record.context.attachedProfileID == record.profileID else {
                throw ProfileRemovalRecordError.invalidBinding
            }
        }
        guard record.scopes == [.profileData] || record.scopes == [.profileCredentials, .profileData],
              record.disposition == .retainContext || record.archiveReason == .none else {
            throw ProfileRemovalRecordError.invalidScope
        }
        guard record.completed == (record.phase == .completed) else { throw ProfileRemovalRecordError.invalidProgress }
        return record
    }

    /// Does not authorize removal or establish that absent artifacts were safely removed.
    static func assess(_ record: ProfileRemovalRecord,
                       profile: ProfileRemovalObserved<NetworkProfile>,
                       context: ProfileRemovalObserved<ContextRecord>) -> ProfileRemovalBindingAssessment {
        switch profile {
        case .unknown: return .unknown
        case .present(let value):
            guard value.id.rawValue == record.profileID, value.networkID.rawValue == record.networkID,
                  value.localNodeID.rawValue == record.nodeID else { return .conflict }
        case .absent: break
        }
        switch (record.context.kind, context) {
        case (_, .unknown): return .unknown
        case (.absent, .absent): return .consistent
        case (.absent, .present): return .conflict
        case (.present, .absent): return .unknown
        case (.present, .present(let value)):
            guard value.id.rawValue == record.context.contextID,
                  value.messageStoreID.rawValue == record.context.storeID,
                  value.knownNetworkIDs.contains(where: { $0.rawValue == record.networkID }) else {
                return .conflict
            }
            let otherAttachments = value.attachedProfileIDs.filter { $0.rawValue != record.profileID }
            guard otherAttachments.isEmpty else { return .conflict }
            if record.phase == .prepared,
               !value.attachedProfileIDs.contains(where: { $0.rawValue == record.profileID }) { return .conflict }
            return .consistent
        }
    }
}
