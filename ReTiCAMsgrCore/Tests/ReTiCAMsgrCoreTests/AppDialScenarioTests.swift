import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
@testable import ReTiCAMsgrCore

// How often the app dials its hub. Every connection to a hub carries an announce, and a hub that
// hears a phone announce too often holds its announces back; a dial is also what the person waits
// on. So the app dials a node once per launch and once per return to the screen, never twice
// for one need, and still redials a dial stuck connecting (field report 2026-11-18, H1: the
// foreground redial is the person's only way out of one).

@MainActor
@Suite(.serialized)
struct AppDialScenarioTests {
    /// iOS launches the app and makes its scene active in the same second (`.onLaunch`, then
    /// `.foregrounded` while the launch's reads are still running), and the scene goes inactive
    /// and active again a second later. The hub sees one connection from the phone, not two.
    @Test func aColdLaunchDialsEachNodeOnce() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            await alice.open()
            await alice.store.send(.foregrounded)
            await world.advance(seconds: 1)
            await alice.foreground()
            let registered = await world.advance(upTo: 30) {
                alice.store.state.node.client.deliveryDestinationHash != nil
            }
            #expect(registered)
            await world.advance(seconds: 10)
            #expect(hub.dials(from: alice).count == 1, "dials: \(hub.dials(from: alice))")
            let refused = hub.dials(from: alice).filter { !$0.accepted }
            #expect(refused.isEmpty)
            await world.shutDown()
        }
    }

    /// The hub cannot be reached (each dial stays connecting). Returning to the app 3 s and 8 s
    /// after launch, while the launch's dial is young, does not dial again.
    @Test(.comprehensive, .tags(.comprehensive)) func aForegroundWhileConnectingDoesNotDialAgain() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            hub.stall(alice, forSeconds: 120)
            await alice.open()
            await world.advance(seconds: 3)
            #expect(alice.hubStatus == .connecting)
            await alice.foreground()
            await world.advance(seconds: 5)
            await alice.foreground()
            await world.advance(seconds: 2)
            #expect(hub.dials(from: alice).count == 1, "dials: \(hub.dials(from: alice))")
            #expect(alice.hubStatus == .connecting)
            await world.shutDown()
        }
    }

    /// The launch's dial is stuck connecting (no route to the hub, then the route comes back).
    /// Returning to the app once the dial has been connecting longer than `stuckDialTimeout`
    /// dials again, and that dial connects.
    @Test(.comprehensive, .tags(.comprehensive)) func aForegroundAfterADialStuckConnectingRedials() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            hub.stall(alice, forSeconds: 10)
            await alice.open()
            await world.advance(seconds: 25)
            #expect(alice.hubStatus == .connecting)
            #expect(hub.dials(from: alice).count == 1)
            await alice.foreground()
            let online = await world.advance(upTo: 10) { alice.hubStatus == .online }
            #expect(online, "the redial of a stuck dial never connected")
            let dials = hub.dials(from: alice)
            #expect(dials.count == 2, "dials: \(dials)")
            #expect(dials.map(\.accepted) == [false, true])
            await world.shutDown()
        }
    }

    /// The hub resets the phone's connection; the person returns to the app a second later. The
    /// foreground dials once, at once, and the library's own reconnect (armed for 5 s after the drop) does
    /// not dial a second connection on top of it.
    @Test(.comprehensive, .tags(.comprehensive)) func aForegroundAfterADropDialsOnce() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            await alice.launch()
            #expect(hub.dials(from: alice).count == 1)
            hub.resetConnection(of: alice)
            await world.advance(seconds: 1)
            let foregroundAt = world.elapsed
            await alice.foreground()
            await world.advance(seconds: 10)
            #expect(alice.hubStatus == .online)
            let dials = hub.dials(from: alice)
            #expect(dials.count == 2, "dials: \(dials)")
            // The foreground's own dial, not the library's redial 5 s after the drop.
            #expect(dials.last?.at == foregroundAt, "dials: \(dials)")
            await world.shutDown()
        }
    }

    /// A push wakes the app while its socket to the hub is up: nothing is dialed.
    @Test(.comprehensive, .tags(.comprehensive)) func aPushWakeWhileConnectedDoesNotDial() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            await alice.launch()
            await alice.pushWake()
            await world.advance(seconds: 5)
            #expect(hub.dials(from: alice).count == 1, "dials: \(hub.dials(from: alice))")
            await world.shutDown()
        }
    }

    /// Twenty times the person leaves the app (it closes its socket) and comes back. Each return
    /// dials once: twenty dials after the launch's, not forty.
    @Test(.comprehensive, .tags(.comprehensive)) func twentyForegroundBackgroundCyclesMakeTwentyDialsNotForty() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            await alice.launch()
            for cycle in 1...20 {
                await alice.background()
                let closed = await world.advance(upTo: 30) { alice.hubStatus != .online }
                #expect(closed, "cycle \(cycle): the socket stayed up in the background")
                await world.advance(seconds: 1)
                await alice.foreground()
                let online = await world.advance(upTo: 10) { alice.hubStatus == .online }
                #expect(online, "cycle \(cycle): the foreground did not reconnect")
                await world.advance(seconds: 1)
            }
            let dials = hub.dials(from: alice)
            #expect(dials.count == 21, "dials: \(dials.count)")
            let refused = dials.filter { !$0.accepted }
            #expect(refused.isEmpty)
            await world.shutDown()
        }
    }

    // MARK: The dial history in the diagnostics export

    /// The person launches the app on Wi-Fi, leaves it, and comes back on cellular; later the hub
    /// resets the connection and refuses the app's first redial. The shared diagnostics list each
    /// dial with the time it was made, the node, why, how it ended and the network: the launch,
    /// the foreground, the refused reconnect and the reconnect that came up.
    @Test(.comprehensive, .tags(.comprehensive)) func theExportListsALaunchAForegroundAndAReconnectWithTheirOutcomes() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            let launchedAt = world.now
            await alice.launch()
            await alice.background()
            let closed = await world.advance(upTo: 30) { alice.hubStatus != .online }
            #expect(closed)
            alice.networkPath.update(.cellular)
            let foregroundAt = world.now
            await alice.foreground()
            let online = await world.advance(upTo: 10) { alice.hubStatus == .online }
            #expect(online)
            await world.advance(seconds: 5)
            hub.refuse(alice, forSeconds: 8)
            let droppedAt = world.now
            hub.resetConnection(of: alice)
            let back = await world.advance(upTo: 20) {
                alice.hubStatus == .online && hub.dials(from: alice).count == 4
            }
            #expect(back, "the app did not reconnect after the refused redial")

            let node = "\(AppWorld.hubHost):4242"
            let lines = alice.exportedDialLines
            #expect(lines.count == 4, "\(lines)")
            guard lines.count == 4 else { return }
            func stamp(_ date: Date) -> String { DiagnosticsSnapshot.timestamp.string(from: date) }
            // The time to connect is virtual time: whole seconds the harness let pass.
            func cameOnline(_ line: String, _ reason: String, _ net: String) -> Bool {
                line.contains("node=\(node) reason=\(reason) outcome=online(") && line.hasSuffix(".0s) net=\(net)")
            }
            #expect(lines[0].hasPrefix("  \(stamp(launchedAt))"), "\(lines[0])")
            #expect(cameOnline(lines[0], "launch", "wifi"), "\(lines[0])")
            #expect(lines[1].hasPrefix("  \(stamp(foregroundAt))"), "\(lines[1])")
            #expect(cameOnline(lines[1], "foreground", "cellular"), "\(lines[1])")
            #expect(lines[2].hasPrefix("  \(stamp(droppedAt.addingTimeInterval(5)))"), "\(lines[2])")
            #expect(lines[2].hasSuffix("node=\(node) reason=reconnect outcome=failed(connection refused) net=cellular"),
                    "\(lines[2])")
            #expect(lines[3].hasPrefix("  \(stamp(droppedAt.addingTimeInterval(10)))"), "\(lines[3])")
            #expect(cameOnline(lines[3], "reconnect", "cellular"), "\(lines[3])")
            #expect(alice.diagnosticsText.contains("\nDIALS  [ok]\n"))
            await world.shutDown()
        }
    }

    /// The hub resets the phone's connection and refuses it for 8 s. The app redials 5 s after the
    /// drop, over Wi-Fi, and is refused; a refused dial over Wi-Fi makes the next one avoid Wi-Fi
    /// (ReTiCA TCPConnection.swift:79-81, :123, :192-218; final review F-2):
    ///  - on a Mac (no interface but Wi-Fi) that dial has no path and fails at once without reaching
    ///    the hub, and the next, over Wi-Fi 10 s after the refusal, connects: the hub sees a refused
    ///    dial at +5 s and an accepted one at +15 s (reference, on the same route every 5 s, RNS
    ///    TCPInterface.py:80, would connect at +10 s);
    ///  - on an iPhone it goes over cellular, which reaches the hub, and connects at +10 s.
    /// The dial history words each ending as the product does. A minute later nothing more was dialed.
    @Test(.comprehensive, .tags(.comprehensive), arguments: [Phone.Platform.mac, .iOS])
    func aRefusedRedialOverWiFiMakesTheNextDialAvoidWiFi(on platform: Phone.Platform) async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world(platform: platform)
            await alice.launch()
            let hubMark = hub.dials(from: alice).count
            let routeMark = world.dialRoutes(of: alice, on: .hub).count
            let lineMark = alice.exportedDialLines.count
            hub.refuse(alice, forSeconds: 8)
            let droppedAt = world.elapsed
            hub.resetConnection(of: alice)
            let online = await world.advance(upTo: 20, step: 1) { alice.hubStatus == .online }
            #expect(online, "the app did not reconnect within 20 s of the drop")
            func since(_ d: Duration) -> Int { Int((d - droppedAt).components.seconds) }
            let made = world.dialRoutes(of: alice, on: .hub).dropFirst(routeMark).map { "+\(since($0.at)) \($0.route)" }
            let seen = hub.dials(from: alice).dropFirst(hubMark).map { "+\(since($0.at)) \($0.accepted ? "accepted" : "refused")" }
            let lines = Array(alice.exportedDialLines.dropFirst(lineMark))
            switch platform {
            case .mac:
                #expect(made == ["+5 any", "+10 avoidWiFi", "+15 any"], "the app's dials: \(made)")
                #expect(seen == ["+5 refused", "+15 accepted"], "the dials the hub saw: \(seen)")
                #expect(lines.count == 3, "\(lines)")
                if lines.count == 3 {
                    #expect(lines[0].contains("reason=reconnect outcome=failed(connection refused; next dial avoids Wi-Fi)"), "\(lines[0])")
                    #expect(lines[1].contains("reason=reconnect outcome=failed(no network path (off Wi-Fi))"), "\(lines[1])")
                    #expect(lines[2].contains("reason=reconnect outcome=online("), "\(lines[2])")
                }
            case .iOS:
                #expect(made == ["+5 any", "+10 avoidWiFi"], "the app's dials: \(made)")
                #expect(seen == ["+5 refused", "+10 accepted"], "the dials the hub saw: \(seen)")
                #expect(lines.count == 2, "\(lines)")
                if lines.count == 2 {
                    #expect(lines[0].contains("reason=reconnect outcome=failed(connection refused; next dial avoids Wi-Fi)"), "\(lines[0])")
                    #expect(lines[1].contains("reason=reconnect outcome=online("), "\(lines[1])")
                }
            }
            let dialed = world.dialRoutes(of: alice, on: .hub).count
            await world.advance(seconds: 60, step: 5)
            #expect(world.dialRoutes(of: alice, on: .hub).count == dialed, "the app dialed again with its connection up")
            await world.shutDown()
        }
    }

    /// The dial history survives the app's process: what the export listed before two relaunches
    /// is still listed after them, oldest first, with the dial the second process was making when
    /// it ended (the hub could not be reached) closed by the app, not left connecting.
    @Test(.comprehensive, .tags(.comprehensive)) func theDialHistoryWrittenBeforeARelaunchIsStillExported() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice) = await Self.world()
            await alice.launch()
            let first = alice.exportedDialLines
            #expect(first.count == 1, "\(first)")

            hub.stall(alice, forSeconds: 30)
            await alice.quit()
            alice.startNewProcess()
            await alice.open()
            await world.advance(seconds: 5)
            #expect(alice.hubStatus == .connecting)
            await alice.quit()
            await world.advance(seconds: 30)
            alice.startNewProcess()
            await alice.launch()

            let lines = alice.exportedDialLines
            #expect(lines.count == 3, "\(lines)")
            guard lines.count == 3, first.count == 1 else { return }
            #expect(lines[0] == first[0])
            #expect(lines[1].contains("reason=launch outcome=failed(closed by the app)"), "\(lines[1])")
            #expect(lines[2].contains("reason=launch outcome=online("), "\(lines[2])")
            await world.shutDown()
        }
    }

    /// iOS relaunches the app and it dials before its path monitor has reported anything (right
    /// after `start` a monitor's own path reads unsatisfied, even on Wi-Fi). That dial is listed as
    /// `net=unknown`, never `net=none`, which would claim there was no network; the next dial, after
    /// the monitor reported Wi-Fi, lists Wi-Fi.
    @Test func aDialBeforeThePathMonitorReportsIsListedAsUnknownNotNone() async throws {
        try await withMainSerialExecutor {
            let (world, _, alice) = await Self.world(networkReported: false)
            await alice.launch()
            alice.networkPath.update(.wifi)
            await alice.background()
            let closed = await world.advance(upTo: 30) { alice.hubStatus != .online }
            #expect(closed)
            await alice.foreground()
            let online = await world.advance(upTo: 10) { alice.hubStatus == .online }
            #expect(online)

            let lines = alice.exportedDialLines
            #expect(lines.count == 2, "\(lines)")
            guard lines.count == 2 else { return }
            #expect(lines[0].contains("reason=launch outcome=online("), "\(lines[0])")
            #expect(lines[0].hasSuffix(" net=unknown"), "\(lines[0])")
            #expect(lines[1].contains("reason=foreground outcome=online("), "\(lines[1])")
            #expect(lines[1].hasSuffix(" net=wifi"), "\(lines[1])")
            await world.shutDown()
        }
    }

    /// The tracker behind the live path monitor: `unknown` until the monitor's first report, then
    /// what it reported, `none` included.
    @Test func thePathTrackerIsUnknownUntilTheFirstReport() {
        let tracker = NetworkPathTracker()
        let client = NetworkPathClient.tracking(tracker)
        #expect(client.current() == .unknown)
        tracker.update(.cellular)
        #expect(client.current() == .cellular)
        tracker.update(.noNetwork)
        #expect(client.current() == .noNetwork)
        #expect(NetworkType.unknown.rawValue == "unknown")
        #expect(NetworkType.noNetwork.rawValue == "none")
    }

    // MARK: A locked phone (announce rate limiting plan, Task 6)

    // The hub log of 2026-11-18 shows a phone locked on home Wi-Fi reconnecting about once a
    // minute for fifty minutes after one push, each connection bound and reset 2-10 s later, with
    // no further push. These two scenarios hold the app to what it should do there. The world's
    // stores keep running their timers while "backgrounded" (AppWorld.swift, top), so a timer or
    // retry the wake left armed fires here even where a suspended iOS app would run it later; what
    // iOS itself does to a suspended app's socket is not modelled.

    /// What woke the app.
    enum Wake: String, CaseIterable, CustomTestStringConvertible, Sendable {
        /// A push carrying a message packet: the extension stashes it, the app is woken.
        case packet
        /// The hub's "propagated arrival" push: no packet, a content-available wake (`AppDelegate`
        /// sends `.pushWake` for it in the background), and the message waits on the node.
        case propagated
        var testDescription: String { rawValue }
    }

    /// Bob's phone is locked (the app closed its hub connection) and one push wakes the app: the
    /// wake dials the hub once, takes in the message, and then, the phone staying locked for an
    /// hour, the app dials nothing more.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Wake.allCases)
    func aPushWakeToALockedPhoneDialsOnceAndThenStaysQuiet(_ wake: Wake) async throws {
        try await withMainSerialExecutor {
            let net = await Self.pushNet()
            let (world, hub, alice, bob) = (net.world, net.hub, net.alice, net.bob)
            await alice.openChat(with: bob)
            await Self.lock(bob, in: world)
            let lockedAt = hub.dials(from: bob).count

            _ = try await alice.send("while locked", to: bob)
            switch wake {
            case .packet:
                let pushed = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
                #expect(pushed, "nothing was pushed to the locked phone")
                // The extension stashes and proves it; the app is woken (`.pushWake`).
                await bob.receiveWaitingPushes()
            case .propagated:
                // Nothing handles the hub's packet pushes; Alice's attempts run out and her copy
                // goes to the node, and the hub's push for that has no packet: a bare wake. The
                // world's hub sends that push itself when the node stores the copy, and it reaches
                // the backgrounded app as `.pushWake`.
                let before = bob.propagatedPushesReceived
                let woken = await world.advance(upTo: 180) { bob.propagatedPushesReceived > before }
                #expect(woken, "Alice's message never reached the node, or the hub pushed nothing for it")
            }
            let arrived = try await world.advance(upTo: 60) {
                try await bob.rows(with: alice).contains { $0.body == "while locked" }
            }
            #expect(arrived, "the wake did not take in the message")

            await Self.stayLocked(world, seconds: 3600)
            let dials = Array(hub.dials(from: bob).dropFirst(lockedAt))
            #expect(dials.count == 1, "dials while locked: \(dials)")
            let lines = bob.exportedDialLines.suffix(max(dials.count, 1))
            #expect(lines.allSatisfy { $0.contains("reason=pushWake") }, "\(lines)")
            await world.shutDown()
        }
    }

    /// Bob's phone lies locked on Wi-Fi for an hour and nobody writes to him: the app dials
    /// nothing. Then one push wakes it, and in the hour after it has dialed once.
    @Test(.comprehensive, .tags(.comprehensive)) func aLockedPhoneOnWiFiDoesNotDialEveryMinute() async throws {
        try await withMainSerialExecutor {
            let net = await Self.pushNet()
            let (world, hub, alice, bob) = (net.world, net.hub, net.alice, net.bob)
            await Self.lock(bob, in: world)
            let lockedAt = hub.dials(from: bob).count

            await Self.stayLocked(world, seconds: 3600)
            let quiet = Array(hub.dials(from: bob).dropFirst(lockedAt))
            #expect(quiet.isEmpty, "dials in a quiet locked hour: \(quiet)")

            await alice.openChat(with: bob)
            _ = try await alice.send("one push", to: bob)
            let pushed = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
            #expect(pushed, "nothing was pushed to the locked phone")
            await bob.receiveWaitingPushes()
            let arrived = try await world.advance(upTo: 60) {
                try await bob.rows(with: alice).contains { $0.body == "one push" }
            }
            #expect(arrived, "the wake did not take in the message")

            await Self.stayLocked(world, seconds: 3600)
            let dials = Array(hub.dials(from: bob).dropFirst(lockedAt))
            #expect(dials.count == 1, "dials in two locked hours with one push: \(dials)")
            let lines = bob.exportedDialLines.suffix(max(dials.count, 1))
            #expect(lines.allSatisfy { $0.contains("reason=pushWake") && $0.hasSuffix(" net=wifi") }, "\(lines)")
            await world.shutDown()
        }
    }

    // MARK: The end of a push wake

    /// Bob's phone is locked; a push wakes the app, which redials the hub and takes in the
    /// message. When the wake's hold runs out the phone is still locked, so the app closes the
    /// connection again, and Alice's next message is pushed rather than written into a socket a
    /// suspended app never reads.
    @Test func aPushWakeEndingWhileLockedClosesTheHubConnectionSoTheNextMessageIsPushed() async throws {
        try await withMainSerialExecutor {
            let net = await Self.pushNet()
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            await alice.openChat(with: bob)
            await Self.lock(bob, in: world)

            _ = try await alice.send("first", to: bob)
            let pushed = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
            #expect(pushed, "nothing was pushed to the locked phone")
            await bob.receiveWaitingPushes()
            let arrived = try await world.advance(upTo: 60) {
                try await bob.rows(with: alice).contains { $0.body == "first" }
            }
            #expect(arrived, "the wake did not take in the message")
            let redialed = await world.advance(upTo: 20) { bob.hubSocketOpen }
            #expect(redialed, "the wake did not redial the hub")

            await bob.endWakeHold()
            let closed = await world.advance(upTo: 30) { !bob.hubSocketOpen }
            #expect(closed, "the hub connection stayed open after the wake")

            _ = try await alice.send("second", to: bob)
            let pushedAgain = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
            #expect(pushedAgain, "the second message was not pushed")
            await world.shutDown()
        }
    }

    /// A push wakes the app and the person opens it before the hold runs out: the end of the hold
    /// leaves the connection open.
    @Test(.comprehensive, .tags(.comprehensive)) func aPushWakeEndingAfterThePersonOpenedTheAppKeepsTheConnection() async throws {
        try await withMainSerialExecutor {
            let net = await Self.pushNet()
            let (world, bob) = (net.world, net.bob)
            await Self.lock(bob, in: world)
            await bob.pushWake()
            let redialed = await world.advance(upTo: 20) { bob.hubSocketOpen }
            #expect(redialed, "the wake did not redial the hub")
            await bob.foreground()

            await bob.endWakeHold()
            await world.advance(seconds: 30)
            #expect(bob.hubSocketOpen, "the end of the hold closed the open app's connection")
            await world.shutDown()
        }
    }

    // MARK: Building

    /// Alice and Bob launched on the hub with the propagation node beside it, Bob registered for
    /// push with a hub that binds on full announces only, as rns-push origin/main / rns-1.6 b841395
    /// does (its response does not say it binds on quiet announces); what the hub host runs is
    /// unverified.
    private struct PushNet {
        let world: AppWorld
        let hub: Hub
        let node: NodeHost
        let alice: Phone
        let bob: Phone
    }

    private static func pushNet() async -> PushNet {
        let world = AppWorld()
        // Alice stays in front through the minute-long steps of a locked hour; her periodic sync is
        // not the subject and its ticks would fall inside those steps. Bob keeps his: a locked
        // phone's must not dial.
        let alice = world.phone("alice", periodicSync: false)
        let bob = world.phone("bob")
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        // The hub passes an announce on after a short random wait.
        await world.advance(seconds: 10)
        await bob.registerForPush(bindsPathResponses: false)
        return PushNet(world: world, hub: hub, node: node, alice: alice, bob: bob)
    }

    /// The person locks the phone: the app leaves the screen and closes its hub connection.
    private static func lock(_ phone: Phone, in world: AppWorld) async {
        await phone.background()
        let closed = await world.advance(upTo: 30) { !phone.hubSocketOpen }
        #expect(closed, "\(phone.name)'s app never closed its hub connection")
    }

    /// `seconds` of virtual time with nobody touching a phone: 5 s steps through the first 240 s
    /// (the announce probe fires 75 s after a connect), a minute at a time after that.
    private static func stayLocked(_ world: AppWorld, seconds: Int) async {
        let fine = min(240, seconds)
        await world.advance(seconds: fine, step: 5)
        if seconds > fine { await world.advance(seconds: seconds - fine, step: 60) }
    }

    /// One phone and the hub, the hub online, the app not launched.
    private static func world(networkReported: Bool = true, platform: Phone.Platform = .iOS) async -> (AppWorld, Hub, Phone) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: false, platform: platform, networkReported: networkReported)
        let hub = world.hub()
        await hub.start()
        return (world, hub, alice)
    }
}

extension Phone {
    /// The status of the app's TCP slot for the hub.
    var hubStatus: TCPClientInterface.Status? {
        store.state.node.client.endpoint.tcpClients.first?.interface.status
    }
}
