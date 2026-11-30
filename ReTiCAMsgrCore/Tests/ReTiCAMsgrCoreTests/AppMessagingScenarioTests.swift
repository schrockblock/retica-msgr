import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
@testable import ReTiCAMsgrCore

// What a person sends and what the people they send it to see. Alice and Bob (and, for the group,
// Carol) each have the app on their phone, all connected to one hub with a propagation node beside
// it. Messages go at every size that changes how ReTiCA carries them, to someone online, to someone
// whose phone is off, with and without the propagation node, and to a group.

@MainActor
@Suite(.serialized)
struct AppMessagingScenarioTests {
    /// Alice and Bob, both launched, with the world's hub and propagation node. `alicePropagation`:
    /// whether Alice's app uses the node.
    private func twoPhones(alicePropagation: Bool = true) async -> (AppWorld, Phone, Phone, NodeHost) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: alicePropagation)
        let bob = world.phone("bob")
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        #expect(alice.store.state.displayName == "", "a display name would add a field and change the sizes")
        return (world, alice, bob, node)
    }

    /// The size of the message, as packed, in the sender's row (`wireSize`).
    private func wireSize(of hash: String, sentBy sender: Phone, to recipient: Phone) async throws -> Int? {
        try await sender.rows(with: recipient).first { $0.messageHash == hash }?.wireSize
    }

    /// Copies of messages for `phone` the propagation node holds.
    private func heldByNode(_ node: NodeHost, for phone: Phone) -> Int {
        node.store.state.pn.store.entries(forDestination: phone.address).count
    }

    // MARK: Test 1

    /// Alice writes Bob a message while both are online. It shows as delivered on her phone, Bob
    /// sees it once, and the propagation node was never handed a copy.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((TextSize.allCases).dropFirst()))
    func aMessageOfThisSizeIsDeliveredAndShownOnceFamily(size: TextSize) async throws {
        try await aMessageOfThisSizeIsDeliveredAndShownOnce(size: size)
    }

    /// The main run keeps the first case; the others are `aMessageOfThisSizeIsDeliveredAndShownOnceFamily` (comprehensive).
    @Test(arguments: Array((TextSize.allCases).prefix(1)))
    func aMessageOfThisSizeIsDeliveredAndShownOnce(size: TextSize) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, node) = await twoPhones()
            await alice.openChat(with: bob)
            let text = size.text(from: alice, to: bob)
            let hash = try await alice.send(text, to: bob)
            #expect(try await wireSize(of: hash, sentBy: alice, to: bob) == size.packedSize)

            try await world.advance(upTo: 120) { try await alice.status(of: hash) == MessageStatus.delivered }
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            #expect(atBob.first?.status == MessageStatus.received)
            #expect(heldByNode(node, for: bob) == 0, "the node holds a copy of a message Bob already has")

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(heldByNode(node, for: bob) == 0)

            await world.shutDown()
        }
    }

    // MARK: Test 2

    /// Bob's phone is off. Alice writes to him: her message is stored for pickup on the node. When
    /// Bob turns his phone on, his app fetches it and he sees it once; Alice's message never shows
    /// as not sent.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((TextSize.allCases).dropFirst()))
    func aMessageToAPhoneThatIsOffIsStoredAndArrivesWhenItReturnsFamily(size: TextSize) async throws {
        try await aMessageToAPhoneThatIsOffIsStoredAndArrivesWhenItReturns(size: size)
    }

    /// The main run keeps the first case; the others are `aMessageToAPhoneThatIsOffIsStoredAndArrivesWhenItReturnsFamily` (comprehensive).
    @Test(arguments: Array((TextSize.allCases).prefix(1)))
    func aMessageToAPhoneThatIsOffIsStoredAndArrivesWhenItReturns(size: TextSize) async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, node) = await twoPhones()
            await alice.openChat(with: bob)
            await bob.quit()

            // Alice's app still holds a route to Bob, so Send is enabled.
            let text = size.text(from: alice, to: bob)
            let hash = try await alice.send(text, to: bob)
            #expect(try await wireSize(of: hash, sentBy: alice, to: bob) == size.packedSize)
            try await world.advance(upTo: 600, step: 10) { try await alice.status(of: hash) == MessageStatus.propagated }
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)
            #expect(heldByNode(node, for: bob) == 1, "the node holds no copy for Bob")

            await bob.relaunch()
            try await world.advance(upTo: 120) {
                try await !bob.rows(with: alice).isEmpty
                    && bob.store.state.propagationSyncState == .complete
            }
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])
            #expect(atBob.first?.arrivalMethod == ArrivalMethod.propagated)

            // Alice's row settles: stored, or delivered should a proof still reach her.
            try await world.advance(upTo: 120, step: 5) { try await alice.status(of: hash) == MessageStatus.delivered }
            let settled = try await alice.status(of: hash)
            #expect(settled == MessageStatus.propagated || settled == MessageStatus.delivered)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == settled)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    // MARK: Test 3

    /// Alice and Bob talk: twenty messages, taking turns, of every size. Each shows as delivered on
    /// the phone that sent it, and both phones show the whole conversation in the order it was
    /// written.
    @Test func aConversationOfTwentyMessagesArrivesCompleteAndInOrder() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones()
            await alice.openChat(with: bob)
            await bob.openChat(with: alice)

            var written: [(text: String, hash: String, fromAlice: Bool)] = []
            for index in 0..<20 {
                let fromAlice = index % 2 == 0
                let (sender, recipient) = fromAlice ? (alice, bob) : (bob, alice)
                let size = TextSize.allCases[index % TextSize.allCases.count]
                let text = size.text(from: sender, to: recipient, tag: "\(index + 1). ")
                let hash = try await sender.send(text, to: recipient)
                #expect(try await wireSize(of: hash, sentBy: sender, to: recipient) == size.packedSize)
                try await world.advance(upTo: 120) { try await sender.status(of: hash) == MessageStatus.delivered }
                #expect(try await sender.status(of: hash) == MessageStatus.delivered, "message \(index + 1), \(size)")
                try await world.run(until: { try await recipient.rows(with: sender).contains { $0.body == text } })
                written.append((text, hash, fromAlice))
                // People do not type in the same millisecond: rows are ordered by their times.
                await world.advance(seconds: 2)
            }

            let atAlice = try await alice.rows(with: bob)
            let atBob = try await bob.rows(with: alice)
            #expect(atAlice.map(\.body) == written.map(\.text))
            #expect(atBob.map(\.body) == written.map(\.text))
            #expect(atAlice.map(\.isOutgoing) == written.map(\.fromAlice))
            #expect(atBob.map(\.isOutgoing) == written.map { !$0.fromAlice })
            #expect(atAlice.filter(\.isOutgoing).allSatisfy { $0.status == MessageStatus.delivered })
            #expect(atBob.filter(\.isOutgoing).allSatisfy { $0.status == MessageStatus.delivered })

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    // MARK: Tests 4 and 6

    /// Alice, who has no propagation node, writes to Bob, whose phone is off, then goes back to her
    /// chat list. Waits until her message is marked not sent. Returns its hash and text.
    private func aFailedSendToAPhoneThatIsOff() async throws -> (AppWorld, Phone, Phone, hash: String, text: String) {
        let (world, alice, bob, _) = await twoPhones(alicePropagation: false)
        await alice.openChat(with: bob)
        await bob.quit()
        let text = "are you there"
        let hash = try await alice.send(text, to: bob)
        // On the chat screen the failure would show in the bubble; elsewhere it is a notification.
        await alice.leaveChat()
        try await world.advance(upTo: 900, step: 10) { try await alice.status(of: hash) == MessageStatus.failed }
        #expect(try await alice.status(of: hash) == MessageStatus.failed)
        return (world, alice, bob, hash, text)
    }

    /// The "Message not sent" notifications Alice's phone showed for her chat with `peer`.
    private func sendFailedNotices(on phone: Phone, for peer: Phone) -> [LocalNotificationClient.Posted] {
        phone.notifications.value.filter { $0.id == SendFailedNotification.id(peerHex: peer.address.hexString) }
    }

    /// Alice has no propagation node and Bob's phone is off. Her message ends as not sent, and her
    /// phone tells her so once, since she was no longer looking at the chat.
    @Test func aMessageSentWithNoPropagationNodeToAPhoneThatIsOffFails() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hash, _) = try await aFailedSendToAPhoneThatIsOff()
            #expect(try await bob.rows(with: alice).isEmpty)
            let notices = sendFailedNotices(on: alice, for: bob)
            #expect(notices.count == 1)
            #expect(notices.first?.title == SendFailedNotification.title)

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.status(of: hash) == MessageStatus.failed)
            #expect(try await alice.rows(with: bob).count == 1)
            #expect(try await bob.rows(with: alice).isEmpty)
            #expect(sendFailedNotices(on: alice, for: bob).count == 1)

            await world.shutDown()
        }
    }

    /// As above; then Bob turns his phone on, and Alice opens the chat and taps Retry on the
    /// message. It goes again (under a new hash) and is delivered; each of them sees it once.
    @Test func retryingAFailedMessageSendsItAgainUnderANewHashAndItArrives() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, hash, text) = try await aFailedSendToAPhoneThatIsOff()
            await bob.relaunch()
            await alice.openChat(with: bob)
            await alice.tapRetry(on: hash)

            var retried: Message?
            try await world.advance(upTo: 120) {
                retried = try await alice.rows(with: bob).first { $0.body == text }
                return retried?.status == MessageStatus.delivered
            }
            let atAlice = try await alice.rows(with: bob)
            #expect(atAlice.map(\.body) == [text])
            #expect(atAlice.first?.status == MessageStatus.delivered)
            #expect(atAlice.first?.messageHash != hash, "the retry went under the failed send's hash")
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])

            await world.advance(seconds: 90, step: 10)
            #expect(try await alice.rows(with: bob) == atAlice)
            #expect(try await bob.rows(with: alice) == atBob)

            await world.shutDown()
        }
    }

    // MARK: Test 5

    /// Alice's message reaches Bob directly, but the receipt his phone sends back is lost, and then
    /// his phone is switched off. Alice's app, having no receipt, hands the message to the node.
    /// When Bob's phone is back on, his app fetches what the node holds for him: the same message.
    /// He still sees it once.
    @Test func aMessageThatArrivesDirectlyAndFromTheNodeIsShownOnce() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, node) = await twoPhones()
            await alice.openChat(with: bob)
            let text = TextSize.short.text(from: alice, to: bob, tag: "once? ")

            world.loseNextFrames(from: bob, 1)
            let hash = try await alice.send(text, to: bob)
            #expect(try await wireSize(of: hash, sentBy: alice, to: bob) == TextSize.short.packedSize)
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            #expect(try await bob.rows(with: alice).map(\.body) == [text])
            // The one frame lost is Bob's proof of the message packet that reached him.
            let carried = world.dataPacketsCarried(to: bob).compactMap { Packet(raw: $0)?.truncatedHash }
            var deframer = HDLCDeframer()
            let lost = world.framesLost(from: bob).flatMap { deframer.ingest($0) }.compactMap { Packet(raw: $0) }
            #expect(lost.count == 1)
            #expect(lost.first?.packetType == .proof)
            #expect(lost.first.map { carried.contains($0.destinationHash) } == true,
                    "the lost frame is not Bob's proof of the message")
            #expect(try await alice.status(of: hash) != MessageStatus.delivered)

            await bob.quit()
            try await world.advance(upTo: 600, step: 10) { try await alice.status(of: hash) == MessageStatus.propagated }
            #expect(try await alice.status(of: hash) == MessageStatus.propagated)
            #expect(heldByNode(node, for: bob) == 1, "the node holds no copy for Bob")
            let fetchedBefore = try await bob.downloadedTransientIds()

            await bob.relaunch()
            try await world.advance(upTo: 120) {
                let fetched = try await bob.downloadedTransientIds().count
                return bob.store.state.propagationSyncState == .complete && fetched > fetchedBefore.count
            }
            #expect(bob.store.state.propagationSyncState == .complete)
            // His app really fetched the node's copy (and dropped it as one it had shown already).
            #expect(try await bob.downloadedTransientIds().count == fetchedBefore.count + 1,
                    "Bob's sync after the relaunch fetched nothing from the node")
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == [text])

            await world.advance(seconds: 90, step: 10)
            #expect(try await bob.rows(with: alice) == atBob)
            #expect(try await alice.rows(with: bob).count == 1)

            await world.shutDown()
        }
    }

    // MARK: G2

    /// How Carol was away when Alice posted.
    enum Away: String, CaseIterable, Sendable {
        /// Carol was in the group from the start, then her phone was switched off.
        case offAfterJoining
        /// Alice added Carol by her address; Carol's phone has not been online since.
        case neverOnlineYet
    }

    /// Alice, Bob and Carol are in a group Alice made. Alice posts while Carol is away; Bob sees the
    /// post at once. When Carol's phone comes on, she sees it once, in the group, and Alice's post
    /// shows each member's copy as delivered or stored, none still waiting or sending.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((Away.allCases).dropFirst()))
    func aGroupPostReachesAMemberWhoWasAwayExactlyOnceFamily(away: Away) async throws {
        try await aGroupPostReachesAMemberWhoWasAwayExactlyOnce(away: away)
    }

    /// The main run keeps the first case; the others are `aGroupPostReachesAMemberWhoWasAwayExactlyOnceFamily` (comprehensive).
    @Test(arguments: Array((Away.allCases).prefix(1)))
    func aGroupPostReachesAMemberWhoWasAwayExactlyOnce(away: Away) async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let bob = world.phone("bob")
            let carol = world.phone("carol")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()
            if away == .offAfterJoining { await carol.launch() }

            let heard: [Phone] = away == .offAfterJoining ? [bob, carol] : [bob]
            // In state or (strangers, normal mode) in the store.
            let listed = await world.advance(upTo: 60) {
                for phone in heard where !(await alice.heardAnnounce(of: phone.address)) { return false }
                return true
            }
            #expect(listed, "Alice's Announces never listed everyone she picks")
            let groupHex = await alice.createGroup(named: "Dinner", fromAnnounces: heard,
                                                   byAddress: away == .neverOnlineYet ? [carol] : [])
            try await world.advance(upTo: 120) {
                for member in heard {
                    if try await member.group(groupHex) == nil { return false }
                }
                return true
            }
            for member in heard {
                #expect(try await member.group(groupHex) != nil, "\(member.name) never got the group")
            }
            if away == .offAfterJoining {
                // Carol keeps her phone on for a minute after the invitation, then switches it off.
                // The minute keeps a separate defect out of THIS scenario: an app that dies less
                // than 30 s after first hearing Alice, without going to the background, never saves
                // her identity (see aMemberWhoseAppDiedRightAfterFirstHearingTheSender…).
                await world.advance(seconds: 60, step: 5)
                await carol.quit()
            }

            let text = "dinner at eight?"
            let post = try #require(try await alice.post(text))
            try await world.advance(upTo: 120) { try await !bob.rows(withBody: text).isEmpty }
            let atBob = try await bob.rows(withBody: text)
            #expect(atBob.count == 1)
            #expect(atBob.first?.groupHex == groupHex)

            let carolHex = carol.address.hexString
            func carolsCopy() async throws -> GroupDelivery? {
                try await alice.groupDeliveries(of: post.id).first { $0.memberHex == carolHex }
            }
            switch away {
            case .offAfterJoining:
                // Alice's app had Carol's path, so her copy went out and, unanswered, to the node.
                try await world.advance(upTo: 600, step: 10) { try await carolsCopy()?.status == MessageStatus.propagated }
                #expect(try await carolsCopy()?.status == MessageStatus.propagated)
                #expect(heldByNode(node, for: carol) >= 1, "the node holds no copy for Carol")
                await carol.relaunch()
            case .neverOnlineYet:
                // No path to Carol: her copy waits for one.
                await world.advance(seconds: 60, step: 5)
                #expect(try await carolsCopy()?.status == GroupDeliveryStatus.waiting)
                await carol.launch()
            }

            try await world.advance(upTo: 180) { try await !carol.rows(withBody: text).isEmpty }
            // Alice's copy for Carol settles: once Carol is back, a direct retry can still be
            // proved after the node took the copy, so "stored" may become "delivered".
            try await world.advance(upTo: 60, step: 5) { try await carolsCopy()?.status == MessageStatus.delivered }
            let atCarol = try await carol.rows(withBody: text)
            #expect(atCarol.count == 1)
            // Verified by now: what follows is about where the post is filed, not its signature.
            #expect(atCarol.first?.validated == true)
            // `.neverOnlineYet`: Carol's app had never heard Alice when her phone came on, so the
            // invitation and the post may have arrived before Alice's path response, unverified;
            // whichever way they came, both have taken effect by now. (That arrival-unverified
            // path is pinned by `aNewGroupsFirstPostFromASenderNotYetHeard…`, which asserts it.)
            #expect(try await carol.group(groupHex) != nil, "Carol's app never got the group")
            #expect(atCarol.first?.groupHex == groupHex)

            let copies = try await alice.groupDeliveries(of: post.id)
            #expect(Set(copies.map(\.memberHex)) == [bob.address.hexString, carolHex])
            #expect(copies.first { $0.memberHex == bob.address.hexString }?.status == MessageStatus.delivered)
            let carolStatus = copies.first { $0.memberHex == carolHex }?.status
            switch away {
            case .offAfterJoining:
                // Fetched from the node: no receipt comes back to Alice.
                #expect(carolStatus == MessageStatus.propagated || carolStatus == MessageStatus.delivered)
            case .neverOnlineYet:
                #expect(carolStatus == MessageStatus.delivered)
            }
            #expect(!copies.contains { $0.status == GroupDeliveryStatus.waiting || $0.status == MessageStatus.sending })

            await world.advance(seconds: 90, step: 10)
            #expect(try await bob.rows(withBody: text) == atBob)
            #expect(try await carol.rows(withBody: text) == atCarol)
            #expect(try await alice.groupDeliveries(of: post.id) == copies)

            await world.shutDown()
        }
    }

    // MARK: A group from a sender not yet heard

    /// What happened to Carol's app between the messages arriving and Alice being verified.
    enum UntilVerified: String, CaseIterable, Sendable {
        /// It kept running.
        case keptRunning
        /// It was quit and opened again (a cold start over the same database).
        case relaunched
    }

    /// Carol's phone is on. Alice's app launches after it, and the announce it makes at launch is
    /// lost on the way to the hub, so neither the hub nor Carol's app knows Alice: Carol cannot
    /// check her signatures. Alice makes a group "Dinner" with Carol typed in by address, posts in
    /// it, and writes Carol a one-to-one message. All three reach Carol unverified, within the
    /// first minute after Alice's app connected (her announce probe repairs the lost announce
    /// about 90 s after it, see "Stepping virtual time"). Carol's app shows the three as
    /// unverified one-to-one rows and has no group.
    private func aGroupFromASenderNotYetHeard() async throws
        -> (world: AppWorld, hub: Hub, alice: Phone, carol: Phone, groupHex: String, post: String, direct: String) {
        let world = AppWorld()
        let alice = world.phone("alice", usesPropagationNode: false)
        let carol = world.phone("carol", usesPropagationNode: false)
        let hub = world.hub()
        await hub.start()
        await carol.launch()
        world.loseNextAnnounce(from: alice)
        await alice.launch()
        let connectedAt = world.elapsed
        #expect(!hub.knowsPath(to: alice), "the hub heard Alice's launch announce after all")
        #expect(world.framesLost(from: alice).count == 1)

        let groupHex = await alice.createGroup(named: "Dinner", fromAnnounces: [], byAddress: [carol])
        try await world.advance(upTo: 30) { try await !carol.rows(with: alice).isEmpty }
        // People do not type in the same millisecond: rows are ordered by their times.
        await world.advance(seconds: 2)
        let post = "dinner at eight?"
        _ = try #require(try await alice.post(post))
        try await world.advance(upTo: 30) { try await !carol.rows(withBody: post).isEmpty }
        await world.advance(seconds: 2)
        await alice.openChat(with: carol)
        let direct = "just us: bring the salad?"
        try await alice.send(direct, to: carol)
        try await world.advance(upTo: 30) { try await !carol.rows(withBody: direct).isEmpty }

        // Before Alice is verified: nothing of the group takes effect on Carol's phone.
        #expect(world.elapsed - connectedAt < .seconds(75), "Alice's announce probe may already have run")
        #expect(!hub.knowsPath(to: alice))
        #expect(carol.store.state.node.client.endpoint.learned[alice.address] == nil)
        let atCarol = try await carol.rows(with: alice)
        #expect(atCarol.count == 3, "Carol has \(atCarol.map(\.body))")
        #expect(atCarol.allSatisfy { !$0.validated && $0.groupHex == nil && !$0.isGroupEvent })
        #expect(try await carol.group(groupHex) == nil, "an unverified invitation created the group")
        #expect(try await carol.groupRows(groupHex).isEmpty)
        #expect(!carol.store.state.conversations.contains { $0.kind == .group })
        return (world, hub, alice, carol, groupHex, post, direct)
    }

    /// Alice is verified once Carol's app hears her: Alice's announce probe finds the hub does not
    /// know her and announces again. Waits for that.
    private func untilCarolHearsAlice(_ world: AppWorld, _ hub: Hub, _ alice: Phone, _ carol: Phone) async {
        let heard = await world.advance(upTo: 180, step: 5) {
            carol.store.state.node.client.endpoint.learned[alice.address] != nil
        }
        #expect(heard, "Carol's app never heard Alice")
        #expect(hub.knowsPath(to: alice))
        await world.advance(seconds: 5)
    }

    /// The group's first post (and its invitation) from a sender Carol's app had never heard:
    /// unverified on arrival, so filed one-to-one with no group; once Alice announces and her
    /// signatures check, Carol has the group and the post is in it, verified. With a quit and
    /// relaunch in between, the same: what the re-check needs is in the database.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((UntilVerified.allCases).dropFirst()))
    func aNewGroupsFirstPostFromASenderNotYetHeardEndsInTheGroupOnceTheSenderAnnouncesFamily(until: UntilVerified) async throws {
        try await aNewGroupsFirstPostFromASenderNotYetHeardEndsInTheGroupOnceTheSenderAnnounces(until: until)
    }

    /// The main run keeps the first case; the others are `aNewGroupsFirstPostFromASenderNotYetHeardEndsInTheGroupOnceTheSenderAnnouncesFamily` (comprehensive).
    @Test(arguments: Array((UntilVerified.allCases).prefix(1)))
    func aNewGroupsFirstPostFromASenderNotYetHeardEndsInTheGroupOnceTheSenderAnnounces(until: UntilVerified) async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice, carol, groupHex, post, _) = try await aGroupFromASenderNotYetHeard()
            if until == .relaunched {
                await carol.relaunch()
                #expect(try await carol.rows(with: alice).allSatisfy { !$0.validated && $0.groupHex == nil })
                #expect(try await carol.group(groupHex) == nil)
            }
            await untilCarolHearsAlice(world, hub, alice, carol)

            let group = try #require(try await carol.group(groupHex), "Carol never got the group")
            #expect(group.name == "Dinner")
            #expect(group.creatorHex == alice.address.hexString)
            #expect(group.state == GroupState.invited)
            let inGroup = try await carol.groupRows(groupHex)
            // Alice has no display name: the line names her by her address.
            let inviter = GroupEventText.fallbackName(alice.address.hexString)
            #expect(inGroup.map(\.body) == [GroupEventText.invited(by: inviter, name: "Dinner"), post])
            #expect(inGroup.allSatisfy { $0.validated })
            let atCarol = try await carol.rows(withBody: post)
            #expect(atCarol.count == 1)
            #expect(atCarol.first?.groupHex == groupHex)
            #expect(carol.store.state.conversations.contains { $0.kind == .group && $0.peerHex == groupHex })

            await world.advance(seconds: 90, step: 10)
            #expect(try await carol.rows(withBody: post) == atCarol)
            #expect(try await carol.groupRows(groupHex) == inGroup)

            await world.shutDown()
        }
    }

    /// Beside the group's invitation and post, Alice wrote Carol a one-to-one message, also
    /// unverified on arrival. Once Alice is verified it stays in their one-to-one chat (verified),
    /// and that chat holds nothing of the group: the invitation's plain copy is gone.
    @Test func aOneToOneMessageFromASenderNotYetHeardStaysOneToOneOnceTheSenderAnnounces() async throws {
        try await withMainSerialExecutor {
            let (world, hub, alice, carol, groupHex, post, direct) = try await aGroupFromASenderNotYetHeard()
            await untilCarolHearsAlice(world, hub, alice, carol)

            let oneToOne = try await carol.rows(with: alice).filter { $0.groupHex == nil }
            #expect(oneToOne.map(\.body) == [direct])
            #expect(oneToOne.first?.validated == true)
            #expect(oneToOne.first?.groupPostId == nil)
            #expect(try await carol.rows(withBody: post).first?.groupHex == groupHex)

            await world.advance(seconds: 90, step: 10)
            #expect(try await carol.rows(with: alice).filter { $0.groupHex == nil } == oneToOne)

            await world.shutDown()
        }
    }

    // MARK: A post that comes before its group

    /// `member` opens the group's chat, accepts the invitation and waits until it is active.
    private func accept(_ groupHex: String, on member: Phone, in world: AppWorld) async throws {
        await member.store.send(.openGroupConversation(groupHex))
        await member.store.send(.chatAppeared)
        await world.run(until: { member.store.state.openGroup?.state == GroupState.invited })
        await member.store.send(.acceptInvite)
        let active = try await world.advance(upTo: 10) {
            try await member.group(groupHex)?.state == GroupState.active
                && member.store.state.openGroup?.state == GroupState.active
        }
        #expect(active, "\(member.name) could not accept the invitation")
    }

    /// The posts of `phone` waiting for their group.
    private func waiting(on phone: Phone) async throws -> Int {
        try await phone.database.read { try PendingGroupPost.fetchCount($0) }
    }

    /// Carol and Bob have the app on; Alice launches after them and her launch announce is lost,
    /// so neither the hub nor they know her. Alice makes a group with both (typed in by address):
    /// both get the invitation unverified. Carol switches her phone off before Alice's announce
    /// probe repairs the lost announce; Bob stays and, once he hears Alice, accepts and posts.
    /// Carol comes back: she hears Bob (his post makes her app ask for his path), not Alice. So
    /// Bob, a member, is verified before the group's creator: his post is a verified one-to-one
    /// message with no group to go to. When Alice later writes in the group, Carol's app asks for
    /// her path too, verifies her invitation, and Bob's post moves into the group.
    @Test func aMembersPostVerifiedBeforeTheCreatorEndsInTheGroupOnceTheCreatorIsVerified() async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", usesPropagationNode: false)
            let bob = world.phone("bob", usesPropagationNode: false)
            let carol = world.phone("carol", usesPropagationNode: false)
            let hub = world.hub()
            await hub.start()
            await carol.launch()
            await bob.launch()
            world.loseNextAnnounce(from: alice)
            await alice.launch()
            let aliceConnectedAt = world.elapsed
            #expect(!hub.knowsPath(to: alice))

            let groupHex = await alice.createGroup(named: "Dinner", fromAnnounces: [], byAddress: [bob, carol])
            try await world.advance(upTo: 30) {
                let atCarol = try await carol.rows(with: alice)
                let atBob = try await bob.rows(with: alice)
                return !atCarol.isEmpty && !atBob.isEmpty
            }
            #expect(try await carol.rows(with: alice).allSatisfy { !$0.validated }, "Carol could check Alice")
            #expect(world.elapsed - aliceConnectedAt < .seconds(75), "Alice's announce probe may already have run")
            await carol.quit()

            // Alice's probe re-announces; Bob hears it, verifies the invitation, accepts, posts.
            let bobHasIt = try await world.advance(upTo: 180, step: 5) { try await bob.group(groupHex) != nil }
            #expect(bobHasIt, "Bob never got the group")
            try await accept(groupHex, on: bob, in: world)
            // The hub's rebroadcasts of Alice's repair announce are over before Carol is back.
            await world.advance(seconds: 60, step: 5)

            await carol.relaunch()
            await world.advance(seconds: 5)
            let text = "bob here: I'll bring bread"
            _ = try #require(try await bob.post(text))
            try await world.advance(upTo: 60) { try await carol.rows(withBody: text).first?.validated == true }
            let beforeAlice = try #require(try await carol.rows(withBody: text).first)
            #expect(beforeAlice.validated)
            #expect(beforeAlice.groupHex == nil, "Bob's post went into a group Carol's app does not know")
            #expect(try await carol.group(groupHex) == nil)
            #expect(carol.store.state.node.client.endpoint.learned[alice.address] == nil, "Carol heard Alice first")
            #expect(try await waiting(on: carol) == 1)

            // Alice writes in the group: Carol's app asks for her path and verifies her.
            await alice.store.send(.openGroupConversation(groupHex))
            await alice.store.send(.chatAppeared)
            await world.advance(seconds: 2)
            let aliceText = "alice here: eight it is"
            _ = try #require(try await alice.post(aliceText))
            let filed = try await world.advance(upTo: 60) {
                let bobs = try await carol.rows(withBody: text).first?.groupHex
                let alices = try await carol.rows(withBody: aliceText).first?.groupHex
                return bobs == groupHex && alices == groupHex
            }
            #expect(filed, "Bob's post did not move into the group")
            #expect(try await carol.group(groupHex) != nil)
            #expect(try await carol.rows(withBody: text).count == 1)
            #expect(try await waiting(on: carol) == 0)
            #expect(try await carol.rows(with: bob).filter { $0.groupHex == nil }.isEmpty)

            await world.advance(seconds: 30, step: 5)
            #expect(try await carol.rows(withBody: text).first?.groupHex == groupHex)
            await world.shutDown()
        }
    }

    /// Carol knows Alice and Bob (she heard their announces), but her own launch announce was lost,
    /// so nobody can reach her yet. Alice adds Carol to her group with Bob: the invitation waits
    /// for a path to Carol. Alice switches her phone off. Bob posts; his copy for Carol waits too.
    /// Carol's announce probe repairs her announce: Bob's copy goes out at once, verified on
    /// arrival, before the invitation, which still sits on Alice's switched-off phone. The post has
    /// no group to go to and waits. When Alice is back and opens the group, her app finds Carol's
    /// path and sends the invitation: Carol has the group, and Bob's post moves into it. With a
    /// quit and relaunch of Carol's app between the post and the invitation, the same.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((UntilVerified.allCases).dropFirst()))
    func aVerifiedPostThatComesBeforeItsInvitationEndsInTheGroupFamily(until: UntilVerified) async throws {
        try await aVerifiedPostThatComesBeforeItsInvitationEndsInTheGroup(until: until)
    }

    /// The main run keeps the first case; the others are `aVerifiedPostThatComesBeforeItsInvitationEndsInTheGroupFamily` (comprehensive).
    @Test(arguments: Array((UntilVerified.allCases).prefix(1)))
    func aVerifiedPostThatComesBeforeItsInvitationEndsInTheGroup(until: UntilVerified) async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice", usesPropagationNode: false)
            let bob = world.phone("bob", usesPropagationNode: false)
            let carol = world.phone("carol", usesPropagationNode: false)
            let hub = world.hub()
            await hub.start()
            world.loseNextAnnounce(from: carol)
            await carol.launch()
            let carolConnectedAt = world.elapsed
            await alice.launch()
            await bob.launch()
            // In state or (strangers, normal mode) in the store.
            let heard = await world.advance(upTo: 30) {
                guard await carol.knowsPath(to: alice.address) else { return false }
                guard await carol.knowsPath(to: bob.address) else { return false }
                return await alice.heardAnnounce(of: bob.address)
            }
            #expect(heard, "the launch announces were not heard")
            #expect(!hub.knowsPath(to: carol))

            let groupHex = await alice.createGroup(named: "Dinner", fromAnnounces: [bob])
            try await world.advance(upTo: 30) { try await bob.group(groupHex) != nil }
            try await accept(groupHex, on: bob, in: world)
            let carolHex = carol.address.hexString
            await alice.store.send(.addGroupMembers([carolHex]))
            try await world.advance(upTo: 30) {
                try await bob.database.read { try GroupMember.contains(groupHex, carolHex, $0) }
            }
            // Bob's thread reloads the roster that lists Carol before his post goes to her too.
            await bob.store.send(.openGroupConversation(groupHex))
            await world.run(until: { bob.store.state.openGroupMembers.contains { $0.memberHex == carolHex } })
            await alice.quit()

            let text = "bob here: I'll bring bread"
            _ = try #require(try await bob.post(text))
            #expect(world.elapsed - carolConnectedAt < .seconds(75), "Carol's announce probe may already have run")
            let arrived = try await world.advance(upTo: 180, step: 5) { try await !carol.rows(withBody: text).isEmpty }
            #expect(arrived, "Bob's post never reached Carol")
            let before = try #require(try await carol.rows(withBody: text).first)
            #expect(before.validated)
            #expect(before.groupHex == nil)
            #expect(try await carol.group(groupHex) == nil, "the invitation came first after all")
            #expect(try await waiting(on: carol) == 1)

            if until == .relaunched {
                await carol.relaunch()
                #expect(try await carol.rows(withBody: text).first?.groupHex == nil)
                #expect(try await waiting(on: carol) == 1, "the waiting post did not survive the relaunch")
            }

            await alice.relaunch()
            await alice.store.send(.openGroupConversation(groupHex))
            await alice.store.send(.chatAppeared)
            let filed = try await world.advance(upTo: 60) {
                try await carol.rows(withBody: text).first?.groupHex == groupHex
            }
            #expect(filed, "Bob's post did not move into the group")
            #expect(try await carol.group(groupHex)?.state == GroupState.invited)
            #expect(try await carol.rows(withBody: text).count == 1)
            #expect(try await waiting(on: carol) == 0)

            await world.advance(seconds: 30, step: 5)
            #expect(try await carol.rows(withBody: text).first?.groupHex == groupHex)
            await world.shutDown()
        }
    }

    // MARK: A sender learned just before the app dies

    /// How Carol's app ended, seconds after it first heard Alice.
    enum Ending: String, CaseIterable, Sendable {
        /// It died with no step through the background: a macOS quit, a crash.
        case diedWithoutBackgrounding
        /// It went to the background first (as an iOS app does before the person kills it).
        case backgroundedThenKilled
    }

    /// Carol's phone comes online, Alice puts her in a group, and Carol's app first hears of
    /// Alice through that invitation. Seconds later the app ends. Alice posts while Carol is away;
    /// the node keeps the post. When Carol opens the app again it fetches the post: she sees it
    /// once, in the group.
    @Test(.comprehensive, .tags(.comprehensive), arguments: Array((Ending.allCases).dropFirst()))
    func aMemberWhoseAppDiedRightAfterFirstHearingTheSenderStillGetsPostsInTheGroupFamily(ending: Ending) async throws {
        try await aMemberWhoseAppDiedRightAfterFirstHearingTheSenderStillGetsPostsInTheGroup(ending: ending)
    }

    /// The main run keeps the first case; the others are `aMemberWhoseAppDiedRightAfterFirstHearingTheSenderStillGetsPostsInTheGroupFamily` (comprehensive).
    @Test(arguments: Array((Ending.allCases).prefix(1)))
    func aMemberWhoseAppDiedRightAfterFirstHearingTheSenderStillGetsPostsInTheGroup(ending: Ending) async throws {
        try await withMainSerialExecutor {
            let world = AppWorld()
            let alice = world.phone("alice")
            let bob = world.phone("bob")
            let carol = world.phone("carol")
            let node = world.propagationNode()
            let hub = world.hub()
            await hub.start()
            await node.start()
            await alice.launch()
            await bob.launch()
            await carol.launch()
            #expect(carol.store.state.node.client.endpoint.learned[alice.address] == nil,
                    "Carol's app heard Alice before the invitation")

            // In state or (strangers, normal mode) in the store.
            let listed = await world.advance(upTo: 60) {
                for phone in [bob, carol] where !(await alice.heardAnnounce(of: phone.address)) { return false }
                return true
            }
            #expect(listed, "Alice's Announces never listed Bob and Carol")
            let groupHex = await alice.createGroup(named: "Dinner", fromAnnounces: [bob, carol])
            // When Carol's app first learned Alice (her path and identity).
            var learnedAt: Duration?
            try await world.advance(upTo: 60) {
                if learnedAt == nil, carol.store.state.node.client.endpoint.learned[alice.address] != nil {
                    learnedAt = world.elapsed
                }
                return try await carol.group(groupHex) != nil
            }
            #expect(try await carol.group(groupHex) != nil, "Carol never got the group")
            let heardAt = try #require(learnedAt, "Carol's app never learned Alice")

            if ending == .backgroundedThenKilled { await carol.background() }
            await carol.quit()
            #expect(world.elapsed - heardAt < .seconds(5), "Carol's app ran \(world.elapsed - heardAt) after hearing Alice")
            // What the relaunch will start from.
            let saved = try await carol.savedIdentity(of: alice)
            switch ending {
            case .diedWithoutBackgrounding: #expect(saved)
            case .backgroundedThenKilled: #expect(saved, "backgrounding did not save Alice's identity")
            }

            let text = "dinner at eight?"
            let post = try #require(try await alice.post(text))
            let carolHex = carol.address.hexString
            func carolsCopy() async throws -> GroupDelivery? {
                try await alice.groupDeliveries(of: post.id).first { $0.memberHex == carolHex }
            }
            try await world.advance(upTo: 600, step: 10) { try await carolsCopy()?.status == MessageStatus.propagated }
            #expect(try await carolsCopy()?.status == MessageStatus.propagated)
            #expect(heldByNode(node, for: carol) >= 1, "the node holds no copy for Carol")

            await carol.relaunch()
            #expect(carol.running != nil, "Carol's app is not running again")
            try await world.advance(upTo: 120) { try await !carol.rows(withBody: text).isEmpty }
            let atCarol = try await carol.rows(withBody: text)
            #expect(atCarol.count == 1)
            #expect(atCarol.first?.arrivalMethod == ArrivalMethod.propagated)
            #expect(atCarol.first?.validated == true)
            // Alice's identity was saved before the app ended (checked above), so the post checks
            // at once and goes into the group.
            #expect(atCarol.first?.groupHex == groupHex)

            await world.advance(seconds: 90, step: 10)
            #expect(try await carol.rows(withBody: text) == atCarol)

            await world.shutDown()
        }
    }
}
