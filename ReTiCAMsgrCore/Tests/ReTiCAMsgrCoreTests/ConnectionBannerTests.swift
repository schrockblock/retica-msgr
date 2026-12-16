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

// The connection status banner (shared by tasks 2-4). Task 2: the device's network is in state.

@MainActor
private func bannerStore(networkPath: NetworkPathClient) -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: Identity())
    initial.autoInterfaceAvailable = false
    let db = try! AppDatabase.makeInMemory()
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1_700_000_000))
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                     close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in },
                                 openChannel: { _ in }, send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
        $0.networkPath = networkPath
    }
    store.exhaustivity = .off
    return store
}

@MainActor
@Suite struct ConnectionBannerTests {
    @Test func networkChangedIsKept() async {
        let store = bannerStore(networkPath: NetworkPathClient(current: { .other }))
        #expect(store.state.network == .unknown)
        await store.send(.networkChanged(.noNetwork))
        #expect(store.state.network == .noNetwork)
        await store.send(.networkChanged(.wifi))
        #expect(store.state.network == .wifi)
    }

    @Test func launchFollowsTheNetwork() async {
        let store = bannerStore(networkPath: NetworkPathClient(
            current: { .wifi },
            updates: { AsyncStream { c in c.yield(.wifi); c.yield(.noNetwork); c.finish() } }))
        await store.send(.onLaunch)
        await store.receive(.networkChanged(.wifi))
        await store.receive(.networkChanged(.noNetwork))
        #expect(store.state.network == .noNetwork)
        await store.finish()
    }

    @Test func theTrackerYieldsEveryReportAfterTheCurrentOne() async {
        let tracker = NetworkPathTracker()
        tracker.update(.cellular)
        var stream = tracker.updates().makeAsyncIterator()
        #expect(await stream.next() == .cellular)
        tracker.update(.wifi)
        tracker.update(.noNetwork)
        #expect(await stream.next() == .wifi)
        #expect(await stream.next() == .noNetwork)
    }
}
