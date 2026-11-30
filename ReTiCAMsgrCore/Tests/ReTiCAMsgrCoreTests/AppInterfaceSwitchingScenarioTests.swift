import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
@testable import ReTiCAMsgrCore

// A Mac and an iPhone on the same Wi-Fi and on the push hub: does a message move off a LAN path
// that stopped working? Includes the reported bug: a stale AutoInterface path to a sleeping phone
// does not fall back to the push hub.
//
// Sender: Alice's Mac (`platform: .mac, onLAN: true`): connected, AutoInterface on, never stopped.
// Recipient: Bob's iPhone (`platform: .iOS, onLAN: true`), registered for pushes unless a scenario
// says otherwise. Both with `periodicSync: false`. Assertions are what each person sees: the
// status of Alice's row, and Bob's message row, once.
//
// Alice opens the chat while Bob is on the LAN, as a person in a conversation has it open. So the
// chat's Send gate already admits Bob, and opening the chat makes no path request
// (`pathRequestIfUnreachable`, AppFeature.swift:765-769, fires only for a peer outside the gate).
// The gate never shrinks when an interface goes (`reachablePeers` is only inserted into, at
// AppFeature.swift:2813, 4143, 5263), so Send stays enabled on a stale LAN route, and leaving and
// reopening the chat after the eviction makes no path request either (seen in a throwaway run:
// the route stayed stranded, the gate still admitted Bob).
//
// What "the phone goes to sleep" is here: `Phone.background()` sends the real `.backgrounded`,
// which on iOS stops AutoInterface at once (`.auto(.stop)`, AppFeature+AutoInterface.swift:133-137)
// and, with nothing in flight, closes the hub socket (AppFeature.swift:1781-1783). Alice's Mac is
// told nothing and evicts Bob's LAN peer 20-27 s later (AppWorldLANTests).
//
// The three app behaviours that can change what a person sees, recorded per scenario in the
// MEASURE lines and the report:
//  (a) the app syncs from the propagation node on every TCP-client connect
//      (AppFeature.swift:2021-2026; `interfaceConnectSyncs` true for `tcp:`, :342-346);
//  (b) `pathRequestIfUnreachable` on opening a chat (above): not reached in these scenarios;
//  (c) the hub's "propagated" push for a message the node stores (rns-push interface.py:397-399,
//      dispatcher.py:147-151), modelled ON in AppWorld (`propagatedPushesEnabled`); it wakes a
//      backgrounded iPhone (`.pushWake`: redial, and so (a)) and makes a foreground one sync.
//
// IS-1, the library's finding (ReTiCA InterfaceSwitchingTests), was the app manifestation here;
// it is fixed (see the note in the suite), and these expectations are no longer wrapped.

@MainActor
@Suite(.serialized)
struct AppInterfaceSwitchingScenarioTests {
    /// How long the phone has been asleep (or off the LAN) when Alice sends.
    enum Since: String, CaseIterable, CustomTestStringConvertible, Sendable {
        /// Alice sends the moment it happens: her Mac still holds Bob's LAN peer for 20-27 s.
        case justNow
        /// Alice sends a minute later: her Mac has evicted Bob's LAN peer, so the route is stranded.
        case longEnoughToBeEvicted
        var testDescription: String { rawValue }
    }

    /// What the push hub does besides pushing packets. What the hub host actually runs is
    /// unverified; the two binding rules below are the two rns-push versions that exist.
    enum HubSetup: String, CaseIterable, CustomTestStringConvertible, Sendable {
        /// The store watcher is on ((c)), and the hub binds a phone only on a FULL announce, as
        /// rns-push origin/main and rns-1.6 (b841395) do (`received_announce`, service.py:171-183;
        /// no `binds_path_responses`). So the registered app announces in full on every reconnect
        /// (ruling R9, AnnounceGovernorSettings.swift:86-99), and the world's hub (a ReTiCA relay,
        /// AppWorld.swift:123) passes that announce on.
        case watchesStore
        /// The store watcher is on, and the hub binds on a quiet announce too (`binds_path_responses`,
        /// rns-push 4338d7e, on local main c2b4282 only): the app's reconnect announce is quiet and
        /// stops at the hub.
        case watchesStoreBindsQuietAnnounces
        /// No store watcher: nothing tells a sleeping phone the node holds a message for it.
        case noStoreWatcher
        var testDescription: String { rawValue }
    }

    // IS-1 (was): these scenarios carried 28 `withKnownIssue` wrappers (one per failing
    // expectation) while ReTiCA kept a route whose interface went and its router resent on it. Fixed
    // in ReTiCA fix/stale-route (Transport culls a departed spawned interface's routes and reports
    // them; the LXMF router checks the path at every attempt, asks at once with none, drops and
    // rediscovers after two attempts on one path, and sends when the path arrives). With the fix
    // every wrapper surfaced; they are plain expectations now, and each fails on ReTiCA 7d4e300.

    /// Slack on the push bound for what follows a push before the person sees it: the woken app's
    /// redial and the hand-in of the pushed packet (Bob's row), and then the proof's way back across
    /// the hub (Alice's Delivered). Reference's push bound covers only the push itself
    /// (final review F6). In the world the wake, dial and carriage take no virtual time beyond the
    /// world's step, so 5 s (one `probeSafeStep`) is the margin, not a measured value.
    static let afterThePush: Duration = .seconds(5)

    /// The world: Alice's Mac and Bob's iPhone on one LAN, the hub and the propagation node.
    /// `bobStartsOffLAN`: Bob's phone is away from the Wi-Fi from launch. Bob registers for pushes
    /// over his connection when `bobRegistered`; the hub binds on full announces only (rns-push
    /// b841395) unless `bindsQuietAnnounces`.
    private static func net(bobRegistered: Bool = true, bobStartsOffLAN: Bool = false,
                            bindsQuietAnnounces: Bool = false)
        async -> (world: AppWorld, alice: Phone, bob: Phone)
    {
        let world = AppWorld()
        world.pushHubBindsQuietAnnounces = bindsQuietAnnounces
        let alice = world.phone("alice", platform: .mac, periodicSync: false, onLAN: true)
        let bob = world.phone("bob", platform: .iOS, pushRegistered: bobRegistered, periodicSync: false,
                              onLAN: true)
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        if bobStartsOffLAN { world.leaveLAN(bob) }
        await alice.launch()
        await bob.launch()
        if bobRegistered {
            // The hub passes an announce on after a short random wait.
            await world.advance(seconds: 10)
            await bob.registerForPush(bindsPathResponses: bindsQuietAnnounces)
        }
        return (world, alice, bob)
    }

    /// Premise of every stale-path scenario: Alice's route to Bob is on the LAN, both are on the hub,
    /// and Alice has the chat open with Send enabled.
    private static func onTheLANWithTheChatOpen(_ world: AppWorld, _ alice: Phone, _ bob: Phone) async {
        let onLAN = await world.advance(upTo: 30) { await alice.routeMedium(to: bob) == .lan }
        #expect(onLAN, "premise: alice's route to bob never went onto the LAN")
        #expect(alice.hubInterfaceUp && bob.hubInterfaceUp, "premise: both on the hub")
        #expect(alice.lanPeerCount == 1 && bob.lanPeerCount == 1, "premise: each the other's LAN peer")
        await alice.openChat(with: bob)
        #expect(await alice.routeMedium(to: bob) == .lan, "premise: opening the chat moved the route")
    }

    /// Bob's phone goes to sleep: the app goes to the background, stops its LAN and closes its hub
    /// socket. With `.longEnoughToBeEvicted`, a minute passes and Alice's Mac has evicted his LAN
    /// peer: the route she holds is stranded.
    private static func bobSleeps(_ world: AppWorld, _ alice: Phone, _ bob: Phone, _ since: Since) async {
        let heardFromBob = world.lanDatagramsReceived(by: alice, from: bob)
        await bob.background()
        #expect(bob.lanPeerCount == 0, "bob's backgrounded iPhone still holds LAN peers")
        let closed = await world.advance(upTo: 30) { bob.hubSocketIsClosed }
        #expect(closed, "bob's app never closed its hub connection")
        if since == .longEnoughToBeEvicted {
            // The premise is the eviction (and the LAN route before he slept, checked by
            // `onTheLANWithTheChatOpen`); the route is then culled (was IS-1).
            let evicted = await world.advance(upTo: 40) { alice.lanPeerCount == 0 }
            #expect(evicted, "alice's Mac still holds bob's LAN peer 40 s after his phone slept")
            await world.advance(seconds: 20)
            await Self.expectRouteCulled(alice, bob)
        } else {
            #expect(alice.lanPeerCount == 1, "premise: alice's Mac still holds bob's LAN peer")
            // Reference holds the LAN path too while the peer is registered, so this is a premise.
            #expect(await alice.routeMedium(to: bob) == .lan, "premise: alice's route to bob left the LAN")
        }
        #expect(world.lanDatagramsReceived(by: alice, from: bob) == heardFromBob,
                "bob's sleeping phone still reached alice over the LAN")
        #expect(alice.store.state.reachablePeers.contains(bob.address.hexString),
                "premise: Send is disabled in alice's open chat")
    }

    /// The route after the eviction: reference has no LAN route to Bob by now (was IS-1).
    private static func expectRouteCulled(_ alice: Phone, _ bob: Phone) async {
        let medium = await alice.routeMedium(to: bob)
        let stranded = await alice.routeIsStranded(to: bob)
        print("MEASURE route after eviction \(String(describing: medium)) stranded \(stranded)")
        #expect(medium != .lan, "alice's route to bob is still the LAN's (stranded \(stranded))")
    }

    // MARK: 1. The reported bug

    /// Bob's iPhone and Alice's Mac are on the same Wi-Fi; Alice's route to Bob is on the LAN and
    /// her chat with him is open. Bob's phone goes to sleep, and Alice writes to him (`justNow`,
    /// or a minute later). The push hub should push the message: within 32 s (`justNow`) or 5 s
    /// (`longEnoughToBeEvicted`), reference RNS/LXMF's worst case (ReTiCA Task 3 and final review
    /// F6: LXMF's outbound pass runs on a fixed 4 s cadence, `jobs`, LXMRouter.py:978-983, so
    /// `justNow`'s send after the drop-and-rediscover at the 3rd attempt, :3120-3135, falls in
    /// (24, 32] s; `longEnoughToBeEvicted`: the 5 s path cull, Transport.py:1141-1144, then a path
    /// request answered from the hub's standing path). Bob's phone shows it after the push, once,
    /// and Alice's row is Delivered, each within that bound plus `afterThePush` (where no push is
    /// expected, Delivered gets the plain bound).
    ///
    /// `hub` (see `HubSetup`): whether the hub's store watcher sends a "propagated" push when the
    /// node stores a message for Bob ((c), optional hub configuration), and whether the hub binds
    /// on a quiet announce. Without the watcher, Bob has the stored copy only when he next opens
    /// the app ((a)).
    ///
    /// Where a push is expected (`pushExpected`): reference pushes before the app hands the message
    /// to the node at 20 s only when the path was culled before the send (`longEnoughToBeEvicted`,
    /// ≤ 5 s) or when nothing wakes Bob at 20 s (`noStoreWatcher`, ≤ 31 s). In `justNow` with the
    /// watcher, the "propagated" push wakes Bob at 20 s and nothing ends the wake (the world never
    /// sends `.pushWakeEnded`, AppWorld.swift:2244), so a reference-faithful Mac's re-routed copy
    /// (about 28 s) goes over his live socket: it is not pushed, and his copy is the node's. There
    /// the scenario asserts what the person sees: Bob has it by 20 s, Alice's row is Delivered by
    /// 32 s (no push precedes it there, so no `afterThePush`).
    ///
    /// Measured with the stale-route fix (ReTiCA fix/stale-route): `longEnoughToBeEvicted` pushed and
    /// Delivered at 0 s (the route was culled; the send asks at once and the hub answers). `justNow`
    /// pushed at 20 s (the third attempt drops and rediscovers the path) and, at the same attempt,
    /// stored on the node (the propagation hand-off, ReTiCA Task 2 concern M4); Bob has it and
    /// Alice's row is Delivered at 20 s in every hub setup. Before the fix it was never pushed
    /// (IS-1) and only stored on the node at 20 s.
    ///
    /// The main run keeps `(justNow, noStoreWatcher)`, the user's report with no rescue by the store
    /// watcher (4 IS-1 issues before the fix); the other five cases are the family, in the
    /// comprehensive run (docs/comprehensive-tests.md).
    @Test(.comprehensive, .tags(.comprehensive),
          arguments: Since.allCases.flatMap { since in HubSetup.allCases.map { (since, $0) } }
              .filter { $0 != (.justNow, .noStoreWatcher) })
    func aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushedFamily(_ since: Since, hub: HubSetup) async throws {
        try await aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushed(since, hub: hub)
    }

    @Test(arguments: [(Since.justNow, HubSetup.noStoreWatcher)])
    func aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushed(_ since: Since, hub: HubSetup) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net(bindsQuietAnnounces: hub == .watchesStoreBindsQuietAnnounces)
            world.propagatedPushesEnabled = hub != .noStoreWatcher
            await Self.onTheLANWithTheChatOpen(world, alice, bob)
            await Self.bobSleeps(world, alice, bob, since)

            let text = "asleep \(since) \(hub)"
            let wakesBefore = bob.propagatedPushesReceived
            let announcesBefore = world.announcesSent(by: bob)
            let hash = try await alice.send(text, to: bob)
            let sentAt = world.elapsed
            var storedAt: Duration?
            var shownAt: Duration?
            var deliveredAt: Duration?
            @MainActor func observe() async throws {
                let status = try await alice.status(of: hash)
                if storedAt == nil, status == MessageStatus.propagated { storedAt = world.elapsed - sentAt }
                if deliveredAt == nil, status == MessageStatus.delivered { deliveredAt = world.elapsed - sentAt }
                if shownAt == nil, try await !bob.rows(withBody: text).isEmpty { shownAt = world.elapsed - sentAt }
            }
            let pushed = try await world.advance(upTo: 120) {
                try await observe()
                return !world.pushesWaiting(for: bob).isEmpty
            }
            let pushedAfter = world.elapsed - sentAt
            let pushExpected = since == .longEnoughToBeEvicted || hub == .noStoreWatcher
            let bound: Duration = since == .justNow ? .seconds(32) : .seconds(5)
            let announces = world.announcesSent(by: bob)
            print("MEASURE asleep \(since) \(hub) pushed \(pushed) after \(pushedAfter) stored \(String(describing: storedAt)) delivered \(String(describing: deliveredAt)) shown \(String(describing: shownAt)) wakes \(bob.propagatedPushesReceived - wakesBefore) bobAnnounces full +\(announces.full - announcesBefore.full) quiet +\(announces.quiet - announcesBefore.quiet) route \(String(describing: await alice.routeMedium(to: bob))) stranded \(await alice.routeIsStranded(to: bob))")
            if pushExpected {
                #expect(pushed, "the hub pushed nothing for bob in 120 s")
                #expect(pushed && pushedAfter <= bound, "pushed \(pushedAfter) after the send (bound \(bound))")
            }

            // Bob's phone gets the pushes and the woken app takes them in.
            await bob.receiveWaitingPushes()
            _ = try await world.advance(upTo: 60) {
                try await observe()
                return shownAt != nil && deliveredAt != nil
            }
            // Bob's sleeping phone shows it: by the push bound plus the wake's hand-in where a push
            // is expected; by 20 s, from the node, where the "propagated" push wakes it first ((c),
            // then (a)).
            let shownBound: Duration = pushExpected ? bound + Self.afterThePush : .seconds(20)
            let shownInTime = shownAt.map { $0 <= shownBound } ?? false
            #expect(shownInTime, "bob's sleeping phone shows it \(String(describing: shownAt)) after the send (bound \(shownBound))")
            // Alice's row is Delivered within the bound. Where a push is expected, plus the proof's
            // way back (`afterThePush`; Delivered follows the push and the woken app's proof, so the
            // push bound alone asks for better than reference, final review F6). Where none is
            // (`justNow` with a store watcher), Bob is awake and the copy and its proof cross his
            // live socket, so the plain bound: the slack there would accept a fix that only culls
            // and resends at about 37 s (seen with a simulated fix before IS-1 was fixed).
            let deliveredBound = pushExpected ? bound + Self.afterThePush : bound
            let deliveredInTime = deliveredAt.map { $0 <= deliveredBound } ?? false
            #expect(deliveredInTime, "alice's row Delivered \(String(describing: deliveredAt)) after the send (bound \(deliveredBound))")

            // Bob opens the app: whatever way it came, he sees it once.
            await bob.foreground()
            let atBob = try await world.advance(upTo: 60) { try await bob.rows(withBody: text).count == 1 }
            #expect(atBob, "bob does not see the message once after opening the app")
            let row = try await bob.rows(withBody: text).first
            print("MEASURE asleep \(since) \(hub) arrival \(String(describing: row?.arrivalMethod)) downloaded \(try await bob.downloadedTransientIds().count) shown \(String(describing: shownAt)) delivered \(String(describing: deliveredAt))")

            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(withBody: text).count == 1, "bob sees the message more than once")
            #expect(try await alice.status(of: hash) != MessageStatus.failed, "alice is told it failed")
            #expect(try await alice.rows(with: bob).count == 1)
            await world.shutDown()
        }
    }

    // MARK: 2. The LAN goes quiet, the hub connection stays up

    /// Bob's LAN discovery stops while his hub connection stays up, with his app in the foreground
    /// and told nothing about the LAN. Real causes: an access point that stops forwarding multicast
    /// while TCP keeps working (the same Wi-Fi, multicast lost); a device that reaches the hub over
    /// Ethernet while its Wi-Fi drops (a Mac, say). Alice, whose route to Bob is on the LAN and
    /// whose chat with him is open, writes to him (`justNow`, or a minute later). It should arrive
    /// over the hub and Alice's row show Delivered: within 32 s (`justNow`, ReTiCA Task 2
    /// `aRecipientWhoLeftTheLANButIsOnTheHub`, worst case per final review F6) or 5 s
    /// (`longEnoughToBeEvicted`, `aRecipientWhoLeftTheLANLongAgo`), the bounds reference meets.
    /// Bob sees it once.
    ///
    /// What this does NOT model (final review F4): a phone that walks off the Wi-Fi with the app
    /// open. Its hub socket rides the Wi-Fi it leaves and fails within about 29 s (ReTiCA
    /// TCPConnection.swift:93-107); the app redials off the Wi-Fi (:80), and a phone registered with
    /// a hub that binds on full announces only announces in full on that reconnect (ruling R9,
    /// AnnounceGovernorSettings.swift:86-99), which re-homes Alice's route onto the hub, as the
    /// woken phone's announce does in scenario 1's `watchesStore` cases. Before the stale-route fix
    /// this was "never Delivered" (IS-1); measured with it: Delivered at 20 s (`justNow`) and 0 s
    /// (`longEnoughToBeEvicted`), over the hub. A walk-off is unmodelled, see AppWorld's LAN limits.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Since.allCases)
    func aMessageToAPhoneWhoseLANWentQuietWhileItsHubConnectionStayedUpArrivesOverTheHub(_ since: Since) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net()
            await Self.onTheLANWithTheChatOpen(world, alice, bob)

            world.leaveLAN(bob)
            if since == .longEnoughToBeEvicted {
                // The premise is the eviction at both ends; the route is then culled (was IS-1).
                let evicted = await world.advance(upTo: 40) { alice.lanPeerCount == 0 && bob.lanPeerCount == 0 }
                #expect(evicted, "the apps still hold each other as LAN peers 40 s after bob left")
                await world.advance(seconds: 20)
                await Self.expectRouteCulled(alice, bob)
            } else {
                // Reference holds the LAN path too while the peer is registered, so this is a premise.
                #expect(await alice.routeMedium(to: bob) == .lan, "premise: alice's route to bob left the LAN")
            }
            #expect(alice.hubInterfaceUp && bob.hubInterfaceUp, "premise: both still on the hub")

            let text = "lan quiet \(since)"
            let carriedBefore = world.dataPacketsCarried(to: bob).count
            let wakesBefore = bob.propagatedPushesReceived
            let hash = try await alice.send(text, to: bob)
            let sentAt = world.elapsed
            var shownAt: Duration?
            let delivered = try await world.advance(upTo: 120) {
                if shownAt == nil, try await !bob.rows(withBody: text).isEmpty { shownAt = world.elapsed - sentAt }
                return try await alice.status(of: hash) == MessageStatus.delivered
            }
            let took = world.elapsed - sentAt
            let bound: Duration = since == .justNow ? .seconds(32) : .seconds(5)
            let row = try await bob.rows(withBody: text).first
            print("MEASURE lanQuiet \(since) delivered \(delivered) after \(took) status \(String(describing: try await alice.status(of: hash))) shown \(String(describing: shownAt)) arrival \(String(describing: row?.arrivalMethod)) wakes \(bob.propagatedPushesReceived - wakesBefore) carried \(world.dataPacketsCarried(to: bob).count - carriedBefore)")
            #expect(delivered, "alice's row never showed Delivered")
            #expect(delivered && took <= bound, "delivered \(took) after the send (bound \(bound))")
            #expect(world.dataPacketsCarried(to: bob).count > carriedBefore,
                    "alice's message did not reach bob over his hub socket")
            // Bob, in the app, has it within the bound. In `justNow` he has it at 20 s by the
            // "propagated" push's sync ((c)) before a reference-faithful Mac's copy (about 28 s)
            // would reach him, so that case passes either way; in `longEnoughToBeEvicted` reference
            // reaches him in 5 s.
            let shownInTime = shownAt.map { $0 <= bound } ?? false
            #expect(shownInTime, "bob sees it \(String(describing: shownAt)) after the send (bound \(bound))")
            // Bob sees it at all, whichever way it came.
            #expect(shownAt != nil, "bob, in the app and on the hub, never sees the message")

            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(withBody: text).count == 1, "bob sees the message more than once")
            #expect(try await alice.status(of: hash) != MessageStatus.failed, "alice is told it failed")
            await world.shutDown()
        }
    }

    // MARK: 3. Back on the Wi-Fi

    /// Bob's phone is away from the Wi-Fi from the start: Alice's route to him is on the hub, and
    /// her first message goes that way and shows Delivered. Then Bob comes home (`lanComesBack`):
    /// the two apps find each other on the LAN, Alice's route moves onto it, and her next message
    /// shows Delivered and reached Bob over the LAN, not the hub. The guard (`lanComesBack` false):
    /// Bob stays away, and the hub path keeps working for the next message.
    @Test(.comprehensive, .tags(.comprehensive), arguments: [true, false])
    func aPhoneThatComesHomeIsReachedOnTheLANAgain(lanComesBack: Bool) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net(bobStartsOffLAN: true)
            let onHub = await world.advance(upTo: 30) { await alice.routeMedium(to: bob) == .hub }
            #expect(onHub, "premise: alice's route to bob is not on the hub")
            #expect(alice.lanPeerCount == 0 && bob.lanPeerCount == 0, "premise: bob is not on the LAN")
            await alice.openChat(with: bob)

            let carriedBefore = world.dataPacketsCarried(to: bob).count
            let away = try await alice.send("away", to: bob)
            let awaySent = world.elapsed
            let awayDelivered = try await world.advance(upTo: 30) { try await alice.status(of: away) == MessageStatus.delivered }
            #expect(awayDelivered, "alice's message to bob off the Wi-Fi did not show Delivered")
            #expect(world.elapsed - awaySent <= .seconds(1), "delivered over the hub \(world.elapsed - awaySent) after the send")
            #expect(try await bob.rows(withBody: "away").count == 1)
            #expect(world.dataPacketsCarried(to: bob).count > carriedBefore, "the first message did not go by the hub")

            let datagramsBefore = world.lanDatagramsReceived(by: bob, from: alice)
            if lanComesBack { world.rejoinLAN(bob) }
            let rejoinedAt = world.elapsed
            let peered = await world.advance(upTo: 30) {
                guard alice.lanPeerCount == 1, bob.lanPeerCount == 1 else { return false }
                return await alice.routeMedium(to: bob) == .lan
            }
            print("MEASURE home \(lanComesBack) peered \(peered) after \(world.elapsed - rejoinedAt) route \(String(describing: await alice.routeMedium(to: bob))) announces \(world.announcesSent(by: bob))")
            if lanComesBack {
                #expect(peered, "bob came home and alice's route to him is not on the LAN within 30 s")
            } else {
                #expect(!peered, "bob stayed away, yet the apps peered on the LAN")
                #expect(await alice.routeMedium(to: bob) == .hub)
            }

            let text = lanComesBack ? "home" : "still away"
            let carried = world.dataPacketsCarried(to: bob).count
            let next = try await alice.send(text, to: bob)
            let sentAt = world.elapsed
            let delivered = try await world.advance(upTo: 30) { try await alice.status(of: next) == MessageStatus.delivered }
            print("MEASURE home \(lanComesBack) next delivered \(delivered) after \(world.elapsed - sentAt)")
            #expect(delivered, "alice's next message did not show Delivered")
            #expect(world.elapsed - sentAt <= .seconds(1), "delivered \(world.elapsed - sentAt) after the send")
            #expect(try await bob.rows(withBody: text).count == 1)
            if lanComesBack {
                #expect(await alice.routeIsOnLAN(to: bob))
                #expect(!(await alice.routeIsStranded(to: bob)))
                #expect(world.lanDatagramsReceived(by: bob, from: alice) > datagramsBefore)
                #expect(world.dataPacketsCarried(to: bob).count == carried, "the message went by the hub, not the LAN")
            } else {
                #expect(await alice.routeMedium(to: bob) == .hub)
                #expect(world.dataPacketsCarried(to: bob).count > carried, "the message did not go by the hub")
            }

            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(withBody: text).count == 1, "bob sees the message more than once")
            await world.shutDown()
        }
    }

    // MARK: 4. Not registered for pushes

    /// As the reported bug, but Bob's iPhone is not registered for pushes, so nothing can be
    /// pushed and the hub sends him nothing. Alice's message is stored on the node within 20 s
    /// (the third attempt hands it over, `propagationFallbackAfterAttempts`; ReTiCA Task 2
    /// `aRecipientWhoLeftBoth`): her row shows Stored for pickup, not Failed. Bob's sleeping phone
    /// shows nothing; when he opens the app it syncs ((a)) and shows the message once.
    @Test(.comprehensive, .tags(.comprehensive)) func anUnregisteredPhoneAsleepWithAStaleLANPathGetsTheMessageFromTheNode() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net(bobRegistered: false)
            await Self.onTheLANWithTheChatOpen(world, alice, bob)
            await Self.bobSleeps(world, alice, bob, .justNow)

            let text = "asleep, unregistered"
            let hash = try await alice.send(text, to: bob)
            let sentAt = world.elapsed
            let stored = try await world.advance(upTo: 60) { try await alice.status(of: hash) == MessageStatus.propagated }
            let took = world.elapsed - sentAt
            print("MEASURE unregistered stored \(stored) after \(took)")
            #expect(stored, "alice's message was not stored for pickup")
            #expect(took <= .seconds(20), "stored \(took) after the send")
            #expect(world.pushesWaiting(for: bob).isEmpty, "the hub pushed to an unregistered phone")
            #expect(bob.propagatedPushesReceived == 0)
            #expect(try await bob.rows(withBody: text).isEmpty, "bob's sleeping phone has it with nothing to wake it")

            await bob.foreground()
            let shown = try await world.advance(upTo: 60) { try await bob.rows(withBody: text).count == 1 }
            let row = try await bob.rows(withBody: text).first
            print("MEASURE unregistered shown \(shown) at \(world.elapsed - sentAt) arrival \(String(describing: row?.arrivalMethod)) status \(String(describing: try await alice.status(of: hash)))")
            #expect(shown, "bob does not see the message once after opening the app")
            #expect(row?.arrivalMethod == ArrivalMethod.propagated, "bob's copy did not come from the node")

            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(withBody: text).count == 1, "bob sees the message more than once")
            #expect(try await alice.status(of: hash) != MessageStatus.failed, "alice is told it failed")
            await world.shutDown()
        }
    }

    // MARK: 5. A long message

    /// As the reported bug, with a message too long for one packet (a Resource over a link): no
    /// packet of it can be pushed, so the message must be stored on the node within 30 s (two link
    /// establishment timeouts, then the third attempt hands it over; ReTiCA Task 3), the hub's
    /// "propagated" push wakes Bob's app ((c)), and the app collects it from the node ((a)) once,
    /// without Bob opening it. Measured: stored at 22 s, before Alice's Mac evicted Bob's LAN peer,
    /// so every link request went into the LAN and none reached the hub; for a message that cannot
    /// be pushed the node is where reference ends too.
    @Test(.comprehensive, .tags(.comprehensive)) func aLongMessageToASleepingPhoneWithAStaleLANPathIsStoredAndCollected() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net()
            await Self.onTheLANWithTheChatOpen(world, alice, bob)
            await Self.bobSleeps(world, alice, bob, .justNow)

            let text = TextSize.long.text(from: alice, to: bob, tag: "asleep long ")
            let wakesBefore = bob.propagatedPushesReceived
            let downloadedBefore = try await bob.downloadedTransientIds().count
            let hash = try await alice.send(text, to: bob)
            let sentAt = world.elapsed
            let stored = try await world.advance(upTo: 60) { try await alice.status(of: hash) == MessageStatus.propagated }
            let took = world.elapsed - sentAt
            print("MEASURE long stored \(stored) after \(took) pushesWaiting \(world.pushesWaiting(for: bob).count)")
            #expect(stored, "alice's long message was not stored for pickup")
            #expect(took <= .seconds(30), "stored \(took) after the send")

            let woken = await world.advance(upTo: 10) { bob.propagatedPushesReceived > wakesBefore }
            #expect(woken, "the hub sent bob no \"propagated\" push")
            let collected = try await world.advance(upTo: 60) { try await bob.rows(withBody: text).count == 1 }
            let row = try await bob.rows(withBody: text).first
            print("MEASURE long collected \(collected) at \(world.elapsed - sentAt) arrival \(String(describing: row?.arrivalMethod)) wakes \(bob.propagatedPushesReceived - wakesBefore) status \(String(describing: try await alice.status(of: hash)))")
            #expect(collected, "bob's woken app did not collect the message")
            #expect(row?.arrivalMethod == ArrivalMethod.propagated, "bob's copy did not come from the node")
            #expect(try await bob.downloadedTransientIds().count == downloadedBefore + 1)

            // Whatever pushed link requests are still waiting, the woken app takes them in and
            // shows nothing twice.
            await bob.receiveWaitingPushes()
            await bob.foreground()
            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(withBody: text).count == 1, "bob sees the message more than once")
            #expect(try await alice.status(of: hash) != MessageStatus.failed, "alice is told it failed")
            await world.shutDown()
        }
    }

    // MARK: 6. A restart after the cull

    /// As scenario 2 (`longEnoughToBeEvicted`): Bob's LAN goes quiet, and a minute later Alice's Mac
    /// has culled its LAN route to him. Then Alice's app restarts (quit and launched again). The
    /// culled route must not come back from her database (ReTiCA `DestinationStore.removePaths`,
    /// implemented by the app's store): her database holds no LAN route to Bob before the quit, and
    /// right after the launch her route to Bob is not the LAN's. She opens the chat and writes to
    /// him, and her row shows Delivered within 5 s, over the hub. Reference loads no path whose
    /// interface is gone (Transport.py:555, 565), and it had culled this one anyway.
    @Test(.comprehensive, .tags(.comprehensive)) func aRouteCulledBeforeTheMacRestartsDoesNotComeBackFromItsDatabase() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net()
            await Self.onTheLANWithTheChatOpen(world, alice, bob)

            world.leaveLAN(bob)
            let evicted = await world.advance(upTo: 40) { alice.lanPeerCount == 0 && bob.lanPeerCount == 0 }
            #expect(evicted, "the apps still hold each other as LAN peers 40 s after bob left")
            await world.advance(seconds: 20)
            #expect(await alice.routeMedium(to: bob) != .lan, "premise: alice's Mac still holds the LAN route")
            let hex = bob.address.hexString
            let storedRoute = try await alice.database.read { db in
                try LearnedDestinationRow.where { $0.destinationHashHex.eq(hex) }.fetchOne(db)?.interfaceId
            }
            print("MEASURE restart stored route before the quit \(String(describing: storedRoute))")
            #expect(storedRoute?.hasPrefix("auto:") != true,
                    "alice's database still holds the culled LAN route (\(String(describing: storedRoute)))")

            await alice.quit()
            alice.startNewProcess()
            await alice.launch()
            let medium = await alice.routeMedium(to: bob)
            print("MEASURE restart route after the launch \(String(describing: medium)) stranded \(await alice.routeIsStranded(to: bob))")
            #expect(medium != .lan, "the culled LAN route came back at the restart")

            await alice.openChat(with: bob)
            let carriedBefore = world.dataPacketsCarried(to: bob).count
            let hash = try await alice.send("after the restart", to: bob)
            let sentAt = world.elapsed
            let delivered = try await world.advance(upTo: 30) { try await alice.status(of: hash) == MessageStatus.delivered }
            let took = world.elapsed - sentAt
            print("MEASURE restart delivered \(delivered) after \(took) route \(String(describing: await alice.routeMedium(to: bob)))")
            #expect(delivered, "alice's message after the restart never showed Delivered")
            #expect(took <= .seconds(5), "delivered \(took) after the send (bound 5 s)")
            #expect(world.dataPacketsCarried(to: bob).count > carriedBefore, "the message did not go by the hub")

            await world.advance(seconds: 60, step: 5)
            #expect(try await bob.rows(withBody: "after the restart").count == 1, "bob does not see it once")
            await world.shutDown()
        }
    }
}
