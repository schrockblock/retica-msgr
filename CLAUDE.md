# ReTiCAMsgr

## Tests

- A plain `swift test --package-path ReTiCAMsgrCore` is the fast default run. Its target was 5
  minutes; it measures about 470 s (2026-11-30). Do not let it grow: gate new slow tests as below.
- The comprehensive scenario run is opt-in: `RETICAMSGR_COMPREHENSIVE=1`, normally through
  `scripts/comprehensive/run.sh <log-dir>` (every gated suite as its own process, at most 9 at once).
  What it covers and when to run it: `docs/comprehensive-tests.md`.
- A new test that builds an `AppWorld`, or runs longer than about 10 s, carries the comprehensive
  trait (`@Suite`/`@Test(.comprehensive, .tags(.comprehensive))`), unless it is the single regression
  scenario for a fix, which stays in the main run.
- A transition-matrix cell never runs in the main run: in a plain parallel `swift test` other tests
  turn the main serial executor off during its quiet. A fix whose scenario is a matrix cell keeps a
  lower-level main-run guard that fails without it (`docs/comprehensive-tests.md`, IS-30 and IS-33).
- Check the time with `scripts/check-main-run-time.sh <scratch-path>` after a
  `swift build --build-tests`: it prints the wall time and the 5 slowest suites, and fails over
  `BUDGET` seconds (default 300, the original target).
