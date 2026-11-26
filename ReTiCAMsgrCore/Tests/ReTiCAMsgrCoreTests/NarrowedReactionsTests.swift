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
import struct ReTiCAMsgrCore.Attachment
@testable import ReTiCAMsgrCore

// Stage 3 (working set), Task 8: the app's peers of interest. Every peer the database ties us to,
// plus the service addresses, is read at launch and added to the library's working set; announces
// do conversation work only for those peers; and when a peer's rows load, the app marks them
// reachable, releases their waiting group copies and re-checks their unverified messages.

private let narrowedT0 = Date(timeIntervalSince1970: 1_700_000_000)
private let narrowedHub = DefaultNode.entry.interfaceID

private func narrowedHex(_ byte: UInt8) -> String {
    Data(repeating: byte, count: 16).hexString
}

private func narrowedRandomHash() -> Data {
    Data((0..<16).map { _ in UInt8.random(in: 0...255) })
}

private func narrowedAddress(_ identity: Identity) -> Data {
    LXMessage.deliveryHash(identityHash: identity.hash)
}

private func narrowedLearned(_ identity: Identity, on interface: InterfaceID = narrowedHub) -> LearnedDestination {
    LearnedDestination(identity: identity, appData: nil, interfaceID: interface, hops: 1, nextHop: nil,
                       announceEmitted: 1_700_000_000, learnedAt: narrowedT0)
}

private func narrowedKnown(_ identity: Identity) -> KnownDestination {
    KnownDestination(identity: identity, appData: nil, lastHeard: narrowedT0)
}

/// A message as it comes off the wire, so `packed` returns the received bytes.
private func narrowedWire(from sender: Identity, to me: Identity) -> LXMessage {
    let built = LXMessage.create(source: sender, destinationHash: narrowedAddress(me),
                                 timestamp: 1_699_999_999, title: Data(), content: Data("hi".utf8), fields: [])
    return LXMessage.unpack(built.packed)!
}

private func narrowedMessage(_ peerHex: String, validated: Bool = true) -> Message {
    Message(id: UUID(), peerHex: peerHex, isOutgoing: false, body: "hi", timestamp: narrowedT0,
            status: MessageStatus.received, validated: validated, messageHash: "")
}

/// Stores an unverified row from `sender` to `me`, with its packed bytes for the re-check.
private func narrowedStoreUnverified(_ db: any DatabaseWriter, from sender: Identity, to me: Identity) async throws -> UUID {
    let row = narrowedMessage(narrowedAddress(sender).hexString, validated: false)
    let bytes = narrowedWire(from: sender, to: me).packed
    try await db.write { d in
        try Message.insert { row }.execute(d)
        try UnverifiedPacket.insert { UnverifiedPacket(messageId: row.id, bytes: bytes) }.execute(d)
    }
    return row.id
}

private func narrowedValidated(_ db: any DatabaseWriter, _ id: UUID) async throws -> Bool {
    try await db.read { try Message.where { $0.id.eq(id) }.fetchOne($0)?.validated } ?? false
}

/// Polls until the row `id` is validated, up to five seconds.
private func narrowedAwaitValidated(_ db: any DatabaseWriter, _ id: UUID) async throws -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while ContinuousClock.now < deadline {
        if try await narrowedValidated(db, id) { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return try await narrowedValidated(db, id)
}

@MainActor
private func makeNarrowedStore(_ db: any DatabaseWriter, identity: Identity = Identity(),
                               configure: (inout AppFeature.State) -> Void = { _ in }) -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    // Settings written by a test stay in this test's own stores.
    let appStorage = UserDefaults(suiteName: "narrowedReactionsTests-\(UUID().uuidString)")!
    var initial = withDependencies {
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
    } operation: {
        memory.state { AppFeature.State(identity: identity) }
    }
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.node.client.deliveryDestinationHash = narrowedAddress(identity)
    configure(&initial)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
        $0.defaultDatabase = db
        $0.attachmentStore = AttachmentStore(baseDirectory: FileManager.default.temporaryDirectory
            .appending(path: "narrowedReactionsTests-\(UUID().uuidString)"))
        $0.date = .constant(narrowedT0)
        $0.transportDate = .constant(narrowedT0)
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

/// The service addresses every test below configures: a propagation node, two static peers and a
/// push node whose hub is `hub`.
private struct NarrowedServices {
    let propagation = narrowedHex(0x50)
    let statics = [narrowedHex(0x51), narrowedHex(0x52)]
    let hub = narrowedHex(0x53)

    var all: Set<String> { Set([propagation, hub] + statics) }

    func apply(_ state: inout AppFeature.State) {
        let (propagation, statics, hub) = (self.propagation, self.statics, self.hub)
        state.$usePropagationDefault.withLock { $0 = false }
        state.$propagationNodeHex.withLock { $0 = propagation }
        state.$staticPeerHexes.withLock { $0 = statics }
        state.$nodes.withLock {
            $0 = [NodeEntry(id: UUID(), name: "Hub", host: "127.0.0.1", port: 4242, enabled: true,
                            pushHubHex: hub)]
        }
    }
}

// MARK: - The set

/// One read covers every table that ties us to a peer.
@Test func narrowedTheStoredPeersCoverEverySource() async throws {
    let db = try AppDatabase.makeInMemory()
    let (a, b, c, d, e, f, g) = (narrowedHex(0xa1), narrowedHex(0xb2), narrowedHex(0xc3), narrowedHex(0xd4),
                                 narrowedHex(0xe5), narrowedHex(0xf6), narrowedHex(0x07))
    let groupHex = narrowedHex(0x99)
    let fromA = narrowedMessage(a)
    let unverifiedFromF = narrowedMessage(f, validated: false)
    try await db.write { db in
        try Message.insert { fromA }.execute(db)
        try ContactLink.insert {
            ContactLink(peerHex: b, contactIdentifier: "contact-b", cachedName: "B", source: "manual",
                        discoveredViaHex: nil, discoveredSessionId: nil, discoveredAt: nil,
                        confirmationsJSON: "[]", verified: false, promptDismissed: false, conflictedAt: nil,
                        conflictPeerHex: nil, createdAt: narrowedT0, updatedAt: narrowedT0)
        }.execute(db)
        try ChatGroup.upsert(ChatGroup(groupHex: groupHex, name: "G", creatorHex: d, revision: 1,
                                       state: GroupState.active, updatedAt: narrowedT0), db)
        try GroupMember.replace(groupHex, with: [c], db)
        try GroupDelivery.insert { GroupDelivery.waiting(messageId: fromA.id, memberHex: e) }.execute(db)
        try Message.insert { unverifiedFromF }.execute(db)
        try UnverifiedPacket.insert { UnverifiedPacket(messageId: unverifiedFromF.id, bytes: Data([1])) }.execute(db)
        try TicketRow.insert { TicketRow(destinationHashHex: g, ticket: Data([2]), expires: 1_800_000_000) }.execute(db)
    }
    #expect(try await db.read { try WorkingSetBuilder.storedPeers($0) } == [a, b, c, d, e, f, g])
}

@MainActor @Test func narrowedTheServiceAddressesAreThePropagationNodeStaticPeersAndPushHub() async throws {
    let services = NarrowedServices()
    let store = makeNarrowedStore(try AppDatabase.makeInMemory()) { services.apply(&$0) }
    #expect(WorkingSetBuilder.serviceAddresses(store.state) == services.all)
}

/// The launch reads the stored peers, adds the service addresses, keeps the union as the peers of
/// interest and puts their hashes in the transport's working set.
@MainActor @Test func narrowedTheLaunchRecordsThePeersOfInterestAndAddsThemToTheWorkingSet() async throws {
    let db = try AppDatabase.makeInMemory()
    let a = narrowedHex(0xa1)
    let fromA = narrowedMessage(a)
    try await db.write { try Message.insert { fromA }.execute($0) }
    let services = NarrowedServices()
    let store = makeNarrowedStore(db) { services.apply(&$0) }
    await store.send(.onLaunch)
    await store.receive({ if case .peersOfInterestLoaded = $0 { return true }; return false }, timeout: .seconds(5))
    // Stage 3, Task 10: the launch's own keyed load, which puts the requested hashes in the set.
    await store.receive({
        if case .node(.client(.endpoint(.transport(.destinationsLoaded)))) = $0 { return true }; return false
    }, timeout: .seconds(5))
    let expected = services.all.union([a])
    #expect(store.state.peersOfInterest == expected)
    let workingSet = store.state.node.client.endpoint.transport.workingSet
    #expect(workingSet.isSuperset(of: Set(expected.compactMap { Data(hexString: $0) })))
    await store.skipReceivedActions(strict: false)
}

// MARK: - Announces

/// A stranger's announce teaches the transport its path and nothing else: the app does no
/// conversation work (no group dispatch, no re-check) and the Send gate does not change.
@MainActor @Test func narrowedAStrangersPathDoesNoConversationWork() async throws {
    let stranger = narrowedRandomHash()
    let store = makeNarrowedStore(try AppDatabase.makeInMemory()) {
        $0.peersOfInterest = [narrowedHex(0xa1)]
    }
    store.exhaustivity = .on
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: stranger, hops: 1))))))
    // The library's own reaction to a path (its router notes it), not the app's.
    await store.receive({ if case .node(.client(.router(.learnedPath))) = $0 { return true }; return false },
                        timeout: .seconds(5)) {
        $0.node.client.router.knownPaths.insert(stranger)
    }
    #expect(store.state.reachablePeers.isEmpty)
    await store.finish()
}

@MainActor @Test func narrowedAWatchedPeersPathMarksThemReachable() async throws {
    let watched = narrowedRandomHash()
    let store = makeNarrowedStore(try AppDatabase.makeInMemory()) {
        $0.peersOfInterest = [watched.hexString]
    }
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: watched, hops: 1))))))
    #expect(store.state.reachablePeers.contains(watched.hexString))
    await store.skipReceivedActions(strict: false)
}

/// An interface coming up seeds the Send gate from the peers of interest, not the path table.
@MainActor @Test func narrowedConnectingSeedsReachabilityFromThePeersOfInterestOnly() async throws {
    let watched = [Identity(), Identity()]
    let strangers = (0..<50).map { _ in Identity() }
    let store = makeNarrowedStore(try AppDatabase.makeInMemory()) { s in
        var learned = s.node.client.endpoint.transport.learned
        for identity in watched + strangers { learned[narrowedAddress(identity)] = narrowedLearned(identity) }
        s.node.client.endpoint.transport.learned = learned
        s.peersOfInterest = Set(watched.map { narrowedAddress($0).hexString })
    }
    await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(narrowedHub, .tcp))))))
    #expect(store.state.reachablePeers.count == 2)
    #expect(store.state.reachablePeers.flatSet == Set(watched.map { narrowedAddress($0).hexString }))
    await store.skipReceivedActions(strict: false)
}

// MARK: - Rows loaded

@MainActor @Test func narrowedALoadedPeerWithAPathBecomesReachable() async throws {
    let peer = Identity()
    let stranger = Identity()
    let store = makeNarrowedStore(try AppDatabase.makeInMemory()) { s in
        s.node.client.endpoint.transport.interfaces[narrowedHub] = .tcp
        s.node.client.endpoint.transport.learned[narrowedAddress(peer)] = narrowedLearned(peer)
        s.node.client.endpoint.transport.learned[narrowedAddress(stranger)] = narrowedLearned(stranger)
        s.peersOfInterest = [narrowedAddress(peer).hexString]
    }
    await store.send(.node(.client(.delegate(.destinationsLoaded([narrowedAddress(peer), narrowedAddress(stranger)])))))
    #expect(store.state.reachablePeers.flatSet == [narrowedAddress(peer).hexString])
    await store.skipReceivedActions(strict: false)
}

/// A group copy waiting for a member's path goes out when the member's rows load with one.
@MainActor @Test func narrowedALoadedPeerReleasesItsWaitingGroupCopies() async throws {
    let db = try AppDatabase.makeInMemory()
    let member = Identity()
    let memberHash = narrowedAddress(member)
    let store = makeNarrowedStore(db) { s in
        s.$displayName.withLock { $0 = "Ada" }
        s.node.client.endpoint.transport.interfaces[narrowedHub] = .tcp
        s.node.client.endpoint.transport.learned[memberHash] = narrowedLearned(member)
        s.peersOfInterest = [memberHash.hexString]
    }
    await store.send(.createGroup(name: "Mutual Aid", members: [memberHash.hexString]))
    await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)
    let waiting = try await db.read { try GroupDelivery.all.fetchAll($0) }
    try #require(waiting.map(\.status) == [GroupDeliveryStatus.waiting])

    await store.send(.node(.client(.delegate(.destinationsLoaded([memberHash])))))
    var sent: LXMessage?
    await store.receive({ a in
        if case let .node(.client(.sendMessage(m, _))) = a { sent = m; return true }
        return false
    }, timeout: .seconds(5))
    #expect(sent?.destinationHash == memberHash)
    await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)
    let delivery = try #require(try await db.read { try GroupDelivery.all.fetchAll($0) }.first)
    #expect(delivery.status == MessageStatus.sending)
}

/// The sender's rows load with a path: the stored packet verifies and the row becomes verified.
@MainActor @Test func narrowedAnUnverifiedMessageIsRecheckedWhenItsSendersRowsLoad() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let sender = Identity()
    let senderHash = narrowedAddress(sender)
    let id = try await narrowedStoreUnverified(db, from: sender, to: me)
    let store = makeNarrowedStore(db, identity: me) { s in
        s.node.client.endpoint.transport.learned[senderHash] = narrowedLearned(sender)
        s.peersOfInterest = [senderHash.hexString]
    }
    await store.send(.node(.client(.delegate(.destinationsLoaded([senderHash])))))
    #expect(try await narrowedAwaitValidated(db, id))
    await store.skipReceivedActions(strict: false)
}

/// A known row is enough for the check: it holds the identity of a signed announce even when no
/// path is known.
@MainActor @Test func narrowedASenderWithAKnownRowAndNoPathIsRechecked() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let sender = Identity()
    let senderHash = narrowedAddress(sender)
    let id = try await narrowedStoreUnverified(db, from: sender, to: me)
    let store = makeNarrowedStore(db, identity: me) { s in
        s.node.client.endpoint.transport.knownDestinations[senderHash] = narrowedKnown(sender)
        s.peersOfInterest = [senderHash.hexString]
    }
    #expect(store.state.node.client.endpoint.learned[senderHash] == nil, "precondition: no path")
    await store.send(.node(.client(.delegate(.destinationsLoaded([senderHash])))))
    #expect(try await narrowedAwaitValidated(db, id))
    #expect(store.state.reachablePeers.isEmpty)
    await store.skipReceivedActions(strict: false)
}

@Test func narrowedTheRecheckReadsOnlyTheSendersInQuestion() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let a = Identity()
    let b = Identity()
    _ = try await narrowedStoreUnverified(db, from: a, to: me)
    _ = try await narrowedStoreUnverified(db, from: b, to: me)
    let aHex = narrowedAddress(a).hexString
    #expect(try await UnverifiedRecheck.pendingPeers(db, among: [aHex]) == [aHex])
}
