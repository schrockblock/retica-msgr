import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

/// An insert into the Send gate costs the same whether it holds no peers or tens of thousands
/// (2026-11-24).
///
/// Every `.pathLearned` inserts one hex string into `reachablePeers`, the set that says a send
/// would route now. Under `@ObservableState` an insert into a set on state copies the whole set
/// (the macro's accessors keep the old value alive during the write), so on a device that had
/// heard 40 000 destinations each announce paid for a 40 000-entry copy on the main thread. The
/// set is now a `SplitSet` and an insert copies one of its 256 pieces.
///
/// The test writes into the gate on a bare `AppFeature.State`, where the macro's accessors are
/// the same ones the reducer goes through, and compares an empty gate with a full one. It does
/// not send `.pathLearned` through a store: in a debug build that send costs 4 ms and more
/// whatever the gate holds (its effects, and the store's own work), against 0.3 ms for the
/// copy of a 40 000-entry set, so through a store the two cases measure the same.
///
/// The bound is a ratio, so a machine under load moves both sides.

private func randomHex() -> String {
    Data((0..<16).map { _ in UInt8.random(in: 0...255) }).hexString
}

private func timed(_ body: () -> Void) -> Duration {
    let clock = ContinuousClock()
    let start = clock.now
    body()
    return start.duration(to: clock.now)
}

@MainActor @Test func announceScaleAnInsertIntoALargeSendGateStaysFlat() {
    let entries = 40_000, writes = 2_000
    var small = AppFeature.State(identity: Identity())
    var large = AppFeature.State(identity: Identity())
    var gate = large.reachablePeers                                   // compiles flat or split
    for _ in 0..<entries { gate.insert(randomHex()) }
    large.reachablePeers = gate
    let first = (0..<writes).map { _ in randomHex() }                 // built outside the timing
    let second = (0..<writes).map { _ in randomHex() }
    let baseline = timed { for hex in first { small.reachablePeers.insert(hex) } }
    let took = timed { for hex in second { large.reachablePeers.insert(hex) } }
    #expect(large.reachablePeers.count == entries + writes)
    #expect(took < baseline * 3, "\(writes) inserts: \(took) at \(entries) entries, \(baseline) at none")
}
