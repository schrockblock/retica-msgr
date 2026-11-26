import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

// Stage 3 of human-scale state: the app's store takes strangers' announces (checked and written off
// the main thread, in batches) and pages through what it holds.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private func hashOf(_ peer: Identity) -> Data { LXMessage.deliveryHash(identityHash: peer.hash) }

private func ingest(of peer: Identity, emitted: UInt64 = 1_700_000_000, ratchet: Data? = nil,
                    at receivedAt: Date = t0) -> AnnounceIngest {
    AnnounceIngest(raw: destinationTestAnnounce(of: peer, emitted: emitted, ratchet: ratchet),
                   interfaceID: InterfaceID("tcp:hub"), requiredStampValue: 0, enforceStamp: false,
                   receivedAt: receivedAt)
}

private func traceLines() -> (LockIsolated<[String]>, @Sendable (String) -> Void) {
    let lines = LockIsolated<[String]>([])
    return (lines, { line in lines.withValue { $0.append(line) } })
}

private func knownRecord(_ hash: Data, ratchet: Data?, ratchetReceived: Date?, lastHeard: Date)
    -> DestinationStore.Record {
    let identity = Identity(publicKey: Identity().publicKey)!
    return DestinationStore.Record(
        hash: hash,
        known: KnownDestination(identity: identity, appData: nil, lastHeard: lastHeard,
                                ratchet: ratchet, ratchetReceived: ratchetReceived))
}

@Test func destinationIngestAnAnnounceIsStoredInAllThreeTables() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    let hex = hashOf(peer).hexString
    await store.ingest(ingest(of: peer))
    await store.flush()
    let saved = try await savedDestinations(db)
    #expect(saved.learned == [hex] && saved.known == [hex] && saved.peers == [hex])
}

@Test func destinationIngestABadSignatureIsNotStored() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    var forged = ingest(of: Identity())
    forged.raw[forged.raw.count - 1] ^= 0xFF
    await store.ingest(forged)
    await store.flush()
    let saved = try await savedDestinations(db)
    #expect(saved.learned.isEmpty && saved.known.isEmpty && saved.peers.isEmpty)
}

@Test func destinationIngestAnOlderAnnounceDoesNotReplaceTheStoredPath() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    await store.ingest(ingest(of: peer, emitted: 200))
    await store.flush()
    await store.ingest(ingest(of: peer, emitted: 100, at: t0.addingTimeInterval(10)))
    await store.flush()
    let loaded = await store.load([hashOf(peer)])
    #expect(loaded.first?.learned?.announceEmitted == 200)
    // The known row still records that the destination was heard again.
    #expect(loaded.first?.known?.lastHeard == t0.addingTimeInterval(10))
}

@Test func destinationIngestTwoAnnouncesInOneBatchSeeEachOther() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    await store.ingest(ingest(of: peer, emitted: 200))
    await store.ingest(ingest(of: peer, emitted: 100, at: t0.addingTimeInterval(10)))
    await store.flush()
    let loaded = await store.load([hashOf(peer)])
    #expect(loaded.first?.learned?.announceEmitted == 200)
}

@Test func destinationIngestAStoredRatchetSurvivesAnAnnounceWithoutOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    let ratchet = Data(repeating: 0x5A, count: 32)
    await store.ingest(ingest(of: peer, emitted: 100, ratchet: ratchet))
    await store.flush()
    await store.ingest(ingest(of: peer, emitted: 200, at: t0.addingTimeInterval(60)))
    await store.flush()
    let loaded = await store.load([hashOf(peer)])
    #expect(loaded.first?.learned?.announceEmitted == 200)
    #expect(loaded.first?.known?.ratchet == ratchet)
    #expect(loaded.first?.known?.ratchetReceived == t0)
}

@Test func destinationIngestTheBufferDropsTheNewestWhenFull() async throws {
    let db = try AppDatabase.makeInMemory()
    var tuning = DestinationStoreTuning()
    tuning.ingestLimit = 3
    let store = DestinationStore.database(db, clock: TestClock(), tuning: tuning)
    let peers = (0..<5).map { _ in Identity() }
    for peer in peers { await store.ingest(ingest(of: peer)) }
    await store.flush()
    let saved = try await savedDestinations(db)
    #expect(saved.known == Set(peers.prefix(3).map { hashOf($0).hexString }))
}

@Test func destinationIngestLoadPageWalksTheUnionOfTheThreeTables() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let identity = Identity(publicKey: Identity().publicKey)!
    func hash(_ byte: UInt8) -> Data { Data(repeating: byte, count: 16) }
    let a = DestinationStore.Record(hash: hash(0x0A), known: KnownDestination(identity: identity, appData: nil, lastHeard: t0))
    let b = DestinationStore.Record(
        hash: hash(0x0B),
        learned: LearnedDestination(identity: identity, appData: nil, interfaceID: InterfaceID("tcp:hub"),
                                    hops: 1, nextHop: hash(0x77), announceEmitted: 5, learnedAt: t0))
    let c = DestinationStore.Record(
        hash: hash(0x0C),
        peer: DestinationStore.Peer(displayName: "C", stampCost: nil, supportsCompression: true, learnedAt: t0))
    await store.save([c, a, b])
    let first = await store.loadPage(nil, 2)
    #expect(first == [a, b])
    let second = await store.loadPage(first.last?.hash, 2)
    #expect(second == [c])
    let third = await store.loadPage(second.last?.hash, 2)
    #expect(third == [])
}

@Test func destinationIngestAFailedLoadAnswersEmpty() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let hash = Data(repeating: 0xA1, count: 16)
    try await db.write { try $0.execute(sql: "DROP TABLE learnedDestinationRows") }
    #expect(await store.load([hash]) == [])
    #expect(await store.loadPage(nil, 10) == [])
}

@Test func destinationIngestTheTraceLineCountsIngests() async throws {
    let db = try AppDatabase.makeInMemory()
    let (lines, trace) = traceLines()
    let store = DestinationStore.database(db, clock: TestClock(), trace: trace)
    var forged = ingest(of: Identity())
    forged.raw[forged.raw.count - 1] ^= 0xFF
    await store.ingest(ingest(of: Identity()))
    await store.ingest(forged)
    await store.ingest(ingest(of: Identity()))
    await store.flush()
    #expect(lines.value.contains { $0.contains("ingested=2 rejected=1") })
}

@Test func destinationIngestTheRecencyIndexesExist() async throws {
    let db = try AppDatabase.makeInMemory()
    let names = try await db.read { db in
        Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
    }
    #expect(names.isSuperset(of: ["learnedPeerRows_learnedAt", "learnedDestinationRows_learnedAt",
                                  "knownDestinationRows_lastHeard"]))
}

@Test func destinationIngestASavedKnownRowWithoutARatchetKeepsTheStoredOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = DestinationStore.database(db, clock: TestClock())
    let hash = Data(repeating: 0xA1, count: 16)
    let r1 = Data(repeating: 0x11, count: 32)
    await store.save([knownRecord(hash, ratchet: r1, ratchetReceived: t0, lastHeard: t0)])
    await store.flush()
    // A newer known row with no ratchet, then one carrying a ratchet received earlier.
    await store.save([knownRecord(hash, ratchet: nil, ratchetReceived: nil, lastHeard: t0.addingTimeInterval(10))])
    await store.flush()
    var loaded = await store.load([hash])
    #expect(loaded.first?.known?.ratchet == r1)
    #expect(loaded.first?.known?.ratchetReceived == t0)
    #expect(loaded.first?.known?.lastHeard == t0.addingTimeInterval(10))
    await store.save([knownRecord(hash, ratchet: Data(repeating: 0x22, count: 32),
                                  ratchetReceived: t0.addingTimeInterval(-100),
                                  lastHeard: t0.addingTimeInterval(20))])
    await store.flush()
    loaded = await store.load([hash])
    #expect(loaded.first?.known?.ratchet == r1)
    #expect(loaded.first?.known?.ratchetReceived == t0)
}
