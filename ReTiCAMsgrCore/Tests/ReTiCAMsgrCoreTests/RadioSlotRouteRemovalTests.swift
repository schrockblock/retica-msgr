import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

// A route heard over a radio is kept while the radio drops and comes back (it reconnects under its
// id), and goes when the person removes the radio: turns it off or picks another one. Reference
// keeps a radio interface's paths across its drops and loses them when the interface is detached
// (RNS 1.6.0 Reticulum.py:886-902, then the cull, Transport.py:1141-1144). ReTiCA's Transport takes
// them at `.interfaceRemoved`, which the app sends when it drops the slot (`radioSlotRemoved`).
//
// The route is heard through Transport's own `.received` on the radio's interface id: what the
// radio's endpoint hands Transport for a packet off the air.

private let routePeer = Identity()
private let routeDest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                    aspects: LXMessage.deliveryAspects, identity: routePeer)!.hash

@MainActor private func route(_ store: TestStoreOf<AppFeature>) -> InterfaceID? {
    store.state.node.client.endpoint.transport.learned[routeDest]?.interfaceID
}

@MainActor private func routerKnowsPath(_ store: TestStoreOf<AppFeature>) -> Bool {
    store.state.node.client.router.knownPaths.contains(routeDest)
}

/// Hears Bob's announce over `id` and checks the premise: the route is on it, the router knows it.
@MainActor private func hearOver(_ store: TestStoreOf<AppFeature>, _ id: InterfaceID) async {
    await hearDestinationAnnounce(store, of: routePeer, on: id)
    await store.skipReceivedActions(strict: false)
    #expect(route(store) == id, "premise: the route is not on the radio")
    #expect(routerKnowsPath(store), "premise: the router does not know the path")
}

@MainActor @Suite(.serialized)
struct RadioSlotRouteRemovalTests {
    // MARK: Meshtastic

    @Test func aRouteHeardOverMeshtasticGoesWhenMeshtasticIsTurnedOff() async {
        let radio = MeshRadioHarness()
        let store = meshRadioStore(radio: meshSlotRadioA, harness: radio)
        await store.send(.connectTapped)
        await meshBringRadioOnline(store, radio, id: meshSlotIDA)
        await hearOver(store, meshSlotIDA)

        await store.send(.binding(.set(\.meshtasticEnabled, false)))
        await store.send(.foregrounded)
        await store.receive({ isRadioOffline($0) }, timeout: .seconds(2))
        #expect(await mcEventually(store) { store.state.node.client.endpoint.meshtastic == nil })
        #expect(await mcEventually(store) { route(store) == nil }, "the route stayed on the removed radio")
        #expect(!routerKnowsPath(store), "the router still believes in the removed radio's path")
    }

    @Test func aRouteHeardOverMeshtasticGoesWhenAnotherRadioIsChosen() async {
        let radio = MeshRadioHarness()
        let store = meshRadioStore(radio: meshSlotRadioA, harness: radio)
        await store.send(.connectTapped)
        await meshBringRadioOnline(store, radio, id: meshSlotIDA)
        await hearOver(store, meshSlotIDA)

        await store.send(.binding(.set(\.meshtasticRadioID, meshSlotRadioB.uuidString)))
        await store.send(.foregrounded)
        await store.receive({ isRadioOffline($0) }, timeout: .seconds(2))
        #expect(await mcEventually(store) {
            store.state.node.client.endpoint.meshtastic?.interface.config.radio == meshSlotRadioB
        })
        #expect(await mcEventually(store) { route(store) == nil }, "the route stayed on the radio no longer used")
        #expect(!routerKnowsPath(store))
    }

    /// The guard: the radio dropping, and the same radio under a new hop limit, keep the route.
    @Test func aRouteHeardOverMeshtasticStaysWhenTheRadioDropsOrItsHopLimitChanges() async {
        let radio = MeshRadioHarness()
        let store = meshRadioStore(radio: meshSlotRadioA, harness: radio)
        await store.send(.connectTapped)
        await meshBringRadioOnline(store, radio, id: meshSlotIDA)
        await hearOver(store, meshSlotIDA)

        radio.yieldToLatest(.disconnected(reason: "link lost"))
        await store.receive({ isRadioOffline($0) }, timeout: .seconds(2))
        await store.skipReceivedActions(strict: false)
        #expect(route(store) == meshSlotIDA, "a radio drop took the route")

        let hopLimit = store.state.meshtasticHopLimitValue == 3 ? 4 : 3
        await store.send(.binding(.set(\.meshtasticHopLimit, hopLimit)))
        await store.send(.foregrounded)
        #expect(await mcEventually(store) {
            store.state.node.client.endpoint.meshtastic?.interface.config.hopLimit == UInt32(hopLimit)
        }, "premise: the slot was not replaced for the new hop limit")
        await store.skipReceivedActions(strict: false)
        #expect(route(store) == meshSlotIDA, "a new hop limit on the same radio took the route")
        #expect(routerKnowsPath(store))
    }

    // MARK: MeshCore

    @Test func aRouteHeardOverMeshCoreGoesWhenMeshCoreIsTurnedOff() async {
        let radio = MeshCoreRadioHarness()
        let store = mcRadioStore(radio: mcRadioIDA, radioHarness: radio)
        await store.send(.connectTapped)
        await mcBringRadioOnline(store, radio, id: mcSlotIDA)
        await hearOver(store, mcSlotIDA)

        await store.send(.binding(.set(\.meshCoreEnabled, false)))
        #expect(await mcEventually(store) { store.state.node.client.endpoint.meshCore == nil })
        #expect(await mcEventually(store) { route(store) == nil }, "the route stayed on the removed radio")
        #expect(!routerKnowsPath(store))
    }

    // MARK: RNode

    @Test func aRouteHeardOverAnRNodeGoesWhenTheRNodeIsTurnedOff() async {
        let radio = RNodeRadioHarness()
        let store = rnRadioStore(radio: rnRadioIDA, radioHarness: radio)
        await store.send(.connectTapped)
        await rnBringRadioOnline(store, radio, id: rnSlotIDA)
        await hearOver(store, rnSlotIDA)

        // Turning the RNode off takes effect at the next Connect (`rnSlotTurningOffStopsAtTheNextConnect`).
        await store.send(.binding(.set(\.rnodeEnabled, false)))
        await store.send(.connectTapped)
        #expect(await rnEventually(store) { store.state.node.client.endpoint.rnode == nil })
        #expect(await rnEventually(store) { route(store) == nil }, "the route stayed on the removed radio")
        #expect(!routerKnowsPath(store))
    }

    /// The guard: an RNode that drops keeps its route (it reconnects under its id).
    @Test func aRouteHeardOverAnRNodeStaysWhenTheRadioDrops() async {
        let radio = RNodeRadioHarness()
        let store = rnRadioStore(radio: rnRadioIDA, radioHarness: radio)
        await store.send(.connectTapped)
        await rnBringRadioOnline(store, radio, id: rnSlotIDA)
        await hearOver(store, rnSlotIDA)

        radio.yieldToLatest(.disconnected(reason: "link lost"))
        await store.receive({ isRNodeRadioOffline($0) }, timeout: .seconds(5))
        await store.skipReceivedActions(strict: false)
        #expect(route(store) == rnSlotIDA, "an RNode drop took the route")
        #expect(routerKnowsPath(store))
    }
}
