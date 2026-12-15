# Comprehensive tests

The app package's tests (`ReTiCAMsgrCore`) run in two tiers, as the library's do (ReTiCA
`docs/comprehensive-tests.md`; the method is ReTiCA `docs/testing-philosophy.md`, rules 3 and 4).

- **The main run** is a plain `swift test --package-path ReTiCAMsgrCore`. It keeps every unit and
  component test, the `AppWorld` harness self-tests, every app scenario that is the one scenario of
  an app fix, and the first case of each such scenario's parameter list. Its target was 5 minutes;
  it measures about 470 s (below), and it never runs a matrix cell.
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
| Interfaces: the app transition matrix | hub, listener, LAN pairs × the library's transitions, change of network, the Settings paths, relaunches, orphans after a resend, kill or quit, recovery at the send, a wake mid-send × recipient × size; bursts | the 23 `AppTransitions*` suites (876 cells); `AppTransitionRegressionCells` (the IS-30 and IS-33 cells again, on their own) | IS-1, IS-30, IS-33 at the app tier. Main: the header test; IS-30 and IS-33 by their library guards (below) |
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
| IS-30 (library `842a968`; app wrappings removed `0ef68bd`) | main-run guard: the library's `RestoredSpawnedRouteTests` (ReTiCATransportTests, the library's main run); scenario: comprehensive (`AppTransitionRegressionCells.transition("lan→hub orphanKilledAfterFlush online tiny")`, and its matrix suite). With `Transport.restoredRouteUsable` keeping every restored route (the fix undone), 9 of its 11 tests fail with 50 issues; restored, all 11 pass (2026-11-30) |
| IS-33 (library `cec186e`, ruling S42) | main-run guard: the library's `aFailedWiFiDialAvoidsWiFiNextOnlyForAHostCellularCanReach` (ReTiCAInterfacesTests, the library's main run); scenario: comprehensive (`AppTransitionRegressionCells.transition("lan→listener orphanResentAfterFlush online tiny")`, and its matrix suite). With `DialRoute.next`'s local-address check removed (the fix undone, S42's own mutation), it fails 17 issues over its 38 cases; restored, all 38 pass (2026-11-30) |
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
The package fetches ReTiCA's `main` branch from GitHub, at the commit `Package.resolved` pins. To
test the app against a local ReTiCA checkout, swap that dependency for
`.package(path: "../../../pods/ReTiCA")` first (see the README's "Dependencies").

Measured on this Mac (2026-11-30), load about 3 before it (the user's Mac build of the app was
running): 2,017 s (34 minutes) for its 39 processes. `AppSizeOff` (2,017 s) and
`AppSizeSplitMailbox` (1,611 s) are the longest; every `AppTransitions*` suite took 126 s to 1,088 s.

The main run's time is checked with `scripts/check-main-run-time.sh <scratch>` after a build: it
prints the wall time and the 5 slowest suites and exits non-zero over `BUDGET` (default 300 s, the
original target). Measured 2026-11-30 with the regression cells gated: 470 s (load 3.7) and 473 s
(load 2.9); earlier unsplit full runs took about 729 s. The slowest suites are the kept world
scenarios (`AppLifecycleScenarioTests` about 465 s, `AppWorldMediaTests`, `AppPushSeamTests`,
`AppWorldDeterminismTests`, `AppMessagingScenarioTests`), each time including its wait on the main
actor.

Failures in those runs, none in a gated or changed test:
- The same five as the unsplit full runs (`working-set/final-app.log`): `mcLiveScanMapsEachRadio`,
  `rnLiveScanMapsEachRadio`, `mcSecretsKeepsRetiredWithoutTheEvent`,
  `mcSecretsForwardsTheClearedEvent` and `PeriodicSyncTests.aWakeDuringASyncStillAsks(tcpUp: false)`.
- Once, the kept `AppAnnounceRateScenarioTests.aConversationWithTwentyBackgroundingsFloodsOneAnnounce`:
  the MainSerial Issue (AppWorldQuiet.swift) that took the regression cells out of the main run
  (below). It is the same mechanism, in a scenario that was in the main run before the split: any
  `AppWorld` scenario in a plain parallel `swift test` can meet it, until the app has a world gate.

## When to run it

- Before a TestFlight upload or a release.
- After any change to routing, an interface, Resource or LinkSession transfer, a size limit or the
  propagation node, in the app or in the library it is built against.
- After any change to `AppWorld` (or the library's `MessagingWorld`).

## Comparing a run with the last one

Each suite's log (`<log-dir>/<Suite>.log`) ends with `exit <code> wall <s> s` and its `Test run
with N tests … passed` line; `run.sh` prints both for every suite at the end. Compare the counts and
the failures suite by suite with the last recorded run: 2026-11-30, branch `test/comprehensive-split`,
built against ReTiCA main at `5c32727`, logs in `/tmp/ReTiCAMsgr/comprehensive-logs/comp` (not kept
in the repo). All 39 suites passed (`AppHubFaultScenarioTests` with its 1 known issue). The case
counts reconcile against the final fix wave's per-suite run (`ffa-logs/run1`): for each of its 165
tests, the main run's cases plus those of its `…Family` twin, or of the test itself where it is
gated whole, equal its cases; the one name that differs, `AppWorldMediaTests`'
`aDialOfAPhoneWhoseAppIsNotRunningIsRefusedAtOnceAndTheNextAvoidsWiFi`, was renamed by S42
(`…AndRedialledOnWiFi`) and runs its 2 cases in the main run. The matrix cells print one
line per cell (`ORPHAN`, `WALL` and the cell's own lines) that can be diffed between two log
directories.

### Why the IS-30 and IS-33 cells are not in the main run

They were, as `AppTransitionRegressionCells`, until 2026-11-30. In a plain parallel `swift test`,
other tests turn the process-global main serial executor off during a matrix cell's quiet, and the
world's MainSerial check (AppWorldQuiet.swift) records an Issue: the IS-30 cell failed that way in
one of two main runs. The matrix runs each suite in its own process, so it never meets this, and
the app has no world gate like the library's `WorldExclusive`. By the ruling of 2026-11-30 the cells
are comprehensive, and each fix keeps a main-run guard that fails with it undone (the table
above), as the library's IS-31 does. A regression scenario of the app that builds an `AppWorld`
and is sensitive to the main serial executor belongs here too, unless the app gains a world gate.

## The rule for new tests

A fix for a user-visible failure adds one scenario that fails without it, in the main run. The rest
of the regression's family (other media, sizes, recipient states, orders, guards) goes behind
`.comprehensive`. So does any other new test that builds an `AppWorld` or runs longer than about
10 s. Add a new gated suite to `all` in `scripts/comprehensive/run.sh`, and a row to the tables above.
