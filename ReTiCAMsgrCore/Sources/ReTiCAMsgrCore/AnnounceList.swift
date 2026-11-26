import Foundation

/// The Announces sheet's rows: everyone in the learned-peer table who is not blocked, in the order
/// the sheet froze when it opened, narrowed by the search text and cut to a row limit.
///
/// The table is network-sized (one install held 18,872 peers). Since stage 3 of human-scale state
/// a stranger's announce lives only in the database, so the list is built from a read of
/// `learnedPeerRows` (`Source`), off the main thread, by `AnnounceListClient`. One `init` is one pass
/// over the rows, and a row is built only for a row shown.
public struct AnnounceList: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        /// The destination hash: a row keeps its identity when the peer announces again.
        public let id: Data
        /// Lowercase hex of `id`, the address a chat is started with.
        public let hex: String
        /// The linked contact's name, when the peer is linked and the name is not empty.
        public let contactName: String?
        /// The display name the peer announces.
        public let announcedName: String?
        public let learnedAt: Date
    }

    /// One stored learned-peer row: what the list needs of it.
    public struct Stored: Equatable, Sendable {
        /// The peer's delivery address, lowercase hex as the store writes it.
        public var hex: String
        /// The display name the peer announces.
        public var announcedName: String?
        /// When the peer was last heard.
        public var learnedAt: Date

        public init(hex: String, announcedName: String?, learnedAt: Date) {
            self.hex = hex
            self.announcedName = announcedName
            self.learnedAt = learnedAt
        }
    }

    /// What a list is built from: the stored peers, the contact names by address, and the block
    /// list (addresses).
    public struct Source: Equatable, Sendable {
        public var rows: [Stored]
        /// Linked contacts' names by address. An empty name names nobody.
        public var contactNames: [String: String]
        public var blocked: Set<String>

        public init(rows: [Stored] = [], contactNames: [String: String] = [:], blocked: Set<String> = []) {
            self.rows = rows
            self.contactNames = contactNames
            self.blocked = blocked
        }

        /// The rows keyed by hash. A row whose address is not hex is skipped; of two rows for one
        /// address the later wins.
        func peers() -> [Data: Stored] {
            var peers: [Data: Stored] = [:]
            peers.reserveCapacity(rows.count)
            for row in rows {
                if let hash = Data(hexString: row.hex) { peers[hash] = row }
            }
            return peers
        }

        /// `blocked` as hashes. The set is the user's block list, so it is small.
        func blockedHashes() -> Set<Data> {
            Set(blocked.compactMap { Data(hexString: $0) })
        }
    }

    /// The row order captured when the sheet opens: newest announce first.
    ///
    /// Announces re-arrive every few seconds. Sorting by recency on every one moved rows under the
    /// user's finger, so a tap opened the wrong chat. Peers in the order keep their place; a peer
    /// heard later goes after them.
    public struct Order: Equatable, Sendable {
        public let hashes: [Data]
        let members: Set<Data>

        /// No order yet: every peer counts as heard later, so the list is newest first.
        public init() {
            hashes = []
            members = []
        }

        public init(of source: AnnounceList.Source) {
            let blocked = source.blockedHashes()
            hashes = source.peers()
                .filter { !blocked.contains($0.key) }
                .sorted { AnnounceList.newerFirst(($0.key, $0.value.learnedAt), ($1.key, $1.value.learnedAt)) }
                .map(\.key)
            members = Set(hashes)
        }
    }

    /// How many rows the sheet shows. Past this the list says how many more there are, and the
    /// search, which covers every peer, is how to reach them.
    public static let screenRowLimit = 200

    /// The first `rowLimit` peers that match the search, in order.
    public let rows: [Row]
    /// Peers that are not blocked, whatever the search says. Zero means nobody was heard yet.
    public let known: Int
    /// Peers that match the search. `rows` holds the first of them.
    public let matching: Int
    /// Matching peers left out of `rows` by the limit.
    public var more: Int { matching - rows.count }

    /// Nobody heard, nothing shown.
    public static let empty = AnnounceList(rows: [], known: 0, matching: 0)

    private init(rows: [Row], known: Int, matching: Int) {
        self.rows = rows
        self.known = known
        self.matching = matching
    }

    public init(from source: Source, order: Order, search: String = "", rowLimit: Int = .max) {
        let peers = source.peers()
        let blocked = source.blockedHashes()
        let query = Query(search)
        let limit = max(0, rowLimit)

        var rows: [Row] = []
        var known = 0
        var matching = 0
        func take(_ hash: Data, _ peer: Stored) {
            known += 1
            // The stored address is the store's lowercase hex, so no hex string is built per peer.
            let contactName = source.contactNames[peer.hex].flatMap { $0.isEmpty ? nil : $0 }
            guard query.matches(hex: peer.hex, contactName: contactName, announcedName: peer.announcedName) else { return }
            matching += 1
            guard rows.count < limit else { return }
            rows.append(Row(id: hash, hex: hash.hexString, contactName: contactName,
                            announcedName: peer.announcedName, learnedAt: peer.learnedAt))
        }

        // The frozen order first. A peer that has since left the table is skipped.
        var stillListed = 0
        for hash in order.hashes {
            guard let peer = peers[hash] else { continue }
            stillListed += 1
            if !blocked.contains(hash) { take(hash, peer) }
        }
        // Then anyone heard since, newest first. Skipped when the table holds nobody else.
        if stillListed < peers.count {
            let later = peers
                .filter { !order.members.contains($0.key) && !blocked.contains($0.key) }
                .sorted { Self.newerFirst(($0.key, $0.value.learnedAt), ($1.key, $1.value.learnedAt)) }
            for (hash, peer) in later { take(hash, peer) }
        }

        self.rows = rows
        self.known = known
        self.matching = matching
    }

    /// The page without the rows whose hex is in `hexes` (the member picker's view of it); the
    /// "more" counts are unchanged.
    public func excluding(_ hexes: Set<String>) -> AnnounceList {
        guard !hexes.isEmpty else { return self }
        let kept = rows.filter { !hexes.contains($0.hex) }
        let removed = rows.count - kept.count
        // `more` is `matching - rows.count`: take the removed rows off `matching` too, so the count
        // of peers not shown stays what it was.
        return AnnounceList(rows: kept, known: known - removed, matching: matching - removed)
    }

    /// Linked contacts' names by address, as `Source.contactNames` takes them.
    public static func contactNames(_ links: [String: ContactLink]) -> [String: String] {
        var names: [String: String] = [:]
        for (hex, link) in links where !link.cachedName.isEmpty { names[hex.lowercased()] = link.cachedName }
        return names
    }

    /// Newest first. Equal dates fall back to byte order, so the result does not depend on the
    /// order a dictionary happens to hand its entries out in.
    static func newerFirst(_ lhs: (hash: Data, learnedAt: Date), _ rhs: (hash: Data, learnedAt: Date)) -> Bool {
        if lhs.learnedAt != rhs.learnedAt { return lhs.learnedAt > rhs.learnedAt }
        return lhs.hash.lexicographicallyPrecedes(rhs.hash)
    }

    /// The search text, prepared once for every peer it is tried against. Matching is done here,
    /// in Swift, not with SQL `LIKE` (which folds only ASCII case and treats `%` and `_` as
    /// wildcards).
    struct Query {
        /// The trimmed text; empty matches everyone.
        let text: String
        /// The text as an address: lowercased, with spaces and the `<…>` around a copied address
        /// removed, so a pasted one still matches. Nil when what is left is not hex, since no
        /// address contains it.
        let hex: String?

        init(_ search: String) {
            text = search.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = text.lowercased().filter { !" <>".contains($0) }
            hex = !stripped.isEmpty && stripped.allSatisfy(\.isHexDigit) ? stripped : nil
        }

        /// Matches the contact name, the announced name, or the address (lowercase hex).
        func matches(hex address: String, contactName: String?, announcedName: String?) -> Bool {
            guard !text.isEmpty else { return true }
            if contactName?.localizedCaseInsensitiveContains(text) == true { return true }
            if announcedName?.localizedCaseInsensitiveContains(text) == true { return true }
            guard let hex else { return false }
            return address.contains(hex)
        }
    }
}
