import Foundation
import GRDB
import SQLiteData

/// A verified group post that could not go into its group when it was stored or verified: the
/// group was not known yet, or its roster did not list the sender yet (spec 2026-10-09 §3
/// "Receiving" leaves such a post an ordinary one-to-one message). Copies from a propagation node,
/// and late verifications, arrive in any order, so the invitation that admits the sender may come
/// after the post. The row waits here; when a roster for its group is applied, the post is tried
/// again under the rules as they stand then (`GroupPostFiling.fileWaiting`).
///
/// A row has no effect on any group until filed: the message stays where it is, an ordinary
/// verified one-to-one row in the sender's chat. It goes with its message (`ON DELETE CASCADE`).
@Table("pendingGroupPosts")
public struct PendingGroupPost: Equatable, Sendable {
    public var messageId: UUID
    public var groupHex: String
    public var postHex: String
    public var senderHex: String
    /// When the post arrived (its row's timestamp): the oldest rows are evicted first.
    public var receivedAt: Date

    public init(messageId: UUID, groupHex: String, postHex: String, senderHex: String, receivedAt: Date) {
        self.messageId = messageId
        self.groupHex = groupHex
        self.postHex = postHex
        self.senderHex = senderHex
        self.receivedAt = receivedAt
    }
}

/// Filing a verified post into its group after it was stored, and the waiting room for posts
/// whose group or membership is not known yet.
public enum GroupPostFiling {
    /// Posts waiting for any one group. A peer can send posts for a group that never materialises;
    /// past this a waiting row goes (its message stays one-to-one), chosen by `evictOne`.
    public static let maxPerGroup = 50
    /// Posts waiting from any one sender, over every group: one sender cannot fill the store at
    /// the others' cost. 50, the per-group bound: a genuine member's posts for one group not yet
    /// known fit, and ten such senders are needed to reach `maxTotal`.
    public static let maxPerSender = 50
    /// Posts waiting in total, over every group.
    public static let maxTotal = 500
    /// How long a post waits for its group: 30 days, the time a reference LXMF propagation node
    /// keeps a message before purging it (`LXMRouter.MESSAGE_EXPIRY`, LXMRouter.py:48, :1335,
    /// rns-latest). An invitation still in a node can arrive that late; after that it cannot.
    public static let retention: TimeInterval = 30 * 24 * 60 * 60

    public enum Outcome: Equatable, Sendable {
        /// Moved into the group.
        case filed
        /// The group already holds this post id: the row is redundant and should go.
        case duplicate
        /// Not filed. `waits`: a later roster could still admit it (unknown group, sender not
        /// listed yet, or sender blocked); false when the group is closed.
        case notFiled(waits: Bool)
    }

    /// Files the stored verified `row` into `groupHex` as post `postHex` if the rules allow it now:
    /// the sender is not blocked and is a current member of a known open group, and the post id is
    /// not there yet (the first filed copy wins). Filing does what the arrival path does for a
    /// group post (keyed on its post id, amendment A2; no timer, A9) and carries what the person
    /// did with it while it sat in the one-to-one chat:
    ///
    /// Read state. The group's read mark (`conversationReads`) is one time, and a post counts
    /// unread when its `timestamp` is after it; there is no per-message flag. So:
    /// - read in the one-to-one chat: the group is marked read up to it, unless an earlier group
    ///   post is still unread (moving the mark would hide that one); then it is left unread.
    /// - unread there: it stays unread. If the group's mark is already at or after it, the mark
    ///   moves back to just before it when no other post of the group lies in between; otherwise
    ///   (moving the mark back would make posts the person has read unread again) the post is
    ///   re-timed to the filing time, so it sorts as the newest and counts unread. The sender's own
    ///   time stays in `senderTimestamp`; the arrival time is not kept.
    ///
    /// The open, watched thread overrides all of that, as on the arrival path: when `watchedGroup`
    /// (the group thread on screen, app frontmost, when the filing effect was built) is this
    /// group, the person sees the post land, so it is read, the mark advanced to it.
    ///
    /// Reactions keyed on its old hash move to the post id; one already keyed on the post id (it
    /// came in the group) wins.
    ///
    /// A post id already in the group: from the SAME sender, this row is a redundant copy
    /// (`.duplicate`, the caller deletes it). From ANOTHER sender, this row is not filed and not
    /// deleted: it stays the verified one-to-one message it is. A post id is unique within a group
    /// (`messages_groupPost`) and reactions and replies key on it, so two senders cannot share
    /// one; a member who claims another's post id first cannot make the genuine copy disappear.
    static func file(_ row: Message, groupHex: String, postHex: String, now: Date,
                     watchedGroup: String? = nil, _ db: GRDB.Database) throws -> Outcome {
        let senderHex = row.peerHex
        if try BlockedPeer.fetch(peerHex: senderHex.lowercased(), db) != nil { return .notFiled(waits: true) }
        guard let group = try ChatGroup.fetch(groupHex, db) else { return .notFiled(waits: true) }
        guard group.isOpen else { return .notFiled(waits: false) }
        guard try GroupMember.contains(groupHex, senderHex, db) else { return .notFiled(waits: true) }
        if let duplicate = try Message.where({ $0.groupHex.eq(groupHex) && $0.groupPostId.eq(postHex) }).fetchOne(db) {
            return duplicate.peerHex == senderHex ? .duplicate : .notFiled(waits: false)
        }

        let id = row.id
        let readInOneToOne = try #sql("""
            SELECT EXISTS (SELECT 1 FROM conversationReads r JOIN messages m ON m.id = \(id)
                           WHERE r.key = lower(m.peerHex) AND r.readAt >= m.timestamp)
            """, as: Bool.self).fetchOne(db) ?? false
        let oldHash = row.messageHash
        let groupValue: String? = groupHex
        let post: String? = postHex
        let noTimer: Int? = nil
        let noExpiry: Date? = nil
        try Message.where { $0.id.eq(id) }
            .update {
                $0.groupHex = groupValue
                $0.groupPostId = post
                $0.messageHash = postHex
                $0.expirySeconds = noTimer
                $0.expiresAt = noExpiry
                $0.isTimerChange = false
            }
            .execute(db)
        if !oldHash.isEmpty, oldHash != postHex {
            // A reaction already keyed on the post id (one that came in the group) wins.
            try db.execute(sql: "UPDATE OR IGNORE reactions SET messageHash = ? WHERE messageHash = ?",
                           arguments: [postHex, oldHash])
            try db.execute(sql: "DELETE FROM reactions WHERE messageHash = ?", arguments: [oldHash])
        }
        if watchedGroup?.lowercased() == groupHex.lowercased() {
            // On screen: read, as an arrival into the watched thread is (`markRead(uptoMessage:)`,
            // which only ever advances the mark).
            try ConversationRead.markRead(groupHex, uptoMessage: id, db)
            return .filed
        }
        // The queries below look at the counted incoming posts of this group (as `UnreadCount`
        // counts them), other than this one.
        let key = groupHex.lowercased()
        if readInOneToOne {
            let earlierUnread = try #sql("""
                SELECT EXISTS (SELECT 1 FROM messages m
                               LEFT JOIN conversationReads r ON r.key = \(bind: key)
                               WHERE m.groupHex = \(bind: groupHex) AND m.isOutgoing = 0 AND m.isGroupEvent = 0
                                 AND m.isTimerChange = 0 AND m.validated = 1 AND m.id <> \(id)
                                 AND m.timestamp < (SELECT timestamp FROM messages WHERE id = \(id))
                                 AND (r.readAt IS NULL OR m.timestamp > r.readAt))
                """, as: Bool.self).fetchOne(db) ?? false
            if !earlierUnread { try ConversationRead.markRead(groupHex, uptoMessage: id, db) }
        } else {
            let behindMark = try #sql("""
                SELECT EXISTS (SELECT 1 FROM conversationReads r WHERE r.key = \(bind: key)
                               AND r.readAt >= (SELECT timestamp FROM messages WHERE id = \(id)))
                """, as: Bool.self).fetchOne(db) ?? false
            if behindMark {
                let othersInBetween = try #sql("""
                    SELECT EXISTS (SELECT 1 FROM messages m JOIN conversationReads r ON r.key = \(bind: key)
                                   WHERE m.groupHex = \(bind: groupHex) AND m.isOutgoing = 0 AND m.isGroupEvent = 0
                                     AND m.isTimerChange = 0 AND m.validated = 1 AND m.id <> \(id)
                                     AND m.timestamp >= (SELECT timestamp FROM messages WHERE id = \(id))
                                     AND m.timestamp <= r.readAt)
                    """, as: Bool.self).fetchOne(db) ?? false
                if othersInBetween {
                    let markedAt = try ConversationRead.where { $0.key.eq(key) }.fetchOne(db)?.readAt ?? now
                    let retimed = max(now, markedAt.addingTimeInterval(0.001))
                    try Message.where { $0.id.eq(id) }.update { $0.timestamp = retimed }.execute(db)
                } else {
                    let justBefore = row.timestamp.addingTimeInterval(-0.001)
                    try #sql("UPDATE conversationReads SET readAt = \(justBefore) WHERE key = \(bind: key)").execute(db)
                }
            }
        }
        return .filed
    }

    /// Records that the stored verified `row`, a post for `groupHex`, waits for its group, then
    /// applies the bounds: expired rows go, then one row per bound exceeded (`evictOne`).
    static func wait(_ row: Message, groupHex: String, postHex: String, now: Date, _ db: GRDB.Database) throws {
        let id = row.id
        try PendingGroupPost.where { $0.messageId.eq(id) }.delete().execute(db)
        try PendingGroupPost.insert {
            PendingGroupPost(messageId: row.id, groupHex: groupHex, postHex: postHex, senderHex: row.peerHex,
                             receivedAt: row.timestamp)
        }.execute(db)
        try prune(now: now, db)
        let sender = row.peerHex
        while try PendingGroupPost.where({ $0.senderHex.eq(sender) }).fetchCount(db) > maxPerSender {
            try evictOne(.sender(sender), db)
        }
        while try PendingGroupPost.where({ $0.groupHex.eq(groupHex) }).fetchCount(db) > maxPerGroup {
            try evictOne(.group(groupHex), db)
        }
        while try PendingGroupPost.fetchCount(db) > maxTotal {
            try evictOne(.all, db)
        }
    }

    enum Scope { case sender(String), group(String), all }

    /// Evicts one waiting row within `scope`: a blocked sender's first, then one of the sender
    /// with the most rows in the scope, oldest first. Within one sender's own bound that is simply
    /// its oldest row. The message stays where it is, one-to-one.
    static func evictOne(_ scope: Scope, _ db: GRDB.Database) throws {
        let victim: UUID?
        switch scope {
        case let .sender(sender):
            victim = try #sql("""
                SELECT messageId FROM pendingGroupPosts WHERE senderHex = \(bind: sender)
                ORDER BY receivedAt, rowid LIMIT 1
                """, as: UUID.self).fetchOne(db)
        case let .group(group):
            victim = try #sql("""
                SELECT p.messageId FROM pendingGroupPosts p
                LEFT JOIN blockedPeers b ON b.peerHex = lower(p.senderHex)
                WHERE p.groupHex = \(bind: group)
                ORDER BY (b.peerHex IS NULL),
                         (SELECT COUNT(*) FROM pendingGroupPosts q WHERE q.groupHex = p.groupHex
                                                                   AND q.senderHex = p.senderHex) DESC,
                         p.receivedAt, p.rowid
                LIMIT 1
                """, as: UUID.self).fetchOne(db)
        case .all:
            victim = try #sql("""
                SELECT p.messageId FROM pendingGroupPosts p
                LEFT JOIN blockedPeers b ON b.peerHex = lower(p.senderHex)
                ORDER BY (b.peerHex IS NULL),
                         (SELECT COUNT(*) FROM pendingGroupPosts q WHERE q.senderHex = p.senderHex) DESC,
                         p.receivedAt, p.rowid
                LIMIT 1
                """, as: UUID.self).fetchOne(db)
        }
        guard let victim else { return }
        try PendingGroupPost.where { $0.messageId.eq(victim) }.delete().execute(db)
    }

    /// Whether this sender already has a post with this id waiting for `groupHex`: a second copy
    /// from the SAME sender is a duplicate. Keyed on the sender too, so a post id another sender
    /// claims first cannot shut the genuine copy out while both wait; at filing the first copy
    /// filed wins, as it always has.
    static func isWaiting(groupHex: String, postHex: String, senderHex: String, _ db: GRDB.Database) throws -> Bool {
        try PendingGroupPost.where {
            $0.groupHex.eq(groupHex) && $0.postHex.eq(postHex) && $0.senderHex.eq(senderHex)
        }.fetchCount(db) > 0
    }

    /// Drops rows older than `retention`.
    static func prune(now: Date, _ db: GRDB.Database) throws {
        let cutoff = now.addingTimeInterval(-retention)
        try #sql("DELETE FROM pendingGroupPosts WHERE receivedAt < \(cutoff)").execute(db)
    }

    /// Retries the waiting posts of `groupHex` (or every waiting post of `senderHex`), oldest
    /// first, under the rules as they stand now. A filed or redundant row stops waiting; a row
    /// whose group is closed stops waiting and stays one-to-one. Returns the filed message ids and
    /// the redundant rows (duplicates) for the caller to delete.
    static func fileWaiting(groupHex: String? = nil, senderHex: String? = nil, now: Date,
                            watchedGroup: String? = nil,
                            _ db: GRDB.Database) throws -> (filed: [UUID], redundant: [(id: UUID, hash: String)]) {
        try prune(now: now, db)
        let waiting: [PendingGroupPost]
        switch (groupHex, senderHex) {
        case let (group?, sender?):
            waiting = try PendingGroupPost.where { $0.groupHex.eq(group) && $0.senderHex.eq(sender) }
                .order(by: \.receivedAt).fetchAll(db)
        case let (group?, nil):
            waiting = try PendingGroupPost.where { $0.groupHex.eq(group) }.order(by: \.receivedAt).fetchAll(db)
        case let (nil, sender?):
            waiting = try PendingGroupPost.where { $0.senderHex.eq(sender) }.order(by: \.receivedAt).fetchAll(db)
        case (nil, nil):
            waiting = try PendingGroupPost.all.order(by: \.receivedAt).fetchAll(db)
        }
        var filed: [UUID] = []
        var redundant: [(id: UUID, hash: String)] = []
        for pending in waiting {
            let id = pending.messageId
            guard let message = try Message.where({ $0.id.eq(id) }).fetchOne(db),
                  message.groupHex == nil, message.validated else {
                try PendingGroupPost.where { $0.messageId.eq(id) }.delete().execute(db)
                continue
            }
            switch try file(message, groupHex: pending.groupHex, postHex: pending.postHex, now: now,
                            watchedGroup: watchedGroup, db) {
            case .filed:
                filed.append(id)
                try PendingGroupPost.where { $0.messageId.eq(id) }.delete().execute(db)
            case .duplicate:
                redundant.append((id, message.messageHash))
                try PendingGroupPost.where { $0.messageId.eq(id) }.delete().execute(db)
            case .notFiled(waits: false):
                try PendingGroupPost.where { $0.messageId.eq(id) }.delete().execute(db)
            case .notFiled(waits: true):
                break
            }
        }
        return (filed, redundant)
    }
}
