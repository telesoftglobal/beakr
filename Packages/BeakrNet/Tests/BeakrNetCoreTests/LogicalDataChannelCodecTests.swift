import Foundation
import Testing
@testable import BeakrNetCore

@Suite("Logical Data channel codec")
struct LogicalDataChannelCodecTests {
    @Test("All lifecycle and data messages survive canonical encoding")
    func roundTrips() throws {
        let c = UUID(), r = UUID()
        let messages: [LogicalDataChannelMessage] = [
            .open(channel: c, request: r), .opened(channel: c, request: r),
            .data(channel: c, message: r, body: Data("hello".utf8)),
            .close(channel: c, request: r), .closed(channel: c, request: r),
            .reconcile(channel: c, request: r), .reconciled(channel: c, request: r),
            .rejected(channel: c, request: r, reason: .unauthorized)
        ]
        let codec = LogicalDataChannelCodec()
        let binding = Data(repeating: 0x42, count: 32)
        for message in messages {
            let payload = try codec.encode(message, binding: binding)
            let envelope = BeakrNetEnvelope(networkID: NetworkID(), sessionID: SessionID(), sourceNodeID: NodeID(),
                destinationNodeID: NodeID(), sequenceNumber: 1, channel: .data,
                deliveryPolicy: DeliveryPolicy(durability: .ephemeral), payloadType: LogicalDataChannelCodec.payloadType, payload: payload)
            let decoded = try codec.decode(envelope: envelope)
            #expect(decoded.message == message)
            #expect(decoded.binding == binding)
        }
    }

    @Test("Resource and canonical constraints fail closed")
    func invalid() throws {
        let codec = LogicalDataChannelCodec(), c = UUID(), r = UUID()
        let binding = Data(repeating: 0x42, count: 32)
        #expect(throws: LogicalDataChannelCodecError.oversized) {
            try codec.encode(.data(channel: c, message: r, body: Data(count: 8_193)), binding: binding)
        }
        #expect(throws: LogicalDataChannelCodecError.invalidMessage) {
            try codec.encode(.open(channel: c, request: r), binding: Data(count: 31))
        }
        let encoded = try codec.encode(.open(channel: c, request: r), binding: binding)
        func envelope(_ data: Data, policy: DeliveryPolicy = DeliveryPolicy(durability: .ephemeral)) -> BeakrNetEnvelope {
            BeakrNetEnvelope(networkID: NetworkID(), sessionID: SessionID(), sourceNodeID: NodeID(), destinationNodeID: NodeID(),
                sequenceNumber: 1, channel: .data, deliveryPolicy: policy, payloadType: LogicalDataChannelCodec.payloadType, payload: data)
        }
        #expect(throws: LogicalDataChannelCodecError.noncanonical) { try codec.decode(envelope: envelope(Data(" ".utf8) + encoded)) }
        #expect(throws: LogicalDataChannelCodecError.wrongEnvelope) { try codec.decode(envelope: envelope(encoded, policy: .standard)) }
        #expect(throws: LogicalDataChannelCodecError.malformed) { try codec.decode(envelope: envelope(Data("{}".utf8))) }
        #expect(throws: LogicalDataChannelCodecError.oversized) { try codec.decode(envelope: envelope(Data(count: 16_385))) }
    }
}
