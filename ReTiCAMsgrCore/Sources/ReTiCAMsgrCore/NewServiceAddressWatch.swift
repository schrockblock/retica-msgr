import ComposableArchitecture

/// Runs `base`, then sends `.watchPeers` for any service address (propagation node, static peer,
/// push hub) the action added. A `.node` action is passed straight through: settings never change on
/// node traffic, which is most of the actions (every announce, packet and tick), so the addresses are
/// not read twice for each of those.
///
/// `base` runs through `_reduce`, as TCA's own reducer operators run theirs (`reduce(into:action:)`
/// is deprecated for callers).
struct NewServiceAddressWatch<Base: Reducer<AppFeature.State, AppFeature.Action>>: Reducer {
    let base: Base

    func reduce(into state: inout AppFeature.State, action: AppFeature.Action) -> Effect<AppFeature.Action> {
        if case .node = action { return base._reduce(into: &state, action: action) }
        let before = WorkingSetBuilder.serviceAddresses(state)
        let effect = base._reduce(into: &state, action: action)
        let added = WorkingSetBuilder.serviceAddresses(state).subtracting(before).subtracting(state.peersOfInterest)
        return added.isEmpty ? effect : .merge(effect, .send(.watchPeers(added)))
    }
}

extension Reducer<AppFeature.State, AppFeature.Action> {
    /// See `NewServiceAddressWatch`.
    func watchingNewServiceAddresses() -> NewServiceAddressWatch<Self> {
        NewServiceAddressWatch(base: self)
    }
}
