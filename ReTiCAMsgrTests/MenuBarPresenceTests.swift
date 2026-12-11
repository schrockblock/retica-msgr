//
//  MenuBarPresenceTests.swift
//  ReTiCAMsgrTests
//

#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import ReTiCAMsgr

@MainActor
struct MenuBarPresenceTests {

    private final class FakeLoginItem: LoginItemService {
        var isEnabled = false
        var registerCalls = 0
        var failRegister = false
        struct Refused: Error {}

        func register() throws {
            registerCalls += 1
            if failRegister { throw Refused() }
            isEnabled = true
        }
        func unregister() throws { isEnabled = false }
    }

    private func scratchDefaults() -> UserDefaults {
        let suite = "MenuBarPresenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    // MARK: Launch at login is asked for, once (App Review guideline 2.4.5 (iii))

    /// A first run owes the question and adds nothing by itself, however often it is checked.
    @Test func firstRunAsksAndAddsNothingUntilAnswered() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        #expect(LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        #expect(LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        #expect(service.registerCalls == 0)
        #expect(!service.isEnabled)
    }

    @Test func sayingYesAddsTheLoginItemAndIsNeverAskedAgain() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        #expect(LaunchAtLogin.answer(true, defaults: defaults, service: service))
        #expect(service.isEnabled)
        #expect(service.registerCalls == 1)
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
    }

    @Test func sayingNoLeavesItOffAndIsNeverAskedAgain() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        #expect(LaunchAtLogin.answer(false, defaults: defaults, service: service))
        #expect(!service.isEnabled)
        #expect(service.registerCalls == 0)
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
    }

    /// An instance from before the question existed already ran the old first-run default: it is
    /// not asked, whatever its login item is set to now.
    @Test func anInstanceThatAlreadyRanTheOldDefaultIsNotAsked() {
        let defaults = scratchDefaults()
        defaults.set(true, forKey: LaunchAtLogin.didSetDefaultKey)
        let service = FakeLoginItem()
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        service.isEnabled = true
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        #expect(service.registerCalls == 0)
    }

    /// Yes, then off again in System Settings: the app neither asks nor turns it back on.
    @Test func turnedOffInSystemSettingsStaysOffAndUnasked() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        LaunchAtLogin.answer(true, defaults: defaults, service: service)
        try? service.unregister()
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        #expect(!service.isEnabled)
        #expect(service.registerCalls == 1)
    }

    /// Already a login item before the question came up (added by hand in System Settings): the
    /// user has decided, so there is nothing to ask, now or after they turn it off again.
    @Test func alreadyALoginItemIsNotAsked() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        service.isEnabled = true
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        try? service.unregister()
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        #expect(service.registerCalls == 0)
    }

    /// macOS refusing the registration is reported to the caller, and still counts as asked.
    @Test func aRefusedRegistrationIsReportedAndNotAskedAgain() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        service.failRegister = true
        #expect(!LaunchAtLogin.answer(true, defaults: defaults, service: service))
        #expect(!service.isEnabled)
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: false))
        #expect(service.registerCalls == 1)
    }

    /// Hosted tests run inside the app: they are never asked, and that leaves no mark behind.
    @Test func aTestHostIsNeverAsked() {
        let defaults = scratchDefaults()
        let service = FakeLoginItem()
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: true))
        service.isEnabled = true
        #expect(!LaunchAtLogin.shouldAsk(defaults: defaults, service: service, isTestHost: true))
        #expect(!defaults.bool(forKey: LaunchAtLogin.didSetDefaultKey))
        #expect(service.registerCalls == 0)
    }

    /// The wording says what is being agreed to and where to change it later.
    @Test func theQuestionNamesTheAppAndWhereToChangeIt() {
        #expect(LaunchAtLogin.Question.title.contains("ReTiCAMsgr"))
        #expect(LaunchAtLogin.Question.title.contains("log in"))
        #expect(LaunchAtLogin.Question.message.contains("Settings › Mac"))
    }

    @Test func dotOnlyWhileSomethingIsUnread() {
        #expect(!MenuBarIcon.hasUnread([:]))
        #expect(!MenuBarIcon.hasUnread(["a": 0, "b": 0]))
        #expect(MenuBarIcon.hasUnread(["a": 0, "b": 2]))
    }

    /// The plain icon follows the menu bar's look; the dotted one draws a red dot top right.
    @Test func dottedIconHasARedDot() throws {
        #expect(MenuBarIcon.image(hasUnread: false).isTemplate)
        let dotted = MenuBarIcon.image(hasUnread: true)
        #expect(!dotted.isTemplate)
        let cg = try #require(dotted.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmap = NSBitmapImageRep(cgImage: cg)
        // Top-right corner, a couple of pixels in: inside the 7pt dot at any scale.
        let x = bitmap.pixelsWide - 1 - bitmap.pixelsWide / 20
        let y = bitmap.pixelsHigh / 20 + 1
        let colour = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        // Red, not the grey of the label colour (systemRed's green is ~0.4 once it lands in sRGB).
        #expect(colour.redComponent > 0.8)
        #expect(colour.redComponent - colour.greenComponent > 0.4)
        #expect(colour.alphaComponent > 0.9)
    }
}
#endif
