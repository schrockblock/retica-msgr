# Connection Status Banner Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A banner below the nav bar, on the conversation list and in a conversation, that says why messages cannot go yet: connecting, switching to cellular because the Wi-Fi blocks the hub, connected over cellular, can't reach the hub, no network, finding a route, still looking.

**Architecture:** The library emits one new `TCPEvent.dialingOffWiFi` when a dial starts trying a connection kept off Wi-Fi. The app watches TCP interface actions (as it already does for `.path`) to keep per-node attempt facts, keeps the path monitor's network in state, and computes the banner with a pure function of state and `now`. A SwiftUI view re-evaluates it once a second.

**Tech Stack:** Swift 6, TCA, SwiftUI, Swift Testing, Network.framework.

**Spec:** `docs/superpowers/specs/2026-12-16-connection-banner-design.md` (app repo).

## Global Constraints

- Repos: library `LIB=/Users/ell/development/ios/pods/ReTiCA-worktrees/connection-banner` (branch `feat/connection-banner`); app `APP=/Users/ell/development/ios/apps/ReTiCAMsgr-connection-banner` (branch `feat/connection-banner`).
- Copy is verbatim from the spec's two tables, with straight apostrophes (`Can't`, `you're`) and the single-character ellipsis `…`.
- Thresholds: `ConnectionBanner.slowAfter = 2` s, `ConnectionBanner.cellularNoticeFor = 5` s, `ConnectionBanner.stillLookingAfter = 20` s.
- Every test is verified pass → mutate production code so it fails → revert so it passes (user's global rule). Report the mutation used per test.
- Shell: one command per Bash call; no `|`, `&&`, `;`, `$(...)`, no inline scripts. Build output only under `/tmp/ReTiCA/dd-banner-*`.
- Commits end with, at column 0:
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and
  `Claude-Session: https://claude.ai/code/session_011EzuHzmdJW8ynrucAN7Dwx`
- App tasks NEVER stage `ReTiCAMsgrCore/Package.swift`, `ReTiCAMsgrCore/Package.resolved` or the xcodeproj's `Package.resolved`: the controller swaps ReTiCA to a local path dependency for development and swaps it back at the end.
- Library: a plain `swift test` must stay near its 640 s; the new tests are unit-sized.

## Review Focus

1. A dial superseded by a newer dial must not leak its `dialingOffWiFi` into the new dial (generation check).
2. The off-Wi-Fi notice must not fire for a LAN-address hub (no off-Wi-Fi leg exists).
3. A slot removed or disconnected by the person must clear its facts, so no stale red/blue banner remains.
4. Green must not show for a connection that never went off Wi-Fi, and must stop after 5 s.
5. Route banner must not show while a hub state shows, nor while nothing is connected.

---

### Task 1 (library): `TCPEvent.dialingOffWiFi`

**Files:**
- Modify: `LIB/Sources/ReTiCAInterfaces/TCPConnection.swift` (enum `TCPEvent`; `NWConnectionActor.start`)
- Modify: `LIB/Sources/ReTiCA/Dial/RacingNWDial.swift` (`start(onWon:onFailed:)` gains `onOffWiFiStarted`)
- Modify: `LIB/Sources/ReTiCAInterfaces/TCPClientInterface.swift` (handle the event)
- Test: `LIB/Tests/ReTiCATests/RacingNWDialLoopbackTests.swift`, `LIB/Tests/ReTiCAInterfacesTests/TCPClientInterfaceTests.swift`

**Interfaces:**
- Produces: `TCPEvent.dialingOffWiFi` — doc: "This dial is now trying a connection kept off Wi-Fi: the race started its off-Wi-Fi leg, or the dial itself started off Wi-Fi after a Wi-Fi dial failed (`DialRoute.avoidWiFi`). At most once per dial, before that dial's `.connected` or `.disconnected`."
- Produces: `RacingNWDial.start(onWon:onFailed:onOffWiFiStarted:)`, the new parameter `onOffWiFiStarted: (@Sendable () -> Void)? = nil`, called on `queue` right after the off-Wi-Fi leg is started (only when `startLeg(.offWiFi)` actually runs), at most once, never after `cancel()` returned.

- [ ] **Step 0:** Before editing, grep every Swift file under `/Users/ell/development/ios/apps` and `/Users/ell/development/ios/pods` (exclude `.build`, `DerivedData`, `dd*`, `*-worktrees` other than LIB) for exhaustive switches over `TCPEvent` (`case .connected` / `case .data(` / `case .path(` next to `case .disconnected`). List each in the report; any `switch` without `default` must gain the new case in this task (if it is in another repo, report it instead of editing).
- [ ] **Step 1: Failing tests** in `RacingNWDialLoopbackTests`:
  - `offWiFiStartedFiresWhenTheFallbackLegStarts`: primary to a port that never answers is not possible on loopback, so use the existing `refusedPrimaryOverWiFiFallsToOffWiFiLeg` setup (`isOverWiFi: { _ in true }`): assert the callback fired exactly once and before `onWon`/`onFailed`.
  - `offWiFiStartedNeverFiresWithoutFallback`: `fallbackAllowed: false`, refused primary → `onFailed` once, callback count 0.
  - `offWiFiStartedNeverFiresAfterCancel`: as `cancelWithTheFallbackTimerQueuedBuildsNoOffWiFiLeg` → callback count 0.
  - `primaryConnectsWithoutStartingFallback` gains: callback count 0.
- [ ] **Step 2: Failing test** in `TCPClientInterfaceTests`: `dialingOffWiFiChangesNothing` — send `.connectionEvent(.dialingOffWiFi)` while `.connecting`; state unchanged, no effects (exhaustive TestStore).
- [ ] **Step 3: Implement.** In `RacingNWDial.apply(.startOffWiFi)`, after `startLeg(.offWiFi)`, call the stored `onOffWiFiStarted` (store it in `start` like `onWon`; `finish()` nils it). In `NWConnectionActor.start`: if `primaryRoute == .avoidWiFi`, yield `.dialingOffWiFi` right after installing the continuation and before starting the race; otherwise pass `onOffWiFiStarted: { [weak self] in Task { await self?.offWiFiStarted(generation: gen) } }`, where `offWiFiStarted` yields `.dialingOffWiFi` only if `gen == generation && !connected && race != nil`. `TCPClientInterface`: `case .connectionEvent(.dialingOffWiFi): return .none` (the app watches the action).
- [ ] **Step 4:** Run `swift test --filter "RacingNWDial|TCPClientInterface|TCPConnection"` with `--scratch-path /tmp/ReTiCA/dd-banner-lib`; then the three-step mutation check (e.g. drop the callback call; yield the event unconditionally in the interface test's reducer path).
- [ ] **Step 5:** Commit `feat: TCPEvent.dialingOffWiFi tells the app a dial is trying a connection kept off Wi-Fi`.

### Task 2 (app): the network in state

**Files:**
- Modify: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/DialHistory.swift` (`NetworkPathClient`, `NetworkPathTracker`, `LivePathMonitor`)
- Modify: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift` (state, action, launch effect)
- Test: new `APP/ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/ConnectionBannerTests.swift` (shared by Tasks 2–4)

**Interfaces:**
- Produces: `NetworkPathClient.updates: @Sendable () -> AsyncStream<NetworkType>` (live: every monitor report, current value first if known; test value: a stream that finishes at once). `AppFeature.State.network: NetworkType = .unknown`; `AppFeature.Action.networkChanged(NetworkType)`.

- [ ] **Step 1: Failing test** `networkChangedIsKept`: send `.networkChanged(.noNetwork)` → `state.network == .noNetwork`; then `.wifi`.
- [ ] **Step 2: Failing test** `launchFollowsTheNetwork`: with `networkPath.updates` yielding `.wifi`, `.noNetwork`, launch → receive both `.networkChanged`. Follow how other launch-effect tests in the package build the store (non-exhaustive is fine, per repo convention).
- [ ] **Step 3: Implement.** `NetworkPathTracker` keeps a list of continuations (under its lock) and yields to each on `update`; `LivePathMonitor` feeds it. Start the subscription from the existing launch path (where other long-running launch effects start), cancellable by its own id.
- [ ] **Step 4:** Tests + three-step verification. **Step 5:** Commit.

### Task 3 (app): per-node attempt facts

**Files:**
- Modify: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift` (state; call the new reducer where `reduceDialHistory` is called)
- Create: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/HubAttempts.swift`
- Test: `ConnectionBannerTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct HubAttempt: Equatable, Sendable {
      public var since: Date        // first dial since the slot was last online (or ever)
      public var offWiFiAt: Date?   // the CURRENT dial went off Wi-Fi
      public var failures: Int      // dials that failed since `since`
  }
  public struct HubOnline: Equatable, Sendable { public var at: Date; public var offWiFi: Bool }
  // AppFeature.State
  public var hubAttempts: [InterfaceID: HubAttempt] = [:]
  public var hubOnline: [InterfaceID: HubOnline] = [:]
  public var connectedSince: Date? = nil   // set when connectedInterfaces goes empty → non-empty, nil when it empties
  func reduceHubAttempts(_ state: inout State, _ action: Action)   // in AppFeature, reads \.date
  ```
- Rules (on `.node(.client(.endpoint(.tcpClients(.element(id, .interface(x))))))`):
  - `.connect`: `hubOnline[id] = nil`; if no attempt, `hubAttempts[id] = HubAttempt(since: now, offWiFiAt: nil, failures: 0)`, else set its `offWiFiAt = nil`.
  - `.connectionEvent(.dialingOffWiFi)`: `hubAttempts[id]?.offWiFiAt = now`.
  - `.connectionEvent(.connected)`: `hubOnline[id] = HubOnline(at: now, offWiFi: hubAttempts[id]?.offWiFiAt != nil)`; `hubAttempts[id] = nil`.
  - `.connectionEvent(.path(path))` with `path.viaFallback`: `hubOnline[id]?.offWiFi = true` (the library's `.dialingOffWiFi` and its win hop onto the actor in separate Tasks, so a fast off-Wi-Fi win can drop the notice; the path still says it).
  - `.connectionEvent(.disconnected)`: if an attempt exists, `failures += 1` and `offWiFiAt = nil`; if the slot was online (`hubOnline[id] != nil`), remove it and start `HubAttempt(since: now, …, failures: 0)`.
  - `.disconnect` (the person or the app closed it) and `.removeTCPClient(id)`: remove both entries.
  - `.disconnectTapped`: clear both dictionaries.
- [ ] **Step 1: Failing tests**, one per rule above, plus `aBlockedWiFiDialThatFallsBackGoesOnlineOffWiFi` (connect → dialingOffWiFi → connected ⇒ `hubOnline[id].offWiFi == true`, no attempt) and `connectedSinceFollowsTheFirstAndLastInterface`.
- [ ] **Step 2–4:** implement, run, three-step verification. **Step 5:** Commit.

### Task 4 (app): the banner as a pure function

**Files:**
- Create: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/ConnectionBanner.swift`
- Test: `ConnectionBannerTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum ConnectionBanner: Equatable, Sendable {
      case connecting, switchingToCellular, connectedOverCellular, cantReachHub, noNetwork
      case findingRoute(String), stillLooking(String)
      public static let slowAfter: TimeInterval = 2
      public static let cellularNoticeFor: TimeInterval = 5
      public static let stillLookingAfter: TimeInterval = 20
      public var title: String { get }
      public var detail: String? { get }
      public var isInProgress: Bool { get }  // spinner: 1, 2, 4, 6, 7
  }
  extension AppFeature.State {
      public func hubBanner(now: Date) -> ConnectionBanner?
      /// `conversationOpenedAt`: when the conversation appeared on screen.
      public func conversationBanner(now: Date, conversationOpenedAt: Date) -> ConnectionBanner?
  }
  ```
- Rules for `hubBanner` (first match wins): nil if `disconnectedByUser`; `.noNetwork` if `network == .noNetwork`; consider only TCP slots of enabled nodes (`node.client.endpoint.tcpClients`), nil if none. If any slot is online: `.connectedOverCellular` if some `hubOnline` entry has `offWiFi` and `now - at < cellularNoticeFor`, else nil. Otherwise take all `hubAttempts`: nil if empty; let `failures` = the max, `offWiFi` = any has `offWiFiAt`, `since` = the earliest. `.cantReachHub` if `failures >= 2 || (failures >= 1 && !offWiFi)`; `.switchingToCellular` if `offWiFi`; `.connecting` if `now - since >= slowAfter`; else nil.
- Rules for `conversationBanner`: `hubBanner(now:)` if non-nil; nil if the Send gate is open (`openConversationKind == .group ? anyGroupMemberReachable : reachablePeers.contains(openPeerHex)`), or `connectedSince == nil`; waited = `now - max(conversationOpenedAt, connectedSince)`; `.stillLooking(name)` if waited ≥ 20, `.findingRoute(name)` if ≥ 2, else nil. `name` = the title the chat shows (`openPeerDisplayName`, or the group's name — use whatever `ChatView`'s navigation title uses).
- [ ] **Step 1: Failing tests**: a table test over every row of the spec, both sides of every threshold (1.9 s/2 s, 4.9 s/5 s, 19.9 s/20 s), and each Review Focus item 3–5; copy test pinning all seven titles and details verbatim.
- [ ] **Step 2–4:** implement, run, three-step verification. **Step 5:** Commit.

### Task 5 (app): the view, on both screens

**Files:**
- Create: `APP/ReTiCAMsgr/ConnectionBannerView.swift`
- Modify: `APP/ReTiCAMsgr/ConversationListView.swift`, `APP/ReTiCAMsgr/ChatView.swift`

**Interfaces:**
- Consumes: Task 4.
- Produces: `struct ConnectionBannerView: View { let banner: ConnectionBanner }` (full-width, coloured background per spec table with system colours legible in light and dark, `ProgressView` when `isInProgress`, else `checkmark.circle.fill` (3) / `wifi.slash` (5), title `.subheadline.weight(.semibold)`, detail `.caption`, accessibility: combined element, label = title + detail) and a host that wraps it in `TimelineView(.periodic(from: .now, by: 1))`, computing the banner from the store with `Date()`, animating insert/remove with a move-from-top + opacity transition.
- Placement: conversation list — `.safeAreaInset(edge: .top)` under the nav bar; chat — top of the existing `VStack`, the chat records `@State conversationOpenedAt = Date()` set in `.onAppear`.
- [ ] **Step 1:** `#Preview`s for all seven states.
- [ ] **Step 2:** Build the iOS app: `xcodebuild build -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination generic/platform=iOS -derivedDataPath /tmp/ReTiCA/dd-banner-app -quiet`, and the macOS destination the scheme supports.
- [ ] **Step 3:** Commit.

Device install (controller, after the final review): Atli and Qphone.
