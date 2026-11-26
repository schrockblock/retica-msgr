import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
@testable import ReTiCAMsgrCore

// Stage 3 of human-scale state: the Announces sheet and the group member picker read a page of
// `learnedPeerRows` from the database through `AnnounceListClient`, and the open sheet refreshes it
// every 2 s. The list's own rules (order, search, limit) are pinned at the value in
// `AnnounceListTests`; these pin the read and the sheet's effect.

private let queryNow = Date(timeIntervalSince1970: 1_800_000_000)

/// Sixteen bytes as hex, the address of peer `n`: "000…0n" with `n` in the last bytes.
private func queryHex(_ n: Int) -> String { String(format: "%032x", n) }

private func storedPeer(_ hex: String, _ name: String?, heardAgo seconds: TimeInterval) -> LearnedPeerRow {
    LearnedPeerRow(destinationHashHex: hex, displayName: name, stampCost: nil, supportsCompression: true,
                   learnedAt: queryNow.addingTimeInterval(-seconds))
}

/// Upserts the rows as the destination store does.
private func store(_ rows: [LearnedPeerRow], in database: any DatabaseWriter) async throws {
    try await database.write { db in
        for row in rows {
            try LearnedPeerRow.insert { row } onConflict: { $0.destinationHashHex } doUpdate: { row, excluded in
                row.displayName = excluded.displayName
                row.learnedAt = excluded.learnedAt
            }.execute(db)
        }
    }
}

private func block(_ hex: String, in database: any DatabaseWriter) async throws {
    try await database.write { db in
        try BlockedPeer.insertIfAbsent(BlockedPeer(peerHex: hex, blockedAt: queryNow), db)
    }
}

private func hexes(_ list: AnnounceList) -> [String] { list.rows.map(\.hex) }

// MARK: - The read

@Test func announceQueryThePageListsStoredPeersNewestFirst() async throws {
    let database = try AppDatabase.makeInMemory()
    try await store([storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(3), nil, heardAgo: 30)], in: database)
    let page = await AnnounceListClient.database(database).open([:], "")
    #expect(hexes(page) == [queryHex(1), queryHex(2), queryHex(3)])
    #expect(page.rows.map(\.announcedName) == ["Alice", "Bob", nil])
    #expect(page.known == 3)
}

@Test func announceQueryBlockedPeersAreLeftOut() async throws {
    let database = try AppDatabase.makeInMemory()
    try await store([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(3), "Carol", heardAgo: 30)], in: database)
    try await block(queryHex(2), in: database)
    let page = await AnnounceListClient.database(database).open([:], "")
    #expect(hexes(page) == [queryHex(1), queryHex(3)])
    #expect(page.known == 2)
}

@Test func announceQueryOnly200AreShownAndTheRestCounted() async throws {
    let database = try AppDatabase.makeInMemory()
    try await store((0..<230).map { storedPeer(queryHex($0), "Peer \($0)", heardAgo: TimeInterval($0)) }, in: database)
    let page = await AnnounceListClient.database(database).open([:], "")
    #expect(page.rows.count == 200)
    #expect(page.known == 230)
    #expect(page.more == 30)
    // The newest 200.
    #expect(hexes(page) == (0..<200).map(queryHex))
}

@Test func announceQueryAPeerHeardLaterGoesToTheBottom() async throws {
    let database = try AppDatabase.makeInMemory()
    try await store([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20)], in: database)
    let client = AnnounceListClient.database(database)
    _ = await client.open([:], "")
    // Newer than everyone listed.
    try await store([storedPeer(queryHex(9), "Late", heardAgo: 0)], in: database)
    let page = await client.page([:], "")
    #expect(hexes(page) == [queryHex(1), queryHex(2), queryHex(9)])
}

@Test func announceQueryAnOpenListKeepsItsOrderWhenAPeerIsHeardAgain() async throws {
    let database = try AppDatabase.makeInMemory()
    try await store([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(3), "Carol", heardAgo: 30)], in: database)
    let client = AnnounceListClient.database(database)
    let opened = await client.open([:], "")
    // Carol announces again: now the newest.
    try await store([storedPeer(queryHex(3), "Carol", heardAgo: 0)], in: database)
    let page = await client.page([:], "")
    #expect(hexes(page) == hexes(opened))
    // The row still shows when the peer was last heard.
    #expect(page.rows.last?.learnedAt == queryNow)
    // A new session freezes a new order.
    await client.close()
    #expect(hexes(await client.open([:], "")) == [queryHex(3), queryHex(1), queryHex(2)])
}

@Test func announceQuerySearchMatchesContactNameAnnouncedNameAndAddress() async throws {
    let database = try AppDatabase.makeInMemory()
    let addressed = "00000000000000000000000000" + "0a0b" + "ff"
    try await store([storedPeer(queryHex(1), "alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(addressed, nil, heardAgo: 30),
                     storedPeer(queryHex(4), "50% off", heardAgo: 40),
                     storedPeer(queryHex(5), "percent", heardAgo: 50)], in: database)
    let client = AnnounceListClient.database(database)
    let names = [queryHex(2): "Robert"]
    _ = await client.open(names, "")
    func found(_ search: String) async -> [String] { hexes(await client.page(names, search)) }

    #expect(await found("ALI") == [queryHex(1)])
    #expect(await found("rob") == [queryHex(2)])
    #expect(await found("0a0b") == [addressed])
    // Not a wildcard: only the name that holds a "%".
    #expect(await found("%") == [queryHex(4)])
    #expect(await found("_").isEmpty)
}

@Test func announceQueryThePickerPageLeavesOutExistingMembers() async throws {
    let database = try AppDatabase.makeInMemory()
    try await store([storedPeer(queryHex(1), "A", heardAgo: 10),
                     storedPeer(queryHex(2), "B", heardAgo: 20),
                     storedPeer(queryHex(3), "C", heardAgo: 30)], in: database)
    let page = await AnnounceListClient.database(database).open([:], "")
    let picker = page.excluding([queryHex(2)])
    #expect(hexes(picker) == [queryHex(1), queryHex(3)])
    #expect(picker.more == page.more)
}

// MARK: - The sheet

/// A page with `n` rows, so each read the stub answers is told apart by its row count.
private func numberedPage(_ n: Int) -> AnnounceList {
    let rows = (0..<n).map { AnnounceList.Stored(hex: queryHex($0), announcedName: nil, learnedAt: queryNow) }
    return AnnounceList(from: AnnounceList.Source(rows: rows), order: AnnounceList.Order())
}

/// A client whose every read answers the next numbered page and is logged as "open:<search>" or
/// "page:<search>". `slowOpen` makes `open` take a second on `clock`.
private func stubClient(log: LockIsolated<[String]>, clock: TestClock<Duration>,
                        slowOpen: Bool = false) -> AnnounceListClient {
    let reads = LockIsolated(0)
    @Sendable func next() -> AnnounceList {
        numberedPage(reads.withValue { value -> Int in
            value += 1
            return value
        })
    }
    return AnnounceListClient(
        open: { _, search in
            if slowOpen { try? await clock.sleep(for: .seconds(1)) }
            log.withValue { $0.append("open:\(search)") }
            return next()
        },
        page: { _, search in
            log.withValue { $0.append("page:\(search)") }
            return next()
        },
        close: { log.withValue { $0.append("close") } })
}

@MainActor
private func sheetStore(_ client: AnnounceListClient, clock: TestClock<Duration>) throws -> TestStoreOf<AppFeature> {
    let database = try AppDatabase.makeInMemory()
    return TestStore(initialState: AppFeature.State(identity: Identity())) {
        AppFeature()
    } withDependencies: {
        $0.defaultDatabase = database
        $0.continuousClock = clock
        $0.announceListClient = client
    }
}

@MainActor @Test func announceQueryOpeningShowsNoEmptyStateUntilThePageArrives() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock, slowOpen: true), clock: clock)
    // Nothing changes until the read is in: the sheet shows its spinner, not "No One Yet".
    await store.send(.announcesOpened)
    #expect(store.state.announcePage == nil)
    await clock.advance(by: .seconds(1))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    await store.send(.announcesClosed) { $0.announcePage = nil }
    await store.finish()
}

@MainActor @Test func announceQueryTheSheetRefreshesEveryTwoSeconds() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock), clock: clock)
    await store.send(.announcesOpened)
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    await clock.advance(by: .seconds(2))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(2) }
    await clock.advance(by: .seconds(2))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(3) }
    #expect(log.value == ["open:", "page:", "page:"])
    await store.send(.announcesClosed) { $0.announcePage = nil }
    await store.finish()
}

@MainActor @Test func announceQueryASearchChangeRefreshesAtOnce() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock), clock: clock)
    await store.send(.announcesOpened)
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    // No time passes.
    await store.send(.announceSearchChanged("bob")) { $0.announceSearch = "bob" }
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(2) }
    #expect(log.value == ["open:", "page:bob"])
    // The refresh carries on with the new text.
    await clock.advance(by: .seconds(2))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(3) }
    #expect(log.value == ["open:", "page:bob", "page:bob"])
    await store.send(.announcesClosed) {
        $0.announcePage = nil
        $0.announceSearch = ""
    }
    await store.finish()
}

@MainActor @Test func announceQueryClosingStopsTheRefresh() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock), clock: clock)
    await store.send(.announcesOpened)
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    await store.send(.announceSearchChanged("x")) { $0.announceSearch = "x" }
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(2) }
    await store.send(.announcesClosed) {
        $0.announcePage = nil
        $0.announceSearch = ""
    }
    await clock.advance(by: .seconds(10))
    await store.finish()
    #expect(log.value == ["open:", "page:x", "close"])
    #expect(store.state.announcePage == nil)
    #expect(store.state.announceSearch == "")
}
