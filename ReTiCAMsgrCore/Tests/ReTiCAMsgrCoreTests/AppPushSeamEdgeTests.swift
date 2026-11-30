import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
import ReTiCA
import ReTiCATransport
import ReTiCAPushCore
import ReTiCAMsgrPushService
@testable import ReTiCAMsgrCore

// The push seam at its edges. Bob's phone is put away (the app backgrounded or killed, its
// connection to the hub closed); the hub pushes what Alice sends, the notification extension
// stashes and proves it. Whatever Alice's phone ends up showing, Bob's must agree with it.

@MainActor
@Suite(.serialized)
struct AppPushSeamEdgeTests {
    /// Alice and Bob, both launched, Alice in her chat with Bob. `bobRegistered`: Bob's phone is
    /// registered with the hub for pushes (see AppWorld), as in production.
    private func twoPhones(bobRegistered: Bool = true) async -> (AppWorld, Phone, Phone) {
        let world = AppWorld()
        let alice = world.phone("alice")
        let bob = world.phone("bob", pushRegistered: bobRegistered)
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        await alice.openChat(with: bob)
        return (world, alice, bob)
    }

    /// The hub has pushed something for `phone`.
    private func waitForPush(for phone: Phone, in world: AppWorld) async {
        let pushed = await world.run(until: { !world.pushesWaiting(for: phone).isEmpty })
        #expect(pushed, "the hub pushed nothing for \(phone.name)")
    }

    /// Let up to `seconds` pass, a second at a time; every push the hub sends for `phone` reaches
    /// its extension as it is sent. Stops once `done` holds.
    @discardableResult
    private func advanceDeliveringPushes(to phone: Phone, in world: AppWorld, upTo seconds: Int,
                                         until done: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0...seconds {
            await phone.deliverWaitingPushes()
            if try await done() { return true }
            await world.advance(seconds: 1)
        }
        return false
    }

    // MARK: Task 3, test 5

    /// Bob's phone shows the notification, Alice's message is delivered, and then the app is killed
    /// before Bob ever opens it. When he opens it, the message is there once.
    @Test func aPushedMessageSurvivesTheAppBeingKilledBeforeItDrains() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            await bob.background()
            let hello = try await alice.send("hello bob", to: bob)
            await waitForPush(for: bob, in: world)
            await bob.deliverWaitingPushes()
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(bob.inboxCount == 1)

            await bob.quit()
            await bob.relaunch()
            try await world.advance(upTo: 30) {
                try await bob.rows(with: alice).count == 1 && bob.inboxCount == 0
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == ["hello bob"])
            #expect(atBob.first?.status == MessageStatus.received)
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(bob.inboxCount == 0)
            await world.shutDown()
        }
    }

    // MARK: Task 3, test 6

    /// The notification reaches Bob's phone, but its "received" never gets back to Alice, so her
    /// phone keeps trying. Bob opens the app: the message comes from the notification, and then
    /// again from Alice's next try over the open connection. Bob sees it once, and Alice's phone
    /// ends up showing it delivered.
    @Test func aPushedMessageThatAlsoArrivesOverTheSocketIsShownOnce() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            await bob.background()
            let hello = try await alice.send("hello twice", to: bob)
            await waitForPush(for: bob, in: world)
            await bob.deliverPush(world.pushesWaiting(for: bob), proofsLost: true)
            #expect(bob.inboxCount == 1)
            #expect(try await alice.status(of: hello) == MessageStatus.sending)

            await bob.foreground()
            try await world.run(until: { try await bob.rows(with: alice).count == 1 && bob.inboxCount == 0 })
            #expect(try await bob.rows(with: alice).count == 1, "the pushed copy was not shown")
            #expect(bob.inboxCount == 0)
            let carriedAfterDrain = world.dataPacketsCarried(to: bob).count

            try await world.advance(upTo: 60) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            // Both copies really reached Bob's app: after the inbox copy was shown, Alice's retry of
            // the same message came over the socket.
            let ring = bob.savedRatchetRing
            let later = world.dataPacketsCarried(to: bob).dropFirst(carriedAfterDrain)
            let retried = later.contains {
                PushSender.openMessage($0, identity: bob.identity, deliveryHash: bob.address, ratchets: ring)?
                    .hash.hexString == hello
            }
            #expect(retried, "no second copy of the message reached bob over the socket")

            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == ["hello twice"])
            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)
            await world.shutDown()
        }
    }

    // MARK: Task 3, test 7

    /// A push carries a message encrypted to a key Bob's phone never had. Opening the app shows
    /// nothing, does not crash, and the inbox is cleared.
    @Test func aPushTheAppCannotOpenIsDroppedFromTheInboxAndShowsNothing() async throws {
        try await withMainSerialExecutor { () async throws in
            let (world, alice, bob) = await twoPhones()
            await bob.background()
            let stranger = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let raw = packet(from: alice, to: bob, text: "to a key bob never had", ratchet: stranger)
            await bob.deliverPush([raw])
            #expect(bob.inboxCount == 1)

            await bob.foreground()
            await world.advance(upTo: 30) { bob.inboxCount == 0 }
            #expect(bob.inboxCount == 0)
            #expect(try await bob.rows(with: alice).isEmpty)

            await world.advance(seconds: 90, step: 10)
            #expect(bob.inboxCount == 0)
            #expect(try await bob.rows(with: alice).isEmpty)
            await world.shutDown()
        }
    }

    /// A HEADER_1 DATA packet with an opportunistic LXMF message from `sender` to `recipient`,
    /// encrypted to `ratchet` (a public key), as `PushAppTests` builds one.
    private func packet(from sender: Phone, to recipient: Phone, text: String, ratchet: Data) -> Data {
        let message = LXMessage.create(source: sender.identity, destinationHash: recipient.address,
                                       timestamp: AppWorld.base.timeIntervalSince1970, title: Data(),
                                       content: Data(text.utf8))
        let key = Identity(publicKey: recipient.identity.publicKey)!
        let packet = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                            destinationType: .single, context: .none, contextFlag: false, hops: 0,
                            destinationHash: recipient.address, transportId: nil,
                            payload: key.encrypt(Data(message.packed.dropFirst(16)), ratchet: ratchet))
        return try! packet.packed()
    }

    // MARK: Task 3, test 8

    /// Alice writes ten messages while Bob's phone is in his pocket; each notification arrives as
    /// it is sent. All ten show delivered on Alice's phone, and when Bob opens the app he has those
    /// ten, once each, in the order she wrote them.
    @Test func everyDeliveredMessageHasARowOnTheRecipient() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            await bob.background()
            let bodies = (1...10).map { "message \($0)" }
            var hashes: [String] = []
            for body in bodies {
                let hash = try await alice.send(body, to: bob)
                hashes.append(hash)
                await waitForPush(for: bob, in: world)
                try await advanceDeliveringPushes(to: bob, in: world, upTo: 30) {
                    try await alice.status(of: hash) == MessageStatus.delivered
                }
                await world.advance(seconds: 1)
            }
            for (body, hash) in zip(bodies, hashes) {
                #expect(try await alice.status(of: hash) == MessageStatus.delivered, "\(body) is not delivered")
            }

            await bob.foreground()
            try await world.advance(upTo: 30) {
                try await bob.rows(with: alice).count >= 10 && bob.inboxCount == 0
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == bodies)
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            for hash in hashes { #expect(try await alice.status(of: hash) == MessageStatus.delivered) }
            #expect(try await bob.rows(with: alice).map(\.body) == atBob.map(\.body))
            await world.shutDown()
        }
    }

    // MARK: G1

    /// Bob restores his phone from a backup that did not keep the app's message keys: same
    /// identity, but the key Alice's phone holds for him is gone. Alice, who was out of range while
    /// that happened, writes to the old key. Bob's phone gets the notification. Alice's phone must
    /// not show "delivered" for a message Bob's phone can never show.
    @Test func aMessageTheRecipientCanNeverOpenIsNotReportedDelivered() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            let heard = try #require(alice.knownRatchet(of: bob), "alice holds no ratchet of bob's")

            alice.loseSocket()
            await bob.quit()
            bob.loseRatchetRing()
            await bob.relaunch()
            let ring = bob.savedRatchetRing
            #expect(!ring.isEmpty)
            #expect(!ring.contains { Identity.ratchetPublicKey(privateKey: $0) == heard },
                    "bob's new ring still holds the key alice has")
            await bob.background()
            alice.restoreSocket()
            #expect(alice.knownRatchet(of: bob) == heard, "alice learned bob's new key")

            let hello = try await alice.send("can you read this", to: bob)
            await waitForPush(for: bob, in: world)
            for raw in world.pushesWaiting(for: bob) {
                let opened = PushSender.openMessage(raw, identity: bob.identity, deliveryHash: bob.address,
                                                    ratchets: ring)
                #expect(opened == nil, "the pushed packet opens with a key bob still has")
            }
            await bob.deliverWaitingPushes()
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            // The notification has been handled, the app has not opened it: Bob's phone cannot read
            // the message, so Alice's phone must not say delivered.
            let aliceAtPush = try await alice.status(of: hello)
            let bobAtPush = try await bob.rows(with: alice)
            #expect(!(aliceAtPush == MessageStatus.delivered && bobAtPush.isEmpty),
                    "alice's row is \(aliceAtPush ?? "nil") and bob has \(bobAtPush.count) rows")

            await bob.foreground()
            await world.advance(upTo: 30) { bob.inboxCount == 0 }
            #expect(bob.inboxCount == 0)
            // Bob's phone gets the message another way (Alice's next try, or the node) and Alice's
            // row ends delivered. Stuck at "stored" while Bob holds the message is a finding.
            try await world.advance(upTo: 300) {
                let delivered = try await alice.status(of: hello) == MessageStatus.delivered
                let bobRows = try await bob.rows(with: alice)
                return delivered && bobRows.count == 1
            }
            let aliceSees = try await alice.status(of: hello)
            let bobHas = try await bob.rows(with: alice)
            #expect(!(aliceSees == MessageStatus.delivered && bobHas.isEmpty),
                    "alice's row is \(aliceSees ?? "nil") and bob has \(bobHas.count) rows")
            #expect(aliceSees == MessageStatus.delivered,
                    aliceSees == MessageStatus.propagated && !bobHas.isEmpty
                        ? "alice's row stayed stored although bob holds the message"
                        : "alice's row ended \(aliceSees ?? "nil"), not delivered")
            #expect(bobHas.map(\.body) == ["can you read this"])

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == aliceSees)
            #expect(try await bob.rows(with: alice) == bobHas)
            #expect(bob.inboxCount == 0)
            await world.shutDown()
        }
    }

    // MARK: Ring at the cap

    /// Bob's phone has used 512 message keys, the most it keeps, and the oldest is the one Alice's
    /// phone still holds for him: she has heard none of his announces since. His app is killed;
    /// Alice writes to that key. The next time Bob opens the app it moves to a new key and lets
    /// the oldest go before it reads the notification's message. Alice's phone must not show
    /// "delivered" for a message Bob's phone then cannot show.
    @Test func aPushedMessageToTheKeyTheNextLaunchDropsIsNotReportedDelivered() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            let heard = try #require(alice.knownRatchet(of: bob), "alice holds no ratchet of bob's")
            let location = OwnRatchetStore.location(destinationHash: bob.address)
            let first = try #require(OwnRatchetRing.read(location, ops: bob.keychain.ops))
            #expect(first.count == 1)
            let oldest = try #require(first.first)
            #expect(Identity.ratchetPublicKey(privateKey: oldest) == heard)

            // Bob's phone went on to 511 newer keys while Alice heard none of his announces. Saved
            // as the app saves its ring (newest first), not rotated 511 times on the clock: his app
            // is killed, so nothing loads the ring until he opens it again.
            await bob.quit()
            let newer = (0 ..< Transport.ratchetCount - 1).map { _ in
                Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            }
            #expect(OwnRatchetStore.live(ops: bob.keychain.ops).save(bob.address, newer + [oldest]))
            let savedRing = try #require(OwnRatchetRing.read(location, ops: bob.keychain.ops))
            #expect(savedRing.count == Transport.ratchetCount)
            #expect(savedRing.last.flatMap { Identity.ratchetPublicKey(privateKey: $0) } == heard)
            #expect(alice.knownRatchet(of: bob) == heard)

            let hello = try await alice.send("to your oldest key", to: bob)
            await waitForPush(for: bob, in: world)
            for raw in world.pushesWaiting(for: bob) {
                #expect(PushSender.openMessage(raw, identity: bob.identity, deliveryHash: bob.address,
                                               ratchets: [oldest]) != nil,
                        "the pushed packet is not for bob's oldest key")
                #expect(PushSender.openMessage(raw, identity: bob.identity, deliveryHash: bob.address,
                                               ratchets: newer) == nil,
                        "the pushed packet opens with a key bob keeps")
            }
            await bob.deliverWaitingPushes()
            #expect(bob.inboxCount >= 1)
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            let aliceAtPush = try await alice.status(of: hello)
            #expect(aliceAtPush != MessageStatus.delivered,
                    "the extension proved a message only the key bob's next launch drops opens")

            await bob.relaunch()
            #expect(!bob.savedRatchetRing.contains { Identity.ratchetPublicKey(privateKey: $0) == heard },
                    "bob's relaunch kept the oldest key")
            await world.advance(upTo: 30) { bob.inboxCount == 0 }
            #expect(bob.inboxCount == 0)
            // Alice's phone settles: delivered (a later try reached Bob's new key), handed to the
            // node, or failed.
            let terminal = [MessageStatus.delivered, MessageStatus.propagated, MessageStatus.failed]
            try await world.advance(upTo: 300) { try await terminal.contains(alice.status(of: hello) ?? "") }
            // A row stored for pickup is not settled yet: the direct copy keeps trying alongside
            // the node's, and one of its tries can still reach Bob and be proved.
            try await world.advance(upTo: 60, step: 5) { try await alice.status(of: hello) == MessageStatus.delivered }
            let aliceSees = try await alice.status(of: hello)
            #expect(terminal.contains(aliceSees ?? ""), "alice's row is still \(aliceSees ?? "nil")")
            let bobHas = try await bob.rows(with: alice)
            #expect(!(aliceSees == MessageStatus.delivered && bobHas.isEmpty),
                    "alice's row is \(aliceSees ?? "nil") and bob has \(bobHas.count) rows")

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == aliceSees)
            #expect(try await bob.rows(with: alice) == bobHas)
            #expect(bob.inboxCount == 0)
            await world.shutDown()
        }
    }

    // MARK: G3

    /// Bob has blocked Alice. His app is killed; Alice writes. The notification is suppressed, and
    /// when Bob opens the app, nothing from Alice is there.
    @Test func aBlockedSendersPushShowsNothingAfterRelaunch() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            let aliceHex = alice.address.hexString
            await bob.store.send(.blockPeer(aliceHex))
            let saved = await world.run(until: { bob.pushStorage.blockedSenders.load().contains(aliceHex) })
            #expect(saved, "bob's block never reached the extension's block list")
            await bob.quit()

            let hello = try await alice.send("let me in", to: bob)
            await waitForPush(for: bob, in: world)
            let outcomes = await bob.deliverWaitingPushes()
            #expect(!outcomes.isEmpty)
            #expect(outcomes.allSatisfy { $0.verdict == .suppress }, "the notification of a blocked sender shows")
            #expect(outcomes.allSatisfy { $0.sender == nil })
            // The extension proves what it stashed whatever the verdict (PushServiceHandler.swift:221-225),
            // so Alice's phone shows delivered: she is not told she is blocked.
            try await world.advance(upTo: 30) { try await alice.status(of: hello) == MessageStatus.delivered }
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(bob.inboxCount >= 1)

            await bob.relaunch()
            await world.advance(upTo: 30) { bob.inboxCount == 0 }
            #expect(try await bob.rows(with: alice).isEmpty)
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            #expect(try await bob.rows(with: alice).isEmpty)
            #expect(bob.inboxCount == 0)
            await world.shutDown()
        }
    }

    // MARK: G4

    enum LongPayload: String, CaseIterable, CustomTestStringConvertible {
        case longText, photo
        var testDescription: String { rawValue }
    }

    enum Registration: String, CaseIterable, CustomTestStringConvertible {
        case registered, unregistered
        var testDescription: String { rawValue }
    }

    /// Alice sends a long message, or a photo, while Bob's phone is in his pocket. That cannot go
    /// in one packet: her phone tries to open a link, and what the hub pushes is the link request,
    /// not the message. Her phone hands the message to the propagation node instead. Bob ends
    /// with it exactly once, fetched from the node: one message, and for a photo one picture.
    ///
    /// Registered with the hub (production): the node's storing it sends Bob a "propagated" push,
    /// whose background wake redials and fetches it, so it may arrive before he opens the app;
    /// either way every row he has came from the node (a row made from the pushed link request
    /// would not). Not registered: the hub pushes him nothing, and his app fetches it when he
    /// opens it.
    ///
    /// The main run keeps `(longText, registered)`; the other three cases are the family, in the
    /// comprehensive run (docs/comprehensive-tests.md).
    @Test(.comprehensive, .tags(.comprehensive),
          arguments: [(LongPayload.longText, Registration.unregistered), (.photo, .registered), (.photo, .unregistered)])
    func aLongMessageOrPhotoToABackgroundedPhoneArrivesOnceFromTheNodeFamily(payload: LongPayload,
                                                                          registration: Registration) async throws {
        try await aLongMessageOrPhotoToABackgroundedPhoneArrivesOnceFromTheNode(payload: payload, registration: registration)
    }

    @Test(arguments: [(LongPayload.longText, Registration.registered)])
    func aLongMessageOrPhotoToABackgroundedPhoneArrivesOnceFromTheNode(payload: LongPayload,
                                                                    registration: Registration) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones(bobRegistered: registration == .registered)
            await bob.background()
            let text: String
            switch payload {
            case .longText:
                text = String(repeating: "All the way down the long road. ", count: 59)
            case .photo:
                text = "a photo for you"
                await alice.attach(TestImages.jpeg(width: 64, height: 48), kind: AttachmentKind.image)
            }

            var pushedTypes: [PacketType] = []
            let hello = try await alice.send(text, to: bob)
            try await advanceDeliveringPushesRecording(to: bob, in: world, upTo: 600, types: &pushedTypes) {
                try await alice.status(of: hello) == MessageStatus.propagated
            }
            #expect(try await alice.status(of: hello) == MessageStatus.propagated)
            switch registration {
            case .registered:
                #expect(!pushedTypes.isEmpty, "the hub pushed nothing for bob")
                #expect(pushedTypes.allSatisfy { $0 == .linkRequest }, "pushed: \(pushedTypes)")
            case .unregistered:
                #expect(pushedTypes.isEmpty, "the hub pushed to a phone with no registration: \(pushedTypes)")
            }
            let beforeForeground = try await bob.rows(with: alice)
            #expect(beforeForeground.allSatisfy { $0.arrivalMethod == ArrivalMethod.propagated },
                    "a row came from something other than the node: \(beforeForeground.map(\.arrivalMethod))")

            await bob.foreground()
            try await world.advance(upTo: 120) { try await bob.rows(with: alice).count >= 1 }
            let atBob = try await bob.rows(with: alice)
            // Exactly one row: a second copy (from a replayed push, or the node handing it over twice)
            // fails here or at the re-check below.
            #expect(atBob.map(\.body) == [text])
            // It came from the node, not from anything the hub pushed.
            #expect(atBob.map(\.arrivalMethod) == [ArrivalMethod.propagated])
            if payload == .photo {
                let paths = try await bob.attachmentPaths(of: atBob)
                #expect(paths.count == 1)
                if let path = paths.first {
                    #expect(!path.isEmpty && bob.attachmentStore.exists(path), "the photo's file is missing")
                }
            }
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            #expect(try await bob.rows(with: alice) == atBob)
            // Stored for pickup, or delivered once Bob's phone has it: never back to sending or failed.
            let finalStatus = try await alice.status(of: hello)
            #expect(finalStatus == MessageStatus.propagated || finalStatus == MessageStatus.delivered,
                    "alice's row ended \(finalStatus ?? "nil")")
            await world.shutDown()
        }
    }

    /// As `advanceDeliveringPushes`, also noting the type of every packet pushed.
    @discardableResult
    private func advanceDeliveringPushesRecording(to phone: Phone, in world: AppWorld, upTo seconds: Int,
                                                  types: inout [PacketType],
                                                  until done: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0...seconds {
            let waiting = world.pushesWaiting(for: phone)
            types += waiting.compactMap { Packet(raw: $0)?.packetType }
            await phone.deliverWaitingPushes()
            if try await done() { return true }
            await world.advance(seconds: 1)
        }
        return false
    }

    // MARK: G7

    /// The notification reaches Bob's phone late: Alice's phone had already given up on its first
    /// try and sent the message again. The extension proves both tries; Alice's phone takes the
    /// proof of the try it is still waiting on. Bob sees the message once.
    @Test func aPushThatArrivesAfterTheSendersReceiptExpiredLeavesNoDuplicateAndNoStuckRow() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob) = await twoPhones()
            await bob.background()
            let hello = try await alice.send("better late", to: bob)
            await waitForPush(for: bob, in: world)
            // A single-packet receipt lives 6 s plus 6 s per hop (two hops here: 18 s at most).
            // Alice retries every 10 s, so 19 s on her first try's receipt is gone and her second
            // try's (sent at 10 s) is not.
            await world.advance(seconds: 19)
            #expect(try await alice.status(of: hello) == MessageStatus.sending)
            let waiting = world.pushesWaiting(for: bob)
            #expect(waiting.count >= 2, "alice did not try again before the push arrived (\(waiting.count) pushed)")

            await bob.deliverWaitingPushes()
            try await advanceDeliveringPushes(to: bob, in: world, upTo: 120) {
                try await alice.status(of: hello) != MessageStatus.sending
            }
            // Delivered: the proof of her second try reached her while she still held its receipt.
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)

            await bob.foreground()
            try await world.advance(upTo: 30) {
                try await bob.rows(with: alice).count >= 1 && bob.inboxCount == 0
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == ["better late"])
            #expect(bob.inboxCount == 0)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hello) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)
            await world.shutDown()
        }
    }
}
