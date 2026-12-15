import ComposableArchitecture
import Foundation
import GRDB
import os
import ReTiCA
import ReTiCANode
import SQLiteData

/// The launch restore of a propagation node's stored entries and peers, and the one-time back-fill
/// of entries stored before their stamp value was kept.
///
/// Everything here whose cost grows with the stored rows runs away from the main thread, in child
/// tasks: the read, the decode, the build of the node's `Restore`, and the back-fill's stamp
/// validation. The reducer is handed finished values (`.rehydratePropagationStore`, then one
/// `.restoreBackfilled` per batch) and applies each in time that does not grow with the store.
///
/// A row with a stamp value goes back into the store at once, unvalidated, with `storedAt` as its
/// received time (reference LXMF's restart reads both from the stored file's name and validates
/// nothing, LXMRouter.py:648-671). A row without one was stored before the column existed. Its
/// value costs one stamp workblock to compute (about 17 ms), so until that is done the entry
/// stays out of the store, where it would be offered to no peer (an offer counts a missing value as
/// 0) or served unchecked. The node keeps its id (`restorePending`) so the peers do not lose it.
enum PropagationRestore {
    static let log = Logger(subsystem: "com.reticamsgr", category: "node")

    /// Rows admitted, written and handed to the node together: one write transaction and one
    /// reducer action per batch. About 4.4 s of stamp work on a performance core; measured on the
    /// Mac's own 39,807 rows at utility priority, a batch took 2.4 s of wall time on four workers
    /// and its reducer action 4 ms (13 ms at most).
    static let batchSize = 256

    /// How many back-fill workers run at once: half the active cores, at most 4, at least 1; a
    /// single one in Low Power Mode or under serious thermal pressure. They run at utility
    /// priority, below anything the person is waiting for (the child tasks take the priority of
    /// the task `backfill` runs them in). The back-fill happens once per stored
    /// row, so its total is bounded by the store's size cap: about 11 core-minutes for 40,000 rows
    /// on a performance core, and 23 measured at utility priority on a busy 8-core Mac (6 minutes
    /// of wall time). This bounds how much of the device it takes while it runs.
    static func workerCount() -> Int {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return 1 }
        switch info.thermalState {
        case .serious, .critical: return 1
        default: return min(max(1, info.activeProcessorCount / 2), 4)
        }
    }

    /// The stored rows as the launch read them.
    struct Stored: Sendable {
        var rows: [PropagationEntryRow] = []
        var peerRows: [PNPeerRow] = []
    }

    /// Oldest first, and within one stored time in the order the rows were written (entries of one
    /// container share a time), which is the order the store held them in before the relaunch.
    static func read(_ database: any DatabaseReader) async throws -> Stored {
        try await database.read { db in
            Stored(rows: try PropagationEntryRow.all.order { ($0.storedAt, $0.rowid) }.fetchAll(db),
                   peerRows: try PNPeerRow.all.order(by: \.position).fetchAll(db))
        }
    }

    /// What a launch does with the stored rows.
    struct Plan: Sendable {
        /// The rows with a stamp value and the peers, ready for `.node(.restore)`; the ids of the
        /// rows without one are its pending set.
        var restore: LXMFServiceNode.Restore
        /// The rows without a stamp value, newest first: the order the back-fill takes them in, so
        /// the entries most likely to be collected or wanted by a peer join first.
        var unvalued: [PropagationEntryRow]
    }

    /// Builds the plan in a child task: the store's table, every peer's handled and unhandled ids
    /// pruned to it, the peer blobs decoded.
    static func plan(_ stored: Stored) async -> Plan {
        await inChildTask(priority: nil) {
            var entries: [PropagationStore.Entry] = []
            entries.reserveCapacity(stored.rows.count)
            var unvalued: [PropagationEntryRow] = []
            var pending: Set<Data> = []
            for row in stored.rows {
                if let value = row.stampValue {
                    // A row whose ids are not hex is not one this app wrote: left where it is.
                    if let entry = entry(row, stampValue: value) { entries.append(entry) }
                } else {
                    unvalued.append(row)
                    if let id = Data(hexString: row.transientIdHex) { pending.insert(id) }
                }
            }
            unvalued.reverse()
            let peers = stored.peerRows.compactMap { PNPeerCodec.decode($0.blob) }
            return Plan(restore: LXMFServiceNode.Restore(entries: entries, pending: pending, peers: peers),
                        unvalued: unvalued)
        }
    }

    private static func entry(_ row: PropagationEntryRow, stampValue: Double) -> PropagationStore.Entry? {
        guard let id = Data(hexString: row.transientIdHex),
              let destination = Data(hexString: row.destinationHashHex) else { return nil }
        return PropagationStore.Entry(transientId: id, destinationHash: destination, lxmfData: row.lxmfData,
                                      stampValue: stampValue, receivedAt: row.storedAt)
    }

    /// One batch's result: the entries the store's admission rule accepted, in the batch's order,
    /// and the rows it refused.
    struct Outcome: Sendable {
        var admitted: [PropagationStore.Entry] = []
        var refusedHex: [String] = []
    }

    /// The store's admission rule for one row without a stamp value, at the node's costs: one stamp
    /// workblock when the cost is above 0. `storedAt` is the received time. nil when the stamp is
    /// not valid at that cost or the bytes are not the entry the row names; the row is then deleted.
    static func admit(_ row: PropagationEntryRow, targetStampCost: Double,
                      stampCostFlexibility: Double) -> PropagationStore.Entry? {
        guard let entry = PropagationStore.admit(lxmfData: row.lxmfData, receivedAt: row.storedAt,
                                                 targetStampCost: targetStampCost,
                                                 stampCostFlexibility: stampCostFlexibility),
              entry.transientId.hexString == row.transientIdHex else { return nil }
        return entry
    }

    /// Computes the stamp value of every row in `rows` (the rows without one, in the order to take
    /// them), a batch at a time: the batch is admitted on `workers()` child tasks at utility
    /// priority, then written in one transaction (the value set on each admitted row, each refused
    /// row deleted), then handed to `joined`, which sends it to the node.
    ///
    /// The write comes first so that a purge the node reports for an entry it has just been handed
    /// deletes the row after this wrote it. Both statements only touch a row that still has no
    /// value: a row the node stored again meanwhile (the same entry arriving from a peer) is left
    /// as the node wrote it. A failed write is logged and the entries still join; their rows keep
    /// no value and the next launch takes them again.
    ///
    /// Stops between entries when the task is cancelled. A batch cut short is neither written nor
    /// joined, so a quit part-way leaves whole batches done and the rest for the next launch.
    ///
    /// The work runs in a utility task of its own, and the caller waits for it on a continuation.
    /// A task awaited by value, or as a child, is raised to its waiter's priority, and the store
    /// awaits every effect from a task created on the main thread: awaited that way, this would run
    /// at the priority of what the person is doing. Returns when the work has stopped, so nothing
    /// is handed to `joined` after the return.
    static func backfill(
        _ rows: [PropagationEntryRow],
        database: any DatabaseWriter,
        batchSize: Int = PropagationRestore.batchSize,
        workers: @escaping @Sendable () -> Int = { PropagationRestore.workerCount() },
        admit: @escaping @Sendable (PropagationEntryRow) -> PropagationStore.Entry?,
        joined: @escaping @Sendable (PropagationStore.Restoration, _ refused: Set<Data>) async -> Void
    ) async {
        guard !rows.isEmpty else { return }
        let work = LockIsolated<Task<Void, Never>?>(nil)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (stopped: CheckedContinuation<Void, Never>) in
                let task = Task(priority: .utility) {
                    await backfillBatches(rows, database: database, batchSize: batchSize, workers: workers,
                                          admit: admit, joined: joined)
                    stopped.resume()
                }
                work.setValue(task)
                // Cancelled before the task was there for the handler to find.
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            work.value?.cancel()
        }
    }

    private static func backfillBatches(
        _ rows: [PropagationEntryRow],
        database: any DatabaseWriter,
        batchSize: Int,
        workers: @Sendable () -> Int,
        admit: @escaping @Sendable (PropagationEntryRow) -> PropagationStore.Entry?,
        joined: @Sendable (PropagationStore.Restoration, _ refused: Set<Data>) async -> Void
    ) async {
        var start = 0
        while start < rows.count {
            let batch = Array(rows[start..<min(start + max(1, batchSize), rows.count)])
            start += batch.count
            guard let outcome = await admitBatch(batch, workers: max(1, workers()), admit: admit) else { return }
            do {
                try await database.write { db in try record(outcome, db) }
            } catch {
                log.error("back-fill write failed: \(error.localizedDescription, privacy: .public)")
            }
            await joined(PropagationStore.Restoration(outcome.admitted),
                         Set(outcome.refusedHex.compactMap { Data(hexString: $0) }))
        }
    }

    /// nil when the task was cancelled before every row was settled.
    private static func admitBatch(
        _ batch: [PropagationEntryRow], workers: Int,
        admit: @escaping @Sendable (PropagationEntryRow) -> PropagationStore.Entry?
    ) async -> Outcome? {
        let sliceSize = max(1, (batch.count + workers - 1) / workers)
        let slices = stride(from: 0, to: batch.count, by: sliceSize).map {
            Array(batch[$0..<min($0 + sliceSize, batch.count)])
        }
        let settled = await withTaskGroup(of: (Int, [PropagationStore.Entry?]).self) { group in
            for (index, slice) in slices.enumerated() {
                group.addTask(priority: .utility) {
                    var results: [PropagationStore.Entry?] = []
                    results.reserveCapacity(slice.count)
                    for row in slice {
                        if Task.isCancelled { break }
                        results.append(admit(row))
                        await Task.yield()
                    }
                    return (index, results)
                }
            }
            var bySlice = [[PropagationStore.Entry?]](repeating: [], count: slices.count)
            for await (index, results) in group { bySlice[index] = results }
            return bySlice
        }
        var outcome = Outcome()
        for (slice, results) in zip(slices, settled) {
            guard results.count == slice.count else { return nil }
            for (row, entry) in zip(slice, results) {
                if let entry { outcome.admitted.append(entry) } else { outcome.refusedHex.append(row.transientIdHex) }
            }
        }
        return Task.isCancelled ? nil : outcome
    }

    private static func record(_ outcome: Outcome, _ db: Database) throws {
        let setValue = try db.cachedStatement(sql: """
            UPDATE propagationEntryRows SET stampValue = ? WHERE transientIdHex = ? AND stampValue IS NULL
            """)
        for entry in outcome.admitted {
            // No value at cost 0 (tests with synthetic entries): nothing to keep.
            guard let value = entry.stampValue else { continue }
            try setValue.execute(arguments: [value, entry.transientId.hexString])
        }
        let delete = try db.cachedStatement(sql: """
            DELETE FROM propagationEntryRows WHERE transientIdHex = ? AND stampValue IS NULL
            """)
        for hex in outcome.refusedHex { try delete.execute(arguments: [hex]) }
    }

    /// Runs `work` in a child task, so it is off the caller's actor whatever that is.
    private static func inChildTask<T: Sendable>(priority: TaskPriority?,
                                                 _ work: @escaping @Sendable () -> T) async -> T {
        await withTaskGroup(of: T.self) { group in
            group.addTask(priority: priority) { work() }
            return await group.next()!
        }
    }
}
