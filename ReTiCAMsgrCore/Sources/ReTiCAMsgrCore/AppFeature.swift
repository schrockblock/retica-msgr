import Foundation
import OSLog
import ComposableArchitecture
import Sharing
import SQLiteData
import GRDB
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
import ReTiCAPushCore

/// A registration the push feature asked for before the hub socket was up (spec amendment,
/// final-review I1). Buffered from the registration `Reduce`'s `sendRegistration` case and
/// resumed from `interfaceConnected`, after `registerDelivery`, so the announce precedes it.
public struct PendingPushRegistration: Equatable, Sendable {
    public var hub: Data
    public var path: String
    public var data: Data

    public init(hub: Data, path: String, data: Data) {
        self.hub = hub
        self.path = path
        self.data = data
    }
}

/// The hub a node edit moved the push role off, whose `/unregister` is in flight over the socket
/// of `interfaceID` (backlog 2026-10-11 item 1). While set, every slot sync keeps that slot and
/// push is not re-pointed; `.pushRegistrationSettled` clears it and applies both.
public struct PendingUnregister: Equatable, Sendable {
    public var hub: Data
    public var interfaceID: InterfaceID

    public init(hub: Data, interfaceID: InterfaceID) {
        self.hub = hub
        self.interfaceID = interfaceID
    }
}

@Reducer
public struct AppFeature {
    public enum Connection: Equatable { case disconnected, connecting, connected }

    /// A terminal Bluetooth-adapter problem worth surfacing to the user (A5). Mapped from the BLE
    /// interface's `adapterUnavailable` delegate, which only fires for causes retrying cannot fix.
    /// `poweredOff`/transient causes never reach here — those stay on the library's internal retry.
    public enum BluetoothAlert: Equatable {
        /// Permission denied. The UI offers an "Open Settings" prompt (the toggle lives there).
        case permissionDenied
        /// No Bluetooth LE radio (e.g. a Mac without the hardware). Informational — nothing to grant.
        case unsupported
    }

    /// Outcome of an announce-row tap: the peer's public key, looked up locally.
    public enum PublicKeyRequestStatus: Equatable {
        /// The key from the peer's signed announce (`Transport.learned`).
        case received(publicKeyHex: String)
        /// No key is known for the peer (no announce heard, or its entry expired).
        case failed(reason: String)
    }

    /// The message a reply is being composed to. Set from the long-press menu, shown above the text
    /// field, and cleared by send, cancel or leaving the conversation. `body` is the untrimmed
    /// original: `ReplyWire.trimQuote` runs at display and at send.
    public struct ReplyTarget: Equatable, Sendable {
        public var messageHash: String
        public var body: String
        public var isOutgoing: Bool

        public init(messageHash: String, body: String, isOutgoing: Bool) {
            self.messageHash = messageHash
            self.body = body
            self.isOutgoing = isOutgoing
        }
    }

    /// How long before iOS's background time runs out the app holds and closes on its own, so the
    /// close lands while the process still runs (amendment A4). iOS's own expiry is the backstop.
    public static let backgroundTimeMargin: TimeInterval = 5
    /// The early deadline when the time left is huge or infinite (as it reads in the foreground).
    public static let backgroundDeadlineCap: TimeInterval = 25
    /// How often the app re-announces its delivery destination unprompted, always as a full
    /// announce on every interface. The other announces are at launch and on `interfaceConnected`
    /// (both governed by the library: at most one full announce per hub per
    /// `LXMFNode.fullAnnounceMinInterval`, quiet ones in between where ruling R9 allows them), and
    /// the Announce tap and a name change (full, at once). An announce a hub lost (rnsd discards
    /// every packet until its transport identity has loaded, which can be a minute after it
    /// accepts the socket) used to stay lost until the next launch: the hub had no path to the app
    /// and every message for it fell back to propagation. Long-running instances, the Mac app
    /// above all, never relaunch. Ten hours keeps well inside the week a path lives and costs
    /// nothing on the network.
    public static let reannounceInterval: Duration = .seconds(10 * 60 * 60)
    /// How often the app syncs from its propagation node while connected (`periodicSyncDue`).
    /// Without it, mail stored on the node for a device that stays online arrived only at its next
    /// connect: the Mac app and an iPhone not registered for pushes stay connected for hours.
    ///
    /// Five minutes. ReTiCA closes the link to the node as soon as a sync completes and nothing
    /// else needs it, so a sync is a short exchange of its own: an empty one costs 7 packets,
    /// about 0.8 kB (link request, proof, RTT, identify, list request, answer, close), and leaves
    /// nothing open between ticks. Registered devices get a push for every stored message, so the
    /// timer is the fallback for the Mac app and devices not registered for pushes; five minutes
    /// bounds how long their stored mail waits. Reference clients sync far less often (NomadNet
    /// every 6 h, Sideband every 12 h when its periodic sync is turned on); they do not count on
    /// it for prompt delivery.
    public static let propagationSyncInterval: Duration = .seconds(5 * 60)
    /// A connect of anything but a TCP client syncs only if no sync completed this long ago or
    /// less (`interfaceConnectSyncs`): a BLE or Auto peer, a radio or an accepted connection can come
    /// and go often, and each sync is a full link handshake to the node.
    static let connectSyncWindow: TimeInterval = 60

    /// An interface that is not a slow radio: a TCP client, an accepted TCP connection or an
    /// AutoInterface peer. The periodic sync runs only while one of these is up: on a LoRa radio
    /// or a BLE peer alone, a sync every `propagationSyncInterval` would keep the radio busy.
    static func carriesPeriodicSync(_ id: InterfaceID) -> Bool {
        id.rawValue.hasPrefix("tcp:") || id.rawValue.hasPrefix("tcpserver:") || id.rawValue.hasPrefix("auto:")
    }

    /// The early deadline for `remaining` seconds of background time: the margin before it, at
    /// least zero, at most the cap.
    static func backgroundDeadline(remaining: TimeInterval) -> TimeInterval {
        guard remaining.isFinite else { return backgroundDeadlineCap }
        return min(max(0, remaining - backgroundTimeMargin), backgroundDeadlineCap)
    }

    /// What the open thread is (spec 2026-10-09 §3): `openPeerHex` holds a peer's address or a
    /// group's id accordingly.
    public enum ConversationKind: Equatable, Sendable { case peer, group }

    @ObservableState
    public struct State: Equatable {
        public var node: LXMFServiceNode.State
        public var identity: Identity
        public var myAddressHex: String
        /// Opt-in push wake-ups (spec 2026-10-01 §3). The feature owns the toggle, the APNs token and
        /// registration; this reducer turns its `delegate(.inject)` into `transport.received`.
        public var push: PushFeature.State
        /// One registration attempt over the hub's link (spec amendment A2): the pure state machine
        /// the registration reducer below feeds with endpoint events.
        public var pushRegistrationFlow = RegistrationLinkFlow()
        /// A registration the push feature asked for before the hub socket was up. Started from
        /// `interfaceConnected`, after `registerDelivery`, so the announce precedes it.
        public var pendingPushRegistration: PendingPushRegistration? = nil
        /// A node edit moved the push role off a hub that is still reachable: its slot is kept and
        /// the push re-point waits until that hub's `/unregister` settles (backlog item 1).
        public var pendingUnregister: PendingUnregister? = nil
        /// Set by `.backgrounded`, consumed by the next `.foregrounded`: a listener that was alive
        /// across a suspension may have been cancelled by the system without the actor hearing it,
        /// so that foreground restarts the listener regardless of its reported status.
        public var suspendedSinceForeground = false
        /// The TCP nodes the app dials (spec 2026-10-10 §2), persisted as JSON. Empty only before
        /// the first launch's migration; afterwards it always holds the built-in entry.
        @Shared(.fileStorage(AppFeature.nodesFileURL)) public var nodes: [NodeEntry] = []
        /// Use the default node's propagation node while one is known (`\.defaultPropagationHex`);
        /// the stored `propagationNodeHex` is ignored meanwhile.
        @Shared(.appStorage("usePropagationDefault")) public var usePropagationDefault: Bool = true
        /// The pre-nodes dial target. Read ONLY by the one-time migration (amendment A6); the
        /// keys are never written again.
        @Shared(.appStorage("host")) var legacyHost: String = NodeMigration.legacyDefaultHost
        @Shared(.appStorage("port")) var legacyPort: Int = NodeMigration.legacyDefaultPort
        public var connection: Connection = .disconnected
        /// The set of currently-connected Transport interfaces (TCP client, each accepted server
        /// connection, each BLE peer). `connection` is derived from this: the app is `.connected`
        /// while ANY interface is up. Session-only — rebuilt from live `interfaceConnected` /
        /// `interfaceDisconnected` events, never persisted. Before this, the app collapsed every
        /// interface into one bool, so a single BLE peer dropping marked the whole app offline while
        /// TCP stayed healthy (punch-list A4).
        public var connectedInterfaces: Set<InterfaceID> = []
        /// Every TCP dial with its reason and outcome, oldest first, the last
        /// `DialRecord.historyLimit`. Persisted so it survives the relaunch that clears a stuck
        /// state, and exported by the diagnostics (field report 2026-11-18, "The diagnostic file").
        @Shared(.fileStorage(AppFeature.dialHistoryFileURL)) public var dialHistory: [DialRecord] = []
        /// The dial of each TCP slot that has no outcome yet. Session-only: a dial of an earlier
        /// process is closed at launch (`DialRecord.endedWithTheApp`).
        var dialsInFlight: [InterfaceID: DialInFlight] = [:]
        /// The serial of the dial that just came up on each TCP slot, until the slot's next dial
        /// or drop: `TCPEvent.path` follows `.connected` and says where that connection runs.
        var lastOnlineDial: [InterfaceID: Int] = [:]
        /// Per TCP node: the dials since it was last online (the connection banner's facts).
        public var hubAttempts: [InterfaceID: HubAttempt] = [:]
        /// Per TCP node: when it came up, and whether over a connection kept off Wi-Fi.
        public var hubOnline: [InterfaceID: HubOnline] = [:]
        /// When `connectedInterfaces` last went from empty to non-empty; nil while it is empty.
        public var connectedSince: Date? = nil
        /// When a radio going down last re-announced us over TCP (`radioDownAnnounceInterval`).
        var lastRadioDownAnnounceAt: Date? = nil
        /// Set when the BLE adapter is terminally unavailable (permission denied / no radio); drives
        /// the Settings permission surface (A5). Session-only — cleared on each connect attempt so a
        /// resolved denial doesn't stick, and re-set if the adapter is still unavailable.
        public var bluetoothAlert: BluetoothAlert? = nil
        /// The open conversation's composer text. Loaded from `drafts` on open and written back to
        /// it on every edit, so leaving the chat or the app keeps it.
        public var draft = ""
        /// Unsent composer text by conversation key, persisted as JSON. A send removes its entry.
        @Shared(.fileStorage(AppFeature.draftsFileURL)) public var drafts: [String: ConversationDraft] = [:]
        /// The conversation list as shown: `conversations` with each draft applied.
        public var conversationRows: [Conversation] { Conversation.applyingDrafts(conversations, drafts) }
        /// Whether the conversations have been loaded at least once this launch (or that load
        /// failed). Until then the chat list shows a loading state, not the first-time welcome,
        /// which an empty `conversations` would otherwise mean. Session-only; never set back.
        public var conversationsReady = false
        /// The chat list's loading state: the launch's first conversation load has not landed.
        public var showsConversationsLoading: Bool { !conversationsReady }
        /// The first-time welcome: the conversations are loaded and there are none.
        public var showsChatsWelcome: Bool { conversationsReady && conversationRows.isEmpty }
        /// The message being replied to, or nil. Session-only.
        public var replyTarget: ReplyTarget? = nil
        /// The attachment waiting in the composer, its in-flight preparation, and the last error.
        /// Session-only; cleared by send, remove, or leaving the conversation.
        public var pendingAttachment: PendingAttachment? = nil
        public var attachmentPreparing = false
        public var attachmentError: String? = nil
        /// The size last asked for while a size choice's re-encode is in flight, nil when idle, so
        /// choosing the old size again before the re-encode lands is compared with what was asked for.
        public var attachmentSizeRequested: ImageEncoder.Preset? = nil
        /// The image size last chosen in the composer's size menu (spec 2026-11-22): every new
        /// photo, in any conversation, is first encoded at it. High until the user picks another.
        @Shared(.appStorage("imageSendSize")) public var imageSendSize: ImageEncoder.Preset = .high
        /// Emoji this user reacted with that are not among `QuickReactions.default`, most recent
        /// first, at most `QuickReactions.recentLimit`. The picker's Recently Used section.
        @Shared(.appStorage("recentReactions")) public var recentReactions: [String] = []
        /// Outgoing transfer progress by message hash hex, from `deliveryProgress`: monotonic, and
        /// cleared by every terminal delivery outcome. Session-only.
        public var outgoingProgress: [String: Double] = [:]
        /// Hashes of sends handed to the node and not yet settled: inserted on `sendMessage`,
        /// removed by every terminal delegate (an unknown hash is a no-op). Session-only.
        public var inFlightSends: Set<Data> = []
        /// Hex hashes of sends that reported `deliveryPreparing` (`.waitingForPeer` / `.stamping`)
        /// and have since neither reached `.handedOver` nor ended in a terminal outcome. In memory
        /// only: a relaunch starts empty, so a still-sending row reads "Sending…" until it reports again.
        public var preparingHashes: Set<String> = []
        /// Sends reserved by the reducer whose effect has not yet handed them to the node (a send
        /// builds and stores its message first). Ended by `.handOverEnded`, or by a failure action
        /// that sends nothing (`attachmentSendFailed`). Counts as in flight for `.backgrounded`.
        public var pendingHandOvers = 0
        /// When this run launched (`onLaunch`), nil before. A `sending` one-to-one row stamped
        /// before it was left by a previous run: ReTiCA held it in memory only, so nothing will
        /// ever settle it. Session-only.
        public var launchedAt: Date? = nil
        /// The network the device's default route goes over, from the path monitor. Session-only.
        public var network: NetworkType = .unknown
        /// Whether this launch's orphans were resent: done once, on the first `interfaceConnected`
        /// after `onLaunch`, or on the next one if that rebuild threw. Session-only.
        public var orphansResent = false
        /// Whether this run sent `.enableRatchets` for the delivery destination (`onLaunch`). Kept so
        /// a second `onLaunch` can't hand Transport the saved ring again over a newer one. Session-only.
        public var ownRatchetsEnabled = false
        /// Whether the TCP sockets were closed for the background (`closeHubSockets`). Cleared on
        /// foreground and on the next `interfaceConnected` (a push wake re-dials). Session-only.
        var hubSocketsClosed = false
        /// Pushed packets handed to Transport (`.receivedPushed`) whose inbox entry is still kept,
        /// by `Packet.packetHash`. The entry goes once Transport decrypts the packet or reports it
        /// undecryptable; one Transport never resolves (dedup, a foreign destination) stays, bounded
        /// by the inbox's capacity. Session-only.
        var pendingPushPackets: [Data: Data] = [:]
        /// The background time held while sends finish after `.backgrounded` (amendment A4), nil
        /// when none is held. Ended when the last send settles, the time runs out, or on foreground.
        public var backgroundTaskID: Int? = nil
        /// Whether ReTiCA's outbound retries are held: what the library was last told
        /// (`holdOutbound`). On while either reason below is; `applyOutboundHold` keeps it so.
        /// Session-only.
        public var outboundHeld = false
        /// Held for the background (amendment A3): the background time ran out, or a send was handed
        /// over after the sockets closed for it. Lifted on foreground and on the next
        /// `interfaceConnected`. Session-only.
        var heldForBackground = false
        /// Held because the last connected interface went down: nothing can carry an attempt, so
        /// none is spent (a send stays "sending"). Lifted only by an `interfaceConnected`, never by
        /// the foreground. Also set at launch, before any interface has come up. Session-only.
        var heldForNoInterface = false
        /// The propagation sync state as the library last reported it. Only the library sets it: a
        /// sync request, a connect or a foreground leaves it as it is until the next report. Not persisted.
        public var propagationSyncState: LXMFRouter.PropagationTransferState = .idle
        /// The message count the last completed sync reported, nil when none has.
        public var propagationSyncLastResult: Int? = nil
        /// Set by `.backgrounded`, cleared by `.foregrounded`: the iOS app is in the background,
        /// where its hub sockets are closed and a push wake covers what the periodic sync would.
        /// The Mac app never sends either, so it stays false there. An iOS launch straight into the
        /// background (a push, a Bluetooth restore) starts with it set (`AppRuntime.build`).
        /// Session-only.
        public var inBackground = false
        /// The periodic sync runs at all. Always on in the app; stored so a test can turn it off.
        var periodicSyncEnabled = true
        /// The periodic sync timer runs (`periodicSyncEffect`), under `periodicSyncGeneration`.
        var periodicSyncArmed = false
        /// Bumped at each start of the periodic sync timer; a tick from an older timer is stale.
        var periodicSyncGeneration = 0

        /// A sync is under way, as the library last reported it: between the request and
        /// `complete` or a failure.
        public var propagationSyncInProgress: Bool {
            let raw = propagationSyncState.rawValue
            return raw > LXMFRouter.PropagationTransferState.idle.rawValue
                && raw < LXMFRouter.PropagationTransferState.complete.rawValue
        }

        /// Whether the periodic sync should run: a propagation node is configured, an interface
        /// that is not a slow radio is up, and the iOS app is not in the background.
        var periodicSyncWanted: Bool {
            guard periodicSyncEnabled, !inBackground, let pn = Data(hexString: effectivePropagationNodeHex),
                  pn.count == 16
            else { return false }
            return fastInterfaceUp
        }

        /// An interface that is not a slow radio is up (`AppFeature.carriesPeriodicSync`).
        var fastInterfaceUp: Bool {
            connectedInterfaces.contains { AppFeature.carriesPeriodicSync($0) }
        }

        /// A foreground or a push wake asks the node now when:
        ///  - a fast interface is already up. Not "every TCP node is up": with several nodes, one
        ///    unreachable is the normal state (`redialDownNodes`), and its redial never connects,
        ///    so no `interfaceConnected` would sync; or
        ///  - no TCP node is down and something is connected: a BLE peer or a radio, with no TCP
        ///    node at all (or every one up). That user has nothing else that syncs on a wake; iOS
        ///    can keep such a link up across a background period.
        /// When a TCP node is down and nothing fast is up, the redial's connect syncs instead. Only
        /// the periodic TIMER is limited to fast interfaces (`periodicSyncWanted`).
        ///
        /// NOT held back while a sync is under way: a push means a message was stored after that
        /// sync may have asked for the list. ReTiCA starts the request or remembers it (one slot)
        /// and runs it once when the running sync ends, on the same link after `complete`; so a
        /// wake during a sync costs at most one more list request, and a second stored message no
        /// longer waits for the next tick.
        var syncsOnWake: Bool {
            if fastInterfaceUp { return true }
            let tcpNodeDown = node.client.endpoint.tcpClients.ids.contains { !connectedInterfaces.contains($0) }
            return !tcpNodeDown && !connectedInterfaces.isEmpty
        }

        /// When the last sync completed (`propagationTransferStateChanged(.complete, …)`), latched by
        /// the app: the library's own state goes back to idle once a later link to the node closes.
        /// Session-only.
        public var lastSyncCompletedAt: Date? = nil
        /// The last completed sync that brought mail: when, and how many messages. Session-only.
        public var lastMailSync: MailSync? = nil
        public struct MailSync: Equatable, Sendable {
            public var at: Date
            public var count: Int
            public init(at: Date, count: Int) {
                self.at = at
                self.count = count
            }
        }

        /// Whether `interfaceID` coming up syncs from the node (a node configured is checked by the
        /// caller). A TCP client always: that is the reconnect to the hub, after which stored mail
        /// matters most. Anything else (a radio, a BLE or Auto peer, an accepted connection) only
        /// when no sync completed in the last `connectSyncWindow`, so a peer that comes and goes
        /// does not cost a link handshake each time, while a radio-only user still syncs when the
        /// radio first comes up. A sync under way does not hold it back: ReTiCA remembers the
        /// request (or folds it into the running sync's list request), and if that sync fails it
        /// runs it again on a new link, which may be the one that just came up.
        func interfaceConnectSyncs(_ interfaceID: InterfaceID, now: Date) -> Bool {
            if interfaceID.rawValue.hasPrefix("tcp:") { return true }
            guard let last = lastSyncCompletedAt else { return true }
            return now.timeIntervalSince(last) >= AppFeature.connectSyncWindow
        }
        /// Retried one-to-one sends still in flight, by hash, with their conversation: when one is
        /// stored or delivered, that conversation's "Message not sent" notification is withdrawn.
        /// Session-only.
        public var retriedSends: [Data: String] = [:]

        /// How far the incoming downloads have got, for the "Receiving a message…" banner: the
        /// mean of ReTiCA's per-link fractions, clamped to 0...1, or nil when nothing is arriving.
        /// ReTiCA clears an entry when its resource lands, fails or its link closes, and leaves
        /// out what this device serves as a propagation node.
        public var incomingDownloadFraction: Double? {
            let fractions = node.client.inboundProgress.values
            guard !fractions.isEmpty else { return nil }
            let mean = fractions.reduce(0, +) / Double(fractions.count)
            return min(max(mean, 0), 1)
        }
        // Derived list of peers, reloaded after every write.
        public var conversations: [Conversation] = []
        // The peer whose thread is currently open (drives navigation), and its messages.
        public var openPeerHex: String? = nil
        public var threadMessages: [Message] = []
        /// Visible reaction rows for the open thread: reactor is me or the open peer only, so a
        /// third party who knows a message hash can't inject a badge into this conversation.
        /// Always assign through `setThreadReactionRows` so `threadReactions` stays in sync.
        public var threadReactionRows: [Reaction] = []
        /// Badge data keyed by message hash hex. Derived from `threadReactionRows`.
        public var threadReactions: [String: [ReactionSummary.Item]] = [:]
        /// The open thread's attachments by message id, loaded with the thread. Session-only.
        public var attachmentsByMessageId: [UUID: Attachment] = [:]
        /// Whether `openPeerHex` is a peer or a group. Set by the open actions, reset by close.
        public var openConversationKind: ConversationKind = .peer
        /// The open group's row, members (sorted by address, me included) and the delivery rows of
        /// its outgoing messages, loaded with the thread (`groupLoaded`). Session-only.
        public var openGroup: ChatGroup? = nil
        public var openGroupMembers: [GroupMember] = []
        public var deliveriesByMessageId: [UUID: [GroupDelivery]] = [:]
        /// The open conversation's disappearing-messages timer in seconds, nil when off. Loaded with
        /// the thread (`conversationExpiryLoaded`), set by `expirySelected`. Session-only.
        public var openConversationExpiry: Int? = nil
        /// Whether `openConversationExpiry` reflects the stored setting for the open thread
        /// (amendment A16). False from open until `conversationExpiryLoaded` lands, during which a
        /// send reads the setting from the database instead of trusting the nil in state.
        public var openConversationExpiryLoaded = false
        /// The deadline the expiry sleeper is waiting for, nil when none is armed (amendment A15).
        /// A purge completion only re-arms for an earlier deadline, so a stale completion from a
        /// purge that raced another cannot cancel or postpone a live sleeper. Session-only.
        public var armedExpiry: Date? = nil
        /// Whether the scene is active (amendment A5). A message arriving into the open thread is
        /// "viewed" only while this is true. Starts true: a launch is a foreground launch unless
        /// `.backgrounded` says otherwise, and a push-wake launch has no open thread anyway.
        public var isForeground = true
        /// Whether ChatView is on screen (amendment A11). Arrival and foreground stamping require
        /// this as well as `openPeerHex`. Set by opening or starting a conversation and
        /// `.chatAppeared`, cleared by `.closeConversation` and `.chatDisappeared`. Session-only.
        public var chatVisible = false
        // The Send gate: peers a path was heard to this session (from pathLearned, a load with a usable
        // path, and seedReachablePeers). A removed route does not take a peer out: its send still
        // works, the router asking for the path (`pathRequestIfUnreachable`'s doc). A peer outside it
        // gets a path request on receipt / open
        // (`pathRequestIfUnreachable`); the answer lands here via pathLearned. Session-only.
        public var reachablePeers: SplitSet<String> = []
        /// The peers of interest (stage 3, working set), lowercase hex: every peer the database
        /// ties us to (`WorkingSetBuilder.storedPeers`) plus the service addresses
        /// (`WorkingSetBuilder.serviceAddresses`). Read at launch (`.peersOfInterestLoaded`) and
        /// joined by `.watchPeers`; it is what the app adds to the library's working set. Only these
        /// peers get conversation work from a path or a load (`reachablePeers`, waiting group
        /// copies, the unverified re-check), so a stranger's announce costs the app nothing.
        /// Human-sized: it never holds the network. Session-only.
        public var peersOfInterest: Set<String> = []
        /// Scanned contact keys (by lowercase address) whose peer's rows were not loaded when the
        /// scan arrived: each is saved when the load names the peer, and only if the transport
        /// still recalls no key for it, so a scan never overwrites a stored ratchet or app data it
        /// has not seen. Session-only.
        public var scannedKeysAwaitingLoad: [String: ScannedContact] = [:]
        /// Tapped announce rows (lowercase address) whose peer's rows were not loaded at the tap:
        /// answered in `publicKeyRequests` when the load names the peer. Session-only.
        public var keyLookupsAwaitingLoad: Set<String> = []
        /// Blocked senders (spec 2026-10-15 §2): lowercase lxmf.delivery hashes, mirrored from the
        /// `blockedPeers` table on launch and on every change. The node's ignore list and the
        /// extension's app-group list are both derived from this.
        public var blockedPeers: Set<String> = []
        /// The same rows with their dates, newest first, for the Settings list.
        public var blockedPeerRows: [BlockedPeer] = []
        /// The Announces sheet's (or the member picker's) page, read from the database by
        /// `AnnounceListClient`. Nil until the first page is in, so the sheet shows a spinner and
        /// not "No One Yet"; cleared when the sheet closes.
        public var announcePage: AnnounceList? = nil
        /// The Announces sheet's (or the member picker's) search text. Cleared when it closes.
        public var announceSearch = ""
        /// The sheet (or picker) is open: between `.announcesOpened` and `.announcesClosed`. A page
        /// or a search change outside that is ignored, since a refresh can outlive its cancel
        /// (a `.run`'s cancel id is registered only once its task starts).
        public var announcesOpen = false
        /// What the database holds, for the Diagnostics screen: nil until the first read is in and
        /// after the screen closes (the screen then shows the state's tables alone).
        public var diagnosticsStored: DiagnosticsStored? = nil
        /// The screen is open: between `.diagnosticsOpened` and `.diagnosticsClosed`. A read that
        /// lands outside that is ignored, since a refresh can outlive its cancel.
        public var diagnosticsOpen = false
        /// A report waiting for the mail composer; nil when none is showing.
        public var reportDraft: ReportDraft? = nil

        public func isBlocked(_ hex: String) -> Bool { blockedPeers.contains(hex.lowercased()) }

        /// Opening a conversation: its saved draft goes back into the composer.
        mutating func loadDraft(_ key: String) {
            draft = drafts[key]?.text ?? ""
        }

        /// Writes the composer text to the open conversation's draft; empty text removes it.
        mutating func saveDraft(now: Date) {
            guard let key = openPeerHex else { return }
            let text = draft
            let isGroup = openConversationKind == .group
            $drafts.withLock {
                $0[key] = text.isEmpty ? nil : ConversationDraft(text: text, updatedAt: now, isGroup: isGroup)
            }
        }
        // Announce-row tap outcomes, keyed by the peer's delivery-destination hash hex. Session-only.
        public var publicKeyRequests: [String: PublicKeyRequestStatus] = [:]
        @Shared(.appStorage("propagationNodeHex")) public var propagationNodeHex: String = ""
        @Shared(.appStorage("propagationNodeModeEnabled")) public var nodeModeEnabled: Bool = false
        /// Propagation-node peering (lxmd `autopeer` / `static_peers`); only used while node mode is on.
        @Shared(.appStorage("propagationAutopeer")) public var autopeerEnabled: Bool = true
        @Shared(.appStorage("propagationStaticPeers")) public var staticPeerHexes: [String] = []
        /// How many propagation nodes we are peered with: the size of the latest `peersChanged`.
        public var pnPeerCount: Int = 0
        /// True while a read of the propagation store is out (`readPropagationStoreEffect`), and from
        /// `onLaunch` with node mode on until that read lands: node mode is not started before it.
        var awaitingPeeringRehydrate = false
        /// True from asking the transport for full tables (`.setTableMode(.full)`, for relay or node
        /// mode) until it reports `.fullTableLoaded`: neither mode is enabled before then, since a
        /// relay or a propagation node answers for destinations a working set does not hold.
        /// Session-only.
        var awaitingFullTables = false
        /// Whether this run has read the propagation store. It is read once, the first time node mode
        /// starts (at launch with node mode on, or when it is turned on). Session-only.
        var propagationStoreRead = false
        /// Node mode was turned on (`.setNodeMode(true)`) and waits for the propagation store's read:
        /// the read starts it whether or not an interface is up, as turning it on always has. At
        /// launch it starts only on an interface (`interfaceConnected` otherwise). Session-only.
        var nodeModeStartsAfterRead = false
        /// The launch read failed, so what is stored is unknown: for the rest of the session
        /// `peersChanged` upserts and never deletes stored peer rows.
        var peerReadFailed = false
        /// A write of the stored peer rows is out. They are written one list at a time, so a later
        /// list never lands before an earlier one and a burst of changes costs one more write, not
        /// one each. Session-only.
        var peerWriteOut = false
        /// The latest `peersChanged` list that arrived while a write was out: written when that one
        /// ends. Session-only.
        var peersAwaitingWrite: [PNPeerTable.Peer]?
        /// The list the stored peer rows were last written from, so the next write tells which peers
        /// changed without reading the rows back or encoding the rest. Nil when what is stored is
        /// not known: before the first write of a run and after one that failed. Session-only.
        var peersStored: [PNPeerTable.Peer]?
        @Shared(.appStorage("displayName")) public var displayName: String = ""
        /// The announce governor's memory, saved on every change and handed back at launch
        /// (`AnnounceGovernorSettings`): JSON of `[String: SavedFullAnnounce]` by interface id.
        @Shared(.appStorage("savedFullAnnounces")) public var savedFullAnnounces: Data = Data()
        /// The push hub (its registration hex, lowercased) whose last `/register` response said it
        /// binds a phone on a quiet announce (`binds_path_responses`); "" when the last response did
        /// not. Read by `allowsQuietAnnounces(on:)` (ruling R9).
        @Shared(.appStorage("pushHubBindsPathResponses")) public var pushHubBindsPathResponses: String = ""
        /// Unread incoming messages per conversation key (lowercased), for the chat list's row
        /// indicators. Written by `refreshBadge` alongside the icon badge, so every trigger that
        /// moves the badge moves these too. Keys with nothing unread are absent.
        @Shared(.inMemory("unreadCounts")) public var unreadCounts: [String: Int] = [:]
        /// 16-char hex version of my profile photo; "" means none (spec 2026-10-19).
        @Shared(.appStorage("profilePhotoVersion")) public var myPhotoVersion: String = ""
        public var profilePhotoError: String? = nil
        /// Peers' stored profiles by lowercase hex, mirrored from the `peerProfiles` table.
        public var peerProfiles: [String: PeerProfile] = [:]
        /// The photo may be attached only when an interface other than a LoRa radio (Meshtastic,
        /// MeshCore or RNode) is connected: the slow radio path would take minutes for it.
        public var profilePhotoMayRide: Bool {
            connectedInterfaces.contains { !AppFeature.isLoRaRadio($0) }
        }
        /// On by default: also run a TCP listener so other nodes on the LAN can dial THIS device
        /// directly (peer-to-peer, no shared rnsd). A listening socket is an
        /// attack surface the dialling-only client never was (see the Settings caption). The
        /// natural home for Tier 7 admission-control settings when they arrive.
        @Shared(.appStorage("listenEnabled")) public var listenEnabled: Bool = true
        /// The local port the opt-in listener binds. A DEDICATED setting, not a reuse of `port`:
        /// `port` is the REMOTE rnsd port we dial OUT to; the listener binds a LOCAL port we
        /// accept IN on. Conflating them would bind the listener to whatever remote port the user
        /// happened to dial. Defaults to 4242 (the RNS TCP default).
        @Shared(.appStorage("listenPort")) public var listenPort: Int = 4242
        /// On by default: also run an AutoInterface, which finds other Reticulum devices on the
        /// local network by IPv6 multicast and peers with them directly (spec 2026-11-10-autointerface
        /// §5.8). Like `listenEnabled` it is read in `syncEndpointNodes`, so a change takes effect
        /// on the next Connect or foreground. Only honoured where `autoInterfaceAvailable` (the Mac,
        /// and iOS once entitled, spec §9 R1/R3); read it through `autoInterfaceWanted`.
        @Shared(.appStorage("autoInterfaceEnabled")) public var autoInterfaceEnabled: Bool = true
        /// The platform gate (`AutoInterfaceAvailability.isAvailable`). Stored so tests can play iOS.
        public var autoInterfaceAvailable = AutoInterfaceAvailability.isAvailable
        /// Stop the slot on `.backgrounded`, start it on `.foregrounded` (iOS, spec §8.5). Stored so
        /// tests can play iOS.
        public var autoInterfaceStopsInBackground = AutoInterfaceAvailability.stopsInBackground
        /// What the AutoInterface slot reported. Session-only.
        public var autoInterfaceNotices = AutoInterfaceNotices()
        /// The Local Network alert to show, nil when none. Cleared by `.localNetworkAlertDismissed`.
        public var localNetworkAlert: LocalNetworkAlert? = nil
        /// The Local Network alert was shown this run: it shows at most once per launch, since a
        /// denied permission is reported again by every restart. Session-only.
        public var localNetworkAlertShown = false
        /// Disconnect was tapped and no Connect or foreground has run since: turning AutoInterface
        /// on then leaves the new slot stopped, as Disconnect left everything else. Session-only.
        public var disconnectedByUser = false
        /// Opt-in: carry OTHER nodes' traffic through this device (Reticulum "transport" mode). OFF
        /// by default — relaying installs this device's identity as the Transport identity, the value
        /// every relay branch in `Transport` gates on, and turns on recursive path requests so the
        /// node answers path requests for third parties. Applied on `interfaceConnected` (like
        /// `nodeModeEnabled`) so a persisted setting survives relaunch, and immediately on toggle so
        /// it takes effect without a reconnect.
        @Shared(.appStorage("relayEnabled")) public var relayEnabled: Bool = false
        /// Opt-in: also run a BLE interface so this device connects directly to nearby Reticulum
        /// devices (other iPhones, Raspberry Pis) to send and relay over Bluetooth. OFF by default.
        /// Gates whether the `ble` driver slot is present; decided at connect time in
        /// `syncEndpointNodes` (like `listenEnabled`), so toggling takes effect on the next
        /// Connect. The live FCB/CoreBluetooth driver is auto-wired via `\.bleDriver` — nothing to
        /// inject.
        @Shared(.appStorage("bleEnabled")) public var bleEnabled: Bool = false
        /// Opt-in: also reach Reticulum through a Meshtastic radio paired over Bluetooth (spec
        /// 2026-10-16 §7). OFF by default. Like `bleEnabled`, it is read at connect time, and the
        /// endpoint slot itself is wired by lane E (`syncEndpointNodes`): this build stores the
        /// choice and shows it in Settings and Diagnostics.
        @Shared(.appStorage("meshtasticEnabled")) public var meshtasticEnabled: Bool = false
        /// The chosen radio's CoreBluetooth peripheral UUID as a string, nil when none is chosen.
        /// Read it through `meshtasticRadioUUID`, which treats a non-UUID string as no radio.
        @Shared(.appStorage("meshtasticRadioID")) public var meshtasticRadioID: String? = nil
        /// The chosen radio's advertised name when it was picked, for the Settings row only.
        /// Unauthenticated text from the air: never put it in a diagnostics reason.
        @Shared(.appStorage("meshtasticRadioName")) public var meshtasticRadioName: String? = nil
        /// How many times Meshtastic radios may relay each fragment we send (Meshtastic's
        /// `hop_limit`). 1 by default, as landandair sends. Read through `meshtasticHopLimitValue`,
        /// which clamps a stored value into `MeshtasticHopLimit.range`.
        @Shared(.appStorage("meshtasticHopLimit")) public var meshtasticHopLimit: Int = MeshtasticHopLimit.defaultValue
        /// Opt-in: also reach Reticulum through a MeshCore radio. OFF by default. Read at connect
        /// time (lane D's slot sync), like `meshtasticEnabled`; see `meshCoreWillDial`.
        @Shared(.appStorage("meshCoreEnabled")) public var meshCoreEnabled: Bool = false
        /// The chosen MeshCore radio's peripheral UUID as a string, nil when none is chosen. Read at
        /// connect time by lane D; read it through `meshCoreRadioUUID`.
        @Shared(.appStorage("meshCoreRadioID")) public var meshCoreRadioID: String? = nil
        /// The chosen MeshCore radio's advertised name, for the Settings row only. Read at connect
        /// time by lane D. Unauthenticated text from the air: never put it in a diagnostics reason.
        @Shared(.appStorage("meshCoreRadioName")) public var meshCoreRadioName: String? = nil
        /// Whether the channel key is in the Keychain. Session-only; never the key itself.
        public var meshCoreKeyPresence: MeshCoreKeyPresence = .absent
        /// Bumped on every key change. Session-only; lane D's slot identity reads it.
        public var meshCoreKeyGeneration = 0
        /// What the last key change needs to tell the user, nil when nothing. Session-only.
        public var meshCoreKeyMessage: String? = nil
        /// A Generate is running. Settings disables the button and the reducer ignores another tap,
        /// so a double tap can't make two key changes (two reconnects). Session-only.
        public var meshCoreKeyGenerating = false
        /// The MeshCore gate (on in every build). Stored so tests can turn it off.
        public var meshCoreAvailable = MeshCoreReleaseGate.isCompiledIn
        /// The MeshCore radio's state for Diagnostics and Settings. Lane D fills it. Session-only.
        public var meshCoreStatus = MeshCoreStatus()
        /// Opt-in: also reach Reticulum through an RNode. OFF by default. Read at connect time by
        /// lane D; see `rnodeWillDial`.
        @Shared(.appStorage("rnodeEnabled")) public var rnodeEnabled: Bool = false
        /// The chosen RNode's peripheral UUID as a string, nil when none is chosen. Read it through
        /// `rnodeRadioUUID`, which treats a non-UUID string as no radio.
        @Shared(.appStorage("rnodeRadioID")) public var rnodeRadioID: String? = nil
        /// The chosen RNode's advertised name, for the Settings row only. Unauthenticated text from
        /// the air: never put it in a diagnostics reason.
        @Shared(.appStorage("rnodeRadioName")) public var rnodeRadioName: String? = nil
        /// The RNode radio parameters (spec 2026-11-08 §6). Read them through `rnodeSettings`; a
        /// stored value outside RNS's ranges shows in `rnodeSettingsProblems` and stops the dial.
        @Shared(.appStorage("rnodeFrequencyHz")) public var rnodeFrequencyHz: Int? = nil
        @Shared(.appStorage("rnodeBandwidthHz")) public var rnodeBandwidthHz: Int = 62_500
        @Shared(.appStorage("rnodeSpreadingFactor")) public var rnodeSpreadingFactor: Int = 8
        @Shared(.appStorage("rnodeCodingRate")) public var rnodeCodingRate: Int = 6
        @Shared(.appStorage("rnodeTXPowerDBm")) public var rnodeTXPowerDBm: Int = 0
        /// The RNode gate (on in every build). Stored so tests can turn it off.
        public var rnodeAvailable = RNodeReleaseGate.isCompiledIn
        /// The RNode radio's state for Diagnostics and Settings. Lane D fills it. Session-only.
        public var rnodeStatus = RNodeStatus()
        /// Typed text the parser couldn't read, in field order. Session-only: the stored value stays
        /// what it was (bandwidth) or nil (frequency).
        public var rnodeTextProblems: [RNodeSettingsProblem] = []
        /// The radio picker sheet (spec 2026-10-16 §7), nil when closed. Closed ONLY through
        /// `.radioPicker(.dismiss)` (swipe, Cancel, or a pick), which is where paused BLE resumes:
        /// never set this to nil directly.
        @Presents public var radioPicker: RadioPickerFeature.State?
        /// BLE should be (re)started when the picker closes: set when the picker stopped a running
        /// BLE interface so its scan owns FCB's one scan (spec §2), and when `redialDownNodes`
        /// (foreground, push wake) wanted to start BLE while the picker was open and deferred it.
        /// `.radioPicker(.dismiss)` performs that start and clears this. Session-only.
        public var blePausedForRadioScan = false
        /// `bleEnabled` went off while the BLE slot was running: the slot was sent `.stop` and is
        /// dropped once its interface is idle (`BLESlotReducer`). Cleared when the setting comes
        /// back on before then, which keeps the slot. Session-only.
        public var bleSlotRemovalPending = false
        /// The radio's state for Diagnostics, from the Meshtastic endpoint's delegates and counters (MeshtasticRadioReducer). Session-only.
        public var meshtasticStatus = MeshtasticStatus()
        /// A radio slot replacement in flight (spec Contract 3): the old slot was sent `.stop` and is
        /// dropped at its `.radioOffline`. Session-only.
        public var meshtasticSwap: MeshtasticSlotSwap? = nil
        /// Counters of radio slots already replaced, so Diagnostics stays cumulative since launch
        /// (`MeshtasticStatus.Counters`) across a radio change. Session-only.
        public var meshtasticRetiredCounters = MeshtasticStatus.Counters()
        /// A MeshCore slot stop (or turn-off removal) in flight, completed at the slot's
        /// `.radioOffline` (`finishMeshCoreSwap`). Session-only.
        public var meshCoreSwap: MeshCoreSlotSwap? = nil
        /// What the current MeshCore slot was built for, nil with no slot. Session-only.
        public var meshCoreSlotIdentity: MeshCoreSlotIdentity? = nil
        /// Counters of MeshCore slots already replaced, so Diagnostics stays cumulative since launch.
        /// Session-only.
        public var meshCoreRetiredCounters = MeshCoreStatus.Counters()
        /// The MeshCore radio last failed on a policy (`MeshCoreLiveMessage.isPolicyFailure`: no free
        /// slot, firmware too old, channel setup refused). Each attempt's handshake drains the
        /// radio's queue and can't succeed until the user acts, so foreground and push-wake re-dials
        /// leave it alone. Cleared by Connect and by installing or restarting the slot for a
        /// different radio or key. Session-only, so a fresh launch tries once.
        public var meshCorePolicyFailed = false
        /// The radio is known not to hold our channel: the last attempt failed on no free slot or
        /// firmware too old, so nothing was written, and a turn-off doesn't claim it left a channel
        /// on the radio. Cleared wherever `meshCorePolicyFailed` is (each of those lets a new attempt
        /// write) and at `.radioOnline`. Session-only.
        public var meshCoreChannelKnownAbsent = false
        /// An RNode slot replacement in flight (spec 2026-11-08 Contract 3): the old slot was sent
        /// `.stop` and is dropped at its `.radioOffline` (`finishRNodeSwap`). Session-only.
        public var rnodeSwap: RNodeSlotSwap? = nil
        /// Counters of RNode slots already replaced, so Diagnostics stays cumulative since launch.
        /// Session-only.
        public var rnodeRetiredCounters = RNodeStatus.Counters()
        /// The RNode last failed in a way only the user can fix (`RNodeLiveMessage.needsUserAction`:
        /// firmware too old, pairing not finished, pairing removed, settings rejected). Another
        /// attempt can't succeed until the user acts, so foreground and push-wake re-dials leave it
        /// alone. Cleared by Connect and by installing a slot for a new config (radio or
        /// parameters). Session-only, so a fresh launch tries once.
        public var rnodeNeedsUserAction = false

        /// Contact links by peer address (spec 2026-10-11 §4), loaded at launch and after every
        /// link write. The one source for "what do we call this peer" when a link exists.
        public var contactLinks: [String: ContactLink] = [:]
        /// What Contacts last reported. Session-only; drives the denied explanation.
        public var contactsAuthorization: ContactsAuthorization = .notDetermined
        /// Non-nil while the system contact picker should be up (presented at the root).
        public var linkPickerTarget: LinkPickerTarget? = nil
        /// A pick that collides with an existing link, awaiting Replace or Cancel.
        public var pendingLinkCollision: LinkCollision? = nil
        /// A link was asked for with Contacts access denied: the root alert explains it and
        /// offers Settings, whichever entry point the tap came from (backlog 2026-10-11 item 2).
        public var showingContactsDenied = false
        /// Peers whose row asks for verification (spec §3 "Confirmation prompt"): derived from the
        /// rows, never stored, so a prompt — and a "Not now" — survives a relaunch.
        public var pendingVerifyPrompts: Set<String> {
            Set(contactLinks.values.filter(\.needsVerifyPrompt).map(\.peerHex))
        }
        /// Spec §3 "Contact-card mirror": write `reticulum:<peerHex>` into linked cards (full
        /// access only) and import such URLs found on cards.
        @Shared(.appStorage("contactMirrorEnabled")) public var contactMirrorEnabled: Bool = false
        /// `reticulum:` URLs found on cards and not yet linked, offered for import.
        public var importCandidates: [ImportCandidate] = []
        /// What Contacts reports for each linked card, keyed by `contactIdentifier` so a changed
        /// link never shows the previous contact's photo (backlog 2026-10-11 items 6, 10).
        public var contactCards: [String: ContactCard] = [:]
        /// What `SenderDirectoryReducer` last scheduled a directory write for (spec 2026-11-05 §4).
        /// Never set while the writer is disabled (every test that does not opt in).
        var senderDirectoryFingerprint = SenderDirectoryFingerprint()
        /// Bumped by `SenderDirectoryReducer` at launch and on `senderDirectoryGroupsChanged`: the
        /// fingerprint's stand-in for the `groupMembers` table, which state does not hold.
        var senderDirectoryRosterVersion = 0
        /// The open groups' members the last directory write read, so their names and keys are
        /// fingerprinted too.
        var senderDirectoryGroupMembers: Set<String> = []

        public init(identity: Identity,
                    pushStorage: PushStorage = .temporary(),
                    bundleID: String = Bundle.main.bundleIdentifier ?? "",
                    pushEnvironment: PushEnvironment = AppFeature.defaultPushEnvironment) {
            self.identity = identity
            self.myAddressHex = lxmfAddressHex(identity)
            // No TCP client yet: `syncEndpointNodes` builds one slot per enabled node entry at
            // launch and connect (amendment A8). Use the LXMF library default stamp cost — one
            // constant that is both advertised in the node announce and enforced on inbound offers.
            var node = LXMFServiceNode.State(
                identity: identity,
                endpoint: TransportEndpoint.State(),
                targetStampCost: LXMFPropagation.defaultPropagationStampCost
            )
            // Reference's 1 MB delivery limit is raised for original-quality images (AppDeliveryLimit).
            node.client.deliveryTransferLimitKB = AppDeliveryLimit.kilobytes
            self.node = node
            self.push = PushFeature.State(
                identity: identity, bundleID: bundleID, environment: pushEnvironment, storage: pushStorage,
                keychainService: SharedIdentityLocation.service,
                keychainAccessGroup: SharedIdentityLocation.accessGroup)
        }

        /// The push node (spec §2): the enabled entry that carries a push hex.
        public var pushNode: NodeEntry? { NodeRules.pushNode(in: nodes) }
        /// The interface a pushed packet is credited to when injected: the push node's slot when it
        /// exists (the hub proved the packet over that socket), else `AppFeature.pushFallbackInterface`.
        /// Transport need not have it registered.
        public var pushInjectInterface: InterfaceID {
            let pushID = pushNode?.interfaceID
            return pushID.flatMap { node.client.endpoint.tcpClients[id: $0] != nil ? $0 : nil }
                ?? AppFeature.pushFallbackInterface
        }

        public var enabledNodes: [NodeEntry] { nodes.filter(\.enabled) }

        /// The thread the person is looking at right now (chat on screen, app frontmost): what an
        /// arrival marks read at once. A post filed into it is read the same way.
        public var watchedThread: String? { isForeground && chatVisible ? openPeerHex : nil }

        /// The push status line for Settings: while a registration waits for the push node's socket
        /// (`pendingPushRegistration`), say so instead of an open-ended "Registering…" (backlog item 6).
        public var pushStatusText: String {
            if pendingPushRegistration != nil, push.status == .registering, let node = pushNode {
                return "Waiting for \(node.name)…"
            }
            return push.status.displayText
        }

        /// The propagation node to use: the default's while one exists and the toggle is on, else
        /// the stored hex ("" when none). Read through the dependency so tests can supply a default.
        public var effectivePropagationNodeHex: String {
            @Dependency(\.defaultPropagationHex) var defaultHex
            if usePropagationDefault, let defaultHex { return defaultHex }
            return propagationNodeHex
        }

        /// A path request for `hex` when the Send gate does not admit it yet, else `.none`.
        ///
        /// The gate is "a path to this peer was heard this session" (2026-08-22 unlock-send design):
        /// admitted on a learned path or a load with a usable one, and never shrunk when Transport
        /// removes the route (a LAN peer's departure, a radio removed, an expiry). A peer whose route
        /// was culled stays sendable on purpose: the send still works, because the LXMF router checks
        /// the path at every attempt and, with none, asks for it at once and sends when it arrives
        /// (ReTiCA stale-route fix; reference LXMRouter.py:2104-2109, 3110-3143). Shrinking the gate
        /// would disable Send with nothing asking for the path. This does not widen the gate; it asks
        /// the network for the path that would satisfy it. The answer is an
        /// announce (path response) → `.pathLearned` → `reachablePeers`, the existing unlock. Used
        /// where the app learns a peer exists but may hold no path to it: a received message (the
        /// sender needs a path to us, not the reverse) and opening a conversation (after a relaunch).
        func pathRequestIfUnreachable(_ hex: String) -> Effect<Action> {
            guard !reachablePeers.contains(hex),
                  let hash = Data(hexString: hex), hash.count == 16 else { return .none }
            return .send(.node(.client(.endpoint(.requestPath(destinationHash: hash)))))
        }

        public mutating func setThreadReactionRows(_ rows: [Reaction]) {
            threadReactionRows = rows
            threadReactions = ReactionSummary.byMessage(rows, me: myAddressHex)
        }

        /// The open peer's display name (spec 2026-10-11 §4): the linked contact's name wins,
        /// else the display name from its LXMF delivery announce (`learnedPeers`, the table the
        /// Announces list shows), trimmed. nil when no conversation is open, there is no link and
        /// no announce was heard, or the name is blank, so labels fall back to "Them" rather than "".
        public var openPeerDisplayName: String? {
            openPeerHex.flatMap { peerDisplayName($0) }
        }

        /// What we call `hex`: the linked contact's name when a link exists (spec 2026-10-11 §4),
        /// else the newer of the name its messages carry and its announce name (spec 2026-10-25,
        /// `peerHeardName`); nil when none, so labels fall back to "Them".
        /// `incoming` is a name riding on a message being received right now, not yet stored: it
        /// counts as if `PeerProfile.setName` had applied it, so that message's own lines use it.
        public func peerDisplayName(_ hex: String, incoming: (name: String, setAt: Date)? = nil) -> String? {
            contactName(hex) ?? peerHeardName(hex, incoming: incoming)
        }

        /// The newer of `hex`'s message-carried name (`PeerProfile.name`, by `nameSetAt`) and its
        /// announce name (by `learnedPeers[...].learnedAt`), trimmed. nil when neither was heard
        /// or the newer one is blank: a newer cleared name hides an older announce name.
        public func peerHeardName(_ hex: String, incoming: (name: String, setAt: Date)? = nil) -> String? {
            let profile = peerProfiles[hex]
            var carried = profile.flatMap { row in row.name.flatMap { name in row.nameSetAt.map { (name, $0) } } }
            // The `setName` rule: only a strictly newer name replaces the stored one.
            if let incoming, carried.map({ incoming.setAt > $0.1 }) ?? true {
                carried = (incoming.name, incoming.setAt)
            }
            let learned = Data(hexString: hex).flatMap { node.client.learnedPeers[$0] }
            let announced = learned.flatMap { peer in peer.displayName.map { ($0, peer.learnedAt) } }
            let winner: String?
            switch (carried, announced) {
            case let (carried?, announced?): winner = announced.1 > carried.1 ? announced.0 : carried.0
            case let (carried?, nil): winner = carried.0
            case let (nil, announced?): winner = announced.0
            case (nil, nil): winner = nil
            }
            guard let name = winner?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
            else { return nil }
            return name
        }

        /// My display name as it rides on messages (`NameWire`): trimmed, `""` when unset.
        public var myWireName: String {
            displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// The linked contact's cached name, or nil when the peer is not linked or the cached
        /// name is empty (an unnamed card must not blank out a title that already has one).
        public func contactName(_ hex: String) -> String? {
            guard let name = contactLinks[hex]?.cachedName, !name.isEmpty else { return nil }
            return name
        }

        /// The display name from `hex`'s LXMF delivery announce only (`learnedPeers`), trimmed;
        /// nil when no announce was heard or the name is blank.
        public func peerAnnounceName(_ hex: String) -> String? {
            guard let hash = Data(hexString: hex),
                  let name = node.client.learnedPeers[hash]?.displayName?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty
            else { return nil }
            return name
        }

        /// My name as other members see it in lines and wire bodies: the trimmed display name,
        /// else the first eight hex characters of my address.
        public var myName: String {
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? GroupEventText.fallbackName(myAddressHex) : trimmed
        }

        public var isOpenGroupCreator: Bool { openGroup?.creatorHex == myAddressHex }

        /// The open group's members other than me, sorted.
        public var openGroupOthers: [String] {
            openGroupMembers.map(\.memberHex).filter { $0 != myAddressHex }
        }

        /// The group Send gate (spec §3): at least one other member would route right now.
        public var anyGroupMemberReachable: Bool {
            openGroupOthers.contains { reachablePeers.contains($0) }
        }

        /// A member's name for a line: "You", the linked contact's name, else the announce
        /// display name, else a short hex.
        public func groupMemberName(_ hex: String) -> String {
            if hex == myAddressHex { return GroupEventText.you }
            return peerDisplayName(hex) ?? GroupEventText.fallbackName(hex)
        }

        /// Display names of the open group's announced members, by address, for reply labels and
        /// the Info sheet.
        public var threadSenderNames: [String: String] {
            Dictionary(uniqueKeysWithValues: openGroupMembers.compactMap { member in
                peerDisplayName(member.memberHex).map { (member.memberHex, $0) }
            })
        }
    }

    public enum Action: Equatable, BindableAction {
        case onLaunch
        /// `reannounceInterval` has passed since launch or the last tick: announce again, so a
        /// hub that lost an earlier announce gets another without a relaunch.
        case reannounceDue
        /// The path monitor reported this network.
        case networkChanged(NetworkType)
        /// `propagationSyncInterval` has passed on the periodic sync timer of `generation`: sync
        /// from the propagation node unless a sync is already under way. Internal.
        case periodicSyncDue(generation: Int)
        /// The app returned to the foreground. iOS tears the socket down while suspended, so this
        /// re-dials rather than trusting a reconnect timer that could not run while suspended.
        case foregrounded
        /// The app entered the background (UIApplication.didEnterBackgroundNotification). Used to
        /// flush the debounced learned-destination write before the process may be killed by the OS.
        case backgrounded
        /// The app became active, or stopped being active, without being suspended: the Mac app
        /// hidden or behind another app's window, and back. Only `isForeground` follows it (with
        /// the open thread's first view on return). `.foregrounded` / `.backgrounded` exist for
        /// iOS, where the background means suspension and so re-dials or closes the sockets; a Mac
        /// app keeps running and must not close them, but still needs "nobody is looking".
        case activityChanged(isActive: Bool)
        /// The Mac app is quitting (`applicationShouldTerminate`). It never goes to the background,
        /// so this saves what `.backgrounded` would (the learned and known destinations, the own
        /// ratchet ring, the drafts) before the process ends; the sockets close with the process.
        case terminating
        /// These senders' identities were just learned and verified a stored unverified message of
        /// theirs: save their rows from state through the destination store and flush it. Internal.
        case storedSendersIdentified(Set<Data>)
        /// iOS answered the background-time request `.backgrounded` made for sends in flight: the
        /// task's id, or nil when none was granted. Internal.
        case backgroundTaskBegan(Int?)
        /// That background time ran out with sends still in flight. Internal.
        case backgroundTimeExpired
        /// An effect-side hand-over finished: its message(s) went to the node, or it threw before
        /// they could. Ends the reservation in `pendingHandOvers`. Internal.
        case handOverEnded
        /// The launch resend gave these orphans new hashes (old → new hex). The rows and every
        /// stored reference already moved; this moves the composer's reply target too. Internal.
        case orphansRehashed([String: String])
        /// The launch resend's rebuild threw before anything changed: the next
        /// `interfaceConnected` tries again. Internal.
        case orphanResendFailed
        /// A background push woke the process (AppDelegate). Re-dials like `foregrounded`, then
        /// drains the push inbox.
        case pushWake
        /// The time a background push wake holds the process ran out (AppRuntime, iOS only). Still
        /// in the background, the app closes its hub socket as `.backgrounded` does: the wake's
        /// re-dial would otherwise leave a socket open in a suspended process, and the hub writes
        /// into it instead of pushing. Nothing when the person opened the app meanwhile.
        case pushWakeEnded
        /// A propagated push arrived while the app is in front (AppDelegate `willPresent`): the hub
        /// says mail is waiting at a propagation node. Syncs from the configured node (A1).
        case propagatedPush
        /// APNs issued or refreshed the device token (AppDelegate).
        case pushDeviceToken(Data)
        case pushDeviceTokenFailed(String)
        /// The 20 s registration timer fired. Internal.
        case pushRegistrationTimedOut
        /// `/unregister` from `hub` over its (still open) link; the registration reducer runs it
        /// (backlog 2026-10-11 item 1: a push-node switch leaves the old hub cleanly).
        case unregisterFromHub(Data)
        /// The registration flow finished (any result but a superseded attempt's cancellation).
        case pushRegistrationSettled
        case push(PushFeature.Action)
        case connectTapped
        case disconnectTapped
        /// A radio section's own Connect button in Settings: restarts that one radio with the
        /// current settings, and nothing else (`connectRadio`).
        case radioConnectTapped(RadioKind)
        /// The Local Network alert (`localNetworkAlert`) was dismissed.
        case localNetworkAlertDismissed
        case openConversation(String)
        /// A tap on a group row: opens it as a group thread.
        case openGroupConversation(String)
        /// "Create group" (spec §3): `name` is trimmed, `members` are the other members' addresses
        /// (me and invalid entries are dropped). Opens the new group's thread.
        case createGroup(name: String, members: [String])
        /// Creator only, on the open group (spec §3): each bumps the revision, writes its line and
        /// fans the new roster to every member.
        case addGroupMembers([String])
        case removeGroupMember(String)
        case renameGroup(String)
        case deleteGroup
        /// Member only: sends the leave to every member and marks the group left.
        case leaveGroup
        case acceptInvite
        /// Marks the invite left and sends the leave to the creator only (amendment A6).
        case declineInvite
        /// A roster was re-issued inside a receive (a member left a group I created): send the
        /// waiting copies to the reachable members. Internal.
        case groupRosterChanged(groupHex: String)
        /// The `groupMembers` table changed (a roster applied, a leave, a local edit). Internal:
        /// the sender directory's roster signal, sent only while its writer is enabled.
        case senderDirectoryGroupsChanged
        /// Internal: the sender directory's debounce ended; read the open groups' members.
        case senderDirectoryWriteDue
        /// Internal: those members; the directory is built from current state and written.
        case senderDirectoryMembersLoaded(Set<String>)
        case closeConversation
        /// Removes the conversation's messages from this device (spec 2026-10-25 §1). `key` is a
        /// peer's address or a group id, the list row's key, and `isGroup` says which.
        case deleteConversation(key: String, isGroup: Bool)
        case startConversation(String)
        /// An `lxmf://` or `lxma://` link opened from another app (`MessageLinks.openedContact`):
        /// opens that chat, saving the link's key first as a scan would.
        case linkOpened(URL)
        /// A QR scan or link carried the peer's public key (`ContactURI.parse` already proved it
        /// belongs to the address). Remembered as a known destination, so a propagated send can
        /// reach the peer before it announces. Never replaces a key we already know.
        case scannedContactKey(ScannedContact)
        /// ChatView's onAppear: the open thread is on screen, so its unstamped rows are viewed now.
        case chatAppeared
        /// ChatView's onDisappear: the open thread is no longer on screen.
        case chatDisappeared
        case setNodeMode(Bool)
        case setRelayMode(Bool)
        case setPropagationNode(String)
        /// Node list edits (spec 2026-10-10 §3 "Node actions"). Each validates, writes the list,
        /// keeps one push node, re-syncs the endpoint and re-points push. The built-in entry
        /// accepts only `setNodeEnabled`.
        case addNode(name: String, host: String, port: Int, pushHubHex: String?)
        case updateNode(NodeEntry)
        case removeNode(id: UUID)
        case setNodeEnabled(id: UUID, enabled: Bool)
        /// "Use the default node's propagation node". Takes effect only while a default exists.
        case setUsePropagationDefault(Bool)
        /// Contact links (spec 2026-10-11 §5).
        case linkContactTapped(peerHex: String, source: String)
        case contactsAccessResolved(ContactsAuthorization, peerHex: String, source: String)
        case linkPickerDismissed
        case dismissContactsDenied
        case contactPicked(peerHex: String, identifier: String, name: String, source: String)
        case replaceLinkConfirmed
        case cancelLinkCollision
        case unlinkContact(peerHex: String)
        case markContactVerified(peerHex: String)
        /// A later exchange returned the same identity for this contact; the app asks the user
        /// whether to mark the link verified. Sent by the exchange (a later feature).
        case confirmationReceived(peerHex: String, confirmation: ContactConfirmation)
        case dismissVerifyPrompt(peerHex: String)
        /// A later exchange returned a different identity for this contact. Ignored when the
        /// reported contact no longer matches the link (the link changed since).
        case conflictReported(peerHex: String, contactIdentifier: String, otherPeerHex: String, at: Date)
        case resolveConflict(peerHex: String)
        case contactNameRefreshed(peerHex: String, name: String)
        /// A contact row came on screen: load the live name (refreshing the cache) and the photo.
        case contactRowAppeared(peerHex: String)
        case contactCardLoaded(contactIdentifier: String, ContactCard)
        case contactLinksLoaded([ContactLink])
        case setContactMirror(Bool)
        /// A sheet that shows Contacts state opened (the info sheets, Settings): refresh the
        /// access status and, with the mirror on, scan the cards for importable addresses.
        case contactLinkSheetAppeared
        case importCandidatesFound([ImportCandidate])
        case importContactLinks
        // Blocking (spec 2026-10-15 §2, §3), handled in `BlockingReducer`.
        case blockPeer(String)
        case unblockPeer(String)
        case blockedPeersLoaded([BlockedPeer])
        case reportPeer(String)
        case reportDraftReady(ReportDraft)
        case reportDismissed
        // Profile photos (spec 2026-10-19), handled in `ProfilePhotoReducer`.
        case profilePhotoPicked(Data)
        case profilePhotoSaved(version: String)
        case profilePhotoFailed
        case removeProfilePhotoTapped
        /// Launch found no `me.jpg` matching this stored version (a backup restore).
        case myPhotoFileMissing(version: String)
        case peerProfilesLoaded([PeerProfile])
        case peerProfileUpdated(peerHex: String, PeerProfile?)
        case setDisplayName(String)
        case syncTapped
        case announceTapped
        /// The Announces sheet (or the member picker) appeared: the first page is read, its order
        /// frozen, and the page refreshes every `announceRefreshInterval` until `.announcesClosed`.
        case announcesOpened
        /// The sheet (or picker) went away: the refresh stops and the page and search are cleared.
        case announcesClosed
        /// The sheet's search text changed: a page for it is read at once.
        case announceSearchChanged(String)
        /// A page read by `AnnounceListClient`. Internal.
        case announcePageLoaded(AnnounceList)
        /// The Diagnostics screen appeared: the stored counts and rows are read at once and every
        /// `diagnosticsRefreshInterval` until `.diagnosticsClosed`.
        case diagnosticsOpened
        /// The screen went away: the refresh stops and the stored figures are cleared.
        case diagnosticsClosed
        /// What a read of the database found. Internal; ignored while the screen is closed.
        case diagnosticsStoredLoaded(DiagnosticsStored)
        /// Share or Copy on the Diagnostics screen: the full text (the state's snapshot, then every
        /// stored row, paged off the main thread) goes to `reply`. Built here, from the store's own
        /// database: a view resolving `\.defaultDatabase` itself, outside the store's dependencies,
        /// gets sqlite-data's blank default and every export said the database could not be read.
        case diagnosticsExportRequested(DiagnosticsExportReply)
        /// Tap on a detected-announce row: request that peer's public key over an authenticated link.
        case announceRowTapped(destinationHashHex: String)
        case sendTapped
        case conversationsLoaded([Conversation])
        /// The launch's conversation read failed. Ends the loading state, so the list shows what
        /// it has (the welcome) rather than loading forever. Internal.
        case conversationsLoadFailed
        /// `key` is the thread `reloadThread` read (a peer's address or a group's id); a load for a
        /// thread that is no longer open is dropped. nil applies unconditionally.
        case threadLoaded([Message], reactions: [Reaction] = [], attachments: [Attachment] = [], key: String? = nil)
        /// The open thread's group, members and delivery rows, sent by `reloadThread` before
        /// `threadLoaded` (nil group for a peer thread) and guarded on the open key.
        case groupLoaded(groupHex: String, group: ChatGroup?, members: [GroupMember], deliveries: [GroupDelivery])
        /// The user picked a disappearing-messages duration (0 = off) from the chat toolbar menu.
        case expirySelected(seconds: Int)
        /// The open conversation's stored timer, sent by `reloadThread` beside `threadLoaded`.
        case conversationExpiryLoaded(peerHex: String, seconds: Int?)
        /// A purge finished: reload if it deleted anything, and arm the sleeper for `nextDue`. Internal.
        case expiryPurgeCompleted(purged: Int, nextDue: Date?)
        /// The expiry sleeper fired. Internal.
        case expiryDue
        case reactionSelected(messageHash: String, emoji: String)
        /// Long-press → Reply. Ignored for a hashless message or one no longer in the thread.
        case replyTapped(Message.ID)
        /// The ✕ on the reply bar.
        case replyCancelled
        /// The composer's picker delivered bytes; prepare them (encode a photo) off the main thread.
        case attachmentPicked(PickedItem)
        /// The picker began a slow read (a photo's `loadTransferable`, a document's bytes) for the
        /// conversation `peerHex`: show the spinner meanwhile. Ignored for any other conversation.
        case attachmentLoadStarted(peerHex: String)
        case attachmentPrepared(PendingAttachment)
        case attachmentFailed(String)
        /// The × on the attachment bar.
        case attachmentRemoved
        /// The size menu on a pending photo: remember the size and re-encode from the picker's bytes.
        case attachmentSizeChosen(ImageEncoder.Preset)
        /// Long-press → Cancel Send on an outgoing message still sending.
        case cancelSendTapped(Message.ID)
        /// Long-press → Retry on an outgoing message that failed (brief 2026-10-21): a one-to-one
        /// row is rebuilt under a new hash and sent again; a group post's failed copies go back to
        /// waiting and the group dispatch runs.
        case retryTapped(Message.ID)
        /// A tap on a "Message not sent" notification (AppDelegate): opens that peer's or group's
        /// chat.
        case sendFailedNotificationTapped(String)
        /// Retry rebuilt the row to `peerHex` under `messageHash` and is handing it over. Internal.
        case retryHandedOver(messageHash: Data, peerHex: String)
        /// The send could not write the attachment's bytes, so nothing was sent: show `storeFailed`
        /// in the attachment bar and give the caption back. Internal.
        case attachmentSendFailed(draft: String)
        /// The propagation store read (once, when node mode first starts): the stored entries and the
        /// persisted peers, built into the node's `Restore` away from the main thread and handed to
        /// the library in one `.node(.restore)` (entries first, peers pruned to them). No stamp is
        /// validated here; rows without a stamp value follow in `.node(.restoreBackfilled)`
        /// (`PropagationRestore`).
        case rehydratePropagationStore(LXMFServiceNode.Restore)
        /// The read of stored entries and peers failed: peer writes become upsert-only.
        case propagationReadFailed
        /// A write of the stored peer rows ended: with the list it stored, or nil when it failed.
        /// Internal.
        case peersWritten([PNPeerTable.Peer]?)
        case setAutopeer(Bool)
        case addStaticPeer(String)
        case removeStaticPeer(String)
        /// Restore the router's dedup sets (seen-message hashes + downloaded transient IDs) from the
        /// previous session. Sent on launch after reading the three durability tables.
        case rehydrateDedup(seenHashes: [Data], downloadedTransientIds: [Data])
        /// Launch only: the peers of interest read at launch (stored peers and service addresses).
        /// Only records them: the launch effect that sends this loads their rows into the working set
        /// itself (`.destinationsLoaded`), since an awaited send returns before the effects this
        /// action returned have run.
        case peersOfInterestLoaded(Set<String>)
        /// These peers matter now: the new ones join `peersOfInterest` and the transport's working
        /// set (`.addToWorkingSet`).
        case watchPeers(Set<String>)
        /// This peer's last tie went (a deleted one-to-one chat): it leaves `peersOfInterest` and
        /// `reachablePeers`, and the transport's working set (`.removeFromWorkingSet`).
        case unwatchPeer(String)
        /// Internal: a group write committed with copies waiting for `members`, who were unreachable
        /// when it was reduced. Those reachable now get their copies of this group's rows: a member
        /// whose rows loaded in the meantime gets no `.pathLearned` (the load answered the path
        /// request), and the load's own dispatch may have run before the rows existed.
        /// A guard for the case where the load's dispatch runs before the write commits (TCA does not
        /// order the two); the tests pin only the outcome, the copy going out.
        case _dispatchCommittedGroupCopies(groupHex: String, members: Set<String>)
        /// Internal: the TCP listener slot was sent `.stop` (`syncListenerSlot`); now it is dropped,
        /// or replaced on the port the setting holds now.
        case _listenerSlotStopped
        /// Internal: `unblockPeer` removed the block on this sender (hex), after the write. What
        /// the block held back is tried again: their unverified rows are re-checked (if their
        /// identity is known) and their verified posts waiting for a group are tried again.
        case _unblocked(String)
        /// "Choose radio…" in Settings (spec 2026-10-16 §7): opens the radio picker and pauses a
        /// running BLE interface. Handled in `MeshtasticSettingsReducer`.
        case chooseRadioTapped
        /// MeshCore Settings' "Choose radio…": the same picker and BLE pause, scanning for MeshCore
        /// radios. Does nothing while the release gate (`meshCoreAvailable`) is off. Handled in
        /// `MeshtasticSettingsReducer`.
        case chooseMeshCoreRadioTapped
        /// RNode Settings' "Choose radio…": the same picker and BLE pause, scanning for RNodes. Does
        /// nothing while the release gate (`rnodeAvailable`) is off. Handled in
        /// `MeshtasticSettingsReducer`.
        case chooseRNodeRadioTapped
        case radioPicker(PresentationAction<RadioPickerFeature.Action>)
        /// MeshCore Settings' Generate button: the store makes and saves a new channel key. Handled
        /// in `MeshCoreSettingsReducer`, like the two below. No MeshCore action carries a key.
        case meshCoreGenerateKeyTapped
        /// MeshCore Settings opened the paste sheet. Carries nothing; it clears the last key message.
        case meshCorePasteKeyOpened
        /// MeshCore Settings' Copy button: the store's key goes to the pasteboard inside an effect.
        case meshCoreCopyKeyTapped
        /// A key change finished: Generate's effect, or the paste sheet after it called the store.
        case meshCoreKeyDidChange(MeshCoreKeyChangeResult)
        /// RNode Settings' frequency field (MHz text). Handled in `RNodeSettingsReducer`, like the
        /// four below; editing writes defaults only and sends nothing to a running radio.
        case rnodeFrequencyTextChanged(String)
        /// RNode Settings' bandwidth field (kHz text).
        case rnodeBandwidthTextChanged(String)
        case rnodeSpreadingFactorChanged(Int)
        case rnodeCodingRateChanged(Int)
        case rnodeTXPowerChanged(Int)
        case node(LXMFServiceNode.Action)
        case binding(BindingAction<State>)
    }

    /// Effect cancel IDs for this reducer.
    private enum CancelID: Hashable {
        /// The repeating expiry of stored destination rows (`destinationExpiryInterval`), armed at
        /// launch for the life of the store.
        case destinationExpiry
        /// The one in-flight preparation (photo encode) of a picked attachment.
        case attachmentPreparation
        /// The 20 s timeout of the in-flight push-registration attempt (spec amendment A2).
        case pushRegistration
        /// The one sleeper waiting for the earliest `expiresAt` (spec §3). Re-armed with
        /// `cancelInFlight` after every purge, so it always waits for the current earliest row.
        case expiry
        /// The background-time request and its wait for expiry. Cancelled when the task is ended.
        case backgroundTask
        /// The early deadline before the background time runs out. Cancelled when the task is ended.
        case backgroundDeadline
        /// The periodic re-announce ticker, armed at launch for the life of the store.
        case reannounce
        /// The subscription to the path monitor's reports, armed at launch for the life of the store.
        case networkUpdates
        /// The periodic sync timer of one generation (`periodicSyncEffect`). Per generation, so a
        /// stale timer can be cancelled by its own tick even if a stop raced its start.
        case periodicSync(Int)
        /// The open Announces sheet's page reads: the first one and the refresh every
        /// `announceRefreshInterval`. Restarted by a search change, cancelled when the sheet closes.
        case announceRefresh
        /// The open Diagnostics screen's stored counts and rows: read at once, then every
        /// `diagnosticsRefreshInterval`. Cancelled when the screen closes.
        case diagnosticsRefresh
    }

    @Dependency(\.defaultDatabase) var database
    @Dependency(\.date) var date
    /// Transport's clock: an entry handed to `rehydrateKnownDestinations` is checked against it.
    @Dependency(\.transportDate) var transportDate
    @Dependency(\.uuid) var uuid
    @Dependency(\.contactsClient) var contactsClient
    @Dependency(\.continuousClock) var clock
    @Dependency(\.attachmentStore) var attachmentStore
    @Dependency(\.attachmentCacheEvictor) var attachmentCacheEvictor
    @Dependency(\.avatarStore) var avatarStore
    @Dependency(\.senderDirectoryWriter) var senderDirectoryWriter
    @Dependency(\.backgroundTask) var backgroundTask
    @Dependency(\.localNotifications) var localNotifications
    @Dependency(\.meshCoreKeyStore) var meshCoreKeyStore
    @Dependency(\.ownRatchetStore) var ownRatchetStore
    @Dependency(\.tunnelIdentityStore) var tunnelIdentityStore
    @Dependency(\.destinationStampStore) var destinationStampStore
    @Dependency(\.networkStampPolicy) var networkStampPolicy
    /// The network the device is on, for the dial history.
    @Dependency(\.networkPath) var networkPath
    /// Where the destination rows Transport and LXMFNode change are saved (stage 2 of human-scale
    /// state). The app installs `DestinationStore.database`; it is the only writer of
    /// `learnedDestinationRows`, `knownDestinationRows` and `learnedPeerRows`.
    @Dependency(\.destinationStore) var destinationStore
    /// The Announces sheet's and member picker's page, read from the database (stage 3).
    @Dependency(\.announceListClient) var announceListClient

    /// How often the open Announces sheet's page is read again.
    static let announceRefreshInterval: Duration = .seconds(2)
    static let diagnosticsRefreshInterval: Duration = .seconds(2)

    /// How often stored destination rows past their cut-offs are deleted while the app runs (they
    /// are also deleted at launch, before the restores read them).
    static let destinationExpiryInterval: Duration = .seconds(6 * 60 * 60)

    /// The cut-offs before which stored destination rows are deleted, the library's own expiries
    /// before `now`: paths by `Transport.pathExpiry`, known rows by `Transport.knownDestinationExpiry`,
    /// learned peers by `LXMFNode.stampCostExpiry`.
    static func destinationCutoffs(now: Date) -> DestinationStore.Cutoffs {
        DestinationStore.Cutoffs(learnedBefore: now.addingTimeInterval(-AppFeature.pathExpiry),
                                 knownBefore: now.addingTimeInterval(-AppFeature.knownDestinationExpiry),
                                 peersBefore: now.addingTimeInterval(-LXMFNode.stampCostExpiry))
    }

    /// Path expiry for expiring `learnedDestinationRows`, taken from the library rather than copied.
    ///
    /// This was briefly a local `60 * 60 * 24 * 7` behind a "must be kept in sync" comment, because
    /// `Transport.pathExpiry` was `internal`. It is now `public` precisely so this file does not
    /// have to hold a second copy: a mirrored constant with a sync comment is the drift that
    /// produced a real stamp-cost bug in this project.
    static var pathExpiry: TimeInterval { Transport.pathExpiry }

    /// Expiry for expiring `knownDestinationRows`, taken from the library for the same reason.
    static var knownDestinationExpiry: TimeInterval { Transport.knownDestinationExpiry }

    /// Request path for the public-key exchange this device ANSWERS (older builds of this app send
    /// it; this build no longer does — see `.announceRowTapped`): it replies with its 64-byte public key
    /// (`Identity.publicKey`). The key is already public — every delivery announce carries it,
    /// signed — so answering discloses nothing new; the exchange's value is that it happens over
    /// an authenticated link, i.e. the peer demonstrably holds the matching private key.
    public static let publicKeyRequestPath = "/publicKey"

    /// The APNs environment the signing grants (the embedded profile's `aps-environment`), which
    /// is what APNs checks the token against. The build configuration only stands in when the
    /// bundle carries no profile (App Store builds, the simulator): a Release build run from
    /// Xcode is development-signed, so going by `#if DEBUG` alone registered a sandbox token as
    /// production and APNs rejected it with BadDeviceToken.
    public static var defaultPushEnvironment: PushEnvironment {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        return pushEnvironment(profile: PushEnvironment.fromProvisioningProfile(), isDebugBuild: isDebugBuild)
    }

    /// `defaultPushEnvironment`'s choice: the profile's `aps-environment` when there is one, else
    /// sandbox for a Debug build and production otherwise.
    public static func pushEnvironment(profile: PushEnvironment?, isDebugBuild: Bool) -> PushEnvironment {
        if let profile { return profile }
        return isDebugBuild ? .sandbox : .production
    }

    /// Where pushed packets are injected when the push node has no slot.
    static let pushFallbackInterface = InterfaceID("push")

    /// Where the node list lives: `<Application Support>/nodes.json`.
    public static let nodesFileURL = URL.applicationSupportDirectory.appending(path: "nodes.json")
    public static let draftsFileURL = URL.applicationSupportDirectory.appending(path: "drafts.json")
    public static let dialHistoryFileURL = URL.applicationSupportDirectory.appending(path: "dial-history.json")
    /// A slow LoRa radio's interface: a Meshtastic (`meshtastic:`), MeshCore (`meshcore:`) or RNode
    /// (`rnode:`) slot. The profile photo doesn't ride on these alone, and one going down
    /// re-announces over TCP.
    /// The static peers setting (hex strings) as the library's destination hashes. A string that is
    /// not a valid address is dropped, never trapped on.
    static func staticPeerSet(_ hexes: [String]) -> Set<Data> {
        Set(hexes.compactMap { isValidPeerAddress($0) ? Data(hexString: $0) : nil })
    }

    static func isLoRaRadio(_ id: InterfaceID) -> Bool {
        id.rawValue.hasPrefix("meshtastic:") || id.rawValue.hasPrefix("meshcore:")
            || id.rawValue.hasPrefix("rnode:")
    }

    /// The shortest gap between two radio-down re-announces over TCP.
    static let radioDownAnnounceInterval: TimeInterval = 10 * 60

    /// Where to re-announce when `departing` goes down: every connected TCP client and server
    /// interface, but only when `departing` is a radio and the last such announce is at least
    /// `radioDownAnnounceInterval` old. Sorted, so the announces go out in a stable order.
    static func radioDownAnnounceTargets(departing: InterfaceID, connected: Set<InterfaceID>,
                                         lastAnnounceAt: Date?, now: Date) -> [InterfaceID] {
        guard isLoRaRadio(departing) else { return [] }
        if let lastAnnounceAt, now.timeIntervalSince(lastAnnounceAt) < radioDownAnnounceInterval { return [] }
        return connected
            .filter { $0.rawValue.hasPrefix("tcp:") || $0.rawValue.hasPrefix("tcpserver:") }
            .sorted { $0.rawValue < $1.rawValue }
    }

    /// How long one registration attempt may take, path request to response.
    static let pushRegistrationTimeout: Duration = .seconds(20)

    /// Diagnostic channel for inbound-message shape. Filter in Console.app or with
    /// `log stream --predicate 'subsystem == "com.reticamsgr"'`.
    static let inbound = Logger(subsystem: "com.reticamsgr", category: "inbound")

    public init() {}

    public var body: some ReducerOf<Self> {
        BindingReducer()
        Scope(state: \.node, action: \.node) { LXMFServiceNode() }
            // The announce governor's memory changes only here (a full announce transmitted, the
            // launch's restore): saved at once, so the next launch can hand it back.
            .onChange(of: { FullAnnounceMemory(at: $0.node.client.lastFullAnnounce,
                                               content: $0.node.client.lastFullAnnounceContent) }) { _, memory in
                Reduce { state, _ in
                    let data = AnnounceGovernorSettings.encode(
                        AnnounceGovernorSettings.saved(at: memory.at, content: memory.content))
                    state.$savedFullAnnounces.withLock { $0 = data }
                    return .none
                }
            }
        // Before the push feature, so the guard reads the status as the feature's own does: what a
        // registration response says about quiet announces (ruling R9) is kept for the hub it
        // registered with.
        Reduce { state, action in
            guard case let .push(.registrationResponse(.success(data))) = action,
                  state.push.enabled, state.push.status == .registering,
                  case let .registered(hash, _) = RegistrationWire.decodeResponse(data),
                  hash == state.push.destinationHash
            else { return .none }
            let hub = AnnounceGovernorSettings.bindsPathResponses(data) ? state.push.hubHex.lowercased() : ""
            state.$pushHubBindsPathResponses.withLock { $0 = hub }
            return .none
        }
        Scope(state: \.push, action: \.push) { PushFeature() }
        // Before the arms below, which issue dials of their own: this one follows the dials that
        // reached a slot (its status is already the new one) to their outcomes.
        Reduce { state, action in
            reduceDialHistory(&state, action)
            reduceHubAttempts(&state, action)
            return .none
        }
        // A verified message writes its sender's rows now, alongside the message's own write, so a
        // quit, crash or kill within the store's flush interval does not lose the identity its
        // signature and a reply need. The sender's rows are read from state and saved before the
        // flush: the announce that brought them started its own Save, a separate effect with no
        // ordering against this one, so a flush alone could reach the store first. Only a valid
        // signature counts: anyone can name a source that has just announced, and an unverified
        // message has its own path (`.storedSendersIdentified`, once its bytes verify).
        Reduce { state, action in
            guard case let .node(.client(.delegate(.messageReceived(message, validated, _)))) = action, validated
            else { return .none }
            let record = state.node.client.destinationRecord(for: message.sourceHash)
            return .run { [destinationStore] _ in
                if !record.isEmpty { await destinationStore.save([record]) }
                await destinationStore.flush()
            }
        }
        // A message from a sender outside the peers of interest makes them one, verified or not and
        // blocked or not (the launch read includes unverified senders, and the transport has no
        // blocked-peer check), so the path request its arrival may make is answered into the Send
        // gate and an unverified row is re-checked when their rows load. Ahead of the receive arm
        // below, so the watch is sent before that arm's path request.
        Reduce { state, action in
            guard case let .node(.client(.delegate(.messageReceived(message, _, _)))) = action else { return .none }
            let sender = message.sourceHash.hexString
            guard !state.peersOfInterest.contains(sender) else { return .none }
            return .send(.watchPeers([sender]))
        }
        Reduce { state, action in
            switch action {
            case let .storedSendersIdentified(senders):
                // The other order: their message came first and was stored unverified, and the
                // identity it needs arrived after it and verified it (`senders` holds only senders
                // with a row that verified). The announce that brought the identity also started
                // its own Save, in a separate effect with no ordering against this one, so the
                // senders' rows are read from state and saved here before the flush.
                let records = senders.map { state.node.client.destinationRecord(for: $0) }
                return .run { [destinationStore] _ in
                    await destinationStore.save(records)
                    await destinationStore.flush()
                }

            case .onLaunch:
                // Stamp what we send (`NetworkStampPolicy`), set before the endpoint starts below.
                if networkStampPolicy.stampsWhatWeSend {
                    state.node.client.endpoint.transport.stampDestinations = true
                    state.node.client.endpoint.transport.stampPathRequests = true
                    state.node.client.endpoint.linkPlane.alwaysStampLinkRequests = true
                }
                // The service node's peering config comes from the stored settings before anything
                // can reach it, so an announce never meets a default the user turned off. The
                // propagation store is read only for node mode, after the full tables have loaded;
                // node mode is held back until that read lands (see `interfaceConnected`).
                state.node.peering.config.autopeer = state.autopeerEnabled
                state.node.peering.config.staticPeers = Self.staticPeerSet(state.staticPeerHexes)
                state.awaitingPeeringRehydrate = state.nodeModeEnabled
                // Relay and node mode need the full tables: they load after the working set, beside
                // `.endpoint(.start)`, and neither mode is enabled until they have (`.fullTableLoaded`).
                state.awaitingFullTables = state.relayEnabled || state.nodeModeEnabled
                // First, and synchronously: lane D's slot sync later in this arm reads it.
                state.meshCoreKeyPresence = meshCoreKeyStore.presence()
                // Rows this run sends are stamped from here on; older `sending` rows are orphans
                // the first `interfaceConnected` resends. Kept if `onLaunch` ever runs twice.
                if state.launchedAt == nil { state.launchedAt = date.now }
                migrateNodesIfNeeded(&state, makeID: { uuid() })
                // Amendment A13 at launch too (backlog item 19): a list persisted with no push hex
                // at all (an earlier dev build) regains the default now, not on the next edit.
                state.$nodes.withLock { $0 = NodeRules.restoringDefaultPushHex($0) }
                // Amendment A10 (final-review M1): only show "Connecting…" when something will
                // actually dial — an empty/all-disabled node list with the listener and BLE both
                // off would otherwise leave the UI stuck on "Connecting…" forever.
                if state.somethingWillDial {
                    state.connection = .connecting
                }
                let sync = syncEndpointNodes(&state)
                // The dial history: a dial the last process left connecting ended with it, and
                // the start below dials every node, recorded now so that a `.foregrounded` arriving
                // while the launch's reads still run (iOS makes the scene active at once) finds
                // the dial in flight and leaves it alone.
                state.closeDialsOfAnEarlierProcess()
                recordDials(Self.startDialIDs(state), .launch, &state)
                let enableRatchets = enableOwnRatchetsEffect(&state)
                let tunnelIdentity = setTunnelIdentityEffect(state)
                let destinationStamps = rehydrateDestinationStampsEffect(state)
                // Nothing is connected yet, and a send can already be made: a reaction, a timer
                // change or a retry tap is not behind the Send gate. Held from the start, on the same
                // rule as a later outage, until the first `interfaceConnected`; the hold goes first,
                // before `.endpoint(.start)` can bring an interface up.
                if state.connectedInterfaces.isEmpty { state.heldForNoInterface = true }
                let launchHold = applyOutboundHold(&state)
                // Every `reannounceInterval` for the life of the store (see the constant), timed
                // from launch itself rather than from the end of the launch reads below.
                // `announceDelivery` is a documented no-op before `registerDelivery`, so a tick
                // with nothing connected costs nothing.
                let reannounce: Effect<Action> = .run { [clock] send in
                    for await _ in clock.timer(interval: AppFeature.reannounceInterval) {
                        await send(.reannounceDue)
                    }
                }
                .cancellable(id: CancelID.reannounce, cancelInFlight: true)
                let networkUpdates: Effect<Action> = .run { [networkPath] send in
                    for await type in networkPath.updates() {
                        await send(.networkChanged(type))
                    }
                }
                .cancellable(id: CancelID.networkUpdates, cancelInFlight: true)
                // Stored destination rows past their cut-offs are deleted at launch (before the
                // working set's load below) and then every `destinationExpiryInterval` while the app runs.
                let destinationExpiry: Effect<Action> = .run { [clock, date, destinationStore] _ in
                    for await _ in clock.timer(interval: AppFeature.destinationExpiryInterval) {
                        await destinationStore.expire(AppFeature.destinationCutoffs(now: date.now))
                    }
                }
                .cancellable(id: CancelID.destinationExpiry, cancelInFlight: true)
                // Relay or node mode: the full tables are paged in once the node has started (the
                // working set's rows are in state by then), and the modes wait for them.
                let fullTables: Effect<Action> = state.awaitingFullTables
                    ? .send(.node(.client(.endpoint(.transport(.setTableMode(.full)))))) : .none
                return .merge(reannounce, networkUpdates, destinationExpiry, .concatenate(
                    // Normal mode first (stage 3): state holds the working set's rows only, and an
                    // announce for anyone else goes to the store.
                    .send(.node(.client(.endpoint(.transport(.setTableMode(.workingSet)))))),
                    launchHold,
                    // The tunnel identity likewise reaches Transport before `.endpoint(.start)`: a TCP
                    // client synthesizes its tunnel on connect, and one that connected first would
                    // send nothing until its next reconnect.
                    tunnelIdentity,
                    // Own ratchets go first: the ring is read synchronously above, and this `.send`
                    // reaches Transport before `.endpoint(.start)` below, so before any interface can
                    // come up and `registerDelivery` (at `interfaceConnected`) announce.
                    enableRatchets,
                    // Our announces' stamps, likewise: an announce made before its stamp is back
                    // would start a search for one we already have.
                    destinationStamps,
                    // The announce governor's memory, likewise before any interface is up: a
                    // relaunch inside `LXMFNode.fullAnnounceMinInterval` of the last flood then
                    // registers with a quiet announce where ruling R9 allows one (the consent is
                    // given at `interfaceConnected`, before `registerDelivery`).
                    state.savedFullAnnounces.isEmpty
                        ? .none
                        : .send(.node(.client(AnnounceGovernorSettings.rehydrateAction(state.savedFullAnnounces)))),
                    // Spec 2026-10-15 A5: the node must know the blocklist before it starts and
                    // before the push inbox drains. `reloadBlockedPeers` sends the node action itself.
                    .run { [database] send in
                        try await reloadBlockedPeers(database, send)
                    } catch: { error, _ in
                        AppFeature.inbound.error("blocked peers failed to load, node starts with an empty ignore list: \(String(describing: error), privacy: .public)")
                    },
                    // The working set's rows, all in state before `.endpoint(.start)`: an orphaned
                    // `sending` row resends at `interfaceConnected`, and a resend that beat them
                    // would go without the peer's ratchet (a peer enforcing ratchets drops it) or
                    // stamp cost. No network-sized table is read: only the peers of interest.
                    //
                    // The store's expiry first: the library sweeps its in-memory tables on these
                    // cut-offs, nothing bounds the disk copy but this. Then the peers of interest
                    // (every peer the database ties us to, in one read, and the service addresses as
                    // they are now; a failed read leaves the service addresses alone) are recorded,
                    // before their rows land, so the load's delegate admits them. Then one keyed load,
                    // handed to the node a chunk per `.destinationsLoaded` (each requested hash joins
                    // the working set, and the node names every one, found or not, so a scan or tap
                    // waiting across launch is answered). Cut-offs from `\.date` in the capture list:
                    // reading `date.now` inside the closure would capture `self`.
                    .run { [database, destinationStore, services = WorkingSetBuilder.serviceAddresses(state),
                            cutoffs = AppFeature.destinationCutoffs(now: date.now)] send in
                        await destinationStore.expire(cutoffs)
                        var peers = services
                        do {
                            peers.formUnion(try await database.read { try WorkingSetBuilder.storedPeers($0) })
                        } catch {
                            AppFeature.inbound.error("stored peers failed to load, the working set starts with the service addresses: \(String(describing: error), privacy: .public)")
                        }
                        await send(.peersOfInterestLoaded(peers))
                        let hashes = WorkingSetBuilder.hashes(peers).sorted { $0.lexicographicallyPrecedes($1) }
                        guard !hashes.isEmpty else { return }
                        let records = await destinationStore.load(hashes)
                        if records.isEmpty {
                            // The store answers a failed read with no rows, which then reads as
                            // "none stored": every peer of interest starts without its ratchet,
                            // path and stamp cost until it announces again.
                            AppFeature.inbound.error("the destination store answered no rows for \(hashes.count, privacy: .public) peers of interest (a failed read, or none stored): the working set starts without their rows")
                        }
                        var byHash: [Data: DestinationStore.Record] = [:]
                        for record in records { byHash[record.hash] = record }
                        // The library's own chunk, so no launch reduce restores more rows than a
                        // library load does.
                        let chunkSize = Transport.fullTableChunk
                        for start in stride(from: 0, to: hashes.count, by: chunkSize) {
                            let chunk = Array(hashes[start..<min(start + chunkSize, hashes.count)])
                            await send(.node(.client(.endpoint(.transport(.destinationsLoaded(
                                requested: Set(chunk), records: chunk.compactMap { byHash[$0] }))))))
                        }
                    },
                    .merge(
                    // Removals first (`.concatenate`): a departing slot must be gone before
                    // `.start` could dial it. The full tables (relay or node mode) are asked for
                    // right after the start.
                    .concatenate(sync.removals, sync.radios, .send(.node(.client(.endpoint(.start)))), fullTables),
                    pushSyncEffects(state),
                    .send(.push(.appLaunched)),
                    // A failed read still ends the chat list's loading state.
                    .run { [database] send in try await reloadConversations(database, send) }
                        catch: { _, send in await send(.conversationsLoadFailed) },
                    .run { [database] send in try await reloadContactLinks(database, send) },
                    // Unread badge (spec 2026-10-25): the true count replaces the extension's.
                    recomputeBadge(database),
                    // Final review 1 and 5: reconcile profile-photo state with what survived the
                    // last run (a kill, a backup restore) before state gets the rows.
                    .run { [database, avatarStore, myVersion = state.myPhotoVersion, now = date.now] send in
                        try await reconcileProfilePhotosAtLaunch(database, avatarStore, myVersion: myVersion,
                                                                 now: now, send)
                        try await reloadPeerProfiles(database, send)
                    },
                    // The peering settings reach the service node at once. The propagation store is
                    // not read here: only node mode uses it, and node mode reads it once the full
                    // tables are in (`.fullTableLoaded`).
                    .send(.node(.setAutopeer(state.autopeerEnabled))),
                    .send(.node(.setStaticPeers(Self.staticPeerSet(state.staticPeerHexes)))),
                    .run { [database] send in
                        // Restore the router's dedup state. ORDER BY storedAt ASC is load-bearing
                        // (see SeenHashRow): the RingSet evicts at capacity, so oldest-first insertion
                        // keeps the newest 10 000 hashes — supplying them newest-first would do the
                        // opposite and defeat the feature while every test passes.
                        let (seenRows, tidRows): ([SeenHashRow], [DownloadedTransientIdRow]) =
                            try await database.read { db in
                                let seen = try SeenHashRow.all.order(by: \.storedAt).fetchAll(db)
                                let tids = try DownloadedTransientIdRow.all.fetchAll(db)
                                return (seen, tids)
                            }
                        let seenHashes = seenRows.compactMap { Data(hexString: $0.hashHex) }
                        let transientIds = tidRows.compactMap { Data(hexString: $0.transientIdHex) }
                        await send(.rehydrateDedup(seenHashes: seenHashes, downloadedTransientIds: transientIds))
                    },
                    .run { [database, now = date.now.timeIntervalSince1970] send in
                        // Restore the stamp tickets peers gave us, so the first message to such a peer
                        // after a relaunch needs no proof-of-work. Prune BEFORE the read: the library
                        // drops an expired ticket on rehydration but cannot delete the row, so without
                        // this delete it would be re-read and re-skipped at every launch.
                        let rows = try await database.write { db in
                            try TicketRow.where { $0.expires < now }.delete().execute(db)
                            return try TicketRow.all.fetchAll(db)
                        }
                        var outbound: [Data: LXMFNode.Ticket] = [:]
                        for row in rows {
                            guard let hash = Data(hexString: row.destinationHashHex), row.expires.isFinite else { continue }
                            outbound[hash] = LXMFNode.Ticket(ticket: row.ticket,
                                                             expires: Date(timeIntervalSince1970: row.expires))
                        }
                        guard !outbound.isEmpty else { return }
                        await send(.node(.client(.rehydrateTickets(outbound: outbound, inbound: [:], lastDeliveries: [:]))))
                    },
                    .run { [database, attachmentStore, attachmentCacheEvictor, now = date.now] send in
                        // Nothing ran while suspended or dead: purge what fell due and arm the sleeper.
                        try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                    },
                    .run { [database, cutoff = date.now.timeIntervalSince1970 - Reaction.orphanGraceInterval] _ in
                        // Amendment A17: a reaction that arrived after its target was purged has
                        // nothing to attach to. Reactions can also arrive BEFORE their message, so
                        // only orphans older than the grace interval go.
                        try await database.write { try Reaction.pruneOrphans(olderThan: cutoff, $0) }
                    }
                )))

            case .foregrounded:
                // Only re-dial when the TCP socket specifically is down. iOS tears the TCP socket
                // down while suspended, so foreground is when we rebuild it — but a live BLE peer
                // must NOT suppress that: keying on the whole-app `.connected` bool would skip the
                // re-dial whenever any BLE peer held the app "connected", leaving the dead socket
                // unrebuilt (A4). `redialDownNodes` does this per node: a live node's interface is
                // left alone (re-dialling it would tear down its live links on every app switch),
                // every down node is dialed again, and `connection` goes to `.connecting` only when
                // nothing is up AND something will actually dial (amendment A10).
                // Either way, drain the push inbox: packets may have been stashed while suspended.
                // Disappearing messages: the open thread is being looked at again (first view for
                // rows that arrived while suspended), and rows that fell due meanwhile go now.
                state.isForeground = true
                // The re-dial below restarts what a Disconnect stopped, AutoInterface included.
                state.disconnectedByUser = false
                let resumed = state.suspendedSinceForeground
                state.suspendedSinceForeground = false
                let expiryCatchUp = viewOpenThreadEffect(state)
                // Background time is no longer needed, and the background's hold ends with it
                // (amendment A3). A hold for no interface stays: with nothing connected an attempt
                // would only be spent, so the sends wait for the redial's `interfaceConnected`.
                state.heldForBackground = false
                let release = applyOutboundHold(&state)
                state.hubSocketsClosed = false
                // With a fast interface already up, ask the node now (`syncsOnWake`); with none, the
                // redial's `interfaceConnected` syncs.
                let sync = state.syncsOnWake ? propagationSyncEffect(state) : .none
                // A stopped AutoInterface slot starts afresh below; its old notices (a denial among
                // them) go first, so the re-dial's `somethingWillDial` counts it again.
                resetAutoInterfaceNoticesIfStopped(&state)
                let redial = redialDownNodes(&state, restartListener: resumed, reason: .foreground,
                                             stamp: dialStamp)
                // After the re-dial's slot sync, which may have just created the slot. Here, not in
                // `redialDownNodes`: a push wake must not start AutoInterface (spec §8.5).
                let autoStart = autoInterfaceForegroundStart(&state)
                // Back in front: the periodic sync resumes if an interface it rides is still up
                // (a redial's `interfaceConnected` starts it otherwise).
                state.inBackground = false
                let periodicSync = periodicSyncEffect(&state)
                return .merge(redial, autoStart, .send(.push(.drainInbox)), expiryCatchUp,
                              endBackgroundTask(&state), release, sync, periodicSync)

            case .pushWake:
                // A push may say mail is waiting at the node (a "propagated" push), and the Mac app
                // and an iOS app with its socket still up get nothing else from it: a connected
                // interface is not redialed, so no `interfaceConnected` follows. Sync then, as a
                // foreground does (`syncsOnWake`), even during a sync. An active iPhone gets
                // `.propagatedPush` for the same push just before this, so it asks twice per push;
                // ReTiCA folds the second into the first sync's list request when it has not gone out
                // yet, else makes one follow-up sync on the same link.
                let sync = state.syncsOnWake ? propagationSyncEffect(state) : .none
                return .merge(redialDownNodes(&state, restartListener: false, reason: .pushWake, stamp: dialStamp),
                              .send(.push(.drainInbox)), sync)

            case .propagatedPush:
                return propagationSyncEffect(state)

            case let .pushDeviceToken(token):
                return .send(.push(.deviceTokenReceived(token)))

            case let .pushDeviceTokenFailed(reason):
                return .send(.push(.deviceTokenFailed(reason)))

            case let .push(.delegate(.inject(packets))):
                // Transport records a packet hash before it looks for a local destination, so a
                // packet injected before `registerDelivery` would be dropped AND never re-ingested.
                // Until the delivery destination exists (interfaceConnected registers it and then
                // drains again), leave the packets where they are: the drain reads the inbox without
                // emptying it, and an entry goes only once Transport has taken or refused its packet
                // (`pendingPushPackets`). A drain that deleted first lost a pushed message the
                // extension had already proved to the sender (2026-11-17).
                guard state.node.client.deliveryDestinationHash != nil else { return .none }
                // Feed each pushed packet to Transport as the TCP driver would, except that a pushed
                // packet is decrypted with our whole ratchet ring (`.receivedPushed`): this inject
                // usually runs before the hub socket is up, on an interface Transport has not
                // registered, which the socket path would give no deep ratchet scan. Transport
                // dedups on packet hash and decrypts for our delivery destination; LXMFNode proves
                // (a no-op when the interface is down) and routes. A second proof for a packet the
                // extension already proved is dropped by the sender's transport because the receipt
                // is gone. Credit the push node's interface when its slot exists (the hub proved the
                // packet over that socket), else the fallback id.
                let interfaceID = state.pushInjectInterface
                let inbox = state.push.storage.inbox
                var effects: [Effect<Action>] = []
                var malformed: [Data] = []
                for raw in packets {
                    guard let packet = Packet(raw: raw) else { malformed.append(raw); continue }
                    state.pendingPushPackets[packet.packetHash] = raw
                    effects.append(.send(.node(.client(.endpoint(.transport(.receivedPushed(interfaceID, raw)))))))
                }
                if !malformed.isEmpty {
                    // Not a packet at all: Transport would never report it, so it would stay forever.
                    effects.append(.run { [malformed] _ in for raw in malformed { _ = try? inbox.remove(raw) } })
                }
                return .merge(effects)

            case let .node(.client(.endpoint(.transport(.delegate(.received(_, _, packetHash, _)))))):
                // Transport took the packet; LXMFNode's routing follows synchronously. Its inbox
                // entry has done its job.
                return removePushEntry(&state, packetHash: packetHash)

            case let .node(.client(.endpoint(.transport(.delegate(.undecryptable(_, packetHash, interfaceID)))))):
                // Only pushed packets are reported, after a whole-ring attempt: nothing we hold
                // opens it, and keeping it would cost that attempt on every drain for nothing. The
                // extension proved it to the sender already, so the message is lost; say so.
                AppFeature.inbound.error("pushed packet \(String(packetHash.hexString.prefix(12)), privacy: .public) on \(interfaceID.rawValue, privacy: .public) decrypts with no key of ours; dropped")
                return removePushEntry(&state, packetHash: packetHash)

            case let .node(.client(.endpoint(.transport(.delegate(.pushedPacketIgnored(packetHash, _)))))):
                // A pushed packet that is not a message (in practice a link request the hub pushed
                // while someone tried to open a link to us, for a long message or a photo). Its
                // sender gave up on that link long ago and went through the propagation node;
                // Transport did nothing with it. Keeping the entry would replay it on every drain.
                return removePushEntry(&state, packetHash: packetHash)

            case .push(.setHubHex):
                // I3: the child has already reduced `setHubHex` (new hub text, old record forgotten).
                // Enabling first and typing the hub second is the natural order: once the field
                // holds a valid hub and a token is already in hand, register now instead of on the
                // next launch. The child cleared the old record, so the 24-hour rule does not skip it.
                guard state.push.enabled, let token = state.push.deviceToken,
                      let hub = Data(pushHex: state.push.hubHex), hub.count == 16 else { return .none }
                return .send(.push(.deviceTokenReceived(token)))

            case .push(.inboxDrained):
                // Unread badge: the extension counted these pushes; the true count replaces it.
                // Each injected message recomputes again once it is stored.
                return recomputeBadge(database)

            case .push:
                return .none

            case .pushWakeEnded:
                // The wake's hold ran out. Opened meanwhile, the app keeps its connection; still in
                // the background, it closes the socket the wake re-dialled exactly as leaving the
                // screen does (sends in flight borrow background time first), or the push hub keeps
                // writing into it once iOS suspends the process and pushes nothing.
                guard !state.isForeground else { return .none }
                fallthrough

            case .backgrounded:
                // Amendment A5: a message arriving into the open thread from now on is not viewed.
                state.isForeground = false
                // The next foreground restarts the listener (see `suspendedSinceForeground`).
                state.suspendedSinceForeground = true
                // Write the destination rows still in the store's buffer now, not when its flush
                // interval ends: on iOS, applicationDidEnterBackground gives the app ~5 s before the
                // process is suspended, and nothing written in memory survives a kill after that.
                let flushDestinations: Effect<Action> = .run { [destinationStore] _ in
                    await destinationStore.flush()
                }
                // Close the hub socket NOW, while the process still runs. A suspended app's socket
                // stays open from the hub's side (the kernel keeps answering keepalives and ACKing
                // writes), so the push hub keeps writing packets into a socket nobody reads and
                // never goes dormant — no pushes for as long as the socket survives, which on
                // cellular was 2–15 minutes (2026-10-02 hub investigation). A clean FIN makes the
                // hub's interface dormant at once, and `.foregrounded` re-dials on return.
                // Only the TCP clients: BLE peers keep running in the background on their own terms.
                // Amendment A4: with sends in flight, ask for background time instead and close when
                // they settle, the time nearly runs out, or none is granted (`backgroundTaskBegan(nil)`).
                // The effect stays alive until the time runs out, so `onExpire` sends through a live
                // effect; ending the task cancels it.
                // A send still in its hand-over effect counts too (`pendingHandOvers`).
                let nothingInFlight = state.inFlightSends.isEmpty && state.pendingHandOvers == 0
                let closeOrFinishSending: Effect<Action> = nothingInFlight
                    ? closeHubSockets(&state)
                    : .run { [backgroundTask] send in
                        let (expired, expire) = AsyncStream.makeStream(of: Void.self)
                        let id = await backgroundTask.begin { expire.yield() }
                        // Ended while iOS was answering (a later task settled): this grant's `send`
                        // would be dropped, so give it back here or it leaks.
                        if Task.isCancelled {
                            if let id { await backgroundTask.end(id) }
                            return
                        }
                        await send(.backgroundTaskBegan(id))
                        guard id != nil else { return }
                        for await _ in expired {
                            await send(.backgroundTimeExpired)
                            return
                        }
                    }
                    .cancellable(id: CancelID.backgroundTask)
                // Save the ring again: a save that failed after a rotation (`.ratchetsChanged`) is
                // otherwise retried only by the next rotation, up to 30 minutes later, and a kill
                // before then loses a key the announce already published. In the reducer, as the
                // rotation's own save is, so the two can't be written out of order.
                saveOwnRatchetRing(state)
                // No periodic sync in the background: the sockets close, and a push wake syncs.
                state.inBackground = true
                let periodicSync = periodicSyncEffect(&state)
                return .merge(
                    periodicSync,
                    flushDestinations,
                    closeOrFinishSending,
                    // iOS only: AutoInterface has no background mode (spec 2026-11-10 §8.5).
                    autoInterfaceBackgroundStop(state),
                    // File storage writes a second after the last edit; write the drafts now, in
                    // case the process is suspended and killed before that second passes.
                    .run { [drafts = state.$drafts] _ in try await drafts.save() }
                )

            case let .activityChanged(isActive):
                // macOS port: no socket close, flush or re-dial here (see the action's doc). Going
                // inactive only stops arrivals into the open thread counting as viewed (A5) and
                // lets "Message not sent" post for it; coming back is the open thread's first view,
                // as on `.foregrounded`.
                let wasForeground = state.isForeground
                state.isForeground = isActive
                return isActive && !wasForeground ? viewOpenThreadEffect(state) : .none

            case .terminating:
                // The Mac app is quitting: what `.backgrounded` saves, without its iOS-only parts
                // (background time, closing the hub sockets, AutoInterface, the periodic sync). The
                // app target waits for these writes before letting the process end.
                saveOwnRatchetRing(state)
                return .merge(
                    .run { [destinationStore] _ in await destinationStore.flush() },
                    .run { [drafts = state.$drafts] _ in try await drafts.save() }
                )

            case let .backgroundTaskBegan(id):
                // A grant replacing one still held gives the old one back. Only its `end`: the
                // begin effect that sent this one shares the cancel ID and must keep running.
                var replaced: Effect<Action> = .none
                if let held = state.backgroundTaskID, held != id {
                    replaced = .run { [backgroundTask] _ in await backgroundTask.end(held) }
                }
                state.backgroundTaskID = id
                // Foregrounded before iOS answered: the time is not needed and the sockets stay open.
                if state.isForeground { return .merge(replaced, endBackgroundTask(&state)) }
                // None granted, or the last send settled while asking: close now, as with nothing
                // in flight.
                guard id != nil, !state.inFlightSends.isEmpty || state.pendingHandOvers > 0 else {
                    let close = closeHubSockets(&state)
                    return .merge(replaced, close, endBackgroundTask(&state))
                }
                // Hold and close early, while the process certainly still runs: by the time iOS's
                // expiry handler has ended the task, a close sent from the reducer usually lands
                // after suspension, leaving the hub writing into a socket nobody reads.
                return .merge(replaced, .run { [backgroundTask, clock] send in
                    let deadline = AppFeature.backgroundDeadline(remaining: await backgroundTask.remaining())
                    try await clock.sleep(for: .seconds(deadline))
                    await send(.backgroundTimeExpired)
                }
                .cancellable(id: CancelID.backgroundDeadline, cancelInFlight: true))

            case .backgroundTimeExpired:
                // Sent by the early deadline and, as a backstop, by iOS's expiry: whichever comes
                // second finds no task held.
                guard state.backgroundTaskID != nil else { return .none }
                // Hold FIRST: ReTiCA's hold protects an attempt only if it is already on when the
                // link-closed events of the closing sockets reach the router (`holdOutbound` doc).
                state.heldForBackground = true
                let hold = applyOutboundHold(&state)
                let close = closeHubSockets(&state)
                return .concatenate(hold, close, endBackgroundTask(&state))

            case .handOverEnded:
                // Sent after the hand-over's `sendMessage`, so its hash is already in flight; a
                // hand-over that threw sent nothing and may have been the last thing in flight.
                state.pendingHandOvers = max(0, state.pendingHandOvers - 1)
                return finishSendingInBackground(&state)

            case let .orphansRehashed(rehashed):
                if let target = state.replyTarget, let newHash = rehashed[target.messageHash] {
                    state.replyTarget?.messageHash = newHash
                }
                return .none

            case .orphanResendFailed:
                state.orphansResent = false
                return .none

            case .connectTapped:
                // Never while the radio picker is open (spec 2026-10-16 §7 lane E): `.endpoint(.start)`
                // would restart a BLE interface the picker paused and take FCB's one scan from it.
                // The Connect button sits behind the sheet; the tap is dropped, not deferred.
                guard state.radioPicker == nil else { return .none }
                // An explicit Connect retries a MeshCore radio that failed on policy (the user may
                // have freed a slot or updated it): `.endpoint(.start)` below restarts it. This
                // drains the radio's queue, which Settings' `requiredWarning` covers.
                state.meshCorePolicyFailed = false
                state.meshCoreChannelKnownAbsent = false
                // The same for an RNode the user may have fixed (paired it, updated it, changed the
                // settings): `.endpoint(.start)` below restarts it.
                state.rnodeNeedsUserAction = false
                state.disconnectedByUser = false
                // `.endpoint(.start)` below starts a stopped AutoInterface slot afresh, and the new
                // session reports again (a denial too, so it may count toward dialing once more).
                resetAutoInterfaceNoticesIfStopped(&state)
                // Amendment A10 (final-review M1): only show "Connecting…" when something will
                // actually dial.
                if state.somethingWillDial {
                    state.connection = .connecting
                }
                let sync = syncEndpointNodes(&state)
                // `.start` dials every node, a live one too.
                recordDials(Self.startDialIDs(state), .settings, &state)
                return .merge(
                    .concatenate(sync.removals, sync.radios, .send(.node(.client(.endpoint(.start))))),
                    heldPushSyncEffects(state)
                )

            case .disconnectTapped:
                state.connection = .disconnected
                // Turning AutoInterface on now creates the slot but leaves it stopped.
                state.disconnectedByUser = true
                // A radio swap that finishes after this leaves the new radio stopped.
                state.meshtasticSwap?.startNext = false
                state.meshCoreSwap?.startNext = false
                state.rnodeSwap?.startNext = false
                return .send(.node(.client(.endpoint(.stop))))

            case let .radioConnectTapped(kind):
                // Dropped under the radio picker, as Connect is: the button sits behind the sheet.
                guard state.radioPicker == nil else { return .none }
                return connectRadio(kind, &state)

            case let .node(.client(.endpoint(.transport(.interfaceConnected(interfaceID, _))))):
                // Per-interface tracking (A4): record WHICH interface came up. TCP client, each
                // accepted server connection, and each BLE peer all surface here with a distinct
                // InterfaceID. The app is `.connected` while any interface is up.
                if state.connectedInterfaces.isEmpty { state.connectedSince = date.now }
                state.connectedInterfaces.insert(interfaceID)
                state.connection = .connected
                // Admit to the Send gate (`reachablePeers`) every peer of interest whose persisted path
                // is now usable (interface just registered).
                // The Transport Scope has already run (child reducers reduce before this Reduce body — see the
                // pathLearned comment), so `endpoint.interfaces` already contains the new interface here.
                Self.seedReachablePeers(&state)
                // setDisplayName must come BEFORE registerDelivery so the registration announce
                // carries the name (registerDelivery packs LXMFAnnounceData from state.displayName
                // at call time; TCA processes .send effects in FIFO order).
                // An empty display name sends nil, not "": LXMFAnnounceData.pack encodes a non-nil name
                // as msgpack bin, so "" would advertise a zero-length name. Reference's
                // display_name_from_app_data (LXMF.py:165) strips and returns it — showing an empty
                // label rather than no label in Sideband/NomadNet. nil is the correct "no name" signal.
                // A WHITESPACE-ONLY name is empty for this purpose: nothing on the emit path trims
                // (`LXMFAnnounceData.pack` bins the bytes as given), and the receiver's strip turns
                // "   " into exactly the empty label this rule exists to prevent. Trimmed here too,
                // not just in the setter, so a whitespace-only name persisted by an older build
                // still announces as nil.
                let launchName = state.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let alreadyRegistered = state.node.client.deliveryDestinationHash != nil
                // The app deliberately does not enable ticket issuing (`.setIssueTickets` stays at its
                // default, off): it advertises no stamp cost of its own (`stampCost: nil` below), so a
                // ticket from it would save a peer nothing. It only remembers tickets peers give it
                // (`TicketRow`).
                // Ruling R9's consent for quiet announces goes first: the announce below is governed
                // (`LXMFNode.fullAnnounceMinInterval`) and reads it.
                var effects: [Effect<Action>] = state.quietAnnounceConsentActions().map { .send(.node(.client($0))) }
                effects += [
                    .send(.node(.client(.setDisplayName(launchName.isEmpty ? nil : launchName, stampCost: nil)))),
                    // Contract 4 (spec 2026-10-16): only the FIRST interface registers the delivery
                    // destination, which announces on whatever is up then. Every later interface-up
                    // re-announces on THAT interface only, so a radio coming up never re-broadcasts
                    // on every other interface and a TCP reconnect never puts an announce on the radio.
                    // Both are governed by the library: a full announce (flooded by the hub) at most
                    // once per interface per 30 minutes, and, where ruling R9 allows it, a quiet one
                    // in between, which re-points the hub to this connection and goes no further.
                    alreadyRegistered
                        ? .send(.node(.client(.announceDeliveryOnInterface(interfaceID))))
                        : .send(.node(.client(.registerDelivery))),
                    // C1: Transport records a packet hash before it looks for a local destination,
                    // so any packet the inject arm had to stash (no delivery destination yet) must
                    // be re-drained now that a delivery destination exists (registered on the first
                    // interface-up, re-announced on later ones). Idempotent —
                    // the inbox is usually already empty.
                    .send(.push(.drainInbox)),
                    // Answer peers' /publicKey requests (the app's requestResponder dependency
                    // supplies the key). Idempotent — re-registering on reconnect is harmless.
                    .send(.node(.client(.endpoint(
                        .registerRequestHandler(path: AppFeature.publicKeyRequestPath, policy: .all))))),
                ]
                // Amendment A3: an interface is back, so held retries resume from where they stood,
                // whichever reason held them. After Transport registered the interface (the child
                // reducers ran first), so the release's resends have it to go out on.
                state.hubSocketsClosed = false
                state.heldForBackground = false
                state.heldForNoInterface = false
                effects.append(applyOutboundHold(&state))
                // Group copies waiting on members whose persisted path just became usable. On the
                // first interface of a launch, the previous run's orphans go first: their group
                // copies go back to waiting, so this same dispatch sends them to reachable members.
                let groupDispatch = groupDispatchEffect(state, members: state.reachablePeers.flatSet)
                if let launchedAt = state.launchedAt, !state.orphansResent {
                    state.orphansResent = true
                    // Reserved like `sendTapped`'s send, until the rebuilt orphans are handed over.
                    state.pendingHandOvers += 1
                    effects.append(.concatenate(resendOrphansEffect(state, launchedAt: launchedAt), groupDispatch))
                } else {
                    effects.append(groupDispatch)
                }
                // I1: a registration the push feature asked for before the hub socket was up is
                // resumed now — only for the push node's interface (the hub sits behind it), and
                // only after registerDelivery/the announce above, so the hub sees the registration
                // once this device is actually reachable.
                if interfaceID == state.pushNode?.interfaceID,
                   let pending = state.pendingPushRegistration {
                    state.pendingPushRegistration = nil
                    effects.append(.send(.push(.delegate(.sendRegistration(
                        hub: pending.hub, path: pending.path, data: pending.data)))))
                }
                if let pn = Data(hexString: state.effectivePropagationNodeHex), pn.count == 16 {
                    effects.append(.send(.node(.client(.setPropagationNode(destinationHash: pn)))))
                    // A TCP client's connect always; another kind once per `connectSyncWindow`.
                    if state.interfaceConnectSyncs(interfaceID, now: date.now) {
                        effects.append(.send(.node(.client(.syncFromPropagationNode))))
                    }
                }
                // Not before the full tables nor the propagation store's read: `.fullTableLoaded`
                // and the rehydrate chain send it themselves if an interface is already up by then,
                // so exactly one of the paths fires.
                if state.nodeModeEnabled && !state.awaitingPeeringRehydrate && !state.awaitingFullTables {
                    effects.append(.send(.node(.setNodeMode(true))))
                }
                // Re-apply a persisted relay-mode setting so the node relays again after relaunch.
                // Idempotent — setTransportIdentity/setRecursivePathRequests just overwrite the same
                // shared Transport state on every reconnect. See `.setRelayMode`. Not before the
                // full tables: `.fullTableLoaded` enables it then.
                if state.relayEnabled && !state.awaitingFullTables {
                    effects.append(.send(.node(.client(.endpoint(.enableRelay(state.identity))))))
                    effects.append(.send(.node(.client(.endpoint(.transport(.setRecursivePathRequests(true)))))))
                }
                // The connect synced just now (above); the timer's first tick is an interval later.
                effects.append(periodicSyncEffect(&state))
                return .merge(effects)

            case let .node(.client(.endpoint(.transport(.interfaceDisconnected(interfaceID))))):
                // Per-interface tracking (A4): only THIS interface went away. The app stays
                // `.connected` as long as another interface remains — so one BLE peer dropping no
                // longer marks the whole app offline while TCP is healthy. Only when the set empties
                // (the last interface departed) does the app become `.disconnected`.
                let departed = state.connectedInterfaces.remove(interfaceID) != nil
                state.connection = state.connectedInterfaces.isEmpty ? .disconnected : .connected
                if state.connectedInterfaces.isEmpty { state.connectedSince = nil }
                // The last interface of any kind gone: hold outbound until one connects, in the
                // foreground too. Nothing can carry an attempt now, and spending them would end a
                // message "stored" or "failed" during an outage the redial is about to end. The
                // copy already on its way to the node (armed at the third attempt) is held too.
                // Only on a real departure, so a stray report before any connect holds nothing.
                if departed, state.connectedInterfaces.isEmpty { state.heldForNoInterface = true }
                let hold = applyOutboundHold(&state)
                // The last TCP or Auto interface gone: no periodic sync over what is left.
                let periodicSync = Effect.merge(hold, periodicSyncEffect(&state))
                // A radio going away re-announces us on every TCP interface still up. Peers that
                // heard our radio-up announce route to us over the radio; a newer announce over TCP
                // moves them off it now, instead of after a failed send. TCP and BLE departures
                // announce nothing: a TCP blip comes back and re-announces on its own interface-up,
                // and BLE sessions come and go per peer. Throttled, so a radio flapping at the edge
                // of range does not trip a hub's announce rate limit.
                //
                // FULL, not governed: those peers are beyond the hub, and a quiet announce stops
                // at the hub. So it ignores the governor's 30-minute interval and the quiet-announce
                // consent; the library still holds it to the next second when one of ours already
                // went out in this one, and records it as that interface's last full announce. The
                // throttle above bounds it at six an hour, and only while a radio flaps.
                let now = date.now
                guard state.node.client.deliveryDestinationHash != nil else { return periodicSync }
                let targets = AppFeature.radioDownAnnounceTargets(departing: interfaceID,
                                                                  connected: state.connectedInterfaces,
                                                                  lastAnnounceAt: state.lastRadioDownAnnounceAt,
                                                                  now: now)
                guard !targets.isEmpty else { return periodicSync }
                state.lastRadioDownAnnounceAt = now
                return .merge(targets.map { .send(.node(.client(.announceDeliveryFullOnInterface($0)))) } + [periodicSync])

            case let .node(.client(.endpoint(.ble(.delegate(.adapterUnavailable(cause)))))):
                // A5: the BLE adapter is terminally unavailable. Map the cause to a user-facing alert.
                // Only terminal causes arrive here (the library keeps transient ones on its retry
                // loop), so poweredOff/other are defensively ignored rather than shown as a fault.
                switch cause {
                case .unauthorized:       state.bluetoothAlert = .permissionDenied
                case .unsupported:        state.bluetoothAlert = .unsupported
                case .poweredOff, .other: break
                }
                return .none

            case let .node(.client(.endpoint(.auto(.interface(.delegate(delegate)))))):
                // AutoInterface's hatch-only signals (spec 2026-11-10 §6). The endpoint has already
                // registered or deregistered the peer (child reducers run first).
                return reduceAutoInterfaceDelegate(delegate, &state, network: networkPath.current())

            case .node(.client(.endpoint(.auto(.interface(.driverStopped))))):
                // A `.removeAuto` may have just finished (the container dropped the slot).
                return autoInterfaceRemovalFinished(&state)

            case .localNetworkAlertDismissed:
                state.localNetworkAlert = nil
                return .none

            case let .openConversation(peerHex):
                state.openPeerHex = peerHex
                state.loadDraft(peerHex)
                state.chatVisible = true
                state.openConversationKind = .peer
                state.openGroup = nil
                state.openGroupMembers = []
                state.deliveriesByMessageId = [:]
                // The new thread's timer is unknown until `conversationExpiryLoaded` (A16).
                state.openConversationExpiryLoaded = false
                // Review fix: a target from the previous conversation must not survive the switch —
                // it would point at a message the new thread doesn't even contain.
                state.replyTarget = nil
                // Neither may a pending attachment, nor its preparation still in flight.
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                return .merge(
                    // The peer matters now: watched before the path request below goes out.
                    .send(.watchPeers([peerHex])),
                    .cancel(id: CancelID.attachmentPreparation),
                    .run { [database, attachmentStore, attachmentCacheEvictor, now = date.now] send in
                        // First view (spec §3): stamp before the load so the rows arrive stamped.
                        _ = try await stampViewed(database, peerHex, now: now)
                        try await markConversationRead(peerHex, at: now, database)
                        try await reloadThread(database, peerHex, send)
                        try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                    },
                    // After a relaunch a conversation peer may have no path (session-only gate, none
                    // persisted or it expired): ask for one instead of leaving Send disabled until
                    // the peer happens to re-announce.
                    state.pathRequestIfUnreachable(peerHex),
                    // The chat is open now, so its "Message not sent" has been seen.
                    withdrawSendFailedNotice(peerHex)
                )

            case .closeConversation:
                state.openPeerHex = nil
                state.chatVisible = false
                state.threadMessages = []
                state.setThreadReactionRows([])
                state.attachmentsByMessageId = [:]
                state.openConversationKind = .peer
                state.openGroup = nil
                state.openGroupMembers = []
                state.deliveriesByMessageId = [:]
                state.openConversationExpiry = nil
                state.openConversationExpiryLoaded = false
                state.draft = ""
                state.replyTarget = nil
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                return .cancel(id: CancelID.attachmentPreparation)

            case let .deleteConversation(key, isGroup):
                // The draft goes with the conversation; the open thread, if it is this one, closes
                // (which also empties the composer without saving it back).
                state.$drafts.withLock { $0[key] = nil }
                return .merge(
                    state.openPeerHex == key ? .send(.closeConversation) : .none,
                    .run { [database, attachmentStore, attachmentCacheEvictor,
                            services = WorkingSetBuilder.serviceAddresses(state)] send in
                        let result = try await ConversationDeletion.run(
                            database, attachmentStore: attachmentStore, key: key, isGroup: isGroup)
                        for hash in result.inFlightHashes {
                            await send(.node(.client(.cancelOutbound(messageHash: hash))))
                        }
                        if !result.deletedAttachmentIds.isEmpty {
                            await attachmentCacheEvictor.evict(result.deletedAttachmentIds)
                        }
                        // Unread badge: the read marker goes too, so a conversation that restarts
                        // is unread throughout, and the deleted messages leave the count.
                        try await database.write { try ConversationRead.delete(key, $0) }
                        // A one-to-one chat may have been the peer's last tie: they leave the working
                        // set only when nothing else stored ties them (a group, a contact link, a
                        // ticket, an unverified message) and they are no service address. Deleting a
                        // group unwatches nobody until the next launch.
                        if !isGroup {
                            let peer = key.lowercased()
                            let stored = try await database.read { try WorkingSetBuilder.storedPeers($0) }
                            if !stored.contains(peer), !services.contains(peer) {
                                await send(.unwatchPeer(peer))
                            }
                        }
                        try await refreshBadge(database)
                        try await reloadConversations(database, send)
                    }
                )

            case let .openGroupConversation(groupHex):
                guard let data = Data(hexString: groupHex), data.count == GroupWire.idLength else { return .none }
                state.openPeerHex = groupHex
                state.loadDraft(groupHex)
                state.openConversationKind = .group
                state.chatVisible = true
                state.openGroup = nil
                state.openGroupMembers = []
                state.deliveriesByMessageId = [:]
                state.openConversationExpiryLoaded = false
                state.replyTarget = nil
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                // No first-view stamp and no purge: timers are one-to-one only in v1.
                return .merge(
                    .cancel(id: CancelID.attachmentPreparation),
                    .run { [database, now = date.now] send in
                        try await markConversationRead(groupHex, at: now, database)
                        try await reloadThread(database, groupHex, send)
                    },
                    withdrawSendFailedNotice(groupHex)
                )

            case let .groupLoaded(groupHex, group, members, deliveries):
                // Guarded like reactions and attachments: a late load for a thread the user has
                // left must not label the next conversation with the previous group.
                guard groupHex == state.openPeerHex else { return .none }
                // Spec §3: the paths are asked for once per open, not on every reload (final review I1).
                let firstLoad = state.openGroup == nil
                state.openGroup = group
                state.openGroupMembers = members.sorted { $0.memberHex < $1.memberHex }
                state.deliveriesByMessageId = GroupDelivery.byMessageId(deliveries)
                guard group != nil, firstLoad else { return .none }
                // Spec §3: a group thread asks for the paths of the members it cannot reach, so
                // the Send gate unlocks when they answer (the one-to-one open does the same).
                // Its members matter now: watched before those path requests go out.
                let watch: Effect<Action> = .send(.watchPeers(Set(state.openGroupOthers)))
                return .merge([watch] + state.openGroupOthers.map { state.pathRequestIfUnreachable($0) })

            case let .createGroup(name, members):
                let trimmedName = GroupWire.trimName(name)
                let me = state.myAddressHex
                let others = Set(members.map { $0.lowercased() }.filter { isValidPeerAddress($0) && $0 != me })
                guard !trimmedName.isEmpty, !others.isEmpty, others.count + 1 <= GroupWire.maxMembers else { return .none }
                let groupHex = GroupWire.randomId().hexString
                let now = date.now
                let group = ChatGroup(groupHex: groupHex, name: trimmedName, creatorHex: me, revision: 1,
                                      state: GroupState.active, updatedAt: now)
                let roster = others.union([me]).sorted()
                let line = Self.groupEventRow(groupHex: groupHex, me: me, body: GroupEventText.created(name: trimmedName),
                                              control: GroupControl.roster, now: now)
                let deliveries = others.sorted().map { GroupDelivery.waiting(messageId: line.id, memberHex: $0) }
                // Open the new group as `startConversation` opens a peer.
                state.openPeerHex = groupHex
                state.loadDraft(groupHex)
                state.openConversationKind = .group
                state.chatVisible = true
                state.openGroup = group
                state.openGroupMembers = roster.map { GroupMember(groupHex: groupHex, memberHex: $0) }
                state.deliveriesByMessageId = [:]
                state.openConversationExpiryLoaded = false
                state.replyTarget = nil
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                let reachable = others.filter { state.reachablePeers.contains($0) }
                let identity = state.identity
                let myName = state.myName
                let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
                // Spec §3: members with no path get a request now; their copies wait.
                let unreached = others.subtracting(reachable)
                let pathRequests = unreached.map { state.pathRequestIfUnreachable($0) }
                let myVersion = state.myPhotoVersion
                let myWireName = state.myWireName
                let imageAllowed = state.profilePhotoMayRide
                let avatarStore = self.avatarStore
                let signalsDirectory = senderDirectoryWriter.isEnabled
                state.pendingHandOvers += 1
                let write: Effect<Action> = .run { [database] send in
                    try await handingOver(send) {
                        try await database.write { db in
                            try ChatGroup.upsert(group, db)
                            try GroupMember.replace(groupHex, with: roster, db)
                            try Message.insert { line }.execute(db)
                            for delivery in deliveries { try GroupDelivery.insert { delivery }.execute(db) }
                            try GroupDelivery.refreshDerivedStatus(messageId: line.id, db)
                        }
                        // Right after the commit, so a failed dispatch below can't lose it.
                        if signalsDirectory { await send(.senderDirectoryGroupsChanged) }
                        _ = try await dispatchWaitingGroupCopies(database, members: reachable, identity: identity,
                                                                 myName: myName, fallbackToPropagation: fallbackToPropagation,
                                                                 now: now, myVersion: myVersion, myWireName: myWireName,
                                                                 myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(),
                                                                 imageAllowed: imageAllowed, send)
                        // Members unreachable at the reduce may have become reachable meanwhile
                        // (their rows loaded, so no `.pathLearned` will come): theirs go now.
                        if !unreached.isEmpty {
                            await send(._dispatchCommittedGroupCopies(groupHex: groupHex, members: unreached))
                        }
                    }
                    try await reloadThread(database, groupHex, send)
                    try await reloadConversations(database, send)
                }
                // The members matter now: watched before their path requests go out.
                return .merge([.send(.watchPeers(others))] + pathRequests
                              + [.cancel(id: CancelID.attachmentPreparation), write])

            case let .addGroupMembers(hexes):
                guard let group = state.openGroup, state.isOpenGroupCreator, group.state == GroupState.active else { return .none }
                let current = Set(state.openGroupMembers.map(\.memberHex))
                let added = Set(hexes.map { $0.lowercased() }.filter { isValidPeerAddress($0) }).subtracting(current)
                guard !added.isEmpty, current.count + added.count <= GroupWire.maxMembers else { return .none }
                let who = added.sorted().map { state.groupMemberName($0) }.joined(separator: ", ")
                let groupHex = group.groupHex
                let recipients = current.union(added).subtracting([state.myAddressHex])
                // The added members matter now: watched before `groupChange`'s path requests go out.
                let watch: Effect<Action> = .send(.watchPeers(added.subtracting([state.myAddressHex])))
                let change = groupChange(&state, groupHex: groupHex, line: GroupEventText.added(by: GroupEventText.you, who: who),
                                         control: GroupControl.roster, recipients: recipients) { group, db in
                    group.revision += 1
                    let members = try GroupMember.members(of: groupHex, db)
                    try GroupMember.replace(groupHex, with: members + Array(added), db)
                }
                return .merge(watch, change)

            case let .removeGroupMember(hex):
                guard let group = state.openGroup, state.isOpenGroupCreator, group.state == GroupState.active,
                      hex != state.myAddressHex, state.openGroupMembers.contains(where: { $0.memberHex == hex })
                else { return .none }
                let groupHex = group.groupHex
                let line = GroupEventText.removed(by: GroupEventText.you, who: state.groupMemberName(hex))
                let recipients = Set(state.openGroupOthers)
                return groupChange(&state, groupHex: groupHex, line: line,
                                   control: GroupControl.roster, recipients: recipients) { group, db in
                    group.revision += 1
                    try GroupMember.where { $0.groupHex.eq(groupHex) && $0.memberHex.eq(hex) }.delete().execute(db)
                }

            case let .renameGroup(name):
                let trimmed = GroupWire.trimName(name)
                guard let group = state.openGroup, state.isOpenGroupCreator, group.state == GroupState.active,
                      !trimmed.isEmpty, trimmed != group.name
                else { return .none }
                let recipients = Set(state.openGroupOthers)
                return groupChange(&state, groupHex: group.groupHex,
                                   line: GroupEventText.renamed(by: GroupEventText.you, to: trimmed),
                                   control: GroupControl.roster, recipients: recipients) { group, _ in
                    group.revision += 1
                    group.name = trimmed
                }

            case .deleteGroup:
                guard let group = state.openGroup, state.isOpenGroupCreator, group.state == GroupState.active else { return .none }
                let groupHex = group.groupHex
                let recipients = Set(state.openGroupOthers)
                return groupChange(&state, groupHex: groupHex, line: GroupEventText.deleted(by: GroupEventText.you),
                                   control: GroupControl.roster, recipients: recipients) { group, db in
                    group.revision += 1
                    group.state = GroupState.dissolved
                    try GroupMember.replace(groupHex, with: [], db)
                }

            case .leaveGroup:
                // An invited group is declined, not left.
                guard let group = state.openGroup, !state.isOpenGroupCreator, group.state == GroupState.active else { return .none }
                let groupHex = group.groupHex
                let me = state.myAddressHex
                let recipients = Set(state.openGroupOthers)
                return groupChange(&state, groupHex: groupHex, line: GroupEventText.left(who: GroupEventText.you),
                                   control: GroupControl.leave, recipients: recipients) { group, db in
                    group.state = GroupState.left
                    try GroupMember.where { $0.groupHex.eq(groupHex) && $0.memberHex.eq(me) }.delete().execute(db)
                }

            case .acceptInvite:
                guard let group = state.openGroup, group.state == GroupState.invited else { return .none }
                let groupHex = group.groupHex
                return .run { [database] send in
                    try await database.write { db in
                        guard var stored = try ChatGroup.fetch(groupHex, db) else { return }
                        stored.state = GroupState.active
                        // `updatedAt` is left alone: it marks roster changes (an applied wire
                        // roster, a creator-side leave, a local edit), which the late-leave guard
                        // in `UnverifiedRecheck.applyGroupFields` compares a leave's arrival with.
                        // Accepting changes no roster.
                        try ChatGroup.upsert(stored, db)
                    }
                    try await reloadThread(database, groupHex, send)
                    try await reloadConversations(database, send)
                }

            case .declineInvite:
                guard let group = state.openGroup, group.state == GroupState.invited else { return .none }
                let groupHex = group.groupHex
                let me = state.myAddressHex
                return groupChange(&state, groupHex: groupHex, line: GroupEventText.declined(),
                                   control: GroupControl.leave, recipients: [group.creatorHex]) { group, db in
                    group.state = GroupState.left
                    try GroupMember.where { $0.groupHex.eq(groupHex) && $0.memberHex.eq(me) }.delete().execute(db)
                }

            case let .groupRosterChanged(groupHex):
                // The waiting rows were written inside the receive; the unreachable members get
                // their copy when their path is learned (Task 5's hook). Only this group's rows go.
                // The roster's members and creator matter now (read from the database, where the
                // receive wrote them).
                let watch: Effect<Action> = .run { [database, me = state.myAddressHex] send in
                    try await watchGroupPeers(database, groupHex: groupHex, me: me, send)
                }
                return .merge(watch, groupDispatchEffect(state, members: state.reachablePeers.flatSet, groupHex: groupHex))

            case .senderDirectoryGroupsChanged, .senderDirectoryWriteDue, .senderDirectoryMembersLoaded:
                // Handled in `SenderDirectoryReducer`.
                return .none

            case let .scannedContactKey(contact):
                guard let hash = Data(hexString: contact.addressHex), hash.count == 16 else { return .none }
                let hex = hash.hexString
                // The peer matters now.
                let watch: Effect<Action> = .send(.watchPeers([hex]))
                // Saved only against the peer's rows: until they are loaded the transport cannot say
                // whether a key (with its ratchet and app data) is already stored, so the scan waits
                // for the load (`.destinationsLoaded`).
                guard state.node.client.endpoint.transport.rowsLoaded(for: hash) else {
                    guard contact.publicKey != nil else { return watch }
                    var awaiting = state.scannedKeysAwaitingLoad
                    awaiting[hex] = contact
                    state.scannedKeysAwaitingLoad = awaiting
                    return watch
                }
                return .merge(watch, saveScannedKey(state, contact))

            case let .linkOpened(url):
                guard let contact = MessageLinks.openedContact(url, ownAddress: state.myAddressHex) else { return .none }
                let open: Effect<Action> = .send(.startConversation(contact.addressHex))
                guard contact.publicKey != nil else { return open }
                return .concatenate(.send(.scannedContactKey(contact)), open)

            case let .startConversation(hex):
                guard let data = Data(hexString: hex), data.count == 16 else { return .none }
                state.openPeerHex = hex
                state.loadDraft(hex)
                state.chatVisible = true
                state.openConversationKind = .peer
                state.openGroup = nil
                state.openGroupMembers = []
                state.deliveriesByMessageId = [:]
                state.openConversationExpiryLoaded = false
                // Review fix: same as `openConversation` — clear any stale target from before.
                state.replyTarget = nil
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                return .merge(
                    // The peer matters now: watched before the path request below goes out.
                    .send(.watchPeers([hex])),
                    .cancel(id: CancelID.attachmentPreparation),
                    .run { [database, attachmentStore, attachmentCacheEvictor, now = date.now] send in
                        // First view (spec §3): stamp before the load so the rows arrive stamped.
                        _ = try await stampViewed(database, hex, now: now)
                        try await markConversationRead(hex, at: now, database)
                        try await reloadThread(database, hex, send)
                        try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                    },
                    state.pathRequestIfUnreachable(hex),
                    withdrawSendFailedNotice(hex)
                )

            case .chatAppeared:
                // The chat is on screen: what arrived while it was not is viewed now (A11).
                state.chatVisible = true
                return viewOpenThreadEffect(state)

            case .chatDisappeared:
                state.chatVisible = false
                return .none

            case .sendTapped:
                if state.openConversationKind == .group { return sendGroupPost(&state) }
                let text = state.draft
                let pending = state.pendingAttachment
                // Text or an attachment, not while a pick is still being prepared.
                guard !text.isEmpty || pending != nil,
                      !state.attachmentPreparing,
                      let peerHex = state.openPeerHex,
                      !state.isBlocked(peerHex),            // spec 2026-10-15 §2: no sends to a blocked peer
                      let peer = Data(hexString: peerHex) else { return .none }
                // A reply carries the original's full hash and a trimmed quote in the standard LXMF
                // fields 0x30 / 0x31. The quote is trimmed once, and the same string goes on the wire
                // and in the row. A target whose hash does not decode is sent as a plain message.
                var replyTo: Data? = nil
                var replyToHash: String? = nil
                var replyQuote: String? = nil
                if let target = state.replyTarget,
                   let targetHash = Data(hexString: target.messageHash), !targetHash.isEmpty {
                    let quote = ReplyWire.trimQuote(target.body)
                    replyTo = targetHash
                    replyToHash = target.messageHash
                    // Review fix: an empty trimmed quote (a whitespace-only original) is stored as
                    // nil, matching the wire, which now omits 0x31 for an empty quote too.
                    replyQuote = quote.isEmpty ? nil : quote
                }
                // Disappearing messages (spec §3 "Sending"): the field rides last, and the sender's
                // copy is stamped at send. The receiving side stamps on first view instead. Until
                // the thread's setting has loaded, the value in state is only "unknown", so the
                // effect reads the database instead (amendment A16); once loaded, state wins, since a
                // pick in `expirySelected` reaches state before its database write lands.
                let knownExpiry: Int?? = state.openConversationExpiryLoaded ? .some(state.openConversationExpiry) : nil
                let identity = state.identity
                let now = date.now
                let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
                let attachmentStore = self.attachmentStore
                let attachmentCacheEvictor = self.attachmentCacheEvictor
                // My profile photo (spec 2026-10-19): the plan is built in the effect from the
                // peer's delivery row; the image rides only off the slow radio path.
                let myVersion = state.myPhotoVersion
                let myWireName = state.myWireName
                let imageAllowed = state.profilePhotoMayRide
                let avatarStore = self.avatarStore
                state.draft = ""
                state.saveDraft(now: now)
                state.replyTarget = nil
                state.pendingAttachment = nil
                state.attachmentError = nil
                // Reserved now, handed over at the end of the effect: a `.backgrounded` in between
                // still finds it in flight. Every path below ends it exactly once.
                state.pendingHandOvers += 1
                // The guard above refuses while preparing, so nothing should be in flight here;
                // cancelling anyway means no late result can land on the emptied composer.
                guard let pending else {
                    return .merge(
                        .cancel(id: CancelID.attachmentPreparation),
                        .run { [database, replyTo, replyToHash, replyQuote] send in
                            let msg: LXMessage
                            let expiry: Int?
                            do {
                                expiry = try await resolveExpiry(knownExpiry, peerHex: peerHex, database)
                                let plan = try await profilePhotoPlan(database, avatarStore, peerHex: peerHex,
                                                                      myVersion: myVersion, imageAllowed: imageAllowed)
                                let namePlan = try await profileNamePlan(database, peerHex: peerHex, myWireName: myWireName)
                                let (built, row) = Self.outgoing(
                                    identity: identity, peer: peer, peerHex: peerHex, text: text, now: now,
                                    fields: Self.outgoingFields(attachment: nil, replyTo: replyTo, replyQuote: replyQuote,
                                                                expirySeconds: expiry, photo: plan, name: namePlan.fields),
                                    replyToHash: replyToHash, replyQuote: replyQuote,
                                    expirySeconds: expiry,
                                    expiresAt: expiry.map { now.addingTimeInterval(TimeInterval($0)) })
                                try await database.write { db in
                                    try Message.insert { row }.execute(db)
                                    if let version = plan.pendingVersion {
                                        try ProfilePhotoDelivery.markPending(peerHex, version: version, hash: row.messageHash, db)
                                    }
                                    if let name = namePlan.pendingName {
                                        try ProfileNameDelivery.markPending(peerHex, name: name, hash: row.messageHash, db)
                                    }
                                }
                                msg = built
                            } catch {
                                await send(.handOverEnded)
                                throw error
                            }
                            await send(.node(.client(.sendMessage(message: msg, fallbackToPropagation: fallbackToPropagation))))
                            await send(.handOverEnded)
                            try await reloadThread(database, peerHex, send)
                            try await reloadConversations(database, send)
                            if expiry != nil {
                                try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                            }
                        }
                    )
                }
                // With an attachment the message (several copies of the bytes deep) is built inside
                // the effect, off the main thread. The bytes go to disk first, then both rows in one
                // transaction, and only then the send — a failure at either step sends nothing, gives
                // the caption back, and leaves no file behind (spec §4 errors).
                return .merge(
                    .cancel(id: CancelID.attachmentPreparation),
                    .run { [database, replyTo, replyToHash, replyQuote] send in
                        // A failed read hands nothing over; the store and write failures below end
                        // the reservation through `attachmentSendFailed` instead.
                        let expiry: Int?
                        let plan: ProfilePhotoOutbox.Plan
                        let namePlan: (fields: [MsgPackValue.IntPair], pendingName: String?)
                        do {
                            expiry = try await resolveExpiry(knownExpiry, peerHex: peerHex, database)
                            plan = try await profilePhotoPlan(database, avatarStore, peerHex: peerHex,
                                                              myVersion: myVersion, imageAllowed: imageAllowed)
                            namePlan = try await profileNamePlan(database, peerHex: peerHex, myWireName: myWireName)
                        } catch {
                            await send(.handOverEnded)
                            throw error
                        }
                        let (msg, row) = Self.outgoing(
                            identity: identity, peer: peer, peerHex: peerHex, text: text, now: now,
                            fields: Self.outgoingFields(
                                attachment: (kind: pending.kind, name: pending.name, data: pending.data),
                                replyTo: replyTo, replyQuote: replyQuote, expirySeconds: expiry, photo: plan,
                                name: namePlan.fields),
                            replyToHash: replyToHash, replyQuote: replyQuote,
                            expirySeconds: expiry,
                            expiresAt: expiry.map { now.addingTimeInterval(TimeInterval($0)) })
                        let messageHash = row.messageHash
                        let path: String
                        do {
                            path = try attachmentStore.store(pending.data, messageHash: messageHash,
                                                             outgoing: true, ext: pending.format)
                        } catch {
                            AppFeature.inbound.error("attachment send: store failed for \(String(messageHash.prefix(8)), privacy: .public): \(String(describing: error), privacy: .public)")
                            await send(.attachmentSendFailed(draft: text))
                            return
                        }
                        let attachment = Attachment(
                            id: UUID(), messageId: row.id, kind: pending.kind, name: pending.name,
                            format: pending.format, size: pending.data.count,
                            width: pending.width, height: pending.height, path: path)
                        do {
                            try await database.write { db in
                                try Message.insert { row }.execute(db)
                                try Attachment.insert { attachment }.execute(db)
                                if let version = plan.pendingVersion {
                                    try ProfilePhotoDelivery.markPending(peerHex, version: version, hash: messageHash, db)
                                }
                                if let name = namePlan.pendingName {
                                    try ProfileNameDelivery.markPending(peerHex, name: name, hash: messageHash, db)
                                }
                            }
                        } catch {
                            AppFeature.inbound.error("attachment send: database write failed for \(String(messageHash.prefix(8)), privacy: .public): \(String(describing: error), privacy: .public)")
                            try? attachmentStore.delete(path)
                            await send(.attachmentSendFailed(draft: text))
                            return
                        }
                        await send(.node(.client(.sendMessage(message: msg, fallbackToPropagation: fallbackToPropagation))))
                        await send(.handOverEnded)
                        try await reloadThread(database, peerHex, send)
                        try await reloadConversations(database, send)
                        if expiry != nil {
                            try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                        }
                    }
                )

            case let .reactionSelected(messageHash, emoji):
                guard !messageHash.isEmpty,
                      let target = Data(hexString: messageHash),
                      let peerHex = state.openPeerHex,
                      let peer = Data(hexString: peerHex) else { return .none }
                if state.openConversationKind == .group {
                    // Spec §3: one reaction message per reachable member, the post id as the
                    // standard target plus the group marker; unreachable members miss it
                    // (amendment A9). The row keys on the post id like every group reaction.
                    guard target.count == GroupWire.idLength else { return .none }
                    let me = state.myAddressHex
                    let mine = state.threadReactionRows.first { $0.messageHash == messageHash && $0.reactorHex == me }
                    let newEmoji = mine?.emoji == emoji ? "" : emoji
                    state.$recentReactions.withLock { $0 = QuickReactions.noting(newEmoji, in: $0) }
                    let sentAt = max(date.now.timeIntervalSince1970, (mine?.sentAt ?? 0) + 0.001)
                    let recipients = state.openGroupOthers.filter { state.reachablePeers.contains($0) }
                    let copies: [LXMessage] = recipients.compactMap { hex in
                        guard let member = Data(hexString: hex) else { return nil }
                        return LXMessage.create(
                            source: state.identity, destinationHash: member, timestamp: sentAt,
                            title: Data(), content: Data(),
                            fields: ReactionWire.encode(target: target, emoji: newEmoji) + GroupWire.encodeMarker(groupId: peer))
                    }
                    let row = Reaction(messageHash: messageHash, reactorHex: me, emoji: newEmoji, sentAt: sentAt)
                    state.setThreadReactionRows(
                        state.threadReactionRows.filter { !($0.messageHash == messageHash && $0.reactorHex == me) } + [row]
                    )
                    let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
                    let sends: [Effect<Action>] = copies.map {
                        .send(.node(.client(.sendMessage(message: $0, fallbackToPropagation: fallbackToPropagation))))
                    }
                    return .merge(sends + [.run { [database] send in
                        _ = try await database.write { try Reaction.apply(row, $0) }
                        try await reloadThread(database, peerHex, send)
                    }])
                }
                // Spec 2026-10-15 §2: a reaction is a message, none to a blocked peer.
                guard !state.isBlocked(peerHex) else { return .none }
                let me = state.myAddressHex
                let mine = state.threadReactionRows.first { $0.messageHash == messageHash && $0.reactorHex == me }
                // Same emoji again = remove (Signal/iMessage toggle).
                let newEmoji = mine?.emoji == emoji ? "" : emoji
                state.$recentReactions.withLock { $0 = QuickReactions.noting(newEmoji, in: $0) }
                // Strictly monotonic per reactor so two taps in one clock tick still apply in order
                // on both ends (Reaction.apply ignores equal timestamps).
                let sentAt = max(date.now.timeIntervalSince1970, (mine?.sentAt ?? 0) + 0.001)
                let msg = LXMessage.create(
                    source: state.identity,
                    destinationHash: peer,
                    timestamp: sentAt,
                    title: Data(),
                    content: Data(),
                    fields: ReactionWire.encode(target: target, emoji: newEmoji)
                )
                let row = Reaction(messageHash: messageHash, reactorHex: me, emoji: newEmoji, sentAt: sentAt)
                // Optimistic: update in-memory rows now so a second tap before the reload sees it.
                state.setThreadReactionRows(
                    state.threadReactionRows.filter { !($0.messageHash == messageHash && $0.reactorHex == me) } + [row]
                )
                let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
                return .merge(
                    .send(.node(.client(.sendMessage(message: msg, fallbackToPropagation: fallbackToPropagation)))),
                    .run { [database] send in
                        try await database.write { try Reaction.apply(row, $0) }
                        try await reloadThread(database, peerHex, send)
                    }
                )

            case let .replyTapped(id):
                // Only a message with an LXMF hash can be replied to: the hash is what FIELD_REPLY_TO
                // carries. A hashless legacy row, or an id from a menu that outlived a thread reload,
                // leaves any reply already in progress alone.
                guard let message = state.threadMessages.first(where: { $0.id == id }),
                      !message.messageHash.isEmpty else { return .none }
                state.replyTarget = ReplyTarget(
                    messageHash: message.messageHash,
                    body: AttachmentPlaceholder.preview(body: message.body,
                                                        attachment: state.attachmentsByMessageId[message.id]),
                    isOutgoing: message.isOutgoing)
                return .none

            case .replyCancelled:
                state.replyTarget = nil
                return .none

            case let .attachmentPicked(item):
                // A read that outlived its chat view (the user switched conversations while the
                // picker was still loading) must not land in another conversation's composer.
                guard item.peerHex == state.openPeerHex else { return .none }
                // A new pick replaces whatever was pending, even if it then fails.
                state.pendingAttachment = nil
                state.attachmentError = nil
                state.attachmentPreparing = true
                state.attachmentSizeRequested = nil
                return prepareEffect(item, size: state.imageSendSize)

            case let .attachmentLoadStarted(peerHex):
                // The spinner shows while the picker reads (an iCloud photo can take a while). Any
                // earlier pick is being replaced, so its preparation stops too.
                guard peerHex == state.openPeerHex else { return .none }
                state.pendingAttachment = nil
                state.attachmentError = nil
                state.attachmentPreparing = true
                state.attachmentSizeRequested = nil
                return .cancel(id: CancelID.attachmentPreparation)

            case let .attachmentSizeChosen(size):
                // Compared with the size last ASKED for while a re-encode is in flight, so choosing
                // the old size again before it lands is not mistaken for "already that size".
                guard let pending = state.pendingAttachment, pending.isImage,
                      let source = pending.originalSource,
                      (state.attachmentSizeRequested ?? pending.imageSize) != size
                else { return .none }
                state.attachmentPreparing = true
                state.attachmentSizeRequested = size
                // The name is passed through so a size change never renames the photo.
                return prepareEffect(PickedItem(kind: AttachmentKind.image, name: pending.name, data: source,
                                                peerHex: state.openPeerHex ?? ""),
                                     size: size)

            case let .attachmentPrepared(pending):
                // A chosen size is remembered once its encode lands, so the next photo starts at
                // it. One whose encode fails is not: with no pending photo there is no menu, and
                // every later pick would fail at the same size.
                if state.attachmentSizeRequested != nil, let size = pending.imageSize {
                    state.$imageSendSize.withLock { $0 = size }
                }
                state.pendingAttachment = pending
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                return .none

            case let .attachmentFailed(reason):
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = reason
                state.attachmentSizeRequested = nil
                // The view sends this too (a picker read failed) while an earlier pick may still be
                // encoding: stop it, or its late result would replace the error. Harmless when the
                // preparation itself sent it.
                return .cancel(id: CancelID.attachmentPreparation)

            case .attachmentRemoved:
                state.pendingAttachment = nil
                state.attachmentPreparing = false
                state.attachmentError = nil
                state.attachmentSizeRequested = nil
                return .cancel(id: CancelID.attachmentPreparation)

            case let .attachmentSendFailed(draft):
                // Inline, in the attachment bar (no alert plumbing): nothing was sent, the caption
                // comes back, and the attachment has to be picked again.
                state.attachmentError = AttachmentPreparation.storeFailed
                state.draft = draft
                state.saveDraft(now: date.now)
                // Its hand-over ends here, with nothing handed over.
                state.pendingHandOvers = max(0, state.pendingHandOvers - 1)
                return finishSendingInBackground(&state)

            case .binding(\.draft):
                // Every edit is saved, so backgrounding or leaving the chat loses nothing.
                state.saveDraft(now: date.now)
                return .none

            case .binding(\.autoInterfaceEnabled):
                // Applied at once, unlike the listener (`autoInterfaceToggleChanged`).
                return autoInterfaceToggleChanged(&state)

            case let .node(.client(.endpoint(.delegate(.pathLearned(h, _))))):
                // The destination's rows (path, known row, learned peer) were saved by the library
                // through `destinationStore` when the announce changed them; nothing is written here.
                // A peer outside the peers of interest gets no conversation work: no Send gate entry,
                // no group dispatch, no re-check.
                guard state.peersOfInterest.contains(h.hexString) else { return .none }
                state.reachablePeers.insert(h.hexString)
                // Spec §3 "Deferred copies": this member may have group copies waiting for a path.
                // Merged with the re-check of this sender's unverified rows (spec 2026-10-28): the
                // announce that taught us the path also gave us the identity to check them against.
                return .merge(
                    groupDispatchEffect(state, members: [h.hexString]),
                    recheckUnverified(state, peers: [h.hexString]))

            case let .node(.client(.delegate(.destinationsLoaded(hashes)))):
                // Scans and row taps that waited for these rows go first, against what was loaded.
                var effects: [Effect<Action>] = []
                let scanned = hashes.filter { state.scannedKeysAwaitingLoad[$0.hexString] != nil }
                if !scanned.isEmpty {
                    var awaiting = state.scannedKeysAwaitingLoad
                    for hash in scanned {
                        if let contact = awaiting.removeValue(forKey: hash.hexString) {
                            effects.append(saveScannedKey(state, contact))
                        }
                    }
                    state.scannedKeysAwaitingLoad = awaiting
                }
                let lookups = hashes.filter { state.keyLookupsAwaitingLoad.contains($0.hexString) }
                if !lookups.isEmpty {
                    var awaiting = state.keyLookupsAwaitingLoad
                    var requests = state.publicKeyRequests
                    for hash in lookups {
                        awaiting.remove(hash.hexString)
                        requests[hash.hexString] = Self.publicKeyAnswer(state, hash)
                    }
                    state.keyLookupsAwaitingLoad = awaiting
                    state.publicKeyRequests = requests
                }
                // Rows loaded from the store (a working-set load): for the peers of interest among
                // them, what a live path would have done (`admitLoadedPeers`).
                let peers = hashes.filter { state.peersOfInterest.contains($0.hexString) }
                effects.append(admitLoadedPeers(&state, peers))
                return .merge(effects)

            case let .peersOfInterestLoaded(peers):
                // Joined, not replaced: a peer watched before the launch read landed stays.
                var interest = state.peersOfInterest
                interest.formUnion(peers)
                state.peersOfInterest = interest
                return .none

            case let .watchPeers(peers):
                // Only addresses: anything else never enters the set.
                let new = Set(peers.map { $0.lowercased() }.filter(WorkingSetBuilder.isAddress))
                    .subtracting(state.peersOfInterest)
                guard !new.isEmpty else { return .none }
                var interest = state.peersOfInterest
                interest.formUnion(new)
                state.peersOfInterest = interest
                let hashes = WorkingSetBuilder.hashes(new)
                guard !hashes.isEmpty else { return .none }
                // Those whose rows state already holds (full tables, or already loaded into the
                // working set) get now what a load would give them: no load will name them.
                let transport = state.node.client.endpoint.transport
                let loaded = hashes.filter { transport.rowsLoaded(for: $0) }
                let admit = admitLoadedPeers(&state, loaded)
                return .merge(.send(.node(.client(.endpoint(.transport(.addToWorkingSet(hashes)))))), admit)

            case ._listenerSlotStopped:
                // The setting as it is now: it may have changed again while the stop ran. A slot
                // already back up (a sync since kept it and a start reached it) is left alone.
                let wanted = state.listenEnabled ? UInt16(exactly: state.listenPort) : nil
                guard let slot = state.node.client.endpoint.tcpServer, slot.interface.status == .stopped,
                      slot.connInterfaces.isEmpty, slot.interface.port != wanted else { return .none }
                state.node.client.endpoint.tcpServer = wanted.map { TCPServerEndpoint.State(port: $0) }
                return .none

            case let ._dispatchCommittedGroupCopies(groupHex, members):
                let reachable = members.filter { state.reachablePeers.contains($0) }
                return groupDispatchEffect(state, members: reachable, groupHex: groupHex)

            case let .unwatchPeer(peer):
                let hex = peer.lowercased()
                if state.peersOfInterest.contains(hex) {
                    var interest = state.peersOfInterest
                    interest.remove(hex)
                    state.peersOfInterest = interest
                }
                if state.reachablePeers.contains(hex) {
                    var gate = state.reachablePeers
                    gate.remove(hex)
                    state.reachablePeers = gate
                }
                guard let hash = Data(hexString: hex), hash.count == 16 else { return .none }
                return .send(.node(.client(.endpoint(.transport(.removeFromWorkingSet(hash))))))

            case let .node(.client(.delegate(.ticketReceived(destinationHash, ticket)))):
                // A peer gave us a stamp ticket; the library already holds it in `outboundTickets`
                // and stamps the next send to that peer with it. Persist it (one row per peer, the
                // newest replaces the old) so that survives a relaunch. See `TicketRow`.
                guard ticket.expires.timeIntervalSince1970.isFinite else { return .none }
                let row = TicketRow(destinationHashHex: destinationHash.hexString,
                                    ticket: ticket.ticket,
                                    expires: ticket.expires.timeIntervalSince1970)
                return .run { [database] _ in
                    try await database.write { db in
                        try TicketRow.where { $0.destinationHashHex.eq(row.destinationHashHex) }.delete().execute(db)
                        try TicketRow.insert { row }.execute(db)
                    }
                }

            case let .node(.client(.delegate(.messageReceived(m, validated, method)))):
                let incomingPeer = m.sourceHash.hexString
                // DIAGNOSTIC (2026-08-21) — remove once the empty-body question is settled.
                //
                // Messages from Sideband are landing with an empty `content` while the sender
                // reports them delivered. This is NOT a framing bug: `LXMessage.unpack` is strict
                // and returns nil on any malformed frame, and `LXMFRouter.received` drops nil — so
                // nothing can reach here with a body that merely failed to parse. The content is
                // genuinely empty on the wire, which means the payload is most likely in `fields`.
                // LXMF defines FIELD_TELEMETRY (0x02), FIELD_ICON_APPEARANCE (0x04) and
                // FIELD_COMMANDS (0x09), all of which carry empty content by design, and this app
                // renders every delivered message as a chat bubble while discarding `fields`.
                //
                // That is a HYPOTHESIS. This line records what actually arrived so it can be
                // confirmed or killed with evidence instead of being fixed on a guess.
                let fieldKeys = m.fields.map { "0x" + String($0.key, radix: 16) }.joined(separator: ",")
                let wireBytes = m.receivedBytes?.count ?? -1
                AppFeature.inbound.notice("""
                    inbound lxmf from=\(incomingPeer.prefix(8), privacy: .public) \
                    content=\(m.content.count, privacy: .public)B \
                    title=\(m.title.count, privacy: .public)B \
                    fields=[\(fieldKeys, privacy: .public)] \
                    wire=\(wireBytes, privacy: .public)B \
                    validated=\(validated, privacy: .public)
                    """)
                let seenHashHex = m.hash.hexString
                let seenNow = date.now
                let openPeer = state.openPeerHex
                switch ReactionWire.decode(m.fields) {
                case let .reaction(target, emoji):
                    // Reactions never become bubbles and never touch the conversation list.
                    // Unvalidated ones can't be attributed, so only the seen hash is recorded.
                    // A group reaction (spec §3 "Receiving") carries the group marker and is kept
                    // only from a current member of a known open group; it keys on the post id.
                    let marker: String? = {
                        guard validated, case let .marker(gid)? = GroupWire.decode(m.fields) else { return nil }
                        return gid.hexString
                    }()
                    let reaction: Reaction? = validated
                        ? Reaction(messageHash: target.hexString, reactorHex: incomingPeer,
                                   emoji: emoji, sentAt: m.timestamp)
                        : nil
                    return .run { [database] send in
                        let applied = try await database.write { db -> Bool in
                            var applied = false
                            if let reaction {
                                if let marker {
                                    if let group = try ChatGroup.fetch(marker, db), group.isOpen,
                                       try GroupMember.contains(marker, incomingPeer, db) {
                                        try Reaction.apply(reaction, db)
                                        applied = true
                                    }
                                } else {
                                    try Reaction.apply(reaction, db)
                                    applied = true
                                }
                            }
                            try recordSeenHash(seenHashHex, at: seenNow, db)
                            return applied
                        }
                        if applied, let openPeer, incomingPeer == openPeer || marker == openPeer {
                            try await reloadThread(database, openPeer, send)
                        }
                    }
                case .malformed:
                    return .run { [database] _ in
                        try await database.write { try recordSeenHash(seenHashHex, at: seenNow, $0) }
                    }
                case .notReaction:
                    break
                }
                // Profile photo (0xA0) and LXMF icon appearance (0x04), spec 2026-10-19
                // "Receiving": only a validated sender may set either. Applied in the effects
                // below, before the message write; never on a reaction (handled above).
                let profile = validated ? ProfileWire.decode(m.fields) : nil
                let icon = validated ? IconAppearanceWire.decode(m.fields) : nil
                // Display name (0xA1, spec 2026-10-25): validated senders only, like the photo.
                let carriedName = validated ? NameWire.decode(m.fields) : nil
                let avatarStore = self.avatarStore
                // Standard LXMF reply fields (0x30 / 0x31). Only an ordinary message gets here: a
                // reaction that also carries reply fields was handled above, reply fields ignored.
                let reply = ReplyWire.decode(m.fields)
                // Disappearing messages (spec §3 "Receiving", amendments A1, A4, A5). Only a
                // validated sender may set or carry a timer: an unsigned message is plain text.
                let decodedExpiry = validated ? ExpiryWire.decode(m.fields) : nil
                // Group chats (spec §3 "Receiving"): only a validated sender's group entry counts.
                // `.post` is handled in the write below; `.roster` and `.leave` in their own
                // branches; `.marker` on a non-reaction is ignored (an ordinary message). An
                // unverified message is stored as a one-to-one row with its packed bytes, and its
                // group entry takes effect only if those bytes verify later
                // (`UnverifiedRecheck.applyGroupFields`).
                let groupDecoded = validated ? GroupWire.decode(m.fields) : nil
                switch groupDecoded {
                case .roster?, .leave?:
                    return .merge(state.pathRequestIfUnreachable(incomingPeer),
                                  receiveGroupControl(state, message: m, validated: validated, method: method, control: groupDecoded!))
                default:
                    break
                }
                let isTimerChange = decodedExpiry?.isChange == true
                // Standard LXMF attachment fields (0x05 / 0x06). Decoded here, written inside the
                // effect: the bytes go to disk first, then the message and attachment rows land in
                // one transaction. A field that does not decode leaves an ordinary text message.
                // A timer-change line never carries one (amendment A14): nothing would show it.
                let decodedAttachment = isTimerChange ? nil : AttachmentWire.decode(m.fields)
                if let dropped = decodedAttachment?.droppedFileCount, dropped > 0 {
                    // Spec §2: one attachment per message is kept; say what was left out.
                    AppFeature.inbound.notice("attachment: kept one, dropped \(dropped, privacy: .public) other file entries from \(String(m.hash.hexString.prefix(8)), privacy: .public)")
                }
                // Captured by value for the effects: when the sender says it wrote the message (A10).
                let senderTime = MessageMetadata.senderTimestamp(m.timestamp)
                // Spec "Bug fix folded in", narrowed by final review 3: a message is not a bubble
                // only when it has nothing to show (no content, title, attachment, timer line or
                // reply) AND every field it carries is one known to carry nothing displayable on
                // its own: telemetry 0x02, telemetry stream 0x03, icon 0x04, commands 0x09,
                // results 0x0A, profile photo 0xA0, and our own expiry/group meta 0xFD. Sideband's
                // icon-only and telemetry-only messages land here: the profile and icon still
                // apply, the hash is remembered so it is not re-delivered, and no Message row is
                // written. Anything else (a voice message, an attachment AttachmentWire could not
                // decode, a field we do not know) is stored with a placeholder body.
                let hasDisplay = !m.content.isEmpty || !m.title.isEmpty || decodedAttachment != nil
                    || isTimerChange || reply != nil
                let noDisplayFields: Set<Int> = [0x02, 0x03, IconAppearanceWire.fieldIconAppearance, 0x09, 0x0A,
                                                 ProfileWire.fieldProfilePhoto, NameWire.fieldDisplayName,
                                                 ExpiryWire.fieldCustomMeta]
                if !hasDisplay && m.fields.allSatisfy({ noDisplayFields.contains($0.key) }) {
                    return .run { [database] send in
                        await applyPeerProfile(profile, icon, peerHex: incomingPeer, sentAt: senderTime,
                                               at: seenNow, database, avatarStore, send)
                        await applyPeerName(carriedName, peerHex: incomingPeer, sentAt: senderTime,
                                            at: seenNow, database, send)
                        try await database.write { try recordSeenHash(seenHashHex, at: seenNow, $0) }
                        try await reloadConversations(database, send)
                    }
                }
                // FIELD_AUDIO (0x07): Sideband/Columba voice messages, which this app cannot play.
                let placeholderBody: String? = hasDisplay ? nil
                    : (m.fields.contains { $0.key == 0x07 } ? "Voice message (not supported)" : "Unsupported message")
                let incomingSeconds: Int? = {
                    guard let decoded = decodedExpiry, !decoded.isChange, decoded.seconds > 0 else { return nil }
                    return decoded.seconds
                }()
                // Arriving into the open thread while the app is active and the chat is on screen
                // (amendment A11) is "viewed" at once.
                let viewedNow: Date? = (incomingPeer == openPeer && state.isForeground && state.chatVisible) ? date.now : nil
                // Unread badge: the same condition reads the thread, a group's included.
                let watching = state.isForeground && state.chatVisible
                // The name this message carries is applied in the effect below; its own timer
                // line already uses it, by the same newer-wins rule.
                let peerName = state.peerDisplayName(
                    incomingPeer, incoming: carriedName.map { ($0, min(senderTime ?? seenNow, seenNow)) })
                let receivedBody = placeholderBody ?? String(decoding: m.content, as: UTF8.self)
                let attachmentStore = self.attachmentStore
                let attachmentCacheEvictor = self.attachmentCacheEvictor
                // Receiving gives no path back to the sender (it needed a path to US; a propagated
                // download gives none at all), so a sender whose delivery announce we never heard
                // would stay un-repliable. Ask for its path; the response unlocks Send via pathLearned.
                let pathRequest = state.pathRequestIfUnreachable(incomingPeer)
                // Spec 2026-10-28: an unverified row keeps its packed bytes (in `unverifiedPackets`),
                // up to the size limit and `UnverifiedRecheck.maxStoredMessages` rows in total, so
                // the signature can be checked once the sender's identity is known. If the
                // transport already holds that identity (the router lacked it), check right away.
                let unverifiedPacked: Data? = {
                    guard !validated else { return nil }
                    let packed = m.packed
                    return packed.count <= UnverifiedRecheck.maxStoredBytes ? packed : nil
                }()
                let recheckNow: Effect<Action> = unverifiedPacked == nil
                    ? .none : recheckUnverified(state, peers: [incomingPeer])
                let row = Message(
                    id: UUID(),
                    peerHex: incomingPeer,
                    isOutgoing: false,
                    // Amendment A13: a change row always shows our own sentence for the decoded
                    // value, so the line cannot be made to say something other than what was set.
                    body: isTimerChange
                        ? ExpiryPreset.peerAnnouncement(peerName: peerName, seconds: decodedExpiry?.seconds ?? 0)
                        : receivedBody,
                    timestamp: date.now,
                    status: MessageStatus.received,
                    validated: validated,
                    messageHash: seenHashHex,
                    senderTimestamp: senderTime,
                    arrivalMethod: MessageMetadata.arrivalMethod(method),
                    wireSize: m.receivedBytes?.count,
                    titleSize: m.title.count,
                    contentSize: m.content.count,
                    fieldKeys: MessageMetadata.fieldKeys(m.fields),
                    stampState: MessageMetadata.stampState(m),
                    replyToHash: reply?.replyTo.hexString,
                    replyQuote: reply?.quote,
                    expirySeconds: incomingSeconds,
                    expiresAt: incomingSeconds.flatMap { seconds in
                        viewedNow.map { $0.addingTimeInterval(TimeInterval(seconds)) }
                    },
                    isTimerChange: isTimerChange
                )
                let storeMessage: Effect<Action> = .run { [database] send in
                    // Never throws: a failed photo or icon leaves the message to be stored below.
                    await applyPeerProfile(profile, icon, peerHex: incomingPeer, sentAt: senderTime,
                                           at: seenNow, database, avatarStore, send)
                    await applyPeerName(carriedName, peerHex: incomingPeer, sentAt: senderTime,
                                        at: seenNow, database, send)
                    var pendingAttachmentRow: Attachment? = nil
                    if let decoded = decodedAttachment {
                        // An image ImageIO cannot read is kept as a file so it can still be shared.
                        let dims = decoded.kind == AttachmentKind.image ? ImageEncoder.dimensions(of: decoded.data) : nil
                        let kind = (decoded.kind == AttachmentKind.image && dims == nil) ? AttachmentKind.file : decoded.kind
                        // Review Focus 4: a failed write keeps the row with no bytes (path "").
                        let path: String
                        do {
                            path = try attachmentStore.store(decoded.data, messageHash: seenHashHex,
                                                             outgoing: false, ext: decoded.format)
                        } catch {
                            AppFeature.inbound.error("attachment write failed for \(seenHashHex.prefix(8), privacy: .public): \(String(describing: error), privacy: .public)")
                            path = ""
                        }
                        pendingAttachmentRow = Attachment(
                            id: UUID(), messageId: row.id, kind: kind, name: decoded.name,
                            format: decoded.format, size: decoded.data.count,
                            width: dims?.width, height: dims?.height, path: path)
                    }
                    // A `let` copy so an escaping `@Sendable` closure captures a value, not the
                    // mutable var above.
                    let attachmentRow = pendingAttachmentRow
                    let result = try await database.write { db -> (expiresAt: Date?, threadKey: String?) in
                        var stored = row
                        // A post goes into its group only from a current member of a known open
                        // group (spec §1 receive rules); anything else stays a one-to-one message
                        // with the field ignored. A duplicate post id from the same sender records
                        // its hash and stores nothing. A group post never carries a timer (A9).
                        var isGroupPost = false
                        // A verified post for a group not known yet, or whose roster does not list
                        // the sender yet, waits for that roster (`PendingGroupPost`); meanwhile it
                        // is the ordinary one-to-one message it would be anyway.
                        var waitsFor: (groupHex: String, postHex: String)? = nil
                        if case let .post(gid, pid)? = groupDecoded {
                            let gidHex = gid.hexString
                            let pidHex = pid.hexString
                            let known = try ChatGroup.fetch(gidHex, db)
                            let listed = try GroupMember.contains(gidHex, incomingPeer, db)
                            if known == nil || (known?.isOpen == true && !listed) {
                                if try GroupPostFiling.isWaiting(groupHex: gidHex, postHex: pidHex,
                                                                 senderHex: incomingPeer, db) {
                                    // A second copy, from the same sender, of a post already
                                    // waiting: as for a duplicate.
                                    try recordSeenHash(seenHashHex, at: seenNow, db)
                                    return (nil, nil)
                                }
                                waitsFor = (gidHex, pidHex)
                            }
                            let duplicate = try Message.where { $0.groupHex.eq(gidHex) && $0.groupPostId.eq(pidHex) }.fetchOne(db)
                            if let group = known, group.isOpen, listed, let duplicate, duplicate.peerHex == incomingPeer {
                                // A second copy, from the same sender, of a post already there.
                                try recordSeenHash(seenHashHex, at: seenNow, db)
                                return (nil, nil)
                            }
                            // A post id another sender's row already holds in the group is not
                            // filed (a post id is unique within a group, and reactions and
                            // replies key on it) and not dropped: this copy stays the one-to-one
                            // message it is, so a member who claimed the id first cannot make it
                            // disappear.
                            if let group = known, group.isOpen, listed, duplicate == nil {
                                stored.groupHex = gidHex
                                stored.groupPostId = pidHex
                                stored.messageHash = pidHex   // amendment A2
                                stored.expirySeconds = nil
                                stored.expiresAt = nil
                                stored.isTimerChange = false
                                isGroupPost = true
                            }
                        }
                        if isGroupPost {
                            // No conversation-setting logic for a group row.
                        } else if let decoded = decodedExpiry {
                            // Amendment A10: the value is applied only when it was set later than the
                            // stored one. Its time is the sender's timestamp, capped at arrival so a
                            // future-dated clock cannot lock the timer. No stored row means adopt. A
                            // change message that is not newer is still stored as its line below.
                            let effectiveAt = min(senderTime ?? seenNow, seenNow)
                            let setting = try ConversationSetting.current(for: incomingPeer, db)
                            let isNewer = setting.map { effectiveAt > $0.updatedAt } ?? true
                            if isNewer {
                                let current = try ConversationSetting.expiry(for: incomingPeer, db) ?? 0
                                if decoded.isChange {
                                    try ConversationSetting.set(incomingPeer, seconds: decoded.seconds, at: effectiveAt, db)
                                } else if decoded.seconds != current {
                                    // Convergence after a missed change message: adopt the peer's timer
                                    // and say so, 1 ms before the message so the line sorts above it.
                                    try ConversationSetting.set(incomingPeer, seconds: decoded.seconds, at: effectiveAt, db)
                                    try Message.insert {
                                        Message(id: UUID(), peerHex: incomingPeer, isOutgoing: false,
                                                body: ExpiryPreset.peerAnnouncement(peerName: peerName, seconds: decoded.seconds),
                                                timestamp: row.timestamp.addingTimeInterval(-0.001),
                                                status: MessageStatus.received, validated: validated,
                                                messageHash: "", fieldKeys: "", isTimerChange: true)
                                    }.execute(db)
                                }
                            }
                        } else if !isTimerChange, let local = try ConversationSetting.expiry(for: incomingPeer, db) {
                            // Amendment A12: a message with no expiry of ours (none, a foreign 0xFD,
                            // a malformed one, or an unsigned sender) takes the local timer, so this
                            // device deletes the whole conversation on the user's own setting. It
                            // never changes the setting (spec §3).
                            stored.expirySeconds = local
                            stored.expiresAt = viewedNow.map { $0.addingTimeInterval(TimeInterval(local)) }
                        }
                        try Message.insert { stored }.execute(db)
                        if let attachmentRow {
                            try Attachment.insert { attachmentRow }.execute(db)
                        }
                        if let unverifiedPacked {
                            try UnverifiedRecheck.storeBytes(unverifiedPacked, messageId: stored.id, db)
                        }
                        if let waitsFor {
                            try GroupPostFiling.wait(stored, groupHex: waitsFor.groupHex, postHex: waitsFor.postHex,
                                                     now: seenNow, db)
                        }
                        // Persist the seen hash so a cold start doesn't re-deliver this message.
                        // Upsert: replace any existing row for the same hash (a duplicate from a
                        // previous session should already be in seen, but a re-deliver would be
                        // wrong regardless). Then prune to RingSet.capacity so the table mirrors
                        // the in-memory ring and doesn't grow without bound.
                        try recordSeenHash(seenHashHex, at: seenNow, db)
                        return (stored.expiresAt, stored.groupHex ?? incomingPeer)
                    }
                    try await reloadConversations(database, send)
                    if let key = result.threadKey, key == openPeer {
                        try await reloadThread(database, key, send)
                    }
                    if let key = result.threadKey {
                        // At the row's own stored timestamp, so `timestamp > readAt` leaves it read.
                        if watching, key == openPeer {
                            try await markConversationRead(key, uptoMessage: row.id, database)
                        } else {
                            try await refreshBadge(database)
                        }
                    }
                    if result.expiresAt != nil {
                        try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: seenNow, send)
                    }
                }
                return .merge(pathRequest, .concatenate(storeMessage, recheckNow))

            case let .node(.client(.delegate(.deliveryPreparing(hash, phase)))):
                switch phase {
                // `.queued`: waiting behind another message's stamp search (ReTiCA runs one at a time).
                case .waitingForPeer, .queued, .stamping: state.preparingHashes.insert(hash.hexString)
                case .handedOver: state.preparingHashes.remove(hash.hexString)
                }
                return .none

            case let .node(.client(.delegate(.deliveryFailed(hash)))):
                return markUndeliverable(&state, hash, status: MessageStatus.failed, reason: nil)

            case let .node(.client(.delegate(.deliveryRejected(hash)))):
                // The recipient refused the transfer: terminal, styled as failed with a reason.
                return markUndeliverable(&state, hash, status: MessageStatus.failed, reason: FailureReason.rejected)

            case let .node(.client(.delegate(.propagationTransferStateChanged(transferState, lastResult)))):
                state.propagationSyncState = transferState
                state.propagationSyncLastResult = lastResult
                // Latched for Settings and the connect rule; the library's state does not keep it.
                if transferState == .complete {
                    let now = date.now
                    state.lastSyncCompletedAt = now
                    if let count = lastResult, count > 0 { state.lastMailSync = .init(at: now, count: count) }
                }
                return .none

            case let .node(.client(.delegate(.deliveryCancelled(hash)))):
                // The user stopped the send: its own status, same guards and milestone as failed.
                return markUndeliverable(&state, hash, status: MessageStatus.cancelled, reason: FailureReason.cancelled)

            case let .conversationsLoaded(rows):
                state.conversations = rows
                if !state.conversationsReady { state.conversationsReady = true }
                return .none

            case .conversationsLoadFailed:
                AppFeature.inbound.error("conversations failed to load at launch")
                if !state.conversationsReady { state.conversationsReady = true }
                return .none

            case let .threadLoaded(rows, reactions, attachments, key):
                // Guarded like `groupLoaded` and the timer: a late load of the thread the user just
                // left must not replace the new one's rows (and spend ChatView's first scroll).
                if let key, key != state.openPeerHex { return .none }
                state.threadMessages = rows
                // Spec §2: in a group thread the reactor must be me or a current member; in a peer
                // thread me or the open peer. `groupLoaded` lands first, so the members are known.
                let allowed: Set<String> = state.openConversationKind == .group
                    ? Set(state.openGroupMembers.map(\.memberHex)).union([state.myAddressHex])
                    : [state.myAddressHex, state.openPeerHex ?? ""]
                state.setThreadReactionRows(reactions.filter { allowed.contains($0.reactorHex) })
                state.attachmentsByMessageId = Attachment.byMessageId(attachments)
                return .none

            case let .conversationExpiryLoaded(peerHex, seconds):
                // Guarded like reactions and attachments: a late load for a thread the user has
                // left must not label the next conversation with the previous one's timer.
                guard peerHex == state.openPeerHex else { return .none }
                state.openConversationExpiry = seconds
                state.openConversationExpiryLoaded = true
                return .none

            case let .expirySelected(seconds):
                guard let peerHex = state.openPeerHex, let peer = Data(hexString: peerHex) else { return .none }
                guard !state.isBlocked(peerHex) else { return .none }   // spec 2026-10-15 §2
                let seconds = ExpiryWire.clamp(seconds)
                // Amendment A14: picking the value already in force sends and stores nothing.
                guard seconds != (state.openConversationExpiry ?? 0) else { return .none }
                state.openConversationExpiry = seconds > 0 ? seconds : nil
                // The user's pick is the truth from here on, ahead of the database write below.
                state.openConversationExpiryLoaded = true
                let now = date.now
                let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
                // The change goes out as a message with a readable body (spec §1): other LXMF
                // clients show the sentence, ReTiCAMsgr peers adopt the timer from the field.
                let (msg, row) = Self.outgoing(
                    identity: state.identity, peer: peer, peerHex: peerHex,
                    text: ExpiryPreset.announcement(seconds: seconds), now: now,
                    fields: ExpiryWire.encodeChange(seconds: seconds),
                    replyToHash: nil, replyQuote: nil, isTimerChange: true)
                return .merge(
                    .send(.node(.client(.sendMessage(message: msg, fallbackToPropagation: fallbackToPropagation)))),
                    .run { [database] send in
                        try await database.write { db in
                            try ConversationSetting.set(peerHex, seconds: seconds, at: now, db)
                            try Message.insert { row }.execute(db)
                        }
                        try await reloadThread(database, peerHex, send)
                        try await reloadConversations(database, send)
                    }
                )

            case let .expiryPurgeCompleted(purged, nextDue):
                // Reload only when something went (amendment A2): every caller already reloaded
                // after its own write, so a no-op purge must not reload twice.
                let openPeer = state.openPeerHex
                let reload: Effect<Action> = purged > 0
                    ? .run { [database] send in
                        try await reloadConversations(database, send)
                        if let openPeer { try await reloadThread(database, openPeer, send) }
                    }
                    : .none
                // Amendment A15: purges run concurrently (a send and an arrival, say) and their
                // completions can land out of order. A completion with nothing due, or with a later
                // deadline than the one armed, may be stale, so it never cancels or postpones the
                // live sleeper. That sleeper fires on time, purges, and re-arms from fresh data.
                guard let nextDue else { return reload }
                if let armed = state.armedExpiry, armed <= nextDue { return reload }
                state.armedExpiry = nextDue
                let delay = max(0, nextDue.timeIntervalSince(date.now))
                let sleeper: Effect<Action> = .run { [clock] send in
                    try await clock.sleep(for: .seconds(delay))
                    await send(.expiryDue)
                }
                .cancellable(id: CancelID.expiry, cancelInFlight: true)
                return .merge(reload, sleeper)

            case .expiryDue:
                // The armed deadline has passed: whatever the purge finds next is a new deadline.
                state.armedExpiry = nil
                return .run { [database, attachmentStore, attachmentCacheEvictor, now = date.now] send in
                    try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                }

            case let .setNodeMode(enabled):
                state.$nodeModeEnabled.withLock { $0 = enabled }
                guard enabled else {
                    state.nodeModeStartsAfterRead = false
                    return .merge(.send(.node(.setNodeMode(false))), leaveFullTablesIfUnused(&state))
                }
                state.nodeModeStartsAfterRead = true
                // Full tables first (normal mode, or their load still running): `.fullTableLoaded`
                // starts node mode. Otherwise as before, after the propagation store's one read.
                if let wait = awaitFullTables(&state) { return wait }
                if !state.propagationStoreRead { return readPropagationStoreEffect(&state) }
                return .send(.node(.setNodeMode(true)))

            case .node(.client(.endpoint(.transport(.delegate(.fullTableLoaded))))):
                // The full tables are in: the modes waiting on them start. Node mode reads the
                // propagation store first, once a run (`.rehydratePropagationStore` starts it, if an
                // interface is up; otherwise `interfaceConnected` does). Relay is enabled as
                // `interfaceConnected` would, if an interface is up; otherwise that does it.
                //
                // Not waited for: the last mode went off while the load was asked for or running (the
                // launch's `.setTableMode(.full)` goes out after its reads, so a switch-off before
                // then is followed by it). The tables are full with no mode on: back to normal mode.
                // A no-op while a mode is on.
                guard state.awaitingFullTables else { return leaveFullTablesIfUnused(&state) }
                state.awaitingFullTables = false
                var effects: [Effect<Action>] = []
                if state.nodeModeEnabled {
                    if state.propagationStoreRead {
                        state.nodeModeStartsAfterRead = false
                        effects.append(.send(.node(.setNodeMode(true))))
                    } else {
                        effects.append(readPropagationStoreEffect(&state))
                    }
                }
                if state.relayEnabled && !state.connectedInterfaces.isEmpty {
                    effects.append(.send(.node(.client(.endpoint(.enableRelay(state.identity))))))
                    effects.append(.send(.node(.client(.endpoint(.transport(.setRecursivePathRequests(true)))))))
                }
                return .merge(effects)

            case let .setRelayMode(enabled):
                // Persist, then apply immediately so toggling while connected takes effect without a
                // reconnect (mirrors setNodeMode). Enabling installs THIS device's identity as the
                // Transport identity (the gate every relay branch checks) and turns on recursive path
                // requests; disabling clears the identity — relaying goes back to dead — and stops
                // answering path requests for third parties. There is no `disableRelay` verb, so the
                // clear goes through the raw transport action. The persisted flag is re-applied on
                // interfaceConnected so it survives relaunch.
                state.$relayEnabled.withLock { $0 = enabled }
                // The MeshCore radio's can-route bit follows at once too, with no restart (lane B's
                // `.setCanRoute`). Only to a slot that exists: an action to a missing slot trips
                // `ifLet`. A slot installed later reads `relayEnabled` itself.
                let canRoute: Effect<Action> = state.node.client.endpoint.meshCore != nil
                    ? .send(.node(.client(.endpoint(.meshCore(.setCanRoute(enabled)))))) : .none
                if enabled {
                    // A relay answers for destinations a working set does not hold: full tables
                    // first, and `.fullTableLoaded` enables it.
                    if let wait = awaitFullTables(&state) { return .merge(wait, canRoute) }
                    let identity = state.identity
                    return .merge(
                        .send(.node(.client(.endpoint(.enableRelay(identity))))),
                        .send(.node(.client(.endpoint(.transport(.setRecursivePathRequests(true)))))),
                        canRoute
                    )
                } else {
                    return .merge(
                        .send(.node(.client(.endpoint(.transport(.setTransportIdentity(nil)))))),
                        .send(.node(.client(.endpoint(.transport(.setRecursivePathRequests(false)))))),
                        canRoute,
                        leaveFullTablesIfUnused(&state)
                    )
                }

            case let .setPropagationNode(hex):
                let before = state.effectivePropagationNodeHex
                state.$propagationNodeHex.withLock { $0 = hex }
                // While the default is in effect the stored hex is kept for later but not applied.
                forgetLastSyncIfNodeChanged(&state, from: before)
                let periodicSync = periodicSyncEffect(&state)
                return .merge(propagationChangeEffects(state, from: before), periodicSync)

            case let .setUsePropagationDefault(on):
                let before = state.effectivePropagationNodeHex
                state.$usePropagationDefault.withLock { $0 = on }
                forgetLastSyncIfNodeChanged(&state, from: before)
                let periodicSync = periodicSyncEffect(&state)
                return .merge(propagationChangeEffects(state, from: before), periodicSync)

            case let .addNode(name, host, port, pushHubHex):
                guard NodeRules.validationError(host: host, port: port, pushHubHex: pushHubHex,
                                                among: state.nodes) == nil else {
                    return .none
                }
                let (cleanHost, hex) = NodeRules.normalized(host: host, pushHubHex: pushHubHex)
                let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let entry = NodeEntry(id: uuid(), name: cleanName.isEmpty ? cleanHost : cleanName,
                                      host: cleanHost, port: port, enabled: true, pushHubHex: hex)
                let before = state.pushNode
                state.$nodes.withLock { $0 = NodeRules.enforceOnePushNode($0 + [entry], keeping: entry.id) }
                return nodeChangeEffects(&state, from: before, stamp: dialStamp)

            case let .updateNode(updated):
                guard let index = state.nodes.firstIndex(where: { $0.id == updated.id }),
                      !state.nodes[index].isBuiltIn,
                      NodeRules.validationError(host: updated.host, port: updated.port,
                                                pushHubHex: updated.pushHubHex,
                                                among: state.nodes, excluding: updated.id) == nil
                else { return .none }
                var entry = updated
                (entry.host, entry.pushHubHex) = NodeRules.normalized(host: updated.host, pushHubHex: updated.pushHubHex)
                entry.isBuiltIn = false
                let cleanName = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
                entry.name = cleanName.isEmpty ? entry.host : cleanName
                let before = state.pushNode
                state.$nodes.withLock { nodes in
                    nodes[index] = entry
                    nodes = NodeRules.enforceOnePushNode(nodes, keeping: entry.id)
                    nodes = NodeRules.restoringDefaultPushHex(nodes)
                }
                return nodeChangeEffects(&state, from: before, stamp: dialStamp)

            case let .removeNode(id):
                guard let entry = state.nodes.first(where: { $0.id == id }), !entry.isBuiltIn else { return .none }
                let before = state.pushNode
                state.$nodes.withLock { nodes in
                    nodes.removeAll { $0.id == id }
                    nodes = NodeRules.restoringDefaultPushHex(nodes)
                }
                return nodeChangeEffects(&state, from: before, stamp: dialStamp)

            case let .setNodeEnabled(id, enabled):
                guard let index = state.nodes.firstIndex(where: { $0.id == id }),
                      state.nodes[index].enabled != enabled
                else { return .none }
                let before = state.pushNode
                state.$nodes.withLock { $0[index].enabled = enabled }
                return nodeChangeEffects(&state, from: before, stamp: dialStamp)

            case .pushRegistrationSettled:
                // The deferred half of a node edit (backlog item 1): the old hub's unregister
                // settled, so the slots can change and push can be re-pointed.
                guard state.pendingUnregister != nil else { return .none }
                state.pendingUnregister = nil
                return nodeChangeEffects(&state, stamp: dialStamp)

            case let .setDisplayName(name):
                // Persist the TRIMMED value so local state and the wire agree, and so
                // `displayName.isEmpty` stays a correct "no name set" test for the UI.
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                state.$displayName.withLock { $0 = trimmed }
                // Empty maps to nil for the same reason as the launch path above — but note it must
                // still be SENT. An earlier version had `guard !name.isEmpty else { return .none }`
                // here, which meant CLEARING a name updated local state and told the network nothing,
                // so peers kept showing the old name forever. That is the same defect this whole
                // feature exists to fix (state changed locally, announce never updated), and it
                // survived because the tests covered only the launch path, not this setter.
                // Announcing unconditionally is safe: this action is a settled edit (a Save tap), not
                // a per-keystroke binding — the keystroke flood is what the pod's setter/announce
                // split guards against (LXMFNode.swift:181-190) — and `announceDelivery` is a
                // documented no-op before `registerDelivery` (LXMFNode.swift:352-354), so naming
                // yourself while disconnected costs nothing.
                let advertised: String? = trimmed.isEmpty ? nil : trimmed
                return .merge(
                    .send(.node(.client(.setDisplayName(advertised, stampCost: nil)))),
                    .send(.node(.client(.announceDelivery)))
                )

            case .syncTapped:
                return .send(.node(.client(.syncFromPropagationNode)))

            case .announceTapped:
                return .send(.node(.client(.announceDelivery)))

            case .announcesOpened:
                // The page stays nil until the read is in: the sheet shows a spinner, never an
                // empty state for a table it has not read yet.
                state.announcesOpen = true
                return announceRefreshEffect(state, opening: true)

            case let .announceSearchChanged(text):
                guard state.announcesOpen else { return .none }
                state.announceSearch = text
                // Before the first page is in, no order is frozen yet (the first read may be the one
                // this change cancels): read with `open` so the restart freezes it.
                return announceRefreshEffect(state, opening: state.announcePage == nil)

            case let .announcePageLoaded(page):
                guard state.announcesOpen else { return .none }
                state.announcePage = page
                return .none

            case .announcesClosed:
                state.announcesOpen = false
                state.announcePage = nil
                state.announceSearch = ""
                let client = announceListClient
                return .merge(.cancel(id: CancelID.announceRefresh),
                              .run { _ in await client.close() })

            case .diagnosticsOpened:
                state.diagnosticsOpen = true
                return diagnosticsRefreshEffect()

            case let .diagnosticsStoredLoaded(stored):
                guard state.diagnosticsOpen else { return .none }
                state.diagnosticsStored = stored
                return .none

            case .diagnosticsClosed:
                state.diagnosticsOpen = false
                state.diagnosticsStored = nil
                return .cancel(id: CancelID.diagnosticsRefresh)

            case let .diagnosticsExportRequested(reply):
                // The snapshot of the state now; the stored rows are paged in the effect.
                let head = DiagnosticsSnapshot(from: state, at: date.now).text
                return .run { [database] _ in
                    let stored = (try? await DiagnosticsStored.exportText(database))
                        ?? "\nSTORED ROWS\n  (the database could not be read)\n"
                    reply.deliver(head + stored)
                }

            case let .networkChanged(type):
                state.network = type
                return .none

            case .reannounceDue:
                return .send(.node(.client(.announceDelivery)))

            case let .periodicSyncDue(generation):
                // A tick from a timer that was stopped (or replaced) ends that timer.
                guard state.periodicSyncArmed, generation == state.periodicSyncGeneration else {
                    return .cancel(id: CancelID.periodicSync(generation))
                }
                // Every path that changes what the timer depends on re-checks it, but not every
                // way the effective node can change does: stop here if it is no longer wanted.
                guard state.periodicSyncWanted else { return periodicSyncEffect(&state) }
                // Skipped while a sync is under way (a long download, a slow link). ReTiCA would
                // remember it and ask for the list once more when that sync ends; unlike a push, a
                // tick says nothing new arrived, so the running sync's answer is enough.
                guard !state.propagationSyncInProgress else { return .none }
                return .send(.node(.client(.syncFromPropagationNode)))

            case let .announceRowTapped(hex):
                guard let hash = Data(hexString: hex), hash.count == 16 else { return .none }
                // The key comes from the peer's signed announce, as the transport recalls it (known
                // row, else learned): the announce is signed by that key and the destination hash is
                // derived from it, so it is authenticated. There is no network request. The former
                // link + `/publicKey` request could only run when this entry existed (`openLink`
                // needs it), so it never learned anything new, and reference LXMF peers (NomadNet,
                // Sideband) never answer `/publicKey` ("no response"). This device still ANSWERS
                // `/publicKey` (handler registered on interfaceConnected).
                // The tapped peer matters now; when their rows are not loaded yet the answer waits
                // for the load (`.destinationsLoaded`).
                let watch: Effect<Action> = .send(.watchPeers([hash.hexString]))
                guard state.node.client.endpoint.transport.rowsLoaded(for: hash) else {
                    var awaiting = state.keyLookupsAwaitingLoad
                    awaiting.insert(hash.hexString)
                    state.keyLookupsAwaitingLoad = awaiting
                    return watch
                }
                // Keyed as the waited answer is (`hash.hexString`), whatever case the row's hex had.
                state.publicKeyRequests[hash.hexString] = Self.publicKeyAnswer(state, hash)
                return watch

            case let .node(.client(.delegate(.propagationAccepted(hash)))):
                let hex = hash.hexString
                state.preparingHashes.remove(hex)
                state.inFlightSends.remove(hash)
                let finished = finishSendingInBackground(&state)
                let openPeer = state.openPeerHex
                let accepted: Bool? = true   // Optional on purpose, like `milestoneAt`.
                let milestoneAt: Date? = date.now
                // A retried send the node now holds: its "Message not sent" no longer applies.
                let withdraw = state.retriedSends.removeValue(forKey: hash).map(withdrawSendFailedNotice) ?? .none
                return .merge(finished, withdraw, .run { [database] send in
                    try await database.write { db in
                        // Same hash-collision hazard as `deliveryFailed` above: scope to outgoing
                        // rows only so an incoming row sharing this hash isn't rewritten.
                        // Delivered beats stored: the propagated copy can be accepted after the
                        // delivery copy was already proved, so leave delivered rows alone.
                        try Message.where {
                            $0.messageHash.eq(hex) && $0.status.neq(MessageStatus.delivered) && $0.isOutgoing
                        }
                            .update { $0.status = MessageStatus.propagated }
                            .execute(db)
                        // The node holds a copy whatever the status says, so Info reports it.
                        try Message.where { $0.messageHash.eq(hex) && $0.isOutgoing }
                            .update { $0.sentViaPropagation = accepted }
                            .execute(db)
                        // Info milestone: the FIRST acceptance time, including a late acceptance
                        // after "delivered" (the status stays delivered, the time is still news).
                        try Message.where { $0.messageHash.eq(hex) && $0.isOutgoing && $0.storedAt.is(nil) }
                            .update { $0.storedAt = milestoneAt }
                            .execute(db)
                        // A group copy carries its own hash in its delivery row (spec §3).
                        try GroupDelivery.applyOutcome(hash: hex, .stored, at: milestoneAt ?? .distantPast, db)
                        // A propagation node holding it counts as delivered for my photo and name (specs 2026-10-19, 2026-10-25).
                        try ProfilePhotoDelivery.applyOutcome(hash: hex, confirmed: true, db)
                        try ProfileNameDelivery.applyOutcome(hash: hex, confirmed: true, db)
                    }
                    try await reloadConversations(database, send)
                    if let openPeer {
                        try await reloadThread(database, openPeer, send)
                    }
                })

            case let .node(.client(.delegate(.deliveryConfirmed(hash)))):
                // The recipient proved receipt of the delivery copy (for opportunistic sends, via
                // ReTiCA single-packet proofs). Without this a delivered message would read "sending"
                // forever, because a proving peer never yields a later `deliveryFailed`.
                let hex = hash.hexString
                state.outgoingProgress[hex] = nil
                state.preparingHashes.remove(hex)
                // Idempotent: the propagated copy can also be accepted, before or after this.
                state.inFlightSends.remove(hash)
                let finished = finishSendingInBackground(&state)
                let openPeer = state.openPeerHex
                let milestoneAt: Date? = date.now
                // Optional on purpose, like `milestoneAt`: the update subscript takes an optional
                // expression, not a nil literal.
                let noReason: String? = nil
                // A retried send that got through: its "Message not sent" no longer applies.
                let withdraw = state.retriedSends.removeValue(forKey: hash).map(withdrawSendFailedNotice) ?? .none
                return .merge(finished, withdraw, .run { [database] send in
                    try await database.write { db in
                        // Same hash-collision hazard as `deliveryFailed` above: scope to outgoing
                        // rows only so an incoming row sharing this hash isn't rewritten.
                        try Message.where { $0.messageHash.eq(hex) && $0.isOutgoing }
                            .update {
                                $0.status = MessageStatus.delivered
                                // A failure reported before the proof no longer applies.
                                $0.failureReason = noReason
                            }
                            .execute(db)
                        // Info milestone: the FIRST proof time. A repeat proof never moves it.
                        try Message.where { $0.messageHash.eq(hex) && $0.isOutgoing && $0.deliveredAt.is(nil) }
                            .update { $0.deliveredAt = milestoneAt }
                            .execute(db)
                        try GroupDelivery.applyOutcome(hash: hex, .delivered, at: milestoneAt ?? .distantPast, db)
                        try ProfilePhotoDelivery.applyOutcome(hash: hex, confirmed: true, db)
                        try ProfileNameDelivery.applyOutcome(hash: hex, confirmed: true, db)
                    }
                    try await reloadConversations(database, send)
                    if let openPeer {
                        try await reloadThread(database, openPeer, send)
                    }
                })

            case let .node(.delegate(.messagesStored(entries))):
                // The store's own received time and stamp value go with the bytes: a launch hands
                // both back as they are, so it validates no stamp again (`PropagationRestore`).
                let rows = entries.map {
                    PropagationEntryRow(transientIdHex: $0.transientId.hexString,
                                        destinationHashHex: $0.destinationHash.hexString,
                                        lxmfData: $0.lxmfData,
                                        storedAt: $0.receivedAt,
                                        stampValue: $0.stampValue)
                }
                return .run { [database] _ in
                    try await database.write { db in
                        for row in rows {
                            try PropagationEntryRow.where { $0.transientIdHex.eq(row.transientIdHex) }
                                .delete().execute(db)
                            try PropagationEntryRow.insert { row }.execute(db)
                        }
                    }
                }

            case let .node(.delegate(.messagesPurged(ids))):
                let hexes = ids.map(\.hexString)
                return .run { [database] _ in
                    try await database.write { db in
                        try PropagationEntryRow.where { $0.transientIdHex.in(hexes) }.delete().execute(db)
                    }
                }

            case let .node(.delegate(.peersChanged(peers))):
                state.pnPeerCount = peers.count
                // One write at a time. This fires on every change to any peer, and a write encodes
                // megabytes: a list that arrives while one is out waits, and only the latest waits.
                guard !state.peerWriteOut else {
                    state.peersAwaitingWrite = peers
                    return .none
                }
                return writePeersEffect(&state, peers)

            case let .peersWritten(stored):
                state.peerWriteOut = false
                state.peersStored = stored
                guard let next = state.peersAwaitingWrite else { return .none }
                state.peersAwaitingWrite = nil
                return writePeersEffect(&state, next)

            case .propagationReadFailed:
                state.peerReadFailed = true
                return .none

            case let .rehydratePropagationStore(restore):
                // One library action: the stored entries put back first (nothing validated), then
                // the peers, already pruned to them. The peering settings follow, so they are in
                // place before node mode starts (which the interface-connected handler sends later).
                state.awaitingPeeringRehydrate = false
                // An interface that came up before this ran skipped node mode; start it now, last.
                // Turned on by the user: start it now in any case, as turning it on always has.
                let startNodeMode: Effect<Action> = state.nodeModeEnabled
                    && (!state.connectedInterfaces.isEmpty || state.nodeModeStartsAfterRead)
                    ? .send(.node(.setNodeMode(true))) : .none
                state.nodeModeStartsAfterRead = false
                return .concatenate(
                    .send(.node(.restore(restore))),
                    .send(.node(.setAutopeer(state.autopeerEnabled))),
                    .send(.node(.setStaticPeers(Self.staticPeerSet(state.staticPeerHexes)))),
                    startNodeMode)

            case let .setAutopeer(enabled):
                state.$autopeerEnabled.withLock { $0 = enabled }
                return .send(.node(.setAutopeer(enabled)))

            case let .addStaticPeer(input):
                let hex = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard isValidPeerAddress(hex), !state.staticPeerHexes.contains(hex) else { return .none }
                state.$staticPeerHexes.withLock { $0.append(hex) }
                return .send(.node(.setStaticPeers(Self.staticPeerSet(state.staticPeerHexes))))

            case let .removeStaticPeer(hex):
                guard state.staticPeerHexes.contains(hex) else { return .none }
                state.$staticPeerHexes.withLock { $0.removeAll { $0 == hex } }
                return .send(.node(.setStaticPeers(Self.staticPeerSet(state.staticPeerHexes))))

            case let .rehydrateDedup(seenHashes, downloadedTransientIds):
                // Forward to the library reducer — it inserts hashes into the RingSet and unions
                // the transient-ID set. No app-level state to update.
                return .send(.node(.client(.router(.rehydrateDedup(
                    seenHashes: seenHashes, downloadedTransientIds: downloadedTransientIds)))))

            case let ._unblocked(hex):
                let now = date.now
                let openPeer = state.openPeerHex
                let watched = state.watchedThread
                let retryWaiting: Effect<Action> = .run { [database, attachmentStore, attachmentCacheEvictor] send in
                    let (changed, removed) = try await database.write { db -> (Bool, [Attachment]) in
                        let result = try GroupPostFiling.fileWaiting(senderHex: hex, now: now, watchedGroup: watched, db)
                        let removed = try MessagePurge.deleteRows(ids: result.redundant.map(\.id),
                                                                  hashes: result.redundant.map(\.hash), db)
                        return (!result.filed.isEmpty || !result.redundant.isEmpty, removed)
                    }
                    guard changed else { return }
                    MessagePurge.deleteFiles(of: removed, attachmentStore: attachmentStore)
                    if !removed.isEmpty { await attachmentCacheEvictor.evict(removed.map(\.id)) }
                    try await reloadConversations(database, send)
                    if let openPeer { try await reloadThread(database, openPeer, send) }
                    try await refreshBadge(database)
                }
                return .concatenate(retryWaiting, recheckUnverified(state, peers: [hex]))

            case let .node(.client(.router(.messagesDownloaded(transientIds)))),
                 let .node(.client(.router(.propagatedMessagesDeliveredLocally(transientIds)))):
                // Persist the newly-downloaded transient IDs so a cold start doesn't re-request
                // them on the next sync. An empty batch requires no write. The second pattern is
                // propagated messages our own node delivered locally (a peer or uploader synced
                // them in): the router marks them downloaded, so they must survive a relaunch too.
                guard !transientIds.isEmpty else { return .none }
                let tidRows = transientIds.map {
                    DownloadedTransientIdRow(transientIdHex: $0.hexString, storedAt: date.now)
                }
                return .run { [database] _ in
                    try await database.write { db in
                        for tidRow in tidRows {
                            try DownloadedTransientIdRow
                                .where { $0.transientIdHex.eq(tidRow.transientIdHex) }
                                .delete().execute(db)
                            try DownloadedTransientIdRow.insert { tidRow }.execute(db)
                        }
                        // downloadedTransientIds is deliberately NOT pruned — see
                        // DownloadedTransientIdRow for the ruling and revisit trigger.
                    }
                }

            case let .node(.client(.delegate(.deliveryProgress(hash, fraction)))):
                // Monotonic per message: a retry restarts the wire transfer, the bar does not.
                let hex = hash.hexString
                let clamped = min(max(fraction, 0), 1)
                state.outgoingProgress[hex] = max(state.outgoingProgress[hex] ?? 0, clamped)
                return .none

            case let .cancelSendTapped(id):
                // Only our own message, still sending, with a hash the node can act on.
                guard let message = state.threadMessages.first(where: { $0.id == id }),
                      message.isOutgoing, message.status == MessageStatus.sending,
                      let hash = Data(hexString: message.messageHash), !hash.isEmpty
                else { return .none }
                return .send(.node(.client(.cancelOutbound(messageHash: hash))))

            case let .retryTapped(id):
                guard let message = state.threadMessages.first(where: { $0.id == id }), message.isOutgoing,
                      !message.isTimerChange, !message.isGroupEvent
                else { return .none }
                let openPeer = state.openPeerHex
                if let groupHex = message.groupHex {
                    // A group post: its failed copies wait again and go out like a new post's, to
                    // the members with a path at once and to the rest once their path answers.
                    let failedMembers = Set((state.deliveriesByMessageId[id] ?? [])
                        .filter { $0.status == MessageStatus.failed }.map(\.memberHex))
                    return groupHandOver(&state, groupHex: groupHex, members: failedMembers, now: date.now,
                                         dispatchGroupHex: groupHex) { db in
                        try resetFailedGroupCopies(messageId: id, db)
                    }
                }
                guard message.status == MessageStatus.failed else { return .none }
                let identity = state.identity
                let now = date.now
                let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
                let myVersion = state.myPhotoVersion
                let myWireName = state.myWireName
                let imageAllowed = state.profilePhotoMayRide
                let avatarStore = self.avatarStore
                let attachmentStore = self.attachmentStore
                // Reserved like `sendTapped`'s send, until the rebuilt message is handed over.
                state.pendingHandOvers += 1
                return .run { [database] send in
                    var rehashed: [String: String] = [:]
                    try await handingOver(send) {
                        guard let rebuilt = try await rebuildForRetry(
                            database, attachmentStore, id: id, identity: identity, now: now,
                            myVersion: myVersion, myWireName: myWireName, myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(),
                            imageAllowed: imageAllowed)
                        else { return }
                        rehashed[rebuilt.oldHash] = rebuilt.newHash
                        await send(.retryHandedOver(messageHash: rebuilt.message.hash, peerHex: message.peerHex))
                        await send(.node(.client(.sendMessage(message: rebuilt.message,
                                                              fallbackToPropagation: fallbackToPropagation))))
                    }
                    // The composer's reply target follows the new hash, as after the launch resend.
                    if !rehashed.isEmpty { await send(.orphansRehashed(rehashed)) }
                    try await reloadConversations(database, send)
                    if let openPeer { try await reloadThread(database, openPeer, send) }
                }

            case let .retryHandedOver(hash, peerHex):
                state.retriedSends[hash] = peerHex
                return .none

            case let .sendFailedNotificationTapped(hex):
                // The notification carries only the conversation's hex; a group id and a peer
                // address are the same length, so the groups table tells them apart.
                return .run { [database] send in
                    let isGroup = try await database.read { try ChatGroup.fetch(hex, $0) } != nil
                    await send(isGroup ? .openGroupConversation(hex) : .startConversation(hex))
                }

            case let .node(.client(.sendMessage(message, _))):
                state.inFlightSends.insert(message.hash)
                // Handed over after the sockets closed for the background (a group copy dispatched
                // there, or a hand-over that outlived its background time): hold its retries until
                // an interface or the foreground comes back (A3). Not while time is held or still
                // being asked for: the sockets are open then, and the send should go.
                guard !state.isForeground, state.backgroundTaskID == nil, state.hubSocketsClosed,
                      !state.heldForBackground else { return .none }
                state.heldForBackground = true
                return applyOutboundHold(&state)

            case let .node(.client(.endpoint(.delegate(.ratchetsChanged(destinationHash, ring))))):
                // The whole ring after a rotation, private keys: replace the saved one at once, in
                // the reducer, so two rotations can't be written out of order. A rotation happens
                // at most once per `Transport.ratchetInterval` (30 min), so this synchronous
                // Keychain write is rare. A failure is logged (never the keys) and the next
                // rotation, or `.backgrounded`, writes the whole ring again.
                // An empty ring is ignored: it must never replace a saved one. Transport never
                // reports one (each rotation inserts a key); the store refuses it too.
                guard !ring.isEmpty else { return .none }
                if !ownRatchetStore.save(destinationHash, ring) {
                    AppFeature.inbound.error("own ratchet ring not saved: \(ring.count, privacy: .public) keys would be lost on relaunch")
                }
                return .none

            case let .node(.client(.endpoint(.delegate(.destinationStampGenerated(destinationHash, stamp, value))))):
                // Mined once per destination (an identity's first launch, or after a stamp stopped
                // fitting). The time it took is the gap between this line and the `announce held`
                // line before it in the device log.
                destinationStampStore.save(destinationHash, stamp)
                AppFeature.inbound.notice("destination stamp mined for \(destinationHash.prefix(4).map { String(format: "%02x", $0) }.joined(), privacy: .public): value \(value, privacy: .public), saved")
                return .none

            case .node, .binding, .pushRegistrationTimedOut, .unregisterFromHub:
                return .none

            // The contact-link arms live in `ContactLinksReducer` (AppFeature+ContactLinks.swift).
            case .linkContactTapped, .contactsAccessResolved, .dismissContactsDenied, .linkPickerDismissed,
                 .contactPicked, .replaceLinkConfirmed, .cancelLinkCollision, .unlinkContact,
                 .markContactVerified, .confirmationReceived, .dismissVerifyPrompt, .conflictReported,
                 .resolveConflict, .contactNameRefreshed, .contactRowAppeared, .contactCardLoaded,
                 .contactLinksLoaded, .setContactMirror, .contactLinkSheetAppeared, .importCandidatesFound,
                 .importContactLinks:
                return .none

            // The blocking arms live in `BlockingReducer` (AppFeature+Blocking.swift).
            case .blockPeer, .unblockPeer, .blockedPeersLoaded, .reportPeer, .reportDraftReady, .reportDismissed:
                return .none

            // The profile-photo arms live in `ProfilePhotoReducer` (AppFeature+ProfilePhoto.swift).
            case .profilePhotoPicked, .profilePhotoSaved, .profilePhotoFailed, .removeProfilePhotoTapped,
                 .myPhotoFileMissing, .peerProfilesLoaded, .peerProfileUpdated:
                return .none

            // The Meshtastic picker arms live in `MeshtasticSettingsReducer` (AppFeature+Meshtastic.swift).
            case .chooseRadioTapped, .chooseMeshCoreRadioTapped, .chooseRNodeRadioTapped, .radioPicker:
                return .none

            // The MeshCore key arms live in `MeshCoreSettingsReducer` (AppFeature+MeshCore.swift).
            case .meshCoreGenerateKeyTapped, .meshCorePasteKeyOpened, .meshCoreCopyKeyTapped,
                 .meshCoreKeyDidChange:
                return .none

            // The RNode settings arms live in `RNodeSettingsReducer` (AppFeature+RNode.swift).
            case .rnodeFrequencyTextChanged, .rnodeBandwidthTextChanged, .rnodeSpreadingFactorChanged,
                 .rnodeCodingRateChanged, .rnodeTXPowerChanged:
                return .none
            }
        }
        // A new service address (propagation node, static peer, push hub) is a peer of interest. One
        // that is replaced stays until the next launch. An `.onChange` on the service addresses,
        // except that node traffic (announces, ticks, packets) is not compared: no node action
        // changes a setting, and reading the settings twice on every one of them is not free.
        .watchingNewServiceAddresses()

        Reduce { state, action in
            // Push registration over the hub's link (spec amendment A2). Translate the actions the
            // flow cares about into its events, run it, and turn its commands into endpoint actions.
            let event: RegistrationLinkFlow.Event?
            switch action {
            case let .push(.delegate(.sendRegistration(hub, path, data))):
                if path == RegistrationWire.unregisterPath {
                    // Never buffered (backlog item 1): a stale unregister resumed on a later
                    // connect would `.start`-cancel a live registration. Best effort — the hub
                    // expires registrations on its own — so an unreachable hub settles at once.
                    guard state.node.client.endpoint.transport.reachableLearned(hub) != nil else {
                        return .send(.pushRegistrationSettled)
                    }
                    event = .start(hub: hub, path: path, data: data, hubKnown: true)
                    break
                }
                // I1: `sendRegistration` fired at launch races the socket — `learned[hub]` can
                // exist (rehydrated from the previous session) while the interface itself is not
                // up yet, so `openLink` would fail `.pathStale` at once; an unknown hub would send
                // a path request nothing can answer. Buffer until the push node's interface actually
                // connects, then `interfaceConnected` resumes this with the real check below.
                let hubID = state.pushNode?.interfaceID
                guard let hubID, state.connectedInterfaces.contains(hubID) else {
                    state.pendingPushRegistration = PendingPushRegistration(hub: hub, path: path, data: data)
                    event = nil
                    break
                }
                let known = state.node.client.endpoint.transport.reachableLearned(hub) != nil
                event = .start(hub: hub, path: path, data: data, hubKnown: known)
            case let .node(.client(.endpoint(.delegate(.pathLearned(hash, _))))):
                event = .pathLearned(hash)
            case let .node(.client(.endpoint(.delegate(.linkEstablished(linkID, hash))))):
                event = .linkEstablished(linkID: linkID, destinationHash: hash)
            case let .node(.client(.endpoint(.delegate(.linkFailed(hash, _))))):
                event = .linkFailed(destinationHash: hash)
            case let .node(.client(.endpoint(.delegate(.linkClosed(linkID, _))))):
                event = .linkClosed(linkID: linkID)
            case let .node(.client(.endpoint(.delegate(.responseReceived(linkID, _, data))))):
                event = .responseReceived(linkID: linkID, data: data)
            case let .node(.client(.endpoint(.delegate(.requestFailed(linkID, _))))):
                event = .requestFailed(linkID: linkID)
            case .pushRegistrationTimedOut:
                event = .timedOut
            case let .unregisterFromHub(hub):
                // A node edit moved the push role off `hub` (backlog item 1). Same rule as the
                // push feature's own unregister above: run only against a reachable hub.
                guard state.node.client.endpoint.transport.reachableLearned(hub) != nil else {
                    return .send(.pushRegistrationSettled)
                }
                event = .start(hub: hub, path: RegistrationWire.unregisterPath,
                               data: RegistrationWire.unregisterRequest(), hubKnown: true)
            default:
                event = nil
            }
            guard let event else { return .none }
            let commands = state.pushRegistrationFlow.handle(event)
            var effects: [Effect<Action>] = []
            if case .start = event {
                effects.append(
                    .run { [clock] send in
                        try await clock.sleep(for: AppFeature.pushRegistrationTimeout)
                        await send(.pushRegistrationTimedOut)
                    }
                    .cancellable(id: CancelID.pushRegistration, cancelInFlight: true)
                )
            }
            let identity = state.identity
            // Commands run IN ORDER (`identify` must precede `sendRequest`, or the hub answers
            // `not_identified`): concatenate the sends, and merge only the timer alongside.
            var ordered: [Effect<Action>] = []
            for command in commands {
                switch command {
                case let .requestPath(hub):
                    ordered.append(.send(.node(.client(.endpoint(.requestPath(destinationHash: hub))))))
                case let .openLink(hub):
                    ordered.append(.send(.node(.client(.endpoint(.openLink(destinationHash: hub))))))
                case let .identify(linkID):
                    ordered.append(.send(.node(.client(.endpoint(.identifyOverLink(linkID: linkID, identity: identity))))))
                case let .sendRequest(linkID, path, data):
                    ordered.append(.send(.node(.client(.endpoint(.sendRequestOverLink(linkID: linkID, path: path, data: data))))))
                case let .closeLink(linkID):
                    ordered.append(.send(.node(.client(.endpoint(.closeLink(linkID: linkID))))))
                case let .finished(result):
                    switch result {
                    case let .success(data):
                        ordered.append(.cancel(id: CancelID.pushRegistration))
                        ordered.append(.send(.push(.registrationResponse(.success(data)))))
                        ordered.append(.send(.pushRegistrationSettled))
                    case .failure(.cancelled):
                        // I2: a cancellation is caused by a newer attempt's `.start`, whose own
                        // timer was just armed with `cancellable(id:, cancelInFlight: true)` —
                        // that already retired the old timer. Cancelling here too would hit the
                        // SAME CancelID and retire the NEW attempt's timer instead (a stray cancel
                        // on an otherwise-idle flow is a no-op, so this is not merely redundant,
                        // it is actively wrong). The newer attempt reports its own result;
                        // forwarding this one would land on it — and it settles for both.
                        break
                    case let .failure(failure):
                        ordered.append(.cancel(id: CancelID.pushRegistration))
                        ordered.append(.send(.push(.registrationResponse(.failure(RegistrationFailure(failure))))))
                        ordered.append(.send(.pushRegistrationSettled))
                    }
                }
            }
            if !ordered.isEmpty { effects.append(.concatenate(ordered)) }
            return effects.isEmpty ? .none : .merge(effects)
        }

        ContactLinksReducer()
        BlockingReducer()
        ProfilePhotoReducer()
        MeshtasticSettingsReducer()
        MeshCoreSettingsReducer()
        RNodeSettingsReducer()
        MeshtasticRadioReducer()
        MeshCoreRadioReducer()
        RNodeRadioReducer()
        BLESlotReducer()
        // Last, after `BlockingReducer` and everything else: it fingerprints the state the whole
        // action left, so a change made by any arm above schedules the write (spec 2026-11-05 §4).
        SenderDirectoryReducer()
    }

    /// Re-checks the stored unverified rows of each sender in `peers` whose identity the transport
    /// recalls (`endpoint.recall(destinationHash:)`: the known row, else the learned one; spec
    /// 2026-10-28). Both rows come from a signed announce, so the key is authenticated, and the known
    /// row outlives the path, so a sender whose path has expired is still checked. One read asks
    /// which of these senders have stored bytes. When rows changed, the list and the open thread
    /// reload, removed attachments leave the image cache, and the badge is recomputed.
    /// Peers of interest whose rows state now holds (a working-set load landed, or they were watched
    /// with their rows already in state): what a live path would have done. Those with a usable path
    /// join the Send gate and their waiting group copies go; every one is re-checked, since a known
    /// row without a path still carries the identity the stored messages need.
    private func admitLoadedPeers(_ state: inout State, _ peers: Set<Data>) -> Effect<Action> {
        guard !peers.isEmpty else { return .none }
        let transport = state.node.client.endpoint.transport
        let reachable = Set(peers.filter { transport.reachableLearned($0) != nil }.map(\.hexString))
        if !reachable.isEmpty {
            var gate = state.reachablePeers
            for hex in reachable { gate.insert(hex) }
            state.reachablePeers = gate
        }
        return .merge(
            groupDispatchEffect(state, members: reachable),
            recheckUnverified(state, peers: peers.map(\.hexString).sorted()))
    }

    /// A scanned contact key, saved against the peer's loaded rows. An existing entry came from a
    /// signed announce and may carry the peer's link cost, ratchet and app data: overwriting it with a
    /// fresh, cost-less one would send the next link unstamped, so a key the transport already
    /// recalls is left alone.
    private func saveScannedKey(_ state: State, _ contact: ScannedContact) -> Effect<Action> {
        guard let key = contact.publicKey,
              let identity = Identity(publicKey: key),
              let hash = Data(hexString: contact.addressHex), hash.count == 16,
              state.node.client.endpoint.recall(destinationHash: hash) == nil
        else { return .none }
        let entry = KnownDestination(identity: identity, appData: nil, lastHeard: transportDate.now)
        // Written at once: no announce saves this row, and the Mac never sends
        // `.backgrounded`, so a scan of an offline peer could otherwise be lost on quit.
        return .merge(
            .send(.node(.client(.endpoint(.transport(.rehydrateKnownDestinations([hash: entry])))))),
            .run { [destinationStore] _ in
                await destinationStore.save([DestinationStore.Record(hash: hash, known: entry)])
                await destinationStore.flush()
            })
    }

    /// The answer to a tapped announce row: the key the transport recalls for the peer (its known
    /// row, else its learned one; both come from a signed announce, so the key is authenticated).
    private static func publicKeyAnswer(_ state: State, _ hash: Data) -> PublicKeyRequestStatus {
        if let identity = state.node.client.endpoint.recall(destinationHash: hash) {
            return .received(publicKeyHex: identity.publicKey.hexString)
        }
        return .failed(reason: "key unknown (no announce heard)")
    }

    private func recheckUnverified(_ state: State, peers: [String]) -> Effect<Action> {
        let endpoint = state.node.client.endpoint
        let checks: [(hex: String, identity: Identity)] = peers.compactMap { hex in
            guard let hash = Data(hexString: hex),
                  let identity = endpoint.recall(destinationHash: hash) else { return nil }
            return (hex, identity)
        }
        guard !checks.isEmpty else { return .none }
        // Our lxmf.delivery hash is deterministic from our identity, so the check does not wait for
        // `registerDelivery` (which runs at `interfaceConnected`, after the launch pass).
        let deliveryHash: Data? = LXMessage.deliveryHash(identityHash: state.identity.hash)
        let openPeer = state.openPeerHex
        // The names group lines show, as `receiveGroupControl` resolves them on arrival.
        // A copy of this action's state, never mutated, read only for names: unchecked because
        // `State` is not `Sendable`.
        let nameSnapshot = UncheckedSendable(state)
        let names: @Sendable (String) -> String? = { hex in nameSnapshot.value.peerDisplayName(hex) }
        let signalsDirectory = senderDirectoryWriter.isEnabled
        let now = date.now
        let watched = state.watchedThread
        let me = state.myAddressHex
        return .run { [database, attachmentStore, attachmentCacheEvictor] send in
            let pending = Set(try await UnverifiedRecheck.pendingPeers(database, among: checks.map(\.hex)))
            var changed = false
            var removed: [UUID] = []
            var groups = UnverifiedRecheck.GroupChanges()
            // Senders with a stored message that verified just now: their identity is what it needs,
            // so it is saved now if still waiting for the learned-table debounce
            // (`.storedSendersIdentified`). A forged row (removed, nothing verified) saves nothing.
            var verifiedSenders = Set<Data>()
            for check in checks where pending.contains(check.hex) {
                // A pending sender's stored rows are verified or removed, so it usually changed;
                // a blocked sender is skipped by `run` and changes nothing, and the reload below
                // then only costs its reads.
                let result = try await UnverifiedRecheck.run(database, attachmentStore: attachmentStore,
                                                            sourceHex: check.hex, identity: check.identity,
                                                            deliveryHash: deliveryHash, now: now,
                                                            watchedGroup: watched, names: names)
                changed = true
                removed += result.removed
                groups.rostersChanged.formUnion(result.groups.rostersChanged)
                groups.creatorResends.formUnion(result.groups.creatorResends)
                if result.verified > 0, let hash = Data(hexString: check.hex) { verifiedSenders.insert(hash) }
            }
            if !verifiedSenders.isEmpty { await send(.storedSendersIdentified(verifiedSenders)) }
            guard changed else { return }
            // As `receiveGroupControl` does for a control message verified on arrival.
            for groupHex in groups.creatorResends.sorted() { await send(.groupRosterChanged(groupHex: groupHex)) }
            // And as it does for any other applied roster: its members and creator matter now.
            for groupHex in groups.rostersChanged.subtracting(groups.creatorResends).sorted() {
                try await watchGroupPeers(database, groupHex: groupHex, me: me, send)
            }
            if signalsDirectory, !groups.rostersChanged.isEmpty { await send(.senderDirectoryGroupsChanged) }
            if !removed.isEmpty { await attachmentCacheEvictor.evict(removed) }
            try await reloadConversations(database, send)
            if let openPeer { try await reloadThread(database, openPeer, send) }
            try await refreshBadge(database)
        }
    }

    /// The open thread is being looked at again (`.foregrounded`, `.chatAppeared`): stamp its
    /// unstamped rows (first view, spec §3) and reload it if any changed, but only while ChatView is
    /// on screen (amendment A11). Rows that fell due meanwhile are purged and the sleeper re-armed
    /// either way. The badge is recomputed either way too.
    private func viewOpenThreadEffect(_ state: State) -> Effect<Action> {
        let openPeer = state.openPeerHex
        let chatVisible = state.chatVisible
        return .run { [database, attachmentStore, attachmentCacheEvictor, now = date.now] send in
            if let openPeer, chatVisible, try await stampViewed(database, openPeer, now: now) > 0 {
                try await reloadThread(database, openPeer, send)
            }
            // Unread badge (spec 2026-10-25): the same "on screen" read marks the thread read, for
            // groups and untimed threads too; with no chat on screen the count is still refreshed.
            if let openPeer, chatVisible {
                try await markConversationRead(openPeer, at: now, database)
            } else {
                try await refreshBadge(database)
            }
            try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
        }
    }

    /// Withdraws the delivered "Message not sent" notification for `hex` (a peer or a group): the
    /// user opened that chat, or a retried send in it got through.
    private func withdrawSendFailedNotice(_ hex: String) -> Effect<Action> {
        .run { [localNotifications] _ in
            await localNotifications.removeDelivered(ids: [SendFailedNotification.id(peerHex: hex)])
        }
    }

    /// A message that will not go out: `failed` or `cancelled`, with the reason the Info sheet
    /// shows. The status guards keep a stored or delivered row as it is (a success is never
    /// clobbered) and a cancelled one too (the user's cancel is terminal, and a later failure
    /// report for it must not rewrite its reason). `messageHash` alone is not unique (an incoming
    /// row can share it) so only outgoing rows are touched, and `failedAt` records the FIRST
    /// failure time only.
    private func markUndeliverable(_ state: inout State, _ hash: Data, status: String, reason: String?) -> Effect<Action> {
        let hex = hash.hexString
        state.outgoingProgress[hex] = nil
        state.preparingHashes.remove(hex)
        state.inFlightSends.remove(hash)
        state.retriedSends[hash] = nil
        let finished = finishSendingInBackground(&state)
        let openPeer = state.openPeerHex
        let milestoneAt: Date? = date.now
        // The chat the user is looking at right now, if any: a failure there shows in the bubble,
        // anywhere else it posts a local notification (brief 2026-10-21).
        let watchedChat = state.isForeground && state.chatVisible ? openPeer?.lowercased() : nil
        let notifyOnFailure = status == MessageStatus.failed
        return .merge(finished, .run { [database, localNotifications] send in
            let failedChat: String? = try await database.write { db in
                let failedChat = notifyOnFailure ? try conversationNewlyFailing(hash: hex, db) : nil
                try Message.where {
                    $0.messageHash.eq(hex)
                        && $0.status.neq(MessageStatus.propagated)
                        && $0.status.neq(MessageStatus.delivered)
                        && $0.status.neq(MessageStatus.cancelled)
                        && $0.isOutgoing
                }
                    .update {
                        $0.status = status
                        $0.failureReason = reason
                    }
                    .execute(db)
                try Message.where { $0.messageHash.eq(hex) && $0.isOutgoing && $0.failedAt.is(nil) }
                    .update { $0.failedAt = milestoneAt }
                    .execute(db)
                try GroupDelivery.applyOutcome(hash: hex, status == MessageStatus.cancelled ? .cancelled : .failed,
                                               at: milestoneAt ?? .distantPast, db)
                // The photo and name it carried did not arrive: the next message attaches them again.
                try ProfilePhotoDelivery.applyOutcome(hash: hex, confirmed: false, db)
                try ProfileNameDelivery.applyOutcome(hash: hex, confirmed: false, db)
                return failedChat
            }
            if let failedChat, failedChat.lowercased() != watchedChat {
                await localNotifications.post(
                    id: SendFailedNotification.id(peerHex: failedChat), title: SendFailedNotification.title,
                    body: SendFailedNotification.body, threadID: SendFailedNotification.id(peerHex: failedChat),
                    userInfo: SendFailedNotification.userInfo(peerHex: failedChat))
            }
            try await reloadConversations(database, send)
            if let openPeer {
                try await reloadThread(database, openPeer, send)
            }
        })
    }

    /// The latched last sync and last mail belong to the node that served them: when the effective
    /// node changes (or is cleared), forget both, so Settings does not show the old node's times
    /// and the connect rule's window (`interfaceConnectSyncs`) does not hold back a connect that
    /// would reach the NEW node for the first time. (The identity, and so the profile, is fixed for
    /// the life of the store.)
    private func forgetLastSyncIfNodeChanged(_ state: inout State, from before: String) {
        guard state.effectivePropagationNodeHex != before else { return }
        state.lastSyncCompletedAt = nil
        state.lastMailSync = nil
    }

    /// The open Announces sheet's page reads: one now (`open` freezes the order when `opening`,
    /// `page` keeps it), then a `page` every `announceRefreshInterval`. Replaces the one in flight,
    /// so a search change reads at once and the refresh carries the new text. The contact names are
    /// those of when the effect started.
    private func announceRefreshEffect(_ state: State, opening: Bool) -> Effect<Action> {
        let client = announceListClient
        let clock = clock
        let names = AnnounceList.contactNames(state.contactLinks)
        let search = state.announceSearch
        return .run { send in
            // A nil read (failed, cancelled, or closed meanwhile) sends nothing: the sheet keeps
            // the page it has.
            if let first = opening ? await client.open(names, search) : await client.page(names, search) {
                await send(.announcePageLoaded(first))
            }
            while true {
                try await clock.sleep(for: Self.announceRefreshInterval)
                if let page = await client.page(names, search) { await send(.announcePageLoaded(page)) }
            }
        }
        .cancellable(id: CancelID.announceRefresh, cancelInFlight: true)
    }

    /// The open Diagnostics screen's reads: one now, then one every `diagnosticsRefreshInterval`.
    /// A read that fails sends nothing, so the screen keeps its last figures rather than zeros.
    private func diagnosticsRefreshEffect() -> Effect<Action> {
        let database = database
        let clock = clock
        return .run { send in
            func read() async -> DiagnosticsStored? {
                try? await database.read {
                    try DiagnosticsStored.read($0, rowLimit: DiagnosticsSnapshot.screenTableRowLimit)
                }
            }
            if let first = await read() { await send(.diagnosticsStoredLoaded(first)) }
            while true {
                try await clock.sleep(for: Self.diagnosticsRefreshInterval)
                if let stored = await read() { await send(.diagnosticsStoredLoaded(stored)) }
            }
        }
        .cancellable(id: CancelID.diagnosticsRefresh, cancelInFlight: true)
    }

    /// Starts the periodic sync timer when it is wanted and not running, stops it when it runs
    /// and is no longer wanted (`State.periodicSyncWanted`); otherwise nothing. Called wherever an
    /// input changes: an interface up or down, the background and the foreground, a new
    /// propagation node. Unlike the re-announce ticker, which runs for the life of the store,
    /// this one runs only while it can do something, and an armed timer is never restarted, so a
    /// second interface coming up does not move its next tick.
    ///
    /// Each start has its own generation and cancel ID: a `.run`'s cancel ID is registered only
    /// when its task starts, so a stop that came before a just-started timer's task would miss
    /// it. Such a timer's first tick finds a stale generation and cancels itself.
    private func periodicSyncEffect(_ state: inout State) -> Effect<Action> {
        if state.periodicSyncWanted {
            guard !state.periodicSyncArmed else { return .none }
            state.periodicSyncArmed = true
            state.periodicSyncGeneration += 1
            let generation = state.periodicSyncGeneration
            return .run { [clock] send in
                for await _ in clock.timer(interval: AppFeature.propagationSyncInterval) {
                    await send(.periodicSyncDue(generation: generation))
                }
            }
            .cancellable(id: CancelID.periodicSync(generation))
        }
        guard state.periodicSyncArmed else { return .none }
        state.periodicSyncArmed = false
        return .cancel(id: CancelID.periodicSync(state.periodicSyncGeneration))
    }

    /// Disconnects every TCP client: the hub's side of a suspended app's socket never goes
    /// dormant otherwise (see `.backgrounded`). BLE peers are left to run on their own terms.
    private func closeHubSockets(_ state: inout State) -> Effect<Action> {
        state.hubSocketsClosed = true
        return .merge(state.node.client.endpoint.tcpClients.ids.map {
            .send(.node(.client(.endpoint(.tcpClients(.element(id: $0, action: .disconnect))))))
        })
    }

    /// Forgets a pushed packet Transport has resolved and deletes its inbox entry; nothing for a
    /// packet that was not pushed (one the socket delivered).
    private func removePushEntry(_ state: inout State, packetHash: Data) -> Effect<Action> {
        guard let raw = state.pendingPushPackets.removeValue(forKey: packetHash) else { return .none }
        let inbox = state.push.storage.inbox
        return .run { _ in _ = try? inbox.remove(raw) }
    }

    /// Gives back the background time held for sends in flight, if any, and stops waiting for it
    /// to run out (iOS's expiry and the early deadline both). Clearing the id first makes it once only.
    private func endBackgroundTask(_ state: inout State) -> Effect<Action> {
        guard let id = state.backgroundTaskID else { return .none }
        state.backgroundTaskID = nil
        return .merge(.cancel(id: CancelID.backgroundTask), .cancel(id: CancelID.backgroundDeadline),
                      .run { [backgroundTask] _ in await backgroundTask.end(id) })
    }

    /// A send settled or a hand-over ended. If nothing is left in flight or being handed over and
    /// the app is in the background on borrowed time, close the sockets now and give the time back
    /// (amendment A4).
    private func finishSendingInBackground(_ state: inout State) -> Effect<Action> {
        guard !state.isForeground, state.inFlightSends.isEmpty, state.pendingHandOvers == 0,
              state.backgroundTaskID != nil else { return .none }
        let close = closeHubSockets(&state)
        return .merge(close, endBackgroundTask(&state))
    }

    /// The fields of an outgoing one-to-one message, in wire order: the attachment (0x05 file or
    /// 0x06 image) first, then the reply (0x30 with the original's hash, 0x31 with the quote, which
    /// is left out when nil or empty), the disappearing-messages timer, my profile photo, and my
    /// display name (`name`, the `ProfileNameOutbox` plan's fields) last.
    /// `sendTapped` and the launch resend both build their fields here, so a resent orphan
    /// carries what its first send did.
    static func outgoingFields(attachment: (kind: String, name: String, data: Data)?,
                               replyTo: Data?, replyQuote: String?, expirySeconds: Int?,
                               photo: ProfilePhotoOutbox.Plan,
                               name: [MsgPackValue.IntPair] = []) -> [MsgPackValue.IntPair] {
        var fields: [MsgPackValue.IntPair] = []
        if let attachment {
            fields += attachment.kind == AttachmentKind.image
                ? AttachmentWire.encodeImage(attachment.data)
                : AttachmentWire.encodeFile(name: attachment.name, data: attachment.data)
        }
        if let replyTo, !replyTo.isEmpty {
            fields += ReplyWire.encode(replyTo: replyTo, quote: replyQuote ?? "")
        }
        if let expirySeconds { fields += ExpiryWire.encode(seconds: expirySeconds) }
        return fields + photo.fields + name
    }

    /// The outgoing LXMessage and its `sending` row. Outgoing Info metadata: `wireSize` is the
    /// unstamped packed size (LXMFNode adds any stamp downstream, where the app cannot see it, hence
    /// no stampState either). `packed` is a computed re-encode, so it is read once.
    static func outgoing(identity: Identity, peer: Data, peerHex: String, text: String, now: Date,
                         fields: [MsgPackValue.IntPair],
                         replyToHash: String?, replyQuote: String?,
                         expirySeconds: Int? = nil, expiresAt: Date? = nil,
                         isTimerChange: Bool = false) -> (LXMessage, Message) {
        let msg = LXMessage.create(
            source: identity,
            destinationHash: peer,
            timestamp: now.timeIntervalSince1970,
            title: Data(),
            content: Data(text.utf8),
            fields: fields
        )
        let packed = msg.packed
        let row = Message(
            id: UUID(),
            peerHex: peerHex,
            isOutgoing: true,
            body: text,
            timestamp: now,
            status: MessageStatus.sending,
            validated: false,
            messageHash: msg.hash.hexString,
            senderTimestamp: now,
            sentViaPropagation: false,
            wireSize: packed.count,
            titleSize: msg.title.count,
            contentSize: msg.content.count,
            fieldKeys: MessageMetadata.fieldKeys(msg.fields),
            replyToHash: replyToHash,
            replyQuote: replyQuote,
            expirySeconds: expirySeconds,
            expiresAt: expiresAt,
            isTimerChange: isTimerChange
        )
        return (msg, row)
    }

    /// An outgoing event line (spec §3): a system line with `isGroupEvent`, carrying `control` to
    /// the members through its delivery rows. `status` starts as `sending` and is derived from the
    /// delivery rows from then on (`GroupDelivery.refreshDerivedStatus`).
    static func groupEventRow(groupHex: String, me: String, body: String, control: String?, now: Date) -> Message {
        Message(id: UUID(), peerHex: me, isOutgoing: true, body: body, timestamp: now,
                status: MessageStatus.sending, validated: false, messageHash: "",
                senderTimestamp: now, fieldKeys: "", groupHex: groupHex, isGroupEvent: true, groupControl: control)
    }

    /// One member's copy of a group row (spec §3, amendment A3). The title is the group name; the
    /// fields follow the row's kind: a post carries its reply fields then the group and post ids,
    /// a roster line the group's current roster (an empty one, with the delete body, once the
    /// group is dissolved), a leave line the leave marker. `timestamp` is the dispatch time, so a
    /// re-sent copy has a fresh hash. nil when an id does not decode. `profileFields` (my profile
    /// photo, spec 2026-10-19) are appended to a post copy only.
    static func groupCopy(of row: Message, to member: Data, group: ChatGroup, members: [String],
                          identity: Identity, myName: String, timestamp: Double,
                          profileFields: [MsgPackValue.IntPair] = []) -> LXMessage? {
        guard let groupId = Data(hexString: group.groupHex), groupId.count == GroupWire.idLength else { return nil }
        let title = Data(GroupWire.trimName(group.name).utf8)
        let body: String
        let fields: [MsgPackValue.IntPair]
        switch row.groupControl {
        case GroupControl.roster?:
            let roster = members.compactMap { Data(hexString: $0) }.filter { $0.count == GroupWire.idLength }
            body = group.state == GroupState.dissolved
                ? GroupEventText.deleteBody(who: myName, name: group.name)
                : GroupEventText.rosterBody(inviter: myName, name: group.name)
            fields = GroupWire.encodeRoster(groupId: groupId, name: group.name, members: roster, revision: group.revision)
        case GroupControl.leave?:
            body = GroupEventText.leaveBody(who: myName, name: group.name)
            fields = GroupWire.encodeLeave(groupId: groupId)
        default:
            guard let postId = row.groupPostId.flatMap({ Data(hexString: $0) }), postId.count == GroupWire.idLength
            else { return nil }
            var replyFields: [MsgPackValue.IntPair] = []
            if let replyTo = row.replyToHash.flatMap({ Data(hexString: $0) }), !replyTo.isEmpty {
                replyFields = ReplyWire.encode(replyTo: replyTo, quote: row.replyQuote ?? "")
            }
            body = row.body
            fields = replyFields + GroupWire.encodePost(groupId: groupId, postId: postId) + profileFields
        }
        return LXMessage.create(source: identity, destinationHash: member, timestamp: timestamp,
                                title: title, content: Data(body.utf8), fields: fields)
    }

    /// Resend on launch: rebuilds the previous run's orphans (`rebuildOrphans`), hands each one to
    /// the node, then ends the reservation the reducer made in `pendingHandOvers`, and reloads.
    /// A rebuild that throws changed nothing (one write), so `orphanResendFailed` lets the next
    /// `interfaceConnected` try again.
    private func resendOrphansEffect(_ state: State, launchedAt: Date) -> Effect<Action> {
        let identity = state.identity
        let now = date.now
        // Copies this run already handed over are not the previous run's.
        let inFlight = Set(state.inFlightSends.map(\.hexString))
        let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
        let myVersion = state.myPhotoVersion
        let myWireName = state.myWireName
        let imageAllowed = state.profilePhotoMayRide
        let avatarStore = self.avatarStore
        let attachmentStore = self.attachmentStore
        let openPeer = state.openPeerHex
        return .run { [database] send in
            var rehashed: [String: String] = [:]
            try await handingOver(send) {
                let rebuilt: (messages: [LXMessage], rehashed: [String: String])
                do {
                    rebuilt = try await rebuildOrphans(
                        database, attachmentStore, identity: identity, launchedAt: launchedAt, now: now,
                        inFlight: inFlight, myVersion: myVersion, myWireName: myWireName,
                        myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(), imageAllowed: imageAllowed)
                } catch {
                    await send(.orphanResendFailed)
                    throw error
                }
                rehashed = rebuilt.rehashed
                for message in rebuilt.messages {
                    await send(.node(.client(.sendMessage(message: message, fallbackToPropagation: fallbackToPropagation))))
                }
            }
            if !rehashed.isEmpty { await send(.orphansRehashed(rehashed)) }
            try await reloadConversations(database, send)
            if let openPeer { try await reloadThread(database, openPeer, send) }
        } catch: { error, _ in
            AppFeature.inbound.error("resend on launch failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Spec §3 "Deferred copies": sends the waiting group copies addressed to `members`, then
    /// reloads if anything went out. Used at `pathLearned`, `interfaceConnected` and the launch
    /// seeding of reachable peers, and at `groupRosterChanged` with `groupHex` set so only that
    /// group's rows go.
    private func groupDispatchEffect(_ state: State, members: Set<String>, groupHex: String? = nil) -> Effect<Action> {
        guard !members.isEmpty else { return .none }
        let identity = state.identity
        let myName = state.myName
        let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
        let openPeer = state.openPeerHex
        let now = date.now
        let myVersion = state.myPhotoVersion
        let myWireName = state.myWireName
        let imageAllowed = state.profilePhotoMayRide
        let avatarStore = self.avatarStore
        return .run { [database] send in
            let sent = try await dispatchWaitingGroupCopies(database, members: members, identity: identity,
                                                            myName: myName, fallbackToPropagation: fallbackToPropagation,
                                                            now: now, groupHex: groupHex, myVersion: myVersion, myWireName: myWireName,
                                                            myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(),
                                                            imageAllowed: imageAllowed, send)
            guard sent > 0 else { return }
            try await reloadConversations(database, send)
            if let openPeer { try await reloadThread(database, openPeer, send) }
        }
    }

    /// Spec §3 "Sending a post": one row with a fresh post id (in `messageHash` too, amendment A2)
    /// and one waiting delivery per other member, then the copies to the reachable members and a
    /// path request for the rest. Text only in v1: a pending attachment blocks the send.
    private func sendGroupPost(_ state: inout State) -> Effect<Action> {
        let text = state.draft
        guard !text.isEmpty, !state.attachmentPreparing, state.pendingAttachment == nil,
              let groupHex = state.openPeerHex, let groupId = Data(hexString: groupHex),
              let group = state.openGroup, group.state == GroupState.active
        else { return .none }
        let me = state.myAddressHex
        let others = Set(state.openGroupOthers)
        let postId = GroupWire.randomId()
        let now = date.now
        var replyFields: [MsgPackValue.IntPair] = []
        var replyToHash: String? = nil
        var replyQuote: String? = nil
        if let target = state.replyTarget,
           let replyTo = Data(hexString: target.messageHash), !replyTo.isEmpty {
            let quote = ReplyWire.trimQuote(target.body)
            replyFields = ReplyWire.encode(replyTo: replyTo, quote: quote)
            replyToHash = target.messageHash
            replyQuote = quote.isEmpty ? nil : quote
        }
        let fields = replyFields + GroupWire.encodePost(groupId: groupId, postId: postId)
        // `sentViaPropagation` stays nil: each member copy has its own hash, so no acceptance ever
        // names this row, and Info hides the row rather than say "No" (the Members section shows
        // which copies a node holds).
        let row = Message(
            id: UUID(), peerHex: me, isOutgoing: true, body: text, timestamp: now,
            status: MessageStatus.sending, validated: false, messageHash: postId.hexString,
            senderTimestamp: now, sentViaPropagation: nil,
            titleSize: GroupWire.trimName(group.name).utf8.count, contentSize: text.utf8.count,
            fieldKeys: MessageMetadata.fieldKeys(fields),
            replyToHash: replyToHash, replyQuote: replyQuote,
            groupHex: groupHex, groupPostId: postId.hexString)
        let deliveries = others.sorted().map { GroupDelivery.waiting(messageId: row.id, memberHex: $0) }
        state.draft = ""
        state.saveDraft(now: now)
        state.replyTarget = nil
        state.attachmentError = nil
        return .merge(
            .cancel(id: CancelID.attachmentPreparation),
            groupHandOver(&state, groupHex: groupHex, members: others, now: now) { db in
                try Message.insert { row }.execute(db)
                for delivery in deliveries { try GroupDelivery.insert { delivery }.execute(db) }
                try GroupDelivery.refreshDerivedStatus(messageId: row.id, db)
            }
        )
    }

    /// A group write handed over like a send (spec §3 "Sending a post", shared with Retry): the
    /// members of `members` with no path get a path request and their copies wait for it; the
    /// reservation in `pendingHandOvers` holds until `write` and the copies to the reachable members
    /// are handed over (`handingOver`), then the thread and the list reload. `dispatchGroupHex`
    /// limits the dispatch to that group's waiting copies; nil sends every waiting copy addressed
    /// to the reachable members.
    private func groupHandOver(_ state: inout State, groupHex: String, members: Set<String>, now: Date,
                               dispatchGroupHex: String? = nil,
                               write: @escaping @Sendable (GRDB.Database) throws -> Void) -> Effect<Action> {
        let reachable = members.filter { state.reachablePeers.contains($0) }
        let identity = state.identity
        let myName = state.myName
        let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
        let pathRequests = members.subtracting(reachable).map { state.pathRequestIfUnreachable($0) }
        let myVersion = state.myPhotoVersion
        let myWireName = state.myWireName
        let imageAllowed = state.profilePhotoMayRide
        let avatarStore = self.avatarStore
        state.pendingHandOvers += 1
        let handOver: Effect<Action> = .run { [database] send in
            try await handingOver(send) {
                try await database.write(write)
                _ = try await dispatchWaitingGroupCopies(database, members: reachable, identity: identity,
                                                         myName: myName, fallbackToPropagation: fallbackToPropagation,
                                                         now: now, groupHex: dispatchGroupHex, myVersion: myVersion, myWireName: myWireName,
                                                         myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(),
                                                         imageAllowed: imageAllowed, send)
            }
            try await reloadThread(database, groupHex, send)
            try await reloadConversations(database, send)
        }
        return .merge(pathRequests + [handOver])
    }

    /// Spec §3 "Receiving" for `.roster` and `.leave` (amendments A5, A7): the rules run inside
    /// one write; an applied change reloads (and fans a creator's re-issued roster out), a stale
    /// roster is dropped, and anything invalid is stored as the plain one-to-one message its
    /// readable body already is. Names are resolved here, where announces live.
    private func receiveGroupControl(_ state: State, message m: LXMessage, validated: Bool,
                                     method: LXMFRouter.DeliveryMethod, control: GroupWire.Decoded) -> Effect<Action> {
        let incomingPeer = m.sourceHash.hexString
        let seenHashHex = m.hash.hexString
        let now = date.now
        let openPeer = state.openPeerHex
        // Amendment A12 of the disappearing-messages spec applies to the plain-message fallback
        // too: a message with no expiry of its own takes the local timer, stamped at once when
        // the thread is open and visible, exactly as the ordinary receive path does.
        let viewedNow: Date? = (incomingPeer == openPeer && state.isForeground && state.chatVisible) ? now : nil
        let watched = state.watchedThread
        let attachmentStore = self.attachmentStore
        let attachmentCacheEvictor = self.attachmentCacheEvictor
        let signalsDirectory = senderDirectoryWriter.isEnabled
        var byHex: [String: String] = [:]
        if case let .roster(_, _, members, _) = control {
            for member in members {
                let hex = member.hexString
                if let name = state.peerDisplayName(hex) { byHex[hex] = name }
            }
        }
        let names = GroupControlApply.Names(me: state.myAddressHex, sender: state.groupMemberName(incomingPeer), byHex: byHex)
        let me = state.myAddressHex
        let plain = Message(
            id: UUID(), peerHex: incomingPeer, isOutgoing: false,
            body: String(decoding: m.content, as: UTF8.self), timestamp: now,
            status: MessageStatus.received, validated: validated, messageHash: seenHashHex,
            senderTimestamp: MessageMetadata.senderTimestamp(m.timestamp),
            arrivalMethod: MessageMetadata.arrivalMethod(method),
            wireSize: m.receivedBytes?.count, titleSize: m.title.count, contentSize: m.content.count,
            fieldKeys: MessageMetadata.fieldKeys(m.fields), stampState: MessageMetadata.stampState(m))
        return .run { [database] send in
            let (outcome, expiresAt, waited) = try await database.write {
                db -> (GroupControlApply.Outcome, Date?, (moved: Bool, removed: [Attachment])) in
                let outcome: GroupControlApply.Outcome
                // `moved`: a waiting post was filed, or a redundant one deleted; either way a
                // one-to-one thread lost a row.
                var waited: (moved: Bool, removed: [Attachment]) = (false, [])
                switch control {
                case let .roster(gid, name, members, revision):
                    outcome = try GroupControlApply.applyRoster(
                        groupHex: gid.hexString, name: name, members: members.map(\.hexString), revision: revision,
                        from: incomingPeer, names: names, validated: validated, now: now, db)
                    if case let .applied(groupHex, _) = outcome {
                        // Posts that arrived before this roster admitted their senders.
                        let result = try GroupPostFiling.fileWaiting(groupHex: groupHex, now: now,
                                                                     watchedGroup: watched, db)
                        let removed = try MessagePurge.deleteRows(ids: result.redundant.map(\.id),
                                                                  hashes: result.redundant.map(\.hash), db)
                        waited = (!result.filed.isEmpty || !result.redundant.isEmpty, removed)
                    }
                case let .leave(gid):
                    outcome = try GroupControlApply.applyLeave(
                        groupHex: gid.hexString, from: incomingPeer, names: names, validated: validated, now: now, db)
                default:
                    outcome = .plainMessage
                }
                var expiresAt: Date? = nil
                if outcome == .plainMessage {
                    var row = plain
                    if let local = try ConversationSetting.expiry(for: incomingPeer, db) {
                        row.expirySeconds = local
                        row.expiresAt = viewedNow.map { $0.addingTimeInterval(TimeInterval(local)) }
                    }
                    try Message.insert { row }.execute(db)
                    expiresAt = row.expiresAt
                }
                try recordSeenHash(seenHashHex, at: now, db)
                return (outcome, expiresAt, waited)
            }
            if !waited.removed.isEmpty {
                MessagePurge.deleteFiles(of: waited.removed, attachmentStore: attachmentStore)
                await attachmentCacheEvictor.evict(waited.removed.map(\.id))
            }
            switch outcome {
            case .dropped:
                return
            case .plainMessage:
                try await reloadConversations(database, send)
                if incomingPeer == openPeer { try await reloadThread(database, incomingPeer, send) }
                // Unread badge: read when it lands in the watched thread, as on the ordinary path.
                if viewedNow != nil {
                    try await markConversationRead(incomingPeer, uptoMessage: plain.id, database)
                } else {
                    try await refreshBadge(database)
                }
                if expiresAt != nil {
                    try await purgeAndReschedule(database, attachmentStore, attachmentCacheEvictor, now: now, send)
                }
            case let .applied(groupHex, creatorResends):
                // The applied roster's members and creator matter now; `groupRosterChanged`
                // watches them itself.
                if creatorResends {
                    await send(.groupRosterChanged(groupHex: groupHex))
                } else {
                    try await watchGroupPeers(database, groupHex: groupHex, me: me, send)
                }
                if signalsDirectory { await send(.senderDirectoryGroupsChanged) }
                try await reloadConversations(database, send)
                // A filed or deleted waiting post leaves its sender's one-to-one chat, so whatever
                // is open reloads.
                if groupHex == openPeer || (waited.moved && openPeer != nil) {
                    try await reloadThread(database, openPeer ?? groupHex, send)
                }
                if waited.moved { try await refreshBadge(database) }
            }
        }
    }

    /// One local roster or membership change (spec §3 "Creating and editing"): `mutate` edits the
    /// group row and its members inside the write, `line` becomes an outgoing event row carrying
    /// `control` to `recipients` through waiting delivery rows, copies go to the reachable
    /// recipients at once and the rest get a path request.
    private func groupChange(_ state: inout State, groupHex: String, line: String, control: String,
                             recipients: Set<String>,
                             mutate: @escaping @Sendable (inout ChatGroup, GRDB.Database) throws -> Void) -> Effect<Action> {
        let me = state.myAddressHex
        let now = date.now
        let row = Self.groupEventRow(groupHex: groupHex, me: me, body: line, control: control, now: now)
        let deliveries = recipients.sorted().map { GroupDelivery.waiting(messageId: row.id, memberHex: $0) }
        let reachable = recipients.filter { state.reachablePeers.contains($0) }
        let identity = state.identity
        let myName = state.myName
        let fallbackToPropagation = !state.effectivePropagationNodeHex.isEmpty
        let unreached = recipients.subtracting(reachable)
        let pathRequests = unreached.map { state.pathRequestIfUnreachable($0) }
        // The roster/leave copy carries no photo, but a waiting post for the same member may go too.
        let myVersion = state.myPhotoVersion
        let myWireName = state.myWireName
        let imageAllowed = state.profilePhotoMayRide
        let avatarStore = self.avatarStore
        let signalsDirectory = senderDirectoryWriter.isEnabled
        let attachmentStore = self.attachmentStore
        let attachmentCacheEvictor = self.attachmentCacheEvictor
        let watched = state.watchedThread
        state.pendingHandOvers += 1
        let write: Effect<Action> = .run { [database] send in
            try await handingOver(send) {
                let (moved, removed) = try await database.write { db -> (Bool, [Attachment]) in
                    guard var group = try ChatGroup.fetch(groupHex, db) else { return (false, []) }
                    try mutate(&group, db)
                    group.updatedAt = now
                    try ChatGroup.upsert(group, db)
                    try Message.insert { row }.execute(db)
                    for delivery in deliveries { try GroupDelivery.insert { delivery }.execute(db) }
                    try GroupDelivery.refreshDerivedStatus(messageId: row.id, db)
                    // My own roster change may admit senders whose posts wait for this group
                    // (I add Bob after his post arrived), exactly as an applied wire roster does.
                    let waited = try GroupPostFiling.fileWaiting(groupHex: groupHex, now: now,
                                                                 watchedGroup: watched, db)
                    let removed = try MessagePurge.deleteRows(ids: waited.redundant.map(\.id),
                                                              hashes: waited.redundant.map(\.hash), db)
                    return (!waited.filed.isEmpty || !waited.redundant.isEmpty, removed)
                }
                MessagePurge.deleteFiles(of: removed, attachmentStore: attachmentStore)
                if !removed.isEmpty { await attachmentCacheEvictor.evict(removed.map(\.id)) }
                // A filed post moves out of its sender's chat and may count in the group's unread.
                if moved { try await refreshBadge(database) }
                // Right after the commit, so a failed dispatch below can't lose it.
                if signalsDirectory { await send(.senderDirectoryGroupsChanged) }
                _ = try await dispatchWaitingGroupCopies(database, members: reachable, identity: identity,
                                                         myName: myName, fallbackToPropagation: fallbackToPropagation,
                                                         now: now, myVersion: myVersion, myWireName: myWireName,
                                                         myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(),
                                                         imageAllowed: imageAllowed, send)
                // Recipients unreachable at the reduce may have become reachable meanwhile (their
                // rows loaded, so no `.pathLearned` will come): theirs go now.
                if !unreached.isEmpty {
                    await send(._dispatchCommittedGroupCopies(groupHex: groupHex, members: unreached))
                }
            }
            try await reloadThread(database, groupHex, send)
            try await reloadConversations(database, send)
        }
        return .merge(pathRequests + [write])
    }

    /// Encodes a picked item off the main thread (spec §3). One preparation at a time: a newer
    /// pick or size choice cancels the one in flight (`cancelInFlight`), and Remove, leaving or
    /// switching the thread, and Send cancel it too, so a late result can never replace or
    /// resurrect the pending attachment (a cancelled effect's `send` is dropped).
    private func prepareEffect(_ item: PickedItem, size: ImageEncoder.Preset) -> Effect<Action> {
        let now = date.now
        return .run { [clock] send in
            // A real (clock-driven, not cooperative-yield) suspension point BEFORE the encode:
            // under the live `ContinuousClock` this costs 1 ms; under `TestClock` it waits until
            // the test explicitly advances it. Unlike `Task.yield()`, this cannot be satisfied by
            // simply running this task to completion in one scheduling turn, so a `.cancel(id:)`
            // issued concurrently (Remove, leaving, or Send) gets a real, deterministic window to
            // land before the (synchronous, ImageIO-bound) encode ever starts. `clock.sleep`
            // throws `CancellationError` once cancelled; `Effect.run` swallows that silently, so
            // the function simply returns and the cancelled `send` below is never reached.
            try await clock.sleep(for: .milliseconds(1))
            let result = AttachmentPreparation.prepare(item, size: size, now: now)
            // The encode itself is synchronous with no suspension point, so a cancel arriving
            // WHILE it runs can't be caught mid-flight — check again here: a cancel during a long
            // encode must not deliver either.
            guard !Task.isCancelled else { return }
            switch result {
            case let .success(pending): await send(.attachmentPrepared(pending))
            case let .failure(error): await send(.attachmentFailed(error.message))
            }
        }
        .cancellable(id: CancelID.attachmentPreparation, cancelInFlight: true)
    }
}

// MARK: - Node list → endpoint (spec 2026-10-10 §3)
//
// The endpoint is a STRUCT product: one shared `transport`/`linkPlane`, a SET of TCP client slots,
// and optional listener/BLE slots. Slots are mutated IN PLACE — never `state.node.client.endpoint =
// …`, which would rebuild the container and reset the shared router (learned paths, live links).

/// Runs the one-time migration from the old host/port/hex keys when the list has never been
/// written (it is empty only then: every written list holds the built-in entry).
private func migrateNodesIfNeeded(_ state: inout AppFeature.State, makeID: () -> UUID) {
    guard state.nodes.isEmpty else { return }
    let migrated = NodeMigration.migrate(legacyHost: state.legacyHost, legacyPort: state.legacyPort,
                                         legacyPushHex: state.push.hubHex, makeID: makeID)
    state.$nodes.withLock { $0 = migrated }
}

/// Makes the endpoint's TCP client set match the enabled entries: a slot per enabled entry's
/// `interfaceID` (built here, `reconnectOnDrop: true`), `removeTCPClient` for every slot whose
/// entry is gone, disabled or edited (an edit of host or port changes the id), and a slot that
/// still has an enabled entry kept as it is, so a re-dial never tears down a live socket. The
/// listener and BLE slots follow their settings exactly as before (a running BLE slot is stopped
/// before it is dropped). Returns the removal effects, including that BLE `.stop` (callers
/// `.concatenate` them before any dial), the ids of the slots added, and the three radio
/// slots' effects, merged (run with the removals).
private func syncEndpointNodes(_ state: inout AppFeature.State)
    -> (removals: Effect<AppFeature.Action>, added: [InterfaceID], radios: Effect<AppFeature.Action>) {
    let wanted = state.enabledNodes
    var wantedIDs = Set(wanted.map(\.interfaceID))
    // The slot an in-flight `/unregister` runs over is kept until it settles (backlog item 1):
    // a foreground or a second edit meanwhile must not close the socket under it.
    if let pending = state.pendingUnregister { wantedIDs.insert(pending.interfaceID) }
    let stale = state.node.client.endpoint.tcpClients.ids.filter { !wantedIDs.contains($0) }
    var added: [InterfaceID] = []
    for entry in wanted where state.node.client.endpoint.tcpClients[id: entry.interfaceID] == nil {
        guard let port = UInt16(exactly: entry.port) else { continue }
        state.node.client.endpoint.tcpClients.append(
            TCPEndpoint.State(host: entry.host, port: port, reconnectOnDrop: true, interfaceID: entry.interfaceID))
        added.append(entry.interfaceID)
    }

    // Read the @Shared settings into locals first: mutating `state.node…` while reading a shared
    // value in the same statement is an exclusive-access violation.
    let listenEnabled = state.listenEnabled
    let listenPort = UInt16(exactly: state.listenPort)
    let bleEnabled = state.bleEnabled

    // Add or remove the listener slot to match the current setting. Preserve an already-running
    // listener on the same port rather than re-binding on every re-dial. A slot that goes (turned
    // off, or a new port) is stopped first: see `syncListenerSlot`.
    let listenerRemoval = syncListenerSlot(&state, wantedPort: listenEnabled ? listenPort : nil)

    // A fresh connect attempt clears any stale Bluetooth alert (A5): the user may have resolved
    // the permission and is retrying; the library re-emits if the adapter is still unavailable.
    state.bluetoothAlert = nil

    // Add or remove the BLE slot to match the current setting (A1). PRESERVE a running slot: a
    // fresh BLEEndpoint.State would reset `peerInterfaces` and drop every live BLE peer. Removing
    // a slot that is not idle is `.stop` first, drop once idle (`advanceBLESlotRemoval`): a direct
    // `= nil` cancels the interface's effects without running `driver.stop()`, so the adapter
    // keeps scanning and advertising, and its peers stay registered in Transport.
    var bleRemoval: Effect<AppFeature.Action> = .none
    if bleEnabled {
        // Back on before a removal finished: keep the slot. Its stop runs to completion, and a
        // `.start` sent meanwhile is deferred by the interface until that stop returns.
        state.bleSlotRemovalPending = false
        if state.node.client.endpoint.ble == nil {
            state.node.client.endpoint.ble = BLEEndpoint.State(localIdentity: state.identity.hash)
        }
    } else if state.node.client.endpoint.ble != nil {
        state.bleSlotRemovalPending = true
        bleRemoval = advanceBLESlotRemoval(&state)
    }

    // The Meshtastic radio slot follows `meshtasticEnabled` + `meshtasticRadioUUID` (spec 2026-10-16
    // §7 lane E). Dropping a running slot is the amended Contract 3 protocol — `.stop`, wait for
    // `.radioOffline`, then replace — so it is an effect the caller runs, never a direct `= nil`.
    // The MeshCore slot follows `meshCoreWillDial` the same way (spec 2026-11-07 §6, lane D). Each
    // radio's swap is its own, so one radio's stop never touches the other. The RNode slot follows
    // `rnodeWantedConfig` with Meshtastic's replace-on-change swap (spec 2026-11-08 §6, lane D).
    let radios: Effect<AppFeature.Action> = .merge(syncMeshtasticSlot(&state), syncMeshCoreSlot(&state),
                                                   syncRNodeSlot(&state))

    // The AutoInterface slot follows `autoInterfaceWanted` (spec 2026-11-10-autointerface §5.8): a
    // running slot is kept, removal is `.removeAuto`.
    let autoRemoval = syncAutoInterfaceSlot(&state)

    let removals: Effect<AppFeature.Action> = .merge(stale.map {
        .send(.node(.client(.endpoint(.removeTCPClient($0)))))
    } + [bleRemoval, autoRemoval, listenerRemoval])
    return (removals, added, radios)
}

/// Makes the TCP listener slot follow the setting (`wantedPort`: the port to listen on, nil for no
/// listener). A slot on the wanted port is kept. A slot that must go (turned off, or another port) is
/// replaced at once when it has nothing running (never started, or already stopped, and no accepted
/// connection); otherwise its interface is sent `.stop` first, which reports every accepted
/// connection disconnected (their routes are culled: spawned interfaces) and calls the listener's
/// `stop()`, closing the port and the sockets, and only then dropped or replaced
/// (`._listenerSlotStopped`). A slot dropped without the stop kept the port bound, kept accepting, and
/// left its connections up with their routes (review I2 of the stale-route fix), as a BLE slot
/// dropped without its stop kept scanning (`advanceBLESlotRemoval`). The returned effect is a
/// removal: callers run it before `.endpoint(.start)`, so a replacement on a new port is in place
/// when the start reaches it.
func syncListenerSlot(_ state: inout AppFeature.State, wantedPort: UInt16?) -> Effect<AppFeature.Action> {
    let current = state.node.client.endpoint.tcpServer
    if let current, current.interface.port == wantedPort { return .none }
    guard let current, current.interface.status != .stopped || !current.connInterfaces.isEmpty else {
        state.node.client.endpoint.tcpServer = wantedPort.map { TCPServerEndpoint.State(port: $0) }
        return .none
    }
    // The interface's own `.stop`, not the endpoint's (which only forwards it in a later effect):
    // reduced here, it stops the slot and reports the connections in this one action, so the drop
    // that follows finds the slot stopped.
    return .concatenate(.send(.node(.client(.endpoint(.tcpServer(.interface(.stop)))))),
                        .send(._listenerSlotStopped))
}

/// A radio slot (Meshtastic, MeshCore, RNode) is replaced: when the old one's interface leaves for
/// good (no radio now, or a different radio, so a different id), Transport is told
/// `.interfaceRemoved`, which takes every route on it. A radio's routes are kept across its drops (it
/// reconnects under its id), so its `.interfaceDisconnected` takes none; reference removes them when
/// the interface is detached (RNS 1.6.0 Reticulum.py:886-902, then Transport.py:1141-1144). The same
/// radio under new parameters keeps its id and its routes.
func radioSlotRemoved(old: InterfaceID?, new: InterfaceID?) -> Effect<AppFeature.Action> {
    guard let old, old != new else { return .none }
    return .send(.node(.client(.endpoint(.transport(.interfaceRemoved(old))))))
}

/// `.connect` for each of `ids` (slots `syncEndpointNodes` just added, or nodes found down).
private func connectEffects(_ ids: some Collection<InterfaceID>) -> Effect<AppFeature.Action> {
    .merge(ids.map { .send(.node(.client(.endpoint(.tcpClients(.element(id: $0, action: .connect)))))) })
}

/// Points the push feature at the push node (spec §3 "Push", amendment A7): host and port
/// always (`""`/`0` when there is no push node, so the extension never proves to a stale hub),
/// the hex only when it differs from what the push feature holds, because the push feature
/// treats every `setHubHex` as a hub change (it forgets the registration).
///
/// Amendment A14 (final-review F1): when the push node disappears while push is enabled, the
/// app turns push off itself — before the hex is cleared, so the push feature's best-effort
/// `/unregister` still has the old hub to address (it may not reach a removed node; the hub
/// expires registrations on its own, and the APNs unregistration stops wakes regardless), but
/// AFTER `hubChanged`: the push feature saves the extension's settings on `hubChanged` only while
/// enabled, so the host must change hands before the switch-off or the extension keeps proving
/// to the old hub (backlog item 2). Switching the push node to a DIFFERENT node (never nil in
/// between) must not turn push off.
private func pushSyncEffects(_ state: AppFeature.State) -> Effect<AppFeature.Action> {
    let node = state.pushNode
    let hex = node?.pushHubHex ?? ""
    var effects: [Effect<AppFeature.Action>] = [
        .send(.push(.hubChanged(host: node?.host ?? "", port: node?.port ?? 0))),
    ]
    if node == nil, state.push.enabled {
        effects.append(.send(.push(.setEnabled(false))))
    }
    // Case-insensitive: an uppercase hex persisted by an older build is the same hub (item 8).
    if state.push.hubHex.lowercased() != hex {
        effects.append(.send(.push(.setHubHex(hex))))
    }
    // Concatenated, not merged: the tests (and the push feature's own bookkeeping) rely on
    // `hubChanged` landing first and `setHubHex` landing last.
    return .concatenate(effects)
}

/// `pushSyncEffects`, unless an `/unregister` is in flight: its `setHubHex` would start the new
/// hub's registration and `.start`-cancel the unregister, so the re-point waits for
/// `.pushRegistrationSettled` (backlog item 1). Every caller that syncs outside a node edit
/// (foreground, push wake, Connect) goes through this.
private func heldPushSyncEffects(_ state: AppFeature.State) -> Effect<AppFeature.Action> {
    state.pendingUnregister == nil ? pushSyncEffects(state) : .none
}

/// After a node edit: slots removed, then new ones dialed, then push re-pointed, in that order
/// (`.concatenate`), so a departing slot is never dialed and the receives are deterministic.
private func nodeChangeEffects(_ state: inout AppFeature.State, stamp: () -> DialStamp) -> Effect<AppFeature.Action> {
    let sync = syncEndpointNodes(&state)
    state.recordDialsIssued(sync.added, reason: .settings, stamp: stamp)
    return .concatenate(sync.removals, sync.radios, connectEffects(sync.added), heldPushSyncEffects(state))
}

/// After a node edit (backlog item 1). When push is on and the edit moved the push role off a hub
/// that is reachable right now, the app `/unregister`s from that hub FIRST, over its still-open
/// socket, and holds the slot sync and push re-point until the attempt settles
/// (`.pushRegistrationSettled`): a `setHubHex` would otherwise start the new hub's registration
/// and `.start`-cancel the unregister, and a removal would close the socket it needs. On a loss
/// (no push node left) the push feature's own switch-off carries the unregister (A14), with
/// `hubChanged` first so the extension forgets the host (item 2). Anything else applies at once —
/// with the awaited slot kept and the re-point held if an earlier edit's unregister is still in
/// flight (`syncEndpointNodes`, `heldPushSyncEffects`); a second qualifying edit replaces it, and
/// its `.start` cancels the earlier attempt, whose own finish then settles both.
private func nodeChangeEffects(_ state: inout AppFeature.State, from before: NodeEntry?,
                               stamp: () -> DialStamp) -> Effect<AppFeature.Action> {
    if state.push.enabled, let before, let oldHex = before.pushHubHex,
       oldHex != state.pushNode?.pushHubHex,
       let hub = Data(hexString: oldHex), hub.count == 16,
       state.node.client.endpoint.transport.reachableLearned(hub) != nil {
        state.pendingUnregister = PendingUnregister(hub: hub, interfaceID: before.interfaceID)
        if state.pushNode == nil {
            return .concatenate(.send(.push(.hubChanged(host: "", port: 0))), .send(.push(.setEnabled(false))))
        }
        return .send(.unregisterFromHub(hub))
    }
    return nodeChangeEffects(&state, stamp: stamp)
}

/// Re-points the router when the EFFECTIVE propagation node changed to a valid address. There is
/// no clear verb in the node layer: a change to "none" leaves the router on its current node
/// until relaunch, as the old `setPropagationNode("")` did.
private func propagationChangeEffects(_ state: AppFeature.State, from before: String) -> Effect<AppFeature.Action> {
    let after = state.effectivePropagationNodeHex
    guard after != before, let pn = Data(hexString: after), pn.count == 16 else { return .none }
    return .merge(
        .send(.node(.client(.setPropagationNode(destinationHash: pn)))),
        .send(.node(.client(.syncFromPropagationNode)))
    )
}

/// The TCP slots whose interface is not connected: what a re-dial dials, and what a foreground
/// sync leaves to `interfaceConnected`.
private func tcpDownIDs(_ state: AppFeature.State) -> [InterfaceID] {
    state.node.client.endpoint.tcpClients.ids.filter { !state.connectedInterfaces.contains($0) }
}

/// Fetch from the configured propagation node, if there is one (spec 2026-10-21 §3, A1: never
/// from a node the app was not told to use).
private func propagationSyncEffect(_ state: AppFeature.State) -> Effect<AppFeature.Action> {
    guard let pn = Data(hexString: state.effectivePropagationNodeHex), pn.count == 16 else { return .none }
    return .send(.node(.client(.syncFromPropagationNode)))
}

/// The `.foregrounded`/`.pushWake` re-dial (spec §3): iOS tears sockets down while suspended,
/// so every enabled node whose interface is not connected is dialed again; a live node is left
/// alone (re-dialling it would tear down its links on every app switch). The listener restarts
/// when it is STOPPED, or on the first foreground after a suspension (`restartListener`): backlog
/// item 3 — `.listen` is `cancelInFlight`, so re-starting a listening slot drops every accepted
/// direct connection, and with several nodes "one is down" is the normal state on an
/// interruption foreground or a push wake; but a listener the system cancelled while the app was
/// suspended never reports `.failed` (the actor only hears `.ready`/`.failed`), so a real resume
/// restarts it regardless, as every foreground used to. The BLE slot gets `.start` as before,
/// which `BLEInterface` itself ignores unless it is stopped or terminally unavailable. Both run
/// even when there are NO TCP client slots at all (every node disabled or the list empty): the
/// old code always had exactly one slot to find down, so it always reached the listener/BLE
/// restart; `down.isEmpty` alone would now skip it in that case, so `noClientSlots` keeps the
/// restart reachable. `connection` goes to connecting only when nothing is up (amendment A10).
/// The push re-point is held while an `/unregister` is in flight (`heldPushSyncEffects`).
/// Also restarts a stopped or unavailable Meshtastic, MeshCore or RNode radio slot (never one a swap
/// is replacing, never a MeshCore radio that failed on policy, and never an RNode whose failure only
/// the user can fix).
///
/// A TCP node is dialed only when its slot is down, or its dial has been connecting longer than
/// `AppFeature.stuckDialTimeout` (`tcpSlotsToRedial`): a second `.connect` while the first is
/// connecting replaces it, which cost the hub a second connection and announce on every cold
/// launch (iOS sends `.foregrounded` while the launch's dial is still on its way). Each dial is
/// recorded in the dial history with `reason`.
private func redialDownNodes(_ state: inout AppFeature.State, restartListener: Bool,
                             reason: DialRecord.Reason, stamp: () -> DialStamp) -> Effect<AppFeature.Action> {
    let sync = syncEndpointNodes(&state)
    let radioRestart = radioRestartEffect(.meshtastic, state)
    let meshCoreRestart = radioRestartEffect(.meshCore, state)
    let rnodeRestart = radioRestartEffect(.rnode, state)
    let down = tcpDownIDs(state)
    let noClientSlots = state.node.client.endpoint.tcpClients.isEmpty
    guard !down.isEmpty || noClientSlots else {
        return .concatenate(sync.removals, sync.radios, .merge(radioRestart, meshCoreRestart, rnodeRestart))
    }
    // Final-review M1: "nothing is up" alone is not enough — with no enabled node, no listener, no
    // BLE and no Meshtastic radio, nothing here is going to dial, and `.connecting` would never
    // resolve.
    if state.connectedInterfaces.isEmpty, state.somethingWillDial {
        state.connection = .connecting
    }
    var redial: [InterfaceID] = []
    if !down.isEmpty {
        let stamp = stamp()
        redial = state.tcpSlotsToRedial(now: stamp.now)
        state.recordDialsIssued(redial, reason: reason, stamp: { stamp })
    }
    var dials: [Effect<AppFeature.Action>] = [connectEffects(redial)]
    if let server = state.node.client.endpoint.tcpServer,
       restartListener || server.interface.status != .listening {
        dials.append(.send(.node(.client(.endpoint(.tcpServer(.start))))))
    }
    // Never while the radio picker is open (spec 2026-10-16 §7, Review Focus 1): a restart here
    // would take FCB's one scan from the picker, whether or not the picker itself paused BLE (a
    // Disconnect-stopped or unavailable BLE is not paused). The start is deferred, not dropped:
    // marking BLE paused makes the picker's `.radioPicker(.dismiss)` perform it. A slot being
    // removed may get this start too: `BLESlotReducer` stops it again at once.
    if state.node.client.endpoint.ble != nil {
        if state.radioPicker != nil {
            state.blePausedForRadioScan = true
        } else {
            dials.append(.send(.node(.client(.endpoint(.ble(.start))))))
        }
    }
    return .concatenate(sync.removals, sync.radios, .merge(dials + [radioRestart, meshCoreRestart, rnodeRestart]),
                        heldPushSyncEffects(state))
}

/// The `.start` a re-dial (and a radio's own Connect) sends one radio slot, or `.none`.
///
/// Restart a stopped or unavailable radio (spec 2026-10-16 §7 lane E). `.start` is ignored by a
/// connecting or online interface, and MeshtasticKit reconnects a dropped radio itself. Never the
/// slot a swap is replacing: a `.start` reaching it during its `driver.stop()` would restart the old
/// radio. Unlike BLE it is not deferred while the picker is open: a MeshtasticSession connects by
/// retrieval and never scans.
///
/// The MeshCore radio the same way (spec 2026-11-07 §6, lane D), and not after a policy failure (no
/// free slot, old firmware, a refused channel write): every attempt's handshake drains the radio's
/// queue and can't succeed until the user acts. Only Connect, or a new radio or key, retries it. A
/// MeshCore session never scans either, so the picker doesn't defer this.
///
/// The RNode the same way (spec 2026-11-08 §6, lane D), and not after a failure only the user can fix
/// (`rnodeNeedsUserAction`): only Connect, or a new radio or parameters, retries it. An RNode session
/// never scans either, so the picker doesn't defer this.
private func radioRestartEffect(_ kind: RadioKind, _ state: AppFeature.State) -> Effect<AppFeature.Action> {
    let endpoint = state.node.client.endpoint
    switch kind {
    case .meshtastic:
        return state.meshtasticSwap == nil && endpoint.meshtastic != nil
            ? .send(.node(.client(.endpoint(.meshtastic(.start))))) : .none
    case .meshCore:
        return state.meshCoreSwap == nil && endpoint.meshCore != nil && !state.meshCorePolicyFailed
            ? .send(.node(.client(.endpoint(.meshCore(.start))))) : .none
    case .rnode:
        return state.rnodeSwap == nil && endpoint.rnode != nil && !state.rnodeNeedsUserAction
            ? .send(.node(.client(.endpoint(.rnode(.start))))) : .none
    }
}

/// A radio section's own Connect in Settings: that one radio, with the current settings, whether or
/// not anything else is connected. Clears the radio's "needs the user" flags (the user may have
/// paired, updated or reconfigured it), syncs its slot as `syncEndpointNodes` does (install, swap or
/// remove), then restarts it as a re-dial does. TCP nodes, the listener, BLE and the other radios
/// are left alone. Shows Connecting… only from Disconnected, and only when this radio will dial
/// (amendment A10); anything else up keeps the overall state as it is.
private func connectRadio(_ kind: RadioKind, _ state: inout AppFeature.State) -> Effect<AppFeature.Action> {
    let sync: Effect<AppFeature.Action>
    let willDial: Bool
    switch kind {
    case .meshtastic:
        sync = syncMeshtasticSlot(&state)
        willDial = state.meshtasticWillDial
    case .meshCore:
        state.meshCorePolicyFailed = false
        state.meshCoreChannelKnownAbsent = false
        // After the sync: it re-reads the key's presence, which `meshCoreWillDial` checks.
        sync = syncMeshCoreSlot(&state)
        willDial = state.meshCoreWillDial
    case .rnode:
        state.rnodeNeedsUserAction = false
        sync = syncRNodeSlot(&state)
        willDial = state.rnodeWillDial
    }
    if state.connection == .disconnected, willDial {
        state.connection = .connecting
    }
    return .concatenate(sync, radioRestartEffect(kind, state))
}

extension AppFeature {
    /// Seeds `reachablePeers` (the Send gate, "a send would route now") with the peers of interest
    /// reachable RIGHT NOW: `reachableLearned` is non-nil, so the learned path's interface is
    /// currently registered. `interfaces` is EMPTY whenever the socket is down (every interface
    /// deregisters), so this no-ops until an interface registers. It walks the peers of interest,
    /// never the path table, so its cost is the set's whatever the network holds. Idempotent.
    static func seedReachablePeers(_ state: inout State) {
        let transport = state.node.client.endpoint.transport
        guard !transport.interfaces.isEmpty else { return }
        // Into a local set, written back once. An insert straight into `state.reachablePeers` copies
        // the whole set each time: the `@ObservableState` accessors keep the old value alive while the
        // property is mutated, so copy-on-write never finds the storage unique (2026-11-18).
        var reachable = state.reachablePeers
        for hex in state.peersOfInterest {
            guard let hash = Data(hexString: hex) else { continue }
            if transport.reachableLearned(hash) != nil { reachable.insert(hex) }
        }
        state.reachablePeers = reachable
    }

    /// Relay or node mode turned on. In normal mode the full tables are asked for
    /// (`.setTableMode(.full)`); when their load is already running or asked for, it is waited for.
    /// Either way `.fullTableLoaded` enables the mode, and the caller only persists. Nil in full-table
    /// mode with no load running: the caller enables the mode now.
    func awaitFullTables(_ state: inout State) -> Effect<Action>? {
        if state.awaitingFullTables { return Effect<Action>.none }
        let transport = state.node.client.endpoint.transport
        if transport.fullTableLoading {
            state.awaitingFullTables = true
            return Effect<Action>.none
        }
        guard transport.tableMode == .workingSet else { return nil }
        state.awaitingFullTables = true
        return .send(.node(.client(.endpoint(.transport(.setTableMode(.full))))))
    }

    /// Relay or node mode turned off: when neither is left on, back to normal mode (the strangers'
    /// rows leave state, and a full-table load still running stops). Only after a launch, which is
    /// where the app opts into normal mode: before one the tables are full from the start and stay so.
    func leaveFullTablesIfUnused(_ state: inout State) -> Effect<Action> {
        guard !state.relayEnabled, !state.nodeModeEnabled, state.launchedAt != nil else { return .none }
        state.awaitingFullTables = false
        return .send(.node(.client(.endpoint(.transport(.setTableMode(.workingSet))))))
    }

    /// Writes the stored peer rows for a `peersChanged` list and reports with `.peersWritten`.
    ///
    /// Encoding is the expensive part (a row holds every id its peer has handled or has still to
    /// get), so it happens here, off the reducer, and only for the peers that differ from the list
    /// the rows were last written from (`State.peersStored`). When that list is not known (the
    /// first write of a run, or the one after a write failed) every peer is encoded and compared
    /// with the stored rows (`PNPeerRow.sync`). A failed write reports nil before it throws, so the
    /// next one starts from the stored rows again.
    func writePeersEffect(_ state: inout State, _ peers: [PNPeerTable.Peer]) -> Effect<Action> {
        state.peerWriteOut = true
        return .run { [database, stored = state.peersStored, upsertOnly = state.peerReadFailed] send in
            do {
                if let stored {
                    let changes = PNPeerRow.changes(from: stored, to: peers)
                    if !changes.isEmpty {
                        try await database.write { db in
                            try PNPeerRow.apply(changes, deletingAbsent: !upsertOnly, in: db)
                        }
                    }
                } else {
                    let rows = PNPeerRow.rows(for: peers)
                    try await database.write { db in
                        try PNPeerRow.sync(rows, deletingAbsent: !upsertOnly, in: db)
                    }
                }
            } catch {
                await send(.peersWritten(nil))
                throw error
            }
            await send(.peersWritten(peers))
        }
    }

    /// The propagation store's one read a run: the stored entries and the persisted peers, handed to
    /// `.rehydratePropagationStore` (which starts node mode if an interface is up). Node mode waits
    /// for it (`awaitingPeeringRehydrate`).
    ///
    /// Nothing here that grows with the stored rows runs on the main thread, and no stamp is
    /// validated for a row that has its stamp value: `PropagationRestore` reads, decodes and builds
    /// the node's `Restore` in child tasks, and the reducer applies it. Rows stored before the value
    /// was kept are then admitted in the same effect, a batch at a time on a few utility-priority
    /// tasks, each batch written back and sent as one `.restoreBackfilled`. That work happens once
    /// per such row; node mode does not wait for it, and switching node mode off does not stop it.
    func readPropagationStoreEffect(_ state: inout State) -> Effect<Action> {
        state.propagationStoreRead = true
        state.awaitingPeeringRehydrate = true
        // The costs the node's store admits at, as a back-filled row is admitted by its rule.
        let targetStampCost = state.node.pn.store.targetStampCost
        let stampCostFlexibility = state.node.pn.store.stampCostFlexibility
        return .run { [database] send in
            // A failed read still sends the restore (empty): node mode waits on it.
            let read = try? await PropagationRestore.read(database)
            // The stored peers are unknown, not absent: later writes must not delete them.
            if read == nil { await send(.propagationReadFailed) }
            let plan = await PropagationRestore.plan(read ?? PropagationRestore.Stored())
            await send(.rehydratePropagationStore(plan.restore))
            await PropagationRestore.backfill(plan.unvalued, database: database, admit: { row in
                PropagationRestore.admit(row, targetStampCost: targetStampCost,
                                         stampCostFlexibility: stampCostFlexibility)
            }, joined: { entries, refused in
                await send(.node(.restoreBackfilled(entries, refused: refused)))
            })
        }
    }
}

/// A group's roster changed (an applied wire roster or invitation, a re-checked one): its members
/// and creator, read from the database, matter now. Ourselves are left out.
private func watchGroupPeers(_ database: any DatabaseWriter, groupHex: String, me: String,
                             _ send: Send<AppFeature.Action>) async throws {
    let peers = try await database.read { db -> Set<String> in
        var peers = Set(try GroupMember.members(of: groupHex, db))
        if let creator = try ChatGroup.fetch(groupHex, db)?.creatorHex { peers.insert(creator) }
        return peers
    }
    let others = peers.subtracting([me])
    guard !others.isEmpty else { return }
    await send(.watchPeers(others))
}

// Reload helpers (file-scope free functions — no self capture in @Sendable effects).
private func reloadConversations(_ database: any DatabaseWriter, _ send: Send<AppFeature.Action>) async throws {
    let (all, attachments, groups) = try await database.read { db -> ([Message], [Attachment], [ChatGroup]) in
        let all = try Message.fetchAll(db)
        // Only a message with no text needs its attachment for the preview placeholder.
        let ids = all.filter { $0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(\.id)
        let attachments = ids.isEmpty ? [] : try Attachment.where { $0.messageId.in(ids) }.fetchAll(db)
        let groups = try ChatGroup.all.fetchAll(db)
        return (all, attachments, groups)
    }
    let byMessage = Attachment.byMessageId(attachments)
    let byGroup = Dictionary(uniqueKeysWithValues: groups.map { ($0.groupHex, $0) })
    await send(.conversationsLoaded(Conversation.list(from: all, attachments: byMessage, groups: byGroup)))
}

/// Loads one thread by its key: a peer's address or a group's id. Sends `groupLoaded` first (nil
/// group for a peer thread), then `threadLoaded`, then the conversation's timer.
private func reloadThread(_ database: any DatabaseWriter, _ key: String, _ send: Send<AppFeature.Action>) async throws {
    let loaded = try await database.read { db -> ([Message], [Reaction], [Attachment], Int?, ChatGroup?, [GroupMember], [GroupDelivery]) in
        // Amendment A13: a group thread is its rows, a peer thread is the rows with no group.
        let rows = try Message
            .where { $0.groupHex.eq(key) || ($0.groupHex.is(nil) && $0.peerHex.eq(key)) }
            .order(by: \.timestamp).fetchAll(db)
        let hashes = rows.map(\.messageHash).filter { !$0.isEmpty }
        let reactions = hashes.isEmpty ? [] : try Reaction.where { $0.messageHash.in(hashes) }.fetchAll(db)
        let ids = rows.map(\.id)
        let attachments = ids.isEmpty ? [] : try Attachment.where { $0.messageId.in(ids) }.fetchAll(db)
        let expiry = try ConversationSetting.expiry(for: key, db)
        let group = try ChatGroup.fetch(key, db)
        let members = group == nil ? [] : try GroupMember.where { $0.groupHex.eq(key) }.fetchAll(db)
        let outgoingIds = rows.filter(\.isOutgoing).map(\.id)
        let deliveries = (group == nil || outgoingIds.isEmpty) ? [] : try GroupDelivery.where { $0.messageId.in(outgoingIds) }.fetchAll(db)
        return (rows, reactions, attachments, expiry, group, members, deliveries)
    }
    await send(.groupLoaded(groupHex: key, group: loaded.4, members: loaded.5, deliveries: loaded.6))
    await send(.threadLoaded(loaded.0, reactions: loaded.1, attachments: loaded.2, key: key))
    await send(.conversationExpiryLoaded(peerHex: key, seconds: loaded.3))
}

/// Spec §3 "Deferred copies" (amendments A3, A12): every `waiting` delivery row addressed to one
/// of `members` gets its copy built and sent, and moves to `sending` with that copy's hash. A
/// `failed` control copy (roster or leave, amendment A16) for one of them is re-sent the same
/// way, since the control change is what that member is behind on; a failed post is not. With
/// `groupHex` set, only that group's rows are considered. Each row's message gets its derived
/// status refreshed. Returns how many copies went out. A post copy carries my profile photo per
/// member (spec 2026-10-19), planned against that member's delivery row and marked pending in the
/// same write; roster and leave copies never do.
private func dispatchWaitingGroupCopies(_ database: any DatabaseWriter, members: Set<String>,
                                        identity: Identity, myName: String, fallbackToPropagation: Bool,
                                        now: Date, groupHex onlyGroupHex: String? = nil,
                                        myVersion: String, myWireName: String, myPhoto: Data?, imageAllowed: Bool,
                                        _ send: Send<AppFeature.Action>) async throws -> Int {
    guard !members.isEmpty else { return 0 }
    let memberList = Array(members)
    let copies: [LXMessage] = try await database.write { db in
        var copies: [LXMessage] = []
        let waiting = try GroupDelivery
            .where { $0.memberHex.in(memberList) && $0.status.eq(GroupDeliveryStatus.waiting) }
            .fetchAll(db)
        let failed = try GroupDelivery
            .where { $0.memberHex.in(memberList) && $0.status.eq(MessageStatus.failed) }
            .fetchAll(db)
        for delivery in waiting + failed {
            let fetched = try Message.where { $0.id.eq(delivery.messageId) }.fetchOne(db)
            guard let row = fetched,
                  let groupHex = row.groupHex,
                  let group = try ChatGroup.fetch(groupHex, db),
                  let member = Data(hexString: delivery.memberHex), member.count == GroupWire.idLength
            else { continue }
            if let onlyGroupHex, groupHex != onlyGroupHex { continue }
            if delivery.status == MessageStatus.failed, row.groupControl == nil { continue }
            let roster = try GroupMember.members(of: groupHex, db)
            var plan = ProfilePhotoOutbox.Plan()
            var namePlan: (fields: [MsgPackValue.IntPair], pendingName: String?) = ([], nil)
            if row.groupControl == nil {
                plan = ProfilePhotoOutbox.plan(myVersion: myVersion, myPhoto: myPhoto,
                                               delivery: try ProfilePhotoDelivery.fetch(delivery.memberHex, db),
                                               imageAllowed: imageAllowed)
                namePlan = ProfileNameOutbox.plan(myName: myWireName,
                                                  delivery: try ProfileNameDelivery.fetch(delivery.memberHex, db))
            }
            guard let copy = AppFeature.groupCopy(of: row, to: member, group: group, members: roster,
                                                  identity: identity, myName: myName,
                                                  timestamp: now.timeIntervalSince1970,
                                                  profileFields: plan.fields + namePlan.fields)
            else { continue }
            if let version = plan.pendingVersion {
                try ProfilePhotoDelivery.markPending(delivery.memberHex, version: version, hash: copy.hash.hexString, db)
            }
            if let name = namePlan.pendingName {
                try ProfileNameDelivery.markPending(delivery.memberHex, name: name, hash: copy.hash.hexString, db)
            }
            let hashHex: String? = copy.hash.hexString
            try GroupDelivery
                .where { $0.messageId.eq(delivery.messageId) && $0.memberHex.eq(delivery.memberHex) }
                .update {
                    $0.messageHash = hashHex
                    $0.status = MessageStatus.sending
                }
                .execute(db)
            try GroupDelivery.refreshDerivedStatus(messageId: delivery.messageId, db)
            copies.append(copy)
        }
        return copies
    }
    for copy in copies {
        await send(.node(.client(.sendMessage(message: copy, fallbackToPropagation: fallbackToPropagation))))
    }
    return copies.count
}

/// First view (spec §3): every row of `peerHex` that carries a duration and has no `expiresAt`
/// yet is stamped `now + expirySeconds`. Outgoing rows are stamped at send, so in practice this
/// touches received rows. Returns how many rows changed, so the caller knows whether to reload.
private func stampViewed(_ database: any DatabaseWriter, _ peerHex: String, now: Date) async throws -> Int {
    try await database.write { db in
        let unstamped = try Message
            .where { $0.peerHex.eq(peerHex) && $0.expirySeconds.isNot(nil) && $0.expiresAt.is(nil) }
            .fetchAll(db)
        for row in unstamped {
            guard let seconds = row.expirySeconds else { continue }
            let due: Date? = now.addingTimeInterval(TimeInterval(seconds))
            try Message.where { $0.id.eq(row.id) }.update { $0.expiresAt = due }.execute(db)
        }
        return unstamped.count
    }
}

/// Resend on launch (brief 2026-10-21). ReTiCA keeps pending sends in memory only, so a row a
/// previous run left `sending` never settles. In one write:
/// - every group copy the previous run left `sending` goes back to waiting with no hash, so the
///   group dispatch sends it again once the member has a path, and its row's derived status is
///   refreshed. A copy of a row stamped at or after `launchedAt`, or whose hash is in `inFlight`
///   (sent by this run), is left alone;
/// - every one-to-one outgoing `sending` row stamped before `launchedAt` (timer-change and group
///   event lines excepted) is rebuilt like a first send (`AppFeature.outgoingFields`) with a fresh
///   profile-photo plan, under a new LXMF timestamp and so a new hash. Every local reference to
///   the old hash moves with it: the reactions on it and other rows' `replyToHash`. A profile
///   photo pending on the old hash is settled as not delivered and re-planned, so a photo that
///   never arrived rides again. `expiresAt` keeps the first send's deadline. A row whose hash is
///   in `inFlight` (a Retry this run already handed over) is left alone;
/// - a row to a peer blocked since the send (spec 2026-10-15 §2), or whose attachment bytes are
///   gone, is marked failed instead;
/// - a row whose disappearing timer fell due (`expiresAt <= now`) is left for the purge.
/// Attachment bytes are read before the write, so the writer is not held on file reads. A row that
/// changed in between is left alone. Returns the messages to hand over, in send order, and the
/// rehashed rows (old → new hex).
private func rebuildOrphans(_ database: any DatabaseWriter, _ attachmentStore: AttachmentStore,
                            identity: Identity, launchedAt: Date, now: Date, inFlight: Set<String>,
                            myVersion: String, myWireName: String, myPhoto: Data?, imageAllowed: Bool)
    async throws -> (messages: [LXMessage], rehashed: [String: String]) {
    let (listed, attachments) = try await database.read { db in
        let orphans = try Message
            .where {
                $0.isOutgoing.eq(true) && $0.status.eq(MessageStatus.sending) && $0.groupHex.is(nil)
                    && $0.isTimerChange.eq(false) && $0.isGroupEvent.eq(false) && $0.timestamp < launchedAt
            }
            .order(by: \.timestamp)
            .fetchAll(db)
            .filter { $0.expiresAt.map { $0 > now } ?? true }
        let ids = orphans.map(\.id)
        return (orphans, try Attachment.where { $0.messageId.in(ids) }.fetchAll(db))
    }
    // Every orphan's bytes are held at once, unlike `sendTapped`'s one; orphans are few (accepted).
    let (attachmentBytes, bytesMissing) = readAttachmentBytes(attachments, attachmentStore)
    return try await database.write { [attachmentBytes, bytesMissing] db in
        let stuck = try GroupDelivery.where { $0.status.eq(MessageStatus.sending) }.fetchAll(db)
        var reset: Set<UUID> = []
        for copy in stuck {
            if let hash = copy.messageHash, inFlight.contains(hash) { continue }
            let row = try Message.where { $0.id.eq(copy.messageId) }.fetchOne(db)
            guard let row, row.timestamp < launchedAt else { continue }
            try resetGroupCopy(copy, db)
            reset.insert(copy.messageId)
        }
        for messageId in reset {
            try GroupDelivery.refreshDerivedStatus(messageId: messageId, db)
        }

        var messages: [LXMessage] = []
        var rehashed: [String: String] = [:]
        for (index, entry) in listed.enumerated() {
            // Re-read: an earlier orphan's rehash may have moved this row's `replyToHash`.
            let fetched = try Message.where { $0.id.eq(entry.id) }.fetchOne(db)
            // A row this run already handed over (a Retry tapped before this first connect) is
            // live under its current hash, like a group copy in flight.
            guard let orphan = fetched, orphan.status == MessageStatus.sending,
                  orphan.messageHash == entry.messageHash, !inFlight.contains(orphan.messageHash) else { continue }
            // A millisecond apart, so two identical orphans to one peer still hash differently.
            guard let rebuilt = try rebuildOutgoingRow(
                orphan, stored: attachmentBytes[orphan.id], bytesMissing: bytesMissing.contains(orphan.id),
                identity: identity, now: now.addingTimeInterval(Double(index) / 1000), failedNow: now,
                myVersion: myVersion, myWireName: myWireName, myPhoto: myPhoto, imageAllowed: imageAllowed, db)
            else { continue }
            rehashed[orphan.messageHash] = rebuilt.newHash
            messages.append(rebuilt.message)
        }
        return (messages, rehashed)
    }
}

/// The stored bytes of `attachments` by message id, and the message ids whose bytes are gone.
private func readAttachmentBytes(_ attachments: [Attachment], _ attachmentStore: AttachmentStore)
    -> (bytes: [UUID: (attachment: Attachment, data: Data)], missing: Set<UUID>) {
    var attachmentBytes: [UUID: (attachment: Attachment, data: Data)] = [:]
    var bytesMissing: Set<UUID> = []
    for attachment in attachments {
        guard attachment.hasBytes,
              let bytes = try? Data(contentsOf: attachmentStore.url(forRelativePath: attachment.path))
        else {
            bytesMissing.insert(attachment.messageId)
            continue
        }
        attachmentBytes[attachment.messageId] = (attachment, bytes)
    }
    return (attachmentBytes, bytesMissing)
}

/// One member's group copy back to waiting with no hash, so the group dispatch sends it again once
/// the member has a path. The photo pending on its old hash is settled as not delivered. The
/// caller refreshes the post's derived status.
private func resetGroupCopy(_ copy: GroupDelivery, _ db: GRDB.Database) throws {
    let noHash: String? = nil
    try GroupDelivery
        .where { $0.messageId.eq(copy.messageId) && $0.memberHex.eq(copy.memberHex) }
        .update {
            $0.status = GroupDeliveryStatus.waiting
            $0.messageHash = noHash
        }
        .execute(db)
    if let hash = copy.messageHash {
        try ProfilePhotoDelivery.applyOutcome(hash: hash, confirmed: false, db)
        try ProfileNameDelivery.applyOutcome(hash: hash, confirmed: false, db)
    }
}

/// Rebuilds one outgoing one-to-one row like a first send (`AppFeature.outgoingFields`) with a
/// fresh profile-photo plan, under the LXMF timestamp `now` and so a new hash, inside the caller's
/// write. Every local reference to the old hash moves with it: the reactions on it and other rows'
/// `replyToHash`. A profile photo pending on the old hash is settled as not delivered and
/// re-planned. A row to a blocked peer, or whose attachment bytes are gone, is marked failed
/// instead (keeping its first `failedAt`, else `failedNow`) and nil is returned. Shared by the
/// launch resend and Retry.
private func rebuildOutgoingRow(_ row: Message, stored: (attachment: Attachment, data: Data)?, bytesMissing: Bool,
                                identity: Identity, now: Date, failedNow: Date,
                                myVersion: String, myWireName: String, myPhoto: Data?, imageAllowed: Bool,
                                _ db: GRDB.Database) throws -> (message: LXMessage, newHash: String)? {
    let oldHash = row.messageHash
    // The photo and name pending on the old hash will never be settled by the node.
    try ProfilePhotoDelivery.applyOutcome(hash: oldHash, confirmed: false, db)
    try ProfileNameDelivery.applyOutcome(hash: oldHash, confirmed: false, db)
    let blocked = try BlockedPeer.fetch(peerHex: row.peerHex.lowercased(), db) != nil
    guard !blocked, !bytesMissing, let peer = Data(hexString: row.peerHex) else {
        let failedAt: Date? = row.failedAt ?? failedNow
        try Message.where { $0.id.eq(row.id) }
            .update {
                $0.status = MessageStatus.failed
                $0.failedAt = failedAt
            }
            .execute(db)
        return nil
    }
    let plan = ProfilePhotoOutbox.plan(myVersion: myVersion, myPhoto: myPhoto,
                                       delivery: try ProfilePhotoDelivery.fetch(row.peerHex, db),
                                       imageAllowed: imageAllowed)
    let namePlan = ProfileNameOutbox.plan(myName: myWireName, delivery: try ProfileNameDelivery.fetch(row.peerHex, db))
    let (message, rebuilt) = AppFeature.outgoing(
        identity: identity, peer: peer, peerHex: row.peerHex, text: row.body, now: now,
        fields: AppFeature.outgoingFields(
            attachment: stored.map { (kind: $0.attachment.kind, name: $0.attachment.name, data: $0.data) },
            replyTo: row.replyToHash.flatMap { Data(hexString: $0) },
            replyQuote: row.replyQuote, expirySeconds: row.expirySeconds, photo: plan, name: namePlan.fields),
        replyToHash: row.replyToHash, replyQuote: row.replyQuote)
    let newHash = rebuilt.messageHash
    try Message.where { $0.id.eq(row.id) }
        .update {
            $0.messageHash = newHash
            $0.senderTimestamp = rebuilt.senderTimestamp
            $0.wireSize = rebuilt.wireSize
            $0.titleSize = rebuilt.titleSize
            $0.contentSize = rebuilt.contentSize
            $0.fieldKeys = rebuilt.fieldKeys
        }
        .execute(db)
    try Reaction.where { $0.messageHash.eq(oldHash) }.update { $0.messageHash = newHash }.execute(db)
    let newReplyTo: String? = newHash
    try Message.where { $0.replyToHash.eq(oldHash) }.update { $0.replyToHash = newReplyTo }.execute(db)
    if let version = plan.pendingVersion {
        try ProfilePhotoDelivery.markPending(row.peerHex, version: version, hash: newHash, db)
    }
    if let name = namePlan.pendingName {
        try ProfileNameDelivery.markPending(row.peerHex, name: name, hash: newHash, db)
    }
    return (message, newHash)
}

/// Retry (brief 2026-10-21) of one failed outgoing one-to-one row, in one write: rebuilt by
/// `rebuildOutgoingRow` under a new hash, then `sending` again with its failure cleared. A row that
/// is no longer failed, is a timer change, or whose disappearing timer fell due is left alone; a
/// blocked peer or missing attachment bytes leave it failed. Returns the message to hand over and
/// the old and new hash, or nil when nothing is to be sent.
private func rebuildForRetry(_ database: any DatabaseWriter, _ attachmentStore: AttachmentStore, id: UUID,
                             identity: Identity, now: Date, myVersion: String, myWireName: String, myPhoto: Data?, imageAllowed: Bool)
    async throws -> (message: LXMessage, oldHash: String, newHash: String)? {
    let (listed, attachments) = try await database.read { db in
        (try Message.where { $0.id.eq(id) }.fetchOne(db),
         try Attachment.where { $0.messageId.eq(id) }.fetchAll(db))
    }
    guard let listed else { return nil }
    let (attachmentBytes, bytesMissing) = readAttachmentBytes(attachments, attachmentStore)
    return try await database.write { [attachmentBytes, bytesMissing] db in
        let fetched = try Message.where { $0.id.eq(id) }.fetchOne(db)
        guard let row = fetched, row.isOutgoing, row.status == MessageStatus.failed, row.groupHex == nil,
              !row.isTimerChange, !row.isGroupEvent, row.messageHash == listed.messageHash,
              row.expiresAt.map({ $0 > now }) ?? true
        else { return nil }
        guard let rebuilt = try rebuildOutgoingRow(
            row, stored: attachmentBytes[id], bytesMissing: bytesMissing.contains(id),
            identity: identity, now: now, failedNow: now,
            myVersion: myVersion, myWireName: myWireName, myPhoto: myPhoto, imageAllowed: imageAllowed, db)
        else { return nil }
        let noFailure: Date? = nil
        let noReason: String? = nil
        try Message.where { $0.id.eq(id) }
            .update {
                $0.status = MessageStatus.sending
                $0.failedAt = noFailure
                $0.failureReason = noReason
            }
            .execute(db)
        return (rebuilt.message, row.messageHash, rebuilt.newHash)
    }
}

/// Read before a failure report for `hash` is applied: the conversation it is about to fail in,
/// when that is news the user should hear (brief 2026-10-21). A one-to-one outgoing message that
/// is not yet settled (not stored, delivered, cancelled or already failed) gives its peer. A group
/// post's copy gives the group, once per post: only when no other copy of that post has failed
/// yet. Timer changes and group event lines can't be retried, so they give nil.
private func conversationNewlyFailing(hash: String, _ db: GRDB.Database) throws -> String? {
    let settled = [MessageStatus.propagated, MessageStatus.delivered, MessageStatus.cancelled, MessageStatus.failed]
    let direct = try Message
        .where {
            $0.messageHash.eq(hash) && $0.isOutgoing && $0.groupHex.is(nil)
                && $0.isTimerChange.eq(false) && $0.isGroupEvent.eq(false)
        }
        .fetchOne(db)
    if let direct {
        return settled.contains(direct.status) ? nil : direct.peerHex
    }
    let copy = try GroupDelivery.where { $0.messageHash.eq(hash) }.fetchOne(db)
    guard let copy, !settled.contains(copy.status) else { return nil }
    let post = try Message.where { $0.id.eq(copy.messageId) }.fetchOne(db)
    guard let post, !post.isGroupEvent, let groupHex = post.groupHex else { return nil }
    let alreadyFailed = try GroupDelivery
        .where { $0.messageId.eq(copy.messageId) && $0.status.eq(MessageStatus.failed) }
        .fetchAll(db)
    return alreadyFailed.isEmpty ? groupHex : nil
}

/// Retry of a group post: its failed member copies go back to waiting and its derived status is
/// refreshed, the same reset the launch resend uses, inside the caller's write. The caller runs
/// the group dispatch.
private func resetFailedGroupCopies(messageId: UUID, _ db: GRDB.Database) throws {
    let failed = try GroupDelivery
        .where { $0.messageId.eq(messageId) && $0.status.eq(MessageStatus.failed) }
        .fetchAll(db)
    guard !failed.isEmpty else { return }
    for copy in failed { try resetGroupCopy(copy, db) }
    try GroupDelivery.refreshDerivedStatus(messageId: messageId, db)
}

/// Runs the hand-over part of a group effect (its write and the copies to reachable members), then
/// ends the reservation the reducer made in `pendingHandOvers`, whether it handed over or threw.
private func handingOver(_ send: Send<AppFeature.Action>, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch {
        await send(.handOverEnded)
        throw error
    }
    await send(.handOverEnded)
}

/// The profile-photo plan for one outgoing one-to-one message (spec 2026-10-19): my bytes are read
/// only when I have a version, and the peer's delivery row decides image, tag or removal.
private func profilePhotoPlan(_ database: any DatabaseWriter, _ avatarStore: AvatarStore, peerHex: String,
                              myVersion: String, imageAllowed: Bool) async throws -> ProfilePhotoOutbox.Plan {
    let delivery = try await database.read { try ProfilePhotoDelivery.fetch(peerHex, $0) }
    return ProfilePhotoOutbox.plan(myVersion: myVersion, myPhoto: myVersion.isEmpty ? nil : avatarStore.mine(),
                                   delivery: delivery, imageAllowed: imageAllowed)
}

/// The display-name plan for one outgoing one-to-one message (spec 2026-10-25): the peer's name
/// delivery row decides whether my name rides.
private func profileNamePlan(_ database: any DatabaseWriter, peerHex: String,
                             myWireName: String) async throws -> (fields: [MsgPackValue.IntPair], pendingName: String?) {
    let delivery = try await database.read { try ProfileNameDelivery.fetch(peerHex, $0) }
    return ProfileNameOutbox.plan(myName: myWireName, delivery: delivery)
}

/// Applies a received profile photo and/or LXMF icon to the sender's `PeerProfile` (spec
/// 2026-10-19 "Receiving"). The caller has already dropped both for an unvalidated sender.
///
/// Final review 2, the expiry amendment A10 pattern: a photo or removal applies only when the
/// sender set it strictly later than the stored one (`PeerProfile.photoSetAt`), so a propagated
/// older message arriving after a direct newer one cannot roll the avatar back. Its time is the
/// sender's timestamp capped at arrival, so a future-dated clock cannot lock the avatar. The read
/// and the compare happen inside the write that applies it. A new version's file is written
/// first (the row never names a missing file); a refused one's file is deleted again. The
/// replaced (or removed) file is deleted after the write commits. A tag changes nothing; the icon
/// stays last-writer-wins. Nothing here throws: every failure is logged and the message it rode on
/// is still stored.
private func applyPeerProfile(_ profile: ProfileWire.Decoded?, _ icon: IconAppearance?, peerHex: String,
                              sentAt senderTime: Date?, at now: Date, _ database: any DatabaseWriter,
                              _ avatarStore: AvatarStore, _ send: Send<AppFeature.Action>) async {
    guard profile != nil || icon != nil else { return }
    let tag = String(peerHex.prefix(8))
    let setAt = min(senderTime ?? now, now)
    do {
        var staleFile: String? = nil
        var changed = false
        switch profile {
        case let .photo(version, jpeg)?:
            let versionHex = version.hexString
            // Only decides whether the file needs writing; the write below decides the row.
            let storedVersion = try await database.read { try PeerProfile.fetch(peerHex, $0)?.photoVersion }
            // nil when this version's file is already stored (the row's own path is reused).
            var written: String? = nil
            if storedVersion != versionHex {
                do {
                    written = try avatarStore.storePeer(jpeg, peerHex: peerHex, version: versionHex)
                } catch {
                    AppFeature.inbound.error("profile photo write failed for \(tag, privacy: .public): \(String(describing: error), privacy: .public)")
                    break
                }
            }
            let newFile = written
            let outcome: (applied: Bool, versionChanged: Bool, replaced: String?, current: String?)
            do {
                outcome = try await database.write { db in
                    let existing = try PeerProfile.fetch(peerHex, db)
                    let versionChanged = existing?.photoVersion != versionHex
                    // A same-version row keeps its own file; a new version needs the one written.
                    let rowPath = versionChanged ? newFile : existing?.photoPath
                    guard PeerProfile.isNewer(setAt, than: existing), let rowPath
                    else { return (false, false, nil, existing?.photoPath) }
                    let replaced = try PeerProfile.setPhoto(peerHex, version: versionHex, path: rowPath,
                                                            setAt: setAt, at: now, db)
                    return (true, versionChanged, replaced, rowPath)
                }
            } catch {
                // The row still names the old file (a different version, so a different name):
                // the one just written is orphaned.
                if let newFile { try? avatarStore.delete(newFile) }
                throw error
            }
            staleFile = outcome.replaced
            changed = outcome.versionChanged
            if !outcome.applied, let newFile, outcome.current != newFile {
                // Refused as older: the file just written is named by no row.
                try? avatarStore.delete(newFile)
            }
        case .removed?:
            let outcome = try await database.write { db -> (changed: Bool, removed: String?) in
                let existing = try PeerProfile.fetch(peerHex, db)
                guard PeerProfile.isNewer(setAt, than: existing) else { return (false, nil) }
                let had = existing?.photoPath != nil || existing?.photoVersion != nil
                return (had, try PeerProfile.clearPhoto(peerHex, setAt: setAt, at: now, db))
            }
            staleFile = outcome.removed
            changed = outcome.changed
        case .tag?, nil:
            break
        }
        if let icon {
            let iconChanged = try await database.write { db -> Bool in
                let existing = try PeerProfile.fetch(peerHex, db)
                guard existing.map({ IconAppearance(name: $0.iconName ?? "", fg: $0.iconFg ?? "", bg: $0.iconBg ?? "") }) != icon
                else { return false }
                try PeerProfile.setIcon(peerHex, icon, at: now, db)
                return true
            }
            changed = changed || iconChanged
        }
        if let staleFile {
            do {
                try avatarStore.delete(staleFile)
            } catch {
                AppFeature.inbound.error("profile photo delete failed for \(tag, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        if changed {
            let row = try await database.read { try PeerProfile.fetch(peerHex, $0) }
            await send(.peerProfileUpdated(peerHex: peerHex, row))
        }
    } catch {
        AppFeature.inbound.error("peer profile update failed for \(tag, privacy: .public): \(String(describing: error), privacy: .public)")
    }
}

/// Applies a received display name (`""` = cleared) to the sender's `PeerProfile` (spec
/// 2026-10-25 "Receiving"). The caller has already dropped it for an unvalidated sender. Its time
/// is the sender's timestamp capped at arrival, the photo rule, and only a strictly newer one
/// applies (`PeerProfile.setName`), so a late older message never rolls the name back. Never
/// throws: a failure is logged and the message it rode on is still stored.
private func applyPeerName(_ name: String?, peerHex: String, sentAt senderTime: Date?, at now: Date,
                           _ database: any DatabaseWriter, _ send: Send<AppFeature.Action>) async {
    guard let name else { return }
    let setAt = min(senderTime ?? now, now)
    do {
        let row = try await database.write { db -> PeerProfile? in
            guard try PeerProfile.setName(peerHex, name: name, setAt: setAt, at: now, db) else { return nil }
            return try PeerProfile.fetch(peerHex, db)
        }
        if let row { await send(.peerProfileUpdated(peerHex: peerHex, row)) }
    } catch {
        AppFeature.inbound.error("peer name update failed for \(String(peerHex.prefix(8)), privacy: .public): \(String(describing: error), privacy: .public)")
    }
}

/// The timer a send should carry (amendment A16). `known` is `.some(value)` once the open thread's
/// setting has loaded (value nil = off) and nil before that, in which case the stored setting is
/// read so a send within milliseconds of opening a thread still carries the field.
private func resolveExpiry(_ known: Int??, peerHex: String, _ database: any DatabaseWriter) async throws -> Int? {
    if let known { return known }
    return try await database.read { try ConversationSetting.expiry(for: peerHex, $0) }
}

/// Purge what is due, then tell the reducer what is left so it can arm the sleeper (spec §3
/// "Purge"). Called on launch, foreground, thread open, after every stamp, after every send with a
/// timer, and when the sleeper fires. Decoded images of the purged attachments are evicted from
/// the app's cache on the way (amendment A17), so a deleted photo does not stay in memory.
private func purgeAndReschedule(_ database: any DatabaseWriter, _ attachmentStore: AttachmentStore,
                                _ evictor: AttachmentCacheEvictor,
                                now: Date, _ send: Send<AppFeature.Action>) async throws {
    let result = try await MessagePurge.run(database, attachmentStore: attachmentStore, now: now)
    // Unread badge: a purged row may have been counted.
    if result.purged > 0 { try await refreshBadge(database) }
    if !result.purgedAttachmentIds.isEmpty {
        await evictor.evict(result.purgedAttachmentIds)
    }
    await send(.expiryPurgeCompleted(purged: result.purged, nextDue: result.nextDue))
}

extension AppFeature {
    /// `.enableRatchets` for the delivery destination with the ring saved in the Keychain (`[]` the
    /// first time, which starts a new ring), once per run. Reference LXMF enables ratchets on every
    /// delivery destination; ReTiCA leaves that to the host, because only the host can keep the
    /// private keys (ReTiCA README, "Own ratchets").
    ///
    /// When the Keychain read fails, ratchets stay off for this run: enabling with `[]` would start a
    /// new ring, and its first rotation would overwrite the saved one, so messages peers encrypted to
    /// the old ratchets (some held days at a propagation node) could never be decrypted. Off, the
    /// saved ring is untouched for the next launch. But messages encrypted to it that arrive in this
    /// run are lost for good: a propagation sync marks every downloaded entry as downloaded (and has
    /// the node purge it) before the decrypt, and the push-inbox drain drops a packet that does not
    /// decrypt after the extension has already proven it to the sender.
    ///
    /// `.setEnforceRatchets` is deliberately never sent. Reference's default is off, and enforcing
    /// would drop every message a peer encrypts to the identity key (a peer that has not heard a
    /// ratcheted announce from us yet does exactly that).
    func enableOwnRatchetsEffect(_ state: inout State) -> Effect<Action> {
        guard !state.ownRatchetsEnabled else { return .none }
        let deliveryHash = LXMessage.deliveryHash(identityHash: state.identity.hash)
        guard let ring = ownRatchetStore.load(deliveryHash) else {
            AppFeature.inbound.error("own ratchet ring unreadable: ratchets stay off for this run")
            return .none
        }
        state.ownRatchetsEnabled = true
        return .send(.node(.client(.endpoint(.enableRatchets(destinationHash: deliveryHash, ring: ring)))))
    }

    /// Hands Transport the persisted tunnel identity (see `TunnelIdentityStore`), read synchronously
    /// at launch. Read only while Transport has none, so a second `.onLaunch` costs no Keychain
    /// read. A failed read leaves it unset for the run: no tunnel synthesis, nothing else changes.
    func setTunnelIdentityEffect(_ state: State) -> Effect<Action> {
        guard state.node.client.endpoint.transport.tunnelIdentity == nil else { return .none }
        guard let identity = tunnelIdentityStore.load() else {
            AppFeature.inbound.error("tunnel identity unavailable: hubs restore our paths only after we announce, this run")
            return .none
        }
        return .send(.node(.client(.endpoint(.setTunnelIdentity(identity)))))
    }

    /// `.rehydrateDestinationStamp` for each of our destinations with a saved stamp: the delivery
    /// destination and the propagation one (node mode). Read synchronously at launch. One without
    /// a saved stamp is mined at its first announce, and that announce waits for it, which the log
    /// line here dates.
    func rehydrateDestinationStampsEffect(_ state: State) -> Effect<Action> {
        let identity = state.identity
        let hashes = [LXMessage.deliveryHash(identityHash: identity.hash),
                      Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                  aspects: ["propagation"], identity: identity)?.hash].compactMap { $0 }
        var effects: [Effect<Action>] = []
        for hash in hashes {
            if let stamp = destinationStampStore.load(hash) {
                effects.append(.send(.node(.client(.endpoint(.rehydrateDestinationStamp(destinationHash: hash, stamp: stamp))))))
            } else if hash == hashes.first {
                AppFeature.inbound.notice("announce held: no saved destination stamp, mining one at the first announce")
            }
        }
        return .concatenate(effects)
    }

    /// Tells ReTiCA to hold or release outbound when what the reasons want (`heldForBackground`,
    /// `heldForNoInterface`) differs from what it was last told (`outboundHeld`). One flag in the
    /// library, two reasons here: lifting one reason releases only when the other is off too.
    func applyOutboundHold(_ state: inout State) -> Effect<Action> {
        let wanted = state.heldForBackground || state.heldForNoInterface
        guard wanted != state.outboundHeld else { return .none }
        state.outboundHeld = wanted
        return .send(.node(.client(.holdOutbound(wanted))))
    }

    /// Writes Transport's current ring for the delivery destination to the Keychain, if there is
    /// one (none when ratchets are off for the run, and an empty ring is never written).
    func saveOwnRatchetRing(_ state: State) {
        let deliveryHash = LXMessage.deliveryHash(identityHash: state.identity.hash)
        guard let ring = state.node.client.endpoint.transport.ownRatchets[deliveryHash]?.ring,
              !ring.isEmpty else { return }
        if !ownRatchetStore.save(deliveryHash, ring) {
            AppFeature.inbound.error("own ratchet ring not saved: \(ring.count, privacy: .public) keys would be lost on relaunch")
        }
    }
}

/// Prune `seenHashRows` to `RingSet.capacity` (10 000), keeping the newest rows.
///
/// Must be called inside a write transaction after every insert. The in-memory `RingSet` evicts
/// the oldest hash at capacity, so pruning oldest-first keeps the DB consistent with the ring.
/// Without this prune, the table grows without bound while mirroring a bounded structure.
///
/// The SQL is `DELETE … WHERE hashHex IN (SELECT hashHex … ORDER BY storedAt ASC LIMIT max(0, count - 10000))`.
/// Structured-queries doesn't expose a `LIMIT` on DELETE directly, so we use a `WHERE … IN (SELECT …)`
/// shape, which is a standard GRDB / SQLite pattern.
private func pruneSeenHashes(_ db: GRDB.Database) throws {
    // RingSet capacity — must match LXMFRouter.State's `RingSet(capacity: 10_000)`.
    let capacity = 10_000
    try db.execute(sql: """
        DELETE FROM seenHashRows
        WHERE hashHex IN (
            SELECT hashHex FROM seenHashRows
            ORDER BY storedAt ASC
            LIMIT MAX(0, (SELECT COUNT(*) FROM seenHashRows) - \(capacity))
        )
        """)
}

/// Upsert a seen-hash row and prune to the ring capacity (shared by text and reaction receives).
private func recordSeenHash(_ hashHex: String, at now: Date, _ db: GRDB.Database) throws {
    try SeenHashRow.where { $0.hashHex.eq(hashHex) }.delete().execute(db)
    try SeenHashRow.insert { SeenHashRow(hashHex: hashHex, storedAt: now) }.execute(db)
    try pruneSeenHashes(db)
}
