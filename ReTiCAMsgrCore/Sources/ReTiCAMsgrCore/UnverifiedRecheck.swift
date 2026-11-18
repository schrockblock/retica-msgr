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
/// are left alone.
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
    static func storeBytes(_ bytes: Data, messageId: UUID, _ db: GRDB.Database) throws {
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
    /// The fetch, the promotions and the forged-row collection share one write transaction (final
    /// review F4), so a row cannot change between being read and being promoted. File removal
    /// follows, for exactly the forged ids that transaction collected.
    ///
    /// Group fields (spec 2026-10-09 §3 "Receiving"): the arrival path ignores the group field of
    /// an unverified message, so the row sits in the sender's one-to-one chat. Its bytes still
    /// carry the field, and once they verify, `applyGroupFields` runs the rules the verified path
    /// would have run, in the same transaction as the promotion. Only verified rows are ever
    /// decoded for it; a forged row is removed with its field unread. `names` resolves an
    /// address to the name a group line shows (nil: the short-hex fallback).
    public static func run(_ database: any DatabaseWriter, attachmentStore: AttachmentStore,
                           sourceHex: String, identity: Identity,
                           deliveryHash: Data?,
                           names: @escaping @Sendable (String) -> String? = { _ in nil })
        async throws -> (verified: Int, removed: [UUID], groups: GroupChanges) {
        guard let deliveryHash else { return (0, [], GroupChanges()) }
        let me = deliveryHash.hexString
        let (verified, discarded, groups) = try await database.write {
            db -> (Int, [(id: UUID, hash: String)], GroupChanges) in
            // Arrival order (`rowid` breaks a tie in the arrival time), so queued group control
            // messages replay in the order the verified path would have seen them.
            let order = try String.fetchAll(db, sql: """
                SELECT id FROM messages WHERE peerHex = ? AND validated = 0 ORDER BY timestamp, rowid
                """, arguments: [sourceHex]).compactMap(UUID.init(uuidString:))
            let byId = Dictionary(uniqueKeysWithValues: try Message.where { $0.peerHex.eq(sourceHex) && !$0.validated }
                .fetchAll(db).map { ($0.id, $0) })
            let rows = order.compactMap { byId[$0] }
            guard !rows.isEmpty else { return (0, [], GroupChanges()) }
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
                                                            names: names, db)
            }
            return (verifiedRows.count, forged + superseded, groups)
        }
        var removed: [UUID] = []
        if !discarded.isEmpty {
            if discarded.count > groups.supersededCount {
                log.notice("recheck: removing \(discarded.count - groups.supersededCount, privacy: .public) forged message(s) claiming \(String(sourceHex.prefix(8)), privacy: .public)")
            }
            removed = try await MessagePurge.removeMessages(database, attachmentStore: attachmentStore,
                                                            ids: discarded.map(\.id), hashes: discarded.map(\.hash))
        }
        return (verified, removed, groups)
    }

    /// What applying the group fields of newly verified rows changed, for the reducer.
    public struct GroupChanges: Equatable, Sendable {
        /// Every group whose rows, roster or state the re-check changed (the reducer reloads the
        /// open thread whatever it is).
        public var changed: Set<String> = []
        /// Groups a verified roster or leave changed (a subset of `changed`): the sender
        /// directory re-reads their members, as on `receiveGroupControl`'s `.applied`.
        public var rostersChanged: Set<String> = []
        /// Groups I created whose roster a verified leave changed: the reducer fans the new roster
        /// out (amendment A7), as `receiveGroupControl` does for `creatorResends`.
        public var creatorResends: Set<String> = []
        /// Verified rows removed because the verified path would never have stored them: an applied
        /// or stale control message, a duplicate post id.
        public var supersededCount = 0

        public init() {}
    }

    /// The verified path's group rules for rows verified late, inside the re-check's write.
    ///
    /// `verified` is in arrival order. Each row runs as it would have on arrival, against the
    /// group state as it is now: a roster or leave through `GroupControlApply` (an applied or
    /// stale one replaces its plain row; an invalid one stays the plain message it is), a post
    /// into its group when the sender is a current member of a known open group (a post id
    /// already there means the row goes). A post that does not file on the first pass is tried
    /// once more after every control message has run: copies fetched from a propagation node
    /// come in any order, and a post that arrived before the invitation admitting its sender
    /// belongs in that group too. Returns the changes and the rows to remove.
    static func applyGroupFields(_ verified: [(row: Message, message: LXMessage)], senderHex: String, me: String,
                                 names: (String) -> String?,
                                 _ db: GRDB.Database) throws -> (GroupChanges, [(id: UUID, hash: String)]) {
        var changes = GroupChanges()
        var superseded: [(id: UUID, hash: String)] = []
        var unfiled: [(row: Message, groupHex: String, postHex: String)] = []
        let senderName = names(senderHex) ?? GroupEventText.fallbackName(senderHex)

        /// Files a post; false when the sender is not a current member of a known open group.
        func file(_ row: Message, groupHex: String, postHex: String) throws -> Bool {
            guard let group = try ChatGroup.fetch(groupHex, db), group.isOpen,
                  try GroupMember.contains(groupHex, senderHex, db) else { return false }
            let duplicate = try Message.where { $0.groupHex.eq(groupHex) && $0.groupPostId.eq(postHex) }.fetchOne(db)
            if duplicate != nil {
                superseded.append((row.id, row.messageHash))
            } else {
                // As the arrival path stores a group post: keyed on its post id (amendment A2),
                // never with a timer (amendment A9).
                let id = row.id
                let group: String? = groupHex
                let post: String? = postHex
                let noTimer: Int? = nil
                let noExpiry: Date? = nil
                try Message.where { $0.id.eq(id) }
                    .update {
                        $0.groupHex = group
                        $0.groupPostId = post
                        $0.messageHash = postHex
                        $0.expirySeconds = noTimer
                        $0.expiresAt = noExpiry
                        $0.isTimerChange = false
                    }
                    .execute(db)
            }
            changes.changed.insert(groupHex)
            return true
        }

        for (row, message) in verified {
            let outcome: GroupControlApply.Outcome
            switch GroupWire.decode(message.fields) {
            case let .post(gid, pid)?:
                if try !file(row, groupHex: gid.hexString, postHex: pid.hexString) {
                    unfiled.append((row, gid.hexString, pid.hexString))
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
                outcome = try GroupControlApply.applyLeave(
                    groupHex: gid.hexString, from: senderHex, names: .init(me: me, sender: senderName, byHex: [:]),
                    validated: true, now: row.timestamp, db)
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
                changes.changed.insert(groupHex)
                changes.rostersChanged.insert(groupHex)
                if creatorResends { changes.creatorResends.insert(groupHex) }
            }
        }
        for post in unfiled {
            _ = try file(post.row, groupHex: post.groupHex, postHex: post.postHex)
        }
        changes.supersededCount = superseded.count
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
}
