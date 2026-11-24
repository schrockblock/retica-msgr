# Human-scale state for the routing tables — design

Date: 2026-11-24. Status: approved by the user on 2026-11-24. Stage 1 is planned in
`docs/superpowers/plans/2026-11-24-split-tables.md`. Nothing is built.

Covers two repositories: the app (`apps/ReTiCAMsgr`, worktree `apps/ReTiCAMsgr-launch-lag`) and
the library (`pods/ReTiCA`, worktree `pods/ReTiCA-worktrees/launch-lag`). Paths below are
relative to those. `T` = `Sources/ReTiCATransport/Transport.swift`, `LN` =
`Sources/ReTiCANode/LXMFNode.swift`, `LR` = `Sources/ReTiCANode/LXMFRouter.swift`, `AF` =
`ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift`. Line numbers are as of library main
8a40a4c and app branch `fix/launch-ui-freeze` 5eb205c.

## Intent

The app keeps one row in TCA state for every destination it has ever heard announce on the
network. On the public network that is tens of thousands of rows (phone: 12 266 learned,
13 176 known; Mac: 33 502 learned, 39 782 known, 20 568 learned peers). A person has a few
dozen conversations.

Because of how `@ObservableState` keeps the previous value alive during a write, every keyed
write into one of those tables copies the whole table. One announce does seven such writes.
Measured in release on an iPhone 13 mini: 16 ms average and 35 ms worst per announce, about
160 ms of main thread per second during a connect burst. The same tables are restored in full
at launch (590 ms for the known table alone on the phone), swept in full every 60 s (up to
98 ms), and rewritten in full to SQLite 30 s after the last announce, on a serial database
queue that every other read waits behind.

The user's direction, in their words: there is "a human scale number of conversations; I'd like
to prioritize those transactions, shrink the state to match, and populate it with smaller reads
that come before the larger announce based database upserts. That way we can load the new value
off the main thread, answer ui state reads in the meantime, and then update the ui state value
with the latest once it's ready."

## Decided by the user

- State stays a value type. No reference types (boxing) in state, because they are harder to
  reason about and because of what they do to tests. Do not reopen this.
- State shrinks to what a person's conversations need. The database is the home of everything
  else heard on the network.
- Small conversation-scale reads come first. Announce-driven database writes come after them
  and must not hold them up.
- New values load off the main thread. The UI answers from what state holds now, and state is
  updated when the fresh value is ready.
- Devices that relay or serve other nodes are the Mac app and phones chained as mesh relays.
  Those are plugged in or otherwise powered, and "some startup delay in that situation" is
  acceptable.

## Goals

1. In normal use on a phone, no main-thread work whose cost grows with the size of the network.
   Concretely: no announce reduce at or above 8 ms in release on the iPhone 13 mini, as reported
   by `SlowReduceTrace`, whatever the size of the database.
2. Launch shows conversations and can send to an existing contact without restoring any
   network-sized table.
3. No full-table rewrite of the database, ever. Announce writes are row upserts in small
   batches, and a user-driven read never waits behind them.
4. A device that relays or serves other nodes keeps working with full tables, without the
   per-announce whole-table copy.
5. Protocol behaviour toward destinations the node is itself talking to is unchanged.

## Non-goals

- Serving relay lookups (forwarding, path-request answers) from the database. A relaying device
  keeps full tables in state.
- The dedup tables (`seenHashRows`, `downloadedTransientIdRows`). They are capped at 10 000 and
  are not announce-driven.
- A redesign of the propagation store, beyond not loading it when it is not in use.
- Letting any other process open the database file.
- Aggressively shrinking the working set during a session.

## Anti-goals

- A send to an existing contact that fails, goes out without the peer's ratchet or stamp cost,
  or waits on a network path request, only because that contact's rows had not been loaded yet.
- A message from a contact shown as unverified after launch because the contact's identity was
  not loaded.
- Any main-thread reduce in normal mode that touches a table sized by the network.
- A reference type holding table data inside state.
- Existing library tests rewritten in bulk. The library's default behaviour stays as it is.

## Findings the design rests on

- **Who reads the tables.** Every protocol read falls into one of four kinds: (A) the
  destination of the announce being processed, (B) a destination this node is itself sending to,
  linking to, requesting a path for or receiving from, (C) an arbitrary destination handled for
  other nodes, (D) whole-table restore, sweep or count. Kind C happens only when a transport
  identity is set (T:1855–1880, 1902, 1992, 2160). So a node that does not relay needs, in state,
  only the destinations it is itself talking to.
- **Every announce writes regardless.** `knownDestinations` is written for every valid announce
  (T:1629), `announceBlobs` for every non-replay (T:1721), `learned` and `announceCache` when the
  announce wins the path (T:1749–1750). `announceCache` is written on every node and read only
  when relaying.
- **The LXMF layer copies them again.** `LN:1901` sends `.learnedIdentity` for every
  path-winning announce of any kind, so `router.knownIdentities` and `router.knownPaths` grow
  with the network and are never swept. `learnedPeers` is filtered to delivery announces.
- **The app reacts to every announce.** The `.pathLearned` arm (AF:2393–2448) inserts into
  `reachablePeers` (a whole-set copy, and the set is never pruned), runs a group-dispatch write
  transaction, runs an unverified-sender query that is not filtered by sender, upserts a
  `LearnedPeerRow`, and restarts the 30 s debounce.
- **The views need per-peer answers.** Conversation rows, chat headers and rosters read
  `learnedPeers[h]` and `reachablePeers.contains(h)` for specific peers. Only three places read
  whole tables: the announce list (`AnnounceList.swift`, a full filter and sort in the view
  body), the group member picker (`GroupViews.swift:24`), and the diagnostics snapshot.
- **A missing sender identity already has a route.** `LR:1356` delivers a message from an
  unknown sender as unvalidated; the app stores it as unverified and rechecks it later.
- **Announce replay state is not persisted today.** `announceBlobs` lives only in memory. The
  recency rule `shouldReplace` (T:2964: newer emission time wins, then fewer hops) works from the
  stored row alone.
- **The database has one user.** `reticamsgr.sqlite` is in the app's own container and only the
  app process opens it. It is a serial `DatabaseQueue` (`Database.swift:390`). Tests use an
  in-memory queue.
- **Two switches make a device serve others.** `relayEnabled` sets the transport identity
  (AF:2897–2924). `nodeModeEnabled` makes the device a propagation node (AF:2893), which peers
  with other propagation nodes it hears announce. The propagation store (29 930 rows, 33 MB on
  the Mac) is read at every launch whether or not node mode is on (AF:1168–1183).
- **A value-type table split into small pieces avoids the copy.** A throwaway benchmark on the
  Mac (release, synthetic rows, previous value kept alive across each write as the macro does):

  | Rows | One dictionary | 256 dictionaries keyed by first hash byte |
  |---|---|---|
  | 13 000 | 0.504 ms per write | 0.0055 ms per write |
  | 40 000 | 3.938 ms per write | 0.0132 ms per write |

  The write copies the outer array of 256 references and one small piece. It is still a plain
  value: equatable, copyable, no shared storage.

## Approaches

1. **Working set in state, everything else in the database (picked; the user's direction).**
2. **Box the tables in class storage.** Rejected by the user.
3. **Split tables alone.** Removes the per-write copy with a small change and no behaviour
   change. It does not remove the launch restore, the 60 s sweep, the 30 s rewrite, the memory,
   or the app's per-announce database work. It is used here as stage 1, because a relaying
   device needs full tables in state anyway.
4. **Serve everything, including relay lookups, from the database.** Rejected for now: every
   forwarded packet would need an asynchronous lookup. Listed as a non-goal.

## Design

### Two modes

- **Normal mode.** State holds a *working set* of destinations. Announces for any other
  destination never enter state.
- **Full-table mode.** State holds every destination, as today. The app selects it when
  `relayEnabled` or `nodeModeEnabled` is on. (Treating node mode this way is our call: a
  propagation node peers with nodes it hears announce.)

The library's default is full-table mode, so a host that sets nothing behaves as today and the
library's existing tests keep their meaning. The app opts into normal mode.

### The working set

A set of destination hashes held in library state. It has two sources.

- **The app** adds every peer the user can see or is waiting on: 1:1 conversation peers, group
  members and creators, members with waiting or failed group copies, contact links, senders of
  messages still unverified, peers with tickets, plus the service addresses (the effective
  propagation node, static peers, the push hub). It adds them at launch, and again whenever one
  appears: opening or starting a conversation, scanning a contact, a roster change, a message
  arriving from a new sender, a settings change. `SenderDirectoryBuilder.senderDirectoryCandidates`
  is the precedent for computing such a set.
- **The library** adds any destination it sends to, opens a link to, or requests a path for, so
  that the answer to its own path request is always accepted.

The set only grows during a session, apart from the app removing a peer when its conversation
is deleted. It is rebuilt at launch. Size is the user's contact graph.

### What an announce does

In normal mode, in the transport reducer: the existing own-destination check (T:1540) runs
first, then a working-set check on the destination hash from the packet header. The working-set
check comes before `announceVerdicts.resolve` (T:1560), so no signature is checked on the main
thread for a destination outside the set.

- **In the working set:** exactly today's path from T:1560 on, all of it, including the verdict
  cache, the arrival count, ingress limiting, the replay ring, `.pathLearned`, `.pathConfirmed`
  and `.announceReceived`.
- **Not in the working set:** state does not change at all. No verdict is cached and the
  per-interface arrival count is not touched, so the ingress limiter keeps seeing only
  signature-valid announces, now those of working-set destinations. (Our call.) The reducer
  hands the raw packet and its receive context to the destination store in an effect and is
  done. No delegate is emitted, so neither the LXMF layer nor the app runs anything for it.

The transport has no blocked-peer check today and gains none. A blocked peer's announces are
stored like any other (LN:228 keeps them in the tables on purpose) and the list query hides
them.

In normal mode `announceCache` is not kept, since only a relay reads it and it is not persisted.

In full-table mode every announce takes today's path.

### The destination store

A new library dependency, in the style of `LXMFStampGenerator` (a `Sendable` struct of
`@Sendable async` closures, `DependencyKey`, a `DependencyValues` accessor). It is the only
writer of the destination tables in the database. It does four things:

- **Ingest** an announce for a destination outside the working set. Off the main thread it
  checks the signature and any required announce stamp, applies the recency rule against the
  stored row, and upserts: the known-destination row (identity, app data, last heard, ratchet
  and when it was received, link cost, stamp value), the learned-destination row when the
  announce wins, and for a delivery announce the learned-peer row (name, stamp cost,
  compression). Ingress limiting and the replay ring do not apply to these announces; nothing is
  rebroadcast and nothing in state changes. The store's batching is the throttle.
- **Save** the rows of a destination that changed in state. The transport reducer emits this
  after an announce changes a working-set destination (or any destination, in full-table mode),
  including a ratchet or last-heard change that does not win the path. This replaces the app's
  30 s snapshot and its `.backgrounded` snapshot.
- **Load** the rows for a set of hashes, or in full-table mode all rows in chunks.
- **Expire** rows past the existing cut-offs (7 days learned, 8.75 days known and pathless, the
  stamp-cost expiry for learned peers) with delete statements. This replaces the launch-time
  deletes.

The validation and recency logic is library code written as pure functions over values (packet
and stored row in, rows to write out), so it is tested without a database and shared by every
store. The library ships an in-memory store built on those functions; it is the default and the
test value. The app supplies the GRDB one.

The app's store buffers ingests and saves and writes them in short transactions. The buffer is
bounded; when it is full it drops the newest announce, which the network will repeat.

### Loading a destination

When a hash joins the working set in normal mode, the library loads its rows from the store and
puts them into state with the existing restore actions, given small payloads
(`rehydrateKnownDestinations`, `rehydrateLearnedDestinations`, `rehydrateLearnedPeers`). The
LXMF layer already turns those into router paths and sender identities (LN:1847–1881).

Three rules follow from the goals and anti-goals:

- **Decide after the load.** In normal mode a send, link or path request for a destination that
  is not yet in the working set adds it and waits for the load to return before deciding that
  the destination is unknown. Only then does today's logic run (wait for a stamp cost, request a
  path, and so on). Order among sends to the same destination is preserved.
- **Validate after the load.** The same holds for receiving. Today every destination heard on
  the network is in `router.knownIdentities`, so a stranger's first message is validated on
  arrival (LR:1356). Validation happens once, and the app discards validated-only content from
  an unvalidated message for good: reactions, group invites and rosters, the carried name and
  photo, the disappearing timer (AF:2496–2553), and the library drops the stamp ticket
  (LN:1985). The later recheck deliberately does not restore them (`UnverifiedRecheck.swift:16`,
  the 2026-10-28 rule, which stays). So in normal mode, when a message arrives from a sender
  whose identity is not in state, the router adds the sender to the working set, loads its rows,
  and only then validates and delivers the message, before the message is recorded as seen. If
  the store has no row for the sender, the message is delivered unvalidated exactly as today.
  Messages from one sender keep their order, the number held is bounded, and a duplicate that
  arrives while the first copy is held is still caught. (Our call; the alternative is to accept
  that a first message from a non-contact loses that content, which would be a regression.)
- **A load releases waiting work like an announce does.** Rows arriving from a load hand over
  parked sends, and the library tells the app which destinations were loaded. The app treats
  that like `.pathLearned` for those peers: it rechecks unverified messages and dispatches
  waiting group copies.

The UI shows what state has while a load is in flight (a hex address without a heard name, "no
path yet") and updates when the rows land. Loads are single-digit-millisecond keyed reads.

### Split tables (full-table mode, and the working set too)

The eight network-sized collections become a value type that holds 256 small collections keyed
by the first byte of the hash: `learned`, `knownDestinations`, `announceCache`, `announceBlobs`
(transport), `learnedPeers` (node), `knownIdentities`, `knownPaths` (router), `reachablePeers`
(app). The type offers the dictionary or set surface the code and tests already use (subscript,
count, iteration, keys and values, literal and from-dictionary initialisers, equality) and dumps
in test failures as one flat collection, so call sites and tests change little or not at all.

### The database

- The on-disk database becomes a GRDB pool in write-ahead mode. Reads run concurrently with a
  write and never queue behind one. Tests keep the in-memory queue; code keeps taking
  `any DatabaseWriter`.
- Store writes are batches short enough that a user-driven write waits for one batch at most.
  The batch size is set by measurement on the phone.
- Row writes become real upserts in place of delete-then-insert.
- New indexes as the list queries need them, added by a new migration. No table is dropped and
  no data is migrated; the three row tables keep their shape.

### Launch

Normal mode, in order:

1. Open the database. Blocked peers, own ratchets and the tunnel identity as today.
2. Load conversations, groups, contact links and profiles, as today.
3. Compute the working set, load its rows by key, and put them in state.
4. Start the node.

There is no whole-table restore. Step 3 completes before step 4 so that contacts' ratchets and
identities are in place before the first packet is handled, as the known-destination restore is
ordered today.

Full-table mode does the same four steps first, so conversations work at once. Then it loads the
full tables from the store in chunks off the main thread, merging each chunk with the existing
restore actions, and only then turns relay and node mode on (the existing
`awaitingPeeringRehydrate` gate is the pattern). No single reduce during that load may reach
8 ms on the phone or the Mac; work such as rebuilding identities from public keys moves to the
store side or the chunks are sized to fit. This is the accepted startup delay.

The propagation store and propagation-node peer rows are read only when node mode is on, at
launch or when it is switched on. (Our call.)

Switching modes at run time: turning relay or node mode on switches to full-table mode, loads
the full tables as at launch, then enables the mode. Turning both off drops every destination
outside the working set from state in one pass; the rows are already in the database.

### The app

- The `.pathLearned` arm does conversation work (reachability, group dispatch, unverified
  recheck) only for peers in the app's own set of peers of interest. It no longer writes rows or
  arms a debounce; the store owns persistence. `writeLearnedDestinations`,
  `writeKnownDestinations`, `_flushLearnedDestinations` and the `.backgrounded` table snapshot
  go away. `.backgrounded` asks the store to flush its buffer.
- `reachablePeers` holds peers of interest only. `seedReachablePeers` and the group dispatch at
  connect work from that set, which also ends the 33 000-value SQL `IN` list.
- The unverified-sender query is filtered by the sender in question. `recheckUnverified`
  (AF:3559) takes the sender's identity from the known-destination row as well as the learned
  one, so a sender whose path has expired but whose identity is still stored is rechecked.
- **Announces sheet (`AnnounceListView`) and group member picker.** What the user sees does not
  change: the same rows, newest first, blocked peers left out, 200 shown, the same "more not
  shown" and "more match" lines, the same empty states, and the order frozen when the sheet
  opens with peers heard later added at the bottom.
  - The rows come from a query over the stored learned-peer rows, run off the main thread, and
    state holds the resulting page as a value, the way `conversations` and `threadMessages`
    work. `AnnounceList` keeps its shape and its tests keep their meaning; its input changes
    from the in-memory table to query results.
  - The sheet stays live. Today it redraws on every accepted announce because the table in
    state changes. In normal mode that no longer happens, so while the sheet is open the app
    re-runs the query every two seconds, and at once when the search text changes. A newly
    heard peer therefore appears within about two seconds plus one store batch, and "heard
    N ago" times refresh at the same pace. The frozen order is kept across refreshes. (Our
    call on the interval.)
  - Search matches exactly what it matches today: contact name, announced name
    (`localizedCaseInsensitiveContains`), or any part of the address. To keep that matching
    rule, including for non-ASCII names, the match runs in Swift off the main thread over the
    stored rows and does not rely on SQL `LIKE`. Contact names come from `contactLinks`, which
    stays in state.
  - Picking a row starts a conversation, which adds the peer to the working set and loads its
    rows before the first send.
  - Opening the sheet no longer sorts the whole table on the main thread, and an announce no
    longer re-runs the sheet's body.
- **Diagnostics.** Counts and the first 50 rows come from queries. The screen shows both the
  number of destinations in memory and the number stored. The share text pages through the
  store.
- `SlowReduceTrace` keeps reporting table sizes; in normal mode they are the working set's.

### Stages

Each stage ships on its own and is measured on the phone with `SlowReduceTrace` in release
before the next begins.

1. **Split tables.** Library and app, no behaviour change. Expected to remove nearly all of the
   per-announce cost on every device. If the phone trace does not confirm that, stop and
   re-examine before going on.
2. **Destination store and pool.** The store dependency, per-row saves, the pool, upserts,
   expiry by delete. Everything still in full-table mode. Removes the 30 s rewrite and the
   reads queued behind it.
3. **Working set.** Normal mode in the library, loading on demand, launch without restores, the
   app's narrowed announce reactions, the list and diagnostics queries, the propagation-store
   gate.

## Constraints

- TCA 1.26 `@ObservableState`: never write per element into a collection on state inside a loop
  (copy out, change, assign once). The existing restore and sweep code follows this and must
  keep doing so.
- Migrations are append-only.
- New and changed tests follow the three-step verification in the user's global instructions
  (pass, break the production code and see them fail, restore and pass) before they are
  committed.
- **Worktrees (the user's instruction: this work happens in worktrees).** Nothing lands on
  either repository's `main` until the user says so.
  - Library: a new worktree under `pods/ReTiCA-worktrees/`, on a new branch from `main`
    8a40a4c. The existing `launch-lag` library worktree is on a branch already contained in
    main and is not reused.
  - App: a new worktree beside the others under `apps/`, on a new branch from
    `fix/launch-ui-freeze` 5eb205c. That branch is unmerged and carries the launch fix and
    `SlowReduceTrace`, which this work measures with. This document moves to the new branch
    and is committed there.
  - The app package refers to the library by relative path
    (`ReTiCAMsgrCore/Package.swift:13`, `../../../pods/ReTiCA`), which resolves to the
    library's main checkout from every app worktree. While this work is in progress the new
    app worktree must build against the new library worktree instead, by a path change that
    never reaches a commit meant for merging. How that is kept out is left to the builder.
    Other lanes build against library main and must not see this work early. (Our call.)
  - Pushing, and merging either branch, stay the user's decisions.

## Tests

- Library: the pure ingest functions (signature, stamp, recency, ratchet carry-over, row
  output); normal mode in `Transport` (an announce outside the working set changes no state and
  reaches the store; one inside behaves as today); load-then-decide for send, link and path
  request; a load releasing a parked send; a first message from a stored but unloaded sender
  arriving validated, with its group invite, name and timer applied; a message from a sender the
  store does not know arriving unvalidated as today; the split table's surface and equality; a scale test
  that an announce reduce at 40 000 rows stays flat (in the style of `RehydrationScaleTests`).
- App: launch with a large database loads only the working set (replacing the restore cases in
  `LaunchScaleTests`); an unverified message is rechecked when its sender's rows are loaded,
  including a sender with a known row and no learned row; the announce list and picker against
  a database; diagnostics counts; the store against
  an on-disk pool, including a read completing while an ingest batch is open.
- Existing library tests run unchanged in the default mode.

## Left to the builder

- Names of the mode setting, the working-set actions, the store and the split-table type.
- How "decide after the load" is carried out in the reducers (re-sending the action after the
  load, a small queue per destination, or another way), as long as the two rules hold.
- Buffer bound, batch size and flush timing in the app's store, by measurement.
- Chunk size for the full-table load, and whether the 60 s sweep in full-table mode visits a
  rotating slice of the pieces per tick; the bar is no reduce at or above 8 ms.
- The exact SQL for the working set and the list queries, and which indexes they need.
- Whether `reachablePeers` remains a stored set or becomes a lookup against the library's route
  for that peer.
- How often expiry runs.
- Names of the two new worktrees and branches.
