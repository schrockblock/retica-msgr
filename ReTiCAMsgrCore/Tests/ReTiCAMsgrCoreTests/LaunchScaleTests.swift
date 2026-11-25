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

/// Launch on a device that has heard a public network: tens of thousands of learned destinations
/// come back from the database and every one of them is seeded into the Send gate and, for a
/// delivery destination, into the router's identity table (2026-11-18).
///
/// Each of those seeds used to write straight into the state's set or table, and under
/// `@ObservableState` every such write copies the whole collection (the macro's accessors keep the
/// old value alive while the property is mutated, so copy-on-write never finds the storage
/// unique). Seeding 33 000 rows that way froze the main thread for seconds at every launch: the
/// chat list showed addresses instead of names, taps queued up, and a queued tap landed on
/// whatever row had moved under the finger by the time it was processed. The loops now fill a
/// local copy and write it back once.
///
/// The time bounds sit where the quadratic version cannot pass by a wide margin (seconds against
/// well under one), so a loaded machine does not make them flaky.

private let hub = DefaultNode.entry.interfaceID
private let now = Date(timeIntervalSince1970: 1_700_000_000)
private let bound: Duration = .seconds(3)

@MainActor
private func makeStore(_ db: any DatabaseWriter, identity: Identity,
                       configure: ((inout AppFeature.State) -> Void)? = nil) -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: identity)
    initial.autoInterfaceAvailable = false
    configure?(&initial)
    let store = TestStore(initialState: initial) {
        AppFeature()
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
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

private func randomHash() -> Data {
    Data((0..<16).map { _ in UInt8.random(in: 0...255) })
}

private func deliveryHash(_ identity: Identity) -> Data {
    LXMessage.deliveryHash(identityHash: identity.hash)
}

private func learned(_ identity: Identity, on interface: InterfaceID = hub) -> LearnedDestination {
    LearnedDestination(identity: identity, appData: nil, interfaceID: interface, hops: 2,
                       nextHop: Data(repeating: 1, count: 16), announceEmitted: 1, learnedAt: now)
}

@MainActor
private func timed(_ body: @MainActor () async -> Void) async -> Duration {
    let clock = ContinuousClock()
    let start = clock.now
    await body()
    return start.duration(to: clock.now)
}

/// The first interface of a launch seeds the Send gate from every restored path on it.
@MainActor @Test func seedingTheSendGateFromALargePathTableIsLinear() async throws {
    let scale = 40_000
    let identity = Identity()
    var table: [Data: LearnedDestination] = [:]
    for _ in 0..<scale { table[randomHash()] = learned(identity) }
    let store = makeStore(try AppDatabase.makeInMemory(), identity: Identity()) { s in
        s.node.client.endpoint.transport.learned = SplitDictionary(table)
    }
    let took = await timed {
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(hub, .tcp))))))
    }
    #expect(store.state.reachablePeers.count == scale)
    #expect(took < bound, "seeding \(scale) reachable peers took \(took)")
}

/// The restored path table also feeds the router's identity table, one entry per delivery
/// destination, before Transport gets its copy.
@MainActor @Test func restoringSenderIdentitiesFromALargePathTableIsLinear() async throws {
    let scale = 20_000
    var table: [Data: LearnedDestination] = [:]
    for _ in 0..<scale {
        let identity = Identity()
        table[deliveryHash(identity)] = learned(identity)
    }
    let store = makeStore(try AppDatabase.makeInMemory(), identity: Identity())
    let took = await timed {
        await store.send(.rehydrateLearnedDestinations(table))
    }
    #expect(store.state.node.client.router.knownIdentities.count == scale)
    #expect(took < bound, "restoring \(scale) sender identities took \(took)")
}
