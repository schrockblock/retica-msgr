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

// Propagation-node peering in the app: the settings that configure it, the rows that persist the
// peer table, and the launch order that restores it. TestStores are `.off`: they assert outcomes
// (what the library was told, what is on disk), not the path an effect took.

private func makeStore(_ db: any DatabaseWriter,
                       configure: ((inout AppFeature.State) -> Void)? = nil) -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: Identity())
    initial.autoInterfaceAvailable = false
    configure?(&initial)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.attachmentStore = AttachmentStore.testValue
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                     close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(
            start: { _ in AsyncStream { _ in } },
            readIdentity: { _ in }, openChannel: { _ in }, send: { _, _ in },
            closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
    }
    store.exhaustivity = .off
    return store
}

private func peer(_ byte: UInt8, handled: Set<Data> = [], key: Data? = nil) -> PNPeerTable.Peer {
    PNPeerTable.Peer(destinationHash: Data(repeating: byte, count: 16), alive: true, peeringKey: key,
                     handled: handled)
}

private func storedPeerRows(_ db: any DatabaseWriter) throws -> [PNPeerRow] {
    try db.read { try PNPeerRow.all.order(by: \.position).fetchAll($0) }
}

private func storedPeers(_ db: any DatabaseWriter) throws -> [PNPeerTable.Peer] {
    try storedPeerRows(db).compactMap { PNPeerCodec.decode($0.blob) }
}

/// A 32-byte id, distinct for each `n`.
private func id(_ n: Int) -> Data {
    withUnsafeBytes(of: UInt64(n).bigEndian) { Data($0) } + Data(repeating: 0x5A, count: 24)
}

private func hex(_ byte: UInt8) -> String { Data(repeating: byte, count: 16).hexString }

/// What reaches the stored peer rows from here on: every statement that names their table, and
/// (by trigger) the peer of every row whose blob is written, once per write.
private struct PeerRowTraffic {
    let statements = LockIsolated<[String]>([])
    let db: any DatabaseWriter

    init(_ db: any DatabaseWriter) async throws {
        self.db = db
        try await db.write { [statements] db in
            try db.execute(sql: "CREATE TABLE peerWrites (peerHex TEXT)")
            try db.execute(sql: """
                CREATE TRIGGER peerInserted AFTER INSERT ON pnPeerRows
                BEGIN INSERT INTO peerWrites VALUES (NEW.peerHex); END
                """)
            try db.execute(sql: """
                CREATE TRIGGER peerBlobUpdated AFTER UPDATE OF blob ON pnPeerRows
                BEGIN INSERT INTO peerWrites VALUES (NEW.peerHex); END
                """)
            db.trace(options: .statement) { event in
                guard case let .statement(statement) = event else { return }
                let sql = statement.sql
                if sql.contains("pnPeerRows") { statements.withValue { $0.append(sql) } }
            }
        }
    }

    /// The reads of the stored rows so far. Take it before the test reads them itself.
    var reads: [String] { statements.value.filter { $0.uppercased().hasPrefix("SELECT") } }

    /// The peers whose rows were written, one entry per write, in order.
    func written() throws -> [String] {
        try db.read { try String.fetchAll($0, sql: "SELECT peerHex FROM peerWrites ORDER BY rowid") }
    }
}

@MainActor
@Suite("Propagation peering", .serialized)
struct PropagationPeeringTests {

    // MARK: Launch order

    /// A launch with three persisted peers and a stored entry hands BOTH to the library in the one
    /// restore action, and node mode starts after it (Review Focus 3 at the app seam). The first
    /// peer has handled the stored entry and one that is no longer stored: it keeps the first.
    @Test func launchRehydratesStoreAndPeersBeforeNodeMode() async throws {
        let db = try AppDatabase.makeInMemory()
        let tid = Data(repeating: 0x11, count: 32)
        let peers = [peer(0x01, handled: [tid]), peer(0x02), peer(0x03)]
        let entry = Data(repeating: 0xAA, count: 16) + Data("stored".utf8)
        try await db.write { db in
            let stored = [peer(0x01, handled: [tid, Data(repeating: 0xEE, count: 32)]), peers[1], peers[2]]
            for row in PNPeerRow.rows(for: stored) { try PNPeerRow.insert { row }.execute(db) }
            try PropagationEntryRow.insert {
                PropagationEntryRow(transientIdHex: tid.hexString,
                                    destinationHashHex: Data(repeating: 0xAA, count: 16).hexString,
                                    lxmfData: entry, storedAt: Date(timeIntervalSince1970: 1700000000),
                                    stampValue: 16)
            }.execute(db)
        }
        let store = makeStore(db) {
            $0.$nodeModeEnabled.withLock { $0 = true }
            $0.$autopeerEnabled.withLock { $0 = true }
            $0.$staticPeerHexes.withLock { $0 = [] }
        }

        await store.send(.onLaunch)
        #expect(store.state.awaitingPeeringRehydrate)
        // `receive` consumes in order, so each of these only matches AFTER the one before it.
        // After the full tables (node mode).
        await store.receive({ action in
            if case let .node(.restore(got)) = action {
                return got.entryCount == 1 && got.peerHashes == peers.map(\.destinationHash)
            }
            return false
        }, timeout: .seconds(10))
        #expect(store.state.node.pn.store.entries(forTransientIds: [tid]).map(\.lxmfData) == [entry])
        #expect(store.state.node.peering.persisted == peers)
        await store.receive { if case .node(.setAutopeer(true)) = $0 { return true }; return false }
        await store.receive { if case .node(.setStaticPeers(let s)) = $0 { return s.isEmpty }; return false }
        await store.receive { if case .node(.delegate(.peersChanged)) = $0 { return true }; return false }
        #expect(store.state.pnPeerCount == 3)
        #expect(!store.state.awaitingPeeringRehydrate)
        // The interface comes up after the rehydrate: node mode starts then.
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(DefaultNode.entry.interfaceID, .tcp))))))
        await store.receive { if case .node(.setNodeMode(true)) = $0 { return true }; return false }
    }

    /// The race: the interface connects BEFORE the launch read returns. Node mode must wait, then
    /// start from the rehydrate chain, after the settings, exactly once.
    @Test func interfaceConnectingBeforeRehydrateStillStartsNodeModeLast() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db) {
            $0.$nodeModeEnabled.withLock { $0 = true }
            $0.$autopeerEnabled.withLock { $0 = true }
            $0.$staticPeerHexes.withLock { $0 = [] }
            $0.awaitingPeeringRehydrate = true      // what onLaunch sets while the read is out
        }
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(DefaultNode.entry.interfaceID, .tcp))))))
        #expect(store.state.awaitingPeeringRehydrate)
        // Let anything the connect sent reach the library, then ask it: node mode must not be on yet.
        try await Task.sleep(nanoseconds: 100_000_000)
        await store.skipReceivedActions(strict: false)
        #expect(!store.state.node.nodeModeEnabled)
        let peers = [peer(0x01)]
        await store.send(.rehydratePropagationStore(LXMFServiceNode.Restore(entries: [], peers: peers)))

        // Ordered receives: the chain ends with node mode, after the settings.
        await store.receive {
            if case let .node(.restore(got)) = $0 { return got.peerHashes == peers.map(\.destinationHash) }
            return false
        }
        await store.receive { if case .node(.setAutopeer(true)) = $0 { return true }; return false }
        await store.receive { if case .node(.setStaticPeers) = $0 { return true }; return false }
        await store.receive { if case .node(.setNodeMode(true)) = $0 { return true }; return false }
        await store.skipReceivedActions(strict: false)
        #expect(!store.state.awaitingPeeringRehydrate)
    }

    /// A stored "off" is the library's setting from the first announce: no default-on window.
    @Test func storedAutopeerOffIsHonouredFromTheFirstAnnounce() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db) {
            $0.$autopeerEnabled.withLock { $0 = false }
            $0.$staticPeerHexes.withLock { $0 = [] }
        }
        await store.send(.onLaunch)    // seeds synchronously; the DB read is not awaited
        let announce = PNAnnounce(timebase: 1, nodeState: true, perTransferLimit: 1, perSyncLimit: 1,
                                  targetStampCost: 16, stampCostFlexibility: 3, peeringCost: 18)
        let dest = Data(repeating: 0x42, count: 16)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        var table = store.state.node.peering
        _ = table.announceHeard(dest, announce: announce, hops: 1, isPathResponse: false, now: now)
        #expect(table.peers.isEmpty)
        // Control: the same announce does peer when autopeer is on, so the check can fail.
        var on = table
        on.config.autopeer = true
        _ = on.announceHeard(dest, announce: announce, hops: 1, isPathResponse: false, now: now)
        #expect(on.peers.count == 1)
    }

    /// A failed launch read leaves what is stored unknown: a later peersChanged must not wipe it.
    /// (The normal path still deletes absent rows: see peersChangedUpsertsAndRemovesRows.)
    @Test func failedLaunchReadKeepsStoredPeersThroughPeersChanged() async throws {
        let db = try AppDatabase.makeInMemory()
        let a = peer(0x0A), b = peer(0x0B), c = peer(0x0C)
        try await db.write { db in
            for row in PNPeerRow.rows(for: [a, b]) { try PNPeerRow.insert { row }.execute(db) }
            // The launch read touches this table too: dropping it makes that read throw.
            try db.execute(sql: "DROP TABLE propagationEntryRows")
        }
        // Stage 3: the store is read only for node mode, after the full tables.
        let store = makeStore(db) { $0.$nodeModeEnabled.withLock { $0 = true } }
        await store.send(.onLaunch)
        await store.receive({ if case .propagationReadFailed = $0 { return true }; return false },
                            timeout: .seconds(10))
        await store.receive {
            if case let .rehydratePropagationStore(got) = $0 { return got.peerHashes.isEmpty && got.entryCount == 0 }
            return false
        }
        #expect(store.state.peerReadFailed)

        await store.send(.node(.delegate(.peersChanged([c]))))
        await store.finish()
        let hexes = try storedPeerRows(db).map(\.peerHex)
        #expect(Set(hexes) == Set([a, b, c].map { $0.destinationHash.hexString }))

        // And through the changes after the first, which are worked out from the list before
        // them: a peer that leaves the table keeps its row, and one that changes is written.
        let d = peer(0x0D)
        await store.send(.node(.delegate(.peersChanged([d]))))
        await store.finish()
        let d2 = peer(0x0D, handled: [id(1)])
        await store.send(.node(.delegate(.peersChanged([d2]))))
        await store.finish()
        let rows = try storedPeerRows(db)
        #expect(Set(rows.map(\.peerHex)) == Set([a, b, c, d].map { $0.destinationHash.hexString }))
        #expect(rows.compactMap { PNPeerCodec.decode($0.blob) }.contains(d2))
    }

    /// A corrupt peer row is skipped; the others load and launch is not blocked.
    @Test func corruptPeerRowIsSkippedAtLaunch() async throws {
        let db = try AppDatabase.makeInMemory()
        let good = [peer(0x01), peer(0x03)]
        try await db.write { db in
            var rows = PNPeerRow.rows(for: good)
            rows.insert(PNPeerRow(peerHex: Data(repeating: 0x02, count: 16).hexString, position: 1,
                                  blob: Data([0xC1, 0x00, 0xFF])), at: 1)
            rows[2].position = 2
            for row in rows { try PNPeerRow.insert { row }.execute(db) }
        }
        // Stage 3: the store is read only for node mode, after the full tables.
        let store = makeStore(db) { $0.$nodeModeEnabled.withLock { $0 = true } }
        await store.send(.onLaunch)
        await store.receive({ action in
            if case let .node(.restore(got)) = action { return got.peerHashes == good.map(\.destinationHash) }
            return false
        }, timeout: .seconds(10))
        #expect(store.state.node.peering.persisted == good)
        #expect(!store.state.awaitingPeeringRehydrate)
    }

    // MARK: Persistence

    @Test func peersChangedUpsertsAndRemovesRows() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db)
        let a = peer(0x0A), b = peer(0x0B), c = peer(0x0C)

        await store.send(.node(.delegate(.peersChanged([a, b, c]))))
        await store.finish()
        #expect(try storedPeerRows(db).map(\.peerHex) == [a, b, c].map { $0.destinationHash.hexString })
        #expect(store.state.pnPeerCount == 3)

        // b changes, a is gone, d arrives.
        let b2 = peer(0x0B, handled: [Data(repeating: 1, count: 32)])
        let d = peer(0x0D)
        await store.send(.node(.delegate(.peersChanged([b2, c, d]))))
        await store.finish()
        let rows = try storedPeerRows(db)
        #expect(rows.map(\.peerHex) == [b2, c, d].map { $0.destinationHash.hexString })
        #expect(rows.compactMap { PNPeerCodec.decode($0.blob) } == [b2, c, d])
        #expect(store.state.pnPeerCount == 3)

        await store.send(.node(.delegate(.peersChanged([]))))
        await store.finish()
        #expect(try storedPeerRows(db).isEmpty)
        #expect(store.state.pnPeerCount == 0)
    }

    /// An unchanged row is not rewritten. `sync` rewrites a changed row as delete + insert, so an
    /// INSERT trigger counts the rewrites; if `sync` ever moves to UPDATE, add an UPDATE trigger.
    @Test func syncDoesNotRewriteUnchangedRows() async throws {
        let db = try AppDatabase.makeInMemory()
        let a = peer(0x0A), b = peer(0x0B)
        try await db.write { db in
            try db.execute(sql: "CREATE TABLE writes (peerHex TEXT)")
            try db.execute(sql: "CREATE TRIGGER pnw AFTER INSERT ON pnPeerRows BEGIN INSERT INTO writes VALUES (NEW.peerHex); END")
            try PNPeerRow.sync(PNPeerRow.rows(for: [a, b]), in: db)
            try db.execute(sql: "DELETE FROM writes")
            let b2 = peer(0x0B, key: Data([1, 2, 3]))
            try PNPeerRow.sync(PNPeerRow.rows(for: [a, b2]), in: db)
        }
        let written = try await db.read { try String.fetchAll($0, sql: "SELECT peerHex FROM writes") }
        #expect(written == [Data(repeating: 0x0B, count: 16).hexString])
    }

    // MARK: What a change costs
    //
    // A peer's row holds every id that peer has handled or has still to get: over a megabyte a peer
    // on a node with a full store. `peersChanged` arrives on every change to any peer. The rows it
    // leaves alone and the rows it writes, and what it reads to tell them apart:
    //
    // | Change                                   | Rows written          | Stored rows read back | Test |
    // |------------------------------------------|-----------------------|-----------------------|------|
    // | first of a run (what is stored: unknown) | those that differ     | yes, once             | peersChangedUpsertsAndRemovesRows, syncDoesNotRewriteUnchangedRows |
    // | one peer of three changes                | that one              | no                    | aChangedPeerIsWrittenAndTheOthersAreLeftAlone |
    // | a peer leaves, one joins, one moves up   | the new one; the leaver deleted; the mover's position only | no | aPeerLeavingMovesTheRestWithoutRewritingThem |
    // | several changes while a write is out     | one more write, of the last list | no         | aBurstOfChangesIsWrittenOnceAndTheLastListWins |
    // | a change after a write failed            | all that differ       | yes, once             | aFailedWriteIsMadeGoodByTheNext |
    // | a change after a failed launch read      | the changed; none deleted | first only        | failedLaunchReadKeepsStoredPeersThroughPeersChanged |
    // | the same list again                      | none. Reason: the library sends `peersChanged` only when the list differs. |
    //
    // Not modelled: a database on disk (these run in memory, so no write-ahead log and no file
    // sizes), blobs of the real size (the bench has those), and the library's own choice of when to
    // send `peersChanged` (its tests).

    /// One peer of three changes. Its row takes the new peer, the other two are not written, and
    /// the stored rows are not read back to work that out.
    @Test func aChangedPeerIsWrittenAndTheOthersAreLeftAlone() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db)
        let a = peer(0x0A, handled: [id(1)]), b = peer(0x0B, handled: [id(2)]), c = peer(0x0C)
        await store.send(.node(.delegate(.peersChanged([a, b, c]))))
        await store.finish()
        let traffic = try await PeerRowTraffic(db)

        let b2 = peer(0x0B, handled: [id(2), id(3)])
        await store.send(.node(.delegate(.peersChanged([a, b2, c]))))
        await store.finish()
        let reads = traffic.reads
        #expect(try traffic.written() == [hex(0x0B)], "only the changed peer's row is written")
        #expect(reads.isEmpty, "the stored rows are not read back: \(reads)")
        #expect(try storedPeers(db) == [a, b2, c])
    }

    /// The first peer leaves and a new one joins at the end: the leaver's row goes, the new row is
    /// written, and the two that only moved up keep their rows, read back in the new order.
    @Test func aPeerLeavingMovesTheRestWithoutRewritingThem() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db)
        let a = peer(0x0A), b = peer(0x0B, handled: [id(2)]), c = peer(0x0C, handled: [id(3)]), d = peer(0x0D)
        await store.send(.node(.delegate(.peersChanged([a, b, c]))))
        await store.finish()
        let traffic = try await PeerRowTraffic(db)

        await store.send(.node(.delegate(.peersChanged([b, c, d]))))
        await store.finish()
        let reads = traffic.reads
        #expect(try traffic.written() == [hex(0x0D)], "only the new peer's row is written")
        #expect(reads.isEmpty, "the stored rows are not read back: \(reads)")
        let rows = try storedPeerRows(db)
        #expect(rows.map(\.peerHex) == [hex(0x0B), hex(0x0C), hex(0x0D)])
        #expect(rows.map(\.position) == [0, 1, 2])
        #expect(rows.compactMap { PNPeerCodec.decode($0.blob) } == [b, c, d])
    }

    /// Ten changes arrive while the first write is still out (the database is busy). What is stored
    /// in the end is the last list, and the ten cost one more write between them, not ten.
    ///
    /// Each change used to start a write of its own, all encoding at once: eleven writes here, each
    /// landing when its own encoding finished, so nothing but timing kept the last list last. (The
    /// first list has a peer that is slow to encode; in this test's runs it still landed first.)
    @Test func aBurstOfChangesIsWrittenOnceAndTheLastListWins() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db)
        let traffic = try await PeerRowTraffic(db)

        // Hold the database's writer until the burst is in.
        let (held, holding) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let blocker = Task.detached {
            try await db.write { _ in
                holding.yield()
                release.wait()
            }
        }
        for await _ in held { break }

        let slow = peer(0x0A, handled: Set((0..<20_000).map(id)))
        await store.send(.node(.delegate(.peersChanged([slow, peer(0x0B)]))))
        var last: [PNPeerTable.Peer] = []
        for n in 1...10 {
            last = [peer(0x0A), peer(0x0B, handled: Set((1...n).map(id)))]
            await store.send(.node(.delegate(.peersChanged(last))))
        }
        release.signal()
        try await blocker.value
        await store.finish(timeout: .seconds(60))

        #expect(try storedPeers(db) == last, "the last list is what is stored")
        let written = try traffic.written()
        #expect(written.filter { $0 == hex(0x0B) }.count == 2,
                "eleven lists, two writes of the peer that changed in each: \(written)")
    }

    /// A write fails (the disk is full, say). The next change, though it is about another peer,
    /// leaves the store holding the whole list: the peer whose write failed is not lost.
    @Test func aFailedWriteIsMadeGoodByTheNext() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db)
        let a = peer(0x0A), b = peer(0x0B)
        await store.send(.node(.delegate(.peersChanged([a, b]))))
        await store.finish()

        try await db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER diskFull BEFORE INSERT ON pnPeerRows
                BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END
                """)
        }
        let a2 = peer(0x0A, handled: [id(1)])
        // The effect reports the error it could not handle, as every effect here does.
        await withKnownIssue {
            await store.send(.node(.delegate(.peersChanged([a2, b]))))
            await store.finish()
        }
        #expect(try storedPeers(db) == [a, b], "the failed write left the rows as they were")
        try await db.write { try $0.execute(sql: "DROP TRIGGER diskFull") }

        let b2 = peer(0x0B, handled: [id(2)])
        await store.send(.node(.delegate(.peersChanged([a2, b2]))))
        await store.finish()
        #expect(try storedPeers(db) == [a2, b2])
    }

    @Test func peerRoundTripsThroughTheRowBlob() throws {
        let when = Date(timeIntervalSince1970: 1_700_000_123.456)
        let announce = PNAnnounce(timebase: 1_700_000_000, nodeState: true, perTransferLimit: 256_000,
                                  perSyncLimit: 10_240_000, targetStampCost: 16, stampCostFlexibility: 3,
                                  peeringCost: 18.5,
                                  metadata: .intMap([.init(1, .bin(Data("name".utf8)))]))
        let full = PNPeerTable.Peer(
            destinationHash: Data((0..<16).map { UInt8($0) }), peeringTimebase: 1_700_000_001, alive: true,
            lastHeard: when, lastSyncAttempt: when.addingTimeInterval(5), nextSyncAttempt: when.addingTimeInterval(720),
            syncBackoff: 720, syncTransferRate: 12_345.678, announce: announce,
            peeringKey: Data(repeating: 0x5A, count: 64), peeringKeyValue: 21.25,
            state: .transferring, linkID: Data(repeating: 0x77, count: 16),
            handled: [Data(repeating: 1, count: 32), Data(repeating: 2, count: 32)],
            unhandled: [Data(repeating: 3, count: 32)],
            lastOffer: [Data(repeating: 4, count: 32), Data(repeating: 5, count: 32)],
            transferring: [Data(repeating: 6, count: 32)], offered: 7, outgoing: 8, incoming: 9)
        let decoded = try #require(PNPeerCodec.decode(PNPeerCodec.encode(full)))
        #expect(decoded == full)
        #expect(decoded.peeringKey == Data(repeating: 0x5A, count: 64))
        #expect(decoded.handled == full.handled && decoded.unhandled == full.unhandled)
        #expect(decoded.lastHeard == when && decoded.nextSyncAttempt == full.nextSyncAttempt)

        // The empty shape (a static peer never heard): every optional nil, every default.
        let bare = PNPeerTable.Peer(destinationHash: Data(repeating: 9, count: 16))
        #expect(PNPeerCodec.decode(PNPeerCodec.encode(bare)) == bare)

        // Every state survives, and bytes are deterministic (set order cannot change them).
        for state in [PNPeerTable.PeerState.idle, .keyPending, .linkEstablishing, .linkReady, .requestSent, .transferring] {
            var p = bare; p.state = state
            #expect(PNPeerCodec.decode(PNPeerCodec.encode(p))?.state == state)
        }
        #expect(PNPeerCodec.encode(full) == PNPeerCodec.encode(full))
        #expect(PNPeerCodec.decode(Data([0xC1, 0x00])) == nil)
    }

    /// A row lists its peer's ids in byte order, whatever order the set gives them in, so equal
    /// peers make equal rows and a row written by one build compares equal to another build's. The
    /// codec sorts on each id's first eight bytes; the cases that alone would get wrong are here:
    /// ids that share their first eight bytes, an id that is the start of another, ids shorter than
    /// eight bytes, and bytes above 0x7F.
    @Test func aRowListsItsPeersIdsInByteOrder() throws {
        let shared = Data(repeating: 0xCD, count: 8)
        var ordered: [Data] = [
            Data(),
            Data([0x00]),
            Data([0x01]),
            Data([0x01, 0x00]),
            Data([0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
            Data([0x01, 0x00, 0x05]),
            Data([0x02]),
            Data([0x7F]) + Data(repeating: 0xFF, count: 31),
            Data([0x80]) + Data(repeating: 0x00, count: 31),
        ]
        // 200 ids alike in their first eight bytes: only the bytes after decide.
        for i in 0..<200 {
            ordered.append(shared + Data([UInt8(i / 16), UInt8(i % 16)]) + Data(repeating: UInt8(255 - i), count: 22))
        }
        ordered.append(shared + Data(repeating: 0xFF, count: 24))
        ordered.append(Data(repeating: 0xFF, count: 32))
        // The fixture is in byte order, by the plain comparison.
        #expect(ordered == ordered.sorted { $0.lexicographicallyPrecedes($1) })
        #expect(Set(ordered).count == ordered.count)

        func ids(_ field: String, in blob: Data) throws -> [Data] {
            guard case let .map(pairs)? = MsgPack.decodeValue(blob),
                  case let .array(items)? = pairs.first(where: { $0.key == field })?.value
            else { throw CancellationError() }
            return try items.map {
                guard case let .bin(id) = $0 else { throw CancellationError() }
                return id
            }
        }
        var peer = PNPeerTable.Peer(destinationHash: Data(repeating: 9, count: 16))
        peer.handled = Set(ordered)
        peer.unhandled = Set(ordered.reversed().dropFirst(3))
        let blob = PNPeerCodec.encode(peer)
        let handled = try ids("handled", in: blob), unhandled = try ids("unhandled", in: blob)
        #expect(handled == ordered)
        #expect(unhandled == Array(ordered.dropLast(3)))
        #expect(PNPeerCodec.decode(blob) == peer)
    }

    // MARK: Settings

    @Test func autopeerToggleSendsSetAutopeer() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db) { $0.$autopeerEnabled.withLock { $0 = true } }

        await store.send(.setAutopeer(false))
        await store.receive { if case .node(.setAutopeer(false)) = $0 { return true }; return false }
        #expect(store.state.autopeerEnabled == false)
        #expect(store.state.node.peering.config.autopeer == false)

        await store.send(.setAutopeer(true))
        await store.receive { if case .node(.setAutopeer(true)) = $0 { return true }; return false }
        #expect(store.state.node.peering.config.autopeer == true)
    }

    @Test func staticPeerEditsSendSetStaticPeers() async throws {
        let db = try AppDatabase.makeInMemory()
        let store = makeStore(db) { $0.$staticPeerHexes.withLock { $0 = [] } }
        let one = String(repeating: "ab", count: 16)
        let two = String(repeating: "cd", count: 16)

        await store.send(.addStaticPeer("  " + one.uppercased() + " "))
        await store.receive { if case let .node(.setStaticPeers(s)) = $0 { return s == [Data(hexString: one)!] }; return false }
        #expect(store.state.staticPeerHexes == [one])

        await store.send(.addStaticPeer(two))
        await store.receive { if case let .node(.setStaticPeers(s)) = $0 { return s.count == 2 }; return false }
        #expect(store.state.node.peering.config.staticPeers == [Data(hexString: one)!, Data(hexString: two)!])

        // Invalid and duplicate addresses change nothing.
        await store.send(.addStaticPeer("not hex"))
        await store.send(.addStaticPeer(String(repeating: "ab", count: 15)))
        await store.send(.addStaticPeer(one))
        #expect(store.state.staticPeerHexes == [one, two])

        await store.send(.removeStaticPeer(one))
        await store.receive { if case let .node(.setStaticPeers(s)) = $0 { return s == [Data(hexString: two)!] }; return false }
        #expect(store.state.staticPeerHexes == [two])
        #expect(store.state.node.peering.config.staticPeers == [Data(hexString: two)!])
    }

    @Test func diagnosticsShowsPeerCount() async throws {
        var state = AppFeature.State(identity: Identity())
        state.pnPeerCount = 4
        let layer = DiagnosticsSnapshot.identityLayer(state)
        #expect(layer.rows.contains { $0.label == "pn peers" && $0.value == "4" })
    }
}
