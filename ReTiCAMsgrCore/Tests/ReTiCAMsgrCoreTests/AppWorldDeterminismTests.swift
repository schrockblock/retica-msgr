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
    /// order of their keys, in every world. Two keys: unsorted, a world is still in key order half
    /// the time, so this runs 16 worlds (review F-7b: the mutation then passes 1 time in 2^16).
    @Test func aPhonesWaitingDialsAreAnsweredInKeyOrder() async throws {
        try await withMainSerialExecutor {
            for _ in 0..<16 {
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

    // MARK: The quiet is complete, not only repeatable (S32, the library review's F-1 and F-2)

    /// An ordering-sensitive cell: who reconnects first after Alice's relaunch, Bob on the LAN or
    /// Carol by her listener redial, decides it (ruling S31).
    static let sensitive = "listener→lan orphanKilledReusedConn online tiny"

    static func sensitiveCell() throws -> AppTransitionCell {
        try #require(AppTransitionMatrix.cells(.orphan, first: .listener, only: [.orphanKilledReusedConn])
            .first { $0.testDescription == Self.sensitive })
    }

    /// The cell's record (`AppRunRecord`), run once, and the longest unseen chain of its worlds.
    static func record(_ cell: AppTransitionCell) async throws -> (lines: [String], longest: Int) {
        let sink = LockIsolated<[String]>([])
        let longest = LockIsolated(0)
        _ = try await AppRunRecord.$sink.withValue(sink) {
            try await AppRunRecord.$longest.withValue(longest) {
                try await AppTransitionScenario.run(cell)
            }
        }
        return (sink.value, longest.value)
    }

    /// Repeating is not being complete: under one serial order a quiet that cuts work short cuts it
    /// the same way every run (review F-1). The sensitive cell, at `idleTurns` and at 8 × `idleTurns`,
    /// must write, dial and come up at the same times and print the same lines. What this catches,
    /// measured (AppWorldQuiet.swift, guard (b)): a cut that changes what is carried. A quiet cut
    /// short (`idleTurns = 1`) gave identical records at 1 and 8 turns, because the world repeats
    /// its passes until nothing changes; this test catches that only through the tripwire, guard
    /// (a), in its 8-turn run.
    /// It also guards the jump past the window (ruling S34, review F-6): in the long run every
    /// chain up to 8 × `idleTurns` acts inside a window and is measured whole, so the longest is
    /// checked against the base count, half of `idleTurns`. A chain that has grown past one normal
    /// quiet (cut there, and read short or not at all) fails here.
    @Test func aLongerQuietChangesNothing() async throws {
        try await withMainSerialExecutor {
            let cell = try Self.sensitiveCell()
            let counts = [WorldActivity.idleTurns, 8 * WorldActivity.idleTurns]
            var records: [[String]] = []
            var longest: [Int] = []
            for turns in counts {
                let run = try await WorldActivity.$turns.withValue(turns) { try await Self.record(cell) }
                records.append(run.lines)
                longest.append(run.longest)
            }
            #expect(longest[1] * 2 < WorldActivity.idleTurns,
                    "in the run at \(counts[1]) turns a chain stayed unseen for \(longest[1]) turns: at \(WorldActivity.idleTurns) it would be cut, or within \(WorldActivity.idleTurns - longest[1]) turns of it")
            let first = records[0]
            #expect(first.contains { $0.hasPrefix("ORPHAN \(Self.sensitive)") }, "the cell ran to its ORPHAN line")
            #expect(first.contains { $0.hasPrefix("PORT alice") }, "the world recorded what alice did")
            let record = records[1]
            let differs = zip(first, record).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                ?? (first.count == record.count ? nil : min(first.count, record.count))
            #expect(differs == nil, """
                the run at \(counts[1]) idle turns differs from the run at \(counts[0]) at line \(differs.map(String.init) ?? "-") of \(first.count): \
                \(differs.map { $0 < first.count ? first[$0] : "(end)" } ?? "") / \(differs.map { $0 < record.count ? record[$0] : "(end)" } ?? "")
                """)
        }
    }

    /// The tripwire of guard (a) (AppWorldQuiet.swift) fires: a chain that yields 10 times unseen
    /// and then acts is seen by a quiet of 16 turns, and is half of it or more.
    @Test func aChainUnseenForHalfTheQuietIsReported() async {
        await withMainSerialExecutor {
            let world = AppWorld()
            let activity = world.activity
            Task { @MainActor in
                for _ in 0..<10 { await Task.yield() }
                activity.note()
            }
            await WorldActivity.$turns.withValue(16) { await activity.quiet() }
            #expect(activity.longestUnseen >= 8 && activity.longestUnseen < 16,
                    "the chain's unseen turns: \(activity.longestUnseen) of 16")
            WorldActivity.$turns.withValue(16) {
                withKnownIssue("the tripwire's own Issue") {
                    activity.reportLongChain()
                }
            }
            await world.shutDown()
        }
    }

    /// The tripwire measures a chain that ends in a database access (review of 5d290b1, F-1: the
    /// app's commonest chain shape, which S32 left out). A main-queue chain of `n` unseen yields and
    /// then a GRDB write:
    ///  - n = 10: the write lands inside the quiet, and the chain is measured as half the quiet or
    ///    more, so the tripwire fires, as it does for a chain that ends in a noted act.
    ///  - n = 40: longer than both windows of one `AppWorld.quiet()` (2 × 16), so the quiet returns
    ///    with the write still pending, the same way every run. That must not pass silently: the
    ///    next settle's quiet sees the write land and measures the rest of the chain (40 - 32 turns
    ///    and the write's latency), which fires the tripwire.
    @Test(arguments: [10, 40])
    func aChainEndingInADatabaseWriteIsMeasured(yields n: Int) async throws {
        await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let database = alice.database
            let done = LockIsolated(false)
            Task { @MainActor in
                for _ in 0..<n { await Task.yield() }
                try? await database.write { db in
                    try db.execute(sql: "CREATE TABLE IF NOT EXISTS chainProbe(x)")
                    done.setValue(true)
                }
            }
            await world.quiet()
            if n <= 2 * WorldActivity.turns {
                #expect(done.value, "a write \(n) turns down a chain had not landed when the quiet returned")
            } else {
                #expect(!done.value, "premise: a chain of \(n) turns is longer than one quiet")
                await world.settle()
                #expect(done.value, "the write never landed")
            }
            #expect(world.activity.longestUnseen * 2 >= WorldActivity.turns,
                    "the chain ending in a write was measured at \(world.activity.longestUnseen) of \(WorldActivity.turns) turns")
            withKnownIssue("the tripwire's own Issue") {
                world.activity.reportLongChain()
            }
            await world.shutDown()
        }
    }

    /// Guard F-2 (AppWorldQuiet.swift, item 1): a TestStore made while the main serial executor was
    /// off puts "off" back when it is released. Released in the middle of a quiet, the next turn
    /// must find it off, turn it back on and record an Issue. The store is released at the end of
    /// turn 3 (`afterTurn`), so no other job runs between the release and the next turn's check.
    /// The quiet is pinned to 16 turns so that this guard depends on the per-turn check alone.
    @Test func aStoreReleasedMidQuietIsCaught() async {
        let world = AppWorld()
        let box = StoreBox()
        uncheckedUseMainSerialExecutor = false
        box.store = TestStore(initialState: 0) { Reduce<Int, Bool> { _, _ in .none } }
        #expect(uncheckedUseMainSerialExecutor, "a TestStore turns it on when it is made")
        world.activity.afterTurn.setValue { turn in
            if turn == 3 { box.store = nil }
        }
        await withKnownIssue("the F-2 Issue") {
            await WorldActivity.$turns.withValue(16) { await world.activity.quiet() }
        }
        world.activity.afterTurn.setValue(nil)
        #expect(box.store == nil, "the store was released mid-quiet")
        #expect(uncheckedUseMainSerialExecutor, "the quiet turned the main serial executor back on")
        MainSerial.keep()
        await world.shutDown()
    }
}

/// Holds a store so a turn hook can release it (`aStoreReleasedMidQuietIsCaught`).
@MainActor
final class StoreBox: Sendable {
    var store: TestStoreOf<Reduce<Int, Bool>>?
}
