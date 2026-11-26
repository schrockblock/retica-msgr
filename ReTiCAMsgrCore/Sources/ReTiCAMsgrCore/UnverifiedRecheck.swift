import Foundation
import GRDB
import OSLog
import ReTiCA
import SQLiteData

/// The later signature check for incoming rows stored unverified (spec 2026-10-28 "It turns
/// verified automatically"). A message whose sender's identity was unknown on arrival is stored
/// with `validated = false`, and its packed bytes go to `unverifiedPackets`; once that identity is
/// learned (an announce or a path response), each such row is checked against it:
/// - a good signature makes the row validated and drops the bytes;
/// - a bad one, bytes addressed to someone else, or bytes that no longer unpack mean a forgery,
///   so the row goes with its
///   attachment and reactions.
///
/// A verified row's group field (post, roster, leave) is applied then, by the verified path's rules
/// (`applyGroupFields`). The other withheld fields (name, photo, expiry, reactions) are not applied
/// after the fact. Rows with no stored bytes (oversized, over the row cap, or stored before `addUnverifiedPacked`)
/// are left alone, and so is every row of a blocked sender.
public enum UnverifiedRecheck {
    /// The largest packed message whose bytes are kept for the re-check (spec settled detail 3).
    public static let maxStoredBytes = 262_144
    /// At most this many unverified messages keep their bytes, in total (final review F1): spam
    /// from unknown senders cannot grow the side table without bound. A message past the cap is
    /// stored without bytes, so it keeps its marker and is never re-checked.
    public static let maxStoredMessages = 100

    static let log = Logger(subsystem: "com.reticamsgr", category: "inbound")

    /// Keeps `bytes` for the re-check, unless `maxStoredMessages` rows already hold bytes. Runs in
    /// the transaction that inserts the message row.
    ///
    /// At the cap, the bytes of a BLOCKED sender's row make room first (oldest first): the re-check
    /// skips a blocked sender, so their bytes would otherwise hold a slot for ever that a genuine
    /// never-heard sender needs. Blocking still deletes nothing the person sees: the row stays,
    /// unverified. What is lost is the later check: if that sender is unblocked, the row can no
    /// longer be verified, so it stays unverified and its group field never applies.
    static func storeBytes(_ bytes: Data, messageId: UUID, _ db: GRDB.Database) throws {
        if try UnverifiedPacket.fetchCount(db) >= maxStoredMessages {
            try #sql("""
                DELETE FROM unverifiedPackets WHERE messageId IN (
                    SELECT u.messageId FROM unverifiedPackets u
                    JOIN messages m ON m.id = u.messageId
                    JOIN blockedPeers b ON b.peerHex = lower(m.peerHex)
                    ORDER BY m.timestamp, m.rowid LIMIT 1)
                """).execute(db)
        }
        guard try UnverifiedPacket.fetchCount(db) < maxStoredMessages else {
            log.notice("unverified bytes cap reached: storing a message without bytes")
            return
        }
        try UnverifiedPacket.insert { UnverifiedPacket(messageId: messageId, bytes: bytes) }.execute(db)
    }

    /// `deliveryHash` is our own lxmf.delivery hash. A genuinely signed message addressed to someone
    /// else is not ours to accept (security review Finding 2), so it is removed like a forgery; this
    /// does not rely on the router having dropped it first. nil (not registered yet) leaves every
    /// row alone for a later pass.
    ///
    /// The fetch, the promotions, the group effects and the deletion of forged and replaced rows
    /// share one write transaction (final review F4), so a row cannot change between being read
    /// and being promoted, and a row the group rules replace never outlives that write. Attachment
    /// files of the deleted rows go after it commits.
    ///
    /// Blocked senders (spec 2026-10-15 §2): a sender blocked after their unverified messages
    /// arrived is not re-checked at all. Blocking deletes nothing, so their rows stay as they are,
    /// unverified, with their bytes; unblocking re-runs this check (`unblockPeer`).
    ///
    /// Group fields (spec 2026-10-09 §3 "Receiving"): the arrival path ignores the group field of
    /// an unverified message, so the row sits in the sender's one-to-one chat. Its bytes still
    /// carry the field, and once they verify, `applyGroupFields` runs the rules the verified path
    /// would have run, in the same transaction as the promotion. Only verified rows are ever
    /// decoded for it; a forged row is removed with its field unread. `names` resolves an
    /// address to the name a group line shows (nil: the short-hex fallback).
    public static func run(_ database: any DatabaseWriter, attachmentStore: AttachmentStore,
                           sourceHex: String, identity: Identity,
                           deliveryHash: Data?, now: Date = Date(), watchedGroup: String? = nil,
                           names: @escaping @Sendable (String) -> String? = { _ in nil })
        async throws -> (verified: Int, removed: [UUID], groups: GroupChanges) {
        guard let deliveryHash else { return (0, [], GroupChanges()) }
        let me = deliveryHash.hexString
        let (verified, deletedAttachments, forgedCount, groups) = try await database.write {
            db -> (Int, [Attachment], Int, GroupChanges) in
            guard try BlockedPeer.fetch(peerHex: sourceHex.lowercased(), db) == nil else {
                return (0, [], 0, GroupChanges())
            }
            // Arrival order (`rowid` breaks a tie in the arrival time), so queued group control
            // messages replay in the order the verified path would have seen them.
            let order = try String.fetchAll(db, sql: """
                SELECT id FROM messages WHERE peerHex = ? AND validated = 0 ORDER BY timestamp, rowid
                """, arguments: [sourceHex]).compactMap(UUID.init(uuidString:))
            let byId = Dictionary(uniqueKeysWithValues: try Message.where { $0.peerHex.eq(sourceHex) && !$0.validated }
                .fetchAll(db).map { ($0.id, $0) })
            let rows = order.compactMap { byId[$0] }
            guard !rows.isEmpty else { return (0, [], 0, GroupChanges()) }
            let ids = rows.map(\.id)
            let packets = try UnverifiedPacket.where { $0.messageId.in(ids) }.fetchAll(db)
            let bytesById = Dictionary(uniqueKeysWithValues: packets.map { ($0.messageId, $0.bytes) })
            var verifiedRows: [(row: Message, message: LXMessage)] = []
            var forged: [(id: UUID, hash: String)] = []
            for row in rows {
                guard let bytes = bytesById[row.id] else { continue }
                // The bytes must also claim this sender: `peerHex` is the stored `sourceHash`, so a
                // mismatch means the row and its bytes disagree, and it is treated as forged. They
                // must be addressed to us, too.
                if let message = LXMessage.unpack(bytes), message.sourceHash.hexString == sourceHex,
                   message.destinationHash == deliveryHash,
                   message.validateSignature(source: identity) {
                    verifiedRows.append((row, message))
                } else {
                    forged.append((row.id, row.messageHash))
                }
            }
            var groups = GroupChanges()
            var superseded: [(id: UUID, hash: String)] = []
            if !verifiedRows.isEmpty {
                let promoted = verifiedRows.map(\.row.id)
                try Message.where { $0.id.in(promoted) }
                    .update { $0.validated = true }
                    .execute(db)
                try UnverifiedPacket.where { $0.messageId.in(promoted) }.delete().execute(db)
                (groups, superseded) = try applyGroupFields(verifiedRows, senderHex: sourceHex, me: me,
                                                            now: now, watchedGroup: watchedGroup,
                                                            names: names, db)
            }
            let discarded = forged + superseded
            let attachments = try MessagePurge.deleteRows(ids: discarded.map(\.id), hashes: discarded.map(\.hash), db)
            return (verifiedRows.count, attachments, forged.count, groups)
        }
        if forgedCount > 0 {
            log.notice("recheck: removed \(forgedCount, privacy: .public) forged message(s) claiming \(String(sourceHex.prefix(8)), privacy: .public)")
        }
        MessagePurge.deleteFiles(of: deletedAttachments, attachmentStore: attachmentStore)
        return (verified, deletedAttachments.map(\.id), groups)
    }

    /// What applying the group fields of newly verified rows changed, for the reducer.
    public struct GroupChanges: Equatable, Sendable {
        /// Groups a verified roster or leave changed: the sender directory re-reads their members,
        /// as on `receiveGroupControl`'s `.applied`.
        public var rostersChanged: Set<String> = []
        /// Groups I created whose roster a verified leave changed: the reducer fans the new roster
        /// out (amendment A7), as `receiveGroupControl` does for `creatorResends`.
        public var creatorResends: Set<String> = []

        public init() {}
    }

    /// The verified path's group rules for rows verified late, inside the re-check's write.
    ///
    /// `verified` is in arrival order. Each row runs as it would have on arrival, against the
    /// group state as it is now:
    /// - a post goes into its group if the sender is a current member of a known open group (a
    ///   post id already there means the row goes). Otherwise, while the group is unknown or does
    ///   not list the sender, it waits (`GroupPostFiling.wait`) for a roster that admits it.
    /// - a roster or leave runs through `GroupControlApply`; an applied or stale one replaces its
    ///   plain row, an invalid one stays the plain message it is. Each group whose roster applied
    ///   then files the posts waiting for it, from any sender (`GroupPostFiling.fileWaiting`),
    ///   once, after the whole replay, against the final roster.
    /// - a leave verified late is dropped when this device applied a later roster change to the
    ///   group after the leave arrived and I am not its creator: replayed in arrival order, that
    ///   later roster would have replaced the member list anyway (the leave first, then a roster
    ///   that lists the member again: a re-add). As creator the leave still applies, and the
    ///   bumped roster it fans out (A7) settles everyone.
    /// Returns the changes and the rows to remove.
    static func applyGroupFields(_ verified: [(row: Message, message: LXMessage)], senderHex: String, me: String,
                                 now: Date, watchedGroup: String? = nil, names: (String) -> String?,
                                 _ db: GRDB.Database) throws -> (GroupChanges, [(id: UUID, hash: String)]) {
        var changes = GroupChanges()
        var superseded: [(id: UUID, hash: String)] = []
        var rosterApplied: Set<String> = []
        let senderName = names(senderHex) ?? GroupEventText.fallbackName(senderHex)

        for (stale, message) in verified {
            // The row as it is now (validated by the promotion above).
            let id = stale.id
            guard let row = try Message.where({ $0.id.eq(id) }).fetchOne(db) else { continue }
            let outcome: GroupControlApply.Outcome
            switch GroupWire.decode(message.fields) {
            case let .post(gid, pid)?:
                let groupHex = gid.hexString, postHex = pid.hexString
                switch try GroupPostFiling.file(row, groupHex: groupHex, postHex: postHex, now: now,
                                                watchedGroup: watchedGroup, db) {
                case .filed:
                    break
                case .duplicate:
                    superseded.append((row.id, row.messageHash))
                case .notFiled(waits: true):
                    if try GroupPostFiling.isWaiting(groupHex: groupHex, postHex: postHex, senderHex: senderHex, db) {
                        superseded.append((row.id, row.messageHash))
                    } else {
                        try GroupPostFiling.wait(row, groupHex: groupHex, postHex: postHex, now: now, db)
                    }
                case .notFiled(waits: false):
                    break
                }
                continue
            case let .roster(gid, name, members, revision)?:
                var byHex: [String: String] = [:]
                for member in members.map(\.hexString) {
                    if let name = names(member) { byHex[member] = name }
                }
                outcome = try GroupControlApply.applyRoster(
                    groupHex: gid.hexString, name: name, members: members.map(\.hexString), revision: revision,
                    from: senderHex, names: .init(me: me, sender: senderName, byHex: byHex),
                    validated: true, now: row.timestamp, db)
            case let .leave(gid)?:
                if let group = try ChatGroup.fetch(gid.hexString, db), group.creatorHex != me,
                   group.updatedAt > row.timestamp {
                    outcome = .dropped
                } else {
                    outcome = try GroupControlApply.applyLeave(
                        groupHex: gid.hexString, from: senderHex, names: .init(me: me, sender: senderName, byHex: [:]),
                        validated: true, now: row.timestamp, db)
                }
            case .marker?, nil:
                continue
            }
            switch outcome {
            case .plainMessage:
                break
            case .dropped:
                superseded.append((row.id, row.messageHash))
            case let .applied(groupHex, creatorResends):
                superseded.append((row.id, row.messageHash))
                changes.rostersChanged.insert(groupHex)
                if creatorResends { changes.creatorResends.insert(groupHex) }
                if case .roster? = GroupWire.decode(message.fields) { rosterApplied.insert(groupHex) }
            }
        }
        // Once per group, after the whole replay: a waiting post is filed against the roster as it
        // ends, never an intermediate one (rev 1 listing Bob, then rev 2 removing him, must not
        // file a post Bob sent after his removal).
        for groupHex in rosterApplied.sorted() {
            let waited = try GroupPostFiling.fileWaiting(groupHex: groupHex, now: now,
                                                         watchedGroup: watchedGroup, db)
            superseded += waited.redundant
        }
        return (changes, superseded)
    }

    /// Every sender with stored bytes waiting for a check, for the launch pass.
    static func pendingPeers(_ database: any DatabaseWriter) async throws -> [String] {
        try await database.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT m.peerHex FROM unverifiedPackets u
                JOIN messages m ON m.id = u.messageId
                WHERE m.validated = 0
                """)
        }
    }

    /// The senders among `senders` with stored bytes waiting for a check: one read that names only
    /// them, for a re-check of a few peers (a path, a load), so its cost does not grow with every
    /// other unverified sender.
    static func pendingPeers(_ database: any DatabaseReader, among senders: [String]) async throws -> [String] {
        guard !senders.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: senders.count).joined(separator: ",")
        return try await database.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT m.peerHex FROM unverifiedPackets u
                JOIN messages m ON m.id = u.messageId
                WHERE m.validated = 0 AND m.peerHex IN (\(placeholders))
                """, arguments: StatementArguments(senders))
        }
    }
}
