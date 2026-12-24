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

// RNS 1.6.2 nodes drop an unstamped announce. The app stamps its announces; ReTiCA mines the stamp at
// the first announce and holds announces until then, so the app saves it and hands it back at the next
// launch, before the endpoint starts, and only an identity's first launch waits.
//
//   launch   saved stamp   expected
//   first    none          one search, its stamp saved, the first announce carries it
//   relaunch the saved one rehydrated before `.endpoint(.start)`, no search, first announce carries it

private let testNow = Date(timeIntervalSince1970: 1700000000)
private let tcpID = DefaultNode.entry.interfaceID

private enum Seen: Equatable {
    case rehydrate(Data)
    case start
    case announced(stamp: Data?)
}

private final class Searches: Sendable {
    let count = LockIsolated(0)
    var generator: DestinationStampGenerator {
        DestinationStampGenerator { material, cost in
            self.count.withValue { $0 += 1 }
            return await NetworkStamp.generate(material: material, cost: cost)
        }
    }
}

@MainActor
private func stampStore(_ db: any DatabaseWriter, identity: Identity, stamps: DestinationStampStore,
                        searches: Searches, log: LockIsolated<[Seen]>, now: Date) -> TestStoreOf<AppFeature> {
    var initial = AppFeature.State(identity: identity)
    initial.autoInterfaceAvailable = false
    // The production value is 25, about 47 s in a debug build; the value changes only the search's length.
    initial.node.client.endpoint.transport.destinationValue = 8
    let delivery = LXMessage.deliveryHash(identityHash: identity.hash)
    let store = TestStore(initialState: initial) {
        CombineReducers {
            Reduce<AppFeature.State, AppFeature.Action> { _, action in
                switch action {
                case let .node(.client(.endpoint(.rehydrateDestinationStamp(hash, _)))):
                    log.withValue { $0.append(.rehydrate(hash)) }
                case .node(.client(.endpoint(.start))):
                    log.withValue { $0.append(.start) }
                case let .node(.client(.endpoint(.transport(.delegate(.transmit(_, raw)))))):
                    if let packet = Packet(raw: raw), packet.packetType == .announce, packet.destinationHash == delivery {
                        let parsed = Announce.parse(payload: packet.payload, destinationHash: delivery,
                                                    contextFlagSet: packet.contextFlag, requiredStampValue: 8)
                        log.withValue { $0.append(.announced(stamp: parsed?.stamp)) }
                    }
                default:
                    break
                }
                return .none
            }
            AppFeature()
        }
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.date = .constant(now)
        $0.transportDate = .constant(now)
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.destinationStampStore = stamps
        $0.networkStampPolicy = .on
        $0.destinationStampGenerator = searches.generator
        $0.pathRequestStampGenerator = .liveValue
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

@MainActor
private func launchAndConnect(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.onLaunch)
    await store.receive { if case .node(.client(.endpoint(.start))) = $0 { return true }; return false }
    await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(tcpID, .tcp))))))
}

@MainActor
private func waitForAnnounce(_ log: LockIsolated<[Seen]>) async {
    for _ in 0..<500 where !log.value.contains(where: { if case .announced = $0 { return true }; return false }) {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
private func settle(_ store: TestStoreOf<AppFeature>) async {
    await store.send(.node(.client(.endpoint(.stop))))
    await store.skipReceivedActions(strict: false)
}

@MainActor @Test func theDestinationStampIsMinedOnceSavedAndRehydratedBeforeTheNextLaunchStarts() async throws {
    let db = try AppDatabase.makeInMemory()
    let stamps = DestinationStampStore.memory()
    let me = Identity()
    let delivery = LXMessage.deliveryHash(identityHash: me.hash)

    // --- First launch: no saved stamp ---
    let log1 = LockIsolated<[Seen]>([])
    let searches1 = Searches()
    let store1 = stampStore(db, identity: me, stamps: stamps, searches: searches1, log: log1, now: testNow)
    await launchAndConnect(store1)
    #expect(store1.state.node.client.endpoint.transport.stampDestinations, "the app stamps its announces")
    #expect(store1.state.node.client.endpoint.transport.stampPathRequests, "and its path requests")
    #expect(store1.state.node.client.endpoint.linkPlane.alwaysStampLinkRequests, "and every link request")
    await waitForAnnounce(log1)
    await settle(store1)

    #expect(!log1.value.contains(.rehydrate(delivery)))
    #expect(searches1.count.value == 1, "one search, at the first announce")
    let saved = try #require(stamps.load(delivery), "the mined stamp is saved")
    #expect(log1.value.contains(.announced(stamp: saved)), "the first announce carries it")
    #expect(!log1.value.contains(.announced(stamp: nil)), "and none went out without it")

    // --- Relaunch, 31 minutes later (past the announce governor's interval) ---
    let log2 = LockIsolated<[Seen]>([])
    let searches2 = Searches()
    let store2 = stampStore(db, identity: me, stamps: stamps, searches: searches2, log: log2,
                            now: testNow.addingTimeInterval(31 * 60))
    await launchAndConnect(store2)
    await waitForAnnounce(log2)
    await settle(store2)

    let rehydrateAt = try #require(log2.value.firstIndex(of: .rehydrate(delivery)))
    let startAt = try #require(log2.value.firstIndex(of: .start))
    #expect(rehydrateAt < startAt, "the stamp reaches Transport before any interface can come up")
    #expect(searches2.count.value == 0, "no search on a relaunch")
    #expect(log2.value.contains(.announced(stamp: saved)), "the relaunch's announce carries the saved stamp")
}
