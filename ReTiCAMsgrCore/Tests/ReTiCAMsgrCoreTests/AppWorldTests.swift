import Testing
import Foundation
import ComposableArchitecture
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
            let hello = await alice.send("hello bob", to: bob)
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
            let reply = await bob.send("hi alice", to: alice)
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
}
