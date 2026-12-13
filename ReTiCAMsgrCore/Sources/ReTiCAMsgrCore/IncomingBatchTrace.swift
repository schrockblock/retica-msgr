import Foundation
import ReTiCA
import ReTiCANode

/// The send trace's line for one incoming propagation batch: what became of its entries, in counts
/// and with no message content, so that a batch that was validated and mostly refused can be
/// explained afterwards. (2026-12-13: a peer's sync of some 19,000 entries was validated for half
/// an hour and 348 were stored; a refused entry is kept nowhere, so nothing could say why.)
///
/// One line per batch the node took in hand, from the library's `IntakeReport`, whose fields'
/// meanings are stated on that type. The format is stable and pinned by `IncomingBatchTraceTests`:
/// every line has every field, in this order, as `name=value` separated by single spaces.
///
///     incomingBatch path=resource from=3f2a9c0d1e4b bytes=4812345 entries=19400 held=40 own=2
///     validated=19348 stored=348 evicted=5 refused=19003 short=3 underCost=19000 v13plus=18200
///     v8to13=700 vUnder8=100 highest=15.996 repeated=4 unjudged=1 discarded=2 rejected=false
///     accept=16 waitMs=0.4 validateMs=323000.0 queued=2
///
/// - `path`: `resource` (a peer's sync, or a client's upload too large for a packet) or `packet`.
/// - `from`: the first 12 hex characters of the sending peer's propagation hash, or `none` for a
///   client and for a peer this node's table does not know.
/// - `bytes`, `entries`: the container's size and how many entries it carried.
/// - `held`: the store already had them. `own`: addressed to this device.
/// - `validated`: stamp workblocks derived, one per entry validated, accepted or not.
/// - `stored`, `evicted`: entries now in the store from this batch, and entries it pushed out.
/// - `refused` = `short` + `underCost`: too short to carry a stamp (no workblock), or a stamp worth
///   less than `accept`.
/// - `v13plus`, `v8to13`, `vUnder8`, `highest`: what the under-cost stamps were worth. 13 is what a
///   node at reference's defaults (cost 16, flexibility 3) accepts; under 8 is what bytes that were
///   never a stamp are worth. `highest=none` when no stamp was refused for its value.
/// - `repeated`: the same id twice in the container. `unjudged`, `discarded`: the entries of a
///   packet refused whole (`rejected=true`) that were not looked at, or were valid and dropped.
/// - `accept`: the stamp cost the batch was accepted at (cost less flexibility).
/// - `waitMs`: from arrival until its validation began (the batches ahead of it). `validateMs`:
///   from then until the result was applied. `queued`: batches still in hand after it.
enum IncomingBatchTrace {
    static func line(_ report: LXMFServiceNode.IntakeReport) -> String {
        func ms(_ seconds: TimeInterval) -> String { String(format: "%.1f", seconds * 1000) }
        let under = report.underCost
        let from = report.source.map { String($0.hexString.prefix(12)) } ?? "none"
        let highest = under.highest.map { String(format: "%.3f", $0) } ?? "none"
        return "incomingBatch path=\(report.path.rawValue) from=\(from) bytes=\(report.bytes) "
            + "entries=\(report.entries) held=\(report.held) own=\(report.own) "
            + "validated=\(report.validated) stored=\(report.stored) evicted=\(report.evicted) "
            + "refused=\(report.refused) short=\(report.tooShort) underCost=\(under.count) "
            + "v13plus=\(under.atLeast13) v8to13=\(under.from8To13) vUnder8=\(under.below8) highest=\(highest) "
            + "repeated=\(report.repeated) unjudged=\(report.unjudged) discarded=\(report.discarded) "
            + "rejected=\(report.rejected) accept=\(String(format: "%g", report.acceptedCost)) "
            + "waitMs=\(ms(report.waited)) validateMs=\(ms(report.validating)) queued=\(report.stillInHand)"
    }
}
