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

// Stage 3 (working set), Task 9: peers join the working set when they start to matter mid-session
// (a conversation opened or started, a message from a new sender, a group created, changed or
// opened, a contact link, a service address, a scanned key, a tapped announce row) and leave it
// with their last tie (a deleted one-to-one chat). A scanned key and a tapped row wait for the
// peer's rows to load.

private let interestT0 = Date(timeIntervalSince1970: 1_700_000_000)
private let interestHub = DefaultNode.entry.interfaceID

private func interestAddress(_ identity: Identity) -> Data {
    LXMessage.deliveryHash(identityHash: identity.hash)
}

private func interestHex(_ identity: Identity) -> String {
    interestAddress(identity).hexString
}

private func interestRandomHex() -> String {
    Data((0..<16).map { _ in UInt8.random(in: 0...255) }).hexString
}

private func interestMessage(_ peerHex: String) -> Message {
    Message(id: UUID(), peerHex: peerHex, isOutgoing: false, body: "hi", timestamp: interestT0,
            status: MessageStatus.received, validated: true, messageHash: "")
}

private func interestWire(from sender: Identity, to me: Identity, fields: [MsgPackValue.IntPair] = []) -> LXMessage {
    let built = LXMessage.create(source: sender, destinationHash: interestAddress(me), timestamp: 1_699_999_999,
                                 title: Data(), content: Data("hi".utf8), fields: fields)
    return LXMessage.unpack(built.packed)!
}

private func interestLink(_ peerHex: String) -> ContactLink {
    ContactLink(peerHex: peerHex, contactIdentifier: "contact-\(peerHex)", cachedName: "C", source: "manual",
                discoveredViaHex: nil, discoveredSessionId: nil, discoveredAt: nil,
                confirmationsJSON: "[]", verified: false, promptDismissed: false, conflictedAt: nil,
                conflictPeerHex: nil, createdAt: interestT0, updatedAt: interestT0)
}

private func interestSeedGroup(_ db: any DatabaseWriter, groupHex: String, creator: String,
                               members: [String]) async throws {
    try await db.write { db in
        try ChatGroup.upsert(ChatGroup(groupHex: groupHex, name: "G", creatorHex: creator, revision: 1,
                                       state: GroupState.active, updatedAt: interestT0), db)
        try GroupMember.replace(groupHex, with: members, db)
    }
}

@MainActor
private func makeInterestStore(_ db: any DatabaseWriter, identity: Identity = Identity(),
                               destinations: DestinationStore? = nil,
                               configure: (inout AppFeature.State) -> Void = { _ in }) -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    // Settings written by a test stay in this test's own stores.
    let appStorage = UserDefaults(suiteName: "peersOfInterestTests-\(UUID().uuidString)")!
    var initial = withDependencies {
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
    } operation: {
        memory.state { AppFeature.State(identity: identity) }
    }
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.node.client.deliveryDestinationHash = interestAddress(identity)
    configure(&initial)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultAppStorage = appStorage
        $0.defaultFileStorage = .inMemory
        $0.defaultDatabase = db
        if let destinations { $0.destinationStore = destinations }
        $0.attachmentStore = AttachmentStore(baseDirectory: FileManager.default.temporaryDirectory
            .appending(path: "peersOfInterestTests-\(UUID().uuidString)"))
        $0.date = .constant(interestT0)
        $0.transportDate = .constant(interestT0)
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

/// Waits for the transport's `.addToWorkingSet` that a `.watchPeers` sends.
@MainActor
private func receiveWorkingSetAdd(_ store: TestStoreOf<AppFeature>) async {
    await store.receive({
        if case .node(.client(.endpoint(.transport(.addToWorkingSet)))) = $0 { return true }; return false
    }, timeout: .seconds(5))
}

/// Waits for the node's report that a working-set load filled its tables.
@MainActor
private func receiveLoad(_ store: TestStoreOf<AppFeature>) async {
    await store.receive({
        if case .node(.client(.delegate(.destinationsLoaded))) = $0 { return true }; return false
    }, timeout: .seconds(5))
}

/// The app's normal mode: state holds the working set's rows only.
@MainActor
private func enterNormalMode(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.node(.client(.endpoint(.transport(.setTableMode(.workingSet))))))
}

@MainActor
private func expectWatched(_ store: TestStoreOf<AppFeature>, _ hexes: [String],
                           sourceLocation: SourceLocation = #_sourceLocation) {
    for hex in hexes {
        #expect(store.state.peersOfInterest.contains(hex), "\(hex.prefix(8)) is not a peer of interest",
                sourceLocation: sourceLocation)
        #expect(store.state.node.client.endpoint.transport.workingSet.contains(Data(hexString: hex)!),
                "\(hex.prefix(8)) is not in the working set", sourceLocation: sourceLocation)
    }
}

// MARK: - Joining

@MainActor @Test func interestOpeningAConversationWatchesThePeer() async throws {
    let a = interestRandomHex()
    let store = makeInterestStore(try AppDatabase.makeInMemory())
    await store.send(.openConversation(a))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [a])
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestStartingAConversationWatchesThePeer() async throws {
    let a = interestRandomHex()
    let store = makeInterestStore(try AppDatabase.makeInMemory())
    await store.send(.startConversation(a))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [a])
    await store.skipReceivedActions(strict: false)
}

/// Unverified, so a sender whose identity is unknown: they are watched all the same.
@MainActor @Test func interestAMessageFromANewSenderWatchesThem() async throws {
    let me = Identity()
    let sender = Identity()
    let store = makeInterestStore(try AppDatabase.makeInMemory(), identity: me)
    await store.send(.node(.client(.delegate(.messageReceived(message: interestWire(from: sender, to: me),
                                                              signatureValidated: false, method: .opportunistic)))))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [interestHex(sender)])
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestARosterChangeWatchesTheMembersAndCreator() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let (b, c, creator) = (interestRandomHex(), interestRandomHex(), interestRandomHex())
    let groupHex = interestRandomHex()
    try await interestSeedGroup(db, groupHex: groupHex, creator: creator, members: [interestHex(me), b, c])
    let store = makeInterestStore(db, identity: me)
    await store.send(.groupRosterChanged(groupHex: groupHex))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [b, c, creator])
    #expect(!store.state.peersOfInterest.contains(interestHex(me)))
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestLoadedContactLinksAreWatched() async throws {
    let b = interestRandomHex()
    let store = makeInterestStore(try AppDatabase.makeInMemory())
    await store.send(.contactLinksLoaded([interestLink(b)]))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [b])
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestSettingAPropagationNodeWatchesIt() async throws {
    let node = interestRandomHex()
    let store = makeInterestStore(try AppDatabase.makeInMemory()) {
        $0.$usePropagationDefault.withLock { $0 = false }
    }
    await store.send(.setPropagationNode(node))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [node])
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestCreatingAGroupWatchesItsMembers() async throws {
    let me = Identity()
    let (b, c) = (interestRandomHex(), interestRandomHex())
    let store = makeInterestStore(try AppDatabase.makeInMemory(), identity: me)
    await store.send(.createGroup(name: "Mutual Aid", members: [b, c]))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [b, c])
    #expect(!store.state.peersOfInterest.contains(interestHex(me)))
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestAddingMembersWatchesThem() async throws {
    let me = Identity()
    let (b, c) = (interestRandomHex(), interestRandomHex())
    let store = makeInterestStore(try AppDatabase.makeInMemory(), identity: me)
    await store.send(.createGroup(name: "Mutual Aid", members: [b]))
    await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)
    await store.send(.addGroupMembers([c]))
    await store.receive({
        if case let .node(.client(.endpoint(.transport(.addToWorkingSet(hashes))))) = $0 {
            return hashes.contains(Data(hexString: c)!)
        }
        return false
    }, timeout: .seconds(5))
    expectWatched(store, [c])
    await store.skipReceivedActions(strict: false)
}

/// An invitation from the creator, verified: its members are watched, not only its sender.
@MainActor @Test func interestAnAppliedRosterWatchesItsMembers() async throws {
    let me = Identity()
    let creator = Identity()
    let (b, c) = (interestRandomHex(), interestRandomHex())
    let groupHex = interestRandomHex()
    let fields = GroupWire.encodeRoster(groupId: Data(hexString: groupHex)!, name: "Climbing",
                                        members: [interestHex(creator), interestHex(me), b, c].map { Data(hexString: $0)! },
                                        revision: 1)
    let store = makeInterestStore(try AppDatabase.makeInMemory(), identity: me)
    await store.send(.node(.client(.delegate(.messageReceived(message: interestWire(from: creator, to: me, fields: fields),
                                                              signatureValidated: true, method: .opportunistic)))))
    await store.receive({
        if case let .node(.client(.endpoint(.transport(.addToWorkingSet(hashes))))) = $0 {
            return hashes.contains(Data(hexString: b)!)
        }
        return false
    }, timeout: .seconds(5))
    expectWatched(store, [b, c, interestHex(creator)])
    #expect(!store.state.peersOfInterest.contains(interestHex(me)))
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestOpeningAGroupThreadWatchesItsMembers() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let (b, c) = (interestRandomHex(), interestRandomHex())
    let groupHex = interestRandomHex()
    try await interestSeedGroup(db, groupHex: groupHex, creator: b, members: [interestHex(me), b, c])
    let store = makeInterestStore(db, identity: me)
    await store.send(.openGroupConversation(groupHex))
    await receiveWorkingSetAdd(store)
    expectWatched(store, [b, c])
    #expect(!store.state.peersOfInterest.contains(interestHex(me)))
    await store.skipReceivedActions(strict: false)
}

/// Full tables already hold the peer's path, and no load will name them: watching them puts them in
/// the Send gate at once, as a load would have.
@MainActor @Test func interestWatchingAPeerWhosePathIsKnownMarksThemReachable() async throws {
    let peer = Identity()
    let store = makeInterestStore(try AppDatabase.makeInMemory()) { s in
        s.node.client.endpoint.transport.interfaces[interestHub] = .tcp
        s.node.client.endpoint.transport.learned[interestAddress(peer)] = LearnedDestination(
            identity: peer, appData: nil, interfaceID: interestHub, hops: 1, nextHop: nil,
            announceEmitted: 1_700_000_000, learnedAt: interestT0)
    }
    await store.send(.openConversation(interestHex(peer)))
    await receiveWorkingSetAdd(store)
    #expect(store.state.reachablePeers.contains(interestHex(peer)))
    await store.skipReceivedActions(strict: false)
}

// MARK: - Group copies for members whose rows load around the group write

/// Normal mode: `member`'s stored rows (a path on the registered hub) are loaded into the working set
/// before the group action, but `member` is not yet a peer of interest, so not in the Send gate.
@MainActor
private func interestStoreWithLoadedStranger(_ db: any DatabaseWriter, member: Identity) async -> TestStoreOf<AppFeature> {
    let destinations = DestinationStore.database(db, clock: TestClock())
    let hash = interestAddress(member)
    await destinations.save([DestinationStore.Record(
        hash: hash,
        known: KnownDestination(identity: member, appData: nil, lastHeard: interestT0),
        learned: LearnedDestination(identity: member, appData: nil, interfaceID: interestHub, hops: 1, nextHop: nil,
                                    announceEmitted: 1_700_000_000, learnedAt: interestT0))])
    await destinations.flush()
    let store = makeInterestStore(db, destinations: destinations) { s in
        s.$displayName.withLock { $0 = "Ada" }
        s.node.client.endpoint.transport.interfaces[interestHub] = .tcp
    }
    await enterNormalMode(store)
    await store.send(.node(.client(.endpoint(.transport(.addToWorkingSet([hash]))))))
    await receiveLoad(store)
    await store.skipReceivedActions(strict: false)
    return store
}

/// Waits for the copy of a group line handed to the node for `member`.
@MainActor
private func receiveGroupCopy(_ store: TestStoreOf<AppFeature>, to member: Data) async {
    await store.receive({
        if case let .node(.client(.sendMessage(m, _))) = $0 { return m.destinationHash == member }
        return false
    }, timeout: .seconds(5))
}

/// The member's rows are loaded when the group is created, so the watch puts them in the Send gate
/// at once; that admission's dispatch runs before the group's rows are written and finds nothing.
/// The write, once committed, sends the member's copy itself: no `.pathLearned` will (the load
/// answered the path request), and it must not wait for the next announce or launch.
@MainActor @Test func interestCreatingAGroupWithALoadedMemberSendsTheirCopyAfterTheWrite() async throws {
    try await withMainSerialExecutor {
        let db = try AppDatabase.makeInMemory()
        let member = Identity()
        let memberHash = interestAddress(member)
        let store = await interestStoreWithLoadedStranger(db, member: member)
        #expect(!store.state.reachablePeers.contains(memberHash.hexString), "precondition: not in the Send gate")
        await store.send(.createGroup(name: "Mutual Aid", members: [memberHash.hexString]))
        await receiveGroupCopy(store, to: memberHash)
        await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
        await store.skipReceivedActions(strict: false)
        let delivery = try #require(try await db.read { try GroupDelivery.all.fetchAll($0) }.first)
        #expect(delivery.status == MessageStatus.sending)
    }
}

@MainActor @Test func interestAddingALoadedMemberSendsTheirCopyAfterTheWrite() async throws {
    try await withMainSerialExecutor {
        let db = try AppDatabase.makeInMemory()
        let member = Identity()
        let memberHash = interestAddress(member)
        let other = interestRandomHex()
        let store = await interestStoreWithLoadedStranger(db, member: member)
        await store.send(.createGroup(name: "Mutual Aid", members: [other]))
        await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
        await store.skipReceivedActions(strict: false)
        #expect(!store.state.reachablePeers.contains(memberHash.hexString), "precondition: not in the Send gate")
        await store.send(.addGroupMembers([memberHash.hexString]))
        await receiveGroupCopy(store, to: memberHash)
        await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
        await store.skipReceivedActions(strict: false)
        let deliveries = try await db.read { try GroupDelivery.all.fetchAll($0) }
        #expect(deliveries.first { $0.memberHex == memberHash.hexString }?.status == MessageStatus.sending)
    }
}

// MARK: - Waiting for the rows

@MainActor @Test func interestAScannedKeyDoesNotOverwriteAStoredPeer() async throws {
    let db = try AppDatabase.makeInMemory()
    let destinations = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    let x = interestAddress(peer)
    let r1 = Data(repeating: 0x11, count: 32)
    await destinations.save([DestinationStore.Record(hash: x, known: KnownDestination(
        identity: peer, appData: Data("app data".utf8), lastHeard: interestT0, ratchet: r1, ratchetReceived: interestT0))])
    await destinations.flush()
    let store = makeInterestStore(db, destinations: destinations)
    await enterNormalMode(store)
    await store.send(.scannedContactKey(ScannedContact(addressHex: x.hexString, publicKey: peer.publicKey)))
    await receiveLoad(store)
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await destinations.flush()
    #expect(await destinations.load([x]).first?.known?.ratchet == r1)
    #expect(await destinations.load([x]).first?.known?.appData != nil)
    #expect(store.state.scannedKeysAwaitingLoad.isEmpty)
}

@MainActor @Test func interestAScannedKeyForAnUnknownPeerIsSavedAfterTheLoad() async throws {
    let db = try AppDatabase.makeInMemory()
    let destinations = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    let x = interestAddress(peer)
    let store = makeInterestStore(db, destinations: destinations)
    await enterNormalMode(store)
    await store.send(.scannedContactKey(ScannedContact(addressHex: x.hexString, publicKey: peer.publicKey))) {
        $0.scannedKeysAwaitingLoad = [x.hexString: ScannedContact(addressHex: x.hexString, publicKey: peer.publicKey)]
    }
    await receiveLoad(store)
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await destinations.flush()
    #expect(await destinations.load([x]).first?.known?.identity.publicKey == peer.publicKey)
    #expect(store.state.node.client.endpoint.recall(destinationHash: x)?.publicKey == peer.publicKey)
    #expect(store.state.scannedKeysAwaitingLoad.isEmpty)
}

@MainActor @Test func interestATappedRowShowsTheStoredKey() async throws {
    let db = try AppDatabase.makeInMemory()
    let destinations = DestinationStore.database(db, clock: TestClock())
    let peer = Identity()
    let x = interestAddress(peer)
    await destinations.save([DestinationStore.Record(hash: x, known: KnownDestination(
        identity: peer, appData: nil, lastHeard: interestT0))])
    await destinations.flush()
    let store = makeInterestStore(db, destinations: destinations)
    await enterNormalMode(store)
    await store.send(.announceRowTapped(destinationHashHex: x.hexString))
    await receiveLoad(store)
    #expect(store.state.publicKeyRequests[x.hexString] == .received(publicKeyHex: peer.publicKey.hexString))
    #expect(store.state.keyLookupsAwaitingLoad.isEmpty)
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func interestATappedRowForAnUnknownPeerWaitsThenSaysTheKeyIsUnknown() async throws {
    let db = try AppDatabase.makeInMemory()
    let destinations = DestinationStore.database(db, clock: TestClock())
    let x = interestRandomHex()
    let store = makeInterestStore(db, destinations: destinations)
    await enterNormalMode(store)
    await store.send(.announceRowTapped(destinationHashHex: x)) {
        $0.keyLookupsAwaitingLoad = [x]
    }
    #expect(store.state.publicKeyRequests[x] == nil)
    await receiveLoad(store)
    #expect(store.state.publicKeyRequests[x] == .failed(reason: "key unknown (no announce heard)"))
    #expect(store.state.keyLookupsAwaitingLoad.isEmpty)
    await store.skipReceivedActions(strict: false)
}

// MARK: - Leaving

@MainActor @Test func interestDeletingAChatKeepsAPeerStillInAGroup() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let a = interestRandomHex()
    let hashA = Data(hexString: a)!
    let groupHex = interestRandomHex()
    let chat = interestMessage(a)
    try await db.write { try Message.insert { chat }.execute($0) }
    try await interestSeedGroup(db, groupHex: groupHex, creator: interestHex(me), members: [interestHex(me), a])
    let store = makeInterestStore(db, identity: me)
    await store.send(.watchPeers([a]))
    await receiveWorkingSetAdd(store)
    await store.send(.deleteConversation(key: a, isGroup: false))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(try await db.read { try Message.fetchAll($0) }.isEmpty, "precondition: the chat was deleted")
    #expect(store.state.peersOfInterest.contains(a))
    #expect(store.state.node.client.endpoint.transport.workingSet.contains(hashA))
}

@MainActor @Test func interestDeletingTheOnlyTieRemovesThePeer() async throws {
    let db = try AppDatabase.makeInMemory()
    let a = interestRandomHex()
    let hashA = Data(hexString: a)!
    let chat = interestMessage(a)
    try await db.write { try Message.insert { chat }.execute($0) }
    let store = makeInterestStore(db)
    await store.send(.watchPeers([a]))
    await receiveWorkingSetAdd(store)
    await store.send(.deleteConversation(key: a, isGroup: false))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(!store.state.peersOfInterest.contains(a))
    #expect(!store.state.node.client.endpoint.transport.workingSet.contains(hashA))
}
