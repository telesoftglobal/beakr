import Foundation
import CryptoKit
import BeakrNetCore
import BeakrNetSecurity

/// Isolated journal prototype. Its caller must hold exclusive ownership of both
/// this file and the authority ledger for the journal's entire lifetime.
/// It does not establish current membership or authorize issuance or activation.
actor AuthorityRenewalJournal {
    struct Record: Codable, Equatable, Sendable {
        let request: CredentialRenewalRequest
        let response: CredentialRenewalResponse
        let validity: TimeInterval
    }

    private struct Claims: Codable {
        let version: Int
        let networkID: NetworkID
        let environment: String
        let authorityPublicKey: Data
        let records: [Record]
    }

    private struct Snapshot: Codable {
        let claims: Claims
        let signature: Data
    }

    enum Failure: Error, Equatable { case invalidJournal, tooLarge, capacityExceeded, conflict, checkpointMismatch }
    private static let maximumBytes = 4_194_304
    private static let maximumRecords = 256
    private let url: URL
    private let networkID: NetworkID
    private let environment: String
    private let authorityPublicKey: Data
    private let signingKey: P256.Signing.PrivateKey
    private var records: [Record]

    private init(url: URL, networkID: NetworkID, environment: String, authorityPublicKey: Data,
                 signingKey: P256.Signing.PrivateKey, records: [Record]) {
        self.url = url
        self.networkID = networkID
        self.environment = environment
        self.authorityPublicKey = authorityPublicKey
        self.signingKey = signingKey
        self.records = records
    }

    /// A checkpoint must come from independently protected state. This check
    /// alone does not atomically advance that state when appending a record.
    static func open(url: URL, networkID: NetworkID, environment: String,
                     authority: CredentialAuthority, expectedDigest: Data? = nil) throws -> AuthorityRenewalJournal {
        let authorityPublicKey = authority.publicKeyRepresentation
        let signingKey = try P256.Signing.PrivateKey(rawRepresentation: authority.privateKeyRepresentation)
        let records: [Record]
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var data = Data()
            while data.count <= maximumBytes {
                let chunk = try handle.read(upToCount: min(65_536, maximumBytes + 1 - data.count)) ?? Data()
                if chunk.isEmpty { break }
                data.append(chunk)
            }
            guard data.count <= maximumBytes else { throw Failure.tooLarge }
            records = try verifyArtifact(data, networkID: networkID, environment: environment,
                                         authorityPublicKey: authorityPublicKey, expectedDigest: expectedDigest)
        } else {
            guard expectedDigest == nil else { throw Failure.checkpointMismatch }
            records = []
        }
        return AuthorityRenewalJournal(url: url, networkID: networkID, environment: environment,
                                       authorityPublicKey: authorityPublicKey, signingKey: signingKey, records: records)
    }

    /// Authenticates the supplied bytes themselves. A caller that installs
    /// these bytes must still serialize writers and handle durable recovery.
    static func verifyArtifact(_ data: Data, networkID: NetworkID, environment: String,
                               authorityPublicKey: Data, expectedDigest: Data? = nil) throws -> [Record] {
        guard data.count <= maximumBytes else { throw Failure.tooLarge }
        if let expectedDigest, Data(SHA256.hash(data: data)) != expectedDigest {
            throw Failure.checkpointMismatch
        }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.claims.version == 2, snapshot.claims.networkID == networkID,
              snapshot.claims.environment == environment, snapshot.claims.authorityPublicKey == authorityPublicKey,
              snapshot.signature.count <= 80,
              let key = try? P256.Signing.PublicKey(x963Representation: authorityPublicKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: snapshot.signature),
              key.isValidSignature(signature, for: try transcript(snapshot.claims)),
              (try? ProfileMembershipAuthority.canonicalEncoder().encode(snapshot)) == data else {
            throw Failure.invalidJournal
        }
        try verify(snapshot.claims.records, networkID: networkID, environment: environment,
                   authorityPublicKey: authorityPublicKey)
        return snapshot.claims.records
    }

    func allRecords() -> [Record] { records }

    func append(_ record: Record) throws {
        if let existing = records.first(where: { $0.request.requestID == record.request.requestID }) {
            guard existing == record else { throw Failure.conflict }
            return
        }
        guard !records.contains(where: {
            $0.request.credential.claims.credentialID == record.request.credential.claims.credentialID
        }) else { throw Failure.conflict }
        guard records.count < Self.maximumRecords else { throw Failure.capacityExceeded }
        let proposed = (records + [record]).sorted { $0.request.requestID.uuidString < $1.request.requestID.uuidString }
        try Self.verify(proposed, networkID: networkID, environment: environment, authorityPublicKey: authorityPublicKey)
        let claims = Claims(version: 2, networkID: networkID, environment: environment,
                            authorityPublicKey: authorityPublicKey, records: proposed)
        let signature = try signingKey.signature(for: Self.transcript(claims)).derRepresentation
        let data = try ProfileMembershipAuthority.canonicalEncoder().encode(Snapshot(claims: claims, signature: signature))
        guard data.count <= Self.maximumBytes else { throw Failure.tooLarge }
        try data.write(to: url, options: .atomic)
        records = proposed
    }

    private static func transcript(_ claims: Claims) throws -> Data {
        Data("BeakrNet authority renewal journal v2\0".utf8)
            + (try ProfileMembershipAuthority.canonicalEncoder().encode(claims))
    }

    private static func verify(_ records: [Record], networkID: NetworkID, environment: String,
                               authorityPublicKey: Data) throws {
        let ids = records.map { $0.request.requestID }
        let credentials = records.map { $0.request.credential.claims.credentialID }
        guard records.count <= maximumRecords, Set(ids).count == ids.count,
              Set(credentials).count == credentials.count,
              ids == ids.sorted(by: { $0.uuidString < $1.uuidString }) else { throw Failure.invalidJournal }
        for record in records {
            guard record.validity.isFinite, record.validity > 0, record.validity <= 366 * 24 * 60 * 60 else {
                throw Failure.invalidJournal
            }
            let credential = record.request.credential
            let issued = Date(timeIntervalSince1970: TimeInterval(credential.claims.issuedAtMilliseconds) / 1_000)
            try CredentialVerifier.verify(credential, trustedAuthorityPublicKey: authorityPublicKey,
                networkID: networkID, environment: environment, now: issued, allowedClockSkew: 0)
            let replacementIssued = Date(timeIntervalSince1970:
                TimeInterval(record.response.replacement.claims.issuedAtMilliseconds) / 1_000)
            _ = try record.response.verify(for: record.request, trustedAuthorityPublicKey: authorityPublicKey,
                                           revokedCredentialIDs: [], now: replacementIssued)
        }
    }
}
