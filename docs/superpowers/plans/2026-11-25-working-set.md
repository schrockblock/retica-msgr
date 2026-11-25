# Working set (stage 3 of human-scale state) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** In normal mode the phone keeps only the destinations it talks to in state, stores every other announce off the main thread, loads a destination's rows when it is first needed, and launches without restoring any network-sized table.

**Architecture:** The library gains a table mode on `Transport` (default full-table, as today) and a working set of destination hashes. In normal mode an announce for a hash outside the set changes no state and is handed to `DestinationStore.ingest`, which validates and upserts it off the main thread with pure functions the in-memory and GRDB stores share. A hash that joins the set is loaded from the store; a reducer wrapper around `LXMFNode` holds any send, link, path request or inbound message that depends on unloaded rows and replays it, in order, when the load lands. The app computes its peers of interest from the database at launch, loads them before the node starts, narrows its announce reactions to that set, and reads the Announces list and Diagnostics from queries.

**Tech Stack:** Swift 6, swift-composable-architecture 1.26.1, swift-dependencies 1.14.1, GRDB.swift 7.11.1, sqlite-data 1.8.2 (StructuredQueries `#sql`), Swift Testing.

**Spec:** `docs/superpowers/specs/2026-11-24-human-scale-state-design.md` (approved 2026-11-24). Its line numbers and commit hashes are stale; the numbers in this plan are from library `main` 3a803ef and app `main` b8b74d5. Find code by the quoted text when a number is off.

**Scope:** Stage 3, the last stage: "Normal mode in the library, loading on demand, launch without restores, the app's narrowed announce reactions, the list and diagnostics queries, the propagation-store gate." Stages 1 (split tables) and 2 (destination store and pool) are merged in both mains.

## Paths and names

| Name | Value |
|---|---|
| `LIB` | `/Users/ell/development/ios/pods/ReTiCA-worktrees/working-set`, branch `feat/working-set` from library `main` 3a803ef |
| `APP` | `/Users/ell/development/ios/apps/ReTiCAMsgr-working-set`, branch `feat/working-set` from app `main` b8b74d5 |
| `LINK` | `/Users/ell/development/ios/pods/ReTiCA-worktrees/working-set-app-link` (six symlinks) |
| `NOTES` | `/tmp/ReTiCaMsgr/working-set/` (scripts, logs, commit messages, `.orig` copies, `progress.md`; kept) |
| `LIBBUILD` | `/tmp/ReTiCaMsgr/working-set-lib-build` |
| `APPBUILD` | `/tmp/ReTiCaMsgr/working-set-app-build` |
| `DD` | `/tmp/ReTiCaMsgr/dd-working-set` |
| `SRC` | `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore` (app-target files are under `APP/ReTiCAMsgr/`) |
| `TESTS` | `APP/ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests` |

Commands (one per Bash call):

- Library tests: `swift test --package-path LIB --scratch-path LIBBUILD --filter <prefix>`. Full run: no `--filter`, add `--no-parallel`. Known flake: `pnNodeOfferRejectedWithInvalidPeeringKey`. Load-sensitive: `aRouterRetryAfterAStampFailureStartsAFreshSearch`.
- App package tests: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter <prefix>`. Load-sensitive: `mcLiveScanMapsEachRadio`, `mcSecretsForwardsTheClearedEvent`, `mcSecretsKeepsRetiredWithoutTheEvent`, `rnLiveScanMapsEachRadio`, `aWakeDuringASyncStillAsks`, the `LaunchScaleTests`.
- App builds: `xcodebuild -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'generic/platform=iOS Simulator' -derivedDataPath DD build`, and the same with `'generic/platform=macOS'`.
- Hosted tests: `xcodebuild test -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'platform=macOS,arch=arm64' -only-testing:ReTiCAMsgrTests -derivedDataPath DD`.

New tests share a name prefix per task so one `--filter` runs the task's set. The plan spans two repositories, so keep a ledger by hand in `NOTES/progress.md`: one line per finished task with its commit hash and test counts, and before each app task check that the library interfaces it consumes exist under the names written here.

## Global Constraints

- Spec: "State stays a value type. No reference types (boxing) in state." Decided by the user; not reopened.
- Spec: "no announce reduce at or above 8 ms in release on the iPhone 13 mini, as reported by `SlowReduceTrace`, whatever the size of the database."
- Spec: "Launch shows conversations and can send to an existing contact without restoring any network-sized table."
- Spec: "The library's default is full-table mode, so a host that sets nothing behaves as today and the library's existing tests keep their meaning. The app opts into normal mode." Anti-goal: "Existing library tests rewritten in bulk." No existing library test file is edited; new library tests carry their own fixtures.
- Spec anti-goals, each of which is a defect if it appears: "A send to an existing contact that fails, goes out without the peer's ratchet or stamp cost, or waits on a network path request, only because that contact's rows had not been loaded yet." "A message from a contact shown as unverified after launch because the contact's identity was not loaded." "Any main-thread reduce in normal mode that touches a table sized by the network." "A reference type holding table data inside state."
- Spec: "The working-set check comes before `announceVerdicts.resolve` …, so no signature is checked on the main thread for a destination outside the set." For such an announce "state does not change at all… No delegate is emitted."
- Spec: "Ingress limiting and the replay ring do not apply to these announces; nothing is rebroadcast and nothing in state changes. The store's batching is the throttle." "The buffer is bounded; when it is full it drops the newest announce, which the network will repeat."
- Spec: "The transport has no blocked-peer check today and gains none."
- Spec non-goals: no relay lookups from the database ("A relaying device keeps full tables in state"); dedup tables untouched; no propagation-store redesign "beyond not loading it when it is not in use"; no other process opens the database; no "aggressively shrinking the working set during a session".
- Spec: "New indexes as the list queries need them, added by a new migration. No table is dropped and no data is migrated; the three row tables keep their shape." Migrations are append-only: the new one goes after `createPendingGroupPosts`.
- Spec, Announces sheet: "the same rows, newest first, blocked peers left out, 200 shown, the same "more not shown" and "more match" lines, the same empty states, and the order frozen when the sheet opens with peers heard later added at the bottom." Search "does not rely on SQL `LIKE`".
- Cut-offs stay as they are: 7 days learned (`Transport.pathExpiry`), 8.75 days known and pathless (`Transport.knownDestinationExpiry`), 45 days learned peers (`LXMFNode.stampCostExpiry`).
- Worktrees only. Spec: "Nothing lands on either repository's `main` until the user says so." Pushing and merging stay the user's decisions. The path change in `APP/ReTiCAMsgrCore/Package.swift` never reaches a commit.
- Test verification, every task: (a) the task's tests pass; (b) the task's named mutation batch is applied to production code in one go and every test of the set fails in one run (a test that still passes is fixed, then restart at a); (c) the mutations are reverted and the set passes. Copy each file to `NOTES/taskN-orig/` before mutating it. Commit only after (c).
- Shell: one command per Bash call; no `|`, `&&`, `;`, `$(...)`, no inline scripts (`python -c`, heredocs into an interpreter). Scripts go in `NOTES` and run as one command. Use `git -C <path>` instead of `cd`. Never run `swift test` and `xcodebuild` at the same time.
- Build output goes only to `LIBBUILD`, `APPBUILD` and `DD`. The last task deletes all three and reports the space freed.
- Commit messages end with:
  `Co-Authored-By: Claude <noreply@anthropic.com>`
  `Claude-Session: https://claude.ai/code/session_011EzuHx3AbmKhxoW8fRx3Z8`

Our calls, each open to overruling (the spec leaves them to the builder):

- **Names.** `Transport.TableMode { full, workingSet }`, `Transport.State.workingSet`, actions `setTableMode`, `addToWorkingSet`, `removeFromWorkingSet`, `destinationsLoaded`; `AnnounceIngest`; `DestinationStore.ingest` and `.loadPage`; `LoadGate`; app `peersOfInterest`.
- **Decide after the load is one wrapper, not a queue per reducer.** `LoadGate` wraps `LXMFNode`'s whole body. It holds an action whose decision reads an unloaded destination's rows in `LXMFNode.State.heldForLoad`, and when the load lands it runs the held actions through the wrapped reducer, in order, inside that same reduce. Parents therefore see each action once, when it was sent. Normal mode is supported for hosts of `LXMFNode` and `LXMFServiceNode`; a bare `Transport` in normal mode filters announces and loads on add but defers nothing.
- **A load is one action.** `Transport.destinationsLoaded(requested:records:)` applies known and learned rows through the code of the existing restore arms (factored into helpers, rules unchanged), and `LXMFNode` applies the peer rows and router tables on the same action. The spec says "with the existing restore actions"; three separate actions would let parked work be released between them.
- **A held path request is dropped when the load brings a usable path** (`reachableLearned` is non-nil). This is what keeps a send from waiting on the network for a stored contact.
- **The store takes the ratchet, the learned row and the peer row only from an announce that wins the recency rule** (`Transport.shouldReplace`). The known row's last-heard time, app data, link cost and stamp value are written for every valid announce, as the state path does before its replay ring. The store has no replay ring, so this is what stops a replayed old announce from rolling a ratchet back.
- **Inbound hold bound: 64 messages.** A message arriving when 64 are held passes straight to the router and is delivered as today (unvalidated if the sender is unknown). Nothing is dropped.
- **Full-table load chunk: 64 records**, halved if any `destinationsLoaded` reduce reaches 8 ms on Atli. The per-row `Identity(publicKey:)` rebuild stays (about 45 µs a row on Atli); the chunk is sized to fit it.
- **The 60 s sweep visits 16 of the 256 pieces per tick, rotating, only when `learned.count + knownDestinations.count` is above 2 000.** Below that it sweeps whole tables as today, so the existing tests and normal mode are unchanged.
- **The app opts in at `.onLaunch`**, not in `AppFeature.State.init`, so app tests that never launch stay in full-table mode.
- **Peers of interest are one set** (`AppFeature.State.peersOfInterest`, hex strings), which is also what the app contributes to the working set: conversation-side peers plus the service addresses.
- **Launch set from the database in one read:** every distinct `messages.peerHex`, `contactLinks.peerHex`, `groupMembers.memberHex`, `chatGroups.creatorHex`, every distinct `groupDeliveries.memberHex` (a superset of "waiting or failed"), the unverified senders, `ticketRows.destinationHashHex`.
- **`reachablePeers` stays a stored set**, holding peers of interest only.
- **Only a deleted 1:1 conversation removes a peer** from the working set, and only when nothing else ties them (no group, link, ticket or unverified message). Deleting a group removes nobody until the next launch.
- **The group member picker shows the same queried page as the Announces sheet** (newest first, 200, the "more" line) and gains a search field. Today it is sorted by name and unlimited, which cannot be served from a page. This is a visible change; say so in the hand-off.
- **Announces list reads live in a dependency (`AnnounceListClient`) that keeps the frozen order and the session's rows in an actor**, outside state. State holds only the page.
- **Diagnostics stored figures refresh every 2 s while the screen is open.** Stored counts can trail state by one flush interval.
- **Store tuning:** ingest buffer 2 000 announces; batch size, flush interval and save buffer unchanged from stage 2. Expiry stays at launch and every 6 hours.
- **Not done here:** `auto.interface.peerJobTick` (137×13 ms on Atli) is AutoInterface's own bookkeeping; `delegate.ratchetsChanged`, `foregrounded` and `onLaunch` reduces are measured and reported, and any still at 8 ms goes on a follow-on list.

**Risk to watch:** app tests that launch a phone (`AppWorld`) now run in normal mode, and the `.pathLearned` narrowing applies in both modes. A test that asserted conversation work for a stranger's announce is asserting the old behaviour. Tasks 8 and 10 each end with a triage step and a rule for it.

## Review Focus

1. **An announce for a working-set destination arrives while its load is in flight.** State ends with the announce's newer path and, when the announce carried no ratchet, the stored ratchet; nothing moves backwards. Task 3, `workingSetAnAnnounceDuringALoadKeepsTheNewerPathAndTheStoredRatchet`.
2. **The store cannot answer a load (database error) or has no row.** The held send is released and proceeds exactly as for an unknown destination; nothing is held for good. Task 7, `destinationIngestAFailedLoadAnswersEmpty`; Task 6, `loadGateASendToADestinationTheStoreDoesNotKnowProceedsAsToday`.
3. **A replayed old announce for a stored destination outside the set.** Neither the stored path nor the stored ratchet moves back. Task 2, `announceIngestAnOlderAnnounceMovesNeitherThePathNorTheRatchet`.
4. **More messages from unloaded senders than the hold bound.** None is lost; the overflow is delivered at once, as today. Task 6, `loadGateAMessagePastTheHoldLimitIsDeliveredAtOnce`.
5. **Deleting a 1:1 chat with someone who is still a group member or contact.** They stay in the working set and their next message still verifies. Task 9, `interestDeletingAChatKeepsAPeerStillInAGroup`.

---

### Task 1: Worktrees, link folder, baselines

**Files:** none in either repository except the plan copy in Step 6.

- [ ] **Step 1: Create the worktrees** with superpowers:using-git-worktrees. `git -C /Users/ell/development/ios/pods/ReTiCA worktree add /Users/ell/development/ios/pods/ReTiCA-worktrees/working-set -b feat/working-set main`, then `git -C /Users/ell/development/ios/apps/ReTiCAMsgr worktree add /Users/ell/development/ios/apps/ReTiCAMsgr-working-set -b feat/working-set main`. If either `main` is no longer at the hash in the table, branch from its tip and record the hash in the Step 6 commit message.
- [ ] **Step 2: Create `LINK`** with `mkdir`, then six `ln -s` calls: `LINK/ReTiCA` → `LIB`; `LINK/ReTiCAPush`, `LINK/FCB`, `LINK/MeshtasticKit`, `LINK/MeshCoreKit`, `LINK/RNodeKit` → `/Users/ell/development/ios/pods/<same name>`. Why six: SwiftPM does not resolve symlinks, so each package's own `../X` resolves beside its link; `ReTiCAPush` names `../ReTiCA` and so lands on `LIB` too.
- [ ] **Step 3: Point the app at the link folder.** In `APP/ReTiCAMsgrCore/Package.swift` replace `../../../pods/` with `../../../pods/ReTiCA-worktrees/working-set-app-link/` on the five path lines, then `git -C APP update-index --skip-worktree ReTiCAMsgrCore/Package.swift`.
- [ ] **Step 4: Verify.** `swift package --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD show-dependencies --format text`: every `retica`, `reticapush`, `fcb`, `meshtastickit`, `meshcorekit`, `rnodekit` line is under the link folder and there is no `Conflicting identity`. `git -C APP status --short` shows no `Package.swift` line.
- [ ] **Step 5: Baselines.** Full library run to `NOTES/baseline-library.log`, full app package run to `NOTES/baseline-app.log`. Expected: library all pass apart from the named flake; app 1804 pass with 2 known issues. Record the counts in `NOTES/progress.md`.
- [ ] **Step 6: Commit the plan.** Copy this file to `APP/docs/superpowers/plans/2026-11-25-working-set.md`, `git -C APP add` it, commit `docs: stage 3 plan (working set)`.

---

### Task 2: Pure announce ingest, and the store's two new closures (library)

**Files:**
- Create: `LIB/Sources/ReTiCATransport/AnnounceIngest.swift`
- Modify: `LIB/Sources/ReTiCATransport/DestinationStore.swift` (closures :87–90, init :92–100, `inMemory()` :104–136)
- Test: `LIB/Tests/ReTiCATransportTests/AnnounceIngestTests.swift`, `LIB/Tests/ReTiCATransportTests/WorkingSetTestSupport.swift`

**Interfaces:**
- Consumes: `Packet(raw:)`, `Announce.validate(payload:destinationHash:contextFlagSet:requiredStampValue:enforceStamp:) -> Result<Announce.Parsed, Announce.Rejection>`, `Transport.announceEmitted(_:)`, `Transport.shouldReplace(_:with:)`, `Identity.isUsableRatchet`, `LXMessage.deliveryHash(identityHash:)`, `LXMFAnnounceData.parse(_:)`, `DestinationStore.Record`, `.Peer`.
- Produces:

```swift
/// One announce for a destination outside the working set, with what the reducer knew on receipt.
public struct AnnounceIngest: Equatable, Sendable {
    public var raw: Data                  // the bytes the announce packet was unpacked from
    public var interfaceID: InterfaceID
    public var requiredStampValue: Double // state.resolvedDestinationCost(on: interfaceID)
    public var enforceStamp: Bool         // state.enforceStamps
    public var receivedAt: Date
    public init(raw: Data, interfaceID: InterfaceID, requiredStampValue: Double, enforceStamp: Bool, receivedAt: Date)

    /// The parts to write for this announce given the stored record, or nil when it is rejected.
    public static func rows(for ingest: AnnounceIngest, stored: DestinationStore.Record?) -> DestinationStore.Record?
}

extension DestinationStore {
    public var ingest: @Sendable (_ announce: AnnounceIngest) async -> Void
    /// Records whose hash sorts after `after` (nil: from the start), ascending by hash, at most `limit`.
    public var loadPage: @Sendable (_ after: Data?, _ limit: Int) async -> [Record]
    public init(save:load:expire:flush:ingest:loadPage:)   // six labels
    // init(save:load:expire:flush:) stays; it supplies `ingest: { _ in }` and `loadPage: { _, _ in [] }`.
}
```

Rules the bodies follow:
- `rows` returns nil when `raw` does not unpack to an announce packet or `Announce.validate` fails.
- Known part, for every valid announce: `identity`, `appData`, `linkCost`, `stampValue` from the announce, `lastHeard = receivedAt`, ratchet and its receive time carried from `stored?.known`.
- Candidate learned row built as the announce arm builds it (`Transport.swift:1650–1656`): `hops = packet.hops`, `nextHop = packet.transportId ?? packet.destinationHash`, `announceEmitted` from the random hash, `learnedAt = receivedAt`.
- Only when `Transport.shouldReplace(stored?.learned, with: candidate)`: the learned part is the candidate; a usable ratchet that differs from the carried one replaces it with `ratchetReceived = receivedAt` (`Transport.swift:1756–1762`); and for a delivery destination (`hash == LXMessage.deliveryHash(identityHash: identity.hash)`) whose app data parses, the peer part is written with `learnedAt = receivedAt`.
- `inMemory()` implements `ingest` as `rows(for:stored:)` against the held record, then `absorb`, and `loadPage` over the held non-empty records sorted by hash bytes.

- [ ] **Step 1: Write the failing tests** in `AnnounceIngestTests.swift`. Fixtures in `WorkingSetTestSupport.swift`, modelled on (not moved from) `DestinationSaveTests.swift:1–75`: `wsT0 = Date(timeIntervalSince1970: 1_700_000_000)`, `wsAnnounce(identity:hops:emitted:ratchet:deliveryName:stampCost:) -> (raw: Data, hash: Data)`, `wsIngest(_ raw: Data, at: Date = wsT0, required: Double = 0, enforce: Bool = false) -> AnnounceIngest` on `InterfaceID("i1")`.

```swift
@Test func announceIngestAValidAnnounceForAnUnknownDestinationWritesKnownAndLearned() {
    let r = AnnounceIngest.rows(for: wsIngest(a.raw), stored: nil)   // hops 2, emitted 100
    #expect(r?.hash == a.hash)
    #expect(r?.known?.identity.publicKey == peer.publicKey)
    #expect(r?.known?.lastHeard == wsT0)
    #expect(r?.learned?.hops == 2)
    #expect(r?.learned?.interfaceID == InterfaceID("i1"))
    #expect(r?.learned?.announceEmitted == 100)
    #expect(r?.learned?.learnedAt == wsT0)
    #expect(r?.peer == nil)                                          // not a delivery destination
}
@Test func announceIngestADeliveryAnnounceWritesThePeerRow()         // peer.displayName == "Alice", .stampCost == 8, .learnedAt == wsT0
@Test func announceIngestABadSignatureWritesNothing()                // one signature byte flipped: rows == nil
@Test func announceIngestAnUnstampedAnnounceIsRejectedOnlyWhenStampsAreEnforced()
                                                                     // required 8: enforce true -> nil; enforce false -> non-nil
@Test func announceIngestAnOlderAnnounceMovesNeitherThePathNorTheRatchet() {
    // stored: learned emitted 200, known ratchet R2 received wsT0. Incoming: emitted 100, ratchet R1, at wsT0 + 60.
    #expect(r?.learned == nil)
    #expect(r?.peer == nil)
    #expect(r?.known?.ratchet == R2)
    #expect(r?.known?.ratchetReceived == wsT0)
    #expect(r?.known?.lastHeard == wsT0.addingTimeInterval(60))
}
@Test func announceIngestANewerAnnounceWithANewRatchetReplacesIt()   // ratchet == R2, ratchetReceived == wsT0 + 60
@Test func announceIngestARepeatOfTheSameRatchetKeepsItsReceiveTime()// newer announce, same ratchet: ratchetReceived == wsT0
@Test func announceIngestAnAnnounceWithoutARatchetKeepsTheStoredOne()
@Test func announceIngestTheSameEmissionOverFewerHopsWins()          // stored hops 4, incoming hops 2: learned?.hops == 2
@Test func announceIngestTheInMemoryStoreAppliesAnIngestAndLoadsIt() async
                                                                     // ingest, then load([hash]).first?.learned?.announceEmitted == 100
@Test func announceIngestLoadPageWalksEveryRecordInHashOrder() async // 5 saved; pages of 2 give 2, 2, 1, 0 in ascending hash order
@Test func announceIngestTheFourClosureInitStillBuildsAStore() async // ingest returns; loadPage(nil, 10) == []
```

- [ ] **Step 2: Run** `swift test --package-path LIB --scratch-path LIBBUILD --filter announceIngest`. Expected: does not compile (`AnnounceIngest` undefined).
- [ ] **Step 3: Implement** to the signatures and rules above.
- [ ] **Step 4: Run** the same filter. Expected: 12 pass.
- [ ] **Step 5: Mutation batch**, one run, all 12 fail: `rows` skips `Announce.validate` and parses only; the recency test is inverted (`!shouldReplace`); the ratchet is taken from every announce and stamped `receivedAt` every time, and cleared when the announce has none; the known part's `lastHeard` copies the stored one; the peer part is never written; `inMemory().ingest` does nothing; `loadPage` ignores `after` and `limit`; the four-label init is removed (compile the test file's last test out for this run and count it failed). Revert, re-run, 12 pass.
- [ ] **Step 6: Commit** in `LIB`: `feat(transport): pure announce ingest and the store's ingest and page closures`.

---

### Task 3: Normal mode in Transport (library)

**Files:**
- Modify: `LIB/Sources/ReTiCATransport/Transport.swift`: state near :28–138; `Action` :565; the two restore arms :1360–1443 (bodies become helpers); own-destination check and verdict lookup in the announce arm :1550–1572; `announceCache` writes :1683 and :1771; the `requestPath` helper :1179; `.send` :2317
- Test: `LIB/Tests/ReTiCATransportTests/WorkingSetTransportTests.swift`

**Interfaces:**
- Consumes: Task 2's `AnnounceIngest`, `DestinationStore.ingest`, `.load`.
- Produces:

```swift
extension Transport {
    public enum TableMode: Equatable, Sendable { case full, workingSet }
}
// Transport.State
public var tableMode: Transport.TableMode = .full
public var workingSet: Set<Data> = []
public var loadingDestinations: Set<Data> = []
/// True in full-table mode; in normal mode, when `hash` is in the working set and its load has returned.
/// (Task 4: while the full-table load is running it answers as in normal mode.)
public func rowsLoaded(for hash: Data) -> Bool
// Transport.Action
case setTableMode(Transport.TableMode)                 // Task 4 adds the switching behaviour
case addToWorkingSet(Set<Data>)
case removeFromWorkingSet(Data)
case destinationsLoaded(requested: Set<Data>, records: [DestinationStore.Record])
```

Rules the bodies follow:
- Announce arm, normal mode only: after the own-destination check (:1550–1559) and before `announceVerdicts.resolve` (:1570), if `!state.workingSet.contains(packet.destinationHash)` return one `.run` that calls `destinationStore.ingest(AnnounceIngest(...))`. No state is written on that path.
- Normal mode: `announceCache` is not written (:1683, :1771).
- `.addToWorkingSet(hashes)`: insert the new ones. In normal mode also insert them into `loadingDestinations` and return one `.run` that awaits `destinationStore.load` and sends `.destinationsLoaded(requested: new, records:)`. In full-table mode, or when nothing is new, no effect.
- `.destinationsLoaded(requested, records)`: `requested` joins `workingSet` and leaves `loadingDestinations`; the known and learned parts go through the two restore helpers (drop expired and future-dated, never overwrite a fresher live row, merge the ratchet on its own terms, as :1360–1443 do today). In normal mode a record whose hash is not in the working set is ignored.
- `.removeFromWorkingSet(hash)`: remove from both sets; in normal mode set `learned[hash]`, `knownDestinations[hash]`, `announceBlobs[hash]` to nil.
- The `requestPath` helper (:1179) and `.send` (:2317) insert the destination into `workingSet`; in normal mode a hash that joins this way is loaded as `.addToWorkingSet` does.
- `.setTableMode(mode)` in this task only stores the mode.
- Every table write follows the stage 1 rule: copy out, change, assign once.

- [ ] **Step 1: Write the failing tests** in `WorkingSetTransportTests.swift`. Fixture `wsTransport(_ destinations: DestinationStore, now: LockIsolated<Date>, mode: Transport.TableMode = .workingSet) -> TestStoreOf<Transport>` (sets `$0.destinationStore`, `$0.transportDate`, sends `.interfaceConnected(InterfaceID("i1"))` then `.setTableMode(mode)`, exhaustivity off unless a test turns it on). `wsGatedStore()` returns a store whose `load` waits until the test calls `release()`.

```swift
@Test func workingSetAnAnnounceOutsideTheSetChangesNoStateAndReachesTheStore() async {
    store.exhaustivity = .on
    let before = store.state
    await store.send(.received(InterfaceID("i1"), a.raw))            // no state change expected, no action received
    await store.finish()
    #expect(store.state == before)                                   // verdict cache and arrival counts included
    #expect(await destinations.load([a.hash]).first?.learned?.announceEmitted == 100)
}
@Test func workingSetAnAnnounceInsideTheSetBehavesAsToday() async    // add a.hash; receives .delegate(.pathLearned), .delegate(.announceReceived);
                                                                     // state.learned[a.hash] != nil; store holds the saved record
@Test func workingSetOurOwnAnnounceEchoIsStillReported() async       // receives .delegate(.ownAnnounceEchoed)
@Test func workingSetAddingAHashLoadsItsRows() async {
    await store.send(.addToWorkingSet([a.hash]))
    #expect(store.state.loadingDestinations == [a.hash])
    #expect(store.state.rowsLoaded(for: a.hash) == false)
    await store.receive(\.destinationsLoaded)
    #expect(store.state.learned[a.hash]?.announceEmitted == 100)
    #expect(store.state.knownDestinations[a.hash]?.ratchet == R1)
    #expect(store.state.rowsLoaded(for: a.hash))
}
@Test func workingSetAddingAHashTheStoreDoesNotKnowStillFinishesLoading() async
                                                                     // rowsLoaded == true, learned[hash] == nil
@Test func workingSetAddingAHashInFullModeLoadsNothing() async       // mode .full: workingSet.contains, loadingDestinations.isEmpty
@Test func workingSetAnAnnounceDuringALoadKeepsTheNewerPathAndTheStoredRatchet() async {
    // stored: emitted 100, ratchet R1. Gated load. Add; receive an announce emitted 200 with no ratchet; release.
    #expect(store.state.learned[a.hash]?.announceEmitted == 200)
    #expect(store.state.knownDestinations[a.hash]?.ratchet == R1)
}
@Test func workingSetARequestedPathJoinsTheSetSoItsAnswerIsAccepted() async
                                                                     // .requestPath; workingSet.contains; the announce then gives .pathLearned
@Test func workingSetRemovingAHashDropsItsRowsAndLaterAnnouncesStayOut() async
@Test func workingSetTheAnnounceCacheIsNotKeptInNormalMode() async   // in-set announce: announceCache.isEmpty; same announce in .full: not empty
@Test func workingSetALoadedRecordForARemovedHashIsIgnored() async   // .destinationsLoaded(requested: [], records: [r]) in normal mode: learned[r.hash] == nil
```

- [ ] **Step 2: Run** `--filter workingSet`. Expected: does not compile.
- [ ] **Step 3: Implement** to the rules above. Factor the two restore arms into helpers first and run `--filter rehydrat` to confirm the existing restore tests still pass before adding anything.
- [ ] **Step 4: Run** `--filter workingSet`. Expected: 11 pass.
- [ ] **Step 5: Mutation batch**, all 11 fail: the announce gate is removed; `.addToWorkingSet` never loads and marks nothing as loading; `.destinationsLoaded` ignores `records` and applies unrequested records in normal mode; the restore helper overwrites a fresher live row and drops the stored ratchet; the `requestPath` helper does not insert; `.removeFromWorkingSet` leaves the rows; `announceCache` is written in normal mode and not in full mode; the own-destination check moves after the gate. Revert, re-run.
- [ ] **Step 6: Commit** in `LIB`: `feat(transport): normal mode, the working set, and loading a destination on demand`.

---

### Task 4: Switching modes, the full-table load, and the sliced sweep (library)

**Files:**
- Modify: `LIB/Sources/ReTiCATransport/Transport.swift` (`.setTableMode`, `.maintenanceTick` :2092–2137, constants near :2560), `LIB/Sources/ReTiCATransport/SplitDictionary.swift` (one internal accessor for a range of pieces)
- Test: `LIB/Tests/ReTiCATransportTests/TableModeTests.swift`

**Interfaces:**
- Consumes: Task 2's `loadPage`; Task 3's actions.
- Produces:

```swift
// Transport.State
public var fullTableLoading = false
var sweepCursor = 0
// Transport.Action
case fullTableLoadFinished
// Transport.Action.Delegate
case fullTableLoaded
// Transport
static let fullTableChunk = 64
static let sweepWholeTableLimit = 2_000
static let sweepPiecesPerTick = 16
```

Rules the bodies follow:
- `.setTableMode(.full)` from `.workingSet`: set the mode at once (announces take the state path from here), set `fullTableLoading`, and run one cancellable effect that pages `loadPage(after, Transport.fullTableChunk)` until a page is empty, sending `.destinationsLoaded(requested: [], records: page)` per page and `.fullTableLoadFinished` at the end. `.fullTableLoadFinished` clears the flag and sends `.delegate(.fullTableLoaded)`.
- `.setTableMode(.workingSet)` from `.full`: cancel that effect, clear the flag, and rebuild `learned`, `knownDestinations` and `announceBlobs` from the working set's members (cost follows the set, not the table); `announceCache` becomes empty.
- Setting the mode it already has does nothing.
- While `fullTableLoading`, `rowsLoaded(for:)` and `.addToWorkingSet` behave as in normal mode: a hash that joins the set is loaded by key, so a send during the full-table load is still decided after its rows arrive (Task 6 relies on this).
- A keyed load of more than `fullTableChunk` hashes arrives as several `.destinationsLoaded` actions of at most `fullTableChunk` requested hashes each, so no single reduce applies more than one chunk.
- `.maintenanceTick`: when `learned.count + knownDestinations.count > sweepWholeTableLimit`, the `learned`, `knownDestinations`, stale-ratchet, `announceBlobs` and `announceCache` passes visit `sweepPiecesPerTick` pieces starting at `sweepCursor`, which then advances modulo 256. Otherwise whole tables, as today. The other tables in the arm are untouched.

- [ ] **Step 1: Write the failing tests** in `TableModeTests.swift`.

```swift
@Test func tableModeTheDefaultIsFull()                               // Transport.State().tableMode == .full
@Test func tableModeSwitchingToFullLoadsEveryStoredRowInChunks() async {
    // 150 stored records; normal mode.
    await store.send(.setTableMode(.full))
    #expect(store.state.fullTableLoading)
    // receives .destinationsLoaded x3 (64, 64, 22 records, requested empty), .fullTableLoadFinished, .delegate(.fullTableLoaded)
    #expect(store.state.learned.count == 150)
    #expect(store.state.fullTableLoading == false)
}
@Test func tableModeAnAnnounceDuringTheFullLoadTakesTheStatePath() async   // gated loadPage; a stranger's announce gives .pathLearned
@Test func tableModeSwitchingBackDropsEverythingOutsideTheSet() async       // 150 rows, set {a, b}: Set(learned.keys) == [a, b]; same for known; announceCache.isEmpty
@Test func tableModeSwitchingBackDuringTheLoadStopsIt() async               // gated; switch back; release: learned.count == 0, no .fullTableLoaded received
@Test func tableModeSettingTheSameModeTwiceDoesNothing() async
@Test func tableModeAHashAddedDuringTheFullLoadIsLoadedByKey() async        // gated loadPage; add x: rowsLoaded(for: x) == false, then learned[x] != nil before the pages finish
@Test func tableModeALargeKeyedLoadArrivesInChunks() async                  // normal mode, add 150 hashes: three .destinationsLoaded, requested 64, 64, 22
@Test func tableModeALargeTableIsSweptInSlices() async {
    // 4 096 expired learned rows, 16 per piece.
    await store.send(.maintenanceTick)
    #expect(store.state.learned.count == 4_096 - 16 * 16)
    for _ in 0..<15 { await store.send(.maintenanceTick) }
    #expect(store.state.learned.isEmpty)
}
@Test func tableModeASmallTableIsSweptWhole() async                         // 100 expired rows: one tick empties it
```

- [ ] **Step 2: Run** `--filter tableMode`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter tableMode`, then `--filter maintenance` and `--filter expir` to confirm the existing sweep tests still pass. Expected: 10 new pass, no existing failure.
- [ ] **Step 5: Mutation batch**, all 10 fail: the default mode is `.workingSet`; the page loop stops after the first page and never sends `.fullTableLoadFinished`; the load is not cancellable; the drop pass keeps every row; a repeated mode restarts the load; a hash added during the full load is not loaded by key; a keyed load is sent as one action whatever its size; the cursor never advances; a small table is swept zero pieces per tick. Revert, re-run.
- [ ] **Step 6: Commit** in `LIB`: `feat(transport): mode switching, chunked full-table load, sliced sweep for large tables`.

---

### Task 5: A load fills the LXMF layer and releases waiting work (library)

**Files:**
- Modify: `LIB/Sources/ReTiCANode/LXMFNode.swift` (delegates near :581; `.rehydrateLearnedPeers` :1195–1235, whose body becomes a helper; the restore intercepts :1848–1883; the `.pathLearned` arm :1885–1951, whose hand-over tail becomes a helper), `LIB/Sources/ReTiCANode/TransportEndpoint.swift` (`openLink` :392)
- Test: `LIB/Tests/ReTiCANodeTests/WorkingSetLoadTests.swift`, `LIB/Tests/ReTiCANodeTests/WorkingSetNodeSupport.swift`

**Interfaces:**
- Consumes: Task 3's `.destinationsLoaded(requested:records:)`, `.addToWorkingSet`, `.removeFromWorkingSet`, `workingSet`; Task 4's `.setTableMode`.
- Produces:

```swift
// LXMFNode.Action.Delegate
/// Working-set destinations a load has just answered for: every requested hash, plus any other
/// record applied whose hash is in the working set. Sent after the rows are in state.
case destinationsLoaded(Set<Data>)
```

Rules the bodies follow (all in `LXMFNode`'s intercepts, which run after Transport's `Scope`):
- On `.endpoint(.transport(.destinationsLoaded(requested, records)))`, for each record Transport applied: the peer part is merged by the `.rehydrateLearnedPeers` rule (drop expired, never overwrite a newer live peer); a learned row that was kept gives `knownPaths.insert(hash)` and `restoreSenderIdentity`; a known row that was kept gives `restoreSenderIdentity`. Each table is copied out, changed and assigned once.
- `answered` = `requested` plus the applied records' hashes that are in the working set. For each, in hash order: when `state.endpoint.transport.learned[hash]` is non-nil send `.router(.learnedPath(destinationHash:))`, then `restampUnsentHandOvers` and `handOverWaitingSends`, in the `.concatenate` shape the `.pathLearned` arm uses. Last, when `answered` is non-empty, `.send(.delegate(.destinationsLoaded(answered)))`.
- On `.setTableMode(.workingSet)`: `learnedPeers`, `router.knownPaths` and `router.knownIdentities` keep only working-set members.
- On `.removeFromWorkingSet(hash)` in normal mode: the hash leaves those three tables.
- `TransportEndpoint.openLink` inserts the destination into `transport.workingSet` (loaded as Task 3's `.send` does).

- [ ] **Step 1: Write the failing tests** in `WorkingSetLoadTests.swift`. Fixtures in `WorkingSetNodeSupport.swift`: `wsNode(_ destinations: DestinationStore, mode: Transport.TableMode = .workingSet) -> TestStoreOf<LXMFNode>` (modelled on `makeNode` in `DestinationPeerSaveTests.swift`, exhaustivity off), `wsDeliveryRecord(of: Identity, name: String? = "Alice", stampCost: Double? = 8, ratchet: Data? = nil, path: Bool = true, at: Date = wsT0) -> DestinationStore.Record`, `wsDeliveryAnnounce(of:stampCost:emitted:) -> Data`, and `wsGatedStore()` (the node test target cannot see Task 3's copy).

```swift
@Test func nodeLoadALoadedDeliveryPeerFillsEveryTable() async {
    await store.send(.endpoint(.transport(.addToWorkingSet([h]))))
    await store.receive(\.delegate.destinationsLoaded)
    #expect(store.state.learnedPeers[h]?.stampCost == 8)
    #expect(store.state.learnedPeers[h]?.displayName == "Alice")
    #expect(store.state.router.knownPaths.contains(h))
    #expect(store.state.router.knownIdentities[h]?.publicKey == peer.publicKey)
}
@Test func nodeLoadAKnownRowWithoutAPathStillRestoresTheSenderIdentity() async   // path: false: knownIdentities[h] != nil, !knownPaths.contains(h)
@Test func nodeLoadAnUnknownHashStillReportsTheLoad() async                      // empty store: delegate carries [h]; the three tables stay empty
@Test func nodeLoadAnExpiredPeerRowIsNotRestored() async                         // peer row 46 days old: learnedPeers[h] == nil
@Test func nodeLoadAPeerHeardDuringTheLoadIsNotOverwritten() async               // gated; live announce cost 4, stored older cost 8: stampCost == 4
@Test func nodeLoadAChunkReleasesAParkedSend() async {
    // normal mode, empty store: a send to x parks. Then the store learns x and the full tables load.
    await destinations.save([wsDeliveryRecord(of: x)])
    await store.send(.endpoint(.transport(.setTableMode(.full))))
    await store.receive(\.router.learnedPath)
    #expect(store.state.router.waitingForPeerCost[xHash] == nil)
}
@Test func nodeLoadAChunkRecordOutsideTheSetIsAppliedButNotReported() async      // full-table load: learnedPeers[stranger] != nil; no delegate names it
@Test func nodeLoadSwitchingToNormalModeKeepsOnlyTheSet() async                  // learnedPeers, knownPaths, knownIdentities keys == the set
@Test func nodeLoadRemovingAPeerDropsItFromEveryTable() async
@Test func nodeLoadOpeningALinkAddsTheDestinationToTheSet() async                // .endpoint(.openLink): transport.workingSet.contains(h)
```

- [ ] **Step 2: Run** `swift test --package-path LIB --scratch-path LIBBUILD --filter nodeLoad`. Expected: does not compile.
- [ ] **Step 3: Implement.** Factor the two helpers first and run `--filter rehydrat` and `--filter pathLearned` to confirm the existing tests still pass before adding the new arms.
- [ ] **Step 4: Run** `--filter nodeLoad`. Expected: 10 pass.
- [ ] **Step 5: Mutation batch**, all 10 fail: the intercept skips the peer parts, `knownPaths` and `restoreSenderIdentity`; the peer helper keeps expired rows and overwrites a newer live peer; no hand-over is sent; the delegate is sent for every applied record and never for a requested hash without a record; the mode switch and the removal leave the three tables alone; `openLink` does not insert. Revert, re-run.
- [ ] **Step 6: Commit** in `LIB`: `feat(lxmf): a destination load fills peers and sender identities and releases waiting sends`.

---

### Task 6: Decide after the load, validate after the load (library)

**Files:**
- Create: `LIB/Sources/ReTiCANode/LoadGate.swift`
- Modify: `LIB/Sources/ReTiCANode/LXMFNode.swift` (state; `body` :1126), `LIB/Sources/ReTiCANode/LXMFRouter.swift` (one helper beside `.received` :1327)
- Test: `LIB/Tests/ReTiCANodeTests/LoadGateTests.swift`, `LIB/Tests/ReTiCANodeTests/ValidateAfterLoadTests.swift`

**Interfaces:**
- Consumes: Task 3's `rowsLoaded(for:)`, `.addToWorkingSet`, `.destinationsLoaded`; Task 5's fill of the LXMF tables on the same action; `Transport.State.reachableLearned(_:)`.
- Produces:

```swift
// LXMFNode.State
public var heldForLoad: [Data: [LXMFNode.Action]] = [:]
// LXMFNode
static let heldInboundLimit = 64
static func loadDependency(of action: Action, in state: State) -> Data?
var core: some ReducerOf<Self>                      // today's body, unchanged
var body: some ReducerOf<Self> { LoadGate { core } }
// LXMFRouter
static func sender(of action: Action) -> Data?      // the sender of an inbound .received; nil otherwise
// LoadGate.swift
struct LoadGate<Base: Reducer<LXMFNode.State, LXMFNode.Action>>: Reducer {
    init(@ReducerBuilder<LXMFNode.State, LXMFNode.Action> _ base: () -> Base)
}
```

Rules the bodies follow:
- `loadDependency` answers for: `.send`, `.sendMessage`, `.sendViaPropagation` (the recipient); `.setPropagationNode` (the node); `.syncFromPropagationNode` (the outbound node); `.endpoint(.send / .openLink / .openOwnedLink / .requestPath / .requestPathOn)`; `.endpoint(.transport(.send / .requestPath / .requestPathOn))`; `.router(.send(message:desiredMethod:))`; `.router(.received)` (through `LXMFRouter.sender(of:)`). It is nil for everything else and for our own destinations.
- For an action with dependency `hash`: when a queue for `hash` exists, append and return `.none`; else when `rowsLoaded(for: hash)`, run the base; else start the queue with the action and return the base's effect for `.endpoint(.transport(.addToWorkingSet([hash])))`. The base does not see a held action.
- An inbound message that would be held when `heldInboundLimit` inbound messages are already held goes to the base at once.
- On `.endpoint(.transport(.destinationsLoaded(requested, _)))`: the base runs first (Tasks 3 and 5 fill the tables); then, for each requested hash in byte order, its queue is removed and each action runs through the base in order, inside this reduce, with the effects merged. A held path request (any of the four forms) is skipped when `state.endpoint.transport.reachableLearned(hash)` is non-nil.
- A removal that crosses an in-flight load loses: the load re-adds the hash and releases its queue.
- In full-table mode with no load running `rowsLoaded` is always true, so nothing is held.

- [ ] **Step 1: Write the failing tests.** Both files use Task 5's fixtures.

```swift
// LoadGateTests.swift
@Test func loadGateASendToAStoredContactGoesOutWithoutAPathRequest() async {
    // store: x with a path, ratchet R1, stamp cost 8. Gated load.
    await store.send(.send(message))
    #expect(store.state.heldForLoad[xHash]?.count == 1)
    release()
    await store.receive(\.delegate.destinationsLoaded)
    #expect(store.state.heldForLoad.isEmpty)
    #expect(store.state.endpoint.transport.pathRequests[xHash] == nil)
    #expect(store.state.router.waitingForPeerCost[xHash] == nil)
    // the packet sent on i1 carries a stamp of value >= 8 and decrypts with x's ratchet key
}
@Test func loadGateTwoSendsToOneDestinationKeepTheirOrder() async
@Test func loadGateASendToADestinationTheStoreDoesNotKnowProceedsAsToday() async   // empty store: after the load, a path request for x is out and the send is parked
@Test func loadGateAHeldPathRequestIsDroppedWhenTheLoadBringsAPath() async         // pathRequests[x] == nil; heldForLoad.isEmpty
@Test func loadGateAHeldPathRequestGoesOutWhenTheStoreHasNoPath() async            // known row only: pathRequests[x] != nil
@Test func loadGateAnOpenLinkWaitsForTheLoad() async                               // no link request packet before release; one after
@Test func loadGateAViaPropagationSendToAStoredRecipientIsNotDropped() async
@Test func loadGateNothingIsHeldInFullMode() async                                 // mode .full: heldForLoad.isEmpty after the send
@Test func loadGateALoadedDestinationIsNotHeldAgain() async
@Test func loadGateAMessagePastTheHoldLimitIsDeliveredAtOnce() async {
    // gated; 64 messages from 64 unloaded senders are held; the 65th arrives.
    // receives .delegate(.messageReceived) for the 65th with signatureValidated == false
    #expect(store.state.heldForLoad.values.map(\.count).reduce(0, +) == 64)
}

// ValidateAfterLoadTests.swift
@Test func validateAfterLoadAFirstMessageFromAStoredSenderArrivesValidated() async {
    await store.send(.router(.received(.opportunistic, ownHash, payload)))         // sender only in the store
    // receives .delegate(.messageReceived) with signatureValidated == true; the message's stamp ticket is kept
}
@Test func validateAfterLoadASenderWithOnlyAKnownRowStillValidates() async
@Test func validateAfterLoadASenderTheStoreDoesNotKnowArrivesUnvalidatedAsToday() async
@Test func validateAfterLoadTwoMessagesFromOneSenderKeepTheirOrder() async
@Test func validateAfterLoadADuplicateHeldBehindTheFirstCopyIsStillCaught() async  // one .messageReceived
@Test func validateAfterLoadAForgedMessageFromAStoredSenderIsRejected() async      // rejected as .badSignature, as LXMFForgeryTests expect today
```

- [ ] **Step 2: Run** `--filter loadGate`, then `--filter validateAfterLoad`. Expected: neither compiles.
- [ ] **Step 3: Implement.** Then grep `LIB/Sources/ReTiCANode/LXMFServiceNode.swift` for parent arms that match a gated action and record each in `NOTES/progress.md`. An arm whose work depends on the decision the gate now defers is a stop-and-report, not something to patch.
- [ ] **Step 4: Run** both filters. Expected: 16 pass.
- [ ] **Step 5: Mutation batches.** First batch, all 16 fail: the gate also holds in full-table mode; the hold limit is ignored; when a load lands the queue is neither run nor removed. Revert, re-run. Second batch (the first hides these), the tests named for them fail: the queue runs in reverse; a held path request is never skipped; `loadDependency` is nil for `.router(.received)`. Revert, re-run, 16 pass.
- [ ] **Step 6: Full library run** with `--no-parallel` to `NOTES/task6-library-full.log`. Expected: the Task 1 baseline plus 59 new tests, no failure apart from the named flake. `git -C LIB diff --stat main -- Tests` lists only added files.
- [ ] **Step 7: Commit** in `LIB`: `feat(lxmf): hold sends, links, path requests and inbound messages until the destination's rows load`.

---

### Task 7: The app's store ingests announces and pages (app)

**Files:**
- Modify: `SRC/DestinationStoreDatabase.swift` (tuning :60; the buffer actor; the `.database` factory), `SRC/Database.swift` (one migration after `createPendingGroupPosts`)
- Test: `TESTS/DestinationIngestTests.swift`; `TESTS/DatabasePoolTests.swift` (one test added); `TESTS/DestinationStoreSupport.swift` (`destinationTestAnnounce` gains `emitted:` and `ratchet:` parameters with defaults that keep today's bytes)

**Interfaces:**
- Consumes: Task 2's `AnnounceIngest.rows(for:stored:)` and the six-label `DestinationStore` init.
- Produces: `DestinationStoreTuning.ingestLimit = 2_000`; migration `addDestinationRecencyIndexes` creating `learnedPeerRows_learnedAt`, `learnedDestinationRows_learnedAt`, `knownDestinationRows_lastHeard`; `DestinationStore.database(_:traceURL:)` now supplies `ingest` and `loadPage`.

Rules the bodies follow:
- `ingest` appends to a pending list in arrival order and starts the flush timer. At `ingestLimit` the new announce is dropped and `ingestDropped` counts it.
- A flush writes the pending saves first, then the ingests in batches of `batchSize`: one read of the stored records for the batch's hashes; then, outside any transaction, `AnnounceIngest.rows(for:stored:)` per announce in order, folding each result into the batch's own copy so a later announce for the same hash sees the earlier one; then one write transaction. A nil result counts `rejected`.
- `loadPage(after, limit)` flushes, reads the union of the three tables' keys above `after` in ascending order (lowercase hex order is byte order) and builds the records as `load` does. A failed read answers `[]`, as a failed `load` does.
- The trace line gains `ingested=… rejected=… ingestDropped=…`.

- [ ] **Step 1: Write the failing tests** in `DestinationIngestTests.swift`, on an in-memory `DatabaseQueue` as the stage 2 store tests are.

```swift
@Test func destinationIngestAnAnnounceIsStoredInAllThreeTables() async throws {
    await store.ingest(ingest(of: peer))
    await store.flush()
    let saved = try await savedDestinations(db)
    #expect(saved.learned == [hex] && saved.known == [hex] && saved.peers == [hex])
}
@Test func destinationIngestABadSignatureIsNotStored() async throws
@Test func destinationIngestAnOlderAnnounceDoesNotReplaceTheStoredPath() async throws   // emitted 200 then 100: stored announceEmitted == 200
@Test func destinationIngestTwoAnnouncesInOneBatchSeeEachOther() async throws           // emitted 200 then 100 before one flush: 200
@Test func destinationIngestAStoredRatchetSurvivesAnAnnounceWithoutOne() async throws
@Test func destinationIngestTheBufferDropsTheNewestWhenFull() async throws              // limit 3, 5 peers: the first 3 are stored
@Test func destinationIngestLoadPageWalksTheUnionOfTheThreeTables() async throws        // a: known only, b: learned only, c: peer only; pages of 2: [a, b], [c], []
@Test func destinationIngestAFailedLoadAnswersEmpty() async throws {
    try await db.write { try $0.execute(sql: "DROP TABLE learnedDestinationRows") }
    #expect(await store.load([hash]) == [])
    #expect(await store.loadPage(nil, 10) == [])
}
@Test func destinationIngestTheTraceLineCountsIngests() async throws                    // two valid, one forged: the line contains "ingested=2 rejected=1"
@Test func destinationIngestTheRecencyIndexesExist() async throws                       // sqlite_master holds the three index names
// DatabasePoolTests.swift, beside databasePoolAReadCompletesWhileAWriteIsOpen (:67)
@Test func destinationIngestAReadCompletesWhileAnIngestBatchIsOpen() async throws
```

- [ ] **Step 2: Run** `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter destinationIngest`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter destinationIngest`, then `--filter databasePool` and `--filter destinationStore`. Expected: 11 new pass, no existing failure.
- [ ] **Step 5: Mutation batch**, all 11 fail: an ingest is written as parsed, with no validation, no recency rule, and the ratchet cleared when the announce has none; the peer part is never written; stored records are read once per flush and results are never folded in; `ingestLimit` is ignored; `loadPage` reads only the learned table and ignores `after`; a failed `load` or `loadPage` answers one empty record per hash asked; the counters are not incremented; the migration creates no index; the on-disk database opens as a `DatabaseQueue`. Revert, re-run.
- [ ] **Step 6: Commit** in `APP`: `feat(store): ingest announces off the main thread, page the stored rows, recency indexes`.

---

### Task 8: Peers of interest and the narrowed reactions (app)

Below, `T(x)` stands for `.node(.client(.endpoint(.transport(x))))`.

**Files:**
- Create: `SRC/WorkingSetBuilder.swift`
- Modify: `SRC/AppFeature.swift` (state near :404; the `.onLaunch` chain :1397, one effect added directly before the known restore; `.interfaceConnected` :1863; the `.pathLearned` arm :2699–2708; `recheckUnverified` :3894–3945; `seedReachablePeers` :4906–4919), `SRC/UnverifiedRecheck.swift`
- Test: `TESTS/NarrowedReactionsTests.swift`

**Interfaces:**
- Consumes: Task 3's `T(.addToWorkingSet)`; Task 5's `.node(.client(.delegate(.destinationsLoaded(Set<Data>))))`.
- Produces:

```swift
enum WorkingSetBuilder {
    /// Every peer the database ties us to, as lowercase hex (the sources are listed under "Our calls").
    static func storedPeers(_ db: Database) throws -> Set<String>
    /// The effective propagation node, the static peers and the push hub.
    static func serviceAddresses(_ state: AppFeature.State) -> Set<String>
}
// AppFeature.State
public var peersOfInterest: Set<String> = []
// AppFeature.Action
case peersOfInterestLoaded(Set<String>)   // launch only: sets the set, nothing else
case watchPeers(Set<String>)              // adds the new ones and sends T(.addToWorkingSet) for them
// UnverifiedRecheck
static func pendingPeers(_ database: any DatabaseReader, among senders: [String]) async throws -> [String]
// AppFeature
static func seedReachablePeers(_ state: inout State)   // was seedReachablePeers(_:from:)
```

Rules the bodies follow:
- Launch: one `.run` directly before the known restore reads `storedPeers`, unions the `serviceAddresses` captured when the effect is built, then `await send(.peersOfInterestLoaded(peers))` and `await send(T(.addToWorkingSet(hashes)))`. A failed read gives the service addresses alone. `.peersOfInterestLoaded` only sets state, because an awaited send returns before the effects that action returned have run. (The app is still in full-table mode here, so the add loads nothing; Task 10 replaces the second send with the keyed load.)
- The `.pathLearned` arm returns `.none` for a peer outside `peersOfInterest`.
- `reachablePeers` gains only peers of interest. `seedReachablePeers` walks `peersOfInterest` and inserts those whose `reachableLearned` is non-nil; it no longer walks the path table.
- On `.node(.client(.delegate(.destinationsLoaded(hashes))))`: for the hashes in `peersOfInterest`, insert the reachable ones into `reachablePeers`, run `groupDispatchEffect` for them, and run `recheckUnverified` for all of them.
- `recheckUnverified` takes the identity from `endpoint.recall(destinationHash:)` (learned or known row), and its effect asks `pendingPeers(_:among:)` only for the peers being checked.

- [ ] **Step 1: Write the failing tests** in `NarrowedReactionsTests.swift`.

```swift
@Test func narrowedTheStoredPeersCoverEverySource() async throws {
    // rows: messages.peerHex a, contactLinks b, groupMembers c, chatGroups.creatorHex d,
    // groupDeliveries.memberHex e (waiting), an unverified packet from f, ticketRows g
    #expect(try await db.read { try WorkingSetBuilder.storedPeers($0) } == [a, b, c, d, e, f, g])
}
@Test func narrowedTheServiceAddressesAreThePropagationNodeStaticPeersAndPushHub()
@Test func narrowedTheLaunchRecordsThePeersOfInterestAndAddsThemToTheWorkingSet() async   // peersOfInterest == stored + service; transport.workingSet holds their hashes
@Test func narrowedAStrangersPathDoesNoConversationWork() async     // exhaustive: after .pathLearned for a stranger, no action received, reachablePeers unchanged
@Test func narrowedAWatchedPeersPathMarksThemReachable() async
@Test func narrowedConnectingSeedsReachabilityFromThePeersOfInterestOnly() async          // 2 watched + 50 strangers with paths: reachablePeers.count == 2
@Test func narrowedALoadedPeerWithAPathBecomesReachable() async
@Test func narrowedALoadedPeerReleasesItsWaitingGroupCopies() async
@Test func narrowedAnUnverifiedMessageIsRecheckedWhenItsSendersRowsLoad() async           // the stored packet becomes a verified message
@Test func narrowedASenderWithAKnownRowAndNoPathIsRechecked() async
@Test func narrowedTheRecheckReadsOnlyTheSendersInQuestion() async throws                 // pendingPeers(db, among: [a]) == [a] with unverified packets from a and b
```

- [ ] **Step 2: Run** `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter narrowed`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter narrowed`. Expected: 11 pass.
- [ ] **Step 5: Mutation batch**, all 11 fail: `storedPeers` returns message peers only; `serviceAddresses` omits the push hub; the launch effect is removed; the `.pathLearned` guard is inverted; `seedReachablePeers` walks the path table again; the `.destinationsLoaded` arm returns `.none`; `recheckUnverified` reads the learned row only; `pendingPeers(_:among:)` ignores `among`. Revert, re-run.
- [ ] **Step 6: Triage.** Full app package run to `NOTES/task8-app-full.log`. An existing test that expected conversation work for a peer it never made of interest is fixed the way the app behaves: open the conversation or add the contact first. No production change is made to keep an old test passing. A test that shows a real loss of behaviour is a stop-and-report. List every changed test in `NOTES/progress.md`.
- [ ] **Step 7: Commit** in `APP`: `feat(app): peers of interest; announce reactions only for them; recheck on load`.

---

### Task 9: Joining and leaving the set (app)

**Files:**
- Modify: `SRC/AppFeature.swift` (`.openConversation` :2033, `.deleteConversation` :2088, `.groupRosterChanged` :2302, `.scannedContactKey` :2311–2327, `.startConversation` :2329, the `.messageReceived` arm :2725, `.announceRowTapped` :3343–3356, the contact-links-loaded arm, and one `.onChange` on the top-level `Reduce`)
- Test: `TESTS/PeersOfInterestTests.swift`

**Interfaces:**
- Consumes: Task 8's `.watchPeers`, `peersOfInterest`, `WorkingSetBuilder`; Task 3's `rowsLoaded(for:)`, `T(.removeFromWorkingSet)`; Task 5's delegate.
- Produces:

```swift
// AppFeature.Action
case unwatchPeer(String)   // leaves peersOfInterest and reachablePeers; sends T(.removeFromWorkingSet)
// AppFeature.State
var scannedKeysAwaitingLoad: [String: /* the payload type of .scannedContactKey */] = [:]
var keyLookupsAwaitingLoad: Set<String> = []
```

Rules the bodies follow:
- `.watchPeers` is sent from: `.openConversation`, `.startConversation`, `.scannedContactKey`, `.announceRowTapped`, `.groupRosterChanged` (members and creator read from the database in the effect), `.messageReceived` when the sender is not in the set, the contact-links-loaded arm, and `.onChange(of: { WorkingSetBuilder.serviceAddresses($0) })`.
- `.scannedContactKey`: when `rowsLoaded(for: hash)`, today's body runs. Otherwise the contact waits in `scannedKeysAwaitingLoad` and today's body runs when the `.destinationsLoaded` delegate names the hash, so a scanned key never overwrites a stored ratchet or app data it has not seen.
- `.announceRowTapped`: the key comes from `endpoint.recall(destinationHash:)`. When the rows are not loaded the hex waits in `keyLookupsAwaitingLoad`, and the answer (`.received`, or `.failed(reason: "key unknown (no announce heard)")`) is written when the delegate names the hash.
- `.deleteConversation` of a 1:1 chat: after the delete, the effect reads `storedPeers` again and sends `.unwatchPeer(hex)` only when the peer is in neither that set nor `serviceAddresses`. Deleting a group unwatches nobody.

- [ ] **Step 1: Write the failing tests** in `PeersOfInterestTests.swift`.

```swift
@Test func interestOpeningAConversationWatchesThePeer() async        // peersOfInterest.contains(a); transport.workingSet.contains(hashA)
@Test func interestStartingAConversationWatchesThePeer() async
@Test func interestAMessageFromANewSenderWatchesThem() async
@Test func interestARosterChangeWatchesTheMembersAndCreator() async
@Test func interestLoadedContactLinksAreWatched() async
@Test func interestSettingAPropagationNodeWatchesIt() async
@Test func interestAScannedKeyDoesNotOverwriteAStoredPeer() async throws {
    // normal mode; the store holds x with ratchet R1 and app data; x is not in state. Scan x's key.
    // after the load and a flush:
    #expect(await destinations.load([x]).first?.known?.ratchet == R1)
    #expect(await destinations.load([x]).first?.known?.appData != nil)
    #expect(store.state.scannedKeysAwaitingLoad.isEmpty)
}
@Test func interestAScannedKeyForAnUnknownPeerIsSavedAfterTheLoad() async throws
@Test func interestATappedRowShowsTheStoredKey() async               // normal mode, x only in the store: the row ends .received
@Test func interestATappedRowForAnUnknownPeerWaitsThenSaysTheKeyIsUnknown() async
@Test func interestDeletingAChatKeepsAPeerStillInAGroup() async {
    // a has a 1:1 chat and is a member of a group; delete the 1:1 chat.
    #expect(store.state.peersOfInterest.contains(a))
    #expect(store.state.node.client.endpoint.transport.workingSet.contains(hashA))
}
@Test func interestDeletingTheOnlyTieRemovesThePeer() async          // neither set contains them
```

- [ ] **Step 2: Run** `--filter interest`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter interest`, then `--filter narrowed`. Expected: 12 new pass, Task 8's 11 still pass.
- [ ] **Step 5: Mutation batch**, all 12 fail: none of the eight places sends `.watchPeers`; when a scanned key's load lands the `recall` check is inverted; a tapped row answers at once from the learned table; the delete's still-of-interest check is inverted. Revert, re-run.
- [ ] **Step 6: Commit** in `APP`: `feat(app): peers join the working set when they matter and leave with their last tie`.

---

### Task 10: Launch without restores, the propagation gate, mode switching (app)

**Files:**
- Modify: `SRC/AppFeature.swift` (state near :433–503; `.onLaunch` :1318–1530; `.interfaceConnected` :1957; `.setNodeMode` :3193; `.setRelayMode` :3197–3224; `.rehydratePropagationStore` :3481–3493; the app-level `.rehydrateLearnedPeers` and `.rehydrateLearnedDestinations` :3516–3562, deleted), `SRC/SlowReduceTrace.swift` only if its labels are an explicit table (add `transport.destinationsLoaded`, `transport.setTableMode`)
- Test: `TESTS/WorkingSetLaunchTests.swift`; `TESTS/LaunchScaleTests.swift` (two restore tests replaced by one); the four other test sends of the deleted actions (`UnverifiedSenderTests` 2, `ContactLinkTests` 1, `AppFeatureTests` 1) repointed at `T(.destinationsLoaded(requested:records:))`

**Interfaces:**
- Consumes: Tasks 3–6 (mode, keyed load, `Transport.fullTableChunk`, `T(.delegate(.fullTableLoaded))`); Task 7's store; Task 8's launch effect and `.peersOfInterestLoaded`.
- Produces: `AppFeature.State.awaitingFullTables = false`, `propagationStoreRead = false`.

Rules the bodies follow:
- `.onLaunch` sends `T(.setTableMode(.workingSet))` first. Task 8's effect now runs the store's expiry, reads the peers, awaits `destinationStore.load(hashes)`, then `await send(.peersOfInterestLoaded(peers))` and one awaited `T(.destinationsLoaded(requested:records:))` per `Transport.fullTableChunk` hashes, all ahead of `.endpoint(.start)`.
- Removed from launch: the known, learned and learned-peer restores and the launch's `_recheckUnverified` (Task 8's delegate arm does that work). The ticket and dedup restores stay.
- Propagation: launch no longer reads the propagation store or the propagation-node peer rows. It sends `.setAutopeer` and `.setStaticPeers` directly, and `awaitingPeeringRehydrate` is false unless node mode is on.
- Relay or node mode on at launch: `awaitingFullTables = true` and `T(.setTableMode(.full))` goes out beside `.endpoint(.start)`. On `T(.delegate(.fullTableLoaded))`: clear the flag; if node mode is on and `!propagationStoreRead`, read the propagation store (node mode starts through `.rehydratePropagationStore`, as today); if relay is on and an interface is connected, enable relay as `.interfaceConnected` does. `.interfaceConnected` enables neither while `awaitingFullTables`.
- `.setRelayMode(true)` or `.setNodeMode(true)` in normal mode: persist the setting, set `awaitingFullTables`, send `T(.setTableMode(.full))`, and enable after `.fullTableLoaded`. In full-table mode with no load running: as today, with the propagation read first if it has not happened.
- Turning one off: as today; when neither is left on, `T(.setTableMode(.workingSet))` and `awaitingFullTables = false`.

- [ ] **Step 1: Write the failing tests** in `WorkingSetLaunchTests.swift`. Fixture `seedDestinations(_ db: any DatabaseWriter, contacts: [Identity], strangers: Int)` writes a learned, known and peer row for each and a message row for each contact.

```swift
@Test func wsLaunchOnlyTheWorkingSetEntersState() async throws {
    // 3 contacts, 500 strangers
    #expect(transport.tableMode == .workingSet)
    #expect(Set(transport.learned.keys) == contactHashes)
    #expect(transport.knownDestinations.count == 3)
    #expect(store.state.node.client.learnedPeers.count == 3)
}
@Test func wsLaunchContactsRowsAreInPlaceBeforeTheNodeStarts() async throws          // at the .endpoint(.start) action, learned already holds the contacts
@Test func wsLaunchAContactsRatchetAndStampCostAreReadyForTheFirstSend() async throws // send straight after launch: no path request, stamp >= the stored cost
@Test func wsLaunchAnUnverifiedMessageIsRecheckedFromTheLoadedRows() async throws
@Test func wsLaunchAStrangersAnnounceIsStoredAndStaysOutOfState() async throws       // learned.count stays 3; savedDestinations(db).learned contains the stranger
@Test func wsLaunchAFirstMessageFromAStoredStrangerArrivesVerifiedWithItsName() async throws
                                                                                     // not unverified; the carried name and disappearing timer are applied
@Test func wsLaunchAGroupInviteFromAStoredStrangerIsApplied() async throws           // the group exists after the message
@Test func wsLaunchThePropagationStoreIsNotReadWithNodeModeOff() async throws
@Test func wsLaunchWithRelayOnTheFullTablesLoadBeforeRelayStarts() async throws {
    // gated loadPage: while waiting
    #expect(transport.transportIdentity == nil)
    // after T(.delegate(.fullTableLoaded))
    #expect(transport.learned.count == 503)
    #expect(transport.transportIdentity != nil)
}
@Test func wsLaunchWithNodeModeOnThePropagationStoreIsReadAfterTheFullTables() async throws
@Test func wsLaunchTurningRelayOnLoadsTheFullTablesFirst() async throws
@Test func wsLaunchTurningNodeModeOnReadsThePropagationStoreOnce() async throws      // on, off, on: one read
@Test func wsLaunchTurningTheLastModeOffDropsTheStrangers() async throws             // learned.count back to 3
// LaunchScaleTests.swift, replacing seedingTheSendGateFromALargePathTableIsLinear and
// restoringSenderIdentitiesFromALargePathTableIsLinear
@Test func wsLaunchWithALargeDatabaseLoadsOnlyTheWorkingSet() async throws           // 40 000 rows per table, 5 contacts: the three counts == 5
```

- [ ] **Step 2: Run** `--filter wsLaunch`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter wsLaunch`, then `--filter narrowed` and `--filter interest`. Expected: 14 new pass, the earlier sets still pass.
- [ ] **Step 5: Mutation batch**, all 14 fail: the launch never sets normal mode and loads nothing (the peers are still recorded) and `.endpoint(.start)` goes first; the propagation store is read at every launch and at every `.setNodeMode(true)`; relay and node mode are enabled without waiting for `.fullTableLoaded`; turning the last mode off leaves the table mode alone. Revert, re-run.
- [ ] **Step 6: Triage.** Full app package run to `NOTES/task10-app-full.log`, with Task 8's rule. A test that read a stranger's row from state after an announce now reads it from the store (`savedDestinations`) or makes the stranger of interest first. Known case: `AppWorld.createGroup(fromAnnounces:)` (`AppWorld.swift:2246`). List every changed test in `NOTES/progress.md`.
- [ ] **Step 7: Commit** in `APP`: `feat(app): launch loads only the working set; full tables and the propagation store only for relay and node mode`.

---

### Task 11: The Announces sheet and the member picker read a query (app)

**Files:**
- Create: `SRC/AnnounceListClient.swift`
- Modify: `SRC/AnnounceList.swift`, `SRC/AppFeature.swift` (state, four actions), `APP/ReTiCAMsgr/AnnounceListView.swift`, `APP/ReTiCAMsgr/GroupViews.swift:23–39`, `APP/ReTiCAMsgr/AppRuntime.swift` (install the client)
- Test: `TESTS/AnnounceQueryTests.swift`; `TESTS/AnnounceListTests.swift` (helpers and call sites move to the new input; every assertion stays)

**Interfaces:**
- Consumes: Task 7's `learnedPeerRows_learnedAt` index.
- Produces:

```swift
extension AnnounceList {
    public struct Stored: Equatable, Sendable { public var hex: String; public var announcedName: String?; public var learnedAt: Date }
    public struct Source: Equatable, Sendable {
        public var rows: [Stored]; public var contactNames: [String: String]; public var blocked: Set<String>
    }
    public init(from source: Source, order: Order, search: String, rowLimit: Int)   // replaces init(from state:…), same defaults
    /// The page without the rows whose hex is in `hexes` (the member picker's view of it); the "more" counts are unchanged.
    public func excluding(_ hexes: Set<String>) -> AnnounceList
}
extension AnnounceList.Order { public init(of source: AnnounceList.Source) }

public struct AnnounceListClient: Sendable {
    public var open: @Sendable (_ contactNames: [String: String], _ search: String) async -> AnnounceList   // freezes the order
    public var page: @Sendable (_ contactNames: [String: String], _ search: String) async -> AnnounceList   // keeps it
    public var close: @Sendable () async -> Void
    public static func database(_ database: any DatabaseReader) -> AnnounceListClient
}
// AppFeature.State
public var announcePage: AnnounceList?   // nil until the first page is in
public var announceSearch = ""
// AppFeature.Action
case announcesOpened, announcesClosed, announceSearchChanged(String), announcePageLoaded(AnnounceList)
```

Rules the bodies follow:
- The client's actor holds the session's `Order`. Each call reads `learnedPeerRows` (hex, name, `learnedAt`) and `blockedPeers` in one read and runs `AnnounceList`'s existing logic off the main thread. Matching is done in Swift (`localizedCaseInsensitiveContains` on both names, substring on the address); no `LIKE`.
- `.announcesOpened` starts one cancellable effect: `open`, then `page` every 2 s on `continuousClock`. `.announceSearchChanged` stores the text and restarts the effect with an immediate `page`. `.announcesClosed` cancels it, calls `close` and clears both fields.
- `AnnounceListView` renders `store.announcePage`, shows a `ProgressView` while it is nil (never "No One Yet"), and sends the actions from `.task`, `.onDisappear` and the search binding.
- The member picker renders `announcePage.excluding(members)`, with `.searchable` and the same "more" line. Its rows keep `.frame(maxWidth: .infinity, alignment: .leading)` and `.contentShape(Rectangle())`.
- `AnnounceList` gains `Sendable` if it lacks it.

- [ ] **Step 1: Write the failing tests** in `AnnounceQueryTests.swift`, and move `AnnounceListTests.swift`'s helpers to build an `AnnounceList.Source`.

```swift
@Test func announceQueryThePageListsStoredPeersNewestFirst() async throws   // three learnedPeerRows: hexes in learnedAt-descending order
@Test func announceQueryBlockedPeersAreLeftOut() async throws
@Test func announceQueryOnly200AreShownAndTheRestCounted() async throws     // 230 rows: 200 shown, the "more not shown" count is 30
@Test func announceQueryAPeerHeardLaterGoesToTheBottom() async throws       // open, insert a row, page: the new hex is last
@Test func announceQueryAnOpenListKeepsItsOrderWhenAPeerIsHeardAgain() async throws
@Test func announceQuerySearchMatchesContactNameAnnouncedNameAndAddress() async throws
                                                                            // "ALI" finds "alice"; "0a0b" finds the address; "%" finds only a name containing "%"
@Test func announceQueryOpeningShowsNoEmptyStateUntilThePageArrives() async // after .announcesOpened and before the page: announcePage == nil
@Test func announceQueryTheSheetRefreshesEveryTwoSeconds() async            // TestClock: advance 2 s, a second .announcePageLoaded
@Test func announceQueryASearchChangeRefreshesAtOnce() async                // no clock advance needed
@Test func announceQueryClosingStopsTheRefresh() async                      // advance 10 s after .announcesClosed: nothing received; both fields cleared
@Test func announceQueryThePickerPageLeavesOutExistingMembers() async throws // page of a, b, c excluding [b]: hexes == [a, c]
```

- [ ] **Step 2: Run** `--filter announceQuery`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter announceQuery`, then `--filter announceList`. Expected: 11 new pass, every existing `AnnounceListTests` assertion still passes.
- [ ] **Step 5: Mutation batch**, all 11 fail: the client keeps blocked peers, sorts oldest first, applies no row limit, rebuilds the order on every `page`, and matches the announced name only and case-sensitively; `excluding` returns the page unchanged; `.announcesOpened` sets an empty list at once; the refresh interval is 20 s; a search change waits for the next tick; closing cancels nothing. Revert, re-run.
- [ ] **Step 6: Build** the iOS Simulator scheme into `DD`. Expected: `BUILD SUCCEEDED`.
- [ ] **Step 7: Commit** in `APP`: `feat(app): the Announces sheet and member picker read a page from the database`.

---

### Task 12: Diagnostics from queries (app)

**Files:**
- Create: `SRC/DiagnosticsStored.swift`
- Modify: `SRC/DiagnosticsSnapshot.swift` (`init`; `pathsLayer` :607–664; `peersLayer` :684–724), `SRC/AppFeature.swift` (state, three actions), `APP/ReTiCAMsgr/DiagnosticsView.swift` (:22, :30, :35, :115) and `DiagnosticsExport` (find it by name)
- Test: `TESTS/DiagnosticsStoredTests.swift`

**Interfaces:**
- Consumes: `DestinationStore.Record`; the three row tables.
- Produces:

```swift
public struct DiagnosticsStored: Equatable, Sendable {
    public var learnedCount: Int, knownCount: Int, peerCount: Int
    public var pathlessPeerCount: Int               // learned-peer rows with no learned-destination row
    public var pathsByInterface: [String: Int]
    public var paths: [DestinationStore.Record]     // the first `rowLimit` learned rows by key
    public var peers: [DestinationStore.Record]     // the first `rowLimit` learned-peer rows by key, with the learned part when stored
    public static func read(_ db: Database, rowLimit: Int) throws -> DiagnosticsStored
    public static func exportText(_ database: any DatabaseReader) async throws -> String   // every row, read 500 at a time by key
}
// DiagnosticsSnapshot
init(from state: AppFeature.State, stored: DiagnosticsStored? = nil, at: Date, tableRowLimit: Int)   // nil: today's output
// AppFeature.State
public var diagnosticsStored: DiagnosticsStored?
// AppFeature.Action
case diagnosticsOpened, diagnosticsClosed, diagnosticsStoredLoaded(DiagnosticsStored)
```

Rules the bodies follow:
- With `stored`, the paths and peers layers start with two rows, `in memory` / `<state count>` and `stored` / `<stored count>`, list the stored rows in today's row format (`reachable=` from the row's interface against state's interfaces; `path=` from the record's learned part), and take the `(N more)` line and the health line from the stored counts.
- `.diagnosticsOpened` reads at once and every 2 s on `continuousClock`; `.diagnosticsClosed` cancels and clears.
- The share and copy text is the snapshot text followed by `exportText`, built off the main thread; `DiagnosticsExport` becomes async.

- [ ] **Step 1: Write the failing tests** in `DiagnosticsStoredTests.swift`.

```swift
@Test func diagnosticsStoredCountsEveryTable() async throws {
    // 7 learned, 9 known, 5 peer rows
    #expect(s.learnedCount == 7 && s.knownCount == 9 && s.peerCount == 5)
}
@Test func diagnosticsStoredListsTheFirstRowsByKey() async throws           // rowLimit 3: the three lowest hashes, ascending
@Test func diagnosticsStoredCountsPeersWithoutAPath() async throws          // 5 peers, 2 without a learned row: pathlessPeerCount == 2; their records' learned == nil
@Test func diagnosticsStoredGroupsPathsByInterface() async throws           // == ["i1": 4, "i2": 3]
@Test func diagnosticsStoredTheSnapshotShowsInMemoryAndStoredCounts()       // text contains "in memory 2", "stored 7" and "(4 more)" at tableRowLimit 3
@Test func diagnosticsStoredTheExportPagesThroughEveryRow() async throws    // 1 201 learned rows: every hash appears once
@Test func diagnosticsStoredTheScreenRefreshesEveryTwoSeconds() async
@Test func diagnosticsStoredClosingStopsTheRefresh() async                  // diagnosticsStored == nil; nothing received after 10 s
```

- [ ] **Step 2: Run** `--filter diagnosticsStored`. Expected: does not compile.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `--filter diagnosticsStored`, then `--filter diagnostics`. Expected: 8 new pass, no existing failure.
- [ ] **Step 5: Mutation batch**, all 8 fail: `read` returns the learned count for all three counts and zero pathless, orders descending, attaches a learned part to every peer, and groups under one empty key; the snapshot ignores `stored`; `exportText` stops after one page; the refresh interval is 20 s and closing cancels nothing. Revert, re-run.
- [ ] **Step 6: Build** the iOS Simulator scheme into `DD`. Expected: `BUILD SUCCEEDED`.
- [ ] **Step 7: Commit** in `APP`: `feat(app): diagnostics counts and rows from the database, in memory beside stored`.

---

### Task 13: Full suites, builds, measurement on Atli, cleanup

**Files:** `NOTES/measurement.md` and `NOTES/progress.md` only.

Atli is the iPhone 13 mini, device `00008110-001600310E79801E`, bundle `co.lithobyte.ReTiCaMsgr`.

- [ ] **Step 1: Full suites.** Library (`--no-parallel`) to `NOTES/final-library.log`; app package to `NOTES/final-app.log`. Expected: no failure apart from the named flake and the 2 known issues.
- [ ] **Step 2: Builds and hosted tests**, one at a time: iOS Simulator build, macOS build, hosted tests. Expected: both builds succeed, hosted tests pass.
- [ ] **Step 3: Whole-branch review** of both branches with superpowers:requesting-code-review, giving the reviewer this plan's Review Focus. Fix anything Critical or Important and re-run the affected task's filter.
- [ ] **Step 4: Release build and install.** `xcodebuild -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -configuration Release -destination 'id=00008110-001600310E79801E' -derivedDataPath DD build`, then `xcrun devicectl device install app --device 00008110-001600310E79801E DD/Build/Products/Release-iphoneos/ReTiCAMsgr.app`.
- [ ] **Step 5: Run A, normal mode** (relay and node mode off). Cold launch; send to an existing contact within seconds of launch; leave it connected for 10 minutes; open the Announces sheet and search; open the member picker; open Diagnostics. Pull the trace: `xcrun devicectl device copy from --device 00008110-001600310E79801E --domain-type appDataContainer --domain-identifier co.lithobyte.ReTiCaMsgr --source Documents/send-trace.log --destination NOTES/run-a-send-trace.log`.
- [ ] **Step 6: Run B, relay.** Turn relay on, wait for the full tables, leave it 10 minutes, turn relay off. Pull the trace to `NOTES/run-b-send-trace.log`.
- [ ] **Step 7: Write `NOTES/measurement.md`** with this table filled in.

| Gate | Passes when |
|---|---|
| Announce reduces at or above 8 ms, run A | none |
| `transport.rehydrateKnownDestinations` / `…LearnedDestinations` lines at launch | absent |
| `transport.destinationsLoaded` at or above 8 ms, runs A and B | none; otherwise halve `fullTableChunk` and repeat run B |
| `transport.maintenanceTick` at or above 8 ms | none (35 ms before) |
| Table sizes on `SlowReduceTrace` lines, run A | the working set's, not the network's |
| `destinationFlush` lines | `ingested` above 0, `failed=0`, `ingestDropped` reported, `maxBatchMs` set against stage 2's 76 ms |
| `onLaunch` to `.endpoint(.start)` | reported against stage 2's 1.1 s |
| Send to a contact straight after launch | Delivered, with no "no path yet" wait |
| A contact's first message after launch | shown verified |
| Announces sheet and member picker | as before, apart from the picker change noted under "Our calls" |
| Table sizes after relay off, run B | back to the working set's |

Report without gating: `auto.interface.peerJobTick`, `delegate.ratchetsChanged`, `foregrounded`, `onLaunch`, and the time one Announces page takes at the real table size. Anything at or above 8 ms goes on a follow-on list.

- [ ] **Step 8: Reclaim build space.** `pgrep -fl xcodebuild` shows nothing running; `du -sh` on `LIBBUILD`, `APPBUILD` and `DD`, one call each; delete the three; record the total freed. The worktrees and `LINK` stay until the user decides about merging.
- [ ] **Step 9: Report to the user:** the gate table, the follow-on list, the tests changed in the two triage steps, the space freed, and the open calls with the member-picker change first. Merging and pushing are the user's decisions.
