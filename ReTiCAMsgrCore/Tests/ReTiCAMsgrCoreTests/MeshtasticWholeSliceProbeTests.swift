import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

/// Contract 4 through production wiring: TCP comes up first (registration announce on TCP), then
/// the radio comes up — its announce must go out on the radio ONLY.
@MainActor @Test func meshSliceARadioComingUpAnnouncesOnTheRadioOnly() async {
    let radio = MeshRadioHarness()
    let tcp = MeshTCPHarness()
    let node = NodeEntry(id: UUID(), name: "hub", host: "hub.example", port: 4242)
    let store = meshRadioStore(radio: meshSlotRadioA, harness: radio, tcp: tcp) { state in
        state.$nodes.withLock { $0 = [node] }
    }
    await store.send(.connectTapped)
    tcp.stream.continuation.yield(.connected)
    await store.receive({ isInterfaceConnected($0, node.interfaceID) }, timeout: .seconds(2))
    await store.receive { if case .node(.client(.registerDelivery)) = $0 { return true }; return false }
    #expect(await meshWaitUntil { !tcp.sends.value.isEmpty }, "precondition: the registration announce went out on TCP")
    try? await Task.sleep(for: .milliseconds(100))
    let tcpWritesBeforeRadio = tcp.sends.value.count
    await meshBringRadioOnline(store, radio, id: meshSlotIDA)
    await store.receive { $0 == .node(.client(.announceDeliveryOnInterface(meshSlotIDA))) }
    await passAnnounceDeferral(store)
    #expect(await meshWaitUntil { !radio.reassembled(session: 0).isEmpty })
    let announce = radio.reassembled(session: 0).compactMap { Packet(raw: $0) }.first { $0.packetType == .announce }
    #expect(announce?.destinationHash == store.state.node.client.deliveryDestinationHash)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(tcp.sends.value.count == tcpWritesBeforeRadio, "the radio coming up re-announced on TCP")
}

/// Review Focus 5 end to end: radio A online, the radio changed, Connect tapped while A's stop is
/// in flight. Ends on radio B — registered, announced on B — with no driver overlap, A
/// deregistered, and the counters cumulative.
@MainActor @Test func meshSliceARadioChangeDuringConnectEndsOnTheNewRadioWithNoDriverOverlap() async {
    let radio = MeshRadioHarness()
    let store = meshRadioStore(radio: meshSlotRadioA, harness: radio)
    await store.send(.connectTapped)
    await meshBringRadioOnline(store, radio, id: meshSlotIDA)
    for frame in LandandairCodec().split(Data(repeating: 0x42, count: 300), index: 7) {
        radio.yieldToLatest(.fragment(from: meshSlotPeerNode, frame))
    }
    await store.receive({ if case .node(.client(.endpoint(.meshtastic(.interface(.delegate(.packetReceived)))))) = $0 { return true }; return false },
                        timeout: .seconds(2))
    radio.holdStops()
    await store.send(.binding(.set(\.meshtasticRadioID, meshSlotRadioB.uuidString)))
    await store.send(.connectTapped)
    radio.releaseStops()
    #expect(await meshWaitUntil(timeout: .seconds(3)) { radio.calls.value.last == .start(meshSlotRadioB) },
            "calls: \(radio.calls.value)")
    #expect(meshNoOverlappingStarts(radio.calls.value), "calls: \(radio.calls.value)")
    let sessionB = radio.sessions.value.count - 1
    radio.yieldToLatest(.connected(myNodeNum: meshSlotOwnNode, modemPreset: 6))
    await store.receive({ isInterfaceConnected($0, meshSlotIDB) }, timeout: .seconds(2))
    await store.receive { $0 == .node(.client(.announceDeliveryOnInterface(meshSlotIDB))) }
    await passAnnounceDeferral(store)
    #expect(await meshWaitUntil { !radio.reassembled(session: sessionB).isEmpty }, "no announce on radio B")
    await store.skipReceivedActions(strict: false)
    #expect(store.state.node.client.endpoint.interfaces[meshSlotIDA] == nil)
    #expect(store.state.node.client.endpoint.interfaces[meshSlotIDB] != nil)
    #expect(store.state.meshtasticStatus.online)
    #expect(store.state.meshtasticStatus.counters.completed == 1)
}

/// Our delivery announces in what was written to the TCP hub: full (context NONE) and quiet
/// (PATH_RESPONSE).
private func meshTCPAnnounces(_ tcp: MeshTCPHarness, _ store: TestStoreOf<AppFeature>) -> (full: Int, quiet: Int) {
    guard let ours = store.state.node.client.deliveryDestinationHash else { return (0, 0) }
    var full = 0, quiet = 0
    for frame in tcp.sends.value {
        var deframer = HDLCDeframer()
        for raw in deframer.ingest(frame) {
            guard let packet = Packet(raw: raw), packet.packetType == .announce,
                  packet.destinationHash == ours else { continue }
            if packet.context == .pathResponse { quiet += 1 } else { full += 1 }
        }
    }
    return (full, quiet)
}

/// Ruling R9 on the radio-down re-announce. TCP and the radio come up while the phone is not yet
/// registered for push, so quiet announces are allowed on the push node. Then it registers with a
/// hub whose response does not say it binds on quiet announces, and the radio goes down: the
/// re-announce over TCP, minutes inside the governor's interval, must be FULL (that hub binds only
/// on full ones). It is: the radio-down re-announce is always full.
@MainActor @Test func meshSliceARadioGoingDownAfterAPushRegistrationReannouncesFullOverTCP() async {
    let radio = MeshRadioHarness()
    let tcp = MeshTCPHarness()
    let hubHex = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
    let node = NodeEntry(id: UUID(), name: "hub", host: "hub.example", port: 4242, pushHubHex: hubHex)
    let store = meshRadioStore(radio: meshSlotRadioA, harness: radio, tcp: tcp) { state in
        state.$nodes.withLock { $0 = [node] }
    }
    await store.send(.connectTapped)
    tcp.stream.continuation.yield(.connected)
    await store.receive({ isInterfaceConnected($0, node.interfaceID) }, timeout: .seconds(2))
    await store.receive { if case .node(.client(.registerDelivery)) = $0 { return true }; return false }
    #expect(await meshWaitUntil { meshTCPAnnounces(tcp, store).full == 1 }, "precondition: the registration announce went out on TCP")
    await meshBringRadioOnline(store, radio, id: meshSlotIDA)
    await store.receive { $0 == .node(.client(.announceDeliveryOnInterface(meshSlotIDA))) }
    await passAnnounceDeferral(store)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.node.client.quietAnnouncesAllowed.contains(node.interfaceID),
            "precondition: not registered yet, so quiet announces are allowed on the push node")

    // Registered; the hub's response does not carry `binds_path_responses`.
    await store.send(.push(.deviceTokenReceived(Data(repeating: 0xA5, count: 32))))
    #expect(store.state.push.status == .registering)
    let response = MsgPack.encode(.map([
        .init("ok", .bool(true)),
        .init("destination_hash", .bin(store.state.push.destinationHash)),
        .init("expires_at", .uint(1_700_000_000 + 30 * 24 * 3600)),
    ]))
    await store.send(.push(.registrationResponse(.success(response))))
    #expect(store.state.push.lastRegistration != nil)
    await store.skipReceivedActions(strict: false)
    let before = meshTCPAnnounces(tcp, store)

    radio.yieldToLatest(.disconnected(reason: "link lost"))
    await store.receive({ $0 == .node(.client(.announceDeliveryFullOnInterface(node.interfaceID))) }, timeout: .seconds(2))
    await passAnnounceDeferral(store)
    #expect(await meshWaitUntil { meshTCPAnnounces(tcp, store).full == before.full + 1 },
            "announces on TCP before \(before), after \(meshTCPAnnounces(tcp, store))")
    #expect(meshTCPAnnounces(tcp, store).quiet == before.quiet, "the radio-down re-announce went quiet to a hub that binds only on full ones")
}

/// TCP, then the radio, come up on a phone NOT registered for push: quiet announces are allowed
/// on the node, and the TCP hub had a full announce moments ago. Returns once the radio is up.
@MainActor
private func meshUnregisteredPhoneWithRadioUp(_ radio: MeshRadioHarness, _ tcp: MeshTCPHarness,
                                              _ node: NodeEntry) async -> TestStoreOf<AppFeature> {
    let store = meshRadioStore(radio: meshSlotRadioA, harness: radio, tcp: tcp) { state in
        state.$nodes.withLock { $0 = [node] }
    }
    await store.send(.connectTapped)
    tcp.stream.continuation.yield(.connected)
    await store.receive({ isInterfaceConnected($0, node.interfaceID) }, timeout: .seconds(2))
    await store.receive { if case .node(.client(.registerDelivery)) = $0 { return true }; return false }
    #expect(await meshWaitUntil { meshTCPAnnounces(tcp, store).full == 1 }, "precondition: the registration announce went out on TCP")
    await meshBringRadioOnline(store, radio, id: meshSlotIDA)
    await store.receive { $0 == .node(.client(.announceDeliveryOnInterface(meshSlotIDA))) }
    await passAnnounceDeferral(store)
    await store.skipReceivedActions(strict: false)
    #expect(store.state.push.lastRegistration == nil, "precondition: not registered")
    #expect(store.state.node.client.quietAnnouncesAllowed.contains(node.interfaceID),
            "precondition: quiet announces are allowed on the node")
    return store
}

/// Final review I1. A radio-up announce floods on the mesh and may reach peers beyond the TCP hub
/// through a gateway; when the radio goes down, the TCP re-announce must flood to move them off
/// it. On an unregistered phone, inside the governor's 30 minutes and with nothing changed, the
/// governor would send it quiet, which stops at the hub. It goes out FULL.
@MainActor @Test func meshSliceARadioGoingDownOnAnUnregisteredPhoneReannouncesFullOverTCPInsideTheInterval() async {
    let radio = MeshRadioHarness()
    let tcp = MeshTCPHarness()
    let node = NodeEntry(id: UUID(), name: "hub", host: "hub.example", port: 4242,
                         pushHubHex: "a1b2c3d4e5f60718293a4b5c6d7e8f90")
    let store = await meshUnregisteredPhoneWithRadioUp(radio, tcp, node)
    let before = meshTCPAnnounces(tcp, store)

    radio.yieldToLatest(.disconnected(reason: "link lost"))
    await store.receive({ $0 == .node(.client(.announceDeliveryFullOnInterface(node.interfaceID))) }, timeout: .seconds(2))
    await passAnnounceDeferral(store)
    #expect(await meshWaitUntil { meshTCPAnnounces(tcp, store).full == before.full + 1 },
            "announces on TCP before \(before), after \(meshTCPAnnounces(tcp, store))")
    try? await Task.sleep(for: .milliseconds(100))
    #expect(meshTCPAnnounces(tcp, store).quiet == before.quiet, "the radio-down re-announce went quiet")
}

/// The radio-down re-announce stays throttled: the radio comes back and goes down again inside
/// `radioDownAnnounceInterval`, and the second drop announces nothing over TCP.
@MainActor @Test func meshSliceASecondRadioDropInsideTenMinutesAddsNoTCPAnnounce() async {
    let radio = MeshRadioHarness()
    let tcp = MeshTCPHarness()
    let node = NodeEntry(id: UUID(), name: "hub", host: "hub.example", port: 4242,
                         pushHubHex: "a1b2c3d4e5f60718293a4b5c6d7e8f90")
    let store = await meshUnregisteredPhoneWithRadioUp(radio, tcp, node)

    radio.yieldToLatest(.disconnected(reason: "link lost"))
    await store.receive({ $0 == .node(.client(.announceDeliveryFullOnInterface(node.interfaceID))) }, timeout: .seconds(2))
    await passAnnounceDeferral(store)
    #expect(await meshWaitUntil { meshTCPAnnounces(tcp, store).full == 2 }, "precondition: the first drop re-announced")
    await store.skipReceivedActions(strict: false)

    await meshBringRadioOnline(store, radio, id: meshSlotIDA, starts: 2)
    await passAnnounceDeferral(store)
    await store.skipReceivedActions(strict: false)
    let before = meshTCPAnnounces(tcp, store)
    radio.yieldToLatest(.disconnected(reason: "link lost again"))
    await store.receive({
        if case .node(.client(.endpoint(.transport(.interfaceDisconnected(meshSlotIDA))))) = $0 { return true }
        return false
    }, timeout: .seconds(2))
    #expect(!store.state.connectedInterfaces.contains(meshSlotIDA), "precondition: the radio went down again")
    await passAnnounceDeferral(store)
    try? await Task.sleep(for: .milliseconds(200))
    await store.skipReceivedActions(strict: false)
    let after = meshTCPAnnounces(tcp, store)
    #expect(after.full == before.full && after.quiet == before.quiet,
            "a second drop inside ten minutes announced over TCP: before \(before), after \(after)")
}
