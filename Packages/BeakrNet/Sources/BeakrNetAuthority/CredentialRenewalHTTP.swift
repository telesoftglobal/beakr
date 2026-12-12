import Foundation

// This transport is intentionally internal and is not registered with the
// authority's production HTTP server. Both peers must authenticate the channel.
enum CredentialRenewalWire {
    static let maximumMessageBytes = 262_144
    static let maximumTrustBytes = 3_200_000
    static let requestPath = "/v1/credential-renewal/request"
    static let confirmPath = "/v1/credential-renewal/confirm"

    enum Error: Swift.Error, Equatable { case invalidMessage, tooLarge, httpStatus(Int) }

    struct Confirmation: Codable, Sendable {
        let request: CredentialRenewalRequest
        let confirmation: CredentialRenewalConfirmation
    }

    static func encode<T: Encodable>(_ value: T, limit: Int) throws -> Data {
        let data = try ProfileMembershipAuthority.canonicalEncoder().encode(value)
        guard data.count <= limit else { throw Error.tooLarge }
        return data
    }

    static func decode<T: Codable>(_ type: T.Type, from data: Data, limit: Int) throws -> T {
        guard data.count <= limit else { throw Error.tooLarge }
        guard let value = try? JSONDecoder().decode(type, from: data),
              let canonical = try? ProfileMembershipAuthority.canonicalEncoder().encode(value),
              canonical == data else { throw Error.invalidMessage }
        return value
    }
}

struct CredentialRenewalHTTPClient: CredentialRenewalTransport {
    let transport: any CertificateEnrollmentHTTPTransport

    func request(_ request: CredentialRenewalRequest, now: Date) async throws -> CredentialRenewalResponse {
        try await send(request, path: CredentialRenewalWire.requestPath,
                       response: CredentialRenewalResponse.self, limit: CredentialRenewalWire.maximumMessageBytes)
    }

    func confirm(_ request: CredentialRenewalRequest, confirmation: CredentialRenewalConfirmation,
                 now: Date) async throws -> CredentialRenewalPublishedTrust {
        try await send(CredentialRenewalWire.Confirmation(request: request, confirmation: confirmation),
                       path: CredentialRenewalWire.confirmPath, response: CredentialRenewalPublishedTrust.self,
                       limit: CredentialRenewalWire.maximumTrustBytes)
    }

    private func send<T: Encodable, U: Codable>(_ value: T, path: String, response: U.Type, limit: Int) async throws -> U {
        let body = try CredentialRenewalWire.encode(value, limit: CredentialRenewalWire.maximumMessageBytes)
        let result = try await transport.send(.init(method: "POST", path: path,
            headers: ["Content-Type": "application/json"], body: body))
        guard result.statusCode == 200 else { throw CredentialRenewalWire.Error.httpStatus(result.statusCode) }
        guard result.headers.contains(where: { $0.key.lowercased() == "content-type" && $0.value == "application/json" }) else {
            throw CredentialRenewalWire.Error.invalidMessage
        }
        return try CredentialRenewalWire.decode(U.self, from: result.body, limit: limit)
    }
}

struct CredentialRenewalHTTPHandler: Sendable {
    let authority: AuthorityTrustStateCoordinator
    let validity: TimeInterval
    let clock: @Sendable () -> Date

    func handle(_ http: CertificateEnrollmentHTTPRequest) async -> CertificateEnrollmentHTTPResponse {
        guard http.path == CredentialRenewalWire.requestPath || http.path == CredentialRenewalWire.confirmPath else {
            return .init(statusCode: 404)
        }
        guard http.method == "POST" else { return .init(statusCode: 405) }
        guard http.headers.contains(where: { $0.key.lowercased() == "content-type" && $0.value == "application/json" }) else {
            return .init(statusCode: 415)
        }
        do {
            let now = clock() // Never accept the client's clock as authority time.
            let data: Data
            if http.path == CredentialRenewalWire.requestPath {
                let request = try CredentialRenewalWire.decode(CredentialRenewalRequest.self, from: http.body,
                                                               limit: CredentialRenewalWire.maximumMessageBytes)
                let response = try await authority.stageRenewal(request, validity: validity, now: now)
                data = try CredentialRenewalWire.encode(response, limit: CredentialRenewalWire.maximumMessageBytes)
            } else {
                let message = try CredentialRenewalWire.decode(CredentialRenewalWire.Confirmation.self, from: http.body,
                                                               limit: CredentialRenewalWire.maximumMessageBytes)
                _ = try await authority.activateRenewal(message.request, confirmation: message.confirmation, now: now)
                let trust = try await authority.renewalPublishedTrust(message.request, confirmation: message.confirmation, now: now)
                data = try CredentialRenewalWire.encode(trust, limit: CredentialRenewalWire.maximumTrustBytes)
            }
            return .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: data)
        } catch CredentialRenewalWire.Error.tooLarge {
            return .init(statusCode: 413)
        } catch CredentialRenewalWire.Error.invalidMessage {
            return .init(statusCode: 400)
        } catch AuthorityTrustStateError.renewalConflict {
            return .init(statusCode: 409)
        } catch AuthorityTrustStateError.renewalCapacityExceeded {
            return .init(statusCode: 503)
        } catch is CredentialVerificationError {
            return .init(statusCode: 403)
        } catch is CredentialRenewalRequest.Error {
            return .init(statusCode: 403)
        } catch is CredentialRenewalResponse.Error {
            return .init(statusCode: 403)
        } catch is CredentialRenewalConfirmation.Error {
            return .init(statusCode: 403)
        } catch is RenewalCandidateVerifier.Error {
            return .init(statusCode: 403)
        } catch {
            // Do not expose verification or storage details to the caller.
            return .init(statusCode: 500)
        }
    }
}
