import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
import ReTiCATransport
@testable import ReTiCAMsgrCore

/// What the slow-reduce trace records: the actions whose reduce took at least the threshold, named
/// by case path, with the routing table sizes; nothing for a fast one.
@Suite struct SlowReduceTraceTests {
    @MainActor @Test func aSlowReduceIsRecordedWithItsCasePathAndTableSizes() {
        let lines = LockIsolated<[String]>([])
        let trace = SlowReduceTrace(threshold: .milliseconds(10), write: { line in lines.withValue { $0.append(line) } }) {
            Reduce<AppFeature.State, AppFeature.Action> { _, action in
                if case .foregrounded = action { Thread.sleep(forTimeInterval: 0.03) }
                return .none
            }
        }
        var state = AppFeature.State(identity: Identity())
        state.node.client.endpoint.transport.learned[Data(repeating: 1, count: 16)] =
            LearnedDestination(identity: Identity(), appData: nil, interfaceID: DefaultNode.entry.interfaceID,
                               hops: 1, nextHop: nil, announceEmitted: 1, learnedAt: Date())

        _ = trace._reduce(into: &state, action: .backgrounded)
        #expect(lines.value.isEmpty)

        _ = trace._reduce(into: &state, action: .foregrounded)
        #expect(lines.value.count == 1)
        let line = lines.value.first ?? ""
        #expect(line.hasPrefix("slowReduce ms="))
        #expect(line.contains(" action=foregrounded learned=1 known=0 announceCache=0 peers=0 identities=0"))
    }

    @Test func theLabelIsTheNestedCasePathWithoutPayloads() {
        let hub = DefaultNode.entry.interfaceID
        let nested = AppFeature.Action.node(.client(.endpoint(.transport(.received(hub, Data([1, 2, 3]))))))
        #expect(SlowReduceTrace<EmptyReducer<AppFeature.State, AppFeature.Action>>.label(nested)
                == "node.client.endpoint.transport.received")
        #expect(SlowReduceTrace<EmptyReducer<AppFeature.State, AppFeature.Action>>.label(AppFeature.Action.onLaunch)
                == "onLaunch")
    }
}
