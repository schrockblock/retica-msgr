import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
@testable import ReTiCAMsgrCore

// The harness tests for AppWorld's media and their faults (`AppMedium`: the hub, a phone's TCP
// listener, the LAN), as ReTiCA's MessagingWorldMediaTests are for MessagingWorld's. Each is
// parameterised over the media, so a new medium costs one list entry. They test the world, not
// the app: what each fault does to the interfaces and what the world carries.

@MainActor
@Suite(.serialized)
struct AppWorldMediaTests {
    /// Alice and Bob on `medium` only, launched and introduced (each knows a path to the other).
    /// On the listener Alice listens and Bob dials her. Neither uses a propagation node, neither is
    /// registered for pushes, and neither runs the periodic sync.
    static func pair(on medium: AppMedium) async -> (world: AppWorld, alice: Phone, bob: Phone) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: false, platform: .mac, pushRegistered: false,
                                periodicSync: false, onLAN: medium == .lan, onHub: medium == .hub,
                                listens: medium == .listener)
        let bob = world.phone("bob", usesPropagationNode: false, pushRegistered: false, periodicSync: false,
                              onLAN: medium == .lan, onHub: medium == .hub,
                              dialsListenerOf: medium == .listener ? "alice" : nil)
        let hub = world.hub()
        await hub.start()
        // Each app registers at its first interface: on the listener that is Bob's dial of Alice,
        // so both are opened before either waits.
        await alice.open()
        await bob.open()
        await alice.waitUntilLaunched()
        await bob.waitUntilLaunched()
        let introduced = await world.advance(upTo: 60) {
            guard await alice.knowsPath(to: bob.address) else { return false }
            return await bob.knowsPath(to: alice.address)
        }
        #expect(introduced, "premise: alice and bob never learned each other on \(medium)")
        return (world, alice, bob)
    }

    /// Alice opens the chat, sends `text`, and waits up to `seconds` for her row to show Delivered.
    /// Returns whether it did.
    static func sendAndWait(_ world: AppWorld, _ alice: Phone, _ bob: Phone, _ text: String,
                            seconds: Int = 30) async throws -> Bool {
        if alice.store.state.openPeerHex != bob.address.hexString { await alice.openChat(with: bob) }
        let hash = try await alice.send(text, to: bob)
        return try await world.advance(upTo: seconds) { try await alice.status(of: hash) == MessageStatus.delivered }
    }

    static func appMedium(_ route: Phone.RouteMedium?) -> AppMedium? {
        switch route {
        case .hub?: .hub
        case .lan?: .lan
        case .listener?: .listener
        case nil: nil
        }
    }

    // MARK: Carrying

    /// On each medium alone, Alice's route to Bob is on it, her message shows Delivered, and it
    /// reached Bob's app by that medium, once.
    @Test(arguments: AppMedium.allCases)
    func twoPhonesExchangeAMessage(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            #expect(Self.appMedium(await alice.routeMedium(to: bob)) == medium, "alice's route to bob is not on \(medium)")
            let mark = world.arrivalMark(of: bob)
            let delivered = try await Self.sendAndWait(world, alice, bob, "hello on \(medium)")
            #expect(delivered, "alice's message on \(medium) never showed Delivered")
            #expect(world.arrivalMedia(of: bob, since: mark) == [medium])
            #expect(world.heard(by: bob, on: medium) > 0)
            #expect(try await bob.rows(withBody: "hello on \(medium)").count == 1)
            await world.shutDown()
        }
    }

    // MARK: Take and put back

    /// Alice taken off a medium: her interfaces there go down at once, and stay down for 20 s
    /// (every dial refused, a stopped listener not restarted). Put back, they come up within 15 s
    /// and a message arrives by that medium.
    @Test(arguments: AppMedium.allCases)
    func aPhoneTakenOffReportsItDown(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            #expect(!alice.connectedInterfaces(on: medium).isEmpty, "premise: alice is up on \(medium)")
            await world.take(alice, offOf: medium)
            #expect(alice.connectedInterfaces(on: medium).isEmpty, "alice is still up on \(medium) after the take")
            // On the listener Bob's dials are refused while Alice does not listen, so his end stays
            // down too. (A LAN peer of hers at Bob lasts until his peering timeout; the hub's end is
            // the hub.)
            let cameBack = await world.advance(upTo: 20) {
                !alice.connectedInterfaces(on: medium).isEmpty
                    || (medium == .listener && !bob.connectedInterfaces(on: medium).isEmpty)
            }
            #expect(!cameBack, "alice (or bob, toward her listener) came back up on \(medium) while she was off it")

            await world.putBack(alice, onto: medium)
            let up = await world.advance(upTo: 15) { !alice.connectedInterfaces(on: medium).isEmpty }
            #expect(up, "alice did not come back up on \(medium) within 15 s of the put-back")
            let mark = world.arrivalMark(of: bob)
            let delivered = try await Self.sendAndWait(world, alice, bob, "back on \(medium)")
            #expect(delivered, "alice's message after the put-back never showed Delivered")
            #expect(world.arrivalMedia(of: bob, since: mark) == [medium])
            await world.shutDown()
        }
    }

    // MARK: Silence and restore

    /// Bob silenced on a medium: nothing reaches him there, while his interfaces stay up until the
    /// medium's own timeout, and then go at both ends (TCP: the keepalive, 23 s still up, 30 s gone;
    /// LAN: the peering timeout, 20 s still up, 27 s gone). On the hub the other end is the hub,
    /// which is never told, so only Bob's end is checked.
    @Test(arguments: AppMedium.allCases)
    func aSilencedPhoneIsNotHeardAndGoesDownOnlyAtTheMediumsTimeout(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await world.advance(seconds: 30, step: 5)
            let heard = world.heard(by: bob, on: medium)
            world.silence(bob, on: medium)
            let silencedAt = world.elapsed
            await alice.store.send(.announceTapped)
            let (stillUpAt, goneBy) = AppWorld.silentLifetime(medium)
            await world.advance(seconds: stillUpAt, step: 1)
            #expect(world.heard(by: bob, on: medium) == heard, "bob was reached on \(medium) while silenced")
            #expect(!bob.connectedInterfaces(on: medium).isEmpty, "bob's \(medium) interface went before the timeout")
            if medium != .hub {
                #expect(!alice.connectedInterfaces(on: medium).isEmpty, "alice's \(medium) interface to bob went before the timeout")
            }
            let gone = await world.advance(upTo: goneBy - stillUpAt) {
                bob.connectedInterfaces(on: medium).isEmpty && (medium == .hub || alice.connectedInterfaces(on: medium).isEmpty)
            }
            #expect(gone, "the \(medium) interfaces were still up \(world.elapsed - silencedAt) after the silence began")
            await world.shutDown()
        }
    }

    /// Bob silenced for 10 s, then restored: nothing reached him meanwhile; afterwards he is heard
    /// again and a message arrives by that medium.
    @Test(arguments: AppMedium.allCases)
    func aRestoredPhoneIsHeardAgain(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            let heard = world.heard(by: bob, on: medium)
            world.silence(bob, on: medium)
            await alice.store.send(.announceTapped)
            await world.advance(seconds: 10)
            #expect(world.heard(by: bob, on: medium) == heard, "bob was reached on \(medium) while silenced")
            world.restore(bob, on: medium)
            await world.advance(seconds: 5)
            let mark = world.arrivalMark(of: bob)
            let delivered = try await Self.sendAndWait(world, alice, bob, "restored on \(medium)")
            #expect(delivered, "alice's message after the restore never showed Delivered")
            #expect(world.heard(by: bob, on: medium) > heard, "bob was not heard again on \(medium)")
            #expect(world.arrivalMedia(of: bob, since: mark) == [medium])
            await world.shutDown()
        }
    }

    // MARK: Dials

    /// Bob silenced on a TCP medium for 70 s: his connection dies of its keepalive and his app's
    /// redials into the silent network each wait the connect timeout (15 s) and fail; none
    /// connects. Restored, his next redial connects.
    @Test(arguments: [AppMedium.hub, .listener])
    func aRedialIntoASilentNetworkWaitsTheConnectTimeout(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, _, bob) = await Self.pair(on: medium)
            world.silence(bob, on: medium)
            await world.advance(seconds: 70, step: 1)
            let timeouts = world.dialTimeouts(of: bob, on: medium)
            #expect(!timeouts.isEmpty, "no dial of bob's on \(medium) waited and timed out")
            for timeout in timeouts {
                #expect(timeout.failedAt - timeout.dialedAt == .seconds(AppWorldTCP.connectTimeout),
                        "a dial waited \(timeout.failedAt - timeout.dialedAt), not the connect timeout")
            }
            #expect(bob.connectedInterfaces(on: medium).isEmpty, "bob connected on \(medium) while silenced")
            world.restore(bob, on: medium)
            let up = await world.advance(upTo: 25) { !bob.connectedInterfaces(on: medium).isEmpty }
            #expect(up, "bob's redial did not connect on \(medium) after the restore")
            await world.shutDown()
        }
    }

    // MARK: Flapping

    /// Bob silenced and restored every 10 s for 40 s: in each off window nothing reaches him on
    /// the medium (counted from before Alice's announce in it); after it a message arrives.
    @Test(arguments: AppMedium.allCases)
    func flappingSilencesEveryOffWindow(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            for window in 0..<2 {
                let heard = world.heard(by: bob, on: medium)
                world.silence(bob, on: medium)
                await alice.store.send(.announceTapped)
                await world.advance(seconds: 10)
                #expect(world.heard(by: bob, on: medium) == heard, "off window \(window): bob was reached on \(medium)")
                world.restore(bob, on: medium)
                await world.advance(seconds: 10)
            }
            let delivered = try await Self.sendAndWait(world, alice, bob, "after the flap on \(medium)")
            #expect(delivered, "alice's message after the flap never showed Delivered")
            await world.shutDown()
        }
    }

    // MARK: Changing network

    /// Alice on the hub, the LAN and her listener (Bob dials it), moves to cellular. Her hub
    /// interface is still up at 23 s, drops by 30 s (the keepalive; she wrote an announce after the
    /// change, so 24 s), and her app's redial connects by 45 s. Bob evicts her LAN peer by 27 s. The
    /// listener connection dies at both ends by 30 s, and Bob's redials of her listener time out.
    @Test func changingNetworkCutsEveryWiFiConnectionAndRedialsTheHub() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", usesPropagationNode: false, platform: .mac, pushRegistered: false,
                                    periodicSync: false, onLAN: true, listens: true)
            let bob = world.phone("bob", usesPropagationNode: false, pushRegistered: false, periodicSync: false,
                                  onLAN: true, dialsListenerOf: "alice")
            let hub = world.hub()
            await hub.start()
            await alice.open()
            await bob.open()
            await alice.waitUntilLaunched()
            await bob.waitUntilLaunched()
            let premise = await world.advance(upTo: 30) {
                !alice.connectedInterfaces(on: .lan).isEmpty && !alice.connectedInterfaces(on: .listener).isEmpty
                    && alice.hubInterfaceUp
            }
            #expect(premise, "premise: alice is up on the hub, the LAN and her listener")
            await world.advance(seconds: 30, step: 5)

            let acceptedBefore = hub.dials(from: alice).filter(\.accepted).count
            world.changeNetwork(alice)
            let changedAt = world.elapsed
            await alice.store.send(.announceTapped)
            #expect(alice.networkPath.current == .cellular)
            await world.advance(seconds: 23, step: 1)
            #expect(alice.hubInterfaceUp, "alice's hub interface went before the keepalive")
            let dropped = await world.advance(upTo: 7) { !alice.hubInterfaceUp }
            #expect(dropped, "alice's hub interface was still up \(world.elapsed - changedAt) after the change")
            // An end that wrote nothing since the change (Bob's dial) dies at 29 s.
            let left = 30 - Int((world.elapsed - changedAt).components.seconds)
            if left > 0 { await world.advance(seconds: left, step: 1) }
            #expect(bob.connectedInterfaces(on: .lan).isEmpty && alice.connectedInterfaces(on: .lan).isEmpty,
                    "the LAN peers were still up \(world.elapsed - changedAt) after the change")
            #expect(bob.connectedInterfaces(on: .listener).isEmpty && alice.connectedInterfaces(on: .listener).isEmpty,
                    "the listener connection was still up \(world.elapsed - changedAt) after the change")
            let redialed = await world.advance(upTo: 10) { alice.hubInterfaceUp }
            #expect(redialed, "alice's app did not redial the hub over cellular by \(world.elapsed - changedAt)")
            #expect(hub.dials(from: alice).filter(\.accepted).count == acceptedBefore + 1)
            await world.advance(seconds: 30, step: 1)
            #expect(!world.dialTimeouts(of: bob, on: .listener).isEmpty, "no redial of bob's to alice's listener timed out")
            #expect(bob.connectedInterfaces(on: .listener).isEmpty, "bob reached alice's listener after she left the Wi-Fi")
            await world.shutDown()
        }
    }
}
