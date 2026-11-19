import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
import Sharing
import SQLiteData
import ReTiCAInterfaces
import ReTiCANode
import ReTiCATransport
import ReTiCAPush
@testable import ReTiCAMsgrCore

// The propagation sync state the library reports is stored as reported and described in Settings.
// The app never resets it itself. Each test names its mutation.

private typealias PState = LXMFRouter.PropagationTransferState

@MainActor
private func freshStore(date: LockIsolated<Date> = LockIsolated(Date(timeIntervalSince1970: 1700000000)))
    throws -> TestStoreOf<AppFeature>
{
    var initial = AppFeature.State(identity: Identity())
    initial.autoInterfaceAvailable = false
    initial.connection = .connected
    let db = try AppDatabase.makeInMemory()
    let store = TestStore(initialState: initial) { AppFeature() } withDependencies: {
        $0.badge = .ignored
        $0.defaultDatabase = db
        $0.attachmentStore = AttachmentStore.testValue
        $0.localNotifications = .recording(into: LockIsolated([]), removed: LockIsolated([]))
        $0.date = DateGenerator { date.value }
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.uuid = .incrementing
        $0.continuousClock = TestClock()
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } }, send: { _, _ in }, close: { _ in }, stop: { })
        $0.bleDriver = BLEDriver(start: { _ in AsyncStream { _ in } }, readIdentity: { _ in }, openChannel: { _ in },
                                 send: { _, _ in }, closeChannel: { _ in }, stop: { })
        $0.pushPlatform = PushPlatform(requestAuthorization: { true }, registerForRemoteNotifications: {},
                                       unregisterForRemoteNotifications: {})
    }
    store.exhaustivity = .off
    return store
}

private func report(_ s: PState, _ n: Int? = nil) -> AppFeature.Action {
    .node(.client(.delegate(.propagationTransferStateChanged(s, lastResult: n))))
}

@Suite("Propagation sync state")
struct PropagationSyncStateTests {
    @Test("every reported state and result is stored as reported") @MainActor
    func storesReport() async throws {
        let store = try freshStore()
        let all: [PState] = [.idle, .pathRequested, .linkEstablishing, .linkEstablished, .requestSent, .receiving,
                             .responseReceived, .complete, .noPath, .linkFailed, .transferFailed,
                             .noIdentityReceived, .noAccess, .failed]
        for (i, s) in all.enumerated() {
            await store.send(report(s, i))
            #expect(store.state.propagationSyncState == s)
            #expect(store.state.propagationSyncLastResult == i)
        }
        await store.send(report(.noAccess, nil))
        #expect(store.state.propagationSyncLastResult == nil)
    }

    @Test("the text for each state is the exact copy; in-progress states have none")
    func text() {
        #expect(PropagationSyncText.describe(.noAccess, lastResult: nil)
                == "This propagation node only serves approved users. Ask its operator to add your address.")
        #expect(PropagationSyncText.describe(.noIdentityReceived, lastResult: nil)
                == "The propagation node did not receive your identity. Try syncing again.")
        #expect(PropagationSyncText.describe(.noPath, lastResult: nil) == "Couldn't find a route to the propagation node.")
        #expect(PropagationSyncText.describe(.linkFailed, lastResult: nil) == "Couldn't connect to the propagation node.")
        #expect(PropagationSyncText.describe(.transferFailed, lastResult: nil)
                == "The download from the propagation node was interrupted.")
        #expect(PropagationSyncText.describe(.complete, lastResult: 5) == "Last sync: 5 new messages.")
        #expect(PropagationSyncText.describe(.complete, lastResult: 1) == "Last sync: 1 new message.")
        #expect(PropagationSyncText.describe(.complete, lastResult: 0) == "Last sync: 0 new messages.")
        for s in [PState.idle, .pathRequested, .linkEstablishing, .linkEstablished, .requestSent, .receiving,
                  .responseReceived, .failed] {
            #expect(PropagationSyncText.describe(s, lastResult: 3) == nil)
        }
    }

    @Test("syncTapped and foregrounding leave a reported state unchanged") @MainActor
    func appNeverResets() async throws {
        let store = try freshStore()
        await store.send(report(.noAccess, nil))
        await store.send(.syncTapped)
        #expect(store.state.propagationSyncState == .noAccess)
        await store.send(.foregrounded)
        #expect(store.state.propagationSyncState == .noAccess)
        await store.send(.backgrounded)
        #expect(store.state.propagationSyncState == .noAccess)
        await store.send(report(.complete, 2))
        #expect(store.state.propagationSyncState == .complete)
        #expect(store.state.propagationSyncLastResult == 2)
        await store.send(.syncTapped)
        #expect(store.state.propagationSyncState == .complete)
        #expect(store.state.propagationSyncLastResult == 2)
        await store.skipReceivedActions()
    }

    @Test("a completed sync is latched: its time, and the last one that brought mail") @MainActor
    func latchesCompletedSyncs() async throws {
        let date = LockIsolated(Date(timeIntervalSince1970: 1700000000))
        let store = try freshStore(date: date)
        let t0 = date.value
        await store.send(report(.requestSent))
        #expect(store.state.lastSyncCompletedAt == nil)
        await store.send(report(.complete, 0))
        #expect(store.state.lastSyncCompletedAt == t0)
        #expect(store.state.lastMailSync == nil, "an empty sync is not mail")
        // A later sync with mail: both move to its time.
        date.withValue { $0.addTimeInterval(300) }
        let t1 = date.value
        await store.send(report(.complete, 2))
        #expect(store.state.lastSyncCompletedAt == t1, "a second completion did not move the latch")
        #expect(store.state.lastMailSync == AppFeature.State.MailSync(at: t1, count: 2))
        // The library going back to idle (a later link to the node closed) and a failure keep
        // both; a later EMPTY sync moves the last sync but not the last mail.
        await store.send(report(.idle))
        await store.send(report(.transferFailed))
        #expect(store.state.lastSyncCompletedAt == t1)
        date.withValue { $0.addTimeInterval(300) }
        let t2 = date.value
        await store.send(report(.complete, 0))
        #expect(store.state.lastSyncCompletedAt == t2)
        #expect(store.state.lastMailSync == AppFeature.State.MailSync(at: t1, count: 2), "an empty sync moved the last mail")
    }

    @Test("a time on another day than now carries its date: today, yesterday, across midnight")
    func latchedTextCarriesTheDateWhenNotToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        func at(_ day: Int, _ hour: Int, _ minute: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute)))
        }
        let time: (Date) -> String = { "T\(calendar.component(.hour, from: $0)):\(calendar.component(.minute, from: $0))" }
        let dated: (Date) -> String = { "D\(calendar.component(.day, from: $0)) " + time($0) }
        func describe(sync: Date, mail: Date?, now: Date) -> String? {
            PropagationSyncText.describe(.idle, lastResult: nil, lastSyncAt: sync,
                                         lastMail: mail.map { .init(at: $0, count: 2) },
                                         now: now, calendar: calendar, time: time, dateAndTime: dated)
        }
        // Today: times only.
        #expect(try describe(sync: at(18, 9, 20), mail: at(18, 9, 0), now: at(18, 12, 0))
                == "Last sync at T9:20. Last new mail at T9:0: 2 messages.")
        // Mail yesterday, sync today: the mail carries its date.
        #expect(try describe(sync: at(18, 9, 20), mail: at(17, 9, 0), now: at(18, 12, 0))
                == "Last sync at T9:20. Last new mail at D17 T9:0: 2 messages.")
        // Across midnight: both 23:50 last night, read at 00:10.
        #expect(try describe(sync: at(17, 23, 55), mail: at(17, 23, 50), now: at(18, 0, 10))
                == "Last sync at D17 T23:55. Last new mail at D17 T23:50: 2 messages.")
        // The same two at 23:59 the same night: times only.
        #expect(try describe(sync: at(17, 23, 55), mail: at(17, 23, 50), now: at(17, 23, 59))
                == "Last sync at T23:55. Last new mail at T23:50: 2 messages.")
    }

    @Test("with a latched sync the text says when; failures and in-progress states as before")
    func latchedText() {
        let t1 = Date(timeIntervalSince1970: 1000), t2 = Date(timeIntervalSince1970: 2000)
        let time: (Date) -> String = { $0 == t1 ? "09:00" : "09:20" }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        func describe(_ s: PState, _ mail: AppFeature.State.MailSync?) -> String? {
            PropagationSyncText.describe(s, lastResult: 0, lastSyncAt: t2, lastMail: mail, now: t2, calendar: utc,
                                         time: time)
        }
        #expect(describe(.complete, nil) == "Last sync at 09:20: no new messages.")
        #expect(describe(.idle, nil) == "Last sync at 09:20: no new messages.", "idle after a later link's close")
        #expect(describe(.complete, .init(at: t2, count: 3)) == "Last sync at 09:20: 3 new messages.")
        #expect(describe(.complete, .init(at: t2, count: 1)) == "Last sync at 09:20: 1 new message.")
        #expect(describe(.idle, .init(at: t1, count: 2)) == "Last sync at 09:20. Last new mail at 09:00: 2 messages.")
        #expect(describe(.complete, .init(at: t1, count: 1)) == "Last sync at 09:20. Last new mail at 09:00: 1 message.")
        #expect(describe(.transferFailed, .init(at: t1, count: 1)) == "The download from the propagation node was interrupted.")
        #expect(describe(.requestSent, .init(at: t1, count: 1)) == nil)
        // Nothing latched: idle says nothing, as before.
        #expect(PropagationSyncText.describe(.idle, lastResult: nil) == nil)
    }

    @Test("interfaceConnected leaves a reported state unchanged") @MainActor
    func connectNeverResets() async throws {
        let store = try freshStore()
        await store.send(report(.linkFailed, nil))
        await store.send(.node(.client(.endpoint(.transport(.interfaceConnected(DefaultNode.entry.interfaceID, .tcp))))))
        #expect(store.state.propagationSyncState == .linkFailed)
        await store.skipReceivedActions()
    }
}
