# Destination store and pool (stage 2 of human-scale state) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every announce that changes a destination's rows in state saves those rows, and only those rows, to the database through a new store dependency; the 30 s whole-table rewrite goes away and the on-disk database becomes a write-ahead pool so a read never waits behind a write.

**Architecture:** The library gains a `DestinationStore` dependency (a `Sendable` struct of `@Sendable async` closures) with a pure merge rule and an in-memory implementation that is the default and the test value. The transport reducer and `LXMFNode` emit a Save effect after an announce changes a destination. The app supplies the GRDB implementation: a bounded, coalescing buffer flushed in short upsert transactions, plus expiry by delete. State stays exactly as stage 1 left it (full tables, launch restores).

**Tech Stack:** Swift 6, swift-composable-architecture 1.26.1, swift-dependencies 1.14.1, GRDB.swift 7.11.1, sqlite-data 1.8.2 (StructuredQueries `#sql`), Swift Testing.

**Spec:** `docs/superpowers/specs/2026-11-24-human-scale-state-design.md` (sections "The destination store", "The database", "The app", "Build order" stage 2). Its line numbers are stale; the numbers in this plan are from library `main` 9351a98 and app `main` e06d8a2. Find code by the quoted text when a number is off.

**Scope:** Stage 2 only. Left for stage 3: Ingest (announces outside the working set), the chunked full-table Load, launch without restores, the working set and normal mode, the list and diagnostics queries with their indexes and migration, the propagation-store gate. **Stage 2 adds no migration.**

## Paths and names

| Name | Value |
|---|---|
| `LIB` | `/Users/ell/development/ios/pods/ReTiCA-worktrees/destination-store`, branch `feat/destination-store` from library `main` (9351a98) |
| `APP` | `/Users/ell/development/ios/apps/ReTiCAMsgr-destination-store`, branch `feat/destination-store` from app `main` (e06d8a2) |
| `LINK` | `/Users/ell/development/ios/pods/ReTiCA-worktrees/destination-store-app-link` (a folder of six symlinks, see Task 1) |
| `NOTES` | `/tmp/ReTiCaMsgr/destination-store/` (scripts, logs, commit messages, `.orig` copies; kept) |
| `LIBBUILD` | `/tmp/ReTiCaMsgr/destination-store-lib-build` |
| `APPBUILD` | `/tmp/ReTiCaMsgr/destination-store-app-build` |
| `DD` | `/tmp/ReTiCaMsgr/dd-destination-store` |

Commands used throughout (substitute the paths above):

- Library tests: `swift test --package-path LIB --scratch-path LIBBUILD --filter <prefix>`. Full run: the same without `--filter`, with `--no-parallel`. Known flake: `pnNodeOfferRejectedWithInvalidPeeringKey`.
- App package tests: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter <prefix>`. Full run: the same without `--filter`, with `--no-parallel`. Load-sensitive on this Mac (rerun alone before calling one a failure): `mcLiveScanMapsEachRadio`, `mcSecretsForwardsTheClearedEvent`, `mcSecretsKeepsRetiredWithoutTheEvent`, `rnLiveScanMapsEachRadio`, both `LaunchScaleTests`, `aWakeDuringASyncStillAsks`.
- App builds: `xcodebuild -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'generic/platform=iOS Simulator' -derivedDataPath DD build`, and the same with `'generic/platform=macOS'`.
- Hosted app tests: `xcodebuild test -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'platform=macOS,arch=arm64' -only-testing:ReTiCAMsgrTests -derivedDataPath DD`.

New tests share a name prefix per task so one `--filter` runs the task's set: `destinationStore` (Task 2), `destinationSave` (Task 3), `destinationDatabase` (Task 4), `databasePool` (Task 5), `destinationWiring` (Task 6).

## Global Constraints

- Spec: "State stays a value type. No reference types (boxing) in state, because they are harder to reason about and because of what they do to tests. Do not reopen this." The store's actor and buffer live in the dependency, never in state.
- Spec anti-goals: "A reference type holding table data inside state." and "Existing library tests rewritten in bulk. The library's default behaviour stays as it is."
- Spec: "Existing library tests run unchanged in the default mode." No existing library test file is edited in this plan.
- Spec: "It is the only writer of the destination tables in the database." After Task 6 no code outside `DestinationStoreDatabase.swift` inserts, updates or deletes `learnedDestinationRows`, `knownDestinationRows` or `learnedPeerRows`.
- Spec: "Tests keep the in-memory queue; code keeps taking `any DatabaseWriter`."
- Spec: "Row writes become real upserts in place of delete-then-insert."
- Spec: "The buffer is bounded; when it is full it drops the newest announce, which the network will repeat."
- Spec: "No table is dropped and no data is migrated; the three row tables keep their shape." Migrations are append-only, and this stage appends none.
- Spec non-goal: "Letting any other process open the database file." The file stays at `URL.documentsDirectory/reticamsgr.sqlite`.
- Spec: "TCA 1.26 `@ObservableState`: never write per element into a collection on state inside a loop (copy out, change, assign once)."
- Spec: "Nothing lands on either repository's `main` until the user says so." Pushing and merging stay the user's decisions.
- Measurement bar (spec): "no announce reduce at or above 8 ms in release on the iPhone 13 mini, as reported by `SlowReduceTrace`".
- Tests: every new or changed test goes through the three-step verification in the user's global instructions: (a) all pass; (b) mutate the production code in one batch, run once, every test of the set fails; (c) revert, all pass. Each task names its mutation batch. A test that survives the batch is fixed and the cycle restarts.
- Shell: one command per Bash call. No pipes, `&&`, `;`, `$(...)`, or scripts inlined into an interpreter; write a script file under `NOTES` and run it. Use `git -C <path>` instead of `cd`. Never run `swift test` and `xcodebuild` at the same time.
- Build output goes only to `LIBBUILD`, `APPBUILD` and `DD`. Task 7 deletes all three and reports the space freed.
- Commit messages end with the attribution lines the executing session's instructions give.

Our calls, each open to overruling (the spec leaves them to the builder):

- **One store, named `DestinationStore`, in module `ReTiCATransport`.** It cannot see `LXMFNode.LearnedPeer` (module `ReTiCANode`), so it carries its own `Peer` value and `LXMFNode` converts.
- **A save carries the rows as they stand in state; a nil part means "not changed by this save", never a delete.**
- **Ordering guard in the buffer, not in the database.** Each Save is its own effect task, so two saves for one destination can arrive out of order (one announce heard on two interfaces a few milliseconds apart does this). `Record.absorb` keeps the later-heard part. There is no timestamp guard in SQL: a later flush always overwrites, because a wall clock set backwards would otherwise freeze rows at a future time. **Accepted gap:** an older save that arrives after a newer one for the same destination was already flushed overwrites it on disk. It needs a save delayed past both a later save and a flush, and the next announce corrects the row.
- **Removals by the in-state sweep are not sent to the store.** Expire handles the disk by cut-off, and the rehydrate handlers already drop stale rows. There is no remove operation.
- **Expire deletes each table by its own cut-off**: learned by `learnedAt`, known by `lastHeard`, peers by `learnedAt`. No "pathless" subquery: a path's `learnedAt` never exceeds its known row's `lastHeard`, so once paths past 7 days are gone, a known row past 8.75 days is pathless. This matches today's launch deletes.
- **Expire runs at launch before the restores read, then every 6 hours.**
- **Starting tuning** (Task 7 confirms or changes it on the phone): flush 2 s after the first record enters an empty buffer, 200 records per transaction, 5 000 buffered destinations, one trace line per 30 flushes.
- **Launch restores stay direct table reads in `AppFeature`.** The store is the only writer; the chunked Load is stage 3.
- **App tests install the GRDB store explicitly.** The app cannot change the library's test value, so a test that does not install it gets a private in-memory store and nothing reaches its database.

## Review Focus

1. **Two saves for one destination arrive out of order.** The row heard later is the one written, whichever arrived last. Task 2, `destinationStoreAbsorbIgnoresAnOlderPart`; Task 4, `destinationDatabaseAnOlderSaveArrivingSecondDoesNotReplaceTheNewerOne`.
2. **The running app builds its store without installing the GRDB implementation.** Everything would appear to work and nothing would be saved. Task 6, hosted test `appRuntimeSavesDestinationsToItsDatabase`.
3. **The app is backgrounded or quit within the flush interval of an announce.** The rows are on disk when `.backgrounded` or `.terminating` finishes. Task 6, `destinationWiringBackgroundingWritesWhatWasJustHeard` and `destinationWiringAMacQuitWritesWhatWasJustHeard`.
4. **First launch of the new build over an existing rollback-journal database file.** Every row is still there and the file is in write-ahead mode. Task 5, `databasePoolARollbackJournalFileOpensWithItsRowsIntact`.
5. **A user-driven read while a write transaction is open.** It completes without waiting for the commit. Task 5, `databasePoolAReadCompletesWhileAWriteIsOpen`.

---

### Task 1: Worktrees, link folder, baselines

**Files:**
- Create: worktrees `LIB` and `APP`, folder `LINK`, folder `NOTES`
- Modify (never committed): `APP/ReTiCAMsgrCore/Package.swift`
- Create: `APP/docs/superpowers/plans/2026-11-24-destination-store.md` (this file, copied from the main checkout, where it is untracked)

**Interfaces:**
- Produces: the paths in the table above; `NOTES/baseline-library.log` and `NOTES/baseline-app.log`. Later "full suite" steps mean "the same set passes as in this baseline".

- [ ] **Step 1: Create the worktrees** with superpowers:using-git-worktrees.

`git -C /Users/ell/development/ios/pods/ReTiCA worktree add /Users/ell/development/ios/pods/ReTiCA-worktrees/destination-store -b feat/destination-store main`
`git -C /Users/ell/development/ios/apps/ReTiCAMsgr worktree add /Users/ell/development/ios/apps/ReTiCAMsgr-destination-store -b feat/destination-store main`

If either `main` is no longer at the hash in the table, branch from its tip and record the hash in the Step 6 commit message.

- [ ] **Step 2: Create `LINK`** with six `ln -s` calls, one per call.

| Link | Target |
|---|---|
| `LINK/ReTiCA` | `LIB` |
| `LINK/ReTiCAPush`, `LINK/FCB`, `LINK/MeshtasticKit`, `LINK/MeshCoreKit`, `LINK/RNodeKit` | `/Users/ell/development/ios/pods/<same name>` |

Why six: SwiftPM does not resolve symlinks, so each package's own `../X` resolves beside its link. `ReTiCAPush` names `../ReTiCA` and so lands on `LIB` too.

- [ ] **Step 3: Point the app worktree at `LINK`.** In `APP/ReTiCAMsgrCore/Package.swift` replace `../../../pods/` with `../../../pods/ReTiCA-worktrees/destination-store-app-link/` on the five path lines, then run `git -C APP update-index --skip-worktree ReTiCAMsgrCore/Package.swift`. The committed file keeps `../../../pods/ReTiCA`.

- [ ] **Step 4: Verify the link.**

Run: `swift package --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD show-dependencies --format text`
Expected: every `retica`, `reticapush`, `fcb`, `meshtastickit`, `meshcorekit`, `rnodekit` line is under `destination-store-app-link`; no `Conflicting identity`.

Run: `git -C APP status --short`
Expected: no `Package.swift` line.

- [ ] **Step 5: Record the baselines.** Full library run to `NOTES/baseline-library.log`, then full app package run to `NOTES/baseline-app.log` (redirect inside a script under `NOTES`; read the tail). Expected: all pass, apart from the named flake and load-sensitive tests, which are rerun alone and noted in the log's header.

- [ ] **Step 6: Commit the plan on the app branch.** Copy this file into `APP/docs/superpowers/plans/`, `git -C APP add` it, commit `docs: stage 2 plan (destination store and pool)`.

---

### Task 2: The store type, the merge rule, the in-memory store

**Files:**
- Create: `LIB/Sources/ReTiCATransport/DestinationStore.swift`
- Test: `LIB/Tests/ReTiCATransportTests/DestinationStoreTests.swift`

**Interfaces:**
- Consumes: `KnownDestination`, `LearnedDestination` (both `Equatable`, `Sendable`, in `ReTiCATransport`). Pattern to copy for the dependency: `LIB/Sources/ReTiCATransport/PathRequestStampGenerator.swift`.
- Produces:

```swift
public struct DestinationStore: Sendable {
    public struct Peer: Equatable, Sendable {
        public var displayName: String?
        public var stampCost: Double?
        public var supportsCompression: Bool
        public var learnedAt: Date
        public init(displayName: String?, stampCost: Double?, supportsCompression: Bool, learnedAt: Date)
    }
    /// One destination's rows as they stand in state after a change.
    /// A nil part means "not changed by this save", never a delete.
    public struct Record: Equatable, Sendable {
        public var hash: Data
        public var known: KnownDestination?
        public var learned: LearnedDestination?
        public var peer: Peer?
        public init(hash: Data, known: KnownDestination? = nil,
                    learned: LearnedDestination? = nil, peer: Peer? = nil)
        public var isEmpty: Bool { get }                    // all three parts nil
        public mutating func absorb(_ other: Record)
        public mutating func expire(_ cutoffs: Cutoffs)
    }
    public struct Cutoffs: Equatable, Sendable {
        public var learnedBefore: Date
        public var knownBefore: Date
        public var peersBefore: Date
        public init(learnedBefore: Date, knownBefore: Date, peersBefore: Date)
    }
    public var save:   @Sendable (_ records: [Record]) async -> Void
    public var load:   @Sendable (_ hashes: [Data]) async -> [Record]
    public var expire: @Sendable (_ cutoffs: Cutoffs) async -> Void
    public var flush:  @Sendable () async -> Void
    public init(save:load:expire:flush:)                    // labels as the properties, all @escaping
    public static func inMemory() -> DestinationStore
}
extension DestinationStore: DependencyKey     // liveValue: one shared inMemory(); testValue: a fresh inMemory() each time it is asked
extension DependencyValues { public var destinationStore: DestinationStore { get set } }
```

Rules the bodies follow:

- `absorb`: for each part, take `other`'s when it is non-nil and its time (`known.lastHeard`, `learned.learnedAt`, `peer.learnedAt`) is not older than the held part's; a tie takes `other`'s; a nil part in `other` leaves the held part; a held nil takes whatever `other` has. `hash` is not compared (callers key by it).
- `expire`: `learned = nil` when `learnedAt < learnedBefore`; `known = nil` when `lastHeard < knownBefore`; `peer = nil` when `learnedAt < peersBefore`. Each part by its own cut-off only.
- `inMemory()`: a `[Data: Record]` behind `LockIsolated` (a lock, not an actor, so `save` returns without suspending and an exhaustive `TestStore` never sees the effect still running). `save` absorbs each record into the held one. `load` returns the held, non-empty records for the hashes asked, in the order asked. `expire` applies `Record.expire` to every record and drops the empty ones. `flush` does nothing.
- `load` exists in stage 2 because it is how a test observes the in-memory store, and stage 3 needs it on day one. The spec's Ingest and "all rows in chunks" are not built here.

- [ ] **Step 1: Write the failing tests** in `DestinationStoreTests.swift`. Shared fixtures: `t0 = Date(timeIntervalSince1970: 1_700_000_000)`, one `Identity()`, `hash = Data(repeating: 0xA1, count: 16)`, helpers `known(_ at: Date, linkCost: Double? = nil) -> KnownDestination`, `learned(_ at: Date, hops: Int = 1) -> LearnedDestination`, `peer(_ at: Date, name: String = "Peer") -> DestinationStore.Peer`.

```swift
@Test func destinationStoreAbsorbTakesALaterPart()
// var held = Record(hash, known: known(t0, linkCost: 1), learned: learned(t0, hops: 1), peer: peer(t0, name: "old"))
// held.absorb(Record(hash, known: known(t0 + 5, linkCost: 2), learned: learned(t0 + 5, hops: 3), peer: peer(t0 + 5, name: "new")))
#expect(held.known?.linkCost == 2); #expect(held.learned?.hops == 3); #expect(held.peer?.displayName == "new")

@Test func destinationStoreAbsorbIgnoresAnOlderPart()          // Review Focus 1
// held at t0 + 5 (linkCost 2, hops 3, "new"); absorb the t0 versions (linkCost 1, hops 1, "old")
#expect(held == before)

@Test func destinationStoreAbsorbTakesATie()
// both at t0; other has linkCost 2, hops 3, "new"
#expect(held.known?.linkCost == 2); #expect(held.learned?.hops == 3); #expect(held.peer?.displayName == "new")

@Test func destinationStoreAbsorbLeavesAPartTheOtherDoesNotCarry()
// held has all three at t0; absorb Record(hash, known: known(t0 + 5, linkCost: 2))
#expect(held.learned == learned(t0)); #expect(held.peer == peer(t0)); #expect(held.known?.linkCost == 2)
// held = Record(hash); absorb Record(hash, peer: peer(t0))
#expect(held.peer == peer(t0))

@Test func destinationStoreExpireDropsEachPartByItsOwnCutoff()
// cutoffs = Cutoffs(learnedBefore: t0, knownBefore: t0 - 100, peersBefore: t0 - 200)
// record: learned at t0 - 1, known at t0 - 50, peer at t0 - 150
#expect(record.learned == nil); #expect(record.known != nil); #expect(record.peer != nil)
// a part exactly at its cut-off is kept: learned at t0 survives learnedBefore: t0
// record: learned at t0 - 1, known at t0 - 101, peer at t0 - 201  →  #expect(record.isEmpty)

@Test func destinationStoreInMemorySavesMergeAndLoadReturnsThem() async
// let store = DestinationStore.inMemory()
// save [Record(hash, known: known(t0))], then [Record(hash, learned: learned(t0))], then [Record(hash, peer: peer(t0))]
#expect(await store.load([hash]) == [Record(hash: hash, known: known(t0), learned: learned(t0), peer: peer(t0))])
#expect(await store.load([other]) == [])            // other was never saved
// save a second hash; load([second, hash]) returns the two in that order

@Test func destinationStoreInMemoryExpireDropsWhatIsPastItsCutoff() async
// save A (all parts at t0 - 10) and B (all parts at t0); expire(Cutoffs(all three: t0))
#expect(await store.load([a, b]).map(\.hash) == [b])

@Test func destinationStoreInMemoryStoresAreSeparate() async
// save to one inMemory(); a second inMemory() loads []
// and: inside withDependencies { $0.destinationStore = first } operation: { … }, a `@Dependency(\.destinationStore) var store` loads what first holds
```

- [ ] **Step 2: Run to verify they fail.**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --filter destinationStore`
Expected: build error, `cannot find 'DestinationStore' in scope`.

- [ ] **Step 3: Implement `DestinationStore.swift`** to the Interfaces block and the rules under it.

- [ ] **Step 4: Run to verify they pass.**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --filter destinationStore`
Expected: 8 tests pass.

- [ ] **Step 5: Mutation batch.** First copy `DestinationStore.swift` to `NOTES/task2-orig/` (it is not committed yet, so git cannot restore it). Then, in one edit: `absorb` takes `other`'s part only when it is strictly older and clears a held part when `other`'s is nil; `Record.expire` compares all three parts against `knownBefore`; `inMemory()`'s `save` replaces the held record instead of absorbing, its `load` ignores the hashes and returns everything, its `expire` does nothing, and the table becomes one static shared by every `inMemory()`. Run the filter once. Expected: all 8 fail. Restore from `NOTES/task2-orig/`, confirm with `diff`, run again. Expected: 8 pass.

- [ ] **Step 6: Commit.** `git -C LIB add Sources/ReTiCATransport/DestinationStore.swift Tests/ReTiCATransportTests/DestinationStoreTests.swift`, commit `feat: DestinationStore dependency with an in-memory store`.

---

### Task 3: The reducers emit Save

**Files:**
- Modify: `LIB/Sources/ReTiCATransport/Transport.swift` (dependencies near :799–803; the `.announce` case :1532–1797)
- Modify: `LIB/Sources/ReTiCANode/LXMFNode.swift` (dependencies near :1114–1122; the `.endpoint(.delegate(.pathLearned(h, _)))` arm :1884–1946)
- Modify (doc comment only): the `KnownDestination` type's "Persistence is the host's job" paragraph, to say the reducer emits a Save through `DestinationStore` and the host supplies the store
- Test: `LIB/Tests/ReTiCATransportTests/DestinationSaveTests.swift`, `LIB/Tests/ReTiCANodeTests/DestinationPeerSaveTests.swift`

**Interfaces:**
- Consumes: Task 2's `DestinationStore`, `Record`, `Peer`, `DependencyValues.destinationStore`.
- Produces: after any announce that reaches the known-destination write, exactly one `save([Record])` call for that destination from `Transport`; after `LXMFNode` writes `learnedPeers[h]`, one more `save` with only `peer` set. Nothing else in the library calls `save`. Also, in `ReTiCANode` (the one module that sees all three tables), for a host that needs a destination's rows as they stand:

```swift
extension DestinationStore.Peer { public init(_ peer: LXMFNode.LearnedPeer) }
extension LXMFNode.State {
    /// The destination's three rows as state holds them now; a part state does not hold is nil.
    public func destinationRecord(for hash: Data) -> DestinationStore.Record
}
```

In `Transport`, add `@Dependency(\.destinationStore) var destinationStore` beside the others and one helper:

```swift
/// The Save for one destination after an announce changed its rows. Read back from state after
/// every write of this reduce, so the record is what the state holds.
func destinationSave(_ state: State, _ hash: Data, withPath: Bool) -> Effect<Action>
// record = Record(hash: hash, known: state.knownDestinations[hash], learned: withPath ? state.learned[hash] : nil)
// .run { [destinationStore, record] _ in await destinationStore.save([record]) }
```

Every exit of `case .announce:` **after** the known write (`state.knownDestinations[packet.destinationHash] = KnownDestination(…)`, :1628–1632) returns the save merged with whatever it returns today:

| Exit (as of 9351a98) | `withPath` |
|---|---|
| Stranded route adopted from a seen announce (:1672–1676) | `true` |
| Path-response confirmation (:1695–1697) | `false` |
| Replay exits that return `.none` (:1704, :1713, :1719) → return the save | `false` |
| Replay exits that return `.cancel(…)` (:1710, :1717) → `.merge(.cancel(…), save)` | `false` |
| Fresh announce, final return (:1797): append the save to `effects`, return `.merge(effects)` | `true` only when the path was written at :1749 |

Exits **before** the known write save nothing: own destination (:1540–1549), verdict refused (:1560–1562), ingress hold or limit (:1611–1616). The rehydrate actions save nothing. The maintenance sweep saves nothing.

In `LXMFNode`, add the dependency and, right after `state.learnedPeers[h] = LXMFNode.LearnedPeer(…)` (:1928–1936), append to `effects` a `.run` that calls `destinationStore.save([Record(hash: h, peer: Peer(displayName:stampCost:supportsCompression:learnedAt:))])` with the four values just written.

- [ ] **Step 1: Write the failing tests.** Both files build announces the way existing tests do (copy the file-private helpers, do not edit their files): `TransportTests.swift:89 makeAnnouncePacket`, `:3267 makeRatchetAnnouncePacket`, `:194 aSeenAnnounceOnANewInterfaceReHomesTheRouteAsAConfirmation` for the stranded-route set-up; `LXMFNodeFirstSendStampTests.swift:100 deliveryAnnounce(of:stampCost:)` and `:471 hearAnnounce`. Each transport test installs a recording store and a settable clock:

```swift
let saved = LockIsolated<[DestinationStore.Record]>([])
// $0.destinationStore = DestinationStore(save: { r in saved.withValue { $0 += r } },
//                                        load: { _ in [] }, expire: { _ in }, flush: {})
// the transport's date dependency (declared at :799–803) = DateGenerator { now.value }   // now: LockIsolated<Date>, starts at t0
```

`DestinationSaveTests.swift` (`TestStore(initialState: Transport.State()) { Transport() }`, `exhaustivity = .off`, `await store.finish()` before asserting):

```swift
@MainActor @Test func destinationSaveAFreshAnnounceSavesItsKnownRowAndItsPath() async
#expect(saved.value == [Record(hash: dest, known: store.state.knownDestinations[dest],
                               learned: store.state.learned[dest])])
#expect(saved.value.first?.known != nil); #expect(saved.value.first?.learned != nil)

@MainActor @Test func destinationSaveAReplayedAnnounceSavesTheKnownRowWithoutAPath() async
// same raw packet twice on the same interface, now.setValue(t0 + 5) between them
#expect(saved.value.count == 2)
#expect(saved.value[1].learned == nil); #expect(saved.value[1].known?.lastHeard == t0 + 5)

@MainActor @Test func destinationSaveAnAnnounceThatLosesThePathStillSavesItsRatchet() async
// first a 1-hop announce; then a fresh one (new random hash) that the path rule at :1748 rejects
// (read the rule there), carrying a ratchet
#expect(saved.value.count == 2)
#expect(saved.value[1].learned == nil)
#expect(saved.value[1].known?.ratchet == ratchet)
#expect(store.state.learned[dest]?.hops == 1)                 // the first path stands

@MainActor @Test func destinationSaveAStrandedRouteAdoptedFromASeenAnnounceSavesThePath() async
#expect(saved.value.last?.learned?.interfaceID == secondInterface)
#expect(saved.value.last?.learned == store.state.learned[dest])

@MainActor @Test func destinationSaveAnAnnounceForOurOwnDestinationSavesNothing() async
@MainActor @Test func destinationSaveARefusedAnnounceSavesNothing() async        // one payload byte flipped
@MainActor @Test func destinationSaveRehydratingSavesNothing() async             // both rehydrate actions
#expect(saved.value.isEmpty)                                                      // each of the three
```

`DestinationPeerSaveTests.swift` (`TestStoreOf<LXMFNode>` built as `LXMFNodeFirstSendStampTests` builds it):

```swift
@MainActor @Test func destinationSaveADeliveryAnnounceSavesThePeerRow() async
// recording store; hear deliveryAnnounce(of: peer, stampCost: 8)
let peerSaves = saved.value.filter { $0.peer != nil }
#expect(peerSaves == [Record(hash: h, peer: Peer(displayName: "Peer", stampCost: 8,
                                                 supportsCompression: /* as the announce says */, learnedAt: t0))])

@MainActor @Test func destinationSaveOneDeliveryAnnounceLeavesAllThreePartsInTheStore() async
// let destinations = DestinationStore.inMemory(); installed as $0.destinationStore
let held = await destinations.load([h])
#expect(held == [store.state.destinationRecord(for: h)])
#expect(held.first?.known == store.state.endpoint.transport.knownDestinations[h])
#expect(held.first?.learned == store.state.endpoint.transport.learned[h])
#expect(held.first?.known != nil); #expect(held.first?.learned != nil)
#expect(held.first?.peer?.stampCost == 8)
#expect(store.state.destinationRecord(for: Data(repeating: 0xEE, count: 16)).isEmpty)
```

- [ ] **Step 2: Run to verify they fail.**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --filter destinationSave`
Expected: the six tests that expect a save fail on empty `saved` or an empty `load`; the three "saves nothing" tests pass for now (nothing saves yet; Step 5 proves them).

- [ ] **Step 3: Implement** the dependency, `destinationSave` and the exits table in `Transport.swift`; the peer save, `Peer.init(_:)` and `destinationRecord(for:)` in `LXMFNode.swift`; the doc comment.

- [ ] **Step 4: Run to verify they pass.**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --filter destinationSave`
Expected: 9 tests pass.

- [ ] **Step 5: Mutation batch.** Copy `Transport.swift` and `LXMFNode.swift` to `NOTES/task3-orig/`. In one edit, swap where the save happens: remove it from every exit in the table and from `LXMFNode`, add `destinationSave(state, packet.destinationHash, withPath: false)` to the own-destination exit, the refused-verdict exit and both rehydrate handlers (any hash from the payload), and make `destinationRecord(for:)` give a hash state does not hold a placeholder peer. Run the filter once. Expected: all 9 fail. Restore, confirm with `diff`, run again. Expected: 9 pass.

- [ ] **Step 6: Full library suite against the baseline.**

Run the full library command, output to `NOTES/task3-library.log`.
Expected: the same set passes as `NOTES/baseline-library.log`, plus Tasks 2 and 3. Every announce now returns a short effect. If an existing exhaustive test reports an effect still running, do not edit the test: check that the in-memory `save` cannot suspend; if it still fails, list the tests and stop for the user, because "Existing library tests run unchanged" is theirs to relax.

- [ ] **Step 7: Commit.** `feat: Transport and LXMFNode save changed destination rows through DestinationStore`.

---

### Task 4: The app's GRDB store

**Files:**
- Create: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/DestinationStoreDatabase.swift`
- Test: `APP/ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/DestinationStoreDatabaseTests.swift`

**Interfaces:**
- Consumes: Task 2's types; `LearnedDestinationRow(hash:destination:)` / `toLearnedDestination()`, `KnownDestinationRow(hash:destination:)` / `toKnownDestination()`, `LearnedPeerRow`'s memberwise init; `SendTraceSink(url:)` and its `write(_:)` (`SendTrace.swift:230`); the upsert precedent at `ConversationRead.swift:37–43`.
- Produces:

```swift
struct DestinationStoreTuning: Equatable, Sendable {
    var flushInterval: Duration = .seconds(2)
    var batchSize: Int = 200          // records per transaction
    var bufferLimit: Int = 5_000      // distinct destinations held between flushes
    var traceEvery: Int = 30          // flushes per trace line
}
extension DestinationStore {
    /// What the app installs. `traceURL` nil writes no trace.
    public static func database(_ database: any DatabaseWriter, traceURL: URL? = nil) -> DestinationStore
    /// The same store with its clock, tuning and trace line exposed for tests.
    static func database(_ database: any DatabaseWriter, clock: any Clock<Duration>,
                         tuning: DestinationStoreTuning = .init(),
                         trace: (@Sendable (String) -> Void)? = nil) -> DestinationStore
}
```

Behaviour the tests pin (an actor owned by the four closures holds the buffer; nothing here is in state):

- **Buffer.** `[Data: Record]` keyed by `hash`; a save for a buffered hash is `absorb`ed. When the buffer holds `bufferLimit` hashes, a record for a new hash is dropped and counted; a record for a buffered hash is still absorbed.
- **Timer.** When a record enters an empty buffer, one unstructured task sleeps `flushInterval` on the injected clock, then flushes. Later saves do not restart it. The task holds the actor weakly: a store nothing holds any more writes nothing (the scenario world models a dead process by releasing the store).
- **Flush.** Takes the whole buffer and writes it in transactions of at most `batchSize` records, one `database.write` each. `flush()` cancels the timer and returns after the last commit. Flushes are serial: one that starts while another is writing waits, then writes what arrived since. An empty buffer opens no transaction and writes no trace line. A batch that throws is counted and dropped; the flush goes on to the next batch.
- **Row writes.** A real upsert per part that is non-nil, with `#sql`: `INSERT INTO <table> (<every column of the row type>) VALUES (…) ON CONFLICT(destinationHashHex) DO UPDATE SET <each non-key column> = excluded.<column>`. Strings bound with `\(bind:)`, dates interpolated through StructuredQueries as `ConversationRead` does, so the stored text matches what the row types' own queries write and compare. A nil part touches nothing in its table. A record whose row initialiser returns nil is skipped.
- **Load.** Flushes, then reads the three tables for the hashes and returns one `Record` per hash that has any row, in the order asked.
- **Expire.** Flushes, then one transaction with three deletes: `learnedDestinationRows` where `learnedAt < learnedBefore`, `knownDestinationRows` where `lastHeard < knownBefore`, `learnedPeerRows` where `learnedAt < peersBefore`.
- **Trace.** Counters since the last line: flushes that wrote, records written, batches, longest batch (measured with `ContinuousClock`, never the injected clock), dropped, failed. One line when the flush count reaches `traceEvery`, and one after any explicit `flush()` that had records to write; then the counters reset. Exact text: `destinationFlush flushes=<n> records=<n> batches=<n> maxBatchMs=<one decimal> dropped=<n> failed=<n>`. The public factory passes `SendTraceSink(url:).write` when `traceURL` is set.

- [ ] **Step 1: Write the failing tests.** Fixtures as Task 2 plus `db = try AppDatabase.makeInMemory()`, `clock = TestClock()`, `store = DestinationStore.database(db, clock: clock)` unless a test names its tuning, and a helper `rows(db) -> (learned: [LearnedDestinationRow], known: [KnownDestinationRow], peers: [LearnedPeerRow])`. Every time in a record is a whole second, so a record read back compares equal with `==`. Tests that read trace lines pass `trace: { line in lines.withValue { $0.append(line) } }` with `lines: LockIsolated<[String]>`.

```swift
@Test func destinationDatabaseASaveWaitsForTheFlushIntervalThenIsWritten() async throws
// save one full record; await clock.advance(by: .milliseconds(1_900)); Task.sleep 50 ms real
#expect(try await rows(db).known.isEmpty)
// await clock.advance(by: .milliseconds(100)); poll up to 2 s real
#expect(try await rows(db).known.map(\.destinationHashHex) == [hash.hexString])

@Test func destinationDatabaseLaterSavesDoNotPushTheFlushBack() async throws
// save A at 0; advance 1.5 s; save B; advance 0.5 s; poll
#expect(Set(try await rows(db).known.map(\.destinationHashHex)) == [a.hexString, b.hexString])

@Test func destinationDatabaseFlushReturnsOnlyAfterTheCommit() async throws
// hold the database's writer: a detached task runs db.write { _ in entered.signal(); release.wait() }
// after `entered`: save one record; start `Task { await store.flush(); returned.setValue(true) }`; Task.sleep 300 ms real
#expect(returned.value == false)          // the write is queued behind the held writer, so flush is still waiting
// release.signal(); await the flush task; read with no polling and no clock advance
#expect(try await rows(db).learned.count == 1)

@Test func destinationDatabaseARowReadsBackAsItWasSaved() async throws
// record with known (linkCost 3.25, stampValue 9.5, a ratchet and ratchetReceived), learned, peer (stampCost 8)
#expect(await store.load([hash]) == [record])
#expect(try await rows(db).known.first == KnownDestinationRow(hash: hash, destination: record.known!))
#expect(try await rows(db).learned.first == LearnedDestinationRow(hash: hash, destination: record.learned!))

@Test func destinationDatabaseLoadSeesWhatIsStillBuffered() async
// save, no flush, no clock advance
#expect(await store.load([hash]).count == 1)

@Test func destinationDatabaseSavesForOneDestinationInOneWindowWriteOneRow() async throws
// save known at t0, then known at t0 + 5 with linkCost 2; flush
#expect(try await rows(db).known.count == 1); #expect(try await rows(db).known.first?.linkCost == 2)
#expect(lines.value.last?.contains(" records=1 batches=1 ") == true)      // two saves, one write

@Test func destinationDatabaseAnOlderSaveArrivingSecondDoesNotReplaceTheNewerOne() async throws   // Review Focus 1
// save known at t0 + 5 (linkCost 2), then known at t0 (linkCost 1); flush
#expect(try await rows(db).known.first?.linkCost == 2)

@Test func destinationDatabaseAnUpsertKeepsTheRowItUpdates() async throws
// save A and B, flush; read A's rowid: SELECT rowid FROM knownDestinationRows WHERE destinationHashHex = ?
// save A again at t0 + 5, flush
#expect(rowidAfter == rowidBefore)        // delete-then-insert would hand A a new rowid above B's
#expect(try await rows(db).known.count == 2)

@Test func destinationDatabaseAPartialRecordTouchesOnlyItsOwnTable() async throws
// save a full record, flush; save Record(hash, peer: peer(t0 + 5, name: "new")), flush
#expect(try await rows(db).peers.first?.displayName == "new")
#expect(try await rows(db).known == knownBefore); #expect(try await rows(db).learned == learnedBefore)
// save Record(hash, known: known(t0 + 9)), flush  →  the learned row is still there

@Test func destinationDatabaseAFlushWritesBatchesOfAtMostBatchSize() async throws
// tuning batchSize 2, traceEvery 1; lines: LockIsolated<[String]>; save 5 records; flush
#expect(lines.value.count == 1)
#expect(lines.value[0].hasPrefix("destinationFlush flushes=1 records=5 batches=3 maxBatchMs="))
#expect(lines.value[0].hasSuffix(" dropped=0 failed=0"))
#expect(try await rows(db).known.count == 5)

@Test func destinationDatabaseAFullBufferDropsANewDestinationAndStillUpdatesABufferedOne() async throws
// tuning bufferLimit 2; save A, B, C (all at t0), then A at t0 + 5 with linkCost 2; flush
#expect(Set(try await rows(db).known.map(\.destinationHashHex)) == [a.hexString, b.hexString])
#expect(try await rows(db).known.first { $0.destinationHashHex == a.hexString }?.linkCost == 2)
#expect(lines.value.last?.hasSuffix(" dropped=1 failed=0") == true)

@Test func destinationDatabaseAFailedBatchIsCountedAndDoesNotStopTheStore() async throws
// database = try DatabaseQueue()  (no migration, so no tables); save one record; flush
#expect(lines.value.last?.hasSuffix(" dropped=0 failed=1") == true)
// a second save and flush returns too (the store is not stuck)

@Test func destinationDatabaseExpireDeletesEachTableByItsOwnCutoff() async throws
// A: learned at t0 - 1, known at t0 - 50, peer at t0 - 150, inserted directly with the row types' own
//    `insert` (the store's deletes must compare against dates as the row types write them)
// B: all parts at t0, saved through the store but NOT flushed
// await store.expire(Cutoffs(learnedBefore: t0, knownBefore: t0 - 100, peersBefore: t0 - 200))
#expect(try await rows(db).learned.map(\.destinationHashHex) == [b.hexString])
#expect(Set(try await rows(db).known.map(\.destinationHashHex)) == [a.hexString, b.hexString])
#expect(Set(try await rows(db).peers.map(\.destinationHashHex)) == [a.hexString, b.hexString])
// then expire(Cutoffs(all three: t0 + 1))  →  all three tables empty

@Test func destinationDatabaseAReleasedStoreWritesNothing() async throws
// var store: DestinationStore? = .database(db, clock: clock); save; store = nil
// await clock.advance(by: .seconds(10)); Task.sleep 100 ms real
#expect(try await rows(db).known.isEmpty)
```

- [ ] **Step 2: Run to verify they fail.**

Run: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter destinationDatabase`
Expected: build error, `type 'DestinationStore' has no member 'database'`.

- [ ] **Step 3: Implement `DestinationStoreDatabase.swift`** to the Interfaces block and the behaviour list.

- [ ] **Step 4: Run to verify they pass.**

Run: the Step 2 command.
Expected: 14 tests pass.

- [ ] **Step 5: Mutation batch.** Copy the source file to `NOTES/task4-orig/`. In one edit: the timer sleeps twice `flushInterval`, restarts on every save and holds the actor strongly; `flush()` stops waiting for the database after 50 ms and returns; the buffer becomes a list of every save in arrival order, written one upsert per save (no absorbing, no limit); a flush writes everything in one transaction; the upsert becomes delete-then-insert and writes all three tables for every record (a nil part deletes its row); `load` does not flush first and leaves `peer` out of what it returns; `expire` does not flush first and uses `knownBefore` for all three tables; a failed batch is not counted. Each mutation is narrow on purpose, so a test fails for its own reason and not because an earlier step broke. Run the filter once. Expected: all 14 fail. Restore, confirm with `diff`, run again. Expected: 14 pass.

- [ ] **Step 6: Commit.** `feat: GRDB destination store (bounded buffer, upsert batches, expiry by delete)`.

---

### Task 5: The on-disk database is a write-ahead pool

**Files:**
- Modify: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/Database.swift:399–409` (`makeOnDisk(path:)`; `makeInMemory()` stays a queue)
- Test: `APP/ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/DatabasePoolTests.swift`

**Interfaces:**
- Consumes: `AppDatabase.migrator()`, Task 4's `DestinationStore.database(_:clock:tuning:trace:)`.
- Produces: `AppDatabase.makeOnDisk(path: String) throws -> any DatabaseWriter` returns a migrated `DatabasePool` (GRDB's default pool configuration, which sets write-ahead mode). Signature unchanged.

- [ ] **Step 1: Write the failing tests.** Each makes its own folder under `FileManager.default.temporaryDirectory` (`databasePoolTests-<UUID>`) and removes it at the end.

```swift
@Test func databasePoolTheOnDiskDatabaseIsAWriteAheadPool() throws
let database = try AppDatabase.makeOnDisk(path: path)
#expect(database is DatabasePool)
#expect(try database.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") } == "wal")

@Test func databasePoolARollbackJournalFileOpensWithItsRowsIntact() throws          // Review Focus 4
// do { let old = try DatabaseQueue(path: path); try AppDatabase.migrator().migrate(old)
//      insert one Message and one KnownDestinationRow
//      #expect(journal_mode == "delete") }           // the file the shipped build leaves behind
let reopened = try AppDatabase.makeOnDisk(path: path)
#expect(try reopened.read { try Message.all.fetchAll($0) }.count == 1)
#expect(try reopened.read { try KnownDestinationRow.all.fetchAll($0) }.count == 1)
#expect(try reopened.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") } == "wal")

@Test func databasePoolAReadCompletesWhileAWriteIsOpen() async throws               // Review Focus 5
// a detached task runs database.write { db in insert a KnownDestinationRow; entered.signal(); release.wait() }
// after `entered`: race  database.read { KnownDestinationRow.fetchCount }  against a 2 s timeout
#expect(readFinishedBeforeTheTimeout)
#expect(countSeenByTheRead == 0)          // the open transaction is not visible
// release.signal(); after the write task ends the count is 1

@Test func databasePoolTheStoreWritesAndLoadsThroughAnOnDiskPool() async throws
// store = DestinationStore.database(try AppDatabase.makeOnDisk(path: path), clock: TestClock())
// save a full record, flush
#expect(await store.load([hash]) == [record])
```

- [ ] **Step 2: Run to verify they fail.**

Run: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter databasePool`
Expected: the first three fail (`is DatabasePool` false, `journal_mode` is `delete`, the read times out); the fourth passes on a queue too (Step 5 does not need to break it; it is the spec's "store against an on-disk pool" check and is proved by Task 4's batch).

- [ ] **Step 3: Implement.** `makeOnDisk(path:)` opens `DatabasePool(path:)`, migrates, returns it.

- [ ] **Step 4: Run to verify they pass.** Expected: 4 tests pass.

- [ ] **Step 5: Nothing else assumes a queue.**

Run: `grep -rn "DatabaseQueue" APP/ReTiCAMsgrCore/Sources APP/ReTiCAMsgr`
Expected: only `makeInMemory()`.

- [ ] **Step 6: One-off whole-suite run on a pool (not committed).** A queue made every read wait for the write in front of it; a pool does not, and tests run on the in-memory queue, so they cannot show code that leaned on the waiting. Copy `Database.swift` (with Step 3 applied) to `NOTES/task5-orig/`. Temporarily make `makeInMemory()` return a `DatabasePool` at a fresh temporary path, run the full app package suite to `NOTES/task5-pool-suite.log`, then copy the file back and confirm with `diff`.
Expected: the same set passes as the baseline. Each new failure is a finding: if it is production code reading before its own write has committed, fix it test-first in this task; if it is a test reading too early, write it down in `NOTES/task5-pool-findings.md` and leave the test.

- [ ] **Step 7: Mutation batch.** `makeOnDisk` goes back to `DatabaseQueue(path:)`. Run the filter once. Expected: the first three fail. Restore, run again. Expected: 4 pass.

- [ ] **Step 8: Commit.** `feat: on-disk database is a WAL DatabasePool`.

---

### Task 6: The app uses the store

**Files:**
- Modify: `APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift` (sites listed below)
- Modify: `APP/ReTiCAMsgr/AppRuntime.swift:149–150` (install the store)
- Modify (doc comments): `LearnedDestinationRow.swift`, `KnownDestinationRow.swift`, `LearnedPeerRow.swift`, and the table comments in `Database.swift` that describe the debounced snapshot
- Create: `APP/ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/DestinationStoreSupport.swift`, `…/DestinationWiringTests.swift`
- Delete: `…/LearnedIdentitySaveTests.swift`
- Modify: `…/AppFeatureTests.swift`, `…/RatchetPersistenceTests.swift`, `…/ScannedContactKeyTests.swift`, `…/AppWorld.swift`, `APP/ReTiCAMsgrTests/AppRuntimeTests.swift`

**Interfaces:**
- Consumes: `DependencyValues.destinationStore`; `DestinationStore.database(_:traceURL:)` and the test factory; `DestinationStore.Cutoffs`; the Save effects and `LXMFNode.State.destinationRecord(for:)` of Task 3.
- Produces: `AppFeature.destinationExpiryInterval: Duration = .seconds(6 * 60 * 60)`; `CancelID.destinationExpiry`. No action, state field or helper of the old persistence path remains.

**What changes in `AppFeature.swift`** (numbers as of e06d8a2):

| Site | Change |
|---|---|
| Dependencies | add `@Dependency(\.destinationStore) var destinationStore` |
| `learnedUnsaved` (:254), `_flushLearnedDestinations` (:1070, handler :1816–1832), `CancelID.learnedDebounce` (:1115), `destinationSnapshots` (:1154), `DestinationSnapshotGate` (:5548–5571), `writeDestinationSnapshot` (:5576–5585), `writeLearnedDestinations` (:5533), `saveLearnedNow` (:5642–5654), `writeKnownDestinations` (:5671–5678) | delete |
| Early-save reducers (:1285–1298) | a validated `messageReceived` returns `.run { await destinationStore.flush() }` (the sender's announce was reduced before their message could verify, so its Save is already in the buffer); an unvalidated one returns `.none` as today. `.storedSendersIdentified(senders)` is different: the same announce that started the Save leads to this action, and the two effect tasks are not ordered. So it reads the rows from state and saves them itself before flushing: `let records = senders.map { state.node.client.destinationRecord(for: $0) }`, then `.run { await destinationStore.save(records); await destinationStore.flush() }`. Both are unconditional (`learnedUnsaved` is gone); the comments above them are rewritten to say this |
| Known restore (:1371–1398) | before reading: `await destinationStore.expire(cutoffs)` with all three cut-offs (`date.now` minus `AppFeature.pathExpiry`, `AppFeature.knownDestinationExpiry`, `LXMFNode.stampCostExpiry`); the `delete()` goes; `database.write` becomes `database.read` |
| Learned-peer restore (:1447–1477), learned restore (:1478–1509) | the `delete()` goes; `database.write` becomes `database.read` |
| `.onLaunch` | also start a repeating effect: `for await _ in clock.timer(interval: AppFeature.destinationExpiryInterval)` calling `destinationStore.expire` with cut-offs computed from `date.now` at each tick; `.cancellable(id: CancelID.destinationExpiry, cancelInFlight: true)`; `[date]` in the capture list |
| `.backgrounded` (:1686–1692), `.terminating` (:1753–1761) | `.run { await destinationStore.flush() }` where `saveLearnedNow(&state)` was |
| `.scannedContactKey` (:2327–2341) | keep the `rehydrateKnownDestinations([hash: entry])` send; in place of `.send(._flushLearnedDestinations)`: `.run { await destinationStore.save([.init(hash: hash, known: entry)]); await destinationStore.flush() }` |
| `.pathLearned` arm (:2713–2770) | keep `reachablePeers.insert` and `groupDispatch`; remove `learnedUnsaved.insert`, the debounce and the `LearnedPeerRow` write; the arm returns `groupDispatch` |

`AppRuntime.build()`: beside `$0.defaultDatabase = database`, add `$0.destinationStore = .database(database, traceURL: sendTraceURL)`.

**Tests: what happens to each existing one**

| Existing test | Fate |
|---|---|
| `LearnedIdentitySaveTests`: `aSendersIdentityIsSavedWhenTheirMessageIsStored`, `aSendersIdentityLearnedAfterTheirMessageIsSavedAtOnce`, `forgedMessagesNamingAJustAnnouncedSenderSaveNothingEarly`, `aMacQuitSavesWhatWasLearned` | rewritten in `DestinationWiringTests.swift` under the names in Step 2 |
| `LearnedIdentitySaveTests`: `anIdentityWithNoStoredMessageWaitsForTheDebounce`, `anOlderDestinationSnapshotNeverOverwritesANewerOne`; `AppFeatureTests`: `rapidPathLearnedEventsAreCoalesced` | deleted; Task 4 covers them (`…ASaveWaitsForTheFlushIntervalThenIsWritten`, `…AnOlderSaveArrivingSecondDoesNotReplaceTheNewerOne`, `…SavesForOneDestinationInOneWindowWriteOneRow` and `…LaterSavesDoNotPushTheFlushBack`) |
| `AppFeatureTests`: `backgroundedFlushesLearnedDestinationsImmediately`, `backgroundedFlushesKnownDestinationsImmediately` | deleted; replaced by `destinationWiringBackgroundingWritesWhatWasJustHeard` |
| `AppFeatureTests`: `expiredLearnedDestinationsArePrunedAtLaunch`, `expiredKnownDestinationsArePrunedAtLaunch` | deleted; replaced by `destinationWiringExpiredRowsAreDeletedAtLaunch`, which keeps their state assertions |
| `AppFeatureTests`: `peerStampCostSurvivesRestartAndIsSpent`, `learnedPathSurvivesRestartAndIsReachableWithoutAnnounce`, `knownDestinationLinkCostSurvivesRestart`; `RatchetPersistenceTests`: `peerRatchetSurvivesRelaunchViaKnownDestinationRow` | kept in place under their names. Session 1 (seed state, `.pathLearned` or `.backgrounded`, wait) becomes a direct write through the store: `let destinations = DestinationStore.database(db)`, `await destinations.save([Record(…)])` with the same values, `await destinations.flush()`. The row assertions and session 2 stay as they are. Comments that describe the debounce are rewritten to say what the test now does |
| `ScannedContactKeyTests`: `scannedKeyIsWrittenToTheDatabase` | moved to the wiring file as `destinationWiringAScannedKeyIsWrittenAtOnce` |
| `AppWorld.swift` `Phone.makeStore()` (:1697) | add `$0.destinationStore = .database(database, clock: world.clock)`, a new store per process; `quit()`'s comment loses "the learned-destination flush". `aMemberWhoseAppDiedRightAfterFirstHearingTheSenderStillGetsPostsInTheGroup` (both endings) must pass unchanged |
| Tests that advance a clock 30 s "to let the debounce fire" (`UnverifiedSenderTests.swift:223`, `UnverifiedGroupRecheckTests.swift:134`) | left alone |

- [ ] **Step 1: Remove the old persistence path.** Apply the "delete" row of the table and the `.pathLearned` row, and remove every use so the package builds: for now `.backgrounded`, `.terminating`, the early-save reducers and `.scannedContactKey` simply lose their save. Delete the tests marked deleted and `LearnedIdentitySaveTests.swift`. Leave the launch deletes in place.

Run: `swift build --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --build-tests`
Expected: the only errors are the uses of `_flushLearnedDestinations` in two kept tests (`learnedPathSurvivesRestartAndIsReachableWithoutAnnounce`, `knownDestinationLinkCostSurvivesRestart`), which Step 2 rewrites.

- [ ] **Step 2: Write the tests.**

`DestinationStoreSupport.swift` (shared by the test target):

```swift
/// `peer`'s LXMF delivery announce as raw bytes for `.received`.
func destinationTestAnnounce(of peer: Identity, displayName: String? = "Peer", stampCost: Double? = nil) -> Data
/// Hears that announce on `interfaceID` and waits for `.pathLearned`. Registers the interface
/// first if the transport ignores packets on an unknown one (find out when writing it; say which in the comment).
@MainActor func hearDestinationAnnounce(_ store: TestStoreOf<AppFeature>, of peer: Identity,
                                        on interfaceID: InterfaceID = DefaultNode.entry.interfaceID,
                                        stampCost: Double? = nil) async
/// The destination hashes (hex) present in each of the three row tables.
func savedDestinations(_ db: any DatabaseWriter) async throws -> (learned: Set<String>, known: Set<String>, peers: Set<String>)
```

`DestinationWiringTests.swift`: a file-private `makeStore(_ db:, identity:, clock:, destinations:)` with the standard dependency block (as `LaunchScaleTests.swift`'s `makeStore`), `$0.continuousClock = clock`, `$0.destinationStore = destinations`, and `initial.node.client.deliveryDestinationHash` set as `LearnedIdentitySaveTests` did. Each test builds `destinations = DestinationStore.database(db, clock: clock)` on the same `TestClock`, which it does not advance unless it says so. `peerHex` is the peer's delivery hash in hex. "Read at once" means after `await store.finish()` with no clock advance.

```swift
@MainActor @Test func destinationWiringADeliveryAnnounceReachesAllThreeTablesAfterTheFlushInterval() async throws
// hearDestinationAnnounce(store, of: peer, stampCost: 8)
#expect(try await savedDestinations(db).known.isEmpty)                    // nothing before the interval
// await clock.advance(by: .seconds(2)); poll up to 2 s real
let saved = try await savedDestinations(db)
#expect(saved.learned == [peerHex]); #expect(saved.known == [peerHex]); #expect(saved.peers == [peerHex])
#expect(store.state.reachablePeers.contains(peerHex))

@MainActor @Test func destinationWiringBackgroundingWritesWhatWasJustHeard() async throws      // Review Focus 3
// hear the announce; await store.send(.backgrounded); await store.finish(); read at once
#expect(saved.learned == [peerHex]); #expect(saved.known == [peerHex]); #expect(saved.peers == [peerHex])

@MainActor @Test func destinationWiringAMacQuitWritesWhatWasJustHeard() async throws           // Review Focus 3
// hear the announce; await store.send(.terminating); await store.finish(); read at once
#expect(saved.learned == [peerHex]); #expect(saved.known == [peerHex])

@MainActor @Test func destinationWiringASendersIdentityIsWrittenWhenTheirMessageIsStored() async throws
// hear sender's and other's announces; send .messageReceived(message(from: sender, to: me), signatureValidated: true, …)
// poll up to 2 s real, clock not advanced
#expect(saved.learned == [senderHex, otherHex])

@MainActor @Test func destinationWiringAnIdentityLearnedAfterItsStoredMessageIsWrittenAtOnce() async throws
// .messageReceived(…, signatureValidated: false, …) first; then hear the sender's announce; poll, clock not advanced
#expect(saved.learned.contains(senderHex))

@MainActor @Test func destinationWiringIdentifiedSendersAreSavedFromStateThenFlushed() async throws
// destinations = a recording store: calls: LockIsolated<[String]>, saved: LockIsolated<[DestinationStore.Record]>
//   save appends "save" and its records, flush appends "flush"
// seed the sender with .rehydrateKnownDestinations and .rehydrateLearnedDestinations (they save nothing)
// await store.send(.storedSendersIdentified([senderHash])); await store.finish()
#expect(calls.value == ["save", "flush"])
#expect(saved.value == [store.state.node.client.destinationRecord(for: senderHash)])
#expect(saved.value.first?.known != nil); #expect(saved.value.first?.learned != nil)

@MainActor @Test func destinationWiringForgedMessagesWriteNothingEarly() async throws
// hear the sender's announce; three forged messages (signatureValidated: false); poll 2 s real
#expect(try await savedDestinations(db).learned.isEmpty)
// await clock.advance(by: .seconds(2)); poll  →  #expect(saved.learned == [senderHex])

@MainActor @Test func destinationWiringAScannedKeyIsWrittenAtOnce() async throws
// await store.send(.scannedContactKey(ScannedContact(addressHex: aliceAddress, publicKey: alice.publicKey)))
// await store.finish(); read at once
let rows = try await db.read { try KnownDestinationRow.all.fetchAll($0) }
#expect(rows.map(\.destinationHashHex) == [aliceAddress])
#expect(rows.first?.publicKeyHex == alice.publicKey.hexString)

@MainActor @Test func destinationWiringExpiredRowsAreDeletedAtLaunch() async throws
// insert directly: for each of the three tables one row a day past its cut-off and one an hour old
// (cut-offs: Transport.pathExpiry, Transport.knownDestinationExpiry, LXMFNode.stampCostExpiry before `now`)
// await store.send(.onLaunch); receive the three rehydrate actions; await store.finish()
#expect(try await savedDestinations(db) == (learned: [freshHex], known: [freshHex], peers: [freshHex]))   // compare field by field
#expect(store.state.node.client.endpoint.transport.knownDestinations[expiredHash] == nil)
#expect(store.state.node.client.endpoint.transport.knownDestinations[freshHash]?.linkCost == 3.25)

@MainActor @Test func destinationWiringExpiredRowsAreDeletedWhileTheAppRuns() async throws
// await store.send(.onLaunch) on an empty database; settle; insert one expired KnownDestinationRow directly
// await clock.advance(by: AppFeature.destinationExpiryInterval); poll up to 2 s real
#expect(try await savedDestinations(db).known.isEmpty)
```

`AppRuntimeTests.swift` (hosted; real clock):

```swift
@MainActor @Test func appRuntimeSavesDestinationsToItsDatabase() async throws                   // Review Focus 2
// let f = try Fixture(); f.runtime.build(); let alice = Identity()
// f.runtime.store?.send(.scannedContactKey(ScannedContact(addressHex: <alice's delivery hash, hex>, publicKey: alice.publicKey)))
// poll f.database up to 5 s for a KnownDestinationRow
#expect(rows.map(\.publicKeyHex) == [toHex(alice.publicKey)])
```

Rewrite session 1 of the four kept tests as the table says.

- [ ] **Step 3: Run to verify they fail.**

Run: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter destinationWiring`
Expected: three pass already and are proved by Step 6 instead: `…ADeliveryAnnounceReachesAllThreeTablesAfterTheFlushInterval` and `…ForgedMessagesWriteNothingEarly` (Tasks 3 and 4 carry them), `…ExpiredRowsAreDeletedAtLaunch` (the old launch deletes are still there). The other seven fail on missing rows or missing store calls.

- [ ] **Step 4: Implement** the remaining rows of the `AppFeature.swift` table, the `AppRuntime` line, the `AppWorld` line and the doc comments.

- [ ] **Step 5: Run to verify they pass.**

Run: the Step 3 command. Expected: 10 pass.
Run: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter SurvivesRe`. Expected: everything it matches passes, the four kept tests among them (`peerStampCostSurvivesRestartAndIsSpent`, `learnedPathSurvivesRestartAndIsReachableWithoutAnnounce`, `knownDestinationLinkCostSurvivesRestart`, `peerRatchetSurvivesRelaunchViaKnownDestinationRow`).
Run: the hosted-tests command. Expected: `ReTiCAMsgrTests` all pass, `appRuntimeSavesDestinationsToItsDatabase` among them.

- [ ] **Step 6: Mutation batch.** Copy `AppFeature.swift`, `AppRuntime.swift` and `LIB/Sources/ReTiCATransport/Transport.swift` to `NOTES/task6-orig/`. In one edit: `.backgrounded`, `.terminating`, the validated-message reducer, `.storedSendersIdentified` and `.scannedContactKey` no longer call the store; an unvalidated `messageReceived` flushes; the launch effect and the repeating effect call `expire` with all three cut-offs at `Date.distantPast`; `AppRuntime` does not install the store; `Transport.destinationSave` returns `.none`; the launch restores return no rows (`[]` in place of each `fetchAll`). Run the wiring filter, the `SurvivesRe` filter and the hosted tests once each. Expected: all 10 wiring tests fail, the four kept tests fail, `appRuntimeSavesDestinationsToItsDatabase` fails. Restore all three files, confirm with `diff`, rerun the three commands. Expected: all pass.

- [ ] **Step 7: The store is the only writer.**

Run: `grep -rn "LearnedDestinationRow\|KnownDestinationRow\|LearnedPeerRow" APP/ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift`
Expected: only the three launch reads and comments; no `insert`, no `delete`.

Run: `grep -rn "_flushLearnedDestinations\|learnedUnsaved\|saveLearnedNow\|DestinationSnapshotGate\|learnedDebounce" APP --include=*.swift`
Expected: no matches.

- [ ] **Step 8: Full suites and builds.** Full library run, full app package run (to `NOTES/task6-app.log`), both app builds, hosted tests; one at a time.
Expected: the same sets pass as the baselines, minus the tests this task deleted, plus the new ones; both builds succeed.

- [ ] **Step 9: Commit** on the app branch: `feat: destinations are saved per row through the store; the 30 s snapshot is gone`.

---

### Task 7: Measure on the phone, set the tuning, clean up

**Files:**
- Create: `NOTES/flush-summary.py`, `NOTES/measurement.md`
- Modify (only if the measurement says so): the defaults in `DestinationStoreTuning`

**Interfaces:**
- Consumes: the trace lines `slowReduce ms=… action=… learned=N known=N …` and `destinationFlush flushes=… records=… batches=… maxBatchMs=… dropped=… failed=…` in `Documents/send-trace.log`; `/tmp/ReTiCaMsgr/split-tables/slow-reduce-before.py` from stage 1 (usage `python3 -I slow-reduce-before.py LOG BEFORE_TIME`; if it is gone, rewrite it from the regex `^(\S+) slowReduce ms=([\d.]+) action=(\S+) learned=(\d+) known=(\d+)`).
- Device: Atli, iPhone 13 mini `00008110-001600310E79801E`, bundle `co.lithobyte.ReTiCaMsgr`. CoreDeviceError 4016 means the phone is locked: ask the user to unlock it.

- [ ] **Step 1: Build release.** `xcodebuild -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -configuration Release -destination generic/platform=iOS -derivedDataPath DD -allowProvisioningUpdates build`. Expected: `BUILD SUCCEEDED`.

- [ ] **Step 2: Install and launch**, noting the wall-clock time: `xcrun devicectl device install app --device 00008110-001600310E79801E <the .app under DD/Build/Products/Release-iphoneos>`, then `xcrun devicectl device process launch --device 00008110-001600310E79801E --terminate-existing co.lithobyte.ReTiCaMsgr`. This first launch converts the phone's database file to write-ahead mode; ask the user to confirm their chats are all there.

- [ ] **Step 3: Run at least 10 minutes** in the foreground, connected to the hub (ask the user to keep the phone awake and say when the time is up).

- [ ] **Step 4: Relaunch and wait one minute.** Launch again with `--terminate-existing` (the process is killed with no `.backgrounded`), note the time, wait a minute.

- [ ] **Step 5: Pull the trace.** `xcrun devicectl device copy from --device 00008110-001600310E79801E --domain-type appDataContainer --domain-identifier co.lithobyte.ReTiCaMsgr --source Documents/send-trace.log --destination NOTES/send-trace.log`.

- [ ] **Step 6: Summarise.** Run the stage 1 script over the first run. Write `NOTES/flush-summary.py` (run with `python3 -I`): for lines after a given time matching `destinationFlush flushes=(\d+) records=(\d+) batches=(\d+) maxBatchMs=([\d.]+) dropped=(\d+) failed=(\d+)`, print the totals, the largest `maxBatchMs`, and records per flush.

- [ ] **Step 7: Apply the gate and write `NOTES/measurement.md`.**

| Check | Bar |
|---|---|
| Announce reduces in the first run | none at or above 8 ms (the spec's bar; the stage 1 result must hold with a Save effect on every announce) |
| `destinationFlush` lines | present; `dropped` total 0; `failed` total 0 |
| Longest batch | under 50 ms (our call). If not: halve `batchSize`, commit `tune: destination store batch size`, rebuild, repeat Steps 1–6 |
| What a kill keeps | the `known=` count in the second launch's `transport.rehydrateKnownDestinations` slow line is at least 99 % of the `known=` in the last `slowReduce` line before the relaunch |

`measurement.md` records: build commits, times, the per-action slow-reduce table, the flush totals, the tuning that stands, and anything that missed its bar. `dropped` above 0 or `failed` above 0 is not tuned away: stop and report it.

- [ ] **Step 8: Reclaim build space.** `pgrep -fl xcodebuild`, `pgrep -fl swift-build` (expected: nothing of this lane's running); `du -sh` on `LIBBUILD`, `APPBUILD`, `DD`; delete the three; keep `NOTES`.

- [ ] **Step 9: Report to the user:** the gate table with results, the tuning, both branch tips, the space freed, and: neither branch is pushed or merged; at merge time the library branch must reach library `main` before the app branch can build against `main`; `LINK` and the hidden `Package.swift` edit stay until the app worktree is removed and go with it; the first launch of this build on any device converts its database to write-ahead mode, and an older build can still open that file.
