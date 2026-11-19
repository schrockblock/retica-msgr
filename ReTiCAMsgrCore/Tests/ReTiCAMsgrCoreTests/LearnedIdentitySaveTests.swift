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

// A sender's identity reaches the database as soon as their message does, and a Mac quit saves
// what is waiting, so a relaunch can still check their signature and encrypt a reply to them.

private let saveT0 = Date(timeIntervalSince1970: 1700000000)

private func learned(_ identity: Identity) -> LearnedDestination {
    LearnedDestination(identity: identity, appData: nil, ratchet: nil,
                       interfaceID: DefaultNode.entry.interfaceID, hops: 1, nextHop: nil,
                       announceEmitted: 1700000000, learnedAt: saveT0)
}

private func message(from sender: Identity, to me: Identity) -> LXMessage {
    let built = LXMessage.create(source: sender, destinationHash: LXMessage.deliveryHash(identityHash: me.hash),
                                 timestamp: 1699999999, title: Data(), content: Data("hi".utf8), fields: [])
    return LXMessage.unpack(built.packed)!
}

/// A message that names `sender` as its source but whose signature is junk: what anyone without
/// the sender's key can send.
private func forgedMessage(from sender: Identity, to me: Identity) -> LXMessage {
    var bytes = message(from: sender, to: me).packed
    let start = 2 * LXMessage.destinationLength
    bytes.replaceSubrange(start..<(start + LXMessage.signatureLength),
                          with: Data(repeating: 0x5a, count: LXMessage.signatureLength))
    return LXMessage.unpack(bytes)!
}

@MainActor
private func makeStore(_ db: any DatabaseWriter, identity: Identity,
                       clock: TestClock<Duration>) -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    var initial = memory.state { AppFeature.State(identity: identity) }
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.node.client.deliveryDestinationHash = LXMessage.deliveryHash(identityHash: identity.hash)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultDatabase = db
        $0.attachmentStore = AttachmentStore(baseDirectory: FileManager.default.temporaryDirectory
            .appending(path: "learnedIdentitySaveTests-\(UUID().uuidString)"))
        $0.date = .constant(saveT0)
        $0.transportDate = .constant(saveT0)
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

/// The destinations saved in the learned-destination table.
private func savedLearned(_ db: any DatabaseWriter) async throws -> Set<String> {
    Set(try await db.read { try LearnedDestinationRow.all.fetchAll($0) }.map(\.destinationHashHex))
}

/// Polls the database (its writes run off the main actor) for up to two seconds of wall time,
/// without moving the test clock: what is saved without waiting for the 30 s debounce.
private func savedWithoutWaiting(_ db: any DatabaseWriter, _ hashes: Set<String>) async throws -> Bool {
    for _ in 0..<200 {
        if try await savedLearned(db).isSuperset(of: hashes) { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// The app hears of the sender (their announce) and, seconds later, gets their message: the
/// sender's identity is in the database at once, not 30 s later, so the app dying right after
/// (a crash, a Mac quit) does not lose it. Another destination learned in the same window rides the
/// same write.
@MainActor @Test func aSendersIdentityIsSavedWhenTheirMessageIsStored() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let sender = Identity()
    let other = Identity()
    let senderHash = LXMessage.deliveryHash(identityHash: sender.hash)
    let otherHash = LXMessage.deliveryHash(identityHash: other.hash)
    let store = makeStore(db, identity: me, clock: clock)

    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations(
        [senderHash: learned(sender), otherHash: learned(other)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: otherHash, hops: 1))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: senderHash, hops: 1))))))
    await store.send(.node(.client(.delegate(.messageReceived(message: message(from: sender, to: me),
                                                              signatureValidated: true, method: .opportunistic)))))

    let saved = try await savedWithoutWaiting(db, [senderHash.hexString, otherHash.hexString])
    #expect(saved, "the sender's identity waited for the debounce after their message was stored")

    await clock.advance(by: .seconds(30))
    await store.finish()
    await store.skipReceivedActions(strict: false)
}

/// A message arrives from someone the app has not heard yet, so it is stored unverified. Their
/// announce comes seconds later: their identity is in the database at once, not 30 s later, so the
/// app dying right after does not lose what the stored message needs to be checked and answered.
@MainActor @Test func aSendersIdentityLearnedAfterTheirMessageIsSavedAtOnce() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let sender = Identity()
    let senderHash = LXMessage.deliveryHash(identityHash: sender.hash)
    let store = makeStore(db, identity: me, clock: clock)

    await store.send(.node(.client(.delegate(.messageReceived(message: message(from: sender, to: me),
                                                              signatureValidated: false, method: .opportunistic)))))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations([senderHash: learned(sender)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: senderHash, hops: 1))))))

    let saved = try await savedWithoutWaiting(db, [senderHash.hexString])
    #expect(saved, "the identity of a sender with a stored message waited for the debounce")

    await clock.advance(by: .seconds(30))
    await store.finish()
    await store.skipReceivedActions(strict: false)
}

/// An identity learned for someone with no stored message still waits for the debounce: one write
/// per 30 s window, not one per announce.
@MainActor @Test func anIdentityWithNoStoredMessageWaitsForTheDebounce() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let peer = Identity()
    let peerHash = LXMessage.deliveryHash(identityHash: peer.hash)
    let store = makeStore(db, identity: me, clock: clock)

    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations([peerHash: learned(peer)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: peerHash, hops: 1))))))
    let early = try await savedWithoutWaiting(db, [peerHash.hexString])
    #expect(!early, "an announce alone was saved before the debounce")

    await clock.advance(by: .seconds(30))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(try await savedLearned(db).contains(peerHash.hexString))
}

/// Someone sends messages that claim to come from a destination that has just announced, without
/// its key. None of them is genuine, so none saves the learned table early: the announce waits for
/// the debounce as any other does. (A flood of them would otherwise rewrite the table once each.)
@MainActor @Test func forgedMessagesNamingAJustAnnouncedSenderSaveNothingEarly() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let sender = Identity()
    let senderHash = LXMessage.deliveryHash(identityHash: sender.hash)
    let store = makeStore(db, identity: me, clock: clock)

    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations([senderHash: learned(sender)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: senderHash, hops: 1))))))
    for _ in 0..<3 {
        await store.send(.node(.client(.delegate(.messageReceived(message: forgedMessage(from: sender, to: me),
                                                                  signatureValidated: false, method: .opportunistic)))))
    }
    let early = try await savedWithoutWaiting(db, [senderHash.hexString])
    #expect(!early, "a forged message saved the learned table before the debounce")

    await clock.advance(by: .seconds(30))
    await store.finish()
    await store.skipReceivedActions(strict: false)
    #expect(try await savedLearned(db).contains(senderHash.hexString), "the debounce did not save it")
}

/// Two snapshots of the learned and known tables, the newer one written first (an early save that
/// overtook a debounce write already under way): the older one must not overwrite it.
@Test func anOlderDestinationSnapshotNeverOverwritesANewerOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let gate = DestinationSnapshotGate()
    let a = Identity(), b = Identity()
    let hashA = LXMessage.deliveryHash(identityHash: a.hash)
    let hashB = LXMessage.deliveryHash(identityHash: b.hash)
    let older = gate.next()
    let newer = gate.next()
    try await writeDestinationSnapshot(learned: [hashA: learned(a), hashB: learned(b)], known: [:],
                                       generation: newer, gate: gate, to: db)
    try await writeDestinationSnapshot(learned: [hashA: learned(a)], known: [:],
                                       generation: older, gate: gate, to: db)
    #expect(try await savedLearned(db) == [hashA.hexString, hashB.hexString])

    // In order, the newer one replaces the older as before.
    let third = gate.next()
    try await writeDestinationSnapshot(learned: [hashB: learned(b)], known: [:],
                                       generation: third, gate: gate, to: db)
    #expect(try await savedLearned(db) == [hashB.hexString])
}

/// The Mac app quits (it never goes to the background): what was learned in the last 30 s is saved
/// before the process ends.
@MainActor @Test func aMacQuitSavesWhatWasLearned() async throws {
    let db = try AppDatabase.makeInMemory()
    let clock = TestClock()
    let me = Identity()
    let peer = Identity()
    let peerHash = LXMessage.deliveryHash(identityHash: peer.hash)
    let store = makeStore(db, identity: me, clock: clock)

    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations([peerHash: learned(peer)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: peerHash, hops: 1))))))
    await store.send(.terminating)

    let saved = try await savedWithoutWaiting(db, [peerHash.hexString])
    #expect(saved, "a Mac quit did not save the destination learned seconds before")

    await clock.advance(by: .seconds(30))
    await store.finish()
    await store.skipReceivedActions(strict: false)
}
