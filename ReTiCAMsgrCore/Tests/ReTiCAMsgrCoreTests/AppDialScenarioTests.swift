import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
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
    @Test func aForegroundWhileConnectingDoesNotDialAgain() async throws {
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
    @Test func aForegroundAfterADialStuckConnectingRedials() async throws {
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
    @Test func aForegroundAfterADropDialsOnce() async throws {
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
    @Test func aPushWakeWhileConnectedDoesNotDial() async throws {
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
    @Test func twentyForegroundBackgroundCyclesMakeTwentyDialsNotForty() async throws {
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
    @Test func theExportListsALaunchAForegroundAndAReconnectWithTheirOutcomes() async throws {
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

    /// The dial history survives the app's process: what the export listed before two relaunches
    /// is still listed after them, oldest first, with the dial the second process was making when
    /// it ended (the hub could not be reached) closed by the app, not left connecting.
    @Test func theDialHistoryWrittenBeforeARelaunchIsStillExported() async throws {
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

    // MARK: Building

    /// One phone and the hub, the hub online, the app not launched.
    private static func world(networkReported: Bool = true) async -> (AppWorld, Hub, Phone) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: false, networkReported: networkReported)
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
