import Testing
import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCANode
@testable import ReTiCAMsgrCore

// A phone that is taken out of the pocket twenty times during one conversation reconnects to its
// hub twenty times, and announces each time so the hub knows which connection it is on. The rest of
// the network must not hear twenty announces: hubs rate-limit them, and a peer's path to the phone
// does not change. The library's announce governor (`LXMFNode.fullAnnounceMinInterval`) lets the
// app flood one full announce per hub per 30 minutes and send QUIET ones otherwise, which only the
// hub uses. The app decides where quiet ones may go (ruling R9): to a hub it is not registered with
// for push, and to its push hub only when that hub's last `/register` response said it binds a
// phone on a quiet announce (`binds_path_responses`). A push hub that binds only on full announces
// would otherwise point its path back at the phone's dormant connection within 10 s, and messages
// for a phone on the screen would go by push.
//
// `world.floodedAnnounces(of:)` counts what an observer on the hub hears; the push hub's binding
// is modelled by the world (AppWorld.swift, top).

@MainActor
@Suite(.serialized)
struct AppAnnounceRateScenarioTests {
    private struct Net {
        let world: AppWorld
        let hub: Hub
        let node: NodeHost
        let alice: Phone
        let bob: Phone
    }

    /// Alice and Bob launched on the hub, with an observer and the propagation node beside it.
    private func net(pushHubBindsQuietAnnounces: Bool = false) async -> Net {
        let world = AppWorld()
        world.pushHubBindsQuietAnnounces = pushHubBindsQuietAnnounces
        // These scenarios count announces and step a minute at a time across half an hour; the
        // periodic sync is not their subject and its ticks would fall inside those steps.
        let alice = world.phone("alice", periodicSync: false)
        let bob = world.phone("bob", periodicSync: false)
        world.observer()
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        // The hub passes an announce on after a short random wait.
        await world.advance(seconds: 10)
        return Net(world: world, hub: hub, node: node, alice: alice, bob: bob)
    }

    /// How a message sent over a path arrives (a single packet, or over a link), as opposed to
    /// `propagated` (picked up from the propagation node).
    private static let direct: Set<String> = [ArrivalMethod.opportunistic, ArrivalMethod.direct]

    /// The person puts the phone away and takes it out again: the app closes its hub connection,
    /// then dials it again and has the hub interface up. `away` seconds pass in between.
    private func pocket(_ phone: Phone, away: Int = 3, in world: AppWorld) async {
        await phone.background()
        let closed = await world.advance(upTo: 30) { !phone.hubSocketOpen }
        #expect(closed, "\(phone.name)'s app never closed its hub connection")
        await world.advance(seconds: away)
        await phone.foreground()
        let up = await world.advance(upTo: 30) { phone.hubInterfaceUp }
        #expect(up, "\(phone.name)'s hub interface never came back up")
    }

    /// `from` writes `text` in the open chat and it shows as delivered within 30 s. Returns the hash.
    @discardableResult
    private func deliver(_ text: String, from: Phone, to: Phone, in world: AppWorld) async throws -> String {
        let hash = try await from.send(text, to: to)
        try await world.advance(upTo: 30) { try await from.status(of: hash) == MessageStatus.delivered }
        #expect(try await from.status(of: hash) == MessageStatus.delivered, "\"\(text)\" was not delivered")
        return hash
    }

    /// The messages `to` has from `from`, by body, with how each arrived.
    private func arrivals(at to: Phone, from: Phone) async throws -> [String: String] {
        var result: [String: String] = [:]
        for row in try await to.rows(with: from) where !row.isOutgoing { result[row.body] = row.arrivalMethod }
        return result
    }

    // MARK: Step 1

    /// Alice and Bob keep a conversation going while each puts the phone away and takes it out
    /// again twenty times; after every return each writes the other a line. Every line is
    /// delivered directly, none is stored on the propagation node and none needs a push. The rest
    /// of the network heard ONE announce of each phone, the one at launch; each return sent the
    /// hub a quiet one. Two minutes later (past the announce probe) it is still one.
    @Test func aConversationWithTwentyBackgroundingsFloodsOneAnnounce() async throws {
        try await withMainSerialExecutor {
            let net = await net()
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            #expect(world.floodedAnnounces(of: alice) == 1)
            #expect(world.floodedAnnounces(of: bob) == 1)
            await alice.openChat(with: bob)
            await bob.openChat(with: alice)

            for round in 1...20 {
                await pocket(alice, in: world)
                await pocket(bob, in: world)
                try await deliver("alice \(round)", from: alice, to: bob, in: world)
                try await deliver("bob \(round)", from: bob, to: alice, in: world)
                #expect(world.pushesWaiting(for: alice).isEmpty && world.pushesWaiting(for: bob).isEmpty,
                        "round \(round): a message went by push")
            }

            let atBob = try await arrivals(at: bob, from: alice)
            let atAlice = try await arrivals(at: alice, from: bob)
            #expect(atBob.count == 20 && atAlice.count == 20)
            #expect(Set(atBob.values).isSubset(of: Self.direct), "\(atBob)")
            #expect(Set(atAlice.values).isSubset(of: Self.direct), "\(atAlice)")
            #expect(net.node.store.state.pn.store.entries(forDestination: bob.address).isEmpty)
            #expect(net.node.store.state.pn.store.entries(forDestination: alice.address).isEmpty)
            #expect(world.elapsed < .seconds(30 * 60), "the rounds took \(world.elapsed)")
            #expect(world.floodedAnnounces(of: alice) == 1)
            #expect(world.floodedAnnounces(of: bob) == 1)
            let sent = world.announcesSent(by: alice)
            #expect(sent.full == 1, "alice sent \(sent.full) full announces")
            #expect(sent.quiet >= 20, "alice sent \(sent.quiet) quiet announces")

            await world.advance(seconds: 120, step: 5)
            #expect(world.floodedAnnounces(of: alice) == 1)
            #expect(world.floodedAnnounces(of: bob) == 1)
            await world.shutDown()
        }
    }

    /// Alice has been in and out of the app, so her last flood is minutes old. She changes her
    /// name: the network hears it at once (a full announce, whatever the governor's interval), and
    /// Bob's app has her new name within 5 s.
    @Test(.comprehensive, .tags(.comprehensive)) func aNameChangeAnnouncesAtOnce() async throws {
        try await withMainSerialExecutor {
            let net = await net()
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            await pocket(alice, in: world)
            await pocket(alice, in: world)
            #expect(world.floodedAnnounces(of: alice) == 1)
            let before = world.floodedAnnounces(of: alice)

            await alice.store.send(.setDisplayName("Alice"))
            // Alice is a stranger to Bob's app (normal mode, stage 3): her announce goes to his store.
            let aliceHex = alice.address.hexString
            let storedName: @MainActor () async -> String? = {
                try? await bob.database.read { db in
                    try LearnedPeerRow.where { $0.destinationHashHex.eq(aliceHex) }.fetchOne(db)?.displayName
                }
            }
            let heard = await world.advance(upTo: 5) {
                guard world.floodedAnnounces(of: alice) == before + 1 else { return false }
                return await storedName() == "Alice"
            }
            let stored = await storedName()
            #expect(heard, "flooded \(world.floodedAnnounces(of: alice)), bob has stored \(String(describing: stored))")
            await world.shutDown()
        }
    }

    /// Alice taps Announce minutes after her last flood: the network hears it at once.
    @Test(.comprehensive, .tags(.comprehensive)) func theAnnounceTapAnnouncesAtOnce() async throws {
        try await withMainSerialExecutor {
            let net = await net()
            let (world, alice) = (net.world, net.alice)
            await pocket(alice, in: world)
            await world.advance(seconds: 60, step: 5)
            #expect(world.floodedAnnounces(of: alice) == 1)
            let before = world.floodedAnnounces(of: alice)

            await alice.store.send(.announceTapped)
            let heard = await world.advance(upTo: 5) { world.floodedAnnounces(of: alice) == before + 1 }
            #expect(heard, "the tap flooded \(world.floodedAnnounces(of: alice) - before) announces")
            await world.shutDown()
        }
    }

    /// Bob is registered for push with a hub that binds on a quiet announce (after rns-push's
    /// bind-path-responses change, which its `/register` response says). Every time he takes the
    /// phone out, his return binds the new connection, and it is a quiet announce that binds it:
    /// Alice's line 12 s later (past the hub's re-pin tick) comes over the live connection, not by
    /// push. The network still heard one announce of his.
    @Test(.comprehensive, .tags(.comprehensive)) func aRegisteredPhoneIsReboundOnEveryForeground() async throws {
        try await withMainSerialExecutor {
            let net = await net(pushHubBindsQuietAnnounces: true)
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            await bob.registerForPush(bindsPathResponses: true)
            await alice.openChat(with: bob)

            for round in 1...5 {
                await pocket(bob, in: world)
                await world.advance(seconds: 12)
                #expect(world.pushBinding(of: bob)?.boundBy == .quietAnnounce,
                        "round \(round): bob's connection is bound by \(String(describing: world.pushBinding(of: bob)?.boundBy))")
                try await deliver("to bob \(round)", from: alice, to: bob, in: world)
                #expect(world.pushesWaiting(for: bob).isEmpty, "round \(round): the hub pushed to a phone on screen")
            }
            let quietlyBound: [AppWorld.PushBinding.Kind?] = Array(repeating: .quietAnnounce, count: 5)
            #expect(Array(world.pushBinding(of: bob)?.history.dropFirst() ?? []) == quietlyBound)
            let atBob = try await arrivals(at: bob, from: alice)
            #expect(atBob.count == 5 && Set(atBob.values).isSubset(of: Self.direct), "\(atBob)")
            #expect(world.floodedAnnounces(of: bob) == 1)
            await world.shutDown()
        }
    }

    /// Bob is registered for push with a hub as rns-push origin/main / rns-1.6 b841395 is (what the
    /// hub host runs is unverified): it binds only on a full announce,
    /// and its `/register` response says nothing about quiet ones. He puts the phone away and Alice
    /// writes (the hub pushes it, the extension proves it); he takes it out and, 12 s later, past
    /// the hub's re-pin tick, Alice writes again. Five times. Nothing is lost: every line is in
    /// Bob's list, each written while he was away by the time he is back, and each written while
    /// he is on the screen within 5 s, over the live connection with no push.
    @Test(.comprehensive, .tags(.comprehensive)) func aPhoneBehindAHubWithoutTask2StillGetsItsMessages() async throws {
        try await withMainSerialExecutor {
            let net = await net(pushHubBindsQuietAnnounces: false)
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            await bob.registerForPush(bindsPathResponses: false)
            await alice.openChat(with: bob)

            var worst: Duration = .zero
            var pushedWhileOnScreen = 0
            for round in 1...5 {
                await bob.background()
                let closed = await world.advance(upTo: 30) { !bob.hubSocketOpen }
                #expect(closed)
                let away = try await alice.send("away \(round)", to: bob)
                let pushed = await world.run(until: { !world.pushesWaiting(for: bob).isEmpty })
                #expect(pushed, "round \(round): nothing was pushed to bob while away")
                // The notification: the extension stashes and proves it; the app stays asleep.
                await bob.receiveWaitingPushes(wakeApp: false)
                try await world.advance(upTo: 30) { try await alice.status(of: away) == MessageStatus.delivered }
                #expect(try await alice.status(of: away) == MessageStatus.delivered, "round \(round)")
                await bob.foreground()
                let back = try await world.advance(upTo: 30) {
                    try await self.arrivals(at: bob, from: alice)["away \(round)"] != nil && bob.hubInterfaceUp
                }
                #expect(back, "round \(round): the line written while bob was away is not in his list")
                await world.advance(seconds: 12)

                let sentAt = world.elapsed
                let hash = try await alice.send("here \(round)", to: bob)
                let arrived = try await world.advance(upTo: 30) {
                    pushedWhileOnScreen += await bob.receiveWaitingPushes()
                    return try await self.arrivals(at: bob, from: alice)["here \(round)"] != nil
                }
                #expect(arrived, "round \(round): a line to bob on screen was lost")
                worst = max(worst, world.elapsed - sentAt)
                try await world.advance(upTo: 30) { try await alice.status(of: hash) == MessageStatus.delivered }
            }
            #expect(worst <= .seconds(5), "the worst line to bob on screen took \(worst)")
            #expect(pushedWhileOnScreen == 0, "\(pushedWhileOnScreen) packets to bob on screen went by push")
            let atBob = try await arrivals(at: bob, from: alice)
            #expect(atBob.count == 10, "\(atBob)")
            #expect((1...5).allSatisfy { Self.direct.contains(atBob["here \($0)"] ?? "") }, "\(atBob)")
            await world.shutDown()
        }
    }

    // MARK: Step 3

    /// Bob is registered for push with a hub whose `/register` response does not say it binds on a
    /// quiet announce. Each return sends that hub a FULL announce (which binds), so the network
    /// hears one per return; the governor stays quiet only where it may. A relaunch inside the
    /// interval announces full as well: the app still knows it is registered.
    @Test(.comprehensive, .tags(.comprehensive)) func aPushHubWithoutTheCapabilityGetsFullAnnounces() async throws {
        try await withMainSerialExecutor {
            let net = await net(pushHubBindsQuietAnnounces: false)
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            await bob.registerForPush(bindsPathResponses: false)
            await alice.openChat(with: bob)
            let before = world.announcesSent(by: bob)

            for round in 1...3 {
                await pocket(bob, in: world)
                await world.advance(seconds: 12)
                #expect(world.pushBinding(of: bob)?.boundBy == .fullAnnounce, "round \(round)")
                try await deliver("to bob \(round)", from: alice, to: bob, in: world)
            }
            let after = world.announcesSent(by: bob)
            #expect(after.full - before.full == 3, "bob sent \(after.full - before.full) full announces in 3 returns")
            #expect(world.floodedAnnounces(of: bob) == 4)
            #expect(world.pushesWaiting(for: bob).isEmpty)

            // Killed and opened again inside the governor's interval (today's default for every
            // push user): the app still knows it is registered with a hub that binds only on a full
            // announce, so the relaunch's announce is full too. Were the registration forgotten,
            // it would be quiet, the hub would re-pin to the dormant connection, and Alice's line
            // would go by push.
            let floodsBefore = world.floodedAnnounces(of: bob)
            await bob.relaunch()
            await world.advance(seconds: 12)
            #expect(world.pushBinding(of: bob)?.boundBy == .fullAnnounce, "after the relaunch")
            let relaunched = world.announcesSent(by: bob)
            #expect(relaunched.full == after.full + 1, "the relaunch sent \(relaunched.full - after.full) full announces")
            #expect(world.floodedAnnounces(of: bob) == floodsBefore + 1)
            try await deliver("to bob 4", from: alice, to: bob, in: world)
            #expect(world.pushesWaiting(for: bob).isEmpty)

            let atBob = try await arrivals(at: bob, from: alice)
            #expect(atBob.count == 4 && Set(atBob.values).isSubset(of: Self.direct), "\(atBob)")
            await world.shutDown()
        }
    }

    /// The same with a hub whose `/register` response says `binds_path_responses`: each return
    /// sends a quiet announce, which binds, and the network heard only the launch's. So does a
    /// relaunch: the app kept what the hub said.
    @Test(.comprehensive, .tags(.comprehensive)) func aPushHubWithTheCapabilityGetsQuietOnes() async throws {
        try await withMainSerialExecutor {
            let net = await net(pushHubBindsQuietAnnounces: true)
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            await bob.registerForPush(bindsPathResponses: true)
            await alice.openChat(with: bob)
            let before = world.announcesSent(by: bob)

            for round in 1...3 {
                await pocket(bob, in: world)
                await world.advance(seconds: 12)
                #expect(world.pushBinding(of: bob)?.boundBy == .quietAnnounce, "round \(round)")
                try await deliver("to bob \(round)", from: alice, to: bob, in: world)
            }
            // Killed and opened again: the registration and what the hub said are still there.
            // Checked as state: a lost registration would also announce quiet here (an
            // unregistered phone may), so the binding alone cannot show it; the relaunch in
            // `aPushHubWithoutTheCapabilityGetsFullAnnounces` covers that direction.
            await bob.relaunch()
            #expect(bob.store.state.push.lastRegistration != nil, "the relaunch forgot the registration")
            #expect(bob.store.state.pushHubBindsPathResponses == Phone.hubEntry.pushHubHex,
                    "the relaunch forgot what the hub said: \"\(bob.store.state.pushHubBindsPathResponses)\"")
            await world.advance(seconds: 12)
            #expect(world.pushBinding(of: bob)?.boundBy == .quietAnnounce, "after the relaunch")
            try await deliver("to bob 4", from: alice, to: bob, in: world)

            let after = world.announcesSent(by: bob)
            #expect(after.full == before.full, "bob sent \(after.full - before.full) full announces in 3 returns and a relaunch")
            #expect(after.quiet - before.quiet >= 4)
            #expect(world.floodedAnnounces(of: bob) == 1)
            #expect(world.pushesWaiting(for: bob).isEmpty)
            let atBob = try await arrivals(at: bob, from: alice)
            #expect(atBob.count == 4 && Set(atBob.values).isSubset(of: Self.direct), "\(atBob)")
            await world.shutDown()
        }
    }

    /// Alice's app is killed and she opens it again a minute later: the relaunch tells the hub
    /// where she is with a quiet announce (the app saved when it last flooded), the network hears
    /// nothing new, and Bob's line reaches her directly. Killed again and opened 31 minutes later,
    /// past the interval, the relaunch floods.
    @Test(.comprehensive, .tags(.comprehensive)) func aRelaunchInsideTheIntervalDoesNotFlood() async throws {
        try await withMainSerialExecutor {
            let net = await net()
            let (world, alice, bob) = (net.world, net.alice, net.bob)
            #expect(world.floodedAnnounces(of: alice) == 1)
            await world.advance(seconds: 60, step: 5)

            await alice.quit()
            await alice.relaunch()
            await world.advance(seconds: 10)
            #expect(world.floodedAnnounces(of: alice) == 1, "the relaunch flooded")
            let sent = world.announcesSent(by: alice)
            #expect(sent.full == 1 && sent.quiet >= 1, "alice sent \(sent)")
            await bob.openChat(with: alice)
            try await deliver("welcome back", from: bob, to: alice, in: world)
            #expect(Self.direct.contains(try await arrivals(at: alice, from: bob)["welcome back"] ?? ""))

            await alice.quit()
            await world.advance(seconds: 240, step: 5)
            await world.advance(seconds: 31 * 60 - 240, step: 60)
            await alice.relaunch()
            await world.advance(seconds: 10)
            #expect(world.floodedAnnounces(of: alice) == 2, "the relaunch after 31 minutes did not flood")
            await world.shutDown()
        }
    }
}
