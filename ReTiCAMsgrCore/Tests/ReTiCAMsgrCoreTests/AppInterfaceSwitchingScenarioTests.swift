import Testing
import Foundation
import ComposableArchitecture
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
// Findings are wrapped where they fail, each expectation in its own wrapper, so a fix surfaces.
// IS-1 is the library's finding (ReTiCA InterfaceSwitchingTests); here it is the app manifestation.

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

    /// IS-1 in the app. One string for every wrapper of a short message that never leaves by the hub.
    ///
    /// The cause has five parts, each a difference from reference (four from ReTiCA final review F2,
    /// (e) from a simulated fix in its fix wave). A fix that only culls the route and clears
    /// knownPaths, without (c) to (e), resends at about 37 s in `justNow` (past 32 s; reference meets
    /// it through (d)) and at about 17 s after the eviction (past 5 s; reference meets it through
    /// (e)) [both seen with a simulated fix in the library]; those wrappers then stay recorded while
    /// the others surface, which is a correct failure.
    static let staleLANShortMessage: Comment = """
        IS-1 (app manifestation): Alice's Mac never sends the short message to Bob by the hub. \
        Cause, in ReTiCA: (a) it never removes a route whose interface went (Transport.swift:\
        1411-1427), where reference RNS culls it within 5 s (Transport.py:1141-1144); (b) the \
        router's knownPaths is never told that Transport dropped a route (no path-removed delegate, \
        Transport.swift:785-840; the age-only expiry sweep, :2207-2223, tells nobody either), so the \
        opportunistic retry resends on the held route and asks for no path while knownPaths holds \
        Bob (LXMFRouter.swift:1147-1155), where reference asks Transport.has_path at every attempt \
        (LXMRouter.py:3111); Transport sends each copy into the departed LAN peer \
        (Transport.swift:1307) or, once it is evicted, fails it .interfaceUnavailable (:1275-1278), \
        and nothing consumes that .sendFailed (TransportEndpoint.swift:710-711; in ReTiCAMsgr only a \
        trace line, SendTrace.swift:213); (c) a pathless retry waits out the whole 7 s even when its \
        path is answered at once (LXMFRouter.swift:1150-1151), where reference sends on the next 4 s \
        pass (attempt_due, LXMRouter.py:2014); (d) for a peer that left seconds ago, reference's time \
        comes from dropping and rediscovering a path two attempts were sent on \
        (LXMRouter.py:3120-3135), not from the cull; (e) an opportunistic send with no known path asks \
        for none until its 10 s retry (LXMFRouter.swift:1383-1392), where reference asks at once \
        (LXMRouter.py:2105-2108). The app adds no re-home: an auto: departure \
        neither re-announces nor requests a path (AppFeature.swift:2046-2082; \
        radioDownAnnounceTargets returns [] for a non-LoRa id, :1323), and the open chat's Send gate \
        still admits Bob, so pathRequestIfUnreachable (AppFeature.swift:765-769) never fires. The \
        message is only stored on the node (20 s).
        """

    /// IS-1 seen in the route: a minute after Alice's Mac evicted Bob's LAN peer, its route to him
    /// is still the LAN's, stranded. Reference has culled it within 5 s. Wrapped rather than
    /// asserted as a premise, so a fix that culls the route surfaces here ("Known issue was not
    /// recorded") instead of failing the premise (ReTiCA final review F1).
    static let staleLANRouteKept: Comment = """
        IS-1 (route): a minute after Alice's Mac evicted Bob's LAN peer, its route to Bob is still \
        the LAN's, stranded on the gone auto: interface; ReTiCA never removes a route whose \
        interface went (Transport.swift:1411-1427), where reference RNS culls it within 5 s of the \
        interface going (Transport.py:1141-1144; the AutoInterface peer leaves Transport at its \
        timeout, AutoInterface.py:687-703)
        """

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
            // `onTheLANWithTheChatOpen`). That the route is still the LAN's, stranded, a minute
            // later is IS-1 itself, so it is wrapped, not a premise (final review F1).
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

    /// The IS-1 route expectation after the eviction: reference has no LAN route to Bob by now.
    private static func expectRouteCulled(_ alice: Phone, _ bob: Phone) async {
        let medium = await alice.routeMedium(to: bob)
        let stranded = await alice.routeIsStranded(to: bob)
        print("MEASURE route after eviction \(String(describing: medium)) stranded \(stranded)")
        withKnownIssue(staleLANRouteKept) {
            #expect(medium != .lan, "alice's route to bob is still the LAN's (stranded \(stranded))")
        }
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
    /// Measured: never pushed (IS-1); stored on the node at 20 s. With the watcher, Bob has it at
    /// 20 s, from the node. With `.watchesStore` only, the wake's redial also announces in full
    /// (ruling R9), the world's hub passes it on, Alice's route moves to the hub, and her 4th
    /// attempt is Delivered at 30 s (the rescue). With `.watchesStoreBindsQuietAnnounces` that
    /// announce is quiet and her row stays Stored.
    @Test(arguments: Since.allCases, HubSetup.allCases)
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
                withKnownIssue(Self.staleLANShortMessage) {
                    #expect(pushed, "the hub pushed nothing for bob in 120 s")
                }
                withKnownIssue(Self.staleLANShortMessage) {
                    #expect(pushed && pushedAfter <= bound, "pushed \(pushedAfter) after the send (bound \(bound))")
                }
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
            withKnownIssue(Self.staleLANShortMessage) {
                #expect(shownInTime, "bob's sleeping phone shows it \(String(describing: shownAt)) after the send (bound \(shownBound))")
            } when: {
                pushExpected
            }
            // Alice's row is Delivered within the bound. Where a push is expected, plus the proof's
            // way back (`afterThePush`; Delivered follows the push and the woken app's proof, so the
            // push bound alone asks for better than reference, final review F6). Where none is
            // (`justNow` with a store watcher), Bob is awake and the copy and its proof cross his
            // live socket, so the plain bound: the slack there would accept a fix that only culls
            // and resends at about 37 s (seen with a simulated fix; `staleLANShortMessage`). In
            // `justNow` with `.watchesStore` this passes by the rescue: the wake's redial announces in
            // full (ruling R9, binding rule of rns-push b841395), the world's ReTiCA hub passes it on,
            // and Alice's next attempt goes by the hub. It rests on the world never ending the wake
            // hold.
            let deliveredBound = pushExpected ? bound + Self.afterThePush : bound
            let deliveredInTime = deliveredAt.map { $0 <= deliveredBound } ?? false
            withKnownIssue(Self.staleLANShortMessage) {
                #expect(deliveredInTime, "alice's row Delivered \(String(describing: deliveredAt)) after the send (bound \(deliveredBound))")
            } when: {
                !(since == .justNow && hub == .watchesStore)
            }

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
    /// woken phone's announce does in scenario 1's `watchesStore` cases. So "never Delivered" here
    /// is person-visible IS-1 where the LAN goes quiet while the hub socket survives (the causes
    /// above), and for a walk-off only where the reconnect announce is quiet and not passed on: a
    /// recipient that is unregistered, or behind a hub that binds quiet announces
    /// (`binds_path_responses`). A registered phone walking off the Wi-Fi to a full-only hub is
    /// likely rescued after up to about 29 s of dead socket plus a dial; unmodelled, see AppWorld's
    /// LAN limits.
    @Test(arguments: Since.allCases)
    func aMessageToAPhoneWhoseLANWentQuietWhileItsHubConnectionStayedUpArrivesOverTheHub(_ since: Since) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await Self.net()
            await Self.onTheLANWithTheChatOpen(world, alice, bob)

            world.leaveLAN(bob)
            if since == .longEnoughToBeEvicted {
                // The premise is the eviction at both ends; the route still being the LAN's a
                // minute later is IS-1 itself, so it is wrapped (final review F1).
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
            withKnownIssue(Self.staleLANShortMessage) {
                #expect(delivered, "alice's row never showed Delivered")
            }
            withKnownIssue(Self.staleLANShortMessage) {
                #expect(delivered && took <= bound, "delivered \(took) after the send (bound \(bound))")
            }
            withKnownIssue(Self.staleLANShortMessage) {
                #expect(world.dataPacketsCarried(to: bob).count > carriedBefore,
                        "alice's message did not reach bob over his hub socket")
            }
            // Bob, in the app, has it within the bound. In `justNow` he has it at 20 s by the
            // "propagated" push's sync ((c)) before a reference-faithful Mac's copy (about 28 s)
            // would reach him, so that case passes either way; in `longEnoughToBeEvicted` reference
            // reaches him in 5 s.
            let shownInTime = shownAt.map { $0 <= bound } ?? false
            withKnownIssue(Self.staleLANShortMessage) {
                #expect(shownInTime, "bob sees it \(String(describing: shownAt)) after the send (bound \(bound))")
            } when: {
                since == .longEnoughToBeEvicted
            }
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
    @Test(arguments: [true, false])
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
    @Test func anUnregisteredPhoneAsleepWithAStaleLANPathGetsTheMessageFromTheNode() async throws {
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
    @Test func aLongMessageToASleepingPhoneWithAStaleLANPathIsStoredAndCollected() async throws {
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
}
