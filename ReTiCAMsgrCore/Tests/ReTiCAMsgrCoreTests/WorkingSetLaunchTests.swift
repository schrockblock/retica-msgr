import Testing
import Foundation
import ComposableArchitecture
import Sharing
import SQLiteData
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
@testable import ReTiCAMsgrCore

// Stage 3 (working set), Task 10: the app opts into normal mode at launch. Launch loads only the
// working set's rows (the peers of interest), all before the node starts, and restores no
// network-sized table. The propagation store is read only for node mode. Relay and node mode load
// the full tables first, and turning the last of them off goes back to the working set.

private let wsT0 = Date(timeIntervalSince1970: 1_700_000_000)
private let wsHub = DefaultNode.entry.interfaceID
/// The stamp cost every seeded contact advertised: low, so a stamp is found in milliseconds.
private let wsContactCost = 8.0

private func wsAddress(_ identity: Identity) -> Data {
    LXMessage.deliveryHash(identityHash: identity.hash)
}

private func wsRandomHash() -> Data {
    Data((0..<16).map { _ in UInt8.random(in: 0...255) })
}

/// A contact's ratchet public key, the same for every seeded contact (only its presence matters).
private let wsRatchet = Identity.ratchetPublicKey(privateKey: Data(repeating: 0x42, count: 32))!

/// Holds every caller of `wait()` until `open()`.
actor WSGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }
}

/// `base` with its keyed load and/or its page load held until the gate opens.
private func wsGated(_ base: DestinationStore, load: WSGate? = nil, loadPage: WSGate? = nil) -> DestinationStore {
    var store = base
    if let load {
        let inner = base.load
        store.load = { hashes in
            await load.wait()
            return await inner(hashes)
        }
    }
    if let loadPage {
        let inner = base.loadPage
        store.loadPage = { after, limit in
            await loadPage.wait()
            return await inner(after, limit)
        }
    }
    return store
}

/// The stored rows of one destination: a learned path on the hub, a known row and a peer row.
private func wsRows(hash: Data, identity: Identity, name: String?, stampCost: Double?,
                    ratchet: Data?) -> (LearnedDestinationRow, KnownDestinationRow, LearnedPeerRow) {
    let learned = LearnedDestinationRow(hash: hash, destination: LearnedDestination(
        identity: identity, appData: nil, interfaceID: wsHub, hops: 1, nextHop: nil,
        announceEmitted: 1_700_000_000, learnedAt: wsT0))!
    let known = KnownDestinationRow(hash: hash, destination: KnownDestination(
        identity: identity, appData: nil, lastHeard: wsT0, ratchet: ratchet,
        ratchetReceived: ratchet == nil ? nil : wsT0))!
    let peer = LearnedPeerRow(destinationHashHex: hash.hexString, displayName: name, stampCost: stampCost,
                              supportsCompression: false, learnedAt: wsT0)
    return (learned, known, peer)
}

private func wsInsert(_ rows: [(LearnedDestinationRow, KnownDestinationRow, LearnedPeerRow)],
                      _ db: any DatabaseWriter) async throws {
    try await db.write { db in
        for (learned, known, peer) in rows {
            try LearnedDestinationRow.insert { learned }.execute(db)
            try KnownDestinationRow.insert { known }.execute(db)
            try LearnedPeerRow.insert { peer }.execute(db)
        }
    }
}

/// A learned, known and peer row for each contact and each stranger, and a message row for each
/// contact (which makes them peers of interest). Contacts carry a name, `wsContactCost` and a
/// ratchet. The strangers share one identity under random hashes: only their number matters.
/// Returns the strangers' hashes.
@discardableResult
func seedDestinations(_ db: any DatabaseWriter, contacts: [Identity], strangers: Int) async throws -> [Data] {
    var rows: [(LearnedDestinationRow, KnownDestinationRow, LearnedPeerRow)] = []
    for (index, contact) in contacts.enumerated() {
        rows.append(wsRows(hash: wsAddress(contact), identity: contact, name: "Contact \(index)",
                           stampCost: wsContactCost, ratchet: wsRatchet))
    }
    let shared = Identity()
    var strangerHashes: [Data] = []
    for _ in 0..<strangers {
        let hash = wsRandomHash()
        strangerHashes.append(hash)
        rows.append(wsRows(hash: hash, identity: shared, name: nil, stampCost: nil, ratchet: nil))
    }
    try await wsInsert(rows, db)
    let messages = contacts.map { contact in
        Message(id: UUID(), peerHex: wsAddress(contact).hexString, isOutgoing: false, body: "hi",
                timestamp: wsT0, status: MessageStatus.received, validated: true, messageHash: "")
    }
    try await db.write { db in
        for message in messages { try Message.insert { message }.execute(db) }
    }
    return strangerHashes
}

/// The rows of one real stranger (no message row: not a peer of interest).
private func wsSeedStranger(_ db: any DatabaseWriter, _ stranger: Identity, name: String) async throws {
    try await wsInsert([wsRows(hash: wsAddress(stranger), identity: stranger, name: name, stampCost: nil,
                               ratchet: nil)], db)
}

@MainActor
private func makeWSStore(_ db: any DatabaseWriter, identity: Identity = Identity(),
                         destinations: DestinationStore,
                         configure: (inout AppFeature.State) -> Void = { _ in }) -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    // Settings written by a test stay in this test's own stores.
    let appStorage = UserDefaults(suiteName: "workingSetLaunchTests-\(UUID().uuidString)")!
    var initial = withDependencies {
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
    } operation: {
        memory.state { AppFeature.State(identity: identity) }
    }
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.node.client.deliveryDestinationHash = wsAddress(identity)
    configure(&initial)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
        $0.defaultDatabase = db
        $0.destinationStore = destinations
        $0.attachmentStore = AttachmentStore(baseDirectory: FileManager.default.temporaryDirectory
            .appending(path: "workingSetLaunchTests-\(UUID().uuidString)"))
        $0.date = .constant(wsT0)
        $0.transportDate = .constant(wsT0)
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in }, close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in }, openChannel: { _ in },
                                 send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
        $0.badge = .ignored
    }
    store.exhaustivity = .off
    return store
}

/// Lets the effects in flight reach the store, then drops what they sent.
@MainActor
private func wsSettle(_ store: TestStoreOf<AppFeature>) async {
    try? await Task.sleep(for: .milliseconds(150))
    await store.skipReceivedActions(strict: false)
}

/// Launches and waits for the node's start, which follows the working set's load.
@MainActor
private func wsLaunch(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.onLaunch)
    await wsReceiveStart(store)
    await wsSettle(store)
}

@MainActor
private func wsReceiveStart(_ store: TestStoreOf<AppFeature>) async {
    await store.receive({ if case .node(.client(.endpoint(.start))) = $0 { return true }; return false },
                        timeout: .seconds(10))
}

@MainActor
private func wsReceiveFullTables(_ store: TestStoreOf<AppFeature>) async {
    await store.receive({
        if case .node(.client(.endpoint(.transport(.delegate(.fullTableLoaded))))) = $0 { return true }
        return false
    }, timeout: .seconds(20))
}

@MainActor
private func wsConnect(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(wsHub, .tcp))))))
    await wsSettle(store)
}

/// Polls `check` for up to five seconds.
@MainActor
private func wsEventually(_ check: @MainActor () async throws -> Bool) async rethrows -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while ContinuousClock.now < deadline {
        if try await check() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return try await check()
}

private func wsPeerRow(_ byte: UInt8) -> PNPeerTable.Peer {
    PNPeerTable.Peer(destinationHash: Data(repeating: byte, count: 16), alive: true)
}

private func wsSeedPropagationPeer(_ db: any DatabaseWriter) async throws {
    try await db.write { db in
        for row in PNPeerRow.rows(for: [wsPeerRow(0x01)]) { try PNPeerRow.insert { row }.execute(db) }
    }
}

// MARK: - Launch

@MainActor @Test func wsLaunchOnlyTheWorkingSetEntersState() async throws {
    let db = try AppDatabase.makeInMemory()
    let contacts = [Identity(), Identity(), Identity()]
    try await seedDestinations(db, contacts: contacts, strangers: 500)
    let store = makeWSStore(db, destinations: DestinationStore.database(db, clock: TestClock()))
    await wsLaunch(store)
    let transport = store.state.node.client.endpoint.transport
    #expect(transport.tableMode == .workingSet)
    #expect(Set(transport.learned.keys) == Set(contacts.map(wsAddress)))
    #expect(transport.knownDestinations.count == 3)
    #expect(store.state.node.client.learnedPeers.count == 3)
}

/// The contacts' rows land before `.endpoint(.start)`: a resend at the first connect never meets a
/// contact whose rows are still loading.
@MainActor @Test func wsLaunchContactsRowsAreInPlaceBeforeTheNodeStarts() async throws {
    let db = try AppDatabase.makeInMemory()
    let contacts = [Identity(), Identity(), Identity()]
    try await seedDestinations(db, contacts: contacts, strangers: 20)
    let store = makeWSStore(db, destinations: DestinationStore.database(db, clock: TestClock()))
    await store.send(.onLaunch)
    // In order: a start received before the load would be skipped here and never matched below.
    await store.receive({
        if case let .node(.client(.endpoint(.transport(.destinationsLoaded(requested, _))))) = $0 {
            return requested.isSuperset(of: contacts.map(wsAddress))
        }
        return false
    }, timeout: .seconds(10))
    #expect(Set(store.state.node.client.endpoint.transport.learned.keys).isSuperset(of: contacts.map(wsAddress)))
    await wsReceiveStart(store)
    await wsSettle(store)
}

/// A send straight after launch: the contact's path is there (no path request), its ratchet is
/// recalled, and the message is stamped at the cost the contact last advertised.
@MainActor @Test func wsLaunchAContactsRatchetAndStampCostAreReadyForTheFirstSend() async throws {
    let db = try AppDatabase.makeInMemory()
    let contact = Identity()
    let hash = wsAddress(contact)
    try await seedDestinations(db, contacts: [contact], strangers: 20)
    let store = makeWSStore(db, destinations: DestinationStore.database(db, clock: TestClock())) { s in
        s.openPeerHex = hash.hexString
        s.draft = "hi"
    }
    // The stamp is this test's subject, so the search is the real one (ReTiCA's test default
    // reports an issue instead of searching).
    store.dependencies.lxmfStampGenerator = .liveValue
    await wsLaunch(store)
    #expect(store.state.node.client.endpoint.transport.recallRatchet(destinationHash: hash, now: wsT0) == wsRatchet)
    await wsConnect(store)
    await store.send(.sendTapped)
    var payload: Data?
    // The stamp is a real proof-of-work search (cost 8): milliseconds, but allowed time on a loaded machine.
    await store.receive({ action in
        if case let .node(.client(.router(.delegate(.sendOpportunistic(dest, sent, _))))) = action, dest == hash {
            payload = sent
            return true
        }
        return false
    }, timeout: .seconds(30))
    #expect(store.state.node.client.endpoint.transport.pathRequests[hash] == nil)
    await wsSettle(store)
    let sent = try #require(payload.flatMap { LXMessage.fromOpportunistic(destinationHash: hash, payload: $0) })
    #expect(sent.validateStamp(targetCost: wsContactCost))
}

@MainActor @Test func wsLaunchAnUnverifiedMessageIsRecheckedFromTheLoadedRows() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let contact = Identity()
    try await seedDestinations(db, contacts: [contact], strangers: 20)
    let wire = LXMessage.unpack(LXMessage.create(source: contact, destinationHash: wsAddress(me), timestamp: 1_699_999_999,
                                                 title: Data(), content: Data("hi".utf8), fields: []).packed)!
    let row = Message(id: UUID(), peerHex: wsAddress(contact).hexString, isOutgoing: false, body: "hi",
                      timestamp: wsT0, status: MessageStatus.received, validated: false, messageHash: "")
    try await db.write { d in
        try Message.insert { row }.execute(d)
        try UnverifiedPacket.insert { UnverifiedPacket(messageId: row.id, bytes: wire.packed) }.execute(d)
    }
    let store = makeWSStore(db, identity: me, destinations: DestinationStore.database(db, clock: TestClock()))
    await wsLaunch(store)
    let validated = try await wsEventually {
        try await db.read { try Message.where { $0.id.eq(row.id) }.fetchOne($0)?.validated } ?? false
    }
    #expect(validated)
}

/// Normal mode: a stranger's announce is written to the store and leaves state alone.
@MainActor @Test func wsLaunchAStrangersAnnounceIsStoredAndStaysOutOfState() async throws {
    let db = try AppDatabase.makeInMemory()
    let contacts = [Identity(), Identity(), Identity()]
    try await seedDestinations(db, contacts: contacts, strangers: 20)
    let destinations = DestinationStore.database(db, clock: TestClock())
    let store = makeWSStore(db, destinations: destinations)
    await wsLaunch(store)
    let stranger = Identity()
    await store.send(.node(.client(.endpoint(.transport(.received(wsHub, destinationTestAnnounce(of: stranger)))))))
    let stored = try await wsEventually {
        await destinations.flush()
        return try await savedDestinations(db).learned.contains(wsAddress(stranger).hexString)
    }
    #expect(stored)
    #expect(store.state.node.client.endpoint.transport.learned.count == 3)
    await wsSettle(store)
}

/// A stored stranger's first message waits for their rows, so it is verified on arrival and keeps
/// the fields only a verified sender may carry: their name and the disappearing timer.
@MainActor @Test func wsLaunchAFirstMessageFromAStoredStrangerArrivesVerifiedWithItsName() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let stranger = Identity()
    try await seedDestinations(db, contacts: [Identity()], strangers: 20)
    try await wsSeedStranger(db, stranger, name: "Stored")
    let store = makeWSStore(db, identity: me, destinations: DestinationStore.database(db, clock: TestClock()))
    await wsLaunch(store)
    let message = LXMessage.create(source: stranger, destinationHash: wsAddress(me), timestamp: 1_699_999_999,
                                   title: Data(), content: Data("hello".utf8),
                                   fields: NameWire.encode("Stranger") + ExpiryWire.encode(seconds: 600))
    await store.send(.node(.client(.router(.received(method: .opportunistic, destinationHash: wsAddress(me),
                                                     data: message.opportunisticPayload)))))
    let strangerHex = wsAddress(stranger).hexString
    let arrived = try await wsEventually {
        try await db.read { try Message.where { $0.peerHex.eq(strangerHex) }.fetchOne($0) } != nil
    }
    try #require(arrived)
    await wsSettle(store)
    let row = try #require(try await db.read { try Message.where { $0.peerHex.eq(strangerHex) }.fetchOne($0) })
    #expect(row.validated)
    // The sender's timer, adopted for the conversation (only a verified sender's is).
    #expect(try await db.read { try ConversationSetting.expiry(for: strangerHex, $0) } == 600)
    #expect(try await db.read { try PeerProfile.fetch(strangerHex, $0) }?.name == "Stranger")
}

@MainActor @Test func wsLaunchAGroupInviteFromAStoredStrangerIsApplied() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let stranger = Identity()
    try await seedDestinations(db, contacts: [Identity()], strangers: 20)
    try await wsSeedStranger(db, stranger, name: "Creator")
    let store = makeWSStore(db, identity: me, destinations: DestinationStore.database(db, clock: TestClock()))
    await wsLaunch(store)
    let groupId = wsRandomHash()
    let fields = GroupWire.encodeRoster(groupId: groupId, name: "Climbing",
                                        members: [wsAddress(stranger), wsAddress(me), wsRandomHash()], revision: 1)
    let message = LXMessage.create(source: stranger, destinationHash: wsAddress(me), timestamp: 1_699_999_999,
                                   title: Data(), content: Data(), fields: fields)
    await store.send(.node(.client(.router(.received(method: .opportunistic, destinationHash: wsAddress(me),
                                                     data: message.opportunisticPayload)))))
    let created = try await wsEventually {
        try await db.read { try ChatGroup.fetch(groupId.hexString, $0) } != nil
    }
    #expect(created)
    await wsSettle(store)
}

@MainActor @Test func wsLaunchThePropagationStoreIsNotReadWithNodeModeOff() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity()], strangers: 20)
    try await wsSeedPropagationPeer(db)
    let store = makeWSStore(db, destinations: DestinationStore.database(db, clock: TestClock())) {
        $0.$nodeModeEnabled.withLock { $0 = false }
    }
    await wsLaunch(store)
    await wsSettle(store)
    #expect(!store.state.propagationStoreRead)
    #expect(store.state.node.peering.peers.isEmpty)
    #expect(store.state.pnPeerCount == 0)
}

/// A scan of a contact arriving while the launch's load is out waits for it, and the launch's load
/// answers it: no load of its own is started (the contact is already a peer of interest).
@MainActor @Test func wsLaunchAScannedKeyDuringLaunchIsAnsweredByTheLaunchLoad() async throws {
    let db = try AppDatabase.makeInMemory()
    let contact = Identity()
    let hash = wsAddress(contact)
    // A contact (a message row) whose key the store does not hold: only the scan can supply it.
    let row = Message(id: UUID(), peerHex: hash.hexString, isOutgoing: false, body: "hi", timestamp: wsT0,
                      status: MessageStatus.received, validated: true, messageHash: "")
    try await db.write { try Message.insert { row }.execute($0) }
    let gate = WSGate()
    let store = makeWSStore(db, destinations: wsGated(DestinationStore.database(db, clock: TestClock()), load: gate))
    await store.send(.onLaunch)
    await store.receive({ if case .peersOfInterestLoaded = $0 { return true }; return false }, timeout: .seconds(10))
    let scan = ScannedContact(addressHex: hash.hexString, publicKey: contact.publicKey)
    await store.send(.scannedContactKey(scan))
    #expect(store.state.scannedKeysAwaitingLoad[hash.hexString] != nil, "the scan waits for the launch's load")
    await gate.open()
    await store.receive({
        if case let .node(.client(.delegate(.destinationsLoaded(hashes)))) = $0 { return hashes.contains(hash) }
        return false
    }, timeout: .seconds(10))
    #expect(store.state.scannedKeysAwaitingLoad.isEmpty)
    // The scanned key, saved against the loaded rows (none held a key for the contact).
    await store.receive({
        if case let .node(.client(.endpoint(.transport(.rehydrateKnownDestinations(rows))))) = $0 { return rows[hash] != nil }
        return false
    }, timeout: .seconds(10))
    #expect(store.state.node.client.endpoint.recall(destinationHash: hash)?.publicKey == contact.publicKey)
    await wsReceiveStart(store)
    await wsSettle(store)
}

// MARK: - Relay and node mode

@MainActor @Test func wsLaunchWithRelayOnTheFullTablesLoadBeforeRelayStarts() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity(), Identity(), Identity()], strangers: 500)
    let pages = WSGate()
    let store = makeWSStore(db, destinations: wsGated(DestinationStore.database(db, clock: TestClock()),
                                                      loadPage: pages)) {
        $0.$relayEnabled.withLock { $0 = true }
    }
    await wsLaunch(store)
    await wsConnect(store)
    #expect(store.state.awaitingFullTables)
    #expect(store.state.node.client.endpoint.transport.transportIdentity == nil)
    await pages.open()
    await wsReceiveFullTables(store)
    await wsSettle(store)
    #expect(store.state.node.client.endpoint.transport.learned.count == 503)
    #expect(store.state.node.client.endpoint.transport.transportIdentity != nil)
}

@MainActor @Test func wsLaunchWithNodeModeOnThePropagationStoreIsReadAfterTheFullTables() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity(), Identity(), Identity()], strangers: 500)
    try await wsSeedPropagationPeer(db)
    let pages = WSGate()
    let store = makeWSStore(db, destinations: wsGated(DestinationStore.database(db, clock: TestClock()),
                                                      loadPage: pages)) {
        $0.$nodeModeEnabled.withLock { $0 = true }
    }
    await wsLaunch(store)
    await wsConnect(store)
    #expect(!store.state.propagationStoreRead)
    #expect(store.state.node.peering.peers.isEmpty)
    #expect(!store.state.node.nodeModeEnabled)
    await pages.open()
    await wsReceiveFullTables(store)
    #expect(store.state.node.client.endpoint.transport.learned.count == 503)
    await store.receive({ if case .rehydratePropagationStore = $0 { return true }; return false }, timeout: .seconds(10))
    await store.receive({ if case .node(.setNodeMode(true)) = $0 { return true }; return false }, timeout: .seconds(10))
    await wsSettle(store)
    #expect(store.state.propagationStoreRead)
    #expect(store.state.pnPeerCount == 1)
}

@MainActor @Test func wsLaunchTurningRelayOnLoadsTheFullTablesFirst() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity(), Identity(), Identity()], strangers: 500)
    let pages = WSGate()
    let store = makeWSStore(db, destinations: wsGated(DestinationStore.database(db, clock: TestClock()),
                                                      loadPage: pages))
    await wsLaunch(store)
    await wsConnect(store)
    await store.send(.setRelayMode(true))
    await wsSettle(store)
    #expect(store.state.relayEnabled)
    #expect(store.state.awaitingFullTables)
    #expect(store.state.node.client.endpoint.transport.transportIdentity == nil)
    await pages.open()
    await wsReceiveFullTables(store)
    await wsSettle(store)
    #expect(store.state.node.client.endpoint.transport.learned.count == 503)
    #expect(store.state.node.client.endpoint.transport.transportIdentity != nil)
}

/// On, off, on: the propagation store is read once. The second read would fail (its table is
/// dropped after the first), so a second read shows as `peerReadFailed`.
@MainActor @Test func wsLaunchTurningNodeModeOnReadsThePropagationStoreOnce() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity()], strangers: 20)
    let store = makeWSStore(db, destinations: DestinationStore.database(db, clock: TestClock()))
    await wsLaunch(store)
    await wsConnect(store)
    await store.send(.setNodeMode(true))
    await wsReceiveFullTables(store)
    await store.receive({ if case .rehydratePropagationStore = $0 { return true }; return false }, timeout: .seconds(10))
    await store.receive({ if case .node(.setNodeMode(true)) = $0 { return true }; return false }, timeout: .seconds(10))
    await wsSettle(store)
    try await db.write { try $0.execute(sql: "DROP TABLE propagationEntryRows") }
    await store.send(.setNodeMode(false))
    await wsSettle(store)
    await store.send(.setNodeMode(true))
    await wsReceiveFullTables(store)
    await store.receive({ if case .node(.setNodeMode(true)) = $0 { return true }; return false }, timeout: .seconds(10))
    await wsSettle(store)
    #expect(store.state.node.nodeModeEnabled)
    #expect(!store.state.peerReadFailed)
}

/// Relay on at launch and turned off while the launch's reads still run: the launch's
/// `.setTableMode(.full)`, built before the switch-off and sent after the node starts, still loads
/// the full tables. When they are in, with no mode on, the app goes back to normal mode.
@MainActor @Test func wsLaunchTurningRelayOffDuringTheLaunchLoadEndsInNormalMode() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity(), Identity(), Identity()], strangers: 500)
    let load = WSGate()
    let store = makeWSStore(db, destinations: wsGated(DestinationStore.database(db, clock: TestClock()),
                                                      load: load)) {
        $0.$relayEnabled.withLock { $0 = true }
    }
    await store.send(.onLaunch)
    #expect(store.state.awaitingFullTables)
    // The launch's keyed load is held, so its start and full-table request are not out yet.
    await store.receive({ if case .peersOfInterestLoaded = $0 { return true }; return false }, timeout: .seconds(10))
    await store.send(.setRelayMode(false))
    #expect(!store.state.awaitingFullTables)
    await load.open()
    await wsReceiveStart(store)
    await wsReceiveFullTables(store)
    await wsSettle(store)
    #expect(store.state.node.client.endpoint.transport.tableMode == .workingSet)
    #expect(store.state.node.client.endpoint.transport.learned.count == 3)
    #expect(store.state.node.client.endpoint.transport.transportIdentity == nil)
}

@MainActor @Test func wsLaunchTurningTheLastModeOffDropsTheStrangers() async throws {
    let db = try AppDatabase.makeInMemory()
    try await seedDestinations(db, contacts: [Identity(), Identity(), Identity()], strangers: 500)
    let store = makeWSStore(db, destinations: DestinationStore.database(db, clock: TestClock()))
    await wsLaunch(store)
    await store.send(.setRelayMode(true))
    await wsReceiveFullTables(store)
    await wsSettle(store)
    #expect(store.state.node.client.endpoint.transport.learned.count == 503)
    await store.send(.setRelayMode(false))
    await wsSettle(store)
    #expect(store.state.node.client.endpoint.transport.tableMode == .workingSet)
    #expect(store.state.node.client.endpoint.transport.learned.count == 3)
}
