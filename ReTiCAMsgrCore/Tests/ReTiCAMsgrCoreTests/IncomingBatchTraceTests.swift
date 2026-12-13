import ComposableArchitecture
import Foundation
import GRDB
import SQLiteData
import Testing
@testable import ReTiCAMsgrCore
import ReTiCA
import ReTiCANode
import ReTiCAInterfaces
import ReTiCAPush
import ReTiCATransport

// The send trace's line for an incoming propagation batch.
//
// The behaviour, in one sentence: when this device, as a propagation node, has dealt with a batch
// of messages somebody sent it, the trace says in one line how many there were and what became of
// them, and never what they were.
//
// Why: 2026-12-13 a peer's sync of some 19,000 entries was validated for half an hour and 348 were
// stored. A refused entry is kept nowhere, so nothing could say afterwards why the rest went.
//
// What runs: the app's reducer with the trace beside it, as the live store composes them
// (`AppRuntime`), the library's node inside it at the app's own configuration (stamp cost 16,
// flexibility 0), and real stamp validation. Faked: the file (the lines are collected instead of
// appended), the database (in memory), the clock (constant), the interfaces.
//
// SCENARIO MATRIX (what the person reading the trace finds)
//
//                                    | a peer's sync (Resource)        | a client's packet
//   ---------------------------------+---------------------------------+--------------------------------
//   taken in hand, entries refused   | aPeersRefusedSyncLeavesOneLine- | aClientsRefusedPacketLeavesOne-
//                                    | SayingWhy (THE REGRESSION)      | LineSayingWhy
//   taken in hand, entries stored    | none here: see below            | none here: see below
//   refused at the door (node mode   | aSyncThisDeviceDoesNotTakeIn-   | none: the same guard in the
//   off)                             | LeavesNoLine                    | library, pinned there for both
//
//   "stored": an entry is stored only with a stamp worth 16, some 65,000 workblocks to mine (about
//   18 minutes in Release). The library's scenarios store entries at cost 4 and assert the report
//   (`IncomingValidationOffMainTests`); here the `stored` field is pinned by the format test.
//
// THE LINE'S FAMILY (the dimension: what a field can say)
//   from=        a peer's hash prefix | none          theLineIsPinned | aLineWithNoPeerAndNoStampSaysNone
//   highest=     a value | none                       the same two
//   rejected=    false | true                         the same two
//   accept=      16 | 13 (flexibility 3) | 0          theLineIsPinned | theAcceptedCostIsWrittenShort
//   times        tenths of a millisecond              theLineIsPinned
//   other reports from the node (peers changed, messages stored) are not lines:
//                                                     onlyABatchReportIsALine
//
// COST GUARD: a batch costs the trace exactly one line (each scenario compares every line the trace
// wrote), and the line holds counts only (the exact text is compared, so nothing else fits in).
//
// NOT MODELLED
//   * The hop off the main thread: in a test the node validates in place (the library's test
//     default), so the report follows within the arrival's send. Where the work runs is the
//     library's scenario (`aPeersSyncIsValidatedAwayFromTheReducer`).
//   * Time: the clock is constant, so both durations are 0.0 in the scenarios; their format is
//     pinned by `theLineIsPinned`.
//   * The file: `SendTraceSink`'s timestamp prefix and rotation are not exercised here.
//   * The peer and the link: the table entry, the identified link and the validated offer are put
//     in the state directly, not negotiated over a wire.
//   * Nothing here says why the owner's node refused its 19,000 entries. The line is the instrument.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let peerIdentity = Identity()
private let peerHash = Destination.hash(identityHash: peerIdentity.hash, appName: LXMessage.appName,
                                        aspects: ["propagation"])
private let syncLink = Data(repeating: 0xC1, count: 16)
private let clientLink = Data(repeating: 0xC2, count: 16)

/// An entry too short to carry a stamp.
private let shortEntry = Data(repeating: 0xAA, count: 16) + Data("short".utf8)

/// An entry long enough to carry a stamp, whose last 32 bytes were never mined: for the store, and
/// worth whatever those bytes happen to be worth.
private func unstamped(_ n: UInt8) -> Data {
    Data(repeating: 0xB0 + n, count: 16) + Data(repeating: n, count: 120) + Data(repeating: 0x5A, count: 32)
}

/// What the library's own validation says that entry's last 32 bytes are worth at cost 16.
private func worth(_ entry: Data) -> Double {
    guard case let .underCost(value) = LXStamper.assessPnStamp(transientData: entry, targetCost: 16) else {
        preconditionFailure("the fixture must be an entry long enough for a stamp and worth less than 16")
    }
    return value
}

private func container(_ entries: [Data]) -> Data {
    LXMFPropagation.container(timestamp: 1_700_000_000, entries: entries)
}

/// The app as launched, serving its propagation destination, with a client's link and a peer in
/// the table whose sync link is identified and has a validated offer.
private func servingState(nodeMode: Bool = true) -> AppFeature.State {
    var state = AppFeature.State(identity: Identity())
    state.autoInterfaceAvailable = false
    let served = Destination.hash(identityHash: state.node.client.identity.hash, appName: LXMessage.appName,
                                  aspects: ["propagation"])
    state.node.nodeModeEnabled = nodeMode
    state.node.client.propagationDestinationHash = served
    state.node.client.linkDestinations[clientLink] = served
    state.node.client.linkDestinations[syncLink] = served
    state.node.clientIdentities[syncLink] = peerIdentity
    state.node.validatedOfferLinks.insert(syncLink)
    _ = state.node.peering.peer(peerHash,
                                announce: PNAnnounce(timebase: 1, nodeState: true, perTransferLimit: 256,
                                                     perSyncLimit: 10240, targetStampCost: 16,
                                                     stampCostFlexibility: 0, peeringCost: 18),
                                now: t0)
    return state
}

/// The app's reducer with the trace after it, as the live store has them; the trace's lines go to
/// `lines`.
@MainActor
private func makeStore(_ state: AppFeature.State,
                       lines: LockIsolated<[String]>) throws -> TestStore<AppFeature.State, AppFeature.Action> {
    let db = try AppDatabase.makeInMemory()
    let store = TestStore(initialState: state) {
        CombineReducers {
            AppFeature()
            SendTrace(write: { line in lines.withValue { $0.append(line) } })
        }
    } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.attachmentStore = AttachmentStore.testValue
        $0.date = .constant(t0)
        $0.transportDate = .constant(t0)
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in },
                                     close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(
            start: { _ in AsyncStream { _ in } },
            readIdentity: { _ in }, openChannel: { _ in }, send: { _, _ in },
            closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
    }
    store.exhaustivity = .off
    return store
}

@MainActor
@Suite("Incoming batch trace")
struct IncomingBatchTraceTests {

    // MARK: Scenarios: the app's reducers, the library's node, real validation

    /// THE REGRESSION. A peer syncs three entries: one too short to carry a stamp and two whose
    /// stamps are worth less than the 16 this node accepts. None is stored. Before, the trace had
    /// nothing about the batch; now it has one line with the peer, the counts, the reason for each
    /// refusal and what the refused stamps were worth.
    @Test func aPeersRefusedSyncLeavesOneLineSayingWhy() async throws {
        let entries = [shortEntry, unstamped(1), unstamped(2)]
        let values = [worth(entries[1]), worth(entries[2])]
        let lines = LockIsolated<[String]>([])
        let store = try makeStore(servingState(), lines: lines)

        await store.send(.node(.client(.endpoint(.delegate(.resourceReceived(linkID: syncLink,
                                                                           data: container(entries)))))))
        await store.skipReceivedActions(strict: false)

        #expect(store.state.node.pn.store.count == 0)
        let high = values.filter { $0 >= 13 }.count, middle = values.filter { $0 >= 8 && $0 < 13 }.count
        #expect(lines.value == [
            "incomingBatch path=resource from=\(peerHash.hexString.prefix(12)) bytes=\(container(entries).count) "
                + "entries=3 held=0 own=0 validated=2 stored=0 evicted=0 refused=3 short=1 underCost=2 "
                + "v13plus=\(high) v8to13=\(middle) vUnder8=\(2 - high - middle) "
                + "highest=\(String(format: "%.3f", values.max()!)) "
                + "repeated=0 unjudged=0 discarded=0 rejected=false accept=16 waitMs=0.0 validateMs=0.0 queued=0",
        ])
    }

    /// A client's packet with an entry too short to carry a stamp is refused whole, and that is one
    /// line too: no peer, the packet path, `rejected=true`, and no stamp value because none was
    /// looked at.
    @Test func aClientsRefusedPacketLeavesOneLineSayingWhy() async throws {
        let lines = LockIsolated<[String]>([])
        let store = try makeStore(servingState(), lines: lines)
        let packet = container([shortEntry])

        await store.send(.node(.client(.endpoint(.delegate(.linkDataReceived(
            linkID: clientLink, data: packet, packetHash: Data(repeating: 0xF7, count: 32)))))))
        await store.skipReceivedActions(strict: false)

        #expect(store.state.node.pn.store.count == 0)
        #expect(lines.value == [
            "incomingBatch path=packet from=none bytes=\(packet.count) "
                + "entries=1 held=0 own=0 validated=0 stored=0 evicted=0 refused=1 short=1 underCost=0 "
                + "v13plus=0 v8to13=0 vUnder8=0 highest=none "
                + "repeated=0 unjudged=0 discarded=0 rejected=true accept=16 waitMs=0.0 validateMs=0.0 queued=0",
        ])
    }

    /// The other side: with node mode off the same sync is not taken in hand, so nothing became of
    /// it and the trace has no line.
    @Test func aSyncThisDeviceDoesNotTakeInLeavesNoLine() async throws {
        let lines = LockIsolated<[String]>([])
        let store = try makeStore(servingState(nodeMode: false), lines: lines)

        await store.send(.node(.client(.endpoint(.delegate(.resourceReceived(
            linkID: syncLink, data: container([shortEntry, unstamped(1)])))))))
        await store.skipReceivedActions(strict: false)

        #expect(lines.value == [])
    }

    // MARK: The format

    /// The line, field for field: this text is what a script that reads the trace depends on.
    /// The numbers are the shape of the batch that prompted it.
    @Test func theLineIsPinned() {
        let report = LXMFServiceNode.IntakeReport(
            path: .resource, source: Data([0x3F, 0x2A, 0x9C, 0x0D, 0x1E, 0x4B, 0x77, 0x01]) + Data(repeating: 0xEE, count: 8),
            bytes: 4_812_345, entries: 19_400, held: 40, own: 2, validated: 19_348, stored: 348, evicted: 5,
            tooShort: 3, underCost: .init(atLeast13: 18_200, from8To13: 700, below8: 100, highest: 15.99609375),
            repeated: 4, unjudged: 1, discarded: 2, rejected: false, acceptedCost: 16,
            waited: 0.00044, validating: 323.0, stillInHand: 2)
        #expect(IncomingBatchTrace.line(report)
                == "incomingBatch path=resource from=3f2a9c0d1e4b bytes=4812345 entries=19400 held=40 own=2 "
                + "validated=19348 stored=348 evicted=5 refused=19003 short=3 underCost=19000 "
                + "v13plus=18200 v8to13=700 vUnder8=100 highest=15.996 "
                + "repeated=4 unjudged=1 discarded=2 rejected=false accept=16 waitMs=0.4 validateMs=323000.0 queued=2")
    }

    /// No peer and no refused stamp are written as `none`, not left out: every line has every field.
    @Test func aLineWithNoPeerAndNoStampSaysNone() {
        let report = LXMFServiceNode.IntakeReport(path: .packet, bytes: 302, entries: 1, validated: 1, stored: 1,
                                                  rejected: true, acceptedCost: 16, validating: 0.0205)
        #expect(IncomingBatchTrace.line(report)
                == "incomingBatch path=packet from=none bytes=302 entries=1 held=0 own=0 "
                + "validated=1 stored=1 evicted=0 refused=0 short=0 underCost=0 "
                + "v13plus=0 v8to13=0 vUnder8=0 highest=none "
                + "repeated=0 unjudged=0 discarded=0 rejected=true accept=16 waitMs=0.0 validateMs=20.5 queued=0")
    }

    /// The accepted cost is written as short as it is exact: 13 for a node at flexibility 3, 0 for
    /// one that validates nothing, and a fraction when the settings give one.
    @Test(arguments: [(13.0, "accept=13"), (0.0, "accept=0"), (12.5, "accept=12.5")])
    func theAcceptedCostIsWrittenShort(_ cost: Double, _ field: String) {
        let line = IncomingBatchTrace.line(.init(path: .resource, acceptedCost: cost))
        #expect(line.components(separatedBy: " ").contains(field))
    }

    /// The trace takes the batch report from the node and nothing else the node tells its host:
    /// the peer table changes with every sync, and stored messages are not the trace's to list.
    @Test func onlyABatchReportIsALine() {
        let state = AppFeature.State(identity: Identity())
        let report = LXMFServiceNode.IntakeReport(path: .resource, entries: 2, held: 2)
        #expect(SendTrace.appLine(for: .node(.delegate(.incomingBatchHandled(report))), state)
                == IncomingBatchTrace.line(report))
        #expect(SendTrace.appLine(for: .node(.delegate(.peersChanged([]))), state) == nil)
        #expect(SendTrace.appLine(for: .node(.delegate(.messagesStored(entries: []))), state) == nil)
        #expect(SendTrace.appLine(for: .node(.delegate(.messagesPurged(transientIds: []))), state) == nil)
    }
}
