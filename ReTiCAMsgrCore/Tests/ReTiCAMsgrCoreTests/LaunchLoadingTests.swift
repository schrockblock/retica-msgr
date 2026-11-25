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

// The chat list shows a loading state, not the first-time welcome, until the launch has loaded
// the conversations (2026-11-25: the welcome flashed on every launch while they loaded).

private let loadingNow = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
private func makeStore(_ db: any DatabaseWriter) -> TestStoreOf<AppFeature> {
    let memory = TestMemory()
    var initial = memory.state { AppFeature.State(identity: Identity()) }
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        memory.apply(to: &$0)
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.attachmentStore = AttachmentStore.testValue
        $0.date = .constant(loadingNow)
        $0.transportDate = .constant(loadingNow)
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

/// A launch with stored chats: loading until the conversations land, then the chats, never the
/// welcome in between.
@MainActor @Test func launchLoadingShowsLoadingUntilTheConversationsArrive() async throws {
    let db = try AppDatabase.makeInMemory()
    try await db.write { db in
        try Message.insert {
            Message(id: UUID(), peerHex: String(repeating: "ab", count: 16), isOutgoing: false, body: "hi",
                    timestamp: loadingNow, status: MessageStatus.received, validated: true,
                    messageHash: String(repeating: "cd", count: 32))
        }.execute(db)
    }
    let store = makeStore(db)
    #expect(store.state.showsConversationsLoading)
    #expect(!store.state.showsChatsWelcome)

    await store.send(.onLaunch)
    #expect(store.state.showsConversationsLoading, "still loading until the conversations land")
    #expect(!store.state.showsChatsWelcome)

    await store.receive({ if case .conversationsLoaded = $0 { return true }; return false }, timeout: .seconds(5))
    #expect(!store.state.showsConversationsLoading)
    #expect(!store.state.showsChatsWelcome)
    #expect(store.state.conversationRows.count == 1)
    await store.skipReceivedActions(strict: false)
}

/// Someone with no chats sees the welcome once the (empty) load lands, and only then.
@MainActor @Test func launchLoadingShowsTheWelcomeOnlyAfterAnEmptyLoad() async throws {
    let store = makeStore(try AppDatabase.makeInMemory())
    #expect(!store.state.showsChatsWelcome)
    await store.send(.conversationsLoaded([]))
    #expect(!store.state.showsConversationsLoading)
    #expect(store.state.showsChatsWelcome)
}

/// A later reload never brings the loading state back.
@MainActor @Test func launchLoadingDoesNotReturnOnALaterReload() async throws {
    let store = makeStore(try AppDatabase.makeInMemory())
    await store.send(.conversationsLoaded([Conversation(peerHex: String(repeating: "ab", count: 16),
                                                        lastBody: "hi", lastTimestamp: loadingNow)]))
    await store.send(.conversationsLoaded([]))
    #expect(!store.state.showsConversationsLoading)
    #expect(store.state.showsChatsWelcome)
}

/// A launch read that fails ends the loading state: the welcome, as before, not a spinner forever.
@MainActor @Test func launchLoadingEndsWhenTheLaunchReadFails() async throws {
    let store = makeStore(try AppDatabase.makeInMemory())
    await store.send(.conversationsLoadFailed)
    #expect(!store.state.showsConversationsLoading)
    #expect(store.state.showsChatsWelcome)
}
