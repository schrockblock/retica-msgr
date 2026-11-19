import Foundation
import ReTiCA
import ReTiCANode
import ReTiCATransport

/// What the app keeps for the library's announce governor (`LXMFNode.fullAnnounceMinInterval`):
/// when it last flooded a full announce on each interface and what that announce said
/// (`LXMFNode.State.lastFullAnnounce` / `lastFullAnnounceContent`), so a relaunch inside the
/// interval tells the hub where the app is with a quiet announce instead of flooding again.
///
/// Keyed by the interface id: a TCP node's is `tcp:<host>:<port>` (`NodeEntry.interfaceID`), the
/// same hub across launches. Saved as JSON in `@Shared(.appStorage("savedFullAnnounces"))`,
/// synchronously, so a kill right after a flood still has it.
public struct SavedFullAnnounce: Codable, Equatable, Sendable {
    public var at: Date
    public var content: Data

    public init(at: Date, content: Data) {
        self.at = at
        self.content = content
    }
}

/// The two halves of the governor's memory, compared as one by the reducer that saves them.
struct FullAnnounceMemory: Equatable {
    var at: [InterfaceID: Date]
    var content: [InterfaceID: Data]
}

public enum AnnounceGovernorSettings {
    /// The governor's memory as the library holds it, by interface id.
    static func saved(at: [InterfaceID: Date], content: [InterfaceID: Data]) -> [String: SavedFullAnnounce] {
        var saved: [String: SavedFullAnnounce] = [:]
        for (id, when) in at {
            guard let digest = content[id] else { continue }
            saved[id.rawValue] = SavedFullAnnounce(at: when, content: digest)
        }
        return saved
    }

    static func encode(_ saved: [String: SavedFullAnnounce]) -> Data {
        (try? JSONEncoder().encode(saved)) ?? Data()
    }

    /// Empty for anything unreadable (nothing saved yet, or a later build's format): the first
    /// announce on each interface is then full, as on a first launch.
    static func decode(_ data: Data) -> [String: SavedFullAnnounce] {
        guard !data.isEmpty else { return [:] }
        return (try? JSONDecoder().decode([String: SavedFullAnnounce].self, from: data)) ?? [:]
    }

    /// The library's restore action for what was saved (it drops entries 30 minutes old or more,
    /// and future-dated ones, itself).
    static func rehydrateAction(_ data: Data) -> LXMFNode.Action {
        let saved = decode(data)
        var at: [InterfaceID: Date] = [:]
        var content: [InterfaceID: Data] = [:]
        for (raw, entry) in saved {
            at[InterfaceID(raw)] = entry.at
            content[InterfaceID(raw)] = entry.content
        }
        return .rehydrateLastFullAnnounces(at: at, content: content)
    }

    /// The push hub's `/register` response says it binds a phone on a quiet announce
    /// (rns-push: `"binds_path_responses": true`). Hubs before that change never send the key.
    public static func bindsPathResponses(_ response: Data) -> Bool {
        guard case let .map(pairs)? = MsgPack.decodeValue(response) else { return false }
        for pair in pairs where pair.key == "binds_path_responses" {
            if case .bool(true) = pair.value { return true }
            return false
        }
        return false
    }
}

extension AppFeature.State {
    /// Ruling R9: whether the governor may send quiet announces to `node`. A quiet announce (context
    /// PATH_RESPONSE) re-points the hub's path to us but is not passed on. A push hub binds a
    /// registered phone to the connection it last announced on with hops 1 and, every 10 s, points
    /// its path back at the bound connection; the deployed hub binds only on a FULL announce. So:
    /// allowed on a node we are not registered with for push; on our push node, allowed only when
    /// its last `/register` response said it binds on a quiet announce too
    /// (`pushHubBindsPathResponses`). Otherwise a phone on the screen would get its messages by push,
    /// or not until it next floods.
    func allowsQuietAnnounces(on node: NodeEntry) -> Bool {
        guard let pushNode, pushNode.interfaceID == node.interfaceID, push.enabled else { return true }
        let registered: Bool
        if push.lastRegistration != nil {
            registered = true
        } else if case .registered = push.status {
            registered = true
        } else {
            registered = false
        }
        guard registered else { return true }
        let hex = (node.pushHubHex ?? "").lowercased()
        return !hex.isEmpty && pushHubBindsPathResponses == hex
    }

    /// `.setQuietAnnouncesAllowed` for each enabled node whose consent in the library differs from
    /// ruling R9's (`allowsQuietAnnounces(on:)`). Sent before any governed announce.
    func quietAnnounceConsentActions() -> [LXMFNode.Action] {
        nodes.filter(\.enabled).compactMap { node in
            let allowed = allowsQuietAnnounces(on: node)
            guard self.node.client.quietAnnouncesAllowed.contains(node.interfaceID) != allowed else { return nil }
            return .setQuietAnnouncesAllowed(node.interfaceID, allowed)
        }
    }
}
