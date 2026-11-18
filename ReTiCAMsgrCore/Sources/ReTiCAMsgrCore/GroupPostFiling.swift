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
    /// past this the oldest waiting row goes (its message stays one-to-one).
    public static let maxPerGroup = 50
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
    /// not there yet. Filing does what the arrival path does for a group post (keyed on its post
    /// id, amendment A2; no timer, A9), and carries what the person did with it while it sat in the
    /// one-to-one chat: if it had been read there it stays read, unless that would mark earlier
    /// unread posts of the group read too; reactions keyed on its old hash move to the post id.
    static func file(_ row: Message, groupHex: String, postHex: String, _ db: GRDB.Database) throws -> Outcome {
        let senderHex = row.peerHex
        if try BlockedPeer.fetch(peerHex: senderHex.lowercased(), db) != nil { return .notFiled(waits: true) }
        guard let group = try ChatGroup.fetch(groupHex, db) else { return .notFiled(waits: true) }
        guard group.isOpen else { return .notFiled(waits: false) }
        guard try GroupMember.contains(groupHex, senderHex, db) else { return .notFiled(waits: true) }
        let duplicate = try Message.where { $0.groupHex.eq(groupHex) && $0.groupPostId.eq(postHex) }.fetchOne(db)
        if duplicate != nil { return .duplicate }

        let readInOneToOne = try ConversationRead.where { $0.key.eq(senderHex.lowercased()) }.fetchOne(db)
            .map { $0.readAt >= row.timestamp } ?? false
        let oldHash = row.messageHash
        let id = row.id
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
        if readInOneToOne {
            let groupRead = try ConversationRead.where { $0.key.eq(groupHex.lowercased()) }.fetchOne(db)?.readAt
            // The group's read mark is one time: moving it to this post would also mark read any
            // earlier post still unread there, so then the moved post is left unread instead.
            let earlierUnread = try Message.where {
                $0.groupHex.eq(groupHex) && !$0.isOutgoing && !$0.isGroupEvent && !$0.isTimerChange && $0.validated
            }
                .fetchAll(db)
                .contains { other in
                    other.id != id && other.timestamp < row.timestamp
                        && (groupRead.map { other.timestamp > $0 } ?? true)
                }
            if !earlierUnread { try ConversationRead.markRead(groupHex, uptoMessage: id, db) }
        }
        return .filed
    }

    /// Records that the stored verified `row`, a post for `groupHex`, waits for its group, then
    /// applies the bounds: expired rows go, then the oldest past `maxPerGroup` for this group and
    /// past `maxTotal` overall.
    static func wait(_ row: Message, groupHex: String, postHex: String, now: Date, _ db: GRDB.Database) throws {
        try PendingGroupPost.where { $0.messageId.eq(row.id) }.delete().execute(db)
        try PendingGroupPost.insert {
            PendingGroupPost(messageId: row.id, groupHex: groupHex, postHex: postHex, senderHex: row.peerHex,
                             receivedAt: row.timestamp)
        }.execute(db)
        try prune(now: now, db)
        let inGroup = try PendingGroupPost.where { $0.groupHex.eq(groupHex) }.fetchAll(db)
            .sorted { $0.receivedAt < $1.receivedAt }
        if inGroup.count > maxPerGroup {
            let evicted = inGroup.prefix(inGroup.count - maxPerGroup).map(\.messageId)
            try PendingGroupPost.where { $0.messageId.in(evicted) }.delete().execute(db)
        }
        let all = try PendingGroupPost.all.fetchAll(db).sorted { $0.receivedAt < $1.receivedAt }
        if all.count > maxTotal {
            let evicted = all.prefix(all.count - maxTotal).map(\.messageId)
            try PendingGroupPost.where { $0.messageId.in(evicted) }.delete().execute(db)
        }
    }

    /// Whether a post with this id already waits for `groupHex`: a second copy is a duplicate.
    static func isWaiting(groupHex: String, postHex: String, _ db: GRDB.Database) throws -> Bool {
        try PendingGroupPost.where { $0.groupHex.eq(groupHex) && $0.postHex.eq(postHex) }.fetchCount(db) > 0
    }

    /// Drops rows older than `retention`.
    static func prune(now: Date, _ db: GRDB.Database) throws {
        let cutoff = now.addingTimeInterval(-retention)
        let expired = try PendingGroupPost.all.fetchAll(db).filter { $0.receivedAt < cutoff }.map(\.messageId)
        if !expired.isEmpty {
            try PendingGroupPost.where { $0.messageId.in(expired) }.delete().execute(db)
        }
    }

    /// Retries the waiting posts of `groupHex` (or every waiting post of `senderHex`), oldest
    /// first, under the rules as they stand now. A filed or redundant row stops waiting; a row
    /// whose group is closed stops waiting and stays one-to-one. Returns the filed message ids and
    /// the redundant rows (duplicates) for the caller to delete.
    static func fileWaiting(groupHex: String? = nil, senderHex: String? = nil, now: Date,
                            _ db: GRDB.Database) throws -> (filed: [UUID], redundant: [(id: UUID, hash: String)]) {
        try prune(now: now, db)
        let waiting = try PendingGroupPost.all.fetchAll(db)
            .filter { row in groupHex.map { row.groupHex == $0 } ?? true }
            .filter { row in senderHex.map { row.senderHex == $0 } ?? true }
            .sorted { $0.receivedAt < $1.receivedAt }
        var filed: [UUID] = []
        var redundant: [(id: UUID, hash: String)] = []
        for pending in waiting {
            let id = pending.messageId
            guard let message = try Message.where { $0.id.eq(id) }.fetchOne(db),
                  message.groupHex == nil, message.validated else {
                try PendingGroupPost.where { $0.messageId.eq(id) }.delete().execute(db)
                continue
            }
            switch try file(message, groupHex: pending.groupHex, postHex: pending.postHex, db) {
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
