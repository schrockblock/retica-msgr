import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

// Stage 2 of human-scale state: the on-disk database is a write-ahead pool, so a read never
// waits behind a write.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

/// A fresh folder for one test's database file; removed by `cleanUp`.
private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("databasePoolTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func cleanUp(_ folder: URL) {
    try? FileManager.default.removeItem(at: folder)
}

private func knownRow(_ byte: UInt8) -> KnownDestinationRow {
    KnownDestinationRow(hash: Data(repeating: byte, count: 16),
                        destination: KnownDestination(identity: Identity(), appData: nil, lastHeard: t0))!
}

private func journalMode(_ database: any DatabaseWriter) throws -> String? {
    try database.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }
}

@Test func databasePoolTheOnDiskDatabaseIsAWriteAheadPool() throws {
    let folder = try makeFolder()
    defer { cleanUp(folder) }
    let database = try AppDatabase.makeOnDisk(path: folder.appendingPathComponent("db.sqlite").path)
    #expect(database is DatabasePool)
    #expect(try journalMode(database) == "wal")
}

@Test func databasePoolARollbackJournalFileOpensWithItsRowsIntact() throws {
    let folder = try makeFolder()
    defer { cleanUp(folder) }
    let path = folder.appendingPathComponent("db.sqlite").path
    do {
        // The file the shipped build leaves behind: a queue, rollback journal.
        let old = try DatabaseQueue(path: path)
        try AppDatabase.migrator().migrate(old)
        try old.write { db in
            try Message.insert {
                Message(id: UUID(), peerHex: String(repeating: "ab", count: 16), isOutgoing: false,
                        body: "hello", timestamp: t0, status: "received", validated: true,
                        messageHash: String(repeating: "cd", count: 32))
            }.execute(db)
            try KnownDestinationRow.insert { knownRow(0x01) }.execute(db)
        }
        #expect(try journalMode(old) == "delete")
    }
    let reopened = try AppDatabase.makeOnDisk(path: path)
    #expect(try reopened.read { try Message.all.fetchAll($0) }.count == 1)
    #expect(try reopened.read { try KnownDestinationRow.all.fetchAll($0) }.count == 1)
    #expect(try journalMode(reopened) == "wal")
}

/// Runs a body that blocks (on a semaphore) on its own thread, never on the cooperative pool, so a
/// parked body cannot starve the tasks that would release it. `finished()` awaits its outcome
/// without blocking a cooperative thread either.
final class BlockingHolder: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private let outcome = LockIsolated<Result<Void, any Error>?>(nil)

    init(_ body: @escaping @Sendable () throws -> Void) {
        let thread = Thread { [done, outcome] in
            outcome.setValue(Result { try body() })
            done.signal()
        }
        thread.start()
    }

    func finished() async throws {
        let result: Result<Void, any Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [done, outcome] in
                done.wait()
                continuation.resume(returning: outcome.value ?? .success(()))
            }
        }
        try result.get()
    }
}

@Test func databasePoolAReadCompletesWhileAWriteIsOpen() async throws {
    let folder = try makeFolder()
    defer { cleanUp(folder) }
    let database = try AppDatabase.makeOnDisk(path: folder.appendingPathComponent("db.sqlite").path)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let writer = BlockingHolder {
        try database.write { db in
            try KnownDestinationRow.insert { knownRow(0x01) }.execute(db)
            entered.signal()
            release.wait()
        }
    }
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { entered.wait(); continuation.resume() }
    }
    // Race the read against a 2 s timeout; the writer is still holding its transaction open.
    let seen = LockIsolated<Int?>(nil)
    let reader = Task.detached {
        let count = try database.read { try KnownDestinationRow.fetchCount($0) }
        seen.setValue(count)
    }
    for _ in 0..<200 where seen.value == nil {
        try await Task.sleep(for: .milliseconds(10))
    }
    let readFinishedBeforeTheTimeout = seen.value != nil
    release.signal()
    try await writer.finished()
    try await reader.value

    #expect(readFinishedBeforeTheTimeout)
    #expect(seen.value == 0)                   // the open transaction is not visible
    let countAfter = try await database.read { try KnownDestinationRow.fetchCount($0) }
    #expect(countAfter == 1)
}

/// An ingest batch waits for the database's one writer; a read of what is already committed does not
/// wait for it (or for the batch queued behind it), and the batch lands once the writer lets go.
@Test func destinationIngestAReadCompletesWhileAnIngestBatchIsOpen() async throws {
    let folder = try makeFolder()
    defer { cleanUp(folder) }
    let database = try AppDatabase.makeOnDisk(path: folder.appendingPathComponent("db.sqlite").path)
    let store = DestinationStore.database(database, clock: TestClock())
    let first = Identity(), second = Identity()
    func ingestOf(_ peer: Identity) -> AnnounceIngest {
        AnnounceIngest(raw: destinationTestAnnounce(of: peer), interfaceID: InterfaceID("tcp:hub"),
                       requiredStampValue: 0, enforceStamp: false, receivedAt: t0)
    }
    await store.ingest(ingestOf(first))
    await store.flush()

    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let writer = BlockingHolder {
        try database.write { _ in
            entered.signal()
            release.wait()
        }
    }
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { entered.wait(); continuation.resume() }
    }
    await store.ingest(ingestOf(second))
    let flushing = Task { await store.flush() }
    let seen = LockIsolated<Int?>(nil)
    let reader = Task.detached {
        let count = try database.read { try KnownDestinationRow.fetchCount($0) }
        seen.setValue(count)
    }
    for _ in 0..<200 where seen.value == nil {
        try await Task.sleep(for: .milliseconds(10))
    }
    let readFinishedBeforeTheTimeout = seen.value != nil
    release.signal()
    try await writer.finished()
    await flushing.value
    try await reader.value

    #expect(readFinishedBeforeTheTimeout)
    #expect(seen.value == 1)
    let saved = try await savedDestinations(database)
    #expect(saved.known.count == 2)
}

@Test func databasePoolTheStoreWritesAndLoadsThroughAnOnDiskPool() async throws {
    let folder = try makeFolder()
    defer { cleanUp(folder) }
    let database = try AppDatabase.makeOnDisk(path: folder.appendingPathComponent("db.sqlite").path)
    let store = DestinationStore.database(database, clock: TestClock())
    let identity = Identity(publicKey: Identity().publicKey)!
    let hash = Data(repeating: 0xA1, count: 16)
    let record = DestinationStore.Record(
        hash: hash,
        known: KnownDestination(identity: identity, appData: nil, lastHeard: t0, linkCost: 3.25),
        learned: LearnedDestination(identity: identity, appData: nil, interfaceID: InterfaceID("tcp:hub"),
                                    hops: 1, nextHop: hash, announceEmitted: 5, learnedAt: t0),
        peer: DestinationStore.Peer(displayName: "Peer", stampCost: 8, supportsCompression: true, learnedAt: t0))
    await store.save([record])
    await store.flush()
    #expect(await store.load([hash]) == [record])
}
