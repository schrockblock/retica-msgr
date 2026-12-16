import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

// Task 4: the banner as a pure function of State and the time (spec 2026-12-16-connection-banner).

private let hubA = DefaultNode.entry.interfaceID
private let hubB = InterfaceID("banner-fn-hub-b")
private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

private func slot(_ id: InterfaceID, _ status: TCPClientInterface.Status = .connecting) -> TCPEndpoint.State {
    var s = TCPEndpoint.State(host: "hub.example", port: 4242, reconnectOnDrop: true, interfaceID: id)
    s.interface.status = status
    return s
}

/// One TCP node, not online, with the given attempt.
@MainActor
private func dialing(since: TimeInterval = 0, offWiFiAt: TimeInterval? = nil, failures: Int = 0)
    -> AppFeature.State {
    var s = AppFeature.State(identity: Identity())
    s.node.client.endpoint.tcpClients.append(slot(hubA))
    s.hubAttempts[hubA] = HubAttempt(since: at(since), offWiFiAt: offWiFiAt.map(at), failures: failures,
                                     dialing: true)
    return s
}

@MainActor
private func online(offWiFi: Bool, since: TimeInterval = 0) -> AppFeature.State {
    var s = AppFeature.State(identity: Identity())
    s.node.client.endpoint.tcpClients.append(slot(hubA, .online))
    s.hubOnline[hubA] = HubOnline(at: at(since), offWiFi: offWiFi)
    return s
}

private let peer = "aabbccddeeff00112233445566778899"
private let member = "11223344556677889900aabbccddeeff"

/// A connected app with a peer conversation open and no route.
@MainActor
private func chat(connectedAt: TimeInterval? = 0) -> AppFeature.State {
    var s = AppFeature.State(identity: Identity())
    s.openPeerHex = peer
    s.openConversationKind = .peer
    s.connectedSince = connectedAt.map(at)
    return s
}

@MainActor
@Suite struct ConnectionBannerFunctionTests {
    // MARK: Copy

    @Test func copyIsPinnedVerbatim() {
        let rows: [(ConnectionBanner, String, String?, Bool)] = [
            (.connecting, "Connecting to the hub…", nil, true),
            (.switchingToCellular, "Can't reach the hub over this Wi-Fi. Trying cellular…", nil, true),
            (.connectedOverCellular, "Connected over cellular",
             "The hub isn't reachable over this Wi-Fi, so messages use cellular data.", false),
            (.cantReachHub, "Can't reach the hub. Retrying…",
             "Check that Wi-Fi or cellular data is on for ReTiCAMsgr.", true),
            (.noNetwork, "No network", "Messages will send when you're back online.", false),
            (.findingRoute("Ann"), "Finding a route to Ann…", "Send turns on once one is found.", true),
            (.stillLooking("Ann"), "Still looking for Ann…", "Their phone may be off or out of signal.", true),
        ]
        for (banner, title, detail, spinner) in rows {
            #expect(banner.title == title)
            #expect(banner.detail(onMac: false) == detail)
            #expect(banner.isInProgress == spinner)
        }
        // The Mac has no cellular: only the red banner's detail differs.
        #expect(ConnectionBanner.cantReachHub.detail(onMac: true)
                == "Check that this Mac is connected to the internet.")
        #expect(ConnectionBanner.noNetwork.detail(onMac: true) == ConnectionBanner.noNetwork.detail(onMac: false))
        #expect(ConnectionBanner.cantReachHub.detail == ConnectionBanner.cantReachHub.detail(
            onMac: !ConnectionBanner.offWiFiFallbackPossible))
        #expect(ConnectionBanner.slowAfter == 2)
        #expect(ConnectionBanner.cellularNoticeFor == 5)
        #expect(ConnectionBanner.stillLookingAfter == 20)
    }

    // MARK: Hub states

    @Test func connectingAppearsAtTwoSecondsNotBefore() {
        let s = dialing()
        #expect(s.hubBanner(now: at(0)) == nil)
        #expect(s.hubBanner(now: at(1.9)) == nil)
        #expect(s.hubBanner(now: at(2)) == .connecting)
        #expect(s.hubBanner(now: at(60)) == .connecting)
    }

    @Test func switchingToCellularShowsAtOnceWhenOffWiFi() {
        let s = dialing(offWiFiAt: 2)
        #expect(s.hubBanner(now: at(2), offWiFiFallbackPossible: true) == .switchingToCellular)
        // Before the 2 s mark the dial could not be off Wi-Fi yet, but the fact alone decides.
        #expect(dialing(since: 0, offWiFiAt: 0).hubBanner(now: at(0.5), offWiFiFallbackPossible: true)
                == .switchingToCellular)
    }

    @Test func aMacNeverSaysSwitchingToCellular() {
        // No cellular to switch to: an off-Wi-Fi mark is ignored, so it is amber, then red.
        #expect(dialing(since: 0, offWiFiAt: 0).hubBanner(now: at(0.5), offWiFiFallbackPossible: false) == nil)
        #expect(dialing(since: 0, offWiFiAt: 0).hubBanner(now: at(2), offWiFiFallbackPossible: false) == .connecting)
        #expect(dialing(offWiFiAt: 3, failures: 1).hubBanner(now: at(3), offWiFiFallbackPossible: false)
                == .cantReachHub)
        #expect(dialing(offWiFiAt: 3, failures: 1).hubBanner(now: at(3), offWiFiFallbackPossible: true)
                == .switchingToCellular)
        // The default follows the platform.
        let s = dialing(offWiFiAt: 0)
        #expect(s.hubBanner(now: at(0.5)) == s.hubBanner(
            now: at(0.5), offWiFiFallbackPossible: ConnectionBanner.offWiFiFallbackPossible))
    }

    @Test func cantReachHubPrecedence() {
        // 1 failure, not off Wi-Fi: red, at once.
        #expect(dialing(failures: 1).hubBanner(now: at(0)) == .cantReachHub)
        // 1 failure, current dial off Wi-Fi: blue.
        #expect(dialing(offWiFiAt: 3, failures: 1).hubBanner(now: at(3), offWiFiFallbackPossible: true)
                == .switchingToCellular)
        // 2 failures, off Wi-Fi: red wins.
        #expect(dialing(offWiFiAt: 3, failures: 2).hubBanner(now: at(3), offWiFiFallbackPossible: true)
                == .cantReachHub)
        #expect(dialing(failures: 2).hubBanner(now: at(0)) == .cantReachHub)
        #expect(dialing(failures: 0).hubBanner(now: at(1)) == nil)
    }

    @Test func greenOnlyForOffWiFiAndOnlyForFiveSeconds() {
        let s = online(offWiFi: true)
        #expect(s.hubBanner(now: at(0)) == .connectedOverCellular)
        #expect(s.hubBanner(now: at(4.9)) == .connectedOverCellular)
        #expect(s.hubBanner(now: at(5)) == nil)
        #expect(s.hubBanner(now: at(30)) == nil)
        #expect(online(offWiFi: false).hubBanner(now: at(1)) == nil)
    }

    @Test func greenIsAuthoritativeFromTheOnlineEntryNotAnOldAttempt() {
        var s = online(offWiFi: false)
        s.hubAttempts[hubA] = HubAttempt(since: at(0), offWiFiAt: at(0), failures: 1, dialing: true)
        #expect(s.hubBanner(now: at(1)) == nil)
    }

    @Test func noBannerWhenTheUserDisconnected() {
        var s = dialing(failures: 3)
        s.disconnectedByUser = true
        #expect(s.hubBanner(now: at(50)) == nil)
        s.network = .noNetwork
        #expect(s.hubBanner(now: at(50)) == nil)
        var g = online(offWiFi: true)
        g.disconnectedByUser = true
        #expect(g.hubBanner(now: at(1)) == nil)
    }

    @Test func noNetworkBeatsEverythingElse() {
        var s = dialing(offWiFiAt: 0, failures: 5)
        s.network = .noNetwork
        #expect(s.hubBanner(now: at(50)) == .noNetwork)
        var g = online(offWiFi: true)
        g.network = .noNetwork
        #expect(g.hubBanner(now: at(1)) == .noNetwork)
        // With no TCP node at all too.
        var bare = AppFeature.State(identity: Identity())
        bare.network = .noNetwork
        #expect(bare.hubBanner(now: at(1)) == .noNetwork)
    }

    @Test func noHubBannerWithoutTCPSlots() {
        var s = AppFeature.State(identity: Identity())
        s.hubAttempts[hubA] = HubAttempt(since: at(0), offWiFiAt: nil, failures: 4, dialing: true)
        s.hubOnline[hubB] = HubOnline(at: at(0), offWiFi: true)
        #expect(s.hubBanner(now: at(10)) == nil)
    }

    @Test func attemptsOfNodesWithoutASlotAreIgnored() {
        var s = dialing()
        s.hubAttempts[hubB] = HubAttempt(since: at(0), offWiFiAt: at(0), failures: 9, dialing: true)
        #expect(s.hubBanner(now: at(3)) == .connecting)
    }

    @Test func severalNodesCombineByMaxFailuresAnyOffWiFiEarliestSince() {
        var s = dialing(since: 5)
        s.node.client.endpoint.tcpClients.append(slot(hubB))
        s.hubAttempts[hubB] = HubAttempt(since: at(1), offWiFiAt: nil, failures: 0, dialing: true)
        // Earliest since is 1: at 3 s two seconds have passed.
        #expect(s.hubBanner(now: at(2.9)) == nil)
        #expect(s.hubBanner(now: at(3)) == .connecting)
        // Any off Wi-Fi.
        s.hubAttempts[hubA]?.offWiFiAt = at(5)
        #expect(s.hubBanner(now: at(5), offWiFiFallbackPossible: true) == .switchingToCellular)
        // The max failure count: one node with 2 failures turns it red though the other is off Wi-Fi.
        s.hubAttempts[hubB]?.failures = 2
        #expect(s.hubBanner(now: at(5)) == .cantReachHub)
    }

    @Test func anOnlineNodeHidesTheOthersAttempts() {
        var s = dialing(failures: 3)
        s.node.client.endpoint.tcpClients.append(slot(hubB, .online))
        s.hubOnline[hubB] = HubOnline(at: at(0), offWiFi: false)
        #expect(s.hubBanner(now: at(10)) == nil)
        s.hubOnline[hubB] = HubOnline(at: at(0), offWiFi: true)
        #expect(s.hubBanner(now: at(1)) == .connectedOverCellular)
    }

    // MARK: Route states

    @Test func routeBannerThresholds() {
        let s = chat()
        #expect(s.conversationBanner(now: at(1.9), conversationOpenedAt: t0) == nil)
        #expect(s.conversationBanner(now: at(2), conversationOpenedAt: t0) == .findingRoute("aabb…99"))
        #expect(s.conversationBanner(now: at(19.9), conversationOpenedAt: t0) == .findingRoute("aabb…99"))
        #expect(s.conversationBanner(now: at(20), conversationOpenedAt: t0) == .stillLooking("aabb…99"))
    }

    @Test func waitCountsFromTheLaterOfOpenedAndConnected() {
        let s = chat(connectedAt: 10)
        // Opened long before the interface came up: the interface time counts.
        #expect(s.conversationBanner(now: at(11.9), conversationOpenedAt: t0) == nil)
        #expect(s.conversationBanner(now: at(12), conversationOpenedAt: t0) == .findingRoute("aabb…99"))
        // Opened after: the open time counts.
        #expect(s.conversationBanner(now: at(14.9), conversationOpenedAt: at(13)) == nil)
        #expect(s.conversationBanner(now: at(15), conversationOpenedAt: at(13)) == .findingRoute("aabb…99"))
    }

    @Test func noRouteBannerWithoutAnInterfaceUp() {
        let s = chat(connectedAt: nil)
        #expect(s.conversationBanner(now: at(100), conversationOpenedAt: t0) == nil)
    }

    @Test func noRouteBannerOnceTheSendGateIsOpen() {
        var s = chat()
        s.reachablePeers.insert(peer)
        #expect(s.conversationBanner(now: at(100), conversationOpenedAt: t0) == nil)
    }

    @Test func aHubBannerSuppressesTheRouteBanner() {
        var s = chat()
        s.node.client.endpoint.tcpClients.append(slot(hubA))
        s.hubAttempts[hubA] = HubAttempt(since: at(0), offWiFiAt: nil, failures: 1, dialing: true)
        #expect(s.conversationBanner(now: at(30), conversationOpenedAt: t0) == .cantReachHub)
        s.network = .noNetwork
        #expect(s.conversationBanner(now: at(30), conversationOpenedAt: t0) == .noNetwork)
    }

    @Test func aDisconnectedUserSeesNoBannerAtAll() {
        var s = chat()
        s.disconnectedByUser = true
        // A radio can report offline late, so connectedSince may still be set after Disconnect.
        #expect(s.conversationBanner(now: at(3), conversationOpenedAt: t0) == nil)
        #expect(s.conversationBanner(now: at(30), conversationOpenedAt: t0) == nil)
    }

    @Test func greenConsidersOnlyHubsThatAreOnlineNow() {
        var s = online(offWiFi: false)
        s.node.client.endpoint.tcpClients.append(slot(hubB, .connecting))
        s.hubOnline[hubB] = HubOnline(at: at(0), offWiFi: true)
        #expect(s.hubBanner(now: at(1)) == nil)
    }

    @Test func peerNameIsTheDisplayNameWhenKnown() {
        var s = chat()
        s.peerProfiles[peer] = PeerProfile(peerHex: peer, updatedAt: t0, name: "Ann", nameSetAt: t0)
        #expect(s.conversationBanner(now: at(3), conversationOpenedAt: t0) == .findingRoute("Ann"))
        #expect(s.conversationBanner(now: at(21), conversationOpenedAt: t0) == .stillLooking("Ann"))
    }

    @Test func groupUsesTheGroupNameAndTheAnyMemberGate() {
        var s = chat()
        s.openPeerHex = "group0001"
        s.openConversationKind = .group
        s.openGroup = ChatGroup(groupHex: "group0001", name: "Hikers", creatorHex: member, revision: 1,
                                state: "active", updatedAt: t0)
        s.openGroupMembers = [GroupMember(groupHex: "group0001", memberHex: member)]
        #expect(s.conversationBanner(now: at(3), conversationOpenedAt: t0) == .findingRoute("Hikers"))
        #expect(s.conversationBanner(now: at(25), conversationOpenedAt: t0) == .stillLooking("Hikers"))
        // The group's own address in reachablePeers is not a member: the gate stays closed.
        s.reachablePeers.insert("group0001")
        #expect(s.conversationBanner(now: at(3), conversationOpenedAt: t0) == .findingRoute("Hikers"))
        s.reachablePeers.insert(member)
        #expect(s.conversationBanner(now: at(25), conversationOpenedAt: t0) == nil)
    }
}
