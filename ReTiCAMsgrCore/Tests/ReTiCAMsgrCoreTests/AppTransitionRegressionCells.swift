import Testing
import ComposableArchitecture
@testable import ReTiCAMsgrCore

// The app transition matrix's cells that are the one scenario of a fixed regression whose scenario
// is a matrix cell (testing philosophy rule 3).
//
// Comprehensive, not in the main run (ruling of 2026-11-30, docs/comprehensive-tests.md): in a
// plain parallel `swift test`, other tests turn the process-global main serial executor off during
// a cell's quiet and the world's MainSerial check records an Issue (once in two main runs); the app
// has no world gate. Each fix's main-run guard is a library unit test that fails with the fix
// undone. These cells also run, unchanged, in their matrix suites:
//
// - IS-30 (library `842a968`, a restored route on a spawned interface of the earlier process):
//   `lan→hub orphanKilledAfterFlush online tiny` (the orphan resend was late against its bound; one of
//   the 83 wrapped clauses until app `0ef68bd`). Guard: the library's `RestoredSpawnedRouteTests`.
// - IS-33 (library `cec186e`, ruling S42: a refused dial of a LAN address does not send the next dial
//   off Wi-Fi): `lan→listener orphanResentAfterFlush online tiny` (Delivered at +27 s against its 9 s
//   bound before the fix). Guard: the library's
//   `aFailedWiFiDialAvoidsWiFiNextOnlyForAHostCellularCanReach`.
let appTransitionRegressionCells: [AppTransitionCell] = [
    ("IS-30", "lan→hub orphanKilledAfterFlush online tiny"),
    ("IS-33", "lan→listener orphanResentAfterFlush online tiny"),
].map { issue, description in
    guard let cell = AppTransitionMatrix.cells(.orphan, first: .lan).first(where: { $0.testDescription == description }) else {
        preconditionFailure("\(issue): no matrix cell is \(description)")
    }
    return cell
}

@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionRegressionCells {
    @Test(arguments: appTransitionRegressionCells)
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}
