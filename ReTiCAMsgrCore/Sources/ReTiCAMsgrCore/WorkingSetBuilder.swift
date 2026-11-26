import ComposableArchitecture
import Foundation
import GRDB
import ReTiCA

/// The app's peers of interest (stage 3, working set): the peers a conversation, a contact, a group,
/// a ticket or an unverified message ties us to, plus the service addresses. They are what the app
/// adds to the library's working set, and the only peers whose announces do conversation work
/// (`reachablePeers`, waiting group copies, the unverified re-check).
///
/// Every address is lowercase hex of a 16-byte destination hash; anything else in a column is
/// left out.
enum WorkingSetBuilder {
    /// Every peer the database ties us to, in one read: each distinct `messages.peerHex`,
    /// `contactLinks.peerHex`, `groupMembers.memberHex`, `chatGroups.creatorHex`,
    /// `groupDeliveries.memberHex` (every status, a superset of "waiting or failed"), each sender
    /// with stored unverified bytes, and `ticketRows.destinationHashHex`.
    static func storedPeers(_ db: GRDB.Database) throws -> Set<String> {
        let rows = try String.fetchAll(db, sql: """
            SELECT lower(peerHex) FROM messages
            UNION SELECT lower(peerHex) FROM contactLinks
            UNION SELECT lower(memberHex) FROM groupMembers
            UNION SELECT lower(creatorHex) FROM chatGroups
            UNION SELECT lower(memberHex) FROM groupDeliveries
            UNION SELECT lower(m.peerHex) FROM unverifiedPackets u JOIN messages m ON m.id = u.messageId
            UNION SELECT lower(destinationHashHex) FROM ticketRows
            """)
        return Set(rows.filter(isAddress))
    }

    /// The effective propagation node, the static peers and the push hub.
    static func serviceAddresses(_ state: AppFeature.State) -> Set<String> {
        var addresses = [state.effectivePropagationNodeHex]
        addresses += state.staticPeerHexes
        if let hub = state.pushNode?.pushHubHex { addresses.append(hub) }
        return Set(addresses.map { $0.lowercased() }.filter(isAddress))
    }

    /// The destination hashes of `peers`, for `Transport`'s working set.
    static func hashes(_ peers: Set<String>) -> Set<Data> {
        Set(peers.compactMap { Data(hexString: $0) }.filter { $0.count == 16 })
    }

    static func isAddress(_ hex: String) -> Bool {
        guard hex.count == 32, let data = Data(hexString: hex) else { return false }
        return data.count == 16
    }
}

/// Runs `base`, then sends `.watchPeers` for any service address the action added. A `.node` action
/// is passed straight through: settings never change on node traffic, which is most of the actions
/// (every announce, packet and tick), so the addresses are not read twice for each of those.
struct NewServiceAddressWatch<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
    let base: Base

    func reduce(into state: inout AppFeature.State, action: AppFeature.Action) -> Effect<AppFeature.Action> {
        if case .node = action { return base.reduce(into: &state, action: action) }
        let before = WorkingSetBuilder.serviceAddresses(state)
        let effect = base.reduce(into: &state, action: action)
        let added = WorkingSetBuilder.serviceAddresses(state).subtracting(before).subtracting(state.peersOfInterest)
        return added.isEmpty ? effect : .merge(effect, .send(.watchPeers(added)))
    }
}

extension Reducer where State == AppFeature.State, Action == AppFeature.Action {
    func watchingNewServiceAddresses() -> NewServiceAddressWatch<Self> {
        NewServiceAddressWatch(base: self)
    }
}
