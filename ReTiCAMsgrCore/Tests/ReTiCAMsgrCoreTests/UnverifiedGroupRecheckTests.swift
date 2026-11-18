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

// Group messages from a sender whose identity is unknown on arrival (spec 2026-10-28 meets the
// group spec 2026-10-09 §3 "Receiving"). Such a message is stored unverified, as a one-to-one
// row, and its group field has no effect. Once the sender's identity is learned and the stored
// bytes verify, the re-check runs the group rules the verified receive path runs: a post goes
// into its group, an invitation creates it, a leave removes its sender. A message whose
// signature fails is removed and its group field never applies.

private let groupRecheckT0 = Date(timeIntervalSince1970: 1700000000)
private let dinnerHex = String(repeating: "d1", count: 16)
private let postId1 = Data(repeating: 0x51, count: 16)
private let postId2 = Data(repeating: 0x52, count: 16)
private let otherMember = String(repeating: "e", count: 32)

private func address(_ identity: Identity) -> String { lxmfAddressHex(identity) }

private func groupRecheckFiles() -> AttachmentStore {
    AttachmentStore(baseDirectory: FileManager.default.temporaryDirectory
        .appending(path: "unverifiedGroupRecheckTests-\(UUID().uuidString)"))
}

/// An incoming message exactly as it arrives off the wire (packed, then unpacked).
private func wire(from sender: Identity, to me: Identity, content: String, title: String = "Dinner",
                  fields: [MsgPackValue.IntPair], at ts: Double = 1699999999) -> LXMessage {
    let built = LXMessage.create(source: sender, destinationHash: LXMessage.deliveryHash(identityHash: me.hash),
                                 timestamp: ts, title: Data(title.utf8), content: Data(content.utf8), fields: fields)
    return LXMessage.unpack(built.packed)!
}

/// The same message with its signature replaced by junk: what a forger without the key sends.
private func forged(_ m: LXMessage) -> LXMessage {
    var bytes = m.packed
    let start = 2 * LXMessage.destinationLength
    bytes.replaceSubrange(start..<(start + LXMessage.signatureLength),
                          with: Data(repeating: 0x5a, count: LXMessage.signatureLength))
    return LXMessage.unpack(bytes)!
}

private func roster(from sender: Identity, to me: Identity, members: [String], name: String = "Dinner",
                    revision: Int, at ts: Double = 1699999999) -> LXMessage {
    wire(from: sender, to: me, content: "someone invited you to the group \(name) in ReTiCAMsgr", title: name,
         fields: GroupWire.encodeRoster(groupId: Data(hexString: dinnerHex)!, name: name,
                                        members: members.map { Data(hexString: $0)! }, revision: revision),
         at: ts)
}

private func post(from sender: Identity, to me: Identity, text: String, postId: Data = postId1,
                  groupHex: String = dinnerHex, at ts: Double = 1699999999) -> LXMessage {
    wire(from: sender, to: me, content: text,
         fields: GroupWire.encodePost(groupId: Data(hexString: groupHex)!, postId: postId), at: ts)
}

private func leave(from sender: Identity, to me: Identity) -> LXMessage {
    wire(from: sender, to: me, content: "someone left the group Dinner",
         fields: GroupWire.encodeLeave(groupId: Data(hexString: dinnerHex)!))
}

private func learned(_ identity: Identity) -> LearnedDestination {
    LearnedDestination(identity: identity, appData: nil, ratchet: nil,
                       interfaceID: DefaultNode.entry.interfaceID, hops: 1, nextHop: nil,
                       announceEmitted: 1700000000, learnedAt: groupRecheckT0)
}

@MainActor
private func makeGroupRecheckStore(_ db: any DatabaseWriter, identity: Identity,
                                   clock: TestClock<Duration>, now: Date = groupRecheckT0) -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: identity)
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.node.client.deliveryDestinationHash = LXMessage.deliveryHash(identityHash: identity.hash)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.defaultDatabase = db
        $0.attachmentStore = groupRecheckFiles()
        $0.date = .constant(now)
        $0.transportDate = .constant(now)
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

@MainActor
private func settle(_ store: TestStoreOf<AppFeature>) async {
    await store.finish()
    await store.skipReceivedActions(strict: false)
}

/// The message arrives from a sender the router could not check.
@MainActor
private func receiveUnverified(_ store: TestStoreOf<AppFeature>, _ m: LXMessage) async {
    await store.send(.node(.client(.delegate(.messageReceived(message: m, signatureValidated: false,
                                                              method: .propagated)))))
    await settle(store)
}

/// The message arrives from a sender the router checked.
@MainActor
private func receiveVerified(_ store: TestStoreOf<AppFeature>, _ m: LXMessage) async {
    await store.send(.node(.client(.delegate(.messageReceived(message: m, signatureValidated: true,
                                                              method: .propagated)))))
    await settle(store)
}

/// The sender's announce is heard: its identity is learned and its stored rows are re-checked.
@MainActor
private func hearAnnounce(_ store: TestStoreOf<AppFeature>, of sender: Identity, clock: TestClock<Duration>) async {
    let hash = LXMessage.deliveryHash(identityHash: sender.hash)
    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations([hash: learned(sender)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: hash, hops: 1))))))
    // The learned-destination debounce sleeps on the clock; let it fire so `finish` can return.
    await clock.advance(by: .seconds(30))
    await settle(store)
}

/// Seeds the group `dinnerHex`, created by `creatorHex`, with `members` (me among them).
private func seedGroup(_ db: any DatabaseWriter, creatorHex: String, members: [String],
                       state groupState: String = GroupState.active, revision: Int = 1) async throws {
    let group = ChatGroup(groupHex: dinnerHex, name: "Dinner", creatorHex: creatorHex, revision: revision,
                          state: groupState, updatedAt: groupRecheckT0.addingTimeInterval(-100))
    try await db.write { db in
        try ChatGroup.upsert(group, db)
        try GroupMember.replace(dinnerHex, with: members.sorted(), db)
    }
}

private func allRows(_ db: any DatabaseWriter) async throws -> [Message] {
    try await db.read { try Message.all.fetchAll($0) }
}

private func group(_ db: any DatabaseWriter) async throws -> ChatGroup? {
    try await db.read { try ChatGroup.fetch(dinnerHex, $0) }
}

private func members(_ db: any DatabaseWriter) async throws -> [String] {
    try await db.read { try GroupMember.members(of: dinnerHex, $0) }
}

private func packetCount(_ db: any DatabaseWriter) async throws -> Int {
    try await db.read { try UnverifiedPacket.fetchCount($0) }
}

@MainActor
@Suite struct UnverifiedGroupRecheckTests {

// MARK: - Before the sender is verified

/// An invitation and the group's first post from a sender never heard: both are stored as
/// unverified one-to-one rows, no group is created, nothing counts, and no conversation key is
/// the group's.
@Test func unverifiedInvitationAndPostHaveNoGroupEffectBeforeVerification() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveUnverified(store, roster(from: alice, to: me, members: [aliceHex, address(me)], revision: 1))
    await receiveUnverified(store, post(from: alice, to: me, text: "dinner at eight?"))

    #expect(try await group(db) == nil)
    #expect(try await members(db).isEmpty)
    let rows = try await allRows(db)
    #expect(rows.count == 2)
    #expect(rows.allSatisfy { !$0.validated && $0.groupHex == nil && $0.groupPostId == nil && !$0.isGroupEvent })
    #expect(rows.allSatisfy { $0.peerHex == aliceHex })
    #expect(try await packetCount(db) == 2, "both keep their bytes for the re-check")
    #expect(try await db.read { try UnreadCount.perConversation($0) }.isEmpty)
    #expect(!store.state.conversations.contains { $0.kind == .group })
}

/// A post into a group I am already in, from a member whose identity this device does not hold
/// (a new install, say): it stays an unverified one-to-one row until verified.
@Test func unverifiedPostIntoAKnownGroupStaysOutOfTheGroupBeforeVerification() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    try await seedGroup(db, creatorHex: aliceHex, members: [aliceHex, address(me)])
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveUnverified(store, post(from: alice, to: me, text: "dinner at eight?"))
    let row = try #require(try await allRows(db).first)
    #expect(row.validated == false)
    #expect(row.groupHex == nil)
    #expect(row.groupPostId == nil)
    #expect(try await db.read { try UnreadCount.perConversation($0) }.isEmpty)
}

// MARK: - Once the sender is verified

/// The sender's identity is learned: the invitation creates the group (invited, the sender as
/// creator, one invite line), its plain one-to-one row goes, and the post moves into the group
/// keyed on its post id, verified.
@Test func verifiedSenderInvitationCreatesTheGroupAndThePostJoinsIt() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    let invite = roster(from: alice, to: me, members: [aliceHex, address(me), otherMember], revision: 1)
    let first = post(from: alice, to: me, text: "dinner at eight?")
    await receiveUnverified(store, invite)
    await receiveUnverified(store, first)
    await hearAnnounce(store, of: alice, clock: clock)

    let stored = try #require(try await group(db))
    #expect(stored.creatorHex == aliceHex)
    #expect(stored.state == GroupState.invited)
    #expect(stored.revision == 1)
    #expect(stored.name == "Dinner")
    #expect(try await members(db) == [aliceHex, address(me), otherMember].sorted())

    let rows = try await allRows(db)
    #expect(rows.count == 2, "the invitation's plain row is replaced by its line: \(rows.map(\.body))")
    #expect(rows.allSatisfy { $0.validated && $0.groupHex == dinnerHex && $0.peerHex == aliceHex })
    let line = try #require(rows.first { $0.isGroupEvent })
    #expect(line.body == GroupEventText.invited(by: GroupEventText.fallbackName(aliceHex), name: "Dinner"))
    let filed = try #require(rows.first { !$0.isGroupEvent })
    #expect(filed.body == "dinner at eight?")
    #expect(filed.groupPostId == postId1.hexString)
    #expect(filed.messageHash == postId1.hexString)
    #expect(filed.expirySeconds == nil)
    #expect(try await packetCount(db) == 0)
    #expect(store.state.conversations.map(\.kind) == [.group])
}

/// Copies fetched from a propagation node come in any order: a post that arrived before the
/// invitation that admits its sender still joins the group.
@Test func verifiedSenderPostThatArrivedBeforeTheInvitationStillJoinsTheGroup() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, post(from: alice, to: me, text: "dinner at eight?"))
    await receiveUnverified(store, roster(from: alice, to: me, members: [aliceHex, address(me)], revision: 1))
    await hearAnnounce(store, of: alice, clock: clock)

    #expect(try await group(db)?.state == GroupState.invited)
    let filed = try #require(try await allRows(db).first { !$0.isGroupEvent })
    #expect(filed.groupHex == dinnerHex)
    #expect(filed.groupPostId == postId1.hexString)
    #expect(filed.validated)
}

/// A post into a group I am already in, from a member verified later: it moves into the group.
/// A one-to-one message from the same sender, stored beside it, stays one-to-one.
@Test func verifiedSenderPostJoinsAKnownGroupAndAPlainMessageStaysOneToOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    try await seedGroup(db, creatorHex: aliceHex, members: [aliceHex, address(me)])
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, post(from: alice, to: me, text: "dinner at eight?"))
    await receiveUnverified(store, wire(from: alice, to: me, content: "just us", title: "", fields: []))
    await hearAnnounce(store, of: alice, clock: clock)

    let rows = try await allRows(db)
    #expect(rows.count == 2)
    let filed = try #require(rows.first { $0.body == "dinner at eight?" })
    #expect(filed.validated)
    #expect(filed.groupHex == dinnerHex)
    let plain = try #require(rows.first { $0.body == "just us" })
    #expect(plain.validated)
    #expect(plain.groupHex == nil)
    #expect(plain.groupPostId == nil)
    #expect(try await db.read { try UnreadCount.perConversation($0) } == [dinnerHex: 1, aliceHex: 1])
}

/// The group rules still apply at the re-check: a post from someone not on the roster stays a
/// one-to-one message (verified), and a post id already in the group stores nothing more.
@Test func verifiedSenderPostFollowsTheMembershipAndDuplicateRules() async throws {
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    // Not a member: Alice is not on the roster of a group Carol made.
    let outsiderDb = try AppDatabase.makeInMemory()
    try await seedGroup(outsiderDb, creatorHex: otherMember, members: [otherMember, address(me)])
    let outsiderClock = TestClock()
    let outsider = makeGroupRecheckStore(outsiderDb, identity: me, clock: outsiderClock)
    await receiveUnverified(outsider, post(from: alice, to: me, text: "let me in"))
    await hearAnnounce(outsider, of: alice, clock: outsiderClock)
    let lone = try #require(try await allRows(outsiderDb).first)
    #expect(lone.validated)
    #expect(lone.groupHex == nil)

    // Duplicate: the same post id is already in the group (another copy arrived verified).
    let dupDb = try AppDatabase.makeInMemory()
    try await seedGroup(dupDb, creatorHex: aliceHex, members: [aliceHex, address(me)])
    let existing = Message(id: UUID(), peerHex: aliceHex, isOutgoing: false, body: "dinner at eight?",
                           timestamp: groupRecheckT0.addingTimeInterval(-50), status: MessageStatus.received,
                           validated: true, messageHash: postId1.hexString, groupHex: dinnerHex,
                           groupPostId: postId1.hexString)
    try await dupDb.write { try Message.insert { existing }.execute($0) }
    let dupClock = TestClock()
    let dup = makeGroupRecheckStore(dupDb, identity: me, clock: dupClock)
    await receiveUnverified(dup, post(from: alice, to: me, text: "dinner at eight? (copy)", at: 1699999990))
    #expect(try await allRows(dupDb).count == 2, "precondition: the unverified copy is stored one-to-one")
    await hearAnnounce(dup, of: alice, clock: dupClock)
    #expect(try await allRows(dupDb) == [existing])
}

// MARK: - Forgeries

/// A forger claims to be Alice: an invitation and a post signed with junk. Once Alice's real
/// identity is learned the signatures fail, both rows go, and no group is created or joined.
@Test func forgedInvitationAndPostNeverCreateOrJoinTheGroup() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, forged(roster(from: alice, to: me, members: [aliceHex, address(me)], revision: 1)))
    await receiveUnverified(store, forged(post(from: alice, to: me, text: "dinner at eight?")))
    #expect(try await allRows(db).count == 2, "precondition: both stored unverified")
    await hearAnnounce(store, of: alice, clock: clock)

    #expect(try await group(db) == nil)
    #expect(try await members(db).isEmpty)
    #expect(try await allRows(db).isEmpty)
    #expect(try await packetCount(db) == 0)
}

/// A forged post into a group I am in, claiming a real member, and a forged leave claiming the
/// same member: neither files a row in the group nor removes the member.
@Test func forgedPostAndLeaveClaimingAMemberChangeNothingInTheGroup() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    try await seedGroup(db, creatorHex: otherMember, members: [otherMember, aliceHex, address(me)])
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, forged(post(from: alice, to: me, text: "meet at the docks")))
    await receiveUnverified(store, forged(leave(from: alice, to: me)))
    await hearAnnounce(store, of: alice, clock: clock)

    #expect(try await allRows(db).isEmpty)
    #expect(try await members(db) == [otherMember, aliceHex, address(me)].sorted())
    #expect(try await group(db)?.state == GroupState.active)
}

// MARK: - Control messages in order

/// Several roster changes from the creator, queued unverified and arriving out of order
/// (revision 2 before revision 1): applied in arrival order under the live rules, revision 2
/// wins and the stale revision 1 is dropped, so the group ends as revision 2 says.
@Test func queuedRostersFromTheCreatorEndAtTheHighestRevision() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let myHex = address(me)
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, roster(from: alice, to: me, members: [aliceHex, myHex, otherMember],
                                          name: "Supper", revision: 2))
    await receiveUnverified(store, roster(from: alice, to: me, members: [aliceHex, myHex], name: "Dinner",
                                          revision: 1, at: 1699999990))
    await hearAnnounce(store, of: alice, clock: clock)

    let stored = try #require(try await group(db))
    #expect(stored.revision == 2)
    #expect(stored.name == "Supper")
    #expect(try await members(db) == [aliceHex, myHex, otherMember].sorted())
    let rows = try await allRows(db)
    #expect(rows.allSatisfy { $0.isGroupEvent && $0.groupHex == dinnerHex && $0.validated },
            "a roster's plain row stays behind: \(rows.map(\.body))")
    #expect(rows.count == 1)
}

/// A member's leave, queued unverified, removes them with a line once they are verified.
@Test func queuedLeaveFromAMemberAppliesOnceVerified() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    try await seedGroup(db, creatorHex: otherMember, members: [otherMember, aliceHex, address(me)])
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, leave(from: alice, to: me))
    #expect(try await members(db).contains(aliceHex), "precondition: an unverified leave removes nobody")
    await hearAnnounce(store, of: alice, clock: clock)

    #expect(try await members(db) == [otherMember, address(me)].sorted())
    let rows = try await allRows(db)
    #expect(rows.count == 1)
    #expect(rows.first?.body == GroupEventText.left(who: GroupEventText.fallbackName(aliceHex)))
    #expect(rows.first?.groupHex == dinnerHex)
}

/// I made the group; a member's leave, verified later, re-issues the roster to the others
/// (amendment A7) just as a leave verified on arrival does.
@Test func queuedLeaveToTheCreatorReissuesTheRosterOnceVerified() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let myHex = address(me)
    try await seedGroup(db, creatorHex: myHex, members: [otherMember, aliceHex, myHex])
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, leave(from: alice, to: me))
    let hash = LXMessage.deliveryHash(identityHash: alice.hash)
    await store.send(.node(.client(.endpoint(.transport(.rehydrateLearnedDestinations([hash: learned(alice)]))))))
    await store.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: hash, hops: 1))))))
    await store.receive { action in
        if case let .groupRosterChanged(groupHex) = action { return groupHex == dinnerHex }
        return false
    }
    await clock.advance(by: .seconds(30))
    await settle(store)
    #expect(try await group(db)?.revision == 2)
    #expect(try await members(db) == [otherMember, myHex].sorted())
}

// MARK: - Blocked senders

/// Alice's invitation and post arrive unverified; then I block her; then her announce is heard.
/// The block holds the re-check back: no group, no line, nothing in a group thread, her rows stay
/// as they were (blocking deletes nothing).
@Test func aSenderBlockedAfterTheirUnverifiedInvitationCreatesNoGroupWhenTheyAnnounce() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, roster(from: alice, to: me, members: [aliceHex, address(me)], revision: 1))
    await receiveUnverified(store, post(from: alice, to: me, text: "dinner at eight?"))
    await store.send(.blockPeer(aliceHex))
    await settle(store)
    await hearAnnounce(store, of: alice, clock: clock)

    #expect(try await group(db) == nil)
    let rows = try await allRows(db)
    #expect(rows.count == 2)
    #expect(rows.allSatisfy { !$0.validated && $0.groupHex == nil && !$0.isGroupEvent })
    #expect(try await packetCount(db) == 2, "blocking deletes nothing: the bytes stay")
    #expect(!store.state.conversations.contains { $0.kind == .group })
}

/// Unblocking runs what the block held back: the re-check verifies the rows, the invitation
/// creates the group and the post joins it.
@Test func unblockingASenderRunsTheirHeldBackRecheck() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, roster(from: alice, to: me, members: [aliceHex, address(me)], revision: 1))
    await receiveUnverified(store, post(from: alice, to: me, text: "dinner at eight?"))
    await store.send(.blockPeer(aliceHex))
    await settle(store)
    await hearAnnounce(store, of: alice, clock: clock)
    #expect(try await group(db) == nil, "precondition: held back while blocked")

    await store.send(.unblockPeer(aliceHex))
    await settle(store)
    #expect(try await group(db)?.state == GroupState.invited)
    #expect(try await allRows(db).first { $0.body == "dinner at eight?" }?.groupHex == dinnerHex)
}

/// I made the group. Alice's leave arrives unverified, then I block her, then she announces: her
/// membership is untouched and no roster is fanned out.
@Test func aBlockedMembersUnverifiedLeaveChangesNothingAndFansNothingOut() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let alice = Identity()
    let aliceHex = address(alice)
    let myHex = address(me)
    try await seedGroup(db, creatorHex: myHex, members: [otherMember, aliceHex, myHex])
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, leave(from: alice, to: me))
    await store.send(.blockPeer(aliceHex))
    await settle(store)
    await hearAnnounce(store, of: alice, clock: clock)

    #expect(try await members(db) == [otherMember, aliceHex, myHex].sorted())
    #expect(try await group(db)?.revision == 1)
    #expect(try await db.read { try GroupDelivery.fetchCount($0) } == 0, "a roster went out")
    #expect(try await allRows(db).allSatisfy { !$0.isGroupEvent })
}

}

// MARK: - Posts that wait for their group

@MainActor
@Suite struct GroupPostWaitingTests {

private func pendingCount(_ db: any DatabaseWriter) async throws -> Int {
    try await db.read { try PendingGroupPost.fetchCount($0) }
}

private func row(_ db: any DatabaseWriter, body: String) async throws -> Message? {
    try await db.read { try Message.where { $0.body.eq(body) }.fetchOne($0) }
}

/// Carol is the creator, Bob a member; neither is known on arrival. Bob is verified first: his
/// post has no group yet, so it is a verified one-to-one row that waits. Carol is verified next:
/// her invitation creates the group and Bob's post joins it.
@Test func aMemberVerifiedBeforeTheCreatorHasTheirPostFiledWhenTheInvitationVerifies() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let clock = TestClock()
    let store = makeGroupRecheckStore(db, identity: me, clock: clock)
    await receiveUnverified(store, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    await receiveUnverified(store, post(from: bob, to: me, text: "bob here"))
    await hearAnnounce(store, of: bob, clock: clock)
    let waiting = try #require(try await row(db, body: "bob here"))
    #expect(waiting.validated)
    #expect(waiting.groupHex == nil)
    #expect(try await pendingCount(db) == 1)
    #expect(try await group(db) == nil)

    await hearAnnounce(store, of: carol, clock: clock)
    let filed = try #require(try await row(db, body: "bob here"))
    #expect(filed.groupHex == dinnerHex)
    #expect(filed.groupPostId == postId1.hexString)
    #expect(filed.messageHash == postId1.hexString)
    #expect(try await pendingCount(db) == 0)
}

/// Both senders known: Bob's post is verified on arrival but comes before Carol's invitation (a
/// propagation-node batch in another order). It waits, and the invitation files it.
@Test func aVerifiedPostBeforeItsVerifiedInvitationEndsInTheGroup() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "bob here"))
    #expect(try await row(db, body: "bob here")?.groupHex == nil)
    #expect(try await pendingCount(db) == 1)
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    #expect(try await row(db, body: "bob here")?.groupHex == dinnerHex)
    #expect(try await pendingCount(db) == 0)
    #expect(store.state.conversations.contains { $0.kind == .group })
}

/// The roster that arrives does not list Bob: his post stays one-to-one (and keeps waiting, in
/// case a later roster adds him).
@Test func aPostFromSomeoneTheRosterDoesNotListStaysOneToOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "let me in"))
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), address(me)], revision: 1))
    #expect(try await group(db) != nil)
    #expect(try await row(db, body: "let me in")?.groupHex == nil)
    #expect(try await pendingCount(db) == 1)
}

/// A second copy of a waiting post (same post id, another LXMF hash) is not stored again; once
/// filed, a third copy is not either: the group holds the post once.
@Test func aPostWaitingOrFiledIsStoredOnceWhateverCopiesArrive() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "bob here", at: 1699999990))
    await receiveVerified(store, post(from: bob, to: me, text: "bob here (copy)", at: 1699999991))
    #expect(try await allRows(db).count == 1)
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    await receiveVerified(store, post(from: bob, to: me, text: "bob here (late copy)", at: 1699999992))
    let posts = try await allRows(db).filter { !$0.isGroupEvent }
    #expect(posts.map(\.body) == ["bob here"])
    #expect(posts.first?.groupHex == dinnerHex)
}

/// A blocked sender's waiting post is not filed when the roster that lists them arrives; it is
/// once they are unblocked.
@Test func aBlockedSendersWaitingPostIsNotFiledUntilUnblocked() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let bobHex = address(bob)
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "bob here"))
    await store.send(.blockPeer(bobHex))
    await settle(store)
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), bobHex, address(me)], revision: 1))
    #expect(try await row(db, body: "bob here")?.groupHex == nil)
    #expect(try await pendingCount(db) == 1)

    await store.send(.unblockPeer(bobHex))
    await settle(store)
    #expect(try await row(db, body: "bob here")?.groupHex == dinnerHex)
    #expect(try await pendingCount(db) == 0)
}

/// A post for a group whose invitation never comes waits 30 days, then stops waiting: an
/// invitation after that does not move it. It stays the one-to-one message it always was.
@Test func aWaitingPostExpiresAfterThirtyDaysAndStaysOneToOne() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let early = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(early, post(from: bob, to: me, text: "bob here"))
    #expect(try await pendingCount(db) == 1)

    let later = makeGroupRecheckStore(db, identity: me, clock: TestClock(),
                                      now: groupRecheckT0.addingTimeInterval(GroupPostFiling.retention + 60))
    await receiveVerified(later, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    #expect(try await group(db) != nil)
    #expect(try await row(db, body: "bob here")?.groupHex == nil)
    #expect(try await pendingCount(db) == 0)
}

/// The waiting room is bounded: at most `maxPerGroup` posts for one group and `maxTotal` in all,
/// the oldest going first. An evicted post stays one-to-one.
@Test func waitingPostsAreCappedPerGroupAndOverall() async throws {
    let db = try AppDatabase.makeInMemory()
    let bobHex = String(repeating: "b", count: 32)
    func waitFor(_ groupHex: String, index: Int) async throws -> UUID {
        let message = Message(id: UUID(), peerHex: bobHex, isOutgoing: false, body: "\(groupHex.prefix(4)) \(index)",
                              timestamp: groupRecheckT0.addingTimeInterval(Double(index)), status: MessageStatus.received,
                              validated: true, messageHash: UUID().uuidString)
        try await db.write { db in
            try Message.insert { message }.execute(db)
            try GroupPostFiling.wait(message, groupHex: groupHex, postHex: String(format: "%032x", index),
                                     now: groupRecheckT0.addingTimeInterval(Double(index)), db)
        }
        return message.id
    }
    let groupA = String(repeating: "a1", count: 16)
    var first: UUID?
    for index in 0...GroupPostFiling.maxPerGroup {
        let id = try await waitFor(groupA, index: index)
        if index == 0 { first = id }
    }
    let inA = try await db.read { try PendingGroupPost.where { $0.groupHex.eq(groupA) }.fetchAll($0) }
    #expect(inA.count == GroupPostFiling.maxPerGroup)
    #expect(!inA.contains { $0.messageId == first }, "the oldest was not the one evicted")
    #expect(try await db.read { try Message.fetchCount($0) } == GroupPostFiling.maxPerGroup + 1, "an evicted post stays")

    // Overall: fill to the total with other groups, then one more.
    var index = 1000
    while try await pendingCount(db) < GroupPostFiling.maxTotal {
        _ = try await waitFor(String(format: "%032x", index / 40), index: index)
        index += 1
    }
    _ = try await waitFor(String(format: "%032x", 999_999), index: index)
    #expect(try await pendingCount(db) == GroupPostFiling.maxTotal)
    let oldest = try await db.read { try PendingGroupPost.all.fetchAll($0) }.map(\.receivedAt).min()
    #expect(oldest == groupRecheckT0.addingTimeInterval(2), "the overall cap evicted out of order")
}

/// It was read while it sat in the one-to-one chat, so it is not unread in the group.
@Test func aFiledPostThatWasReadStaysRead() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "bob here"))
    try await db.write { try ConversationRead.markRead(address(bob), at: groupRecheckT0.addingTimeInterval(1), $0) }
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    #expect(try await row(db, body: "bob here")?.groupHex == dinnerHex)
    #expect(try await db.read { try UnreadCount.perConversation($0) }[dinnerHex] == nil)
}

/// It was never read: it is unread in the group, as it was in the one-to-one chat.
@Test func aFiledPostThatWasUnreadStaysUnread() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "bob here"))
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    #expect(try await row(db, body: "bob here")?.groupHex == dinnerHex)
    #expect(try await db.read { try UnreadCount.perConversation($0) }[dinnerHex] == 1)
}

/// A reaction I made to it in the one-to-one chat moves to its post id, so the group thread shows it.
@Test func aFiledPostKeepsItsReactions() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    let m = post(from: bob, to: me, text: "bob here")
    await receiveVerified(store, m)
    try await db.write {
        try Reaction.apply(Reaction(messageHash: m.hash.hexString, reactorHex: address(me), emoji: "👍",
                                    sentAt: 1700000001), $0)
    }
    await receiveVerified(store, roster(from: carol, to: me, members: [address(carol), address(bob), address(me)], revision: 1))
    #expect(try await row(db, body: "bob here")?.groupHex == dinnerHex)
    let reactions = try await db.read { try Reaction.all.fetchAll($0) }
    #expect(reactions.map(\.messageHash) == [postId1.hexString])
}

/// The group's read mark is one time: a post read in the one-to-one chat is left unread in the
/// group when moving the mark would also mark an earlier unread group post read.
@Test func aFiledReadPostStaysUnreadRatherThanHideAnEarlierUnreadPost() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let carol = Identity()
    let bob = Identity()
    let carolHex = address(carol)
    try await seedGroup(db, creatorHex: carolHex, members: [carolHex, address(me)])
    let earlier = Message(id: UUID(), peerHex: carolHex, isOutgoing: false, body: "earlier",
                          timestamp: groupRecheckT0.addingTimeInterval(-50), status: MessageStatus.received,
                          validated: true, messageHash: String(repeating: "77", count: 16), groupHex: dinnerHex,
                          groupPostId: String(repeating: "77", count: 16))
    try await db.write { try Message.insert { earlier }.execute($0) }
    let store = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveVerified(store, post(from: bob, to: me, text: "bob here"))
    try await db.write { try ConversationRead.markRead(address(bob), at: groupRecheckT0.addingTimeInterval(1), $0) }
    await receiveVerified(store, roster(from: carol, to: me, members: [carolHex, address(bob), address(me)], revision: 2))
    #expect(try await row(db, body: "bob here")?.groupHex == dinnerHex)
    #expect(try await db.read { try UnreadCount.perConversation($0) }[dinnerHex] == 2)
}

// MARK: - A leave verified late

/// Cy made the group with Alice and me. Alice's leave arrives unverified; then Cy's roster that
/// lists Alice again is applied (Cy saw the leave and re-added her). When Alice is verified her
/// old leave must not remove her again: in arrival order the roster would have undone it.
@Test func aLateLeaveDoesNotUndoALaterReAdd() async throws {
    let db = try AppDatabase.makeInMemory()
    let me = Identity()
    let cy = Identity()
    let alice = Identity()
    let cyHex = address(cy), aliceHex = address(alice), myHex = address(me)
    try await seedGroup(db, creatorHex: cyHex, members: [cyHex, aliceHex, myHex])
    let early = makeGroupRecheckStore(db, identity: me, clock: TestClock())
    await receiveUnverified(early, leave(from: alice, to: me))

    let clock = TestClock()
    let later = makeGroupRecheckStore(db, identity: me, clock: clock, now: groupRecheckT0.addingTimeInterval(10))
    await receiveVerified(later, roster(from: cy, to: me, members: [cyHex, aliceHex, myHex, otherMember], revision: 2))
    #expect(try await members(db).contains(aliceHex))
    await hearAnnounce(later, of: alice, clock: clock)
    #expect(try await members(db) == [cyHex, aliceHex, myHex, otherMember].sorted())
    #expect(try await allRows(db).contains { $0.body == GroupEventText.left(who: GroupEventText.fallbackName(aliceHex)) } == false)
    #expect(try await allRows(db).contains { $0.body == "someone left the group Dinner" } == false,
            "the dropped leave's plain row stays behind")
}

// MARK: - Migration

/// `createPendingGroupPosts` is additive: messages stored before it stay, the table starts empty,
/// and a waiting row goes with its message.
@Test func migrationAddsPendingGroupPostsAndKeepsExistingMessages() async throws {
    let queue = try DatabaseQueue()
    try AppDatabase.migrator().migrate(queue, upTo: "createPNPeers")
    let id = UUID()
    try await queue.write { db in
        try db.execute(sql: """
            INSERT INTO messages (id, peerHex, isOutgoing, body, timestamp, status, validated,
                                  messageHash, isTimerChange, isGroupEvent)
            VALUES (?, ?, 0, 'bob here', ?, ?, 1, ?, 0, 0)
            """, arguments: [id.uuidString.lowercased(), String(repeating: "b", count: 32), groupRecheckT0,
                             MessageStatus.received, String(repeating: "ab", count: 32)])
    }
    try AppDatabase.migrator().migrate(queue)
    let kept = try await queue.read { try Message.all.fetchAll($0) }
    #expect(kept.map(\.body) == ["bob here"])
    #expect(try await pendingCount(queue) == 0)
    let message = try #require(kept.first)
    try await queue.write { try GroupPostFiling.wait(message, groupHex: dinnerHex, postHex: postId1.hexString,
                                                     now: groupRecheckT0, $0) }
    #expect(try await pendingCount(queue) == 1)
    try await queue.write { try Message.where { $0.id.eq(id) }.delete().execute($0) }
    #expect(try await pendingCount(queue) == 0, "the waiting row outlived its message")
}

}
