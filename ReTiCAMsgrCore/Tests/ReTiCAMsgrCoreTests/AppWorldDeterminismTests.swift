import Testing
import Foundation
import ComposableArchitecture
import GRDB
import ReTiCA
@testable import ReTiCAMsgrCore

// AppWorld runs the same way every time (Task 11e; rule 7 of ReTiCA's docs/testing-philosophy.md:
// until a run repeats, a difference between two matrix runs is evidence of nothing).
//
// 1. A step ends only when the work in flight has ended: a phone's database work runs on GRDB's own
//    queue, in real time, and `settle` must wait for it (AppWorldQuiet.swift). Before Task 11e a
//    step ended after four idle passes 300 µs apart.
// 2. Where the world walks a Dictionary and the walk decides what a store is told first, it walks
//    a sorted order (review F-3): a Dictionary's order differs from one instance to the next, even
//    in one process, so each check runs in several worlds.

@MainActor
@Suite(.serialized)
struct AppWorldDeterminismTests {
    static let worlds = 4

    /// Work that takes real time on a phone's database queue (a write that holds it 50 ms): one
    /// `settle` must not return before it has ended.
    @Test func aStepWaitsForDatabaseWorkInFlight() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let done = LockIsolated(false)
            let database = alice.database
            Task {
                try await database.write { _ in
                    Thread.sleep(forTimeInterval: 0.05)
                    done.setValue(true)
                }
            }
            await world.settle()
            #expect(done.value, "settle returned while the database still worked")
            await world.shutDown()
        }
    }

    /// The hub's connections to its clients come up in the order of their keys, in every world.
    @Test func theHubsConnectionsComeUpInKeyOrder() async throws {
        try await withMainSerialExecutor {
            for _ in 0..<Self.worlds {
                let world = AppWorld()
                for name in ["dave", "alice", "carol", "bob", "erin"] { _ = world.phone(name) }
                let hub = world.hub()
                await hub.start()
                let order = world.connectOrder[AppWorld.hubHost] ?? []
                #expect(order.count == 5)
                #expect(order == order.sorted(), "the hub's connections came up in \(order)")
                await world.shutDown()
            }
        }
    }

    /// A phone whose hub dial and listener dial both wait has both answered in one pass, in the
    /// order of their keys, in every world.
    @Test func aPhonesWaitingDialsAreAnsweredInKeyOrder() async throws {
        try await withMainSerialExecutor {
            for _ in 0..<Self.worlds {
                let world = AppWorld()
                let alice = world.phone("alice", listens: true)
                let bob = world.phone("bob", dialsListenerOf: "alice")
                let hub = world.hub()
                await hub.start()
                await alice.launch()
                world.silence(bob, on: .hub)
                world.silence(bob, on: .listener)
                await bob.open()
                await world.advance(seconds: 2)
                #expect(world.dialAnswerOrder["bob"] == nil, "bob's dials wait while he is silenced")
                world.restore(bob, on: .hub)
                world.restore(bob, on: .listener)
                await world.advance(seconds: 1)
                let order = world.dialAnswerOrder["bob"] ?? []
                #expect(order.count == 2, "both of bob's dials were answered: \(order)")
                #expect(order == order.sorted(), "bob's dials were answered in \(order)")
                await world.shutDown()
            }
        }
    }

    /// Several connections to one listener that stop carrying at the same moment die in the order
    /// of their connection ids, in every world.
    @Test func aListenersConnectionsDieInIdOrder() async throws {
        try await withMainSerialExecutor {
            for _ in 0..<Self.worlds {
                let world = AppWorld()
                let alice = world.phone("alice", listens: true)
                let dialers = ["bob", "carol", "dave"].map { world.phone($0, dialsListenerOf: "alice") }
                let hub = world.hub()
                await hub.start()
                await alice.launch()
                for dialer in dialers { await dialer.launch() }
                await world.advance(seconds: 5)
                #expect(world.listenerConnections(of: alice, from: dialers[0]) >= 1)
                world.silence(alice, on: .listener)
                await world.advance(seconds: AppWorldTCP.keepaliveGivesUp + 2)
                let order = world.listenerDeathOrder["alice"] ?? []
                #expect(order.count >= 3, "alice's accepted connections died: \(order)")
                #expect(order == order.sorted(), "alice's connections died in \(order)")
                await world.shutDown()
            }
        }
    }
}
