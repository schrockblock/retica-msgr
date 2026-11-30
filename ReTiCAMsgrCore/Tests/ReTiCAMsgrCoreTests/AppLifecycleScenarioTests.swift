import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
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
    /// whether Alice's app uses the node. `periodicSync`: each app's periodic sync from the node runs
    /// (off where a scenario must not lean on a tick).
    private func twoPhones(alicePropagation: Bool = true,
                           periodicSync: (alice: Bool, bob: Bool) = (true, true)) async -> (AppWorld, Phone, Phone, Hub) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: alicePropagation, periodicSync: periodicSync.alice)
        let bob = world.phone("bob", periodicSync: periodicSync.bob)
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
        /// A task whose time is already up. In this harness the send in hand still finishes in the
        /// same instant (the simulated network takes no time), so this case does NOT exercise the
        /// expiry path; `aSendStillInFlightWhenBackgroundTimeRunsOutIsHeldAndFinishesOnReturn` does.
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
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((Grant.allCases).dropFirst()))
    func aMessageSentJustBeforeBackgroundingWithNoTimeGoesOutOnReturnFamily(grant: Grant) async throws {
        try await aMessageSentJustBeforeBackgroundingWithNoTimeGoesOutOnReturn(grant: grant)
    }

    /// The main run keeps the first case; the others are `aMessageSentJustBeforeBackgroundingWithNoTimeGoesOutOnReturnFamily` (comprehensive).
    @Test(arguments: Array((Grant.allCases).prefix(1)))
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

    /// Alice's phone loses signal for a minute without the app noticing: the connection stays
    /// "open", nothing gets through (`loseSocket()`). She writes Bob a long message meanwhile.
    /// Every direct attempt goes unheard; the message is handed to the propagation node and ends
    /// "stored": never "failed", never stuck "sending". Bob, an online iPhone registered with the
    /// hub, is told by the hub's push, syncs, and has it exactly once. Nothing is lost.
    ///
    /// Why a long message survives the minute: its copy for the node goes as a transfer over the
    /// link to the node, the transfer fails on the silent link, and that closes the link; a copy
    /// is not charged an attempt while the link to the node is being re-opened, so its budget
    /// outlasts the outage. A short message alone does not survive it
    /// (`aShortMessageSentDuringASilentMinuteOutageIsStoredNotFailed`).
    ///
    /// Only part of this matches reference LXMF: attempts are counted while nothing can carry them
    /// (5 × 10 s), and an app cannot notice an outage its socket does not report (a real phone's
    /// TCP user timeout reports one after about 25 s: see the detected-outage scenario). Ending
    /// "stored" is ReTiCA's own early hand-off of a direct message to the node
    /// (`LXMFDelivery.propagationFallbackAfterAttempts`, "No reference counterpart"); reference
    /// LXMF has no direct-to-node conversion, so a reference direct message would end failed.
    ///
    /// No store is backgrounded.
    @Test func aLongMessageSentDuringASilentOutageEndsStoredAndReachesTheRecipientOnce() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            alice.loseSocket()
            let long = TextSize.long.text(from: alice, to: bob, tag: "out of range ")
            let longHash = try await alice.send(long, to: bob)
            await world.advance(seconds: 60, step: 5)
            alice.restoreSocket()

            try await world.advance(upTo: 300, step: 5) { try await alice.status(of: longHash) == MessageStatus.propagated }
            #expect(try await alice.status(of: longHash) == MessageStatus.propagated)
            try await world.advance(upTo: 120) { try await !bob.rows(with: alice).isEmpty }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [long])
            #expect(atBob.first?.arrivalMethod == ArrivalMethod.propagated)
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.count == 1)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    /// Alice's phone loses signal silently for a minute while she holds an OPEN link to the node
    /// (she stored a first message for Bob there while his app was closed; a link opened for a
    /// copy stays up while it idles, unlike a sync's). She writes Bob one short message. Its copy
    /// for the node (handed over at the third direct attempt, about 20 s in) goes as one packet on
    /// that open link, and its proof is lost. ReTiCA now treats that lost proof as reference LXMF
    /// does: it closes the node link and charges the copy nothing, and the copy opens a link again
    /// once the signal is back. So the message ends "stored", not "failed" (as it did when each
    /// lost proof was charged twice, by the copy's retry timer and by the packet's receipt
    /// timeout), and Bob gets it once. Against library main this test fails: the row ends "failed".
    ///
    /// Periodic syncs are off (none may run in this window: one would reuse and then close the
    /// open link). No store is backgrounded.
    @Test func aShortMessageSentDuringASilentMinuteOutageIsStoredNotFailed() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones(periodicSync: (false, false))
            await alice.openChat(with: bob)
            // A first message for Bob while his app is closed: it goes to the node, on a link that
            // stays open.
            await bob.quit()
            let first = TextSize.short.text(from: alice, to: bob, tag: "first ")
            let firstHash = try await alice.send(first, to: bob)
            try await world.advance(upTo: 300, step: 5) { try await alice.status(of: firstHash) == MessageStatus.propagated }
            #expect(try await alice.status(of: firstHash) == MessageStatus.propagated)
            await bob.relaunch()
            try await world.advance(upTo: 60, step: 5) { try await bob.rows(with: alice).count == 1 }
            // The path under test: the copy will go on this open link.
            #expect(alice.openPropagationLinks == 1, "Alice holds no open link to the node when the outage begins")

            alice.loseSocket()
            let text = TextSize.short.text(from: alice, to: bob, tag: "alone ")
            let hash = try await alice.send(text, to: bob)
            await world.advance(seconds: 60, step: 5)
            alice.restoreSocket()

            try await world.advance(upTo: 300, step: 5) { try await alice.status(of: hash) == MessageStatus.propagated }
            let status = try await alice.status(of: hash)
            #expect(status == MessageStatus.propagated, "the row ended \(status ?? "missing")")
            try await world.advance(upTo: 120, step: 5) { try await bob.rows(with: alice).count == 2 }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body).sorted() == [first, text].sorted())

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == status)
            #expect(try await alice.rows(with: bob).count == 2)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    /// Alice's phone loses signal for a minute, as above, and she writes Bob a short and a long
    /// message just after. This time the outage is one a real phone sees: about 25 s in, its TCP
    /// user timeout fails the connection (`TCPConnection` sets a 24 s user timeout and keepalives),
    /// and the app redials 5 s after each failure (every other dial off Wi-Fi, over cellular, after a
    /// refusal over it; AppWorld `WorldSocket.open`) into a hub it cannot reach until the minute is over. Once the
    /// connection is back, both messages are delivered to Bob, who was online throughout: the app
    /// holds outbound from the moment its last interface goes down until the redial connects, so
    /// the attempts left at the failure are not spent while nothing can carry them. The hand-off to
    /// the node armed at the third direct attempt (about 20 s) is held too, and the direct copy's
    /// proof on release makes the row "delivered". The app redials, nothing fails, nothing is lost,
    /// and Bob (an iPhone registered with the hub) gets each once.
    ///
    /// The two are stored seconds apart, so Bob's app gets two "propagated" pushes, the second
    /// while the first's sync may still run; both must reach him without a periodic tick (his is
    /// off here), as the wake no longer drops a request during a sync.
    ///
    /// No store is backgrounded.
    @Test func aSendDuringAnOutageTheAppDetectsIsHeldAndDeliveredAfterTheRedial() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub) = await twoPhones(periodicSync: (true, false))
            await alice.openChat(with: bob)
            alice.loseSocket()
            let short = TextSize.short.text(from: alice, to: bob, tag: "dropped ")
            let long = TextSize.long.text(from: alice, to: bob, tag: "dropped ")
            let shortHash = try await alice.send(short, to: bob)
            await world.advance(seconds: 2)
            let longHash = try await alice.send(long, to: bob)
            await world.advance(seconds: 23, step: 5)
            // The TCP user timeout fires: the connection fails, and every redial fails until the
            // phone is back in range, a minute after the outage began.
            hub.drop(alice, refusingRedialsForSeconds: 35)
            alice.restoreSocket()
            await world.settle()
            #expect(alice.hubSocketIsClosed)
            // What Alice sees under each bubble while the connection is down: it is waiting, not
            // "Trying again" or "Leaving it for pickup", neither of which is happening.
            let labels = try await alice.rows(with: bob).compactMap { alice.store.state.sendStage(for: $0)?.label }
            #expect(labels == ["Waiting for a connection…", "Waiting for a connection…"], "Alice sees \(labels)")

            try await world.advance(upTo: 300, step: 5) { try await bothDelivered(shortHash, longHash, on: alice) }
            #expect(alice.refusedDials >= 1, "the app never redialed while the hub refused it")
            #expect(!alice.hubSocketIsClosed, "the app never got its connection back")
            let shortStatus = try await alice.status(of: shortHash)
            let longStatus = try await alice.status(of: longHash)
            #expect(shortStatus == MessageStatus.delivered)
            #expect(longStatus == MessageStatus.delivered)
            #expect([MessageStatus.delivered, MessageStatus.propagated].contains(shortStatus), "short ended \(shortStatus ?? "missing")")
            #expect([MessageStatus.delivered, MessageStatus.propagated].contains(longStatus), "long ended \(longStatus ?? "missing")")
            try await world.advance(upTo: 120) { try await bob.rows(with: alice).count == 2 }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body).sorted() == [short, long].sorted())
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.count == 2)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    /// Alice writes Bob while Bob's phone is out of range, so her message waits. Then her own
    /// connection, the only one she has, flaps: the hub drops it six times, and each time the app
    /// redials and gets straight back on, all within about half a minute. Bob comes back into range
    /// and her connection stays up: the message is delivered, and Bob sees it once. The flapping
    /// costs no attempt by itself: the app holds outbound while nothing is connected and releases
    /// on each reconnect, and a release sends only what came due while held. (Against library main a
    /// release sent every waiting copy at once, so six reconnects spent the message's attempts and
    /// it ended "Not sent".)
    ///
    /// Alice has no propagation node, so nothing can save the message but its own attempts. No
    /// store is backgrounded; periodic syncs are off (none is under test).
    @Test func aMessageWaitingWhileTheOnlyConnectionFlapsIsDeliveredOnceItStaysUp() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hub) = await twoPhones(alicePropagation: false, periodicSync: (false, false))
            await alice.openChat(with: bob)
            bob.loseSocket()
            let text = TextSize.short.text(from: alice, to: bob, tag: "flap ")
            let hash = try await alice.send(text, to: bob)
            await world.settle()
            let start = world.elapsed
            // The mechanism, read from the library: attempts spent on this message.
            let key = LXMFRouter.DeliveryKey.delivery(try #require(Data(hexString: hash)))
            let attempts = { alice.store.state.node.client.router.pendingDeliveries[key]?.attempts ?? 0 }
            let attemptsBefore = attempts()
            var reconnects = 0
            for _ in 0..<6 {
                hub.resetConnection(of: alice)
                await world.settle()
                #expect(!alice.hubInterfaceUp, "the drop did not reach Alice's app")
                if await world.advance(upTo: 10, until: { alice.hubInterfaceUp }) { reconnects += 1 }
            }
            #expect(reconnects == 6, "Alice's app came back \(reconnects) times")
            #expect(world.elapsed - start <= .seconds(40), "the flapping took \(world.elapsed - start)")
            // No more than the clock alone would have spent: one per retry wait, plus one at most
            // for a wait that ran out while held and is sent at a release.
            let clockAlone = Int((world.elapsed - start).components.seconds) / LXMFDelivery.retryWaitSeconds
            #expect(attempts() - attemptsBefore <= clockAlone + 1,
                    "the flapping spent \(attempts() - attemptsBefore) attempts in \(world.elapsed - start); the clock alone \(clockAlone)")
            let afterFlapping = try await alice.status(of: hash)
            #expect(afterFlapping == MessageStatus.sending, "the flapping ended the message \(afterFlapping ?? "missing")")

            bob.restoreSocket()
            try await world.advance(upTo: 120) { try await alice.status(of: hash) != MessageStatus.sending }
            let status = try await alice.status(of: hash)
            #expect(status == MessageStatus.delivered, "the row ended \(status ?? "missing")")
            try await world.advance(upTo: 30) { try await bob.rows(with: alice).count == 1 }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == status)
            #expect(try await bob.rows(with: alice) == atBob)
            await world.shutDown()
        }
    }

    // MARK: Mail stored for a recipient who is online

    /// Alice's message for Bob goes to the node while Bob is online: her phone loses signal
    /// silently for a minute after she sends a long message, so its direct link never opens, and
    /// it is handed to the node once she is back. (Long, as when this was written a short message
    /// alone failed in this outage; a short copy on an open node link is now
    /// `aShortMessageSentDuringASilentMinuteOutageIsStoredNotFailed`'s case.) Returns the
    /// world, both phones, the node, the text and its hash once Alice's row shows "stored". The
    /// hub's push for it goes out in that same instant, so Bob's app may already be fetching it.
    private func aMessageStoredWhileTheRecipientIsOnline(
        bobPlatform: Phone.Platform = .iOS, bobPushRegistered: Bool = true, bobBackgrounded: Bool = false,
        bobHasAnUnreachableNode: Bool = false
    ) async throws -> (AppWorld, Phone, Phone, NodeHost, text: String, hash: String) {
        let world = AppWorld()
        let alice = world.phone("alice")
        let bob = world.phone("bob", platform: bobPlatform, pushRegistered: bobPushRegistered,
                              unreachableNode: bobHasAnUnreachableNode)
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        await alice.openChat(with: bob)
        if bobBackgrounded { await bob.background() }
        alice.loseSocket()
        let text = TextSize.long.text(from: alice, to: bob, tag: "stored ")
        let hash = try await alice.send(text, to: bob)
        await world.advance(seconds: 60, step: 5)
        alice.restoreSocket()
        try await world.advance(upTo: 120) { try await alice.status(of: hash) == MessageStatus.propagated }
        #expect(try await alice.status(of: hash) == MessageStatus.propagated, "Alice's message was not stored on the node")
        return (world, alice, bob, node, text, hash)
    }

    /// Bob's iPhone is online, in the foreground, and registered with the hub. A message for him
    /// is stored on the node (see `aMessageStoredWhileTheRecipientIsOnline`). The hub's
    /// "propagated" push makes his app fetch it: he has it within 30 s, without putting the phone
    /// away, reconnecting or tapping Sync, and exactly once.
    ///
    /// No store is backgrounded.
    @Test func aStoredMessageReachesAnOnlineIPhoneWithinSeconds() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _, text, hash) = try await aMessageStoredWhileTheRecipientIsOnline()
            let arrived = try await world.advance(upTo: 30) { try await !bob.rows(with: alice).isEmpty }
            #expect(arrived, "Bob did not have the stored message within 30 s")
            #expect(bob.propagatedPushesReceived >= 1)
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            #expect(atBob.first?.arrivalMethod == ArrivalMethod.propagated, "Bob's copy did not come from the node")
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)

            await world.advance(seconds: 90, step: 10)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(try await alice.rows(with: bob).count == 1)

            await world.shutDown()
        }
    }

    /// As above, but Bob's iPhone is in his pocket (the app backgrounded, its hub connection
    /// closed). The hub's "propagated" push wakes the app in the background (`content-available`),
    /// which redials, and the redial fetches from the node: he has the message within 30 s,
    /// exactly once, before he opens the app.
    ///
    /// Bob's store is backgrounded throughout: its timers run here, which a suspended app's would
    /// not, but nothing in this claim depends on them: the push's wake is what iOS does run.
    /// iOS's throttling of background wakes is not modelled.
    @Test func aStoredMessageReachesABackgroundedIPhoneOnThePushesWake() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _, text, hash) = try await aMessageStoredWhileTheRecipientIsOnline(bobBackgrounded: true)
            let arrived = try await world.advance(upTo: 30) { try await !bob.rows(with: alice).isEmpty }
            #expect(arrived, "Bob did not have the stored message within 30 s")
            #expect(!bob.store.state.isForeground, "Bob opened the app")
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            #expect(atBob.first?.arrivalMethod == ArrivalMethod.propagated, "Bob's copy did not come from the node")
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)

            await world.advance(seconds: 90, step: 10)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(try await alice.rows(with: bob).count == 1)

            await world.shutDown()
        }
    }

    /// Who Bob is when no "propagated" push makes his app sync the way an active iPhone's does.
    enum QuietRecipient: String, CaseIterable, Sendable {
        /// The Mac app, running but not frontmost, registered for pushes: the push only wakes it
        /// (`.pushWake`), with its socket already up.
        case mac
        /// An iPhone the hub has no push registration for: no push at all.
        case unregisteredIPhone
    }

    /// As above, but Bob is a Mac app that is not frontmost, or an iPhone without a push
    /// registration. A person expects a message for someone who is online to reach them, without
    /// a reconnect or a tap on Sync: the Mac's push wake syncs (within 30 s), and the iPhone's
    /// periodic sync fetches it within one `propagationSyncInterval` of his connect (plus a
    /// minute's slack). Exactly once, and his tapping Sync afterwards adds nothing.
    ///
    /// No store is backgrounded.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((QuietRecipient.allCases).dropFirst()))
    func aStoredMessageReachesAnOnlineMacOrUnregisteredIPhoneWithoutAReconnectFamily(recipient: QuietRecipient) async throws {
        try await aStoredMessageReachesAnOnlineMacOrUnregisteredIPhoneWithoutAReconnect(recipient: recipient)
    }

    /// The main run keeps the first case; the others are `aStoredMessageReachesAnOnlineMacOrUnregisteredIPhoneWithoutAReconnectFamily` (comprehensive).
    @Test(arguments: Array((QuietRecipient.allCases).prefix(1)))
    func aStoredMessageReachesAnOnlineMacOrUnregisteredIPhoneWithoutAReconnect(recipient: QuietRecipient) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, node, text, hash) = try await aMessageStoredWhileTheRecipientIsOnline(
                bobPlatform: recipient == .mac ? .mac : .iOS, bobPushRegistered: recipient == .mac)
            let fetchedAlready = try await !bob.rows(with: alice).isEmpty
            if recipient == .mac {
                // The node held it; the Mac's push wake may have fetched it already in this instant.
                #expect(node.store.state.pn.store.entries(forDestination: bob.address).count == 1 || fetchedAlready)
            } else {
                // Nothing but the timer fetches it for the iPhone: the node holds it, Bob has nothing.
                #expect(node.store.state.pn.store.entries(forDestination: bob.address).count == 1)
                #expect(!fetchedAlready, "the unregistered iPhone had it before any tick")
            }
            let connectedAt = try #require(bob.lastHubConnect)
            let interval = Int(AppFeature.propagationSyncInterval.components.seconds)
            // From now, as long as the Mac's push may take, or to the iPhone's first tick plus slack.
            let bound = recipient == .mac
                ? 30 : interval + 60 - Int((world.elapsed - connectedAt).components.seconds)
            let arrived = try await world.advance(upTo: bound, step: 5) { try await !bob.rows(with: alice).isEmpty }
            #expect(arrived, "Bob did not have the stored message within \(bound) s")
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            #expect(atBob.first?.arrivalMethod == ArrivalMethod.propagated, "Bob's copy did not come from the node")
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)

            await bob.store.send(.syncTapped)
            await world.advance(upTo: 60, step: 5) { bob.store.state.propagationSyncState == .complete }
            #expect(try await bob.rows(with: alice) == atBob)

            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(try await alice.rows(with: bob).count == 1)

            await world.shutDown()
        }
    }

    /// The Mac app, not frontmost, registered for pushes, gets a message stored for it through the
    /// push, not the timer: within 30 s, long before its first periodic sync. With the hub's store
    /// watcher off (no "propagated" push) it does NOT have it in those 30 s, which shows it was the
    /// push.
    ///
    /// No store is backgrounded.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array(([true, false]).dropFirst()))
    func anOnlineMacGetsStoredMailOnThePushNotTheTimerFamily(pushes: Bool) async throws {
        try await anOnlineMacGetsStoredMailOnThePushNotTheTimer(pushes: pushes)
    }

    /// The main run keeps the first case; the others are `anOnlineMacGetsStoredMailOnThePushNotTheTimerFamily` (comprehensive).
    @Test(arguments: Array(([true, false]).prefix(1)))
    func anOnlineMacGetsStoredMailOnThePushNotTheTimer(pushes: Bool) async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            world.propagatedPushesEnabled = pushes
            let alice = world.phone("alice")
            let bob = world.phone("bob", platform: .mac)
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()
            await alice.openChat(with: bob)
            alice.loseSocket()
            let text = TextSize.long.text(from: alice, to: bob, tag: "stored ")
            let hash = try await alice.send(text, to: bob)
            await world.advance(seconds: 60, step: 5)
            alice.restoreSocket()
            try await world.advance(upTo: 120) { try await alice.status(of: hash) == MessageStatus.propagated }
            #expect(try await alice.status(of: hash) == MessageStatus.propagated, "Alice's message was not stored on the node")
            let arrived = try await world.advance(upTo: 30, step: 5) { try await !bob.rows(with: alice).isEmpty }
            if pushes {
                #expect(arrived, "the Mac did not fetch on the push")
                #expect(bob.propagatedPushesReceived == 1)
                #expect(try await bob.rows(with: alice).map(\.body) == [text])
            } else {
                #expect(!arrived, "the Mac had the message within 30 s without a push: not the push's doing")
                #expect(bob.propagatedPushesReceived == 0)
            }
            await world.shutDown()
        }
    }

    /// Who gets two stored messages seconds apart.
    enum TwoPushRecipient: String, CaseIterable, Sendable {
        /// A push-registered iPhone with the app in front: `.propagatedPush` and `.pushWake` per push.
        case foregroundIPhone
        /// A push-registered Mac app, not frontmost: `.pushWake` per push, its socket up.
        case mac
        /// A push-registered iPhone in the pocket: each push wakes the backgrounded app.
        case backgroundedIPhone
    }

    /// A friend on another LXMF app (Dana) sends Bob two messages by way of the propagation node,
    /// as such apps let a person choose whether or not the recipient is online, three seconds apart.
    /// The node is slow to answer for a few seconds (a loaded node, a slow link), so the sync the
    /// first push starts has sent its list request and is still waiting when the second message is
    /// stored and pushed (asserted: `syncUnderWayAtPropagatedPush`). That list does not hold the
    /// second message, so the app must still ask on the second push (ReTiCA runs the remembered
    /// request when the running sync ends). Bob has BOTH within 60 s of the second being stored, each
    /// once, filed under Dana (whose announce he heard). His periodic sync is off, so no tick can be
    /// what fetched it.
    ///
    /// The Mac and the backgrounded iPhone get only `.pushWake` per push: they fail if the wake holds
    /// back during a sync. The foreground iPhone also gets `.propagatedPush`, which never held back;
    /// it detects request doubling instead (two requests per push must make no more than two
    /// syncs). Before the fix the second message waited for the next tick (901 s in the reviewer's
    /// run). Bob's store is backgrounded in the third case; its timers run, but his periodic sync is
    /// off.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((TwoPushRecipient.allCases).dropFirst()))
    func twoMessagesAFriendSendsThroughTheNodeSecondsApartBothArriveOnThePushesFamily(recipient: TwoPushRecipient) async throws {
        try await twoMessagesAFriendSendsThroughTheNodeSecondsApartBothArriveOnThePushes(recipient: recipient)
    }

    /// The main run keeps the first case; the others are `twoMessagesAFriendSendsThroughTheNodeSecondsApartBothArriveOnThePushesFamily` (comprehensive).
    @Test(arguments: Array((TwoPushRecipient.allCases).prefix(1)))
    func twoMessagesAFriendSendsThroughTheNodeSecondsApartBothArriveOnThePushes(recipient: TwoPushRecipient) async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let bob = world.phone("bob", platform: recipient == .mac ? .mac : .iOS, pushRegistered: true,
                                  periodicSync: false)
            let dana = world.correspondent("Dana")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await dana.start()
            await node.start()
            await bob.launch()
            let danaHeardBob = await world.advance(upTo: 30) { dana.knows(bob) }
            #expect(danaHeardBob, "Dana's app never heard Bob's announce")
            await dana.announce()
            // In state or (a stranger, normal mode) in the store.
            let heard = await world.advance(upTo: 30) { await bob.knowsPath(to: dana.address) }
            #expect(heard, "Bob's app never heard Dana's announce")
            if recipient == .backgroundedIPhone { await bob.background() }
            let start = world.elapsed
            @MainActor func heldForBob() -> Int { node.store.state.pn.store.entries(forDestination: bob.address).count }

            node.holdAnswers(forSeconds: 10)
            let first = "dinner at eight? (first)"
            let second = "bring the map (second)"
            await dana.sendThroughTheNode(first, to: bob)
            let firstStored = await world.advance(upTo: 5) { heldForBob() == 1 }
            #expect(firstStored, "the node never stored Dana's first message")
            await world.advance(seconds: 3)
            await dana.sendThroughTheNode(second, to: bob)
            // Both stored, seconds apart, before Bob has fetched either: from then, 60 s.
            let stored = try await world.advance(upTo: 5) {
                let fetched = try await bob.rows(with: dana)
                return heldForBob() == 2 && fetched.isEmpty
            }
            #expect(stored, "the node did not hold both of Dana's messages before Bob fetched either: the scenario's premise")
            let arrived = try await world.advance(upTo: 60, step: 1) { try await bob.rows(with: dana).count == 2 }
            #expect(arrived, "Bob did not have both within 60 s of the second being stored")
            #expect(bob.propagatedPushesReceived == 2)
            // The key clause: the second push met the first push's sync still running, so its wake
            // is the request a busy guard would drop. (Sampled in every case; it is what makes the
            // Mac and backgrounded cases discriminate the app's wake path.)
            #expect(bob.syncUnderWayAtPropagatedPush.count == 2)
            #expect(bob.syncUnderWayAtPropagatedPush.last == true, "the second push did not meet a running sync")
            if recipient == .foregroundIPhone {
                // Control for two requests per push (`.propagatedPush` then `.pushWake`): four
                // requests make TWO syncs, each of list + get + purge, so 6 requests on Bob's links.
                // Against ReTiCA 3407ef0: the first push's wake folds into the first sync's list
                // request; the second push lands after it went out, so both of its requests make
                // one follow-up. A library that answered each request with its own sync would
                // write more.
                let requests = world.packetsWritten(by: bob).filter { $0.at >= start && $0.packet.context == .request }
                #expect(requests.count <= 6, "Bob wrote \(requests.count) requests for two pushes")
            }
            let atBob = try await bob.rows(with: dana)
            #expect(atBob.map(\.body).sorted() == [first, second].sorted())
            #expect(atBob.allSatisfy { $0.arrivalMethod == ArrivalMethod.propagated })
            #expect(atBob.allSatisfy { $0.validated }, "Dana's messages were not checked against her identity")
            if recipient == .backgroundedIPhone { #expect(!bob.store.state.isForeground, "Bob opened the app") }

            await world.advance(seconds: 90, step: 5)
            #expect(try await bob.rows(with: dana) == atBob, "a copy was shown twice")
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).isEmpty, "the node still holds one")
            await world.shutDown()
        }
    }

    /// Bob also added a second node that never answers (with several nodes, one down is the normal
    /// state): its slot redials and never connects. A message is stored for him while he is online
    /// over the hub. The Mac's push wake still syncs over the hub at once: he has it within 30 s,
    /// once, without waiting for a connect of the dead node or for the timer.
    ///
    /// No store is backgrounded.
    @Test func withAnUnreachableSecondNodeTheMacsPushWakeStillSyncs() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _, text, _) = try await aMessageStoredWhileTheRecipientIsOnline(
                bobPlatform: .mac, bobPushRegistered: true, bobHasAnUnreachableNode: true)
            #expect(bob.store.state.node.client.endpoint.tcpClients.count == 2)
            #expect(!bob.store.state.connectedInterfaces.contains(Phone.unreachableEntry.interfaceID))
            let arrived = try await world.advance(upTo: 30, step: 5) { try await !bob.rows(with: alice).isEmpty }
            #expect(arrived, "the push wake waited for the unreachable node")
            #expect(bob.propagatedPushesReceived == 1)
            #expect(try await bob.rows(with: alice).map(\.body) == [text])
            await world.advance(seconds: 60, step: 5)
            #expect(try await bob.rows(with: alice).count == 1)
            await world.shutDown()
        }
    }

    /// As above, but Bob is an iPhone not registered for pushes, and he comes back to the app
    /// without it having been suspended (its hub socket still up): the foreground syncs over the
    /// hub at once, though the dead node is down. He has it within 30 s, once, long before a tick.
    ///
    /// No store is backgrounded.
    @Test func withAnUnreachableSecondNodeAForegroundStillSyncs() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, node, text, _) = try await aMessageStoredWhileTheRecipientIsOnline(
                bobPushRegistered: false, bobHasAnUnreachableNode: true)
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).count == 1)
            #expect(try await bob.rows(with: alice).isEmpty)
            await bob.foreground()
            let arrived = try await world.advance(upTo: 30, step: 5) { try await !bob.rows(with: alice).isEmpty }
            #expect(arrived, "the foreground waited for the unreachable node")
            #expect(try await bob.rows(with: alice).map(\.body) == [text])
            await world.advance(seconds: 60, step: 5)
            #expect(try await bob.rows(with: alice).count == 1)
            await world.shutDown()
        }
    }

    // MARK: The periodic sync

    /// A hub, its node, and `phone` (unregistered for pushes unless said otherwise), launched.
    private func onePhone(platform: Phone.Platform = .iOS, pushRegistered: Bool = false,
                          usesPropagationNode: Bool = true) async -> (AppWorld, Phone, NodeHost, Hub) {
        let world = AppWorld()
        let phone = world.phone("bob", usesPropagationNode: usesPropagationNode, platform: platform,
                                pushRegistered: pushRegistered)
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await phone.launch()
        return (world, phone, node, hub)
    }

    private static let interval = Int(AppFeature.propagationSyncInterval.components.seconds)

    /// Requests on any link (`context == .request`) `phone` wrote at or after `since`: in these
    /// scenarios its only links are to the propagation node, so each is a message-list request,
    /// the start of a sync (the follow-up "get these" request of a sync with something to fetch
    /// is one more; nothing is stored here).
    private func requestsWritten(by phone: Phone, in world: AppWorld, since: Duration = .zero) -> Int {
        world.packetsWritten(by: phone).filter { $0.at >= since && $0.packet.context == .request }.count
    }

    /// An iPhone not registered for pushes, in his pocket: the app backgrounded, its hub socket
    /// closed. A push wake (a packet push, say) redials and syncs once; for the next two intervals
    /// the app stays connected (here: the harness never suspends it) and syncs nothing more on a
    /// timer. Once he opens the app, the timer runs again.
    ///
    /// Bob's store is backgrounded, and its timers run here as a suspended app's would not: the
    /// claim is that the app itself does not arm the periodic sync in the background.
    @Test func noPeriodicSyncWhileAnIPhoneIsBackgrounded() async throws {
        try await withMainSerialExecutor {
            let (world, bob, _, _) = await onePhone()
            await world.advance(seconds: 30, step: 5)
            await bob.background()
            #expect(bob.hubSocketIsClosed)
            await bob.pushWake()
            await world.run(until: { !bob.hubSocketIsClosed && bob.store.state.propagationSyncState == .complete })
            #expect(!bob.hubSocketIsClosed, "the push wake did not redial")
            let woke = world.elapsed
            #expect(requestsWritten(by: bob, in: world, since: woke) == 1, "the push wake's connect did not sync once")
            #expect(!bob.store.state.periodicSyncArmed)

            await world.advance(seconds: 2 * AppLifecycleScenarioTests.interval + 60, step: 5)
            #expect(requestsWritten(by: bob, in: world, since: woke) == 1, "a periodic sync ran in the background")
            #expect(world.propagationLinkRequests(from: bob).filter { $0 > woke }.isEmpty,
                    "a periodic sync opened a link in the background")

            await bob.foreground()
            #expect(bob.store.state.periodicSyncArmed)
            let front = world.elapsed
            await world.advance(seconds: AppLifecycleScenarioTests.interval + 5, step: 5)
            // The foreground's own sync (its socket was up, so nothing redials) and one tick.
            #expect(requestsWritten(by: bob, in: world, since: front) == 2, "no periodic sync after the foreground")
            await world.shutDown()
        }
    }

    /// The timer stops when the last interface goes down and starts again on the reconnect: Bob's
    /// hub drops his connection and refuses him for three intervals. No sync is written meanwhile
    /// beyond what the reconnect attempts themselves cost (none reach the hub); once he is back,
    /// the reconnect syncs, and a tick follows one interval after THAT connect, not on the old
    /// timer's schedule.
    ///
    /// No store is backgrounded.
    @Test func theTimerStopsWhenTheLastInterfaceDropsAndRestartsOnReconnect() async throws {
        try await withMainSerialExecutor {
            let (world, bob, _, hub) = await onePhone(platform: .mac)
            await world.advance(seconds: 60, step: 5)
            #expect(bob.store.state.periodicSyncArmed)
            hub.drop(bob, refusingRedialsForSeconds: 3 * AppLifecycleScenarioTests.interval)
            await world.run(until: { bob.store.state.connectedInterfaces.isEmpty })
            #expect(!bob.store.state.periodicSyncArmed, "the timer outlived the last interface")
            let dropped = world.elapsed
            await world.advance(seconds: 3 * AppLifecycleScenarioTests.interval - 10, step: 60)
            #expect(requestsWritten(by: bob, in: world, since: dropped) == 0)
            #expect(world.propagationLinkRequests(from: bob).filter { $0 >= dropped }.isEmpty,
                    "a sync was tried with no interface up")

            let back = try await world.advance(upTo: 60, step: 5) { !bob.store.state.connectedInterfaces.isEmpty }
            #expect(back, "Bob did not reconnect")
            await world.run(until: { bob.store.state.propagationSyncState == .complete })
            #expect(bob.store.state.periodicSyncArmed, "the timer did not restart on the reconnect")
            let reconnected = try #require(bob.lastHubConnect)
            #expect(requestsWritten(by: bob, in: world, since: reconnected) == 1, "the reconnect did not sync")
            await world.advance(seconds: AppLifecycleScenarioTests.interval - 10, step: 60)
            #expect(requestsWritten(by: bob, in: world, since: reconnected) == 1, "a tick came before one interval")
            await world.advance(seconds: 15, step: 5)
            #expect(requestsWritten(by: bob, in: world, since: reconnected) == 2, "no tick one interval after the reconnect")
            await world.shutDown()
        }
    }

    /// The tick's busy guard, end to end. 2 s before a tick Bob taps Sync while the node is slow to
    /// answer (`holdAnswers`): his sync gets its link and SENDS its list request, then waits for the
    /// answer, so the tick fires after the list request went out and while the sync still runs.
    /// The tick asks nothing (a tick, unlike a push, says nothing new arrived). When the answer
    /// comes the sync ends complete with ONE list request in all, and its link closes. Without the
    /// guard ReTiCA (3407ef0 or later) would remember the tick's request, made after the list
    /// request, and ask for the list a second time on the same link.
    ///
    /// No store is backgrounded.
    @Test func theTimerDoesNotStartASecondSyncWhileOneIsUnderWay() async throws {
        try await withMainSerialExecutor {
            let (world, bob, node, _) = await onePhone(platform: .mac)
            let connectedAt = try #require(bob.lastHubConnect)
            let interval = AppLifecycleScenarioTests.interval
            let tick = connectedAt + .seconds(interval)
            await world.advance(seconds: Int((tick - world.elapsed).components.seconds) - 2, step: 1)
            #expect(bob.openPropagationLinks == 0, "the launch sync's link is still open")
            let tapped = world.elapsed
            node.holdAnswers(forSeconds: 5)
            await bob.store.send(.syncTapped)
            await world.settle()
            #expect(bob.store.state.propagationSyncState == .requestSent, "the list request did not go out")
            #expect(requestsWritten(by: bob, in: world, since: tapped) == 1)
            // Across the tick, the sync still waiting for its answer.
            await world.advance(seconds: 3, step: 1)
            #expect(world.elapsed > tick)
            #expect(bob.store.state.propagationSyncInProgress, "the tapped sync ended before the tick")
            #expect(requestsWritten(by: bob, in: world, since: tapped) == 1, "the tick asked for the list mid-sync")

            let done = await world.advance(upTo: 30, step: 1) { bob.store.state.propagationSyncState == .complete }
            #expect(done, "the tapped sync did not complete once the answer came")
            await world.advance(seconds: 15, step: 1)
            #expect(requestsWritten(by: bob, in: world, since: tapped) == 1,
                    "list requests: \(requestsWritten(by: bob, in: world, since: tapped)) (the tick's was remembered and run)")
            #expect(bob.openPropagationLinks == 0, "the sync's link did not close")
            await world.shutDown()
        }
    }

    /// No propagation node configured: the app never writes a sync, on connect or on a timer.
    ///
    /// No store is backgrounded.
    @Test func withNoPropagationNodeNoSyncIsWritten() async throws {
        try await withMainSerialExecutor {
            let (world, bob, node, _) = await onePhone(platform: .mac, usesPropagationNode: false)
            await world.advance(seconds: 3 * AppLifecycleScenarioTests.interval, step: 60)
            #expect(!bob.store.state.periodicSyncArmed)
            #expect(world.propagationLinkRequests(from: bob).isEmpty)
            #expect(requestsWritten(by: bob, in: world) == 0)
            #expect(node.openResponderLinks == 0)
            await world.shutDown()
        }
    }

    /// The Mac app left running for three hours with nothing to fetch syncs once at its connect
    /// and once every interval (3 h / `propagationSyncInterval` ticks), each on a link of its own
    /// that closes within seconds, as soon as the sync completes: 5 s before each tick, and 5 s
    /// after it, neither end holds a link from the Mac. Also measures what one empty sync costs on
    /// the wire: 7 packets, the Mac writing 5 (link request, RTT, identify, list request, close)
    /// and the hub writing it 2 (proof, answer), no keepalives.
    ///
    /// No store is backgrounded.
    @Test func anIdleMacSyncsEveryIntervalForThreeHoursAndLeaksNoLink() async throws {
        try await withMainSerialExecutor {
            let (world, bob, node, _) = await onePhone(platform: .mac)
            let connectedAt = try #require(bob.lastHubConnect)
            let interval = AppLifecycleScenarioTests.interval
            let threeHours = 3 * 60 * 60
            var checks = 0
            for tick in 1...(threeHours / interval) {
                let due = connectedAt + .seconds(tick * interval)
                // Large steps between ticks (nothing is open then); fine across each tick.
                await world.advance(seconds: Int((due - world.elapsed).components.seconds) - 5, step: 60)
                #expect(node.openLinks(from: bob) == 0, "a link from the Mac is open before tick \(tick)")
                #expect(bob.openPropagationLinks == 0, "the Mac holds a node link before tick \(tick)")
                await world.advance(seconds: 10, step: 5)
                #expect(node.openLinks(from: bob) == 0, "the node still holds tick \(tick)'s link 5 s on")
                #expect(bob.openPropagationLinks == 0, "the Mac still holds tick \(tick)'s link 5 s on")
                checks += 1
            }
            #expect(checks == threeHours / interval)
            let opened = world.propagationLinkRequests(from: bob)
            #expect(opened.count == 1 + threeHours / interval, "link requests: \(opened.count)")
            #expect(requestsWritten(by: bob, in: world) == 1 + threeHours / interval)
            #expect(bob.store.state.propagationSyncState == .complete)
            #expect(bob.store.state.propagationSyncLastResult == 0)

            // One empty sync on the wire: what the Mac and the hub wrote from the last tick's link
            // request to 10 s on (the sync and its close take an instant here).
            let last = try #require(opened.last)
            let window = last..<(last + .seconds(10))
            // The library's quiet refresh of Bob's own path (ReTiCA fix/rows-4-8: one quiet announce
            // per 90 minutes of connection) falls on the three-hour tick; it is not the sync's. Only
            // that is left out of the count: at most one per 90 minutes of window (so at most one
            // here), quiet, of Bob's own delivery destination. Every other packet counts, any other
            // announce included.
            let written = world.packetsWritten(by: bob).filter { window.contains($0.at) }
            let bobAddress = bob.address
            let isRefresh = { (p: Packet) in
                p.packetType == .announce && p.context == .pathResponse && p.destinationHash == bobAddress
            }
            let windowSeconds = Int((window.upperBound - window.lowerBound).components.seconds)
            let allowed = max(1, windowSeconds / (90 * 60))
            let refreshes = written.filter { isRefresh($0.packet) }.count
            #expect(refreshes <= allowed, "\(refreshes) quiet refreshes in a \(windowSeconds) s window")
            #expect(!written.contains { $0.packet.packetType == .announce && $0.packet.context != .pathResponse },
                    "a full announce in the sync's window")
            var dropped = 0
            var out: [(packet: Packet, at: Duration)] = []
            for entry in written {
                if dropped < allowed, isRefresh(entry.packet) {
                    dropped += 1
                } else {
                    out.append(entry)
                }
            }
            let back = world.packetsWritten(to: bob).filter { window.contains($0.at) }
            let describe = { (packets: [(packet: Packet, at: Duration)]) in
                packets.map { "\($0.packet.packetType)/\($0.packet.context)" }.joined(separator: ", ")
            }
            print("one empty sync: the Mac wrote \(out.count) [\(describe(out))]; the hub wrote it \(back.count) [\(describe(back))]")
            // Upper bounds, not a pin of the handshake's shape: the leaks that matter are asserted on
            // their own (no keepalive here, one list request and one link request per tick, no link
            // open 5 s before or after any tick). Measured against ReTiCA 3407ef0: exactly 5 and 2.
            #expect(out.count <= 5)
            #expect(back.count <= 2)
            #expect(!(out + back).contains { $0.packet.context == .keepalive })
            await world.shutDown()
        }
    }

    // MARK: Background time runs out mid-send

    /// Bob is out of reach; Alice, who has no propagation node, writes to him and leaves the app at
    /// once. Her phone gives the app 25 s, which the send cannot use: the app's early deadline
    /// holds the send, closes its connection to the hub and gives the time back, once. While her
    /// phone sits in her pocket for five minutes the message stays "sending": not failed, and Bob
    /// has nothing. Bob comes back in reach and Alice opens the app: the hold is released and the
    /// message goes out on its first attempt after the return, delivered within one retry interval
    /// (10 s), and Bob has it once.
    ///
    /// This is where "a backgrounded store keeps running its timers" matters: a suspended iOS app
    /// runs nothing, but this store's retry timers fire throughout the five minutes. The hold is
    /// what must make them count nothing, as suspension would; so the scenario asserts that five
    /// minutes (well past the 5 × 10 s attempt budget) do not fail the message, and that it needs
    /// no more than the first attempt after the return. (It does not check that nothing is
    /// written meanwhile: with the connection closed nothing can be written, held or not.)
    @Test func aSendStillInFlightWhenBackgroundTimeRunsOutIsHeldAndFinishesOnReturn() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones(alicePropagation: false)
            await alice.openChat(with: bob)
            bob.loseSocket()
            alice.backgroundTimeGranted.setValue(25)
            let text = TextSize.short.text(from: alice, to: bob, tag: "no time ")
            let hash = try await alice.send(text, to: bob, thenBackground: true)
            #expect(alice.backgroundTasksBegun.value == [1], "the app did not ask for background time")

            await world.advance(upTo: 25) { alice.hubSocketIsClosed }
            #expect(alice.hubSocketIsClosed, "the app kept its connection open after its background time ran out")
            #expect(alice.backgroundTasksEnded.value == [1])
            #expect(try await alice.status(of: hash) == MessageStatus.sending)

            await world.advance(seconds: 300, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.sending, "the held message did not wait")
            #expect(alice.backgroundTasksBegun.value == [1])
            #expect(alice.backgroundTasksEnded.value == [1])
            #expect(try await bob.rows(with: alice).isEmpty)

            bob.restoreSocket()
            await alice.foreground()
            try await world.advance(upTo: 10) { try await alice.status(of: hash) == MessageStatus.delivered }
            #expect(try await alice.status(of: hash) == MessageStatus.delivered,
                    "not delivered within one retry interval of the return")
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }
}
