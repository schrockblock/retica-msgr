import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

// The interface transition matrix (app tier).
//
// The promise, in the person's terms: a message Alice sends Bob moves from a first interface that
// stopped working to a second one that still reaches him, Bob sees it once, and Alice's row says
// what happened. ReTiCA's InterfaceTransitionMatrixTests is the library tier (every medium the
// library has); this file is the same matrix for the media the APP turns on by default, run on two
// real app stores in AppWorld: the hub TCP client (`Phone.hubEntry`), the TCP listener
// (`listenEnabled`, on by default, AppFeature.swift:517), the LAN (AutoInterface, on by default
// where available, AppFeature.swift:528), and a change of network from Wi-Fi to cellular.
// AppInterfaceSwitchingScenarioTests is the reproduction (LAN → hub); this is the family
// (testing philosophy rule 4).
//
// DIMENSIONS (the parameter lists below; the table is generated from them and checked by
// `theHeaderTableIsTheMatrix`). A row is (first, second, transition); a transition has rows only
// for the pairs it can apply to (`AppTransition.pairs`): a Settings switch only for the medium it
// turns off. Every row has one cell per (recipient, size).
//  - first × second: every ordered pair of distinct media in `AppTransitionMatrix.media`
//    (hub, listener, lan), for the faults the WORLD makes:
//    `take` (it goes down cleanly at Alice), `silentRecently` (Bob went silent on it seconds ago),
//    `silentLongAgo` (past the medium's own timeout, `AppWorld.silentLifetime`), `moved` (Bob moved
//    from first to second), `comesBack` (Bob is back on the first 3 s after the send), `flapping`
//    (Bob off and on the first every 10 s for 60 s), and on Alice's side `senderComesBack` (her
//    interface taken before the send, put back 3 s after it) and `senderFlapping` (taken and put
//    back every 10 s for 60 s).
//  - changes of network: `changeNetwork` (Alice moves from Wi-Fi to cellular: the route is on the
//    LAN, the listener, or the hub slot, whose socket dies and redials over cellular under the same
//    interface id, `hub → hub`), and `bobChangesNetwork` (Bob does, the route on the LAN or the
//    listener, the hub still reaching him once his socket redials).
//  - the APP's own paths (review I1), each through the action the app's views send:
//    `listenerOff` (Alice turns "Listen for direct connections" off and the app next becomes active,
//    `.foregrounded`: syncEndpointNodes → syncListenerSlot stops the slot, then drops it,
//    AppFeature.swift:4961-4968, :5022-5034, `._listenerSlotStopped` :2889); `listenerPortChanged`
//    (she moves it to port 4343 the same way; Bob's entry still dials 4242, which the world refuses);
//    `bobDisablesEntry` (Bob switches his node entry for Alice's listener off, `.setNodeEnabled`:
//    `.removeTCPClient`, AppFeature.swift:5005-5006); `hubEntryDisabled` (Alice switches her hub
//    entry off, the same path); `autoInterfaceOff` (Alice turns the LAN toggle off:
//    syncAutoInterfaceSlot → `.removeAuto`); `senderRelaunchesBeforeFlush` / `AfterFlush` (the first
//    medium goes at Alice, the route is culled, or kept on the hub, the other side of that boundary;
//    she quits and relaunches the app, then sends; the two rows sit on either side of the app's
//    destination store flush, `DestinationStoreTuning.flushInterval`: the culled route's save is
//    still buffered at the cull, or already written; each asserts where the database's row is
//    before the quit and that the relaunched app's route is not on the first medium);
//    `senderRelaunchesUnannounced` (the after-flush row with Bob's announces on the second lost,
//    quiet ones too, from before the cut until Alice opens the chat, and his full ones to the end).
//    What a stale database row does (traced, fix round 3): the relaunched app loads the culled
//    route but it does not enable Send (its interface is not up), and on opening the chat a newer
//    path replaces it at once: the answer to Alice's own chat-open path request (the hub's cache
//    or Bob on the LAN) or Bob's quiet re-announce on his redial of her listener. So for a send
//    made from the chat the app's GRDB `removePaths` is defence in depth, carried by the `boundary`
//    checks only (not so for the orphan resend, below). With Bob's part
//    removed (the unannounced variant), Alice's chat-open path request is the one mechanism left,
//    asserted as `refresh` (one request at the chat opening, a quiet answer on the second within
//    1 s, the route there), and no-removePaths, alone or with the library's Task 2 undone, still
//    breaks only `boundary` (fix round 3).
//    `orphanResentBeforeFlush` / `AfterFlush` (review fix round 3, B): the one send path that skips
//    opening the chat, the launch resend of the previous run's "sending" rows (`resendOrphansEffect`,
//    AppFeature.swift:2017-2021, :4560-4596: no chat opening, no chat-open path request, no Send
//    gate, on whatever route the relaunched app loaded). Alice sends while the first medium (LAN or
//    listener) is going (Bob silent on it, or quit; her interface on it goes 1 s later, culling the
//    route before or after the flush), quits 3 s later with her row still Sending, relaunches, and
//    never opens the chat; the orphan must be resent and end Delivered (Bob online: once, by the
//    second, within the first interface's coming up plus `culled`, from the relaunch) or Stored
//    (Bob off: once, honestly, within the stored bound). See `AppTransitionScenario.runOrphan`.
//    Here removePaths is what the person sees (fix round 4): without it the relaunched app loads
//    the culled route, the tiny orphan goes on it, and it is Delivered only by the stale-route
//    rediscovery at the third attempt, 17-23 s after the relaunch against a 4-9 s bound (all 8
//    online tiny cells; the link sizes ask at once and are unaffected). Without the library's
//    Task 2 (ask at the send when no path is known) the same 8 cells end Not sent, or late
//    (lan → listener), with removePaths working.
//    `orphanKilledBeforeFlush` / `AfterFlush` (review fix round 4, G): the same orphan, but Alice's
//    app is KILLED 1 s after the send (`Phone.kill`: no endpoint stop, so nothing is culled and
//    removePaths never runs), with Bob silent on the first medium and Alice
//    still on it. A kill loses what the destination store buffered (its flush never runs:
//    `ProcessClock`, fix round 6). After the flush the database holds the route on the spawned
//    interface Bob left (asserted, `premise`). Before it, the route Transport holds is still
//    buffered and lost (asserted at the kill, `premise`), and the database holds an older row
//    (fix round 6 runs): on the first medium in every lan-first cell (the LAN peer, 60 s older;
//    4 s for 2000 B) and in the listener → hub online cells (the listener, 62 s; 4 s for 2000 B);
//    in listener → lan online tiny and 431 the older LAN row, which is live, so those cells pass;
//    in listener → lan online 2000 B the listener row 4 s older; and with Bob off and the listener
//    first, no row (his quit culled it before the send). Reference drops a loaded entry whose
//    interface is absent (RNS 1.6.0 Transport.py:534-581). ReTiCA restored it, the orphan went on
//    it, and every online tiny cell that loaded a dead route was late: IS-30, wrapped per clause
//    (`bound`, and `boundary` for the relaunched route) until it was FIXED in ReTiCA 842a968
//    (`Transport.restoredRouteUsable`: such a route is dropped at load). Every cell passes unwrapped
//    against IS-30. When AppWorld began to model the Wi-Fi-avoiding redial (final review F-2), the
//    18 online lan → listener orphan cells missed their `bound` (Delivered at +27 s against 9 s:
//    Bob's iPhone, refused over Wi-Fi while Alice's app was down, dialled her next over cellular and
//    timed out): IS-33, FIXED in ReTiCA by ruling S42 (a refused dial of a LAN address does not
//    avoid Wi-Fi, `DialRoute.isLocalAddress`, cec186e); they pass unwrapped.
//    `orphanKilledReusedConn` (listener → hub, listener → lan; online): Carol's app dials Alice's
//    listener after Bob, so Bob is `tcpserver:1` and Carol `tcpserver:2`; after the kill Carol
//    redials first and is `tcpserver:1` in the new process (ids are numbered per process), so the
//    restored route to Bob named Carol's connection. Before the IS-30 fix the tiny orphan was
//    handed to Carol (`misdelivered`) and reached Bob only by the rediscovery. A link-size orphan
//    was handed to her too when her redial landed before Alice's other interface was up. This row
//    pins the other order (ruling S31, a `premise`): Bob reconnects first, Alice's second medium
//    up after the relaunch strictly before Carol's redial of her listener (with dials to a phone
//    whose app is not running refused, Carol's redial comes round on her 5 s backoff, on Wi-Fi,
//    since a refused dial of a LAN address does not avoid it (ruling S42), after the hub at +0 s
//    and the LAN at +2 s; before S31 the world held her dial waiting and connected it
//    at the relaunch instant). `orphanKilledCarolFirst` covers Carol first (fix round 7): Alice's second
//    medium carries nothing until Carol's connection is up, and the bound counts from when it does
//    (`lostFirstRequest`: the resend's first path request cannot be answered then). There every
//    size went to Carol, and toward the hub the 431 B and 2000 B orphans ended Not sent (the hub's
//    older emission lost the recency rule against the restored route). With the fix (ReTiCA
//    842a968) the route is dropped at load, nothing reaches Carol, and every size is Delivered.
//    `orphanQuitBeforeFlush` / `AfterFlush` (fix round 7): the kill rows' scenario with Alice's
//    ordinary quit. `Phone.quit()` is the app target's quit: on the Mac `.terminating` (the
//    store's flush, drafts, ratchet ring; at most 2 s), then the process ends, with no endpoint
//    stop (AppDelegate.swift:142-148, AppRuntime.swift:300-309, AppFeature.swift:1843-1851; the
//    only `.endpoint(.stop)` is the person's Disconnect, AppFeature.swift:1944). Before fix round 7
//    `quit()` sent that stop, which culled the spawned routes: a quit kinder than the product's.
//    So IS-30 followed ANY Mac quit, as the same cells showed (wrapped until the fix in ReTiCA
//    842a968; they pass unwrapped now). The graceful relaunch and
//    orphan rows above take the first medium before the quit, which culls it in the process, and
//    pass as before.
//  - recovery at the send (review I2): `silentLongAgoUnannounced` and `movedUnannounced` are those
//    two rows with every announce of Bob's on the second medium lost until the send, quiet ones
//    too (`AppWorld.suppressFullAnnounces(quietToo:)`), and from the send on his full ones only
//    (`allowPathResponses`), so nothing of his moves Alice's route before the send (asserted) and
//    her own recovery (the path request, his answer) is what is exercised. In the unsuppressed
//    rows the route had moved before the send: `silentLongAgo` X → listener by the announce
//    probe's repair announce on Bob's dial of Alice's listener (an outbound TCP client slot, which
//    Alice, not a transport node, never echoes: ReTiCA LXMFNode.swift:1029-1067), `moved` by Bob's
//    re-announce on the second's interface coming up (AppFeature.swift:1992-1994; quiet on the
//    listener slot, which had a full announce within 30 minutes; full on a new LAN peer). Counted,
//    not inferred: `trace()` prints every frame the suppression loses with its kind and time, and
//    in each `movedUnannounced` X → listener cell the frame lost before the send is one QUIET
//    announce on the listener 7-12 s before it (the put-back's re-announce; fix round 2 run
//    fr2-green1u), the other the full announce at +78 s; X → hub lose one quiet frame on the hub
//    at -7 or -12 s, X → lan one full frame at -7 s.
//    `bobWakesMidSend`: Bob silent on the first and asleep, and he opens the app 3 s after the send,
//    before the node hand-off: the message must still arrive directly, Delivered.
//  - recipient: `online` on the second; `asleepRegistered` (his iPhone app in the background,
//    registered with the push hub, which pushes for him); `asleepUnregistered` (in the background,
//    nothing pushes; he opens the app later and it syncs); `off` (the app quit and never comes back:
//    the message must be stored on the propagation node).
//  - size: `tiny` ("hi", one opportunistic packet), `431` (431 B packed, one link packet), `2000`
//    (2000 B packed, a Resource, of which an incompressible file attachment is most).
//  - BURST rows (as the library's fix round 2): several messages to Bob at once after `take` or
//    `silentRecently`, so their path requests fall in one window: `3tiny` and `431+tiny`.
//
// ROLES are fixed: on the listener Alice (the Mac app) listens and Bob (the iPhone app) dials her,
// as the library holds `.tcpServer` roles fixed and an iPhone app's listener is closed whenever it
// is backgrounded, which every asleep cell does. HOPS differ by medium: through the hub the route
// is one hop (a relay) and the link establishment timeout counts it; the LAN and the listener are
// direct (0 hops) (`AppTransitionTimers.wireHops`).
//
// HOW EACH CELL IS BUILT (`AppTransitionScenario.build`): Alice's Mac app and Bob's iPhone app on
// {first, second} only (plus the hub for a recipient who is not online: the world's propagation
// node sits on the hub, as the app's default node does), launched and introduced. Alice opens the
// chat with Bob, a quiet minute passes, then Bob's app announces on its FIRST-medium interfaces only
// (`.announceDeliveryFullOnInterface`, the library action the app's node runs), a newer emission
// Alice adopts, so the premise holds: Alice's route to Bob is on the first medium. (`moved`: Bob is
// taken off the second before that, and put back on it as the transition.) An online Bob has no
// propagation node and neither app is pointed at one, so a message that does not move shows "Not
// sent" rather than being rescued by the node; for any other recipient both apps use the node.
// Every phone has `periodicSync: false`.
//
// The recipient: asleep is the app's own `.backgrounded` (Phone.background): on iOS it stops
// AutoInterface and closes its TCP clients (the hub slot and a dial of Alice's listener), and the
// push hub pushes what it writes for him from then on if he is registered. Waking is the app's
// `.foregrounded` (redial, drain, sync). Registered and pushed: his notification extension proves
// the pushed copy (`Phone.deliverWaitingPushes`, the real `PushServiceHandler`), and the cell
// asserts that Alice's row says Delivered by that proof, with no virtual time passing. Off is
// `Phone.quit()`. A pushed cell is judged as a stored one when, at the send, no push can come
// before the node hand-off (`AppTransitionScenario.pushCanPrecedeHandoff`: Bob closed his socket
// while silenced on the hub, so the hub's end lingers 24 s or more; the hand-off expected at the
// third attempt, two reference retry waits of 10 s, taken from the cell's own constants and not the
// product's), and such a cell then asserts the order it judged: the node's first accept before any
// packet push (`order`, `AppWorld.firstPacketPush`). That outcome depends on the push hub running its store watcher
// (`propagation_store`) beside a node on the hub, read from rns-push's source, not checked on the
// deployment; reference LXMF has no automatic propagation fallback (LXMRouter.py:30), so a
// reference client would reach him by push at about 30 s instead.
//
// EVERY CELL ASSERTS, through the app's outputs: the premise (`Phone.routeMedium` on the first
// before the fault); the sender's row status as the chat shows it (`MessageStatusLabel`); Bob's row
// once (`Phone.rows(withBody:)` after a 90 s window); the medium it reached Bob's app by
// (`AppWorld.arrivalMedia`); and a bound. The bound is composed from both media's timers
// (`AppTransitionTimers`): the retry wait and link establishment timeout of Alice's interface on
// each medium from its bitrate (`LXMFDelivery.retryWait`, `LinkTiming.initiatorEstablishmentTimeout`),
// reference LXMF's 4 s pass and 7 s path wait (LXMRouter.py:38, :40). Every medium here is TCP or
// the LAN, so its airtime is 0; each `bound…` comment derives its sum. Each cell prints Alice's
// route medium at the send and Bob's full announces by medium (the trace of review I2).
//
// NODE cells (marked `run:NODE`): the world's only propagation node is on the hub and Alice is cut
// off it (`take`, `hubEntryDisabled`, a relaunch with the hub taken), or Bob is (`moved` with an
// asleep Bob). They assert Alice's HONEST row: Delivered only if Bob's app shows it, Stored for
// pickup only once the node had accepted a copy (her row's first Stored as the app committed it,
// `Phone.statusChanges`, against the node entry's `receivedAt`, `AppWorld.firstNodeAccept`, so a
// Stored row within one step is still judged; stored cells check the same),
// Not sent only if Bob does not have it; and for an asleep Bob, who is woken when Alice's row
// decides, that he shows it once if Alice was still sending then, and never twice. Bob's half of
// an `off` NODE cell is n/a (he never comes back): "Not sent only while Bob does not have it" and
// "never twice" would hold by construction there, so they are not checked. Each honest clause is
// shown to bite by a mutation that makes the app's row lie (`T8A_LIE_ROW`, fix round 2 report).
//
// COST GUARD (every cell), read from what each app wrote (`AppWorld.pathRequests`,
// `fullAnnounces`, each stamped with when the app wrote it, not when a coarse step carried it),
// from the fault to the END of the cell (90 s after Delivered for an online cell;
// the whole watch window for an asleep or off one): Alice's path requests for Bob ≤ the same pair
// and media with no fault over the same span + ⌊took/window⌋ + 1 (+ one per opportunistic attempt,
// `LXMFDelivery.opportunisticAttemptLimit`, where the message ends on the node, whose delivery copy
// keeps trying), the window being reference's per-destination debounce, max(7, 2·MTU·8/lowest + 6)
// here (no interface under 2000 bit/s; LXMRouter.py:1978-1999, RNS Transport.py:3550-3553); her
// full announces ≤ the no-fault count + one per interface that came up at her app (the app
// announces on every `interfaceConnected`), and Bob's the same with his; and the SPACING rule:
// consecutive path requests for Bob at least that window apart (reference's rule is per window,
// LXMRouter.py:1986-1999 and :3129; a rediscovery's window, `path_request_wait()`, is the same
// value on these media), with no step tolerance (the stamps are exact; `stampEpsilon`). Burst cells
// and orphan cells (from the relaunch) have no no-fault count: requests ≤ ⌈took/window⌉ + 1, and the
// spacing.
//
// N/A CELLS (legend below the table). NOMEDIUM: app BLE and radios have no AppWorld medium; the gap
// will be published in the docs by Task 10 of the stale-route plan.
//
// WHAT THE HARNESS DOES NOT MODEL HERE (beyond AppWorld's header): the hub's own end of a phone's
// TCP connection is never told it died, so the hub keeps routing into a silent phone's slot and
// answering path requests for him from its cache (except for the push rule: a socket Bob closes
// while silenced on the hub, as in the `bobChangesNetwork` asleep cells, is pushed for only once
// the hub's end would have died by RNS's own TCP timeouts, review fix round 2, ruling S22; before
// that the harness pushed at once and those 6 cells passed on that model); a backgrounded app
// keeps running its timers (a suspended iOS app runs nothing); the push hub is a ReTiCA relay (no standbys, no 10 s
// re-pinning); one listener per world, every dial reaching the named phone; a TCP death counted
// from the cut, not from the first retransmission; `changeNetwork` as the slow death only; the live
// listener's stop when its stream's consumer goes.
//
// Known issues found by this matrix are wrapped per clause (`AppTransitionKnownIssues`); the ledger
// is progress.md in the stale-route folder.
//
// Diagnosis hook: with `T8A_ONLY` set (cells separated by ";", `testDescription` exactly), only
// those cells run.

// MATRIX-BEGIN
// first → second        transition                  | online: tiny 431 2000 | asleepRegistered: tiny 431 2000 | asleepUnregistered: tiny 431 2000 | off: tiny 431 2000
// hub → listener        take                        | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run:NODE     run:NODE     run:NODE     | run:NODE     run:NODE     run:NODE
// hub → lan             take                        | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run:NODE     run:NODE     run:NODE     | run:NODE     run:NODE     run:NODE
// listener → hub        take                        | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        take                        | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// lan → hub             take                        | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        take                        | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        silentRecently              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → lan             silentRecently              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// listener → hub        silentRecently              | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        silentRecently              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// lan → hub             silentRecently              | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        silentRecently              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        silentLongAgo               | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → lan             silentLongAgo               | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// listener → hub        silentLongAgo               | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        silentLongAgo               | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// lan → hub             silentLongAgo               | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        silentLongAgo               | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        moved                       | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run:NODE     run:NODE     run:NODE     | run          run          run
// hub → lan             moved                       | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run:NODE     run:NODE     run:NODE     | run          run          run
// listener → hub        moved                       | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        moved                       | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// lan → hub             moved                       | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        moved                       | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        comesBack                   | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// hub → lan             comesBack                   | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// listener → hub        comesBack                   | run          run          run          | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// listener → lan        comesBack                   | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// lan → hub             comesBack                   | run          run          run          | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// lan → listener        comesBack                   | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// hub → listener        flapping                    | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// hub → lan             flapping                    | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// listener → hub        flapping                    | run          run          run          | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// listener → lan        flapping                    | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// lan → hub             flapping                    | run          run          run          | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// lan → listener        flapping                    | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | n/a:AW       n/a:AW       n/a:AW       | n/a:AW       n/a:AW       n/a:AW
// hub → listener        senderComesBack             | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → lan             senderComesBack             | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// listener → hub        senderComesBack             | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        senderComesBack             | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// lan → hub             senderComesBack             | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        senderComesBack             | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        senderFlapping              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → lan             senderFlapping              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// listener → hub        senderFlapping              | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        senderFlapping              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// lan → hub             senderFlapping              | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        senderFlapping              | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → hub             changeNetwork               | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → hub             changeNetwork               | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        changeNetwork               | n/a:CN       n/a:CN       n/a:CN       | n/a:CN       n/a:CN       n/a:CN       | n/a:CN       n/a:CN       n/a:CN       | n/a:CN       n/a:CN       n/a:CN
// listener → hub        changeNetwork               | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        changeNetwork               | n/a:CN       n/a:CN       n/a:CN       | n/a:CN       n/a:CN       n/a:CN       | n/a:CN       n/a:CN       n/a:CN       | n/a:CN       n/a:CN       n/a:CN
// lan → hub             bobChangesNetwork           | run          run          run          | run          run          run          | run          run          run          | n/a:CNOFF    n/a:CNOFF    n/a:CNOFF
// listener → hub        bobChangesNetwork           | run          run          run          | run          run          run          | run          run          run          | n/a:CNOFF    n/a:CNOFF    n/a:CNOFF
// listener → hub        listenerOff                 | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        listenerOff                 | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// listener → hub        listenerPortChanged         | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        listenerPortChanged         | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// listener → hub        bobDisablesEntry            | run          run          run          | run          run          run          | run          run          run          | run          run          run
// listener → lan        bobDisablesEntry            | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        hubEntryDisabled            | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run:NODE     run:NODE     run:NODE     | run:NODE     run:NODE     run:NODE
// hub → lan             hubEntryDisabled            | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run:NODE     run:NODE     run:NODE     | run:NODE     run:NODE     run:NODE
// lan → hub             autoInterfaceOff            | run          run          run          | run          run          run          | run          run          run          | run          run          run
// lan → listener        autoInterfaceOff            | run          run          run          | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | run          run          run
// hub → listener        senderRelaunchesBeforeFlush | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run:NODE     run:NODE     run:NODE
// hub → lan             senderRelaunchesBeforeFlush | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run:NODE     run:NODE     run:NODE
// listener → hub        senderRelaunchesBeforeFlush | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        senderRelaunchesBeforeFlush | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             senderRelaunchesBeforeFlush | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        senderRelaunchesBeforeFlush | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// hub → listener        senderRelaunchesAfterFlush  | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run:NODE     run:NODE     run:NODE
// hub → lan             senderRelaunchesAfterFlush  | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run:NODE     run:NODE     run:NODE
// listener → hub        senderRelaunchesAfterFlush  | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        senderRelaunchesAfterFlush  | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             senderRelaunchesAfterFlush  | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        senderRelaunchesAfterFlush  | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → hub        senderRelaunchesUnannounced | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:UNANN    n/a:UNANN    n/a:UNANN
// listener → lan        senderRelaunchesUnannounced | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:UNANN    n/a:UNANN    n/a:UNANN
// lan → hub             senderRelaunchesUnannounced | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:UNANN    n/a:UNANN    n/a:UNANN
// lan → listener        senderRelaunchesUnannounced | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:UNANN    n/a:UNANN    n/a:UNANN
// listener → hub        orphanResentBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        orphanResentBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             orphanResentBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        orphanResentBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → hub        orphanResentAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        orphanResentAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             orphanResentAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        orphanResentAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → hub        orphanKilledBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        orphanKilledBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             orphanKilledBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        orphanKilledBeforeFlush     | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → hub        orphanKilledAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        orphanKilledAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             orphanKilledAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        orphanKilledAfterFlush      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → hub        orphanKilledReusedConn      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:REUSE    n/a:REUSE    n/a:REUSE
// listener → lan        orphanKilledReusedConn      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:REUSE    n/a:REUSE    n/a:REUSE
// listener → hub        orphanKilledCarolFirst      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:REUSE    n/a:REUSE    n/a:REUSE
// listener → lan        orphanKilledCarolFirst      | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:REUSE    n/a:REUSE    n/a:REUSE
// listener → hub        orphanQuitBeforeFlush       | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        orphanQuitBeforeFlush       | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             orphanQuitBeforeFlush       | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        orphanQuitBeforeFlush       | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → hub        orphanQuitAfterFlush        | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// listener → lan        orphanQuitAfterFlush        | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → hub             orphanQuitAfterFlush        | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// lan → listener        orphanQuitAfterFlush        | run          run          run          | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | n/a:RELAUNCH n/a:RELAUNCH n/a:RELAUNCH | run          run          run
// hub → listener        silentLongAgoUnannounced    | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// hub → lan             silentLongAgoUnannounced    | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// listener → hub        silentLongAgoUnannounced    | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// listener → lan        silentLongAgoUnannounced    | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// lan → hub             silentLongAgoUnannounced    | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// lan → listener        silentLongAgoUnannounced    | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// hub → listener        movedUnannounced            | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// hub → lan             movedUnannounced            | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// listener → hub        movedUnannounced            | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// listener → lan        movedUnannounced            | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// lan → hub             movedUnannounced            | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// lan → listener        movedUnannounced            | run          run          run          | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN    | n/a:UNANN    n/a:UNANN    n/a:UNANN
// hub → listener        bobWakesMidSend             | n/a:WAKE     n/a:WAKE     n/a:WAKE     | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | n/a:WAKE     n/a:WAKE     n/a:WAKE
// hub → lan             bobWakesMidSend             | n/a:WAKE     n/a:WAKE     n/a:WAKE     | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | n/a:WAKE     n/a:WAKE     n/a:WAKE
// listener → hub        bobWakesMidSend             | n/a:WAKE     n/a:WAKE     n/a:WAKE     | run          run          run          | run          run          run          | n/a:WAKE     n/a:WAKE     n/a:WAKE
// listener → lan        bobWakesMidSend             | n/a:WAKE     n/a:WAKE     n/a:WAKE     | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | n/a:WAKE     n/a:WAKE     n/a:WAKE
// lan → hub             bobWakesMidSend             | n/a:WAKE     n/a:WAKE     n/a:WAKE     | run          run          run          | run          run          run          | n/a:WAKE     n/a:WAKE     n/a:WAKE
// lan → listener        bobWakesMidSend             | n/a:WAKE     n/a:WAKE     n/a:WAKE     | n/a:PUSH     n/a:PUSH     n/a:PUSH     | run          run          run          | n/a:WAKE     n/a:WAKE     n/a:WAKE
// any pair with ble, meshtastic(longFast), rnode, meshCore| n/a:NOMEDIUM (not counted)
//
// BURST rows (bob online; several messages to him at once; requests guard without the no-fault count):
// first → second        transition                  | 3tiny 431+tiny
// hub → listener        take                        | run      run
// hub → listener        silentRecently              | run      run
// hub → lan             take                        | run      run
// hub → lan             silentRecently              | run      run
// listener → hub        take                        | run      run
// listener → hub        silentRecently              | run      run
// listener → lan        take                        | run      run
// listener → lan        silentRecently              | run      run
// lan → hub             take                        | run      run
// lan → hub             silentRecently              | run      run
// lan → listener        take                        | run      run
// lan → listener        silentRecently              | run      run
//
// cells: 1548, run: 876 (of which NODE 42), n/a: 672 (PUSH 126, AW 84, CN 24, CNOFF 6, RELAUNCH 264, UNANN 120, WAKE 36, REUSE 12)
// legend:
//   run:NODE: the node (on the hub) is out of Alice's reach, or of an asleep Bob's: Alice's row must be honest, an asleep Bob shows it once if Alice was still sending when he woke; Bob's half of an off NODE cell is n/a (he never comes back).
//   n/a:PUSH: asleep and registered is crossed only where the SECOND medium is the hub: an asleep iPhone app closes every TCP client socket on `.backgrounded` (`closeHubSockets`, AppFeature.swift:4412-4416), so the hub's slot for it goes dormant and the push hub pushes what it writes for it (`AppWorld.recordPush`); the LAN and the listener have no hub socket to go dormant, so only a route that moves onto the hub can end in a push.
//   n/a:AW: peer-side comesBack/flapping with the recipient asleep or off: his app is in the background or quit, so his first medium cannot come back to him mid-send; an asleep recipient waking mid-send is its own row (`bobWakesMidSend`), an off one never wakes. The sender-side variants are cells for every recipient.
//   n/a:CN: `AppWorld.changeNetwork` silences the LAN and the listener for good (and the first medium is one of them), so neither can be the medium that still reaches the recipient.
//   n/a:CNOFF: bobChangesNetwork with Bob off: his app quit before the send, so nothing of his rides either network; the off column of `changeNetwork` (Alice's) covers a message stored for him.
//   n/a:RELAUNCH: the relaunch rows and the orphan rows cross online and off (the brief; review fix round 3, B); asleep recipients are crossed by the `take` rows, whose fault they share.
//   n/a:UNANN: the suppression variant isolates Alice's recovery at the send, which only an online Bob shows; an asleep or off Bob ends at the node hand-off, crossed by the unsuppressed rows.
//   n/a:WAKE: bobWakesMidSend needs an asleep Bob: online he is awake, off he never wakes.
//   n/a:REUSE: the reused-id row asks whether a killed app's orphan for an online Bob goes to another peer that took his old `tcpserver:` id; with Bob off his copy ends on the node, which the `orphanKilled…` rows' off cells cover.
//   n/a:NOMEDIUM: no AppWorld medium (BLE, Meshtastic, MeshCore, RNode are off by default in the app and AppWorld has no driver for them); the library tier covers it (InterfaceTransitionMatrixTests); the gap will be published in the docs (stale-route plan Task 10).
// MATRIX-END

// MARK: - The matrix

enum AppTransition: String, CaseIterable, Sendable {
    case take, silentRecently, silentLongAgo, moved, comesBack, flapping, senderComesBack, senderFlapping
    case changeNetwork, bobChangesNetwork
    case listenerOff, listenerPortChanged, bobDisablesEntry, hubEntryDisabled, autoInterfaceOff
    case senderRelaunchesBeforeFlush, senderRelaunchesAfterFlush, senderRelaunchesUnannounced
    case orphanResentBeforeFlush, orphanResentAfterFlush
    case orphanKilledBeforeFlush, orphanKilledAfterFlush, orphanKilledReusedConn, orphanKilledCarolFirst
    case orphanQuitBeforeFlush, orphanQuitAfterFlush
    case silentLongAgoUnannounced, movedUnannounced, bobWakesMidSend

    /// Which suite runs it.
    enum Family: Sendable { case world, network, settings, relaunch, orphan, recovery }

    var family: Family {
        switch self {
        case .take, .silentRecently, .silentLongAgo, .moved, .comesBack, .flapping, .senderComesBack, .senderFlapping:
            .world
        case .changeNetwork, .bobChangesNetwork: .network
        case .listenerOff, .listenerPortChanged, .bobDisablesEntry, .hubEntryDisabled, .autoInterfaceOff: .settings
        case .senderRelaunchesBeforeFlush, .senderRelaunchesAfterFlush, .senderRelaunchesUnannounced: .relaunch
        case .orphanResentBeforeFlush, .orphanResentAfterFlush: .orphan
        case .orphanKilledBeforeFlush, .orphanKilledAfterFlush, .orphanKilledReusedConn, .orphanKilledCarolFirst,
             .orphanQuitBeforeFlush, .orphanQuitAfterFlush: .orphan
        case .silentLongAgoUnannounced, .movedUnannounced, .bobWakesMidSend: .recovery
        }
    }

    /// Alice quits and relaunches in the cell: before her send (`.relaunch`) or after it (`.orphan`).
    var relaunches: Bool { family == .relaunch || family == .orphan }

    /// Alice's process is killed (`Phone.kill`) in the cell.
    var kills: Bool {
        [.orphanKilledBeforeFlush, .orphanKilledAfterFlush, .orphanKilledReusedConn, .orphanKilledCarolFirst].contains(self)
    }

    /// Alice's process ends with the route Bob left still held: killed, or her ordinary quit, with
    /// no take of the medium before it, so nothing culls the route in her process.
    var endsHoldingTheRoute: Bool { kills || [.orphanQuitBeforeFlush, .orphanQuitAfterFlush].contains(self) }

    /// A third phone (Carol) dials Alice's listener too.
    var hasCarol: Bool { [.orphanKilledReusedConn, .orphanKilledCarolFirst].contains(self) }

    /// The (first, second) pairs it has rows for.
    var pairs: [AppPair] {
        switch self {
        case .changeNetwork:
            [AppPair(.hub, .hub), AppPair(.lan, .hub), AppPair(.lan, .listener), AppPair(.listener, .hub),
             AppPair(.listener, .lan)]
        case .bobChangesNetwork: [AppPair(.lan, .hub), AppPair(.listener, .hub)]
        case .listenerOff, .listenerPortChanged, .bobDisablesEntry: [AppPair(.listener, .hub), AppPair(.listener, .lan)]
        case .hubEntryDisabled: [AppPair(.hub, .listener), AppPair(.hub, .lan)]
        case .autoInterfaceOff: [AppPair(.lan, .hub), AppPair(.lan, .listener)]
        // Only a culled first medium has a stale database row for the variant to exercise.
        case .senderRelaunchesUnannounced, .orphanResentBeforeFlush, .orphanResentAfterFlush,
             .orphanKilledBeforeFlush, .orphanKilledAfterFlush, .orphanQuitBeforeFlush, .orphanQuitAfterFlush:
            [AppPair(.listener, .hub), AppPair(.listener, .lan), AppPair(.lan, .hub), AppPair(.lan, .listener)]
        // A third phone dials Alice's listener: only the listener's ids can be reused.
        case .orphanKilledReusedConn, .orphanKilledCarolFirst: [AppPair(.listener, .hub), AppPair(.listener, .lan)]
        default: AppPair.distinct
        }
    }
}

struct AppPair: Hashable, Sendable {
    let first: AppMedium
    let second: AppMedium
    init(_ first: AppMedium, _ second: AppMedium) {
        self.first = first
        self.second = second
    }

    /// Every ordered pair of distinct media, by first then second.
    static var distinct: [AppPair] {
        AppTransitionMatrix.media.flatMap { f in AppTransitionMatrix.media.filter { $0 != f }.map { AppPair(f, $0) } }
    }
}

enum AppRecipient: String, CaseIterable, Sendable {
    case online, asleepRegistered, asleepUnregistered, off

    var asleep: Bool { self == .asleepRegistered || self == .asleepUnregistered }
}

enum AppSize: String, CaseIterable, Sendable {
    case tiny, linkPacket, resource

    var label: String {
        switch self {
        case .tiny: "tiny"
        case .linkPacket: "431"
        case .resource: "2000"
        }
    }
}

struct AppTransitionCell: Hashable, Sendable, CustomTestStringConvertible {
    let first: AppMedium
    let second: AppMedium
    let transition: AppTransition
    let recipient: AppRecipient
    let size: AppSize

    var testDescription: String {
        "\(first.rawValue)→\(second.rawValue) \(transition.rawValue) \(recipient.rawValue) \(size.label)"
    }
}

/// What a burst cell sends to Bob at once (see the library's `BurstKind`).
enum AppBurstKind: String, CaseIterable, Sendable {
    case threeTiny, linkAndTiny

    var label: String {
        switch self {
        case .threeTiny: "3tiny"
        case .linkAndTiny: "431+tiny"
        }
    }

    /// Largest first.
    var sizes: [AppSize] {
        switch self {
        case .threeTiny: [.tiny, .tiny, .tiny]
        case .linkAndTiny: [.linkPacket, .tiny]
        }
    }
}

struct AppBurstCell: Hashable, Sendable, CustomTestStringConvertible {
    let first: AppMedium
    let second: AppMedium
    let transition: AppTransition
    let kind: AppBurstKind

    var testDescription: String {
        "\(first.rawValue)→\(second.rawValue) \(transition.rawValue) online \(kind.label)"
    }

    func cell(_ size: AppSize) -> AppTransitionCell {
        AppTransitionCell(first: first, second: second, transition: transition, recipient: .online, size: size)
    }
}

/// Why a cell cannot apply.
enum AppNotApplicable: String, CaseIterable, Sendable {
    case push = "PUSH"
    case asleepCannotComeBack = "AW"
    case changeNetworkCuts = "CN"
    case recipientQuit = "CNOFF"
    case relaunch = "RELAUNCH"
    case unannounced = "UNANN"
    case wake = "WAKE"
    case reusedConn = "REUSE"
    case noMedium = "NOMEDIUM"

    var reason: String {
        switch self {
        case .push:
            "asleep and registered is crossed only where the SECOND medium is the hub: an asleep iPhone app " +
            "closes every TCP client socket on `.backgrounded` (`closeHubSockets`, AppFeature.swift:4412-4416), " +
            "so the hub's slot for it goes dormant and the push hub pushes what it writes for it " +
            "(`AppWorld.recordPush`); the LAN and the listener have no hub socket to go dormant, so only a " +
            "route that moves onto the hub can end in a push."
        case .asleepCannotComeBack:
            "peer-side comesBack/flapping with the recipient asleep or off: his app is in the background " +
            "or quit, so his first medium cannot come back to him mid-send; an asleep recipient waking " +
            "mid-send is its own row (`bobWakesMidSend`), an off one never wakes. The sender-side variants " +
            "are cells for every recipient."
        case .changeNetworkCuts:
            "`AppWorld.changeNetwork` silences the LAN and the listener for good (and the first medium is " +
            "one of them), so neither can be the medium that still reaches the recipient."
        case .recipientQuit:
            "bobChangesNetwork with Bob off: his app quit before the send, so nothing of his rides either " +
            "network; the off column of `changeNetwork` (Alice's) covers a message stored for him."
        case .relaunch:
            "the relaunch rows and the orphan rows cross online and off (the brief; review fix round 3, B); " +
            "asleep recipients are crossed by the `take` rows, whose fault they share."
        case .unannounced:
            "the suppression variant isolates Alice's recovery at the send, which only an online Bob shows; " +
            "an asleep or off Bob ends at the node hand-off, crossed by the unsuppressed rows."
        case .wake:
            "bobWakesMidSend needs an asleep Bob: online he is awake, off he never wakes."
        case .reusedConn:
            "the reused-id row asks whether a killed app's orphan for an online Bob goes to another peer " +
            "that took his old `tcpserver:` id; with Bob off his copy ends on the node, which the " +
            "`orphanKilled…` rows' off cells cover."
        case .noMedium:
            "no AppWorld medium (BLE, Meshtastic, MeshCore, RNode are off by default in the app and " +
            "AppWorld has no driver for them); the library tier covers it (InterfaceTransitionMatrixTests); " +
            "the gap will be published in the docs (stale-route plan Task 10)."
        }
    }
}

/// How a cell that runs is judged.
enum AppCellKind: Sendable {
    /// Bob online: Delivered, once, on the second.
    case online
    /// Asleep, registered, tiny: pushed, proved by the extension.
    case pushed
    /// Asleep and woken 3 s after the send: Delivered directly.
    case woken
    /// Asleep or off, the node reachable: Stored for pickup, then collected (asleep).
    case stored
    /// The node out of reach of Alice (or of an asleep Bob): Alice's honest row.
    case honest
}

enum AppTransitionMatrix {
    static let media: [AppMedium] = [.hub, .listener, .lan]
    /// The library's media the app tier has none for (each pair with one is n/a:NOMEDIUM).
    static let libraryOnlyMedia = ["ble", "meshtastic(longFast)", "rnode", "meshCore"]

    static func notApplicable(_ cell: AppTransitionCell) -> AppNotApplicable? {
        let t = cell.transition
        if t == .changeNetwork, [.lan, .listener].contains(cell.second) { return .changeNetworkCuts }
        if t == .bobChangesNetwork, cell.recipient == .off { return .recipientQuit }
        if t.relaunches, cell.recipient.asleep { return .relaunch }
        if t.hasCarol, cell.recipient != .online { return .reusedConn }
        if [.silentLongAgoUnannounced, .movedUnannounced, .senderRelaunchesUnannounced].contains(t),
           cell.recipient != .online { return .unannounced }
        if t == .bobWakesMidSend, !cell.recipient.asleep { return .wake }
        if cell.recipient == .asleepRegistered, cell.second != .hub { return .push }
        if [.comesBack, .flapping].contains(t), cell.recipient != .online { return .asleepCannotComeBack }
        return nil
    }

    /// The world's propagation node (on the hub) is out of reach of Alice, or of an asleep Bob.
    static func nodeOutOfReach(_ cell: AppTransitionCell) -> Bool {
        guard cell.first == .hub, cell.second != .hub, cell.recipient != .online else { return false }
        switch cell.transition {
        case .take, .hubEntryDisabled, .senderRelaunchesBeforeFlush, .senderRelaunchesAfterFlush: return true
        case .moved: return cell.recipient == .asleepUnregistered
        default: return false
        }
    }

    static func kind(_ cell: AppTransitionCell) -> AppCellKind {
        if nodeOutOfReach(cell) { return .honest }
        if cell.transition == .bobWakesMidSend { return .woken }
        switch cell.recipient {
        case .online: return .online
        // A pushed cell can still turn out stored when no push can come before the node hand-off:
        // decided from the timing at the send (`AppTransitionScenario.pushCanPrecedeHandoff`).
        case .asleepRegistered where cell.size == .tiny: return .pushed
        default: return .stored
        }
    }

    /// Every row: (pair, transition), by transition then pair.
    static var rows: [(pair: AppPair, transition: AppTransition)] {
        AppTransition.allCases.flatMap { t in t.pairs.map { (pair: $0, transition: t) } }
    }

    static func allCells(_ row: (pair: AppPair, transition: AppTransition)) -> [AppTransitionCell] {
        AppRecipient.allCases.flatMap { recipient in
            AppSize.allCases.map {
                AppTransitionCell(first: row.pair.first, second: row.pair.second, transition: row.transition,
                                  recipient: recipient, size: $0)
            }
        }
    }

    static var allCells: [AppTransitionCell] { rows.flatMap(allCells) }

    /// The cells of `family` that run, narrowed to a first medium, a second, or some transitions.
    static func cells(_ family: AppTransition.Family, first: AppMedium? = nil, second: AppMedium? = nil,
                      only transitions: Set<AppTransition>? = nil) -> [AppTransitionCell] {
        allCells.filter {
            $0.transition.family == family && (first == nil || $0.first == first) && (second == nil || $0.second == second)
                && (transitions == nil || transitions!.contains($0.transition)) && notApplicable($0) == nil
        }
    }

    static func burstCells(first: AppMedium, second: AppMedium) -> [AppBurstCell] {
        burstCells(first: first).filter { $0.second == second }
    }

    static let burstTransitions: [AppTransition] = [.take, .silentRecently]

    static func burstCells(first: AppMedium) -> [AppBurstCell] {
        media.filter { $0 != first }.flatMap { second in
            burstTransitions.flatMap { transition in
                AppBurstKind.allCases.map { AppBurstCell(first: first, second: second, transition: transition, kind: $0) }
            }
        }
    }

    /// The header table: one row per (first, second, transition), one column per (recipient, size).
    static func table() -> [String] {
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
        var lines: [String] = []
        let columns = AppRecipient.allCases.map { r in "\(r.rawValue): " + AppSize.allCases.map(\.label).joined(separator: " ") }
        lines.append(pad("first → second", 22) + pad("transition", 28) + "| " + columns.joined(separator: " | "))
        for row in rows {
            let cells = allCells(row)
            var groups: [String] = []
            for recipient in AppRecipient.allCases {
                let marks = AppSize.allCases.map { size -> String in
                    let cell = cells.first { $0.recipient == recipient && $0.size == size }!
                    if let na = notApplicable(cell) { return pad("n/a:\(na.rawValue)", 12) }
                    return pad(kind(cell) == .honest ? "run:NODE" : "run", 12)
                }
                groups.append(marks.joined(separator: " "))
            }
            lines.append(pad("\(row.pair.first.rawValue) → \(row.pair.second.rawValue)", 22)
                         + pad(row.transition.rawValue, 28) + "| " + groups.joined(separator: " | "))
        }
        lines.append(pad("any pair with " + libraryOnlyMedia.joined(separator: ", "), 50) + "| n/a:NOMEDIUM (not counted)")
        lines.append("")
        lines.append("BURST rows (bob online; several messages to him at once; requests guard without the no-fault count):")
        lines.append(pad("first → second", 22) + pad("transition", 28) + "| " + AppBurstKind.allCases.map(\.label).joined(separator: " "))
        for first in media {
            let bursts = burstCells(first: first)
            for second in media where second != first {
                for transition in burstTransitions {
                    let marks = AppBurstKind.allCases.map { kind in
                        pad(bursts.contains(AppBurstCell(first: first, second: second, transition: transition, kind: kind)) ? "run" : "none", 8)
                    }
                    lines.append(pad("\(first.rawValue) → \(second.rawValue)", 22) + pad(transition.rawValue, 28) + "| " + marks.joined(separator: " "))
                }
            }
        }
        lines.append("")
        let bursts = media.reduce(0) { $0 + burstCells(first: $1).count }
        let all = allCells
        let runs = all.filter { notApplicable($0) == nil }
        let total = all.count + bursts
        let counts = AppNotApplicable.allCases.compactMap { na -> String? in
            let n = all.filter { notApplicable($0) == na }.count
            return n > 0 ? "\(na.rawValue) \(n)" : nil
        }
        let node = runs.filter { kind($0) == .honest }.count
        lines.append("cells: \(total), run: \(runs.count + bursts) (of which NODE \(node)), n/a: \(total - runs.count - bursts) (\(counts.joined(separator: ", ")))")
        lines.append("legend:")
        lines.append("  run:NODE: the node (on the hub) is out of Alice's reach, or of an asleep Bob's: Alice's row must be honest, an asleep Bob shows it once if Alice was still sending when he woke; Bob's half of an off NODE cell is n/a (he never comes back).")
        for na in AppNotApplicable.allCases { lines.append("  n/a:\(na.rawValue): \(na.reason)") }
        return lines.map { line in
            var trimmed = line
            while trimmed.last == " " { trimmed.removeLast() }
            return trimmed
        }
    }
}

// MARK: - Timers and bounds

/// The timers a cell's bound is made of, read from Alice's interfaces before the fault.
struct AppTransitionTimers {
    let first: AppMedium
    let second: AppMedium
    let retryFirst: Double, retrySecond: Double
    let establishFirst: Double, establishSecond: Double

    /// The hub is a relay (one hop at Alice); the LAN and the listener are direct.
    static func wireHops(_ medium: AppMedium) -> UInt8 { medium == .hub ? 1 : 0 }

    init(first: AppMedium, second: AppMedium, bitrates: [AppMedium: Int]) {
        self.first = first
        self.second = second
        retryFirst = Double(LXMFDelivery.retryWait(nextHopBitrate: bitrates[first]))
        retrySecond = Double(LXMFDelivery.retryWait(nextHopBitrate: bitrates[second]))
        establishFirst = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrates[first], wireHops: Self.wireHops(first))
        establishSecond = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrates[second], wireHops: Self.wireHops(second))
    }

    /// Reference LXMF's outbound pass cadence (`PROCESSING_INTERVAL`, LXMRouter.py:38) and path wait
    /// (`PATH_REQUEST_WAIT`, :40).
    static let pass = 4.0
    static let pathWait = Double(LXMFDelivery.pathRequestWaitSeconds)

    /// The reference retry wait, `DELIVERY_RETRY_WAIT` = 10 s (LXMRouter.py), and the hand-off to
    /// the node at the third attempt that the stale-route plan states: the cells' own expectation of
    /// when a copy reaches the node, NOT read from the product (`LXMFDelivery`), so a change of the
    /// app's fallback policy fails a cell instead of moving what it expects (review fix round 3, D).
    static let referenceRetryWait = 10.0
    static let referenceHandoffAttempt = 3

    /// From Alice's relaunch (`.onLaunch`) to her first interface on `medium` being up, which is
    /// when the app resends its orphans (AppFeature.swift:2017-2021). Reference literals, not the
    /// product's constants, so a product regression that lengthened either would fail a cell
    /// rather than widen its bound (review fix round 4, I):
    ///  - the hub: at once (the app dials at launch, and the world's hub accepts);
    ///  - the LAN: within one AutoInterface announce interval, 1.6 s (reference AutoInterface.py:62
    ///    `ANNOUNCE_INTERVAL`): both ends announce, and Bob's next one is heard;
    ///  - the listener: when Bob's dial of it next comes round, 5 s (reference TCPInterface.py:80
    ///    `RECONNECT_WAIT`, :253-277: reference redials on the same route every 5 s).
    /// (AppWorld refuses such a dial when it is made since ruling S31.) ReTiCA's slot also redials
    /// 5 s after each failure, with no backoff after repeated refusals (TCPClientInterface.swift:
    /// 207-221), and on the same route: a refused dial over Wi-Fi makes the next one avoid Wi-Fi,
    /// but not toward a LAN address such as Alice's (ReTiCA `DialRoute.isLocalAddress`, ruling S42;
    /// before it Bob's iPhone went over cellular, timed out, and redialled on Wi-Fi 25 s after the
    /// refusal: IS-33). The term is reference's.
    /// NOT CONTROLLED: the phase of Bob's redial against Alice's relaunch.
    static func upAfterLaunch(_ medium: AppMedium) -> Double {
        switch medium {
        case .hub: 0
        case .lan: 1.6
        case .listener: 5
        }
    }

    /// From Alice holding a route on `medium` to her row saying Delivered: the path request and its
    /// answer, the next pass (4 s), and what the message needs on the wire. Every app medium is TCP
    /// or the LAN, whose airtime is 0, so this is the pass.
    static func deliver(_ medium: AppMedium, _ size: AppSize) -> Double { pass }

    /// The stale-route recovery itself, without the delivery on the second (see `stale`).
    func staleRecovery(_ size: AppSize) -> Double {
        switch size {
        case .tiny: 2 * retryFirst + 2 * Self.pass
        case .linkPacket, .resource: 2 * (establishFirst + retryFirst + Self.pass)
        }
    }

    /// The route on the first medium is stale or stranded: reference's worst case. Opportunistic:
    /// attempts at 0 and in (W, W+4] go on the held path; the third, in (2W, 2W+8], drops and
    /// rediscovers it (LXMRouter.py:3120-3135). Link copies: a link times out (E), the router asks
    /// and retries after W on the next pass, twice, then goes on the second medium.
    func stale(_ size: AppSize) -> Double { staleRecovery(size) + Self.deliver(second, size) }

    /// No path, and the first path request was lost (nothing could answer it): reference's next
    /// request comes a path wait later for a link-size message, and for an opportunistic one after
    /// a path wait and a retry wait (its one pathless try in between); then the next pass.
    func lostFirstRequest(_ size: AppSize) -> Double {
        switch size {
        case .tiny: Self.pathWait + Self.referenceRetryWait + Self.pass
        case .linkPacket, .resource: Self.pathWait + Self.pass
        }
    }

    /// The route was culled before the send (a spawned interface that went: a LAN peer, an accepted
    /// listener connection; or an interface removed for good, a disabled hub entry): no path, so the
    /// send asks at once (LXMRouter.py:2105-2108).
    func culled(_ size: AppSize) -> Double { Self.deliver(second, size) }

    /// Bob is back on the first 3 s after the send: the first attempt is lost, the next goes after
    /// the retry wait (opportunistic) or after an establishment timeout and the retry wait (a link).
    func comesBack(_ size: AppSize) -> Double {
        switch size {
        case .tiny: retryFirst + Self.pass + Self.deliver(first, size)
        case .linkPacket, .resource:
            establishFirst + retryFirst + Self.pass + max(Self.deliver(first, size), Self.deliver(second, size))
        }
    }

    /// Reference's bound for a moved recipient (its host does not announce on connect): `stale`.
    func moved(_ size: AppSize) -> Double { stale(size) }

    /// Bob opens the app 3 s after the send: from then, the stale-route worst case.
    func woken(_ size: AppSize) -> Double { 3 + stale(size) }

    /// The node copy: handed off at the third counted attempt (`LXMFDelivery
    /// .propagationFallbackAfterAttempts`), each at most a retry wait (or an establishment timeout
    /// and a retry wait for links) and a pass apart, plus a 7 s path wait; then the upload to the node
    /// on the hub.
    func stored(_ size: AppSize) -> Double {
        let retry = max(retryFirst, retrySecond)
        let establish = max(establishFirst, establishSecond)
        let handoff: Double = switch size {
        case .tiny: 3 * (retry + Self.pass) + Self.pathWait
        case .linkPacket, .resource: 3 * (establish + retry + Self.pass) + Self.pathWait
        }
        return handoff + Self.deliver(.hub, size)
    }

    /// changeNetwork: the first (Wi-Fi) medium is cut at Alice. The hub socket dies by its user
    /// timeout (24 s, she wrote since) and redials 5 s later over cellular; a request made before
    /// that is lost, and the next one, at most a 7 s path wait later, is answered.
    func changeNetwork(_ size: AppSize) -> Double {
        let redial = Double(AppWorldTCP.userTimeout + 5) + Self.pathWait + Self.pass
        let recovery = second == .hub ? max(redial, staleRecovery(size)) : staleRecovery(size)
        return recovery + Self.deliver(second, size)
    }

    /// bobChangesNetwork: Bob is out of reach until his hub socket, idle, dies by its keepalive
    /// (29 s) and his app redials over cellular 5 s later; from then, the stale-route worst case.
    /// Asleep, his app closed the socket while it rode the Wi-Fi he left, so the hub learns of it
    /// only when its own end dies (24 or 29 s after the cut, `AppWorld.recordPush`) and pushes from
    /// then on: within the same 29 + 5 s.
    func bobChangesNetwork(_ size: AppSize) -> Double {
        Double(AppWorldTCP.keepaliveGivesUp + 5) + stale(size)
    }
}

// MARK: - Known issues

/// The clauses a cell checks, for wrapping one that fails as a known issue.
enum AppTransitionClause: String, Sendable {
    case outcome, inbox, medium, bound, requests, announces, bobAnnounces, spacing, pushed, pushProof, stored
    case storedOnce, collected, neverFailed, honest, reached, boundary, sendable
    /// Orphan rows: the previous run's "sending" row was resent at launch (rebuilt, new hash), with
    /// no chat open.
    case resent
    /// The unannounced relaunch variant: the route was replaced at the chat opening by Alice's one
    /// path request and a quiet answer on the second medium.
    case refresh
    /// A cell judged stored by timing: the node accepted a copy before anything was pushed.
    case order
    /// The reused-id row: no packet for Bob reached another peer's app.
    case misdelivered
    /// An orphan cell's set-up (the route's age, the database row at the kill, the reused id): its
    /// own clause, so a passing premise is never under a wrapped `boundary` (fix round 5).
    case premise
}

enum AppTransitionKnownIssues {
    /// (clause|cell description) → known issue id and whether it is intermittent. Filled from the
    /// matrix runs; progress.md has the ledger. IS-30 (83 clauses in the kill, quit and Carol-first
    /// orphan rows) is fixed in ReTiCA 842a968, and every one of those cells passes unwrapped
    /// (stale-route Task 11d); its text is kept below as the record. Likewise IS-33 (the `bound`
    /// clause of the 18 online lan → listener orphan cells, wrapped in the app final fix wave), fixed
    /// in ReTiCA cec186e (ruling S42); those cells pass unwrapped. Empty.
    static let table: [String: (id: String, intermittent: Bool)] = [:]

    static func issue(_ description: String, _ clause: AppTransitionClause) -> (text: String, intermittent: Bool)? {
        guard let entry = table["\(clause.rawValue)|\(description)"] else { return nil }
        return (texts[entry.id] ?? entry.id, entry.intermittent)
    }

    static let texts: [String: String] = [
        "IS-33": "IS-33 (FIXED in ReTiCA cec186e, ruling S42: a refused dial of a private, link-local or loopback address does not make the next dial avoid Wi-Fi, `DialRoute.isLocalAddress`; found in the app final fix wave, final review F-2): a refused dial over Wi-Fi makes ReTiCA's next dial avoid Wi-Fi (ReTiCA TCPConnection.swift:79-81, `endOfDial` :213-218, `prohibitedInterfaceTypes = [.wifi]` :123), so after Alice's app ends (quit or killed; her OS closes the listening port and Bob's dial is refused, ECONNREFUSED) Bob's iPhone makes its next dial of her LAN listener over cellular, which cannot reach a LAN address and waits out the 15 s connect timeout (:114); his next Wi-Fi dial is 25 s after the refusal, so Alice's relaunched app has its listener connection, and resends the orphan, 27 s after the relaunch: Delivered at +27 s against a 9 s bound (`upAfterLaunch(.listener)` 5 s + a pass). The message arrives, once. Reference redials on the same route every 5 s (RNS 1.6.0 TCPInterface.py:80 `RECONNECT_WAIT`, :253-277), so it would meet the bound. The product treated a LAN host that answered over Wi-Fi (a reset) as a Wi-Fi black hole; the fix keeps a LAN address's next dial on Wi-Fi, and the cells pass unwrapped.",
        "IS-30": "IS-30 (FIXED in ReTiCA 842a968: a restored route on a spawned interface it was not learned on is dropped at load and deleted from the store, `Transport.restoredRouteUsable`; ruling S26): after ANY Mac quit (`.terminating`, AppFeature.swift:1843-1851: no endpoint stop) as after a kill, a crash or a power loss, nothing culls the routes on spawned interfaces and removePaths never runs (the only `.endpoint(.stop)` is the person's Disconnect, AppFeature.swift:1944), so the relaunched app restores a route on a spawned interface that no longer exists (an AutoInterface peer `auto:`, an accepted listener connection `tcpserver:N`): ReTiCA Transport.swift:2804-2840 (`.destinationsLoaded` -> `restoreLearned`, :2852-2863) drops only expired, future-dated and superseded rows, never one whose interface is absent. The launch resend of an orphan (AppFeature.swift:2017-2021, :4560-4596) then sends on it with no Send gate and no chat-open path request: a tiny opportunistic copy is rediscovered only at its third attempt (Delivered 17-23 s after the relaunch against a 4-9 s bound), and where the `tcpserver:` id was reissued in the new process to another peer (Carol), the copy is handed to that peer; when her connection is the relaunched app's first interface and the second medium is the hub, a link-size orphan is never delivered at all (Not sent: the restored route on her live `tcpserver:1` carries Bob's newer listener announce, the hub answers each path request with its cached OLDER emission of Bob's announce, and the recency rule, Transport.swift `shouldReplace`, rejects it; the interface is live, so the stranded-route rule does not apply. The cause is the emission's age, not the hop count. Reference behaves the same on such a route, Transport.py:2545-2575, which is why it must never be restored). Reference RNS 1.6.0 loads the path table only with transport enabled and drops an entry whose receiving interface is absent (Transport.py:534-581; :555, :565, :581), so it would ask at once. Fixed as ruling S26 asked (stale-route Task 11d): restored routes on spawned interfaces are dropped at load; these cells pass unwrapped against the fixed snapshot.",
    ]
}

// MARK: - The scenario

@MainActor
enum AppTransitionScenario {
    struct Measured {
        /// No-fault runs: Alice's path requests for Bob and full announces, and Bob's full announces,
        /// from the fault point, after each virtual second (index = seconds since that point).
        var series: [(requests: Int, full: Int, bobFull: Int)] = []

        func at(_ seconds: Double) -> (requests: Int, full: Int, bobFull: Int) {
            guard !series.isEmpty else { return (0, 0, 0) }
            return series[min(series.count - 1, max(0, Int(seconds.rounded(.up))))]
        }

        var seconds: Int { max(0, series.count - 1) }
    }

    static var baselines: [String: Measured] = [:]

    /// The spacing rule's tolerance. Path requests are stamped with the virtual time the app wrote
    /// them (fix round 3, A), exact to the clock, so the old 1 s step tolerance would let a real gap
    /// of 6.0-7.0 s pass against a 7 s window (review fix round 3, F); this only absorbs rounding.
    static let stampEpsilon = 0.001

    static func check(_ condition: Bool, _ clause: AppTransitionClause, _ description: String,
                      _ comment: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        if let issue = AppTransitionKnownIssues.issue(description, clause) {
            withKnownIssue(Comment(rawValue: issue.text), isIntermittent: issue.intermittent) {
                #expect(condition, Comment(rawValue: comment()), sourceLocation: sourceLocation)
            }
        } else {
            #expect(condition, Comment(rawValue: comment()), sourceLocation: sourceLocation)
        }
        if !condition { AppRunRecord.line("FAIL \(clause.rawValue)|\(description)") }
    }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Let virtual time pass `step` seconds at a time until `done` holds, at most `seconds`; after
    /// `fineFor` seconds 5 s at a time (only a cell past its bound still waits there).
    @discardableResult
    static func wait(_ world: AppWorld, upTo seconds: Int, step: Int = 1, fineFor: Int = .max,
                     until done: () async throws -> Bool) async rethrows -> Bool {
        await world.settle()
        if try await done() { return true }
        var passed = 0
        while passed < seconds {
            let now = min(passed < fineFor ? step : max(step, 5), seconds - passed)
            await world.advance(seconds: now, step: now)
            passed += now
            if try await done() { return true }
        }
        return false
    }

    static func appMedium(_ route: Phone.RouteMedium?) -> AppMedium? {
        switch route {
        case .hub?: .hub
        case .lan?: .lan
        case .listener?: .listener
        case nil: nil
        }
    }

    /// The media of a cell: first and second, and the hub where the node must be reachable.
    static func media(_ cell: AppTransitionCell) -> Set<AppMedium> {
        var media: Set<AppMedium> = [cell.first, cell.second]
        if cell.recipient != .online { media.insert(.hub) }
        return media
    }

    /// The bitrate an interface of `medium` declares.
    static func bitrate(_ medium: AppMedium) -> Int {
        switch medium {
        case .hub, .listener: InterfaceProfile.tcp.bitrate
        case .lan: InterfaceProfile.auto.bitrate
        }
    }

    /// Reference's path-request window for these media (LXMRouter.py:1978-1988): no interface is
    /// under 2000 bit/s, so `path_request_wait()` = max(7, 2·MTU·8/lowest + 6) (RNS
    /// Transport.py:3550-3553), which is also a rediscovery's window (:2001-2005).
    static func referenceWindow(_ cell: AppTransitionCell) -> Double {
        let lowest = media(cell).map(bitrate).min() ?? InterfaceProfile.tcp.bitrate
        return max(7, 2 * Double(Packet.mtu * 8) / Double(lowest) + 6)
    }

    struct Network {
        let world: AppWorld
        let alice: Phone
        let bob: Phone
        let node: NodeHost?
        let timers: AppTransitionTimers
        /// A third phone dialing Alice's listener (the reused-id row only).
        var carol: Phone? = nil
    }

    /// The 2000 B message: a short text and a file of incompressible bytes, sized so that the
    /// message, packed as the app packs it (`AppFeature.outgoingFields`: the one file field, no
    /// name or photo), is 2000 bytes.
    static func resourceAttachment(from alice: Phone, to bob: Phone, text: String) -> Data {
        func incompressible(_ count: Int) -> Data {
            var x: UInt64 = 0x9E37_79B9_7F4A_7C15
            var bytes = [UInt8](repeating: 0, count: count)
            for i in 0..<count {
                x ^= x << 13
                x ^= x >> 7
                x ^= x << 17
                bytes[i] = UInt8(truncatingIfNeeded: x >> 24)
            }
            return Data(bytes)
        }
        func packed(_ n: Int) -> Int {
            LXMessage.create(source: alice.identity, destinationHash: bob.address, timestamp: AppWorld.base.timeIntervalSince1970,
                             title: Data(), content: Data(text.utf8),
                             fields: AttachmentWire.encodeFile(name: "f.bin", data: incompressible(n))).packed.count
        }
        var n = 1800
        while packed(n) < 2000 { n += 1 }
        return incompressible(n)
    }

    /// The text of a message of `size`, `tag` distinguishing it.
    static func text(_ size: AppSize, from alice: Phone, to bob: Phone, tag: String = "") -> String {
        switch size {
        case .tiny: "hi\(tag)"
        case .linkPacket: TextSize.text(packingTo: 431, from: alice, to: bob, tag: "m431\(tag) ")
        case .resource: "m2000\(tag)"
        }
    }

    /// Alice and Bob on the cell's media (or `mediaOverride`), launched and introduced, the chat
    /// open, a quiet minute, and Bob's announce on the first medium only. Nil (after recording why)
    /// when the premise fails.
    static func build(_ cell: AppTransitionCell, mediaOverride: Set<AppMedium>? = nil) async -> Network? {
        let world = AppWorld()
        let media = mediaOverride ?? media(cell)
        // Both apps use the node for a recipient who is not online, and in that cell's no-fault
        // baseline (`mediaOverride`), so the baseline counts what the node's presence costs too.
        let stored = cell.recipient != .online || mediaOverride != nil
        let alice = world.phone("alice", usesPropagationNode: stored, platform: .mac, pushRegistered: false,
                                periodicSync: false, onLAN: media.contains(.lan), onHub: media.contains(.hub),
                                listens: media.contains(.listener))
        let bob = world.phone("bob", usesPropagationNode: stored, platform: .iOS,
                              pushRegistered: cell.recipient == .asleepRegistered, periodicSync: false,
                              onLAN: media.contains(.lan), onHub: media.contains(.hub),
                              dialsListenerOf: media.contains(.listener) ? "alice" : nil)
        // The reused-id row: Carol's app dials Alice's listener too, launched after Bob, so in
        // Alice's first process Bob's connection is `tcpserver:1` and Carol's `tcpserver:2`.
        let carol = cell.transition.hasCarol
            ? world.phone("carol", usesPropagationNode: false, platform: .iOS, pushRegistered: false,
                          periodicSync: false, onLAN: false, onHub: false, dialsListenerOf: "alice")
            : nil
        let node = stored ? world.propagationNode() : nil
        let hub = world.hub()
        await hub.start()
        if let node { await node.start() }
        await alice.open()
        await bob.open()
        await alice.waitUntilLaunched()
        await bob.waitUntilLaunched()
        if let carol {
            await carol.open()
            await carol.waitUntilLaunched()
        }
        let introduced = await world.advance(upTo: 60) {
            guard await alice.knowsPath(to: bob.address), await bob.knowsPath(to: alice.address) else { return false }
            guard stored else { return true }
            guard await alice.knowsPath(to: world.propagationNodeAddress) else { return false }
            return await bob.knowsPath(to: world.propagationNodeAddress)
        }
        guard introduced else {
            Issue.record("premise: alice and bob (and the node) were not introduced within 60 s")
            await world.shutDown()
            return nil
        }
        if cell.recipient == .asleepRegistered {
            // The hub passes an announce on after a short random wait (as AppInterfaceSwitchingScenarioTests).
            await world.advance(seconds: 10)
            await bob.registerForPush(bindsPathResponses: false)
        }
        await alice.openChat(with: bob)
        await world.advance(seconds: 60, step: 5)

        if [.moved, .movedUnannounced].contains(cell.transition) {
            await world.take(bob, offOf: cell.second)
            await world.advance(seconds: 30, step: 5)
        }
        for id in bob.interfaces(on: cell.first) where bob.store.state.connectedInterfaces.contains(id) {
            await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
        }
        await wait(world, upTo: 15, until: { await alice.routeMedium(to: bob) == route(cell.first) })
        let route = appMedium(await alice.routeMedium(to: bob))
        guard route == cell.first else {
            Issue.record("premise: alice's route to bob is on \(route?.rawValue ?? "none") before the fault, not \(cell.first.rawValue)")
            await world.shutDown()
            return nil
        }
        var bitrates: [AppMedium: Int] = [:]
        for medium in AppTransitionMatrix.media {
            bitrates[medium] = alice.interfaces(on: medium).compactMap { alice.bitrate(of: $0) }.first ?? bitrate(medium)
        }
        return Network(world: world, alice: alice, bob: bob, node: node,
                       timers: AppTransitionTimers(first: cell.first, second: cell.second, bitrates: bitrates),
                       carol: carol)
    }

    static func route(_ medium: AppMedium) -> Phone.RouteMedium {
        switch medium {
        case .hub: .hub
        case .lan: .lan
        case .listener: .listener
        }
    }

    /// How long a no-fault baseline counts: past the longest span a cell measuring against it can
    /// have. Online: the slowest setup (35 s), twice the largest bound, the 90 s once-window; with
    /// the hub for the node: an asleep cell's collection and an off cell's watch window too.
    static func baselineSeconds(_ timers: AppTransitionTimers, withNode: Bool) -> Int {
        let largest = [timers.stale(.resource), timers.comesBack(.resource), timers.changeNetwork(.resource),
                       timers.bobChangesNetwork(.resource)].max() ?? 0
        return withNode ? 900 : min(3600, 35 + Int(largest * 2) + 120 + 100)
    }

    /// The bound for this cell (see `AppTransitionTimers`), as the library's `bound`.
    static func bound(_ cell: AppTransitionCell, _ timers: AppTransitionTimers) -> Double {
        let spawned: Set<AppMedium> = [.lan, .listener]
        let transition = cell.transition
        if cell.recipient == .asleepRegistered, [.senderComesBack, .senderFlapping].contains(transition) {
            // Bob is asleep, so not on the first medium when Alice's interface comes back: the copy
            // reaches the hub only once Alice holds the hub's route.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        }
        switch transition {
        case .take, .senderRelaunchesBeforeFlush, .senderRelaunchesAfterFlush, .senderRelaunchesUnannounced:
            // A relaunch row sends after the relaunch, from the state the take left.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        case .silentRecently: return timers.stale(cell.size)
        case .flapping, .senderFlapping:
            // Reference reaches the second by rediscovery whatever the first does; the message may
            // also go on the first in an on window (both deliver in one pass here).
            return timers.stale(cell.size) - AppTransitionTimers.deliver(cell.second, cell.size)
                + max(AppTransitionTimers.deliver(cell.first, cell.size), AppTransitionTimers.deliver(cell.second, cell.size))
        case .silentLongAgo, .silentLongAgoUnannounced:
            // Past the timeout a spawned interface at Alice is gone (LAN eviction, the accepted
            // connection's keepalive) and its route culled; her hub socket is fine: the route is stale.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        case .moved, .movedUnannounced: return timers.moved(cell.size)
        case .comesBack: return timers.comesBack(cell.size)
        case .senderComesBack:
            return timers.comesBack(cell.size) - AppTransitionTimers.deliver(cell.first, cell.size)
                + max(AppTransitionTimers.deliver(cell.first, cell.size), AppTransitionTimers.deliver(cell.second, cell.size))
        case .changeNetwork: return timers.changeNetwork(cell.size)
        case .bobChangesNetwork: return timers.bobChangesNetwork(cell.size)
        case .listenerOff, .listenerPortChanged, .bobDisablesEntry, .hubEntryDisabled, .autoInterfaceOff:
            // Each switch removes the first medium's interfaces at Alice (a stopped listener's
            // connections, a FIN from Bob's removed slot, a removed hub slot, removed LAN peers), so
            // its routes are culled before the send.
            return timers.culled(cell.size)
        case .bobWakesMidSend: return timers.woken(cell.size)
        case .orphanKilledCarolFirst:
            // Counted from when the second medium is back. Its first path request went out at the
            // resend, on Carol's connection while the second carried nothing, so it is lost; the
            // next is reference's: a link-size copy asks again a path wait later (7 s), an
            // opportunistic one makes its one pathless try then and asks again a retry wait
            // after that (LXMRouter.py:1776-1781, :2737-2741, `MAX_PATHLESS_TRIES` = 1).
            return timers.lostFirstRequest(cell.size)
        case .orphanResentBeforeFlush, .orphanResentAfterFlush,
             .orphanKilledBeforeFlush, .orphanKilledAfterFlush, .orphanKilledReusedConn,
             .orphanQuitBeforeFlush, .orphanQuitAfterFlush:
            // Counted from the relaunch: the first interface up (the resend's trigger), then a send
            // with no path (the cull deleted its row; after a kill, reference drops a loaded path
            // whose interface is absent, RNS 1.6.0 Transport.py:555, :565, :581), which asks at once.
            return AppTransitionTimers.upAfterLaunch(cell.second) + timers.culled(cell.size)
        }
    }

    /// Whether the push hub can push a packet for an asleep, registered Bob before Alice's copy is
    /// handed to the node, judged at the send from the timing of both:
    ///  - the earliest push (`AppWorld.earliestPush`): at once when Bob's close reached the hub, else
    ///    when the hub's end of his socket can first die, 24 s after the cut (`recordPush`; the real
    ///    hub's end dies later still, the user timeout counting from its first unacknowledged write);
    ///  - the earliest hand-off: at the third attempt, two reference retry waits after the send
    ///    (`AppTransitionTimers.referenceHandoffAttempt`, `referenceRetryWait`: the cell's own
    ///    expectation, not the product's `LXMFDelivery` constants, so a change of the app's
    ///    fallback policy fails the cell rather than moving its judgement).
    /// When no push can come first, the cell is judged as a stored cell, and the judgement is checked
    /// against what happened: the node's first accept must come before any packet push (`order`).
    /// Both sides here are lower bounds, so the check is what makes the judgement safe. This depends on the push hub
    /// running its store watcher (`propagation_store` configured, rns-push interface.py:397-399,
    /// dispatcher.py:71-92) beside a node on the hub, read from source and not checked on the
    /// deployment; and reference LXMF has no automatic propagation fallback at all
    /// (`MAX_DELIVERY_ATTEMPTS = 5`, LXMRouter.py:30): a reference client keeps sending directly and
    /// would reach Bob by push once the hub's end is dormant, about 30 s after the cut.
    static func pushCanPrecedeHandoff(_ world: AppWorld, _ bob: Phone, _ timers: AppTransitionTimers,
                                      sentAt: Duration) -> Bool {
        guard let push = world.earliestPush(for: bob) else { return true }
        let handoff = sentAt + .seconds(Double(AppTransitionTimers.referenceHandoffAttempt - 1)
                                         * AppTransitionTimers.referenceRetryWait)
        return push < handoff
    }

    /// The bound for a message that ends on the node.
    static func storedBound(_ cell: AppTransitionCell, _ timers: AppTransitionTimers) -> Double {
        if cell.transition == .changeNetwork, cell.first == .hub {
            // The node is behind the hub slot that must first die and redial.
            return max(timers.stored(cell.size), timers.changeNetwork(cell.size))
        }
        if cell.transition == .bobChangesNetwork { return max(timers.stored(cell.size), bound(cell, timers)) }
        return timers.stored(cell.size)
    }

    /// Alice's row as the chat shows it.
    static func label(_ status: String?) -> String { status.map { MessageStatusLabel.text(for: $0) } ?? "no row" }

    static func only(_ description: String) -> Bool {
        guard let only = ProcessInfo.processInfo.environment["T8A_ONLY"] else { return true }
        return only.split(separator: ";").contains { $0 == description }
    }

    /// The no-fault measurements for this cell's pair, size and media, measured once per process.
    static func baseline(for cell: AppTransitionCell) async throws -> Measured? {
        let withNode = cell.recipient != .online
        let key = "\(cell.first.rawValue)|\(cell.second.rawValue)|\(cell.size.rawValue)|\(withNode)"
        if let known = baselines[key] { return known }
        let probe = AppTransitionCell(first: cell.first, second: cell.second, transition: .silentRecently,
                                      recipient: .online, size: cell.size)
        let measured = try await run(probe, fault: false, mediaOverride: withNode ? media(cell) : nil)
        if let measured { baselines[key] = measured }
        return measured
    }

    /// Run one cell. `fault: false` runs it with no transition and returns its measurements (the
    /// cost guard's baseline; Bob online), over `mediaOverride` when given.
    @discardableResult
    static func run(_ cell: AppTransitionCell, fault: Bool = true, mediaOverride: Set<AppMedium>? = nil) async throws -> Measured? {
        if fault, !only(cell.testDescription) { return nil }
        guard let net = await build(cell, mediaOverride: mediaOverride) else { return nil }
        let (world, alice, bob, node, timers) = (net.world, net.alice, net.bob, net.node, net.timers)
        let first = cell.first, second = cell.second
        let description = cell.testDescription
        var kind = AppTransitionMatrix.kind(cell)
        let faultAt = world.elapsed
        let wallStart = ContinuousClock.now
        defer { print("WALL \(fault ? "" : "baseline ")\(description) \(ContinuousClock.now - wallStart)") }
        func calm(_ seconds: Int, coarse: Int) async {
            var left = seconds
            while left > 0 {
                let size = min(left, Self.seconds(world.elapsed - faultAt) < 240 ? 5 : coarse)
                await world.advance(seconds: size, step: size)
                left -= size
            }
        }
        func onceWindow() async { await calm(90, coarse: 15) }
        let control = world.controlMark(of: alice)
        let bobControl = world.controlMark(of: bob)
        let ups0 = world.interfaceUps(of: alice)
        let bobUps0 = world.interfaceUps(of: bob)

        if !fault {
            let seconds = baselineSeconds(timers, withNode: mediaOverride != nil)
            var series: [(requests: Int, full: Int, bobFull: Int)] = []
            func sample() {
                series.append((world.pathRequests(by: alice, for: bob.address, since: control).count,
                               world.fullAnnounces(by: alice, since: control),
                               world.fullAnnounces(by: bob, since: bobControl)))
            }
            sample()
            for _ in 0..<(seconds / 5 + 1) {
                await world.advance(seconds: 5, step: 5)
                for _ in 0..<5 { sample() }
            }
            await world.shutDown()
            return Measured(series: series)
        }

        if cell.transition.family == .orphan {
            try await runOrphan(cell, net)
            return nil
        }

        // The 2000 B message's file, picked before the fault (the composer holds it); after the
        // relaunch for a relaunch row (a new process has an empty composer).
        let text = text(cell.size, from: alice, to: bob)
        if cell.size == .resource, cell.transition.family != .relaunch {
            await alice.attach(resourceAttachment(from: alice, to: bob, text: text), kind: AttachmentKind.file, name: "f.bin")
        }

        // The transition, up to the send.
        switch cell.transition {
        case .orphanResentBeforeFlush, .orphanResentAfterFlush, .orphanKilledBeforeFlush, .orphanKilledAfterFlush,
             .orphanKilledReusedConn, .orphanKilledCarolFirst, .orphanQuitBeforeFlush, .orphanQuitAfterFlush:
            break  // `runOrphan`, above
        case .changeNetwork: world.changeNetwork(alice)
        case .bobChangesNetwork: world.changeNetwork(bob)
        case .take: await world.take(alice, offOf: first)
        case .silentRecently, .comesBack, .flapping, .bobWakesMidSend: world.silence(bob, on: first)
        case .silentLongAgo, .silentLongAgoUnannounced:
            if cell.transition == .silentLongAgoUnannounced { world.suppressFullAnnounces(of: bob, on: second, quietToo: true) }
            world.silence(bob, on: first)
            await world.advance(seconds: AppWorld.silentLifetime(first).goneBy + 5, step: 5)
        case .moved, .movedUnannounced:
            if cell.transition == .movedUnannounced { world.suppressFullAnnounces(of: bob, on: second, quietToo: true) }
            await world.putBack(bob, onto: second)
            await world.advance(seconds: 10, step: 5)
            await world.take(bob, offOf: first)
            await world.advance(seconds: 2)
        case .senderComesBack, .senderFlapping: await world.take(alice, offOf: first)
        case .listenerOff:
            // Settings › Direct Connections; the switch applies when the app next becomes active.
            await alice.store.send(.binding(.set(\.listenEnabled, false)))
            await alice.foreground()
        case .listenerPortChanged:
            await alice.store.send(.binding(.set(\.listenPort, 4343)))
            await alice.foreground()
        case .bobDisablesEntry:
            await bob.store.send(.setNodeEnabled(id: Phone.listenerEntry(host: alice.name).id, enabled: false))
            await world.settle()
        case .hubEntryDisabled:
            await alice.store.send(.setNodeEnabled(id: Phone.hubEntry.id, enabled: false))
            await world.settle()
        case .autoInterfaceOff:
            await alice.store.send(.binding(.set(\.autoInterfaceEnabled, false)))
            await world.settle()
        case .senderRelaunchesBeforeFlush, .senderRelaunchesAfterFlush, .senderRelaunchesUnannounced:
            // The unannounced variant is the after-flush row with every announce of Bob's on the
            // second medium lost, quiet ones too, from before the cut until Alice opens the chat
            // (his re-announce to her relaunched app and his answers are lost), and his full ones
            // until the end: her chat-open path request, answered by Bob or the hub's cache, is then
            // the only thing that can give her a route (review fix round 3, B).
            let unannounced = cell.transition == .senderRelaunchesUnannounced
            let afterFlush = cell.transition != .senderRelaunchesBeforeFlush
            let flush = seconds(DestinationStoreTuning().flushInterval)
            if afterFlush { await world.advance(seconds: Int(flush) + 8, step: 1) }
            if unannounced { world.suppressFullAnnounces(of: bob, on: second, quietToo: true) }
            let age = alice.routeLearnedAt(to: bob).map { world.now.timeIntervalSince($0) } ?? -1
            check(afterFlush ? age > flush : (age >= 0 && age < flush), .boundary, description,
                  "premise: alice's route was learned \(String(format: "%.1f", age)) s before the cut, \(afterFlush ? "after" : "before") the \(flush) s flush")
            await world.take(alice, offOf: first)
            await world.advance(seconds: Int(flush) + 3, step: 1)
            let stored = await alice.storedRouteMedium(to: bob)
            let storedText = stored.map { $0?.rawValue ?? "other" } ?? "none"
            if first == .hub {
                // A TCP client keeps its routes across a drop (it reconnects under its id).
                check(stored == .some(.hub), .boundary, description,
                      "before the quit alice's database still holds the kept hub route: \(storedText)")
            } else {
                check(stored != .some(first), .boundary, description,
                      "before the quit alice's database no longer holds the culled \(first.rawValue) route: \(storedText)")
            }
            await alice.quit()
            await world.advance(seconds: 5, step: 5)
            alice.startNewProcess()
            await alice.open()
            await alice.waitUntilLaunched()
            // What the launched process holds: its rows loaded (a path on an interface that is not
            // up is not kept), and whatever Bob's reconnect announced since.
            let relaunched = appMedium(await alice.routeMedium(to: bob))
            // `boundary` carries the app's GRDB `removePaths` (the culled route's row leaving the
            // database). Traced (fix round 3, RELAUNCH lines under `T8A_NO_REMOVEPATHS`): the
            // relaunched app then loads the culled route, but it does not enable Send (`sendable
            // false` at launch: the interface it names is not up), and when the chat opens, with no
            // virtual time passing, a newer path replaces it: the answer to Alice's own chat-open
            // path request (from the hub's cache, or from Bob on the LAN), or, toward her listener,
            // Bob's quiet re-announce on his redial of it. The unannounced variant removes Bob's
            // part; see the header for what it shows.
            if first != .hub {
                check(relaunched != first, .boundary, description,
                      "the relaunched app's route to bob is not on the culled \(first.rawValue): \(relaunched?.rawValue ?? "none")")
            }
            let launchedAt = world.elapsed
            let launchControl = world.controlMark(of: alice)
            let sendableAtLaunch = alice.store.state.reachablePeers.contains(bob.address.hexString)
            if unannounced {
                check(relaunched != second, .boundary, description,
                      "premise: nothing of bob's gave the relaunched app a route on the \(second.rawValue): \(relaunched?.rawValue ?? "none")")
                world.allowPathResponses(of: bob, on: second)
            }
            await alice.openChat(with: bob, requireSend: false)
            // What replaced the launch route: Alice's path requests for Bob since the launch, and
            // every announce of Bob's that reached her since (quiet = a path response, from Bob or
            // from the hub's cache), with medium and seconds since the launch.
            let relaunchRequests = world.pathRequests(by: alice, for: bob.address, since: launchControl)
                .map { String(format: "%.0f", seconds($0 - launchedAt)) }
            let heard = world.announcesHeard(by: alice, of: bob.address, since: launchedAt)
                .map { "\($0.quiet ? "quiet" : "full") \($0.medium.rawValue)@\(String(format: "%.0f", seconds($0.at - launchedAt)))" }
            let routeNow = appMedium(await alice.routeMedium(to: bob))
            print("RELAUNCH \(description) age \(String(format: "%.1f", age)) stored \(storedText) at launch \(relaunched?.rawValue ?? "none") sendable \(sendableAtLaunch) now \(routeNow?.rawValue ?? "none") after \(String(format: "%.0f", seconds(world.elapsed - launchedAt))) s; requests [\(relaunchRequests.joined(separator: " "))] heard [\(heard.joined(separator: ", "))]")
            if unannounced {
                // With Bob's own announces lost, the one mechanism left is Alice's: the chat opening
                // asks for his path once (`pathRequestIfUnreachable`, AppFeature.swift:776-780), and
                // the answer, a quiet announce on the second medium (from Bob, or from the hub's
                // cache), puts the route there, with no time passing (traced in fix round 3; asserted
                // since review fix round 3, B).
                let requestOffsets = world.pathRequests(by: alice, for: bob.address, since: launchControl)
                    .map { seconds($0 - launchedAt) }
                let quietOnSecond = world.announcesHeard(by: alice, of: bob.address, since: launchedAt)
                    .filter { $0.quiet && $0.medium == second }.map { seconds($0.at - launchedAt) }
                check(requestOffsets.count == 1 && requestOffsets[0] < 1 && quietOnSecond.contains { $0 < 1 }
                      && routeNow == second, .refresh, description,
                      "the chat opening replaced the route: one path request at it (\(requestOffsets.map { String(format: "%.1f", $0) })), a quiet answer on the \(second.rawValue) within 1 s (\(quietOnSecond.map { String(format: "%.1f", $0) })), the route now on the \(second.rawValue) (\(routeNow?.rawValue ?? "none"))")
            }
            if cell.size == .resource {
                await alice.attach(resourceAttachment(from: alice, to: bob, text: text), kind: AttachmentKind.file, name: "f.bin")
            }
        }
        switch cell.recipient {
        case .online: break
        case .asleepRegistered, .asleepUnregistered:
            await bob.background()
            let closed = await world.advance(upTo: 10) { !bob.hubSocketOpen }
            if !closed { print("NOTE \(description) bob's hub socket still open 10 s after the background") }
        case .off: await bob.quit()
        }

        // The send. A person can send only while the chat's Send button is enabled.
        let sendable = alice.store.state.reachablePeers.contains(bob.address.hexString)
        check(sendable, .sendable, description, "alice's Send button is enabled for bob")
        guard sendable else {
            await world.shutDown()
            return nil
        }
        let routeAtSend = appMedium(await alice.routeMedium(to: bob))
        if [.silentLongAgoUnannounced, .movedUnannounced].contains(cell.transition) {
            // From the send on, Bob's answers to Alice's path requests go; his full announces stay lost.
            check(routeAtSend != second, .boundary, description,
                  "premise: nothing of bob's moved alice's route onto the \(second.rawValue) before the send: \(routeAtSend?.rawValue ?? "none")")
            world.allowPathResponses(of: bob, on: second)
        }
        let mark = world.arrivalMark(of: bob)
        let start = world.elapsed
        let hash = try await alice.send(text, to: bob)
        var storedByTiming = false
        if kind == .pushed, !pushCanPrecedeHandoff(world, bob, timers, sentAt: start) {
            // Judged as a stored cell, as the 431 and 2000 B ones (review fix round 3, D), and the
            // judgement checked against the observed order below (`order`).
            print("KIND \(cell.testDescription) stored: no push can come before the node hand-off")
            kind = .stored
            storedByTiming = true
        }
        let bound = bound(cell, timers)
        let storedBound = storedBound(cell, timers)
        let waitCap = min(3600, Int(max(bound, kind == .online ? 0 : storedBound) * 2) + 120)
        let step = 1
        let resolution = Double(step)
        let fineFor = Int(max(bound, storedBound)) + step + 2
        func since(_ d: Duration) -> Double { seconds(d - start) }
        var confirmedAt: Duration?
        var storedAt: Duration?
        var failedSeen = false
        var pushedAt: Duration?
        var requestTimes: [Duration] = []
        // The most copies for Bob the node held at once, and every copy it ever accepted for him
        // (a collected copy is purged from it).
        var mostHeld = 0
        var accepted: Set<String> = []
        func note() async throws {
            if let node {
                let entries = node.store.state.pn.store.entries(forDestination: bob.address)
                mostHeld = max(mostHeld, entries.count)
                accepted.formUnion(entries.map(\.transientId.hexString))
            }
            let status = try await alice.status(of: hash)
            if status == MessageStatus.failed { failedSeen = true }
            if storedAt == nil, status == MessageStatus.propagated { storedAt = world.elapsed }
            if pushedAt == nil, cell.recipient == .asleepRegistered, !world.pushesWaiting(for: bob).isEmpty {
                pushedAt = world.elapsed
            }
            guard confirmedAt == nil, status == MessageStatus.delivered else { return }
            confirmedAt = world.elapsed
            requestTimes = world.pathRequests(by: alice, for: bob.address, since: control)
        }
        // Registered and asleep: the extension proves a pushed copy the moment it is pushed.
        var confirmedByPush: Bool?
        var proofsSent = 0
        func observe() async throws {
            try await note()
            guard kind == .pushed, pushedAt != nil, confirmedByPush == nil else { return }
            proofsSent = await bob.deliverWaitingPushes().count
            // No virtual time passes: Delivered now follows the pushed copy's proof.
            confirmedByPush = try await alice.status(of: hash) == MessageStatus.delivered
            try await note()
        }
        if cell.transition == .comesBack {
            await world.advance(seconds: 3)
            try await observe()
            world.restore(bob, on: first)
        }
        if cell.transition == .senderComesBack {
            await world.advance(seconds: 3)
            try await observe()
            await world.putBack(alice, onto: first)
        }
        if cell.transition == .bobWakesMidSend {
            await world.advance(seconds: 3)
            try await observe()
            await bob.foreground()
        }
        if cell.transition == .flapping || cell.transition == .senderFlapping {
            let senderSide = cell.transition == .senderFlapping
            for tick in 0..<60 {
                if tick > 0, tick % 10 == 0 {
                    let off = (tick / 10) % 2 == 0
                    switch (senderSide, off) {
                    case (false, true): world.silence(bob, on: first)
                    case (false, false): world.restore(bob, on: first)
                    case (true, true): await world.take(alice, offOf: first)
                    case (true, false): await world.putBack(alice, onto: first)
                    }
                }
                await world.advance(seconds: 1)
                try await observe()
            }
            if senderSide {
                if alice.connectedInterfaces(on: first).isEmpty { await world.putBack(alice, onto: first) }
            } else {
                world.restore(bob, on: first)
            }
        }

        /// What both apps spent from the fault to now, against the same pair and media with no fault.
        /// `took`: from the send to the decision the guard allows requests for; `attempts`: further
        /// requests allowed (a delivery copy that keeps trying beside the node copy).
        func costGuard(took: Double?, attempts: Int) async throws {
            let span = seconds(world.elapsed - faultAt)
            let requests = world.pathRequests(by: alice, for: bob.address, since: control)
            let full = world.fullAnnounces(by: alice, since: control)
            let ups = world.interfaceUps(of: alice) - ups0
            let bobFull = world.fullAnnounces(by: bob, since: bobControl)
            let bobUps = world.interfaceUps(of: bob) - bobUps0
            let window = referenceWindow(cell)
            print("GUARD \(description) span \(Int(span)) requests \(requests.count) at \(requests.map { Int(since($0)) }) full \(full) ups \(ups) bobFull \(bobFull) bobUps \(bobUps)")
            if let baseline = try await baseline(for: cell) {
                if Int(span.rounded(.up)) > baseline.seconds {
                    print("NOTE \(description) span \(Int(span)) s outruns the \(baseline.seconds) s baseline")
                }
                let base = baseline.at(span)
                if let took {
                    let allowed = base.requests + Int(took / window) + 1 + attempts
                    check(requests.count <= allowed, .requests, description,
                          "path requests for bob over \(Int(span)) s: \(requests.count) ≤ no-fault \(base.requests) + ⌊\(Int(took))/\(String(format: "%.1f", window))⌋ + 1 + \(attempts) = \(allowed)")
                }
                check(full <= base.full + ups, .announces, description,
                      "alice's full announces over \(Int(span)) s: \(full) ≤ no-fault \(base.full) + \(ups) of her interface ups")
                check(bobFull <= base.bobFull + bobUps, .bobAnnounces, description,
                      "bob's full announces over \(Int(span)) s: \(bobFull) ≤ no-fault \(base.bobFull) + \(bobUps) of his interface ups")
            }
            let gaps = zip(requests.dropFirst(), requests).map { seconds($0 - $1) }
            check(gaps.allSatisfy { $0 + stampEpsilon >= window }, .spacing, description,
                  "consecutive path requests for bob at least \(String(format: "%.1f", window)) s apart: gaps \(gaps.map { Int($0) }) at \(requests.map { Int(since($0)) }) s")
        }
        func trace() -> String {
            let announces = world.fullAnnounceTimes(by: bob, since: bobControl)
                .map { "\($0.medium.rawValue)@\(Int(seconds($0.at - start)))" }
            // Each announce frame of Bob's the suppression lost: quiet (PATH_RESPONSE) or full, its
            // medium, and when, in seconds from the send (negative: before it).
            let suppressed = world.suppressedAnnounceFrames(of: bob)
                .map { "\($0.quiet ? "quiet" : "full") \($0.medium.rawValue)@\(Int(seconds($0.at - start).rounded(.down)))" }
            return "routeAtSend \(routeAtSend?.rawValue ?? "none") bobFull [\(announces.joined(separator: " "))] suppressed \(suppressed.count) [\(suppressed.joined(separator: ", "))]"
        }
        /// Alice's row said Stored for pickup only at or after the node's first accept for Bob. When
        /// her row FIRST said it is the app's own commit of that status (`Phone.statusChanges`), not
        /// a sample between steps; the accept is the node entry's `receivedAt`, seen at every pass
        /// (`AppWorld.firstNodeAccept`), so a copy collected within one step still counts.
        func checkStoredOnlyOnceAccepted() {
            let firstStored = alice.statusChanges(of: hash).first { $0.status == MessageStatus.propagated }?.at
            let accept = world.firstNodeAccept(for: bob)
            let early = firstStored.map { said in
                accept.map { AppWorld.base.addingTimeInterval(seconds(said)) < $0 } ?? true
            } ?? false
            check(!early, .honest, description,
                  "alice's row said Stored for pickup only once the node had accepted it: said at \(firstStored.map { String(format: "%.1f", seconds($0 - start)) } ?? "never") s, first accept at \(accept.map { String(format: "%.1f", $0.timeIntervalSince(AppWorld.base) - seconds(start)) } ?? "never") s")
        }
        let attemptsAllowance = LXMFDelivery.opportunisticAttemptLimit

        switch kind {
        case .online, .woken:
            let decided = try await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                try await note()
                let status = try await alice.status(of: hash)
                return status == MessageStatus.delivered || status == MessageStatus.failed
            })
            try await note()
            let took = decided ? confirmedAt.map(since) : nil
            let media = world.arrivalMedia(of: bob, since: mark)
            await onceWindow()
            let status = try await alice.status(of: hash)
            let rows = try await bob.rows(withBody: text).count
            print("CELL \(description) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) row \(label(status)) failedSeen \(failedSeen) media \(media.map(\.rawValue).sorted()) rows \(rows) requests \(requestTimes.count) at \(requestTimes.map { Int(since($0)) }) \(trace())")
            check(status == MessageStatus.delivered && !failedSeen, .outcome, description,
                  "alice's row says Delivered and never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
            check(rows == 1, .inbox, description, "bob's chat shows it once: \(rows)")
            let expected: String
            let mediaOK: Bool
            switch cell.transition {
            case .comesBack, .flapping, .senderComesBack, .senderFlapping:
                expected = "the first or the second (\(first.rawValue), \(second.rawValue))"
                mediaOK = !media.isEmpty && media.isSubset(of: [first, second])
            default:
                expected = "{\(second.rawValue)}"
                mediaOK = media == [second]
            }
            check(mediaOK, .medium, description, "it reached bob's app by \(expected): \(media.map(\.rawValue).sorted())")
            check((took ?? .infinity) - resolution <= bound, .bound, description,
                  "Delivered within \(String(format: "%.1f", bound)) s of the send: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            try await costGuard(took: took, attempts: 0)
            await world.shutDown()
            return nil

        case .pushed:
            try await observe()
            var waited = 0
            while pushedAt == nil, waited < waitCap {
                let size = waited < fineFor ? step : max(step, 5)
                await world.advance(seconds: size, step: size)
                waited += size
                try await observe()
            }
            let took = pushedAt.map(since)
            print("CELL \(description) pushed \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) row \(label(try await alice.status(of: hash))) byPush \(String(describing: confirmedByPush)) proofs \(proofsSent) \(trace())")
            check(pushedAt != nil, .pushed, description, "the hub pushed a packet for bob")
            check((took ?? .infinity) - resolution <= bound, .bound, description,
                  "pushed within \(String(format: "%.1f", bound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            check(confirmedByPush == true, .pushProof, description,
                  "alice's row says Delivered by the extension's proof of the pushed copy, before any retry: \(String(describing: confirmedByPush))")
            // The woken app takes the pushed copy in, with no virtual time passing.
            await bob.pushWake()
            let byPush = try await bob.rows(withBody: text).count
            await onceWindow()
            let rows = try await bob.rows(withBody: text).count
            let status = try await alice.status(of: hash)
            check(byPush == 1, .medium, description, "bob's woken app shows the pushed copy before any time passes: \(byPush)")
            check(rows == 1, .inbox, description, "once: \(rows)")
            check(status == MessageStatus.delivered && !failedSeen, .outcome, description,
                  "alice's row says Delivered, never Not sent: \(label(status)), Not sent seen \(failedSeen)")
            try await costGuard(took: took, attempts: 0)
            await world.shutDown()
            return nil

        case .stored:
            let node = node!
            let decided = try await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                try await note()
                let status = try await alice.status(of: hash)
                return status == MessageStatus.propagated || status == MessageStatus.delivered || status == MessageStatus.failed
            })
            try await note()
            let took = decided ? storedAt.map(since) : nil
            let held = node.store.state.pn.store.entries(forDestination: bob.address).count
            let decision = try await alice.status(of: hash)
            print("CELL \(description) stored \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", storedBound)) row \(label(decision)) held \(held) \(trace())")
            check(took != nil, .stored, description, "alice's row says Stored for pickup: \(label(decision))")
            check((took ?? .infinity) - resolution <= storedBound, .bound, description,
                  "stored within \(String(format: "%.1f", storedBound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            if cell.recipient == .off {
                // Past the delivery copy's last attempt (six opportunistic attempts, five links).
                let watch = Int(6 * (max(timers.retryFirst, timers.retrySecond) + max(timers.establishFirst, timers.establishSecond)
                                     + AppTransitionTimers.pass)) + 60
                await calm(watch, coarse: 60)
                try await note()
                let status = try await alice.status(of: hash)
                let held = node.store.state.pn.store.entries(forDestination: bob.address).count
                check(!failedSeen && status == MessageStatus.propagated, .neverFailed, description,
                      "alice's row still says Stored for pickup and never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
                check(held == 1 && accepted.count == 1, .storedOnce, description,
                      "the node accepted one copy for bob and holds it: accepted \(accepted.count), holds \(held)")
            } else {
                await bob.foreground()
                let collected = try await wait(world, upTo: 900, fineFor: 120, until: {
                    try await bob.rows(withBody: text).count >= 1
                })
                await onceWindow()
                try await note()
                let rows = try await bob.rows(withBody: text)
                let status = try await alice.status(of: hash)
                // A registered Bob's "propagated" push can wake him and collect the copy within the
                // pass that stored it, before the node is sampled: count what he downloaded too.
                let downloads = try await bob.downloadedTransientIds()
                let copies = Set(accepted.map { $0.lowercased() }).union(downloads.map { $0.lowercased() })
                print("CELL \(description) collected \(collected) rows \(rows.count) arrival \(rows.map(\.arrivalMethod)) row \(label(status)) mostHeld \(mostHeld) accepted \(accepted.count) downloads \(downloads.count)")
                check(collected, .collected, description, "bob's chat shows it after he opens the app")
                check(rows.count == 1, .inbox, description, "once: \(rows.count)")
                check(!failedSeen && status != MessageStatus.failed, .neverFailed, description,
                      "alice's row never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
                check(copies.count == 1 && mostHeld <= 1, .storedOnce, description,
                      "the node accepted one copy for bob (accepted or downloaded: \(copies.count)), at most one held at a time (\(mostHeld))")
            }
            checkStoredOnlyOnceAccepted()
            if storedByTiming {
                // The judgement's two sides are lower bounds: if a packet push in fact came first,
                // the stored branch would never run the extension and the push path would go
                // unexercised (review fix round 3, D). So the order is asserted as observed.
                let accept = world.firstNodeAccept(for: bob)
                let push = world.firstPacketPush(for: bob)
                let pushDate = push.map { AppWorld.base.addingTimeInterval(seconds($0)) }
                check(accept != nil && (pushDate == nil || accept! < pushDate!), .order, description,
                      "judged stored by timing: the node accepted a copy before any packet was pushed: first accept at \(accept.map { String(format: "%.1f", $0.timeIntervalSince(AppWorld.base) - seconds(start)) } ?? "never") s, first push at \(push.map { String(format: "%.1f", seconds($0 - start)) } ?? "never") s")
            }
            try await costGuard(took: took, attempts: attemptsAllowance)
            await world.shutDown()
            return nil

        case .honest:
            // The node is out of reach: whatever the row ends as, it must be true.
            let decided = try await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                try await note()
                let status = try await alice.status(of: hash)
                return status == MessageStatus.propagated || status == MessageStatus.delivered || status == MessageStatus.failed
            })
            try await note()
            let decisionTook = decided ? seconds(world.elapsed - start) : nil
            let atDecision = try await alice.status(of: hash)
            if cell.recipient.asleep { await bob.foreground() }
            // Past the delivery copy's last attempt, as an off stored cell.
            let watch = Int(6 * (max(timers.retryFirst, timers.retrySecond) + max(timers.establishFirst, timers.establishSecond)
                                 + AppTransitionTimers.pass)) + 60
            await calm(watch, coarse: 15)
            try await note()
            let status = try await alice.status(of: hash)
            let rows = cell.recipient == .off ? 0 : try await bob.rows(withBody: text).count
            let media = world.arrivalMedia(of: bob, since: mark)
            print("CELL \(description) decided \(decisionTook.map { String(format: "%.1f", $0) } ?? "never") at \(label(atDecision)) row \(label(status)) failedSeen \(failedSeen) storedSeen \(storedAt != nil) accepted \(accepted.count) rows \(rows) media \(media.map(\.rawValue).sorted()) \(trace())")
            check(status != MessageStatus.delivered || rows == 1, .honest, description,
                  "alice's row says Delivered only if bob's chat shows it: \(label(status)), bob shows \(rows)")
            checkStoredOnlyOnceAccepted()
            // Bob off: he never comes back, so his chat is never read (`rows` is 0) and these two
            // would hold by construction; they are checked only where he wakes.
            if cell.recipient != .off {
                check(!(failedSeen && rows > 0), .honest, description,
                      "alice's row said Not sent only while bob does not have it: bob shows \(rows)")
                check(rows <= 1, .inbox, description, "bob's chat never shows it twice: \(rows)")
            }
            if cell.recipient.asleep, atDecision != MessageStatus.failed, atDecision != MessageStatus.propagated {
                check(rows == 1, .reached, description,
                      "alice was still sending when bob woke (\(label(atDecision))), so he shows it once: \(rows)")
            }
            try await costGuard(took: decisionTook, attempts: attemptsAllowance)
            await world.shutDown()
            return nil
        }
    }

    /// An orphan row (review fix round 3, B): the one send path that skips opening the chat. Alice
    /// sends while the first medium is going (Bob silent on it; 1 s later her interface on it goes,
    /// which culls the route, before or after the destination store's flush), and quits before her
    /// row decides, the cull's database work done (the flush interval + 1 s later). She relaunches
    /// and does NOT open the chat: the app resends the previous run's "sending" row on its first
    /// `interfaceConnected` (`resendOrphansEffect`, AppFeature.swift:2017-2021, :4560-4596), on
    /// whatever route it loaded, with no chat-open path request and no Send gate.
    ///
    /// Bob stays reachable on the second medium throughout. The row is still Sending at the quit
    /// (asserted): the cull only forgets the path (`pathsRemoved` clears `knownPaths`, ReTiCA
    /// LXMFRouter.swift:1977-1982), and the next attempt, which would ask for it, is a retry wait
    /// (10 s) after the send, past the quit at 4 s. Checked by a probe in fix round 4: with Bob also
    /// silent on the second until the quit, every observation was the same. Bob off quit before the
    /// send; the node on the hub would take the copy at its third attempt, about 20 s on.
    ///
    /// Asserts, through the app's outputs: the premise rows of the relaunch rows (the route's age
    /// against the flush, the database without the culled row before the quit, the relaunched route
    /// not on the culled medium: `boundary`); that the row was still Sending at the quit and was
    /// resent (rebuilt under a new hash) with no chat open (`resent`); Bob online: Delivered, never
    /// Not sent, his chat shows it once, by the second medium, within `upAfterLaunch(second)` +
    /// `culled` of the relaunch; Bob off: Stored for pickup within the stored bound of the
    /// relaunch, still so past the delivery copy's last attempt, never Not sent, the node accepted
    /// one copy, and her row said Stored only once it had; and the cost guard from the relaunch:
    /// path requests ≤ ⌈took/window⌉ + 1 (+ the opportunistic attempts where the copy ends on the
    /// node) and the spacing.
    static func runOrphan(_ cell: AppTransitionCell, _ net: Network) async throws {
        let (world, alice, bob, timers) = (net.world, net.alice, net.bob, net.timers)
        let first = cell.first, second = cell.second
        let description = cell.testDescription
        let online = cell.recipient == .online
        let killed = cell.transition.kills
        // Killed, or quit with nothing culled first (the `orphanQuit…` rows): the route Bob left is
        // still held when the process ends.
        let holding = cell.transition.endsHoldingTheRoute
        let carolFirst = cell.transition == .orphanKilledCarolFirst
        let afterFlush = [.orphanResentAfterFlush, .orphanKilledAfterFlush, .orphanKilledReusedConn,
                          .orphanKilledCarolFirst, .orphanQuitAfterFlush].contains(cell.transition)
        let flush = seconds(DestinationStoreTuning().flushInterval)
        // The reused-id row: Carol (made in `build`) dials Alice's listener after Bob.
        let carol = net.carol
        if carol != nil {
            let bobsConn = alice.store.state.node.client.endpoint.transport.learned[bob.address]?.interfaceID.rawValue
            check(bobsConn == "tcpserver:1", .premise, description,
                  "premise: alice's route to bob is on the first connection her listener accepted: \(bobsConn ?? "none")")
        }
        // The 2000 B file first: picking it takes virtual time (`Phone.attach` waits in 1 s steps
        // until it is ready), which would carry a before-flush cell past the flush. Before fix round 6
        // it came after the age premise, so the 2000 B before-flush cells were past the flush at the
        // cull or kill (seen by the kill premise below: the database already held the route).
        let text = text(cell.size, from: alice, to: bob)
        if cell.size == .resource {
            await alice.attach(resourceAttachment(from: alice, to: bob, text: text), kind: AttachmentKind.file, name: "f.bin")
            if !afterFlush {
                // A fresh route on the first medium, as `build` ends: Bob announces there again,
                // once the store's buffer has drained. Its flush timer starts when a record enters
                // an EMPTY buffer (DestinationStoreDatabase.swift:123), so a save made during the
                // pick would otherwise flush the new route with it in under 2 s.
                await world.advance(seconds: Int(flush) + 1, step: 1)
                let before = alice.routeLearnedAt(to: bob)
                for id in bob.interfaces(on: first) where bob.store.state.connectedInterfaces.contains(id) {
                    await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
                }
                await wait(world, upTo: 15, until: {
                    guard let learned = alice.routeLearnedAt(to: bob) else { return false }
                    return before.map { learned > $0 } ?? true
                })
            }
        }
        if afterFlush { await world.advance(seconds: Int(flush) + 8, step: 1) }
        // The cull comes 1 s after the send.
        let age = alice.routeLearnedAt(to: bob).map { world.now.timeIntervalSince($0) } ?? -1
        check(afterFlush ? age > flush : (age >= 0 && age + 1 < flush), .premise, description,
              "premise: alice's route was learned \(String(format: "%.1f", age)) s before the send, so the cull 1 s later is \(afterFlush ? "after" : "before") the \(flush) s flush")
        if online {
            world.silence(bob, on: first)
        } else {
            await bob.quit()
        }
        let sendable = alice.store.state.reachablePeers.contains(bob.address.hexString)
        check(sendable, .sendable, description, "alice's Send button is enabled for bob")
        guard sendable else {
            await world.shutDown()
            return
        }
        let routeAtSend = appMedium(await alice.routeMedium(to: bob))
        let mark = world.arrivalMark(of: bob)
        let carolMark = carol.map { world.arrivalMark(of: $0) } ?? 0
        let control = world.controlMark(of: alice)
        let hash = try await alice.send(text, to: bob)
        guard let rowID = try await alice.rows(with: bob).first(where: { $0.messageHash == hash })?.id else {
            Issue.record("alice's app stored no row for the send")
            await world.shutDown()
            return
        }
        func row() async throws -> Message? { try await alice.rows(with: bob).first { $0.id == rowID } }

        let stored: AppMedium??
        let atQuit: String?
        if holding {
            // Bob left the first medium unseen; 1 s after the send Alice's app is killed, or she
            // quits it, before anything culls the route: its row is in the database (after the
            // flush) or in the destination store's buffer (before it), which a kill loses and her
            // Mac quit's `.terminating` writes.
            await world.advance(seconds: 1)
            stored = await alice.storedRouteMedium(to: bob)
            atQuit = try await row()?.status
            let live = alice.routeLearnedAt(to: bob)
            let storedAt = await alice.storedRouteLearnedAt(to: bob)
            let killStored = stored.map { $0?.rawValue ?? "other" } ?? "none"
            if afterFlush {
                if online {
                    check(stored == .some(first), .premise, description,
                          "premise: at the kill alice's database holds the \(first.rawValue) route bob left: \(killStored)")
                }
            } else if let live {
                // The other side of the flush: the route Transport holds is still only buffered
                // (a kill loses it; a quit writes it), and the database holds an older row or none.
                check(storedAt.map { live.timeIntervalSince($0) > 0.001 } ?? true, .premise, description,
                      "premise: at the end of the process alice's database does not yet hold the route Transport holds (buffered): stored \(killStored), \(storedAt.map { String(format: "%.1f", live.timeIntervalSince($0)) } ?? "no row") s older")
            }
            AppRunRecord.line("\(killed ? "KILLED" : "QUIT") \(description) live \(alice.store.state.node.client.endpoint.transport.learned[bob.address]?.interfaceID.rawValue ?? "none") stored \(killStored) storedOlderBy \(live.flatMap { l in storedAt.map { String(format: "%.1f", l.timeIntervalSince($0)) } } ?? "n/a")")
            check(atQuit == MessageStatus.sending, .resent, description,
                  "premise: alice's process ends before her row decides: \(label(atQuit))")
            if killed { await alice.kill() } else { await alice.quit() }
        } else {
            // The first medium goes at Alice; she quits once the cull's database work is done.
            await world.advance(seconds: 1)
            await world.take(alice, offOf: first)
            await world.advance(seconds: Int(flush) + 1, step: 1)
            stored = await alice.storedRouteMedium(to: bob)
            check(stored != .some(first), .boundary, description,
                  "before the quit alice's database no longer holds the culled \(first.rawValue) route: \(stored.map { $0?.rawValue ?? "other" } ?? "none")")
            atQuit = try await row()?.status
            check(atQuit == MessageStatus.sending, .resent, description,
                  "premise: alice quits before her row decides: \(label(atQuit))")
            await alice.quit()
        }
        let storedText = stored.map { $0?.rawValue ?? "other" } ?? "none"
        // 6 s, in one step. What is known: in fix round 7, with the relaunch 5 s after the end, two
        // lan → listener cells gave different results in two runs (`fr7-rel2`, `fr7-rel3`), and with
        // 6 s they have given the same result in every run since. The cause given then, a tie with
        // Bob's slot redialling Alice's listener every 5 s after her close, is NOT shown: the review
        // of fix round 7 (verdict item c) found no tie at 5 s or at 8 s in 1 s steps, and found that
        // 6 s hides no failure. So 6 s avoids an observed flip whose cause is not identified.
        await world.advance(seconds: 6, step: 6)

        // The relaunch. Nobody opens the chat.
        // Carol first (review of fix round 6, finding 2): Alice's second medium carries nothing
        // until Carol's redial of her listener is up, so the orphan resend, at the app's first
        // `interfaceConnected`, meets Carol's connection first, whatever the redial phase.
        if carolFirst { world.silence(alice, on: second) }
        alice.startNewProcess()
        let launchedAt = world.elapsed
        let launchControl = world.controlMark(of: alice)
        func sinceLaunch(_ d: Duration) -> Double { seconds(d - launchedAt) }
        await alice.open()
        await world.settle()
        let relaunched = appMedium(await alice.routeMedium(to: bob))
        let launchRoute = alice.store.state.node.client.endpoint.transport.learned[bob.address]?.interfaceID.rawValue ?? "none"
        check(relaunched != first, .boundary, description,
              "the relaunched app's route to bob is not on the \(holding ? "absent" : "culled") \(first.rawValue) (reference drops a loaded path whose interface is absent): \(launchRoute)")
        // The bound counts from the relaunch, or, Carol first, from when the second medium is back.
        var boundFrom = launchedAt
        if carolFirst {
            // A harness wait for the premise (the bound counts from when Carol is up). Carol redials
            // Alice's LAN listener on Wi-Fi every 5 s (ruling S42: a refused dial of a LAN address
            // does not avoid Wi-Fi), so 15 s covers it; IS-33 had stretched her redial to 25 s.
            let carolUp = await wait(world, upTo: 15, until: {
                alice.store.state.connectedInterfaces.contains(InterfaceID("tcpserver:1"))
            })
            check(carolUp && alice.connectedInterfaces(on: second).isEmpty, .premise, description,
                  "premise: carol's redial is alice's first interface up after the relaunch, before the \(second.rawValue): carol up \(carolUp), \(second.rawValue) up \(!alice.connectedInterfaces(on: second).isEmpty)")
            boundFrom = world.elapsed
            world.restore(alice, on: second)
        }
        let bound = online
            ? bound(cell, timers)
            : AppTransitionTimers.upAfterLaunch(.hub) + timers.stored(cell.size)
        let waitCap = min(3600, Int(bound * 2) + 120)
        var upAt: Duration?
        var chatOpened = false
        var accepted: Set<String> = []
        var mostHeld = 0
        func sample() async throws -> String? {
            if upAt == nil, !alice.store.state.connectedInterfaces.isEmpty { upAt = world.elapsed }
            if alice.store.state.openPeerHex != nil { chatOpened = true }
            if let node = net.node {
                let entries = node.store.state.pn.store.entries(forDestination: bob.address)
                mostHeld = max(mostHeld, entries.count)
                accepted.formUnion(entries.map(\.transientId.hexString))
            }
            return try await row()?.status
        }
        let goal = online ? MessageStatus.delivered : MessageStatus.propagated
        try await wait(world, upTo: waitCap, step: 1, fineFor: Int(bound) + 3, until: {
            let status = try await sample()
            return status == goal || status == MessageStatus.delivered || status == MessageStatus.failed
        })
        _ = try await sample()
        if carol != nil, !carolFirst {
            // The order this row covers (ruling S31): Bob reconnects first. Alice's interface on the
            // second medium, Bob's, is up after the relaunch strictly before Carol's redial of her
            // listener (Bob is silent there, so any listener connection is Carol's), or Carol's is
            // not up by the end. The Carol-first order is `orphanKilledCarolFirst`.
            // The log is sampled at every pass, so two seen at one pass share an instant and their
            // order is unknown: a tie is not Bob first, so it fails the premise, with its own
            // message (ruling S33; the S31 defect produces exactly that toward the hub, +0 s each).
            let ups = world.interfaceUpLog(of: alice, since: launchedAt)
            let secondUp = ups.first { alice.medium(of: $0.id) == second }?.at
            let carolUp = ups.first { alice.medium(of: $0.id) == .listener }?.at
            func at(_ d: Duration?) -> String { d.map { String(format: "%.0f", sinceLaunch($0)) } ?? "never" }
            if let s = secondUp, let c = carolUp, s == c {
                check(false, .premise, description,
                      "premise: bob reconnects first: tie: order unknown within one pass: alice's \(second.rawValue) and carol's redial were both first seen up at +\(at(s)) s")
            } else {
                check(secondUp.map { s in carolUp.map { s < $0 } ?? true } ?? false, .premise, description,
                      "premise: bob reconnects first: alice's \(second.rawValue) is up after the relaunch before carol's redial of her listener: \(second.rawValue) at +\(at(secondUp)) s, carol at +\(at(carolUp)) s")
            }
        }
        let resentHash = try await row()?.messageHash
        let changes = alice.statusChanges(of: hash) + (resentHash.map { alice.statusChanges(of: $0) } ?? [])
        let reachedAt = changes.first { $0.status == goal && $0.at >= launchedAt }?.at
        let took = reachedAt.map { seconds($0 - boundFrom) }
        let media = world.arrivalMedia(of: bob, since: mark)

        if online {
            for _ in 0..<18 { await world.advance(seconds: 5, step: 5) }
        } else {
            // Past the delivery copy's last attempt (six opportunistic attempts, five links).
            let watch = Int(6 * (max(timers.retryFirst, timers.retrySecond) + max(timers.establishFirst, timers.establishSecond)
                                 + AppTransitionTimers.pass)) + 60
            await world.advance(seconds: watch, step: 5)
        }
        let status = try await sample()
        let allChanges = alice.statusChanges(of: hash) + (resentHash.map { alice.statusChanges(of: $0) } ?? [])
        let failedSeen = allChanges.contains { $0.status == MessageStatus.failed }
        let rows = online ? try await bob.rows(withBody: text).count : 0
        let requests = world.pathRequests(by: alice, for: bob.address, since: launchControl)
        let before = world.pathRequests(by: alice, for: bob.address, since: control).filter { $0 < launchedAt }
        let toCarol = carol.map { world.packets(for: bob.address, reaching: $0, since: carolMark) } ?? 0
        let listenerConns = alice.store.state.connectedInterfaces.map(\.rawValue).filter { $0.hasPrefix("tcpserver:") }.sorted()
        AppRunRecord.line("ORPHAN \(description) \(killed ? "killed" : holding ? "quit-holding" : "quit-after-take") launchRoute \(launchRoute) carol \(toCarol) conns \(listenerConns) age \(String(format: "%.1f", age)) routeAtSend \(routeAtSend?.rawValue ?? "none") stored \(storedText) atQuit \(label(atQuit)) at launch \(relaunched?.rawValue ?? "none") up \(upAt.map { String(format: "%.0f", sinceLaunch($0)) } ?? "never") resent \(resentHash.map { $0 != hash } ?? false) chatOpened \(chatOpened) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) row \(label(status)) failedSeen \(failedSeen) media \(media.map(\.rawValue).sorted()) rows \(rows) held \(mostHeld) accepted \(accepted.count) requests \(requests.map { Int(sinceLaunch($0)) }) before \(before.map { Int(sinceLaunch($0)) })")

        check(resentHash != nil && resentHash != hash && !chatOpened, .resent, description,
              "the app resent the orphan at launch (rebuilt under a new hash: \(resentHash.map { $0 != hash } ?? false)) with no chat open (\(chatOpened ? "opened" : "not opened"))")
        if carol != nil {
            check(toCarol == 0, .misdelivered, description,
                  "no packet for bob reached carol, who took bob's old tcpserver:1 in alice's new process: \(toCarol)")
        }
        if online {
            check(status == MessageStatus.delivered && !failedSeen, .outcome, description,
                  "alice's row says Delivered and never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
            check(rows == 1, .inbox, description, "bob's chat shows it once: \(rows)")
            check(media == [second], .medium, description, "it reached bob's app by {\(second.rawValue)}: \(media.map(\.rawValue).sorted())")
            check((took ?? .infinity) <= bound + stampEpsilon, .bound, description,
                  "Delivered within \(String(format: "%.1f", bound)) s of the relaunch: \(took.map { String(format: "%.1f", $0) } ?? "never")")
        } else {
            let held = net.node!.store.state.pn.store.entries(forDestination: bob.address).count
            check(took != nil, .stored, description, "alice's row says Stored for pickup: \(label(status))")
            check((took ?? .infinity) <= bound + stampEpsilon, .bound, description,
                  "stored within \(String(format: "%.1f", bound)) s of the relaunch: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            check(!failedSeen && status == MessageStatus.propagated, .neverFailed, description,
                  "alice's row still says Stored for pickup and never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
            check(held == 1 && accepted.count == 1, .storedOnce, description,
                  "the node accepted one copy for bob and holds it: accepted \(accepted.count), holds \(held)")
            let firstStored = allChanges.first { $0.status == MessageStatus.propagated }?.at
            let accept = world.firstNodeAccept(for: bob)
            let early = firstStored.map { said in accept.map { AppWorld.base.addingTimeInterval(seconds(said)) < $0 } ?? true } ?? false
            check(!early, .honest, description,
                  "alice's row said Stored for pickup only once the node had accepted it: said at \(firstStored.map { String(format: "%.1f", sinceLaunch($0)) } ?? "never") s, first accept at \(accept.map { String(format: "%.1f", $0.timeIntervalSince(AppWorld.base) - seconds(launchedAt)) } ?? "never") s from the relaunch")
        }
        // The cost guard, from the relaunch (one process: the old one's debounce died with it).
        let window = referenceWindow(cell)
        if let took {
            let allowed = Int((took / window).rounded(.up)) + 1 + (online ? 0 : LXMFDelivery.opportunisticAttemptLimit)
            check(requests.count <= allowed, .requests, description,
                  "path requests for bob since the relaunch: \(requests.count) ≤ ⌈\(String(format: "%.1f", took))/\(String(format: "%.1f", window))⌉ + 1\(online ? "" : " + \(LXMFDelivery.opportunisticAttemptLimit)") = \(allowed)")
        }
        let gaps = zip(requests.dropFirst(), requests).map { seconds($0 - $1) }
        check(gaps.allSatisfy { $0 + stampEpsilon >= window }, .spacing, description,
              "consecutive path requests for bob at least \(String(format: "%.1f", window)) s apart: gaps \(gaps.map { Int($0) }) at \(requests.map { Int(sinceLaunch($0)) }) s")
        await world.shutDown()
    }

    /// A burst's bound: the largest single-message bound of its sizes, plus each further copy's own
    /// time on the second medium (its `deliver` less the shared pass: 0 on these media).
    static func burstBound(_ burst: AppBurstCell, _ timers: AppTransitionTimers) -> Double {
        let sizes = burst.kind.sizes
        let largest = sizes.map { bound(burst.cell($0), timers) }.max() ?? 0
        return largest + sizes.dropFirst().map { AppTransitionTimers.deliver(burst.second, $0) - AppTransitionTimers.pass }.reduce(0, +)
    }

    /// Run one burst cell: Alice sends every message of the burst at once, right after the
    /// transition. Asserts each row's outcome, Bob's chat once each, the medium, a bound, and the
    /// request guards with no no-fault allowance.
    static func runBurst(_ burst: AppBurstCell) async throws {
        let description = burst.testDescription
        guard only(description) else { return }
        let sizes = burst.kind.sizes
        guard let net = await build(burst.cell(sizes[0])) else { return }
        let (world, alice, bob, timers) = (net.world, net.alice, net.bob, net.timers)
        let first = burst.first, second = burst.second
        let wallStart = ContinuousClock.now
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        switch burst.transition {
        case .take: await world.take(alice, offOf: first)
        case .silentRecently: world.silence(bob, on: first)
        default:
            Issue.record("a burst cell crosses take and silentRecently only: \(description)")
            await world.shutDown()
            return
        }
        let mark = world.arrivalMark(of: bob)
        let control = world.controlMark(of: alice)
        let start = world.elapsed
        var texts: [String] = []
        var hashes: [String] = []
        for (index, size) in sizes.enumerated() {
            let text = text(size, from: alice, to: bob, tag: " \(index + 1)")
            texts.append(text)
            hashes.append(try await alice.send(text, to: bob))
        }
        let bound = burstBound(burst, timers)
        let step = 1
        let resolution = Double(step)
        let waitCap = min(3600, Int(bound * 2) + 120)
        var decidedAt: Duration?
        var failedSeen = Set<Int>()
        let decided = try await wait(world, upTo: waitCap, step: step, fineFor: Int(bound) + step + 2, until: {
            var all = true
            for (index, hash) in hashes.enumerated() {
                let status = try await alice.status(of: hash)
                if status == MessageStatus.failed { failedSeen.insert(index) }
                if status != MessageStatus.delivered && status != MessageStatus.failed { all = false }
            }
            if all, decidedAt == nil { decidedAt = world.elapsed }
            return all
        })
        let took = decided ? decidedAt.map { seconds($0 - start) } : nil
        let requestTimes = world.pathRequests(by: alice, for: bob.address, since: control)
            .filter { decidedAt == nil || $0 <= decidedAt! }
        let media = world.arrivalMedia(of: bob, since: mark)
        for _ in 0..<18 { await world.advance(seconds: 5, step: 5) }
        let window = referenceWindow(burst.cell(.tiny))
        var statuses: [String?] = []
        for hash in hashes { statuses.append(try await alice.status(of: hash)) }
        var rows: [Int] = []
        for text in texts { rows.append(try await bob.rows(withBody: text).count) }
        print("CELL \(description) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) rows \(statuses.map(label)) media \(media.map(\.rawValue).sorted()) bob \(rows) requests \(requestTimes.count) at \(requestTimes.map { Int(seconds($0 - start)) })")
        for (index, status) in statuses.enumerated() {
            check(status == MessageStatus.delivered && !failedSeen.contains(index), .outcome, description,
                  "alice's row \(index + 1) (\(sizes[index].label)) says Delivered and never said Not sent: \(label(status))")
        }
        check(rows.allSatisfy { $0 == 1 }, .inbox, description, "bob's chat shows each once: \(rows)")
        check(media == [second], .medium, description, "it reached bob's app by {\(second.rawValue)}: \(media.map(\.rawValue).sorted())")
        check((took ?? .infinity) - resolution <= bound, .bound, description,
              "every row Delivered within \(String(format: "%.1f", bound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
        if let took {
            let allowed = Int((took / window).rounded(.up)) + 1
            check(requestTimes.count <= allowed, .requests, description,
                  "path requests for bob \(requestTimes.count) ≤ ⌈\(String(format: "%.1f", took))/\(String(format: "%.1f", window))⌉ + 1 = \(allowed) (one per window, however many copies ask)")
        }
        let gaps = zip(requestTimes.dropFirst(), requestTimes).map { seconds($0 - $1) }
        check(gaps.allSatisfy { $0 + stampEpsilon >= window }, .spacing, description,
              "consecutive path requests for bob at least \(String(format: "%.1f", window)) s apart: gaps \(gaps.map { Int($0) }) at \(requestTimes.map { Int(seconds($0 - start)) }) s")
        await world.shutDown()
    }
}

// MARK: - Suites (split by pair and family so that each runs as its own process, in parallel; see the
// report for the measured times: no uncontended run has shown each under 20 minutes yet)
//
// Every matrix suite is comprehensive (`.comprehensive`, docs/comprehensive-tests.md): a plain
// `swift test` lists them as skipped; `RETICAMSGR_COMPREHENSIVE=1` (`scripts/comprehensive/run.sh`)
// runs them. The cells that are the one scenario of a fixed regression run in the main run too, in
// `AppTransitionRegressionCells`.

/// The world's faults, hub → listener.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsHubToListener {
    @Test(arguments: AppTransitionMatrix.cells(.world, first: .hub, second: .listener))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .hub, second: .listener))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

/// The world's faults, hub → lan.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsHubToLAN {
    @Test(arguments: AppTransitionMatrix.cells(.world, first: .hub, second: .lan))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .hub, second: .lan))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

/// The world's faults, listener → hub.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsListenerToHub {
    @Test(arguments: AppTransitionMatrix.cells(.world, first: .listener, second: .hub))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .listener, second: .hub))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

/// The world's faults, listener → lan.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsListenerToLAN {
    @Test(arguments: AppTransitionMatrix.cells(.world, first: .listener, second: .lan))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .listener, second: .lan))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

/// The world's faults, lan → hub.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsLANToHub {
    @Test(arguments: AppTransitionMatrix.cells(.world, first: .lan, second: .hub))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .lan, second: .hub))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

/// The world's faults, lan → listener.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsLANToListener {
    @Test(arguments: AppTransitionMatrix.cells(.world, first: .lan, second: .listener))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .lan, second: .listener))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

/// Alice changes network.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsChangeNetwork {
    @Test(arguments: AppTransitionMatrix.cells(.network, only: [.changeNetwork]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Bob changes network (review I5).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsBobChangesNetwork {
    @Test(arguments: AppTransitionMatrix.cells(.network, only: [.bobChangesNetwork]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// The app's own paths: the listener's switches (review I1).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsListenerSettings {
    @Test(arguments: AppTransitionMatrix.cells(.settings, first: .listener))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// The app's own paths: the hub entry and the LAN toggle (review I1).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsHubAndLANSettings {
    @Test(arguments: AppTransitionMatrix.cells(.settings, only: [.hubEntryDisabled, .autoInterfaceOff]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// The sender quits and relaunches between the cut of hub and the send (review I1).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsRelaunchFromHub {
    @Test(arguments: AppTransitionMatrix.cells(.relaunch, first: .hub))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// The sender quits and relaunches between the cut of listener and the send (review I1).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsRelaunchFromListener {
    @Test(arguments: AppTransitionMatrix.cells(.relaunch, first: .listener))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// The sender quits and relaunches between the cut of lan and the send (review I1).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsRelaunchFromLAN {
    @Test(arguments: AppTransitionMatrix.cells(.relaunch, first: .lan))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan resent at launch, the culled first medium the listener, before the flush
/// (review fix round 3, B).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanFromListenerBeforeFlush {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .listener, only: [.orphanResentBeforeFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan resent at launch, the culled first medium the listener, after the flush.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanFromListenerAfterFlush {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .listener, only: [.orphanResentAfterFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan resent at launch, the culled first medium the LAN, before the flush.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanFromLANBeforeFlush {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .lan, only: [.orphanResentBeforeFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan resent at launch, the culled first medium the LAN, after the flush.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanFromLANAfterFlush {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .lan, only: [.orphanResentAfterFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan after her app was KILLED, the first medium the listener (and the reused-id row)
/// (review fix round 4, G: IS-30).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanKilledFromListener {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .listener,
                                               only: [.orphanKilledBeforeFlush, .orphanKilledAfterFlush, .orphanKilledReusedConn,
                                                      .orphanKilledCarolFirst]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan after her app was KILLED, the first medium the LAN (review fix round 4, G: IS-30).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanKilledFromLAN {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .lan, only: [.orphanKilledBeforeFlush, .orphanKilledAfterFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan after her ordinary Mac QUIT (`.terminating`, no endpoint stop), the first medium
/// the listener (review of fix round 6, finding 1: IS-30 on any Mac quit).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanQuitFromListener {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .listener, only: [.orphanQuitBeforeFlush, .orphanQuitAfterFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Alice's orphan after her ordinary Mac QUIT, the first medium the LAN.
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsOrphanQuitFromLAN {
    @Test(arguments: AppTransitionMatrix.cells(.orphan, first: .lan, only: [.orphanQuitBeforeFlush, .orphanQuitAfterFlush]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// Recovery at the send (review I2).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsUnannounced {
    @Test(arguments: AppTransitionMatrix.cells(.recovery, only: [.silentLongAgoUnannounced, .movedUnannounced]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

/// A recipient who wakes mid-send (review M1).
@MainActor @Suite(.comprehensive, .tags(.comprehensive), .serialized) struct AppTransitionsWakesMidSend {
    @Test(arguments: AppTransitionMatrix.cells(.recovery, only: [.bobWakesMidSend]))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

@MainActor @Suite struct AppInterfaceTransitionMatrixTests {
    /// The header table is the one these parameter lists generate.
    @Test func theHeaderTableIsTheMatrix() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        let begin = try #require(lines.firstIndex(of: "// MATRIX-BEGIN"))
        let end = try #require(lines.firstIndex(of: "// MATRIX-END"))
        let inFile = lines[(begin + 1)..<end].map { $0.hasPrefix("// ") ? String($0.dropFirst(3)) : String($0.dropFirst(2)) }
        let generated = AppTransitionMatrix.table()
        if inFile != generated {
            print("MATRIX-TABLE-BEGIN")
            for line in generated { print(line.isEmpty ? "//" : "// " + line) }
            print("MATRIX-TABLE-END")
        }
        #expect(inFile == generated, "the header table is stale: paste the MATRIX-TABLE block printed above")
    }
}
