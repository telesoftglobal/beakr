import Foundation

/// Wire values only. Authentication, permissions and channel state belong to the caller.
public enum LogicalDataChannelMessage: Equatable, Sendable {
    case open(channel: UUID, request: UUID)
    case opened(channel: UUID, request: UUID)
    case data(channel: UUID, message: UUID, body: Data)
    case close(channel: UUID, request: UUID)
    case closed(channel: UUID, request: UUID)
    case reconcile(channel: UUID, request: UUID)
    case reconciled(channel: UUID, request: UUID)
    case rejected(channel: UUID, request: UUID, reason: Rejection)

    public enum Rejection: String, Codable, Sendable {
        case unauthorized, unavailable, capacity, unknown, conflict
    }
}

public enum LogicalDataChannelCodecError: Error, Equatable, Sendable {
    case wrongEnvelope, oversized, malformed, unsupportedVersion, invalidMessage, noncanonical
}

public struct LogicalDataChannelFrame: Equatable, Sendable {
    public let binding: Data
    public let message: LogicalDataChannelMessage
}

public struct LogicalDataChannelCodec: Sendable {
    public static let payloadType = "application/vnd.beakrnet.logical-data-channel+json"
    public static let maximumPayloadBytes = 16_384
    public static let maximumBodyBytes = 8_192

    private struct Wire: Codable {
        let wireVersion: UInt16
        let kind: String
        let channel: UUID
        let operation: UUID
        let binding: Data
        let body: Data?
        let reason: LogicalDataChannelMessage.Rejection?
    }

    public init() {}

    public func encode(_ message: LogicalDataChannelMessage, binding: Data) throws -> Data {
        guard binding.count == 32 else { throw LogicalDataChannelCodecError.invalidMessage }
        let wire: Wire
        switch message {
        case .open(let c, let r): wire = make("open", c, r, binding)
        case .opened(let c, let r): wire = make("opened", c, r, binding)
        case .data(let c, let m, let body):
            guard body.count <= Self.maximumBodyBytes else { throw LogicalDataChannelCodecError.oversized }
            wire = Wire(wireVersion: 2, kind: "data", channel: c, operation: m, binding: binding, body: body, reason: nil)
        case .close(let c, let r): wire = make("close", c, r, binding)
        case .closed(let c, let r): wire = make("closed", c, r, binding)
        case .reconcile(let c, let r): wire = make("reconcile", c, r, binding)
        case .reconciled(let c, let r): wire = make("reconciled", c, r, binding)
        case .rejected(let c, let r, let reason):
            wire = Wire(wireVersion: 2, kind: "rejected", channel: c, operation: r, binding: binding, body: nil, reason: reason)
        }
        guard valid(wire.channel), valid(wire.operation) else { throw LogicalDataChannelCodecError.invalidMessage }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(wire)
        guard bytes.count <= Self.maximumPayloadBytes else { throw LogicalDataChannelCodecError.oversized }
        return bytes
    }

    public func decode(envelope: BeakrNetEnvelope) throws -> LogicalDataChannelFrame {
        guard envelope.schemaVersion == BeakrNetEnvelope.currentSchemaVersion, envelope.channel == .data,
              envelope.representation == .full, envelope.deliveryPolicy == DeliveryPolicy(durability: .ephemeral),
              envelope.payloadType == Self.payloadType else { throw LogicalDataChannelCodecError.wrongEnvelope }
        guard envelope.payload.count <= Self.maximumPayloadBytes else { throw LogicalDataChannelCodecError.oversized }
        let wire: Wire
        do { wire = try JSONDecoder().decode(Wire.self, from: envelope.payload) }
        catch { throw LogicalDataChannelCodecError.malformed }
        guard wire.wireVersion == 2 else { throw LogicalDataChannelCodecError.unsupportedVersion }
        let c = wire.channel, r = wire.operation
        let result: LogicalDataChannelMessage
        switch (wire.kind, wire.body, wire.reason) {
        case ("open", nil, nil): result = .open(channel: c, request: r)
        case ("opened", nil, nil): result = .opened(channel: c, request: r)
        case ("data", .some(let body), nil): result = .data(channel: c, message: r, body: body)
        case ("close", nil, nil): result = .close(channel: c, request: r)
        case ("closed", nil, nil): result = .closed(channel: c, request: r)
        case ("reconcile", nil, nil): result = .reconcile(channel: c, request: r)
        case ("reconciled", nil, nil): result = .reconciled(channel: c, request: r)
        case ("rejected", nil, .some(let reason)): result = .rejected(channel: c, request: r, reason: reason)
        default: throw LogicalDataChannelCodecError.invalidMessage
        }
        guard try encode(result, binding: wire.binding) == envelope.payload else { throw LogicalDataChannelCodecError.noncanonical }
        return LogicalDataChannelFrame(binding: wire.binding, message: result)
    }

    private func make(_ kind: String, _ channel: UUID, _ operation: UUID, _ binding: Data) -> Wire {
        Wire(wireVersion: 2, kind: kind, channel: channel, operation: operation, binding: binding, body: nil, reason: nil)
    }

    private func valid(_ id: UUID) -> Bool { id.uuidString != "00000000-0000-0000-0000-000000000000" }
}
