import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
@testable import ReTiCAMsgrCore

// Two people, each with the app on their phone, both connected to the same hub, with the hub's
// propagation node beside it. What each of them sees is the messages list of their own app.

@MainActor
@Suite(.serialized)
struct AppWorldTests {
    /// Alice opens a chat with Bob, whom her app heard announce, and writes "hello bob". Her message
    /// shows as delivered, and Bob sees it once, from her. Bob answers in the conversation that
    /// appeared, and the same holds the other way.
    @Test func twoPhonesExchangeAMessageEachWay() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let bob = world.phone("bob")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()

            await alice.openChat(with: bob)
            let hello = try await alice.send("hello bob", to: bob)
            try await world.advance(upTo: 30) {
                try await alice.status(of: hello) == MessageStatus.delivered
            }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.count == 1)
            #expect(atBob.first?.isOutgoing == false)
            #expect(atBob.first?.status == MessageStatus.received)
            #expect(atBob.first?.body == "hello bob")
            #expect(atBob.first?.peerHex == alice.address.hexString)

            await bob.openChat(with: alice)
            let reply = try await bob.send("hi alice", to: alice)
            try await world.advance(upTo: 30) {
                try await bob.status(of: reply) == MessageStatus.delivered
            }
            #expect(try await bob.status(of: reply) == MessageStatus.delivered)
            let atAlice = try await alice.rows(with: bob).filter { !$0.isOutgoing }
            #expect(atAlice.count == 1)
            #expect(atAlice.first?.status == MessageStatus.received)
            #expect(atAlice.first?.body == "hi alice")
            #expect(atAlice.first?.peerHex == bob.address.hexString)

            // Nothing changes afterwards: no second copy, no status flipping back.
            let aliceBefore = try await alice.rows(with: bob)
            let bobBefore = try await bob.rows(with: alice)
            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == aliceBefore)
            #expect(try await bob.rows(with: alice) == bobBefore)

            await world.shutDown()
        }
    }

    /// Alice names herself in Settings and leaves a half-written message to Bob in the composer; Bob
    /// writes to her while she is not in the chat, so she has one unread. None of it shows on Bob's
    /// phone. When Alice's app is killed and opened again, her name and her draft are still there,
    /// and the unread count is worked out afresh from her messages, not carried over in memory.
    @Test func twoPhonesDoNotShareSettings() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let bob = world.phone("bob")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()
            let aliceHex = alice.address.hexString
            let bobHex = bob.address.hexString

            // Settings' "Save name".
            await alice.store.send(.setDisplayName("Alice"))
            // A draft left in the composer of the chat with Bob.
            await alice.openChat(with: bob)
            await alice.store.send(.binding(.set(\.draft, "half a thought")))
            await alice.store.send(.closeConversation)
            // A minute later. A message stamped in the same millisecond the chat was marked read
            // counts as read by design (`UnreadCount.swift:36`, a strict `>`), and a frozen virtual
            // clock makes that certain, hence the pause.
            await world.advance(seconds: 60, step: 10)

            // Bob writes; Alice is on her chat list, so it is unread there.
            await bob.openChat(with: alice)
            let hi = try await bob.send("hi alice", to: alice)
            try await world.advance(upTo: 30) {
                try await bob.status(of: hi) == MessageStatus.delivered
            }
            #expect(try await bob.status(of: hi) == MessageStatus.delivered)
            await world.run(until: { alice.store.state.unreadCounts[bobHex] == 1 })

            #expect(alice.store.state.displayName == "Alice")
            #expect(alice.store.state.drafts[bobHex]?.text == "half a thought")
            #expect(alice.store.state.unreadCounts[bobHex] == 1)
            #expect(bob.store.state.displayName == "")
            #expect(bob.store.state.drafts.isEmpty)
            // Bob has read everything; alice's unread (keyed by bob's address) is not his.
            #expect(bob.store.state.unreadCounts[aliceHex] == nil)
            #expect(bob.store.state.unreadCounts[bobHex] == nil)
            #expect(bob.store.state.unreadCounts.isEmpty)
            #expect(alice.store.state.nodes == [Phone.hubEntry])
            #expect(bob.store.state.nodes == [Phone.hubEntry])

            // Alice's app is killed and started again.
            await alice.quit()
            alice.startNewProcess()
            // A new process: nothing in memory yet, the settings on disk already.
            #expect(alice.store.state.unreadCounts.isEmpty)
            #expect(alice.store.state.displayName == "Alice")
            #expect(alice.store.state.drafts[bobHex]?.text == "half a thought")
            #expect(alice.store.state.nodes == [Phone.hubEntry])
            await alice.launch()
            await world.run(until: { alice.store.state.unreadCounts[bobHex] == 1 })
            #expect(alice.store.state.unreadCounts[bobHex] == 1)
            #expect(alice.store.state.displayName == "Alice")
            #expect(bob.store.state.displayName == "")
            #expect(bob.store.state.drafts.isEmpty)
            #expect(bob.store.state.unreadCounts[bobHex] == nil)
            #expect(bob.store.state.unreadCounts.isEmpty)

            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.count == 1)
            #expect(atAlice.first?.body == "hi alice")
            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.status(of: hi) == MessageStatus.delivered)

            await world.shutDown()
        }
    }

    /// Bob walks out of range of the hub while his app still thinks it is connected. Alice, who has
    /// no propagation node, writes to him: her message ends as not sent, and Bob never sees it.
    @Test func aPhoneThatIsOutOfReachGetsNothingAndItsSenderSeesNoDelivery() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", usesPropagationNode: false)
            let bob = world.phone("bob")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()

            await alice.openChat(with: bob)
            bob.loseSocket()
            // Alice's app still holds a route to Bob, so Send is enabled.
            let message = try await alice.send("are you there", to: bob)
            try await world.advance(upTo: 900) {
                try await alice.status(of: message) == MessageStatus.failed
            }
            #expect(try await alice.status(of: message) == MessageStatus.failed)
            #expect(try await bob.rows(with: alice).isEmpty)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: message) == MessageStatus.failed)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice).isEmpty)

            await world.shutDown()
        }
    }

    /// Alice writes to Bob. Bob's app is killed and he opens it again: the conversation and the
    /// message are still there, and his reply reaches Alice.
    @Test func aRelaunchedPhoneStillHasItsConversationAndCanSend() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let bob = world.phone("bob")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()
            let aliceHex = alice.address.hexString

            await alice.openChat(with: bob)
            let hello = try await alice.send("hello bob", to: bob)
            try await world.advance(upTo: 30) {
                try await alice.status(of: hello) == MessageStatus.delivered
            }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice).count == 1)

            await bob.quit()
            await bob.relaunch()

            // His chat list still has Alice, and her chat still shows her message.
            await world.run(until: { bob.store.state.conversations.contains { $0.peerHex == aliceHex } })
            #expect(bob.store.state.conversations.map(\.peerHex) == [aliceHex])
            await bob.openChat(with: alice)
            await world.run(until: { !bob.store.state.threadMessages.isEmpty })
            #expect(bob.store.state.threadMessages.map(\.body) == ["hello bob"])

            let reply = try await bob.send("still here", to: alice)
            try await world.advance(upTo: 30) {
                try await bob.status(of: reply) == MessageStatus.delivered
            }
            #expect(try await bob.status(of: reply) == MessageStatus.delivered)
            let atAlice = try await alice.rows(with: bob).filter { !$0.isOutgoing }
            #expect(atAlice.map(\.body) == ["still here"])
            // Alice answers: the hub reaches bob's new connection, not only the other way round.
            let welcome = try await alice.send("welcome back", to: bob)
            try await world.advance(upTo: 30) {
                try await alice.status(of: welcome) == MessageStatus.delivered
            }
            #expect(try await alice.status(of: welcome) == MessageStatus.delivered)
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.filter { !$0.isOutgoing }.map(\.body) == ["hello bob", "welcome back"])

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob).filter { !$0.isOutgoing }.map(\.body) == ["still here"])
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    /// Alice writes Bob two messages a little too long for a single packet (400 bytes, and 431: the
    /// most one packet over a link carries). Both phones are online. Each goes to Bob over a link,
    /// and each shows on Alice's phone as delivered, not as failed or stored for pickup: Bob has it,
    /// once, and the propagation node was not handed a needless copy.
    @Test func aMessageJustOverOnePacketIsShownAsDelivered() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let bob = world.phone("bob")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()
            #expect(alice.store.state.displayName == "", "a display name would add a field and change the sizes")

            await alice.openChat(with: bob)
            var sent: [(text: String, hash: String)] = []
            for size in [400, 431] {
                let text = Self.text(packingTo: size, from: alice, to: bob)
                let hash = try await alice.send(text, to: bob)
                let row = try await alice.rows(with: bob).first { $0.messageHash == hash }
                // `wireSize` is the message as the app packed it, before any stamp.
                #expect(row?.wireSize == size, "the message to send is \(row?.wireSize ?? -1) bytes, not \(size)")
                try await world.advance(upTo: 120) {
                    try await alice.status(of: hash) == MessageStatus.delivered
                }
                #expect(try await alice.status(of: hash) == MessageStatus.delivered, "\(size) bytes")
                sent.append((text, hash))
            }

            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == sent.map(\.text))
            #expect(atBob.map(\.arrivalMethod) == [ArrivalMethod.direct, ArrivalMethod.direct])
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).isEmpty,
                    "the node holds a copy of a message Bob already has")

            await world.advance(seconds: 90, step: 10)
            for (_, hash) in sent {
                #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            }
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).isEmpty)

            await world.shutDown()
        }
    }

    /// A text whose message, packed as the app packs it (no title, no fields), is `size` bytes.
    private static func text(packingTo size: Int, from sender: Phone, to recipient: Phone) -> String {
        func packed(_ text: String) -> Int {
            LXMessage.create(source: sender.identity, destinationHash: recipient.address,
                             timestamp: AppWorld.base.timeIntervalSince1970, title: Data(),
                             content: Data(text.utf8)).packed.count
        }
        var text = ""
        while packed(text) < size { text += "x" }
        precondition(packed(text) == size, "no text packs to \(size) bytes")
        return text
    }
}
