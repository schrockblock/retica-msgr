import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
@testable import ReTiCAMsgrCore

// Phones that share a LAN (`AppWorld.phone(onLAN: true)`): the harness's own LAN, tested before any
// scenario rests on it. See "The LAN" at the top of AppWorld.swift for what it models and what not.

@MainActor
@Suite(.serialized)
struct AppWorldLANTests {
    /// Alice and Bob are on the same Wi-Fi and the hub is not running at all. Their apps find each
    /// other over the LAN; Alice writes to Bob, the message shows delivered, and Bob sees it once.
    @Test func twoPhonesOnTheLANHearEachOtherWithoutTheHub() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", usesPropagationNode: false, periodicSync: false, onLAN: true)
            let bob = world.phone("bob", usesPropagationNode: false, periodicSync: false, onLAN: true)
            await alice.open()
            await bob.open()
            // The first interface to come up (the LAN peer) registers the delivery destination.
            let registered = await world.advance(upTo: 30) {
                alice.store.state.node.client.deliveryDestinationHash != nil
                    && bob.store.state.node.client.deliveryDestinationHash != nil
            }
            #expect(registered, "the apps never registered their delivery destinations over the LAN")
            #expect(!world.hubIsOnline)
            #expect(!alice.hubInterfaceUp && !bob.hubInterfaceUp, "a hub interface came up with no hub")
            #expect(alice.lanPeerCount == 1 && bob.lanPeerCount == 1)

            await alice.openChat(with: bob)
            #expect(await alice.routeIsOnLAN(to: bob))
            let hello = try await alice.send("hi bob, on the LAN", to: bob)
            try await world.advance(upTo: 30) {
                try await alice.status(of: hello) == MessageStatus.delivered
            }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.count == 1)
            #expect(atBob.first?.isOutgoing == false)
            #expect(atBob.first?.body == "hi bob, on the LAN")
            #expect(world.lanDatagramsReceived(by: bob, from: alice) > 0)

            await world.shutDown()
        }
    }

    /// Alice and Bob are on the same Wi-Fi and both connected to the hub; Alice's route to Bob is on
    /// the LAN. Bob leaves the LAN (his hub connection stays up, and his app is told nothing). Both
    /// apps notice only by the peering timeout, 22-26 s after the last discovery packet. Then Alice
    /// writes to Bob: the message shows delivered, and it reached Bob over his hub socket.
    @Test func aPhoneThatLeftTheLANIsReachedThroughTheHub() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", periodicSync: false, onLAN: true)
            let bob = world.phone("bob", periodicSync: false, onLAN: true)
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()

            // Premise: Alice's route to Bob is on the LAN, and both are on the hub too.
            let onLAN = await world.advance(upTo: 30) { await alice.routeIsOnLAN(to: bob) }
            #expect(onLAN, "premise: alice's route to bob never went onto the LAN")
            #expect(alice.hubInterfaceUp && bob.hubInterfaceUp)
            #expect(alice.lanPeerCount == 1 && bob.lanPeerCount == 1)

            world.leaveLAN(bob)
            let left = world.elapsed
            let heardFromBob = world.lanDatagramsReceived(by: alice, from: bob)
            let heardFromAlice = world.lanDatagramsReceived(by: bob, from: alice)
            let evicted = await world.advance(upTo: 40) { alice.lanPeerCount == 0 && bob.lanPeerCount == 0 }
            #expect(evicted, "the apps still hold each other as LAN peers 40 s after bob left the LAN")
            // Not at once (the apps are told nothing) and not never: the peering timeout is 22 s
            // after the last discovery packet, sent every 1.6 s, found by a 4 s job.
            let took = world.elapsed - left
            #expect(took >= .seconds(20) && took <= .seconds(27), "LAN peers evicted \(took) after bob left")
            #expect(world.lanDatagramsReceived(by: alice, from: bob) == heardFromBob)
            #expect(world.lanDatagramsReceived(by: bob, from: alice) == heardFromAlice)
            #expect(!(await alice.routeIsOnLAN(to: bob)))
            #expect(alice.hubInterfaceUp && bob.hubInterfaceUp)

            let carriedBefore = world.dataPacketsCarried(to: bob).count
            await alice.openChat(with: bob)
            let hello = try await alice.send("hi bob, through the hub", to: bob)
            try await world.advance(upTo: 60) {
                try await alice.status(of: hello) == MessageStatus.delivered
            }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.count == 1)
            #expect(atBob.first?.body == "hi bob, through the hub")
            #expect(world.dataPacketsCarried(to: bob).count > carriedBefore,
                    "the message did not reach bob over his hub socket")

            await world.shutDown()
        }
    }
}
