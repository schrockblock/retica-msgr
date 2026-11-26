import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

// Stage 2 of human-scale state: the app's GRDB destination store. A bounded, coalescing buffer
// flushed in short upsert transactions; load and expire flush first.

private typealias Record = DestinationStore.Record
private typealias Cutoffs = DestinationStore.Cutoffs

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let storeIdentity = Identity()
private let hash = Data(repeating: 0xA1, count: 16)

private func known(_ at: Date, linkCost: Double? = nil) -> KnownDestination {
    KnownDestination(identity: Identity(publicKey: storeIdentity.publicKey)!, appData: Data("meta".utf8),
                     lastHeard: at, linkCost: linkCost)
}

private func learned(_ at: Date, hops: UInt8 = 1) -> LearnedDestination {
    LearnedDestination(identity: Identity(publicKey: storeIdentity.publicKey)!, appData: Data("meta".utf8),
                       interfaceID: InterfaceID("tcp:hub"), hops: hops, nextHop: Data(repeating: 0x77, count: 16),
                       announceEmitted: 1_000, learnedAt: at)
}

private func peer(_ at: Date, name: String = "Peer", stampCost: Double? = nil) -> DestinationStore.Peer {
    DestinationStore.Peer(displayName: name, stampCost: stampCost, supportsCompression: true, learnedAt: at)
}

private func full(_ h: Data, at: Date = t0) -> Record {
    Record(hash: h, known: known(at), learned: learned(at), peer: peer(at))
}

private func hashOf(_ byte: UInt8) -> Data { Data(repeating: byte, count: 16) }

private func rows(_ db: any DatabaseWriter) async throws
    -> (learned: [LearnedDestinationRow], known: [KnownDestinationRow], peers: [LearnedPeerRow]) {
    try await db.read { db in
        (try LearnedDestinationRow.all.fetchAll(db),
         try KnownDestinationRow.all.fetchAll(db),
         try LearnedPeerRow.all.fetchAll(db))
    }
}

/// Polls (real time, up to 2 s) until `done` holds.
private func poll(_ done: () async throws -> Bool) async rethrows {
    for _ in 0..<200 {
        if try await done() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func traceLines() -> (LockIsolated<[String]>, @Sendable (String) -> Void) {
    let lines = LockIsolated<[String]>([])
    return (lines, { line in lines.withValue { $0.append(line) } })
}

@Test func destinationDatabaseASaveWaitsForTheFlushIntervalThenIsWritten() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let store = DestinationStore.database(db, clock: clock)
    await store.save([full(hash)])
    await clock.advance(by: .milliseconds(1_900))
    try await Task.sleep(for: .milliseconds(50))
    #expect(try await rows(db).known.isEmpty)

    await clock.advance(by: .milliseconds(100))
    try await poll { try await !rows(db).known.isEmpty }
    #expect(try await rows(db).known.map(\.destinationHashHex) == [hash.hexString])
}

@Test func destinationDatabaseLaterSavesDoNotPushTheFlushBack() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let store = DestinationStore.database(db, clock: clock)
    let a = hashOf(0x0A), b = hashOf(0x0B)
    await store.save([full(a)])
    await clock.advance(by: .milliseconds(1_500))
    await store.save([full(b)])
    await clock.advance(by: .milliseconds(500))
    try await poll { try await rows(db).known.count == 2 }
    #expect(Set(try await rows(db).known.map(\.destinationHashHex)) == [a.hexString, b.hexString])
}

@Test func destinationDatabaseFlushReturnsOnlyAfterTheCommit() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let holder = BlockingHolder {
        try db.write { _ in
            entered.signal()
            release.wait()
        }
    }
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { entered.wait(); continuation.resume() }
    }
    await store.save([Record(hash: hash, learned: learned(t0))])
    let returned = LockIsolated(false)
    let flushing = Task {
        await store.flush()
        returned.setValue(true)
    }
    try await Task.sleep(for: .milliseconds(300))
    #expect(returned.value == false)

    release.signal()
    try await holder.finished()
    await flushing.value
    #expect(try await rows(db).learned.count == 1)
}

@Test func destinationDatabaseARowReadsBackAsItWasSaved() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    var knownPart = known(t0, linkCost: 3.25)
    knownPart.stampValue = 9.5
    knownPart.ratchet = Data(repeating: 0x42, count: 32)
    knownPart.ratchetReceived = t0 - 60
    let record = Record(hash: hash, known: knownPart, learned: learned(t0, hops: 2),
                        peer: peer(t0, stampCost: 8))
    await store.save([record])
    #expect(await store.load([hash]) == [record])
    #expect(try await rows(db).known.first == KnownDestinationRow(hash: hash, destination: knownPart))
    #expect(try await rows(db).learned.first == LearnedDestinationRow(hash: hash, destination: record.learned!))
}

@Test func destinationDatabaseLoadSeesWhatIsStillBuffered() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    await store.save([full(hash)])
    #expect(await store.load([hash]).count == 1)
}

@Test func destinationDatabaseSavesForOneDestinationInOneWindowWriteOneRow() async throws {
    let db = try AppDatabase.makeInMemory()
    let (lines, trace) = traceLines()
    let store = DestinationStore.database(db, clock: TestClock(), trace: trace)
    await store.save([Record(hash: hash, known: known(t0))])
    await store.save([Record(hash: hash, known: known(t0 + 5, linkCost: 2))])
    await store.flush()
    #expect(try await rows(db).known.count == 1)
    #expect(try await rows(db).known.first?.linkCost == 2)
    #expect(lines.value.last?.contains(" records=1 batches=1 ") == true)
}

@Test func destinationDatabaseAnOlderSaveArrivingSecondDoesNotReplaceTheNewerOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    await store.save([Record(hash: hash, known: known(t0 + 5, linkCost: 2))])
    await store.save([Record(hash: hash, known: known(t0, linkCost: 1))])
    await store.flush()
    #expect(try await rows(db).known.first?.linkCost == 2)
}

@Test func destinationDatabaseAnUpsertKeepsTheRowItUpdates() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let a = hashOf(0x0A), b = hashOf(0x0B)
    await store.save([Record(hash: a, known: known(t0)), Record(hash: b, known: known(t0))])
    await store.flush()
    let rowid: @Sendable (Data) async throws -> Int? = { h in
        try await db.read { db in
            try Int.fetchOne(db, sql: "SELECT rowid FROM knownDestinationRows WHERE destinationHashHex = ?",
                             arguments: [h.hexString])
        }
    }
    let rowidBefore = try await rowid(a)
    await store.save([Record(hash: a, known: known(t0 + 5, linkCost: 2))])
    await store.flush()
    let rowidAfter = try await rowid(a)
    #expect(rowidBefore != nil)
    #expect(rowidAfter == rowidBefore)
    #expect(try await rows(db).known.count == 2)
}

@Test func destinationDatabaseAPartialRecordTouchesOnlyItsOwnTable() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    await store.save([full(hash)])
    await store.flush()
    let knownBefore = try await rows(db).known
    let learnedBefore = try await rows(db).learned

    await store.save([Record(hash: hash, peer: peer(t0 + 5, name: "new"))])
    await store.flush()
    #expect(try await rows(db).peers.first?.displayName == "new")
    #expect(try await rows(db).known == knownBefore)
    #expect(try await rows(db).learned == learnedBefore)

    await store.save([Record(hash: hash, known: known(t0 + 9))])
    await store.flush()
    #expect(try await rows(db).learned == learnedBefore)
}

@Test func destinationDatabaseAFlushWritesBatchesOfAtMostBatchSize() async throws {
    let db = try AppDatabase.makeInMemory()
    let (lines, trace) = traceLines()
    var tuning = DestinationStoreTuning()
    tuning.batchSize = 2
    tuning.traceEvery = 1
    let store = DestinationStore.database(db, clock: TestClock(), tuning: tuning, trace: trace)
    await store.save((1...5).map { full(hashOf(UInt8($0))) })
    await store.flush()
    #expect(lines.value.count == 1)
    #expect(lines.value.first?.hasPrefix("destinationFlush flushes=1 records=5 batches=3 maxBatchMs=") == true)
    #expect(lines.value.first?.hasSuffix(" dropped=0 failed=0") == true)
    #expect(try await rows(db).known.count == 5)
}

@Test func destinationDatabaseAFullBufferDropsANewDestinationAndStillUpdatesABufferedOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let (lines, trace) = traceLines()
    var tuning = DestinationStoreTuning()
    tuning.bufferLimit = 2
    let store = DestinationStore.database(db, clock: TestClock(), tuning: tuning, trace: trace)
    let a = hashOf(0x0A), b = hashOf(0x0B), c = hashOf(0x0C)
    await store.save([Record(hash: a, known: known(t0)), Record(hash: b, known: known(t0)),
                      Record(hash: c, known: known(t0))])
    await store.save([Record(hash: a, known: known(t0 + 5, linkCost: 2))])
    await store.flush()
    #expect(Set(try await rows(db).known.map(\.destinationHashHex)) == [a.hexString, b.hexString])
    #expect(try await rows(db).known.first { $0.destinationHashHex == a.hexString }?.linkCost == 2)
    #expect(lines.value.last?.hasSuffix(" dropped=1 failed=0") == true)
}

@Test func destinationDatabaseAFailedBatchIsCountedAndDoesNotStopTheStore() async throws {
    let database = try DatabaseQueue()           // no migration, so no tables
    let (lines, trace) = traceLines()
    let store = DestinationStore.database(database, clock: TestClock(), trace: trace)
    await store.save([full(hash)])
    await store.flush()
    #expect(lines.value.last?.hasSuffix(" dropped=0 failed=1") == true)

    await store.save([full(hashOf(0x0B))])
    await store.flush()                          // returns: the store is not stuck
    #expect(lines.value.count == 2)
}

@Test func destinationDatabaseExpireDeletesEachTableByItsOwnCutoff() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let a = hashOf(0x0A), b = hashOf(0x0B)
    try await db.write { db in
        try LearnedDestinationRow.insert { LearnedDestinationRow(hash: a, destination: learned(t0 - 1))! }.execute(db)
        try KnownDestinationRow.insert { KnownDestinationRow(hash: a, destination: known(t0 - 50))! }.execute(db)
        try LearnedPeerRow.insert {
            LearnedPeerRow(destinationHashHex: a.hexString, displayName: "A", stampCost: nil,
                           supportsCompression: true, learnedAt: t0 - 150)
        }.execute(db)
    }
    await store.save([full(b)])                   // buffered, not flushed
    await store.expire(Cutoffs(learnedBefore: t0, knownBefore: t0 - 100, peersBefore: t0 - 200))
    #expect(try await rows(db).learned.map(\.destinationHashHex) == [b.hexString])
    #expect(Set(try await rows(db).known.map(\.destinationHashHex)) == [a.hexString, b.hexString])
    #expect(Set(try await rows(db).peers.map(\.destinationHashHex)) == [a.hexString, b.hexString])

    await store.expire(Cutoffs(learnedBefore: t0 + 1, knownBefore: t0 + 1, peersBefore: t0 + 1))
    let after = try await rows(db)
    #expect(after.learned.isEmpty)
    #expect(after.known.isEmpty)
    #expect(after.peers.isEmpty)
}

@Test func destinationDatabaseAReleasedStoreWritesNothing() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    var store: DestinationStore? = .database(db, clock: clock)
    await store?.save([full(hash)])
    store = nil
    await clock.advance(by: .seconds(10))
    try await Task.sleep(for: .milliseconds(100))
    #expect(try await rows(db).known.isEmpty)
}
