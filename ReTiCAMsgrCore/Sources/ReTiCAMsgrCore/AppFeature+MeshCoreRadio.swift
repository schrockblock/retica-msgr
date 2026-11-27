import Foundation
import ComposableArchitecture
import ReTiCAInterfaces
import ReTiCAMeshCoreLive
import ReTiCANode

/// What a MeshCore slot was built for (spec 2026-11-07 §6, lane D). Decides whether the slot must
/// restart, instead of `config ==`: the reducer never sees the key, and retired keys change without
/// needing a restart. Only a different `radio` replaces the slot; a new `keyGeneration` on the same
/// radio stops and restarts the existing one, so its limiter budgets and stamps, packet ID, dedupe
/// keys and `BIND` stamp carry over.
public struct MeshCoreSlotIdentity: Equatable, Sendable {
    public var radio: UUID
    public var keyGeneration: Int

    public init(radio: UUID, keyGeneration: Int) {
        self.radio = radio
        self.keyGeneration = keyGeneration
    }
}

/// A MeshCore slot stop in flight. The slot was sent `.stop` (or `.removeChannel` first, on a
/// turn-off) and is kept, restarted or replaced only at its `.radioOffline`.
public struct MeshCoreSlotSwap: Equatable, Sendable {
    /// What the slot should be once the old one is down (nil: no radio).
    public var next: MeshCoreSlotIdentity?
    /// Start `next` once it's in place. A going-true sync after a Disconnect clears it, so the
    /// radio stays stopped until the next Connect.
    public var startNext: Bool
    /// A turn-off's `.removeChannel` hasn't answered yet. The `.stop` follows its
    /// `.channelRemoved`, so the driver sees `removeChannel` then `stop`, never a stop and restart
    /// while the removal is in flight.
    public var removingChannel: Bool

    public init(next: MeshCoreSlotIdentity?, startNext: Bool, removingChannel: Bool) {
        self.next = next
        self.startNext = startNext
        self.removingChannel = removingChannel
    }
}

extension AppFeature.State {
    /// What the MeshCore slot should be built for: the chosen radio and the current key generation
    /// while `meshCoreWillDial`, else nil. `syncMeshCoreSlot` acts on a slot whose identity differs
    /// from this (its rule 2).
    var meshCoreWantedIdentity: MeshCoreSlotIdentity? {
        guard meshCoreWillDial, let radio = meshCoreRadioUUID else { return nil }
        return MeshCoreSlotIdentity(radio: radio, keyGeneration: meshCoreKeyGeneration)
    }
}

/// `.node(.client(.endpoint(.meshCore(action))))`.
private func meshCore(_ action: MeshCoreEndpoint.Action) -> Effect<AppFeature.Action> {
    .send(.node(.client(.endpoint(.meshCore(action)))))
}

/// Makes the MeshCore slot follow `meshCoreWillDial` (setting on, radio chosen, key present, gate
/// open) and the key generation. Called from `syncEndpointNodes` (Connect, foreground, push wake,
/// launch, node edits) and from the turn-off binding; the caller runs the returned effect before
/// any dial. First matching rule wins.
func syncMeshCoreSlot(_ state: inout AppFeature.State) -> Effect<AppFeature.Action> {
    // Read presence again on every sync, so a foreground recovers a key that was `.unreadable`
    // while the device was locked.
    @Dependency(\.meshCoreKeyStore) var keyStore
    state.meshCoreKeyPresence = keyStore.presence()
    // Read the @Shared settings into locals first: mutating `state.node…` while reading a shared
    // value in the same statement is an exclusive-access violation.
    let radio = state.meshCoreRadioUUID
    // 0. On, with a radio, but the key didn't read as present (a Keychain error, or `.absent`, which
    // no user action produces: a key change replaces the item under the store's lock). That is not a
    // turn-off, so it must not remove our channel (only turning MeshCore off does, plan Contract
    // issue 4) or stop a running radio, which already holds the key it read at its start. Leave the
    // slot and any swap as they are; the next sync that reads the key acts as usual.
    if state.meshCoreAvailable, state.meshCoreEnabled, radio != nil, state.meshCoreKeyPresence != .present {
        return .none
    }
    let wanted = state.meshCoreWantedIdentity

    // 1. A stop (or removal) is already in flight: only retarget what follows it. Another `.stop`
    // or a `.start` now would race it. A removal keeps going; its `.channelRemoved` sends the stop.
    if state.meshCoreSwap != nil {
        state.meshCoreSwap?.next = wanted
        state.meshCoreSwap?.startNext = true
        return .none
    }
    // 2. Nothing to change.
    guard state.meshCoreSlotIdentity != wanted else { return .none }

    let slot = state.node.client.endpoint.meshCore
    // 3. No slot, or one with nothing running (never started, or stopped and its `driver.stop()`
    // returned): act now.
    if slot == nil || slot?.interface.isIdle == true {
        if wanted == nil, slot != nil, !state.meshCoreChannelKnownAbsent {
            // An idle slot can't reach the radio, so our channel stays on it (unless it never got
            // there: see `meshCoreChannelKnownAbsent`).
            state.meshCoreStatus.channelLeftOnRadio = true
        }
        if slot != nil, let wanted, wanted.radio == state.meshCoreSlotIdentity?.radio {
            // An idle slot whose key changed: restart it as it is.
            keepMeshCoreSlot(&state, wanted)
            return meshCore(.start)
        }
        return installMeshCoreSlot(&state, wanted, start: true)
    }
    // An `.unavailable` slot (a policy failure, Bluetooth off) is neither idle nor online: rules 5
    // and 6 send it `.stop`, and its offline completes the swap.
    let online = slot?.interface.isOnline == true
    if wanted == nil, online {
        // 4. Turned off with the radio reachable: clear our channel from it first, then stop.
        state.meshCoreSwap = MeshCoreSlotSwap(next: nil, startNext: true, removingChannel: true)
        return meshCore(.removeChannel)
    }
    if wanted == nil, !state.meshCoreChannelKnownAbsent {
        // 5. Turned off while the radio isn't online: the channel can't be removed. Not claimed
        // when the last attempt found no free slot or old firmware: nothing was written.
        state.meshCoreStatus.channelLeftOnRadio = true
    }
    // 5 and 6. Stop, and finish at `.radioOffline`. A key change never removes the channel.
    state.meshCoreSwap = MeshCoreSlotSwap(next: wanted, startNext: true, removingChannel: false)
    return meshCore(.stop)
}

/// At `.radioOffline`: completes a pending swap once the old slot is idle. A slot NOT idle at its
/// offline has a restart queued (Connect's `.endpoint(.start)` reached it mid-stop), so stop it
/// again and finish at the next offline (Contract 3: only an idle slot is dropped or restarted).
func finishMeshCoreSwap(_ state: inout AppFeature.State) -> Effect<AppFeature.Action> {
    guard let swap = state.meshCoreSwap else { return .none }
    // A drop during a removal: the interface holds any stop until the removal answers, and
    // `.channelRemoved` sends the stop.
    guard !swap.removingChannel else { return .none }
    if let slot = state.node.client.endpoint.meshCore, !slot.interface.isIdle {
        return meshCore(.stop)
    }
    state.meshCoreSwap = nil
    let effect: Effect<AppFeature.Action>
    if state.node.client.endpoint.meshCore != nil, let next = swap.next,
       next.radio == state.meshCoreSlotIdentity?.radio {
        // A key change, or turned back on during a removal: keep the slot. The wrapper reads the
        // new key at `driver.start`.
        keepMeshCoreSlot(&state, next)
        effect = swap.startNext ? meshCore(.start) : .none
    } else {
        effect = installMeshCoreSlot(&state, swap.next, start: swap.startNext)
    }
    // The old radio's drop may have emptied `connectedInterfaces`; a radio starting now is a dial in
    // progress, so show Connecting… Not after a Disconnect (`startNext` false).
    if swap.startNext, swap.next != nil, state.connectedInterfaces.isEmpty {
        state.connection = .connecting
    }
    return effect
}

/// Keeps the existing slot for `identity` (same radio). Resets the per-radio status as an install
/// does, keeping the counters: the slot is about to run again, so a turn-off's "removed" or "left on
/// the radio" no longer describes it (ruling F13). Both keep-slot paths restart for a new key (or a
/// turn-on), which may succeed where the old one failed, so a policy failure no longer holds
/// re-dials back (ruling F18).
private func keepMeshCoreSlot(_ state: inout AppFeature.State, _ identity: MeshCoreSlotIdentity) {
    state.meshCoreSlotIdentity = identity
    state.meshCorePolicyFailed = false
    state.meshCoreChannelKnownAbsent = false
    let live = state.node.client.endpoint.meshCore.map { MeshCoreStatus.Counters($0.counters) }
        ?? MeshCoreStatus.Counters()
    state.meshCoreStatus = MeshCoreStatus(counters: state.meshCoreRetiredCounters + live)
}

/// Replaces the MeshCore slot (no slot, a different radio, or nil). Callers guarantee the current
/// slot is absent or idle. The old slot's counters are carried. The state's config never holds the
/// key: the driver wrapper fills it at `driver.start`.
func installMeshCoreSlot(_ state: inout AppFeature.State, _ identity: MeshCoreSlotIdentity?,
                         start: Bool) -> Effect<AppFeature.Action> {
    let relayEnabled = state.relayEnabled
    let oldID = state.node.client.endpoint.meshCore?.interfaceID
    if let old = state.node.client.endpoint.meshCore {
        state.meshCoreRetiredCounters += MeshCoreStatus.Counters(old.counters)
    }
    state.node.client.endpoint.meshCore = identity.map {
        MeshCoreEndpoint.State(config: MeshCoreDriverConfig(radio: $0.radio, channelSecret: Data(),
                                                            canRoute: relayEnabled),
                               profile: .meshCore(params: nil))
    }
    state.meshCoreSlotIdentity = identity
    // A different radio (or key) may succeed where a policy failure stopped the old one.
    if identity != nil {
        state.meshCorePolicyFailed = false
        state.meshCoreChannelKnownAbsent = false
    }
    // A turn-off's outcome stays visible while there's no slot; a new slot clears it.
    let keepRecord = identity == nil
    state.meshCoreStatus = MeshCoreStatus(
        channelLeftOnRadio: keepRecord && state.meshCoreStatus.channelLeftOnRadio,
        channelRemoved: keepRecord && state.meshCoreStatus.channelRemoved,
        counters: state.meshCoreRetiredCounters)
    let removed = radioSlotRemoved(old: oldID, new: state.node.client.endpoint.meshCore?.interfaceID)
    guard identity != nil, start else { return removed }
    return .concatenate(removed, meshCore(.start))
}

/// The MeshCore slot's app-side arms: turn-off acts at once, the delegates into `meshCoreStatus`
/// (as `MeshtasticRadioReducer` does), swap completion at `.radioOffline`, the turn-off's channel
/// removal, and recording a policy failure. The counters are refreshed on EVERY MeshCore action
/// (they change with each datagram, and no delegate reports them). Composed into `AppFeature.body`
/// after `MeshtasticRadioReducer`. `.retiredChannelsCleared` is ignored here: the driver wrapper
/// handles it (lane D Contract issue 2).
struct MeshCoreRadioReducer: Reducer {
    /// `\.meshCoreEnabled` as a read-only key path. A binding's key path compares equal to it, but
    /// forming it doesn't touch the `@Shared` property's deprecated setter, as the writable key path
    /// in `case .binding(\.meshCoreEnabled)` does.
    private static var meshCoreEnabledKeyPath: KeyPath<AppFeature.State, Bool> { \.meshCoreEnabled }

    var body: some ReducerOf<AppFeature> {
        Reduce { state, action in
            let effect = reduceArms(&state, action)
            if case .node(.client(.endpoint(.meshCore))) = action {
                let live = state.node.client.endpoint.meshCore.map { MeshCoreStatus.Counters($0.counters) }
                    ?? MeshCoreStatus.Counters()
                let total = state.meshCoreRetiredCounters + live
                if state.meshCoreStatus.counters != total {
                    state.meshCoreStatus.counters = total
                }
            }
            return effect
        }
    }

    private func reduceArms(_ state: inout AppFeature.State, _ action: AppFeature.Action) -> Effect<AppFeature.Action> {
        switch action {
        case let .binding(binding) where binding.keyPath == Self.meshCoreEnabledKeyPath:
            // Turn-off acts at once (otherwise toggle-off, Disconnect, Connect would never sync
            // with the radio connected). Turning on waits for Connect, except while a swap is in
            // flight: that swap is already replacing the slot and would otherwise end with
            // `next` nil and the feature on.
            let enabled = state.meshCoreEnabled
            guard !enabled || state.meshCoreSwap != nil else { return .none }
            let effect = syncMeshCoreSlot(&state)
            if enabled, state.connection == .disconnected {
                // After a Disconnect, turning on still doesn't start a radio without a Connect.
                state.meshCoreSwap?.startNext = false
            }
            return effect

        case let .node(.client(.endpoint(.meshCore(.delegate(.channelRemoved(ok)))))):
            state.meshCoreStatus.channelLeftOnRadio = !ok
            state.meshCoreStatus.channelRemoved = ok
            guard state.meshCoreSwap?.removingChannel == true else { return .none }
            state.meshCoreSwap?.removingChannel = false
            return meshCore(.stop)

        case let .node(.client(.endpoint(.meshCore(.delegate(.radioOnline(_, params)))))):
            // The radio's name, firmware code and our channel slot come from the live driver's
            // details sink, recorded before it yielded `.connected`. Never the key.
            @Dependency(\.meshCoreRadioDetails) var radioDetails
            let details = radioDetails()
            state.meshCoreStatus.online = true
            state.meshCoreStatus.params = params.map(MeshCoreStatus.LoRaParams.init)
            state.meshCoreStatus.radioName = details?.name
            state.meshCoreStatus.firmwareCode = details?.firmwareCode
            state.meshCoreStatus.channelSlot = details?.channelSlot
            state.meshCoreStatus.offlineReason = nil
            state.meshCoreStatus.adapterUnavailable = nil
            // Online means our channel is in a slot on the radio.
            state.meshCoreChannelKnownAbsent = false
            return .none

        case let .node(.client(.endpoint(.meshCore(.delegate(.radioOffline(reason)))))):
            // Status first: a finishing swap installs or keeps a slot, which resets the status.
            state.meshCoreStatus.online = false
            state.meshCoreStatus.offlineReason = reason
            return finishMeshCoreSwap(&state)

        case let .node(.client(.endpoint(.meshCore(.delegate(.adapterUnavailable(cause)))))):
            state.meshCoreStatus.online = false
            state.meshCoreStatus.adapterUnavailable = cause
            // No free slot, old firmware or a refused channel write: the live adapter has
            // released the radio, and only the user can fix it, so re-dials stop until Connect
            // or a new radio or key. Other causes ("radio not found", a missing text) may clear
            // on their own and keep being re-dialled.
            guard case let .other(text?) = cause, MeshCoreLiveMessage.isPolicyFailure(text) else {
                return .none
            }
            state.meshCorePolicyFailed = true
            // No free slot means the radio doesn't hold our key (the policy uses our slot when it
            // finds one), and old firmware never gets a channel written. A refused or misplaced
            // write may have left something, so it keeps the turn-off's "left on the radio" claim.
            state.meshCoreChannelKnownAbsent = text == MeshCoreLiveMessage.noFreeSlot
                || text == MeshCoreLiveMessage.firmwareTooOld
            // Amendment A10: "Connecting…" only while something will dial. With nothing up and
            // nothing else dialing, this radio was the only dial, and it won't retry until
            // Connect, so show Disconnected and its Connect button. (A Meshtastic or other
            // MeshCore `.unavailable` keeps Connecting…: the next re-dial restarts it.)
            if state.connectedInterfaces.isEmpty, !state.somethingWillDial {
                state.connection = .disconnected
            }
            return .none

        default:
            return .none
        }
    }
}
