import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCANode
@testable import ReTiCAMsgrCore

// Files over 1 MB between two ReTiCAMsgr phones. The app deliberately raises reference's 1 MB
// delivery limit (`AppDeliveryLimit`) so original-quality images can be exchanged; a message over
// the recipient's limit is refused and the sender sees it rejected.

/// Bytes that bzip2 cannot shrink (a xorshift stream), so the transfer really carries `count` bytes.
private func incompressible(_ count: Int) -> Data {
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

@MainActor
@Suite(.serialized)
struct AppSizeScenarioTests {
    /// `bobLimitKB`: a limit over Bob's app's own; nil (the default), the app's init sets it.
    private func twoPhones(bobLimitKB: UInt64? = nil) async -> (AppWorld, Phone, Phone, NodeHost) {
        let world = AppWorld()
        let alice = world.phone("alice", periodicSync: false)
        let bob = world.phone("bob", periodicSync: false, deliveryLimitKB: bobLimitKB)
        let node = world.propagationNode()
        let hub = world.hub()
        await hub.start()
        await node.start()
        await alice.launch()
        await bob.launch()
        return (world, alice, bob, node)
    }

    /// The app's own limit is the owner's 64 MB, set on the node the app builds.
    @Test func theAppRaisesItsDeliveryLimitTo64MB() {
        #expect(AppDeliveryLimit.kilobytes == 65_536)
        let state = AppFeature.State(identity: Identity())
        #expect(state.node.client.deliveryTransferLimitKB == 65_536)
    }

    /// Alice sends Bob a 1.5 MB file while both are online. It is delivered, Bob has it once, and
    /// its file is on his phone. (Reference's limit would refuse it.)
    @Test(.comprehensive, .tags(.comprehensive)) func aFileOver1MBBetweenReTiCAMsgrPhonesIsDeliveredAndShownOnce() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, node) = await twoPhones()
            await alice.openChat(with: bob)
            let payload = incompressible(1_500_000)
            await alice.attach(payload, kind: AttachmentKind.file, name: "big.bin")
            let hash = try await alice.send("a big file", to: bob)

            _ = try await world.advance(upTo: 1800, step: 5) { try await alice.status(of: hash) != MessageStatus.sending }
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            try await world.run(until: { try await !bob.rows(with: alice).isEmpty })
            let atBob = try await bob.rows(with: alice)
            #expect(atBob.map(\.body) == ["a big file"])
            // Direct over a link, not through the propagation node.
            #expect(atBob.map(\.arrivalMethod) == [ArrivalMethod.direct])
            let sent = try await alice.rows(with: bob).first { $0.messageHash == hash }
            #expect(sent?.sentViaPropagation != true)
            #expect(node.store.state.pn.store.entries(forDestination: bob.address).isEmpty,
                    "the node holds a copy of a file Bob received directly")
            let paths = try await bob.attachmentPaths(of: atBob)
            #expect(paths.count == 1)
            if let path = paths.first {
                #expect(!path.isEmpty && bob.attachmentStore.exists(path), "the file is missing on Bob's phone")
                let bytes = try? Data(contentsOf: bob.attachmentStore.url(forRelativePath: path))
                #expect(bytes == payload)
            }

            await world.advance(seconds: 60, step: 5)
            #expect(try await alice.status(of: hash) == MessageStatus.delivered)
            #expect(try await bob.rows(with: alice) == atBob)
            await world.shutDown()
        }
    }

    /// Guard: a message over the recipient's limit is refused. Bob's phone is set to a 1 000 KB
    /// limit (a 64 MB message is too slow for the harness; the limit is the same value in the app),
    /// so Alice's 1.5 MB file is rejected, and Bob has nothing.
    @Test(.comprehensive, .tags(.comprehensive)) func aFileOverTheRecipientsLimitIsRejectedAndNeverShown() async throws {
        try await withMainSerialExecutor {
            let (world, alice, bob, _) = await twoPhones(bobLimitKB: 1000)
            await alice.openChat(with: bob)
            await alice.attach(incompressible(1_500_000), kind: AttachmentKind.file, name: "big.bin")
            let hash = try await alice.send("too big", to: bob)

            _ = try await world.advance(upTo: 1800, step: 5) { try await alice.status(of: hash) != MessageStatus.sending }
            #expect(try await alice.status(of: hash) == MessageStatus.failed)
            let row = try await alice.rows(with: bob).first { $0.messageHash == hash }
            #expect(row?.failureReason == FailureReason.rejected)
            await world.advance(seconds: 60, step: 5)
            #expect(try await bob.rows(with: alice).isEmpty)
            await world.shutDown()
        }
    }
}
