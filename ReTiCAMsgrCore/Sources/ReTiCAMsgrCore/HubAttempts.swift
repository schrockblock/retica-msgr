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

    public init(since: Date, offWiFiAt: Date? = nil, failures: Int = 0) {
        self.since = since
        self.offWiFiAt = offWiFiAt
        self.failures = failures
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
                    state.hubAttempts[id] = HubAttempt(since: date.now, offWiFiAt: nil, failures: 0)
                } else {
                    state.hubAttempts[id]?.offWiFiAt = nil
                }
            case .connectionEvent(.dialingOffWiFi):
                state.hubAttempts[id]?.offWiFiAt = date.now
            case .connectionEvent(.connected):
                state.hubOnline[id] = HubOnline(at: date.now, offWiFi: state.hubAttempts[id]?.offWiFiAt != nil)
                state.hubAttempts[id] = nil
            case let .connectionEvent(.path(path)):
                // `.dialingOffWiFi` and the win hop onto the actor in separate Tasks, so a fast
                // off-Wi-Fi win can drop the notice; the path still says it.
                if path.viaFallback { state.hubOnline[id]?.offWiFi = true }
            case .connectionEvent(.disconnected):
                if state.hubAttempts[id] != nil {
                    state.hubAttempts[id]?.failures += 1
                    state.hubAttempts[id]?.offWiFiAt = nil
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
