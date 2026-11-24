# Split tables (stage 1 of human-scale state) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A keyed write into any of the eight network-sized tables on TCA state copies one small piece of the table instead of the whole table, with no change in behaviour.

**Architecture:** Two public value types in `ReTiCATransport`, `SplitDictionary` and `SplitSet`, each hold 256 ordinary Swift collections chosen by one byte of the key. They offer the dictionary and set members the code and tests already use, so the eight declarations change type and nearly every call site compiles as written. Restore and sweep code keeps its copy-out, change, assign-once shape on a local split table.

**Tech Stack:** Swift 6 (tools 6.3 library, 6.0 app core), TCA 1.26 `@ObservableState`, CustomDump (re-exported by ComposableArchitecture), swift-testing, SwiftPM, xcodebuild, devicectl.

**Spec:** `docs/superpowers/specs/2026-11-24-human-scale-state-design.md` in the app worktree (sections "Split tables", "Stages" item 1, "Constraints", "Tests"). Until Task 1 moves it, it sits untracked in `/Users/ell/development/ios/apps/ReTiCAMsgr-launch-lag/`.

**Scope:** Stage 1 only. The spec gates each stage on a phone measurement, and the signatures of stages 2 and 3 depend on the code as this stage leaves it. Each later stage gets its own plan after Task 5 here passes.

## Paths and names

| Name | Value |
|---|---|
| `LIB` | `/Users/ell/development/ios/pods/ReTiCA-worktrees/split-tables`, branch `feat/split-tables` from library `main` (8a40a4c when the spec was written) |
| `APP` | `/Users/ell/development/ios/apps/ReTiCAMsgr-split-tables`, branch `feat/split-tables` from `fix/launch-ui-freeze` 5eb205c |
| `LINK` | `/Users/ell/development/ios/pods/ReTiCA-worktrees/split-tables-app-link` (a folder of six symlinks, see Task 1) |
| `NOTES` | `/tmp/ReTiCaMsgr/split-tables/` (scripts, logs, commit messages; kept) |
| `LIBBUILD` | `/tmp/ReTiCaMsgr/split-tables-lib-build` (library SwiftPM scratch; disposable) |
| `APPBUILD` | `/tmp/ReTiCaMsgr/split-tables-app-build` (app core SwiftPM scratch; disposable) |
| `DD` | `/tmp/ReTiCaMsgr/dd-split-tables` (xcodebuild DerivedData; disposable) |

Commands used throughout:

- Library tests: `swift test --package-path LIB --scratch-path LIBBUILD --filter <prefix>`. Full run: the same without `--filter`, with `--no-parallel`. Known flake: `pnNodeOfferRejectedWithInvalidPeeringKey`.
- App core tests: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter <prefix>`.
- App builds: `xcodebuild -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -destination 'generic/platform=iOS Simulator' -derivedDataPath DD build`, and the same with `'generic/platform=macOS'`.

## Global Constraints

- State stays a value type. The spec's anti-goal, verbatim: "A reference type holding table data inside state." The split types are structs holding arrays of dictionaries or sets, nothing else.
- Verbatim: "Library and app, no behaviour change." No table gains or loses a row because of this work.
- Verbatim: "256 small collections keyed by the first byte of the hash". The eight tables: `learned`, `knownDestinations`, `announceCache`, `announceBlobs` (transport), `learnedPeers` (node), `knownIdentities`, `knownPaths` (router), `reachablePeers` (app). `failedRoutes` and `clientIdentities` are out of scope.
- Verbatim: "Existing library tests run unchanged in the default mode." Anti-goal: "Existing library tests rewritten in bulk." A test may change only where the compiler refuses a whole-table assignment or comparison, and only by wrapping (`SplitDictionary(x)`, `SplitSet(x)`) or reading `.flatDictionary` / `.flatSet`. No assertion changes meaning.
- When the compiler asks for a `Dictionary` or `Set` member the split type lacks, add that member to the split type with the standard library's name and meaning, plus one assertion in `SplitTableTests.swift`. Do not rewrite the call site, with the exceptions Task 4 lists by line.
- When a type that contains a table declares a conformance the split type lacks, add the conditional conformance to the split type. Never drop it from the container.
- Verbatim: "never write per element into a collection on state inside a loop (copy out, change, assign once). The existing restore and sweep code follows this and must keep doing so."
- The rehydrate action payloads stay plain dictionaries: `rehydrateLearnedDestinations([Data: LearnedDestination])`, `rehydrateKnownDestinations([Data: KnownDestination])`, and the app's `rehydrateLearnedPeers` and `rehydrateLearnedDestinations`.
- Test verification, the user's global rule: (a) all pass; (b) mutate the production code in one batch and see every new or changed test fail in one run; (c) revert and see all pass. Only then commit. A mutation that leaves a test green means the test is wrong: fix it and restart from (a). Anything unexpected: stop and diagnose.
- Our call, open to overruling: a test whose only edit is a type wrap in its setup is not re-verified by mutation. Every new test is.
- The measurement bar, verbatim: "no announce reduce at or above 8 ms in release on the iPhone 13 mini, as reported by `SlowReduceTrace`".
- Verbatim: "Nothing lands on either repository's `main` until the user says so." and "Pushing, and merging either branch, stay the user's decisions." Commits go on the two `feat/split-tables` branches only.
- The committed `ReTiCAMsgrCore/Package.swift` must keep `../../../pods/ReTiCA`. The link-folder paths never reach a commit (Task 1 hides them; Tasks 4 and 5 re-check).
- Shell: one command per Bash call. No pipes, `&&`, `;`, `$(...)`, or scripts inlined into an interpreter; write a script file under `NOTES` and run it. Use `git -C <path>` instead of `cd`. Never run `swift test` and `xcodebuild` at the same time.
- Build output goes only to `LIBBUILD`, `APPBUILD` and `DD`. Task 5 deletes all three and reports the space freed.
- Commit messages end with the attribution lines the executing session's instructions give.

## Review Focus

1. **A `Data` slice as a key.** Hashes are often slices of a packet (`dropFirst`, `payload[16...]`), with a non-zero `startIndex`. A slice must find the row stored under an equal fresh `Data`, and must not trap. Task 2, `splitTableOddKeysBehaveLikeAnyOtherKey`.
2. **`String` keys that all land in one piece.** `reachablePeers` holds hex strings, which have no hash byte to read. If the byte chosen for a string does not spread, the app's set gains nothing and nothing else would notice. Task 2, `splitTableKeepOldInsertIntoASetOfStringsCopiesOnePiece`.
3. **Equality after different histories.** `TestStore` compares whole states after every action. Two tables holding the same rows must be equal whatever the insertion order, and after a row was added and removed. Task 2, `splitTableEqualityIgnoresHistory`.
4. **An optional-chained write to a missing key.** The sweep runs `knownDestinations[dest]?.ratchet = nil` for keys it has just removed in some orders. That must create no row and leave `count` alone. Task 2, `splitTableInPlaceChangeThroughOptionalChaining`.
5. **A scale test that times nothing.** If ingress control held the test's announces, or an announce skipped the node and router writes, the timing would pass on flat tables too. The scale test asserts that all five counted tables grew by exactly the number of announces. Task 3, `announceScaleAReduceAt40000RowsStaysFlat`.

---

### Task 1: Worktrees, the link folder, and the documents

**Files:**
- Create: `LIB` (library worktree), `APP` (app worktree), `LINK` (six symlinks), `NOTES`
- Modify, never committed: `APP/ReTiCAMsgrCore/Package.swift:13,14,17,20,23`
- Move into `APP` and commit: `docs/superpowers/specs/2026-11-24-human-scale-state-design.md`, `docs/superpowers/plans/2026-11-24-split-tables.md`

**Interfaces:**
- Produces: the paths in "Paths and names"; an app worktree that builds against `LIB`; baseline test results in `NOTES/baseline-library.log` and `NOTES/baseline-app.log`.

- [ ] **Step 1: Create the two worktrees** with superpowers:using-git-worktrees.

```
git -C /Users/ell/development/ios/pods/ReTiCA worktree add /Users/ell/development/ios/pods/ReTiCA-worktrees/split-tables -b feat/split-tables main
git -C /Users/ell/development/ios/apps/ReTiCAMsgr worktree add /Users/ell/development/ios/apps/ReTiCAMsgr-split-tables -b feat/split-tables fix/launch-ui-freeze
```

If library `main` is no longer 8a40a4c, branch from its tip and record the hash in the Step 6 commit message.

- [ ] **Step 2: Create `LINK`** holding these symlinks, one `ln -s` per call:

| Link | Target |
|---|---|
| `LINK/ReTiCA` | `LIB` |
| `LINK/ReTiCAPush` | `/Users/ell/development/ios/pods/ReTiCAPush` |
| `LINK/FCB` | `/Users/ell/development/ios/pods/FCB` |
| `LINK/MeshtasticKit` | `/Users/ell/development/ios/pods/MeshtasticKit` |
| `LINK/MeshCoreKit` | `/Users/ell/development/ios/pods/MeshCoreKit` |
| `LINK/RNodeKit` | `/Users/ell/development/ios/pods/RNodeKit` |

Why six: SwiftPM does not resolve symlinks, so each package's own `../X` resolves beside its link. `ReTiCAPush` names `../ReTiCA` and so lands on `LIB` too. A probe on 2026-11-24 resolved this shape with no identity conflict.

- [ ] **Step 3: Point the app at `LINK` and hide the change.** In `APP/ReTiCAMsgrCore/Package.swift`, replace `../../../pods/` with `../../../pods/ReTiCA-worktrees/split-tables-app-link/` on the five path lines (13, 14, 17, 20, 23). Then:

```
git -C APP update-index --skip-worktree ReTiCAMsgrCore/Package.swift
```

- [ ] **Step 4: Verify the graph and the hiding.**

Run: `swift package --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD show-dependencies --format text`
Expected: every `retica`, `reticapush`, `fcb`, `meshtastickit`, `meshcorekit`, `rnodekit` line shows a path under `split-tables-app-link`; no line contains `Conflicting identity`.

Run: `git -C APP status --short`
Expected: no `Package.swift` line.

- [ ] **Step 5: Record the baselines** before any change. Run the full library suite and the full app core suite (one after the other), saving output to `NOTES/baseline-library.log` and `NOTES/baseline-app.log`. Any failure other than the known flake: stop and report. Later "all pass" steps mean "the same set as this baseline".

- [ ] **Step 6: Move the documents and commit.** Copy the spec and this plan from `/Users/ell/development/ios/apps/ReTiCAMsgr-launch-lag/docs/superpowers/` into the same relative paths in `APP`, commit both on `feat/split-tables` ("docs: human-scale state design and the stage 1 plan"), confirm with `git -C APP show --stat HEAD`, then delete the two untracked originals from the `launch-lag` worktree.

---

### Task 2: The split table types

**Files:**
- Create: `LIB/Sources/ReTiCATransport/SplitDictionary.swift` (`SplitTableKey` and `SplitDictionary`)
- Create: `LIB/Sources/ReTiCATransport/SplitSet.swift`
- Test: `LIB/Tests/ReTiCATransportTests/SplitTableTests.swift`

**Interfaces:**
- Consumes: nothing.
- Produces:

```swift
public protocol SplitTableKey: Hashable {
    /// Which of the 256 pieces holds this key. A pure function of the key's value.
    var splitTableByte: UInt8 { get }
}
extension Data: SplitTableKey {}     // `first ?? 0`: the first byte, 0 for empty; safe on slices
extension String: SplitTableKey {}   // `UInt8(truncatingIfNeeded: hashValue)`. Our call: hex strings
                                     // carry no byte without parsing, and a hash spreads any string.

public struct SplitDictionary<Key: SplitTableKey, Value> {
    var shards: [[Key: Value]]                    // always 256; internal
    public init()
    public init(_ dictionary: [Key: Value])
    public subscript(key: Key) -> Value? { get set }   // with `_modify` yielding `&shards[i][key]`
    public var count: Int { get }
    public var isEmpty: Bool { get }
    public var keys: some Collection<Key> { get }      // lazy, flattened over the pieces
    public var values: some Collection<Value> { get }  // lazy, flattened over the pieces
    public var flatDictionary: [Key: Value] { get }
}
extension SplitDictionary: Sequence {}                 // Element == (key: Key, value: Value)
extension SplitDictionary: ExpressibleByDictionaryLiteral {}
extension SplitDictionary: Equatable where Value: Equatable {}   // synthesized over `shards`
extension SplitDictionary: Sendable where Key: Sendable, Value: Sendable {}
extension SplitDictionary: CustomDumpRepresentable {}  // customDumpValue == flatDictionary

public struct SplitSet<Element: SplitTableKey> {
    var shards: [Set<Element>]                    // always 256; internal
    public init()
    public init<S: Sequence>(_ elements: S) where S.Element == Element
    public func contains(_ member: Element) -> Bool
    @discardableResult public mutating func insert(_ member: Element) -> (inserted: Bool, memberAfterInsert: Element)
    @discardableResult public mutating func remove(_ member: Element) -> Element?
    public var count: Int { get }
    public var isEmpty: Bool { get }
    public var flatSet: Set<Element> { get }
}
extension SplitSet: Sequence {}                        // Element
extension SplitSet: ExpressibleByArrayLiteral {}
extension SplitSet: Equatable {}                       // synthesized over `shards`
extension SplitSet: Sendable where Element: Sendable {}
extension SplitSet: CustomDumpRepresentable {}         // customDumpValue == flatSet
```

Decisions the signatures do not show:

- `Sequence.filter` returns an array of pairs, not a dictionary. Every current use is `.filter { … }.map(\.key)`, which reads the same either way. No `Collection` conformance and no `==` against a plain `Dictionary` or `Set` (it makes literals ambiguous).
- Equality stays synthesized over `shards`. `Array` and `Dictionary` compare storage identity first, so comparing two states that share pieces is cheap. `TestStore` relies on that after every action.
- `Sendable` is conditional because `announceBlobs` holds `RingSet`, which is not `Sendable`.

- [ ] **Step 1: Write the failing tests** in `SplitTableTests.swift`. Every test name starts with `splitTable` so one filter runs them all.

```swift
import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport

private func key(_ first: UInt8, _ second: UInt8 = 0) -> Data { Data([first, second]) }
private func randomKey() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }
private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

@Test func splitTableSubscriptReadsWritesAndRemoves() {
    var t = SplitDictionary<Data, Int>()
    t[key(1)] = 10; t[key(1, 1)] = 11; t[key(200)] = 20          // two keys share a first byte
    #expect(t[key(1)] == 10); #expect(t[key(1, 1)] == 11); #expect(t[key(200)] == 20)
    #expect(t[key(2)] == nil)
    t[key(1)] = nil
    #expect(t[key(1)] == nil); #expect(t[key(1, 1)] == 11)
}

@Test func splitTableCountAndIsEmptySpanEveryPiece() {
    var t = SplitDictionary<Data, Int>()
    #expect(t.isEmpty); #expect(t.count == 0)
    t[key(0)] = 1; t[key(7)] = 2; t[key(255)] = 3
    #expect(!t.isEmpty); #expect(t.count == 3)
    t[key(0)] = nil; t[key(7)] = nil; t[key(255)] = nil          // the last row of each piece goes
    #expect(t.isEmpty); #expect(t.count == 0)
}

@Test func splitTableInPlaceChangeThroughOptionalChaining() {
    var t: SplitDictionary<Data, [Int]> = [key(3): [1]]
    t[key(3)]?.append(2)
    t[key(4)]?.append(9)                                         // missing key: nothing is created
    #expect(t[key(3)] == [1, 2]); #expect(t[key(4)] == nil); #expect(t.count == 1)
}

@Test func splitTableIterationKeysAndValuesCoverEveryRowOnce() {
    let flat: [Data: Int] = [key(0): 1, key(0, 1): 2, key(9): 3, key(255): 4]
    let t = SplitDictionary(flat)
    #expect(Dictionary(uniqueKeysWithValues: t.map { ($0.key, $0.value) }) == flat)
    #expect(t.keys.count == 4); #expect(Set(t.keys) == Set(flat.keys))
    #expect(t.values.sorted() == [1, 2, 3, 4])
    #expect(t.flatDictionary == flat)
    #expect(Set(t.filter { _, value in value > 2 }.map(\.key)) == [key(9), key(255)])
}

@Test func splitTableEqualityIgnoresHistory() {
    var a = SplitDictionary<Data, Int>(); a[key(1)] = 1; a[key(2)] = 2
    var b = SplitDictionary<Data, Int>(); b[key(2)] = 2; b[key(1)] = 1; b[key(3)] = 3; b[key(3)] = nil
    #expect(a == b)
    var c = a; c[key(2)] = 99
    #expect(a != c)
    #expect(a == [key(1): 1, key(2): 2])
}

@Test func splitTableOddKeysBehaveLikeAnyOtherKey() {
    var t = SplitDictionary<Data, Int>()
    t[Data()] = 1                                                // empty key
    t[Data([5, 6])] = 2
    let slice = Data([9, 5, 6]).dropFirst()                      // equal bytes, startIndex 1
    #expect(t[Data()] == 1); #expect(t[slice] == 2)
    t[slice] = 3
    #expect(t[Data([5, 6])] == 3); #expect(t.count == 2)
    var s = SplitSet<String>(); s.insert(""); s.insert("not hex")
    #expect(s.contains("")); #expect(s.contains("not hex")); #expect(s.count == 2)
}

@Test func splitTableSetSurface() {
    var s: SplitSet<Data> = [key(1), key(1, 1)]
    #expect(SplitSet<Data>().isEmpty); #expect(!s.isEmpty)
    #expect(s.insert(key(2)).inserted); #expect(!s.insert(key(2)).inserted)
    #expect(s.contains(key(1))); #expect(!s.contains(key(3))); #expect(s.count == 3)
    #expect(s.remove(key(1)) == key(1)); #expect(s.remove(key(1)) == nil); #expect(!s.contains(key(1)))
    #expect(Set(s) == [key(1, 1), key(2)]); #expect(s.flatSet == [key(1, 1), key(2)])
    #expect(s == SplitSet([key(2), key(1, 1)])); #expect(s != [key(2), key(4)])
}

@Test func splitTableDumpsAsOneFlatCollection() {
    var split = "", flat = ""
    customDump(SplitDictionary([key(1): 1, key(2): 2]), to: &split)
    customDump([key(1): 1, key(2): 2], to: &flat)
    #expect(split == flat)
    split = ""; flat = ""
    customDump(SplitSet([key(1), key(2)]), to: &split)
    customDump(Set([key(1), key(2)]), to: &flat)
    #expect(split == flat)
}

/// What `@ObservableState` does on every keyed write: the old value is alive while the new one
/// is written, so copy-on-write copies. A flat table copies everything; a split one, one piece.
@Test func splitTableKeepOldWriteIntoADictionaryCopiesOnePiece() {
    let rows = 40_000, writes = 200
    var flat: [Data: Int] = [:]
    for i in 0..<rows { flat[randomKey()] = i }
    var split = SplitDictionary(flat)
    let keys = (0..<writes).map { _ in randomKey() }
    let clock = ContinuousClock()
    let flatTook = clock.measure { for k in keys { let old = flat; flat[k] = 1; withExtendedLifetime(old) {} } }
    let splitTook = clock.measure { for k in keys { let old = split; split[k] = 1; withExtendedLifetime(old) {} } }
    #expect(split.count == rows + writes)
    #expect(splitTook * 10 < flatTook, "split \(splitTook), flat \(flatTook)")
}

@Test func splitTableKeepOldInsertIntoASetOfStringsCopiesOnePiece() {
    let rows = 40_000, writes = 200
    var flat = Set((0..<rows).map { _ in hex(randomKey()) })
    var split = SplitSet(flat)
    let members = (0..<writes).map { _ in hex(randomKey()) }
    let clock = ContinuousClock()
    let flatTook = clock.measure { for m in members { let old = flat; flat.insert(m); withExtendedLifetime(old) {} } }
    let splitTook = clock.measure { for m in members { let old = split; split.insert(m); withExtendedLifetime(old) {} } }
    #expect(split.count == rows + writes)
    #expect(splitTook * 10 < flatTook, "split \(splitTook), flat \(flatTook)")
}
```

- [ ] **Step 2: Run to verify they fail**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --filter splitTable`
Expected: build failure, `cannot find 'SplitDictionary' in scope`.

- [ ] **Step 3: Implement the two files** to the Interfaces block. `Sequence` conformance iterates `shards.joined()`.

- [ ] **Step 4: Run to verify they pass**

Run: the Step 2 command. Expected: 10 tests pass. Note both measured ratios in `NOTES/task2.md`. The spike measured about 300x in release at 40 000 rows; under 30x here means stop and look before going on.

- [ ] **Step 5: Mutation batch.** First copy the two new source files to `NOTES/task2-orig/` (they are not committed yet, so git cannot restore them). Then apply all six at once, run the Step 2 command once, expect all 10 tests to fail.

| Mutation | Tests it must break |
|---|---|
| Both `splitTableByte` implementations return `0` | the two `KeepOld` tests |
| `SplitDictionary` subscript getter returns `nil` | `Subscript…`, `InPlace…`, `OddKeys…` |
| `SplitDictionary.count` returns `shards.count` | `CountAndIsEmpty…` |
| `SplitDictionary`'s iterator, `keys`, `values` and `flatDictionary` skip piece 0 (`shards.dropFirst()`) | `Iteration…`, `Dumps…` |
| `SplitDictionary ==` compares `count` only | `Equality…` |
| `SplitSet.contains` returns `false` | `SetSurface` |

- [ ] **Step 6: Revert** by copying the two files back from `NOTES/task2-orig/`, run again, expect 10 passes, and confirm with `diff` that each source file matches its saved copy.

- [ ] **Step 7: Commit** the three files on `LIB` ("feat: split tables, value types of 256 pieces"), with the measured ratios in the message.

---

### Task 3: The seven library tables

**Files:**
- Test (create): `LIB/Tests/ReTiCANodeTests/AnnounceScaleTests.swift`
- Modify: `LIB/Sources/ReTiCATransport/Transport.swift:46,54,90,117`
- Modify: `LIB/Sources/ReTiCANode/TransportEndpoint.swift:60,65`
- Modify: `LIB/Sources/ReTiCANode/LXMFNode.swift:223,2876`
- Modify: `LIB/Sources/ReTiCANode/LXMFRouter.swift:53,58`
- Modify, compile fixes only where the compiler refuses: `LIB/Tests/ReTiCANodeTests/MessagingWorld.swift:887,1094,1096,1124,1148`, `PeerRatchetTests.swift:325`, and any other site the build names

**Interfaces:**
- Consumes: Task 2's types.
- Produces, the declarations the app compiles against:

```swift
// Transport.State
public var learned: SplitDictionary<Data, LearnedDestination> = [:]
public var knownDestinations: SplitDictionary<Data, KnownDestination> = [:]
public var announceBlobs: SplitDictionary<Data, RingSet> = [:]
public var announceCache: SplitDictionary<Data, CachedAnnounce> = [:]
// TransportEndpoint.State passthroughs
public var learned: SplitDictionary<Data, LearnedDestination> { transport.learned }
public var knownDestinations: SplitDictionary<Data, KnownDestination> { transport.knownDestinations }
// LXMFNode.State
public var learnedPeers: SplitDictionary<Data, LXMFNode.LearnedPeer> = [:]
private static func restoreSenderIdentity(into knownIdentities: inout SplitDictionary<Data, Identity>, …)
// LXMFRouter.State
public var knownIdentities: SplitDictionary<Data, Identity> = [:]
public var knownPaths: SplitSet<Data> = []
```

- [ ] **Step 1: Write the scale test** in `AnnounceScaleTests.swift`, in the style of `RehydrationScaleTests.swift` (same imports, `injectedNow`, `interface`, `timed`, and the same `withDependencies` block). It must compile against flat tables too, so it fills each table through a local whose type is inferred.

```swift
private let rows = 40_000
private let announces = 200

/// One `lxmf.delivery` announce from a fresh identity, packed. Private copy of the
/// `makeAnnouncePacket` helper in `TransportTests.swift:89`, with appName "lxmf", aspects
/// ["delivery"], hops 2, emitted 1_700_000_000, appData `Data("Peer".utf8)`.
private func deliveryAnnounce() -> Data

/// A node whose seven tables each hold `rows` rows under random 16-byte keys, built before the
/// store exists: one shared `Identity()`, rows from the builders `RehydrationScaleTests` uses,
/// `RingSet(capacity: Transport.announceBlobRingSize)`, `Transport.State.CachedAnnounce(payload:
/// Data([1]), contextFlag: false)`. Each table: `var t = node.<path>; fill t; node.<path> = t`.
@MainActor private func makeStore(rows: Int) -> TestStore<LXMFNode.State, LXMFNode.Action>

@MainActor @Test func announceScaleAReduceAt40000RowsStaysFlat() async {
    let small = makeStore(rows: 0)
    let large = makeStore(rows: rows)
    let first = (0..<announces).map { _ in deliveryAnnounce() }      // built outside the timing
    let second = (0..<announces).map { _ in deliveryAnnounce() }
    let baseline = await timed {
        for raw in first { await small.send(.endpoint(.transport(.received(interface, raw)))) }
    }
    let took = await timed {
        for raw in second { await large.send(.endpoint(.transport(.received(interface, raw)))) }
    }
    await large.skipReceivedActions(strict: false)
    // Every announce took the whole path: transport, node and router all wrote.
    #expect(large.state.endpoint.transport.learned.count == rows + announces)
    #expect(large.state.endpoint.transport.knownDestinations.count == rows + announces)
    #expect(large.state.learnedPeers.count == rows + announces)
    #expect(large.state.router.knownIdentities.count == rows + announces)
    #expect(large.state.router.knownPaths.count == rows + announces)
    #expect(took < baseline * 5, "\(announces) announces: \(took) at \(rows) rows, \(baseline) at none")
}
```

- [ ] **Step 2: Run on the flat tables and see the timing fail**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --filter announceScale`
Expected: the five count expectations pass and the last one fails. Write `took`, `baseline` and their ratio into `NOTES/task3.md`.

The bound of 5 rests on estimates (flat tables about 15 to 30 ms per announce at 40 000 rows in a debug build, a reduce without them about 1 ms). If a count fails, the test is not driving the full path: fix the test. If the flat ratio is under 10, the test cannot tell the two apart safely: stop and report, do not lower the bound.

- [ ] **Step 3: Change the declarations** to the Interfaces block.

- [ ] **Step 4: Build and fix what the compiler names.** Run `swift build --package-path LIB --scratch-path LIBBUILD --build-tests`. Apply the Global Constraints rules for each error. Sites expected to compile untouched: every keyed read and write, `.filter { }.map(\.key)` in the sweep (`Transport.swift:2076–2106`), `.values.first(where:)` (`:457,460`), the local-copy restores (`:1360–1432`, `LXMFNode.swift:1860–1881`), and literal assignments such as `$0.learnedPeers = [:]`.

- [ ] **Step 5: Run the scale test**

Run: the Step 2 command. Expected: PASS. Add the new ratio to `NOTES/task3.md`.

- [ ] **Step 6: Run the full library suite**

Run: `swift test --package-path LIB --scratch-path LIBBUILD --no-parallel`
Expected: the Task 1 baseline set passes, plus Task 2's tests and the scale test. `RehydrationScaleTests` must stay inside its existing bounds.

- [ ] **Step 7: Mutation.** In `SplitDictionary.swift` make `Data.splitTableByte` return `0`. Run the Step 2 command: `announceScaleAReduceAt40000RowsStaysFlat` must fail on the timing line. Revert, run again, expect a pass, confirm `git -C LIB diff --stat` shows only this task's work.

- [ ] **Step 8: Commit** on `LIB` ("feat: routing tables on state become split tables"), with the before and after ratios and the list of test files touched for compile fixes in the message.

---

### Task 4: The app

**Files (all under `APP/ReTiCAMsgrCore/`):**
- Modify: `Sources/ReTiCAMsgrCore/AppFeature.swift:266,1653,1881,2007,3221,3948,4068,4455,5026,5093`
- Modify, compile fixes: `Tests/ReTiCAMsgrCoreTests/LaunchScaleTests.swift:88`, `DiagnosticsSnapshotTests.swift:1397–1398`, `AppFeatureTests.swift:5041`, and any other site the build names (Global Constraints rules apply)
- Test (create): `Tests/ReTiCAMsgrCoreTests/AnnounceScaleTests.swift`

**Interfaces:**
- Consumes: Task 3's declarations; `SplitSet`, `SplitDictionary`, `flatSet`. `AppFeature.swift` already imports `ReTiCATransport`. No `Package.swift` change.
- Produces:

```swift
public var reachablePeers: SplitSet<String> = []                                   // :266
private func seedReachablePeers(_ state: inout AppFeature.State,
                                from destinations: some Sequence<(key: Data, value: LearnedDestination)>)  // :4455
// writeLearnedDestinations (:5026) takes SplitDictionary<Data, LearnedDestination>
// writeKnownDestinations (:5093) takes SplitDictionary<Data, KnownDestination>
```

The app does not build between Task 3 and Step 1 here. That is expected.

- [ ] **Step 1: Make the app compile against the new library types**, leaving `reachablePeers` a `Set<String>` for now. Change `seedReachablePeers` and the two `write…Destinations` parameters as above (their bodies only iterate, so they stay as written), and wrap the three test sites with `SplitDictionary(…)`.

Run: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD`
Expected: the Task 1 app baseline set passes.

- [ ] **Step 2: Write the app scale test** in `AnnounceScaleTests.swift`, in the style of `LaunchScaleTests.swift` (same imports, `makeStore(_:identity:configure:)`, `randomHash`, `timed`).

```swift
/// The app's own per-announce write: every learned path inserts into the Send gate.
@MainActor @Test func announceScaleAPathLearnedWithALargeSendGateStaysFlat() async throws {
    let entries = 40_000, sends = 300
    let small = makeStore(try AppDatabase.makeInMemory(), identity: Identity())
    let large = makeStore(try AppDatabase.makeInMemory(), identity: Identity()) { s in
        var gate = s.reachablePeers                                   // compiles flat or split
        for _ in 0..<entries { gate.insert(randomHash().hexString) }
        s.reachablePeers = gate
    }
    let first = (0..<sends).map { _ in randomHash() }
    let second = (0..<sends).map { _ in randomHash() }
    let baseline = await timed {
        for h in first { await small.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: h, hops: 2)))))) }
    }
    let took = await timed {
        for h in second { await large.send(.node(.client(.endpoint(.delegate(.pathLearned(destinationHash: h, hops: 2)))))) }
    }
    #expect(large.state.reachablePeers.count == entries + sends)
    #expect(took < baseline * 3, "\(sends) paths: \(took) at \(entries) entries, \(baseline) at none")
}
```

- [ ] **Step 3: Run on the flat set and see the timing fail**

Run: `swift test --package-path APP/ReTiCAMsgrCore --scratch-path APPBUILD --filter announceScale`
Expected: the count passes, the timing fails. Record the ratio in `NOTES/task4.md`.

The bound of 3 is an estimate and less certain than the library's: this arm also starts database effects, which raise the baseline. If the flat ratio is under 6, stop and report with the numbers. Do not lower the bound, and do not go on to Step 4 with a test that cannot fail.

- [ ] **Step 4: Convert `reachablePeers`** (`:266`) and fix its whole-value sites:

| Line | Change |
|---|---|
| 1653, 2007, 3221 | `groupDispatchEffect(state, members: state.reachablePeers.flatSet…)`. None runs per announce. |
| 1881, 3948, 4068 | `x.intersection(state.reachablePeers)` becomes `x.filter { state.reachablePeers.contains($0) }`, the form already at `:2246`. The generic `intersection` would compile but builds a full set per call. |
| `AppFeatureTests.swift:5041` | `s.reachablePeers = SplitSet(reachable)` |

`groupDispatchEffect`, `groupHandOver` and `dispatchWaitingGroupCopies` keep their `Set<String>` parameters. `seedReachablePeers`' local-copy body, the views (`ChatView.swift:79`, `GroupViews.swift:24–27,223`), `DiagnosticsSnapshot.swift`, `SlowReduceTrace.swift:52–54`, `SendTrace.swift` and `SenderDirectory*.swift` are expected to compile untouched.

- [ ] **Step 5: Run the scale test, then the full app core suite**

Run: the Step 3 command, then the Step 1 command. Expected: the scale test passes (record the ratio); the baseline set passes; `LaunchScaleTests` stays inside its 3 s bound.

- [ ] **Step 6: Mutation.** In `LIB/Sources/ReTiCATransport/SplitDictionary.swift` make `String.splitTableByte` return `0`. Run the Step 3 command: the app scale test must fail on the timing line. Revert, run again, expect a pass, and confirm `git -C LIB status --short` is empty.

- [ ] **Step 7: Build the app for both platforms**, one after the other, with the two `xcodebuild` commands under "Paths and names". Expected: `** BUILD SUCCEEDED **` twice.

- [ ] **Step 8: Check the hidden path stayed hidden, then commit.**

Run: `git -C APP diff --cached --stat` after staging. Expected: no `Package.swift`.
Commit on `APP` ("feat: the Send gate and the library's routing tables as split tables"), with the before and after ratios in the message.

Run: `git -C APP grep -n "ReTiCA-worktrees" HEAD -- ReTiCAMsgrCore/Package.swift`
Expected: no output (exit 1).

---

### Task 5: Measure on the phone, then clean up

This task needs the user's iPhone 13 mini (device `00008110-001600310E79801E`, bundle `co.lithobyte.ReTiCaMsgr`) connected and unlocked, and their go-ahead to install the build. `CoreDeviceError 4016` means the phone is locked: ask the user to unlock it.

**Files:**
- Create: `NOTES/slow-reduce.py`, `NOTES/send-trace-after.log`, `NOTES/measurement.md`

**Interfaces:**
- Consumes: both branches as Task 4 left them.
- Produces: the stage 1 verdict in `NOTES/measurement.md`, which decides whether a stage 2 plan is written.

- [ ] **Step 1: Build release for the device**

Run: `xcodebuild -project APP/ReTiCAMsgr.xcodeproj -scheme ReTiCAMsgr -configuration Release -destination generic/platform=iOS -derivedDataPath DD -allowProvisioningUpdates build`
Expected: `** BUILD SUCCEEDED **`.

- [ ] **Step 2: Install and launch**, noting the wall-clock time of the launch.

```
xcrun devicectl device install app --device 00008110-001600310E79801E <the .app under DD/Build/Products/Release-iphoneos>
xcrun devicectl device process launch --device 00008110-001600310E79801E --terminate-existing co.lithobyte.ReTiCaMsgr
```

- [ ] **Step 3: Let it run** in the foreground, connected to the hub, for at least 10 minutes. Ask the user to read the learned-destination count from the Diagnostics page at the start and at the end. The run counts only if the count is at least 10 000 and rose during it.

- [ ] **Step 4: Pull the trace**

Run: `xcrun devicectl device copy from --device 00008110-001600310E79801E --domain-type appDataContainer --domain-identifier co.lithobyte.ReTiCaMsgr --source Documents/send-trace.log --destination NOTES/send-trace-after.log`

- [ ] **Step 5: Summarise it.** Write `NOTES/slow-reduce.py` (run with `python3 -I`): it takes the log path and the launch time, keeps lines matching `^(\S+) slowReduce ms=([\d.]+) action=(\S+) (.*)$` at or after that time, and prints count, average and maximum per action. `SlowReduceTrace` logs only reduces at or above 8 ms.

- [ ] **Step 6: Apply the gate and write `NOTES/measurement.md`.**

Pass: no line whose action name contains `received`, `pathLearned`, `learnedPath` or `learnedIdentity`. Before this work the same phone logged 16 ms average and 35 ms worst per announce (2026-11-23, release).

Slow lines for the launch restores, the 60 s sweep and the 30 s flush are expected to remain. They belong to stages 2 and 3; list them with their numbers, they do not fail this gate.

Fail: verbatim from the spec, "If the phone trace does not confirm that, stop and re-examine before going on." Report the offending actions and numbers to the user. Do not start stage 2.

- [ ] **Step 7: Reclaim build space.** Confirm nothing is building (`pgrep -fl xcodebuild` and `pgrep -fl swift-build` print nothing), measure `LIBBUILD`, `APPBUILD` and `DD` with `du -sh`, delete the three folders, and state the total freed in the report. Keep `NOTES`.

- [ ] **Step 8: Report to the user:** the per-action table, the verdict, the two branch tips, the space freed, and these standing facts. Neither branch is pushed or merged. At merge time the library branch must reach library `main` before the app branch can build against `main`. `LINK` and the hidden `Package.swift` edit stay until the app worktree is removed, and are removed with it.
