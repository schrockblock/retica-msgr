import Testing
import Foundation
@testable import ReTiCAMsgrCore
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
import ReTiCAPushCore

/// What the send trace records, and what it leaves out.
@Suite struct SendTraceTests {
    private let peer = Data(repeating: 0xAB, count: 16)

    private func node(linkTo dest: Data? = nil) -> LXMFNode.State {
        var node = LXMFNode.State(identity: Identity(), endpoint: TransportEndpoint.State())
        if let dest { node.router.directLinks[dest] = .establishing }
        return node
    }

    @Test func aLinkFailureIsRecordedWithItsReasonAndRoute() {
        let line = SendTrace.line(for: .endpoint(.delegate(.linkFailed(destinationHash: peer,
                                                                        reason: .establishmentTimedOut))),
                                  node(linkTo: peer))
        #expect(line == "linkFailed to=abababababab reason=establishmentTimedOut "
                + "knownPath=false learned=false link=establishing establishAttempts=0")
    }

    /// `.pathLearned` fires for every announce on the network: only a destination with outbound
    /// work is worth a line.
    @Test func aPathLearnedIsRecordedOnlyForADestinationWithWork() {
        let action = LXMFNode.Action.endpoint(.delegate(.pathLearned(destinationHash: peer, hops: 2)))
        #expect(SendTrace.line(for: action, node()) == nil)
        #expect(SendTrace.line(for: action, node(linkTo: peer))?.hasPrefix("pathLearned to=abababababab hops=2 ") == true)
    }

    @Test func aDeliveryFailureIsRecorded() {
        let hash = Data(repeating: 0x01, count: 32)
        #expect(SendTrace.line(for: .router(.delegate(.deliveryFailed(messageHash: hash))), node())
                == "deliveryFailed msg=010101010101")
    }

    // MARK: - Proof path

    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let hub = Data(repeating: 0xCD, count: 16)
    private let messageHash = Data(repeating: 0x01, count: 32)
    private let packetHash = Data(repeating: 0x02, count: 32)
    private var receiptKey: Data { Data(packetHash.prefix(16)) }

    /// A node whose transport holds a route to `peer` via `hub` and one receipt for `messageHash`.
    private func nodeWithReceipt(expiresIn: TimeInterval = 12) -> LXMFNode.State {
        var node = node()
        node.endpoint.transport.learned[peer] = LearnedDestination(
            identity: Identity(), appData: nil, interfaceID: InterfaceID("tcp:hub"),
            hops: 1, nextHop: hub, announceEmitted: 0)
        node.endpoint.transport.pendingReceipts[receiptKey] = Transport.State.PendingReceipt(
            packetHash: packetHash, token: messageHash, identity: Identity(),
            expiresAt: now.addingTimeInterval(expiresIn))
        return node
    }

    private func proofPacket(to destination: Data, payloadLength: Int = 64) -> Data {
        let proof = Packet(headerType: .header1, packetType: .proof, transportType: .broadcast,
                           destinationType: .single, context: .none, contextFlag: false, hops: 0,
                           destinationHash: destination, transportId: nil,
                           payload: Data(repeating: 0x55, count: payloadLength))
        return try! proof.packed()
    }

    /// The send line names the receipt this attempt is waiting on and the route's hops and next hop,
    /// so a late proof can be matched to its attempt and its window.
    @Test func anOpportunisticSendRecordsItsReceiptAndRoute() {
        let action = LXMFNode.Action.router(.delegate(.sendOpportunistic(
            destinationHash: peer, payload: Data(repeating: 0, count: 40), messageHash: messageHash)))
        let line = SendTrace.line(for: action, nodeWithReceipt(), now: now)
        #expect(line == "sendOpportunistic msg=010101010101 to=abababababab bytes=40 attempts=- "
                + "receipt=020202020202 expiresIn=12 knownPath=false learned=true hops=1 nextHop=cdcdcdcdcdcd "
                + "via=tcp:hub link=none establishAttempts=0")
    }

    // MARK: - Wire diagnostics (field failure 2026-12-19)

    /// A route names the interface it goes out on: over home Wi-Fi the hub is reachable by TCP and
    /// by an AutoInterface peer, and the trace must say which one a send used.
    @Test func aRouteThroughAnAutoInterfacePeerSaysSo() {
        var node = node(linkTo: peer)
        node.endpoint.transport.learned[peer] = LearnedDestination(
            identity: Identity(), appData: nil, interfaceID: InterfaceID("auto:en0/fe80::1"),
            hops: 0, nextHop: hub, announceEmitted: 0)
        let line = SendTrace.line(for: .router(.delegate(.requestLink(destinationHash: peer))), node)
        #expect(line == "requestLink to=abababababab knownPath=false learned=true hops=0 "
                + "nextHop=cdcdcdcdcdcd via=auto:en0/fe80::1 link=establishing establishAttempts=0")
    }

    /// Interfaces joining and leaving Transport, hub socket events and AutoInterface peers each
    /// leave a line; a socket's data does not.
    @Test func interfaceAndPeerChangesAreRecorded() {
        let tcp = InterfaceID("tcp:hub:4242")
        let cases: [(LXMFNode.Action, String?)] = [
            (.endpoint(.transport(.interfaceConnected(tcp, InterfaceProfile(name: "tcp", bitrate: 10_000_000)))),
             "transport.up if=tcp:hub:4242"),
            (.endpoint(.transport(.interfaceDisconnected(tcp))), "transport.down if=tcp:hub:4242"),
            (.endpoint(.tcpClients(.element(id: tcp, action: .interface(.connectionEvent(.connected))))),
             "tcp.connected if=tcp:hub:4242"),
            (.endpoint(.tcpClients(.element(id: tcp, action: .interface(.connectionEvent(
                .path(TCPPath(interface: "wifi", viaFallback: false))))))),
             "tcp.path if=tcp:hub:4242 via=wifi fallback=false"),
            (.endpoint(.tcpClients(.element(id: tcp, action: .interface(.connectionEvent(
                .disconnected(reason: "reset")))))), "tcp.disconnected if=tcp:hub:4242 reason=reset"),
            (.endpoint(.tcpClients(.element(id: tcp, action: .interface(.connectionEvent(.data(Data([1]))))))), nil),
            (.endpoint(.auto(.interface(.delegate(.peerAdded(addr: "fe80::1", nic: "en0"))))),
             "auto.peerAdded addr=fe80::1 nic=en0"),
            (.endpoint(.auto(.interface(.delegate(.peerHeard(addr: "fe80::2", nic: "en0"))))),
             "auto.peerHeard addr=fe80::2 nic=en0"),
            (.endpoint(.auto(.interface(.delegate(.peersRemoved(addrs: ["fe80::1", "fe80::2"]))))),
             "auto.peersRemoved addrs=fe80::1,fe80::2"),
            (.endpoint(.auto(.interface(.delegate(.carrierLost(nic: "en0"))))), "auto.carrierLost nic=en0"),
            (.endpoint(.auto(.interface(.delegate(.carrierRecovered(nic: "en0"))))), "auto.carrierRecovered nic=en0"),
            (.endpoint(.auto(.interface(.delegate(.multicastUnavailable(nic: "en0"))))),
             "auto.multicastUnavailable nic=en0"),
            (.endpoint(.auto(.interface(.delegate(.dataPortInUse(nic: "en0"))))), "auto.dataPortInUse nic=en0"),
            (.endpoint(.auto(.interface(.delegate(.noUsableInterfaces)))), "auto.noUsableInterfaces"),
            (.endpoint(.auto(.interface(.delegate(.localNetworkDenied)))), "auto.localNetworkDenied"),
        ]
        for (action, expected) in cases {
            #expect(SendTrace.line(for: action, node()) == expected, "\(action)")
        }
    }

    /// The tally counts packets and bytes per interface, both ways, and a flush writes them out in
    /// interface order and starts again from nothing.
    @Test func theWireTallyCountsEachInterfaceAndFlushesOnce() {
        let tally = WireTally()
        let tcp = InterfaceID("tcp:hub:4242"), auto = InterfaceID("auto:en0/fe80::1")
        tally.count(.endpoint(.transport(.delegate(.transmit(tcp, Data(count: 10))))))
        tally.count(.endpoint(.linkPlane(.delegate(.transmit(auto, Data(count: 7))))))
        tally.count(.endpoint(.linkPlane(.delegate(.transmit(auto, Data(count: 3))))))
        tally.count(.endpoint(.transport(.received(tcp, Data(count: 50)))))
        #expect(tally.flush("backgrounded") == "wire.tally reason=backgrounded "
                + "if=auto:en0/fe80::1 tx=2/10 rx=0/0 if=tcp:hub:4242 tx=1/10 rx=1/50")
        #expect(tally.flush("foregrounded") == nil)
    }

    /// The tally is written out at a foreground, a background, a failed link and a failed
    /// delivery, and not on other actions.
    @Test func theWireTallyFlushesAtSessionEdgesAndFailures() {
        #expect(WireTally.flushReason(.foregrounded) == "foregrounded")
        #expect(WireTally.flushReason(.backgrounded) == "backgrounded")
        #expect(WireTally.flushReason(.node(.client(.endpoint(.delegate(.linkFailed(
            destinationHash: peer, reason: .establishmentTimedOut)))))) == "linkFailed")
        #expect(WireTally.flushReason(.node(.client(.router(.delegate(.deliveryFailed(
            messageHash: messageHash)))))) == "deliveryFailed")
        #expect(WireTally.flushReason(.node(.client(.endpoint(.delegate(.pathLearned(
            destinationHash: peer, hops: 1)))))) == nil)
    }

    /// Every inbound PROOF is recorded against the receipts still outstanding after Transport
    /// handled it: a proof that matched has consumed its receipt (a `singlePacketDelivered` line
    /// follows), one that arrived late finds none, and an invalid one leaves it in place.
    @Test func anInboundProofIsRecordedWithTheOutstandingReceipts() {
        let action = LXMFNode.Action.endpoint(.transport(.received(
            InterfaceID("tcp:hub"), proofPacket(to: Data(repeating: 0x03, count: 16)))))
        #expect(SendTrace.line(for: action, nodeWithReceipt(), now: now)
                == "proofReceived dest=030303030303 bytes=64 if=tcp:hub receipts=[020202020202@+12s]")
        #expect(SendTrace.line(for: action, node(), now: now)
                == "proofReceived dest=030303030303 bytes=64 if=tcp:hub receipts=[]")
    }

    /// Other inbound packets are not recorded: the hub interface carries every announce on the network.
    @Test func anInboundDataPacketIsNotRecorded() {
        let data = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                          destinationType: .single, context: .none, contextFlag: false, hops: 0,
                          destinationHash: peer, transportId: nil, payload: Data(repeating: 0x55, count: 64))
        let action = LXMFNode.Action.endpoint(.transport(.received(InterfaceID("tcp:hub"), try! data.packed())))
        #expect(SendTrace.line(for: action, nodeWithReceipt(), now: now) == nil)
    }

    @Test func aMatchedProofIsRecorded() {
        let action = LXMFNode.Action.endpoint(.transport(.delegate(.singlePacketDelivered(token: messageHash))))
        #expect(SendTrace.line(for: action, node(), now: now) == "singlePacketDelivered token=010101010101")
    }

    // MARK: - Inbound path (2026-11-17: a pushed message vanished between the inbox and the database
    // with nothing in the trace to say where)

    @Test func anInboundDecryptIsRecorded() {
        let action = LXMFNode.Action.endpoint(.transport(.delegate(.received(
            destinationHash: peer, plaintext: Data(repeating: 0, count: 40), packetHash: packetHash,
            interfaceID: InterfaceID("push")))))
        #expect(SendTrace.line(for: action, node(), now: now)
                == "packetDecrypted dest=abababababab hash=020202020202 bytes=40 if=push")
    }

    @Test func anUndecryptablePushedPacketIsRecorded() {
        let action = LXMFNode.Action.endpoint(.transport(.delegate(.undecryptable(
            destinationHash: peer, packetHash: packetHash, interfaceID: InterfaceID("push")))))
        #expect(SendTrace.line(for: action, node(), now: now)
                == "undecryptable dest=abababababab hash=020202020202 if=push")
    }

    /// A pushed packet that is not a message (a link request the hub pushed while we slept) is dropped
    /// from the inbox: the line says which entry went, and on which interface it was credited.
    @Test func anIgnoredPushedPacketIsRecorded() {
        let action = LXMFNode.Action.endpoint(.transport(.delegate(.pushedPacketIgnored(
            packetHash: packetHash, interfaceID: InterfaceID("push")))))
        #expect(SendTrace.line(for: action, node(), now: now) == "pushedPacketIgnored hash=020202020202 if=push")
    }

    /// The hub replayed an announce we already hold: like `.pathLearned`, recorded only for a
    /// destination with outbound work, since a hub replays every announce it holds.
    @Test func aRouteConfirmationIsRecordedOnlyForADestinationWithWork() {
        let action = LXMFNode.Action.endpoint(.delegate(.pathConfirmed(destinationHash: peer, hops: 3)))
        #expect(SendTrace.line(for: action, node(), now: now) == nil)
        #expect(SendTrace.line(for: action, node(linkTo: peer), now: now)
                == "pathConfirmed to=abababababab hops=3 "
                + "knownPath=false learned=false link=establishing establishAttempts=0")
    }

    /// The hub echoed our own announce back: it still has a path to us through that interface.
    @Test func anEchoOfOurOwnAnnounceIsRecorded() {
        let action = LXMFNode.Action.endpoint(.transport(.delegate(.ownAnnounceEchoed(
            destinationHash: peer, interfaceID: InterfaceID("tcp:hub")))))
        #expect(SendTrace.line(for: action, node(), now: now) == "ownAnnounceEchoed dest=abababababab if=tcp:hub")
    }

    /// The propagation node's link closed while a copy still needed it; after the retry wait the
    /// router opens it again. The line carries the route as it stands at that moment.
    @Test func theEndOfALinkRetryWaitIsRecorded() {
        let action = LXMFNode.Action.router(.linkRetryWaitElapsed(destinationHash: peer))
        #expect(SendTrace.line(for: action, node(), now: now)
                == "linkRetryWaitElapsed to=abababababab "
                + "knownPath=false learned=false link=none establishAttempts=0")
    }

    @Test func theRoutersInboundOutcomesAreRecorded() {
        let sender = Identity()
        let message = LXMessage.create(source: sender, destinationHash: peer, timestamp: 1_000_000,
                                       title: Data(), content: Data("hi".utf8))
        let delivered = LXMFNode.Action.router(.delegate(.messageDelivered(
            message: message, signatureValidated: true, method: .opportunistic)))
        // `from` is the sender's lxmf.delivery hash, as `peerHex` in the database.
        #expect(SendTrace.line(for: delivered, node(), now: now)
                == "messageDelivered msg=\(message.hash.hexString.prefix(12)) "
                + "from=\(LXMessage.deliveryHash(identityHash: sender.hash).hexString.prefix(12)) "
                + "method=opportunistic validated=true")
        #expect(SendTrace.line(for: .router(.delegate(.messageRejected(hash: messageHash, reason: .badSignature))), node(), now: now)
                == "messageRejected msg=010101010101 reason=badSignature")
        #expect(SendTrace.line(for: .router(.delegate(.duplicateDropped(hash: messageHash))), node(), now: now)
                == "duplicateDropped msg=010101010101")
    }

    /// The push inbox's drain and the inject that follows are app-level actions, recorded with what
    /// decides the inject's fate: the interface credited, whether Transport has it registered, and
    /// whether the delivery destination exists yet.
    @Test func aPushDrainAndInjectAreRecorded() {
        let state = AppFeature.State(identity: Identity(), pushStorage: .temporary(),
                                     bundleID: "co.example.app", pushEnvironment: .sandbox)
        #expect(SendTrace.appLine(for: .push(.inboxDrained([Data([1]), Data([2])])), state) == "pushDrain n=2")
        // No TCP slot exists yet, so the fallback interface is credited, unregistered.
        #expect(SendTrace.appLine(for: .push(.delegate(.inject(packets: [Data([1])]))), state)
                == "pushInject n=1 if=push registered=false delivery=false")
        #expect(SendTrace.appLine(for: .foregrounded, state) == nil)
    }
}
