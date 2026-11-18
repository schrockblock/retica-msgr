import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAPushCore
@testable import ReTiCAMsgrCore

// What happens to messages around the app's life on a phone: the person leaves the app straight
// after tapping Send, puts both phones away for a while, the app is killed mid-send and opened
// again, and the phone loses its connection to the hub for a minute. Alice and Bob each have the
// app, connected to one hub with a propagation node beside it.
//
// The harness's "backgrounded" app keeps running its timers on the shared clock; a suspended iOS
// app runs nothing until it is resumed. Each scenario says whether that matters to what it claims.

@MainActor
@Suite(.serialized)
struct AppLifecycleScenarioTests {
    /// Alice and Bob, both launched, with the world's hub and propagation node. `alicePropagation`:
    /// whether Alice's app uses the node.
    private func twoPhones(alicePropagation: Bool = true) async -> (AppWorld, Phone, Phone, Hub) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: alicePropagation)
        let bob = world.phone("bob")
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        return (world, alice, bob, hub)
    }

    /// How many copies of a message with body `text` the hub handed `phone`: over its open socket,
    /// or waiting as a push while its socket was closed (DATA packets to its delivery destination
    /// it can open), retries and resends included.
    private func copiesCarried(of text: String, to phone: Phone, in world: AppWorld) -> Int {
        let ring = phone.savedRatchetRing
        return (world.dataPacketsCarried(to: phone) + world.pushesWaiting(for: phone)).filter {
            PushSender.openMessage($0, identity: phone.identity, deliveryHash: phone.address, ratchets: ring)
                .map { String(decoding: $0.content, as: UTF8.self) == text } ?? false
        }.count
    }

    /// Both rows show "delivered" on `phone`.
    private func bothDelivered(_ first: String, _ second: String, on phone: Phone) async throws -> Bool {
        let a = try await phone.status(of: first)
        let b = try await phone.status(of: second)
        return a == MessageStatus.delivered && b == MessageStatus.delivered
    }

    // MARK: Test 1

    /// Alice writes Bob a long message and leaves the app the moment she taps Send. Her phone gives
    /// the app 25 s to finish: the message is delivered within them, Bob sees it once, and only
    /// then does the app close its connection to the hub and give the time back, once.
    ///
    /// Timers of the backgrounded store: they run here as on iOS, because the claim is about the
    /// borrowed background time, during which iOS does run the app.
    @Test func aMessageSentJustBeforeBackgroundingStillGoesOut() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            alice.backgroundTimeGranted.setValue(25)
            let text = TextSize.long.text(from: alice, to: bob, tag: "before I go ")
            let hash = try await alice.send(text, to: bob, thenBackground: true)
            #expect(alice.backgroundTasksBegun.value == [1], "the app did not ask for background time")

            try await world.advance(upTo: 20) { try await alice.status(of: hash) == MessageStatus.delivered }
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            await world.run(until: { alice.hubSocketIsClosed && !alice.backgroundTasksEnded.value.isEmpty })
            #expect(alice.hubSocketIsClosed, "the app kept its hub connection open after the send settled")
            #expect(alice.backgroundTasksEnded.value == [1])
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])

            // Past iOS's own expiry of the grant: nothing is ended twice, nothing reopens.
            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(alice.hubSocketIsClosed)
            #expect(alice.backgroundTasksBegun.value == [1])
            #expect(alice.backgroundTasksEnded.value == [1])

            await world.shutDown()
        }
    }

    /// What iOS gives the app when it asks for background time.
    enum Grant: String, CaseIterable, Sendable {
        /// No background task at all (iOS returns an invalid task id).
        case noTask
        /// A task whose time is already up.
        case zeroSeconds
    }

    /// As above, but iOS gives the app no time to finish. The message must not be lost or left
    /// "sending": with no background task at all, the app closes its connection at once and holds
    /// the message (still "sending", not failed, Bob has nothing); once Alice opens the app again,
    /// it is delivered, and Bob sees it once.
    ///
    /// Timers of the backgrounded store keep running here for the minute Alice is away; on iOS
    /// they would fire on resume instead. The send is held, so its retries count nothing either
    /// way, and the clock has moved on by the foreground in both: what the row shows during the
    /// minute and after the foreground is the same.
    @Test(arguments: Grant.allCases)
    func aMessageSentJustBeforeBackgroundingWithNoTimeGoesOutOnReturn(grant: Grant) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            alice.backgroundTimeGranted.setValue(grant == .noTask ? nil : 0)
            let text = TextSize.long.text(from: alice, to: bob, tag: "no time ")
            let hash = try await alice.send(text, to: bob, thenBackground: true)
            await world.run(until: { alice.hubSocketIsClosed })
            #expect(alice.hubSocketIsClosed, "the app kept its hub connection open with no background time")

            await world.advance(seconds: 60, step: 5)
            let whileAway = try await alice.status(of: hash)
            switch grant {
            case .noTask:
                // The sockets closed at once and the app held the send: it waits, unsent, neither
                // failed nor handed to the node, and Bob has nothing yet.
                #expect(whileAway == MessageStatus.sending)
                #expect(try await bob.rows(with: alice).isEmpty)
            case .zeroSeconds:
                // A grant that is already up still lets the work in hand finish in the same
                // instant here (the simulated network takes no time), so the row may already be
                // delivered; it must not have failed.
                #expect(whileAway == MessageStatus.sending || whileAway == MessageStatus.delivered)
            }
            await alice.foreground()
            try await world.advance(upTo: 300, step: 5) { try await alice.status(of: hash) == MessageStatus.delivered }
            #expect(try await alice.status(of: hash) == MessageStatus.delivered, "while away the row was \(whileAway ?? "missing")")
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            #expect(alice.backgroundTasksBegun.value.count == alice.backgroundTasksEnded.value.count,
                    "a background task was never given back")

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    // MARK: Test 2

    /// Alice and Bob put their phones away for ten minutes, then open the app again and each writes
    /// the other a short and a long message. All four are delivered; each of them sees each
    /// message once.
    ///
    /// Timers of the backgrounded stores: they run here through the ten minutes (path and link
    /// upkeep, the announce probe of the last connect); on iOS they would fire on resume. With both
    /// sockets closed, nothing they do goes anywhere, so the claim about after the foreground holds.
    @Test func afterBackgroundAndForegroundMessagesFlowBothWays() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            await bob.openChat(with: alice)
            await alice.background()
            await bob.background()
            #expect(alice.hubSocketIsClosed && bob.hubSocketIsClosed, "an idle app kept its hub connection on background")
            await world.advance(seconds: 600, step: 30)

            await alice.foreground()
            await bob.foreground()
            await alice.openChat(with: bob)
            await bob.openChat(with: alice)

            var sent: [(sender: Phone, recipient: Phone, text: String, hash: String)] = []
            for (sender, recipient) in [(alice, bob), (bob, alice)] {
                for size in [TextSize.short, .long] {
                    let text = size.text(from: sender, to: recipient, tag: "\(sender.name) back ")
                    let hash = try await sender.send(text, to: recipient)
                    sent.append((sender, recipient, text, hash))
                    await world.advance(seconds: 2)
                }
            }
            for message in sent {
                try await world.advance(upTo: 120) { try await message.sender.status(of: message.hash) == MessageStatus.delivered }
                #expect(try await message.sender.status(of: message.hash) == MessageStatus.delivered,
                        "\(message.sender.name)'s \(message.text.count)-character message")
            }
            try await world.run(until: {
                let atAlice = try await alice.rows(with: bob).count
                let atBob = try await bob.rows(with: alice).count
                return atAlice == 4 && atBob == 4
            })
            let atAlice = try await alice.rows(with: bob)
            let atBob = try await bob.rows(with: alice)
            for message in sent {
                let atRecipient = message.recipient === alice ? atAlice : atBob
                #expect(atRecipient.filter { !$0.isOutgoing && $0.body == message.text }.count == 1,
                        "\(message.recipient.name) does not show \(message.sender.name)'s message exactly once")
            }
            #expect(atAlice.count == 4)
            #expect(atBob.count == 4)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    // MARK: Test 3

    /// Bob is out of reach; Alice, who has no propagation node, writes to him, and her app is
    /// killed while the message is still sending. Bob comes back in reach and Alice opens the app
    /// again: the app sends the message again (under a new hash) and it is delivered. Alice still
    /// sees one row for it, Bob one.
    ///
    /// Timers of a backgrounded store do not come into it: Alice's app is killed, not backgrounded,
    /// and Bob's stays in the foreground.
    @Test func aMessageStillSendingWhenTheAppIsKilledIsSentAfterRelaunch() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones(alicePropagation: false)
            await alice.openChat(with: bob)
            bob.loseSocket()
            let text = TextSize.short.text(from: alice, to: bob, tag: "killed ")
            let hash = try await alice.send(text, to: bob)
            await world.advance(seconds: 5)
            #expect(try await alice.status(of: hash) == MessageStatus.sending)

            await alice.quit()
            bob.restoreSocket()
            await alice.relaunch()

            var row: Message?
            try await world.advance(upTo: 300, step: 5) {
                row = try await alice.rows(with: bob).first { $0.body == text }
                return row?.status == MessageStatus.delivered
            }
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.map(\.body) == [text])
            #expect(atAlice.first?.status == MessageStatus.delivered)
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    /// As above, but Alice's app uses the propagation node, and the message was already stored on
    /// it when her app was killed. After she opens the app again it is not sent again: the row
    /// stays "stored", no second copy reaches Bob's phone, and when Bob opens his app he fetches it
    /// from the node and sees it once.
    ///
    /// Timers of a backgrounded store: Bob's app is backgrounded only for the instant it takes to
    /// put the phone away and take it out again; nothing claimed depends on it.
    @Test func aMessageAlreadyStoredWhenTheAppIsKilledIsNotSentAgainAfterRelaunch() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            bob.loseSocket()
            let text = TextSize.short.text(from: alice, to: bob, tag: "stored ")
            let hash = try await alice.send(text, to: bob)
            try await world.advance(upTo: 600, step: 10) { try await alice.status(of: hash) == MessageStatus.propagated }
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)

            await alice.quit()
            bob.restoreSocket()
            await alice.relaunch()
            await world.advance(seconds: 60, step: 5)
            #expect(copiesCarried(of: text, to: bob, in: world) == 0, "Alice's relaunched app sent the stored message again")

            // Bob puts his phone away and takes it out again: the app redials and syncs.
            await bob.background()
            await bob.foreground()
            try await world.advance(upTo: 120) {
                try await !bob.rows(with: alice).isEmpty && bob.store.state.propagationSyncState == .complete
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.map(\.body) == [text])
            #expect(atAlice.first?.status == MessageStatus.propagated)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(copiesCarried(of: text, to: bob, in: world) == 0)

            await world.shutDown()
        }
    }

    // MARK: Test 4

    /// Alice and Bob exchange a message each way, both delivered. Both phones restart the app.
    /// Five minutes later nothing has been sent again: each still shows one row per message, the
    /// sent ones still "delivered", and no second copy reached either phone.
    ///
    /// No store is backgrounded.
    @Test func aDeliveredMessageIsNotSentAgainAfterRelaunch() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            await bob.openChat(with: alice)
            let toBob = TextSize.short.text(from: alice, to: bob, tag: "once ")
            let toAlice = TextSize.short.text(from: bob, to: alice, tag: "back ")
            let hashToBob = try await alice.send(toBob, to: bob)
            try await world.advance(upTo: 120) { try await alice.status(of: hashToBob) == MessageStatus.delivered }
            let hashToAlice = try await bob.send(toAlice, to: alice)
            try await world.advance(upTo: 120) { try await bob.status(of: hashToAlice) == MessageStatus.delivered }
            #expect(try await alice.status(of: hashToBob) == MessageStatus.delivered)
            #expect(try await bob.status(of: hashToAlice) == MessageStatus.delivered)
            try await world.run(until: {
                let atAlice = try await alice.rows(with: bob).count
                let atBob = try await bob.rows(with: alice).count
                return atAlice == 2 && atBob == 2
            })
            let copiesToBob = copiesCarried(of: toBob, to: bob, in: world)
            let copiesToAlice = copiesCarried(of: toAlice, to: alice, in: world)
            #expect(copiesToBob >= 1)
            #expect(copiesToAlice >= 1)

            // A minute later they restart the app (a relaunch in the same instant as the send would
            // find no message older than the launch to look at).
            await world.advance(seconds: 60, step: 5)
            await alice.quit()
            await bob.quit()
            await bob.relaunch()
            await alice.relaunch()
            await world.advance(seconds: 300, step: 10)

            let atAlice = try await alice.rows(with: bob)
            let atBob = try await bob.rows(with: alice)
            #expect(atAlice.map(\.body) == [toBob, toAlice])
            #expect(atBob.map(\.body) == [toBob, toAlice])
            #expect(atAlice.first { $0.isOutgoing }?.status == MessageStatus.delivered)
            #expect(atBob.first { $0.isOutgoing }?.status == MessageStatus.delivered)
            #expect(copiesCarried(of: toBob, to: bob, in: world) == copiesToBob, "Alice's app sent her delivered message again")
            #expect(copiesCarried(of: toAlice, to: alice, in: world) == copiesToAlice, "Bob's app sent his delivered message again")

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    // MARK: Test 7

    /// Alice's phone loses touch with the hub for a minute (out of range: the connection stays
    /// open, nothing gets through). She writes Bob a short and a long message meanwhile. When she
    /// is back in range both are delivered, and Bob sees each once. Today they end stored on the
    /// node instead, and Bob, online all along, sees them only when he next opens his app; he then
    /// sees each once.
    ///
    /// No store is backgrounded until Bob opens his app at the end, for an instant.
    @Test func aSendWhileTheSocketIsDownGoesOutWhenItReturns() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            alice.loseSocket()
            let short = TextSize.short.text(from: alice, to: bob, tag: "away ")
            let long = TextSize.long.text(from: alice, to: bob, tag: "out of range ")
            let shortHash = try await alice.send(short, to: bob)
            await world.advance(seconds: 2)
            let longHash = try await alice.send(long, to: bob)
            await world.advance(seconds: 58, step: 5)
            alice.restoreSocket()

            try await world.advance(upTo: 300, step: 5) { try await bothDelivered(shortHash, longHash, on: alice) }
            let shortStatus = try await alice.status(of: shortHash)
            let longStatus = try await alice.status(of: longHash)
            withKnownIssue("a send made while out of range spends its direct attempts unheard and ends stored on the node, not delivered, though Bob is online") {
                #expect(shortStatus == MessageStatus.delivered)
            }
            withKnownIssue("a send made while out of range spends its direct attempts unheard and ends stored on the node, not delivered, though Bob is online") {
                #expect(longStatus == MessageStatus.delivered)
            }
            try await world.run(until: { try await bob.rows(with: alice).count == 2 }, timeout: .seconds(2))
            let beforeBobOpensTheApp = try await bob.rows(with: alice)
            withKnownIssue("Bob, online throughout, does not get messages that went to the node until his app next syncs") {
                #expect(beforeBobOpensTheApp.map(\.body).sorted() == [short, long].sorted())
            }

            // Not lost: when Bob next opens his app, it fetches what the node holds, once each.
            try await assertBobHasEachOnceAfterHeOpensTheApp(bob, from: alice, bodies: [short, long], world: world)
            let atBob = try await bob.rows(with: alice)
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.count == 2)
            #expect(atAlice.allSatisfy { $0.status == MessageStatus.delivered || $0.status == MessageStatus.propagated },
                    "Alice's rows ended \(atAlice.map(\.status))")

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    /// Bob puts his phone away and opens it again (the app redials and syncs from the node); he
    /// then has exactly one row for each of `bodies` from `sender`, and nothing else.
    private func assertBobHasEachOnceAfterHeOpensTheApp(_ bob: Phone, from sender: Phone, bodies: [String],
                                                       world: AppWorld) async throws {
        await bob.background()
        await bob.foreground()
        try await world.advance(upTo: 120) {
            let count = try await bob.rows(with: sender).count
            return count == bodies.count && bob.store.state.propagationSyncState == .complete
        }
        let atBob = try await bob.rows(with: sender)
        #expect(atBob.map(\.body).sorted() == bodies.sorted())
    }

    /// Alice's connection to the hub really breaks (the hub resets it) and the hub turns her
    /// redials away for 30 s. She writes Bob a short and a long message while it is down. Her app
    /// redials on its own; once the connection is back up, both are delivered and Bob sees each
    /// once. Today they end stored on the node instead, and Bob sees them only when he next opens
    /// his app; he then sees each once.
    ///
    /// No store is backgrounded until Bob opens his app at the end, for an instant.
    @Test func aSendWhileTheConnectionHasDroppedGoesOutAfterTheRedial() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub) = await twoPhones()
            await alice.openChat(with: bob)
            hub.drop(alice, refusingRedialsForSeconds: 30)
            await world.settle()
            #expect(alice.hubSocketIsClosed)
            let short = TextSize.short.text(from: alice, to: bob, tag: "dropped ")
            let long = TextSize.long.text(from: alice, to: bob, tag: "dropped ")
            let shortHash = try await alice.send(short, to: bob)
            await world.advance(seconds: 2)
            let longHash = try await alice.send(long, to: bob)
            #expect(alice.hubSocketIsClosed)

            try await world.advance(upTo: 300, step: 5) { try await bothDelivered(shortHash, longHash, on: alice) }
            #expect(alice.refusedDials >= 1, "the app never redialed while the hub refused it")
            #expect(!alice.hubSocketIsClosed, "the app never got its connection back")
            let shortStatus = try await alice.status(of: shortHash)
            let longStatus = try await alice.status(of: longHash)
            withKnownIssue("a send made while the hub connection is down spends its direct attempts and ends stored on the node, not delivered after the redial, though Bob is online") {
                #expect(shortStatus == MessageStatus.delivered)
            }
            withKnownIssue("a send made while the hub connection is down spends its direct attempts and ends stored on the node, not delivered after the redial, though Bob is online") {
                #expect(longStatus == MessageStatus.delivered)
            }
            try await world.run(until: { try await bob.rows(with: alice).count == 2 }, timeout: .seconds(2))
            let beforeBobOpensTheApp = try await bob.rows(with: alice)
            withKnownIssue("Bob, online throughout, does not get messages that went to the node until his app next syncs") {
                #expect(beforeBobOpensTheApp.map(\.body).sorted() == [short, long].sorted())
            }

            // Not lost: when Bob next opens his app, it fetches what the node holds, once each.
            try await assertBobHasEachOnceAfterHeOpensTheApp(bob, from: alice, bodies: [short, long], world: world)
            let atBob = try await bob.rows(with: alice)
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.count == 2)
            #expect(atAlice.allSatisfy { $0.status == MessageStatus.delivered || $0.status == MessageStatus.propagated },
                    "Alice's rows ended \(atAlice.map(\.status))")

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }
}
