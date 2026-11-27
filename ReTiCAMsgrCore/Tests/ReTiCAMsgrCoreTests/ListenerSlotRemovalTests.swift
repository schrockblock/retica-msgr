import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
@testable import ReTiCAMsgrCore

// The TCP listener (on by default) follows its setting: turned off, or moved to another port, the
// old listener is stopped, which closes its port and its accepted connections, and their routes go
// (an accepted connection is a spawned interface, culled at its departure; reference removes a
// TCP-server connection when it closes, RNS 1.6.0 TCPInterface.py:454-455). Before review I2 of the
// stale-route fix the slot was dropped without a stop: the port stayed bound and accepting, and the
// peer's connection and route stayed up.

/// A listener the test drives: `listen` opens a stream per call (recording the port), `stop`
/// records itself and ends the current stream, as the live listener's `stop()` closes the port.
final class ListenerHarness: Sendable {
    let ports = LockIsolated<[UInt16]>([])
    let stops = LockIsolated(0)
    let streams = LockIsolated<[AsyncStream<TCPListenerEvent>.Continuation]>([])

    var listener: TCPListener {
        TCPListener(
            listen: { [self] port in
                let stream = AsyncStream<TCPListenerEvent>.makeStream()
                ports.withValue { $0.append(port) }
                streams.withValue { $0.append(stream.continuation) }
                return stream.stream
            },
            send: { _, _ in },
            close: { _ in },
            stop: { [self] in
                stops.withValue { $0 += 1 }
                streams.value.last?.finish()
            })
    }

    func yield(_ event: TCPListenerEvent) { streams.value.last?.yield(event) }
}

private let dialler = Identity()
private let diallerDest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                      aspects: LXMessage.deliveryAspects, identity: dialler)!.hash
private let diallerConn = TCPConnID(7)

@MainActor private func listenerStore(_ harness: ListenerHarness) -> TestStoreOf<AppFeature> {
    let defaults = UserDefaults.inMemory
    var initial = withDependencies {
        $0.defaultAppStorage = defaults
        $0.defaultFileStorage = .inMemory
    } operation: {
        AppFeature.State(identity: Identity())
    }
    initial.autoInterfaceAvailable = false
    initial.$listenEnabled.withLock { $0 = true }
    initial.$listenPort.withLock { $0 = 4242 }
    let db = try! AppDatabase.makeInMemory()
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultAppStorage = defaults
        $0.defaultDatabase = db
        $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1_700_000_000))
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = harness.listener
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in },
                                 openChannel: { _ in }, send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
        $0.radioScanner = RadioScanner(scan: { AsyncStream { _ in } })
    }
    store.exhaustivity = .off
    return store
}

@MainActor private func route(_ store: TestStoreOf<AppFeature>) -> InterfaceID? {
    store.state.node.client.endpoint.transport.learned[diallerDest]?.interfaceID
}

/// Connect starts the listener on 4242; a peer dials in and announces over the connection.
@MainActor private func aPeerDialsIn(_ store: TestStoreOf<AppFeature>, _ harness: ListenerHarness) async {
    await store.send(.connectTapped)
    _ = await meshWaitUntil(timeout: .seconds(5)) { harness.ports.value.count >= 1 }
    #expect(harness.ports.value == [4242], "premise: the listener did not start on 4242")
    harness.yield(.started)
    harness.yield(.accepted(diallerConn))
    #expect(await mcEventually(store, timeout: .seconds(5)) {
        store.state.node.client.endpoint.tcpServer?.connInterfaces[tcpServerInterfaceID(diallerConn)] != nil
    }, "premise: the dialled-in connection was not registered")
    harness.yield(.data(diallerConn, HDLC.frame(destinationTestAnnounce(of: dialler))))
    #expect(await mcEventually(store, timeout: .seconds(5)) { route(store) == tcpServerInterfaceID(diallerConn) },
            "premise: the dialler's route was not learned over its connection")
}

@MainActor @Suite(.serialized)
struct ListenerSlotRemovalTests {
    @Test func turningTheListenerOffStopsItAndTheDiallersRouteGoes() async {
        let harness = ListenerHarness()
        let store = listenerStore(harness)
        await aPeerDialsIn(store, harness)

        await store.send(.binding(.set(\.listenEnabled, false)))
        await store.send(.foregrounded)
        #expect(await mcEventually(store, timeout: .seconds(5)) { store.state.node.client.endpoint.tcpServer == nil },
                "the listener slot was not dropped")
        #expect(await meshWaitUntil(timeout: .seconds(5)) { harness.stops.value >= 1 },
                "the listener was never stopped: its port stays bound")
        #expect(route(store) == nil, "the dialler's route stayed after its connection went")
        #expect(store.state.node.client.endpoint.transport.interfaces[tcpServerInterfaceID(diallerConn)] == nil,
                "the dialler's connection is still registered")
    }

    @Test func movingTheListenerToAnotherPortStopsTheOldOneFirst() async {
        let harness = ListenerHarness()
        let store = listenerStore(harness)
        await aPeerDialsIn(store, harness)

        await store.send(.binding(.set(\.listenPort, 4343)))
        await store.send(.connectTapped)
        #expect(await mcEventually(store, timeout: .seconds(5)) {
            store.state.node.client.endpoint.tcpServer?.interface.port == 4343
        }, "the listener did not move to 4343")
        #expect(await meshWaitUntil(timeout: .seconds(5)) { harness.ports.value == [4242, 4343] },
                "the new port was not listened on (\(harness.ports.value))")
        #expect(harness.stops.value >= 1, "the old listener was never stopped")
        await store.skipReceivedActions(strict: false)
        #expect(route(store) == nil, "the dialler's route on the old listener stayed")
    }

    /// The guard: a foreground with the setting unchanged keeps the listener and its connection.
    @Test func aForegroundWithTheSettingUnchangedKeepsTheListener() async {
        let harness = ListenerHarness()
        let store = listenerStore(harness)
        await aPeerDialsIn(store, harness)

        await store.send(.foregrounded)
        await store.skipReceivedActions(strict: false)
        try? await Task.sleep(for: .milliseconds(100))
        await store.skipReceivedActions(strict: false)
        #expect(harness.stops.value == 0, "an unchanged setting stopped the listener")
        #expect(route(store) == tcpServerInterfaceID(diallerConn))
    }
}
