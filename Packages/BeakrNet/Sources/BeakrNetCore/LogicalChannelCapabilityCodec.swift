import Foundation

/// Wire messages only; callers must bind them to an authenticated route and enforce negotiation state.
public enum LogicalChannelCapabilityMessage: Equatable, Sendable {
    case offer(nonce: UUID, versions: [UInt16])
    case confirmation(senderNonce: UUID, receiverNonce: UUID, version: UInt16)
}

public enum LogicalChannelCapabilityCodecError: Error, Equatable, Sendable {
    case wrongEnvelope, oversized, malformed, unsupportedVersion, invalidMessage, noncanonical
}

public struct LogicalChannelCapabilityCodec: Sendable {
    public static let payloadType = "application/vnd.beakrnet.logical-channel-capability+json"
    public static let maximumPayloadBytes = 512
    public static let maximumVersions = 8

    private struct Wire: Codable {
        let wireVersion: UInt16
        let kind: String
        let nonce: UUID?
        let versions: [UInt16]?
        let senderNonce: UUID?
        let receiverNonce: UUID?
        let version: UInt16?
    }

    public init() {}

    public func encode(_ message: LogicalChannelCapabilityMessage) throws -> Data {
        let wire: Wire
        switch message {
        case .offer(let nonce, let versions):
            guard valid(nonce), !versions.isEmpty, versions.count <= Self.maximumVersions,
                  versions.allSatisfy({ $0 > 0 }), versions == Array(Set(versions)).sorted() else {
                throw LogicalChannelCapabilityCodecError.invalidMessage
            }
            wire = Wire(wireVersion: 1, kind: "offer", nonce: nonce, versions: versions,
                        senderNonce: nil, receiverNonce: nil, version: nil)
        case .confirmation(let sender, let receiver, let version):
            guard valid(sender), valid(receiver), sender != receiver, version > 0 else {
                throw LogicalChannelCapabilityCodecError.invalidMessage
            }
            wire = Wire(wireVersion: 1, kind: "confirmation", nonce: nil, versions: nil,
                        senderNonce: sender, receiverNonce: receiver, version: version)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(wire)
        guard data.count <= Self.maximumPayloadBytes else { throw LogicalChannelCapabilityCodecError.oversized }
        return data
    }

    public func decode(envelope: BeakrNetEnvelope) throws -> LogicalChannelCapabilityMessage {
        guard envelope.schemaVersion == BeakrNetEnvelope.currentSchemaVersion,
              envelope.channel == .data, envelope.representation == .full,
              envelope.deliveryPolicy == DeliveryPolicy(durability: .ephemeral),
              envelope.payloadType == Self.payloadType else { throw LogicalChannelCapabilityCodecError.wrongEnvelope }
        let data = envelope.payload
        guard data.count <= Self.maximumPayloadBytes else { throw LogicalChannelCapabilityCodecError.oversized }
        let wire: Wire
        do { wire = try JSONDecoder().decode(Wire.self, from: data) }
        catch { throw LogicalChannelCapabilityCodecError.malformed }
        guard wire.wireVersion == 1 else { throw LogicalChannelCapabilityCodecError.unsupportedVersion }
        let message: LogicalChannelCapabilityMessage
        switch (wire.kind, wire.nonce, wire.versions, wire.senderNonce, wire.receiverNonce, wire.version) {
        case ("offer", .some(let nonce), .some(let versions), nil, nil, nil):
            message = .offer(nonce: nonce, versions: versions)
        case ("confirmation", nil, nil, .some(let sender), .some(let receiver), .some(let version)):
            message = .confirmation(senderNonce: sender, receiverNonce: receiver, version: version)
        default:
            throw LogicalChannelCapabilityCodecError.invalidMessage
        }
        guard try encode(message) == data else { throw LogicalChannelCapabilityCodecError.noncanonical }
        return message
    }

    private func valid(_ nonce: UUID) -> Bool {
        nonce.uuidString != "00000000-0000-0000-0000-000000000000"
    }
}
