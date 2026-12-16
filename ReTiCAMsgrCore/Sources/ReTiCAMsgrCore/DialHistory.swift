import Foundation
import ComposableArchitecture
import Network
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport

// MARK: - The network the device is on

/// The kind of network the device's default route goes over, as the dial history records it.
public enum NetworkType: String, Codable, Equatable, Sendable {
    case wifi, cellular, wired, other
    /// No usable route at all.
    case noNetwork = "none"
    /// The path monitor has not reported yet. Not `none`: right after `start` an `NWPathMonitor`'s
    /// `currentPath` reads unsatisfied with no interfaces even on Wi-Fi (half a second later it is
    /// satisfied), and the first dial after a relaunch is the row the history exists for.
    case unknown

    /// `path` as one of the five: unsatisfied is `none`; otherwise the first of Wi-Fi, cellular,
    /// wired Ethernet the path uses, else `other` (a VPN alone, loopback, …).
    init(path: NWPath) {
        guard path.status == .satisfied else {
            self = .noNetwork
            return
        }
        if path.usesInterfaceType(.wifi) {
            self = .wifi
        } else if path.usesInterfaceType(.cellular) {
            self = .cellular
        } else if path.usesInterfaceType(.wiredEthernet) {
            self = .wired
        } else {
            self = .other
        }
    }

    /// False only when the device is known to have no LAN to search: on cellular alone, or with no
    /// network. Wi-Fi, wired, a VPN alone (`other`, whose underlying network is not visible here)
    /// and a path not yet reported (`unknown`) all may have one.
    public var hasLocalNetwork: Bool {
        switch self {
        case .cellular, .noNetwork: false
        case .wifi, .wired, .other, .unknown: true
        }
    }
}

/// Reads the network the device is on now. The live value runs one `NWPathMonitor` for the life of
/// the process; tests set what it reports.
public struct NetworkPathClient: Sendable {
    public var current: @Sendable () -> NetworkType
    /// Every report of the monitor, the current value first if one is known. A test value finishes at once.
    public var updates: @Sendable () -> AsyncStream<NetworkType>

    public init(
        current: @escaping @Sendable () -> NetworkType,
        updates: @escaping @Sendable () -> AsyncStream<NetworkType> = { AsyncStream { $0.finish() } }
    ) {
        self.current = current
        self.updates = updates
    }

    /// What `tracker` was last told; `unknown` until it is told anything.
    public static func tracking(_ tracker: NetworkPathTracker) -> NetworkPathClient {
        NetworkPathClient(current: { tracker.current }, updates: { tracker.updates() })
    }

    /// Starts the live path monitor now (the app calls this at start, before `.onLaunch`), so its
    /// first report has the best chance of landing before the launch's dial is stamped. Never waits.
    public static func startLiveMonitor() {
        _ = LivePathMonitor.shared
    }
}

/// The latest network a path monitor reported. Before the first report it reads `unknown`: a
/// monitor's own `currentPath` at that point is not a reading of the network.
public final class NetworkPathTracker: Sendable {
    private struct Guarded {
        var latest: NetworkType?
        var nextID = 0
        var continuations: [Int: AsyncStream<NetworkType>.Continuation] = [:]
    }
    private let guarded = LockIsolated(Guarded())

    public init() {}

    /// The monitor reported `type`: kept, and yielded to every open `updates()` stream.
    public func update(_ type: NetworkType) {
        let targets = guarded.withValue { g -> [AsyncStream<NetworkType>.Continuation] in
            g.latest = type
            return Array(g.continuations.values)
        }
        for continuation in targets { continuation.yield(type) }
    }

    /// A stream of every report from now on, starting with the current value if one is known.
    public func updates() -> AsyncStream<NetworkType> {
        AsyncStream { continuation in
            let id = guarded.withValue { g -> Int in
                g.nextID += 1
                g.continuations[g.nextID] = continuation
                if let latest = g.latest { continuation.yield(latest) }
                return g.nextID
            }
            continuation.onTermination = { [guarded] _ in
                guarded.withValue { $0.continuations[id] = nil }
            }
        }
    }

    public var current: NetworkType { guarded.value.latest ?? .unknown }

    /// How many `updates()` streams are open. For tests.
    var subscriberCount: Int { guarded.value.continuations.count }
}

/// One `NWPathMonitor`, started on first use (`NetworkPathClient.startLiveMonitor`), feeding a
/// tracker.
private final class LivePathMonitor: @unchecked Sendable {
    static let shared = LivePathMonitor()
    private let monitor = NWPathMonitor()
    let tracker = NetworkPathTracker()

    private init() {
        let tracker = tracker
        monitor.pathUpdateHandler = { tracker.update(NetworkType(path: $0)) }
        monitor.start(queue: DispatchQueue(label: "com.reticamsgr.network-path"))
    }
}

extension NetworkPathClient: DependencyKey {
    public static let liveValue = NetworkPathClient(
        current: { LivePathMonitor.shared.tracker.current },
        updates: { LivePathMonitor.shared.tracker.updates() })
    public static let testValue = NetworkPathClient(current: { .other })
}

extension DependencyValues {
    public var networkPath: NetworkPathClient {
        get { self[NetworkPathClient.self] }
        set { self[NetworkPathClient.self] = newValue }
    }
}

// MARK: - The dial history

/// One TCP dial of a node: when the app issued it, why, on what network, and how it ended.
public struct DialRecord: Codable, Equatable, Sendable {
    /// Why the dial was made.
    public enum Reason: String, Codable, Equatable, Sendable {
        /// `.onLaunch`'s start of the endpoint.
        case launch
        /// The app came back to the screen (`.foregrounded`).
        case foreground
        /// A push woke the app (`.pushWake`).
        case pushWake
        /// The library's own redial after a drop (`TCPClientInterface.reconnectDelay`), or any
        /// dial the app did not issue.
        case reconnect
        /// The person's Connect, or a node edit in Settings.
        case settings
    }

    public enum Outcome: Codable, Equatable, Sendable {
        /// The socket came up, this many seconds after the dial was issued.
        case online(after: TimeInterval)
        /// The dial ended without a connection.
        case failed(String)
        /// A newer dial of the same node replaced it while it was still connecting.
        case superseded
    }

    /// Increases by one per dial across launches; identifies the record while it is in flight.
    public var serial: Int
    /// Wall-clock time the dial was issued.
    public var at: Date
    /// What was dialed, `host:port`.
    public var node: String
    public var reason: Reason
    /// The device's network when the dial was issued.
    public var network: NetworkType
    /// Nil while the dial is still connecting.
    public var outcome: Outcome?
    /// Where the connection came up (`TCPEvent.path`), as opposed to `network`, the default route
    /// when the dial was issued. Nil when no path was reported, and in records stored before this
    /// field existed.
    public var via: Via? = nil

    /// `TCPPath`, stored (it is not `Codable`).
    public struct Via: Codable, Equatable, Sendable {
        /// `"wifi"`, `"cellular"`, `"wired"`, `"loopback"` or `"other"`.
        public var interface: String
        /// The dial kept off Wi-Fi won the race against the Wi-Fi dial.
        public var viaFallback: Bool

        public init(interface: String, viaFallback: Bool) {
            self.interface = interface
            self.viaFallback = viaFallback
        }

        init(_ path: TCPPath) {
            self.init(interface: path.interface, viaFallback: path.viaFallback)
        }
    }

    /// How many dials the history keeps, the newest.
    public static let historyLimit = 200

    /// The outcome given to a dial of an earlier process that had none: the process ended (iOS
    /// killed it, or it crashed) while the dial was still connecting.
    public static let endedWithTheApp = Outcome.failed("the app ended while it was connecting")
}

/// A dial with no outcome yet.
struct DialInFlight: Equatable {
    var serial: Int
    var issuedAt: Date
    /// Its `.connect` has reached the interface. Until then the app has issued it (a launch's
    /// dial waits for the launch's reads) and the slot may still read `.disconnected`.
    var reached: Bool
}

extension AppFeature {
    /// How long a dial may stay connecting before a foreground or push wake dials the node again.
    /// A second `.connect` while the first is connecting replaces it (`TCPClientInterface` is
    /// `cancelInFlight`) and costs the hub a second connection and its announce, so a young dial
    /// is left alone; but a dial stuck connecting is the person's to escape by coming back to the
    /// app (field report 2026-11-18, H1), so an old one is not.
    public static let stuckDialTimeout: TimeInterval = 20
}

/// When a dial is issued and on what network: read only when there is a dial to record, so an
/// action that dials nothing reads neither `\.date` nor the network.
struct DialStamp {
    let now: Date
    let network: NetworkType
}

extension AppFeature.State {
    /// Records a dial of each of `ids` the app is about to issue. A dial of the same node still in
    /// flight is superseded by it.
    mutating func recordDialsIssued(_ ids: some Collection<InterfaceID>, reason: DialRecord.Reason,
                                    stamp: () -> DialStamp) {
        guard !ids.isEmpty else { return }
        let stamp = stamp()
        let now = stamp.now
        let network = stamp.network
        for id in ids {
            guard let slot = node.client.endpoint.tcpClients[id: id] else { continue }
            if let old = dialsInFlight[id] { setDialOutcome(serial: old.serial, .superseded) }
            let serial = (dialHistory.last?.serial ?? 0) + 1
            let record = DialRecord(serial: serial, at: now, node: slot.interface.connectionKey,
                                    reason: reason, network: network, outcome: nil)
            $dialHistory.withLock { history in
                history.append(record)
                if history.count > DialRecord.historyLimit {
                    history.removeFirst(history.count - DialRecord.historyLimit)
                }
            }
            dialsInFlight[id] = DialInFlight(serial: serial, issuedAt: now, reached: false)
        }
    }

    /// Gives every recorded dial that has no outcome and is not in flight in this process the
    /// outcome `DialRecord.endedWithTheApp`.
    mutating func closeDialsOfAnEarlierProcess() {
        let live = Set(dialsInFlight.values.map(\.serial))
        guard dialHistory.contains(where: { $0.outcome == nil && !live.contains($0.serial) }) else { return }
        $dialHistory.withLock { history in
            for index in history.indices where history[index].outcome == nil && !live.contains(history[index].serial) {
                history[index].outcome = DialRecord.endedWithTheApp
            }
        }
    }

    mutating func setDialOutcome(serial: Int, _ outcome: DialRecord.Outcome) {
        $dialHistory.withLock { history in
            guard let index = history.lastIndex(where: { $0.serial == serial }) else { return }
            history[index].outcome = outcome
        }
    }

    /// Ends the dial in flight for `id`, if any, with `outcome`. Only a dial whose `.connect` has
    /// reached the interface can end: an event on the slot before that belongs to the connection
    /// the dial is about to replace.
    mutating func endDial(_ id: InterfaceID, _ outcome: (DialInFlight) -> DialRecord.Outcome) {
        guard let dial = dialsInFlight[id], dial.reached else { return }
        dialsInFlight[id] = nil
        setDialOutcome(serial: dial.serial, outcome(dial))
    }

    /// Notes where the connection of the dial that just came up on `id` runs.
    mutating func setDialVia(serial: Int, _ via: DialRecord.Via) {
        $dialHistory.withLock { history in
            guard let index = history.lastIndex(where: { $0.serial == serial }) else { return }
            history[index].via = via
        }
    }

    /// The TCP slots a foreground or push wake dials: those not online, except one whose dial in
    /// flight is younger than `stuckDialTimeout` (connecting, or issued and still on its way to
    /// the interface, as a launch's dial is while the launch's reads run).
    func tcpSlotsToRedial(now: Date) -> [InterfaceID] {
        node.client.endpoint.tcpClients.compactMap { slot in
            guard slot.interface.status != .online, !connectedInterfaces.contains(slot.id) else { return nil }
            if let dial = dialsInFlight[slot.id],
               now.timeIntervalSince(dial.issuedAt) < AppFeature.stuckDialTimeout {
                return nil
            }
            return slot.id
        }
    }
}

extension AppFeature {
    /// Now and the network now, for the dial history.
    func dialStamp() -> DialStamp {
        DialStamp(now: date.now, network: networkPath.current())
    }

    /// Records `ids` as dialed now for `reason`; the caller issues the dials.
    func recordDials(_ ids: some Collection<InterfaceID>, _ reason: DialRecord.Reason, _ state: inout State) {
        state.recordDialsIssued(ids, reason: reason, stamp: dialStamp)
    }

    /// The slots `.endpoint(.start)` dials: every TCP slot the node list wants (a stale one is
    /// removed before the start reaches it).
    static func startDialIDs(_ state: State) -> [InterfaceID] {
        var wanted = Set(state.enabledNodes.map(\.interfaceID))
        if let pending = state.pendingUnregister { wanted.insert(pending.interfaceID) }
        return state.node.client.endpoint.tcpClients.ids.filter { wanted.contains($0) }
    }

    /// Follows every TCP dial to its outcome. It runs after the child reducers, so a slot's status
    /// is already the new one.
    func reduceDialHistory(_ state: inout State, _ action: Action) {
        guard case let .node(.client(.endpoint(endpoint))) = action else { return }
        switch endpoint {
        case let .tcpClients(.element(id, .interface(.connect))):
            state.lastOnlineDial[id] = nil
            if var dial = state.dialsInFlight[id], !dial.reached {
                // The dial the app recorded when it issued it.
                dial.reached = true
                state.dialsInFlight[id] = dial
            } else {
                // A dial the app did not issue: the library's redial after a drop.
                recordDials([id], .reconnect, &state)
                state.dialsInFlight[id]?.reached = true
            }
        case let .tcpClients(.element(id, .interface(.connectionEvent(.connected)))):
            let now = date.now
            // The path arrives right after this, when the dial is no longer in flight.
            state.lastOnlineDial[id] = state.dialsInFlight[id].flatMap { $0.reached ? $0.serial : nil }
            state.endDial(id) { .online(after: max(0, now.timeIntervalSince($0.issuedAt))) }
        case let .tcpClients(.element(id, .interface(.connectionEvent(.path(path))))):
            if let serial = state.lastOnlineDial[id] { state.setDialVia(serial: serial, DialRecord.Via(path)) }
        case let .tcpClients(.element(id, .interface(.connectionEvent(.disconnected(reason))))):
            state.lastOnlineDial[id] = nil
            state.endDial(id) { _ in .failed(reason ?? "disconnected") }
        case let .tcpClients(.element(id, .interface(.disconnect))):
            state.lastOnlineDial[id] = nil
            state.endDial(id) { _ in .failed("closed by the app") }
        case let .removeTCPClient(id):
            state.lastOnlineDial[id] = nil
            if let dial = state.dialsInFlight.removeValue(forKey: id) {
                state.setDialOutcome(serial: dial.serial, .failed("node removed"))
            }
        default:
            break
        }
    }
}
