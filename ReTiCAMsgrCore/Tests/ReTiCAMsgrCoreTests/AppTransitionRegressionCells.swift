import Testing
import ComposableArchitecture
@testable import ReTiCAMsgrCore

// The app transition matrix's cells that are the one scenario of a fixed regression whose scenario
// is a matrix cell (testing philosophy rule 3), in the main run.
//
// The matrix itself is comprehensive (`.comprehensive`, docs/comprehensive-tests.md). These cells
// run there too, unchanged; here they are only also run by a plain `swift test`:
//
// - IS-30 (library `842a968`, a restored route on a spawned interface of the earlier process):
//   `lan→hub orphanKilledAfterFlush online tiny` (the orphan resend was late against its bound; one of
//   the 83 wrapped clauses until app `0ef68bd`).
// - IS-33 (app `cec186e`, ruling S42: a refused dial of a LAN address does not send the next dial off
//   Wi-Fi): `lan→listener orphanResentAfterFlush online tiny` (Delivered at +27 s against its 9 s
//   bound before the fix).
let appTransitionRegressionCells: [AppTransitionCell] = [
    ("IS-30", "lan→hub orphanKilledAfterFlush online tiny"),
    ("IS-33", "lan→listener orphanResentAfterFlush online tiny"),
].map { issue, description in
    guard let cell = AppTransitionMatrix.cells(.orphan, first: .lan).first(where: { $0.testDescription == description }) else {
        preconditionFailure("\(issue): no matrix cell is \(description)")
    }
    return cell
}

@MainActor @Suite(.serialized) struct AppTransitionRegressionCells {
    @Test(arguments: appTransitionRegressionCells)
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}
