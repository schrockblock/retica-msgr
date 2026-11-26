import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
@testable import ReTiCAMsgrCore

// Stage 2 of human-scale state: the app saves destinations through the store. An announce's rows
// reach the database one flush interval later; a sender's rows, a scanned key, backgrounding and a
// Mac quit write at once; expired rows are deleted at launch and while the app runs.

private let wiringT0 = Date(timeIntervalSince1970: 1_700_000_000)

private func message(from sender: Identity, to me: Identity) -> LXMessage {
    let built = LXMessage.create(source: sender, destinationHash: LXMessage.deliveryHash(identityHash: me.hash),
                                 timestamp: 1699999999, title: Data(), content: Data("hi".utf8), fields: [])
    return LXMessage.unpack(built.packed)!
}

/// A message that names `sender` as its source but whose signature is junk.
private func forgedMessage(from sender: Identity, to me: Identity) -> LXMessage {
    var bytes = message(from: sender, to: me).packed
    let start = 2 * LXMessage.destinationLength
    bytes.replaceSubrange(start..<(start + LXMessage.signatureLength),
                          with: Data(repeating: 0x5a, count: LXMessage.signatureLength))
    return LXMessage.unpack(bytes)!
}

@MainActor
private func makeStore(_ db: any DatabaseWriter, identity: Identity, clock: TestClock<Duration>,
                       destinations: DestinationStore) -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    var initial = memory.state { AppFeature.State(identity: identity) }
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.node.client.deliveryDestinationHash = LXMessage.deliveryHash(identityHash: identity.hash)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultDatabase = db
        $0.destinationStore = destinations
        $0.attachmentStore = AttachmentStore(baseDirectory: FileManager.default.temporaryDirectory
            .appending(path: "destinationWiringTests-\(UUID().uuidString)"))
        $0.date = .constant(wiringT0)
        $0.transportDate = .constant(wiringT0)
        $0.uuid = .incrementing
        $0.continuousClock = clock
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

/// Polls (real time, up to 2 s) until `done` holds; returns whether it did.
@discardableResult @MainActor
private func poll(_ done: @MainActor () async throws -> Bool) async rethrows -> Bool {
    for _ in 0..<200 {
        if try await done() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

private func wiringLearnedRow(_ peer: Identity, _ hash: Data, _ at: Date) -> LearnedDestinationRow {
    LearnedDestinationRow(hash: hash, destination: LearnedDestination(
        identity: peer, appData: nil, interfaceID: DefaultNode.entry.interfaceID, hops: 1, nextHop: nil,
        announceEmitted: 1, learnedAt: at))!
}

private func wiringKnownRow(_ peer: Identity, _ hash: Data, _ at: Date) -> KnownDestinationRow {
    KnownDestinationRow(hash: hash, destination: KnownDestination(
        identity: peer, appData: nil, lastHeard: at, linkCost: 3.25))!
}

private func wiringPeerRow(_ hash: Data, _ at: Date) -> LearnedPeerRow {
    LearnedPeerRow(destinationHashHex: hash.hexString, displayName: "P", stampCost: nil,
                   supportsCompression: true, learnedAt: at)
}

private func hex(_ identity: Identity) -> String {
    LXMessage.deliveryHash(identityHash: identity.hash).hexString
}

@MainActor @Test func destinationWiringADeliveryAnnounceReachesAllThreeTablesAfterTheFlushInterval() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let peer = Identity()
    let peerHex = hex(peer)
    let store = makeStore(db, identity: Identity(), clock: clock,
                          destinations: .database(db, clock: clock))
    // Stage 3: the Send gate is for peers of interest; starting a chat with them makes them one.
    await store.send(.startConversation(peerHex))
    await store.receive({ if case .threadLoaded = $0 { return true }; return false }, timeout: .seconds(5))
    await hearDestinationAnnounce(store, of: peer, stampCost: 8)
    try await Task.sleep(for: .milliseconds(50))
    #expect(try await savedDestinations(db).known.isEmpty)        // nothing before the interval

    await clock.advance(by: .seconds(2))
    try await poll { try await savedDestinations(db).peers.contains(peerHex) }
    let saved = try await savedDestinations(db)
    #expect(saved.learned == [peerHex])
    #expect(saved.known == [peerHex])
    #expect(saved.peers == [peerHex])
    #expect(store.state.reachablePeers.contains(peerHex))
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func destinationWiringBackgroundingWritesWhatWasJustHeard() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let peer = Identity()
    let peerHex = hex(peer)
    let store = makeStore(db, identity: Identity(), clock: clock,
                          destinations: .database(db, clock: clock))
    await hearDestinationAnnounce(store, of: peer, stampCost: 8)
    await store.send(.backgrounded)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let saved = try await savedDestinations(db)
    #expect(saved.learned == [peerHex])
    #expect(saved.known == [peerHex])
    #expect(saved.peers == [peerHex])
}

@MainActor @Test func destinationWiringAMacQuitWritesWhatWasJustHeard() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let peer = Identity()
    let peerHex = hex(peer)
    let store = makeStore(db, identity: Identity(), clock: clock,
                          destinations: .database(db, clock: clock))
    await hearDestinationAnnounce(store, of: peer)
    await store.send(.terminating)
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let saved = try await savedDestinations(db)
    #expect(saved.learned == [peerHex])
    #expect(saved.known == [peerHex])
}

@MainActor @Test func destinationWiringASendersIdentityIsWrittenWhenTheirMessageIsStored() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let sender = Identity(), other = Identity()
    let store = makeStore(db, identity: me, clock: clock, destinations: .database(db, clock: clock))
    await hearDestinationAnnounce(store, of: sender)
    await hearDestinationAnnounce(store, of: other)
    await store.send(.node(.client(.delegate(.messageReceived(message: message(from: sender, to: me),
                                                              signatureValidated: true, method: .opportunistic)))))
    try await poll { try await savedDestinations(db).learned.count == 2 }    // clock not advanced
    #expect(try await savedDestinations(db).learned == [hex(sender), hex(other)])
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func destinationWiringAnIdentityLearnedAfterItsStoredMessageIsWrittenAtOnce() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let sender = Identity()
    let store = makeStore(db, identity: me, clock: clock, destinations: .database(db, clock: clock))
    await store.send(.node(.client(.delegate(.messageReceived(message: message(from: sender, to: me),
                                                              signatureValidated: false, method: .opportunistic)))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await hearDestinationAnnounce(store, of: sender)
    try await poll { try await savedDestinations(db).learned.contains(hex(sender)) }   // clock not advanced
    #expect(try await savedDestinations(db).learned.contains(hex(sender)))
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func destinationWiringIdentifiedSendersAreSavedFromStateThenFlushed() async throws {
    let db = try AppDatabase.makeInMemory()
    let calls = LockIsolated<[String]>([])
    let saved = LockIsolated<[DestinationStore.Record]>([])
    let recording = DestinationStore(
        save: { records in
            calls.withValue { $0.append("save") }
            saved.withValue { $0 += records }
        },
        load: { _ in [] }, expire: { _ in },
        flush: { calls.withValue { $0.append("flush") } })
    let sender = Identity()
    let senderHash = LXMessage.deliveryHash(identityHash: sender.hash)
    let store = makeStore(db, identity: Identity(), clock: TestClock(), destinations: recording)
    await store.send(.node(.client(.endpoint(.transport(.rehydrateKnownDestinations(
        [senderHash: KnownDestination(identity: sender, appData: nil, lastHeard: wiringT0)]))))))
    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations(
        [senderHash: LearnedDestination(identity: sender, appData: nil, interfaceID: DefaultNode.entry.interfaceID,
                                        hops: 1, nextHop: nil, announceEmitted: 1, learnedAt: wiringT0)]))))))
    await store.send(.storedSendersIdentified([senderHash]))
    await store.finish()

    #expect(calls.value == ["save", "flush"])
    #expect(saved.value == [store.state.node.client.destinationRecord(for: senderHash)])
    #expect(saved.value.first?.known != nil)
    #expect(saved.value.first?.learned != nil)
}

/// A verified message saves its sender's rows from state before it flushes. The announce's own
/// Save is a separate effect with no ordering against the message's, so a flush alone could reach
/// the store first and leave the sender's rows waiting for the flush interval.
@MainActor @Test func destinationWiringAVerifiedMessageSavesItsSendersRowsFromStateThenFlushes() async throws {
    let db = try AppDatabase.makeInMemory()
    let calls = LockIsolated<[String]>([])
    let saved = LockIsolated<[DestinationStore.Record]>([])
    let recording = DestinationStore(
        save: { records in
            calls.withValue { $0.append("save") }
            saved.withValue { $0 += records }
        },
        load: { _ in [] }, expire: { _ in },
        flush: { calls.withValue { $0.append("flush") } })
    let me = Identity()
    let sender = Identity()
    let senderHash = LXMessage.deliveryHash(identityHash: sender.hash)
    let store = makeStore(db, identity: me, clock: TestClock(), destinations: recording)
    await store.send(.node(.client(.endpoint(.transport(.rehydrateKnownDestinations(
        [senderHash: KnownDestination(identity: sender, appData: nil, lastHeard: wiringT0)]))))))
    await store.send(.node(.client(.delegate(.messageReceived(message: message(from: sender, to: me),
                                                              signatureValidated: true, method: .opportunistic)))))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    #expect(calls.value.prefix(2) == ["save", "flush"])
    #expect(saved.value.first == store.state.node.client.destinationRecord(for: senderHash))
    #expect(saved.value.first?.known != nil)
}

@MainActor @Test func destinationWiringForgedMessagesWriteNothingEarly() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let sender = Identity()
    let store = makeStore(db, identity: me, clock: clock, destinations: .database(db, clock: clock))
    await hearDestinationAnnounce(store, of: sender)
    for _ in 0..<3 {
        await store.send(.node(.client(.delegate(.messageReceived(message: forgedMessage(from: sender, to: me),
                                                                  signatureValidated: false, method: .opportunistic)))))
    }
    let early = try await poll { try await !savedDestinations(db).learned.isEmpty }
    #expect(!early, "a forged message wrote the sender's rows before the flush interval")

    await clock.advance(by: .seconds(2))
    try await poll { try await !savedDestinations(db).learned.isEmpty }
    #expect(try await savedDestinations(db).learned == [hex(sender)])
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func destinationWiringAScannedKeyIsWrittenAtOnce() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let alice = Identity()
    let aliceAddress = hex(alice)
    let store = makeStore(db, identity: Identity(), clock: clock, destinations: .database(db, clock: clock))
    await store.send(.scannedContactKey(ScannedContact(addressHex: aliceAddress, publicKey: alice.publicKey)))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let rows = try await db.read { try KnownDestinationRow.all.fetchAll($0) }
    #expect(rows.map(\.destinationHashHex) == [aliceAddress])
    #expect(rows.first?.publicKeyHex == alice.publicKey.hexString)
}

@MainActor @Test func destinationWiringExpiredRowsAreDeletedAtLaunch() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let expiredPeer = Identity(), freshPeer = Identity()
    let expiredHash = LXMessage.deliveryHash(identityHash: expiredPeer.hash)
    let freshHash = LXMessage.deliveryHash(identityHash: freshPeer.hash)
    let fresh = wiringT0.addingTimeInterval(-3600)
    let day: TimeInterval = 24 * 3600
    let rows = (
        learned: [wiringLearnedRow(expiredPeer, expiredHash, wiringT0.addingTimeInterval(-(Transport.pathExpiry + day))),
                  wiringLearnedRow(freshPeer, freshHash, fresh)],
        known: [wiringKnownRow(expiredPeer, expiredHash,
                               wiringT0.addingTimeInterval(-(Transport.knownDestinationExpiry + day))),
                wiringKnownRow(freshPeer, freshHash, fresh)],
        peers: [wiringPeerRow(expiredHash, wiringT0.addingTimeInterval(-(LXMFNode.stampCostExpiry + day))),
                wiringPeerRow(freshHash, fresh)])
    // A conversation with the fresh peer: launch loads the rows of the peers the database ties us to.
    let chat = Message(id: UUID(), peerHex: freshHash.hexString, isOutgoing: false, body: "hi",
                       timestamp: wiringT0, status: MessageStatus.received, validated: true, messageHash: "")
    try await db.write { db in
        for row in rows.learned { try LearnedDestinationRow.insert { row }.execute(db) }
        for row in rows.known { try KnownDestinationRow.insert { row }.execute(db) }
        for row in rows.peers { try LearnedPeerRow.insert { row }.execute(db) }
        try Message.insert { chat }.execute(db)
    }

    let store = makeStore(db, identity: Identity(), clock: clock, destinations: .database(db, clock: clock))
    await store.send(.onLaunch)
    // The node starts after the launch's expiry and load.
    await store.receive({ if case .node(.client(.endpoint(.start))) = $0 { return true }; return false },
                        timeout: .seconds(5))
    await store.finish()
    await store.skipReceivedActions(strict: false)

    let saved = try await savedDestinations(db)
    #expect(saved.learned == [freshHash.hexString])
    #expect(saved.known == [freshHash.hexString])
    #expect(saved.peers == [freshHash.hexString])
    #expect(store.state.node.client.endpoint.transport.knownDestinations[expiredHash] == nil)
    #expect(store.state.node.client.endpoint.transport.knownDestinations[freshHash]?.linkCost == 3.25)
}

@MainActor @Test func destinationWiringExpiredRowsAreDeletedWhileTheAppRuns() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let store = makeStore(db, identity: Identity(), clock: clock, destinations: .database(db, clock: clock))
    await store.send(.onLaunch)
    // The node starts after the launch's expiry and load.
    await store.receive({ if case .node(.client(.endpoint(.start))) = $0 { return true }; return false },
                        timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)

    let peer = Identity()
    let hash = LXMessage.deliveryHash(identityHash: peer.hash)
    try await db.write { db in
        try KnownDestinationRow.insert {
            KnownDestinationRow(hash: hash, destination: KnownDestination(
                identity: peer, appData: nil,
                lastHeard: wiringT0.addingTimeInterval(-(Transport.knownDestinationExpiry + 24 * 3600))))!
        }.execute(db)
    }
    await clock.advance(by: AppFeature.destinationExpiryInterval)
    try await poll { try await savedDestinations(db).known.isEmpty }
    #expect(try await savedDestinations(db).known.isEmpty)
    await store.skipReceivedActions(strict: false)
}
