import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

// The app store's `removePaths` (ReTiCA `DestinationStore.removePaths`): a route Transport removed
// (a LAN peer's departure, an interface removed for good, an expiry, a `.dropPath`) leaves the
// database too, whichever of its save and its removal lands first, so a working-set load or a
// relaunch does not bring the culled route back (ReTiCA stale-route Task 1 review, I2).

private typealias Record = DestinationStore.Record

/// Fractional seconds on purpose: the date column keeps milliseconds, Transport's clock does not.
private let t0 = Date(timeIntervalSince1970: 1_700_000_000.123_456)
private let removeIdentity = Identity()
private let hash = Data(repeating: 0xB2, count: 16)

private func path(_ at: Date, on interface: String = "auto:fe80::1%en0", hops: UInt8 = 1) -> LearnedDestination {
    LearnedDestination(identity: Identity(publicKey: removeIdentity.publicKey)!, appData: Data("meta".utf8),
                       interfaceID: InterfaceID(interface), hops: hops, nextHop: nil,
                       announceEmitted: 1_000, learnedAt: at)
}

private func known(_ at: Date) -> KnownDestination {
    KnownDestination(identity: Identity(publicKey: removeIdentity.publicKey)!, appData: Data("meta".utf8),
                     lastHeard: at, linkCost: nil)
}

private func peer(_ at: Date) -> DestinationStore.Peer {
    DestinationStore.Peer(displayName: "Bob", stampCost: nil, supportsCompression: true, learnedAt: at)
}

private func stored(_ db: any DatabaseWriter)
    async throws -> (learned: [LearnedDestinationRow], known: Int, peers: Int) {
    try await db.read { db in
        (try LearnedDestinationRow.all.fetchAll(db),
         try KnownDestinationRow.all.fetchAll(db).count,
         try LearnedPeerRow.all.fetchAll(db).count)
    }
}

@Suite struct DestinationStoreRemovePathsTests {
    @Test func aRemovedPathIsDeletedAndItsKnownAndPeerRowsStay() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        await store.save([Record(hash: hash, known: known(t0), learned: path(t0), peer: peer(t0))])
        await store.flush()
        #expect(try await stored(db).learned.count == 1, "premise: the path was written")

        await store.removePaths([Record(hash: hash, learned: path(t0))])
        let after = try await stored(db)
        #expect(after.learned.isEmpty, "the removed path is still in the database")
        #expect(after.known == 1 && after.peers == 1, "the known and peer rows went with the path")
        let loaded = await store.load([hash])
        #expect(loaded.first?.learned == nil, "a load brings the removed path back")
        #expect(loaded.first?.known != nil)
    }

    @Test func aRemovedPathStillInTheBufferIsNeverWritten() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        await store.save([Record(hash: hash, known: known(t0), learned: path(t0), peer: peer(t0))])
        await store.removePaths([Record(hash: hash, learned: path(t0))])
        await store.flush()
        let after = try await stored(db)
        #expect(after.learned.isEmpty, "the buffered save wrote the removed path")
        #expect(after.known == 1 && after.peers == 1, "the buffered known and peer rows were dropped too")
    }

    /// Transport's save of a route and its removal run in separate effects: the save can land last.
    /// It is dropped once; the same path saved again after that (learned again) is written.
    @Test func aSaveOfTheRemovedPathLandingAfterTheRemovalIsDroppedOnce() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        await store.removePaths([Record(hash: hash, learned: path(t0))])
        await store.save([Record(hash: hash, known: known(t0), learned: path(t0))])
        await store.flush()
        let late = try await stored(db)
        #expect(late.learned.isEmpty, "the late save brought the removed path back")
        #expect(late.known == 1, "the late save's known row was dropped with its path")

        await store.save([Record(hash: hash, learned: path(t0))])
        await store.flush()
        #expect(try await stored(db).learned.count == 1, "a second save of the path was dropped as well")
    }

    /// The guard: a removal takes only that route. A different, later route is written, and a
    /// removal of an older route leaves the newer one stored or buffered.
    @Test func aDifferentNewerRouteSurvivesTheRemoval() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        let hubPath = path(t0 + 10, on: "tcp:hub:4242", hops: 2)

        await store.removePaths([Record(hash: hash, learned: path(t0))])
        await store.save([Record(hash: hash, learned: hubPath)])
        await store.flush()
        #expect(try await stored(db).learned.map(\.interfaceId) == ["tcp:hub:4242"])

        await store.removePaths([Record(hash: hash, learned: path(t0 - 10))])
        #expect(try await stored(db).learned.map(\.interfaceId) == ["tcp:hub:4242"],
                "removing an older route deleted the newer stored one")

        let other = Data(repeating: 0xB3, count: 16)
        await store.save([Record(hash: other, learned: hubPath)])
        await store.removePaths([Record(hash: other, learned: path(t0 - 10))])
        await store.flush()
        #expect(try await stored(db).learned.filter { $0.destinationHashHex == other.hexString }.count == 1,
                "removing an older route dropped the newer buffered one")
    }

    /// The stored row is the removed path itself (its save landed): deleted, and nothing is held
    /// against a later save, so the same path learned again is written (a frozen clock re-learns
    /// with the same `learnedAt`). The date column's precision must not make it look different.
    @Test func aRemovedPathThatWasStoredHoldsNothingAgainstALaterSave() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        await store.save([Record(hash: hash, learned: path(t0))])
        await store.flush()
        await store.removePaths([Record(hash: hash, learned: path(t0))])
        #expect(try await stored(db).learned.isEmpty, "premise: the stored path was removed")

        await store.save([Record(hash: hash, learned: path(t0))])
        await store.flush()
        #expect(try await stored(db).learned.count == 1, "the path learned again was dropped")
    }

    /// Review I1: A is removed before its save lands, so it is remembered. Then B is learned,
    /// written, and removed: B's save landed, so nothing is remembered for B, and A's memory must
    /// stay (ReTiCA DestinationStore.swift:123-125). A's late save then brings nothing back.
    @Test func anOlderRemovedPathStaysRememberedWhenALaterStoredOneIsRemoved() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        let a = path(t0)
        let b = path(t0 + 10, on: "auto:fe80::2%en0")
        await store.removePaths([Record(hash: hash, learned: a)])
        await store.save([Record(hash: hash, learned: b)])
        await store.flush()
        await store.removePaths([Record(hash: hash, learned: b)])
        #expect(try await stored(db).learned.isEmpty, "premise: B was not removed")

        await store.save([Record(hash: hash, learned: a)])
        await store.flush()
        #expect(try await stored(db).learned.isEmpty, "A's late save brought the culled route back")
    }

    /// Review M3: the date column keeps milliseconds. A stored route learned within a millisecond of
    /// the removed one may be the newer of the two, so it is kept.
    @Test func aStoredRouteWithinAMillisecondOfTheRemovedOneIsKept() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        await store.save([Record(hash: hash, learned: path(t0, on: "tcp:hub:4242", hops: 2))])
        await store.flush()
        await store.removePaths([Record(hash: hash, learned: path(t0 + 0.000_4))])
        #expect(try await stored(db).learned.map(\.interfaceId) == ["tcp:hub:4242"],
                "a route too close in time to tell was deleted as older")
    }

    /// A save of the removed path that arrives while the removal's delete is still waiting for the
    /// database is the late save too: dropped, once.
    @Test func aSaveArrivingWhileTheDeleteRunsIsDropped() async throws {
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
        let removing = Task { await store.removePaths([Record(hash: hash, learned: path(t0))]) }
        try await Task.sleep(for: .milliseconds(200))
        await store.save([Record(hash: hash, learned: path(t0))])
        release.signal()
        try await holder.finished()
        await removing.value
        await store.flush()
        #expect(try await stored(db).learned.isEmpty, "the save that arrived during the delete was written")

        await store.save([Record(hash: hash, learned: path(t0))])
        await store.flush()
        #expect(try await stored(db).learned.count == 1, "the path learned again afterwards was dropped")
    }

    /// The memory is bounded: past the learned cutoff a removed path is forgotten, and a save of it
    /// is written (the next sweep expires it).
    @Test func aRemovedPathIsForgottenPastTheLearnedCutoff() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = DestinationStore.database(db, clock: TestClock())
        await store.removePaths([Record(hash: hash, learned: path(t0))])
        await store.expire(DestinationStore.Cutoffs(learnedBefore: t0 + 1, knownBefore: .distantPast,
                                                    peersBefore: .distantPast))
        await store.save([Record(hash: hash, learned: path(t0))])
        await store.flush()
        #expect(try await stored(db).learned.count == 1, "a removed path past the cutoff is still remembered")
    }
}
