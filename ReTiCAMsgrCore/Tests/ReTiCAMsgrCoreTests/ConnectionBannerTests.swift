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
private func bannerStore(networkPath: NetworkPathClient,
                         date: DateGenerator = .constant(Date(timeIntervalSince1970: 1_700_000_000)))
    -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: Identity())
    initial.autoInterfaceAvailable = false
    let db = try! AppDatabase.makeInMemory()
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.date = date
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

// MARK: - Task 3: per-node attempt facts

private let hub = DefaultNode.entry.interfaceID
private let otherHub = InterfaceID("banner-other-hub")
private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
private func hubState() -> AppFeature.State {
    AppFeature.State(identity: Identity())
}

@MainActor
private func hubSend(_ action: TCPClientInterface.Action, to state: inout AppFeature.State,
                     id: InterfaceID = hub, at now: Date = t0) {
    withDependencies { $0.date = .constant(now) } operation: {
        AppFeature().reduceHubAttempts(
            &state, .node(.client(.endpoint(.tcpClients(.element(id: id, action: .interface(action)))))))
    }
}

private func hubEvent(_ event: TCPEvent) -> TCPClientInterface.Action { .connectionEvent(event) }

@MainActor
@Suite struct HubAttemptTests {
    @Test func connectStartsAnAttemptAndClearsOnlineButKeepsAnOlderAttempt() {
        var state = hubState()
        state.hubOnline[hub] = HubOnline(at: t0, offWiFi: false)
        hubSend(.connect, to: &state)
        #expect(state.hubOnline[hub] == nil)
        #expect(state.hubAttempts[hub] == HubAttempt(since: t0, offWiFiAt: nil, failures: 0))

        // A second dial keeps `since` and the failures, and forgets the off-Wi-Fi mark.
        state.hubAttempts[hub] = HubAttempt(since: t0, offWiFiAt: t0, failures: 2)
        hubSend(.connect, to: &state, at: t0.addingTimeInterval(30))
        #expect(state.hubAttempts[hub] == HubAttempt(since: t0, offWiFiAt: nil, failures: 2))
    }

    @Test func dialingOffWiFiMarksTheCurrentDial() {
        var state = hubState()
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.dialingOffWiFi), to: &state, at: t0.addingTimeInterval(2))
        #expect(state.hubAttempts[hub]?.offWiFiAt == t0.addingTimeInterval(2))
        // No attempt, nothing to mark.
        hubSend(hubEvent(.dialingOffWiFi), to: &state, id: otherHub)
        #expect(state.hubAttempts[otherHub] == nil)
    }

    @Test func connectedMovesTheAttemptToOnline() {
        var state = hubState()
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.connected), to: &state, at: t0.addingTimeInterval(1))
        #expect(state.hubAttempts[hub] == nil)
        #expect(state.hubOnline[hub] == HubOnline(at: t0.addingTimeInterval(1), offWiFi: false))
    }

    @Test func aBlockedWiFiDialThatFallsBackGoesOnlineOffWiFi() {
        var state = hubState()
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.dialingOffWiFi), to: &state, at: t0.addingTimeInterval(2))
        hubSend(hubEvent(.connected), to: &state, at: t0.addingTimeInterval(3))
        #expect(state.hubOnline[hub]?.offWiFi == true)
        #expect(state.hubAttempts[hub] == nil)
    }

    @Test func aFallbackPathMarksAnOnlineHubOffWiFiEvenWithoutTheNotice() {
        var state = hubState()
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.connected), to: &state)
        #expect(state.hubOnline[hub]?.offWiFi == false)
        hubSend(hubEvent(.path(TCPPath(interface: "wifi", viaFallback: false))), to: &state)
        #expect(state.hubOnline[hub]?.offWiFi == false)
        hubSend(hubEvent(.path(TCPPath(interface: "cellular", viaFallback: true))), to: &state)
        #expect(state.hubOnline[hub]?.offWiFi == true)
    }

    @Test func aFailedDialCountsAndForgetsTheOffWiFiMark() {
        var state = hubState()
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.dialingOffWiFi), to: &state)
        hubSend(hubEvent(.disconnected(reason: "timed out")), to: &state)
        #expect(state.hubAttempts[hub] == HubAttempt(since: t0, offWiFiAt: nil, failures: 1))
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.disconnected(reason: nil)), to: &state)
        #expect(state.hubAttempts[hub]?.failures == 2)
        #expect(state.hubOnline[hub] == nil)
    }

    @Test func aDropWhileOnlineStartsAFreshAttempt() {
        var state = hubState()
        hubSend(.connect, to: &state)
        hubSend(hubEvent(.connected), to: &state)
        hubSend(hubEvent(.disconnected(reason: nil)), to: &state, at: t0.addingTimeInterval(60))
        #expect(state.hubOnline[hub] == nil)
        #expect(state.hubAttempts[hub] == HubAttempt(since: t0.addingTimeInterval(60), offWiFiAt: nil, failures: 0))
    }

    @Test func disconnectAndRemovalForgetTheNode() {
        var state = hubState()
        for id in [hub, otherHub] {
            state.hubAttempts[id] = HubAttempt(since: t0)
            state.hubOnline[id] = HubOnline(at: t0, offWiFi: false)
        }
        hubSend(.disconnect, to: &state)
        #expect(state.hubAttempts[hub] == nil)
        #expect(state.hubOnline[hub] == nil)
        #expect(state.hubAttempts[otherHub] != nil)
        withDependencies { $0.date = .constant(t0) } operation: {
            AppFeature().reduceHubAttempts(&state, .node(.client(.endpoint(.removeTCPClient(otherHub)))))
        }
        #expect(state.hubAttempts[otherHub] == nil)
        #expect(state.hubOnline[otherHub] == nil)
    }

    @Test func disconnectTappedClearsEveryNode() {
        var state = hubState()
        for id in [hub, otherHub] {
            state.hubAttempts[id] = HubAttempt(since: t0)
            state.hubOnline[id] = HubOnline(at: t0, offWiFi: true)
        }
        withDependencies { $0.date = .constant(t0) } operation: {
            AppFeature().reduceHubAttempts(&state, .disconnectTapped)
        }
        #expect(state.hubAttempts.isEmpty)
        #expect(state.hubOnline.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func connectedSinceFollowsTheFirstAndLastInterface() async {
        let clock = LockIsolated(t0)
        let store = bannerStore(networkPath: NetworkPathClient(current: { .other }),
                                date: DateGenerator { clock.value })
        let a = hub
        let b = InterfaceID("banner-ble-peer")
        #expect(store.state.connectedSince == nil)
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(a, .tcp))))))
        #expect(store.state.connectedSince == t0)
        clock.setValue(t0.addingTimeInterval(10))
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(b, .ble))))))
        #expect(store.state.connectedSince == t0)
        await store.send(.node(.client(.endpoint(.transport(.interfaceDisconnected(a))))))
        #expect(store.state.connectedSince == t0)
        await store.send(.node(.client(.endpoint(.transport(.interfaceDisconnected(b))))))
        #expect(store.state.connectedSince == nil)
        clock.setValue(t0.addingTimeInterval(20))
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(a, .tcp))))))
        #expect(store.state.connectedSince == t0.addingTimeInterval(20))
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
