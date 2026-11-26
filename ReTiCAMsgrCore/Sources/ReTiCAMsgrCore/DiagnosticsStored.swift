import Foundation
import SQLiteData
import GRDB
import ReTiCA
import ReTiCATransport

/// Where `AppFeature.Action.diagnosticsExportRequested` hands the full diagnostics text: the task
/// of the share sheet or the Copy button, waiting for it. Called exactly once. Equal by `id` (an
/// action is `Equatable`; a closure is not).
public struct DiagnosticsExportReply: Equatable, Sendable {
    public let id: UUID
    let deliver: @Sendable (String) -> Void

    public init(id: UUID = UUID(), _ deliver: @escaping @Sendable (String) -> Void) {
        self.id = id
        self.deliver = deliver
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// What the Diagnostics screen reads from the database (stage 3 of human-scale state). In normal
/// mode `AppFeature.State` holds only the working set, so the Paths and Peers layers show the
/// state's count beside these stored ones, and list the first rows by key.
public struct DiagnosticsStored: Equatable, Sendable {
    public var learnedCount: Int
    public var knownCount: Int
    public var peerCount: Int
    /// Learned-peer rows with no learned-destination row.
    public var pathlessPeerCount: Int
    /// Learned-destination rows per `interfaceId`.
    public var pathsByInterface: [String: Int]
    /// The first `rowLimit` learned rows by key.
    public var paths: [DestinationStore.Record]
    /// The first `rowLimit` learned-peer rows by key, each with its learned part when one is stored.
    public var peers: [DestinationStore.Record]

    public init(learnedCount: Int = 0, knownCount: Int = 0, peerCount: Int = 0, pathlessPeerCount: Int = 0,
                pathsByInterface: [String: Int] = [:], paths: [DestinationStore.Record] = [],
                peers: [DestinationStore.Record] = []) {
        self.learnedCount = learnedCount
        self.knownCount = knownCount
        self.peerCount = peerCount
        self.pathlessPeerCount = pathlessPeerCount
        self.pathsByInterface = pathsByInterface
        self.paths = paths
        self.peers = peers
    }

    /// Rows per page of `exportText`.
    static let exportPageSize = 500

    public static func read(_ db: Database, rowLimit: Int) throws -> DiagnosticsStored {
        let limit = max(0, rowLimit)
        var stored = DiagnosticsStored()
        stored.learnedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM learnedDestinationRows") ?? 0
        stored.knownCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM knownDestinationRows") ?? 0
        stored.peerCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM learnedPeerRows") ?? 0
        stored.pathlessPeerCount = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM learnedPeerRows
            WHERE destinationHashHex NOT IN (SELECT destinationHashHex FROM learnedDestinationRows)
            """) ?? 0
        var byInterface: [String: Int] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT interfaceId, COUNT(*) AS count FROM learnedDestinationRows GROUP BY interfaceId
            """) {
            let name: String = row["interfaceId"]
            byInterface[name] = row["count"]
        }
        stored.pathsByInterface = byInterface

        let learnedRows = try LearnedDestinationRow.order(by: \.destinationHashHex).limit(limit).fetchAll(db)
        stored.paths = learnedRows.compactMap { row in
            row.toLearnedDestination().map { DestinationStore.Record(hash: $0.hash, learned: $0.destination) }
        }

        let peerRows = try LearnedPeerRow.order(by: \.destinationHashHex).limit(limit).fetchAll(db)
        let hexes = peerRows.map(\.destinationHashHex)
        var learnedByHash: [Data: LearnedDestination] = [:]
        for row in try LearnedDestinationRow.where({ $0.destinationHashHex.in(hexes) }).fetchAll(db) {
            if let (hash, destination) = row.toLearnedDestination() { learnedByHash[hash] = destination }
        }
        stored.peers = peerRows.compactMap { row in
            guard let hash = Data(hexString: row.destinationHashHex) else { return nil }
            let peer = DestinationStore.Peer(displayName: row.displayName, stampCost: row.stampCost,
                                             supportsCompression: row.supportsCompression,
                                             learnedAt: row.learnedAt)
            return DestinationStore.Record(hash: hash, learned: learnedByHash[hash], peer: peer)
        }
        return stored
    }

    /// Every stored row of the three tables as text, read `exportPageSize` at a time by key, so no
    /// read holds the database for long and no page is held with the next. Meant to run off the
    /// main thread. Full identifiers, as the snapshot's text carries them.
    public static func exportText(_ database: any DatabaseReader) async throws -> String {
        var out = ""
        let stamp = DiagnosticsSnapshot.timestamp

        out += "\nSTORED PATHS\n"
        var after = ""
        while true {
            let after0 = after
            let page = try await database.read { db in
                try LearnedDestinationRow.where { $0.destinationHashHex > after0 }
                    .order(by: \.destinationHashHex).limit(exportPageSize).fetchAll(db)
            }
            for row in page {
                let next = row.nextHopHex ?? "direct"
                out += "  \(row.destinationHashHex) hops=\(row.hops) next=\(next) if=\(DiagnosticsSnapshot.escaped(row.interfaceId)) "
                    + "learned=\(stamp.string(from: row.learnedAt))\n"
            }
            guard let last = page.last, page.count == exportPageSize else { break }
            after = last.destinationHashHex
        }

        out += "\nSTORED KNOWN DESTINATIONS\n"
        after = ""
        while true {
            let after0 = after
            let page = try await database.read { db in
                try KnownDestinationRow.where { $0.destinationHashHex > after0 }
                    .order(by: \.destinationHashHex).limit(exportPageSize).fetchAll(db)
            }
            for row in page {
                out += "  \(row.destinationHashHex) heard=\(stamp.string(from: row.lastHeard))\n"
            }
            guard let last = page.last, page.count == exportPageSize else { break }
            after = last.destinationHashHex
        }

        out += "\nSTORED PEERS\n"
        after = ""
        while true {
            let after0 = after
            let page = try await database.read { db -> (peers: [LearnedPeerRow], withPath: Set<String>) in
                let peers = try LearnedPeerRow.where { $0.destinationHashHex > after0 }
                    .order(by: \.destinationHashHex).limit(exportPageSize).fetchAll(db)
                let hexes = peers.map(\.destinationHashHex)
                let withPath = try LearnedDestinationRow.where { $0.destinationHashHex.in(hexes) }.fetchAll(db)
                return (peers, Set(withPath.map(\.destinationHashHex)))
            }
            for row in page.peers {
                let cost = row.stampCost.map(DiagnosticsSnapshot.formatStampCost) ?? "-"
                let name = DiagnosticsSnapshot.escaped(row.displayName ?? "(unnamed)")
                out += "  \(row.destinationHashHex) \(name) heard=\(stamp.string(from: row.learnedAt)) "
                    + "cost=\(cost) path=\(page.withPath.contains(row.destinationHashHex) ? "yes" : "NO")\n"
            }
            guard let last = page.peers.last, page.peers.count == exportPageSize else { break }
            after = last.destinationHashHex
        }
        return out
    }
}
