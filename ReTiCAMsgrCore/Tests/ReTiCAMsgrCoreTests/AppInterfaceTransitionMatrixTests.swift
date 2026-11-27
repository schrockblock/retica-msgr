import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCATransport
@testable import ReTiCAMsgrCore

// The interface transition matrix (app tier).
//
// The promise, in the person's terms: a message Alice sends Bob moves from a first interface that
// stopped working to a second one that still reaches him, Bob sees it once, and Alice's row says
// what happened. ReTiCA's InterfaceTransitionMatrixTests is the library tier (every medium the
// library has); this file is the same matrix for the media the APP turns on by default, run on two
// real app stores in AppWorld: the hub TCP client (`Phone.hubEntry`), the TCP listener
// (`listenEnabled`, on by default, AppFeature.swift:517), the LAN (AutoInterface, on by default
// where available, AppFeature.swift:528), and a change of network from Wi-Fi to cellular.
// AppInterfaceSwitchingScenarioTests is the reproduction (LAN → hub); this is the family
// (testing philosophy rule 4).
//
// DIMENSIONS (the parameter lists below; the table is generated from them and checked by
// `theHeaderTableIsTheMatrix`):
//  - first × second: every ordered pair of distinct media in `AppTransitionMatrix.media`
//    (hub, listener, lan). Plus `changeNetwork` rows: the route is on a Wi-Fi medium (the LAN or the
//    listener) and Alice moves to cellular.
//  - transition along the first medium (as the library's): `take` (it goes down cleanly at Alice),
//    `silentRecently` (Bob went silent on it seconds ago), `silentLongAgo` (past the medium's own
//    timeout, `AppWorld.silentLifetime`), `moved` (Bob moved from first to second), `comesBack` (Bob
//    is back on the first 3 s after the send), `flapping` (Bob off and on the first every 10 s for
//    60 s), and on Alice's side `senderComesBack` (her interface taken before the send, put back 3 s
//    after it) and `senderFlapping` (taken and put back every 10 s for 60 s).
//  - recipient: `online` on the second; `asleepRegistered` (his iPhone app in the background,
//    registered with the push hub, which pushes for him); `asleepUnregistered` (in the background,
//    nothing pushes; he opens the app later and it syncs); `off` (the app quit and never comes back:
//    the message must be stored on the propagation node).
//  - size: `tiny` ("hi", one opportunistic packet), `431` (431 B packed, one link packet), `2000`
//    (2000 B packed, a Resource, of which an incompressible file attachment is most).
//  - BURST rows (as the library's fix round 2): several messages to Bob at once after `take` or
//    `silentRecently`, so their path requests fall in one window: `3tiny` and `431+tiny`.
//
// HOW EACH CELL IS BUILT (`AppTransitionScenario.build`): Alice's Mac app and Bob's iPhone app on
// {first, second} only (plus the hub for a recipient who is not online: the world's propagation
// node sits on the hub, as the app's default node does), launched and introduced. On the listener
// Alice listens and Bob dials her (her route is then on a spawned `tcpserver:` interface, his on
// his `tcp:alice:4242` slot), as the library holds `.tcpServer` roles fixed. Alice opens the chat
// with Bob, a quiet minute passes, then Bob's app announces on its FIRST-medium interfaces only
// (`.announceDeliveryFullOnInterface`, the library action the app's node runs), a newer emission
// Alice adopts, so the premise holds: Alice's route to Bob is on the first medium. (`moved`: Bob is
// taken off the second before that, and put back on it as the transition.) An online Bob has no
// propagation node and neither app is pointed at one, so a message that does not move shows "Not
// sent" rather than being rescued by the node; for any other recipient both apps use the node.
// Every phone has `periodicSync: false`.
//
// The recipient: asleep is the app's own `.backgrounded` (Phone.background): on iOS it stops
// AutoInterface and closes its TCP clients (the hub slot and a dial of Alice's listener), and the
// push hub pushes what it writes for him from then on if he is registered. Waking is the app's
// `.foregrounded` (redial, drain, sync). Registered and pushed: his notification extension proves
// the pushed copy (`Phone.deliverWaitingPushes`, the real `PushServiceHandler`), and the cell
// asserts that Alice's row says Delivered by that proof, with no virtual time passing. Off is
// `Phone.quit()`.
//
// EVERY CELL ASSERTS, through the app's outputs: the premise (`Phone.routeMedium` on the first
// before the fault); the sender's row status as the chat shows it (`MessageStatusLabel`); Bob's row
// once (`Phone.rows(withBody:)` after a 90 s window); the medium it reached Bob's app by
// (`AppWorld.arrivalMedia`); and a bound. The bound is composed from both media's timers
// (`AppTransitionTimers`): the retry wait and link establishment timeout of Alice's interface on
// each medium from its bitrate (`LXMFDelivery.retryWait`, `LinkTiming.initiatorEstablishmentTimeout`),
// reference LXMF's 4 s pass and 7 s path wait (LXMRouter.py:38, :40). Every medium here is TCP or
// the LAN, so its airtime is 0; each `bound…` comment derives its sum.
//
// COST GUARD (every "arrives" cell, online): what Alice's app spends, read from what it wrote
// (`AppWorld.pathRequests`, `fullAnnounces`): her path requests for Bob from the fault to Delivered
// ≤ the same cell with no fault over the same window + ⌊took/window⌋ + 1, the window being
// reference's per-destination debounce, max(7, 2·MTU·8/lowest + 6) here (no interface under
// 2000 bit/s; LXMRouter.py:1978-1999, RNS Transport.py:3550-3553); her full announces ≤ the
// no-fault count + one per interface that came up at her app (the app announces on every
// `interfaceConnected`); and the SPACING rule: consecutive path requests for Bob at least that
// window apart (reference's rule is per window, LXMRouter.py:1986-1999 and :3129; a rediscovery's
// window, `path_request_wait()`, is the same value on these media). Burst cells have no no-fault
// count: requests ≤ ⌈took/window⌉ + 1, and the spacing.
//
// N/A CELLS (legend below the table): PUSH, AW, NODE, CN, and NOMEDIUM for app radios and BLE.
//
// WHAT THE HARNESS DOES NOT MODEL HERE (beyond AppWorld's header): the hub's own end of a phone's
// TCP connection is never told it died, so the hub keeps routing into a silent phone's slot and
// answering path requests for him from its cache; a backgrounded app keeps running its timers (a
// suspended iOS app runs nothing); the push hub is a ReTiCA relay (no standbys, no 10 s
// re-pinning); one listener per world, every dial reaching the named phone.
//
// Known issues found by this matrix are wrapped per clause (`AppTransitionKnownIssues`); the ledger
// is progress.md in the stale-route folder.
//
// Diagnosis hook: with `T8A_ONLY` set (cells separated by ";", `testDescription` exactly), only
// those cells run.

// MATRIX-BEGIN
// first → second        transition      | online: tiny 431 2000 | asleepRegistered: tiny 431 2000 | asleepUnregistered: tiny 431 2000 | off: tiny 431 2000
// hub → listener        take            | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:NODE n/a:NODE n/a:NODE | n/a:NODE n/a:NODE n/a:NODE
// hub → listener        silentRecently  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → listener        silentLongAgo   | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → listener        moved           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:NODE n/a:NODE n/a:NODE | run      run      run
// hub → listener        comesBack       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → listener        flapping        | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → listener        senderComesBack | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → listener        senderFlapping  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan             take            | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:NODE n/a:NODE n/a:NODE | n/a:NODE n/a:NODE n/a:NODE
// hub → lan             silentRecently  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan             silentLongAgo   | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan             moved           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:NODE n/a:NODE n/a:NODE | run      run      run
// hub → lan             comesBack       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → lan             flapping        | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → lan             senderComesBack | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan             senderFlapping  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// listener → hub        take            | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → hub        silentRecently  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → hub        silentLongAgo   | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → hub        moved           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → hub        comesBack       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// listener → hub        flapping        | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// listener → hub        senderComesBack | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → hub        senderFlapping  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → lan        take            | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// listener → lan        silentRecently  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// listener → lan        silentLongAgo   | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// listener → lan        moved           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// listener → lan        comesBack       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// listener → lan        flapping        | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// listener → lan        senderComesBack | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// listener → lan        senderFlapping  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub             take            | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → hub             silentRecently  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → hub             silentLongAgo   | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → hub             moved           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → hub             comesBack       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → hub             flapping        | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → hub             senderComesBack | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → hub             senderFlapping  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → listener        take            | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → listener        silentRecently  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → listener        silentLongAgo   | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → listener        moved           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → listener        comesBack       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → listener        flapping        | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → listener        senderComesBack | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → listener        senderFlapping  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub             changeNetwork   | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → listener        changeNetwork   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN
// listener → hub        changeNetwork   | run      run      run      | run      run      run      | run      run      run      | run      run      run
// listener → lan        changeNetwork   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN
// any pair with ble, meshtastic(longFast), rnode, meshCore| n/a:NOMEDIUM (not counted)
//
// BURST rows (bob online; several messages to him at once; requests guard without the no-fault count):
// first → second        transition      | 3tiny 431+tiny
// hub → listener        take            | run      run
// hub → listener        silentRecently  | run      run
// hub → lan             take            | run      run
// hub → lan             silentRecently  | run      run
// listener → hub        take            | run      run
// listener → hub        silentRecently  | run      run
// listener → lan        take            | run      run
// listener → lan        silentRecently  | run      run
// lan → hub             take            | run      run
// lan → hub             silentRecently  | run      run
// lan → listener        take            | run      run
// lan → listener        silentRecently  | run      run
//
// cells: 648, run: 426, n/a: 222 (PUSH 96, AW 84, NODE 18, CN 24)
// legend:
//   n/a:PUSH: asleep and registered is crossed only where the SECOND medium is the hub (the brief): the push hub pushes what it writes for a phone whose hub socket closed (`AppWorld.recordPush`), so only a route that moves onto the hub can end in a push.
//   n/a:AW: peer-side comesBack/flapping with the recipient asleep or off: his app is in the background or quit, so his first medium cannot come back to him mid-send; an asleep recipient's waking is that cell's own second half, an off one never wakes. The sender-side variants are cells for every recipient.
//   n/a:NODE: the world's only propagation node is on the hub (`AppWorld.propagationNode`, as the app's default node), and the hub is the first medium: `take` cuts Alice off it, so nothing can reach a recipient who is not online; `moved` cuts Bob off it, so an asleep Bob can never collect (an off one never collects anyway, so that cell runs).
//   n/a:CN: `AppWorld.changeNetwork` silences the LAN and the listener for good (and the first medium is one of them), so neither can be the medium that still reaches the recipient.
//   n/a:NOMEDIUM: no AppWorld medium (BLE, Meshtastic, MeshCore, RNode are off by default in the app and AppWorld has no driver for them); the library tier covers it (InterfaceTransitionMatrixTests).
// MATRIX-END

// MARK: - The matrix

enum AppTransition: String, CaseIterable, Sendable {
    case take, silentRecently, silentLongAgo, moved, comesBack, flapping, senderComesBack, senderFlapping
}

enum AppRecipient: String, CaseIterable, Sendable {
    case online, asleepRegistered, asleepUnregistered, off
}

enum AppSize: String, CaseIterable, Sendable {
    case tiny, linkPacket, resource

    var label: String {
        switch self {
        case .tiny: "tiny"
        case .linkPacket: "431"
        case .resource: "2000"
        }
    }
}

/// One cell. `transition == nil` is a `changeNetwork` row.
struct AppTransitionCell: Hashable, Sendable, CustomTestStringConvertible {
    let first: AppMedium
    let second: AppMedium
    let transition: AppTransition?
    let recipient: AppRecipient
    let size: AppSize

    var testDescription: String {
        "\(first.rawValue)→\(second.rawValue) \(transition?.rawValue ?? "changeNetwork") \(recipient.rawValue) \(size.label)"
    }
}

/// What a burst cell sends to Bob at once (see the library's `BurstKind`).
enum AppBurstKind: String, CaseIterable, Sendable {
    case threeTiny, linkAndTiny

    var label: String {
        switch self {
        case .threeTiny: "3tiny"
        case .linkAndTiny: "431+tiny"
        }
    }

    /// Largest first.
    var sizes: [AppSize] {
        switch self {
        case .threeTiny: [.tiny, .tiny, .tiny]
        case .linkAndTiny: [.linkPacket, .tiny]
        }
    }
}

struct AppBurstCell: Hashable, Sendable, CustomTestStringConvertible {
    let first: AppMedium
    let second: AppMedium
    let transition: AppTransition
    let kind: AppBurstKind

    var testDescription: String {
        "\(first.rawValue)→\(second.rawValue) \(transition.rawValue) online \(kind.label)"
    }

    func cell(_ size: AppSize) -> AppTransitionCell {
        AppTransitionCell(first: first, second: second, transition: transition, recipient: .online, size: size)
    }
}

/// Why a cell cannot apply.
enum AppNotApplicable: String, CaseIterable, Sendable {
    case push = "PUSH"
    case asleepCannotComeBack = "AW"
    case nodeBehindTheFirst = "NODE"
    case changeNetworkCuts = "CN"
    case noMedium = "NOMEDIUM"

    var reason: String {
        switch self {
        case .push:
            "asleep and registered is crossed only where the SECOND medium is the hub (the brief): the push " +
            "hub pushes what it writes for a phone whose hub socket closed (`AppWorld.recordPush`), so only " +
            "a route that moves onto the hub can end in a push."
        case .asleepCannotComeBack:
            "peer-side comesBack/flapping with the recipient asleep or off: his app is in the background " +
            "or quit, so his first medium cannot come back to him mid-send; an asleep recipient's waking " +
            "is that cell's own second half, an off one never wakes. The sender-side variants are cells " +
            "for every recipient."
        case .nodeBehindTheFirst:
            "the world's only propagation node is on the hub (`AppWorld.propagationNode`, as the app's " +
            "default node), and the hub is the first medium: `take` cuts Alice off it, so nothing can " +
            "reach a recipient who is not online; `moved` cuts Bob off it, so an asleep Bob can never " +
            "collect (an off one never collects anyway, so that cell runs)."
        case .changeNetworkCuts:
            "`AppWorld.changeNetwork` silences the LAN and the listener for good (and the first medium is " +
            "one of them), so neither can be the medium that still reaches the recipient."
        case .noMedium:
            "no AppWorld medium (BLE, Meshtastic, MeshCore, RNode are off by default in the app and " +
            "AppWorld has no driver for them); the library tier covers it (InterfaceTransitionMatrixTests)."
        }
    }
}

enum AppTransitionMatrix {
    static let media: [AppMedium] = [.hub, .listener, .lan]
    /// The Wi-Fi media a `changeNetwork` row starts on.
    static let changeNetworkFirsts: [AppMedium] = [.lan, .listener]
    /// The library's media the app tier has none for (each pair with one is n/a:NOMEDIUM).
    static let libraryOnlyMedia = ["ble", "meshtastic(longFast)", "rnode", "meshCore"]

    static func notApplicable(_ cell: AppTransitionCell) -> AppNotApplicable? {
        if cell.transition == nil, [.lan, .listener].contains(cell.second) { return .changeNetworkCuts }
        if cell.recipient == .asleepRegistered, cell.second != .hub { return .push }
        if [.comesBack, .flapping].contains(cell.transition), cell.recipient != .online { return .asleepCannotComeBack }
        if cell.first == .hub, cell.recipient != .online {
            if cell.transition == .take { return .nodeBehindTheFirst }
            if cell.transition == .moved, cell.recipient == .asleepUnregistered { return .nodeBehindTheFirst }
        }
        return nil
    }

    static func allCells(first: AppMedium) -> [AppTransitionCell] {
        media.filter { $0 != first }.flatMap { second in
            AppTransition.allCases.flatMap { transition in
                AppRecipient.allCases.flatMap { recipient in
                    AppSize.allCases.map {
                        AppTransitionCell(first: first, second: second, transition: transition, recipient: recipient, size: $0)
                    }
                }
            }
        }
    }

    static func allChangeNetworkCells() -> [AppTransitionCell] {
        changeNetworkFirsts.flatMap { first in
            media.filter { $0 != first }.flatMap { second in
                AppRecipient.allCases.flatMap { recipient in
                    AppSize.allCases.map {
                        AppTransitionCell(first: first, second: second, transition: nil, recipient: recipient, size: $0)
                    }
                }
            }
        }
    }

    static let burstTransitions: [AppTransition] = [.take, .silentRecently]

    static func burstCells(first: AppMedium) -> [AppBurstCell] {
        media.filter { $0 != first }.flatMap { second in
            burstTransitions.flatMap { transition in
                AppBurstKind.allCases.map { AppBurstCell(first: first, second: second, transition: transition, kind: $0) }
            }
        }
    }

    static func cells(first: AppMedium) -> [AppTransitionCell] { allCells(first: first).filter { notApplicable($0) == nil } }
    static func changeNetworkCells() -> [AppTransitionCell] { allChangeNetworkCells().filter { notApplicable($0) == nil } }

    /// The header table: one row per (first, second, transition), one column per (recipient, size).
    static func table() -> [String] {
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
        var lines: [String] = []
        let columns = AppRecipient.allCases.map { r in "\(r.rawValue): " + AppSize.allCases.map(\.label).joined(separator: " ") }
        lines.append(pad("first → second", 22) + pad("transition", 16) + "| " + columns.joined(separator: " | "))
        func row(_ label: String, _ transition: String, _ cells: [AppTransitionCell]) {
            var groups: [String] = []
            for recipient in AppRecipient.allCases {
                let marks = AppSize.allCases.map { size -> String in
                    let cell = cells.first { $0.recipient == recipient && $0.size == size }!
                    return pad(notApplicable(cell).map { "n/a:\($0.rawValue)" } ?? "run", 8)
                }
                groups.append(marks.joined(separator: " "))
            }
            lines.append(pad(label, 22) + pad(transition, 16) + "| " + groups.joined(separator: " | "))
        }
        for first in media {
            let all = allCells(first: first)
            for second in media where second != first {
                for transition in AppTransition.allCases {
                    row("\(first.rawValue) → \(second.rawValue)", transition.rawValue,
                        all.filter { $0.second == second && $0.transition == transition })
                }
            }
        }
        let cn = allChangeNetworkCells()
        for first in changeNetworkFirsts {
            for second in media where second != first {
                row("\(first.rawValue) → \(second.rawValue)", "changeNetwork", cn.filter { $0.first == first && $0.second == second })
            }
        }
        lines.append(pad("any pair with " + libraryOnlyMedia.joined(separator: ", "), 38) + "| n/a:NOMEDIUM (not counted)")
        lines.append("")
        lines.append("BURST rows (bob online; several messages to him at once; requests guard without the no-fault count):")
        lines.append(pad("first → second", 22) + pad("transition", 16) + "| " + AppBurstKind.allCases.map(\.label).joined(separator: " "))
        for first in media {
            let bursts = burstCells(first: first)
            for second in media where second != first {
                for transition in burstTransitions {
                    let marks = AppBurstKind.allCases.map { kind in
                        pad(bursts.contains(AppBurstCell(first: first, second: second, transition: transition, kind: kind)) ? "run" : "none", 8)
                    }
                    lines.append(pad("\(first.rawValue) → \(second.rawValue)", 22) + pad(transition.rawValue, 16) + "| " + marks.joined(separator: " "))
                }
            }
        }
        lines.append("")
        let bursts = media.reduce(0) { $0 + burstCells(first: $1).count }
        let all = media.flatMap { allCells(first: $0) } + allChangeNetworkCells()
        let runs = all.filter { notApplicable($0) == nil }.count + bursts
        let total = all.count + bursts
        let counts = AppNotApplicable.allCases.compactMap { na -> String? in
            let n = all.filter { notApplicable($0) == na }.count
            return n > 0 ? "\(na.rawValue) \(n)" : nil
        }
        lines.append("cells: \(total), run: \(runs), n/a: \(total - runs) (\(counts.joined(separator: ", ")))")
        lines.append("legend:")
        for na in AppNotApplicable.allCases { lines.append("  n/a:\(na.rawValue): \(na.reason)") }
        return lines.map { line in
            var trimmed = line
            while trimmed.last == " " { trimmed.removeLast() }
            return trimmed
        }
    }
}

// MARK: - Timers and bounds

/// The timers a cell's bound is made of, read from Alice's interfaces before the fault.
struct AppTransitionTimers {
    let first: AppMedium
    let second: AppMedium
    let retryFirst: Double, retrySecond: Double
    let establishFirst: Double, establishSecond: Double

    /// The hub is a relay (one hop at Alice); the LAN and the listener are direct.
    static func wireHops(_ medium: AppMedium) -> UInt8 { medium == .hub ? 1 : 0 }

    init(first: AppMedium, second: AppMedium, bitrates: [AppMedium: Int]) {
        self.first = first
        self.second = second
        retryFirst = Double(LXMFDelivery.retryWait(nextHopBitrate: bitrates[first]))
        retrySecond = Double(LXMFDelivery.retryWait(nextHopBitrate: bitrates[second]))
        establishFirst = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrates[first], wireHops: Self.wireHops(first))
        establishSecond = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrates[second], wireHops: Self.wireHops(second))
    }

    /// Reference LXMF's outbound pass cadence (`PROCESSING_INTERVAL`, LXMRouter.py:38) and path wait
    /// (`PATH_REQUEST_WAIT`, :40).
    static let pass = 4.0
    static let pathWait = Double(LXMFDelivery.pathRequestWaitSeconds)

    /// From Alice holding a route on `medium` to her row saying Delivered: the path request and its
    /// answer, the next pass (4 s), and what the message needs on the wire. Every app medium is TCP
    /// or the LAN, whose airtime is 0, so this is the pass.
    static func deliver(_ medium: AppMedium, _ size: AppSize) -> Double { pass }

    /// The route on the first medium is stale or stranded: reference's worst case. Opportunistic:
    /// attempts at 0 and in (W, W+4] go on the held path; the third, in (2W, 2W+8], drops and
    /// rediscovers it (LXMRouter.py:3120-3135). Link copies: a link times out (E), the router asks
    /// and retries after W on the next pass, twice, then goes on the second medium.
    func stale(_ size: AppSize) -> Double {
        switch size {
        case .tiny: 2 * retryFirst + 2 * Self.pass + Self.deliver(second, size)
        case .linkPacket, .resource: 2 * (establishFirst + retryFirst + Self.pass) + Self.deliver(second, size)
        }
    }

    /// The route was culled before the send (a spawned interface that went: a LAN peer, an accepted
    /// listener connection): no path, so the send asks at once (LXMRouter.py:2105-2108).
    func culled(_ size: AppSize) -> Double { Self.deliver(second, size) }

    /// Bob is back on the first 3 s after the send: the first attempt is lost, the next goes after
    /// the retry wait (opportunistic) or after an establishment timeout and the retry wait (a link).
    func comesBack(_ size: AppSize) -> Double {
        switch size {
        case .tiny: retryFirst + Self.pass + Self.deliver(first, size)
        case .linkPacket, .resource:
            establishFirst + retryFirst + Self.pass + max(Self.deliver(first, size), Self.deliver(second, size))
        }
    }

    /// Reference's bound for a moved recipient (its host does not announce on connect): `stale`.
    func moved(_ size: AppSize) -> Double { stale(size) }

    /// The node copy: handed off at the third counted attempt (`LXMFDelivery
    /// .propagationFallbackAfterAttempts`), each at most a retry wait (or an establishment timeout
    /// and a retry wait for links) and a pass apart, plus a 7 s path wait; then the upload to the node
    /// on the hub.
    func stored(_ size: AppSize) -> Double {
        let retry = max(retryFirst, retrySecond)
        let establish = max(establishFirst, establishSecond)
        let handoff: Double = switch size {
        case .tiny: 3 * (retry + Self.pass) + Self.pathWait
        case .linkPacket, .resource: 3 * (establish + retry + Self.pass) + Self.pathWait
        }
        return handoff + Self.deliver(.hub, size)
    }

    /// changeNetwork: the first (Wi-Fi) medium is cut at Alice. The hub socket dies by its user
    /// timeout (24 s, she wrote since) and redials 5 s later over cellular; a request made before
    /// that is lost, and the next one, at most a 7 s path wait later, is answered.
    func changeNetwork(_ size: AppSize) -> Double {
        let redial = Double(AppWorldTCP.userTimeout + 5) + Self.pathWait + Self.pass
        let staleRecovery: Double = switch size {
        case .tiny: 2 * retryFirst + 2 * Self.pass
        case .linkPacket, .resource: 2 * (establishFirst + retryFirst + Self.pass)
        }
        let recovery = second == .hub ? max(redial, staleRecovery) : staleRecovery
        return recovery + Self.deliver(second, size)
    }
}

// MARK: - Known issues

/// The clauses a cell checks, for wrapping one that fails as a known issue.
enum AppTransitionClause: String, Sendable {
    case outcome, inbox, medium, bound, requests, announces, spacing, pushed, pushProof, stored, collected, neverFailed
}

enum AppTransitionKnownIssues {
    /// (clause|cell description) → known issue id and whether it is intermittent. Filled from the
    /// matrix runs; progress.md has the ledger.
    static let table: [String: (id: String, intermittent: Bool)] = [:]

    static func issue(_ description: String, _ clause: AppTransitionClause) -> (text: String, intermittent: Bool)? {
        guard let entry = table["\(clause.rawValue)|\(description)"] else { return nil }
        return (texts[entry.id] ?? entry.id, entry.intermittent)
    }

    static let texts: [String: String] = [:]
}

// MARK: - The scenario

@MainActor
enum AppTransitionScenario {
    struct Measured {
        /// No-fault runs: Alice's path requests for Bob and her full announces, from the fault point,
        /// after each virtual second (index = seconds since that point).
        var series: [(requests: Int, full: Int)] = []

        func at(_ seconds: Double) -> (requests: Int, full: Int) {
            guard !series.isEmpty else { return (0, 0) }
            return series[min(series.count - 1, max(0, Int(seconds.rounded(.up))))]
        }
    }

    static var baselines: [String: Measured] = [:]

    static func check(_ condition: Bool, _ clause: AppTransitionClause, _ description: String,
                      _ comment: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        if let issue = AppTransitionKnownIssues.issue(description, clause) {
            withKnownIssue(Comment(rawValue: issue.text), isIntermittent: issue.intermittent) {
                #expect(condition, Comment(rawValue: comment()), sourceLocation: sourceLocation)
            }
        } else {
            #expect(condition, Comment(rawValue: comment()), sourceLocation: sourceLocation)
        }
        if !condition { print("FAIL \(clause.rawValue)|\(description)") }
    }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Let virtual time pass `step` seconds at a time until `done` holds, at most `seconds`; after
    /// `fineFor` seconds 5 s at a time (only a cell past its bound still waits there).
    @discardableResult
    static func wait(_ world: AppWorld, upTo seconds: Int, step: Int = 1, fineFor: Int = .max,
                     until done: () async throws -> Bool) async rethrows -> Bool {
        await world.settle()
        if try await done() { return true }
        var passed = 0
        while passed < seconds {
            let now = min(passed < fineFor ? step : max(step, 5), seconds - passed)
            await world.advance(seconds: now, step: now)
            passed += now
            if try await done() { return true }
        }
        return false
    }

    static func appMedium(_ route: Phone.RouteMedium?) -> AppMedium? {
        switch route {
        case .hub?: .hub
        case .lan?: .lan
        case .listener?: .listener
        case nil: nil
        }
    }

    /// The media of a cell: first and second, and the hub where the node must be reachable.
    static func media(_ cell: AppTransitionCell) -> Set<AppMedium> {
        var media: Set<AppMedium> = [cell.first, cell.second]
        if cell.recipient != .online { media.insert(.hub) }
        return media
    }

    /// The bitrate an interface of `medium` declares.
    static func bitrate(_ medium: AppMedium) -> Int {
        switch medium {
        case .hub, .listener: InterfaceProfile.tcp.bitrate
        case .lan: InterfaceProfile.auto.bitrate
        }
    }

    /// Reference's path-request window for these media (LXMRouter.py:1978-1988): no interface is
    /// under 2000 bit/s, so `path_request_wait()` = max(7, 2·MTU·8/lowest + 6) (RNS
    /// Transport.py:3550-3553), which is also a rediscovery's window (:2001-2005).
    static func referenceWindow(_ cell: AppTransitionCell) -> Double {
        let lowest = media(cell).map(bitrate).min() ?? InterfaceProfile.tcp.bitrate
        return max(7, 2 * Double(Packet.mtu * 8) / Double(lowest) + 6)
    }

    struct Network {
        let world: AppWorld
        let alice: Phone
        let bob: Phone
        let node: NodeHost?
        let timers: AppTransitionTimers
    }

    /// The 2000 B message: a short text and a file of incompressible bytes, sized so that the
    /// message, packed as the app packs it (`AppFeature.outgoingFields`: the one file field, no
    /// name or photo), is 2000 bytes.
    static func resourceAttachment(from alice: Phone, to bob: Phone, text: String) -> Data {
        func incompressible(_ count: Int) -> Data {
            var x: UInt64 = 0x9E37_79B9_7F4A_7C15
            var bytes = [UInt8](repeating: 0, count: count)
            for i in 0..<count {
                x ^= x << 13
                x ^= x >> 7
                x ^= x << 17
                bytes[i] = UInt8(truncatingIfNeeded: x >> 24)
            }
            return Data(bytes)
        }
        func packed(_ n: Int) -> Int {
            LXMessage.create(source: alice.identity, destinationHash: bob.address, timestamp: AppWorld.base.timeIntervalSince1970,
                             title: Data(), content: Data(text.utf8),
                             fields: AttachmentWire.encodeFile(name: "f.bin", data: incompressible(n))).packed.count
        }
        var n = 1800
        while packed(n) < 2000 { n += 1 }
        return incompressible(n)
    }

    /// The text of a message of `size`, `tag` distinguishing it.
    static func text(_ size: AppSize, from alice: Phone, to bob: Phone, tag: String = "") -> String {
        switch size {
        case .tiny: "hi\(tag)"
        case .linkPacket: TextSize.text(packingTo: 431, from: alice, to: bob, tag: "m431\(tag) ")
        case .resource: "m2000\(tag)"
        }
    }

    /// Alice and Bob on the cell's media, launched and introduced, the chat open, a quiet minute,
    /// and Bob's announce on the first medium only. Nil (after recording why) when the premise fails.
    static func build(_ cell: AppTransitionCell) async -> Network? {
        let world = AppWorld()
        let media = media(cell)
        let stored = cell.recipient != .online
        let alice = world.phone("alice", usesPropagationNode: stored, platform: .mac, pushRegistered: false,
                                periodicSync: false, onLAN: media.contains(.lan), onHub: media.contains(.hub),
                                listens: media.contains(.listener))
        let bob = world.phone("bob", usesPropagationNode: stored, platform: .iOS,
                              pushRegistered: cell.recipient == .asleepRegistered, periodicSync: false,
                              onLAN: media.contains(.lan), onHub: media.contains(.hub),
                              dialsListenerOf: media.contains(.listener) ? "alice" : nil)
        let node = stored ? world.propagationNode() : nil
        let hub = world.hub()
        await hub.start()
        if let node { await node.start() }
        await alice.open()
        await bob.open()
        await alice.waitUntilLaunched()
        await bob.waitUntilLaunched()
        let introduced = await world.advance(upTo: 60) {
            guard await alice.knowsPath(to: bob.address), await bob.knowsPath(to: alice.address) else { return false }
            guard stored else { return true }
            guard await alice.knowsPath(to: world.propagationNodeAddress) else { return false }
            return await bob.knowsPath(to: world.propagationNodeAddress)
        }
        guard introduced else {
            Issue.record("premise: alice and bob (and the node) were not introduced within 60 s")
            await world.shutDown()
            return nil
        }
        if cell.recipient == .asleepRegistered {
            // The hub passes an announce on after a short random wait (as AppInterfaceSwitchingScenarioTests).
            await world.advance(seconds: 10)
            await bob.registerForPush(bindsPathResponses: false)
        }
        await alice.openChat(with: bob)
        await world.advance(seconds: 60, step: 5)

        if cell.transition == .moved {
            await world.take(bob, offOf: cell.second)
            await world.advance(seconds: 30, step: 5)
        }
        for id in bob.interfaces(on: cell.first) where bob.store.state.connectedInterfaces.contains(id) {
            await bob.store.send(.node(.client(.announceDeliveryFullOnInterface(id))))
        }
        await wait(world, upTo: 15, until: { await alice.routeMedium(to: bob) == route(cell.first) })
        let route = appMedium(await alice.routeMedium(to: bob))
        guard route == cell.first else {
            Issue.record("premise: alice's route to bob is on \(route?.rawValue ?? "none") before the fault, not \(cell.first.rawValue)")
            await world.shutDown()
            return nil
        }
        var bitrates: [AppMedium: Int] = [:]
        for medium in AppTransitionMatrix.media {
            bitrates[medium] = alice.interfaces(on: medium).compactMap { alice.bitrate(of: $0) }.first ?? bitrate(medium)
        }
        return Network(world: world, alice: alice, bob: bob, node: node,
                       timers: AppTransitionTimers(first: cell.first, second: cell.second, bitrates: bitrates))
    }

    static func route(_ medium: AppMedium) -> Phone.RouteMedium {
        switch medium {
        case .hub: .hub
        case .lan: .lan
        case .listener: .listener
        }
    }

    /// How long a no-fault baseline counts: past the longest window a fault cell of this pair can
    /// have (the slowest setup, 35 s, plus twice the largest bound).
    static func baselineSeconds(_ timers: AppTransitionTimers) -> Int {
        let largest = [timers.stale(.resource), timers.comesBack(.resource), timers.changeNetwork(.resource)].max() ?? 0
        return min(3600, 35 + Int(largest * 2) + 120)
    }

    /// The bound for this cell (see `AppTransitionTimers`), as the library's `bound`.
    static func bound(_ cell: AppTransitionCell, _ timers: AppTransitionTimers) -> Double {
        let spawned: Set<AppMedium> = [.lan, .listener]
        guard let transition = cell.transition else { return timers.changeNetwork(cell.size) }
        if cell.recipient == .asleepRegistered, [.senderComesBack, .senderFlapping].contains(transition) {
            // Bob is asleep, so not on the first medium when Alice's interface comes back: the copy
            // reaches the hub only once Alice holds the hub's route.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        }
        switch transition {
        case .take: return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        case .silentRecently: return timers.stale(cell.size)
        case .flapping, .senderFlapping:
            // Reference reaches the second by rediscovery whatever the first does; the message may
            // also go on the first in an on window (both deliver in one pass here).
            return timers.stale(cell.size) - AppTransitionTimers.deliver(cell.second, cell.size)
                + max(AppTransitionTimers.deliver(cell.first, cell.size), AppTransitionTimers.deliver(cell.second, cell.size))
        case .silentLongAgo:
            // Past the timeout a spawned interface at Alice is gone (LAN eviction, the accepted
            // connection's keepalive) and its route culled; her hub socket is fine: the route is stale.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        case .moved: return timers.moved(cell.size)
        case .comesBack: return timers.comesBack(cell.size)
        case .senderComesBack:
            return timers.comesBack(cell.size) - AppTransitionTimers.deliver(cell.first, cell.size)
                + max(AppTransitionTimers.deliver(cell.first, cell.size), AppTransitionTimers.deliver(cell.second, cell.size))
        }
    }

    /// Alice's row as the chat shows it.
    static func label(_ status: String?) -> String { status.map { MessageStatusLabel.text(for: $0) } ?? "no row" }

    static func only(_ description: String) -> Bool {
        guard let only = ProcessInfo.processInfo.environment["T8A_ONLY"] else { return true }
        return only.split(separator: ";").contains { $0 == description }
    }

    /// Run one cell. `fault: false` runs it with no transition and returns its measurements (the
    /// cost guard's baseline; online cells only).
    @discardableResult
    static func run(_ cell: AppTransitionCell, fault: Bool = true) async throws -> Measured? {
        if fault, !only(cell.testDescription) { return nil }
        guard let net = await build(cell) else { return nil }
        let (world, alice, bob, node, timers) = (net.world, net.alice, net.bob, net.node, net.timers)
        let first = cell.first, second = cell.second
        let description = cell.testDescription
        let faultAt = world.elapsed
        let wallStart = ContinuousClock.now
        defer { print("WALL \(fault ? "" : "baseline ")\(description) \(ContinuousClock.now - wallStart)") }
        func calm(_ seconds: Int, coarse: Int) async {
            var left = seconds
            while left > 0 {
                let size = min(left, Self.seconds(world.elapsed - faultAt) < 240 ? 5 : coarse)
                await world.advance(seconds: size, step: size)
                left -= size
            }
        }
        func onceWindow() async { await calm(90, coarse: 15) }
        let control = world.controlMark(of: alice)
        let ups0 = world.interfaceUps(of: alice)

        // The 2000 B message's file, picked before the fault (the composer holds it).
        let text = text(cell.size, from: alice, to: bob)
        if cell.size == .resource {
            await alice.attach(resourceAttachment(from: alice, to: bob, text: text), kind: AttachmentKind.file, name: "f.bin")
        }

        // The transition, up to the send.
        if fault {
            switch cell.transition {
            case nil: world.changeNetwork(alice)
            case .take?: await world.take(alice, offOf: first)
            case .silentRecently?, .comesBack?, .flapping?: world.silence(bob, on: first)
            case .silentLongAgo?:
                world.silence(bob, on: first)
                await world.advance(seconds: AppWorld.silentLifetime(first).goneBy + 5, step: 5)
            case .moved?:
                await world.putBack(bob, onto: second)
                await world.advance(seconds: 10, step: 5)
                await world.take(bob, offOf: first)
                await world.advance(seconds: 2)
            case .senderComesBack?, .senderFlapping?: await world.take(alice, offOf: first)
            }
        }
        switch cell.recipient {
        case .online: break
        case .asleepRegistered, .asleepUnregistered:
            await bob.background()
            let closed = await world.advance(upTo: 10) { !bob.hubSocketOpen }
            if !closed { print("NOTE \(description) bob's hub socket still open 10 s after the background") }
        case .off: await bob.quit()
        }

        // The send.
        let mark = world.arrivalMark(of: bob)
        let start = world.elapsed
        let hash = try await alice.send(text, to: bob)
        let bound = bound(cell, timers)
        let waitCap = min(3600, Int(bound * 2) + 120)
        let step = 1
        let resolution = Double(step)
        let fineFor = Int(max(bound, timers.stored(cell.size))) + step + 2
        func since(_ d: Duration) -> Double { seconds(d - start) }
        var confirmedAt: Duration?
        var storedAt: Duration?
        var failedSeen = false
        var pushedAt: Duration?
        var costAtConfirmation = (requests: 0, full: 0, ups: 0)
        var requestTimes: [Duration] = []
        // The most copies for Bob the node held at once (a collected copy is purged from it).
        var mostHeld = 0
        func note() async throws {
            if let node { mostHeld = max(mostHeld, node.store.state.pn.store.entries(forDestination: bob.address).count) }
            let status = try await alice.status(of: hash)
            if status == MessageStatus.failed { failedSeen = true }
            if storedAt == nil, status == MessageStatus.propagated { storedAt = world.elapsed }
            if pushedAt == nil, cell.recipient == .asleepRegistered, !world.pushesWaiting(for: bob).isEmpty {
                pushedAt = world.elapsed
            }
            guard confirmedAt == nil, status == MessageStatus.delivered else { return }
            confirmedAt = world.elapsed
            let requests = world.pathRequests(by: alice, for: bob.address, since: control)
            requestTimes = requests
            costAtConfirmation = (requests.count, world.fullAnnounces(by: alice, since: control),
                                  world.interfaceUps(of: alice) - ups0)
        }
        // Registered and asleep: the extension proves a pushed copy the moment it is pushed.
        var confirmedByPush: Bool?
        var proofsSent = 0
        func observe() async throws {
            try await note()
            guard cell.recipient == .asleepRegistered, cell.size == .tiny, pushedAt != nil, confirmedByPush == nil
            else { return }
            proofsSent = await bob.deliverWaitingPushes().count
            // No virtual time passes: Delivered now follows the pushed copy's proof.
            confirmedByPush = try await alice.status(of: hash) == MessageStatus.delivered
            try await note()
        }
        if fault, cell.transition == .comesBack {
            await world.advance(seconds: 3)
            try await observe()
            world.restore(bob, on: first)
        }
        if fault, cell.transition == .senderComesBack {
            await world.advance(seconds: 3)
            try await observe()
            await world.putBack(alice, onto: first)
        }
        if fault, cell.transition == .flapping || cell.transition == .senderFlapping {
            let senderSide = cell.transition == .senderFlapping
            for second in 0..<60 {
                if second > 0, second % 10 == 0 {
                    let off = (second / 10) % 2 == 0
                    switch (senderSide, off) {
                    case (false, true): world.silence(bob, on: first)
                    case (false, false): world.restore(bob, on: first)
                    case (true, true): await world.take(alice, offOf: first)
                    case (true, false): await world.putBack(alice, onto: first)
                    }
                }
                await world.advance(seconds: 1)
                try await observe()
            }
            if senderSide {
                if alice.connectedInterfaces(on: first).isEmpty { await world.putBack(alice, onto: first) }
            } else {
                world.restore(bob, on: first)
            }
        }

        switch cell.recipient {
        case .online:
            if !fault {
                var series: [(requests: Int, full: Int)] = []
                func sample() {
                    series.append((world.pathRequests(by: alice, for: bob.address, since: control).count,
                                   world.fullAnnounces(by: alice, since: control)))
                }
                sample()
                for _ in 0..<(baselineSeconds(timers) / 5 + 1) {
                    await world.advance(seconds: 5, step: 5)
                    for _ in 0..<5 { sample() }
                }
                await world.shutDown()
                return Measured(series: series)
            }
            let decided = try await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                try await note()
                let status = try await alice.status(of: hash)
                return status == MessageStatus.delivered || status == MessageStatus.failed
            })
            try await note()
            let took = decided ? confirmedAt.map(since) : nil
            let window = confirmedAt.map { seconds($0 - faultAt) } ?? 0
            let (requests, full, ups) = costAtConfirmation
            let media = world.arrivalMedia(of: bob, since: mark)
            await onceWindow()
            let status = try await alice.status(of: hash)
            let rows = try await bob.rows(withBody: text).count
            print("CELL \(description) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) row \(label(status)) failedSeen \(failedSeen) media \(media.map(\.rawValue).sorted()) rows \(rows) requests \(requests) at \(requestTimes.map { Int(since($0)) }) full \(full) ups \(ups) window \(Int(window))")
            check(status == MessageStatus.delivered && !failedSeen, .outcome, description,
                  "alice's row says Delivered and never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
            check(rows == 1, .inbox, description, "bob's chat shows it once: \(rows)")
            let expected: String
            let mediaOK: Bool
            switch cell.transition {
            case .comesBack?, .flapping?, .senderComesBack?, .senderFlapping?:
                expected = "the first or the second (\(first.rawValue), \(second.rawValue))"
                mediaOK = !media.isEmpty && media.isSubset(of: [first, second])
            default:
                expected = "{\(second.rawValue)}"
                mediaOK = media == [second]
            }
            check(mediaOK, .medium, description, "it reached bob's app by \(expected): \(media.map(\.rawValue).sorted())")
            check((took ?? .infinity) - resolution <= bound, .bound, description,
                  "Delivered within \(String(format: "%.1f", bound)) s of the send: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            // Cost guard: against the same cell with no fault.
            let key = "\(first.rawValue)|\(second.rawValue)|\(cell.size.rawValue)"
            var baseline = baselines[key]
            if baseline == nil {
                baseline = try await run(AppTransitionCell(first: first, second: second, transition: .silentRecently,
                                                           recipient: .online, size: cell.size), fault: false)
                if let baseline { baselines[key] = baseline }
            }
            let window7 = referenceWindow(cell)
            if let baseline, let took {
                let base = baseline.at(window)
                let allowed = base.requests + Int(took / window7) + 1
                check(requests <= allowed, .requests, description,
                      "path requests for bob \(requests) ≤ no-fault \(base.requests) over the same \(Int(window)) s + ⌊\(Int(took))/\(String(format: "%.1f", window7))⌋ + 1 (reference's window)")
                let allowedAnnounces = base.full + ups
                check(full <= allowedAnnounces, .announces, description,
                      "full announces \(full) ≤ no-fault \(base.full) over the same \(Int(window)) s + \(ups) of alice's interface ups")
            }
            let gaps = zip(requestTimes.dropFirst(), requestTimes).map { seconds($0 - $1) }
            check(gaps.allSatisfy { $0 + resolution >= window7 }, .spacing, description,
                  "consecutive path requests for bob at least \(String(format: "%.1f", window7)) s apart: gaps \(gaps.map { Int($0) }) at \(requestTimes.map { Int(since($0)) }) s")
            await world.shutDown()
            return nil

        case .asleepRegistered where cell.size == .tiny:
            try await observe()
            var waited = 0
            while pushedAt == nil, waited < waitCap {
                let size = waited < fineFor ? step : max(step, 5)
                await world.advance(seconds: size, step: size)
                waited += size
                try await observe()
            }
            let took = pushedAt.map(since)
            print("CELL \(description) pushed \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) row \(label(try await alice.status(of: hash))) byPush \(String(describing: confirmedByPush)) proofs \(proofsSent)")
            check(pushedAt != nil, .pushed, description, "the hub pushed a packet for bob")
            check((took ?? .infinity) - resolution <= bound, .bound, description,
                  "pushed within \(String(format: "%.1f", bound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            check(confirmedByPush == true, .pushProof, description,
                  "alice's row says Delivered by the extension's proof of the pushed copy, before any retry: \(String(describing: confirmedByPush))")
            // The woken app takes the pushed copy in, with no virtual time passing.
            await bob.pushWake()
            let byPush = try await bob.rows(withBody: text).count
            await onceWindow()
            let rows = try await bob.rows(withBody: text).count
            let status = try await alice.status(of: hash)
            check(byPush == 1, .medium, description, "bob's woken app shows the pushed copy before any time passes: \(byPush)")
            check(rows == 1, .inbox, description, "once: \(rows)")
            check(status == MessageStatus.delivered && !failedSeen, .outcome, description,
                  "alice's row says Delivered, never Not sent: \(label(status)), Not sent seen \(failedSeen)")
            await world.shutDown()
            return nil

        case .asleepRegistered, .asleepUnregistered, .off:
            let node = node!
            let decided = try await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                try await note()
                let status = try await alice.status(of: hash)
                return status == MessageStatus.propagated || status == MessageStatus.delivered || status == MessageStatus.failed
            })
            try await note()
            let took = decided ? storedAt.map(since) : nil
            let storedBound = timers.stored(cell.size)
            let held = node.store.state.pn.store.entries(forDestination: bob.address).count
            let decision = try await alice.status(of: hash)
            print("CELL \(description) stored \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", storedBound)) row \(label(decision)) held \(held)")
            check(took != nil, .stored, description, "alice's row says Stored for pickup: \(label(decision))")
            check((took ?? .infinity) - resolution <= storedBound, .bound, description,
                  "stored within \(String(format: "%.1f", storedBound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            if cell.recipient == .off {
                // Past the delivery copy's last attempt (six opportunistic attempts, five links).
                let watch = Int(6 * (max(timers.retryFirst, timers.retrySecond) + max(timers.establishFirst, timers.establishSecond)
                                     + AppTransitionTimers.pass)) + 60
                await calm(watch, coarse: 60)
                try await note()
                let status = try await alice.status(of: hash)
                let held = node.store.state.pn.store.entries(forDestination: bob.address).count
                check(!failedSeen && status == MessageStatus.propagated, .neverFailed, description,
                      "alice's row still says Stored for pickup and never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
                check(held == 1 && mostHeld == 1, .outcome, description, "stored on the node once: \(held) now, at most \(mostHeld)")
            } else {
                await bob.foreground()
                let collected = try await wait(world, upTo: 900, fineFor: 120, until: {
                    try await bob.rows(withBody: text).count >= 1
                })
                await onceWindow()
                try await note()
                let rows = try await bob.rows(withBody: text)
                let status = try await alice.status(of: hash)
                // A registered Bob's "propagated" push can wake him and collect the copy within the
                // pass that stored it, before the node is sampled: count what he downloaded too.
                let downloads = try await bob.downloadedTransientIds().count
                print("CELL \(description) collected \(collected) rows \(rows.count) arrival \(rows.map(\.arrivalMethod)) row \(label(status)) mostHeld \(mostHeld) downloads \(downloads)")
                check(collected, .collected, description, "bob's chat shows it after he opens the app")
                check(rows.count == 1, .inbox, description, "once: \(rows.count)")
                check(!failedSeen && status != MessageStatus.failed, .neverFailed, description,
                      "alice's row never said Not sent: \(label(status)), Not sent seen \(failedSeen)")
                check(mostHeld <= 1 && downloads <= 1 && max(mostHeld, downloads) == 1, .outcome, description,
                      "stored on the node once: at most \(mostHeld) held at a time, \(downloads) downloaded by bob")
            }
            await world.shutDown()
            return nil
        }
    }

    /// A burst's bound: the largest single-message bound of its sizes, plus each further copy's own
    /// time on the second medium (its `deliver` less the shared pass: 0 on these media).
    static func burstBound(_ burst: AppBurstCell, _ timers: AppTransitionTimers) -> Double {
        let sizes = burst.kind.sizes
        let largest = sizes.map { bound(burst.cell($0), timers) }.max() ?? 0
        return largest + sizes.dropFirst().map { AppTransitionTimers.deliver(burst.second, $0) - AppTransitionTimers.pass }.reduce(0, +)
    }

    /// Run one burst cell: Alice sends every message of the burst at once, right after the
    /// transition. Asserts each row's outcome, Bob's chat once each, the medium, a bound, and the
    /// request guards with no no-fault allowance.
    static func runBurst(_ burst: AppBurstCell) async throws {
        let description = burst.testDescription
        guard only(description) else { return }
        let sizes = burst.kind.sizes
        guard let net = await build(burst.cell(sizes[0])) else { return }
        let (world, alice, bob, timers) = (net.world, net.alice, net.bob, net.timers)
        let first = burst.first, second = burst.second
        let wallStart = ContinuousClock.now
        defer { print("WALL \(description) \(ContinuousClock.now - wallStart)") }
        switch burst.transition {
        case .take: await world.take(alice, offOf: first)
        case .silentRecently: world.silence(bob, on: first)
        default:
            Issue.record("a burst cell crosses take and silentRecently only: \(description)")
            await world.shutDown()
            return
        }
        let mark = world.arrivalMark(of: bob)
        let control = world.controlMark(of: alice)
        let start = world.elapsed
        var texts: [String] = []
        var hashes: [String] = []
        for (index, size) in sizes.enumerated() {
            let text = text(size, from: alice, to: bob, tag: " \(index + 1)")
            texts.append(text)
            hashes.append(try await alice.send(text, to: bob))
        }
        let bound = burstBound(burst, timers)
        let step = 1
        let resolution = Double(step)
        let waitCap = min(3600, Int(bound * 2) + 120)
        var decidedAt: Duration?
        var failedSeen = Set<Int>()
        let decided = try await wait(world, upTo: waitCap, step: step, fineFor: Int(bound) + step + 2, until: {
            var all = true
            for (index, hash) in hashes.enumerated() {
                let status = try await alice.status(of: hash)
                if status == MessageStatus.failed { failedSeen.insert(index) }
                if status != MessageStatus.delivered && status != MessageStatus.failed { all = false }
            }
            if all, decidedAt == nil { decidedAt = world.elapsed }
            return all
        })
        let took = decided ? decidedAt.map { seconds($0 - start) } : nil
        let requestTimes = world.pathRequests(by: alice, for: bob.address, since: control)
            .filter { decidedAt == nil || $0 <= decidedAt! }
        let media = world.arrivalMedia(of: bob, since: mark)
        for _ in 0..<18 { await world.advance(seconds: 5, step: 5) }
        let window = referenceWindow(burst.cell(.tiny))
        var statuses: [String?] = []
        for hash in hashes { statuses.append(try await alice.status(of: hash)) }
        var rows: [Int] = []
        for text in texts { rows.append(try await bob.rows(withBody: text).count) }
        print("CELL \(description) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) rows \(statuses.map(label)) media \(media.map(\.rawValue).sorted()) bob \(rows) requests \(requestTimes.count) at \(requestTimes.map { Int(seconds($0 - start)) })")
        for (index, status) in statuses.enumerated() {
            check(status == MessageStatus.delivered && !failedSeen.contains(index), .outcome, description,
                  "alice's row \(index + 1) (\(sizes[index].label)) says Delivered and never said Not sent: \(label(status))")
        }
        check(rows.allSatisfy { $0 == 1 }, .inbox, description, "bob's chat shows each once: \(rows)")
        check(media == [second], .medium, description, "it reached bob's app by {\(second.rawValue)}: \(media.map(\.rawValue).sorted())")
        check((took ?? .infinity) - resolution <= bound, .bound, description,
              "every row Delivered within \(String(format: "%.1f", bound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
        if let took {
            let allowed = Int((took / window).rounded(.up)) + 1
            check(requestTimes.count <= allowed, .requests, description,
                  "path requests for bob \(requestTimes.count) ≤ ⌈\(String(format: "%.1f", took))/\(String(format: "%.1f", window))⌉ + 1 = \(allowed) (one per window, however many copies ask)")
        }
        let gaps = zip(requestTimes.dropFirst(), requestTimes).map { seconds($0 - $1) }
        check(gaps.allSatisfy { $0 + resolution >= window }, .spacing, description,
              "consecutive path requests for bob at least \(String(format: "%.1f", window)) s apart: gaps \(gaps.map { Int($0) }) at \(requestTimes.map { Int(seconds($0 - start)) }) s")
        await world.shutDown()
    }
}

// MARK: - Suites, one per first medium (so they can run as separate processes)

@MainActor @Suite(.serialized) struct AppTransitionsFromHub {
    @Test(arguments: AppTransitionMatrix.cells(first: .hub))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .hub))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

@MainActor @Suite(.serialized) struct AppTransitionsFromListener {
    @Test(arguments: AppTransitionMatrix.cells(first: .listener))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .listener))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

@MainActor @Suite(.serialized) struct AppTransitionsFromLAN {
    @Test(arguments: AppTransitionMatrix.cells(first: .lan))
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }

    @Test(arguments: AppTransitionMatrix.burstCells(first: .lan))
    func burst(_ cell: AppBurstCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.runBurst(cell) }
    }
}

@MainActor @Suite(.serialized) struct AppTransitionsChangeNetwork {
    @Test(arguments: AppTransitionMatrix.changeNetworkCells())
    func transition(_ cell: AppTransitionCell) async throws {
        try await withMainSerialExecutor { try await AppTransitionScenario.run(cell) }
    }
}

@MainActor @Suite struct AppInterfaceTransitionMatrixTests {
    /// The header table is the one these parameter lists generate.
    @Test func theHeaderTableIsTheMatrix() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        let begin = try #require(lines.firstIndex(of: "// MATRIX-BEGIN"))
        let end = try #require(lines.firstIndex(of: "// MATRIX-END"))
        let inFile = lines[(begin + 1)..<end].map { $0.hasPrefix("// ") ? String($0.dropFirst(3)) : String($0.dropFirst(2)) }
        let generated = AppTransitionMatrix.table()
        if inFile != generated {
            print("MATRIX-TABLE-BEGIN")
            for line in generated { print(line.isEmpty ? "//" : "// " + line) }
            print("MATRIX-TABLE-END")
        }
        #expect(inFile == generated, "the header table is stale: paste the MATRIX-TABLE block printed above")
    }
}
