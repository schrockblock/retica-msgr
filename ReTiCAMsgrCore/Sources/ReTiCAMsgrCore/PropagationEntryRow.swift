import Foundation
import SQLiteData

/// One stored propagation entry, mirrored from the in-memory `PropagationStore` so a node's
/// store-and-forward backlog survives relaunch. `transientIdHex` is the LXMF transient_id (hex) —
/// the store's dedup key; `lxmfData` is the exact stamped bytes the node ingested and re-serves.
///
/// `storedAt` is the store's received time for the entry and `stampValue` the value it recorded
/// for the entry's stamp. A launch hands both back as they are, so no stamp is validated again
/// (reference LXMF keeps both in the stored file's name and reads them back the same way,
/// LXMRouter.py:648-671, :2876-2877). `stampValue` is nil for a row written before the column
/// existed: `PropagationRestore` computes it once, away from the main thread, and writes it here.
@Table
public struct PropagationEntryRow: Identifiable, Equatable, Sendable {
    public var id: String { transientIdHex }
    public var transientIdHex: String
    public var destinationHashHex: String
    public var lxmfData: Data
    public var storedAt: Date
    public var stampValue: Double?

    public init(transientIdHex: String, destinationHashHex: String, lxmfData: Data, storedAt: Date,
                stampValue: Double? = nil) {
        self.transientIdHex = transientIdHex
        self.destinationHashHex = destinationHashHex
        self.lxmfData = lxmfData
        self.storedAt = storedAt
        self.stampValue = stampValue
    }
}
