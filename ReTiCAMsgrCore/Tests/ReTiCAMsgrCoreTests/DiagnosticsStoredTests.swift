import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

// Stage 3 of human-scale state: the Diagnostics screen reads its counts and rows from the
// database, shows them beside the state's own counts, refreshes every 2 s while open, and the
// share/copy text pages through every stored row.

private let storedNow = Date(timeIntervalSince1970: 1_800_000_000)
private let storedKey = Identity().publicKey.hexString

/// Sixteen bytes as hex, the address number `n`.
private func hex(_ n: Int) -> String { String(format: "%032x", n) }

private func learnedRow(_ n: Int, on interface: String = "i1") -> LearnedDestinationRow {
    LearnedDestinationRow(destinationHashHex: hex(n), publicKeyHex: storedKey, appDataHex: nil, ratchetHex: nil,
                          interfaceId: interface, hops: 2, nextHopHex: nil, announceEmitted: 1,
                          learnedAt: storedNow)
}

private func knownRow(_ n: Int) -> KnownDestinationRow {
    KnownDestinationRow(destinationHashHex: hex(n), publicKeyHex: storedKey, appDataHex: nil, lastHeard: storedNow,
                        linkCost: nil, stampValue: nil, ratchetHex: nil, ratchetReceived: nil)
}

private func peerRow(_ n: Int) -> LearnedPeerRow {
    LearnedPeerRow(destinationHashHex: hex(n), displayName: "Peer\(n)", stampCost: nil,
                   supportsCompression: true, learnedAt: storedNow)
}

private func insert(learned: [LearnedDestinationRow] = [], known: [KnownDestinationRow] = [],
                    peers: [LearnedPeerRow] = [], into database: any DatabaseWriter) async throws {
    try await database.write { db in
        try LearnedDestinationRow.insert { learned }.execute(db)
        try KnownDestinationRow.insert { known }.execute(db)
        try LearnedPeerRow.insert { peers }.execute(db)
    }
}

private func readStored(_ database: any DatabaseWriter, rowLimit: Int = 50) async throws -> DiagnosticsStored {
    try await database.read { try DiagnosticsStored.read($0, rowLimit: rowLimit) }
}

// MARK: - The read

@Test func diagnosticsStoredCountsEveryTable() async throws {
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: (1...7).map { learnedRow($0) }, known: (1...9).map { knownRow($0) },
                     peers: (1...5).map { peerRow($0) }, into: database)
    let s = try await readStored(database)
    #expect(s.learnedCount == 7 && s.knownCount == 9 && s.peerCount == 5)
}

@Test func diagnosticsStoredListsTheFirstRowsByKey() async throws {
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: [5, 2, 7, 1, 9, 3].map { learnedRow($0) },
                     peers: [8, 4, 6, 2, 1].map { peerRow($0) }, into: database)
    let s = try await readStored(database, rowLimit: 3)
    #expect(s.paths.map(\.hash.hexString) == [hex(1), hex(2), hex(3)])
    #expect(s.peers.map(\.hash.hexString) == [hex(1), hex(2), hex(4)])
}

@Test func diagnosticsStoredCountsPeersWithoutAPath() async throws {
    let database = try AppDatabase.makeInMemory()
    // Peers 1...5; peers 1, 2 and 3 have a learned row, 4 and 5 do not.
    try await insert(learned: (1...3).map { learnedRow($0) }, peers: (1...5).map { peerRow($0) }, into: database)
    let s = try await readStored(database)
    #expect(s.pathlessPeerCount == 2)
    #expect(s.peers.count == 5)
    #expect(s.peers.filter { $0.learned == nil }.map(\.hash.hexString) == [hex(4), hex(5)])
    #expect(s.peers.filter { $0.learned != nil }.count == 3)
}

@Test func diagnosticsStoredGroupsPathsByInterface() async throws {
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: (1...4).map { learnedRow($0, on: "i1") } + (5...7).map { learnedRow($0, on: "i2") },
                     into: database)
    let s = try await readStored(database)
    #expect(s.pathsByInterface == ["i1": 4, "i2": 3])
}

// MARK: - The snapshot

@MainActor @Test func diagnosticsStoredTheSnapshotShowsInMemoryAndStoredCounts() async throws {
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: (1...7).map { learnedRow($0) }, into: database)
    let stored = try await readStored(database, rowLimit: 3)

    var state = AppFeature.State(identity: Identity())
    for n in 101...102 {
        state.node.client.endpoint.transport.learned[Data(repeating: UInt8(n), count: 16)] = LearnedDestination(
            identity: Identity(), appData: nil, ratchet: nil,
            interfaceID: InterfaceID("i1"), hops: 1, nextHop: nil, announceEmitted: 0)
    }
    let snapshot = DiagnosticsSnapshot(from: state, stored: stored, at: storedNow, tableRowLimit: 3)
    // The text pads labels into a column: compare with the runs of spaces collapsed.
    let text = snapshot.text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    #expect(text.contains("in memory 2"))
    #expect(text.contains("stored 7"))
    #expect(text.contains("(4 more)"))
    // The rows are the stored ones, lowest first.
    #expect(snapshot.text.contains(hex(1)) && snapshot.text.contains(hex(3)))
    #expect(!snapshot.text.contains(hex(4)))
}

// MARK: - The export

@Test func diagnosticsStoredTheExportPagesThroughEveryRow() async throws {
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: (1...1_201).map { learnedRow($0) }, into: database)
    let text = try await DiagnosticsStored.exportText(database)
    // One line per row, the address first: count the addresses over the lines in one pass.
    var seen: [String: Int] = [:]
    for line in text.split(separator: "\n") {
        let first = line.split(separator: " ").first.map(String.init) ?? ""
        if first.count == 32 { seen[first, default: 0] += 1 }
    }
    #expect(seen.count == 1_201)
    #expect(seen.values.allSatisfy { $0 == 1 })
    #expect(Set(seen.keys) == Set((1...1_201).map { hex($0) }))
}

/// The Share and Copy buttons send `.diagnosticsExportRequested` to the app's store, which builds the
/// text from its own database: here a plain `Store` (as the app builds one) whose database holds a
/// row of each table, every one of which reaches the text.
@MainActor @Test func diagnosticsStoredTheExportReadsTheAppDatabase() async throws {
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: [learnedRow(1)], known: [knownRow(2)], peers: [peerRow(3)], into: database)
    let store = Store(initialState: AppFeature.State(identity: Identity())) {
        AppFeature()
    } withDependencies: {
        $0.defaultDatabase = database
        $0.date = .constant(storedNow)
    }
    let text = await withCheckedContinuation { continuation in
        store.send(.diagnosticsExportRequested(DiagnosticsExportReply { continuation.resume(returning: $0) }))
    }
    #expect(!text.contains("could not be read"))
    #expect(text.contains("STORED PATHS\n  \(hex(1))"))
    #expect(text.contains("STORED KNOWN DESTINATIONS\n  \(hex(2))"))
    #expect(text.contains("STORED PEERS\n  \(hex(3)) Peer3"))
}

// MARK: - The refresh

@MainActor
private func screenStore(_ database: any DatabaseWriter, clock: TestClock<Duration>) -> TestStoreOf<AppFeature> {
    TestStore(initialState: AppFeature.State(identity: Identity())) {
        AppFeature()
    } withDependencies: {
        $0.defaultDatabase = database
        $0.continuousClock = clock
    }
}

@MainActor @Test func diagnosticsStoredTheScreenRefreshesEveryTwoSeconds() async throws {
    let clock = TestClock()
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: [learnedRow(1)], into: database)
    let store = screenStore(database, clock: clock)
    await store.send(.diagnosticsOpened) { $0.diagnosticsOpen = true }
    await store.receive(\.diagnosticsStoredLoaded) { $0.diagnosticsStored = try! readStoredSync(database) }
    #expect(store.state.diagnosticsStored?.learnedCount == 1)

    try await insert(learned: [learnedRow(2)], into: database)
    await clock.advance(by: .seconds(2))
    await store.receive(\.diagnosticsStoredLoaded) { $0.diagnosticsStored = try! readStoredSync(database) }
    #expect(store.state.diagnosticsStored?.learnedCount == 2)

    await store.send(.diagnosticsClosed) {
        $0.diagnosticsOpen = false
        $0.diagnosticsStored = nil
    }
    await store.finish()
}

@MainActor @Test func diagnosticsStoredClosingStopsTheRefresh() async throws {
    let clock = TestClock()
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: [learnedRow(1)], into: database)
    let store = screenStore(database, clock: clock)
    await store.send(.diagnosticsOpened) { $0.diagnosticsOpen = true }
    await store.receive(\.diagnosticsStoredLoaded) { $0.diagnosticsStored = try! readStoredSync(database) }
    await store.send(.diagnosticsClosed) {
        $0.diagnosticsOpen = false
        $0.diagnosticsStored = nil
    }
    // Nothing is received however long the clock runs.
    await clock.advance(by: .seconds(10))
    await store.finish()
    #expect(store.state.diagnosticsStored == nil)
}

// A cancel registers only once the effect's task has started, so a read of an open closed at once
// can outlive the close. What it sends then changes nothing.
@MainActor @Test func diagnosticsStoredALateReadAfterCloseIsIgnored() async throws {
    let clock = TestClock()
    let database = try AppDatabase.makeInMemory()
    try await insert(learned: [learnedRow(1)], into: database)
    let store = screenStore(database, clock: clock)
    // The open's own first read may or may not land before the close: only the late one is under test.
    store.exhaustivity = .off
    await store.send(.diagnosticsOpened)
    await store.send(.diagnosticsClosed)
    await store.send(.diagnosticsStoredLoaded(try await readStored(database)))
    #expect(store.state.diagnosticsStored == nil)
    #expect(!store.state.diagnosticsOpen)
}

/// The read the refresh makes, for the expected state in a test store's closure.
private func readStoredSync(_ database: any DatabaseWriter) throws -> DiagnosticsStored {
    try database.read { try DiagnosticsStored.read($0, rowLimit: DiagnosticsSnapshot.screenTableRowLimit) }
}
