import Foundation
import Testing

// Test-only state model. Context and message authenticity are supplied by its caller.
private struct CapabilityNegotiationModel {
    struct Offer: Equatable {
        let nonce: UUID
        let versions: Set<Int>
    }

    struct Confirmation: Equatable {
        let senderNonce: UUID
        let receiverNonce: UUID
        let version: Int
    }

    enum State: Equatable {
        case waiting, available(Int), unavailable, closed
    }

    enum Failure: Error, Equatable {
        case wrongConnection, invalidOffer, conflictingOffer, invalidConfirmation, inactive
    }

    let connection: UUID
    let localOffer: Offer
    private(set) var state: State = .waiting
    private(set) var peerOffer: Offer?
    private var localConfirmationSent = false
    private var peerConfirmed = false

    init(connection: UUID, nonce: UUID, versions: Set<Int>) {
        precondition(!versions.isEmpty && versions.count <= 8 && versions.allSatisfy { $0 > 0 })
        self.connection = connection
        localOffer = Offer(nonce: nonce, versions: versions)
    }

    mutating func receiveOffer(_ offer: Offer, on connection: UUID) throws -> Confirmation? {
        try checkConnection(connection)
        guard state == .waiting || isAvailable else { throw Failure.inactive }
        guard offer.nonce != localOffer.nonce, !offer.versions.isEmpty,
              offer.versions.count <= 8, offer.versions.allSatisfy({ $0 > 0 }) else { throw Failure.invalidOffer }
        if let peerOffer, peerOffer != offer { throw Failure.conflictingOffer }
        peerOffer = offer
        guard let version = localOffer.versions.intersection(offer.versions).max() else {
            state = .unavailable
            return nil
        }
        return Confirmation(senderNonce: localOffer.nonce, receiverNonce: offer.nonce, version: version)
    }

    mutating func markConfirmationSent(_ confirmation: Confirmation, on connection: UUID) throws {
        try checkConnection(connection)
        guard state == .waiting || isAvailable else { throw Failure.inactive }
        guard let expected = expectedConfirmation(localIsSender: true), confirmation == expected else { throw Failure.invalidConfirmation }
        localConfirmationSent = true
        updateAvailability(confirmation.version)
    }

    mutating func receiveConfirmation(_ confirmation: Confirmation, on connection: UUID) throws {
        try checkConnection(connection)
        guard state == .waiting || isAvailable else { throw Failure.inactive }
        guard let expected = expectedConfirmation(localIsSender: false), confirmation == expected else { throw Failure.invalidConfirmation }
        peerConfirmed = true
        updateAvailability(confirmation.version)
    }

    mutating func timeout(on connection: UUID) throws {
        try checkConnection(connection)
        if state == .waiting { state = .unavailable }
    }

    mutating func close() { state = .closed }

    private var isAvailable: Bool { if case .available = state { return true }; return false }
    private func checkConnection(_ value: UUID) throws { if value != connection { throw Failure.wrongConnection } }
    private func expectedConfirmation(localIsSender: Bool) -> Confirmation? {
        guard let peerOffer, let version = localOffer.versions.intersection(peerOffer.versions).max() else { return nil }
        return Confirmation(senderNonce: localIsSender ? localOffer.nonce : peerOffer.nonce,
                            receiverNonce: localIsSender ? peerOffer.nonce : localOffer.nonce, version: version)
    }
    private mutating func updateAvailability(_ version: Int) {
        if localConfirmationSent && peerConfirmed { state = .available(version) }
    }
}

@Suite("Proposed capability negotiation model")
struct CapabilityNegotiationModelTests {
    @Test("Simultaneous offers require both local send and matching peer confirmation")
    func simultaneousOffers() throws {
        let connection = UUID()
        var a = CapabilityNegotiationModel(connection: connection, nonce: UUID(), versions: [1, 2])
        var b = CapabilityNegotiationModel(connection: connection, nonce: UUID(), versions: [2, 3])
        let aOfferResult = try a.receiveOffer(b.localOffer, on: connection)
        let bOfferResult = try b.receiveOffer(a.localOffer, on: connection)
        let aConfirmation = try #require(aOfferResult)
        let bConfirmation = try #require(bOfferResult)
        try a.receiveConfirmation(bConfirmation, on: connection)
        #expect(a.state == .waiting)
        try a.markConfirmationSent(aConfirmation, on: connection)
        #expect(a.state == .available(2))
        #expect(b.state == .waiting)
        try b.markConfirmationSent(bConfirmation, on: connection)
        try b.receiveConfirmation(aConfirmation, on: connection)
        #expect(b.state == .available(2))
        #expect(try a.receiveOffer(b.localOffer, on: connection) == aConfirmation)
        try a.receiveConfirmation(bConfirmation, on: connection)
        #expect(a.state == .available(2))
    }

    @Test("Wrong, early, conflicting and stale messages do not enable capability")
    func invalidInputs() throws {
        let connection = UUID(), stale = UUID(), local = UUID(), peer = UUID()
        var model = CapabilityNegotiationModel(connection: connection, nonce: local, versions: [1, 2])
        let confirmation = CapabilityNegotiationModel.Confirmation(senderNonce: peer, receiverNonce: local, version: 2)
        #expect(throws: CapabilityNegotiationModel.Failure.invalidConfirmation) { try model.receiveConfirmation(confirmation, on: connection) }
        #expect(throws: CapabilityNegotiationModel.Failure.wrongConnection) { try model.receiveOffer(.init(nonce: peer, versions: [2]), on: stale) }
        #expect(throws: CapabilityNegotiationModel.Failure.invalidOffer) { try model.receiveOffer(.init(nonce: peer, versions: []), on: connection) }
        _ = try model.receiveOffer(.init(nonce: peer, versions: [1, 2]), on: connection)
        #expect(throws: CapabilityNegotiationModel.Failure.conflictingOffer) { try model.receiveOffer(.init(nonce: peer, versions: [1]), on: connection) }
        #expect(throws: CapabilityNegotiationModel.Failure.invalidConfirmation) { try model.receiveConfirmation(.init(senderNonce: peer, receiverNonce: local, version: 1), on: connection) }
        #expect(model.state == .waiting)
        model.close()
        #expect(throws: CapabilityNegotiationModel.Failure.inactive) { try model.receiveConfirmation(confirmation, on: connection) }
        var successor = CapabilityNegotiationModel(connection: UUID(), nonce: UUID(), versions: [2])
        #expect(throws: CapabilityNegotiationModel.Failure.wrongConnection) { try successor.receiveConfirmation(confirmation, on: connection) }
        #expect(successor.state == .waiting)
    }

    @Test("No common version and timeout leave extension unavailable")
    func unsupportedAndTimeout() throws {
        let connection = UUID()
        var unsupported = CapabilityNegotiationModel(connection: connection, nonce: UUID(), versions: [1])
        #expect(try unsupported.receiveOffer(.init(nonce: UUID(), versions: [2]), on: connection) == nil)
        #expect(unsupported.state == .unavailable)
        var silent = CapabilityNegotiationModel(connection: connection, nonce: UUID(), versions: [1])
        try silent.timeout(on: connection)
        #expect(silent.state == .unavailable)
        #expect(throws: CapabilityNegotiationModel.Failure.inactive) { try silent.receiveOffer(.init(nonce: UUID(), versions: [1]), on: connection) }
    }
}
