import Foundation
import ReTiCAInterfaces

// MARK: - The connection status banner, as a pure function of app state and the time

/// What the connection banner says (spec 2026-12-16-connection-banner-design.md).
public enum ConnectionBanner: Equatable, Sendable {
    case connecting, switchingToCellular, connectedOverCellular, cantReachHub, noNetwork
    case findingRoute(String), stillLooking(String)

    /// A dial under way this long, nothing failed, shows "Connecting".
    public static let slowAfter: TimeInterval = 2
    /// "Connected over cellular" stays this long after the hub came online.
    public static let cellularNoticeFor: TimeInterval = 5
    /// "Finding a route" turns into "Still looking" after this long.
    public static let stillLookingAfter: TimeInterval = 20

    public var title: String {
        switch self {
        case .connecting: "Connecting to the hub…"
        case .switchingToCellular: "Can't reach the hub over this Wi-Fi. Trying cellular…"
        case .connectedOverCellular: "Connected over cellular"
        case .cantReachHub: "Can't reach the hub. Retrying…"
        case .noNetwork: "No network"
        case let .findingRoute(name): "Finding a route to \(name)…"
        case let .stillLooking(name): "Still looking for \(name)…"
        }
    }

    /// A Mac has no cellular connection to fall back to.
    public static var offWiFiFallbackPossible: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }

    public var detail: String? { detail(onMac: !Self.offWiFiFallbackPossible) }

    public func detail(onMac: Bool) -> String? {
        switch self {
        case .connecting, .switchingToCellular: nil
        case .connectedOverCellular: "The hub isn't reachable over this Wi-Fi, so messages use cellular data."
        case .cantReachHub:
            onMac ? "Check that this Mac is connected to the internet."
                : "Check that Wi-Fi or cellular data is on for ReTiCAMsgr."
        case .noNetwork: "Messages will send when you're back online."
        case .findingRoute: "Send turns on once one is found."
        case .stillLooking: "Their phone may be off or out of signal."
        }
    }

    /// Shows a spinner: states 1, 2, 4, 6, 7.
    public var isInProgress: Bool {
        switch self {
        case .connecting, .switchingToCellular, .cantReachHub, .findingRoute, .stillLooking: true
        case .connectedOverCellular, .noNetwork: false
        }
    }
}

extension AppFeature.State {
    /// The hub banner (states 1-5), nil when none shows.
    public func hubBanner(
        now: Date,
        offWiFiFallbackPossible: Bool = ConnectionBanner.offWiFiFallbackPossible
    ) -> ConnectionBanner? {
        if disconnectedByUser { return nil }
        if network == .noNetwork { return .noNetwork }
        let slots = node.client.endpoint.tcpClients
        if slots.isEmpty { return nil }
        if slots.contains(where: { $0.interface.status == .online }) {
            let recent = hubOnline.contains { id, online in
                slots[id: id]?.interface.status == .online && online.offWiFi
                    && now.timeIntervalSince(online.at) < ConnectionBanner.cellularNoticeFor
            }
            return recent ? .connectedOverCellular : nil
        }
        let attempts = hubAttempts.filter { slots[id: $0.key] != nil }.map(\.value)
        guard let since = attempts.map(\.since).min() else { return nil }
        let failures = attempts.map(\.failures).max() ?? 0
        let offWiFi = offWiFiFallbackPossible && attempts.contains { $0.offWiFiAt != nil }
        if failures >= 2 || (failures >= 1 && !offWiFi) { return .cantReachHub }
        if offWiFi { return .switchingToCellular }
        if now.timeIntervalSince(since) >= ConnectionBanner.slowAfter { return .connecting }
        return nil
    }

    /// The banner for the open conversation: the hub banner, else a route banner (states 6-7).
    /// `conversationOpenedAt`: when the conversation appeared on screen.
    public func conversationBanner(now: Date, conversationOpenedAt: Date) -> ConnectionBanner? {
        if disconnectedByUser { return nil }
        if let hub = hubBanner(now: now) { return hub }
        let gateOpen = openConversationKind == .group
            ? anyGroupMemberReachable
            : openPeerHex.map { reachablePeers.contains($0) } ?? false
        guard !gateOpen, let connectedSince else { return nil }
        let waited = now.timeIntervalSince(max(conversationOpenedAt, connectedSince))
        if waited >= ConnectionBanner.stillLookingAfter { return .stillLooking(conversationName) }
        if waited >= ConnectionBanner.slowAfter { return .findingRoute(conversationName) }
        return nil
    }

    /// The title the chat shows: the group's name, or the peer's name, else its short address.
    var conversationName: String {
        if openConversationKind == .group { return openGroup?.name ?? "Group" }
        if let name = openPeerDisplayName { return name }
        guard let hex = openPeerHex else { return "Chat" }
        return shortHexForReport(hex)
    }
}
