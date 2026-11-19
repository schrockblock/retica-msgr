import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
import Sharing
import SQLiteData
import ReTiCA
import ReTiCAKeychain
import ReTiCAInterfaces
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
// Tests drive the actions the app's views send (open a chat, type, tap Send) and read what the
// person sees: rows of the `messages` table.
//
// What this does NOT model:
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
// only when `pushHubBindsQuietAnnounces` is true. False is the deployed hub; true is the hub after
// the bind-path-responses change, whose `/register` response says `binds_path_responses`. So
// after a reconnect that bound nothing, from the first tick on, what the hub writes for the
// phone's delivery destination is pushed, as for a closed connection, and not carried over the
// live socket. The hub itself stays a ReTiCA relay: like reference, it updates its path on a
// quiet announce and does not pass the announce on.
//
// `observer()` is a client of the hub that runs nothing: `floodedAnnounces(of:)` counts the
// distinct full announces the hub passed on to it, the announces the rest of the network hears.

/// One mock TCP connection. A client (phone or propagation node) has one, to the hub; the hub has
/// one per client.
private final class WorldSocket: Sendable {
    enum Role: Sendable, Equatable {
        /// A client's connection to the hub.
        case uplink
        /// The hub's connection to the client of that name.
        case downlink(String)
    }

    static let port: UInt16 = 4242
    let role: Role
    let host: String
    /// What the store wrote, oldest first.
    let out = LockIsolated<[Data]>([])
    /// Closed by its owner: nothing written to it arrives, nothing reaches it, until the next open.
    let down = LockIsolated(false)
    /// The far end refuses a dial made before this instant of the world clock (`Hub.refuse`).
    let refusedUntil = LockIsolated<TestClock<Duration>.Instant?>(nil)
    /// Dials the far end refused.
    let refusedDials = LockIsolated(0)
    /// A dial made before this instant of the world clock reaches nothing: it neither connects nor
    /// fails, as a SYN into a network with no route back (`Hub.stall`).
    let stalledUntil = LockIsolated<TestClock<Duration>.Instant?>(nil)
    /// Every dial, in order: when (world clock) and whether the far end took it.
    let dials = LockIsolated<[(at: TestClock<Duration>.Instant, accepted: Bool)]>([])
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
    /// far end refuses, a dial fails at once (`.disconnected`, then the stream ends) and the
    /// socket stays down.
    func open() -> AsyncStream<TCPEvent> {
        let now = clock.now
        return channel.withValue { channel in
            channel.opens += 1
            if let until = refusedUntil.value, now < until {
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                input.yield(.disconnected(reason: "connection refused"))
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
            dials.withValue { $0.append((now, true)) }
            if channel.opens == 1 { return channel.stream }
            let (stream, input) = AsyncStream<TCPEvent>.makeStream()
            input.yield(.connected)
            channel.stream = stream
            channel.input = input
            down.setValue(false)
            return stream
        }
    }

    /// The owner closed it. The other end is never told (a hub sees a dormant interface).
    func close() { down.setValue(true) }

    /// The far end reset the connection: the owner hears `.disconnected` and the stream ends.
    func reset() {
        down.setValue(true)
        let input = channel.value.input
        input.yield(.disconnected(reason: "connection reset by peer"))
        input.finish()
    }

    /// The pool key the owning store dials it by (`TCPClientInterface.State.connectionKey`).
    var key: String { "\(host):\(WorldSocket.port)" }
}

/// One store's attachment to the simulated network.
@MainActor
final class WorldPort {
    let name: String
    fileprivate let isHub: Bool
    fileprivate let wiring: Wiring
    fileprivate var carried: [String: Int] = [:]
    /// The owner's process is running and has dialed.
    fileprivate var online = false
    /// Within reach of the hub. A phone out of range keeps its socket open but nothing moves.
    fileprivate var plugged = true

    fileprivate init(name: String, isHub: Bool, wiring: Wiring) {
        self.name = name
        self.isHub = isHub
        self.wiring = wiring
    }

    fileprivate var reachable: Bool { online && plugged }
    fileprivate var uplink: WorldSocket? { wiring.sockets.values.first { $0.role == .uplink } }
}

/// The mock sockets of one store and the dependencies every store of the world shares in kind.
private struct Wiring: Sendable {
    /// By pool key.
    let sockets: [String: WorldSocket]
    let clock: TestClock<Duration>
    let epoch: TestClock<Duration>.Instant
    /// Draws made so far by every store of the world, for `randomBytes`.
    let draws: LockIsolated<UInt64>

    func apply(_ values: inout DependencyValues) {
        let sockets = sockets
        values.tcpConnectionPool = TCPConnectionPool(connection: { key in
            guard let socket = sockets[key] else {
                return TCPConnection(open: { _, _ in AsyncStream { $0.finish() } }, send: { _ in }, close: { })
            }
            return TCPConnection(
                open: { _, _ in socket.open() },
                send: { frame in socket.out.withValue { $0.append(frame) } },
                close: { socket.close() })
        })
        // Wall time follows the test clock, so timeouts, stamps of rows and expiries are virtual.
        let clock = clock
        let epoch = epoch
        let now = DateGenerator {
            let d = epoch.duration(to: clock.now).components
            return AppWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
        }
        values.continuousClock = clock
        values.date = now
        values.transportDate = now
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
    private let draws = LockIsolated<UInt64>(0)
    /// Raw packets the hub pushed for each phone (by name) and no push has carried yet, oldest first.
    private var pushes: [String: [Data]] = [:]
    /// DATA packets for each phone's delivery destination carried to it over its open socket.
    private var socketArrivals: [String: [Data]] = [:]
    /// The propagation node's identity, fixed when the world is made, so a phone made before the
    /// node can already be pointed at it.
    let propagationNodeIdentity = Identity()
    /// The push hub binds a phone on a quiet announce with hops 1 too, not only a full one (see the
    /// top of this file). False: the deployed hub.
    var pushHubBindsQuietAnnounces = false
    /// The push hub's binding of each registered phone, by name.
    private var pushBindings: [String: PushBinding] = [:]
    /// The client that hears what the hub floods (`observer()`).
    private var observerPort: WorldPort?
    /// Distinct full announces the hub passed on to the observer: by destination, the random hash of
    /// each.
    private var floodedToObserver: [Data: Set<Data>] = [:]

    init() { epoch = clock.now }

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

    private func makePort(_ name: String, sockets: [WorldSocket], isHub: Bool = false) -> WorldPort {
        let wiring = Wiring(sockets: Dictionary(uniqueKeysWithValues: sockets.map { ($0.key, $0) }),
                            clock: clock, epoch: epoch, draws: draws)
        let port = WorldPort(name: name, isHub: isHub, wiring: wiring)
        ports.append(port)
        return port
    }

    /// A phone with the app installed, not launched. `usesPropagationNode`: the app is pointed at the
    /// world's propagation node (through `\.defaultPropagationHex`, the production path); false, it
    /// has none. `ratchets`: the app keeps its own ratchet ring in its Keychain, as the iOS app does;
    /// false, the ring cannot be read and ratchets stay off for the run.
    /// `networkReported`: the app's path monitor has reported Wi-Fi; false, it has reported nothing
    /// yet (`Phone.networkPath`).
    func phone(_ name: String, usesPropagationNode: Bool = true, ratchets: Bool = true,
               networkReported: Bool = true) -> Phone {
        precondition(hubs.isEmpty, "make every phone before the hub: the hub gets a connection per client")
        let port = makePort(name, sockets: [WorldSocket(role: .uplink, host: AppWorld.hubHost, clock: clock)])
        let phone = Phone(name: name, port: port, wiring: port.wiring,
                          propagationHex: usesPropagationNode ? propagationNodeAddress.hexString : nil,
                          ratchets: ratchets, world: self)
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
        let clients = ports.map(\.name)
        let port = makePort(AppWorld.hubHost, sockets: clients.map { WorldSocket(role: .downlink($0), host: $0, clock: clock) },
                            isHub: true)
        let wiring = port.wiring
        let slots = IdentifiedArray(uniqueElements: clients.sorted().map {
            TCPEndpoint.State(host: $0, port: WorldSocket.port, reconnectOnDrop: false,
                              interfaceID: InterfaceID("tcp:\($0)"))
        })
        let store = TestStore(initialState: TransportEndpoint.State(tcpClients: slots)) {
            TransportEndpoint()
        } withDependencies: {
            wiring.apply(&$0)
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        let hub = Hub(identity: Identity(), store: store, port: port, world: self)
        hubs.append(hub)
        return hub
    }

    /// A real `LXMFServiceNode` that turns node mode on when started, connected to the hub. Its stamp
    /// cost is 1, so a propagated copy's proof-of-work takes no time worth noticing. Make it before
    /// the hub.
    func propagationNode() -> NodeHost {
        precondition(hubs.isEmpty, "make the propagation node before the hub")
        precondition(nodeHosts.isEmpty, "one propagation node per world")
        let port = makePort("node", sockets: [WorldSocket(role: .uplink, host: AppWorld.hubHost, clock: clock)])
        let wiring = port.wiring
        let identity = propagationNodeIdentity
        let endpoint = TransportEndpoint.State(tcpClients: [
            TCPEndpoint.State(host: AppWorld.hubHost, port: WorldSocket.port, reconnectOnDrop: true,
                              interfaceID: InterfaceID("tcp:\(AppWorld.hubHost)")),
        ])
        let store = TestStore(initialState: LXMFServiceNode.State(identity: identity, endpoint: endpoint,
                                                                   targetStampCost: 1)) {
            LXMFServiceNode()
        } withDependencies: {
            wiring.apply(&$0)
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        let host = NodeHost(identity: identity, store: store, port: port, world: self)
        nodeHosts.append(host)
        return host
    }

    /// The owner of `port` is up and dials: its connection reports `.connected` (buffered until the
    /// store opens it).
    fileprivate func connect(_ port: WorldPort) {
        port.online = true
        for socket in port.wiring.sockets.values { socket.input.yield(.connected) }
    }

    // MARK: Running

    /// Where a frame written to `socket` by `sender` arrives.
    private func destinations(of socket: WorldSocket, from sender: WorldPort) -> [WorldSocket] {
        switch socket.role {
        case .uplink:
            return ports.filter { $0.isHub && $0.reachable }
                .compactMap { $0.wiring.sockets["\(sender.name):\(WorldSocket.port)"] }
                .filter { !$0.down.value }
        case let .downlink(client):
            return ports.filter { $0.name == client && !$0.isHub && $0.reachable }
                .compactMap(\.uplink)
                .filter { !$0.down.value }
        }
    }

    /// Carry everything written since the last pass. Returns whether anything moved.
    private func carry() async -> Bool {
        var moved = false
        noteNewConnections()
        for sender in ports {
            for socket in sender.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
                let frames = socket.out.value
                while sender.carried[socket.key, default: 0] < frames.count {
                    let frame = frames[sender.carried[socket.key, default: 0]]
                    sender.carried[socket.key, default: 0] += 1
                    moved = true
                    guard sender.reachable, !socket.down.value else { continue }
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
                    }
                    await Task.megaYield()
                }
            }
        }
        return moved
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
        for frame in phone.port.uplink?.out.value ?? [] {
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
    /// the socket is live and writes into it, and the frame is lost. A socket the phone closes
    /// while out of range is push-waiting: once the socket is gone the hub cannot tell a dormant
    /// client from an unreachable one.
    private func recordPush(_ frame: Data, writtenTo socket: WorldSocket) {
        guard case let .downlink(client) = socket.role,
              let phone = phones.first(where: { $0.name == client }),
              phone.port.uplink?.down.value == true
        else { return }
        var deframer = HDLCDeframer()
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw),
                  packet.packetType == .data || packet.packetType == .linkRequest,
                  packet.destinationHash == phone.address
            else { continue }
            pushes[client, default: []].append(raw)
        }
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

    /// Let every store take what it was sent; a `.off` TestStore keeps received actions until skipped.
    private func drain() async {
        for phone in phones { await phone.running?.skipReceivedActions(strict: false) }
        for host in nodeHosts { await host.store.skipReceivedActions(strict: false) }
        for hub in hubs { await hub.store.skipReceivedActions(strict: false) }
    }

    /// Run the network until nothing has moved for a while. Virtual time does not pass.
    func settle() async {
        var idle = 0
        while idle < 4 {
            await Task.megaYield()
            let moved = await carry()
            await drain()
            if moved {
                idle = 0
            } else {
                idle += 1
                try? await Task.sleep(for: .microseconds(300))
            }
        }
    }

    /// Run the network, without virtual time passing, until `done` holds. False when it never did
    /// within `timeout` of real time.
    @discardableResult
    func run(until done: () async throws -> Bool, timeout: Duration = .seconds(20)) async rethrows -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            await settle()
            if try await done() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Let virtual time pass, `step` seconds at a time, running the network after each step. Use a
    /// large step where nothing has to arrive promptly: each step costs real time.
    func advance(seconds: Int, step: Int = 1) async {
        var left = seconds
        while left > 0 {
            let now = min(step, left)
            await clock.advance(by: .seconds(now))
            await settle()
            left -= now
        }
    }

    /// Let up to `seconds` of virtual time pass, a second at a time, stopping as soon as `done`
    /// holds. At each second the stores get a moment of real time for work they do off the main
    /// actor and for database writes.
    @discardableResult
    func advance(upTo seconds: Int, until done: () async throws -> Bool) async rethrows -> Bool {
        if try await run(until: done, timeout: .milliseconds(50)) { return true }
        for _ in 0..<seconds {
            await clock.advance(by: .seconds(1))
            if try await run(until: done, timeout: .milliseconds(50)) { return true }
        }
        return false
    }

    /// Stop every store's endpoint (phones, propagation node, hub) and remove what the phones left on
    /// disk (`Phone.cleanUp`). The app's ten-hour re-announce ticker has no teardown action and stays
    /// suspended on this world's clock.
    func shutDown() async {
        for phone in phones where phone.port.online {
            await phone.running?.send(.node(.client(.endpoint(.stop))))
        }
        for host in nodeHosts where host.port.online { await host.store.send(.client(.endpoint(.stop))) }
        for hub in hubs where hub.port.online { await hub.store.send(.stop) }
        await settle()
        for port in ports { port.online = false }
        for phone in phones { phone.cleanUp() }
    }
}

// MARK: - The hub and the propagation node

/// A transport node: it relays for the clients connected to it and holds no destination of its own.
@MainActor
final class Hub {
    let identity: Identity
    let store: TestStoreOf<TransportEndpoint>
    let port: WorldPort
    private unowned let world: AppWorld

    fileprivate init(identity: Identity, store: TestStoreOf<TransportEndpoint>, port: WorldPort, world: AppWorld) {
        self.identity = identity
        self.store = store
        self.port = port
        self.world = world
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
    /// phone meanwhile is pushed. The app redials 5 s after a failed dial.
    func refuse(_ phone: Phone, forSeconds seconds: Int) {
        phone.port.uplink?.refusedUntil.setValue(world.clock.now.advanced(by: .seconds(seconds)))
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

    /// Starts with node mode on: registers and announces the propagation destination. Start the hub
    /// first.
    func start() async {
        precondition(world.hubIsOnline, "start the hub first")
        await store.send(.client(.endpoint(.start)))
        world.connect(port)
        await world.settle()
        await store.send(.setNodeMode(true))
        await world.settle()
    }
}

// MARK: - A phone

/// One person's phone with the app installed. What survives the app's process (the database, the
/// settings, the Keychain, the push storage, the attachment and avatar folders, the logs a test
/// reads) is made once here; `makeStore()` builds the process, and is what a relaunch calls again.
@MainActor
final class Phone {
    let name: String
    let identity: Identity
    let database: any DatabaseWriter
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

    fileprivate init(name: String, port: WorldPort, wiring: Wiring, propagationHex: String?, ratchets: Bool,
                     world: AppWorld) {
        self.name = name
        self.identity = Identity()
        self.database = try! AppDatabase.makeInMemory()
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
        self.current = makeStore()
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
        let store = TestStore(initialState: Phone.initialState(identity: identity, pushStorage: pushStorage)) {
            AppFeature()
        } withDependencies: {
            wiring.apply(&$0)
            $0.defaultAppStorage = appStorage
            $0.defaultFileStorage = fileStorage
            $0.defaultInMemoryStorage = processMemory
            $0.defaultDatabase = database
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
            $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                         close: { _ in }, stop: { })
        }
        store.exhaustivity = .off
        return store
    }

    /// What the app builds at launch, plus what the person set up before: the hub as their one node.
    /// Called inside the store's dependency scope (the `initialState` autoclosure).
    private static func initialState(identity: Identity, pushStorage: PushStorage) -> AppFeature.State {
        var state = AppFeature.State(identity: identity, pushStorage: pushStorage,
                                     bundleID: "co.example.app", pushEnvironment: .sandbox)
        // The Mac app would also run an AutoInterface; the phone in these scenarios has none.
        state.autoInterfaceAvailable = false
        if state.nodes.isEmpty {
            state.$nodes.withLock { $0 = [Phone.hubEntry] }
        }
        return state
    }

    /// iOS's background time: `begin` grants `backgroundTimeGranted` seconds of world time and calls
    /// `onExpire` when they have passed.
    private func backgroundTaskClient() -> BackgroundTaskClient {
        let granted = backgroundTimeGranted
        let begun = backgroundTasksBegun
        let ended = backgroundTasksEnded
        let clock = world.clock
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
        #expect(world.hubIsOnline, "\(name) launched before the hub was online")
        world.connect(port)
        await store.send(.onLaunch)
    }

    /// The own ratchet ring of the delivery destination as the Keychain holds it, `[]` when none
    /// (or unreadable). Read through `OwnRatchetRing.reader`, the extension's read.
    var savedRatchetRing: [Data] {
        let read = OwnRatchetRing.reader(accessGroup: SharedIdentityLocation.accessGroup, ops: keychain.ops)
        return read(address) ?? []
    }

    /// The app's process ends (iOS kills it). Its endpoint stops, as the process's sockets close with
    /// it; nothing else is told. The database, settings, Keychain, push storage and folders survive.
    /// Proves the old process is gone: the old store must be deallocated, or its effects would keep
    /// writing to the database the relaunched store shares.
    func quit() async {
        weak var released: TestStoreOf<AppFeature>?
        do {
            guard let old = current else {
                Issue.record("\(name)'s app is not running")
                return
            }
            await old.send(.node(.client(.endpoint(.stop))))
            await world.settle()
            released = old
        }
        // The process is gone, so iOS's background-time expiry for it never fires.
        for task in backgroundExpiries.withValue({ tasks in defer { tasks = [] }; return tasks }) { task.cancel() }
        port.online = false
        current = nil
        await Task.megaYield()
        // Each TestStore restores the executor flag it found when it is released (B.8).
        uncheckedUseMainSerialExecutor = true
        #expect(released == nil, "\(name)'s old app process is still alive after quit()")
    }

    /// A new process over everything the phone keeps, not yet launched: a fresh `AppFeature` store
    /// with fresh process memory (`\.defaultInMemoryStorage`). `relaunch()` is this plus `launch()`.
    func startNewProcess() {
        precondition(current == nil, "quit \(name)'s app first")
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

    /// Dials of this phone the hub refused (`Hub.refuse`).
    var refusedDials: Int { port.uplink?.refusedDials.value ?? 0 }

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
            let listed = await world.advance(upTo: 60) {
                AnnounceList(from: self.store.state, order: AnnounceList.Order()).rows.contains { $0.hex == hex }
            }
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
    /// not.
    @discardableResult
    func send(_ text: String, to other: Phone, sendEnabled: Bool = true) async throws -> String {
        let hex = other.address.hexString
        #expect(store.state.openPeerHex == hex, "\(name) is not in the chat with \(other.name)")
        if sendEnabled {
            #expect(store.state.reachablePeers.contains(hex), "\(name)'s Send button is disabled for \(other.name)")
        }
        let earlier = Set(try await rows(with: other).map(\.id))
        await store.send(.binding(.set(\.draft, text)))
        await store.send(.sendTapped)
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
}
