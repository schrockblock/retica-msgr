import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCATransport
import ReTiCAPushCore
@testable import ReTiCAMsgrCore

// Bob's phone is in his pocket: the app is in the background (or was killed) and its connection to
// the hub is closed. When Alice writes, the hub pushes the very packet to Bob's phone; the
// notification extension stashes it and tells Alice's phone it arrived. Whatever Alice's phone then
// shows as delivered must be in Bob's messages the next time he opens the app.

@MainActor
@Suite(.serialized)
struct AppPushSeamTests {
    /// Alice and Bob, both launched, Alice in her chat with Bob.
    /// `periodicSync`: off for a scenario that steps coarsely across its ticks and does not test it.
    private func twoPhones(periodicSync: Bool = true) async -> (AppWorld, Hub, Phone, Phone) {
        let world = AppWorld()
        let alice = world.phone("alice", periodicSync: periodicSync)
        let bob = world.phone("bob", periodicSync: periodicSync)
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        await alice.openChat(with: bob)
        return (world, hub, alice, bob)
    }

    /// Alice writes `text` to Bob while his app is not on the network; the hub pushes it at once and
    /// Bob's notification extension handles every push. Returns the message hash.
    private func pushedMessage(_ text: String, from alice: Phone, to bob: Phone, in world: AppWorld) async throws -> String {
        let hash = try await alice.send(text, to: bob)
        let pushed = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
        #expect(pushed, "the hub pushed nothing for \(bob.name)")
        await bob.deliverWaitingPushes()
        return hash
    }

    /// Bob's app goes to the background, which closes its connection. Alice writes to him: the
    /// notification on Bob's phone is what tells Alice's phone the message arrived. Bob has not
    /// opened the app, so his messages list does not show it yet; it waits in the push inbox.
    @Test func aPushedMessageIsProvedToItsSenderByTheExtension() async throws {
        try await withMainSerialExecutor {
            let (world, _, alice, bob) = await twoPhones()
            await bob.background()

            let hello = try await pushedMessage("hello bob", from: alice, to: bob, in: world)
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(bob.inboxCount == 1)
            #expect(try await bob.rows(with: alice).isEmpty)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(bob.inboxCount == 1)
            #expect(try await bob.rows(with: alice).isEmpty)

            await world.shutDown()
        }
    }

    /// As above, then Bob opens the app: Alice's message is in his list once, unread, the icon
    /// badge says 1, and the push inbox is empty.
    @Test func aPushedMessageIsShownWhenTheAppReturns() async throws {
        try await withMainSerialExecutor {
            let (world, _, alice, bob) = await twoPhones()
            let aliceHex = alice.address.hexString
            await bob.background()

            let hello = try await pushedMessage("hello bob", from: alice, to: bob, in: world)
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)

            await bob.foreground()
            try await world.advance(upTo: 30) {
                try await bob.rows(with: alice).count == 1 && bob.inboxCount == 0
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.count == 1)
            #expect(atBob.first?.isOutgoing == false)
            #expect(atBob.first?.status == MessageStatus.received)
            #expect(atBob.first?.body == "hello bob")
            #expect(bob.inboxCount == 0)
            await world.run(until: { bob.store.state.unreadCounts[aliceHex] == 1 && bob.badgeValues.value.last == 1 })
            #expect(bob.store.state.unreadCounts[aliceHex] == 1)
            #expect(bob.badgeValues.value.last == 1)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(bob.inboxCount == 0)

            await world.shutDown()
        }
    }

    /// Bob's app was killed. Alice writes; the push reaches his phone and Alice sees it delivered.
    /// Bob opens the app while the hub is not yet taking his connection (it refuses for ten
    /// seconds): the app cannot read the inbox until it is registered on the network, and once the
    /// connection is up, the message shows once and the inbox is empty.
    @Test func aPushedMessageIsShownAfterARelaunchWhoseSocketIsLate() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice, bob) = await twoPhones()
            await bob.quit()

            let hello = try await pushedMessage("hello bob", from: alice, to: bob, in: world)
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(bob.inboxCount == 1)

            // The hub does not take Bob's connection for the first ten seconds after he opens the app.
            hub.refuse(bob, forSeconds: 10)
            let opened = world.elapsed
            await bob.relaunch()
            #expect(bob.refusedDials >= 1, "the hub never refused bob's dial")
            // The app joined the network only once the hub took the connection, so the launch's own
            // drain of the inbox ran before there was anywhere to deliver the message to.
            #expect(world.elapsed - opened >= .seconds(10))
            try await world.advance(upTo: 30) {
                try await bob.rows(with: alice).count == 1 && bob.inboxCount == 0
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.count == 1)
            #expect(atBob.first?.body == "hello bob")
            #expect(atBob.first?.status == MessageStatus.received)
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(bob.inboxCount == 0)

            await world.shutDown()
        }
    }

    /// Alice heard Bob announce, then went out of range for most of a day. Meanwhile Bob tapped
    /// Announce every half hour, so his app moved on to new keys many times; the key Alice holds is
    /// now an old one of his. Bob puts the phone away; Alice writes to that old key; the push
    /// arrives; Bob opens the app and the message is there.
    @Test func aPushedMessageToAnOldKeyOfOursIsShown() async throws {
        try await withMainSerialExecutor {
            // No periodic sync: Bob's ratchet rotations step ten minutes at a time for hours, and
            // the scenario is about the push, not the node.
            let (world, _, alice, bob) = await twoPhones(periodicSync: false)
            let heard = try #require(alice.knownRatchet(of: bob), "alice holds no ratchet of bob's")

            alice.loseSocket()
            await bob.announceAfterRatchetInterval(times: Transport.ratchetShallowDepth + 1)
            let ring = bob.savedRatchetRing
            let depth = ring.firstIndex { Identity.ratchetPublicKey(privateKey: $0) == heard }
            #expect(depth != nil, "bob no longer holds the ratchet alice heard")
            #expect((depth ?? 0) >= Transport.ratchetShallowDepth,
                    "alice's ratchet of bob's is only \(depth ?? -1) deep in his ring")
            await bob.background()
            alice.restoreSocket()
            #expect(alice.knownRatchet(of: bob) == heard, "alice learned a newer ratchet of bob's")

            let hello = try await alice.send("hello old key", to: bob)
            let pushed = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
            #expect(pushed, "the hub pushed nothing for bob")
            // The packet is not for any of Bob's newest keys: only his older ones open it.
            for raw in world.pushesWaiting(for: bob) {
                let newest = PushSender.openMessage(raw, identity: bob.identity, deliveryHash: bob.address,
                                                    ratchets: Array(ring.prefix(Transport.ratchetShallowDepth)))
                let whole = PushSender.openMessage(raw, identity: bob.identity, deliveryHash: bob.address,
                                                   ratchets: ring)
                #expect(newest == nil, "the pushed packet opens with one of bob's newest ratchets")
                #expect(whole != nil, "the pushed packet opens with no ratchet of bob's")
            }
            await bob.deliverWaitingPushes()
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)

            await bob.foreground()
            try await world.advance(upTo: 30) {
                try await bob.rows(with: alice).count == 1 && bob.inboxCount == 0
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.count == 1)
            #expect(atBob.first?.body == "hello old key")
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }
}
