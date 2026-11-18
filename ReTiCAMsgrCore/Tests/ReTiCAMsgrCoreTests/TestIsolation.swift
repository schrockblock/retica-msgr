import ComposableArchitecture
import Foundation
@testable import ReTiCAMsgrCore

/// One test's own process memory (`@Shared(.inMemory)`), for its state and its store alike.
///
/// `refreshBadge` writes the shared unread counts at the end of many effects. With the default,
/// process-wide storage an effect a test left running wrote into the NEXT test's store, which
/// recorded it as an unasserted change (seen 2026-11-18: `closeConversationClearsReactions` failed
/// on another test's count). Build the state with `make` inside `state(_:)`, and give the store
/// the same storage in its dependencies with `apply(to:)`.
struct TestMemory {
    let storage = InMemoryStorage()

    /// Runs `make` (an `AppFeature.State` initialiser, say) with this storage as the in-memory
    /// default, so the `@Shared(.inMemory)` values it creates live here.
    func state<T>(_ make: () -> T) -> T {
        withDependencies { $0.defaultInMemoryStorage = storage } operation: { make() }
    }

    /// Points the store's effects at the same storage.
    func apply(to values: inout DependencyValues) {
        values.defaultInMemoryStorage = storage
    }
}
