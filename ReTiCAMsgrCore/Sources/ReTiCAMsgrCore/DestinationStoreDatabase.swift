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
            flush: { await buffer.flush() }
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

    init(database: any DatabaseWriter, clock: any Clock<Duration>, tuning: DestinationStoreTuning,
         trace: (@Sendable (String) -> Void)?) {
        self.database = database
        self.clock = clock
        self.tuning = tuning
        self.trace = trace
    }

    func save(_ incoming: [DestinationStore.Record]) {
        var table = pending
        for record in incoming {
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

    func flush() async {
        timer?.cancel()
        timer = nil
        await write(explicit: true)
    }

    func load(_ hashes: [Data]) async -> [DestinationStore.Record] {
        await flush()
        let hexes = hashes.map(\.hexString)
        let found = try? await database.read { db in
            (try LearnedDestinationRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db),
             try KnownDestinationRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db),
             try LearnedPeerRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db))
        }
        guard let found else { return [] }
        var byHash: [Data: Record] = [:]
        for row in found.0 {
            guard let (hash, destination) = row.toLearnedDestination() else { continue }
            byHash[hash, default: Record(hash: hash)].learned = destination
        }
        for row in found.1 {
            guard let (hash, destination) = row.toKnownDestination() else { continue }
            byHash[hash, default: Record(hash: hash)].known = destination
        }
        for row in found.2 {
            guard let hash = Data(hexString: row.destinationHashHex) else { continue }
            byHash[hash, default: Record(hash: hash)].peer = DestinationStore.Peer(
                displayName: row.displayName, stampCost: row.stampCost,
                supportsCompression: row.supportsCompression, learnedAt: row.learnedAt)
        }
        return hashes.compactMap { byHash[$0] }
    }

    func expire(_ cutoffs: DestinationStore.Cutoffs) async {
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
        if !taken.isEmpty {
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
            if flushes >= tuning.traceEvery || explicit { emitTrace() }
        }
        writing = false
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }

    private func emitTrace() {
        let ms = Double(maxBatch.components.seconds) * 1_000
            + Double(maxBatch.components.attoseconds) / 1e15
        trace?("destinationFlush flushes=\(flushes) records=\(records) batches=\(batches) "
               + "maxBatchMs=\(String(format: "%.1f", ms)) dropped=\(dropped) failed=\(failed)")
        flushes = 0; records = 0; batches = 0; maxBatch = .zero; dropped = 0; failed = 0
    }

    /// A real upsert per part the record carries; a nil part touches nothing in its table. Dates
    /// go through StructuredQueries, as the row types' own writes and the expiry deletes do.
    private static func upsert(_ record: Record, _ db: Database) throws {
        if let known = record.known, let row = KnownDestinationRow(hash: record.hash, destination: known) {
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
