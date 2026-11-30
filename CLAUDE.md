# ReTiCAMsgr

## Tests

- A plain `swift test --package-path ReTiCAMsgrCore` is the fast default run. Its budget is 5 minutes or less.
- The comprehensive scenario run is opt-in: `RETICAMSGR_COMPREHENSIVE=1`, normally through
  `scripts/comprehensive/run.sh <log-dir>` (every gated suite as its own process, at most 9 at once).
  What it covers and when to run it: `docs/comprehensive-tests.md`.
- A new test that builds an `AppWorld`, or runs longer than about 10 s, carries the comprehensive
  trait (`@Suite`/`@Test(.comprehensive, .tags(.comprehensive))`), unless it is the single regression
  scenario for a fix, which stays in the main run.
- Check the budget with `scripts/check-main-run-time.sh <scratch-path>` after a
  `swift build --build-tests`: it prints the wall time and the 5 slowest suites, and fails over 5 minutes.
