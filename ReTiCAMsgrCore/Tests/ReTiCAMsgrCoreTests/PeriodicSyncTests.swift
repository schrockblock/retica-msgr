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

// The periodic sync from the propagation node while connected, and the push wake's sync: what
// starts and stops the timer, the radio gate and the busy guard, at the reducer. The end-to-end
// behaviour (stored mail reaching an online Mac or an unregistered iPhone) is in
// `AppLifecycleScenarioTests`.

/// `log` records every `syncFromPropagationNode` the store reduces, in order.
@MainActor
private func makeStore(clock: TestClock<Duration>, log: LockIsolated<[String]>,
                       propagationNode: String = String(repeating: "c", count: 32),
                       date: LockIsolated<Date>? = nil,
                       configure: ((inout AppFeature.State) -> Void)? = nil) throws -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: Identity())
    initial.autoInterfaceAvailable = false   // hermetic: no AutoInterface slot
    initial.$nodes.withLock { $0 = [DefaultNode.entry] }
    initial.$propagationNodeHex.withLock { $0 = propagationNode }
    configure?(&initial)
    let db = try AppDatabase.makeInMemory()
    let store = TestStore(initialState: initial) {
        CombineReducers {
            AppFeature()
            Reduce<AppFeature.State, AppFeature.Action> { _, action in
                if case .node(.client(.syncFromPropagationNode)) = action { log.withValue { $0.append("sync") } }
                return .none
            }
        }
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        if let date { $0.date = DateGenerator { date.value } } else { $0.date = .constant(Date(timeIntervalSince1970: 1700000000)) }
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.uuid = .incrementing
        $0.continuousClock = clock
        // No `defaultPropagationHex`: the stored node above is the one in effect.
        $0.defaultPropagationHex = nil
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in }, close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in }, openChannel: { _ in },
                                 send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
    }
    store.exhaustivity = .off
    return store
}

private let tcpID = DefaultNode.entry.interfaceID
private let radioID = InterfaceID("meshtastic:" + UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!.uuidString)
private let bleID = InterfaceID("ble:" + String(repeating: "ab", count: 16))
private let interval = AppFeature.propagationSyncInterval

@MainActor
private func connect(_ store: TestStoreOf<AppFeature>, _ id: InterfaceID, _ profile: InterfaceProfile = .tcp) async {
    await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(id, profile))))))
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func disconnect(_ store: TestStoreOf<AppFeature>, _ id: InterfaceID) async {
    await store.send(.node(.client(.endpoint(.transport(.interfaceDisconnected(id))))))
    await store.skipReceivedActions(strict: false)
}

/// Lets `duration` pass on `clock` and the store take what its effects sent.
@MainActor
private func pass(_ duration: Duration, _ clock: TestClock<Duration>, _ store: TestStoreOf<AppFeature>) async {
    await clock.advance(by: duration)
    await store.skipReceivedActions(strict: false)
}

/// Pins the choice (see the constant): five minutes, now that the node link closes when a sync
/// completes; and the connect window is shorter than one interval.
@Test func theIntervalIsFiveMinutes() {
    #expect(AppFeature.propagationSyncInterval == .seconds(300))
    #expect(AppFeature.connectSyncWindow < 300)
}

/// A TCP interface up and a node configured: one sync at the connect, then one every interval.
/// Mutation: the timer never fires (no `periodicSyncDue` sent) → only the connect's sync.
@MainActor @Test func aTCPConnectionSyncsEveryInterval() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await connect(store, tcpID)
    #expect(log.value == ["sync"], "the connect syncs")
    await pass(interval - .seconds(1), clock, store)
    #expect(log.value == ["sync"], "not before the interval")
    await pass(.seconds(1), clock, store)
    #expect(log.value == ["sync", "sync"])
    await pass(interval, clock, store)
    #expect(log.value == ["sync", "sync", "sync"])
    await disconnect(store, tcpID)
    await store.finish()
}

/// The radio gate: a LoRa radio or a BLE peer alone never syncs on a timer (each connect still
/// syncs once, as before). TCP coming up starts the timer; TCP going down stops it although the
/// radio is still up. Mutation: drop the radio gate (any interface counts) → the radio syncs.
@MainActor @Test func aRadioOrBLEConnectionAloneDoesNotSyncPeriodically() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await connect(store, radioID, .ble)
    await connect(store, bleID, .ble)
    log.setValue([])
    await pass(interval * 3, clock, store)
    #expect(log.value.isEmpty, "a slow radio synced on the timer")
    #expect(!store.state.periodicSyncArmed)

    await connect(store, tcpID)
    log.setValue([])
    await pass(interval, clock, store)
    #expect(log.value == ["sync"], "TCP came up: the timer runs")

    await disconnect(store, tcpID)
    #expect(!store.state.periodicSyncArmed, "TCP went down: only the radio is left")
    log.setValue([])
    await pass(interval * 3, clock, store)
    #expect(log.value.isEmpty, "the timer kept running on the radio after TCP went down")
    await store.finish()
}

/// No propagation node: the connect sends nothing and no timer runs. Setting one starts it;
/// clearing it stops it. Mutation: drop the node check → a timer runs with no node.
@MainActor @Test func withNoNodeNoTimerRuns() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log, propagationNode: "")
    await connect(store, tcpID)
    #expect(!store.state.periodicSyncArmed)
    await pass(interval * 2, clock, store)
    #expect(log.value.isEmpty)

    await store.send(.setPropagationNode(String(repeating: "d", count: 32)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.periodicSyncArmed)
    log.setValue([])
    await pass(interval, clock, store)
    #expect(log.value == ["sync"])

    await store.send(.setPropagationNode(""))
    await store.skipReceivedActions(strict: false)
    #expect(!store.state.periodicSyncArmed)
    log.setValue([])
    await pass(interval * 2, clock, store)
    #expect(log.value.isEmpty)
    await disconnect(store, tcpID)
    await store.finish()
}

/// The busy guard: a tick while a sync is under way (as the library last reported it) asks for
/// nothing; once it ends, the next tick syncs. Mutation: drop the guard → a tick syncs mid-sync.
@MainActor @Test func aTickDuringASyncDoesNotStartAnother() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await connect(store, tcpID)
    // The report is made just before each tick: the router's own reports (its connect sync finds
    // no path here and fails) would otherwise replace it.
    for busy: LXMFRouter.PropagationTransferState in [.pathRequested, .linkEstablishing, .linkEstablished,
                                                      .requestSent, .receiving, .responseReceived] {
        await pass(interval - .seconds(1), clock, store)
        await store.send(.node(.client(.delegate(.propagationTransferStateChanged(busy, lastResult: nil)))))
        log.setValue([])
        await pass(.seconds(1), clock, store)
        #expect(log.value.isEmpty, "a tick synced while the last report was \(busy)")
    }
    for settled: LXMFRouter.PropagationTransferState in [.complete, .idle, .linkFailed, .transferFailed] {
        await pass(interval - .seconds(1), clock, store)
        await store.send(.node(.client(.delegate(.propagationTransferStateChanged(settled, lastResult: nil)))))
        log.setValue([])
        await pass(.seconds(1), clock, store)
        #expect(log.value == ["sync"], "no tick sync after \(settled)")
    }
    await disconnect(store, tcpID)
    await store.finish()
}

/// A second interface coming up does not restart the armed timer (its next tick stays put), and
/// the timer outlives the first interface going down while another fast one is up.
/// Mutation: restart the timer on every connect → the tick moves to an interval after the second.
@MainActor @Test func aSecondInterfaceDoesNotMoveTheTimer() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    let server = InterfaceID("tcpserver:7")
    await connect(store, tcpID)
    await pass(interval - .seconds(100), clock, store)
    await connect(store, server)
    log.setValue([])
    await pass(.seconds(100), clock, store)
    #expect(log.value == ["sync"], "the tick moved")
    await disconnect(store, tcpID)
    #expect(store.state.periodicSyncArmed, "the accepted connection is still up")
    log.setValue([])
    await pass(interval, clock, store)
    #expect(log.value == ["sync"])
    await disconnect(store, server)
    await store.finish()
}

/// iOS background: the timer stops though an interface is still up (here an accepted TCP
/// connection, which outlives the closing of the hub sockets); the foreground starts it again.
/// Mutation: drop the background gate → the timer runs in the background.
@MainActor @Test func theTimerStopsInTheBackgroundAndResumesInFront() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    let server = InterfaceID("tcpserver:7")
    await connect(store, server)
    await store.send(.backgrounded)
    await store.skipReceivedActions(strict: false)
    #expect(!store.state.periodicSyncArmed)
    log.setValue([])
    await pass(interval * 2, clock, store)
    #expect(log.value.isEmpty, "a periodic sync ran in the background")

    log.setValue([])
    await store.send(.foregrounded)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.periodicSyncArmed)
    // The foreground's own sync (the accepted connection is a fast interface already up), then
    // the timer's first tick one interval later.
    #expect(log.value == ["sync"])
    await pass(interval - .seconds(1), clock, store)
    #expect(log.value == ["sync"])
    await pass(.seconds(1), clock, store)
    #expect(log.value == ["sync", "sync"])
    await disconnect(store, server)
    await store.finish()
}

/// An iOS launch straight into the background (a push, a Bluetooth restore): `AppRuntime.build`
/// starts the state with `inBackground`. An interface coming up then does not arm the timer; the
/// first `.foregrounded` does. Mutation: ignore `inBackground` → armed at the connect.
@MainActor @Test func aLaunchInTheBackgroundArmsNoTimerUntilTheForeground() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log) {
        $0.isForeground = false
        $0.inBackground = true
    }
    await connect(store, tcpID)
    #expect(log.value == ["sync"], "the connect syncs, as the push wake needs")
    #expect(!store.state.periodicSyncArmed)
    await pass(interval * 2, clock, store)
    #expect(log.value == ["sync"], "a periodic sync ran in the background")

    await store.send(.foregrounded)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.periodicSyncArmed)
    #expect(!store.state.inBackground)
    await disconnect(store, tcpID)
    await store.finish()
}

/// Two nodes, one unreachable (the normal state with several nodes): a push wake and a
/// foreground each sync at once over the node that is up; waiting for the down node's connect
/// would wait forever. When the down node does connect later, its connect syncs again: two
/// message-list requests in all, one each, not two at once (the second sync is a new one, after
/// the first was reported complete). On a sync still under way, a connect's sync is NOT held back
/// by the app (only ticks and wakes are); today's library then sends a second list request on the
/// open link, and after its pending change that becomes a no-op inside it.
/// Mutation: back to "every TCP node up" → neither the push wake nor the foreground syncs.
@MainActor @Test func withOneOfTwoNodesDownAPushWakeAndAForegroundSync() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let second = NodeEntry(id: UUID(uuidString: "00000000-0000-4000-8000-00000000BEEF")!, name: "Far",
                           host: "far.example", port: 4242)
    let store = try makeStore(clock: clock, log: log) { $0.$nodes.withLock { $0 = [DefaultNode.entry, second] } }
    await store.send(.connectTapped)
    await store.skipReceivedActions(strict: false)
    await connect(store, tcpID)
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
    log.setValue([])

    await store.send(.pushWake)
    await store.skipReceivedActions(strict: false)
    #expect(log.value == ["sync"], "the push wake left the sync to a node that never connects")

    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
    log.setValue([])
    await store.send(.foregrounded)
    await store.skipReceivedActions(strict: false)
    #expect(log.value == ["sync"], "the foreground left the sync to a node that never connects")

    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
    log.setValue([])
    await connect(store, second.interfaceID)
    #expect(log.value == ["sync"], "the far node's connect")
    await disconnect(store, second.interfaceID)
    await disconnect(store, tcpID)
    await store.finish()
}

/// A tick from a timer that was stopped is ignored, and ends that timer; the current one's tick
/// syncs. No sync is under way when either arrives (the connects' syncs are reported complete), so
/// only the generation check can stop the stale one.
/// Mutation: drop the generation check → the stale tick syncs.
@MainActor @Test func aStaleTickIsIgnored() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await connect(store, tcpID)
    let stale = store.state.periodicSyncGeneration
    await disconnect(store, tcpID)
    await connect(store, tcpID)
    #expect(store.state.periodicSyncGeneration == stale + 1)
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
    #expect(!store.state.propagationSyncInProgress)
    log.setValue([])
    await store.send(.periodicSyncDue(generation: stale))
    await store.skipReceivedActions(strict: false)
    #expect(log.value.isEmpty)
    await store.send(.periodicSyncDue(generation: stale + 1))
    await store.skipReceivedActions(strict: false)
    #expect(log.value == ["sync"], "the current timer's tick did not sync")
    await disconnect(store, tcpID)
    await store.finish()
}

/// The push wake with a TCP node up (the Mac app; an iPhone whose socket is still open) syncs,
/// since no redial of it will; with a sync under way too (a push means new mail; ReTiCA remembers
/// the request and runs it when that sync ends). Mutations: no sync on the push wake → nothing
/// logged; held back while busy → the second half logs nothing.
@MainActor @Test func aPushWakeWithTCPUpSyncsEvenDuringASync() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await store.send(.connectTapped)
    await store.skipReceivedActions(strict: false)
    await connect(store, tcpID)
    // The connect's sync has ended (here the router finds no path; in the world it completes).
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
    log.setValue([])
    await store.send(.pushWake)
    await store.skipReceivedActions(strict: false)
    #expect(log.value == ["sync"])

    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.requestSent, lastResult: nil)))))
    log.setValue([])
    await store.send(.pushWake)
    await store.skipReceivedActions(strict: false)
    #expect(log.value == ["sync"], "a push wake during a sync was dropped")
    await disconnect(store, tcpID)
    await store.finish()
}

/// With no fast interface up (the only node down), the push wake redials and leaves the sync to
/// that connect. Mutation: sync on every push wake (drop the fast-interface rule) → a sync is
/// logged before the connect.
@MainActor @Test func aPushWakeWithTCPDownLeavesTheSyncToTheRedial() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await store.send(.connectTapped)
    await store.skipReceivedActions(strict: false)
    await store.send(.pushWake)
    await store.skipReceivedActions(strict: false)
    #expect(log.value.isEmpty)
    await connect(store, tcpID)
    #expect(log.value == ["sync"])
    await disconnect(store, tcpID)
    await store.finish()
}

// MARK: - A wake over a radio or BLE (no TCP node down)

/// The library reports the last sync ended, so the next wake is judged on its interfaces alone.
@MainActor
private func settled(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
}

@MainActor
private func wake(_ store: TestStoreOf<AppFeature>, _ action: AppFeature.Action) async {
    await store.send(action)
    await store.skipReceivedActions(strict: false)
}

/// No TCP node at all, a LoRa radio or a BLE peer connected: a foreground syncs once and a push
/// wake syncs once, over whatever is up (nothing else would: no redial connects). The periodic
/// timer stays off. Mutation: back to round 1's fast-interface-only rule → neither syncs.
@MainActor @Test(arguments: [radioID, bleID])
func withOnlyARadioOrBLEUpAWakeSyncsOnce(link: InterfaceID) async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log) { $0.$nodes.withLock { $0 = [] } }
    await connect(store, link, .ble)
    #expect(store.state.node.client.endpoint.tcpClients.isEmpty)
    #expect(!store.state.periodicSyncArmed, "the timer runs over a slow link")
    await settled(store)
    log.setValue([])
    await wake(store, .foregrounded)
    #expect(log.value == ["sync"], "the foreground did not sync over \(link.rawValue)")
    await settled(store)
    log.setValue([])
    await wake(store, .pushWake)
    #expect(log.value == ["sync"], "the push wake did not sync over \(link.rawValue)")
    await disconnect(store, link)
    await store.finish()
}

/// A radio up and the TCP node down: a wake leaves the sync to the redial's connect, which syncs.
/// Mutation: sync whenever anything is connected (drop the TCP-down clause) → a wake syncs.
@MainActor @Test func withARadioUpAndTheTCPNodeDownAWakeLeavesTheSyncToTheConnect() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await store.send(.connectTapped)
    await store.skipReceivedActions(strict: false)
    await connect(store, radioID, .ble)
    await settled(store)
    log.setValue([])
    await wake(store, .pushWake)
    await wake(store, .foregrounded)
    #expect(log.value.isEmpty, "a wake synced over the radio while the TCP node redials")
    await connect(store, tcpID)
    #expect(log.value == ["sync"], "the TCP node's connect")
    await disconnect(store, tcpID)
    await disconnect(store, radioID)
    await store.finish()
}

/// Nothing connected and no TCP node: a wake sends nothing (there is nothing to send it over).
/// Mutation: drop the "something connected" clause → a sync is requested.
@MainActor @Test func withNothingConnectedAWakeSendsNothing() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log) { $0.$nodes.withLock { $0 = [] } }
    await wake(store, .foregrounded)
    await wake(store, .pushWake)
    #expect(log.value.isEmpty)
    await store.finish()
}

/// A sync under way: a foreground and a push wake each still ask (ReTiCA remembers one request and
/// runs it when the running sync ends), over a radio alone or with TCP up. The periodic tick is
/// the one that holds back (`aTickDuringASyncDoesNotStartAnother`).
/// Mutation: hold the wake back while busy → nothing is logged.
@MainActor @Test(arguments: [false, true])
func aWakeDuringASyncStillAsks(tcpUp: Bool) async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log) {
        if !tcpUp { $0.$nodes.withLock { $0 = [] } }
    }
    if tcpUp {
        await store.send(.connectTapped)
        await store.skipReceivedActions(strict: false)
        await connect(store, tcpID)
    } else {
        await connect(store, radioID, .ble)
    }
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.requestSent, lastResult: nil)))))
    log.setValue([])
    await wake(store, .foregrounded)
    #expect(log.value == ["sync"], "the foreground during a sync was dropped")
    await wake(store, .pushWake)
    #expect(log.value == ["sync", "sync"], "the push wake during a sync was dropped")
    await disconnect(store, tcpUp ? tcpID : radioID)
    await store.finish()
}

// MARK: - The connect rule

/// A TCP client's connect always syncs: even right after a completed sync, and during one.
/// Mutation: apply the window to TCP clients too → the second connect logs nothing.
@MainActor @Test func aTCPClientConnectAlwaysSyncs() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let store = try makeStore(clock: clock, log: log)
    await settled(store)   // a sync completed just now
    await connect(store, tcpID)
    #expect(log.value == ["sync"])
    await disconnect(store, tcpID)
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.requestSent, lastResult: nil)))))
    await connect(store, tcpID)
    #expect(log.value == ["sync", "sync"], "a TCP reconnect during a sync did not ask")
    await disconnect(store, tcpID)
    await store.finish()
}

/// Any other kind (BLE, a radio, Auto, an accepted connection) syncs on its connect only when no
/// sync completed in the last `connectSyncWindow`. A sync under way does not hold it back (ReTiCA
/// remembers it). A radio-only user's first connect syncs. The clock is the injected `\.date`:
/// `settled` stamps "now". The connect's profile is `.ble` for every kind; the rule keys on the ID.
/// Mutations: drop the window → the connect right after a completed sync logs a sync; hold back
/// while busy → the last connect logs nothing.
@MainActor @Test(arguments: [radioID, bleID, InterfaceID("tcpserver:9"), InterfaceID("auto:en0/fe80::1")])
func anotherKindsConnectSyncsOncePerWindow(link: InterfaceID) async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let now = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
    let store = try makeStore(clock: clock, log: log, date: now)
    await connect(store, link, .ble)
    #expect(log.value == ["sync"], "the first connect of \(link.rawValue) did not sync")
    await disconnect(store, link)

    await settled(store)
    log.setValue([])
    now.withValue { $0.addTimeInterval(AppFeature.connectSyncWindow - 1) }
    await connect(store, link, .ble)
    #expect(log.value.isEmpty, "\(link.rawValue) synced within the window of the last sync")
    await disconnect(store, link)

    now.withValue { $0.addTimeInterval(1) }
    await connect(store, link, .ble)
    #expect(log.value == ["sync"], "\(link.rawValue) did not sync once the window had passed")
    await disconnect(store, link)

    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.requestSent, lastResult: nil)))))
    log.setValue([])
    now.withValue { $0.addTimeInterval(AppFeature.connectSyncWindow * 2) }
    await connect(store, link, .ble)
    #expect(log.value == ["sync"], "\(link.rawValue)'s connect during a sync under way was dropped")
    await disconnect(store, link)
    await store.finish()
}

/// A radio-only user switches propagation node while the radio is down, then the radio comes up
/// within the window of the OLD node's last sync: it syncs (the new node has never been asked),
/// and Settings no longer shows the old node's time. Clearing the node forgets it too.
/// Mutation: keep the latch across a node change → the radio's connect logs nothing.
@MainActor @Test func aNodeChangeForgetsTheLastSync() async throws {
    let clock = TestClock()
    let log = LockIsolated<[String]>([])
    let now = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
    let store = try makeStore(clock: clock, log: log, date: now) { $0.$nodes.withLock { $0 = [] } }
    await connect(store, radioID, .ble)
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 1)))))
    #expect(store.state.lastSyncCompletedAt != nil)
    await disconnect(store, radioID)

    now.withValue { $0.addTimeInterval(10) }
    await store.send(.setPropagationNode(String(repeating: "d", count: 32)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.lastSyncCompletedAt == nil)
    #expect(store.state.lastMailSync == nil)
    #expect(PropagationSyncText.describe(.idle, lastResult: nil, lastSyncAt: store.state.lastSyncCompletedAt,
                                         lastMail: store.state.lastMailSync) == nil,
            "Settings still shows the old node's last sync")
    // The switch's own request gave up (the radio is down): reported as such.
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.linkFailed, lastResult: nil)))))
    log.setValue([])
    now.withValue { $0.addTimeInterval(10) }
    await connect(store, radioID, .ble)
    #expect(log.value == ["sync"], "the radio's connect did not sync the new node")
    await disconnect(store, radioID)

    // The same node again: the latch stays.
    await store.send(.node(.client(.delegate(.propagationTransferStateChanged(.complete, lastResult: 0)))))
    let latched = store.state.lastSyncCompletedAt
    #expect(latched != nil)
    await store.send(.setPropagationNode(String(repeating: "d", count: 32)))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.lastSyncCompletedAt == latched)
    // Cleared: forgotten.
    await store.send(.setPropagationNode(""))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.lastSyncCompletedAt == nil)
    await store.finish()
}
