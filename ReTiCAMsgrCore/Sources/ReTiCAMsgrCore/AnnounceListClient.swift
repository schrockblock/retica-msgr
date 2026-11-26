import Foundation
import ComposableArchitecture
import GRDB
import SQLiteData

/// Where the Announces sheet and the group member picker get their page (stage 3 of human-scale
/// state). A stranger's announce lives only in the database, so the page is read from
/// `learnedPeerRows` and `blockedPeers`, off the main thread. The sheet's frozen order lives in the
/// client's actor, outside state; state holds only the page.
public struct AnnounceListClient: Sendable {
    /// The sheet opened: reads the rows, freezes their order for the session, returns the first page.
    public var open: @Sendable (_ contactNames: [String: String], _ search: String) async -> AnnounceList
    /// A page in the order frozen by `open`; peers heard since go at the bottom.
    public var page: @Sendable (_ contactNames: [String: String], _ search: String) async -> AnnounceList
    /// The sheet closed: the order is dropped.
    public var close: @Sendable () async -> Void

    public init(open: @escaping @Sendable (_ contactNames: [String: String], _ search: String) async -> AnnounceList,
                page: @escaping @Sendable (_ contactNames: [String: String], _ search: String) async -> AnnounceList,
                close: @escaping @Sendable () async -> Void) {
        self.open = open
        self.page = page
        self.close = close
    }

    /// The client the app installs: pages of `AnnounceList.screenRowLimit` rows read from `database`.
    public static func database(_ database: any DatabaseReader) -> AnnounceListClient {
        let session = AnnounceListSession(database: database)
        return AnnounceListClient(
            open: { names, search in await session.open(contactNames: names, search: search) },
            page: { names, search in await session.page(contactNames: names, search: search) },
            close: { await session.close() }
        )
    }
}

/// The open sheet's session: its frozen order. One read per call, so a page is never older than
/// the store's last flush.
actor AnnounceListSession {
    private let database: any DatabaseReader
    private var order: AnnounceList.Order?

    init(database: any DatabaseReader) {
        self.database = database
    }

    func open(contactNames: [String: String], search: String) async -> AnnounceList {
        let source = await read(contactNames: contactNames)
        let order = AnnounceList.Order(of: source)
        self.order = order
        return AnnounceList(from: source, order: order, search: search, rowLimit: AnnounceList.screenRowLimit)
    }

    func page(contactNames: [String: String], search: String) async -> AnnounceList {
        let source = await read(contactNames: contactNames)
        // A page asked for before any `open` (or after `close`) freezes the order then.
        let order = self.order ?? AnnounceList.Order(of: source)
        self.order = order
        return AnnounceList(from: source, order: order, search: search, rowLimit: AnnounceList.screenRowLimit)
    }

    func close() {
        order = nil
    }

    /// The stored peers (newest first, by the `learnedPeerRows_learnedAt` index) and the block
    /// list, in one read. A failed read lists nobody.
    private func read(contactNames: [String: String]) async -> AnnounceList.Source {
        let read = try? await database.read { db -> ([LearnedPeerRow], [BlockedPeer]) in
            (try LearnedPeerRow.all.order { $0.learnedAt.desc() }.fetchAll(db),
             try BlockedPeer.all.fetchAll(db))
        }
        guard let (peers, blocked) = read else { return AnnounceList.Source(contactNames: contactNames) }
        return AnnounceList.Source(
            rows: peers.map { AnnounceList.Stored(hex: $0.destinationHashHex, announcedName: $0.displayName,
                                                  learnedAt: $0.learnedAt) },
            contactNames: contactNames,
            blocked: Set(blocked.map(\.peerHex)))
    }
}

extension AnnounceListClient: DependencyKey {
    /// The app installs `.database(_:)` (`AppRuntime`); anything else lists nobody and says so.
    public static let liveValue = AnnounceListClient(
        open: { _, _ in
            reportIssue("AnnounceListClient is not installed")
            return .empty
        },
        page: { _, _ in
            reportIssue("AnnounceListClient is not installed")
            return .empty
        },
        close: {}
    )
    public static let testValue = liveValue
}

extension DependencyValues {
    public var announceListClient: AnnounceListClient {
        get { self[AnnounceListClient.self] }
        set { self[AnnounceListClient.self] = newValue }
    }
}
