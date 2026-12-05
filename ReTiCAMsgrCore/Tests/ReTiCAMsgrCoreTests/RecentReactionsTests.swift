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

// Recently used reactions (2026-12-04): an emoji the user reacts with that is not one of the six
// always-shown quick reactions is remembered, most recent first, and the More Reactions picker
// shows them in a Recently Used section.
//
// Scenario matrix (what the user picks → the stored list):
//   new non-quick emoji          → added at the front
//   quick emoji (❤️ 👍 …)         → unchanged (it is always shown anyway)
//   same emoji again (removal)   → unchanged (the earlier pick stays)
//   an emoji already in the list → moved to the front, not duplicated
//   list at the limit (16)       → the oldest drops off; 15 and 16 entries both checked
//   relaunch                     → the list is still there (app storage)
//   1:1 conversation             → recorded (this file)
//   group conversation           → recorded (AppFeatureTests, next to the group reaction tests)
//   blocked peer / empty hash    → none: nothing is sent, so nothing is recorded

// MARK: - The list rule

@Test func recentReactionsPutsANewEmojiFirst() {
    #expect(QuickReactions.noting("🔥", in: []) == ["🔥"])
    #expect(QuickReactions.noting("🙏", in: ["🔥"]) == ["🙏", "🔥"])
}

@Test func recentReactionsSkipsQuickEmojiAndRemovals() {
    for quick in QuickReactions.default {
        #expect(QuickReactions.noting(quick, in: ["🔥"]) == ["🔥"], "\(quick) was recorded")
    }
    #expect(QuickReactions.noting("", in: ["🔥"]) == ["🔥"])
}

@Test func recentReactionsMovesARepeatToTheFront() {
    #expect(QuickReactions.noting("🔥", in: ["🙏", "🔥", "🎉"]) == ["🔥", "🙏", "🎉"])
}

@Test func recentReactionsKeepsAtMostTheLimit() {
    let emoji = (0..<QuickReactions.recentLimit).map { String(UnicodeScalar(0x1F400 + $0)!) }
    // One below the limit: nothing drops.
    let below = Array(emoji.prefix(QuickReactions.recentLimit - 1))
    #expect(QuickReactions.noting("🔥", in: below) == ["🔥"] + below)
    // At the limit: the oldest drops.
    let capped = QuickReactions.noting("🔥", in: emoji)
    #expect(capped.count == QuickReactions.recentLimit)
    #expect(capped == ["🔥"] + emoji.dropLast())
}

// MARK: - Through the app

private let peerA = String(repeating: "a", count: 32)
private let hash = String(repeating: "c", count: 64)
private let now = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
private func reactionStore(_ db: any DatabaseWriter, defaults: UserDefaults,
                           blocked: Bool = false) async -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    var initial = withDependencies {
        $0.defaultAppStorage = defaults
    } operation: {
        memory.state { AppFeature.State(identity: Identity()) }
    }
    initial.autoInterfaceAvailable = false
    initial.openPeerHex = peerA
    if blocked { initial.blockedPeers = [peerA] }
    let received = Message(id: UUID(), peerHex: peerA, isOutgoing: false, body: "yo",
                           timestamp: now, status: MessageStatus.received, validated: false, messageHash: hash)
    try! await db.write { try Message.insert { received }.execute($0) }
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.defaultAppStorage = defaults
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.date = .constant(now)
        $0.transportDate = .constant(now)
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                     close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in },
                                 openChannel: { _ in }, send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
    }
    store.exhaustivity = .off
    return store
}

/// The user's picks in a 1:1 thread, as the picker and the palette send them, and what a relaunch
/// reads back.
@MainActor @Test func recentReactionsRecordPicksInAConversationAndSurviveARelaunch() async throws {
    let db = try AppDatabase.makeInMemory()
    let defaults = UserDefaults.inMemory
    let store = await reactionStore(db, defaults: defaults)
    await store.send(.reactionSelected(messageHash: hash, emoji: "🔥"))
    #expect(store.state.recentReactions == ["🔥"])
    await store.send(.reactionSelected(messageHash: hash, emoji: "🙏"))
    #expect(store.state.recentReactions == ["🙏", "🔥"])
    // A quick emoji from the palette is not recorded.
    await store.send(.reactionSelected(messageHash: hash, emoji: "👍"))
    #expect(store.state.recentReactions == ["🙏", "🔥"])
    // Picking 🔥 again moves it up; tapping it once more removes the reaction, not the recent.
    await store.send(.reactionSelected(messageHash: hash, emoji: "🔥"))
    #expect(store.state.recentReactions == ["🔥", "🙏"])
    await store.send(.reactionSelected(messageHash: hash, emoji: "🔥"))
    #expect(store.state.recentReactions == ["🔥", "🙏"])
    await store.skipReceivedActions(strict: false)

    let relaunched = withDependencies { $0.defaultAppStorage = defaults } operation: {
        AppFeature.State(identity: Identity())
    }
    #expect(relaunched.recentReactions == ["🔥", "🙏"])
}

/// A reaction to a blocked peer is never sent, so it is not recorded either.
@MainActor @Test func recentReactionsIgnoreAReactionThatIsNotSent() async throws {
    let db = try AppDatabase.makeInMemory()
    let store = await reactionStore(db, defaults: UserDefaults.inMemory, blocked: true)
    #expect(store.state.isBlocked(peerA))
    await store.send(.reactionSelected(messageHash: hash, emoji: "🔥"))
    #expect(store.state.recentReactions.isEmpty)
    await store.send(.reactionSelected(messageHash: "", emoji: "🔥"))
    #expect(store.state.recentReactions.isEmpty)
}
