import Foundation
import Security
import BeakrNetAuthority
import BeakrNetCore
import BeakrNetEnrollment
import BeakrNetSecurity

/// An observation only; none of these cases authorizes admission or creates material.
nonisolated enum ExistingProfileSecureObservation<Value> {
    case found(Value)
    case absent
    case notInspected
    case accessRestricted(OSStatus)
    case invalid
    case mismatch
    case failure(OSStatus?)
}

/// Uses supplied non-creating lookups so recovery can retain their distinct outcomes.
nonisolated enum ExistingProfileSecureObserver {
    static func identity(expected: NodeID, load: () throws -> NodeIdentity?) -> ExistingProfileSecureObservation<NodeID> {
        do {
            guard let identity = try load() else { return .absent }
            guard identity.nodeID == expected else { return .mismatch }
            return .found(identity.nodeID)
        } catch let error as KeychainNodeIdentityStoreError {
            switch error {
            case .invalidStoredValue: return .invalid
            case .unexpectedStatus(let status): return statusObservation(status)
            }
        } catch {
            return .failure(nil)
        }
    }

    static func credential(metadataAvailable: Bool, load: () throws -> NodeCredential?) -> ExistingProfileSecureObservation<NodeCredential> {
        guard metadataAvailable else { return .notInspected }
        do {
            guard let credential = try load() else { return .absent }
            return .found(credential)
        } catch let error as ProfileKeychainCredentialError {
            switch error {
            case .invalidStoredValue, .noncanonicalStoredValue: return .invalid
            case .profileNetworkMismatch, .profileNodeMismatch: return .mismatch
            case .unexpectedStatus(let status): return statusObservation(status)
            }
        } catch {
            return .failure(nil)
        }
    }

    private static func statusObservation<Value>(_ status: OSStatus) -> ExistingProfileSecureObservation<Value> {
        if status == errSecInteractionNotAllowed || status == errSecNotAvailable {
            return .accessRestricted(status)
        }
        return .failure(status)
    }
}

nonisolated enum ProfileRotationInspection: Equatable, Sendable {
    case noPendingTransaction
    case transactionPresent
    case unknown
}

nonisolated enum ProfileStartupRecoveryReason: Equatable, Sendable {
    case missingLifecycle
    case invalidLifecycle
    case incompleteEnrollment
    case rotationRecoveryRequired
    case rotationStateUnknown
    case missingConfiguration
    case profileMismatch
    case invalidAuthorityBinding
    case networkMismatch
    case nodeMismatch
    case authorityMismatch
    case environmentMismatch
    case credentialMismatch
    case invalidCredential
}

nonisolated enum ProfileStartupConsistency: Equatable, Sendable {
    case consistent
    case recoveryRequired(ProfileStartupRecoveryReason)
}

/// Compares supplied local records without mutating them or granting network admission.
nonisolated enum ProfileStartupConsistencyChecker {
    static func assess(
        profile: NetworkProfile,
        configuration: DevelopmentAuthorityConfiguration?,
        lifecycle: EnrollmentLifecycleRecord?,
        rotation: ProfileRotationInspection,
        now: Date = Date()
    ) -> ProfileStartupConsistency {
        guard let lifecycle else { return .recoveryRequired(.missingLifecycle) }
        do {
            try lifecycle.validate()
        } catch {
            return .recoveryRequired(.invalidLifecycle)
        }
        guard lifecycle.phase == .member, let binding = lifecycle.network else {
            return .recoveryRequired(.incompleteEnrollment)
        }
        switch rotation {
        case .transactionPresent: return .recoveryRequired(.rotationRecoveryRequired)
        case .unknown: return .recoveryRequired(.rotationStateUnknown)
        case .noPendingTransaction: break
        }
        guard lifecycle.installationID == profile.id.rawValue,
              lifecycle.nodeID == profile.localNodeID else { return .recoveryRequired(.profileMismatch) }
        guard binding.networkID == profile.networkID else { return .recoveryRequired(.networkMismatch) }
        guard binding.authorityID == CredentialVerifier.authorityID(for: binding.authorityPublicKey) else {
            return .recoveryRequired(.invalidAuthorityBinding)
        }
        guard let configuration else { return .recoveryRequired(.missingConfiguration) }
        guard configuration.networkID == profile.networkID else { return .recoveryRequired(.networkMismatch) }
        guard configuration.credential.claims.nodeID == profile.localNodeID else {
            return .recoveryRequired(.nodeMismatch)
        }
        guard configuration.authorityPublicKey == binding.authorityPublicKey else {
            return .recoveryRequired(.authorityMismatch)
        }
        guard configuration.credential.claims.environment == binding.environment else {
            return .recoveryRequired(.environmentMismatch)
        }
        guard configuration.credential.claims.credentialID == binding.activeCredentialID else {
            return .recoveryRequired(.credentialMismatch)
        }
        do {
            try CredentialVerifier.verify(configuration.credential,
                trustedAuthorityPublicKey: binding.authorityPublicKey, networkID: binding.networkID,
                environment: binding.environment, now: now)
        } catch {
            return .recoveryRequired(.invalidCredential)
        }
        return .consistent
    }
}
