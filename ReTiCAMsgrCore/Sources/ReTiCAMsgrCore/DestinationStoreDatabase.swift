import Foundation
import SQLiteData
import ReTiCA
import ReTiCATransport

/// How the app's destination store buffers and writes (stage 2 of human-scale state). Starting
/// values; the phone measurement sets them.
struct DestinationStoreTuning: Equatable, Sendable {
    /// How long after a record enters an empty buffer the buffer is written.
    var flushInterval: Duration = .seconds(2)
    /// Records per write transaction, so a user-driven write waits for one short batch at most.
    var batchSize: Int = 200
    /// Distinct destinations held between flushes. A save for a new destination past this is
    /// dropped (the network repeats announces); a save for a buffered one is still merged.
    var bufferLimit: Int = 5_000
    /// Flushes per `destinationFlush` trace line.
    var traceEvery: Int = 30
    /// Announces held between flushes for `ingest`. One past this is dropped (the network repeats
    /// announces) and counted.
    var ingestLimit: Int = 2_000
}

extension DestinationStore {
    /// The store the app installs: the only writer of `learnedDestinationRows`,
    /// `knownDestinationRows` and `learnedPeerRows`. Saves are merged per destination in a bounded
    /// buffer and written as upserts in short transactions. `traceURL` nil writes no trace.
    public static func database(_ database: any DatabaseWriter, traceURL: URL? = nil) -> DestinationStore {
        var trace: (@Sendable (String) -> Void)? = nil
        if let traceURL {
            let sink = SendTraceSink(url: traceURL)
            trace = { line in sink.write(line) }
        }
        let clock: any Clock<Duration> = ContinuousClock()
        return DestinationStore.database(database, clock: clock, tuning: DestinationStoreTuning(), trace: trace)
    }

    /// The same store with its clock, tuning and trace line exposed for tests.
    static func database(_ database: any DatabaseWriter, clock: any Clock<Duration>,
                         tuning: DestinationStoreTuning = .init(),
                         trace: (@Sendable (String) -> Void)? = nil) -> DestinationStore {
        let buffer = DestinationStoreBuffer(database: database, clock: clock, tuning: tuning, trace: trace)
        return DestinationStore(
            save: { records in await buffer.save(records) },
            load: { hashes in await buffer.load(hashes) },
            expire: { cutoffs in await buffer.expire(cutoffs) },
            flush: { await buffer.flush() },
            ingest: { announce in await buffer.ingest(announce) },
            loadPage: { after, limit in await buffer.loadPage(after: after, limit: limit) },
            removePaths: { removed in await buffer.removePaths(removed) }
        )
    }
}

/// The buffer behind `DestinationStore.database`. Owned by the store's closures only: once the
/// store is released, a pending timer finds nothing and writes nothing (the scenario world models
/// a dead process this way).
actor DestinationStoreBuffer {
    private typealias Record = DestinationStore.Record

    private let database: any DatabaseWriter
    private let clock: any Clock<Duration>
    private let tuning: DestinationStoreTuning
    private let trace: (@Sendable (String) -> Void)?

    private var pending: [Data: Record] = [:]
    /// Announces for `ingest`, in arrival order.
    private var pendingIngests: [AnnounceIngest] = []
    /// Paths Transport removed whose save may still arrive (`removePaths`): the next save of exactly
    /// that path has its learned part dropped, once. One per destination, the latest removed;
    /// forgotten once past the learned cutoff (`expire`).
    private var removedPaths: [Data: LearnedDestination] = [:]
    /// Removed paths whose delete is running (`removePaths`): a save of one arriving meanwhile is
    /// dropped and clears its entry, which tells the removal the save has come.
    private var removing: [Data: LearnedDestination] = [:]
    private var timer: Task<Void, Never>?
    /// Flushes are serial: one that starts while another writes waits for it.
    private var writing = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    // Counters since the last trace line.
    private var flushes = 0
    private var records = 0
    private var batches = 0
    private var maxBatch: Duration = .zero
    private var dropped = 0
    private var failed = 0
    private var ingested = 0
    private var rejected = 0
    private var ingestDropped = 0

    init(database: any DatabaseWriter, clock: any Clock<Duration>, tuning: DestinationStoreTuning,
         trace: (@Sendable (String) -> Void)?) {
        self.database = database
        self.clock = clock
        self.tuning = tuning
        self.trace = trace
    }

    func save(_ incoming: [DestinationStore.Record]) {
        var table = pending
        for var record in incoming {
            // A save of a path Transport has since removed: it lost the race with the removal.
            if let learned = record.learned, removing[record.hash] == learned {
                // Arrived while that removal's delete runs: it lost the race too.
                removing[record.hash] = nil
                record.learned = nil
                if record.isEmpty { continue }
            } else if let learned = record.learned, removedPaths[record.hash] == learned {
                removedPaths[record.hash] = nil
                record.learned = nil
                if record.isEmpty { continue }
            }
            if var held = table[record.hash] {
                held.absorb(record)
                table[record.hash] = held
            } else if table.count >= tuning.bufferLimit {
                dropped += 1
            } else {
                table[record.hash] = record
            }
        }
        pending = table
        if !pending.isEmpty, timer == nil { startTimer() }
    }

    /// Queues one stranger's announce. It is checked and written at the next flush, off the main
    /// thread. One past `ingestLimit` is dropped.
    func ingest(_ announce: AnnounceIngest) {
        if pendingIngests.count >= tuning.ingestLimit {
            ingestDropped += 1
            return
        }
        pendingIngests.append(announce)
        if timer == nil { startTimer() }
    }

    func flush() async {
        timer?.cancel()
        timer = nil
        await write(explicit: true)
    }

    /// Always returns: a failed read answers `[]`.
    func load(_ hashes: [Data]) async -> [DestinationStore.Record] {
        await flush()
        let hexes = hashes.map(\.hexString)
        guard let byHash = try? await database.read({ db in try Self.fetch(hexes, db) }) else { return [] }
        return hashes.compactMap { byHash[$0] }
    }

    /// The records whose hash sorts after `after`, ascending, at most `limit`: the union of the three
    /// tables' keys (lowercase hex sorts as the bytes do). Always returns: a failed read answers `[]`.
    func loadPage(after: Data?, limit: Int) async -> [DestinationStore.Record] {
        await flush()
        guard limit > 0 else { return [] }
        let afterHex = after?.hexString ?? ""
        let page = try? await database.read { db -> [Record] in
            let hexes = try String.fetchAll(db, sql: """
                SELECT destinationHashHex FROM (
                    SELECT destinationHashHex FROM learnedDestinationRows WHERE destinationHashHex > ?
                    UNION SELECT destinationHashHex FROM knownDestinationRows WHERE destinationHashHex > ?
                    UNION SELECT destinationHashHex FROM learnedPeerRows WHERE destinationHashHex > ?)
                ORDER BY destinationHashHex LIMIT ?
                """, arguments: [afterHex, afterHex, afterHex, limit])
            let byHash = try Self.fetch(hexes, db)
            return byHash.values.sorted { $0.hash.lexicographicallyPrecedes($1.hash) }
        }
        return page ?? []
    }

    /// The records for these hashes (hex) as the three tables hold them. A hash no table holds is
    /// absent.
    private static func fetch(_ hexes: [String], _ db: Database) throws -> [Data: Record] {
        let learnedRows = try LearnedDestinationRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db)
        let knownRows = try KnownDestinationRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db)
        let peerRows = try LearnedPeerRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db)
        var byHash: [Data: Record] = [:]
        for row in learnedRows {
            guard let (hash, destination) = row.toLearnedDestination() else { continue }
            byHash[hash, default: Record(hash: hash)].learned = destination
        }
        for row in knownRows {
            guard let (hash, destination) = row.toKnownDestination() else { continue }
            byHash[hash, default: Record(hash: hash)].known = destination
        }
        for row in peerRows {
            guard let hash = Data(hexString: row.destinationHashHex) else { continue }
            byHash[hash, default: Record(hash: hash)].peer = DestinationStore.Peer(
                displayName: row.displayName, stampCost: row.stampCost,
                supportsCompression: row.supportsCompression, learnedAt: row.learnedAt)
        }
        return byHash
    }

    /// Deletes the path rows Transport removed (`DestinationStore.removePaths`), leaving the known and
    /// peer rows, so a later load (a working-set load, a relaunch) does not bring a culled route
    /// back. Order-independent against `save`, as the library's contract asks:
    ///  - the buffered learned part goes first, when it is the removed path or older, so no flush
    ///    writes it afterwards;
    ///  - the stored path is deleted when it is the removed one or older (by more than the column's
    ///    millisecond); a newer route, or one too close to tell, stays;
    ///  - the removed path is remembered unless its save is known to have landed (buffered, stored
    ///    as it is, or arriving while the delete runs), and the next save of exactly that path loses
    ///    its learned part, once. That is decided after the delete, so an older remembered path is
    ///    replaced only by one that still waits for its save.
    /// The delete runs as a write, after any flush already writing (`writing`), so a batch taken from
    /// the buffer before this call cannot land after it.
    func removePaths(_ removed: [DestinationStore.Record]) async {
        var gone: [Data: LearnedDestination] = [:]
        for record in removed {
            if let learned = record.learned { gone[record.hash] = learned }
        }
        guard !gone.isEmpty else { return }
        var table = pending
        var landed = Set<Data>()
        for (hash, path) in gone {
            guard var held = table[hash], let buffered = held.learned,
                  buffered == path || buffered.learnedAt < path.learnedAt else { continue }
            if buffered == path { landed.insert(hash) }
            held.learned = nil
            table[hash] = held.isEmpty ? nil : held
        }
        pending = table
        // Until the database answers whether the save landed, a save of a removed path arriving
        // meanwhile is caught here (`save`), not in `removedPaths`: what was remembered before
        // (an older removed path whose save has not landed) must survive a removal whose own save
        // did land (review I1; the library's store remembers only when the stored row differs).
        let unsure = gone.filter { !landed.contains($0.key) }
        var inFlight = removing
        for (hash, path) in unsure { inFlight[hash] = path }
        removing = inFlight

        while writing {
            await withCheckedContinuation { waiting.append($0) }
        }
        writing = true
        let targets = gone
        let stored = (try? await database.write { db -> Set<Data> in
            var matched = Set<Data>()
            for (hash, path) in targets {
                let hex = hash.hexString
                guard let row = try LearnedDestinationRow.where({ $0.destinationHashHex.in([hex]) }).fetchOne(db)
                else { continue }
                let same = LearnedDestinationRow(hash: hash, destination: path).map { Self.samePath(row, $0) } ?? false
                if same || Self.storedIsOlder(row.learnedAt, than: path.learnedAt) {
                    try LearnedDestinationRow.where { $0.destinationHashHex.in([hex]) }.delete().execute(db)
                }
                if same { matched.insert(hash) }
            }
            return matched
        }) ?? []
        // Remember a removed path whose save is not known to have landed: not buffered as it was,
        // not stored as it is, and not caught arriving while the delete ran. Like the library's
        // store, this replaces what was remembered for the destination only then.
        var remembered = removedPaths
        var stillRemoving = removing
        for (hash, path) in unsure {
            let caught = stillRemoving[hash] != path
            if stillRemoving[hash] == path { stillRemoving[hash] = nil }
            if caught || stored.contains(hash) { continue }
            remembered[hash] = path
        }
        removing = stillRemoving
        removedPaths = remembered
        writing = false
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }

    /// The stored path is older than the removed one, at the date column's precision (milliseconds,
    /// against Transport's full-precision clock): within a millisecond the order is unknown, and the
    /// row is kept (review M3). Keeping a row too many leaves a route the next expiry or removal
    /// takes; deleting one too many would lose a newer route.
    private static func storedIsOlder(_ stored: Date, than removed: Date) -> Bool {
        stored.timeIntervalSince(removed) <= -0.001
    }

    /// The same path as stored: every column equal, `learnedAt` to the millisecond, and the unused
    /// `ratchetHex` ignored (older builds wrote it).
    private static func samePath(_ stored: LearnedDestinationRow, _ removed: LearnedDestinationRow) -> Bool {
        var aligned = removed
        aligned.learnedAt = stored.learnedAt
        aligned.ratchetHex = stored.ratchetHex
        return aligned == stored && abs(stored.learnedAt.timeIntervalSince(removed.learnedAt)) < 0.001
    }

    func expire(_ cutoffs: DestinationStore.Cutoffs) async {
        // A removed path past the learned cutoff no longer waits for its save: one that lands now is
        // expired by the next sweep. This bounds the memory.
        removedPaths = removedPaths.filter { $0.value.learnedAt >= cutoffs.learnedBefore }
        await flush()
        _ = try? await database.write { db in
            try LearnedDestinationRow.where { $0.learnedAt < cutoffs.learnedBefore }.delete().execute(db)
            try KnownDestinationRow.where { $0.lastHeard < cutoffs.knownBefore }.delete().execute(db)
            try LearnedPeerRow.where { $0.learnedAt < cutoffs.peersBefore }.delete().execute(db)
        }
    }

    private func startTimer() {
        let clock = clock
        let interval = tuning.flushInterval
        timer = Task { [weak self] in
            do { try await clock.sleep(for: interval) } catch { return }
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        timer = nil
        await write(explicit: false)
    }

    private func write(explicit: Bool) async {
        while writing {
            await withCheckedContinuation { waiting.append($0) }
        }
        writing = true
        let taken = Array(pending.values)
        pending = [:]
        let takenIngests = pendingIngests
        pendingIngests = []
        if !taken.isEmpty || !takenIngests.isEmpty {
            flushes += 1
            var start = 0
            while start < taken.count {
                let batch = Array(taken[start..<min(start + tuning.batchSize, taken.count)])
                start += batch.count
                let began = ContinuousClock.now
                do {
                    try await database.write { db in
                        for record in batch { try Self.upsert(record, db) }
                    }
                    records += batch.count
                    batches += 1
                } catch {
                    failed += 1
                }
                maxBatch = max(maxBatch, ContinuousClock.now - began)
            }
            start = 0
            while start < takenIngests.count {
                let batch = Array(takenIngests[start..<min(start + tuning.batchSize, takenIngests.count)])
                start += batch.count
                let began = ContinuousClock.now
                await writeIngests(batch)
                maxBatch = max(maxBatch, ContinuousClock.now - began)
            }
            if flushes >= tuning.traceEvery || explicit { emitTrace() }
        }
        writing = false
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }

    /// One batch of announces: one read of the stored records for its hashes, then each announce
    /// checked and merged outside any transaction (a later announce for a hash sees the earlier one),
    /// then one write transaction. A batch whose read fails is dropped (the network repeats announces)
    /// rather than written blind over rows it could not see.
    private func writeIngests(_ batch: [AnnounceIngest]) async {
        var hashes: [Data] = []
        for announce in batch {
            if let hash = Packet(raw: announce.raw)?.destinationHash, hash.count == 16 { hashes.append(hash) }
        }
        let hexes = Set(hashes.map(\.hexString)).sorted()
        guard let found = try? await database.read({ db in try Self.fetch(hexes, db) }) else {
            failed += 1
            return
        }
        var view = found
        var toWrite: [Data: Record] = [:]
        var accepted = 0
        for announce in batch {
            guard let hash = Packet(raw: announce.raw)?.destinationHash, hash.count == 16,
                  let rows = AnnounceIngest.rows(for: announce, stored: view[hash])
            else {
                rejected += 1
                continue
            }
            accepted += 1
            Self.merge(rows, into: &view)
            Self.merge(rows, into: &toWrite)
        }
        guard !toWrite.isEmpty else { return }
        let records = Array(toWrite.values)
        do {
            try await database.write { db in
                for record in records { try Self.upsert(record, db) }
            }
            ingested += accepted
        } catch {
            failed += 1
        }
    }

    private static func merge(_ rows: Record, into table: inout [Data: Record]) {
        if var held = table[rows.hash] {
            held.absorb(rows)
            table[rows.hash] = held
        } else {
            table[rows.hash] = rows
        }
    }

    private func emitTrace() {
        let ms = Double(maxBatch.components.seconds) * 1_000
            + Double(maxBatch.components.attoseconds) / 1e15
        trace?("destinationFlush flushes=\(flushes) records=\(records) batches=\(batches) "
               + "maxBatchMs=\(String(format: "%.1f", ms)) "
               + "ingested=\(ingested) rejected=\(rejected) ingestDropped=\(ingestDropped) "
               + "dropped=\(dropped) failed=\(failed)")
        flushes = 0; records = 0; batches = 0; maxBatch = .zero; dropped = 0; failed = 0
        ingested = 0; rejected = 0; ingestDropped = 0
    }

    /// A real upsert per part the record carries; a nil part touches nothing in its table. Dates
    /// go through StructuredQueries, as the row types' own writes and the expiry deletes do.
    private static func upsert(_ record: Record, _ db: Database) throws {
        if let known = record.known, var row = KnownDestinationRow(hash: record.hash, destination: known) {
            // A known row without a ratchet, or with one received earlier than the stored one, never
            // replaces the stored ratchet: an announce without one does not clear it.
            let hex = row.destinationHashHex
            if let stored = try KnownDestinationRow.where({ $0.destinationHashHex.in([hex]) }).fetchOne(db),
               let heldRatchet = stored.ratchetHex, let heldReceived = stored.ratchetReceived,
               row.ratchetHex == nil || (row.ratchetReceived ?? .distantPast) < heldReceived {
                row.ratchetHex = heldRatchet
                row.ratchetReceived = heldReceived
            }
            try KnownDestinationRow.insert { row } onConflict: { $0.destinationHashHex } doUpdate: { row, excluded in
                row.publicKeyHex = excluded.publicKeyHex
                row.appDataHex = excluded.appDataHex
                row.lastHeard = excluded.lastHeard
                row.linkCost = excluded.linkCost
                row.stampValue = excluded.stampValue
                row.ratchetHex = excluded.ratchetHex
                row.ratchetReceived = excluded.ratchetReceived
            }.execute(db)
        }
        if let learned = record.learned, let row = LearnedDestinationRow(hash: record.hash, destination: learned) {
            try LearnedDestinationRow.insert { row } onConflict: { $0.destinationHashHex } doUpdate: { row, excluded in
                row.publicKeyHex = excluded.publicKeyHex
                row.appDataHex = excluded.appDataHex
                row.ratchetHex = excluded.ratchetHex
                row.interfaceId = excluded.interfaceId
                row.hops = excluded.hops
                row.nextHopHex = excluded.nextHopHex
                row.announceEmitted = excluded.announceEmitted
                row.learnedAt = excluded.learnedAt
            }.execute(db)
        }
        if let peer = record.peer, record.hash.count == 16 {
            let row = LearnedPeerRow(destinationHashHex: record.hash.hexString, displayName: peer.displayName,
                                     stampCost: peer.stampCost, supportsCompression: peer.supportsCompression,
                                     learnedAt: peer.learnedAt)
            try LearnedPeerRow.insert { row } onConflict: { $0.destinationHashHex } doUpdate: { row, excluded in
                row.displayName = excluded.displayName
                row.stampCost = excluded.stampCost
                row.supportsCompression = excluded.supportsCompression
                row.learnedAt = excluded.learnedAt
            }.execute(db)
        }
    }
}
