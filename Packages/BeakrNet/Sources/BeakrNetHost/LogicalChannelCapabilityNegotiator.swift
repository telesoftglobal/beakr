import Foundation
import CryptoKit
import BeakrNetCore

public enum LogicalChannelCapabilityStatus: Equatable, Sendable {
    case inactive, negotiating, available(UInt16), unavailable
}

/// Owned by one authenticated transport generation. A successful send is local submission only.
actor LogicalChannelCapabilityNegotiator {
    struct Context: Sendable {
        let networkID: NetworkID
        let sessionID: SessionID
        let localNodeID: NodeID
        let remoteNodeID: NodeID
    }

    private let transport: any BeakrNetTransport
    private let context: Context
    private let nonce = UUID()
    private let codec = LogicalChannelCapabilityCodec()
    private let versions: [UInt16] = [2]
    private var peer: (nonce: UUID, versions: [UInt16])?
    private var offerSubmitted = false
    private var confirmationSubmitting = false
    private var confirmationSubmitted = false
    private var peerConfirmed = false
    private var selected: UInt16?
    private var deadlineTask: Task<Void, Never>?
    private var closed = false
    private(set) var status: LogicalChannelCapabilityStatus = .inactive

    init(transport: any BeakrNetTransport, context: Context) {
        self.transport = transport
        self.context = context
    }

    func start() {
        guard !closed, status == .inactive else { return }
        status = .negotiating
        deadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            await self?.expire()
        }
        Task { await submitOffer() }
    }

    func close() {
        closed = true
        deadlineTask?.cancel()
        deadlineTask = nil
        status = .inactive
    }

    private func expire() {
        guard status == .negotiating else { return }
        status = .unavailable
        deadlineTask = nil
    }

    private func fail() {
        guard status == .negotiating else { return }
        status = .unavailable
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    private func submitOffer() async {
        guard status == .negotiating else { return }
        do {
            try await send(.offer(nonce: nonce, versions: versions))
            guard status == .negotiating else { return }
            offerSubmitted = true
            await submitConfirmationIfReady()
        } catch { fail() }
    }

    func receive(_ envelope: BeakrNetEnvelope) async {
        guard status == .negotiating || isAvailable else { return }
        guard envelope.networkID == context.networkID, envelope.sessionID == context.sessionID,
              envelope.sourceNodeID == context.remoteNodeID, envelope.destinationNodeID == context.localNodeID,
              let message = try? codec.decode(envelope: envelope) else { return }
        switch message {
        case .offer(let peerNonce, let peerVersions):
            guard peerNonce != nonce else { return }
            if let peer {
                guard peer.nonce == peerNonce, peer.versions == peerVersions else { return }
            } else {
                peer = (peerNonce, peerVersions)
                guard let version = Set(versions).intersection(peerVersions).max() else { fail(); return }
                selected = version
            }
            await submitConfirmationIfReady()
        case .confirmation(let sender, let receiver, let version):
            guard let peer, sender == peer.nonce, receiver == nonce, version == selected else { return }
            peerConfirmed = true
            updateAvailability()
        }
    }

    private var isAvailable: Bool {
        if case .available = status { return true }
        return false
    }

    /// A connection identifier, not an authenticator: integrity comes from the authenticated transport.
    func channelBinding() -> Data? {
        guard status == .available(2), let peer, context.localNodeID != context.remoteNodeID else { return nil }
        let local = (context.localNodeID.rawValue.uuidString.lowercased(), nonce.uuidString.lowercased())
        let remote = (context.remoteNodeID.rawValue.uuidString.lowercased(), peer.nonce.uuidString.lowercased())
        let parties = [local, remote].sorted { $0.0 < $1.0 }
        let material = "BeakrNet logical Data channel binding v2\0"
            + context.networkID.rawValue.uuidString.lowercased()
            + context.sessionID.rawValue.uuidString.lowercased()
            + parties.map { $0.0 + $0.1 }.joined()
        return Data(SHA256.hash(data: Data(material.utf8)))
    }

    private func submitConfirmationIfReady() async {
        guard status == .negotiating, offerSubmitted, !confirmationSubmitted, !confirmationSubmitting,
              let peer, let selected else { return }
        confirmationSubmitting = true
        do {
            try await send(.confirmation(senderNonce: nonce, receiverNonce: peer.nonce, version: selected))
            guard status == .negotiating else { return }
            confirmationSubmitting = false
            confirmationSubmitted = true
            updateAvailability()
        } catch { confirmationSubmitting = false; fail() }
    }

    private func updateAvailability() {
        guard status == .negotiating, confirmationSubmitted, peerConfirmed, let selected else { return }
        status = .available(selected)
        deadlineTask?.cancel()
        deadlineTask = nil
    }

    private func send(_ message: LogicalChannelCapabilityMessage) async throws {
        let envelope = BeakrNetEnvelope(networkID: context.networkID, sessionID: context.sessionID,
            sourceNodeID: context.localNodeID, destinationNodeID: context.remoteNodeID, sequenceNumber: 0,
            channel: .data, representation: .full, deliveryPolicy: DeliveryPolicy(durability: .ephemeral),
            payloadType: LogicalChannelCapabilityCodec.payloadType, payload: try codec.encode(message))
        try await transport.send(envelope)
    }
}
