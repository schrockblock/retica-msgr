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

/// Launch on a device that has heard a public network: tens of thousands of destinations are
/// stored. Launch used to restore every one of them into state (2026-11-18: 33 000 rows froze the
/// main thread for seconds at every launch). Since stage 3 it loads the working set's rows only,
/// so what enters state is sized by the peers of interest, not by the network.

private let now = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
private func makeStore(_ db: any DatabaseWriter, identity: Identity) -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: identity)
    initial.autoInterfaceAvailable = false
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.destinationStore = DestinationStore.database(db, clock: TestClock())
        $0.attachmentStore = AttachmentStore.testValue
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

/// 40 000 rows in each table and five contacts: the three tables in state hold the five.
@MainActor @Test func wsLaunchWithALargeDatabaseLoadsOnlyTheWorkingSet() async throws {
    let db = try AppDatabase.makeInMemory()
    let contacts = (0..<5).map { _ in Identity() }
    try await seedDestinations(db, contacts: contacts, strangers: 39_995)
    let store = makeStore(db, identity: Identity())
    await store.send(.onLaunch)
    await store.receive({ if case .node(.client(.endpoint(.start))) = $0 { return true }; return false },
                        timeout: .seconds(30))
    try await Task.sleep(for: .milliseconds(150))
    await store.skipReceivedActions(strict: false)
    let transport = store.state.node.client.endpoint.transport
    #expect(transport.learned.count == 5)
    #expect(transport.knownDestinations.count == 5)
    #expect(store.state.node.client.learnedPeers.count == 5)
}
