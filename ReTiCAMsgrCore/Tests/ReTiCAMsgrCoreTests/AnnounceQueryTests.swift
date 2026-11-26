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
private func storePeers(_ rows: [LearnedPeerRow], in database: any DatabaseWriter) async throws {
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

/// The page's addresses; none when the client answered no page.
private func hexes(_ list: AnnounceList?) -> [String] { list?.rows.map(\.hex) ?? [] }

// MARK: - The read

@Test func announceQueryThePageListsStoredPeersNewestFirst() async throws {
    let database = try AppDatabase.makeInMemory()
    try await storePeers([storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(3), nil, heardAgo: 30)], in: database)
    let page = try #require(await AnnounceListClient.database(database).open([:], ""))
    #expect(hexes(page) == [queryHex(1), queryHex(2), queryHex(3)])
    #expect(page.rows.map(\.announcedName) == ["Alice", "Bob", nil])
    #expect(page.known == 3)
}

@Test func announceQueryBlockedPeersAreLeftOut() async throws {
    let database = try AppDatabase.makeInMemory()
    try await storePeers([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(3), "Carol", heardAgo: 30)], in: database)
    try await block(queryHex(2), in: database)
    let page = try #require(await AnnounceListClient.database(database).open([:], ""))
    #expect(hexes(page) == [queryHex(1), queryHex(3)])
    #expect(page.known == 2)
}

@Test func announceQueryOnly200AreShownAndTheRestCounted() async throws {
    let database = try AppDatabase.makeInMemory()
    try await storePeers((0..<230).map { storedPeer(queryHex($0), "Peer \($0)", heardAgo: TimeInterval($0)) }, in: database)
    let page = try #require(await AnnounceListClient.database(database).open([:], ""))
    #expect(page.rows.count == 200)
    #expect(page.known == 230)
    #expect(page.more == 30)
    // The newest 200.
    #expect(hexes(page) == (0..<200).map(queryHex))
}

@Test func announceQueryAPeerHeardLaterGoesToTheBottom() async throws {
    let database = try AppDatabase.makeInMemory()
    try await storePeers([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20)], in: database)
    let client = AnnounceListClient.database(database)
    _ = await client.open([:], "")
    // Newer than everyone listed.
    try await storePeers([storedPeer(queryHex(9), "Late", heardAgo: 0)], in: database)
    let page = try #require(await client.page([:], ""))
    #expect(hexes(page) == [queryHex(1), queryHex(2), queryHex(9)])
}

@Test func announceQueryAnOpenListKeepsItsOrderWhenAPeerIsHeardAgain() async throws {
    let database = try AppDatabase.makeInMemory()
    try await storePeers([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(3), "Carol", heardAgo: 30)], in: database)
    let client = AnnounceListClient.database(database)
    let opened = try #require(await client.open([:], ""))
    // Carol announces again: now the newest.
    try await storePeers([storedPeer(queryHex(3), "Carol", heardAgo: 0)], in: database)
    let page = try #require(await client.page([:], ""))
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
    try await storePeers([storedPeer(queryHex(1), "alice", heardAgo: 10),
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
    try await storePeers([storedPeer(queryHex(1), "A", heardAgo: 10),
                     storedPeer(queryHex(2), "B", heardAgo: 20),
                     storedPeer(queryHex(3), "C", heardAgo: 30)], in: database)
    let page = try #require(await AnnounceListClient.database(database).open([:], ""))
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
    await store.send(.announcesOpened) { $0.announcesOpen = true }
    #expect(store.state.announcePage == nil)
    await clock.advance(by: .seconds(1))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    await store.send(.announcesClosed) {
        $0.announcesOpen = false
        $0.announcePage = nil
    }
    await store.finish()
}

@MainActor @Test func announceQueryTheSheetRefreshesEveryTwoSeconds() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock), clock: clock)
    await store.send(.announcesOpened) { $0.announcesOpen = true }
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    await clock.advance(by: .seconds(2))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(2) }
    await clock.advance(by: .seconds(2))
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(3) }
    #expect(log.value == ["open:", "page:", "page:"])
    await store.send(.announcesClosed) {
        $0.announcesOpen = false
        $0.announcePage = nil
    }
    await store.finish()
}

@MainActor @Test func announceQueryASearchChangeRefreshesAtOnce() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock), clock: clock)
    await store.send(.announcesOpened) { $0.announcesOpen = true }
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
        $0.announcesOpen = false
        $0.announcePage = nil
        $0.announceSearch = ""
    }
    await store.finish()
}

@MainActor @Test func announceQueryClosingStopsTheRefresh() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock), clock: clock)
    await store.send(.announcesOpened) { $0.announcesOpen = true }
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(1) }
    await store.send(.announceSearchChanged("x")) { $0.announceSearch = "x" }
    await store.receive(\.announcePageLoaded) { $0.announcePage = numberedPage(2) }
    await store.send(.announcesClosed) {
        $0.announcesOpen = false
        $0.announcePage = nil
        $0.announceSearch = ""
    }
    await clock.advance(by: .seconds(10))
    await store.finish()
    #expect(log.value == ["open:", "page:x", "close"])
    #expect(store.state.announcePage == nil)
    #expect(store.state.announceSearch == "")
}

// MARK: - Races

/// Waits (real time, at most 2 s) until `condition` holds; the live client reads off the main actor.
@MainActor
private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
}

// A cancel registers only once the effect's task has started, so an open closed at once can
// outlive the close. Whatever it sends then, and a search change while closed, change nothing.
@MainActor @Test func announceQueryAClosedSheetIgnoresALatePage() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try sheetStore(stubClient(log: log, clock: clock, slowOpen: true), clock: clock)
    await store.send(.announcesOpened) { $0.announcesOpen = true }
    await store.send(.announcesClosed) { $0.announcesOpen = false }
    await clock.advance(by: .seconds(10))
    // The page of an open that missed its cancel lands after the close: ignored.
    await store.send(.announcePageLoaded(numberedPage(1)))
    // A search change while closed starts no refresh and keeps no text for the next open.
    await store.send(.announceSearchChanged("late"))
    await clock.advance(by: .seconds(10))
    await store.finish()
    #expect(store.state.announcePage == nil)
    #expect(store.state.announceSearch == "")
    #expect(!log.value.contains { $0.hasPrefix("page:") }, "a refresh ran after the close: \(log.value)")
}

// A search change cancels the first read. The cancelled read must not freeze an empty order: the
// restarted read freezes the real one, and a peer heard again keeps its place.
@MainActor @Test func announceQueryASearchChangeDuringTheFirstReadStillFreezesTheOrder() async throws {
    let clock = TestClock()
    let database = try AppDatabase.makeInMemory()
    try await storePeers([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(3), "Carol", heardAgo: 30)], in: database)
    let live = AnnounceListClient.database(database)
    // `open` takes a second on the clock before it reads, so the search change lands during it.
    let client = AnnounceListClient(
        open: { names, search in
            try? await clock.sleep(for: .seconds(1))
            return await live.open(names, search)
        },
        page: live.page, close: live.close)
    let store = try sheetStore(client, clock: clock)
    store.exhaustivity = .off
    await store.send(.announcesOpened)
    // Every address holds a "0": the search keeps all three.
    await store.send(.announceSearchChanged("0"))
    await clock.advance(by: .seconds(1))
    await store.receive(\.announcePageLoaded)
    #expect(hexes(store.state.announcePage) == [queryHex(1), queryHex(2), queryHex(3)])
    // Carol announces again, now the newest: the frozen order keeps her last.
    try await storePeers([storedPeer(queryHex(3), "Carol", heardAgo: 0)], in: database)
    await clock.advance(by: .seconds(2))
    await store.receive(\.announcePageLoaded)
    #expect(hexes(store.state.announcePage) == [queryHex(1), queryHex(2), queryHex(3)])
    #expect(store.state.announcePage?.rows.last?.learnedAt == queryNow)
    await store.send(.announcesClosed)
    await store.finish()
}

// A read that fails (here the table is gone) sends no page: the sheet keeps the last one, and does
// not fall to "No One Yet".
@MainActor @Test func announceQueryAFailedReadKeepsTheLastPage() async throws {
    let clock = TestClock()
    let database = try AppDatabase.makeInMemory()
    try await storePeers([storedPeer(queryHex(1), "Alice", heardAgo: 10),
                     storedPeer(queryHex(2), "Bob", heardAgo: 20),
                     storedPeer(queryHex(3), "Carol", heardAgo: 30)], in: database)
    let expected = try #require(await AnnounceListClient.database(database).open([:], ""))
    let live = AnnounceListClient.database(database)
    let pageReads = LockIsolated(0)
    let client = AnnounceListClient(
        open: live.open,
        page: { names, search in
            let page = await live.page(names, search)
            pageReads.withValue { $0 += 1 }
            return page
        },
        close: live.close)
    let store = try sheetStore(client, clock: clock)
    await store.send(.announcesOpened) { $0.announcesOpen = true }
    await store.receive(\.announcePageLoaded) { $0.announcePage = expected }

    try await database.write { try $0.execute(sql: "DROP TABLE learnedPeerRows") }
    await clock.advance(by: .seconds(2))
    try await eventually { pageReads.value == 1 }
    #expect(pageReads.value == 1, "the refresh never read")
    // Time for a page the failed read might have sent to reach the store: none must.
    try await Task.sleep(for: .milliseconds(200))
    #expect(store.state.announcePage == expected)
    #expect(store.state.announcePage?.known == 3)
    await store.send(.announcesClosed) {
        $0.announcesOpen = false
        $0.announcePage = nil
    }
    await store.finish()
}
