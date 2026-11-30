# Comprehensive tests

The app package's tests (`ReTiCAMsgrCore`) run in two tiers, as the library's do (ReTiCA
`docs/comprehensive-tests.md`; the method is ReTiCA `docs/testing-philosophy.md`, rules 3 and 4).

- **The main run** is a plain `swift test --package-path ReTiCAMsgrCore`. It keeps every unit and
  component test, the `AppWorld` harness self-tests, every app scenario that is the one scenario of
  an app fix, and the first case of each such scenario's parameter list. Its budget is 5 minutes.
- **The comprehensive run** adds the rest of each regression's family: the interface-transition
  matrix, the size edges, the other cases of each parameterized scenario, the guards and twins of a
  fix, and the app-tier reruns of the library's hub-fault fixes. It is opt-in, behind
  `RETICAMSGR_COMPREHENSIVE=1`.

The gate is one trait, `.comprehensive` (`ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/Comprehensive.swift`),
an `.enabled(if:)` on the variable, written with `.tags(.comprehensive)`. A gated test is listed as
skipped in the main run. A parameterized scenario is split in two: its kept case under the test's
name, every other case in a `…Family` twin that calls it.

## What the comprehensive run covers

| Family | Dimension | Comprehensive tests | Expands |
|---|---|---|---|
| Interfaces: the app transition matrix | hub, listener, LAN pairs × the library's transitions, change of network, the Settings paths, relaunches, orphans after a resend, kill or quit, recovery at the send, a wake mid-send × recipient × size; bursts | the 23 `AppTransitions*` suites (876 cells) | IS-1, IS-30, IS-33 at the app tier. Main: the header test, and one cell each for IS-30 and IS-33 (`AppTransitionRegressionCells`) |
| Interfaces: a stale LAN path | since × hub setup; a LAN gone quiet; coming home; unregistered; long; a restart after the cull | `AppInterfaceSwitchingScenarioTests` (all but one case) | IS-1. Main: `aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushed(justNow, noStoreWatcher)` |
| Sizes | both sides of every threshold the app reaches, on the hub, LAN and listener; to a reference app; asleep; off; the split mailbox; 1.5 MB and over the limit between ReTiCAMsgr phones | `AppSizeOnlineHub`, `AppSizeOnlineLAN`, `AppSizeOnlineListener`, `AppSizeToReferenceApp`, `AppSizeAsleep`, `AppSizeOff`, `AppSizeSplitMailbox`, `AppSizeScenarioTests` (two scenarios) | the library's IS-10, IS-11, IS-12, IS-14, IS-31, and the app limit (ruling S15). Main: the composer notes and the derivations (`AppMessageSizeBoundaryTests`), `theAppRaisesItsDeliveryLimitTo64MB` |
| Hub faults at the app tier | restarts, deaf hubs, a week, a hub that forgets unused paths | `AppHubFaultScenarioTests` | the library's probe and node-announce fixes, whose regression scenarios are in the library's main run |
| The announce governor in the app | names, the tap, push hubs with and without the capability, relaunches | `AppAnnounceRateScenarioTests` (7 of 8) | app `4930913`, `a0a520b`. Main: `aConversationWithTwentyBackgroundingsFloodsOneAnnounce` |
| Dialing | foregrounds, drops, wakes, cycles, the export, locked phones, a refused redial of the hub | `AppDialScenarioTests` (11 of 15) | app `3657bf7`, `ecee10e`, `6d3d3bb`, IS-33. Main: `aColdLaunchDialsEachNodeOnce`, `aDialBeforeThePathMonitorReportsIsListedAsUnknownNotNone`, `aPushWakeEndingWhileLockedClosesTheHubConnectionSoTheNextMessageIsPushed`, `thePathTrackerIsUnknownUntilTheFirstReport` |
| The other cases of a scenario | sizes, recipients, grants, endings, payloads | the `…Family` twins in `AppMessagingScenarioTests` (6), `AppLifecycleScenarioTests` (4), `AppPushSeamEdgeTests` (1) | the app fixes those scenarios pin. Main: each one's first case |

Not gated: the app scenarios that are each the one scenario of an app fix (messaging, groups,
lifecycle, push seam, periodic sync: `AppMessagingScenarioTests`, `AppLifecycleScenarioTests`,
`AppPushSeamTests`, `AppPushSeamEdgeTests`), and the harness self-tests (`AppWorldDeterminismTests`,
`AppWorldTests`, `AppWorldLANTests`, `AppWorldMediaTests`).

## The regression scenarios kept in the main run

| Fix | Scenario in the main run |
|---|---|
| IS-1 (library `d526fad`…`2a54182`; the app's wrappers removed in `b3b8d17`) | `AppInterfaceSwitchingScenarioTests.aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushed(justNow, noStoreWatcher)` |
| IS-30 (library `842a968`; app wrappings removed `0ef68bd`) | `AppTransitionRegressionCells.transition("lan→hub orphanKilledAfterFlush online tiny")` |
| IS-33 (app `cec186e`, ruling S42) | `AppTransitionRegressionCells.transition("lan→listener orphanResentAfterFlush online tiny")` |
| `3657bf7` (one dial per node per launch) | `AppDialScenarioTests.aColdLaunchDialsEachNodeOnce` |
| `ecee10e` (a dial before the path monitor's report is unknown) | `AppDialScenarioTests.aDialBeforeThePathMonitorReportsIsListedAsUnknownNotNone` |
| `6d3d3bb` (close the hub socket when a wake's hold ends) | `AppDialScenarioTests.aPushWakeEndingWhileLockedClosesTheHubConnectionSoTheNextMessageIsPushed` |
| `4930913`, `a0a520b` (the app adopts the announce governor) | `AppAnnounceRateScenarioTests.aConversationWithTwentyBackgroundingsFloodsOneAnnounce` |
| `9808a2b` (the radio-down re-announce is full) | `MeshtasticWholeSliceProbeTests` (component, unchanged) |
| the app fixes of November 2026 (groups, held outbound, sender identities, periodic sync, pushes) | the scenarios of `AppMessagingScenarioTests`, `AppLifecycleScenarioTests`, `AppPushSeamTests`, `AppPushSeamEdgeTests`, each with its first case |

## How to run it

```
swift build --build-tests --package-path ReTiCAMsgrCore --scratch-path <scratch>
SCRATCH=<scratch> scripts/comprehensive/run.sh <log-dir>
```

It runs every suite that holds a comprehensive test as its own process, at most 9 at once
(`PROCESSES`, ruling S35), the longest first. A mixed suite runs whole. Give suite names to run some.
One test alone: `RETICAMSGR_COMPREHENSIVE=1 swift test --package-path ReTiCAMsgrCore --filter <name>`.
The package refers to ReTiCA at `../../../pods/ReTiCA`: the comprehensive run tests the app against
whatever that checkout holds.

Measured on this Mac (2026-11-29), nothing else running: {{COMPREHENSIVE_WALL}}.

The main run's budget is checked with `scripts/check-main-run-time.sh <scratch>` after a build: it
prints the wall time and the 5 slowest suites and exits non-zero over 5 minutes. Measured
2026-11-29: {{MAIN_WALLS}}.

## When to run it

- Before a TestFlight upload or a release.
- After any change to routing, an interface, Resource or LinkSession transfer, a size limit or the
  propagation node, in the app or in the library it is built against.
- After any change to `AppWorld` (or the library's `MessagingWorld`).

## Comparing a run with the last one

Each suite's log (`<log-dir>/<Suite>.log`) ends with `exit <code> wall <s> s` and its `Test run
with N tests … passed` line; `run.sh` prints both for every suite at the end. Compare the counts and
the failures suite by suite with the last recorded run: {{LAST_RUN}}. The matrix cells print one
line per cell (`ORPHAN`, `WALL` and the cell's own lines) that can be diffed between two log
directories.

## The rule for new tests

A fix for a user-visible failure adds one scenario that fails without it, in the main run. The rest
of the regression's family (other media, sizes, recipient states, orders, guards) goes behind
`.comprehensive`. So does any other new test that builds an `AppWorld` or runs longer than about
10 s. Add a new gated suite to `all` in `scripts/comprehensive/run.sh`, and a row to the tables above.
