import Foundation
import SQLiteData

/// One entry in the learned-peer table, mirrored from `LXMFNode.State.learnedPeers` so a cold
/// start can stamp outbound messages at the costs peers last advertised, instead of sending
/// unstamped to every peer until each announce is re-heard — which any peer running
/// `enforce_stamps()` drops.
///
/// Mirrors reference's `outbound_stamp_costs` persistence (LXMRouter.py:1029, LXMF 1.1.0):
/// `[time.time(), stamp_cost]` per delivery destination, loaded at startup and swept by
/// `clean_outbound_stamp_costs` (LXMRouter.py:1272-1285).
///
/// **Expiry.** `LXMFNode.rehydrateLearnedPeers` drops entries older than `LXMFNode.stampCostExpiry`
/// (45 days), matching reference's startup sweep, and the destination store deletes rows past the
/// same cutoff at launch (before the read) and every few hours.
///
/// **Write policy — per row, through the destination store.** `LXMFNode` saves the row after each
/// delivery announce that writes `learnedPeers`; `DestinationStore.database` is the only writer of
/// this table and upserts it with the destination's other rows in short batches.
@Table
public struct LearnedPeerRow: Equatable, Sendable {
    /// `lxmf.delivery` destination hash (16 bytes, hex-encoded). Primary key.
    public var destinationHashHex: String
    /// Display name from the peer's announce app-data, or nil if absent.
    public var displayName: String?
    /// Stamp cost the peer advertised, or nil.
    public var stampCost: Double?
    /// Whether the peer's announce indicated compression support.
    public var supportsCompression: Bool
    /// Wall-clock time the entry was last written. Consumed by `LXMFNode.rehydrateLearnedPeers`
    /// to sweep entries older than `LXMFNode.stampCostExpiry`.
    public var learnedAt: Date

    public init(destinationHashHex: String, displayName: String?, stampCost: Double?,
                supportsCompression: Bool, learnedAt: Date) {
        self.destinationHashHex = destinationHashHex
        self.displayName = displayName
        self.stampCost = stampCost
        self.supportsCompression = supportsCompression
        self.learnedAt = learnedAt
    }
}
