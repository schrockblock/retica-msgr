import Foundation
import ComposableArchitecture

/// Records, in the send trace, every action whose reduce held the main thread for at least
/// `threshold`, with the sizes of the routing tables at that moment: a stall the user felt can then
/// be matched to the action that caused it, and the cost of one announce against a 33 000-entry
/// path table can be read off a real device instead of estimated (2026-11-18).
///
/// Wraps the live `AppFeature` where the store is built. It times only the reduce itself, which is
/// where the state's copy-on-write costs land, not the view update that follows. A nil `fileURL`
/// makes it inert.
public struct SlowReduceTrace<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
    public static var defaultThreshold: Duration { .milliseconds(8) }

    private let base: Base
    private let threshold: Duration
    private let write: (@Sendable (String) -> Void)?
    private let clock = ContinuousClock()

    public init(threshold: Duration = Self.defaultThreshold, fileURL: URL?,
                @ReducerBuilder<AppFeature.State, AppFeature.Action> _ base: () -> Base) {
        var write: (@Sendable (String) -> Void)?
        if let fileURL {
            let sink = SendTraceSink(url: fileURL)
            write = { sink.write($0) }
        }
        self.init(threshold: threshold, write: write, base)
    }

    init(threshold: Duration = Self.defaultThreshold, write: (@Sendable (String) -> Void)?,
         @ReducerBuilder<AppFeature.State, AppFeature.Action> _ base: () -> Base) {
        self.base = base()
        self.threshold = threshold
        self.write = write
    }

    public func reduce(into state: inout AppFeature.State, action: AppFeature.Action) -> Effect<AppFeature.Action> {
        guard let write else { return base._reduce(into: &state, action: action) }
        let start = clock.now
        let effect = base._reduce(into: &state, action: action)
        let took = start.duration(to: clock.now)
        guard took >= threshold else { return effect }
        write(Self.line(took: took, action: action, state: state))
        return effect
    }

    static func line(took: Duration, action: AppFeature.Action, state: AppFeature.State) -> String {
        let transport = state.node.client.endpoint.transport
        let millis = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
        return "slowReduce ms=\(String(format: "%.1f", millis)) action=\(label(action)) "
            + "learned=\(transport.learned.count) known=\(transport.knownDestinations.count) "
            + "announceCache=\(transport.announceCache.count) peers=\(state.node.client.learnedPeers.count) "
            + "identities=\(state.node.client.router.knownIdentities.count)"
    }

    /// The action's case path, e.g. `node.client.endpoint.transport.received`, without payloads: an
    /// announce's bytes have no place in a trace line.
    static func label(_ value: Any, depth: Int = 0) -> String {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .enum else { return String(describing: type(of: value)) }
        guard let child = mirror.children.first, let name = child.label else { return "\(value)" }
        guard depth < 8, Mirror(reflecting: child.value).displayStyle == .enum else { return name }
        return name + "." + label(child.value, depth: depth + 1)
    }
}
