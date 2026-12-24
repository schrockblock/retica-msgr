import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
import Sharing
import SQLiteData
import GRDB
import ReTiCA
import ReTiCAKeychain
// @testable for `DialRoute.next(after:connected:overWiFi:host:)`, the product's own route rule.
@testable import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
import ReTiCAPushCore
import ReTiCAMsgrPushService
@testable import ReTiCAMsgrCore

// MARK: - Two real apps on a simulated hub
//
// Copies the pattern of ReTiCA's `Tests/ReTiCANodeTests/MessagingWorld.swift` (a test target that
// cannot be imported), one layer up: app stores instead of library nodes.
//
// Each phone is a REAL `AppFeature` store: its own in-memory database, identity, Keychain, settings
// storage, push storage and attachment folders. Phones reach each other only through the world's
// hub, a real relaying `TransportEndpoint` store, beside which sits a real `LXMFServiceNode` in node
// mode (the propagation node). Only the sockets are replaced: everything a store writes to its TCP
// connection is carried by the world to the store at the other end. Time is one `TestClock`, and
// `\.date` / `\.transportDate` follow it.
//
// A step ends only on quiet (AppWorldQuiet.swift, Task 11e): every job on the main serial
// executor, quiet judged by what the world sees (actions, driver calls, sleeps, commits) and never
// by real time, stamp searches and every phone's database work waited for, and the clock moved from
// one pending deadline to the next. Where the world walks a Dictionary and the order decides what a
// store is told first (the hub's connections coming up, a phone's two dials awaiting the world's
// answer, a listener's
// connections dying), it walks a sorted order. So a run repeats (AppWorldDeterminismTests).
//
// Tests drive the actions the app's views send (open a chat, type, tap Send) and read what the
// person sees: rows of the `messages` table.
//
// The hub's "propagated" push (modelled). The real push hub watches its propagation node's
// message store and, for every message stored for a registered destination, sends an alert push
// marked `"kind": "propagated"` with no packets (and `content-available`, `mutable-content`),
// whether or not the phone is connected (/Users/ell/development/python/rns-push/rns_push/:
// `store_watch.py`, `interface.py:396-399`, `dispatcher.py` `build_propagated_payload` /
// `_push_propagated`). The store watcher is optional hub configuration (`propagation_store`);
// the world's hub is modelled with it on. Here: after every pass of the
// network, the world compares the transient ids the propagation node holds for each phone made
// with `pushRegistered` (`pn.store.entries(forDestination:)`) with those it has already seen, and
// for each new one hands the phone the push (`Phone.receivePropagatedPush`), outside any reducer.
// What the phone's app does with it mirrors `AppDelegate`:
//  - iOS, app active (`isForeground`): `willPresent` drains the inbox (`.push(.drainInbox)`) and,
//    the push being propagated, `AppRuntime.propagatedPush()` sends `.propagatedPush`, which
//    syncs; the `content-available` wake (`didReceiveRemoteNotification`) also sends `.pushWake`.
//  - iOS, app backgrounded: the banner shows; the `content-available` wake sends `.pushWake`
//    (redial what is down, drain). iOS's throttling of background wakes is not modelled.
//  - Mac (`Platform.mac`, an app that is running but not frontmost, as in the menu bar):
//    `didReceiveRemoteNotification` sends `.pushWake` only, which syncs when a TCP (or Auto)
//    interface is already up (a connected node is not redialed, so no `interfaceConnected`
//    would). A frontmost Mac app behaves like an active iPhone; not modelled separately.
// The periodic sync. Besides the pushes, the app syncs every `AppFeature.propagationSyncInterval`
// while a TCP or Auto interface is up and it is not backgrounded (iOS), timed from when that
// started (normally the launch's connect). The timer runs on the world clock, so a long scenario
// sees a sync every interval: a link to the node, opened for it and closed as soon as it completes
// (with library main the link instead idles for ten minutes, sending keepalives).
// A sync needs round trips inside the link's establishment timeout (6 s a hop): with the periodic
// sync on, a step taken ACROSS a tick must be at most `probeSafeStep` (5 s), or that sync fails
// silently inside the step; both `advance` functions record an issue when they take such a step
// (`checkStep`). `advance(seconds:step:crossingTicksSince:)` steps coarsely between ticks and
// finely across them. A scenario that does not test the sync and takes larger steps makes the
// phone with `periodicSync: false`.
//  - App not running (`quit()`): the banner shows, nothing runs (the extension has no packets).
//    This holds only for a user's quit from the app switcher, which is all `quit()` models: an app iOS itself
//    terminated is relaunched in the background for a `content-available` push (`pushWake` →
//    build → launch → connect → sync); not modelled.
//
// How a process ends. `quit()` is the person's quit as the app target does it: on the Mac
// `.terminating` (the destination store's flush, the drafts, the own ratchet ring; awaited at most
// 2 s, AppRuntime.swift:300-309), on the iPhone `.backgrounded`; then the process ends (`kill()`).
// Neither stops the endpoint, so nothing is culled and `removePaths` never runs at a quit: the only
// `.endpoint(.stop)` in the app is the person's Disconnect (AppFeature.swift:1944). Before fix round
// 7 `quit()` sent that stop, a quit kinder than the product's. `kill()` alone is a force quit, a
// crash, a power loss. No action reaches the store (its effects are cancelled), nothing is culled
// or flushed (its destination store's own clock, `ProcessClock`, stops, so the store's pending
// flush never writes; fix round 6), and the OS closes its sockets (`closeSockets(ofKilled:)`),
// which its peers see as any close. Nothing reaches the database after a process ends: the next
// `startNewProcess()` checks it (`CommitCounter`, fix round 7). A listening phone's accepted connections are numbered from 1 in
// each process, as the live listener's are (`processStarted`), so a relaunched app's `tcpserver:1`
// is whoever dialed it first in the new process.
// Push registration gates BOTH kinds of push, as one registry does on the real hub: a phone made
// with `pushRegistered: false` gets neither the packet pushes of the dormant-interface rule
// (`recordPush`, `pushesWaiting`) nor "propagated" pushes.
// Not modelled: the watcher's 3 s poll and APNs latency (the push is immediate), the dispatcher's
// rate limit and batching, the registration handshake (no phone ever registers with the world's
// hub; `pushRegistered` stands for "registered"), and the real background wake's limits: it holds
// the process about 20 s (`AppRuntime` `wakeHold`) and iOS throttles wakes, while here the sync
// runs at once and the store is never suspended.
//
// Hub faults (`Hub`): `refuse` / `drop` (dials refused, a reset socket); `restart()` (a new
// process, same identity, empty memory; see it for what a real rnsd restart does that it does
// not); `deaf(to:forSeconds:)` (inbound frames lost for a while; see it for when reference does
// that); and the optional `forgetsUnusedPaths(after:)`, which models reference RNS 1.6's
// unused-path linger on top of ReTiCA's relay, which has none — read in reference, not
// reproduced against a real rnsd.
//
// Uplink faults (`AppWorld`, frames a phone writes to the hub): `loseNextFrames(from:_:)` (the
// next N frames, whatever they hold) and `loseNextAnnounce(from:)` (the next frame holding an
// announce of the phone's delivery destination); `framesLost(from:)` lists what either lost.
// The phone's app believes it sent them.
//
// A slow node (`NodeHost.holdAnswers(forSeconds:)`): the propagation node's answers to requests
// (message list, download, purge) wait for a while, and what it writes after them waits behind
// them; link set-up is not held, so a sync sends its list request and stays "request sent".
//
// What this does NOT model:
//  - The push hub's path keeping. The real push hub (rns-push, /Users/ell/development/python/
//    rns-push/rns_push/) gives every REGISTERED destination a "standby" interface as soon as
//    Transport is ready, announce or not (interface.py `_start_service` → `ensure_standbys`,
//    `standby`), so after a restart, or when a reconnect announce was lost, a registered phone's
//    packets are pushed rather than dropped; and every 10 s it re-pins each bound destination's
//    path and marks it used (`ensure_push_path`, `repin_paths`; service.py `MAINTENANCE_TICK`),
//    which keeps RNS 1.6's unused-path cull off it. This hub has neither: the world's hub learns
//    a phone only from its announces. So what a REGISTERED iPhone sees after a hub restart, a
//    lost reconnect announce or a long idle is NOT covered here; the hub-fault scenarios use a
//    device for which the hub really has nothing but announces (the Mac app, or any device not
//    registered for pushes, with its socket open), or speak of a plain RNS 1.6 transport hub.
//  - A "backgrounded" phone's store keeps running its timers on the shared clock; a suspended iOS
//    app runs nothing.
//  - The app-target delegate code (`AppDelegate`, `NotificationService`, `AppRuntime`) is mimicked
//    by the dependency set below, not run.
//  - The push hub's `/register` link: `Phone.registerForPush` hands the app the hub's response
//    directly (`AppWorld.bindForPush` records the binding it makes).
//
// The push hub's re-pinning (rns-push `RegistrationService` and
// `PushTCPServerInterface.repin_paths`, bind-path-responses 4338d7e): a phone registered for push
// (`registerForPush`) is BOUND to the connection it registered over. Every 10 s of world time (the
// hub's maintenance tick) the hub points its path to the phone back at the bound connection. A
// new connection of the phone is bound only when the hub hears, on it, an announce of the phone
// with hops 1 of a kind it binds on: a full announce always; a quiet one (context PATH_RESPONSE)
// only when `pushHubBindsQuietAnnounces` is true. False is rns-push origin/main / rns-1.6 b841395,
// which binds on full announces only (what the hub host runs is unverified); true is the hub after
// the bind-path-responses change (4338d7e, local main only), whose `/register` response says
// `binds_path_responses`. So
// after a reconnect that bound nothing, from the first tick on, what the hub writes for the
// phone's delivery destination is pushed, as for a closed connection, and not carried over the
// live socket. The hub itself stays a ReTiCA relay: like reference, it updates its path on a
// quiet announce and does not pass the announce on.
//
// `correspondent(_:)` is someone on another LXMF app: a real library `LXMFNode` store on the hub
// that announces itself and sends through the propagation node by choice (`sendViaPropagation`),
// as Sideband or MeshChat let a person do whether or not the recipient is online.
//
// `observer()` is a client of the hub that runs nothing: `floodedAnnounces(of:)` counts the
// distinct full announces the hub passed on to it, the announces the rest of the network hears.
//
// The LAN (`phone(_:onLAN: true)`). The phone's app has AutoInterface available and on, as the
// shipped app does on iOS and macOS (`AutoInterfaceAvailability`), and stops it in the background
// on iOS only (`autoInterfaceStopsInBackground`, set from `platform`). Everything above the socket
// is the real app: the slot is made at launch by `syncEndpointNodes`, each LAN peer comes up as an
// `auto:` interface through `.interfaceConnected`, the app's `.backgrounded` sends `.auto(.stop)`
// and `.foregrounded` starts it again (AppFeature+AutoInterface.swift). The world replaces only
// the AutoInterface driver (`\.autoInterfaceDriver`) and carries its datagrams, as ReTiCA's
// `MessagingWorld` does: multicast discovery reaches every other phone on the LAN, unicast reaches
// the phone holding that link-local address, and a phone hears its own multicast echo. A driver
// whose session is stopped sends nothing (`ENXIO`, as the live driver) and hears nothing.
// `leaveLAN` takes a phone off the LAN: no datagram leaves it or reaches it, in either plane,
// while its hub socket stays up and its AutoInterface stays up and is told nothing; the other
// phones, and it, learn of the departure only by the peering timeout (22 s, found by a 4 s job, so
// 22-26 s later). `rejoinLAN` puts it back; what was written meanwhile is lost, not queued.
// A phone on the LAN may be launched with no hub online: its dials of the hub are then refused
// until the hub starts. Two notes on that: the app redials 5 s after each failure for as long as
// the hub is down, every other dial off Wi-Fi (`WorldSocket.open`: on a Mac it has no path, on an
// iPhone it goes over cellular and is refused too), so each refused dial is in `Hub.dials(from:)`
// and every dial in the app's dial history (count them
// out of any dial-count assertion); and the lifting of the refusal when the hub starts later is
// untested (no scenario starts the hub after a LAN phone launched).
// What the LAN model does not do: there is ONE LAN segment and every phone on it hears every
// other (no partial reachability); a phone has one NIC (`en0`) whose address never changes (no
// address change, no NIC loss; `changeNetwork` below silences the LAN, it does not unbind it); no
// datagram is lost, delayed or reordered except by `leaveLAN` / `silence`; the Local Network
// permission is always granted.
// So `leaveLAN` models a phone whose LAN DISCOVERY stops while its hub connection stays up: an
// access point that stops forwarding multicast while TCP keeps working, a Mac that reaches the hub
// over Ethernet while its Wi-Fi drops, or the same on a phone that is unregistered or behind a hub
// that binds quiet announces. It does NOT model a phone that walks off the Wi-Fi: its hub socket
// rides the Wi-Fi it is leaving and fails within about 29 s (5 s idle, 12 x 2 s keepalive probes,
// a 24 s user timeout; ReTiCA ReTiCAInterfaces/TCPConnection.swift:93-107), the app redials off
// the Wi-Fi (:80), and a phone registered with a hub that binds on full announces only announces
// in full on that reconnect (ruling R9, AnnounceGovernorSettings.swift:86-99), which the hub passes
// on and which re-homes the sender's route onto the hub. That walk-off, and its likely rescue after
// up to about 29 s of dead socket plus a dial, are unmodelled (final review F4). The hub has no
// LAN, and the unchanged limit above still holds: the world's hub has no standby interfaces and
// re-pins no path every 10 s as rns-push does, so a phone that leaves the LAN is found through the
// hub only by what the phones' own announces and path requests teach it.
//
// The TCP listener (`phone(_:listens: true)`, `phone(_:dialsListenerOf:)`). The app runs a TCP
// listener by default (`listenEnabled`, AppFeature.swift:517) so a phone on the same network can
// dial it directly. A phone made with `listens` gets the world's mock `TCPListener` under its real
// `TCPServerEndpoint` (every other phone keeps an inert one); one made with `dialsListenerOf:`
// has the other phone in its node list (`Phone.listenerEntry`, host = its name), so the real app
// dials it as a TCP client slot. Each dial is answered by the world (`carryDials`), as ReTiCA's
// `MessagingWorld` does for its `.tcpServer` medium: accepted (the listener gets `.accepted`, the
// dialer `.connected`) when the listener listens and neither phone is silenced or off; refused at
// once, when the app dials (`WorldSocket.refusedAtFarEnd`), when the listening phone's app is not
// running or it does not listen (stopped, killed, taken off, another port): its OS closed the
// port, which answers the SYN with a reset (ECONNREFUSED), and the dialer redials on its own
// backoff, 5 s after the failure (ReTiCA TCPClientInterface.swift:25-26, :207-221; ruling S31,
// Task 11e fix round 1: before it a dial into a phone whose app was not running waited and
// connected the instant the app listened again). That redial stays on Wi-Fi: a refused dial over
// Wi-Fi makes the product's next dial avoid Wi-Fi (ReTiCA TCPConnection.swift `DialRoute`; final
// review F-2), but not toward a LAN address, which cellular cannot reach (ruling S42, the fix of
// IS-33: before it an iPhone's next Wi-Fi dial of a listener came 25 s after a refusal, a Mac's
// 10 s), and a listener is dialled at its LAN address (`WorldSocket.routeHost`), as reference
// redials the same route after 5 s (RNS TCPInterface.py:80). Left waiting, then failed after the connect
// timeout (15 s), only when either phone is silenced on the listener (a SYN with no route back).
// A dialer's close or redial ends its old connection at the listener, at once if
// the FIN can reach it, else when the listener's end dies of its keepalive; a listener's close or
// stop does the same the other way. The listening phone's routes are on spawned `tcpserver:<n>`
// interfaces; the dialer's on its `tcp:<host>:4242` slot. One listener per world is dialed; the
// listener has no address model (every dial reaches the named phone). Ports: every dial is of port
// 4242 (`Phone.listenerEntry`), and the listener listens on the port of its last `listen`
// (`listenPort`, 4242 by default), so after the person moves it to another port the dial is refused.
// A new `listen` replaces the listener, as the live one does (ReTiCA TCPListener.swift:167-177):
// every connection accepted before it is dropped (the dialer told by FIN when it can be reached) and
// reported `.closed` on the new stream. Not modelled: the live listener's stop when its stream's
// consumer goes (`onTermination`, TCPListener.swift:78-81), so a slot dropped without its stop keeps
// listening here.
//
// Faults by medium (`take` / `putBack`, `silence` / `restore`, `changeNetwork`; `AppMedium`), as
// ReTiCA's `MessagingWorld+Faults` has them. `take`: the phone goes off the medium cleanly, its
// interface down and its app told, every dial there refused until `putBack` (the hub slot and a
// listener dial are disconnected, a listener stopped, AutoInterface stopped). `silence`: nothing
// the phone writes on the medium arrives and nothing reaches it, its interfaces staying up; every
// TCP connection end then dies by its own keepalive (24 s after the silence began for an end that
// wrote since, 29 s for an idle one; ReTiCA TCPConnection.swift:93-106) and its app is told; dials
// there wait until the connect timeout; on the LAN it is `leaveLAN` (eviction by the peering
// timeout, 22-26 s). `changeNetwork`: the phone leaves the Wi-Fi for cellular; the LAN and the
// listener stop carrying for good, the hub socket until it dies by its keepalive, after which the
// app's own redial (5 s later) connects over cellular; a hub dial made earlier (the app closed the
// old socket itself, as a backgrounded iPhone does) goes over cellular at once. `suppressFull-
// Announces(of:on:quietToo:)`: the phone's full announces of its own destination on a medium are
// lost (its path responses still go), and with `quietToo` its quiet ones too until
// `allowPathResponses(of:on:)`, so a cell can keep the recipient from moving the sender's route;
// every frame lost is recorded with its time and kind (`suppressedAnnounceFrames(of:)`).
// Two TCP approximations: a death is counted from the cut (the silence), not from the first
// unacknowledged retransmission; and `changeNetwork` models only the slow death (the keepalive or
// user timeout), never an immediate reset by the old network.
// What these do not model: the HUB's end of a phone's connection is never told it died (ReTiCA's
// `MessagingWorld` does the same), so the hub keeps its slot for the phone and goes on routing
// into it and answering path requests from its cache. One exception, for the push rule only: a
// phone that closes its socket while silenced on the hub (an iPhone backgrounded after it left the
// Wi-Fi) is pushed for only once the hub's own end would have died, 24 or 29 s after the cut
// (`recordPush`); before that what the hub writes for it is lost. SYN retry timing within the connect
// timeout; a dial into a silent network that the far end later answers late; the app's
// Wi-Fi-avoiding redial after a dial that TIMED OUT over Wi-Fi (after a refused one it is
// modelled, `WorldSocket.open`); a Mac with a second interface (Ethernet); a hub connection that
// came up over cellular is treated as any other afterwards.
//
// Reading what each medium carried: `arrivalMedia(of:since:)` (the media by which a DATA or
// LINKREQUEST packet for a phone's delivery destination reached its app), `pathRequests(by:for:
// since:)` and `fullAnnounces(by:since:)` (what a phone's app handed its interfaces, by parsing
// every frame and LAN datagram it wrote, whether or not it arrived), `interfaceUps(of:)` (sampled
// at every pass of the network), `dialTimeouts(of:on:)`.

/// A phone's network as its dials see it (`WorldSocket.open`).
private struct DialPath: Sendable {
    /// The phone's path monitor (`Phone.networkPath`), the world's record of its network: Wi-Fi
    /// until `changeNetwork` (or a cell) reports cellular; a monitor that has not reported yet is
    /// on the Wi-Fi the phone is on.
    let network: NetworkPathTracker
    /// An iPhone has cellular beside its Wi-Fi; a Mac has no interface but Wi-Fi.
    let hasCellular: Bool
    /// A dial on `.any` goes over Wi-Fi (the path ReTiCA reads, `currentPath.usesInterfaceType(.wifi)`).
    var overWiFi: Bool { network.current == .wifi || network.current == .unknown }
}

/// One mock TCP connection. A client (phone or propagation node) has one, to the hub; the hub has
/// one per client.
private final class WorldSocket: Sendable {
    enum Role: Sendable, Equatable {
        /// A client's connection to the hub.
        case uplink
        /// The hub's connection to the client of that name.
        case downlink(String)
        /// A phone's dial of the TCP listener of the phone of that name (see "The TCP listener").
        case listenerDial(String)
    }

    static let port: UInt16 = 4242
    let role: Role
    let host: String
    /// The host the product's route rule sees for this dial (`open`): a listener dial is of the
    /// other phone's LAN address, a private literal; anything else of its name.
    var routeHost: String {
        if case let .listenerDial(name) = role { return Phone.listenerLANAddress(of: name) }
        return host
    }
    /// What the store wrote, oldest first, each with the instant of the world clock it was written
    /// (a deaf hub judges a frame by when it was written, not when the world carried it).
    let out = LockIsolated<[(frame: Data, writtenAt: TestClock<Duration>.Instant)]>([])
    /// Closed by its owner: nothing written to it arrives, nothing reaches it, until the next open.
    let down = LockIsolated(false)
    /// The far end refuses a dial made before this instant of the world clock (`Hub.refuse`).
    let refusedUntil = LockIsolated<TestClock<Duration>.Instant?>(nil)
    /// Dials the far end refused.
    let refusedDials = LockIsolated(0)
    /// When this connection last came up (its owner came online, or a dial was taken), on the world
    /// clock; nil before the first time.
    let connectedAt = LockIsolated<TestClock<Duration>.Instant?>(nil)
    /// A dial made before this instant of the world clock reaches nothing: it neither connects nor
    /// fails, as a SYN into a network with no route back (`Hub.stall`).
    let stalledUntil = LockIsolated<TestClock<Duration>.Instant?>(nil)
    /// Every dial, in order: when (world clock) and whether the far end took it.
    let dials = LockIsolated<[(at: TestClock<Duration>.Instant, accepted: Bool)]>([])
    /// While set, a hub dial is not answered at once: it waits for the world (`AppWorld.carryDials`),
    /// as a SYN into a network that does not carry (the phone silenced on the hub). A listener dial
    /// waits for the world's answer unless its far end refuses it at once (`refusedAtFarEnd`).
    let dialsWait = LockIsolated(false)
    /// A listener dial's two ends, as `refusedAtFarEnd` reads them when the app dials: the dialing
    /// phone's and the listening phone's `ListenerPath`, and the listening phone's mock listener (nil
    /// when it has none). Set by the world (`AppWorld.wireListenerPaths`); nil for any other socket.
    let farEnd = LockIsolated<(dialer: ListenerPath, listener: ListenerPath, wiring: ListenerWiring?)?>(nil)

    /// A listener dial the far end refuses at once (ruling S31): the network between the two phones
    /// carries, and the listening phone's app is not running (its process ended, so the OS closed
    /// the listening socket), or it is off the listener (`take`), or its listener is not listening
    /// on 4242 (stopped, killed, or moved with `listenPort`). A closed port answers a SYN with a
    /// reset, so the dial fails at once ("connection refused", ECONNREFUSED) and the app redials on
    /// its own backoff, 5 s after the failure (ReTiCA TCPClientInterface.swift:25-26, `reconnectDelay`;
    /// armed by `.disconnected`, :207-221), on Wi-Fi again: a listener is a LAN address, which the
    /// product never avoids Wi-Fi for (`DialRoute`, ruling S42; see `open`). Into a network that does not carry (either phone silenced
    /// on the listener) the SYN gets no answer, so the dial waits for the world (`carryDials`).
    var refusedAtFarEnd: Bool {
        guard let far = farEnd.value else { return false }
        guard far.dialer.online.value, !far.dialer.silenced.value, !far.listener.silenced.value else { return false }
        if !far.listener.online.value || far.listener.taken.value { return true }
        guard let wiring = far.wiring else { return true }
        return !wiring.live.value || wiring.port.value != WorldSocket.port
    }
    /// When the dial now waiting for the world's answer was made; nil when none waits.
    let pendingSince = LockIsolated<TestClock<Duration>.Instant?>(nil)
    /// Counts every open and close: a connection the world tied to this socket ended when it changes.
    let generation = LockIsolated(0)
    /// Dials that got no answer within the connect timeout: when made, when they failed.
    let timedOutDials = LockIsolated<[(dialedAt: TestClock<Duration>.Instant, failedAt: TestClock<Duration>.Instant)]>([])
    /// The owner's network as its dials see it, set for a phone (`AppWorld.phone`); nil for the
    /// hub's ends, the propagation node and a correspondent, which sit on a wired network: no dial
    /// of theirs goes over Wi-Fi, so none is ever made to avoid it.
    let dialPath = LockIsolated<DialPath?>(nil)
    /// The dial now open or waiting: the route it took, whether it went over Wi-Fi, and the
    /// process's next-route slot its ending writes (see `open`).
    private let current = LockIsolated<(route: DialRoute, overWiFi: Bool, next: LockIsolated<DialRoute>)?>(nil)
    /// The dial now waiting went off Wi-Fi over cellular to a listener's LAN address, which cellular
    /// does not reach: it gets no answer and fails at the connect timeout (`AppWorld.carryDials`).
    let offWiFiUnreachable = LockIsolated(false)
    /// Every dial the app made, in order: when (world clock) and its route. `dials` holds what the
    /// far end saw; a dial with no path at all (off Wi-Fi on a Mac) is only here.
    let routeLog = LockIsolated<[(at: TestClock<Duration>.Instant, route: DialRoute)]>([])
    private let clock: TestClock<Duration>

    private struct Channel {
        var stream: AsyncStream<TCPEvent>
        var input: AsyncStream<TCPEvent>.Continuation
        var opens = 0
    }
    private let channel: LockIsolated<Channel>

    init(role: Role, host: String, clock: TestClock<Duration>) {
        self.role = role
        self.host = host
        self.clock = clock
        let (stream, input) = AsyncStream<TCPEvent>.makeStream()
        channel = LockIsolated(Channel(stream: stream, input: input))
    }

    /// Where the world hands this connection what arrives for it.
    var input: AsyncStream<TCPEvent>.Continuation { channel.value.input }

    /// The store dials. The first dial gets the stream the world has fed since the socket was made
    /// (it is told `.connected` when its owner comes online); every later dial is a fresh
    /// connection, up as soon as it opens, so a stale stream can never be read again. While the
    /// far end refuses (`refusedUntil`, or a listener dial's `refusedAtFarEnd`), a dial fails at
    /// once (`.disconnected`, then the stream ends) and the socket stays down.
    ///
    /// The dial's route (final review F-2). ReTiCA keeps one `NWConnectionActor` per slot for the
    /// life of the process (TCPConnectionPool.swift:45-46), and each dial takes the route its
    /// previous one left (`route = nextRoute; nextRoute = .any`, TCPConnection.swift:157-160). A
    /// refusal arrives as `.waiting` and ends the dial through `endOfDial` (:192-203, :213-218),
    /// which sets the next route by `DialRoute.next` (:79-81): after a refused dial over Wi-Fi the
    /// next one is made with Wi-Fi prohibited (:123), and the one after that may use Wi-Fi again;
    /// but never after a dial to a LAN address (`DialRoute.isLocalAddress`, ReTiCA S42 fix of IS-33):
    /// cellular cannot reach one. The route rule is given the host the product would see
    /// (`routeHost`): the hub's name, a hostname, keeps the avoidance; a listener dial is of the
    /// other phone's LAN address (a private literal, `Phone.listenerLANAddress`; the world's entry
    /// names the phone only to wire the dial), so a refused one is redialled on Wi-Fi 5 s later.
    /// `next` is this process's slot for that route (`Wiring.apply` makes one per process). What
    /// an off-Wi-Fi dial reaches here:
    ///  - a Mac (no interface but Wi-Fi): no path, so it fails at once, never leaving the machine
    ///    (not in `dials`), and the next dial, 5 s later, goes over Wi-Fi: a refused Wi-Fi dial of
    ///    the hub is followed by the next Wi-Fi dial 10 s later;
    ///  - an iPhone's dial of a listener: over cellular to a LAN address, which it does not reach,
    ///    so it waits out the connect timeout (15 s, :114). Since the S42 fix no refused listener
    ///    dial leads here; the branch stays for a listener named by a hostname;
    ///  - an iPhone's dial of the hub: over cellular, which reaches the hub (as `changeNetwork` has
    ///    it), so it is answered as any hub dial is: refused while the hub refuses, else connected
    ///    (and that connection rides cellular; nothing here models it differently afterwards).
    /// Reference redials on the same route after `RECONNECT_WAIT` = 5 s (RNS TCPInterface.py:80,
    /// :253-277). NOT modelled: the product also avoids Wi-Fi after a dial over it that TIMED OUT
    /// (`.failed`, :189-191, through the same `endOfDial`); here a timed-out dial leaves the next
    /// one on `.any`, so a silenced Mac redials into the silence 5 s earlier than it would, and a
    /// silenced iPhone never tries cellular (whether cellular reaches the hub during a silence is
    /// a premise the world does not state).
    func open(next: LockIsolated<DialRoute>) -> AsyncStream<TCPEvent> {
        let now = clock.now
        generation.withValue { $0 += 1 }
        let route = next.value
        next.setValue(.any)
        routeLog.withValue { $0.append((now, route)) }
        let path = dialPath.value
        // Over Wi-Fi only on the `.any` route of a phone whose network is Wi-Fi.
        let overWiFi = route == .any && (path?.overWiFi ?? false)
        current.setValue((route, overWiFi, next))
        offWiFiUnreachable.setValue(false)
        let refusedByFarEnd = refusedAtFarEnd
        let isListenerDial: Bool = if case .listenerDial = role { true } else { false }
        return channel.withValue { channel in
            channel.opens += 1
            if route == .avoidWiFi, !(path?.hasCellular ?? false) {
                // No path off Wi-Fi: `.waiting` at once, so `endOfDial` (the next dial is `.any`).
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                input.yield(.disconnected(reason: endOfDial("no network path", next: next)))
                input.finish()
                channel.stream = stream
                channel.input = input
                down.setValue(true)
                return stream
            }
            if route == .avoidWiFi, isListenerDial {
                // Over cellular to a LAN address: no answer until the connect timeout.
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                channel.stream = stream
                channel.input = input
                down.setValue(true)
                offWiFiUnreachable.setValue(true)
                pendingSince.setValue(now)
                return stream
            }
            if refusedByFarEnd || refusedUntil.value.map({ now < $0 }) == true {
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                input.yield(.disconnected(reason: endOfDial("connection refused", next: next)))
                input.finish()
                channel.stream = stream
                channel.input = input
                down.setValue(true)
                refusedDials.withValue { $0 += 1 }
                dials.withValue { $0.append((now, false)) }
                return stream
            }
            if let until = stalledUntil.value, now < until {
                // Nothing ever arrives on it and it never ends: the dial stays `.connecting`.
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                channel.stream = stream
                channel.input = input
                down.setValue(true)
                dials.withValue { $0.append((now, false)) }
                return stream
            }
            // A listener dial its far end does not refuse, or a hub dial into a network that does
            // not carry: no answer yet. The world answers it (`AppWorld.carryDials`): connected,
            // refused, or timed out.
            if isListenerDial || dialsWait.value {
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                channel.stream = stream
                channel.input = input
                down.setValue(true)
                pendingSince.setValue(now)
                return stream
            }
            dials.withValue { $0.append((now, true)) }
            if channel.opens == 1 { return channel.stream }
            let (stream, input) = AsyncStream<TCPEvent>.makeStream()
            input.yield(.connected)
            channel.stream = stream
            channel.input = input
            down.setValue(false)
            connectedAt.setValue(now)
            return stream
        }
    }

    /// The connection dies under its owner for `reason` (`AppWorld.carryDeaths`, a listener's close
    /// or stop): the owner hears `.disconnected`, the stream ends, the socket is down.
    func drop(reason: String) {
        channel.withValue { channel in
            channel.input.yield(.disconnected(reason: reason))
            channel.input.finish()
        }
        down.setValue(true)
    }

    /// When its owner last closed it (world clock); nil before the first close.
    let closedAt = LockIsolated<TestClock<Duration>.Instant?>(nil)

    /// The owner closed it. The hub sees a dormant interface once the FIN reaches it, or, when the
    /// owner was silenced on the hub at the close, once its own end dies (`AppWorld.recordPush`); a
    /// listener is told when the FIN can reach it (`AppWorld.carryListenerDials`).
    func close() {
        down.setValue(true)
        pendingSince.setValue(nil)
        offWiFiUnreachable.setValue(false)
        generation.withValue { $0 += 1 }
        closedAt.setValue(clock.now)
    }

    /// How a dial that did not connect ends, as ReTiCA's `endOfDial` (TCPConnection.swift:213-218)
    /// ends it: the next dial's route from `DialRoute.next` (the product's own rule), and the
    /// reason worded as the product words it, which the app's dial history records.
    private func endOfDial(_ reason: String, next: LockIsolated<DialRoute>) -> String {
        guard let dial = current.value else { return reason }
        let following = DialRoute.next(after: dial.route, connected: false, overWiFi: dial.overWiFi, host: routeHost)
        next.setValue(following)
        var text = dial.route == .avoidWiFi ? "\(reason) (off Wi-Fi)" : reason
        if following == .avoidWiFi { text += "; next dial avoids Wi-Fi" }
        return text
    }

    /// The world answers the dial waiting on this socket: connected (it carries from now on), or
    /// failed with `reason` (the stream ends). `timedOut`: it failed by the connect timeout, which
    /// leaves the next dial on `.any` (unmodelled, see `open`); a refusal ends it by `endOfDial`.
    func answerDial(connected: Bool, reason: String = "connection refused", timedOut: Bool = false) {
        let now = clock.now
        guard let since = pendingSince.value else { return }
        pendingSince.setValue(nil)
        let offWiFi = current.value?.route == .avoidWiFi
        offWiFiUnreachable.setValue(false)
        let text: String = if connected { reason } else if timedOut {
            offWiFi ? "\(reason) (off Wi-Fi)" : reason
        } else if let next = current.value?.next {
            endOfDial(reason, next: next)
        } else {
            reason
        }
        channel.withValue { channel in
            if connected {
                channel.input.yield(.connected)
                down.setValue(false)
                connectedAt.setValue(now)
            } else {
                channel.input.yield(.disconnected(reason: text))
                channel.input.finish()
                down.setValue(true)
            }
        }
        dials.withValue { $0.append((since, connected)) }
        if timedOut { timedOutDials.withValue { $0.append((since, now)) } }
    }

    /// The connection breaks under its owner (a reset from the far end, a lost route): the owner's
    /// open stream reports `.disconnected` and ends, and the socket is down until the next open.
    func drop() {
        channel.withValue { channel in
            channel.input.yield(.disconnected(reason: "connection reset by peer"))
            channel.input.finish()
        }
        down.setValue(true)
    }

    /// The far end reset the connection: the owner hears `.disconnected` and the stream ends.
    func reset() { drop() }

    /// The store writes `frame`.
    func write(_ frame: Data) {
        let now = clock.now
        out.withValue { $0.append((frame, now)) }
    }

    /// The pool key the owning store dials it by (`TCPClientInterface.State.connectionKey`).
    var key: String { "\(host):\(WorldSocket.port)" }
}

/// What a phone's AutoInterface driver wrote.
private enum LANDatagram: Sendable {
    case multicast(token: Data)
    case unicast(addr: String, port: UInt16, datagram: Data)
}

/// The mock AutoInterface driver of one phone on the LAN (see "The LAN" at the top of this file).
private final class LANWiring: Sendable {
    let nic: AutoNIC
    private let clock: TestClock<Duration>
    /// What the driver sent, oldest first, while a session was live, each with the instant of the
    /// world clock it was sent (the cost readers stamp what the app wrote with it).
    let out = LockIsolated<[(datagram: LANDatagram, writtenAt: TestClock<Duration>.Instant)]>([])
    /// Each session's event stream, oldest first; the last is current.
    let sessions = LockIsolated<[AsyncStream<AutoSocketEvent>.Continuation]>([])
    /// A session is running: between `run` and `stop` (or the next `run`).
    let live = LockIsolated(false)

    init(linkLocal: String, clock: TestClock<Duration>) {
        nic = AutoNIC(name: "en0", index: 4, linkLocals: [linkLocal])
        self.clock = clock
    }

    var linkLocal: String { nic.linkLocals[0] }

    /// Hand `event` to the current session, if one is live.
    func deliver(_ event: AutoSocketEvent) {
        guard live.value else { return }
        sessions.value.last?.yield(event)
    }

    var driver: AutoInterfaceDriver {
        AutoInterfaceDriver(
            interfaces: { [nic] in [nic] },
            run: { [sessions, live] _ in
                let session = AsyncStream<AutoSocketEvent>.makeStream()
                // A second `run` ends the previous session.
                sessions.withValue {
                    $0.last?.finish()
                    $0.append(session.continuation)
                }
                live.setValue(true)
                return session.stream
            },
            rebind: { _ in }, unbind: { _ in },
            sendMulticast: { [out, live, clock] _, token, _ in
                // The live driver fails with ENXIO for a NIC that is not bound (no session).
                guard live.value else { return .failed(errno: ENXIO) }
                let now = clock.now
                out.withValue { $0.append((.multicast(token: token), now)) }
                return .sent
            },
            sendUnicast: { [out, live, clock] addr, _, port, datagram in
                // The live driver fails with ENXIO outside a session.
                guard live.value else { return .failed(errno: ENXIO) }
                let now = clock.now
                out.withValue { $0.append((.unicast(addr: addr, port: port, datagram: datagram), now)) }
                return .sent
            },
            stop: { [sessions, live] in
                live.setValue(false)
                sessions.value.last?.finish()
            })
    }

    /// The process was killed: its sockets are gone, so nothing more is sent or heard.
    func processKilled() {
        live.setValue(false)
        sessions.value.last?.finish()
    }
}

/// One process's view of the world clock, for the destination store it makes (`Phone.makeStore`).
/// Once that process is killed (`killed` set), every sleep throws as it wakes, and one started after
/// throws at once, so a timer of the dead process never acts again: the store's pending flush
/// returns without writing (DestinationStoreDatabase.swift:304, `catch { return }`).
struct ProcessClock: Clock {
    typealias Duration = Swift.Duration
    typealias Instant = TestClock<Swift.Duration>.Instant
    /// The world's clock, which keeps every pending sleep's deadline (AppWorldQuiet.swift).
    let base: WorldClock
    let killed: LockIsolated<Bool>

    var now: Instant { base.now }
    var minimumResolution: Swift.Duration { base.minimumResolution }

    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        if killed.value { throw CancellationError() }
        try await base.sleep(until: deadline, tolerance: tolerance)
        if killed.value { throw CancellationError() }
    }
}

/// The mock TCP listener of a phone that listens (see "The TCP listener" at the top of this file):
/// what the app's real `TCPServerEndpoint` asked of its `TCPListener` dependency.
private final class ListenerWiring: Sendable {
    private let clock: TestClock<Duration>
    /// Each `listen`'s event stream, oldest first; the last is current.
    let sessions = LockIsolated<[AsyncStream<TCPListenerEvent>.Continuation]>([])
    /// Listening: between `listen` and `stop`.
    let live = LockIsolated(false)
    /// Framed bytes the app wrote to an accepted connection, with when (world clock).
    let sends = LockIsolated<[(conn: TCPConnID, frame: Data, writtenAt: TestClock<Duration>.Instant)]>([])
    /// Accepted connections the app closed, in order.
    let closes = LockIsolated<[TCPConnID]>([])
    /// How many times the app stopped the listener.
    let stops = LockIsolated(0)
    /// The port of the current `listen` (nil before the first): a dial of another port is refused
    /// (`AppWorld.carryDials`), as nothing listens on it.
    let port = LockIsolated<UInt16?>(nil)
    /// How many times the app called `listen`. The live listener (ReTiCA TCPListener.swift:167-177)
    /// tears the previous listener down on a new `listen`: every accepted connection is dropped and
    /// reported `.closed` on the new stream (`AppWorld.carryListener`).
    let listens = LockIsolated(0)

    init(clock: TestClock<Duration>) { self.clock = clock }

    /// Hand `event` to the current session. False when none takes it.
    @discardableResult
    func deliver(_ event: TCPListenerEvent) -> Bool {
        guard live.value, let session = sessions.value.last, case .enqueued = session.yield(event) else { return false }
        return true
    }

    var driver: TCPListener {
        TCPListener(
            listen: { [sessions, live, port, listens] wanted in
                let session = AsyncStream<TCPListenerEvent>.makeStream()
                // A second `listen` ends the previous session.
                sessions.withValue {
                    $0.last?.finish()
                    $0.append(session.continuation)
                }
                port.setValue(wanted)
                listens.withValue { $0 += 1 }
                live.setValue(true)
                session.continuation.yield(.started)
                return session.stream
            },
            send: { [sends, clock] conn, frame in
                let now = clock.now
                sends.withValue { $0.append((conn, frame, now)) }
            },
            close: { [closes] conn in closes.withValue { $0.append(conn) } },
            stop: { [sessions, live, stops] in
                live.setValue(false)
                stops.withValue { $0 += 1 }
                sessions.value.last?.finish()
            })
    }

    /// The process that listened was killed: the OS closes the listening socket and every accepted
    /// connection, as a `stop` would, with no call from the app.
    func processKilled() {
        guard live.value else { return }
        live.setValue(false)
        stops.withValue { $0 += 1 }
        sessions.value.last?.finish()
    }
}

/// What a listener dial needs to know of one phone when the app dials (`WorldSocket.refusedAtFarEnd`),
/// outside the main actor: a copy of its port's `online`, and of whether `silenced` and `taken`
/// hold `.listener`, kept current by the port on every change.
private final class ListenerPath: Sendable {
    let online = LockIsolated(false)
    let silenced = LockIsolated(false)
    let taken = LockIsolated(false)
}

/// A medium the world carries for a phone (`AppWorld.take`, `silence`, `routeMedium`, …).
enum AppMedium: String, CaseIterable, Hashable, Sendable, CustomTestStringConvertible {
    /// The phone's TCP client slot to the world's hub (`Phone.hubEntry`).
    case hub
    /// A direct TCP connection between two phones: one phone's TCP listener, which the other dials
    /// (`AppWorld.phone(listens:)`, `phone(dialsListenerOf:)`).
    case listener
    /// The Wi-Fi LAN (AutoInterface).
    case lan
    var testDescription: String { rawValue }
}

/// The TCP timing every live socket uses (ReTiCA `TCPSocketOptions`, TCPConnection.swift:93-106),
/// as ReTiCA's `MessagingWorld` models it (`WorldTCP`).
enum AppWorldTCP {
    /// An idle connection whose peer is silent fails after the first probe (5 s idle) and 12
    /// unanswered probes 2 s apart.
    static let keepaliveGivesUp = 5 + 12 * 2
    /// One with unacknowledged data fails after this (`TCP_USER_TIMEOUT`).
    static let userTimeout = 24
    /// A dial that gets no answer fails after this (TCPConnection.swift's connect timeout, 15 s).
    static let connectTimeout = 15
}

/// One store's attachment to the simulated network.
@MainActor
final class WorldPort {
    let name: String
    fileprivate let isHub: Bool
    fileprivate let wiring: Wiring
    fileprivate var carried: [String: Int] = [:]
    /// The owner's process is running and has dialed.
    fileprivate var online = false { didSet { let now = online; listenerPath.online.setValue(now) } }
    /// `online`, `silenced` and `taken` as a listener dial reads them (`WorldSocket.refusedAtFarEnd`).
    fileprivate let listenerPath = ListenerPath()
    /// Within reach of the hub. A phone out of range keeps its socket open but nothing moves.
    fileprivate var plugged = true
    /// Frames this store writes to the hub that are lost on the way, next first (`loseNextFrames`).
    fileprivate var framesToLose = 0
    /// The frames lost that way, oldest first.
    fileprivate(set) var lostFrames: [Data] = []
    /// The next frame this store writes to the hub that holds an announce of this destination is
    /// lost on the way (`loseNextAnnounce`); nil once it was.
    fileprivate var announceToLose: Data?
    /// The hub reads nothing this store writes to it during this span of the world clock
    /// (`Hub.deaf`); judged by each frame's write time.
    fileprivate var deafWindow: Range<TestClock<Duration>.Instant>?
    /// How many frames were lost to the deaf hub.
    fileprivate(set) var framesLostToDeafHub = 0
    /// Until this instant of the world clock, a frame this store writes that holds a request's
    /// answer (`PacketContext.response`) is not carried yet (`NodeHost.holdAnswers`).
    fileprivate var answersHeldUntil: TestClock<Duration>.Instant?
    /// LAN datagrams of this store carried so far (`wiring.lan`).
    fileprivate var lanCarried = 0
    /// While set, no LAN datagram leaves this store or reaches it (`AppWorld.leaveLAN`). Its hub
    /// socket and its AutoInterface are untouched, and the app is told nothing.
    fileprivate var offLAN = false
    /// LAN datagrams delivered to this store, by the name of the store that sent them (its own echo
    /// not counted).
    fileprivate var lanHeardFrom: [String: Int] = [:]
    /// The hub was not online when this phone launched, so its dials are refused until the hub
    /// starts (`AppWorld.connect`).
    fileprivate var refusedForAbsentHub = false
    /// Media on which nothing this phone writes arrives and nothing reaches it, its interfaces
    /// staying up (`AppWorld.silence`), with when each began (`cutSince`): each connection dies by
    /// its own keepalive (`AppWorld.carryDeaths`).
    fileprivate var silenced: Set<AppMedium> = [] { didSet { let now = silenced.contains(.listener); listenerPath.silenced.setValue(now) } }
    fileprivate var cutSince: [AppMedium: TestClock<Duration>.Instant] = [:]
    /// Silences that end when the medium's socket dies (`AppWorld.changeNetwork`: the hub socket
    /// redials over cellular).
    fileprivate var silenceEndsWhenSocketDies: Set<AppMedium> = []
    /// Media the phone is off (`AppWorld.take`): its interface went down and every dial fails.
    fileprivate var taken: Set<AppMedium> = [] { didSet { let now = taken.contains(.listener); listenerPath.taken.setValue(now) } }
    /// What the phone's listener wrote, closed and stopped that the world has carried.
    fileprivate var listenerSendsCarried = 0
    fileprivate var listenerClosesCarried = 0
    fileprivate var listenerStopsCarried = 0
    fileprivate var listenerListensCarried = 0
    /// Media on which a frame or datagram this phone writes that holds a FULL announce of its own
    /// delivery destination is lost (`AppWorld.suppressFullAnnounces`); a path response still goes.
    fileprivate var announcesSuppressed: Set<AppMedium> = []
    /// Media on which its quiet announces (context PATH_RESPONSE) are lost too.
    fileprivate var quietSuppressed: Set<AppMedium> = []
    /// The frames or datagrams lost that way, oldest first: when (time since the world began), on
    /// which medium, and whether the announce in it was quiet (context PATH_RESPONSE).
    fileprivate(set) var suppressedFrames: [(at: Duration, medium: AppMedium, quiet: Bool)] = []
    /// DATA and LINKREQUEST packets that reached this phone's app, with their destination and the
    /// medium they came by, in order (`AppWorld.arrivalMedia`).
    fileprivate(set) var arrivals: [(destination: Data, medium: AppMedium)] = []
    /// Announces that reached this phone's app (`AppWorld.announcesHeard`).
    fileprivate(set) var announcesHeard: [(destination: Data, medium: AppMedium, quiet: Bool, at: Duration)] = []
    /// Announces and path requests this phone's app wrote, one entry per interface it went on, in
    /// order (`AppWorld.pathRequests`, `fullAnnounces`).
    fileprivate(set) var control: [AppWorld.ControlPacket] = []
    /// Interfaces the running app reported connected when the world last looked, and how many times
    /// one came up (`AppWorld.interfaceUps`).
    fileprivate var lastConnected: Set<InterfaceID> = []
    fileprivate(set) var interfaceUps = 0
    /// Each of those comings up, in order, with when the world saw it (time since the world began;
    /// `AppWorld.interfaceUpLog`). Two seen at one pass share the instant.
    fileprivate(set) var interfaceUpLog: [(id: InterfaceID, at: Duration)] = []
    /// Frames and datagrams delivered to this store, by medium (`AppWorld.heard(by:on:)`).
    fileprivate var heardCount: [AppMedium: Int] = [:]

    fileprivate init(name: String, isHub: Bool, wiring: Wiring) {
        self.name = name
        self.isHub = isHub
        self.wiring = wiring
    }

    fileprivate var reachable: Bool { online && plugged }
    /// Its hub connection, nil for a store not on the hub. A store has at most one (`makePort`
    /// checks it), so `.first` over the Dictionary cannot pick between two.
    fileprivate var uplink: WorldSocket? { wiring.sockets.values.first { $0.role == .uplink } }
    /// The phone's dial of another phone's listener, nil when it dials none. At most one per phone
    /// (`makePort` checks it): a phone names at most one listener (`phone(dialsListenerOf:)`).
    fileprivate var listenerDial: WorldSocket? {
        wiring.sockets.values.first { if case .listenerDial = $0.role { true } else { false } }
    }
    /// No LAN datagram leaves it or reaches it: silenced or taken off the LAN.
    fileprivate var lanBlocked: Bool { offLAN || taken.contains(.lan) }
    /// It carries on `medium`: running, neither silenced nor taken there (and for the hub, in range).
    fileprivate func onAir(_ medium: AppMedium) -> Bool {
        guard online, !silenced.contains(medium), !taken.contains(medium) else { return false }
        switch medium {
        case .hub: return plugged
        case .lan: return !lanBlocked
        case .listener: return true
        }
    }
}

/// The mock sockets of one store and the dependencies every store of the world shares in kind.
private struct Wiring: Sendable {
    /// By pool key.
    let sockets: [String: WorldSocket]
    let clock: TestClock<Duration>
    let epoch: TestClock<Duration>.Instant
    /// Draws made so far by every store of the world, for `randomBytes`.
    let draws: LockIsolated<UInt64>
    /// `clock` as the stores sleep on it (AppWorldQuiet.swift).
    let worldClock: WorldClock
    /// The phone's AutoInterface driver, nil for a store not on the LAN.
    var lan: LANWiring? = nil
    /// The phone's TCP listener, nil for a store that does not listen in the world.
    var listener: ListenerWiring? = nil

    func apply(_ values: inout DependencyValues) {
        if let lan { values.autoInterfaceDriver = lan.driver }
        if let listener { values.tcpListener = listener.driver }
        let sockets = sockets
        // This process's route for each slot's next dial (`WorldSocket.open`): ReTiCA's pool keeps
        // one connection actor per key for the life of the process, so a new process starts `.any`.
        let routes = Dictionary(uniqueKeysWithValues: sockets.keys.map { ($0, LockIsolated(DialRoute.any)) })
        values.tcpConnectionPool = TCPConnectionPool(connection: { key in
            guard let socket = sockets[key], let next = routes[key] else {
                return TCPConnection(open: { _, _ in AsyncStream { $0.finish() } }, send: { _ in }, close: { })
            }
            return TCPConnection(
                open: { _, _ in socket.open(next: next) },
                send: { frame in socket.write(frame) },
                close: { socket.close() })
        })
        // Wall time follows the test clock, so timeouts, stamps of rows and expiries are virtual.
        let clock = clock
        let epoch = epoch
        let now = DateGenerator {
            let d = epoch.duration(to: clock.now).components
            return AppWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
        }
        values.continuousClock = worldClock
        values.date = now
        values.transportDate = now
        // Stamp searches run in real time; the world waits for each to end before a step does
        // (AppWorldQuiet.swift), so a search takes no virtual time. The live generators are named
        // because ReTiCA's test default reports an issue instead of searching: a world's messages
        // go to real nodes that check the stamp.
        let activity = worldClock.activity
        values.lxmfStampGenerator = WorldActivity.counting(LXMFStampGenerator.liveValue, activity)
        values.pathRequestStampGenerator = WorldActivity.counting(PathRequestStampGenerator.liveValue, activity)
        values.destinationStampGenerator = WorldActivity.counting(DestinationStampGenerator.liveValue, activity)
        values.linkKeyStampGenerator = WorldActivity.counting(LinkKeyStampGenerator.liveValue, activity)
        // The app stamps what it sends, as in production (`NetworkStampPolicy`).
        values.networkStampPolicy = .on
        values.withRandomNumberGenerator = WithRandomNumberGenerator(SystemRandomNumberGenerator())
        // The test default is a fixed ramp, which gives every path request the same tag, and a hub
        // drops a request whose (destination, tag) it has already seen: a second request for a
        // destination would never be answered. A per-world counter: no two draws of any store
        // are alike.
        let draws = draws
        values.randomBytes = RandomBytesGenerator { count in
            let n = draws.withValue { value -> UInt64 in
                value += 1
                return value
            }
            var bytes = Data()
            var block: UInt32 = 0
            while bytes.count < count {
                var input = withUnsafeBytes(of: n.bigEndian) { Data($0) }
                input.append(contentsOf: withUnsafeBytes(of: block.bigEndian) { Data($0) })
                bytes.append(contentsOf: SHA256.hash(data: input))
                block += 1
            }
            return bytes.prefix(count)
        }
    }
}

/// Two (or more) phones running the app, a hub and its propagation node. See the top of this file.
///
/// A "backgrounded" phone's store keeps running timers on the shared clock, which a suspended iOS
/// app does not; and the app-target delegate code (`AppDelegate`, `NotificationService`) is
/// mimicked, not run.
@MainActor
final class AppWorld {
    nonisolated static let base = Date(timeIntervalSince1970: 1_700_000_000.5)
    /// The host name every phone's node entry dials.
    nonisolated static let hubHost = "hub"

    let clock = TestClock<Duration>()
    private let epoch: TestClock<Duration>.Instant
    private var ports: [WorldPort] = []
    private(set) var phones: [Phone] = []
    private var hubs: [Hub] = []
    private var nodeHosts: [NodeHost] = []
    /// Outside correspondents (`correspondent(_:)`).
    private var correspondents: [Correspondent] = []
    private let draws = LockIsolated<UInt64>(0)
    /// Raw packets the hub pushed for each phone (by name) and no push has carried yet, oldest first.
    private var pushes: [String: [Data]] = [:]
    /// DATA packets for each phone's delivery destination carried to it over its open socket.
    private var socketArrivals: [String: [Data]] = [:]
    /// The propagation node's identity, fixed when the world is made, so a phone made before the
    /// node can already be pointed at it.
    let propagationNodeIdentity = Identity()
    /// The push hub binds a phone on a quiet announce with hops 1 too, not only a full one (see the
    /// top of this file). False: rns-push origin/main / rns-1.6 b841395, which binds on full
    /// announces only; what the hub host runs is unverified.
    var pushHubBindsQuietAnnounces = false
    /// The push hub's binding of each registered phone, by name.
    private var pushBindings: [String: PushBinding] = [:]
    /// The client that hears what the hub floods (`observer()`).
    private var observerPort: WorldPort?
    /// Distinct full announces the hub passed on to the observer: by destination, the random hash of
    /// each.
    private var floodedToObserver: [Data: Set<Data>] = [:]

    /// What the world sees its stores do, and when that has stopped (AppWorldQuiet.swift).
    let activity = WorldActivity()
    /// Run after each frame or datagram the world carries, once the stores have taken it in
    /// (`quiet()`), for a test that samples state shorter-lived than a pass of the network (the
    /// size-boundary suite reads link keys there: a refused upload's link opens and closes inside
    /// one). It must only read: it starts nothing and is not part of the quiet rule.
    var afterEachCarry: (@MainActor () -> Void)?
    /// `clock` as the stores sleep on it (see `WorldClock`).
    let worldClock: WorldClock

    init() {
        epoch = clock.now
        worldClock = WorldClock(base: clock, activity: activity)
        // Before any store exists: each `TestStore` keeps the executor setting it found and puts it
        // back when released (AppWorldQuiet.swift).
        MainSerial.keep()
    }

    /// Virtual time since the world began.
    var elapsed: Duration { epoch.duration(to: clock.now) }

    /// The instant the world began.
    var epochInstant: TestClock<Duration>.Instant { epoch }

    /// The wall-clock date of now, as every store's `\.date` reads it.
    var now: Date {
        let d = elapsed.components
        return AppWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
    }

    /// The `lxmf.propagation` address of the world's propagation node.
    var propagationNodeAddress: Data {
        Destination.hash(identityHash: propagationNodeIdentity.hash, appName: LXMessage.appName,
                         aspects: ["propagation"])
    }

    var hubIsOnline: Bool { ports.contains { $0.isHub && $0.online } }

    // MARK: Building

    /// Link-local addresses issued to phones on the LAN so far.
    private var addressesIssued = 0

    private func newLinkLocal() -> String {
        addressesIssued += 1
        return "fe80::\(addressesIssued)"
    }

    private func makePort(_ name: String, sockets: [WorldSocket], isHub: Bool = false,
                          lan: LANWiring? = nil, listener: ListenerWiring? = nil) -> WorldPort {
        // A store has at most one hub connection and one dial of a listener: `WorldPort.uplink` and
        // `listenerDial` (`.first`) rely on it (Task 11e, F-3).
        precondition(sockets.filter { $0.role == .uplink }.count <= 1, "\(name): more than one hub uplink")
        precondition(sockets.filter { if case .listenerDial = $0.role { true } else { false } }.count <= 1,
                     "\(name): more than one listener dial")
        let wiring = Wiring(sockets: Dictionary(uniqueKeysWithValues: sockets.map { ($0.key, $0) }),
                            clock: clock, epoch: epoch, draws: draws, worldClock: worldClock, lan: lan,
                            listener: listener)
        let port = WorldPort(name: name, isHub: isHub, wiring: wiring)
        ports.append(port)
        return port
    }

    /// A phone with the app installed, not launched. `usesPropagationNode`: the app is pointed at the
    /// world's propagation node (through `\.defaultPropagationHex`, the production path); false, it
    /// has none. `ratchets`: the app keeps its own ratchet ring in its Keychain, as the iOS app does;
    /// false, the ring cannot be read and ratchets stay off for the run.
    /// `platform`: an iPhone, or a Mac app running but not frontmost (it differs only in what a
    /// "propagated" push makes it do; see the top of this file). `pushRegistered`: the phone is
    /// registered with the hub (the default, as in production), so the hub pushes it the packets
    /// it writes while the phone's socket is closed and a "propagated" push for each message the
    /// node stores for it; false, the hub pushes it nothing at all.
    /// `periodicSync`: the app's periodic sync from the node runs (the default, as in production);
    /// false for a scenario that does not test it and steps coarsely across its ticks (see "The
    /// periodic sync" at the top of this file). `unreachableNode`: the person also added a second
    /// node, `Phone.unreachableEntry`, that never answers: every dial of it fails at once.
    /// `networkReported`: the app's path monitor has reported Wi-Fi; false, it has reported nothing
    /// yet (`Phone.networkPath`). `onLAN`: the app has AutoInterface available and on, and the phone
    /// is on the world's one LAN segment (see "The LAN" at the top of this file); false (the
    /// default), the app has no AutoInterface at all. `onHub`: the hub is in the app's node list
    /// (the default); false, the person disabled it, so the app has no hub slot. `listens`: the
    /// app's TCP listener (on by default in the app, `listenEnabled`) is reachable in the world;
    /// false, it listens on nothing the world carries. `dialsListenerOf`: the person added the
    /// phone of that name as a node (`Phone.listenerEntry`), so the app dials its listener (see
    /// "The TCP listener" at the top of this file).
    func phone(_ name: String, usesPropagationNode: Bool = true, ratchets: Bool = true,
               platform: Phone.Platform = .iOS, pushRegistered: Bool = true, periodicSync: Bool = true,
               unreachableNode: Bool = false, networkReported: Bool = true, onLAN: Bool = false,
               deliveryLimitKB: UInt64? = nil, onHub: Bool = true,
               listens: Bool = false, dialsListenerOf listenerHost: String? = nil) -> Phone {
        precondition(hubs.isEmpty, "make every phone before the hub: the hub gets a connection per client")
        let lan: LANWiring? = onLAN ? LANWiring(linkLocal: newLinkLocal(), clock: clock) : nil
        var sockets: [WorldSocket] = []
        if onHub { sockets.append(WorldSocket(role: .uplink, host: AppWorld.hubHost, clock: clock)) }
        if let listenerHost {
            sockets.append(WorldSocket(role: .listenerDial(listenerHost), host: listenerHost, clock: clock))
        }
        let port = makePort(name, sockets: sockets, lan: lan,
                            listener: listens ? ListenerWiring(clock: clock) : nil)
        let phone = Phone(name: name, port: port, wiring: port.wiring,
                          propagationHex: usesPropagationNode ? propagationNodeAddress.hexString : nil,
                          ratchets: ratchets, periodicSync: periodicSync, unreachableNode: unreachableNode,
                          platform: platform, onLAN: onLAN, deliveryLimitKB: deliveryLimitKB,
                          onHub: onHub, listens: listens, listenerHost: listenerHost, world: self)
        phone.pushRegistered = pushRegistered
        for socket in sockets {
            socket.dialPath.setValue(DialPath(network: phone.networkPath, hasCellular: platform == .iOS))
        }
        if networkReported { phone.networkPath.update(.wifi) }
        phones.append(phone)
        return phone
    }

    /// A client of the hub that stands for the rest of the network: it runs nothing and is online
    /// from the start, and `floodedAnnounces(of:)` counts what the hub passes on to it. Make it
    /// before the hub.
    func observer() {
        precondition(hubs.isEmpty, "make the observer before the hub")
        precondition(observerPort == nil, "one observer per world")
        let port = makePort("observer", sockets: [WorldSocket(role: .uplink, host: AppWorld.hubHost, clock: clock)])
        port.online = true
        observerPort = port
    }

    /// The hub every phone's TCP node connects to: a real relaying `TransportEndpoint` store, not yet
    /// online. Make it after every phone and the propagation node; it gets one connection per client.
    func hub() -> Hub {
        precondition(hubs.isEmpty, "one hub per world")
        let (store, port) = makeHubProcess()
        let hub = Hub(identity: Identity(), store: store, port: port, world: self)
        hubs.append(hub)
        return hub
    }

    /// A hub process, not started: a fresh relaying `TransportEndpoint` store with an empty memory
    /// and a fresh connection for every client.
    private func makeHubProcess() -> (TestStoreOf<TransportEndpoint>, WorldPort) {
        let clients = ports.filter { !$0.isHub }.map(\.name)
        let port = makePort(AppWorld.hubHost, sockets: clients.map { WorldSocket(role: .downlink($0), host: $0, clock: clock) },
                            isHub: true)
        let wiring = port.wiring
        let slots = IdentifiedArray(uniqueElements: clients.sorted().map {
            TCPEndpoint.State(host: $0, port: WorldSocket.port, reconnectOnDrop: false,
                              interfaceID: InterfaceID("tcp:\($0)"))
        })
        let activity = activity
        let store = TestStore(initialState: TransportEndpoint.State(tcpClients: slots)) {
            Noting(base: TransportEndpoint(), activity: activity)
        } withDependencies: {
            wiring.apply(&$0)
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        return (store, port)
    }

    /// See `Hub.restart()`.
    fileprivate func restart(_ hub: Hub) async {
        // The old process ends: its relay stops, and every connection to it goes with it.
        await hub.store.send(.stop)
        await settle()
        hub.port.online = false
        ports.removeAll { $0 === hub.port }
        weak var released: TestStoreOf<TransportEndpoint>?
        released = hub.store
        // Every client's socket is reset under it; each redials on its own (the app 5 s later).
        // A socket its owner had already closed (a backgrounded app) has nothing to reset.
        for port in ports where !port.isHub && port.online {
            if let uplink = port.uplink, !uplink.down.value { uplink.drop() }
        }
        let (store, port) = makeHubProcess()
        hub.replaceProcess(store: store, port: port)
        await quiet()
        // Each TestStore restores the executor flag it found when it is released (B.8).
        MainSerial.keep()
        #expect(released == nil, "the hub's old process is still alive after its restart")
        await hub.start()
    }

    /// `instant` of the world clock as time since the world began.
    fileprivate func sinceStart(_ instant: TestClock<Duration>.Instant) -> Duration { epoch.duration(to: instant) }

    /// A real `LXMFServiceNode` that turns node mode on when started, connected to the hub. Its stamp
    /// cost is 1, so a propagated copy's proof-of-work takes no time worth noticing. Make it before
    /// the hub.
    ///
    /// `LXMFServiceNode` announces its propagation destination only when node mode is enabled
    /// (`.setNodeMode(true)` → `.registerPropagation`, LXMFServiceNode.swift:595-600, 660-671):
    /// not when its uplink reconnects, and not periodically. By default the host enables it once,
    /// at `start()`, as a standalone ReTiCA-hosted node would. `reEnablesNodeModeOnReconnect`:
    /// the host enables it again on every new hub connection, as the APP does for its own node
    /// mode on every `interfaceConnected` (AppFeature.swift:1678-1680), so it re-announces.
    /// `limitsKB`: the node's per-transfer and per-sync limits (`LXMFServiceNode.State
    /// .propagationTransferLimitKB` / `.propagationSyncLimitKB`, LXMFServiceNode.swift:126-152), as a
    /// reference lxmd's are configurable; nil, the defaults (256 / 10,240 KB).
    func propagationNode(reEnablesNodeModeOnReconnect: Bool = false,
                         limitsKB: (transfer: Int, sync: Int)? = nil) -> NodeHost {
        precondition(hubs.isEmpty, "make the propagation node before the hub")
        precondition(nodeHosts.isEmpty, "one propagation node per world")
        let port = makePort("node", sockets: [WorldSocket(role: .uplink, host: AppWorld.hubHost, clock: clock)])
        let wiring = port.wiring
        let identity = propagationNodeIdentity
        let endpoint = TransportEndpoint.State(tcpClients: [
            TCPEndpoint.State(host: AppWorld.hubHost, port: WorldSocket.port, reconnectOnDrop: true,
                              interfaceID: InterfaceID("tcp:\(AppWorld.hubHost)")),
        ])
        let activity = activity
        var initial = LXMFServiceNode.State(identity: identity, endpoint: endpoint, targetStampCost: 1)
        if let limitsKB {
            initial.propagationTransferLimitKB = limitsKB.transfer
            initial.propagationSyncLimitKB = limitsKB.sync
        }
        let store = TestStore(initialState: initial) {
            Noting(base: LXMFServiceNode(), activity: activity)
        } withDependencies: {
            wiring.apply(&$0)
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        let host = NodeHost(identity: identity, store: store, port: port, world: self)
        host.reEnablesNodeModeOnReconnect = reEnablesNodeModeOnReconnect
        nodeHosts.append(host)
        return host
    }

    /// Someone on another LXMF app (as Sideband or MeshChat users can, whether or not the recipient
    /// is online) who sends through the propagation node by choice: a real library `LXMFNode` store,
    /// connected to the hub, pointed at the world's node. Make it before the hub; `start()` it after
    /// the hub and before the node, so it hears the node's announce.
    func correspondent(_ name: String) -> Correspondent {
        precondition(hubs.isEmpty, "make the correspondent before the hub")
        let port = makePort(name, sockets: [WorldSocket(role: .uplink, host: AppWorld.hubHost, clock: clock)])
        let wiring = port.wiring
        let identity = Identity()
        let endpoint = TransportEndpoint.State(tcpClients: [
            TCPEndpoint.State(host: AppWorld.hubHost, port: WorldSocket.port, reconnectOnDrop: true,
                              interfaceID: InterfaceID("tcp:\(AppWorld.hubHost)")),
        ])
        let activity = activity
        let received = LockIsolated<[Correspondent.Arrival]>([])
        let store = TestStore(initialState: LXMFNode.State(identity: identity, endpoint: endpoint)) {
            Noting(base: CombineReducers {
                // What their app shows: every message the node hands it (`.messageReceived`).
                Reduce<LXMFNode.State, LXMFNode.Action> { _, action in
                    if case let .delegate(.messageReceived(message, validated, method)) = action {
                        received.withValue { $0.append(Correspondent.Arrival(message: message, validated: validated, method: method)) }
                    }
                    return .none
                }
                LXMFNode()
            }, activity: activity)
        } withDependencies: {
            wiring.apply(&$0)
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        let correspondent = Correspondent(name: name, identity: identity, store: store, port: port, world: self,
                                          received: received)
        correspondents.append(correspondent)
        return correspondent
    }

    /// The owner of `port` is up and dials: its connection reports `.connected` (buffered until the
    /// store opens it).
    /// A phone on the LAN may come up with no hub online: its uplink is then refused (each dial
    /// fails at once, the app redials 5 s later, off Wi-Fi after a refusal over it: `WorldSocket.open`) until the hub's process starts, which lifts the
    /// refusal for every such phone.
    fileprivate func connect(_ port: WorldPort) {
        port.online = true
        wireListenerPaths()
        if port.isHub {
            for client in ports where client.refusedForAbsentHub {
                client.refusedForAbsentHub = false
                client.uplink?.refusedUntil.setValue(nil)
            }
        } else if port.wiring.lan != nil, !hubIsOnline {
            port.refusedForAbsentHub = true
            port.uplink?.refusedUntil.setValue(clock.now.advanced(by: .seconds(365 * 24 * 3600)))
            return
        }
        // By key: the hub's downlinks come up in a fixed order, not the Dictionary's hash-seeded one
        // (Task 11e, F-3; the same as MessagingWorld's `socketsInOrder`).
        for socket in port.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
            // A listener dial is answered by the world when the app makes it (`carryDials`).
            if case .listenerDial = socket.role { continue }
            socket.connectedAt.setValue(clock.now)
            socket.input.yield(.connected)
            connectOrder[port.name, default: []].append(socket.key)
        }
    }

    /// The order in which the world told each store's connections they were up (`connect`), the
    /// order it answered each store's waiting dials (`carryDials`), and the order in which each
    /// listener's accepted connections died (`carryDeaths`): what AppWorldDeterminismTests checks.
    private(set) var connectOrder: [String: [String]] = [:]
    private(set) var dialAnswerOrder: [String: [String]] = [:]
    private(set) var listenerDeathOrder: [String: [UInt64]] = [:]

    /// The next `count` frames `phone` writes to the hub are lost on the way (a burst of radio
    /// noise): the app believes it sent them, the hub never reads them. Frames written while the
    /// phone is out of range or its socket is closed do not count. `framesLost(from:)` lists them.
    func loseNextFrames(from phone: Phone, _ count: Int) {
        phone.port.framesToLose = count
    }

    /// The frames `loseNextFrames` (and `loseNextAnnounce`) lost for `phone`, oldest first.
    func framesLost(from phone: Phone) -> [Data] { phone.port.lostFrames }

    /// The next announce of `phone`'s delivery destination that `phone` writes to the hub is lost
    /// on the way, with whatever else its frame holds; every other frame goes through. The app
    /// believes it announced; the hub, and so every other phone, never hears it.
    func loseNextAnnounce(from phone: Phone) {
        phone.port.announceToLose = phone.address
    }

    /// Whether `frame` holds the answer to a request on a link.
    fileprivate static func holdsAnswer(_ frame: Data) -> Bool {
        var deframer = HDLCDeframer()
        return deframer.ingest(frame).contains { raw in Packet(raw: raw)?.context == .response }
    }

    /// Whether `frame` holds an announce of `destination`.
    private static func holdsAnnounce(of destination: Data, _ frame: Data) -> Bool {
        var deframer = HDLCDeframer()
        return deframer.ingest(frame).contains { raw in
            guard let packet = Packet(raw: raw) else { return false }
            return packet.packetType == .announce && packet.destinationHash == destination
        }
    }

    // MARK: Running

    /// Where a frame written to `socket` by `sender` arrives.
    private func destinations(of socket: WorldSocket, from sender: WorldPort) -> [WorldSocket] {
        switch socket.role {
        case .uplink:
            guard !sender.silenced.contains(.hub) else { return [] }
            return ports.filter { $0.isHub && $0.reachable }
                .compactMap { $0.wiring.sockets["\(sender.name):\(WorldSocket.port)"] }
                .filter { !$0.down.value }
        case let .downlink(client):
            return ports.filter { $0.name == client && !$0.isHub && $0.reachable && !$0.silenced.contains(.hub) }
                .compactMap(\.uplink)
                .filter { !$0.down.value }
        case .listenerDial:
            return []
        }
    }

    /// Carry everything written since the last pass. Returns whether anything moved.
    private func carry() async -> Bool {
        var moved = false
        wireListenerPaths()
        noteNewConnections()
        if carryDeaths() { moved = true }
        if carryDials() { moved = true }
        for sender in ports {
            for socket in sender.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
                if case .listenerDial = socket.role { continue }
                let frames = socket.out.value
                while sender.carried[socket.key, default: 0] < frames.count {
                    let (written, writtenAt) = frames[sender.carried[socket.key, default: 0]]
                    // A held answer (`NodeHost.holdAnswers`) waits, and everything written after
                    // it on this connection waits behind it, as on one TCP stream.
                    if let until = sender.answersHeldUntil, clock.now < until, AppWorld.holdsAnswer(written) {
                        break
                    }
                    sender.carried[socket.key, default: 0] += 1
                    moved = true
                    // What the app handed this interface, whether or not it arrives.
                    if socket.role == .uplink { noteControl(written, by: sender, on: .hub, writtenAt: writtenAt) }
                    guard sender.reachable, !socket.down.value else { continue }
                    if socket.role == .uplink, sender.framesToLose > 0 {
                        sender.framesToLose -= 1
                        sender.lostFrames.append(written)
                        continue
                    }
                    if socket.role == .uplink, let destination = sender.announceToLose,
                       AppWorld.holdsAnnounce(of: destination, written) {
                        sender.announceToLose = nil
                        sender.lostFrames.append(written)
                        continue
                    }
                    if socket.role == .uplink, let deaf = sender.deafWindow, deaf.contains(writtenAt) {
                        sender.framesLostToDeafHub += 1
                        continue
                    }
                    if socket.role == .uplink, suppressesAnnounce(written, by: sender, on: .hub) { continue }
                    var frame = written
                    if sender.isHub, let hub = hubs.first {
                        guard let kept = hub.pathTableFilter(frame, now: now) else { continue }
                        frame = kept
                    }
                    recordFlood(frame, writtenTo: socket)
                    recordPush(frame, writtenTo: socket)
                    // The push hub re-pinned the phone's path to its bound connection: the frame
                    // was pushed, and does not go down the live socket.
                    if pushRepinned(frame, writtenTo: socket) { continue }
                    let reached = destinations(of: socket, from: sender)
                    for destination in reached {
                        destination.input.yield(.data(frame))
                    }
                    if !reached.isEmpty {
                        recordSocketArrival(frame, writtenTo: socket)
                        noteBindingAnnounce(frame, writtenTo: socket, by: sender)
                        if case let .downlink(client) = socket.role,
                           let phone = ports.first(where: { $0.name == client && !$0.isHub }) {
                            noteArrival(frame, at: phone, on: .hub)
                        }
                    }
                    await quiet()
                    afterEachCarry?()
                }
            }
            if await carryLAN(from: sender) { moved = true }
            if await carryListenerDial(from: sender) { moved = true }
            if await carryListener(of: sender) { moved = true }
        }
        return moved
    }

    /// Carry what `sender`'s AutoInterface driver wrote since the last pass (see "The LAN" at the top
    /// of this file). Returns whether anything moved.
    private func carryLAN(from sender: WorldPort) async -> Bool {
        guard let lan = sender.wiring.lan else { return false }
        var moved = false
        let datagrams = lan.out.value
        while sender.lanCarried < datagrams.count {
            let (datagram, writtenAt) = datagrams[sender.lanCarried]
            sender.lanCarried += 1
            moved = true
            guard sender.online else { continue }
            if case let .unicast(_, port, payload) = datagram, port == AutoInterfaceWire.defaultDataPort {
                noteControl(payload, by: sender, on: .lan, framed: false, writtenAt: writtenAt)
            }
            let source = lan.linkLocal
            // The sender's own multicast comes back to it (the echo), on the LAN or not: the
            // kernel loops it back.
            if case let .multicast(token) = datagram {
                lan.deliver(.datagram(nic: lan.nic.name, plane: .multicastDiscovery, source: source,
                                      sourceScope: lan.nic.index, payload: token))
            }
            guard !sender.lanBlocked else { continue }
            if case let .unicast(_, port, payload) = datagram, port == AutoInterfaceWire.defaultDataPort,
               suppressesAnnounce(payload, by: sender, on: .lan, framed: false) { continue }
            for receiver in ports where receiver !== sender && receiver.online && !receiver.lanBlocked {
                guard let theirs = receiver.wiring.lan, theirs.live.value else { continue }
                let nic = theirs.nic
                let event: AutoSocketEvent
                switch datagram {
                case let .multicast(token):
                    event = .datagram(nic: nic.name, plane: .multicastDiscovery, source: source,
                                      sourceScope: nic.index, payload: token)
                case let .unicast(addr, port, payload):
                    guard addr == theirs.linkLocal else { continue }
                    event = .datagram(nic: nic.name,
                                      plane: port == AutoInterfaceWire.defaultDataPort ? .data : .unicastDiscovery,
                                      source: source, sourceScope: nic.index, payload: payload)
                    if port == AutoInterfaceWire.defaultDataPort, theirs.live.value {
                        noteArrival(payload, at: receiver, on: .lan, framed: false)
                    }
                }
                receiver.lanHeardFrom[sender.name, default: 0] += 1
                theirs.deliver(event)
            }
            await quiet()
            afterEachCarry?()
        }
        return moved
    }

    // MARK: The TCP listener, dials and deaths

    /// The listener's end of one accepted connection: the phone that dialed it and its socket.
    /// `orphanedAt`: the dialer's end went (a close or a redial) while no FIN could reach the
    /// listener, so this end lingers until its keepalive gives up, counted from then.
    private struct ListenerEnd {
        var dialer: WorldPort
        var socket: WorldSocket
        var orphanedAt: TestClock<Duration>.Instant?
        /// `ListenerWiring.listens` when it was accepted: a later `listen` drops it.
        var listenGeneration = 0
    }
    /// The dialer's end of one connection: the listener and the connection, and the generation of
    /// the dialer's socket it belongs to (a later open or close of the socket ends it).
    private struct DialerEnd {
        var listener: String
        var conn: UInt64
        var generation: Int
        var orphanedAt: TestClock<Duration>.Instant?
    }
    /// The last connection id each listening phone's process issued, by its name. Numbered from 1 in
    /// every process, as the live listener does (ReTiCA TCPListener.swift:140, :219-220: `nextID`
    /// is the listener's own counter), so a relaunched app's first accepted connection is
    /// `tcpserver:1` again, whoever dialed it (`processStarted`).
    private var connsIssued: [String: UInt64] = [:]

    /// A new process of `phone` starts: its listener numbers its connections from 1 again.
    func processStarted(_ phone: Phone) { connsIssued[phone.name] = nil }

    /// `phone`'s process was killed (`Phone.kill`): the OS closes what it held, with no word from
    /// the app. Its hub socket and its dial of a listener close (a FIN, carried as any close is);
    /// its listener and every connection it accepted close; its AutoInterface socket goes, so it
    /// sends and hears no more datagrams.
    fileprivate func closeSockets(ofKilled phone: Phone) {
        let port = phone.port
        for socket in [port.uplink, port.listenerDial].compactMap({ $0 })
        where !socket.down.value || socket.pendingSince.value != nil {
            socket.close()
        }
        port.wiring.listener?.processKilled()
        port.wiring.lan?.processKilled()
    }

    /// By listening phone's name, then connection id.
    private var listenerEnds: [String: [UInt64: ListenerEnd]] = [:]
    /// By the dialer's socket.
    private var dialerEnds: [ObjectIdentifier: DialerEnd] = [:]

    private func phonePort(_ name: String) -> WorldPort? { ports.first { $0.name == name && !$0.isHub } }

    /// Hands each listener dial its two ends (`WorldSocket.farEnd`), so the dial reads, when the app
    /// makes it, whether the far end refuses it at once (`refusedAtFarEnd`). Each `ListenerPath`
    /// follows its port on every change; only the pairing is set here, at every launch and pass.
    private func wireListenerPaths() {
        for port in ports where !port.isHub {
            guard let socket = port.listenerDial, case let .listenerDial(name) = socket.role,
                  let target = phonePort(name) else { continue }
            if socket.farEnd.value?.listener === target.listenerPath { continue }
            socket.farEnd.setValue((port.listenerPath, target.listenerPath, target.wiring.listener))
        }
    }

    /// Answer every dial that waits (`WorldSocket.pendingSince`). A hub dial connects at the first
    /// pass once the phone carries on the hub again (a retried SYN gets through), else fails after
    /// `AppWorldTCP.connectTimeout`. A listener dial: into a network that does not carry (either
    /// phone silenced there) it waits the same way; to a phone whose app is not running, or that
    /// does not listen (stopped, killed, taken off the medium, another port) it is refused (made
    /// then, it was already refused when the app dialed: `WorldSocket.refusedAtFarEnd`); else the
    /// listener accepts it (`.accepted`) and the dialer is connected.
    private func carryDials() -> Bool {
        var moved = false
        for port in ports where !port.isHub {
            // By key: a phone's hub dial and its listener dial are answered in a fixed order (Task
            // 11e, F-3), so the app hears the two answers in the same order on every run.
            for socket in port.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
                guard let since = socket.pendingSince.value else { continue }
                defer {
                    if socket.pendingSince.value == nil { dialAnswerOrder[port.name, default: []].append(socket.key) }
                }
                let waited = clock.now >= since.advanced(by: .seconds(AppWorldTCP.connectTimeout))
                switch socket.role {
                case .uplink:
                    // After `changeNetwork` only the connection that rode the Wi-Fi is cut: a new
                    // dial (the old socket closed by the app, as a backgrounded iPhone does) goes
                    // over cellular, so the silence ends with it.
                    if port.online, port.silenceEndsWhenSocketDies.contains(.hub) {
                        port.silenceEndsWhenSocketDies.remove(.hub)
                        port.silenced.remove(.hub)
                        port.cutSince[.hub] = nil
                        socket.dialsWait.setValue(false)
                    }
                    if port.online, !port.silenced.contains(.hub), hubIsOnline {
                        socket.answerDial(connected: true)
                        moved = true
                    } else if waited {
                        socket.answerDial(connected: false, reason: "connect timed out", timedOut: true)
                        moved = true
                    }
                case let .listenerDial(name):
                    // An iPhone's off-Wi-Fi dial went over cellular, which does not reach the
                    // listener's LAN address: no answer, then the connect timeout (`WorldSocket.open`).
                    if socket.offWiFiUnreachable.value {
                        if waited {
                            socket.answerDial(connected: false, reason: "connect timed out", timedOut: true)
                            moved = true
                        }
                        continue
                    }
                    guard let target = phonePort(name), let listener = target.wiring.listener else {
                        socket.answerDial(connected: false)
                        moved = true
                        continue
                    }
                    // Into a network that does not carry the SYN gets no answer. The listening
                    // phone's app not running is NOT that: its OS closed the port, which refuses
                    // (below; ruling S31; `WorldSocket.refusedAtFarEnd` refuses such a dial when it
                    // is made, so only a dial made while the network did not carry gets here).
                    let silent = !port.online || port.silenced.contains(.listener)
                        || target.silenced.contains(.listener)
                    if silent {
                        if waited {
                            socket.answerDial(connected: false, reason: "connect timed out", timedOut: true)
                            moved = true
                        }
                        continue
                    }
                    moved = true
                    // Every dial is of port 4242 (`Phone.listenerEntry`); a listener moved to
                    // another port (`listenPort`) has nothing listening there.
                    guard target.online, listener.live.value, listener.port.value == WorldSocket.port,
                          !target.taken.contains(.listener) else {
                        socket.answerDial(connected: false)
                        continue
                    }
                    let conn = (connsIssued[name] ?? 0) + 1
                    connsIssued[name] = conn
                    listenerEnds[name, default: [:]][conn] = ListenerEnd(dialer: port, socket: socket,
                                                                         listenGeneration: listener.listens.value)
                    dialerEnds[ObjectIdentifier(socket)] = DialerEnd(listener: name, conn: conn,
                                                                     generation: socket.generation.value)
                    listener.deliver(.accepted(TCPConnID(conn)))
                    socket.answerDial(connected: true)
                case .downlink:
                    break
                }
            }
        }
        return moved
    }

    /// Ends of connections that have stopped carrying long enough die, and their app is told. Every
    /// live socket runs TCP keepalive and a user timeout (ReTiCA TCPConnection.swift:93-106): an end
    /// that wrote since its connection stopped carrying dies `AppWorldTCP.userTimeout` (24 s) after,
    /// an idle one `keepaliveGivesUp` (29 s) after. Each end judges for itself. The hub's own end of
    /// a phone's connection is never told (see the top of this file).
    private func carryDeaths() -> Bool {
        var moved = false
        func dies(cut: TestClock<Duration>.Instant, wrote: Bool) -> Bool {
            clock.now >= cut.advanced(by: .seconds(wrote ? AppWorldTCP.userTimeout : AppWorldTCP.keepaliveGivesUp))
        }
        for port in ports where !port.isHub && port.online {
            if let socket = port.uplink, !socket.down.value, socket.pendingSince.value == nil,
               port.silenced.contains(.hub), let cut = port.cutSince[.hub],
               dies(cut: cut, wrote: socket.out.value.contains { $0.writtenAt >= cut }) {
                moved = true
                socket.drop(reason: "keepalive gave up")
                if port.silenceEndsWhenSocketDies.remove(.hub) != nil {
                    port.silenced.remove(.hub)
                    port.cutSince[.hub] = nil
                    socket.dialsWait.setValue(false)
                }
            }
            if let socket = port.listenerDial, let end = dialerEnds[ObjectIdentifier(socket)],
               end.generation == socket.generation.value, !socket.down.value {
                let cuts = [port.cutSince[.listener], phonePort(end.listener)?.cutSince[.listener], end.orphanedAt]
                if let cut = cuts.compactMap({ $0 }).min(),
                   dies(cut: cut, wrote: socket.out.value.contains { $0.writtenAt >= cut }) {
                    moved = true
                    dialerEnds[ObjectIdentifier(socket)] = nil
                    socket.drop(reason: "keepalive gave up")
                }
            }
        }
        // By listener name, then connection id: the order the listeners are told of their deaths
        // (Task 11e, F-3).
        for (name, ends) in listenerEnds.sorted(by: { $0.key < $1.key }) {
            guard let listenerPort = phonePort(name), listenerPort.online, let listener = listenerPort.wiring.listener
            else { continue }
            for (conn, end) in ends.sorted(by: { $0.key < $1.key }) {
                let cuts = [listenerPort.cutSince[.listener], end.dialer.cutSince[.listener], end.orphanedAt]
                guard let cut = cuts.compactMap({ $0 }).min() else { continue }
                let wrote = listener.sends.value.contains { $0.conn.rawValue == conn && $0.writtenAt >= cut }
                guard dies(cut: cut, wrote: wrote) else { continue }
                moved = true
                listenerEnds[name]?[conn] = nil
                listener.deliver(.closed(TCPConnID(conn), reason: "keepalive gave up"))
                listenerDeathOrder[name, default: []].append(conn)
            }
        }
        return moved
    }

    /// Both ends of a listener connection carry: each phone runs and is on the medium.
    private func listenerCarries(_ a: WorldPort, _ b: WorldPort) -> Bool {
        a.online && b.online && !a.silenced.contains(.listener) && !b.silenced.contains(.listener)
    }

    /// What `sender` wrote to its dial of another phone's listener since the last pass, and a close
    /// or redial of it: the listener is told the old connection closed if the FIN reaches it, else
    /// its end lingers until its keepalive gives up.
    private func carryListenerDial(from sender: WorldPort) async -> Bool {
        guard let socket = sender.listenerDial, case let .listenerDial(name) = socket.role,
              let target = phonePort(name) else { return false }
        var moved = false
        let id = ObjectIdentifier(socket)
        if let end = dialerEnds[id], end.generation != socket.generation.value {
            moved = true
            dialerEnds[id] = nil
            // The listener's end of THIS socket's connection: a later process may have issued the
            // same id to another dialer.
            if listenerEnds[name]?[end.conn]?.socket === socket {
                if listenerCarries(sender, target) {
                    listenerEnds[name]?[end.conn] = nil
                    target.wiring.listener?.deliver(.closed(TCPConnID(end.conn), reason: nil))
                } else {
                    listenerEnds[name]?[end.conn]?.orphanedAt = clock.now
                }
            }
        }
        let frames = socket.out.value
        while sender.carried[socket.key, default: 0] < frames.count {
            let (frame, writtenAt) = frames[sender.carried[socket.key, default: 0]]
            sender.carried[socket.key, default: 0] += 1
            moved = true
            noteControl(frame, by: sender, on: .listener, writtenAt: writtenAt)
            guard !socket.down.value, let end = dialerEnds[id], end.generation == socket.generation.value,
                  listenerEnds[name]?[end.conn]?.socket === socket, listenerCarries(sender, target) else { continue }
            if suppressesAnnounce(frame, by: sender, on: .listener) { continue }
            target.wiring.listener?.deliver(.data(TCPConnID(end.conn), frame))
            noteArrival(frame, at: target, on: .listener)
            await quiet()
            afterEachCarry?()
        }
        return moved
    }

    /// What a listening phone wrote to its accepted connections, and the connections it closed or
    /// lost with a stop: each dialer is told if the FIN reaches it, else its end lingers.
    private func carryListener(of sender: WorldPort) async -> Bool {
        guard let listener = sender.wiring.listener else { return false }
        var moved = false
        let sends = listener.sends.value
        while sender.listenerSendsCarried < sends.count {
            let (conn, frame, writtenAt) = sends[sender.listenerSendsCarried]
            sender.listenerSendsCarried += 1
            moved = true
            noteControl(frame, by: sender, on: .listener, writtenAt: writtenAt)
            guard let end = listenerEnds[sender.name]?[conn.rawValue],
                  dialerEnds[ObjectIdentifier(end.socket)]?.conn == conn.rawValue,
                  listenerCarries(sender, end.dialer) else { continue }
            if suppressesAnnounce(frame, by: sender, on: .listener) { continue }
            end.socket.input.yield(.data(frame))
            noteArrival(frame, at: end.dialer, on: .listener)
            await quiet()
            afterEachCarry?()
        }
        func endDialerSide(_ conn: UInt64, reason: String) {
            guard let end = listenerEnds[sender.name]?.removeValue(forKey: conn) else { return }
            let id = ObjectIdentifier(end.socket)
            guard dialerEnds[id]?.conn == conn else { return }
            if listenerCarries(sender, end.dialer) {
                dialerEnds[id] = nil
                end.socket.drop(reason: reason)
            } else {
                dialerEnds[id]?.orphanedAt = clock.now
            }
        }
        let closes = listener.closes.value
        while sender.listenerClosesCarried < closes.count {
            let conn = closes[sender.listenerClosesCarried]
            sender.listenerClosesCarried += 1
            moved = true
            endDialerSide(conn.rawValue, reason: "closed by the server")
        }
        let stops = listener.stops.value
        if sender.listenerStopsCarried < stops {
            sender.listenerStopsCarried = stops
            moved = true
            // A stopped listener drops every accepted connection.
            for conn in (listenerEnds[sender.name] ?? [:]).keys.sorted() {
                endDialerSide(conn, reason: "listener stopped")
            }
        }
        let listens = listener.listens.value
        if sender.listenerListensCarried < listens {
            sender.listenerListensCarried = listens
            moved = true
            // A new `listen` replaces the listener (ReTiCA TCPListener.swift:167-177): every
            // connection accepted before it is dropped, and reported closed on the new stream.
            let old = (listenerEnds[sender.name] ?? [:]).filter { $0.value.listenGeneration < listens }
            for conn in old.keys.sorted() {
                endDialerSide(conn, reason: "listener restarted")
                listener.deliver(.closed(TCPConnID(conn), reason: nil))
            }
        }
        return moved
    }

    // MARK: What a phone wrote and was handed, by medium

    /// An announce of the phone's own delivery destination (not a path response), or a path
    /// request (`requested`, `tag`), that its app handed an interface of `medium` at `at` (time
    /// since the world began).
    struct ControlPacket: Sendable {
        var fullAnnounce: Bool
        var requested: Data?
        var tag: Data?
        var medium: AppMedium
        var at: Duration
    }

    /// RNS's path-request destination: PLAIN "rnstransport"/["path","request"] (ReTiCA
    /// Transport.swift:3230-3231, internal there).
    nonisolated static let pathRequestDestination =
        Destination.hash(identityHash: nil, appName: "rnstransport", aspects: ["path", "request"])

    private static func packets(in frame: Data, framed: Bool) -> [Packet] {
        guard framed else { return Packet(raw: frame).map { [$0] } ?? [] }
        var deframer = HDLCDeframer()
        return deframer.ingest(frame).compactMap(Packet.init(raw:))
    }

    /// Records the announces of its own destination and the path requests in what a phone wrote,
    /// each stamped with when the app WROTE it (`writtenAt`, world clock), not when a pass of the
    /// network carried it: a coarse step (5 s) would otherwise move every stamp to the step's end
    /// and make the spacing clause fail falsely or miss a real violation (review fix round 3, A).
    private func noteControl(_ frame: Data, by sender: WorldPort, on medium: AppMedium, framed: Bool = true,
                             writtenAt: TestClock<Duration>.Instant) {
        guard let phone = phones.first(where: { $0.port === sender }) else { return }
        let at = sinceStart(writtenAt)
        for packet in AppWorld.packets(in: frame, framed: framed) {
            if packet.packetType == .announce, packet.destinationHash == phone.address, packet.context != .pathResponse {
                sender.control.append(ControlPacket(fullAnnounce: true, medium: medium, at: at))
            } else if packet.destinationHash == AppWorld.pathRequestDestination, packet.payload.count >= 32 {
                let payload = packet.payload
                // Destination + tag (32 bytes, a pre-1.6 leaf), else destination + transport id + tag.
                let tag = payload.count == 32 ? Data(payload.dropFirst(16).prefix(16)) : Data(payload.dropFirst(32).prefix(16))
                sender.control.append(ControlPacket(fullAnnounce: false, requested: Data(payload.prefix(16)), tag: tag,
                                                    medium: medium, at: at))
            }
        }
    }

    /// Records the DATA and LINKREQUEST packets in what reached a phone's app.
    private func noteArrival(_ frame: Data, at receiver: WorldPort, on medium: AppMedium, framed: Bool = true) {
        receiver.heardCount[medium, default: 0] += 1
        for packet in AppWorld.packets(in: frame, framed: framed) {
            if packet.packetType == .data || packet.packetType == .linkRequest {
                receiver.arrivals.append((packet.destinationHash, medium))
            } else if packet.packetType == .announce {
                receiver.announcesHeard.append((packet.destinationHash, medium, packet.context == .pathResponse, elapsed))
            }
        }
    }

    /// The announces of `destination` that reached `phone`'s app, oldest first: the medium, whether
    /// it was quiet (context PATH_RESPONSE: a path response, from the destination or a transport
    /// node's cache, or a governed re-announce) and when it arrived (time since the world began).
    func announcesHeard(by phone: Phone, of destination: Data, since: Duration = .zero)
        -> [(medium: AppMedium, quiet: Bool, at: Duration)] {
        phone.port.announcesHeard.filter { $0.destination == destination && $0.at >= since }.map { ($0.medium, $0.quiet, $0.at) }
    }

    /// Counts the interfaces each running app reported coming up since the world last looked.
    private func noteInterfaceUps() {
        for phone in phones {
            guard let state = phone.running?.state else {
                phone.port.lastConnected = []
                continue
            }
            let now = state.connectedInterfaces
            let new = now.subtracting(phone.port.lastConnected)
            phone.port.interfaceUps += new.count
            for id in new.sorted(by: { $0.rawValue < $1.rawValue }) { phone.port.interfaceUpLog.append((id, elapsed)) }
            phone.port.lastConnected = now
        }
    }

    // MARK: The LAN

    /// From now on no multicast or unicast LAN datagram leaves `phone` or reaches it. Its hub socket
    /// is untouched. Its AutoInterface stays up and the app is told nothing: no interface goes down
    /// at it. It learns each LAN peer is gone only when the peer's discovery packets stop, after the
    /// peering timeout (22-26 s), and every other phone learns the same of it.
    func leaveLAN(_ phone: Phone) {
        precondition(phone.port.wiring.lan != nil, "\(phone.name) was not made onLAN")
        phone.port.offLAN = true
    }

    /// `phone` is on the LAN again. Datagrams written while it was away were lost, not queued.
    func rejoinLAN(_ phone: Phone) {
        precondition(phone.port.wiring.lan != nil, "\(phone.name) was not made onLAN")
        phone.port.offLAN = false
    }

    /// LAN datagrams (discovery and data) that reached `phone`'s app from `sender`'s, ever.
    func lanDatagramsReceived(by phone: Phone, from sender: Phone) -> Int {
        phone.port.lanHeardFrom[sender.name, default: 0]
    }

    // MARK: Faults by medium (see "Faults by medium" at the top of this file)

    /// A dial refused "for good": until `putBack` lifts it.
    private var forGood: TestClock<Duration>.Instant { clock.now.advanced(by: .seconds(365 * 24 * 3600)) }

    /// `phone` goes off `medium` cleanly: its interface there goes down and its app is told, and
    /// every dial there fails at once until `putBack`. The hub: the app's hub slot is disconnected
    /// (`.disconnect`, as the app's own Disconnect does per slot) and its dials are refused. The
    /// listener: a phone that listens stops its listener (`.tcpServer(.stop)`, which drops and tells
    /// every dialer; their redials are refused while it does not listen); a phone that dials one
    /// disconnects that slot, and its dials are refused. The LAN: its AutoInterface is stopped
    /// (`.auto(.stop)`, what the iOS app does on `.backgrounded`), and while taken no LAN datagram
    /// reaches it or leaves it, even if the app starts the interface again.
    func take(_ phone: Phone, offOf medium: AppMedium) async {
        let port = phone.port
        let forGood = forGood
        switch medium {
        case .hub:
            precondition(phone.onHub, "\(phone.name) is not on the hub")
            port.uplink?.refusedUntil.setValue(forGood)
            await phone.store.send(.node(.client(.endpoint(.tcpClients(.element(id: Phone.hubEntry.interfaceID,
                                                                                 action: .disconnect))))))
        case .listener:
            if phone.listens {
                await phone.store.send(.node(.client(.endpoint(.tcpServer(.stop)))))
            } else if let entry = phone.listenerEntry {
                port.listenerDial?.refusedUntil.setValue(forGood)
                await phone.store.send(.node(.client(.endpoint(.tcpClients(.element(id: entry.interfaceID,
                                                                                     action: .disconnect))))))
            } else {
                preconditionFailure("\(phone.name) neither listens nor dials a listener")
            }
        case .lan:
            precondition(phone.onLAN, "\(phone.name) was not made onLAN")
            await phone.store.send(.node(.client(.endpoint(.auto(.stop)))))
        }
        // The close reaches the other end before the phone is off the medium.
        await settle()
        port.taken.insert(medium)
        await settle()
    }

    /// `phone` is back on `medium`: the refusal is lifted and the app's slot is started again, as
    /// its redial (`.connect`, `.tcpServer(.start)`) or foreground (`.auto(.start)`) does.
    func putBack(_ phone: Phone, onto medium: AppMedium) async {
        let port = phone.port
        port.taken.remove(medium)
        switch medium {
        case .hub:
            port.uplink?.refusedUntil.setValue(nil)
            await phone.store.send(.node(.client(.endpoint(.tcpClients(.element(id: Phone.hubEntry.interfaceID,
                                                                                 action: .connect))))))
        case .listener:
            if phone.listens {
                await phone.store.send(.node(.client(.endpoint(.tcpServer(.start)))))
            } else if let entry = phone.listenerEntry {
                port.listenerDial?.refusedUntil.setValue(nil)
                await phone.store.send(.node(.client(.endpoint(.tcpClients(.element(id: entry.interfaceID,
                                                                                     action: .connect))))))
            }
        case .lan:
            await phone.store.send(.node(.client(.endpoint(.auto(.start)))))
        }
        await settle()
    }

    /// From now on nothing `phone` writes on `medium` arrives and nothing reaches it there, while
    /// its interfaces stay up and its app is told nothing. Each connection then dies by its own
    /// keepalive at both ends (`carryDeaths`: 24 s after the silence began for an end that wrote
    /// since, 29 s for an idle one; the hub's own end is never told), and every dial there waits
    /// until the connect timeout (15 s) unless the silence ends first. On the LAN this is
    /// `leaveLAN`: the peers are evicted by the peering timeout, 22-26 s later.
    func silence(_ phone: Phone, on medium: AppMedium) {
        let port = phone.port
        port.silenced.insert(medium)
        if port.cutSince[medium] == nil { port.cutSince[medium] = clock.now }
        switch medium {
        case .hub: port.uplink?.dialsWait.setValue(true)
        case .lan:
            precondition(phone.onLAN, "\(phone.name) was not made onLAN")
            port.offLAN = true
        case .listener: break
        }
    }

    /// `phone` carries on `medium` again. What was written meanwhile is lost, not queued; a dial
    /// still waiting connects at the next pass; a connection that already died stays dead.
    func restore(_ phone: Phone, on medium: AppMedium) {
        let port = phone.port
        port.silenced.remove(medium)
        port.cutSince[medium] = nil
        port.silenceEndsWhenSocketDies.remove(medium)
        switch medium {
        case .hub: port.uplink?.dialsWait.setValue(false)
        case .lan: port.offLAN = false
        case .listener: break
        }
    }

    /// When a silenced phone on `medium` is still up at the other end, and when it is surely gone
    /// there: TCP (the hub, the listener) by the keepalive (29 s idle, 24 s after a write), the LAN
    /// by the peering timeout (22 s, checked every 4 s).
    nonisolated static func silentLifetime(_ medium: AppMedium) -> (stillUpAt: Int, goneBy: Int) {
        switch medium {
        case .hub, .listener: (AppWorldTCP.userTimeout - 1, AppWorldTCP.keepaliveGivesUp + 1)
        case .lan: (20, 27)
        }
    }

    /// `phone` leaves the Wi-Fi for cellular (its path monitor reports cellular). Everything that
    /// rode the Wi-Fi stops carrying: the LAN and the listener (its accepted connections and its
    /// dials of a LAN listener die by their keepalives, and redials time out) for good; the hub
    /// socket until it dies by its keepalive, after which the app's redial (5 s later) goes over
    /// cellular and connects. Not modelled: the app's Wi-Fi-avoiding redial (`DialRoute`, ReTiCA
    /// TCPConnection.swift:123) after a dial that timed out (a listener redial into the silence; a
    /// refused dial's is modelled, `WorldSocket.open`), a new address, AutoInterface losing its address (here
    /// it stays bound and hears nothing), and the hub's own end of the old connection.
    func changeNetwork(_ phone: Phone) {
        phone.networkPath.update(.cellular)
        if phone.onLAN { silence(phone, on: .lan) }
        if phone.listens || phone.listenerEntry != nil { silence(phone, on: .listener) }
        if let uplink = phone.port.uplink, !uplink.down.value {
            silence(phone, on: .hub)
            phone.port.silenceEndsWhenSocketDies.insert(.hub)
        }
    }

    /// From now on every frame or LAN datagram `phone` writes on `medium` that holds a FULL announce
    /// of its own delivery destination is lost on the way (its app believes it announced); a path
    /// response (an announce with context PATH_RESPONSE, the answer to a path request) still goes.
    /// For a cell whose recipient must not move the sender's route by announcing on the second
    /// medium, so the sender's own recovery at the send is what is exercised.
    /// `quietToo`: its QUIET announces (context PATH_RESPONSE: the app's governed re-announce on a
    /// reconnect, and its answers to path requests alike) are lost as well, until
    /// `allowPathResponses(of:on:)`.
    func suppressFullAnnounces(of phone: Phone, on medium: AppMedium, quietToo: Bool = false) {
        phone.port.announcesSuppressed.insert(medium)
        if quietToo { phone.port.quietSuppressed.insert(medium) }
    }

    /// From now on `phone`'s announces with context PATH_RESPONSE go again on `medium` (its full
    /// ones stay suppressed).
    func allowPathResponses(of phone: Phone, on medium: AppMedium) {
        phone.port.quietSuppressed.remove(medium)
    }

    /// Frames and datagrams `suppressFullAnnounces` lost for `phone`.
    func suppressedAnnounces(of phone: Phone) -> Int { phone.port.suppressedFrames.count }

    /// The frames and datagrams `suppressFullAnnounces` lost for `phone`, oldest first: when each
    /// was carried (time since the world began), its medium, and whether its announce was quiet
    /// (context PATH_RESPONSE: a governed re-announce or an answer to a path request) or full.
    func suppressedAnnounceFrames(of phone: Phone) -> [(at: Duration, medium: AppMedium, quiet: Bool)] {
        phone.port.suppressedFrames
    }

    /// Whether `frame` (written by `sender` on `medium`) holds a full announce of the sender's own
    /// delivery destination that `suppressFullAnnounces` loses (or a quiet one, while those are
    /// suppressed too); records it.
    private func suppressesAnnounce(_ frame: Data, by sender: WorldPort, on medium: AppMedium,
                                    framed: Bool = true) -> Bool {
        guard sender.announcesSuppressed.contains(medium),
              let phone = phones.first(where: { $0.port === sender }) else { return false }
        let quiet = sender.quietSuppressed.contains(medium)
        let lost = AppWorld.packets(in: frame, framed: framed).filter {
            $0.packetType == .announce && $0.destinationHash == phone.address && (quiet || $0.context != .pathResponse)
        }
        guard !lost.isEmpty else { return false }
        sender.suppressedFrames.append((sinceStart(clock.now), medium, lost.allSatisfy { $0.context == .pathResponse }))
        return true
    }

    // MARK: Reading what each medium carried

    /// A mark for `arrivalMedia(of:since:)`.
    func arrivalMark(of phone: Phone) -> Int { phone.port.arrivals.count }

    /// The media by which a DATA or LINKREQUEST packet for `phone`'s delivery destination reached
    /// its app since `mark`.
    func arrivalMedia(of phone: Phone, since mark: Int) -> Set<AppMedium> {
        Set(phone.port.arrivals.dropFirst(mark).filter { $0.destination == phone.address }.map(\.medium))
    }

    /// DATA and LINKREQUEST packets addressed to `destination` that reached `phone`'s app since
    /// `mark` (an `arrivalMark` of `phone`), by any medium: for a phone that is not `destination`,
    /// packets handed to the wrong peer.
    func packets(for destination: Data, reaching phone: Phone, since mark: Int) -> Int {
        phone.port.arrivals.dropFirst(mark).filter { $0.destination == destination }.count
    }

    /// A mark for `pathRequests` and `fullAnnounces`.
    func controlMark(of phone: Phone) -> Int { phone.port.control.count }

    /// The distinct path requests (by tag) for `destination` that `phone`'s app wrote since `mark`,
    /// each with when it was first handed an interface, oldest first.
    func pathRequests(by phone: Phone, for destination: Data, since mark: Int) -> [Duration] {
        var seen: Set<Data> = []
        var times: [Duration] = []
        for entry in phone.port.control.dropFirst(mark) where entry.requested == destination {
            guard let tag = entry.tag, seen.insert(tag).inserted else { continue }
            times.append(entry.at)
        }
        return times
    }

    /// Full announces of its own delivery destination `phone`'s app wrote since `mark`, one per
    /// interface each went on.
    func fullAnnounces(by phone: Phone, since mark: Int) -> Int {
        phone.port.control.dropFirst(mark).filter(\.fullAnnounce).count
    }

    /// The full announces of its own delivery destination `phone`'s app wrote since `mark`: the
    /// medium each went on and when (time since the world began), oldest first.
    func fullAnnounceTimes(by phone: Phone, since mark: Int) -> [(medium: AppMedium, at: Duration)] {
        phone.port.control.dropFirst(mark).filter(\.fullAnnounce).map { ($0.medium, $0.at) }
    }

    /// How many times an interface came up at `phone`'s app (sampled at every pass of the network).
    func interfaceUps(of phone: Phone) -> Int { phone.port.interfaceUps }

    /// The interfaces that came up at `phone`'s app at or after `since` (time since the world
    /// began), in the order the world saw them, each with that instant (sampled at every pass of
    /// the network, so two seen at one pass share it).
    func interfaceUpLog(of phone: Phone, since: Duration) -> [(id: InterfaceID, at: Duration)] {
        phone.port.interfaceUpLog.filter { $0.at >= since }
    }

    /// What reached `phone`'s app on `medium`, ever: frames from the hub or over a listener
    /// connection, LAN datagrams (discovery and data) from any phone.
    func heard(by phone: Phone, on medium: AppMedium) -> Int {
        medium == .lan ? phone.port.lanHeardFrom.values.reduce(0, +) : phone.port.heardCount[medium, default: 0]
    }

    /// Dials of `phone` on `medium` that got no answer within the connect timeout: when each was
    /// made and when it failed (time since the world began).
    func dialTimeouts(of phone: Phone, on medium: AppMedium) -> [(dialedAt: Duration, failedAt: Duration)] {
        let socket = medium == .hub ? phone.port.uplink : phone.port.listenerDial
        return (socket?.timedOutDials.value ?? []).map { (sinceStart($0.dialedAt), sinceStart($0.failedAt)) }
    }

    /// Every answered dial of another phone's listener `phone` made, in order: when it was made (time
    /// since the world began) and whether it connected. A dial still waiting for its answer is not
    /// in it yet.
    func listenerDials(of phone: Phone) -> [(at: Duration, accepted: Bool)] {
        (phone.port.listenerDial?.dials.value ?? []).map { (sinceStart($0.at), $0.accepted) }
    }

    /// Every dial `phone`'s app made on `medium` (the hub, or its dial of another phone's listener),
    /// in order: when (time since the world began) and its route (`WorldSocket.open`), dials with
    /// no path included.
    func dialRoutes(of phone: Phone, on medium: AppMedium) -> [(at: Duration, route: DialRoute)] {
        let socket: WorldSocket? = switch medium {
        case .hub: phone.port.uplink
        case .listener: phone.port.listenerDial
        case .lan: nil
        }
        return (socket?.routeLog.value ?? []).map { (sinceStart($0.at), $0.route) }
    }

    /// The listener connections `listening` holds open that `dialer` dialed (the listener's ends).
    func listenerConnections(of listening: Phone, from dialer: Phone) -> Int {
        (listenerEnds[listening.name] ?? [:]).values.filter { $0.dialer === dialer.port }.count
    }

    // MARK: The push hub's binding and the observer

    /// How the push hub holds one registered phone (see the top of this file).
    struct PushBinding: Equatable {
        enum Kind: Equatable { case registration, fullAnnounce, quietAnnounce }
        /// The phone's accepted dials when this binding was last looked at: a new one is a new
        /// connection.
        fileprivate var acceptedDials: Int
        /// When the phone's current connection was made.
        fileprivate var connectedAt: TestClock<Duration>.Instant
        /// What bound the current connection; nil when the binding is still on an older one.
        var boundBy: Kind?
        /// What bound each connection the phone made since it registered, in order (nil: none).
        var history: [Kind?]
    }

    /// The push hub binds `phone` to its current connection, as a `/register` over it does.
    func bindForPush(_ phone: Phone) {
        let dials = phone.port.uplink?.dials.value ?? []
        pushBindings[phone.name] = PushBinding(acceptedDials: dials.filter(\.accepted).count,
                                               connectedAt: dials.last(where: \.accepted)?.at ?? clock.now,
                                               boundBy: .registration, history: [.registration])
    }

    /// The push hub's binding of `phone`, nil when it never registered.
    func pushBinding(of phone: Phone) -> PushBinding? { pushBindings[phone.name] }

    /// A registered phone that dialed again is on a new connection, which nothing has bound yet.
    private func noteNewConnections() {
        for (name, binding) in pushBindings {
            guard let phone = phones.first(where: { $0.name == name }) else { continue }
            let dials = phone.port.uplink?.dials.value ?? []
            let accepted = dials.filter(\.accepted)
            guard accepted.count != binding.acceptedDials, let last = accepted.last else { continue }
            pushBindings[name]?.acceptedDials = accepted.count
            pushBindings[name]?.connectedAt = last.at
            pushBindings[name]?.boundBy = nil
            pushBindings[name]?.history.append(nil)
        }
    }

    /// A frame a registered phone wrote reached the hub over its live connection: an announce of
    /// its delivery destination with hops 1 (the hub's own count; 0 as the phone sends it) of a kind
    /// the hub binds on binds that connection.
    private func noteBindingAnnounce(_ frame: Data, writtenTo socket: WorldSocket, by sender: WorldPort) {
        guard socket.role == .uplink, pushBindings[sender.name] != nil,
              let phone = phones.first(where: { $0.name == sender.name }) else { return }
        var deframer = HDLCDeframer()
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw), packet.packetType == .announce,
                  packet.destinationHash == phone.address, packet.hops == 0 else { continue }
            let quiet = packet.context == .pathResponse
            guard !quiet || pushHubBindsQuietAnnounces else { continue }
            let kind: PushBinding.Kind = quiet ? .quietAnnounce : .fullAnnounce
            pushBindings[sender.name]?.boundBy = kind
            if let last = pushBindings[sender.name]?.history.indices.last {
                pushBindings[sender.name]?.history[last] = kind
            }
        }
    }

    /// The hub's maintenance tick has run since `phone`'s current connection was made, and nothing
    /// bound that connection: the hub's path to the phone is back on its bound (older) connection.
    private func pathRepinned(for phone: Phone) -> Bool {
        guard let binding = pushBindings[phone.name], binding.boundBy == nil else { return false }
        let tick = Duration.seconds(10)
        let connected = epoch.duration(to: binding.connectedAt)
        let firstTick = tick * (Int(connected.components.seconds / 10) + 1)
        return elapsed >= firstTick
    }

    /// What the hub writes for a re-pinned phone's delivery destination (DATA, LINKREQUEST) over its
    /// live connection is pushed instead. True when `frame` was.
    private func pushRepinned(_ frame: Data, writtenTo socket: WorldSocket) -> Bool {
        guard case let .downlink(client) = socket.role,
              let phone = phones.first(where: { $0.name == client }),
              phone.port.uplink?.down.value == false, pathRepinned(for: phone)
        else { return false }
        var deframer = HDLCDeframer()
        var pushed = false
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw),
                  packet.packetType == .data || packet.packetType == .linkRequest,
                  packet.destinationHash == phone.address
            else { continue }
            pushes[client, default: []].append(raw)
            pushed = true
        }
        return pushed
    }

    /// A frame the hub wrote to the observer: remember each full announce in it.
    private func recordFlood(_ frame: Data, writtenTo socket: WorldSocket) {
        guard let observer = observerPort, socket.role == .downlink(observer.name) else { return }
        var deframer = HDLCDeframer()
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw), packet.packetType == .announce,
                  packet.context != .pathResponse, packet.payload.count >= 84 else { continue }
            // Public key (64), name hash (10), random hash (10).
            floodedToObserver[packet.destinationHash, default: []].insert(Data(packet.payload.dropFirst(74).prefix(10)))
        }
    }

    /// Distinct full announces of `phone` that the hub passed on to the observer.
    func floodedAnnounces(of phone: Phone) -> Int { floodedToObserver[phone.address]?.count ?? 0 }

    /// The announces of its delivery destination `phone` wrote to its hub connection: full (context
    /// NONE) and quiet (PATH_RESPONSE; this also counts any answer to a path request for itself).
    func announcesSent(by phone: Phone) -> (full: Int, quiet: Int) {
        var full = 0, quiet = 0
        for (frame, _) in phone.port.uplink?.out.value ?? [] {
            var deframer = HDLCDeframer()
            for raw in deframer.ingest(frame) {
                guard let packet = Packet(raw: raw), packet.packetType == .announce,
                      packet.destinationHash == phone.address else { continue }
                if packet.context == .pathResponse { quiet += 1 } else { full += 1 }
            }
        }
        return (full, quiet)
    }

    /// The push hub's dormant-interface rule (pods/ReTiCAPush `docs/server-contract.md` §2): what
    /// the hub writes to its connection for a phone whose socket the PHONE CLOSED (backgrounded,
    /// killed, a dial refused) is pushed, if it is a DATA or LINKREQUEST packet to the phone's
    /// delivery destination; anything else is dropped, as the dead socket would have. A phone
    /// merely out of range (`loseSocket`, socket still open) gets no push: the hub still believes
    /// the socket is live and writes into it, and the frame is lost. A phone without a push
    /// registration gets nothing pushed.
    ///
    /// A socket the phone closes while SILENCED on the hub (`silence`, `changeNetwork`): its FIN
    /// never reaches the hub, so the hub's end lingers and what the hub writes into it is lost,
    /// until that end dies by its own keepalive, counted from the cut as every death here is: 24 s
    /// if the hub wrote into it since, else 29 s (`hubEndLingers`). Only then does it go dormant and
    /// push. The real hub: a spawned connection runs RNS's TCP timeouts (TCP_USER_TIMEOUT 24 s,
    /// keepalive after 5 s idle, 12 probes 2 s apart; RNS TCPInterface.py:84-87, :138-147,
    /// :181-187, Linux), its read loop ends only on a close or a socket error, and only then does
    /// rns-push's `teardown` make a bound interface dormant (rns_push/interface.py:161-171,
    /// `_go_dormant` :176-202); `process_outgoing` pushes only while dormant (:217-226).
    private func recordPush(_ frame: Data, writtenTo socket: WorldSocket) {
        guard case let .downlink(client) = socket.role,
              let phone = phones.first(where: { $0.name == client }),
              phone.pushRegistered,
              let uplink = phone.port.uplink, uplink.down.value,
              !hubEndLingers(phone, uplink: uplink)
        else { return }
        var deframer = HDLCDeframer()
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw),
                  packet.packetType == .data || packet.packetType == .linkRequest,
                  packet.destinationHash == phone.address
            else { continue }
            pushes[client, default: []].append(raw)
            if firstPushes[client] == nil { firstPushes[client] = elapsed }
        }
    }

    /// When the hub first pushed a packet for each phone (by name), since the world began.
    private var firstPushes: [String: Duration] = [:]

    /// When the hub first pushed a DATA or LINKREQUEST packet for `phone` (time since the world
    /// began), whether or not a push has carried it since; nil if it never did. A "propagated" push
    /// from the store watcher is not a packet push and is not counted.
    func firstPacketPush(for phone: Phone) -> Duration? { firstPushes[phone.name] }

    /// The earliest time (since the world began) the hub could push for `phone`, whose app closed
    /// its hub socket: when the close happened, if the FIN reached the hub; else the earliest death
    /// of the hub's end, 24 s after the cut (`hubEndLingers`). Nil while its socket is open.
    func earliestPush(for phone: Phone) -> Duration? {
        guard let uplink = phone.port.uplink, uplink.down.value, let closed = uplink.closedAt.value else { return nil }
        let port = phone.port
        if port.silenced.contains(.hub), let cut = port.cutSince[.hub], closed >= cut {
            return sinceStart(cut.advanced(by: .seconds(AppWorldTCP.userTimeout)))
        }
        return sinceStart(closed)
    }

    /// The phone closed its hub socket while silenced on the hub, and the hub's end of it has not
    /// died yet (see `recordPush`): 24 s after the cut if the hub wrote into it since, else 29 s.
    private func hubEndLingers(_ phone: Phone, uplink: WorldSocket) -> Bool {
        let port = phone.port
        guard port.silenced.contains(.hub), let cut = port.cutSince[.hub],
              let closed = uplink.closedAt.value, closed >= cut else { return false }
        let wrote = hubDownlink(for: phone)?.out.value.contains { $0.writtenAt >= cut } ?? false
        return clock.now < cut.advanced(by: .seconds(wrote ? AppWorldTCP.userTimeout : AppWorldTCP.keepaliveGivesUp))
    }

    /// A frame the hub wrote reached the phone's open socket: remember each DATA packet in it for
    /// the phone's delivery destination.
    private func recordSocketArrival(_ frame: Data, writtenTo socket: WorldSocket) {
        guard case let .downlink(client) = socket.role,
              let phone = phones.first(where: { $0.name == client })
        else { return }
        var deframer = HDLCDeframer()
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw), packet.packetType == .data,
                  packet.destinationHash == phone.address
            else { continue }
            socketArrivals[client, default: []].append(raw)
        }
    }

    /// DATA packets for `phone`'s delivery destination that reached its app over the open socket
    /// to the hub (not by push), oldest first.
    func dataPacketsCarried(to phone: Phone) -> [Data] { socketArrivals[phone.name] ?? [] }

    /// Every packet `phone`'s app wrote to its connection to the hub, oldest first, each with when
    /// it was written (time since the world began): whether or not it arrived (a lost signal, a
    /// closed socket), and across relaunches.
    func packetsWritten(by phone: Phone) -> [(packet: Packet, at: Duration)] {
        packets(in: phone.port.uplink)
    }

    /// Every packet the hub wrote to its connection for `phone`, oldest first, whether or not it
    /// arrived.
    func packetsWritten(to phone: Phone) -> [(packet: Packet, at: Duration)] {
        packets(in: hubDownlink(for: phone))
    }

    private func packets(in socket: WorldSocket?) -> [(packet: Packet, at: Duration)] {
        guard let socket else { return [] }
        return socket.out.value.flatMap { frame, writtenAt in
            var deframer = HDLCDeframer()
            return deframer.ingest(frame).compactMap(Packet.init(raw:)).map { ($0, sinceStart(writtenAt)) }
        }
    }

    /// Every packet the store on `port` wrote, on every medium it has, whether or not it arrived:
    /// its hub connection and its dial of a listener (`.hub`, `.listener`), its LAN data datagrams
    /// (`.lan`), and what its own listener wrote to the connections it accepted (`.listener`); each
    /// with when it was written (time since the world began). In order within a medium, not between
    /// media. The size-boundary suite reads a message's method and cost from it.
    func packetsWrittenOnEveryMedium(by port: WorldPort) -> [(packet: Packet, medium: AppMedium, at: Duration)] {
        var out: [(packet: Packet, medium: AppMedium, at: Duration)] = []
        for socket in port.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
            let medium: AppMedium = socket.role == .uplink ? .hub : .listener
            if case .downlink = socket.role { continue }
            out += packets(in: socket).map { ($0.packet, medium, $0.at) }
        }
        if let lan = port.wiring.lan {
            for (datagram, writtenAt) in lan.out.value {
                guard case let .unicast(_, dataPort, payload) = datagram, dataPort == AutoInterfaceWire.defaultDataPort,
                      let packet = Packet(raw: payload) else { continue }
                out.append((packet, .lan, sinceStart(writtenAt)))
            }
        }
        if let listener = port.wiring.listener {
            for (_, frame, writtenAt) in listener.sends.value {
                var deframer = HDLCDeframer()
                out += deframer.ingest(frame).compactMap(Packet.init(raw:)).map { ($0, .listener, sinceStart(writtenAt)) }
            }
        }
        return out
    }

    /// Link requests `phone` wrote for the world's propagation node: one for every sync that had
    /// to open a link (a sync on a link already open writes none).
    func propagationLinkRequests(from phone: Phone) -> [Duration] {
        packetsWritten(by: phone)
            .filter { $0.packet.packetType == .linkRequest && $0.packet.destinationHash == propagationNodeAddress }
            .map(\.at)
    }

    /// DATA and LINKREQUEST packets the hub wrote for `phone`'s delivery destination while its
    /// socket was closed, oldest first, that no `deliverPush` has carried yet.
    func pushesWaiting(for phone: Phone) -> [Data] { pushes[phone.name] ?? [] }

    /// A push carried these: they are no longer waiting.
    fileprivate func pushed(_ packets: [Data], to phone: Phone) {
        for raw in packets {
            if let index = pushes[phone.name]?.firstIndex(of: raw) { pushes[phone.name]?.remove(at: index) }
        }
    }

    /// The hub's connection for `phone`, where the hub reads what arrives from it.
    fileprivate func hubDownlink(for phone: Phone) -> WorldSocket? {
        hubs.first?.port.wiring.sockets["\(phone.name):\(WorldSocket.port)"]
    }

    /// Transient ids the propagation node held for each phone (by name) when the world last looked.
    private var storedSeen: [String: Set<Data>] = [:]

    /// When the propagation node first accepted a copy for each phone (by name): the entry's own
    /// `receivedAt`, seen at every pass of the network, so a copy collected and purged within one
    /// step is still counted.
    private var firstAccepts: [String: Date] = [:]

    private func noteNodeAccepts() {
        guard let node = nodeHosts.first else { return }
        for phone in phones {
            guard let earliest = node.store.state.pn.store.entries(forDestination: phone.address).map(\.receivedAt).min()
            else { continue }
            firstAccepts[phone.name] = min(firstAccepts[phone.name] ?? earliest, earliest)
        }
    }

    /// When the world's propagation node first accepted a copy for `phone`, nil if it never did.
    func firstNodeAccept(for phone: Phone) -> Date? { firstAccepts[phone.name] }
    /// The hub's store watcher sends a "propagated" push for this push-registered phone: set false
    /// to switch the hub's watcher off for the whole world.
    var propagatedPushesEnabled = true

    /// The hub's store watcher (see the top of this file): for each message newly stored on the
    /// propagation node for a push-registered phone, that phone gets a "propagated" push. Returns
    /// whether any push went out.
    private func pushStoredArrivals() async -> Bool {
        guard propagatedPushesEnabled, let node = nodeHosts.first else { return false }
        var pushed = false
        for phone in phones where phone.pushRegistered {
            let held = Set(node.store.state.pn.store.entries(forDestination: phone.address).map(\.transientId))
            let arrived = held.subtracting(storedSeen[phone.name] ?? [])
            storedSeen[phone.name, default: []].formUnion(held)
            for _ in arrived {
                pushed = true
                await phone.receivePropagatedPush()
            }
        }
        return pushed
    }

    /// Let every store take what it was sent; a `.off` TestStore keeps received actions until skipped.
    private func drain() async {
        for phone in phones { await phone.running?.skipReceivedActions(strict: false) }
        for host in nodeHosts { await host.store.skipReceivedActions(strict: false) }
        for friend in correspondents { await friend.store.skipReceivedActions(strict: false) }
        for hub in hubs { await hub.store.skipReceivedActions(strict: false) }
    }

    /// Run the network until it is quiet (`quiet()`, AppWorldQuiet.swift): nothing the stores are
    /// doing is still going, nothing written is left to carry, and the hub and the node hosts have
    /// nothing left to do. Virtual time does not pass. Before Task 11e a step ended after four idle
    /// passes 300 µs apart in real time, and what was still in flight then ran after the clock had
    /// moved on (review F-1, the same defect as in ReTiCA's `MessagingWorld`).
    func settle() async {
        let watch = OuterWatchdog("AppWorld.settle()")
        while true {
            watch.check()
            await quiet()
            let carried = await carry()
            await drain()
            noteInterfaceUps()
            noteNodeAccepts()
            let pushed = await pushStoredArrivals()
            var reEnabled = false
            for host in nodeHosts where await host.reEnableNodeModeIfReconnected() { reEnabled = true }
            if !(carried || pushed || reEnabled) { break }
        }
        notePeriodicSyncTimers()
    }

    /// Returns when nothing in the world is still going (see AppWorldQuiet.swift): no store has done
    /// anything the world sees for `WorldActivity.idleTurns` turns, no stamp search runs, and every
    /// phone's database has finished what it was asked. A round: quiet, a barrier on each database,
    /// quiet, a barrier again; the round is the last when no statement ran on any database, no
    /// driver was called and no action was reduced in it. The barriers are synchronous, so while one
    /// waits nothing on the main queue can ask the database for more: the second one sees every
    /// statement asked for before it (`Phone.statementCount`).
    func quiet() async {
        let watch = OuterWatchdog("AppWorld.quiet()")
        let database = DatabaseView(
            statements: { self.databaseFingerprint() },
            inFlight: { self.databaseWork.inFlight },
            mark: { self.databaseWork.post(on: self.phones.map(\.database)) })
        while true {
            watch.check()
            await activity.quiet(seen: { self.driverFingerprint() }, database: database)
            let mark = driverFingerprint()
            let before = activity.count
            for phone in phones { phone.waitForDatabase() }
            await activity.quiet(seen: { self.driverFingerprint() }, database: database)
            for phone in phones { phone.waitForDatabase() }
            if driverFingerprint() == mark, activity.count == before { return }
        }
    }

    /// The phones' database work on GRDB's queues: accesses in flight and markers (`DatabaseWork`).
    let databaseWork = DatabaseWork()

    /// A number that changes whenever a driver of the world is called or a phone's database takes a
    /// commit: what each store wrote, dialed, closed, sent on the LAN or its listener.
    private func driverFingerprint() -> UInt64 {
        var total: UInt64 = 0
        for port in ports {
            for socket in port.wiring.sockets.values {
                total &+= UInt64(socket.out.value.count) &+ UInt64(socket.generation.value) &+ UInt64(socket.dials.value.count)
            }
            if let lan = port.wiring.lan {
                total &+= UInt64(lan.out.value.count) &+ UInt64(lan.sessions.value.count)
            }
            if let listener = port.wiring.listener {
                total &+= UInt64(listener.sends.value.count) &+ UInt64(listener.closes.value.count)
                    &+ UInt64(listener.stops.value) &+ UInt64(listener.listens.value)
            }
        }
        // An access issued is the main queue acting, though nothing has run on the database yet.
        return total &+ databaseFingerprint() &+ databaseWork.issued.value
    }

    /// The part of `driverFingerprint` that the phones' databases change on GRDB's own queue.
    private func databaseFingerprint() -> UInt64 {
        var total: UInt64 = 0
        for phone in phones { total &+= UInt64(phone.commitCount) &+ UInt64(phone.statementCount) }
        return total
    }

    /// When each phone's periodic sync timer was last started, as this world saw it (generation,
    /// time since the world began), for `checkStep`. Seen at the end of a `settle`, so it can be
    /// late by the step that ran the start (capped at `probeSafeStep` near a connect).
    private var periodicSyncStarts: [String: (generation: Int, at: Duration)] = [:]

    private func notePeriodicSyncTimers() {
        for phone in phones {
            guard let state = phone.running?.state, state.periodicSyncArmed else {
                periodicSyncStarts[phone.name] = nil
                continue
            }
            if periodicSyncStarts[phone.name]?.generation != state.periodicSyncGeneration {
                periodicSyncStarts[phone.name] = (state.periodicSyncGeneration, elapsed)
            }
        }
    }

    /// Records an issue when a step of `seconds` larger than `probeSafeStep` would pass over a
    /// phone's periodic-sync tick (see "The periodic sync" at the top of this file): that sync
    /// would fail inside the step, unseen. Landing on the tick is fine. A tick within
    /// `probeSafeStep` of the step's edges is not judged (the start time may be that late).
    private func checkStep(_ seconds: Int) {
        guard seconds > AppWorld.probeSafeStep else { return }
        let interval = AppFeature.propagationSyncInterval
        let slack = Duration.seconds(AppWorld.probeSafeStep)
        for (name, start) in periodicSyncStarts {
            let k = Int(((elapsed - start.at) / interval).rounded(.down)) + 1
            let tick = start.at + interval * k
            if tick > elapsed + slack, tick < elapsed + .seconds(seconds) - slack {
                Issue.record("a \(seconds) s step from \(elapsed) passes over \(name)'s periodic sync tick at \(tick): step finely across it (advance(seconds:step:crossingTicksSince:)) or make the phone with periodicSync: false")
            }
        }
    }

    /// Run the network, without virtual time passing, until it is quiet; whether `done` then holds.
    /// A quiet network does nothing more until time passes, so one settle decides it. `timeout` is
    /// no longer used (it bounded a real-time wait before Task 11e).
    @discardableResult
    func run(until done: () async throws -> Bool, timeout: Duration = .seconds(20)) async rethrows -> Bool {
        await settle()
        return try await done()
    }

    // MARK: Stepping virtual time
    //
    // The announce probe: 75 s after a client's hub socket connects (a launch, a relaunch, a
    // foreground's redial, the redial after `Hub.restart()` resets it), ReTiCA sends one path request for the client's own destination and
    // re-announces if no echo comes back within 15 s; it repeats that after each repair, at most
    // twice per connection. A virtual-time step of 15 s or more taken across a probe makes the
    // echo land after its window, so the phone spends repair announces the scenario never meant
    // (and a scenario can pass or fail on them). So for `probeWindow` seconds after any client's
    // socket last came up, both `advance` functions cap their step at `probeSafeStep`; a larger
    // step asked for applies only after that. Each step costs real time, so long quiet waits
    // still want a large step: it takes effect once the window has passed.

    /// Seconds after a hub socket comes up during which steps are capped.
    nonisolated static let probeWindow = 240
    /// The largest step taken inside the probe window.
    nonisolated static let probeSafeStep = 5

    /// `step`, capped at `probeSafeStep` while any client's hub socket came up, or the hub's process
    /// started (`Hub.start`, and so `Hub.restart()`, whose clients redial 5 s later: a step taken
    /// from the restart instant would otherwise jump over that redial and its probe), less than
    /// `probeWindow` seconds ago.
    private func safeStep(_ step: Int) -> Int {
        guard step > AppWorld.probeSafeStep else { return max(step, 1) }
        let latest = ports.lazy
            .flatMap { $0.wiring.sockets.values }
            .compactMap { $0.connectedAt.value }
            .max()
        guard let latest, clock.now < latest.advanced(by: .seconds(AppWorld.probeWindow)) else { return step }
        return AppWorld.probeSafeStep
    }

    /// `step`, shortened so that it never crosses a pending announce probe of a running app or a
    /// correspondent, as ReTiCA's `MessagingWorld.advance` does: it ends where the earliest probe
    /// is due (`LXMFNode.AnnounceProbe.dueAt`), and while any probe awaits its answer the world
    /// steps 1 s at a time. The library probes every 30 minutes for as long as a hub uplink is
    /// connected (fix/rows-4-8), and the hub's answer is carried only at the end of a step, so a
    /// step longer than the 15 s answer window taken across a probe would make the app repair (a
    /// full announce) for nothing.
    ///
    /// `dueAt` is read by reflection, so this file also builds against library main, where it does
    /// not exist (there a probe ends after its first answer, and only `awaitingEcho` shortens a
    /// step). The reflection is not silent: a `.waiting` probe seen outside `safeStep`'s window
    /// (where steps are capped anyway) whose `dueAt` is missing or not a `Date?` records an issue,
    /// so a rename or a retype in the library cannot quietly turn the shortening off. On library
    /// main no probe is `.waiting` outside that window.
    ///
    /// Not read: the propagation node host's own probes (`LXMFServiceNode.State.nodeProbes`). Today
    /// they stay within about 170 s of a connect, inside `safeStep`'s window, unless a later-phase
    /// repair is under way; if they come to run later on their own, add them here.
    private func probeAware(_ step: Int) -> Int {
        guard let due = secondsToNextProbe() else { return step }
        return min(step, due)
    }

    /// Whole seconds (at least 1) until the earliest probe is due, 1 while one awaits its answer or
    /// is past due, nil when none is pending.
    private func secondsToNextProbe() -> Int? {
        let clients: [LXMFNode.State] = phones.filter { $0.port.online }.compactMap { $0.running?.state.node.client }
            + correspondents.filter { $0.port.online }.map { $0.store.state }
        let probes = clients.flatMap { Array($0.announceProbes.values) }
        if probes.contains(where: { $0.phase == .awaitingEcho }) { return 1 }
        let current = now
        var dues: [Date] = []
        for probe in probes where probe.phase == .waiting {
            switch AppWorld.dueAt(of: probe) {
            case let .some(.some(due)): dues.append(due)
            case .some(.none): break   // no timer running
            case .none:
                if !insideProbeWindow, !reportedMissingDueAt {
                    reportedMissingDueAt = true
                    Issue.record("a waiting announce probe has no readable `dueAt` (renamed or retyped in ReTiCA?): AppWorld's probe-aware stepping is off, and coarse steps may cross probes")
                }
            }
        }
        // A probe at or just past its due time whose timer has not run yet: step 1 s, never across
        // it. (One more than a window past due is not waiting on its timer; it is left out, so a
        // stale `dueAt` cannot pin the world to 1 s steps.)
        if dues.contains(where: { $0 <= current && current.timeIntervalSince($0) < 15 }) { return 1 }
        guard let due = dues.filter({ $0 > current }).min() else { return nil }
        return max(1, Int(due.timeIntervalSince(current).rounded(.up)))
    }

    /// Recorded once per world (`secondsToNextProbe`).
    private var reportedMissingDueAt = false

    /// Whether some client's hub socket (or the hub's process) came up less than `probeWindow`
    /// seconds ago: where `safeStep` caps steps.
    private var insideProbeWindow: Bool {
        let latest = ports.lazy.flatMap { $0.wiring.sockets.values }.compactMap { $0.connectedAt.value }.max()
        guard let latest else { return false }
        return clock.now < latest.advanced(by: .seconds(AppWorld.probeWindow))
    }

    /// `AnnounceProbe.dueAt` read by reflection: `.some(due)` (itself nil when no timer runs) where
    /// the library has a `dueAt: Date?`, `.none` where it has none or it is another type.
    private static func dueAt(of probe: LXMFNode.AnnounceProbe) -> Date?? {
        for child in Mirror(reflecting: probe).children where child.label == "dueAt" {
            guard type(of: child.value) == Optional<Date>.self else { return .none }
            return .some(child.value as? Date)
        }
        return .none
    }

    /// Let virtual time pass, `step` seconds at a time (capped inside the probe window, see
    /// "Stepping virtual time"), running the network after each step. Use a large step where
    /// nothing has to arrive promptly: each step costs real time.
    func advance(seconds: Int, step: Int = 1) async {
        var left = seconds
        while left > 0 {
            let now = probeAware(min(safeStep(step), left))
            checkStep(now)
            await moveClock(by: .seconds(now))
            await settle()
            left -= now
        }
    }

    /// As `advance(seconds:step:)`, but across each periodic-sync tick of a timer started at
    /// `start` (time since the world began; ticks at `start` + k × the interval) it steps
    /// `probeSafeStep` seconds at a time, from 5 s before the tick to 10 s after, so that sync's
    /// round trips are carried (see "The periodic sync" at the top of this file).
    func advance(seconds: Int, step: Int, crossingTicksSince start: Duration) async {
        let interval = AppFeature.propagationSyncInterval
        let end = elapsed + .seconds(seconds)
        while elapsed < end {
            var k = Int(((elapsed - start) / interval).rounded(.down)) + 1
            if k < 1 { k = 1 }
            var tick = start + interval * k
            // Already inside the fine window of the last tick: finish it first.
            if tick - interval > start, elapsed < tick - interval + .seconds(10) { tick = tick - interval }
            let fineFrom = max(elapsed, tick - .seconds(5))
            let coarse = Int(((min(fineFrom, end) - elapsed).components.seconds))
            if coarse > 0 { await advance(seconds: coarse, step: step) }
            guard elapsed < end else { return }
            let fine = Int((min(tick + .seconds(10), end) - elapsed).components.seconds)
            await advance(seconds: max(fine, 1), step: AppWorld.probeSafeStep)
        }
    }

    /// Let up to `seconds` of virtual time pass, `step` seconds at a time (capped inside the probe
    /// window, see "Stepping virtual time"), stopping as soon as `done` holds. After each step the
    /// network runs to quiet (`settle`), stamp searches and database work included. A step larger
    /// than 1 s suits a long wait whose bound is coarse anyway.
    @discardableResult
    func advance(upTo seconds: Int, step: Int = 1, until done: () async throws -> Bool) async rethrows -> Bool {
        if try await run(until: done) { return true }
        var passed = 0
        while passed < seconds {
            let now = probeAware(min(safeStep(step), seconds - passed))
            checkStep(now)
            await moveClock(by: .seconds(now))
            passed += now
            if try await run(until: done) { return true }
        }
        return false
    }

    /// Move the clock on by `duration`, one pending deadline at a time, with the world run to quiet
    /// at each (`WorldClock.advance`): what one deadline's sleepers start ends before the clock
    /// reaches the next. Carrying still waits for the step's end.
    private func moveClock(by duration: Duration) async {
        await worldClock.advance(to: clock.now.advanced(by: duration), quiet: { await self.quiet() })
    }

    /// Stop every store's endpoint (phones, propagation node, hub) and remove what the phones left on
    /// disk (`Phone.cleanUp`). The app's ten-hour re-announce ticker has no teardown action and stays
    /// suspended on this world's clock.
    func shutDown() async {
        for phone in phones where phone.port.online {
            await phone.running?.send(.node(.client(.endpoint(.stop))))
        }
        for host in nodeHosts where host.port.online { await host.store.send(.client(.endpoint(.stop))) }
        for friend in correspondents where friend.port.online { await friend.store.send(.endpoint(.stop)) }
        for hub in hubs where hub.port.online { await hub.store.send(.stop) }
        await settle()
        recordRun()
        let gate = activity.gateClosedTurns
        print("QUIET longestUnseen \(activity.longestUnseen) of \(WorldActivity.turns) gateClosed \(gate.closed) of \(gate.all)")
        let chain = activity.longestUnseen
        AppRunRecord.longest?.withValue { $0 = max($0, chain) }
        activity.reportLongChain()
        for port in ports { port.online = false }
        for phone in phones { phone.cleanUp() }
    }

    /// With a record bound (`AppRunRecord.sink`), what each store did, by store name: when each of
    /// its connections was written to and dialed, the interfaces that came up at its app, the
    /// announces and path requests it wrote, and the packets and announces that reached it, each
    /// with its time. No bytes: a frame's contents can hold fresh random values.
    private func recordRun() {
        guard let sink = AppRunRecord.sink else { return }
        func t(_ d: Duration) -> String { String(format: "%.3f", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) }
        // Identities are made fresh for every world, so a destination is recorded by whose it is.
        func who(_ destination: Data) -> String {
            if let phone = phones.first(where: { $0.address == destination }) { return phone.name }
            return destination == propagationNodeAddress ? "node" : "other"
        }
        for port in ports.sorted(by: { $0.name < $1.name }) {
            var lines: [String] = []
            for socket in port.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
                lines.append("PORT \(port.name) socket \(socket.key) out \(socket.out.value.map { t(sinceStart($0.writtenAt)) }) dials \(socket.dials.value.map { "\(t(sinceStart($0.at)))\($0.accepted ? "+" : "-")" })")
            }
            if let lan = port.wiring.lan { lines.append("PORT \(port.name) lan out \(lan.out.value.map { t(sinceStart($0.writtenAt)) })") }
            if let listener = port.wiring.listener {
                lines.append("PORT \(port.name) listener sends \(listener.sends.value.map { "\($0.conn.rawValue)@\(t(sinceStart($0.writtenAt)))" }) closes \(listener.closes.value.map(\.rawValue)) listens \(listener.listens.value) stops \(listener.stops.value)")
            }
            lines.append("PORT \(port.name) ups \(port.interfaceUpLog.map { "\($0.id.rawValue)@\(t($0.at))" })")
            lines.append("PORT \(port.name) control \(port.control.map { "\($0.fullAnnounce ? "A" : "R")\($0.requested.map(who) ?? "")/\($0.medium.rawValue)@\(t($0.at))" })")
            lines.append("PORT \(port.name) arrivals \(port.arrivals.map { "\(who($0.destination))/\($0.medium.rawValue)" }) heard \(port.announcesHeard.map { "\(who($0.destination))/\($0.medium.rawValue)\($0.quiet ? "q" : "")@\(t($0.at))" })")
            let done = lines
            sink.withValue { $0.append(contentsOf: done) }
        }
    }
}

// MARK: - The hub and the propagation node

/// A transport node: it relays for the clients connected to it and holds no destination of its own.
@MainActor
final class Hub {
    let identity: Identity
    /// The running hub process. Replaced by `restart()`.
    private(set) var store: TestStoreOf<TransportEndpoint>
    /// The running process's connections. Replaced by `restart()`.
    private(set) var port: WorldPort
    private unowned let world: AppWorld
    /// How many times the hub's process was restarted.
    private(set) var restarts = 0

    fileprivate init(identity: Identity, store: TestStoreOf<TransportEndpoint>, port: WorldPort, world: AppWorld) {
        self.identity = identity
        self.store = store
        self.port = port
        self.world = world
    }

    fileprivate func replaceProcess(store: TestStoreOf<TransportEndpoint>, port: WorldPort) {
        self.store = store
        self.port = port
        restarts += 1
        pathUse = [:]
    }

    // MARK: Faults

    /// The hub's process ends and a new one starts at once with the SAME identity and an EMPTY
    /// memory (no paths, no known destinations, no link or reverse table, no announce cache).
    /// Every client's socket is reset under it (the app sees `.disconnected`), and each client
    /// redials by its own reconnect (the app 5 s later, the propagation node likewise); the new
    /// process takes every dial. Nobody is told to announce: what the hub learns again is what
    /// the clients send it on their own.
    ///
    /// What a real hub restart does that this does not (RNS 1.6, `rns-latest` Transport.py; read,
    /// not reproduced):
    ///  - It takes time: while it is down, dials are refused (model that with `refuse`); once it
    ///    listens, packets that arrive before Transport is ready are held, and dropped only after
    ///    waiting `READY_WAIT` (60 s) (see `deaf`).
    ///  - It is not always empty. Its path and tunnel tables are saved at a clean exit and every
    ///    12 h (`persist_data` :4466, Reticulum.py `PERSIST_INTERVAL`) and loaded at start
    ///    (:535-668). A path learned over a client's TCP connection is dropped at load (its
    ///    interface is gone, :555-582), but a client that synthesizes its tunnel on reconnect, as
    ///    ReTiCA does for a hub uplink, gets the tunnel's saved paths back without announcing
    ///    (`handle_tunnel`, :3099-3155), if the tunnel path is under `TUNNEL_PATH_TIMEOUT` (8 h,
    ///    :235, :1221) old; a restored path keeps its old timestamp and used mark. So an ordinary
    ///    clean, fast restart is a non-event for such a client; a crash loses what changed since
    ///    the last save. ReTiCA's relay has no tunnel table: the model is the worst case.
    ///  - The push hub (rns-push) also gives every registered destination a standby path as soon
    ///    as Transport is ready (see the top of this file); this model does not.
    func restart() async {
        await world.restart(self)
    }

    /// For `seconds` of world time from now, everything `phone` writes to the hub is lost while its
    /// socket stays open and it believes it is connected. What the hub writes to the phone still
    /// arrives. A frame is judged by the instant the app WROTE it, not the instant the world carried
    /// it. Modelled on ReTiCA's `MessagingWorld.hubIsDeaf(to:forSeconds:)`.
    ///
    /// When reference does this (RNS 1.6 Transport.py, read): `preprocess_inbound` (:1980-1987)
    /// HOLDS a packet that arrives before `Transport.ready` and drops it only after it has waited
    /// `READY_WAIT` (60 s, :241); `ready` is set once the path, tunnel and cache tables have loaded
    /// (:534-668). A hub ready within 60 s of accepting the socket loses nothing. A packet written
    /// `t` seconds after the listener came up is lost only if Transport becomes ready after
    /// `t + 60` s. So a deaf window of `w` seconds stands for a Transport startup of about `w + 60`
    /// seconds after the listener is up: a minute's window, two minutes; 200 s, about four and a
    /// half minutes — an extreme for a hub with a large table on slow storage.
    func deaf(to phone: Phone, forSeconds seconds: Int) {
        let now = world.clock.now
        phone.port.deafWindow = now..<now.advanced(by: .seconds(seconds))
    }

    /// Frames `phone` wrote that the deaf hub never read.
    func framesNotHeard(from phone: Phone) -> Int { phone.port.framesLostToDeafHub }

    /// Whether the hub's process holds a path to `phone`'s delivery destination (and has not
    /// forgotten it under `forgetsUnusedPaths`).
    func knowsPath(to phone: Phone) -> Bool { knowsPath(toDestination: phone.address) }

    /// Whether the hub's process holds a path to `destination` (and has not forgotten it under
    /// `forgetsUnusedPaths`). A pure read: it records nothing.
    func knowsPath(toDestination destination: Data) -> Bool {
        store.state.learned[destination] != nil && currentUse(of: destination, now: world.now)?.forgottenAt == nil
    }

    // MARK: A hub that forgets paths nobody uses (optional)
    //
    // MODELS reference RNS 1.6 Transport.py `UNUSED_PATH_LINGER`; READ, NOT REPRODUCED against a
    // real rnsd. The world's hub is ReTiCA's relay, which keeps a path for `Transport.pathExpiry`
    // (a week) whether or not anything uses it, and has no unused-path linger. The reference rule,
    // as read (`rns-latest`, Transport.py): a transport-enabled hub's table cull (:1145) removes a
    // path whose "used" mark is still 0 once `UNUSED_PATH_LINGER` (1 h 45 min, :228, :451-454) has
    // passed since the path's timestamp. A path stored from an announce starts unused (:2494) with
    // the announce's time (:2726); a later announce adopted for it moves the timestamp and KEEPS
    // the mark (:2510). The mark is set when the hub sends a packet along the path: a packet in
    // transport for the destination (:2387), a packet of a link to it (:2440), its own outbound
    // (:1618), or a link proof that proves the destination live (`mark_path_responsive`, :3632).
    // Answering a path request from the cached announce does not set it. Once removed, the hub
    // knows no path: it drops what it would have routed there and ignores path requests for it
    // (:3962-3963); the next announce stores a fresh, unused path. (Slow interfaces linger ten
    // times longer, :1132; a TCP link is not one.)
    //
    // Here, on top of the real relay: the world tracks each destination in the hub's path table.
    // A path counts as USED once the hub writes a DATA or LINKREQUEST packet addressed to that
    // destination (i.e. routed something there; link packets need a link request first, which
    // counts). A path still unused `linger` after the time the hub stored its last announce
    // (`LearnedDestination.learnedAt`) is FORGOTTEN: from then on the world drops every DATA or
    // LINKREQUEST packet the hub writes for that destination and every path response (an announce
    // with context `pathResponse`) it writes for it, which is what a hub without the path would
    // not have sent. A newer announce the hub stores revives it as a fresh, unused path; one it
    // stores BEFORE the cull (a full one, or a quiet PATH_RESPONSE refresh from the destination)
    // moves the path's time, so the cull counts from it.
    // Not modelled: the cull's 5 s period (forgetting is exact here); the pool-size cull of unused
    // paths (`PATH_POOL_UNUSED_TARGET`, :1150); `mark_path_responsive`'s other effect (it also
    // moves the path's timestamp and expiry).
    //
    // Whom it applies to: a plain RNS 1.6 transport hub, for every path. The push hub (rns-push)
    // re-pins each BOUND client's path every 10 s and marks it used (`ensure_push_path`), so a
    // push-registered phone on that hub is never culled there. It still applies on the push hub
    // to a device not registered for pushes, and, on ANY hub, to the path a SENDER's hub holds to
    // a remote recipient behind another hub that nobody there has routed to, whatever the
    // recipient's registration (rns-push pins only its own bound clients). This one-hub world
    // shows the first case only.

    /// How long a path nobody has routed along is kept; nil keeps every path (ReTiCA's relay).
    private(set) var unusedPathLinger: TimeInterval?
    private struct PathUse {
        /// When the hub stored the path's latest announce.
        var storedAt: Date
        var used: Bool
        /// When the hub forgot it, nil while it holds it.
        var forgottenAt: Date?
    }
    private var pathUse: [Data: PathUse] = [:]

    /// The hub forgets a path nobody has routed anything along `seconds` after it stored the
    /// path's announce (see "A hub that forgets paths nobody uses" above: models reference RNS 1.6
    /// `UNUSED_PATH_LINGER`, 6 300 s, read, not reproduced; a plain transport hub, not the push
    /// hub's pinned paths for registered clients). Set it before `start()`: only routing the model
    /// sees counts as use.
    func forgetsUnusedPaths(after seconds: TimeInterval) {
        unusedPathLinger = seconds
    }

    /// Brings `pathUse` up to date with the hub's path table at `now` and says whether the path to
    /// `destination` is forgotten.
    private func forgotten(_ destination: Data, now: Date) -> Bool {
        guard unusedPathLinger != nil else { return false }
        let use = currentUse(of: destination, now: now)
        // No entry: expired from the relay itself, so a later announce stores a fresh path.
        pathUse[destination] = use
        return use?.forgottenAt != nil
    }

    /// What the model holds for the path to `destination` at `now`, given the hub's path table:
    /// nil when the fault is off or the hub holds no path. Records nothing: a stale `pathUse` entry
    /// for a path the relay itself expired is cleared only by `forgotten`, i.e. when the frame
    /// filter next sees a packet for that destination.
    private func currentUse(of destination: Data, now: Date) -> PathUse? {
        guard let linger = unusedPathLinger, let entry = store.state.learned[destination] else { return nil }
        var use = pathUse[destination] ?? PathUse(storedAt: entry.learnedAt, used: false)
        while true {
            if let forgottenAt = use.forgottenAt {
                // A newer announce stored after the hub forgot the path: a fresh, unused one.
                guard entry.learnedAt > forgottenAt else { break }
                use = PathUse(storedAt: entry.learnedAt, used: false)
                continue
            }
            let cull = use.storedAt.addingTimeInterval(linger)
            // A newer announce adopted before the cull (a quiet PATH_RESPONSE refresh from the
            // destination counts: reference rewrites the entry's timestamp for it, :2510, :2726,
            // and its rate limit skips PATH_RESPONSE, :2584) moved the path's time: the cull counts
            // from it, whether or not a frame for the destination passed in between. (Only the
            // hub's latest announce is visible, so one adopted before the cull and overtaken by
            // another after it is not seen: the model would forget early there.) The same model as
            // ReTiCA's `MessagingWorld.RelayHub.forgetsUnusedPaths`.
            if entry.learnedAt > use.storedAt, entry.learnedAt <= cull {
                use.storedAt = entry.learnedAt
                continue
            }
            // The cull removes it once `linger` has passed since its announce.
            if !use.used, now > cull || entry.learnedAt > cull {
                use.forgottenAt = cull
                continue
            }
            break
        }
        return use
    }

    /// What of a frame the hub's process wrote leaves it, under `forgetsUnusedPaths`: nil when
    /// nothing does. Records the paths the frame routed along.
    fileprivate func pathTableFilter(_ frame: Data, now: Date) -> Data? {
        guard unusedPathLinger != nil else { return frame }
        var deframer = HDLCDeframer()
        let packets = deframer.ingest(frame)
        var kept: [Data] = []
        for raw in packets {
            guard let packet = Packet(raw: raw), store.state.learned[packet.destinationHash] != nil else {
                kept.append(raw)
                continue
            }
            let routed = packet.packetType == .data || packet.packetType == .linkRequest
            let pathResponse = packet.packetType == .announce && packet.context == .pathResponse
            guard routed || pathResponse else {
                kept.append(raw)
                continue
            }
            if forgotten(packet.destinationHash, now: now) { continue }
            if routed { pathUse[packet.destinationHash]?.used = true }
            kept.append(raw)
        }
        if kept.count == packets.count { return frame }
        if kept.isEmpty { return nil }
        return kept.reduce(into: Data()) { $0.append(HDLC.frame($1)) }
    }

    /// The hub's process starts, its connection to every client is up, and it relays.
    func start() async {
        await store.send(.start)
        world.connect(port)
        await world.settle()
        await store.send(.enableRelay(identity))
        await world.settle()
    }

    /// The hub does not take `phone`'s connection for the next `seconds` of world time: each dial
    /// fails at once (`.disconnected`) and the socket stays closed, so what the hub writes for the
    /// phone meanwhile is pushed. The app redials 5 s after a failed dial, and after a refusal over
    /// Wi-Fi that redial avoids Wi-Fi (`WorldSocket.open`): a Mac's has no path, so its next Wi-Fi
    /// dial is 10 s after the refusal; an iPhone's goes over cellular, which reaches the hub.
    func refuse(_ phone: Phone, forSeconds seconds: Int) {
        phone.port.uplink?.refusedUntil.setValue(world.clock.now.advanced(by: .seconds(seconds)))
    }

    /// The hub resets `phone`'s connection (the app sees `.disconnected`; nothing the app does
    /// closed it) and refuses its dials for the next `seconds` of world time (`refuse`), so the
    /// app's redial, 5 s after each failed dial (off Wi-Fi after a refused Wi-Fi one, as `refuse`
    /// says), gets through only after that.
    func drop(_ phone: Phone, refusingRedialsForSeconds seconds: Int) {
        refuse(phone, forSeconds: seconds)
        phone.port.uplink?.drop()
    }

    /// `phone`'s dials made in the next `seconds` of world time reach nothing: each stays
    /// connecting for ever (it neither connects nor fails), as on a network with no route to the
    /// hub. A dial made after that connects as usual; a stalled one stays stalled.
    func stall(_ phone: Phone, forSeconds seconds: Int) {
        phone.port.uplink?.stalledUntil.setValue(world.clock.now.advanced(by: .seconds(seconds)))
    }

    /// The hub resets `phone`'s connection: the app hears the drop and its socket is down.
    func resetConnection(of phone: Phone) {
        phone.port.uplink?.reset()
    }

    /// One dial of a phone, as the hub's log would show it (refused and stalled dials included).
    struct Dial: Equatable {
        /// World time since the world began.
        let at: Duration
        /// The hub took the connection (not refused, not stalled).
        let accepted: Bool
    }

    /// Every dial `phone` has made to the hub, oldest first.
    func dials(from phone: Phone) -> [Dial] {
        let start = world.epochInstant
        return (phone.port.uplink?.dials.value ?? []).map { Dial(at: start.duration(to: $0.at), accepted: $0.accepted) }
    }
}

/// The LXMF propagation node beside the hub.
@MainActor
final class NodeHost {
    let identity: Identity
    let store: TestStoreOf<LXMFServiceNode>
    let port: WorldPort
    private unowned let world: AppWorld

    fileprivate init(identity: Identity, store: TestStoreOf<LXMFServiceNode>, port: WorldPort, world: AppWorld) {
        self.identity = identity
        self.store = store
        self.port = port
        self.world = world
    }

    /// Its `lxmf.propagation` address.
    var address: Data {
        Destination.hash(identityHash: identity.hash, appName: LXMessage.appName, aspects: ["propagation"])
    }

    /// Links the node holds that `phone` opened to it: the responder links whose remote end
    /// identified as `phone` (a sync identifies its link before it asks for anything).
    func openLinks(from phone: Phone) -> Int {
        store.state.client.endpoint.links.filter {
            $0.role == .responder && $0.status != .closed && $0.remoteIdentity?.hash == phone.identity.hash
        }.count
    }

    /// For the next `seconds` of world time the node is slow to answer: every answer to a request
    /// it writes (a sync's message list, a download, a purge) waits, with whatever it writes after
    /// it, and arrives once the time is up. Link set-up is not held, so a sync gets its link and
    /// sends its list request, then stays "request sent".
    func holdAnswers(forSeconds seconds: Int) {
        port.answersHeldUntil = world.clock.now.advanced(by: .seconds(seconds))
    }

    /// Every link the node holds that someone else opened to it, identified or not.
    var openResponderLinks: Int {
        store.state.client.endpoint.links.filter { $0.role == .responder && $0.status != .closed }.count
    }

    /// Starts with node mode on: registers and announces the propagation destination. Start the hub
    /// first.
    func start() async {
        precondition(world.hubIsOnline, "start the hub first")
        await store.send(.client(.endpoint(.start)))
        world.connect(port)
        await world.settle()
        await store.send(.setNodeMode(true))
        enabledForConnection = port.uplink?.connectedAt.value
        await world.settle()
    }

    /// Set by `AppWorld.propagationNode`: node mode is enabled again on every new hub connection.
    fileprivate(set) var reEnablesNodeModeOnReconnect = false
    /// The hub connection (by when it came up) node mode was last enabled on.
    private var enabledForConnection: TestClock<Duration>.Instant?

    /// With `reEnablesNodeModeOnReconnect`: once a new hub connection is up and the node's Transport
    /// has its interface, enable node mode again, as the app does on `interfaceConnected`. Returns
    /// whether it did.
    fileprivate func reEnableNodeModeIfReconnected() async -> Bool {
        // Not before `start()` has enabled it the first time.
        guard reEnablesNodeModeOnReconnect, enabledForConnection != nil,
              port.online, let uplink = port.uplink, !uplink.down.value,
              let connected = uplink.connectedAt.value, connected != enabledForConnection,
              store.state.client.endpoint.transport.interfaces[InterfaceID("tcp:\(AppWorld.hubHost)")] != nil
        else { return false }
        enabledForConnection = connected
        await store.send(.setNodeMode(true))
        return true
    }
}

// MARK: - An outside correspondent

/// Someone on another LXMF app, sending through the propagation node by choice (`AppWorld.correspondent`).
@MainActor
final class Correspondent {
    let name: String
    let identity: Identity
    let store: TestStoreOf<LXMFNode>
    let port: WorldPort
    private unowned let world: AppWorld
    /// One message their app was handed (`LXMFNode.Action.Delegate.messageReceived`).
    struct Arrival: Sendable {
        let message: LXMessage
        let validated: Bool
        let method: LXMFRouter.DeliveryMethod
    }
    /// Every message their app was handed, in order: what their inbox shows.
    let received: LockIsolated<[Arrival]>

    fileprivate init(name: String, identity: Identity, store: TestStoreOf<LXMFNode>, port: WorldPort, world: AppWorld,
                     received: LockIsolated<[Arrival]>) {
        self.name = name
        self.identity = identity
        self.store = store
        self.port = port
        self.world = world
        self.received = received
    }

    /// Their `lxmf.delivery` address, which the app files their messages under.
    var address: Data { LXMessage.deliveryHash(identityHash: identity.hash) }

    /// Their app starts and connects to the hub, pointed at the world's propagation node. Start the
    /// hub first, and this before the node, so the node's announce reaches it.
    func start() async {
        precondition(world.hubIsOnline, "start the hub first")
        await store.send(.endpoint(.start))
        world.connect(port)
        await world.settle()
        await store.send(.setPropagationNode(destinationHash: world.propagationNodeAddress))
        await world.settle()
    }

    /// They announce themselves (their delivery destination, with a display name): whoever is
    /// online hears who they are, so a message from them can be checked and filed.
    /// `stampCost`: their app demands a delivery stamp of that cost, and says so in the announce.
    func announce(stampCost: Double? = nil) async {
        await store.send(.setDisplayName(name, stampCost: stampCost))
        await store.send(.registerDelivery)
        await world.settle()
    }

    /// They send `text` to `phone` by way of the propagation node (the propagated method), as a
    /// person does who picks "send via propagation node". Needs `phone`'s announce heard first.
    func sendThroughTheNode(_ text: String, to phone: Phone) async {
        await store.send(.sendViaPropagation(destinationHash: phone.address, title: Data(), content: Data(text.utf8)))
        await world.settle()
    }

    /// Whether this store has heard `phone`'s identity (its announce).
    func knows(_ phone: Phone) -> Bool { store.state.endpoint.recall(destinationHash: phone.address) != nil }
}

// MARK: - Watching what reaches a phone's database

/// Counts every committed transaction that changed a row of a phone's database, with the tables it
/// touched, whoever wrote it. `Phone.kill()` reads the count when the process has ended, and the
/// next `startNewProcess()` checks that nothing committed in between: a dead process writes
/// nothing (review of fix round 6, finding 3). The guard covers any writer, not only the timers a
/// `ProcessClock` stops.
final class CommitCounter: TransactionObserver, @unchecked Sendable {
    /// The tables each commit touched, oldest first.
    let commits = LockIsolated<[[String]]>([])
    private var touched: Set<String> = []

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }

    func databaseDidChange(with event: DatabaseEvent) { touched.insert(event.tableName) }

    func databaseDidCommit(_ db: Database) {
        guard !touched.isEmpty else { return }
        let tables = touched.sorted()
        touched = []
        commits.withValue { $0.append(tables) }
    }

    func databaseDidRollback(_ db: Database) { touched = [] }
}

// MARK: - Watching the message rows

/// Records every status a message row takes, as the app commits it, with the world time of that
/// commit (the app's writes run inside effects on the world's clock, so `clock.now` at the commit
/// is when the write happened, not the end of the step that ran it). A row is read back by rowid
/// after each commit that touched the messages table; a status equal to the row's last recorded
/// one is not recorded again.
final class StatusWatcher: TransactionObserver, @unchecked Sendable {
    let changes = LockIsolated<[(hash: String, status: String, at: Duration)]>([])
    private let clock: TestClock<Duration>
    private let epoch: TestClock<Duration>.Instant
    private var touched: Set<Int64> = []
    private var last: [Int64: String] = [:]

    init(clock: TestClock<Duration>, epoch: TestClock<Duration>.Instant) {
        self.clock = clock
        self.epoch = epoch
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        eventKind.tableName == Message.tableName
    }

    func databaseDidChange(with event: DatabaseEvent) {
        touched.insert(event.rowID)
    }

    func databaseDidCommit(_ db: Database) {
        guard !touched.isEmpty else { return }
        let ids = touched.sorted()
        touched = []
        let at = epoch.duration(to: clock.now)
        let list = ids.map(String.init).joined(separator: ",")
        guard let rows = try? Row.fetchAll(db, sql: "SELECT rowid, messageHash, status FROM \(Message.tableName) WHERE rowid IN (\(list)) ORDER BY rowid")
        else { return }
        for row in rows {
            let id: Int64 = row[0]
            let hash: String = row[1]
            let status: String = row[2]
            guard last[id] != status else { continue }
            last[id] = status
            changes.withValue { $0.append((hash, status, at)) }
        }
    }

    func databaseDidRollback(_ db: Database) { touched = [] }
}

// MARK: - A phone

/// One person's phone with the app installed. What survives the app's process (the database, the
/// settings, the Keychain, the push storage, the attachment and avatar folders, the logs a test
/// reads) is made once here; `makeStore()` builds the process, and is what a relaunch calls again.
@MainActor
final class Phone {
    let name: String
    let identity: Identity
    let database: CountedDatabase
    let pushStorage: PushStorage
    /// The Keychain: the own ratchet ring, the tunnel identity and the MeshCore key live here.
    let keychain: InMemoryKeychain
    let attachmentStore: AttachmentStore
    let avatarStore: AvatarStore
    /// `\.defaultAppStorage`: `@Shared(.appStorage)` settings (display name, propagation node, …).
    let appStorage: UserDefaults
    /// `\.defaultFileStorage`: `@Shared(.fileStorage)` settings (the node list, drafts). One value:
    /// `FileStorage.inMemory` is a fresh empty file system on every access.
    let fileStorage: FileStorage
    /// Local notifications the app posted ("Message not sent").
    let notifications = LockIsolated<[LocalNotificationClient.Posted]>([])
    /// Local notifications the app withdrew, by id.
    let withdrawnNotifications = LockIsolated<[String]>([])
    /// Every value the app set the icon badge to, in order.
    let badgeValues = LockIsolated<[Int]>([])
    /// Background time iOS grants when the app asks, in seconds of world time; nil grants none.
    let backgroundTimeGranted = LockIsolated<Int?>(25)
    /// The app's path monitor (`\.networkPath`): what it last reported, `unknown` before its first
    /// report. A phone reports Wi-Fi when it is made unless `world.phone(networkReported: false)`.
    let networkPath = NetworkPathTracker()
    /// Background tasks begun and ended, by id, in order.
    let backgroundTasksBegun = LockIsolated<[Int]>([])
    let backgroundTasksEnded = LockIsolated<[Int]>([])
    /// The pending expiry of each background-time grant of the running process.
    private let backgroundExpiries = LockIsolated<[Task<Void, Never>]>([])
    /// The propagation node the app is pointed at (`\.defaultPropagationHex`), nil for none.
    let propagationHex: String?
    let ratchets: Bool
    let port: WorldPort
    private let wiring: Wiring
    /// `\.uuid` draws across every process of this phone, so a relaunch never reuses a row id.
    private let uuidDraws = LockIsolated<Int>(0)
    /// The temporary folder that holds the attachment and avatar folders; removed by `cleanUp()`.
    private let folder: URL
    private unowned let world: AppWorld
    private var current: TestStoreOf<AppFeature>?
    /// Set when the current process is killed: its destination store's clock stops (`ProcessClock`).
    private var processKilled = LockIsolated(false)
    /// Every write that reaches this phone's database (`CommitCounter`).
    private let commitCounter = CommitCounter()
    /// How many commits the database had when the last process ended; nil while one runs.
    private var commitsAtProcessEnd: Int?

    /// Commits to this phone's database so far (`AppWorld.quiet` watches it change).
    var commitCount: Int { commitCounter.commits.value.count }

    /// SQL statements run on this phone's database so far, reads included (its trace).
    var statementCount: Int { statements.value }
    private let statements = LockIsolated(0)

    /// Block until the database has done everything asked of it so far (a synchronous barrier).
    func waitForDatabase() { Phone.barrier(database) }

    /// A plain function, so the synchronous `barrierWriteWithoutTransaction` is the one called.
    /// Under `BarrierWatchdog` (AppWorldQuiet.swift), which only reports a barrier that hangs.
    private nonisolated static func barrier(_ database: any DatabaseWriter) {
        BarrierWatchdog.run { try? database.barrierWriteWithoutTransaction { _ in } }
    }

    /// Commits to this phone's database since its last process ended, with the tables each touched;
    /// nil while a process runs. A dead process writes nothing, so this stays empty.
    var commitsSinceProcessEnded: [[String]]? {
        commitsAtProcessEnd.map { Array(commitCounter.commits.value.dropFirst($0)) }
    }

    /// The running app. Replaced on relaunch; there is none between `quit()` and `relaunch()`.
    var store: TestStoreOf<AppFeature> {
        guard let current else { preconditionFailure("\(name)'s app is not running") }
        return current
    }

    /// The running app, nil between `quit()` and `relaunch()`.
    var running: TestStoreOf<AppFeature>? { current }

    /// This phone's `lxmf.delivery` address.
    var address: Data { LXMessage.deliveryHash(identityHash: identity.hash) }

    /// The node entry the person added for the hub. It names a push hub destination, so the app has
    /// a push node and saves the hub's host and port for its notification extension (push stays
    /// unregistered: no APNs token ever arrives, and the world's hub has no registration
    /// destination; it pushes by the dormant-interface rule, see `AppWorld.recordPush`).
    nonisolated static let hubEntry = NodeEntry(
        id: UUID(uuidString: "4855B000-0000-4000-8000-000000000001")!, name: "Hub",
        host: AppWorld.hubHost, port: Int(WorldSocket.port), enabled: true,
        pushHubHex: "a1b2c3d4e5f60718293a4b5c6d7e8f90")

    /// The second node `AppWorld.phone(unreachableNode: true)` adds: a host the world has no socket
    /// for, so every dial of it fails at once.
    nonisolated static let unreachableEntry = NodeEntry(
        id: UUID(uuidString: "4855B000-0000-4000-8000-000000000002")!, name: "Far",
        host: "far.example", port: Int(WorldSocket.port), enabled: true)

    /// The periodic sync runs (`AppWorld.phone(periodicSync:)`).
    let periodicSync: Bool
    /// The node list also holds `unreachableEntry`.
    let unreachableNode: Bool
    /// The app has AutoInterface and the phone is on the world's LAN (`AppWorld.phone(onLAN:)`).
    let onLAN: Bool
    /// A delivery limit the cell sets over the app's (`AppWorld.phone(deliveryLimitKB:)`); nil (the
    /// default), the harness writes nothing and the limit is what the app's own `AppFeature.State`
    /// init sets (AppFeature.swift:720-721), so every scenario runs that wiring (final review F-3).
    let deliveryLimitKB: UInt64?
    /// The hub is in the app's node list and enabled (`AppWorld.phone(onHub:)`).
    let onHub: Bool
    /// The app's listener is reachable in the world (`AppWorld.phone(listens:)`).
    let listens: Bool
    /// The phone whose listener the app dials, by name (`AppWorld.phone(dialsListenerOf:)`).
    let listenerHost: String?

    /// The node entry the person added for another phone's listener: its name is the host.
    nonisolated static func listenerEntry(host: String) -> NodeEntry {
        let n = host.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFF }
        return NodeEntry(id: UUID(uuidString: "4855B000-0000-4000-8001-00000000\(String(format: "%04X", n))")!,
                  name: host, host: host, port: Int(WorldSocket.port), enabled: true)
    }

    /// The LAN address a person types to reach the listener of the phone `host` names (a private
    /// literal, 192.168.0.x): what the product's route rule sees for a dial of it (`WorldSocket
    /// .routeHost`). The entry itself carries the name, which is how the world wires the dial.
    nonisolated static func listenerLANAddress(of host: String) -> String {
        "192.168.0.\(100 + host.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) % 150 })"
    }

    /// The node entry for the listener this phone dials, nil when it dials none.
    var listenerEntry: NodeEntry? { listenerHost.map(Phone.listenerEntry(host:)) }

    fileprivate init(name: String, port: WorldPort, wiring: Wiring, propagationHex: String?, ratchets: Bool,
                     periodicSync: Bool, unreachableNode: Bool, platform: Platform, onLAN: Bool,
                     deliveryLimitKB: UInt64?, onHub: Bool, listens: Bool, listenerHost: String?,
                     world: AppWorld) {
        self.onHub = onHub
        self.listens = listens
        self.listenerHost = listenerHost
        self.deliveryLimitKB = deliveryLimitKB
        self.periodicSync = periodicSync
        self.unreachableNode = unreachableNode
        self.platform = platform
        self.onLAN = onLAN
        self.name = name
        self.identity = Identity()
        // Counted, so the world's quiet knows when an access is in flight (`CountedDatabase`).
        self.database = CountedDatabase(try! AppDatabase.makeInMemory(), work: world.databaseWork)
        self.pushStorage = .temporary()
        self.keychain = InMemoryKeychain()
        let folder = FileManager.default.temporaryDirectory.appending(path: "AppWorld-\(name)-\(UUID().uuidString)")
        self.attachmentStore = AttachmentStore(baseDirectory: folder.appending(path: "Attachments"))
        self.avatarStore = AvatarStore(baseDirectory: folder.appending(path: "Avatars"))
        self.folder = folder
        self.appStorage = .inMemory
        self.fileStorage = .inMemory
        self.propagationHex = propagationHex
        self.ratchets = ratchets
        self.port = port
        self.wiring = wiring
        self.world = world
        self.statusWatcher = StatusWatcher(clock: world.clock, epoch: world.epochInstant)
        database.add(transactionObserver: statusWatcher, extent: .databaseLifetime)
        database.add(transactionObserver: commitCounter, extent: .databaseLifetime)
        // Every statement, reads included, is database work `AppWorld.quiet` sees.
        let statements = statements
        try? database.writeWithoutTransaction { db in
            db.trace { _ in statements.withValue { $0 += 1 } }
        }
        self.current = makeStore()
    }

    /// Every status a message row took, in order, with when (`statusChanges(of:)`).
    private let statusWatcher: StatusWatcher

    /// The statuses the row with this message hash took, oldest first, each with the world time
    /// (since the world began) of the transaction that wrote it: recorded as the app commits each
    /// write, not sampled between steps, so a status held for less than a step is still seen.
    func statusChanges(of messageHash: String) -> [(status: String, at: Duration)] {
        statusWatcher.changes.value.filter { $0.hash == messageHash }.map { ($0.status, $0.at) }
    }

    /// The app's process: a new `AppFeature` store over everything this phone keeps. The State is
    /// built inside the store's dependency scope, so its `@Shared` settings bind to this phone's
    /// storage, not the test-wide default.
    private func makeStore() -> TestStoreOf<AppFeature> {
        let identity = identity
        let pushStorage = pushStorage
        let database = database
        let attachmentStore = attachmentStore
        let avatarStore = avatarStore
        let appStorage = appStorage
        let fileStorage = fileStorage
        let notifications = notifications
        let withdrawn = withdrawnNotifications
        let badgeValues = badgeValues
        let keychain = keychain
        let ratchets = ratchets
        let propagationHex = propagationHex
        let uuidDraws = uuidDraws
        let wiring = wiring
        let backgroundTask = backgroundTaskClient()
        let networkPath = networkPath
        // Fresh per process: `unreadCounts` is `@Shared(.inMemory)`.
        let processMemory = InMemoryStorage()
        let periodicSync = periodicSync
        let unreachableNode = unreachableNode
        let onLAN = onLAN
        let deliveryLimitKB = deliveryLimitKB
        let platform = platform
        let onHub = onHub
        let listenerEntry = listenerEntry
        // A new destination store per process, on the world's clock: what one process has buffered
        // and not flushed is gone when it quits, as in the app. Its clock is this process's own
        // view of the world clock (`ProcessClock`): once `kill()` ends the process every sleep
        // throws, so the store's pending flush (an unstructured Task, DestinationStoreDatabase.swift
        // :300-307, which no effect cancellation reaches) returns without writing and the buffer
        // is lost, as with a SIGKILL. Before fix round 6 that flush still wrote after the "kill".
        let killed = LockIsolated(false)
        processKilled = killed
        let destinations = DestinationStore.database(
            database, clock: ProcessClock(base: world.worldClock, killed: killed))
        let store = TestStore(initialState: Phone.initialState(identity: identity, pushStorage: pushStorage,
                                                               periodicSync: periodicSync,
                                                               unreachableNode: unreachableNode,
                                                               onLAN: onLAN, platform: platform,
                                                               deliveryLimitKB: deliveryLimitKB,
                                                               onHub: onHub, listenerEntry: listenerEntry)) {
            Noting(base: AppFeature(), activity: wiring.worldClock.activity)
        } withDependencies: {
            wiring.apply(&$0)
            $0.defaultAppStorage = appStorage
            $0.defaultFileStorage = fileStorage
            $0.defaultInMemoryStorage = processMemory
            $0.defaultDatabase = database
            $0.destinationStore = destinations
            // The Announces sheet's and member picker's page, read from this phone's database.
            $0.announceListClient = .database(database)
            $0.uuid = UUIDGenerator {
                let n = uuidDraws.withValue { value -> Int in
                    value += 1
                    return value
                }
                return UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", n))")!
            }
            $0.attachmentStore = attachmentStore
            $0.avatarStore = avatarStore
            $0.localNotifications = .recording(into: notifications, removed: withdrawn)
            $0.badge = .recording(into: badgeValues)
            $0.backgroundTask = backgroundTask
            $0.networkPath = .tracking(networkPath)
            // The iOS app writes the sender directory the Notification Service Extension reads.
            $0.senderDirectoryWriter = SenderDirectoryWriter(isEnabled: true) { try $0.save($1) }
            $0.ownRatchetStore = ratchets ? .live(ops: keychain.ops) : .inert
            $0.tunnelIdentityStore = .live(ops: keychain.ops)
            $0.meshCoreKeyStore = .live(ops: keychain.ops)
            $0.defaultPropagationHex = propagationHex
            // As `AppRuntime` installs it: answer peers' /publicKey requests with our key.
            $0.requestResponder = RequestResponder { path, _, _ in
                guard path == AppFeature.publicKeyRequestPath else { return nil }
                return identity.publicKey
            }
            // No system services: APNs, Bluetooth and a listening socket stay inert.
            $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                           unregisterForRemoteNotifications: {})
            $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in }, openChannel: { _ in },
                                     send: { _, _ in }, closeChannel: { _ in }, stop: { })
            // A phone that listens in the world keeps the world's listener (`Wiring.apply`).
            if wiring.listener == nil {
                $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                             close: { _ in }, stop: { })
            }
        }
        store.exhaustivity = .off
        return store
    }

    /// What the app builds at launch, plus what the person set up before: the hub as their one node.
    /// Called inside the store's dependency scope (the `initialState` autoclosure).
    private static func initialState(identity: Identity, pushStorage: PushStorage, periodicSync: Bool,
                                     unreachableNode: Bool, onLAN: Bool, platform: Platform,
                                     deliveryLimitKB: UInt64?, onHub: Bool = true,
                                     listenerEntry: NodeEntry? = nil) -> AppFeature.State {
        var state = AppFeature.State(identity: identity, pushStorage: pushStorage,
                                     bundleID: "co.example.app", pushEnvironment: .sandbox)
        // Off the LAN the phone has no AutoInterface at all. On it, AutoInterface is available (the
        // setting, `autoInterfaceEnabled`, is on by default) and, as `AutoInterfaceAvailability`
        // decides on the device, stops in the background on iOS and keeps running on the Mac. The
        // tests run on the Mac, so the iOS value is set here.
        state.autoInterfaceAvailable = onLAN
        if onLAN { state.autoInterfaceStopsInBackground = platform == .iOS }
        state.periodicSyncEnabled = periodicSync
        // The app stamps its announces at value 25, about 47 s of real CPU in a debug build, and an
        // announce waits for it. The world's nodes do not enforce stamps, so the value changes only
        // how long the search takes: 8 keeps it to milliseconds.
        state.node.client.endpoint.transport.destinationValue = 8
        // Only a cell's own override: otherwise the limit is the production init's.
        if let deliveryLimitKB { state.node.client.deliveryTransferLimitKB = deliveryLimitKB }
        if state.nodes.isEmpty {
            // Off the hub, its entry is kept but disabled, so no launch fills an empty list in again.
            var hub = Phone.hubEntry
            hub.enabled = onHub
            var nodes = unreachableNode ? [hub, Phone.unreachableEntry] : [hub]
            if let listenerEntry { nodes.append(listenerEntry) }
            state.$nodes.withLock { $0 = nodes }
        }
        return state
    }

    /// iOS's background time: `begin` grants `backgroundTimeGranted` seconds of world time and calls
    /// `onExpire` when they have passed.
    private func backgroundTaskClient() -> BackgroundTaskClient {
        let granted = backgroundTimeGranted
        let begun = backgroundTasksBegun
        let ended = backgroundTasksEnded
        let clock = world.worldClock
        let expiries = backgroundExpiries
        return BackgroundTaskClient(
            begin: { onExpire in
                guard let seconds = granted.value else { return nil }
                let id = begun.withValue { ids -> Int in
                    ids.append(ids.count + 1)
                    return ids.count
                }
                let expiry = Task {
                    // Cancelled by `quit()`: a killed process's grant never expires into it.
                    guard (try? await clock.sleep(for: .seconds(seconds))) != nil else { return }
                    onExpire()
                }
                expiries.withValue { $0.append(expiry) }
                return id
            },
            end: { id in ended.withValue { $0.append(id) } },
            remaining: { TimeInterval(granted.value ?? 0) })
    }

    // MARK: What the person does

    /// The person opens the app: `.onLaunch`, as `AppRuntime` sends it. The socket to the hub comes
    /// up and the app registers its delivery destination (which announces). Launch after the hub.
    /// With `ratchets`, the app's own ratchet ring must then be in the Keychain, read the way the
    /// Notification Service Extension reads it.
    func launch() async {
        await open()
        await waitUntilLaunched()
    }

    /// The second half of `launch()`: waits (up to 30 s each) for the app to register its delivery
    /// destination (at its first `interfaceConnected`) and, with `ratchets`, to save its ring. For a
    /// phone whose only interface is another phone's dial of its listener, `open()` both first.
    func waitUntilLaunched() async {
        let registered = await world.advance(upTo: 30) {
            self.store.state.node.client.deliveryDestinationHash != nil
        }
        #expect(registered, "\(name)'s app never registered its delivery destination")
        if ratchets {
            let saved = await world.advance(upTo: 30) { !self.savedRatchetRing.isEmpty }
            #expect(saved, "\(name)'s app saved no ratchet ring to its Keychain")
        }
    }

    /// The first half of `launch()`: the process starts and `.onLaunch` is sent, and nothing is
    /// waited for. The launch's work (its database reads, then the dial) is still in flight, as it
    /// is when iOS makes the scene active a moment later (`.foregrounded`).
    func open() async {
        // Only a phone on the LAN has anything to reach without the hub; its dials are refused
        // until the hub starts (`AppWorld.connect`).
        #expect(world.hubIsOnline || onLAN || !onHub, "\(name) launched before the hub was online")
        world.connect(port)
        await store.send(.onLaunch)
    }

    /// The own ratchet ring of the delivery destination as the Keychain holds it, `[]` when none
    /// (or unreadable). Read through `OwnRatchetRing.reader`, the extension's read.
    var savedRatchetRing: [Data] {
        let read = OwnRatchetRing.reader(accessGroup: SharedIdentityLocation.accessGroup, ops: keychain.ops)
        return read(address) ?? []
    }

    /// The person quits the app, as the real app target does it on each platform (review of fix
    /// round 6, finding 1). Neither path stops the endpoint: the only `.endpoint(.stop)` in the app
    /// is the person's Disconnect (AppFeature.swift:1944). So Transport culls nothing and the
    /// app's GRDB `removePaths` never runs at a quit.
    ///  - The Mac app (`.mac`): `applicationShouldTerminate` → `AppRuntime.terminating()`
    ///    (ReTiCAMsgr/AppDelegate.swift:142-148, AppRuntime.swift:300-309) sends `.terminating`,
    ///    which flushes the destination store, saves the drafts and the own ratchet ring
    ///    (AppFeature.swift:1843-1851), and waits for those effects for at most 2 s (wall time, as
    ///    there); then the process ends (`kill()`).
    ///  - The iPhone app (`.iOS`): the person swipes it away from the app switcher, so it is
    ///    backgrounded first (`.backgrounded`: its flush, the closed TCP clients, AutoInterface
    ///    stopped) and then iOS ends it (`kill()`).
    /// Before fix round 7 this sent `.endpoint(.stop)`, a quit kinder than the product's, which
    /// culled the spawned routes and hid IS-30 (fixed in ReTiCA 842a968) from the ordinary quit.
    func quit() async {
        guard current != nil else {
            Issue.record("\(name)'s app is not running")
            return
        }
        // No local reference to the store may outlive this switch: `kill()` proves it released.
        switch platform {
        case .mac:
            let task = await store.send(.terminating)
            // AppRuntime.terminating(limit: .seconds(2)): the writes or the limit, whichever first.
            // Past the limit the real app ends anyway; here that is also reported as an issue,
            // since a cell whose quit writes overran would not show what the app saved.
            await task.finish(timeout: .seconds(2))
        case .iOS:
            await background()
        }
        await kill()
    }

    /// The app's process is KILLED: it ends with nothing of its own way out (a force quit, a crash, a
    /// power loss, iOS ending a suspended app). No action reaches the store: its in-flight effects
    /// are cancelled without running anything, so there is no endpoint `.stop`, Transport culls
    /// nothing, the app's GRDB `removePaths` never runs, and destination rows still buffered are
    /// lost: the process's destination store sleeps on its `ProcessClock`, stopped here first, so its
    /// pending flush (an unstructured Task no effect cancellation reaches) never writes
    /// (`aKilledAppLosesWhatItsDestinationStoreBuffered`). The OS closes its sockets (`AppWorld.closeSockets(ofKilled:)`): its peers see the
    /// close as they would a quit's. The database, settings, Keychain, push storage and folders
    /// survive, as with `quit()`, and the old store must be deallocated.
    func kill() async {
        weak var released: TestStoreOf<AppFeature>?
        do {
            guard let old = current else {
                Issue.record("\(name)'s app is not running")
                return
            }
            // First: from this instant the dead process's destination store writes nothing more.
            processKilled.setValue(true)
            // The process has ended here, so the guard counts from here: a commit during the
            // teardown and settle below is a dead process's write (review of fix round 7, minor 1).
            commitsAtProcessEnd = commitCounter.commits.value.count
            await old.skipInFlightEffects(strict: false)
            released = old
        }
        for task in backgroundExpiries.withValue({ tasks in defer { tasks = [] }; return tasks }) { task.cancel() }
        world.closeSockets(ofKilled: self)
        current = nil
        if let duringKillSettle {
            self.duringKillSettle = nil
            await duringKillSettle()
        }
        await world.settle()
        port.online = false
        await world.quiet()
        MainSerial.keep()
        #expect(released == nil, "\(name)'s killed app process is still alive")
    }

    /// Harness-test seam: run once inside the next `kill()`, after the process ended and before
    /// its settle, standing for a dead process's leaked work (`aWriteAfterTheProcessEndedIsSeen`).
    var duringKillSettle: (@MainActor () async -> Void)?

    /// A new process over everything the phone keeps, not yet launched: a fresh `AppFeature` store
    /// with fresh process memory (`\.defaultInMemoryStorage`). `relaunch()` is this plus `launch()`.
    /// Checks first that nothing reached the database since the last process ended
    /// (`commitsSinceProcessEnded`): a dead process writes nothing.
    func startNewProcess() {
        precondition(current == nil, "quit \(name)'s app first")
        if let late = commitsSinceProcessEnded {
            #expect(late.isEmpty, "\(name)'s database took \(late.count) commits after its process ended (tables \(late)): a dead process wrote")
        }
        commitsAtProcessEnd = nil
        world.processStarted(self)
        current = makeStore()
        uncheckedUseMainSerialExecutor = true
    }

    /// The person opens the app again after it was killed: a cold start over the same database and
    /// storages (`quit()` first if it is still running).
    func relaunch() async {
        if current != nil { await quit() }
        startNewProcess()
        await launch()
    }

    /// The phone goes out of range of the hub: its socket stays open and both ends believe they are
    /// connected, but nothing is carried either way until `restoreSocket()`. What the hub writes for
    /// the phone meanwhile is dropped — it is NOT push-waiting: a push hub only pushes for a socket
    /// the phone CLOSED (the dormant-interface rule), which `background()` does.
    func loseSocket() { port.plugged = false }

    /// Back in range: the same socket carries again.
    func restoreSocket() { port.plugged = true }

    /// The app leaves the screen (`.backgrounded`): with nothing in flight it closes its hub socket at
    /// once; otherwise it borrows background time (`backgroundTimeGranted`). The store keeps running
    /// its timers on the world clock, which a suspended iOS app would not.
    func background() async {
        await store.send(.backgrounded)
        await world.settle()
    }

    /// The app returns (`.foregrounded`): it redials what is down and drains the push inbox.
    func foreground() async {
        await store.send(.foregrounded)
        await world.settle()
    }

    /// The app's connection to the hub is open (not closed by the app, not refused or reset).
    var hubSocketOpen: Bool { port.uplink?.down.value == false }

    /// The app has the hub's interface up (`interfaceConnected` seen, no disconnect since).
    var hubInterfaceUp: Bool { store.state.connectedInterfaces.contains(Phone.hubEntry.interfaceID) }

    /// LAN peers the app's AutoInterface has registered now (`autoInterfacePeerCount`): each is an
    /// `auto:` interface. 0 for a phone not on the LAN.
    var lanPeerCount: Int { store.state.autoInterfacePeerCount }

    /// The medium a learned route is held on.
    enum RouteMedium: Equatable, Sendable { case lan, hub, listener }

    /// The medium of one of this app's interfaces: `auto:` the LAN, `tcpserver:` (an accepted
    /// connection) and the dialed listener's slot the listener, the hub entry's slot the hub; nil
    /// for any other.
    func medium(of id: InterfaceID) -> AppMedium? {
        let raw = id.rawValue
        if raw.hasPrefix("auto:") { return .lan }
        if raw.hasPrefix("tcpserver:") { return .listener }
        if id == Phone.hubEntry.interfaceID { return .hub }
        if let entry = listenerEntry, id == entry.interfaceID { return .listener }
        return nil
    }

    /// The app's interfaces on `medium` that Transport holds now (connected or not).
    func interfaces(on medium: AppMedium) -> [InterfaceID] {
        store.state.node.client.endpoint.transport.interfaces.keys
            .filter { self.medium(of: $0) == medium }.sorted { $0.rawValue < $1.rawValue }
    }

    /// The app's CONNECTED interfaces on `medium` (`connectedInterfaces`).
    func connectedInterfaces(on medium: AppMedium) -> Set<InterfaceID> {
        store.state.connectedInterfaces.filter { self.medium(of: $0) == medium }
    }

    /// The bitrate Transport holds for the app's interface `id`, nil when it holds none.
    func bitrate(of id: InterfaceID) -> Int? {
        store.state.node.client.endpoint.transport.interfaces[id]?.bitrate
    }

    /// The interface id of the app's learned route to `other`: in state, or for a stranger in
    /// normal mode, in the stored path rows. Nil with no route.
    ///
    /// State is authoritative wherever Transport holds the destination's rows (full-table mode once
    /// loaded, or a loaded working-set member; `rowsLoaded(for:)`): there, no route in state is no
    /// route, even if a stored row is left behind. So a fix that drops a route from Transport but
    /// leaves its `LearnedDestinationRow` is not misreported as still holding it (final review F1).
    private func routeInterfaceID(to other: Phone) async -> String? {
        let transport = store.state.node.client.endpoint.transport
        if let route = transport.learned[other.address] {
            return route.interfaceID.rawValue
        }
        if transport.rowsLoaded(for: other.address) { return nil }
        let hex = other.address.hexString
        let row = try? await database.read { db in
            try LearnedDestinationRow.where { $0.destinationHashHex.eq(hex) }.fetchOne(db)
        }
        return row?.interfaceId
    }

    /// The KIND of medium the app's learned route to `other` is held on, whether or not that
    /// interface is still up (as ReTiCA's `MessagingWorld.routeMedium`): `.lan` for an `auto:`
    /// interface, `.hub` for the hub node's TCP slot, nil with no route. A route stranded on a LAN
    /// peer that has gone is still `.lan`: Transport's `.interfaceDisconnected` leaves `learned`
    /// alone (ReTiCA Transport.swift:1411-1427); see `routeIsStranded`. An id that is neither
    /// records an issue and returns nil.
    func routeMedium(to other: Phone) async -> RouteMedium? {
        guard let id = await routeInterfaceID(to: other) else { return nil }
        switch medium(of: InterfaceID(id)) {
        case .lan?: return .lan
        case .hub?: return .hub
        case .listener?: return .listener
        case nil:
            Issue.record("\(name)'s route to \(other.name) is on \(id), which is neither the LAN, the hub nor a listener")
            return nil
        }
    }

    /// The medium of the path row this phone's DATABASE holds for `other` (what a relaunch loads),
    /// whatever Transport holds in state; nil with no row. `.some(nil)`: a row on an interface that
    /// is none of the three media.
    func storedRouteMedium(to other: Phone) async -> AppMedium?? {
        let hex = other.address.hexString
        let row = try? await database.read { db in
            try LearnedDestinationRow.where { $0.destinationHashHex.eq(hex) }.fetchOne(db)
        }
        guard let id = row?.interfaceId else { return nil }
        return .some(medium(of: InterfaceID(id)))
    }

    /// When the route in the path row this phone's DATABASE holds for `other` was learned; nil with
    /// no row. Against `routeLearnedAt`: an older stored date is a save still buffered.
    func storedRouteLearnedAt(to other: Phone) async -> Date? {
        let hex = other.address.hexString
        let row = try? await database.read { db in
            try LearnedDestinationRow.where { $0.destinationHashHex.eq(hex) }.fetchOne(db)
        }
        return row?.learnedAt
    }

    /// When the app's Transport learned the route to `other` it holds in state; nil with none.
    func routeLearnedAt(to other: Phone) -> Date? {
        store.state.node.client.endpoint.transport.learned[other.address]?.learnedAt
    }

    /// The app's route to `other` is held on the LAN. Kind only: it may be stranded
    /// (`routeIsStranded`).
    func routeIsOnLAN(to other: Phone) async -> Bool { await routeMedium(to: other) == .lan }

    /// The app holds a route to `other` on an interface that is no longer connected: the route is
    /// stranded (a send on it fails `.interfaceUnavailable`) and nothing has re-homed it yet.
    /// False with no route.
    func routeIsStranded(to other: Phone) async -> Bool {
        guard let id = await routeInterfaceID(to: other) else { return false }
        return !store.state.connectedInterfaces.contains(InterfaceID(id))
    }

    /// The person registers for push: APNs hands the app a device token, the app asks the hub to
    /// register it, and the hub answers. The `/register` link itself is not run (the world's hub has
    /// no registration destination): the hub's response is handed to the app as the link would hand
    /// it, and the world's push hub binds the phone to its current connection. `bindsPathResponses`:
    /// the response carries `"binds_path_responses": true`, as rns-push's does after its
    /// bind-path-responses change. Needs the app launched and the hub interface up.
    func registerForPush(bindsPathResponses: Bool) async {
        #expect(hubInterfaceUp, "\(name) registers for push with its hub interface down")
        await store.send(.push(.deviceTokenReceived(Data(repeating: 0xA5, count: 32))))
        #expect(store.state.push.status == .registering, "\(name)'s app did not start a registration")
        var pairs: [MsgPackValue.Pair] = [
            .init("ok", .bool(true)),
            .init("destination_hash", .bin(address)),
            .init("expires_at", .uint(UInt64(world.now.timeIntervalSince1970) + 30 * 24 * 3600)),
        ]
        if bindsPathResponses { pairs.append(.init("binds_path_responses", .bool(true))) }
        await store.send(.push(.registrationResponse(.success(MsgPack.encode(.map(pairs))))))
        if case .registered = store.state.push.status {} else {
            Issue.record("\(name)'s app did not take the hub's registration: \(store.state.push.status)")
        }
        world.bindForPush(self)
        await world.settle()
    }

    /// What APNs and the app do with every push the hub sent for this phone: the notification
    /// extension handles each, and, with `wakeApp`, the app, woken (`.pushWake`), takes in what it
    /// stashed. Returns how many packets were pushed.
    @discardableResult
    func receiveWaitingPushes(wakeApp: Bool = true) async -> Int {
        let waiting = world.pushesWaiting(for: self).count
        guard waiting > 0 else { return 0 }
        await deliverWaitingPushes()
        if wakeApp, running != nil { await pushWake() }
        return waiting
    }

    /// The push woke the app in the background (`.pushWake`, as `AppDelegate` sends it for a
    /// content-available push): it redials what is down and drains the push inbox.
    func pushWake() async {
        await store.send(.pushWake)
        await world.settle()
    }

    /// The wake's hold ran out (`.pushWakeEnded`, as `AppRuntime.pushWake` sends it on iOS once
    /// its 20 s are up and no other wake is holding).
    func endWakeHold() async {
        await store.send(.pushWakeEnded)
        await world.settle()
    }

    /// Entries in the push inbox (written by the extension, removed by the app once Transport took
    /// or refused the packet). 0 when the inbox folder does not exist yet.
    var inboxCount: Int { (try? pushStorage.inbox.count()) ?? 0 }

    /// Links the app holds to the world's propagation node, whatever their state short of closed.
    var openPropagationLinks: Int {
        store.state.node.client.endpoint.links.filter {
            $0.destinationHash == world.propagationNodeAddress && $0.status != .closed
        }.count
    }

    /// Dials of this phone the hub refused (`Hub.refuse`).
    var refusedDials: Int { port.uplink?.refusedDials.value ?? 0 }

    /// The app's connection to the hub is closed (the app closed it, it dropped, or a dial was
    /// refused) and not yet dialed again.
    var hubSocketIsClosed: Bool { port.uplink?.down.value ?? true }

    /// When the app's connection to the hub last came up (its launch, or a redial the hub took),
    /// as time since the world began; nil before the first time.
    var lastHubConnect: Duration? { port.uplink?.connectedAt.value.map { world.sinceStart($0) } }

    // MARK: The hub's "propagated" push

    /// What kind of device the app runs on, as far as a "propagated" push is concerned.
    enum Platform: String, Sendable, CustomTestStringConvertible {
        case iOS
        /// The Mac app, running but not frontmost (in the menu bar, or behind another window).
        case mac
        var testDescription: String { rawValue }
    }

    /// Set by `AppWorld.phone`.
    fileprivate(set) var platform: Platform = .iOS
    /// Whether the phone is registered with the hub for pushes, both kinds. Set by `AppWorld.phone`.
    fileprivate(set) var pushRegistered = true
    /// "Propagated" pushes the hub has sent this phone, whether or not its app was running.
    private(set) var propagatedPushesReceived = 0
    /// For each "propagated" push the running app got, in order: whether a sync was under way (as
    /// the app last heard from the library) at the moment the push reached it.
    private(set) var syncUnderWayAtPropagatedPush: [Bool] = []

    /// A "propagated" push reaches the phone (see the top of this file for what each case mirrors).
    fileprivate func receivePropagatedPush() async {
        propagatedPushesReceived += 1
        guard let store = running else { return }
        syncUnderWayAtPropagatedPush.append(store.state.propagationSyncInProgress)
        if platform == .iOS, store.state.isForeground {
            await store.send(.push(.drainInbox))
            await store.send(.propagatedPush)
        }
        await store.send(.pushWake)
    }

    /// The text the person shares from Settings → Diagnostics, taken now.
    var diagnosticsText: String { DiagnosticsSnapshot(from: store.state, at: world.now).text }

    /// The rows of the DIALS section of `diagnosticsText`, oldest first.
    var exportedDialLines: [String] {
        let lines = diagnosticsText.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: { $0.hasPrefix("DIALS") }) else { return [] }
        return Array(lines[(header + 1)...].prefix { $0.hasPrefix("  ") })
    }

    // MARK: The notification extension

    /// A push carrying `packets` (at most 8, as the hub batches) reaches the phone, and the
    /// Notification Service Extension runs the real `PushServiceHandler` on it.
    ///
    /// The handler is built as `PushServiceHandler.live` builds it, from what a SEPARATE process
    /// could read, at the moment the push arrives: the inbox, the shared settings the app saved
    /// (hub host and port, Keychain access group), the blocklist and the sender directory, all
    /// from the phone's `PushStorage`; the own ratchet ring read-only from the phone's Keychain
    /// through `OwnRatchetRing.reader` with the saved access group. Nothing is read from the app's
    /// store, which may not even be running.
    ///
    /// Modelled differently:
    ///  - the identity is the phone's identity, not loaded from the Keychain
    ///    (`KeychainIdentityLoader`; the app's identity is not in the in-memory Keychain);
    ///  - proofs go into the hub's existing connection for this phone, as if read there: the push
    ///    hub accepts proofs on a fresh connection and treats them as arriving on the dormant
    ///    interface (server-contract §2 "Proof return"), which this stands in for. They are lost
    ///    when the hub is down or the phone is out of range;
    ///  - left out of `NotificationService`: the banner (`PushBanner.content`, the sender's name and
    ///    picture), the extension's badge count in the app-group defaults, and the 30 s
    ///    `serviceExtensionTimeWillExpire` path. The handler's own 20 s deadline is real time.
    ///
    /// `proofsLost`: the extension's connection to the hub fails (a fault), so none of its proofs
    /// arrive; the packets are still stashed.
    @discardableResult
    func deliverPush(_ packets: [Data], proofsLost: Bool = false) async -> PushOutcome {
        #expect(!packets.isEmpty && packets.count <= PushPayload.maxPackets,
                "a push carries 1 to \(PushPayload.maxPackets) packets, not \(packets.count)")
        world.pushed(packets, to: self)
        let storage = pushStorage
        let settings = storage.settings.load()
        let identity = identity
        let downlink = world.hubDownlink(for: self)
        let carried = world.hubIsOnline && port.plugged && !proofsLost
        let dialed = LockIsolated<[String]>([])
        let handler = PushServiceHandler(
            inbox: storage.inbox,
            settings: settings,
            blockedSenders: storage.blockedSenders.load(),
            senders: storage.senderDirectory.load(),
            sendersStore: storage.senderDirectory,
            loadIdentity: { identity },
            loadRatchets: OwnRatchetRing.reader(accessGroup: settings.keychainAccessGroup, ops: keychain.ops),
            sendFrames: { host, port, frames in
                dialed.withValue { $0.append("\(host):\(port)") }
                guard carried, let downlink else { return }
                for frame in frames { downlink.input.yield(.data(frame)) }
            })
        let userInfo: [AnyHashable: Any] = [
            "rns": ["v": PushPayload.version, "packets": packets.map { $0.base64EncodedString() }] as [String: Any],
        ]
        let outcome = await handler.outcome(userInfo: userInfo)
        for target in dialed.value {
            #expect(target == "\(Phone.hubEntry.host):\(Phone.hubEntry.port)",
                    "\(name)'s extension sent its proofs to \(target), not to the hub the app is set up with")
        }
        await world.settle()
        return outcome
    }

    /// Every packet the hub has pushed for this phone and no push has carried yet, delivered as
    /// the hub batches them: pushes of at most 8 packets, oldest first.
    @discardableResult
    func deliverWaitingPushes() async -> [PushOutcome] {
        var outcomes: [PushOutcome] = []
        while true {
            let waiting = world.pushesWaiting(for: self)
            guard !waiting.isEmpty else { return outcomes }
            outcomes.append(await deliverPush(Array(waiting.prefix(PushPayload.maxPackets))))
        }
    }

    // MARK: Ratchets

    /// The person taps Announce `times` times, each after `Transport.ratchetInterval` and a minute
    /// more has passed, so each announce moves the app on to a new ratchet (Transport rotates only
    /// when an announce is built and the interval has passed). The app saves each new ring.
    func announceAfterRatchetInterval(times: Int) async {
        for _ in 0..<times {
            let before = savedRatchetRing.first
            await world.advance(seconds: Int(Transport.ratchetInterval) + 60, step: 600)
            await store.send(.announceTapped)
            let rotated = await world.run(until: { self.savedRatchetRing.first != before })
            #expect(rotated, "\(name)'s announce did not move the app to a new ratchet")
        }
    }

    /// The phone is restored from a backup that did not carry the app's ratchet Keychain item:
    /// same identity, no saved ring. The app must not be running; its next launch starts a new ring.
    func loseRatchetRing() {
        precondition(running == nil, "quit \(name)'s app first")
        keychain.set(nil, at: OwnRatchetStore.location(destinationHash: address))
    }

    /// The person picks a photo or file for the open chat (what the attachment picker sends) and
    /// waits for it to be ready to send.
    func attach(_ data: Data, kind: String, name: String = "") async {
        guard let peer = store.state.openPeerHex else {
            Issue.record("\(name) has no chat open to attach to")
            return
        }
        await store.send(.attachmentPicked(PickedItem(kind: kind, name: name, data: data, peerHex: peer)))
        let ready = await world.advance(upTo: 10) { self.store.state.pendingAttachment != nil }
        #expect(ready, "\(self.name)'s attachment never became ready to send")
    }

    /// The ratchet public key this phone's app holds for `other`'s delivery destination, from
    /// `other`'s last announce it heard; nil when none.
    func knownRatchet(of other: Phone) -> Data? {
        store.state.node.client.endpoint.knownDestinations[other.address]?.ratchet
    }

    /// Removes what the phone left on disk: the attachment and avatar folders, the push storage's
    /// inbox and sender directory and its settings suite. The `UserDefaults.inMemory` suite of
    /// `appStorage` cannot be removed: swift-sharing does not expose its name.
    fileprivate func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: pushStorage.inboxDirectory.deletingLastPathComponent())
        if let suite = pushStorage.settingsSuiteName {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
    }

    /// What tapping the conversation does. With no conversation yet, the person picks the other
    /// phone from the Announces sheet ("new chat with a heard peer"), which lists it only once its
    /// announce was heard. Either way the chat appears on screen, and the person waits (up to 30 s)
    /// for its Send button, which must enable unless `requireSend` is false (the peer is out of reach
    /// on purpose).
    func openChat(with other: Phone, requireSend: Bool = true) async {
        let hex = other.address.hexString
        if store.state.conversations.contains(where: { $0.peerHex == hex }) {
            await store.send(.openConversation(hex))
        } else {
            let listed = await announcesShow(hex, within: 60)
            #expect(listed, "\(other.name) never appeared in \(name)'s Announces")
            await store.send(.startConversation(hex))
        }
        await store.send(.chatAppeared)
        let sendable = await world.advance(upTo: 30) { self.store.state.reachablePeers.contains(hex) }
        #expect(sendable || !requireSend, "\(name)'s chat with \(other.name) opened, but Send stayed disabled for 30 s")
    }

    /// Types `text` into the open chat's composer and taps Send. Returns the hash (hex) of the row
    /// the send stored. Unless `sendEnabled` is false, the chat must be `other`'s and its Send button
    /// enabled (the view's `canSend`: the peer routes now), so no scenario sends what a person could
    /// not. `thenBackground`: the person leaves the app the moment they tap Send (`.backgrounded`
    /// follows `.sendTapped` before anything else runs).
    @discardableResult
    func send(_ text: String, to other: Phone, sendEnabled: Bool = true, thenBackground: Bool = false) async throws -> String {
        let hex = other.address.hexString
        #expect(store.state.openPeerHex == hex, "\(name) is not in the chat with \(other.name)")
        if sendEnabled {
            #expect(store.state.reachablePeers.contains(hex), "\(name)'s Send button is disabled for \(other.name)")
        }
        let earlier = Set(try await rows(with: other).map(\.id))
        await store.send(.binding(.set(\.draft, text)))
        await store.send(.sendTapped)
        if thenBackground { await store.send(.backgrounded) }
        var stored: Message?
        try await world.run(until: {
            stored = try await self.rows(with: other).last { $0.isOutgoing && $0.body == text && !earlier.contains($0.id) }
            return stored != nil
        })
        guard let stored else {
            Issue.record("\(name)'s app stored no row for \"\(text)\"")
            return ""
        }
        return stored.messageHash
    }

    // MARK: What the person sees

    /// The messages of the conversation with `other`, as the chat lists them: oldest first.
    func rows(with other: Phone) async throws -> [Message] {
        let hex = other.address.hexString
        return try await database.read { db in
            try Message.where { $0.peerHex.eq(hex) }.order(by: \.timestamp).fetchAll(db)
        }
    }

    /// The messages of the conversation with an outside correspondent, oldest first.
    func rows(with other: Correspondent) async throws -> [Message] {
        let hex = other.address.hexString
        return try await database.read { db in
            try Message.where { $0.peerHex.eq(hex) }.order(by: \.timestamp).fetchAll(db)
        }
    }

    /// The attachments of these message rows, as the chat shows them under each bubble: each
    /// one's file path relative to the attachment store ("" when its bytes were never written).
    func attachmentPaths(of rows: [Message]) async throws -> [String] {
        let ids = rows.map(\.id)
        return try await database.read { db in
            try Attachment.where { $0.messageId.in(ids) }.fetchAll(db).map(\.path)
        }
    }

    /// The status (`MessageStatus`) of the row with this message hash, nil when there is none.
    func status(of messageHash: String) async throws -> String? {
        try await database.read { db in
            try Message.where { $0.messageHash.eq(messageHash) }.fetchOne(db)?.status
        }
    }

    /// Every message row on this phone whose body is `text`, in any conversation or group.
    func rows(withBody text: String) async throws -> [Message] {
        try await database.read { db in
            try Message.where { $0.body.eq(text) }.order(by: \.timestamp).fetchAll(db)
        }
    }

    // MARK: Leaving a chat, Retry

    /// The person goes back from the chat to the chat list: the chat leaves the screen and the
    /// conversation closes, as `ChatView`'s disappearance and the list's navigation binding send.
    func leaveChat() async {
        await store.send(.chatDisappeared)
        await store.send(.closeConversation)
        await world.settle()
    }

    /// The person taps Retry under the failed row with this hash in the open chat (what
    /// `ChatView`'s retry button sends). The row must be on screen: waits for the thread to show it.
    func tapRetry(on messageHash: String) async {
        await world.run(until: { self.store.state.threadMessages.contains { $0.messageHash == messageHash } })
        guard let row = store.state.threadMessages.first(where: { $0.messageHash == messageHash }) else {
            Issue.record("\(name)'s open chat does not show the row \(messageHash.prefix(8))")
            return
        }
        await store.send(.retryTapped(row.id))
        await world.settle()
    }

    // MARK: Groups

    /// "New group": a name, and members picked from the Announces section (each must be on the
    /// page the picker shows, `announcePage` without me) or typed in by address. Taps Create, which
    /// opens the new group's chat. Returns the group's id (hex).
    @discardableResult
    func createGroup(named groupName: String, fromAnnounces heard: [Phone], byAddress typed: [Phone] = []) async -> String {
        for member in heard {
            let offered = await announcesShow(member.address.hexString, within: 10,
                                              excluding: [address.hexString])
            #expect(offered, "\(member.name) is not in \(name)'s Announces, so the picker cannot offer them")
        }
        let members = (heard + typed).map(\.address.hexString)
        await store.send(.createGroup(name: groupName, members: members))
        guard store.state.openConversationKind == .group, let groupHex = store.state.openPeerHex else {
            Issue.record("\(name)'s app did not open a new group")
            return ""
        }
        await store.send(.chatAppeared)
        let written = await world.run(until: { (try? await self.group(groupHex)) != nil })
        #expect(written, "\(name)'s app stored no group \(groupName)")
        return groupHex
    }

    /// Writes `text` into the open group chat and taps Send. Returns the post's row.
    @discardableResult
    func post(_ text: String) async throws -> Message? {
        guard store.state.openConversationKind == .group, let groupHex = store.state.openPeerHex else {
            Issue.record("\(name) is not in a group chat")
            return nil
        }
        await store.send(.binding(.set(\.draft, text)))
        await store.send(.sendTapped)
        var stored: Message?
        try await world.run(until: {
            stored = try await self.groupRows(groupHex).last { $0.isOutgoing && $0.body == text }
            return stored != nil
        })
        #expect(stored != nil, "\(name)'s app stored no post \"\(text)\"")
        return stored
    }

    /// The person opens the Announces sheet (or the member picker) and waits up to `seconds` for
    /// `hex` to be on the page it shows (`announcePage`, read from the database and refreshed every
    /// 2 s), less `excluding` (the picker leaves out me and existing members); then closes it.
    func announcesShow(_ hex: String, within seconds: Int, excluding: Set<String> = []) async -> Bool {
        await store.send(.announcesOpened)
        let shown = await world.advance(upTo: seconds) {
            self.store.state.announcePage?.excluding(excluding).rows.contains { $0.hex == hex } == true
        }
        await store.send(.announcesClosed)
        await world.settle()
        return shown
    }

    /// Whether this phone's database holds `other`'s delivery announce (its learned-peer row), as
    /// its store writes a stranger's announce in normal mode.
    func storedAnnounce(of other: Phone) async -> Bool {
        await storedAnnounce(of: other.address)
    }

    /// The same by delivery address.
    func storedAnnounce(of address: Data) async -> Bool {
        (try? await savedDestinations(database).peers.contains(address.hexString)) ?? false
    }

    /// Whether this phone knows a path to `address`: in state (a peer of interest), or, for a
    /// stranger in normal mode (stage 3), in the stored path rows its store writes.
    func knowsPath(to address: Data) async -> Bool {
        if store.state.node.client.endpoint.learned[address] != nil { return true }
        return (try? await savedDestinations(database).learned.contains(address.hexString)) ?? false
    }

    /// Whether this phone's Announces hold `address`'s delivery announce: in state, or stored.
    func heardAnnounce(of address: Data) async -> Bool {
        if store.state.node.client.learnedPeers[address] != nil { return true }
        return await storedAnnounce(of: address)
    }

    /// The group as this phone stores it, nil when it has never heard of it.
    func group(_ groupHex: String) async throws -> ChatGroup? {
        try await database.read { db in try ChatGroup.fetch(groupHex, db) }
    }

    /// The rows of a group's chat (posts and event lines), oldest first.
    func groupRows(_ groupHex: String) async throws -> [Message] {
        try await database.read { db in
            try Message.where { $0.groupHex.eq(groupHex) }.order(by: \.timestamp).fetchAll(db)
        }
    }

    /// The per-member copies of one outgoing group row, as the post's Info sheet lists them.
    func groupDeliveries(of messageId: Message.ID) async throws -> [GroupDelivery] {
        try await database.read { db in
            try GroupDelivery.where { $0.messageId.eq(messageId) }.order(by: \.memberHex).fetchAll(db)
        }
    }

    // MARK: What survives a relaunch

    /// Whether this phone's database holds `other`'s identity, in the learned- or the
    /// known-destination table: what the next launch rehydrates and checks signatures against.
    func savedIdentity(of other: Phone) async throws -> Bool {
        let hex = other.address.hexString
        return try await database.read { db in
            try LearnedDestinationRow.where { $0.destinationHashHex.eq(hex) }.fetchCount(db) > 0
                || KnownDestinationRow.where { $0.destinationHashHex.eq(hex) }.fetchCount(db) > 0
        }
    }

    /// The transient ids of everything this phone's app has fetched from a propagation node, as it
    /// saved them (one per message it downloaded, whether shown or dropped as a duplicate).
    func downloadedTransientIds() async throws -> [String] {
        try await database.read { db in
            try DownloadedTransientIdRow.all.fetchAll(db).map(\.transientIdHex)
        }
    }
}

// A failed expectation that names a hub or a phone prints its name, not every store it holds.
extension Hub: CustomTestStringConvertible, CustomReflectable {
    nonisolated var testDescription: String { "the hub" }
    nonisolated var customMirror: Mirror { Mirror(self, children: []) }
}

extension Phone: CustomTestStringConvertible, CustomReflectable {
    nonisolated var testDescription: String { "\(name)'s phone" }
    nonisolated var customMirror: Mirror { Mirror(self, children: []) }
}

// MARK: - Message sizes

/// Text messages whose LXMF message, packed as the app packs it (no title, no fields: the sender
/// has no display name and no photo), is an exact number of bytes. The sizes sit on ReTiCA's
/// boundaries: 399 is the largest a single opportunistic packet carries, 400…431 go as one packet
/// over a link, 432 and up as a resource over a link.
enum TextSize: Int, CaseIterable, CustomTestStringConvertible, Sendable {
    case short = 128
    case largestSinglePacket = 399
    case smallestOverLink = 400
    case largestLinkPacket = 431
    case smallestResource = 432
    case long = 2000

    /// The packed size of the message, in bytes.
    var packedSize: Int { rawValue }

    var testDescription: String { "\(self) (\(rawValue) bytes)" }

    /// A text from `sender` to `recipient` of this size. `tag` starts the text, so messages of one
    /// size can be told apart.
    @MainActor
    func text(from sender: Phone, to recipient: Phone, tag: String = "") -> String {
        TextSize.text(packingTo: packedSize, from: sender, to: recipient, tag: tag)
    }

    /// A text, starting with `tag`, whose message packed as the app packs it is `size` bytes. The
    /// size does not depend on the time or on which two phones: the hashes, signature and
    /// timestamp have fixed lengths.
    @MainActor
    static func text(packingTo size: Int, from sender: Phone, to recipient: Phone, tag: String = "") -> String {
        func packed(_ text: String) -> Int {
            LXMessage.create(source: sender.identity, destinationHash: recipient.address,
                             timestamp: AppWorld.base.timeIntervalSince1970, title: Data(),
                             content: Data(text.utf8)).packed.count
        }
        var text = tag
        while packed(text) < size { text += "x" }
        precondition(packed(text) == size, "no text starting \"\(tag)\" packs to \(size) bytes")
        return text
    }
}

/// What the composer holds for one send: a caption and, for the larger sizes, a file the person
/// picked (`PickedItem` of kind file, which `AttachmentPreparation.prepare` passes through
/// unchanged, PendingAttachment.swift:127-130). Sized so that the message, packed as the app packs it
/// at Send (`AppFeature.outgoingFields`: the one file field, no reply, timer, photo or name;
/// AppFeature.swift:4452-4467, `outgoing` :4472-4484), is exactly `packed` bytes; the stored row's
/// `wireSize` says the same, which every size cell checks.
struct ComposedMessage: Sendable {
    /// What the file's bytes are made of.
    enum Payload: String, Sendable, CustomTestStringConvertible {
        /// Text only, no file ('x' filler after the tag): bz2 shrinks it.
        case text
        /// A file of 'x' bytes: bz2 shrinks it to almost nothing.
        case compressible
        /// A file of xorshift bytes, which bz2 cannot shrink (its output is larger than its input).
        case incompressible
        /// A file bz2 shrinks only in part: random bytes, then 'x' (`mixed(random:...)`).
        case mixed
        var testDescription: String { rawValue }
    }

    static let fileName = "f.bin"
    let caption: String
    /// nil for a text-only message.
    let file: Data?
    let packed: Int

    /// `count` bytes bz2 cannot shrink (the xorshift stream of AppSizeScenarioTests).
    static func incompressible(_ count: Int) -> Data {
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

    static func bytes(_ count: Int, _ payload: Payload) -> Data {
        payload == .incompressible ? incompressible(count) : Data(repeating: UInt8(ascii: "x"), count: count)
    }

    /// The message the app builds at Send for this caption and file, from `source` to `destination`.
    static func message(caption: String, file: Data?, source: Identity, destination: Data) -> LXMessage {
        let fields = AppFeature.outgoingFields(
            attachment: file.map { (kind: AttachmentKind.file, name: fileName, data: $0) },
            replyTo: nil, replyQuote: nil, expirySeconds: nil, photo: ProfilePhotoOutbox.Plan())
        return LXMessage.create(source: source, destinationHash: destination,
                                timestamp: AppWorld.base.timeIntervalSince1970, title: Data(),
                                content: Data(caption.utf8), fields: fields)
    }

    /// A message of exactly `size` bytes packed: a text (`TextSize.text`'s rule, 'x' after `tag`)
    /// for `.text`, else a caption `tag` (plus 'x' where a msgpack length step would skip `size`)
    /// and a file of `payload` bytes.
    @MainActor
    static func make(packing size: Int, _ payload: Payload, source: Identity, destination: Data,
                     tag: String) -> ComposedMessage {
        if payload == .text {
            func packed(_ text: String) -> Int {
                message(caption: text, file: nil, source: source, destination: destination).packed.count
            }
            var text = tag
            while packed(text) < size { text += "x" }
            precondition(packed(text) == size, "no text starting \"\(tag)\" packs to \(size) bytes")
            return ComposedMessage(caption: text, file: nil, packed: size)
        }
        // A file's length is a msgpack bin: bin8 up to 255 B, bin16 up to 65,535 B, bin32 above.
        // Within one class the packed size grows one for one with the file, so one probe in the
        // class gives the length, and one full pack checks it.
        var caption = tag
        for _ in 0..<8 {
            for (probe, lengths) in [(0, 0...255), (256, 256...65_535), (65_536, 65_536...Int.max)] {
                let base = message(caption: caption, file: Data(count: probe), source: source,
                                   destination: destination).packed.count - probe
                let count = size - base
                guard lengths.contains(count) else { continue }
                let file = bytes(count, payload)
                if message(caption: caption, file: file, source: source, destination: destination).packed.count == size {
                    return ComposedMessage(caption: caption, file: file, packed: size)
                }
            }
            caption += "x"
        }
        preconditionFailure("no file after the caption \"\(tag)\" packs to \(size) bytes")
    }

    @MainActor
    static func make(packing size: Int, _ payload: Payload, from sender: Phone, to recipient: Phone,
                     tag: String) -> ComposedMessage {
        make(packing: size, payload, source: sender.identity, destination: recipient.address, tag: tag)
    }

    /// A file bz2 shrinks only in part: `random` xorshift bytes, then 'x' up to `fileSize`, with the
    /// caption `caption`. Its compressed size follows `random` almost one for one, so the compressed
    /// Resource's part count is set by `random` (the size-boundary suite's compressed hashmap edge).
    static func mixed(random: Int, fileSize: Int, caption: String, source: Identity, destination: Data) -> ComposedMessage {
        let file = incompressible(random) + Data(repeating: UInt8(ascii: "x"), count: fileSize - random)
        let packed = message(caption: caption, file: file, source: source, destination: destination).packed.count
        return ComposedMessage(caption: caption, file: file, packed: packed)
    }
}
