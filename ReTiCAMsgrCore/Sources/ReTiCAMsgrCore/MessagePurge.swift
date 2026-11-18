import Foundation
import GRDB
import OSLog
import SQLiteData

/// Deletes every message whose `expiresAt` has passed (spec 2026-10-05 §3 "Purge", amendment A2).
/// The app's first message deletion, so it owns every on-disk consequence: the export copies and
/// the attachment file go first (a row that outlives its file shows "unavailable"; a file that
/// outlives its row is the leak this feature exists to prevent), then the reaction rows (no
/// foreign key on that table) and the message row, whose attachment row cascades. Seen hashes are
/// kept so a late propagation copy is not re-stored.
public enum MessagePurge {
    public struct Result: Equatable, Sendable {
        /// Rows deleted in this run.
        public var purged: Int
        /// The earliest `expiresAt` still in the table, for the reducer's sleeper. nil = nothing armed.
        public var nextDue: Date?
        /// The attachment rows that went with the messages, for the app's image cache (A17).
        public var purgedAttachmentIds: [UUID]

        public init(purged: Int, nextDue: Date?, purgedAttachmentIds: [UUID] = []) {
            self.purged = purged
            self.nextDue = nextDue
            self.purgedAttachmentIds = purgedAttachmentIds
        }
    }

    static let log = Logger(subsystem: "com.reticamsgr", category: "expiry")

    /// Only `id` and `messageHash` of the due rows are read, and the next deadline is a `MIN` over
    /// the indexed column (amendment A15), so a long disappearing conversation does not pull every
    /// stamped body into memory on each trigger.
    public static func run(_ database: any DatabaseWriter, attachmentStore: AttachmentStore,
                           now: Date) async throws -> Result {
        let due = try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT id, messageHash FROM messages WHERE expiresAt IS NOT NULL AND expiresAt <= ?",
                             arguments: [now])
                .compactMap { row -> (id: UUID, hash: String)? in
                    guard let id = UUID(uuidString: row["id"]) else { return nil }
                    return (id, row["messageHash"])
                }
        }
        guard !due.isEmpty else {
            return Result(purged: 0, nextDue: try await nextDeadline(database, after: now))
        }
        let attachmentIds = try await removeMessages(database, attachmentStore: attachmentStore,
                                                     ids: due.map(\.id), hashes: due.map(\.hash))
        return Result(purged: due.count, nextDue: try await nextDeadline(database, after: now),
                      purgedAttachmentIds: attachmentIds)
    }

    /// The on-disk and reaction consequences of deleting message rows, shared by the purge and by
    /// "delete conversation": the export copies and the attachment file go first, then the
    /// reactions and the rows (the attachment rows cascade). Returns the attachment ids, for the
    /// image cache. Seen hashes are never touched.
    static func removeMessages(_ database: any DatabaseWriter, attachmentStore: AttachmentStore,
                               ids: [UUID], hashes: [String]) async throws -> [UUID] {
        let attachments = try await database.read { db in
            try Attachment.where { $0.messageId.in(ids) }.fetchAll(db)
        }
        deleteFiles(of: attachments, attachmentStore: attachmentStore)
        _ = try await database.write { try deleteRows(ids: ids, hashes: hashes, $0) }
        return attachments.map(\.id)
    }

    /// The row half of `removeMessages`, for a caller that must delete rows inside its own write
    /// (the re-check: a row it replaces must not outlive the transaction that replaced it). Deletes
    /// the reactions and the rows (the attachment rows cascade) and returns the attachment rows, whose
    /// files the caller removes with `deleteFiles` once the write has committed. In that order a
    /// crash in between leaves files without rows (a leak a later purge cannot see), never a row
    /// that should be gone.
    static func deleteRows(ids: [UUID], hashes: [String], _ db: GRDB.Database) throws -> [Attachment] {
        guard !ids.isEmpty else { return [] }
        let hashes = hashes.filter { !$0.isEmpty }
        let attachments = try Attachment.where { $0.messageId.in(ids) }.fetchAll(db)
        if !hashes.isEmpty {
            try Reaction.where { $0.messageHash.in(hashes) }.delete().execute(db)
        }
        try Message.where { $0.id.in(ids) }.delete().execute(db)
        return attachments
    }

    /// The export copies and files of `attachments` (the file half of `removeMessages`).
    static func deleteFiles(of attachments: [Attachment], attachmentStore: AttachmentStore) {
        for attachment in attachments {
            attachmentStore.deleteExports(for: attachment)
            guard attachment.hasBytes else { continue }
            do {
                try attachmentStore.delete(attachment.path)
            } catch {
                // The path embeds the message hash, so it stays out of the public log.
                log.error("purge: could not delete \(attachment.path, privacy: .private): \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// The earliest `expiresAt` still ahead of `now`. Anything at or before `now` was just deleted
    /// (or will be on the next run), so it never becomes a zero-delay deadline.
    static func nextDeadline(_ database: any DatabaseWriter, after now: Date) async throws -> Date? {
        try await database.read { db in
            try Date.fetchOne(db, sql: "SELECT MIN(expiresAt) FROM messages WHERE expiresAt IS NOT NULL AND expiresAt > ?",
                              arguments: [now])
        }
    }
}
