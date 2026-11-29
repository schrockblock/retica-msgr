import Testing
import Foundation
import ComposableArchitecture
import GRDB
import ReTiCA
import ReTiCAInterfaces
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
    static func pair(on medium: AppMedium, bobPlatform: Phone.Platform = .iOS) async -> (world: AppWorld, alice: Phone, bob: Phone) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: false, platform: .mac, pushRegistered: false,
                                periodicSync: false, onLAN: medium == .lan, onHub: medium == .hub,
                                listens: medium == .listener)
        let bob = world.phone("bob", usesPropagationNode: false, platform: bobPlatform, pushRegistered: false, periodicSync: false,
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

    /// A dial of a phone whose app is not running is refused at once (ruling S31): its OS closed
    /// the listening port, so the SYN gets a reset, not silence. And a refused dial over Wi-Fi makes
    /// the next one avoid Wi-Fi (ReTiCA TCPConnection.swift:79-81, :123, :192-218; final review F-2).
    /// Alice's app is killed; for 60 s Bob's app redials her listener `TCPClientInterface
    /// .reconnectDelay` (5 s) after each failure (TCPClientInterface.swift:25-26, :207-221), its
    /// dials alternating between Wi-Fi and off Wi-Fi, starting on Wi-Fi:
    ///  - every Wi-Fi dial is refused when he makes it, none waits the connect timeout;
    ///  - Bob on a Mac (no interface but Wi-Fi): an off-Wi-Fi dial has no path and fails at once, so
    ///    his dials are 5 s apart and his Wi-Fi dials 10 s apart, and no dial times out;
    ///  - Bob on an iPhone: an off-Wi-Fi dial goes over cellular, which does not reach Alice's LAN
    ///    address, and fails at the 15 s connect timeout, so his Wi-Fi dials are 25 s apart.
    /// Reference redials on the same route every 5 s (RNS TCPInterface.py:80, :253-277). Steps of 1 s:
    /// out of phase with the 5 s backoff, so a refusal left for the world's next pass would start the
    /// next backoff late and show as a 6 s gap. Relaunched, Alice is reached by Bob's next Wi-Fi dial,
    /// within one Wi-Fi gap.
    @Test(arguments: [Phone.Platform.mac, .iOS])
    func aDialOfAPhoneWhoseAppIsNotRunningIsRefusedAtOnceAndTheNextAvoidsWiFi(bobOn platform: Phone.Platform) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: .listener, bobPlatform: platform)
            let mark = world.listenerDials(of: bob).count
            let routeMark = world.dialRoutes(of: bob, on: .listener).count
            let timeoutMark = world.dialTimeouts(of: bob, on: .listener).count
            await alice.kill()
            await world.advance(seconds: 60, step: 1)
            let made = Array(world.dialRoutes(of: bob, on: .listener).dropFirst(routeMark))
            let answered = Array(world.listenerDials(of: bob).dropFirst(mark))
            let timeouts = Array(world.dialTimeouts(of: bob, on: .listener).dropFirst(timeoutMark))
            let offWiFiWait: Duration = platform == .iOS ? .seconds(AppWorldTCP.connectTimeout) : .zero
            let backoff = TCPClientInterface.reconnectDelay

            #expect(made.count >= 4, "bob made \(made.count) dials of alice's listener in 60 s while her app was not running")
            #expect(made.enumerated().allSatisfy { $0.element.route == ($0.offset.isMultiple(of: 2) ? .any : .avoidWiFi) },
                    "bob's dials do not alternate Wi-Fi, off Wi-Fi: \(made.map(\.route))")
            let gaps = zip(made.dropFirst(), made).map { ($0.at - $1.at, $1.route) }
            #expect(!gaps.isEmpty && gaps.allSatisfy { $0.0 == ($0.1 == .any ? backoff : offWiFiWait + backoff) },
                    "bob's dials are not 5 s after a Wi-Fi dial and \(offWiFiWait + backoff) after an off-Wi-Fi one: \(gaps.map(\.0))")
            let wifi = made.filter { $0.route == .any }.map(\.at)
            let wifiGaps = zip(wifi.dropFirst(), wifi).map { $0 - $1 }
            #expect(!wifiGaps.isEmpty && wifiGaps.allSatisfy { $0 == .seconds(platform == .iOS ? 25 : 10) },
                    "bob's Wi-Fi dials of alice's listener are not \(platform == .iOS ? 25 : 10) s apart: \(wifiGaps)")
            #expect(answered.allSatisfy { !$0.accepted }, "a dial of alice's listener connected while her app was not running")
            // Every Wi-Fi dial was refused when made: none of them timed out.
            #expect(timeouts.allSatisfy { t in made.contains { $0.route == .avoidWiFi && t.dialedAt == $0.at } },
                    "a Wi-Fi dial of a phone whose app is not running waited out the connect timeout: \(timeouts)")
            if platform == .iOS {
                #expect(!timeouts.isEmpty && timeouts.allSatisfy { $0.failedAt - $0.dialedAt == .seconds(AppWorldTCP.connectTimeout) },
                        "bob's dials over cellular did not each wait out the connect timeout: \(timeouts)")
                #expect(answered.count == wifi.count + timeouts.count,
                        "the answered dials are the refused Wi-Fi ones and the timed-out cellular ones: \(answered.count) vs \(wifi.count) + \(timeouts.count)")
            } else {
                #expect(timeouts.isEmpty, "a Mac's dial off Wi-Fi waited: \(timeouts)")
                // A dial with no path never leaves the Mac: only the Wi-Fi ones reach Alice's port.
                #expect(answered.map(\.at) == wifi, "the dials that reached alice's port are not bob's Wi-Fi dials: \(answered.map(\.at)) vs \(wifi)")
            }
            #expect(bob.connectedInterfaces(on: .listener).isEmpty, "bob is up on alice's listener while her app is not running")

            alice.startNewProcess()
            await alice.open()
            let up = await world.advance(upTo: platform == .iOS ? 26 : 11) { !bob.connectedInterfaces(on: .listener).isEmpty }
            #expect(up, "bob's next Wi-Fi dial did not reach alice's relaunched listener within one Wi-Fi gap")
            #expect(world.dialRoutes(of: bob, on: .listener).last?.route == .any, "bob connected on a dial off Wi-Fi")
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

    // MARK: The cost readers

    /// The readers count what the app wrote: one full announce per interface it went on (Bob's path
    /// response to Alice's request is not one), each path request with a fresh tag once, with when it
    /// went, and every interface that came back up after a take and put-back.
    @Test(arguments: AppMedium.allCases)
    func theCostReadersCountWhatTheAppWrote(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            // Bob's rows in Alice's working set, as in every matrix cell.
            await alice.openChat(with: bob)
            await world.advance(seconds: 5)
            let mark = world.controlMark(of: alice)
            let bobMark = world.controlMark(of: bob)
            let interfaces = alice.connectedInterfaces(on: medium)
            #expect(!interfaces.isEmpty, "premise: alice is up on \(medium)")
            for id in interfaces.sorted(by: { $0.rawValue < $1.rawValue }) {
                await alice.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
            }
            await world.advance(seconds: 2)
            #expect(world.fullAnnounces(by: alice, since: mark) == interfaces.count,
                    "\(world.fullAnnounces(by: alice, since: mark)) full announces counted for \(interfaces.count) interfaces")
            #expect(world.fullAnnounceTimes(by: alice, since: mark).allSatisfy { $0.medium == medium })

            let firstAt = world.elapsed
            await alice.store.send(.node(.client(.endpoint(.transport(.requestPath(destinationHash: bob.address))))))
            await world.advance(seconds: 10)
            let secondAt = world.elapsed
            await alice.store.send(.node(.client(.endpoint(.transport(.requestPath(destinationHash: bob.address))))))
            await world.advance(seconds: 2)
            let requests = world.pathRequests(by: alice, for: bob.address, since: mark)
            #expect(requests.count == 2 && zip(requests, [firstAt, secondAt]).allSatisfy { $0 >= $1 && $0 - $1 <= .seconds(1) },
                    "path requests counted at \(requests), sent at \(firstAt) and \(secondAt)")
            #expect(world.pathRequests(by: alice, for: alice.address, since: mark).isEmpty)
            #expect(world.fullAnnounces(by: bob, since: bobMark) == 0, "bob's path responses were counted as full announces")

            let ups = world.interfaceUps(of: alice)
            await world.take(alice, offOf: medium)
            await world.advance(seconds: 2)
            await world.putBack(alice, onto: medium)
            let back = await world.advance(upTo: 30) { !alice.connectedInterfaces(on: medium).isEmpty }
            #expect(back, "premise: alice came back up on \(medium)")
            await world.advance(seconds: 2)
            #expect(world.interfaceUps(of: alice) - ups == alice.connectedInterfaces(on: medium).count,
                    "\(world.interfaceUps(of: alice) - ups) ups counted for \(alice.connectedInterfaces(on: medium).count) interfaces back up")
            await world.shutDown()
        }
    }

    /// `Phone.statusChanges` records each status a row takes as it is committed, with that instant:
    /// a row that says Stored for pickup from 2 s to 3 s inside one 5 s step is recorded at 2 s and
    /// back at 3 s, though a read after the step sees only the status it ended on.
    @Test func theStatusWatcherSeesAStatusHeldForLessThanAStep() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: .hub)
            await alice.openChat(with: bob)
            world.silence(bob, on: .hub)
            let hash = try await alice.send("watched", to: bob)
            await world.advance(seconds: 1)
            let start = world.elapsed
            let database = alice.database
            let clock = world.clock
            // Synchronous writes, so each commits at the clock instant its sleep woke at.
            func write(_ status: String) throws {
                try database.write { db in
                    try Message.where { $0.messageHash.eq(hash) }.update { $0.status = status }.execute(db)
                }
            }
            let flip = Task { @MainActor in
                try await clock.sleep(for: .seconds(2))
                try write(MessageStatus.propagated)
                try await clock.sleep(for: .seconds(1))
                try write(MessageStatus.sending)
            }
            await Task.megaYield()
            await world.advance(seconds: 5, step: 5)
            try await flip.value
            #expect(try await alice.status(of: hash) == MessageStatus.sending, "premise: the row ends the step sending")
            let changes = alice.statusChanges(of: hash).filter { $0.at >= start }
            let stored = changes.first { $0.status == MessageStatus.propagated }
            #expect(stored.map { $0.at - start } == .seconds(2), "Stored recorded at \(String(describing: stored.map { $0.at - start })), not 2 s: \(changes)")
            #expect(changes.last?.status == MessageStatus.sending && changes.last.map { $0.at - start } == .seconds(3),
                    "the return to sending recorded as \(changes)")
            await world.shutDown()
        }
    }

    /// The cost readers stamp what the app wrote with when it wrote it, whatever the step: the same
    /// scenario (Bob silenced on the medium 2 s before Alice sends him a short message, then 70 s)
    /// stepped 1 s at a time and 5 s at a time records the same path request and full announce times.
    /// Stamped with the carry time instead, the 5 s run would move each to the end of its step.
    @Test(arguments: AppMedium.allCases)
    func theCostReadersStampWhatTheAppWroteWithItsWriteTime(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            @MainActor func run(step: Int) async throws -> (requests: [Duration], announces: [Duration], grid: Duration) {
                let (world, alice, bob) = await Self.pair(on: medium)
                await alice.openChat(with: bob)
                await world.advance(seconds: 5)
                let mark = world.controlMark(of: alice)
                world.silence(bob, on: medium)
                await world.advance(seconds: 2)
                _ = try await alice.send("stamped", to: bob)
                // 2 s fine first, so the coarse steps' ends (send + 2 + 5k) miss the app's timers,
                // which run on whole retry waits from the send.
                await world.advance(seconds: 2)
                let grid = world.elapsed
                await world.advance(seconds: 70, step: step)
                let requests = world.pathRequests(by: alice, for: bob.address, since: mark)
                let announces = world.fullAnnounceTimes(by: alice, since: mark).map(\.at)
                await world.shutDown()
                return (requests, announces, grid)
            }
            let fine = try await run(step: 1)
            let coarse = try await run(step: 5)
            print("STAMPS \(medium) requests fine \(fine.requests) coarse \(coarse.requests) announces fine \(fine.announces) coarse \(coarse.announces)")
            #expect(!fine.requests.isEmpty, "premise: alice asked for no path to bob on \(medium)")
            // The test can tell write time from carry time only if some request falls inside a step.
            let insideAStep = fine.requests.contains { at in
                at > coarse.grid && (at - coarse.grid).components.seconds % 5 != 0
            }
            #expect(insideAStep, "premise: every request fell on a 5 s step's end: \(fine.requests), grid from \(coarse.grid)")
            #expect(coarse.requests == fine.requests,
                    "path requests stamped \(coarse.requests) in 5 s steps, \(fine.requests) in 1 s steps on \(medium)")
            #expect(coarse.announces == fine.announces,
                    "full announces stamped \(coarse.announces) in 5 s steps, \(fine.announces) in 1 s steps on \(medium)")
        }
    }

    // MARK: The listener's port and a new listen

    /// The listener moved to port 4343: Bob's entry dials 4242, so his dials are refused and he
    /// stays down while Alice listens on 4343; moved back, his redial connects.
    @Test func aListenerOnAnotherPortRefusesTheOldPort() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: .listener)
            await alice.store.send(.binding(.set(\.listenPort, 4343)))
            await alice.store.send(.connectTapped)
            let moved = await world.advance(upTo: 10) {
                alice.store.state.node.client.endpoint.tcpServer?.interface.port == 4343
                    && alice.store.state.node.client.endpoint.tcpServer?.interface.status == .listening
            }
            #expect(moved, "premise: alice's listener is not listening on 4343")
            let down = await world.advance(upTo: 10) { bob.connectedInterfaces(on: .listener).isEmpty }
            #expect(down, "bob's connection to the old port stayed up")
            let cameBack = await world.advance(upTo: 30) { !bob.connectedInterfaces(on: .listener).isEmpty }
            #expect(!cameBack, "bob's dial of 4242 connected while alice listens on 4343")

            await alice.store.send(.binding(.set(\.listenPort, 4242)))
            await alice.store.send(.connectTapped)
            let up = await world.advance(upTo: 30) { !bob.connectedInterfaces(on: .listener).isEmpty }
            #expect(up, "bob did not connect once alice listened on 4242 again")
            await world.shutDown()
        }
    }

    /// A second `listen` replaces the listener: Bob's connection is dropped under him, his redial
    /// connects to the new one, and Alice holds one connection from him, not two.
    @Test func aNewListenReplacesTheListener() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: .listener)
            let before = alice.connectedInterfaces(on: .listener)
            #expect(before.count == 1, "premise: alice holds one connection from bob")
            await alice.store.send(.node(.client(.endpoint(.tcpServer(.start)))))
            let dropped = await world.advance(upTo: 5) { bob.connectedInterfaces(on: .listener).isEmpty }
            #expect(dropped, "bob's connection outlived the listener that accepted it")
            let back = await world.advance(upTo: 20) { !bob.connectedInterfaces(on: .listener).isEmpty }
            #expect(back, "bob's redial did not reach the new listener")
            await world.advance(seconds: 2)
            let after = alice.connectedInterfaces(on: .listener)
            #expect(after.count == 1 && after != before, "alice holds \(after) after the new listen (before: \(before))")
            #expect(world.listenerConnections(of: alice, from: bob) == 1)
            await world.shutDown()
        }
    }

    // MARK: How a process ends

    /// Alice (the Mac app) has the chat with Bob open (so her Transport holds his route: he is a
    /// peer of interest), and past the destination store's flush her database holds it on
    /// `medium`. Neither her quit (`.terminating`, then the process ends, as the app target does
    /// it) nor a kill stops the endpoint, so nothing is culled and the row survives on every
    /// medium, the spawned ones too. Either way the OS closes her sockets: her hub socket is
    /// closed, Bob's dial of her listener goes down by the FIN, and her LAN peer at Bob goes by his
    /// peering timeout, as she sends no more datagrams.
    @Test(arguments: AppMedium.allCases, [false, true])
    func neitherAQuitNorAKillCullsAndThePeersSeeTheClose(on medium: AppMedium, killed: Bool) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            await world.advance(seconds: 12)
            #expect(await alice.storedRouteMedium(to: bob) == .some(medium),
                    "premise: alice's database holds her route to bob on \(medium)")
            #expect(alice.routeLearnedAt(to: bob) != nil, "premise: alice's Transport holds her route to bob")
            if killed { await alice.kill() } else { await alice.quit() }
            let stored = await alice.storedRouteMedium(to: bob)
            await world.advance(seconds: 5, step: 5)
            #expect(stored == .some(medium),
                    "the row on \(medium) is gone after \(killed ? "a kill" : "a quit"): \(String(describing: stored))")
            switch medium {
            case .hub:
                #expect(!alice.hubSocketOpen, "alice's hub socket is still open after \(killed ? "the kill" : "the quit")")
            case .listener:
                // 5 s after, well before his keepalive (29 s), so only the FIN ends it; his redials
                // are refused while her app is down.
                #expect(bob.connectedInterfaces(on: .listener).isEmpty,
                        "bob's dial of alice's listener stayed up after \(killed ? "the kill" : "the quit")")
            case .lan:
                let gone = await world.advance(upTo: 30) { bob.lanPeerCount == 0 }
                #expect(gone, "alice is still bob's LAN peer 30 s after \(killed ? "the kill" : "the quit")")
            }
            await world.shutDown()
        }
    }

    /// What the destination store still buffered when the process ends: past the flush Alice's
    /// database holds her route to Bob; Bob announces again, so the newer route is in her
    /// Transport and its save in the store's buffer (2 s flush); she quits or is killed at once.
    /// A kill loses it: 5 s later the database still holds the older route, as after a SIGKILL
    /// (under the old `kill()` the dead process's flush timer wrote the newer one after the kill,
    /// review of fix round 5, finding 1). Her Mac quit writes it: `.terminating` flushes the store
    /// before the process ends (AppFeature.swift:1843-1851).
    @Test(arguments: AppMedium.allCases, [false, true])
    func aQuitWritesWhatTheStoreBufferedAndAKillLosesIt(on medium: AppMedium, killed: Bool) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            await world.advance(seconds: 12)
            let older = await alice.storedRouteLearnedAt(to: bob)
            #expect(older != nil, "premise: alice's database holds a route to bob")
            await world.advance(seconds: 1)
            for id in bob.interfaces(on: medium) where bob.store.state.connectedInterfaces.contains(id) {
                await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
            }
            // The hub passes an announce on after a short random wait: 1 s steps, so the save is
            // at most 1 s old (inside the 2 s flush) when she is killed.
            await world.advance(upTo: 5) {
                guard let learned = alice.routeLearnedAt(to: bob), let older else { return false }
                return learned.timeIntervalSince(older) > 0.5
            }
            let newer = alice.routeLearnedAt(to: bob)
            let buffered = await alice.storedRouteLearnedAt(to: bob)
            #expect(newer.map { n in older.map { n.timeIntervalSince($0) > 0.5 } ?? false } ?? false,
                    "premise: alice learned a newer route to bob (\(String(describing: newer)) after \(String(describing: older)))")
            #expect(buffered == older, "premise: the newer route's save is still buffered: stored \(String(describing: buffered))")
            if killed { await alice.kill() } else { await alice.quit() }
            await world.advance(seconds: 5, step: 1)
            let after = await alice.storedRouteLearnedAt(to: bob)
            if killed {
                #expect(after == older,
                        "the killed process's buffered save was written after the kill: stored \(String(describing: after)), was \(String(describing: older)), buffered \(String(describing: newer))")
            } else {
                // The date column is stored to the millisecond.
                #expect(after.map { a in newer.map { abs(a.timeIntervalSince($0)) < 0.002 } ?? false } ?? false,
                        "the quit did not write the buffered save: stored \(String(describing: after)), buffered \(String(describing: newer))")
            }
            #expect(alice.commitsSinceProcessEnded == [],
                    "the database took commits after the process ended: \(String(describing: alice.commitsSinceProcessEnded))")
            await world.shutDown()
        }
    }

    /// The guard behind every relaunch (`Phone.startNewProcess` checks `commitsSinceProcessEnded`):
    /// a write that reaches a phone's database after its process ended is seen, from the instant it
    /// ended, the kill's own teardown and settle included. After a kill with a save still buffered
    /// nothing is counted. A write made on purpose inside the kill's settle, standing for a dead
    /// process's leaked work, is counted (review of fix round 6, finding 3; the mark's place, review
    /// of fix round 7, minor 1), and so is one made after the kill.
    @Test func aWriteAfterTheProcessEndedIsSeen() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: .lan)
            await alice.openChat(with: bob)
            await world.advance(seconds: 12)
            await world.advance(seconds: 1)
            for id in bob.interfaces(on: .lan) where bob.store.state.connectedInterfaces.contains(id) {
                await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
            }
            await world.settle()
            let database = alice.database
            alice.duringKillSettle = {
                try? await database.write { db in
                    try db.execute(sql: "UPDATE \(LearnedDestinationRow.tableName) SET learnedAt = learnedAt")
                }
            }
            await alice.kill()
            await world.advance(seconds: 5, step: 1)
            #expect(alice.commitsSinceProcessEnded?.count == 1,
                    "a write inside the kill's settle was not seen: \(String(describing: alice.commitsSinceProcessEnded))")
            try await alice.database.write { db in
                try db.execute(sql: "UPDATE \(LearnedDestinationRow.tableName) SET learnedAt = learnedAt")
            }
            #expect(alice.commitsSinceProcessEnded?.count == 2,
                    "a write after the process ended was not seen: \(String(describing: alice.commitsSinceProcessEnded))")
            await world.shutDown()
        }
    }

    /// A listening app's accepted connections are numbered from 1 in each process, as the live
    /// listener's are (ReTiCA TCPListener.swift:140, :219-220): Bob's dial is `tcpserver:1`, and
    /// after Alice's app is killed and relaunched his redial is `tcpserver:1` again.
    @Test func aRelaunchedListenerNumbersItsConnectionsFromOne() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: .listener)
            #expect(alice.connectedInterfaces(on: .listener).map(\.rawValue) == ["tcpserver:1"],
                    "premise: bob's dial is alice's first accepted connection")
            await alice.kill()
            await world.advance(seconds: 5, step: 5)
            alice.startNewProcess()
            await alice.open()
            // Bob (an iPhone) was refused over Wi-Fi at +5 s, so his next dial went over cellular and
            // timed out; his next Wi-Fi dial is 25 s after the refusal (`WorldSocket.open`, F-2).
            let up = await world.advance(upTo: 30) { !alice.connectedInterfaces(on: .listener).isEmpty }
            #expect(up, "bob's redial did not reach alice's relaunched listener")
            #expect(alice.connectedInterfaces(on: .listener).map(\.rawValue) == ["tcpserver:1"],
                    "the relaunched listener numbered bob's connection \(alice.connectedInterfaces(on: .listener).map(\.rawValue))")
            await world.shutDown()
        }
    }

    // MARK: Suppressed announces

    /// Bob's announces on a medium are suppressed, quiet ones too: they never reach Alice (her route
    /// is not renewed) and are counted; on a direct medium his path response to her request is lost
    /// too, and goes once path responses are allowed again.
    @Test(arguments: AppMedium.allCases)
    func aSuppressedFullAnnounceIsLostButAPathResponseGoes(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            await world.advance(seconds: 5)
            world.suppressFullAnnounces(of: bob, on: medium, quietToo: true)
            let learned = alice.routeLearnedAt(to: bob)
            #expect(learned != nil, "premise: alice holds a route to bob")
            for id in bob.connectedInterfaces(on: medium).sorted(by: { $0.rawValue < $1.rawValue }) {
                await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
            }
            await world.advance(seconds: 3)
            #expect(world.suppressedAnnounces(of: bob) >= 1, "no announce of bob's was suppressed")
            #expect(alice.routeLearnedAt(to: bob) == learned, "a suppressed announce renewed alice's route")
            if medium != .hub {
                await alice.store.send(.node(.client(.endpoint(.transport(.requestPath(destinationHash: bob.address))))))
                let early = await world.advance(upTo: 10) { alice.routeLearnedAt(to: bob) != learned }
                #expect(!early, "bob's path response reached alice on \(medium) while quiet announces were suppressed")
                world.allowPathResponses(of: bob, on: medium)
                await alice.store.send(.node(.client(.endpoint(.transport(.requestPath(destinationHash: bob.address))))))
                let answered = await world.advance(upTo: 10) { alice.routeLearnedAt(to: bob) != learned }
                #expect(answered, "bob's path response did not reach alice on \(medium)")
            }
            await world.shutDown()
        }
    }

    /// Bob's quiet announces (context PATH_RESPONSE: the app's governed re-announce on an interface
    /// that had a full one within 30 minutes) are lost while `quietToo` holds, and recorded as quiet;
    /// on a direct medium Alice's route is not renewed by them. Once path responses are allowed his
    /// quiet announce goes (on a direct medium it renews her route), and his full one is still lost,
    /// recorded as full. The premise of every `Unannounced` matrix cell rests on both halves.
    /// The hub and the listener only: those are TCP client slots of the app's node list, where the
    /// app consents to quiet announces (`AnnounceGovernorSettings`, `.setQuietAnnouncesAllowed`); on
    /// the LAN its governed announce is always full, so a quiet frame there is only an answer to a
    /// path request, which `aSuppressedFullAnnounceIsLostButAPathResponseGoes` covers.
    @Test(arguments: [AppMedium.hub, .listener])
    func quietAnnouncesAreLostUntilPathResponsesAreAllowedAndFullOnesStayLost(on medium: AppMedium) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.pair(on: medium)
            await alice.openChat(with: bob)
            await world.advance(seconds: 5)
            let interfaces = bob.connectedInterfaces(on: medium).sorted(by: { $0.rawValue < $1.rawValue })
            #expect(!interfaces.isEmpty, "premise: bob is up on \(medium)")
            world.suppressFullAnnounces(of: bob, on: medium, quietToo: true)
            let learned = alice.routeLearnedAt(to: bob)
            #expect(learned != nil, "premise: alice holds a route to bob")

            // His governed re-announce: quiet, as each interface had a full one within 30 minutes.
            for id in interfaces { await bob.store.send(.node(.client(.announceDeliveryOnInterface(id)))) }
            await world.advance(seconds: 3)
            let quietLost = world.suppressedAnnounceFrames(of: bob)
            #expect(quietLost.contains { $0.quiet && $0.medium == medium },
                    "no quiet announce of bob's was lost on \(medium): \(quietLost.map { "\($0.quiet ? "quiet" : "full")@\($0.at)" })")
            if medium != .hub {
                #expect(alice.routeLearnedAt(to: bob) == learned, "a suppressed quiet announce renewed alice's route on \(medium)")
            }

            world.allowPathResponses(of: bob, on: medium)
            let before = world.suppressedAnnounceFrames(of: bob).count
            for id in interfaces { await bob.store.send(.node(.client(.announceDeliveryOnInterface(id)))) }
            await world.advance(seconds: 3)
            let afterQuiet = Array(world.suppressedAnnounceFrames(of: bob).dropFirst(before))
            #expect(afterQuiet.isEmpty, "a quiet announce of bob's was lost after path responses were allowed: \(afterQuiet.count)")
            if medium != .hub {
                #expect(alice.routeLearnedAt(to: bob) != learned, "bob's quiet announce did not reach alice on \(medium) once allowed")
            }

            let beforeFull = world.suppressedAnnounceFrames(of: bob).count
            for id in interfaces { await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id)))) }
            await world.advance(seconds: 3)
            let fullLost = Array(world.suppressedAnnounceFrames(of: bob).dropFirst(beforeFull))
            #expect(!fullLost.isEmpty && fullLost.allSatisfy { !$0.quiet && $0.medium == medium },
                    "bob's full announce was not lost (as full) on \(medium) after path responses were allowed: \(fullLost.count)")
            await world.shutDown()
        }
    }

    // MARK: The push hub and a socket closed under silence

    /// Bob (an iPhone registered for pushes, on the hub only) backgrounds, and his app closes its hub
    /// socket. When he can reach the hub the FIN does, and what the hub writes for him from then on
    /// is pushed. When he was silenced on the hub first (he left the Wi-Fi), the FIN is lost: the
    /// hub's end lingers until its own keepalive gives up, 24 s after the cut (the hub wrote into it),
    /// and only what the hub writes after that is pushed (see `AppWorld.recordPush`).
    @Test(arguments: [false, true])
    func aClosedSocketIsPushedForOnceTheHubsEndKnowsItClosed(silenced: Bool) async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", usesPropagationNode: false, platform: .mac, pushRegistered: false,
                                    periodicSync: false, onLAN: false)
            let bob = world.phone("bob", usesPropagationNode: false, platform: .iOS, pushRegistered: true,
                                  periodicSync: false, onLAN: false)
            let hub = world.hub()
            await hub.start()
            await alice.open()
            await bob.open()
            await alice.waitUntilLaunched()
            await bob.waitUntilLaunched()
            let introduced = await world.advance(upTo: 60) {
                guard await alice.knowsPath(to: bob.address) else { return false }
                return await bob.knowsPath(to: alice.address)
            }
            #expect(introduced, "premise: alice and bob never learned each other on the hub")
            await world.advance(seconds: 10)
            await bob.registerForPush(bindsPathResponses: false)
            await alice.openChat(with: bob)
            await world.advance(seconds: 30, step: 5)

            if silenced { world.silence(bob, on: .hub) }
            let cutAt = world.elapsed
            await bob.background()
            let closed = await world.advance(upTo: 10) { !bob.hubSocketOpen }
            #expect(closed, "premise: bob's backgrounded app did not close its hub socket")
            _ = try await alice.send("pushed?", to: bob)
            if silenced {
                let early = await world.advance(upTo: AppWorldTCP.userTimeout - 1 - Int((world.elapsed - cutAt).components.seconds)) {
                    !world.pushesWaiting(for: bob).isEmpty
                }
                #expect(!early, "the hub pushed for bob \(world.elapsed - cutAt) after the cut, before its own end died")
                let pushed = await world.advance(upTo: 60) { !world.pushesWaiting(for: bob).isEmpty }
                #expect(pushed, "the hub never pushed for bob after its end died")
                #expect(world.elapsed - cutAt >= .seconds(AppWorldTCP.userTimeout),
                        "pushed \(world.elapsed - cutAt) after the cut")
            } else {
                let pushed = await world.advance(upTo: 5) { !world.pushesWaiting(for: bob).isEmpty }
                #expect(pushed, "the hub did not push for bob within 5 s of the send although his FIN reached it")
            }
            await world.shutDown()
        }
    }

    // MARK: Changing network

    /// After a change of network, a hub dial the app makes itself (a backgrounded iPhone closed its
    /// socket and redials when opened) goes over cellular at once, with no connect timeout.
    @Test func aRedialTheAppMakesAfterAChangeOfNetworkGoesOverCellular() async throws {
        try await withMainSerialExecutor {
            let (world, _, bob) = await Self.pair(on: .hub)
            world.changeNetwork(bob)
            await bob.background()
            let closed = await world.advance(upTo: 10) { !bob.hubSocketOpen }
            #expect(closed, "premise: bob's backgrounded app did not close its hub socket")
            await world.advance(seconds: 5)
            await bob.foreground()
            let up = await world.advance(upTo: 5) { bob.hubInterfaceUp }
            #expect(up, "bob's redial after the change of network did not connect within 5 s")
            #expect(world.dialTimeouts(of: bob, on: .hub).isEmpty, "a dial of bob's waited out the connect timeout")
            await world.shutDown()
        }
    }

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
