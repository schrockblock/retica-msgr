import Foundation
import ComposableArchitecture
import SQLiteData
import ReTiCA
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

// Shared by the tests of the destination store's wiring (stage 2 of human-scale state).

/// `peer`'s LXMF delivery announce as raw bytes for `.received`.
/// `emitted` is the announce's emission time (its recency); `ratchet` adds a ratchet public key.
func destinationTestAnnounce(of peer: Identity, displayName: String? = "Peer", stampCost: Double? = nil,
                             emitted: UInt64 = 1_700_000_000, ratchet: Data? = nil) -> Data {
    let dest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                           aspects: LXMessage.deliveryAspects, identity: peer)!
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: Data(repeating: 0x02, count: 5))
    let payload = Announce.buildPayload(identity: peer, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash, ratchet: ratchet,
                                        appData: LXMFAnnounceData.pack(displayName: displayName, stampCost: stampCost))
    return try! Packet.announce(from: dest, payload: payload, ratchetPresent: ratchet != nil).packed()
}

/// Hears that announce on `interfaceID` and waits for `.pathLearned`. Transport takes an announce
/// on an interface it has not registered (the interface table only matters for a stranded route),
/// so nothing is registered first.
@MainActor func hearDestinationAnnounce(_ store: TestStoreOf<AppFeature>, of peer: Identity,
                                        on interfaceID: InterfaceID = DefaultNode.entry.interfaceID,
                                        stampCost: Double? = nil) async {
    let raw = destinationTestAnnounce(of: peer, stampCost: stampCost)
    await store.send(.node(.client(.endpoint(.transport(.received(interfaceID, raw))))))
    await store.receive({ action in
        if case .node(.client(.endpoint(.delegate(.pathLearned)))) = action { return true }
        return false
    }, timeout: .seconds(5))
}

/// The destination hashes (hex) present in each of the three row tables.
func savedDestinations(_ db: any DatabaseWriter) async throws
    -> (learned: Set<String>, known: Set<String>, peers: Set<String>) {
    try await db.read { db in
        (Set(try LearnedDestinationRow.all.fetchAll(db).map(\.destinationHashHex)),
         Set(try KnownDestinationRow.all.fetchAll(db).map(\.destinationHashHex)),
         Set(try LearnedPeerRow.all.fetchAll(db).map(\.destinationHashHex)))
    }
}
