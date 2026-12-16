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

    @Test(.timeLimit(.minutes(1)))
    func launchFollowsTheNetwork() async {
        let store = bannerStore(networkPath: NetworkPathClient(
            current: { .wifi },
            updates: { AsyncStream { c in c.yield(.wifi); c.yield(.noNetwork); c.finish() } }))
        await store.send(.onLaunch)
        await store.receive(.networkChanged(.wifi))
        await store.receive(.networkChanged(.noNetwork))
        #expect(store.state.network == .noNetwork)
        await store.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func theTrackerYieldsEveryReportAfterTheCurrentOne() async {
        let tracker = NetworkPathTracker()
        tracker.update(.cellular)
        let stream = tracker.updates()
        tracker.update(.wifi)
        tracker.update(.noNetwork)
        // Whatever arrives within the wait: a missing report fails the test instead of hanging it.
        let got = await firstElements(of: stream, count: 3)
        #expect(got == [.cellular, .wifi, .noNetwork])
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledStreamIsRemovedFromTheTracker() async {
        let tracker = NetworkPathTracker()
        let reader = Task { for await _ in tracker.updates() {} }
        #expect(await eventually { tracker.subscriberCount == 1 })
        reader.cancel()
        #expect(await eventually { tracker.subscriberCount == 0 })
    }
}

/// The first `count` elements of `stream`, or fewer if they do not arrive within `seconds`.
private func firstElements(of stream: AsyncStream<NetworkType>, count: Int,
                           seconds: Int = 2) async -> [NetworkType] {
    await withTaskGroup(of: [NetworkType]?.self) { group in
        group.addTask {
            var out: [NetworkType] = []
            for await element in stream {
                out.append(element)
                if out.count == count { break }
            }
            return out
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(seconds))
            return nil
        }
        var result: [NetworkType] = []
        // The first task to finish decides: the reader's list, or nil on the timeout.
        if let first = await group.next() { result = first ?? [] }
        group.cancelAll()
        return result
    }
}

/// Polls `condition` for up to `seconds`; true as soon as it holds.
private func eventually(seconds: Int = 2, _ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<(seconds * 100) {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
