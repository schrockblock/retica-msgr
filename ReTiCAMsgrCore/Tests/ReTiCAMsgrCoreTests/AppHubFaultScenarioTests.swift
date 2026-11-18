import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

// What happens to messages when the hub misbehaves, and over a long time with the apps running:
// the hub restarts and forgets everything; it restarts and then ignores what the phones write for
// a while, as rnsd does until its identity has loaded; a week passes with both apps running; and
// a hub that forgets the paths nobody has used, as reference Reticulum does. Alice and Bob each
// have the app, connected to one hub with a propagation node beside it.
//
// Some expectations read what the HUB holds (`Hub.knowsPath`), not what a person sees. They are
// the premise of a scenario ("the new hub really knew nothing", "the deaf hub really missed the
// announce"), checked so that what the person sees is known to come from the fault the scenario
// names.
//
// The world's propagation node announces once, when it starts (ReTiCA's `LXMFServiceNode`
// announces on enabling node mode). After a hub restart the new hub never learns it again, so in
// these scenarios a message that cannot reach its recipient after a restart cannot be stored for
// pickup either. A reference lxmd re-announces every `announce_interval` when one is configured.

@MainActor
@Suite(.serialized)
struct AppHubFaultScenarioTests {
    /// The app's unprompted re-announce interval, in seconds.
    private static let tenHours = Int(AppFeature.reannounceInterval.components.seconds)

    /// Alice and Bob, both launched, with the world's hub and propagation node. Returns, as `launched`,
    /// the time since the world began at which both apps had been opened: each app's ten-hour
    /// re-announce counts from there.
    private func twoPhones(hubForgetsUnusedPathsAfter linger: TimeInterval? = nil)
        async -> (world: AppWorld, alice: Phone, bob: Phone, hub: Hub, launched: Int)
    {
        let world = AppWorld()
        let alice = world.phone("alice")
        let bob = world.phone("bob")
        let node = world.propagationNode()
        let hub = world.hub()
        if let linger { hub.forgetsUnusedPaths(after: linger) }
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        return (world, alice, bob, hub, Int(world.elapsed.components.seconds))
    }

    /// Alice writes Bob "hi bob" and Bob answers "hi alice": each is delivered and shown once.
    /// Both chats stay open.
    private func exchange(_ world: AppWorld, _ alice: Phone, _ bob: Phone) async throws {
        await alice.openChat(with: bob)
        await bob.openChat(with: alice)
        for (sender, recipient, text) in [(alice, bob, "hi bob"), (bob, alice, "hi alice")] {
            let hash = try await sender.send(text, to: recipient)
            try await world.advance(upTo: 60) { try await sender.status(of: hash) == MessageStatus.delivered }
            #expect(try await sender.status(of: hash) == MessageStatus.delivered, "\(sender.name)'s first message")
            try await world.run(until: { try await recipient.rows(with: sender).contains { $0.body == text } })
            #expect(try await recipient.rows(with: sender).filter { $0.body == text }.count == 1)
        }
    }

    private struct Sent {
        let sender: Phone
        let recipient: Phone
        let text: String
        let hash: String
    }

    /// Each of `senders` writes the other phone a short and a long message.
    private func shortAndLong(from senders: [(Phone, Phone)], tag: String, _ world: AppWorld) async throws -> [Sent] {
        var sent: [Sent] = []
        for (sender, recipient) in senders {
            for size in [TextSize.short, .long] {
                let text = size.text(from: sender, to: recipient, tag: "\(sender.name) \(tag) ")
                let hash = try await sender.send(text, to: recipient)
                sent.append(Sent(sender: sender, recipient: recipient, text: text, hash: hash))
                await world.advance(seconds: 2)
            }
        }
        return sent
    }

    /// Every message is `delivered` within `seconds`, and each recipient shows each exactly once,
    /// with `earlier` rows already in each phone's chat (Alice's, Bob's). Then 90 s pass and nothing
    /// changes.
    private func expectAllDeliveredOnce(_ sent: [Sent], within seconds: Int, earlier: (alice: Int, bob: Int),
                                        _ world: AppWorld, _ alice: Phone, _ bob: Phone) async throws {
        try await world.advance(upTo: seconds) {
            for message in sent where try await message.sender.status(of: message.hash) != MessageStatus.delivered {
                return false
            }
            return true
        }
        for message in sent {
            #expect(try await message.sender.status(of: message.hash) == MessageStatus.delivered,
                    "\(message.sender.name)'s \(message.text.count)-character message")
        }
        // Each message is one row in the chat on each phone.
        let expected = (alice: earlier.alice + sent.count, bob: earlier.bob + sent.count)
        try await world.run(until: {
            let atAlice = try await alice.rows(with: bob).count
            let atBob = try await bob.rows(with: alice).count
            return atAlice == expected.alice && atBob == expected.bob
        })
        let atAlice = try await alice.rows(with: bob)
        let atBob = try await bob.rows(with: alice)
        for message in sent {
            let atRecipient = message.recipient === alice ? atAlice : atBob
            #expect(atRecipient.filter { !$0.isOutgoing && $0.body == message.text }.count == 1,
                    "\(message.recipient.name) does not show \(message.sender.name)'s message exactly once")
        }
        #expect(atAlice.count == expected.alice)
        #expect(atBob.count == expected.bob)

        await world.advance(seconds: 90, step: 5)
        for message in sent {
            #expect(try await message.sender.status(of: message.hash) == MessageStatus.delivered)
        }
        #expect(try await alice.rows(with: bob) == atAlice)
        #expect(try await bob.rows(with: alice) == atBob)
    }

    /// The library's checks of whether the hub heard this app's announce, one per hub connection.
    private func probes(_ phone: Phone) -> [LXMFNode.AnnounceProbe] {
        Array(phone.store.state.node.client.announceProbes.values)
    }

    // MARK: Test 5

    /// The hub's process restarts with the same identity and forgets everything it knew. Both
    /// phones see their connection drop, dial again on their own and announce on the new
    /// connection. Half a minute later each writes the other a short and a long message: all four
    /// are delivered, and each of them sees each message once.
    @Test func afterTheHubRestartsMessagesFlowAgain() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub, _) = await twoPhones()
            try await exchange(world, alice, bob)
            await world.advance(seconds: 60, step: 5)
            #expect(hub.knowsPath(to: alice) && hub.knowsPath(to: bob))

            let restartedAt = world.elapsed
            await hub.restart()
            // The new process really knows nothing: no path to either phone, nobody's identity.
            #expect(hub.restarts == 1)
            #expect(hub.store.state.learned.isEmpty, "the restarted hub still holds paths")
            #expect(hub.store.state.transport.knownDestinations.isEmpty, "the restarted hub still knows identities")

            await world.advance(seconds: 30, step: 5)
            for phone in [alice, bob] {
                // Each app dialed again by itself, and the new hub took the dial.
                #expect(phone.lastHubConnect.map { $0 > restartedAt } == true, "\(phone.name) never dialed the new hub")
                #expect(phone.store.state.connection == .connected)
                // Its announce on the new connection reached the hub, well before the library's
                // own check (75 s after the connect) could have repaired a lost one.
                #expect(hub.knowsPath(to: phone), "the new hub has not heard \(phone.name)'s reconnect announce")
            }

            let sent = try await shortAndLong(from: [(alice, bob), (bob, alice)], tag: "again", world)
            try await expectAllDeliveredOnce(sent, within: 300, earlier: (2, 2), world, alice, bob)
            await world.shutDown()
        }
    }

    // MARK: Test 6

    /// The hub restarts and, as rnsd does until its identity has loaded, ignores everything the
    /// phones write to it for its first minute, so the announce each app makes on reconnecting is
    /// lost. Ninety seconds after the restart the hub still knows neither phone: a message to
    /// either could not be routed. Each phone's library asks the hub 75 s after the connect whether
    /// it knows it, gets no answer, and announces again: three minutes after the restart the hub
    /// knows both, and each of them writes the other a short and a long message: all four are
    /// delivered, each shown once.
    @Test func afterTheHubRestartsDeafForAMinuteMessagesFlowAgain() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub, _) = await twoPhones()
            try await exchange(world, alice, bob)
            await world.advance(seconds: 60, step: 5)

            let restartedAt = world.elapsed
            await hub.restart()
            hub.deaf(to: alice, forSeconds: 60)
            hub.deaf(to: bob, forSeconds: 60)

            await world.advance(seconds: 90, step: 5)
            for phone in [alice, bob] {
                #expect(phone.lastHubConnect.map { $0 > restartedAt } == true, "\(phone.name) never dialed the new hub")
                #expect(hub.framesNotHeard(from: phone) > 0, "\(phone.name) wrote nothing while the hub was deaf")
                // The gap: the reconnect announce was lost and the library's repair is not due yet.
                #expect(!hub.knowsPath(to: phone), "90 s after the restart the hub already knows \(phone.name)")
            }

            await world.advance(seconds: 90, step: 5)
            for phone in [alice, bob] {
                #expect(hub.knowsPath(to: phone), "3 min after the restart the hub still does not know \(phone.name)")
                // It was the library's repair announce: one, on this connection, and it was heard.
                #expect(probes(phone).map(\.repairs) == [1], "\(phone.name)'s checks: \(probes(phone))")
                #expect(probes(phone).map(\.phase) == [.done], "\(phone.name)'s checks: \(probes(phone))")
            }

            let sent = try await shortAndLong(from: [(alice, bob), (bob, alice)], tag: "later", world)
            try await expectAllDeliveredOnce(sent, within: 300, earlier: (2, 2), world, alice, bob)
            await world.shutDown()
        }
    }

    /// As test 6, but the new hub ignores both phones for 200 s, past both of the library's checks
    /// on that connection: each phone dials again 5 s after the restart, asks at 80 and 170 s and
    /// announces again at 95 and 185 s, and the hub hears none of it. Nothing more is tried on that
    /// connection. Five minutes after the restart Alice writes Bob: the hub has no route to him
    /// (nor to the propagation node, see the top of this file), and her message fails. It stays
    /// that way until the apps' ten-hour re-announce, almost ten hours after the restart: then the
    /// hub knows both phones again, and a message goes through.
    @Test func afterTheHubRestartsDeafPastBothChecksThePhonesAreUnreachableUntilTheirNextTenHourAnnounce() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub, launched) = await twoPhones()
            try await exchange(world, alice, bob)
            await world.advance(seconds: 60, step: 5)

            await hub.restart()
            hub.deaf(to: alice, forSeconds: 200)
            hub.deaf(to: bob, forSeconds: 200)
            await world.advance(seconds: 300, step: 5)
            for phone in [alice, bob] {
                #expect(!hub.knowsPath(to: phone), "the hub heard \(phone.name) after all")
                // Both repairs spent and unheard; nothing more on this connection.
                #expect(probes(phone).map(\.repairs) == [2], "\(phone.name)'s checks: \(probes(phone))")
                #expect(probes(phone).map(\.phase) == [.done], "\(phone.name)'s checks: \(probes(phone))")
            }
            #expect(!hub.knowsPath(toDestination: world.propagationNodeAddress))

            // Alice's app still holds its route to Bob (a week's life), so Send is enabled.
            let hash = try await alice.send("are you there", to: bob)
            try await world.advance(upTo: 300, step: 5) { try await alice.status(of: hash) != MessageStatus.sending }
            let status = try await alice.status(of: hash)
            withKnownIssue("after a hub restart that ignores the phones past both of the library's announce checks (over 185 s), neither phone is reachable through the hub until its next ten-hour announce") {
                #expect(status == MessageStatus.delivered)
            }
            #expect(status == MessageStatus.failed, "what Alice sees instead")
            #expect(try await bob.rows(withBody: "are you there").isEmpty)

            // Until the apps' ten-hour re-announce nothing changes.
            let tick = launched + Self.tenHours
            let now = Int(world.elapsed.components.seconds)
            await world.advance(seconds: tick - 30 - now, step: 3600)
            #expect(!hub.knowsPath(to: alice) && !hub.knowsPath(to: bob), "something else repaired it before the ten-hour announce")
            await world.advance(seconds: 60, step: 5)
            #expect(hub.knowsPath(to: alice) && hub.knowsPath(to: bob), "the ten-hour announce did not reach the hub")

            let sent = try await shortAndLong(from: [(alice, bob)], tag: "now", world)
            // Alice's chat also holds her failed message; Bob's does not.
            try await expectAllDeliveredOnce(sent, within: 120, earlier: (3, 2), world, alice, bob)
            #expect(try await alice.status(of: hash) == MessageStatus.failed)
            await world.shutDown()
        }
    }

    // MARK: Test 8

    /// Both apps run for a week and neither person writes anything. Every ten hours each app
    /// announces again on its own, and the hub hears it. After the week Alice writes Bob a short and
    /// a long message: both are delivered, and Bob sees each once.
    @Test func aContactNotHeardForAWeekIsStillReachable() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub, launched) = await twoPhones()
            await alice.openChat(with: bob)
            await bob.openChat(with: alice)
            // Through the library's check after the launch, finely, so that it ends with the hub's
            // answer and no repair announce: from here on only the app announces.
            await world.advance(seconds: 240, step: 5)
            for phone in [alice, bob] {
                #expect(probes(phone).map(\.phase) == [.done] && probes(phone).map(\.repairs) == [0],
                        "\(phone.name)'s checks: \(probes(phone))")
            }

            let week = Int(ReTiCATransport.Transport.pathExpiry) + 3600
            var ticks = 0
            while true {
                let tick = launched + (ticks + 1) * Self.tenHours
                guard tick + 240 < week else { break }
                let now = Int(world.elapsed.components.seconds)
                await world.advance(seconds: tick - 10 - now, step: 3600)
                // Finely through each re-announce and the 240 s after it.
                await world.advance(seconds: 250, step: 5)
                ticks += 1
                for phone in [alice, bob] {
                    let heard = hub.store.state.learned[phone.address]?.learnedAt
                    #expect(heard.map { world.now.timeIntervalSince($0) < 300 } == true,
                            "the hub did not hear \(phone.name)'s announce \(ticks)")
                }
            }
            #expect(ticks == 16)
            let now = Int(world.elapsed.components.seconds)
            await world.advance(seconds: week - now, step: 3600)
            // Only the app's own announces kept the route: the library never repaired one.
            for phone in [alice, bob] {
                #expect(probes(phone).map(\.repairs) == [0], "\(phone.name)'s checks: \(probes(phone))")
            }

            let sent = try await shortAndLong(from: [(alice, bob)], tag: "week", world)
            try await expectAllDeliveredOnce(sent, within: 300, earlier: (0, 0), world, alice, bob)
            await world.shutDown()
        }
    }

    // MARK: A hub that forgets idle phones (models reference RNS 1.6; evidence about the MODEL)

    /// The hub forgets a path nobody has routed anything along 1 h 45 min after its announce, as
    /// reference Reticulum 1.6 does (`Hub.forgetsUnusedPaths`: modelled from reading
    /// Transport.py's `UNUSED_PATH_LINGER`, not reproduced against a real rnsd). Both phones sit
    /// idle for three hours: no one writes. Then Alice writes Bob a short message. The hub has
    /// forgotten Bob and drops it; Alice's app hands it to the propagation node (still known: the
    /// apps' syncs routed along that path), so she sees "stored", not "delivered", and Bob gets it
    /// from the node. It stays so until Bob's app re-announces at its ten-hour mark: a message
    /// after that is delivered.
    @Test func anIdlePhoneBehindAHubThatForgetsUnusedPathsIsStillReachable() async throws {
        try await withMainSerialExecutor {
            let linger: TimeInterval = 60 * 60 * 1.75
            let (world, alice, bob, hub, launched) = await twoPhones(hubForgetsUnusedPathsAfter: linger)
            await alice.openChat(with: bob)
            await world.advance(seconds: 240, step: 5)
            await world.advance(seconds: 3 * 3600 - 240, step: 600)
            #expect(!hub.knowsPath(to: bob), "the hub did not forget idle Bob")
            #expect(hub.knowsPath(toDestination: world.propagationNodeAddress), "the hub forgot the node the apps sync with")

            let hash = try await alice.send("still there?", to: bob)
            try await world.advance(upTo: 300, step: 5) { try await alice.status(of: hash) != MessageStatus.sending }
            let status = try await alice.status(of: hash)
            withKnownIssue("behind a hub that drops unused paths after 1 h 45 min (reference RNS 1.6), a phone that re-announces every ten hours is unreachable through the hub between announces") {
                #expect(status == MessageStatus.delivered)
            }
            #expect(status == MessageStatus.propagated, "what Alice sees instead (\"Stored for pickup\")")
            try await world.advance(upTo: 300, step: 5) { try await !bob.rows(withBody: "still there?").isEmpty }
            let atBob = try await bob.rows(withBody: "still there?")
            #expect(atBob.count == 1)
            #expect(atBob.first?.arrivalMethod == ArrivalMethod.propagated, "Bob's copy did not come from the node")

            // Bob's app announces again at its ten-hour mark; the hub stores a fresh path.
            let tick = launched + Self.tenHours
            let now = Int(world.elapsed.components.seconds)
            await world.advance(seconds: tick - 30 - now, step: 3600)
            #expect(!hub.knowsPath(to: bob))
            await world.advance(seconds: 60, step: 5)
            #expect(hub.knowsPath(to: bob), "Bob's ten-hour announce did not reach the hub")
            let sent = try await shortAndLong(from: [(alice, bob)], tag: "tick", world)
            try await expectAllDeliveredOnce(sent, within: 120, earlier: (1, 1), world, alice, bob)
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)
            #expect(try await bob.rows(withBody: "still there?").count == 1)
            await world.shutDown()
        }
    }
}
