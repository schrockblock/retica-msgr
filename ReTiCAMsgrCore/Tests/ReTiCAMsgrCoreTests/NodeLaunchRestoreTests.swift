import ComposableArchitecture
import Foundation
import GRDB
import SQLiteData
import Testing
@testable import ReTiCAMsgrCore
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
import ReTiCAPush
import ReTiCATransport

// A propagation node's launch restore (docs/testing-philosophy.md in ReTiCA). The behaviour in one
// sentence: the messages a node stored are there after a relaunch, served and offered as before,
// and getting them back does no stamp work on the main thread.
//
// Real: `AppFeature` with the library's service node and store, the app's database with its
// migrations, `PropagationRestore`. Faked: the wire (no interface ever connects), the clock, the
// settings storage. Stamp work is counted at `LXStamper.workblockCounter`: once around every
// reducer call (the main thread, in the app) and once around the whole launch (the effects).
//
// Scenario matrix. Rows: what the table holds at launch. A cell with no test gives its reason.
//
// | stored rows at launch                 | boundary                         | expected                                                                 | test |
// |---------------------------------------|----------------------------------|--------------------------------------------------------------------------|------|
// | every row has a value (the regression)| relaunch after the node stored   | 0 workblocks in a reducer and 0 anywhere; store, served and offer as before the relaunch | aNodeModeLaunchRestoresStoredEntriesWithNoStampWork |
// | no row has a value                    | first launch after the upgrade   | nothing restored unvalidated; 1 workblock per row, none in a reducer; values written in one transaction; times kept | rowsWithoutAValueAreBackfilledAwayFromTheReducer |
// | (the same table, back-fill complete)  | second launch                    | 0 workblocks anywhere, no write, same store                              | same test, second run |
// | some rows with, some without          | launch                           | the valued ones at once (their value trusted), the rest back-filled; oldest-first order across both | aMixRestoresTheValuedRowsAtOnceAndBackfillsTheRest |
// | a row whose stamp is not valid, one too short to carry a stamp, one stored under another entry's id | launch | each is deleted and the peers forget it; the valid row is kept; a second launch spends nothing on them | rowsThatFailValidationAreDeletedAndForgotten |
// | no rows                               | launch                           | peers restored, no back-fill batch, no write, 0 workblocks               | anEmptyTableStartsNoBackfill |
// | rows without a value                  | node mode off                    | table not read: rows untouched, 0 workblocks                             | withNodeModeOffTheRowsAreLeftAlone |
// | rows without a value                  | node mode turned on after launch | none: the read is the launch's own effect, started once per run from the same place (WorkingSetLaunchTests.wsLaunchTurningNodeModeOnReadsThePropagationStoreOnce) | none |
// | rows without a value                  | quit during the back-fill        | whole batches are done, the batch in flight is not written; the next launch restores the done rows at once and takes only the rest | aQuitPartWayLeavesWholeBatchesDoneAndTheNextLaunchTakesTheRest |
// | an old-schema table (no value column) | the migration                    | rows survive with no value and their stored time; the launch back-fills them | anOldSchemaTableIsMigratedAndBackfilled |
// | a row valued under a lower cost       | launch                           | none here: the store's rule, ReTiCA PropagationStoreRestoreTests.restoreKeepsAnEntryStoredUnderALowerCost | none |
// | more rows than the storage limit      | launch                           | none here: the node's rule, ReTiCA LXMFServiceNodePeeringTests.restoreOverTheLimitReportsThePurge; the app's delete on `messagesPurged` is AppFeatureTests.purgedPropagationEntriesAreDeleted | none |
// | relay mode, normal mode               | launch                           | none: the read depends on node mode alone                                | none |
//
// Cost guards: batchesAreWrittenBeforeTheyJoinAndTheWorkStaysAtUtilityPriority (one write and one
// action per batch, the work at utility priority under a waiter that outranks it), the second run
// of rowsWithoutAValueAreBackfilledAwayFromTheReducer (a completed back-fill is never paid again),
// and AppFeatureTests.storedPropagationEntriesArePersisted (the value and time are written when
// stored).
//
// Not modelled: which thread the work runs on (a test store puts every task in the process on the
// main thread, so "not in a reducer call" is what is asserted here; the thread is a measurement on
// real data, not a test); a real process exit (a quit is a cancelled task here, and a batch is one
// transaction, so the stored result is the same); the database on disk (in memory here); a store at
// its size cap (40,000 rows); peers syncing while the back-fill runs (library tests cover the node's
// side of that: pendingEntriesStayWithThePeersUntilTheyJoin, anOfferOfAPendingEntryIsNotWanted).

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let day = 86_400.0
/// The cost every node in this file admits at: real stamps, cheap to make.
private let cost = 4.0
private let recipient = Data(repeating: 0xD7, count: 16)
private let otherRecipient = Data(repeating: 0xD8, count: 16)

private struct Fixture: Sendable {
    var bytes: Data
    var tid: Data
    var dest: Data
}

private func core(_ label: String, for dest: Data) -> Data {
    dest + Data(label.utf8) + Data(repeating: 0x5E, count: LXMessage.lxmfOverhead)
}

/// A propagation entry for `dest` with a PN stamp worth at least `cost`.
private func stamped(_ label: String, for dest: Data = recipient) async -> Fixture {
    let core = core(label, for: dest)
    let tid = LXMFPropagation.transientId(lxmfData: core)
    // A legacy stamp, valid through its workblock only. LXMF 1.3.2's order checks the new format
    // first, which takes no workblock, and at cost 4 about one legacy stamp in 16 passes that too: the
    // tests here count workblocks, so such a stamp is mined again.
    while true {
        let stamp = await LXStamper.generatePnStamp(transientId: tid, targetCost: cost)!
        if NetworkStamp.value(stamp: stamp, material: tid) < cost {
            return Fixture(bytes: core + stamp, tid: tid, dest: dest)
        }
    }
}

/// The same shape with a stamp that is not worth `cost` (15 candidates in 16 are not).
private func badlyStamped(_ label: String) -> Fixture {
    let core = core(label, for: recipient)
    for byte in UInt8.min...UInt8.max {
        let bytes = core + Data(repeating: byte, count: LXStamper.stampSize)
        if LXStamper.validatePnStamp(transientData: bytes, targetCost: cost) == nil {
            return Fixture(bytes: bytes, tid: LXMFPropagation.transientId(lxmfData: core), dest: recipient)
        }
    }
    fatalError("no invalid stamp among 256 candidates")
}

private func row(_ f: Fixture, at storedAt: Date, value: Double?, id: Data? = nil) -> PropagationEntryRow {
    PropagationEntryRow(transientIdHex: (id ?? f.tid).hexString, destinationHashHex: f.dest.hexString,
                        lxmfData: f.bytes, storedAt: storedAt, stampValue: value)
}

private func seed(_ db: any DatabaseWriter, _ rows: [PropagationEntryRow],
                  peers: [PNPeerTable.Peer] = []) async throws {
    try await db.write { db in
        for row in rows { try PropagationEntryRow.insert { row }.execute(db) }
        for row in PNPeerRow.rows(for: peers) { try PNPeerRow.insert { row }.execute(db) }
    }
}

/// The stored rows by transient id.
private func storedRows(_ db: any DatabaseWriter) async throws -> [String: PropagationEntryRow] {
    let rows = try await db.read { try PropagationEntryRow.all.fetchAll($0) }
    return Dictionary(uniqueKeysWithValues: rows.map { ($0.transientIdHex, $0) })
}

private func unvaluedCount(_ db: any DatabaseWriter) async throws -> Int {
    try await db.read {
        try Int.fetchOne($0, sql: "SELECT count(*) FROM propagationEntryRows WHERE stampValue IS NULL") ?? -1
    }
}

/// Counts the committed transactions that changed `propagationEntryRows`.
private final class EntryTableCommits: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    private var commits = 0

    var count: Int { lock.lock(); defer { lock.unlock() }; return commits }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        eventKind.tableName == "propagationEntryRows"
    }
    func databaseDidChange(with event: DatabaseEvent) { lock.lock(); changed = true; lock.unlock() }
    func databaseDidCommit(_ db: Database) {
        lock.lock(); if changed { commits += 1 }; changed = false; lock.unlock()
    }
    func databaseDidRollback(_ db: Database) { lock.lock(); changed = false; lock.unlock() }
}

private func observeCommits(_ db: any DatabaseWriter) -> EntryTableCommits {
    let observer = EntryTableCommits()
    db.add(transactionObserver: observer, extent: .observerLifetime)
    return observer
}

/// What one run of the app saw.
private final class Probe: Sendable {
    /// Stamp workblocks derived inside a reducer call: the main thread, in the app.
    let reducerWorkblocks = LXStamper.WorkblockCounter()
    /// What the launch read handed the node.
    let restores = LockIsolated<[LXMFServiceNode.Restore]>([])
    /// Each back-fill batch handed to the node: how many entries joined, how many rows were refused.
    let batches = LockIsolated<[Batch]>([])

    struct Batch: Equatable, Sendable {
        var joined: Int
        var refused: Int
    }
}

/// `AppFeature`, with every reducer call's stamp workblocks counted and the restore actions noted.
/// An effect's task is created after `reduce` returns, so effect work is not counted here.
private struct Observed: Reducer {
    let probe: Probe
    let base: AppFeature

    func reduce(into state: inout AppFeature.State, action: AppFeature.Action) -> Effect<AppFeature.Action> {
        switch action {
        case let .node(.restore(restore)): probe.restores.withValue { $0.append(restore) }
        case let .node(.restoreBackfilled(entries, refused)):
            probe.batches.withValue { $0.append(Probe.Batch(joined: entries.count, refused: refused.count)) }
        default: break
        }
        return LXStamper.$workblockCounter.withValue(probe.reducerWorkblocks) {
            // The entry point the store itself uses (`reduce(into:action:)` is deprecated for callers).
            base._reduce(into: &state, action: action)
        }
    }
}

@MainActor
private struct Run {
    let store: TestStoreOf<AppFeature>
    let probe: Probe
    let now: LockIsolated<Date>
}

/// One run of the app over `db`: a new store, as a relaunch is.
@MainActor
private func makeRun(_ db: any DatabaseWriter, nodeMode: Bool = true, now: Date = t0) -> Run {
    let memory = TestMemory()
    // Node mode is a stored setting: each run keeps its own, so no other test sees it.
    let appStorage = UserDefaults(suiteName: "nodeLaunchRestoreTests-\(UUID().uuidString)")!
    var initial = withDependencies {
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
    } operation: {
        memory.state { AppFeature.State(identity: Identity()) }
    }
    initial.autoInterfaceAvailable = false
    initial.$nodeModeEnabled.withLock { $0 = nodeMode }
    initial.node.pn.store.targetStampCost = cost
    let probe = Probe()
    let clock = LockIsolated(now)
    let store = TestStore(initialState: initial) {
        Observed(probe: probe, base: AppFeature())
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
        $0.defaultDatabase = db
        $0.destinationStore = DestinationStore.database(db, clock: TestClock())
        $0.attachmentStore = AttachmentStore.testValue
        $0.date = DateGenerator { clock.value }
        $0.transportDate = DateGenerator { clock.value }
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                     close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in },
                                 openChannel: { _ in }, send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
        $0.badge = .ignored
    }
    store.exhaustivity = .off
    return Run(store: store, probe: probe, now: clock)
}

/// The stamp workblocks derived by `body` and by every task it started, outside the reducer calls
/// (those are the run's `reducerWorkblocks`).
@MainActor
private func workblocksOutsideReducers(_ body: @MainActor () async throws -> Void) async rethrows -> Int {
    let counter = LXStamper.WorkblockCounter()
    try await LXStamper.$workblockCounter.withValue(counter) { try await body() }
    return counter.count
}

@MainActor
private func eventually(_ what: String, _ check: @MainActor () async throws -> Bool) async rethrows {
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < deadline {
        if try await check() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting for \(what)")
}

/// The run's state with every action its effects have sent so far applied (a test store shows the
/// state as of the last action the test received or skipped).
@MainActor
private func current(_ run: Run) async -> AppFeature.State {
    await run.store.skipReceivedActions(strict: false)
    return run.store.state
}

/// Launches, waits for the launch read to reach the node and for the back-fill it starts (if any) to
/// hand over its last batch, then lets the writes that follow land.
@MainActor
private func launch(_ run: Run) async {
    await run.store.send(.onLaunch)
    await run.store.receive({ if case .node(.restore) = $0 { return true }; return false }, timeout: .seconds(20))
    await eventually("the back-fill") { await current(run).node.restorePending.isEmpty }
    try? await Task.sleep(for: .milliseconds(200))
    await run.store.skipReceivedActions(strict: false)
}

/// What a client or a peer can get from a store: the entries oldest first with their values and
/// received times, what a recipient's `/get` is answered from, and what a peer asking for stamps
/// worth `cost` is offered.
private struct Held: Equatable {
    struct Entry: Equatable {
        var id: Data
        var bytes: Data
        var value: Double?
        var received: Date
    }
    var entries: [Entry]
    var served: [[Data]]
    var offer: [Data]
    var lowValue: [Data]

    init(_ store: PropagationStore, at now: Date) {
        let ids = store.transientIds
        entries = store.entries(forTransientIds: ids).map {
            Entry(id: $0.transientId, bytes: $0.lxmfData, value: $0.stampValue, received: $0.receivedAt)
        }
        served = [recipient, otherRecipient].map { store.entries(forDestination: $0).map(\.lxmfData) }
        let candidates = store.offerCandidates(acceptedAt: cost, transferLimitKB: 256, syncLimitKB: 10240,
                                               excluding: [], now: now)
        offer = candidates.offer
        lowValue = candidates.lowValue
    }
}

private func peer(_ byte: UInt8, handled: Set<Data> = [], unhandled: Set<Data> = []) -> PNPeerTable.Peer {
    PNPeerTable.Peer(destinationHash: Data(repeating: byte, count: 16), alive: true,
                     handled: handled, unhandled: unhandled)
}

@MainActor
@Suite("Node launch restore", .serialized)
struct NodeLaunchRestoreTests {

    /// The regression. Before: a node-mode launch sent every stored entry through the store's
    /// `ingest` in a reducer, one stamp workblock each (about 17 ms; 11 minutes of frozen window for
    /// a store at its cap). Now the node stores three entries over twelve days, the app is relaunched
    /// over the same database, and the launch derives no workblock in a reducer or anywhere else,
    /// while the store holds, serves and offers exactly what it did before the relaunch.
    @Test func aNodeModeLaunchRestoresStoredEntriesWithNoStampWork() async throws {
        let db = try AppDatabase.makeInMemory()
        let entries = [await stamped("one"), await stamped("two!", for: otherRecipient), await stamped("three")]
        let syncTime = t0.addingTimeInterval(12 * day)

        // Before the relaunch: three arrivals, three days apart.
        let before = makeRun(db)
        for (index, entry) in entries.enumerated() {
            before.now.setValue(t0.addingTimeInterval(Double(index) * 3 * day + 0.5))
            await before.store.send(.node(.pn(.ingestContainer(
                LXMFPropagation.container(timestamp: 1_700_000_000, entries: [entry.bytes])))))
        }
        try await eventually("the rows") { try await storedRows(db).count == 3 }
        // The seam is live: an arriving entry is validated in the reducer, and counted there.
        #expect(before.probe.reducerWorkblocks.count == 3)
        let held = Held(await current(before).node.pn.store, at: syncTime)
        #expect(held.entries.map(\.id) == entries.map(\.tid))
        #expect(held.offer.count == 3 && held.offer != entries.map(\.tid), "weighted by age: not arrival order")
        let rowsBefore = try await storedRows(db)

        // The relaunch.
        let commits = observeCommits(db)
        let after = makeRun(db, now: syncTime)
        let elsewhere = await workblocksOutsideReducers { await launch(after) }

        #expect(after.probe.reducerWorkblocks.count == 0, "no stamp is validated on the main thread")
        #expect(elsewhere == 0, "nor anywhere else: the values were stored")
        #expect(after.probe.restores.value.map(\.entryCount) == [3])
        #expect(after.probe.restores.value.map(\.pendingCount) == [0])
        #expect(after.probe.batches.value.isEmpty)
        #expect(Held(after.store.state.node.pn.store, at: syncTime) == held)
        #expect(try await storedRows(db) == rowsBefore)
        #expect(commits.count == 0)
    }

    /// The first launch after the upgrade: every row was stored before the value was kept. Nothing
    /// is restored unvalidated; the back-fill admits each row away from the reducer, writes the
    /// values in one transaction and hands the entries over with their stored times. The second
    /// launch then pays nothing.
    @Test func rowsWithoutAValueAreBackfilledAwayFromTheReducer() async throws {
        let db = try AppDatabase.makeInMemory()
        let entries = [await stamped("one"), await stamped("two!", for: otherRecipient), await stamped("three")]
        let times = [t0.addingTimeInterval(-6 * day + 0.5), t0.addingTimeInterval(-3 * day), t0.addingTimeInterval(-60)]
        let peerHash = Data(repeating: 0x01, count: 16)
        try await seed(db, zip(entries, times).map { row($0, at: $1, value: nil) },
                       peers: [peer(0x01, unhandled: Set(entries.map(\.tid)))])
        let commits = observeCommits(db)

        let first = makeRun(db)
        let elsewhere = await workblocksOutsideReducers { await launch(first) }

        #expect(first.probe.restores.value.map(\.entryCount) == [0], "no entry goes back unvalidated")
        #expect(first.probe.restores.value.map(\.pendingCount) == [3])
        #expect(first.probe.reducerWorkblocks.count == 0, "no stamp is validated on the main thread")
        #expect(elsewhere == 3, "one workblock per row, in the back-fill")
        #expect(first.probe.batches.value == [Probe.Batch(joined: 3, refused: 0)])
        #expect(commits.count == 1, "one write for the batch")
        let held = Held(first.store.state.node.pn.store, at: t0)
        #expect(held.entries.map(\.id) == entries.map(\.tid))
        #expect(held.entries.map(\.received) == times, "the stored time, not the time of the launch")
        #expect(held.entries.allSatisfy { ($0.value ?? 0) >= cost })
        #expect(held.offer.count == 3 && held.lowValue.isEmpty)
        #expect(first.store.state.node.peering.peers[peerHash]?.unhandled == Set(entries.map(\.tid)),
                "the peer is still owed the entries")
        let rows = try await storedRows(db)
        #expect(rows.count == 3)
        for (entry, time) in zip(held.entries, times) {
            #expect(rows[entry.id.hexString]?.stampValue == entry.value)
            #expect(rows[entry.id.hexString]?.storedAt == time)
        }

        // The second launch: a completed back-fill is not paid again.
        let second = makeRun(db)
        let again = await workblocksOutsideReducers { await launch(second) }
        #expect(second.probe.reducerWorkblocks.count == 0)
        #expect(again == 0)
        #expect(second.probe.restores.value.map(\.entryCount) == [3])
        #expect(second.probe.batches.value.isEmpty)
        #expect(commits.count == 1, "nothing written by the second launch")
        #expect(Held(second.store.state.node.pn.store, at: t0) == held)
        #expect(second.store.state.node.peering.peers[peerHash]?.unhandled == Set(entries.map(\.tid)))
    }

    /// Rows with a value go back at once and are trusted as stored (7.25 is not what these stamps
    /// are worth: nothing recomputed it); the rows without one are back-filled; the store's order is
    /// by stored time across both.
    @Test func aMixRestoresTheValuedRowsAtOnceAndBackfillsTheRest() async throws {
        let db = try AppDatabase.makeInMemory()
        let entries = [await stamped("a"), await stamped("bb"), await stamped("ccc"), await stamped("dddd")]
        let times = (0..<4).map { t0.addingTimeInterval(Double($0) * 60 - 3600) }
        try await seed(db, [row(entries[0], at: times[0], value: nil), row(entries[1], at: times[1], value: 7.25),
                            row(entries[2], at: times[2], value: nil), row(entries[3], at: times[3], value: 7.25)])

        let run = makeRun(db)
        let elsewhere = await workblocksOutsideReducers { await launch(run) }

        #expect(run.probe.restores.value.map(\.entryCount) == [2])
        #expect(run.probe.restores.value.map(\.pendingCount) == [2])
        #expect(run.probe.reducerWorkblocks.count == 0)
        #expect(elsewhere == 2, "only the rows without a value cost a workblock")
        #expect(run.probe.batches.value == [Probe.Batch(joined: 2, refused: 0)])
        let held = Held(run.store.state.node.pn.store, at: t0)
        #expect(held.entries.map(\.id) == entries.map(\.tid), "oldest first across restored and back-filled")
        #expect(held.entries.map(\.received) == times)
        #expect(held.entries[1].value == 7.25 && held.entries[3].value == 7.25)
        #expect((held.entries[0].value ?? 0) >= cost && (held.entries[2].value ?? 0) >= cost)
        let rows = try await storedRows(db)
        #expect(rows.values.allSatisfy { $0.stampValue != nil })
        #expect(rows[entries[1].tid.hexString]?.stampValue == 7.25)
    }

    /// A row the store's admission rule refuses ends up in neither the store nor the table, as it
    /// would not have got in when it arrived: a stamp not worth the cost, bytes too short to carry a
    /// stamp, and a valid entry stored under another entry's id. The peers forget those ids. The
    /// next launch does not look at them again.
    @Test func rowsThatFailValidationAreDeletedAndForgotten() async throws {
        let db = try AppDatabase.makeInMemory()
        let good = await stamped("good")
        let bad = badlyStamped("bad")
        let short = Fixture(bytes: recipient + Data("short".utf8), tid: Data(repeating: 0x51, count: 32), dest: recipient)
        let misnamed = await stamped("misnamed")
        let wrongId = Data(repeating: 0x52, count: 32)
        let peerHash = Data(repeating: 0x01, count: 16)
        try await seed(db, [row(bad, at: t0.addingTimeInterval(-40), value: nil),
                            row(good, at: t0.addingTimeInterval(-30), value: nil),
                            row(short, at: t0.addingTimeInterval(-20), value: nil),
                            row(misnamed, at: t0.addingTimeInterval(-10), value: nil, id: wrongId)],
                       peers: [peer(0x01, handled: [short.tid], unhandled: [good.tid, bad.tid, wrongId])])

        let first = makeRun(db)
        let elsewhere = await workblocksOutsideReducers { await launch(first) }

        #expect(first.probe.restores.value.map(\.pendingCount) == [4])
        #expect(first.probe.reducerWorkblocks.count == 0)
        #expect(elsewhere == 3, "the short one is refused on its length, before any workblock")
        #expect(first.probe.batches.value == [Probe.Batch(joined: 1, refused: 3)])
        #expect(first.store.state.node.pn.store.transientIds == [good.tid])
        #expect(first.store.state.node.restorePending.isEmpty)
        #expect(first.store.state.node.peering.peers[peerHash]?.unhandled == [good.tid])
        #expect(first.store.state.node.peering.peers[peerHash]?.handled == [])
        try await eventually("the refused rows' delete") { try await storedRows(db).count == 1 }
        let rows = try await storedRows(db)
        #expect(Set(rows.keys) == [good.tid.hexString])
        #expect((rows[good.tid.hexString]?.stampValue ?? 0) >= cost)
        // The peer table as stored no longer names them either.
        try await eventually("the peer rows") {
            let stored = try await db.read { try PNPeerRow.all.fetchAll($0) }.compactMap { PNPeerCodec.decode($0.blob) }
            return stored.map(\.unhandled) == [[good.tid]] && stored.map(\.handled) == [[]]
        }

        let second = makeRun(db)
        let again = await workblocksOutsideReducers { await launch(second) }
        #expect(second.probe.reducerWorkblocks.count == 0)
        #expect(again == 0)
        #expect(second.probe.batches.value.isEmpty)
        #expect(second.store.state.node.pn.store.transientIds == [good.tid])
    }

    @Test func anEmptyTableStartsNoBackfill() async throws {
        let db = try AppDatabase.makeInMemory()
        try await seed(db, [], peers: [peer(0x01), peer(0x02)])
        let commits = observeCommits(db)

        let run = makeRun(db)
        let elsewhere = await workblocksOutsideReducers { await launch(run) }

        #expect(run.probe.restores.value.map(\.entryCount) == [0])
        #expect(run.probe.restores.value.map(\.pendingCount) == [0])
        #expect(run.probe.restores.value.map(\.peerHashes) == [[Data(repeating: 0x01, count: 16),
                                                                 Data(repeating: 0x02, count: 16)]])
        #expect(run.probe.batches.value.isEmpty)
        #expect(run.probe.reducerWorkblocks.count == 0)
        #expect(elsewhere == 0)
        #expect(commits.count == 0)
        #expect(run.store.state.node.pn.store.count == 0)
        #expect(run.store.state.pnPeerCount == 2)
    }

    /// Node mode off: the table is not read, so its rows are neither restored nor back-filled, and
    /// they are still there, as they were, for the launch that has node mode on.
    @Test func withNodeModeOffTheRowsAreLeftAlone() async throws {
        let db = try AppDatabase.makeInMemory()
        let entries = [await stamped("one"), await stamped("two!")]
        try await seed(db, [row(entries[0], at: t0.addingTimeInterval(-60), value: nil),
                            row(entries[1], at: t0.addingTimeInterval(-30), value: nil)])
        let before = try await storedRows(db)
        let commits = observeCommits(db)

        let run = makeRun(db, nodeMode: false)
        let elsewhere = await workblocksOutsideReducers {
            await run.store.send(.onLaunch)
            await run.store.receive({ if case .node(.client(.endpoint(.start))) = $0 { return true }; return false },
                                    timeout: .seconds(20))
            try? await Task.sleep(for: .milliseconds(300))
            await run.store.skipReceivedActions(strict: false)
        }

        #expect(!run.store.state.propagationStoreRead)
        #expect(run.probe.restores.value.isEmpty)
        #expect(run.probe.batches.value.isEmpty)
        #expect(run.probe.reducerWorkblocks.count == 0)
        #expect(elsewhere == 0)
        #expect(run.store.state.node.pn.store.count == 0)
        #expect(commits.count == 0)
        #expect(try await storedRows(db) == before)
    }

    /// A quit during the back-fill (a cancelled task here; the process exiting leaves the same rows,
    /// as a batch is one transaction): the first batch of two is written, the second is cut short
    /// after one row and nothing of it is written. The next launch restores the two done rows at
    /// once and pays only for the other three.
    @Test func aQuitPartWayLeavesWholeBatchesDoneAndTheNextLaunchTakesTheRest() async throws {
        let db = try AppDatabase.makeInMemory()
        var entries: [Fixture] = []
        for label in ["a", "bb", "ccc", "dddd", "eeeee"] { entries.append(await stamped(label)) }
        let times = (0..<5).map { t0.addingTimeInterval(Double($0) * 60 - 3600) }
        try await seed(db, zip(entries, times).map { row($0, at: $1, value: nil) })

        let plan = await PropagationRestore.plan(try await PropagationRestore.read(db))
        #expect(plan.unvalued.map(\.transientIdHex) == entries.reversed().map(\.tid.hexString), "newest first")
        let calls = LockIsolated(0)
        let running = LockIsolated<Task<Void, Never>?>(nil)
        let joined = LockIsolated<[Set<Data>]>([])
        let task = Task {
            await PropagationRestore.backfill(plan.unvalued, database: db, batchSize: 2, workers: { 1 }, admit: { row in
                // The quit: during the third row.
                if calls.withValue({ $0 += 1; return $0 }) == 3 { running.value?.cancel() }
                return PropagationRestore.admit(row, targetStampCost: cost, stampCostFlexibility: 0)
            }, joined: { restoration, _ in
                joined.withValue { $0.append(Set(restoration.transientIds)) }
            })
        }
        running.setValue(task)
        await task.value

        #expect(calls.value == 3)
        #expect(joined.value == [[entries[4].tid, entries[3].tid]])
        let partial = try await storedRows(db)
        #expect(partial.count == 5)
        #expect(Set(partial.values.filter { $0.stampValue != nil }.map(\.transientIdHex))
                == [entries[4].tid.hexString, entries[3].tid.hexString])

        // The next launch.
        let run = makeRun(db)
        let elsewhere = await workblocksOutsideReducers { await launch(run) }
        #expect(run.probe.restores.value.map(\.entryCount) == [2])
        #expect(run.probe.restores.value.map(\.pendingCount) == [3])
        #expect(run.probe.reducerWorkblocks.count == 0)
        #expect(elsewhere == 3, "only the rows the quit left")
        let held = Held(run.store.state.node.pn.store, at: t0)
        #expect(held.entries.map(\.id) == entries.map(\.tid))
        #expect(held.entries.map(\.received) == times)
        #expect(try await unvaluedCount(db) == 0)
    }

    /// The upgrade. A table as the released build left it (no value column, the time as that build
    /// wrote it) is migrated: the row survives with no value, and the launch back-fills it, keeping
    /// its stored time.
    @Test func anOldSchemaTableIsMigratedAndBackfilled() async throws {
        let entry = await stamped("old")
        let storedText = "2026-12-07 03:00:58.378"
        let queue = try DatabaseQueue()
        try AppDatabase.migrator().migrate(queue, upTo: "addDestinationRecencyIndexes")
        try await queue.write { db in
            #expect(try db.columns(in: "propagationEntryRows").map(\.name)
                    == ["transientIdHex", "destinationHashHex", "lxmfData", "storedAt"])
            try db.execute(sql: """
                INSERT INTO propagationEntryRows (transientIdHex, destinationHashHex, lxmfData, storedAt)
                VALUES (?, ?, ?, ?)
                """, arguments: [entry.tid.hexString, entry.dest.hexString, entry.bytes, storedText])
        }
        try AppDatabase.migrator().migrate(queue)

        let migrated = try await storedRows(queue)
        let row = try #require(migrated[entry.tid.hexString])
        #expect(row.stampValue == nil)
        #expect(row.lxmfData == entry.bytes)
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let storedAt = try #require(parser.date(from: "2026-12-07T03:00:58.378Z"))
        #expect(abs(row.storedAt.timeIntervalSince(storedAt)) < 0.0005)

        let run = makeRun(queue)
        let elsewhere = await workblocksOutsideReducers { await launch(run) }
        #expect(run.probe.reducerWorkblocks.count == 0)
        #expect(elsewhere == 1)
        let held = Held(run.store.state.node.pn.store, at: t0)
        #expect(held.entries.map(\.id) == [entry.tid])
        #expect(held.entries.map(\.received) == [row.storedAt])
        let after = try await storedRows(queue)
        #expect((after[entry.tid.hexString]?.stampValue ?? 0) >= cost)
        let text = try await queue.read { try String.fetchOne($0, sql: "SELECT storedAt FROM propagationEntryRows") }
        #expect(text == storedText, "the stored time is not rewritten")
    }

    /// What the back-fill costs while it runs: one write transaction and one hand-over per batch, the
    /// write landed before the hand-over, and the stamp work at utility priority although a task of
    /// higher priority (this test's, as the store's in the app) is waiting for it. Which thread the
    /// workers run on is not asserted: a test store anywhere in the process puts every task on the
    /// main thread.
    @Test func batchesAreWrittenBeforeTheyJoinAndTheWorkStaysAtUtilityPriority() async throws {
        let db = try AppDatabase.makeInMemory()
        var entries: [Fixture] = []
        for label in ["a", "bb", "ccc", "dddd", "eeeee"] { entries.append(await stamped(label)) }
        try await seed(db, entries.enumerated().map { row($1, at: t0.addingTimeInterval(Double($0)), value: nil) })
        let plan = await PropagationRestore.plan(try await PropagationRestore.read(db))
        let commits = observeCommits(db)
        let priorities = LockIsolated<[TaskPriority]>([])
        let joined = LockIsolated<[Set<Data>]>([])
        let leftAtJoin = LockIsolated<[Int]>([])

        await PropagationRestore.backfill(plan.unvalued, database: db, batchSize: 2, workers: { 2 }, admit: { row in
            priorities.withValue { $0.append(Task.currentPriority) }
            return PropagationRestore.admit(row, targetStampCost: cost, stampCostFlexibility: 0)
        }, joined: { restoration, _ in
            joined.withValue { $0.append(Set(restoration.transientIds)) }
            let left = (try? await unvaluedCount(db)) ?? -1
            leftAtJoin.withValue { $0.append(left) }
        })

        let newestFirst = entries.reversed().map(\.tid)
        #expect(joined.value == [Set(newestFirst[0..<2]), Set(newestFirst[2..<4]), Set(newestFirst[4..<5])])
        #expect(leftAtJoin.value == [3, 1, 0], "each batch is written before it is handed over")
        #expect(commits.count == 3, "one write per batch, not per row")
        #expect(Task.currentPriority > .utility, "the waiter outranks the work")
        #expect(priorities.value == Array(repeating: TaskPriority.utility, count: 5))
    }
}
