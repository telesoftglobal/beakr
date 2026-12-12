import Foundation
import Testing
@testable import BeakrNetCore

@Suite("Logical channel capability wire codec")
struct LogicalChannelCapabilityCodecTests {
    let codec = LogicalChannelCapabilityCodec()
    let first = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    let second = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    func envelope(_ payload: Data, type: String = LogicalChannelCapabilityCodec.payloadType,
                  policy: DeliveryPolicy = DeliveryPolicy(durability: .ephemeral),
                  channel: BeakrNetChannel = .data) -> BeakrNetEnvelope {
        BeakrNetEnvelope(networkID: NetworkID(), sessionID: SessionID(), sourceNodeID: NodeID(),
                         destinationNodeID: NodeID(), sequenceNumber: 1, channel: channel,
                         deliveryPolicy: policy, payloadType: type, payload: payload)
    }

    @Test("Offers and confirmations have stable encodings")
    func goldenMessages() throws {
        let offer = LogicalChannelCapabilityMessage.offer(nonce: first, versions: [1, 2])
        let confirmation = LogicalChannelCapabilityMessage.confirmation(senderNonce: first, receiverNonce: second, version: 2)
        let offerBytes = try codec.encode(offer)
        let confirmationBytes = try codec.encode(confirmation)
        #expect(String(decoding: offerBytes, as: UTF8.self) == #"{"kind":"offer","nonce":"11111111-1111-1111-1111-111111111111","versions":[1,2],"wireVersion":1}"#)
        #expect(String(decoding: confirmationBytes, as: UTF8.self) == #"{"kind":"confirmation","receiverNonce":"22222222-2222-2222-2222-222222222222","senderNonce":"11111111-1111-1111-1111-111111111111","version":2,"wireVersion":1}"#)
        #expect(try codec.decode(envelope: envelope(offerBytes)) == offer)
        #expect(try codec.decode(envelope: envelope(confirmationBytes)) == confirmation)
    }

    @Test("Malformed, noncanonical, unsupported and oversized payloads fail closed")
    func invalidPayloads() throws {
        #expect(throws: LogicalChannelCapabilityCodecError.invalidMessage) { try codec.encode(.offer(nonce: first, versions: [2, 1])) }
        #expect(throws: LogicalChannelCapabilityCodecError.invalidMessage) { try codec.encode(.offer(nonce: first, versions: [1, 1])) }
        #expect(throws: LogicalChannelCapabilityCodecError.invalidMessage) { try codec.encode(.confirmation(senderNonce: first, receiverNonce: first, version: 1)) }
        #expect(throws: LogicalChannelCapabilityCodecError.oversized) { try codec.decode(envelope: envelope(Data(count: 513))) }
        #expect(throws: LogicalChannelCapabilityCodecError.malformed) { try codec.decode(envelope: envelope(Data("{}".utf8))) }
        let unsupported = #"{"kind":"offer","nonce":"11111111-1111-1111-1111-111111111111","versions":[1],"wireVersion":2}"#
        #expect(throws: LogicalChannelCapabilityCodecError.unsupportedVersion) { try codec.decode(envelope: envelope(Data(unsupported.utf8))) }
        let valid = try codec.encode(.offer(nonce: first, versions: [1]))
        #expect(throws: LogicalChannelCapabilityCodecError.noncanonical) { try codec.decode(envelope: envelope(Data(" ".utf8) + valid)) }
        #expect(throws: LogicalChannelCapabilityCodecError.wrongEnvelope) { try codec.decode(envelope: envelope(valid, policy: .standard)) }
        #expect(throws: LogicalChannelCapabilityCodecError.wrongEnvelope) { try codec.decode(envelope: envelope(valid, channel: .control)) }
    }
}
