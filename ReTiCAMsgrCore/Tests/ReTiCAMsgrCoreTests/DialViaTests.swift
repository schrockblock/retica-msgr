import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
@testable import ReTiCAMsgrCore

// The dial history says where a connection came up (`via=`), not only the default route at dial
// time (`net=`): field report 2026-12-03 showed `net=wifi` on connections that came up over
// cellular.

private let slot = DefaultNode.entry.interfaceID
private let dialedAt = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
private func stateWithADial() -> AppFeature.State {
    var state = AppFeature.State(identity: Identity())
    state.node.client.endpoint.tcpClients.append(
        TCPEndpoint.State(host: DefaultNode.host, port: UInt16(DefaultNode.port), reconnectOnDrop: true,
                          interfaceID: slot))
    state.recordDialsIssued([slot], reason: .launch) {
        DialStamp(now: dialedAt, network: .wifi)
    }
    return state
}

@MainActor
private func send(_ event: TCPEvent?, to state: inout AppFeature.State, at now: Date = dialedAt) {
    let action: TCPClientInterface.Action = event.map { .connectionEvent($0) } ?? .connect
    withDependencies { $0.date = .constant(now) } operation: {
        AppFeature().reduceDialHistory(&state, .node(.client(.endpoint(.tcpClients(.element(id: slot, action: .interface(action)))))))
    }
}

private let cellularFallback = TCPPath(interface: "cellular", viaFallback: true)

@MainActor
@Suite struct DialViaTests {
    @Test func aPathAfterConnectedIsRecordedOnThatDial() {
        var state = stateWithADial()
        send(nil, to: &state)
        send(.connected, to: &state, at: dialedAt.addingTimeInterval(8))
        send(.path(cellularFallback), to: &state)
        #expect(state.dialHistory.count == 1)
        #expect(state.dialHistory.last?.via == DialRecord.Via(interface: "cellular", viaFallback: true))
        #expect(state.dialHistory.last?.outcome == .online(after: 8))
    }

    @Test func aPathLandsOnTheDialThatCameUpNotALaterOne() {
        var state = stateWithADial()
        send(nil, to: &state)
        send(.connected, to: &state)
        // The next dial of the slot is issued before the old connection's path arrives.
        state.recordDialsIssued([slot], reason: .foreground) { DialStamp(now: dialedAt, network: .wifi) }
        send(.path(cellularFallback), to: &state)
        #expect(state.dialHistory.map(\.serial) == [1, 2])
        #expect(state.dialHistory.first?.via == DialRecord.Via(interface: "cellular", viaFallback: true))
        #expect(state.dialHistory.last?.via == nil)
    }

    @Test func aPathWithNoDialThatJustCameUpChangesNothing() {
        var state = stateWithADial()
        send(nil, to: &state)
        let before = state.dialHistory
        send(.path(cellularFallback), to: &state)          // still connecting
        #expect(state.dialHistory == before)
        send(.connected, to: &state)
        send(.disconnected(reason: nil), to: &state)
        let afterDrop = state.dialHistory
        send(.path(cellularFallback), to: &state)          // the connection is gone
        #expect(state.dialHistory == afterDrop)
        #expect(state.dialHistory.last?.via == nil)
    }

    @Test func aStoredRecordWithoutViaStillDecodes() throws {
        let json = """
        {"serial":3,"at":1700000000,"node":"hub:4242","reason":"launch","network":"wifi","outcome":{"superseded":{}}}
        """
        let record = try JSONDecoder().decode(DialRecord.self, from: Data(json.utf8))
        #expect(record.serial == 3)
        #expect(record.via == nil)
    }

    @Test func aRecordWithViaSurvivesAnEncodeDecodeRoundTrip() throws {
        var record = DialRecord(serial: 1, at: dialedAt, node: "hub:4242", reason: .launch,
                                network: .wifi, outcome: .online(after: 1))
        record.via = DialRecord.Via(interface: "cellular", viaFallback: true)
        let back = try JSONDecoder().decode(DialRecord.self, from: JSONEncoder().encode(record))
        #expect(back == record)
    }

    @Test func theDialsLineSaysWhereTheConnectionCameUp() {
        var state = stateWithADial()
        send(nil, to: &state)
        send(.connected, to: &state, at: dialedAt.addingTimeInterval(8.3))
        send(.path(cellularFallback), to: &state)
        let fallback = DiagnosticsSnapshot(from: state, at: dialedAt.addingTimeInterval(20)).text
        #expect(fallback.contains("reason=launch outcome=online(8.3s) net=wifi via=cellular (fallback)"), "\(fallback)")

        send(.disconnected(reason: nil), to: &state)
        state.recordDialsIssued([slot], reason: .foreground) { DialStamp(now: dialedAt, network: .wifi) }
        send(nil, to: &state)
        send(.connected, to: &state, at: dialedAt.addingTimeInterval(0.2))
        send(.path(TCPPath(interface: "wifi", viaFallback: false)), to: &state)
        let direct = DiagnosticsSnapshot(from: state, at: dialedAt.addingTimeInterval(20)).text
        #expect(direct.contains("reason=foreground outcome=online(0.2s) net=wifi via=wifi\n")
                || direct.hasSuffix("reason=foreground outcome=online(0.2s) net=wifi via=wifi"), "\(direct)")
    }

    @Test func aDialWithoutViaRendersNoViaField() {
        var state = stateWithADial()
        send(nil, to: &state)
        send(.connected, to: &state, at: dialedAt.addingTimeInterval(1))
        let text = DiagnosticsSnapshot(from: state, at: dialedAt.addingTimeInterval(20)).text
        #expect(text.contains("outcome=online(1.0s) net=wifi"), "\(text)")
        #expect(!text.contains(" via="), "\(text)")
    }
}
