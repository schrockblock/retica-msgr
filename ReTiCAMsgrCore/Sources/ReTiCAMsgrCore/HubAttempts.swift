import Foundation
import ComposableArchitecture
import ReTiCAInterfaces
import ReTiCANode

// MARK: - What the connection banner is computed from, per TCP node

/// The dials of a TCP node ("hub") since it was last online.
public struct HubAttempt: Equatable, Sendable {
    /// The first dial since the slot was last online (or ever).
    public var since: Date
    /// The current dial went off Wi-Fi (`TCPEvent.dialingOffWiFi`).
    public var offWiFiAt: Date?
    /// Dials that failed since `since`.
    public var failures: Int
    /// A dial is in flight. The library reports every drop twice (`.disconnected`, then
    /// `.disconnected("connection stream ended")`), so only the first one after a `.connect` counts.
    public var dialing: Bool

    public init(since: Date, offWiFiAt: Date? = nil, failures: Int = 0, dialing: Bool = false) {
        self.since = since
        self.offWiFiAt = offWiFiAt
        self.failures = failures
        self.dialing = dialing
    }
}

/// A node that is online now.
public struct HubOnline: Equatable, Sendable {
    public var at: Date
    /// The connection runs over a connection kept off Wi-Fi.
    public var offWiFi: Bool

    public init(at: Date, offWiFi: Bool) {
        self.at = at
        self.offWiFi = offWiFi
    }
}

extension AppFeature {
    /// Follows every TCP node's dials and drops, for the connection banner. Runs after the child
    /// reducers, next to `reduceDialHistory`.
    func reduceHubAttempts(_ state: inout State, _ action: Action) {
        switch action {
        case .disconnectTapped:
            state.hubAttempts = [:]
            state.hubOnline = [:]
        case let .node(.client(.endpoint(.removeTCPClient(id)))):
            state.hubAttempts[id] = nil
            state.hubOnline[id] = nil
        case let .node(.client(.endpoint(.tcpClients(.element(id, .interface(x)))))):
            switch x {
            case .connect:
                state.hubOnline[id] = nil
                if state.hubAttempts[id] == nil {
                    state.hubAttempts[id] = HubAttempt(since: date.now, offWiFiAt: nil, failures: 0, dialing: true)
                } else {
                    state.hubAttempts[id]?.offWiFiAt = nil
                    state.hubAttempts[id]?.dialing = true
                }
            case .connectionEvent(.dialingOffWiFi):
                state.hubAttempts[id]?.offWiFiAt = date.now
            case .connectionEvent(.connected):
                // Not yet known to be off Wi-Fi: `.path` decides. Seeding from `offWiFiAt` flashed
                // green for one render when slow Wi-Fi won after the notice.
                state.hubOnline[id] = HubOnline(at: date.now, offWiFi: false)
                state.hubAttempts[id] = nil
            case let .connectionEvent(.path(path)):
                // The path is the authority: `.dialingOffWiFi` can be dropped (separate Tasks) or
                // reported while the Wi-Fi leg still wins.
                state.hubOnline[id]?.offWiFi = path.viaFallback
            case .connectionEvent(.disconnected):
                if state.hubAttempts[id]?.dialing == true {
                    state.hubAttempts[id]?.failures += 1
                    state.hubAttempts[id]?.offWiFiAt = nil
                    state.hubAttempts[id]?.dialing = false
                }
                if state.hubOnline[id] != nil {
                    state.hubOnline[id] = nil
                    state.hubAttempts[id] = HubAttempt(since: date.now, offWiFiAt: nil, failures: 0)
                }
            case .disconnect:
                state.hubAttempts[id] = nil
                state.hubOnline[id] = nil
            default:
                break
            }
        default:
            break
        }
    }
}
