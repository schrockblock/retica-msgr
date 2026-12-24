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
//    a store is made, and on every turn of `quiet()`; each `TestStore` puts back the setting it
//    found when released). A turn that finds it off restarts the idle count (the turns before it
//    may have run work off the main queue, so they show nothing) and records an Issue, so a
//    non-serial window is loud in every process. Once the first world is made the setting stays on
//    for the rest of the process: nothing turns it back off except a store made before that world,
//    when it is released.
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
// Repeatability alone does not show that the quiet is complete. Under the one serial FIFO order,
// any fixed turn count repeats exactly, including a count that cuts work short (ReTiCA's review of
// fe4386c, F-1: its determinism test passed at `idleTurns = 1`). Two guards stand for
// completeness, as in the library:
// (a) `WorldActivity` keeps the longest chain that stayed unseen for some turns and then acted
//     again (`longestUnseen`, printed as `QUIET longestUnseen` at every `AppWorld.shutDown`), and
//     `shutDown` records an Issue when it reaches `idleTurns / 2` (`reportLongChain`).
//     `idleTurns` is 16, so the Issue is at 8. `aChainUnseenForHalfTheQuietIsReported` shows the
//     tripwire fires. The measure counts main-queue turns only (`WorldActivity.quiet`,
//     `DatabaseWork`): every phone's database is a `CountedDatabase`, which counts each
//     asynchronous access from its issue to its caller's return, and a marker posted behind each
//     turn's statements covers GRDB work no access counts (an observation's re-fetch). While
//     any database access or marker is in flight on any phone, the turns are GRDB's, and the
//     count restarts when nothing is. The gate is one for the whole world, not per phone or per
//     chain: a 10-turn main-queue chain reads 0 while an unrelated write on one phone's database
//     holds GRDB's queue for 50 ms (review of 5d290b1..13a5bf6, N-1, probed). `shutDown`
//     prints the share of quiet turns that began with the gate closed (`gateClosed N of M` on
//     the `QUIET longestUnseen` line; print only). (S33; S32
//     instead dropped every chain with database work in it, so a chain that ends in a write was
//     never measured: review of 5d290b1, F-1). Issuing an access is acting, so a chain that ends
//     in one is measured up to its issue. `aChainEndingInADatabaseWriteIsMeasured` shows the
//     tripwire fires for one. A chain that a marker's own latency or an uncounted observation's
//     work overlaps is under-measured (its count restarts). Measured: 5 turns at most in every
//     world of the full run of fix round 3 (s33-run1: the matrix and every AppWorld suite, 1257
//     shutdowns; the 8 and 10s there are the tripwire tests' own chains), 4 at 16 and at 128
//     turns in `aLongerQuietChangesNothing`, and 4 in 20 runs out of 20 of `lan→hub
//     orphanQuitBeforeFlush online tiny` alone.
//     The guard's limit (review F-6): a chain is measured from the start of the window in which it
//     acts. It bounds chains that act within a window, and catches a chain that grows by a few
//     turns at a time. A chain longer than both windows of one `AppWorld.quiet()` and its barrier
//     (2 × `idleTurns`) is cut: the quiet returns first, and the chain is measured, if at all, only
//     by what is left of it in the window where it lands (`aChainEndingInADatabaseWriteIsMeasured`
//     at 40 yields: 8 of 16). One longer than that window too is cut and never measured.
// (b) `aLongerQuietChangesNothing` runs one ordering-sensitive cell (`listener→lan
//     orphanKilledReusedConn online tiny`: who reconnects first decides it) at `idleTurns` and at
//     8 × `idleTurns`, and requires identical records (`AppRunRecord`: ORPHAN, KILLED and FAIL
//     lines, and every store's write, dial, interface-up, control and arrival times; destinations
//     by owner, since identities are fresh in every world). Measured limit, as in the library: at
//     `idleTurns = 1` the records at 1 and 8 turns were still identical (`settle` re-runs its pass
//     until nothing is carried, and `AppWorld.quiet()` repeats its rounds until nothing changes, so
//     cut work usually lands in a later pass of the same instant). That mutation is caught by (a),
//     in the 8-turn run of (b), where the 4-turn chain is half the quiet. So (b) on this cell
//     detects only a cut that changes what is carried, and (a) is the guard that bounds the count.
//     It also guards the jump past the window (ruling S34): its 128-turn run measures every chain
//     up to 128 turns whole, and the longest must be under half the BASE `idleTurns` (16). A main-
//     actor task in the cell's world that yields 20 times and then acts, or writes to a phone's
//     database, fails it (fix round 3 mutations: 16 measured, both versions).
//
// What this does not cover:
// - Work that is not a Swift job on the main serial executor or a GRDB access (another
//   `DispatchQueue`, a thread, a real `Task.sleep`).
// - A chain of work that does none of the things above for `idleTurns` turns: cut, the same way on
//   every run. Guard (a) reports one that acts within a window at half that; see its limit above.
// - `AppWorld.quiet()` and `settle()` loop until a round sees nothing new: a livelock would loop
//   forever. Each has the same wall-clock watchdog (`OuterWatchdog`, 600 s), Issue only.
// - No timer fires during a stamp search. A search takes no virtual time in a world, so a cancel
//   or re-stamp during the search, a path expiring, a retry or a link timeout can never land
//   mid-search. On a device a search at production cost takes seconds and timers run meanwhile.
//   The held-generator unit tests of the library (`LXMFStampQueueTests` and others) cover that,
//   not the worlds.
// - Ordering races between tasks. Every job runs in one serial FIFO order, so a race that depends
//   on which of two tasks runs first cannot happen in a world: for example the TCA
//   `cancelInFlight` registration race, where an older effect cancels a newer one because its
//   cancel id registers when its task starts. Under FIFO the older effect always registers first.
// - `quiet()` has no bound: a stamp search that never ends hangs the suite. A real-time watchdog
//   (`WorldActivity.watchdog`, 600 s of wall time for a single `WorldActivity.quiet()`) records an
//   Issue so the hang is named, but it never ends the step, so the order of work is the same with
//   or without it. Why 600 s, not the library's 120 s: the app's worlds run real stamp searches at
//   the app's costs, and one of them is long. `hub→lan hubEntryDisabled asleepUnregistered 431`
//   takes 184-285 s of wall time in every full run (s31-run1, s31-run2, s32-run1), and with 120 s
//   one quiet of it passed the limit with a search running (s32-run1); how the time splits between
//   its searches was not measured. 600 s is about twice
//   that whole cell, and still names a search that never ends within ten minutes.
// - The synchronous database barriers (`Phone.waitForDatabase`, `barrierWriteWithoutTransaction`
//   on the phone's in-memory `DatabaseQueue`) block the main thread until GRDB's queue has done
//   what was asked before. One hangs only if a job on that queue waits on the main thread or never
//   ends. Nothing does today: no app source or AppWorld closure that runs on the database calls
//   `DispatchQueue.main.sync` or `MainActor.assumeIsolated`, and GRDB delivers observations to the
//   main queue asynchronously. Covered anyway by `BarrierWatchdog`: a background timer writes a
//   line to standard error once a barrier has blocked for 600 s (no Issue can be recorded from a
//   blocked main thread), and the barrier records an Issue if it returns late. Neither ends the
//   wait.

/// Where a run's record goes (`AppWorldDeterminismTests.aLongerQuietChangesNothing`): bound around
/// a run, every world made inside it adds what its stores did at `shutDown` (`AppWorld.recordRun`),
/// and every matrix result line printed with `line` (ORPHAN, KILLED) is added too.
enum AppRunRecord {
    @TaskLocal static var sink: LockIsolated<[String]>?
    /// Bound around a run: the longest unseen chain (`WorldActivity.longestUnseen`) of every world
    /// made inside it, as each shuts down.
    @TaskLocal static var longest: LockIsolated<Int>?

    /// Print `text` and add it to the bound record.
    static func line(_ text: String) {
        print(text)
        sink?.withValue { $0.append(text) }
    }
}

/// Keeps the main serial executor on.
enum MainSerial {
    private static let restores = LockIsolated(0)

    /// Turn it on if something turned it off, and count the times it was off. True if it was off.
    @discardableResult
    static func keep() -> Bool {
        guard !uncheckedUseMainSerialExecutor else { return false }
        uncheckedUseMainSerialExecutor = true
        restores.withValue { $0 += 1 }
        return true
    }

    /// Times `keep()` found it off.
    static var timesFoundOff: Int { restores.value }
}

/// What a world's stores did, as the world can see it, and the stamp searches they are running.
final class WorldActivity: Sendable {
    /// Turns of the main actor's queue in a row with no activity before `quiet()` returns.
    static let idleTurns = 16
    /// The count in force: `idleTurns`, or what a test binds around a run (`aLongerQuietChangesNothing`).
    @TaskLocal static var turns = idleTurns
    /// Wall time one `quiet()` may take before it records an Issue (the header says why). It never
    /// ends the step.
    static let watchdog: Duration = .seconds(600)

    private let events = LockIsolated<UInt64>(0)
    private let searches = LockIsolated(0)
    private let longest = LockIsolated(0)
    private let reported = LockIsolated(false)
    /// Every turn of `quiet()` in this world, and those that began with the database gate closed
    /// (`DatabaseView.inFlight`: an access or a marker in flight on any phone). Printed at
    /// `AppWorld.shutDown` as `gateClosed N of M` (review N-1); read by nothing, so it changes no result.
    private let quietTurns = LockIsolated<(closed: Int, all: Int)>((0, 0))
    /// Test seam: called at the end of each turn of `quiet()` with the turn's number (from 1),
    /// before the next turn checks anything (`aStoreReleasedMidQuietIsCaught`).
    let afterTurn = LockIsolated<(@MainActor @Sendable (Int) -> Void)?>(nil)

    /// The longest chain of work this world's `quiet()` saw stay unseen for some turns and then act
    /// again: how close a chain came to being cut.
    var longestUnseen: Int { longest.value }

    /// Turns of `quiet()` that began with the database gate closed, and all turns of `quiet()`.
    var gateClosedTurns: (closed: Int, all: Int) { quietTurns.value }

    /// Record an Issue, once, if a chain stayed unseen for half the quiet or more: a chain a few
    /// awaits longer would be cut, the same way on every run (the header's guard (a)).
    func reportLongChain() {
        let chain = longest.value, turns = Self.turns
        guard chain * 2 >= turns, chain > 0 else { return }
        let first = reported.withValue { done -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        Issue.record("""
            WorldActivity: a chain of work stayed unseen for \(chain) turns and then acted again; a quiet waits \
            \(turns), so it is within \(turns - chain) turns of being cut. Raise idleTurns or make the chain \
            visible (AppWorldQuiet.swift).
            """)
    }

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
    /// unchanged. Every turn checks the main serial executor first (`MainSerial.keep`): found off,
    /// the idle count restarts and an Issue is recorded. Past `watchdog` of wall time it records an
    /// Issue, once, and goes on waiting.
    ///
    /// The chain measure (`longestUnseen`) counts main-queue turns only. `database` is the world's
    /// view of the phones' databases, whose work runs on GRDB's own queue in real time
    /// (`DatabaseWork`): while an access issued through a `CountedDatabase` is not done, or a marker
    /// posted behind a turn's statements (`database.mark()`) has not run (`database.inFlight()`),
    /// the turns are GRDB's, not the main queue's, and the count restarts when nothing is in
    /// flight. Issuing an access is acting (`seen()` counts it), so a chain that ends in a database
    /// access is measured up to the turn it was issued, and a chain that follows one is measured
    /// from when the access was done and its caller back. Every chain of half the quiet or more is
    /// printed (`QUIET chain`), with the turn it ended at.
    @MainActor
    func quiet(seen: () -> UInt64 = { 0 }, database: DatabaseView = .none) async {
        let turns = Self.turns
        let started = ContinuousClock.now
        var watched = false
        var idle = 0
        var turn = 0
        // Idle turns since the last act or the last turn with database work in flight.
        var mainTurns = 0
        while idle < turns {
            if MainSerial.keep() {
                Issue.record("""
                    MainSerial: the main serial executor was off during a world's quiet (a TestStore made before \
                    the world was released?); work in the turns before ran off the main queue, so the idle count \
                    restarts (AppWorldQuiet.swift).
                    """)
                idle = 0
            }
            let mark = (events.value, seen(), database.statements())
            let inFlight = database.inFlight()
            quietTurns.withValue { counts in
                counts.all += 1
                if inFlight { counts.closed += 1 }
            }
            await Task.yield()
            let acted = events.value != mark.0 || seen() != mark.1
            if database.statements() != mark.2 { database.mark() }
            if searches.value == 0, !acted {
                idle += 1
                mainTurns = inFlight ? 0 : mainTurns + 1
            } else {
                if acted, mainTurns > 0 {
                    let chain = mainTurns
                    longest.withValue { $0 = max($0, chain) }
                    if chain * 2 >= turns {
                        print("QUIET chain \(chain) of \(turns) at turn \(turn) of a quiet")
                    }
                }
                mainTurns = 0
                idle = 0
            }
            if !watched, ContinuousClock.now - started > Self.watchdog {
                watched = true
                Issue.record("""
                    WorldActivity: one quiet() has run \(Self.watchdog) of wall time (searches running: \
                    \(searches.value)); a stamp search that never ends? The step goes on waiting.
                    """)
            }
            turn += 1
            if let hook = afterTurn.value { hook(turn) }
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

    /// The link-request key search: unwrapped, a quiet cut it short and the link timed out on the
    /// world clock instead (the app stamps every link request, `NetworkStampPolicy`).
    static func counting(_ generator: LinkKeyStampGenerator, _ activity: WorldActivity) -> LinkKeyStampGenerator {
        LinkKeyStampGenerator { material, cost in await activity.searching { await generator.generate(material, cost) } }
    }
}

/// The real-time watchdog of a phone's synchronous database barrier (`Phone.waitForDatabase`). The
/// barrier blocks the main thread, so no Issue can be recorded from it while it hangs: one timer on
/// a background queue checks every 10 s and writes a line to standard error, once per barrier, when
/// one has waited past `WorldActivity.watchdog`; and the barrier records an Issue when it returns
/// late. Neither ends the wait, so the order of work is the same with or without it.
enum BarrierWatchdog {
    private static let since = LockIsolated<ContinuousClock.Instant?>(nil)
    private static let warned = LockIsolated(false)
    private static let timer: DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "AppWorld.BarrierWatchdog"))
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler {
            guard let started = since.value, ContinuousClock.now - started > WorldActivity.watchdog,
                  !warned.value else { return }
            warned.setValue(true)
            FileHandle.standardError.write(Data("""
                AppWorld: a database barrier has blocked the main thread for over \(WorldActivity.watchdog) of wall \
                time: a job on a phone's GRDB queue is waiting on the main thread, or never ends (AppWorldQuiet.swift).

                """.utf8))
        }
        timer.resume()
        return timer
    }()

    /// Run `barrier` (blocking) under the watchdog.
    static func run(_ barrier: () -> Void) {
        _ = timer
        let started = ContinuousClock.now
        since.setValue(started)
        warned.setValue(false)
        barrier()
        since.setValue(nil)
        let took = ContinuousClock.now - started
        if took > WorldActivity.watchdog {
            Issue.record("AppWorld: a database barrier blocked the main thread for \(took) of wall time (AppWorldQuiet.swift)")
        }
    }
}

/// The wall-clock watchdog of an outer loop (`AppWorld.quiet()`, `settle()`): a livelock in which
/// every round sees something new ends each inner `WorldActivity.quiet()` quickly, so only the loop
/// itself can name it. Past `WorldActivity.watchdog` it records an Issue, once, and the loop goes on.
struct OuterWatchdog {
    let name: String
    let started = ContinuousClock.now
    private let fired = LockIsolated(false)

    init(_ name: String) { self.name = name }

    func check() {
        guard !fired.value, ContinuousClock.now - started > WorldActivity.watchdog else { return }
        fired.setValue(true)
        Issue.record("\(name) has looped for \(WorldActivity.watchdog) of wall time: every round saw something new (a livelock?). It goes on looping (AppWorldQuiet.swift).")
    }
}

/// What `WorldActivity.quiet()` sees of the phones' databases (see there): the statements run so far,
/// whether a marker posted behind database work has not run yet, and how to post one.
struct DatabaseView {
    var statements: () -> UInt64
    var inFlight: () -> Bool
    var mark: () -> Void

    /// No database: nothing is ever in flight.
    static var none: DatabaseView { DatabaseView(statements: { 0 }, inFlight: { false }, mark: {}) }
}

/// The database work of a world that runs on GRDB's queues, as `DatabaseView` reads it:
/// - accesses: every asynchronous access the app (or a test) makes through a phone's
///   `CountedDatabase`, counted from when it is issued on the main queue until it is done (for an
///   `await`, until the caller is back on the main queue), and how many were ever issued;
/// - markers: posted behind a turn's statements on every phone's queue
///   (`asyncWriteWithoutTransaction` on the base queue, which runs no statement and commits
///   nothing), each counted off when it runs. They cover GRDB work no access counts, such as an
///   observation's re-fetch after a commit.
final class DatabaseWork: Sendable {
    private let pendingMarkers = LockIsolated(0)
    let accesses = LockIsolated(0)
    let issued = LockIsolated<UInt64>(0)

    /// An access is in flight, or a marker has not run yet.
    var inFlight: Bool { accesses.value > 0 || pendingMarkers.value > 0 }

    /// Post one marker on each database.
    func post(on databases: [CountedDatabase]) {
        for database in databases {
            pendingMarkers.withValue { $0 += 1 }
            database.base.asyncWriteWithoutTransaction { [pendingMarkers] _ in pendingMarkers.withValue { $0 -= 1 } }
        }
    }

    func begin() {
        issued.withValue { $0 &+= 1 }
        accesses.withValue { $0 += 1 }
    }

    func end() { accesses.withValue { $0 -= 1 } }
}

/// A phone's database as the app and the tests use it: `base` (the in-memory `DatabaseQueue`),
/// with every asynchronous access counted in `work` (`DatabaseWork`). Built like GRDB's own
/// `AnyDatabaseWriter`: every requirement forwards to `base`. A synchronous access blocks its
/// caller, so no turn of the main queue passes during it, and it is not counted; an observation
/// (`_add`) is not counted either (the markers cover its re-fetches).
final class CountedDatabase: Sendable {
    let base: any DatabaseWriter
    let work: DatabaseWork

    init(_ base: any DatabaseWriter, work: DatabaseWork) {
        self.base = base
        self.work = work
    }

    private func counted<T>(_ access: () async throws -> T) async rethrows -> T {
        work.begin()
        defer { work.end() }
        return try await access()
    }

    private func counted<T>(_ callback: @escaping @Sendable (T) -> Void) -> @Sendable (T) -> Void {
        work.begin()
        return { [work] value in
            callback(value)
            work.end()
        }
    }
}

extension CountedDatabase: DatabaseReader {
    var configuration: Configuration { base.configuration }
    var path: String { base.path }
    func close() throws { try base.close() }
    func interrupt() { base.interrupt() }

    @_disfavoredOverload
    func read<T>(_ value: (Database) throws -> T) throws -> T { try base.read(value) }

    func read<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        try await counted { try await base.read(value) }
    }

    func asyncRead(_ value: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.asyncRead(counted(value))
    }

    @_disfavoredOverload
    func unsafeRead<T>(_ value: (Database) throws -> T) throws -> T { try base.unsafeRead(value) }

    func unsafeRead<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        try await counted { try await base.unsafeRead(value) }
    }

    func asyncUnsafeRead(_ value: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.asyncUnsafeRead(counted(value))
    }

    func unsafeReentrantRead<T>(_ value: (Database) throws -> T) throws -> T { try base.unsafeReentrantRead(value) }

    func _add<Reducer: ValueReducer>(
        observation: ValueObservation<Reducer>,
        scheduling scheduler: some ValueObservationScheduler,
        onChange: @escaping @Sendable (Reducer.Value) -> Void
    ) -> AnyDatabaseCancellable {
        base._add(observation: observation, scheduling: scheduler, onChange: onChange)
    }
}

extension CountedDatabase: DatabaseWriter {
    @_disfavoredOverload
    func writeWithoutTransaction<T>(_ updates: (Database) throws -> T) rethrows -> T {
        try base.writeWithoutTransaction(updates)
    }

    func writeWithoutTransaction<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await counted { try await base.writeWithoutTransaction(updates) }
    }

    @_disfavoredOverload
    func barrierWriteWithoutTransaction<T>(_ updates: (Database) throws -> T) throws -> T {
        try base.barrierWriteWithoutTransaction(updates)
    }

    func barrierWriteWithoutTransaction<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        try await counted { try await base.barrierWriteWithoutTransaction(updates) }
    }

    func asyncBarrierWriteWithoutTransaction(_ updates: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.asyncBarrierWriteWithoutTransaction(counted(updates))
    }

    func asyncWriteWithoutTransaction(_ updates: @escaping @Sendable (Database) -> Void) {
        base.asyncWriteWithoutTransaction(counted(updates))
    }

    func unsafeReentrantWrite<T>(_ updates: (Database) throws -> T) rethrows -> T {
        try base.unsafeReentrantWrite(updates)
    }

    func spawnConcurrentRead(_ value: @escaping @Sendable (Result<Database, Error>) -> Void) {
        base.spawnConcurrentRead(counted(value))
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
