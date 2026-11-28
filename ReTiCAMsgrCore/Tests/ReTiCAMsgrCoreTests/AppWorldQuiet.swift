import Testing
import Foundation
import ComposableArchitecture
import GRDB
import ReTiCA
import ReTiCANode
import ReTiCATransport

// MARK: - A step ends on quiet, not on a pause in real time
//
// The same rule as ReTiCA's `MessagingWorld` (Tests/ReTiCANodeTests/WorldQuiet.swift, Task 11e,
// review F-1), copied here because a test target cannot be imported. `AppWorld.settle` ends a step
// only when nothing the world started for this instant is still going. Before, a step ended after
// four idle passes 300 µs apart in REAL time.
//
// 1. One thread, one queue: every job runs on the main serial executor (`MainSerial.keep`, before
//    a store is made and before every pass; each `TestStore` puts back the setting it found when
//    released).
// 2. Quiet is judged by what the world sees: `WorldActivity.quiet()` yields its turn on the main
//    actor's queue until `WorldActivity.idleTurns` turns in a row pass in which no store of the
//    world reduced an action, no driver was called, no sleep on the world clock began or ended, no
//    stamp search was running, and nothing was committed to a phone's database.
// 3. Work done in real time is waited for: a stamp search through the world's counting wrapper of
//    its generator (`Wiring.apply`), and every phone's database, whose writes and reads run on
//    GRDB's own queue: `AppWorld.quiet()` waits on each database with a barrier write, then runs
//    to quiet again, until a round changes nothing.
//
// And the clock moves from one pending deadline to the next (`WorldClock.advance`), with quiet at
// each, so what one deadline's sleepers start ends before the clock reaches the next one.
//
// What this does not cover: work that is not a Swift job on the main serial executor or a GRDB
// access (another `DispatchQueue`, a thread, a real `Task.sleep`), and a chain of work that does
// none of the things above for `idleTurns` turns (cut, the same way on every run).

/// Keeps the main serial executor on.
enum MainSerial {
    private static let restores = LockIsolated(0)

    /// Turn it on if something turned it off, and count the times it was off.
    static func keep() {
        guard !uncheckedUseMainSerialExecutor else { return }
        uncheckedUseMainSerialExecutor = true
        restores.withValue { $0 += 1 }
    }

    /// Times `keep()` found it off.
    static var timesFoundOff: Int { restores.value }
}

/// What a world's stores did, as the world can see it, and the stamp searches they are running.
final class WorldActivity: Sendable {
    /// Turns of the main actor's queue in a row with no activity before `quiet()` returns.
    static let idleTurns = 8

    private let events = LockIsolated<UInt64>(0)
    private let searches = LockIsolated(0)

    /// Something happened: an action, a sleep begun or ended, a search begun or ended.
    func note() { events.withValue { $0 &+= 1 } }

    /// Every activity noted so far.
    var count: UInt64 { events.value }

    /// Run a stamp search, counted while it runs.
    func searching<T>(_ search: () async -> T) async -> T {
        searches.withValue { $0 += 1 }
        note()
        let result = await search()
        searches.withValue { $0 -= 1 }
        note()
        return result
    }

    /// Returns once no stamp search is running and `idleTurns` turns of the main actor's queue in a
    /// row have passed with nothing noted and `seen()` (what the world's drivers and databases hold)
    /// unchanged.
    @MainActor
    func quiet(seen: () -> UInt64 = { 0 }) async {
        MainSerial.keep()
        var idle = 0
        while idle < Self.idleTurns {
            let mark = (events.value, seen())
            await Task.yield()
            if searches.value == 0, events.value == mark.0, seen() == mark.1 { idle += 1 } else { idle = 0 }
        }
    }

    static func counting(_ generator: LXMFStampGenerator, _ activity: WorldActivity) -> LXMFStampGenerator {
        LXMFStampGenerator(
            deliveryStamp: { id, cost in await activity.searching { await generator.deliveryStamp(id, cost) } },
            propagationPack: { message, recipient, ratchet, timestamp, cost in
                await activity.searching { await generator.propagationPack(message, recipient, ratchet, timestamp, cost) }
            },
            peeringKey: { id, cost in await activity.searching { await generator.peeringKey(id, cost) } })
    }

    static func counting(_ generator: PathRequestStampGenerator, _ activity: WorldActivity) -> PathRequestStampGenerator {
        PathRequestStampGenerator { material, cost in await activity.searching { await generator.generate(material, cost) } }
    }

    static func counting(_ generator: DestinationStampGenerator, _ activity: WorldActivity) -> DestinationStampGenerator {
        DestinationStampGenerator { material, cost in await activity.searching { await generator.generate(material, cost) } }
    }
}

/// Every action a store reduces is activity the world sees.
struct Noting<Base: Reducer>: Reducer {
    let base: Base
    let activity: WorldActivity

    var body: some Reducer<Base.State, Base.Action> {
        Reduce { _, _ in
            activity.note()
            return .none
        }
        base
    }
}

// MARK: - A clock that knows who sleeps on it

/// The world's clock as the stores see it: the world's `TestClock`, with every pending sleep's
/// deadline on record, so the world can move time from one deadline to the next and let all that
/// woke at one instant finish before time moves on (`advance(to:)`). A sleep begun or ended is
/// activity.
struct WorldClock: Clock {
    typealias Instant = TestClock<Duration>.Instant
    typealias Duration = Swift.Duration

    let base: TestClock<Duration>
    let activity: WorldActivity
    private let pending = LockIsolated<(next: Int, deadlines: [Int: Instant])>((0, [:]))

    init(base: TestClock<Duration>, activity: WorldActivity) {
        self.base = base
        self.activity = activity
    }

    var now: Instant { base.now }
    var minimumResolution: Duration { base.minimumResolution }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = pending.withValue { pending -> Int in
            pending.next += 1
            pending.deadlines[pending.next] = deadline
            return pending.next
        }
        activity.note()
        defer {
            _ = pending.withValue { $0.deadlines.removeValue(forKey: id) }
            activity.note()
        }
        try await base.sleep(until: deadline, tolerance: tolerance)
    }

    /// The earliest deadline any task is sleeping until.
    var earliestDeadline: Instant? { pending.value.deadlines.values.min() }

    /// Move time to `target`, one pending deadline at a time; at each, `quiet` runs (the sleepers
    /// due wake, and all they start ends) before time moves on.
    @MainActor
    func advance(to target: Instant, quiet: () async -> Void) async {
        var wakes = 0
        while let next = earliestDeadline, next <= target {
            await base.advance(to: next)
            await quiet()
            wakes += 1
            if wakes > 100_000 {
                Issue.record("WorldClock: over 100 000 wakes before \(target); a timer re-arms at no delay?")
                break
            }
        }
        await base.advance(to: target)
        await quiet()
    }
}
