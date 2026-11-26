#if DEBUG
import Foundation
import ComposableArchitecture
import GRDB
import SQLiteData
import ReTiCAMsgrCore

/// DEBUG-only demo content for App Store screenshots. Launch with `RETICAMSGR_DEMO=1` (which implies
/// the test-host environment: in-memory keychain and database) and the store starts with a handful
/// of believable conversations. `RETICAMSGR_DEMO_OPEN=maya` or `=group` also opens that thread.
/// Compiled out of release builds entirely.
enum DemoSeed {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["RETICAMSGR_DEMO"] == "1"
    }

    // Fixed, made-up addresses: the demo never talks to these.
    static let maya = "5a1e0c7b9d3f4e21a8b6c0d2e4f61839"
    static let sam = "8c2d4f6a1b3e5d7092a4c6e8f0b2d4e6"
    static let jonas = "1f3e5d7c9b2a4c6e8d0f2b4a6c8e0d2f"
    static let leo = "b7d9f1a3c5e7092b4d6f8a1c3e5b7d90"
    static let priya = "e2c4a6f8d0b1937c5e7a9d1f3b5c7e9a"
    static let mum = "4d6b8f0a2c4e6d81b3f5a7c9e1d3b5f7"
    static let trailCrew = "7e9c1a3b5d7f90e2c4a6b8d0f1e3c5a7"

    /// Runs before the store is built, so `onLaunch` loads everything below.
    static func seed(_ database: any DatabaseWriter, myAddressHex me: String) {
        UserDefaults.standard.set("Alex", forKey: "displayName")
        let now = Date()
        func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
        func hash() -> String {
            (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        }
        func postId() -> String {
            UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        func incoming(_ peer: String, _ body: String, _ minutesAgo: Double,
                      replyTo: Message? = nil) -> Message {
            Message(id: UUID(), peerHex: peer, isOutgoing: false, body: body, timestamp: ago(minutesAgo),
                    status: MessageStatus.received, validated: true, messageHash: hash(),
                    senderTimestamp: ago(minutesAgo), arrivalMethod: ArrivalMethod.direct,
                    stampState: StampState.none,
                    replyToHash: replyTo?.messageHash, replyQuote: replyTo.map { ReplyWire.trimQuote($0.body) })
        }
        func outgoing(_ peer: String, _ body: String, _ minutesAgo: Double,
                      replyTo: Message? = nil) -> Message {
            Message(id: UUID(), peerHex: peer, isOutgoing: true, body: body, timestamp: ago(minutesAgo),
                    status: MessageStatus.delivered, validated: true, messageHash: hash(),
                    senderTimestamp: ago(minutesAgo), sentViaPropagation: false,
                    deliveredAt: ago(minutesAgo - 0.1),
                    replyToHash: replyTo?.messageHash, replyQuote: replyTo.map { ReplyWire.trimQuote($0.body) })
        }
        func groupPost(_ sender: String, _ body: String, _ minutesAgo: Double) -> Message {
            let post = postId()
            let mine = sender == me
            return Message(id: UUID(), peerHex: sender, isOutgoing: mine, body: body, timestamp: ago(minutesAgo),
                           status: mine ? MessageStatus.delivered : MessageStatus.received, validated: true,
                           messageHash: post, senderTimestamp: ago(minutesAgo),
                           arrivalMethod: mine ? nil : ArrivalMethod.direct,
                           groupHex: trailCrew, groupPostId: post)
        }

        // Maya: the featured one-to-one thread, with a reply and reactions.
        let m1 = incoming(maya, "Morning! Still on for the farmers market Saturday?", 95)
        let m2 = outgoing(maya, "Yes! 10am by the fountain?", 92)
        let m3 = incoming(maya, "Perfect. I'll bring the big tote bags 🛍️", 90)
        let m4 = incoming(maya, "Also, the cabin has zero signal, so I put this app on my phone. Messages hop over the mesh even with no bars.", 41)
        let m5 = outgoing(maya, "Same here. It ran over Bluetooth on the train this morning, no Wi-Fi at all.", 38, replyTo: m4)
        let m6 = incoming(maya, "And no account, no phone number. I just scanned your QR code 📱", 36)
        let m7 = outgoing(maya, "See you Saturday ☀️", 34)
        let mayaThread = [m1, m2, m3, m4, m5, m6, m7]

        // Trail crew: the group, a hike with no cell signal.
        let members = [me, sam, maya, jonas, leo]
        let g1 = groupPost(sam, "Trailhead at 7:30 tomorrow. No cell coverage past the ranger station.", 70)
        let g2 = groupPost(jonas, "I'm bringing my Meshtastic radio so we can keep in touch on the ridge 📡", 66)
        let g3 = groupPost(me, "Perfect. Our phones will relay to each other over Bluetooth too.", 63)
        let g4 = groupPost(leo, "Got the stove and too much coffee ☕️", 58)
        let g5 = groupPost(maya, "Forecast says clear until 3pm 🌤️", 22)
        let g6 = groupPost(sam, "If we get split up, regroup at the lake.", 9)
        let g7 = groupPost(jonas, "Radio's charged. A few km of range from the ridge on a good day.", 6)
        let g8 = groupPost(maya, "Can't wait! 🥾", 3)
        let groupThread = [g1, g2, g3, g4, g5, g6, g7, g8]

        // Priya: work. Her last message is unread.
        let p1 = incoming(priya, "Can you send the onboarding slides before the review?", 200)
        let p2 = outgoing(priya, "They're in the shared folder, final version 👍", 190)
        let p3 = incoming(priya, "Thanks! Design review moved to 2pm, same room.", 14)

        // Mum: family.
        let f1 = incoming(mum, "Did you get home ok?", 60 * 13)
        let f2 = outgoing(mum, "Home safe! Thanks for dinner, the lasagne was amazing ❤️", 60 * 13 - 5)
        let f3 = incoming(mum, "Anytime, love. Come by Sunday, Dad's making pancakes.", 60 * 12.5)

        // Jonas, one to one.
        let j1 = incoming(jonas, "Thanks for the lift home yesterday!", 60 * 26)
        let j2 = outgoing(jonas, "Anytime 🚗", 60 * 26 - 3)

        // Sam, one to one.
        let s1 = outgoing(sam, "Do you still have the spare headlamp?", 60 * 50)
        let s2 = incoming(sam, "Yep, I'll bring it tomorrow.", 60 * 49)

        let all = mayaThread + groupThread + [p1, p2, p3, f1, f2, f3, j1, j2, s1, s2]

        let profiles: [(String, String, String)] = [
            (maya, "Maya", "e0607e"),
            (sam, "Sam", "2a9d8f"),
            (jonas, "Jonas", "5b6cd8"),
            (leo, "Leo", "f4a261"),
            (priya, "Priya", "9b5de5"),
            (mum, "Mum", "e76f51"),
        ]

        do {
            try database.write { db in
                for message in all {
                    try Message.insert { message }.execute(db)
                }
                for (hex, name, bg) in profiles {
                    try PeerProfile.setName(hex, name: name, setAt: ago(60 * 24 * 7), at: ago(60 * 24 * 7), db)
                    // An unknown icon name draws initials on `bg`, so each peer gets its own colour.
                    try PeerProfile.setIcon(hex, IconAppearance(name: "", fg: "ffffff", bg: bg),
                                            at: ago(60 * 24 * 7), db)
                }

                try ChatGroup.upsert(ChatGroup(groupHex: trailCrew, name: "Trail crew", creatorHex: sam,
                                               revision: 1, state: GroupState.active, updatedAt: ago(60 * 24)), db)
                try GroupMember.replace(trailCrew, with: members, db)
                for post in groupThread where post.isOutgoing {
                    for member in members where member != me {
                        try GroupDelivery.insert {
                            GroupDelivery(messageId: post.id, memberHex: member, messageHash: hash(),
                                          status: MessageStatus.delivered, storedAt: nil,
                                          deliveredAt: post.timestamp.addingTimeInterval(5), failedAt: nil)
                        }.execute(db)
                    }
                }

                // Reactions: Maya on two of mine, me on one of hers; the crew on the group posts.
                let reactions = [
                    Reaction(messageHash: m5.messageHash, reactorHex: maya, emoji: "🙌",
                             sentAt: ago(37).timeIntervalSince1970),
                    Reaction(messageHash: m7.messageHash, reactorHex: maya, emoji: "❤️",
                             sentAt: ago(33).timeIntervalSince1970),
                    Reaction(messageHash: m3.messageHash, reactorHex: me, emoji: "😂",
                             sentAt: ago(89).timeIntervalSince1970),
                    Reaction(messageHash: g2.messageHash, reactorHex: sam, emoji: "👍",
                             sentAt: ago(65).timeIntervalSince1970),
                    Reaction(messageHash: g2.messageHash, reactorHex: me, emoji: "👍",
                             sentAt: ago(64).timeIntervalSince1970),
                    Reaction(messageHash: g4.messageHash, reactorHex: maya, emoji: "❤️",
                             sentAt: ago(57).timeIntervalSince1970),
                    Reaction(messageHash: f2.messageHash, reactorHex: mum, emoji: "❤️",
                             sentAt: ago(60 * 13 - 6).timeIntervalSince1970),
                ]
                for reaction in reactions { try Reaction.apply(reaction, db) }

                // Read markers: everything read except Priya's last and the crew's last three.
                for key in [maya, mum, jonas, sam] {
                    try ConversationRead.markRead(key, at: now, db)
                }
                try ConversationRead.markRead(priya, at: ago(100), db)
                try ConversationRead.markRead(trailCrew, at: ago(15), db)
            }
        } catch {
            assertionFailure("demo seed failed: \(error)")
        }
    }

    /// `RETICAMSGR_DEMO_OPEN`: opens a seeded thread once the store is running.
    @MainActor
    static func openRequested(_ store: StoreOf<AppFeature>) {
        switch ProcessInfo.processInfo.environment["RETICAMSGR_DEMO_OPEN"] {
        case "maya": store.send(.openConversation(maya))
        case "group": store.send(.openGroupConversation(trailCrew))
        default: break
        }
    }
}
#endif
