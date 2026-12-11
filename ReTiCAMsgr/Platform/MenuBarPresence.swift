#if os(macOS)
import AppKit
import ServiceManagement

/// The part of `SMAppService` that launch-at-login uses, so tests can stand in for it.
protocol LoginItemService {
    var isEnabled: Bool { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {
    var isEnabled: Bool { status == .enabled }
}

/// Start at login (brief 2026-10-31), by consent: the Mac App Store does not allow an app to add
/// itself to the login items unasked (App Review guideline 2.4.5 (iii)). The first time the main
/// window shows, the app asks once (`LaunchAtLoginQuestion`); yes adds the login item, no leaves
/// it off. After the answer the app never asks or touches the setting again, so turning it off in
/// System Settings sticks. Settings › Mac has the switch for changing it later.
enum LaunchAtLogin {
    /// Set once the question is answered. The name is from the builds before the question, which
    /// set it after adding the login item unasked on their first run: those instances are not
    /// asked.
    static let didSetDefaultKey = "launchAtLoginDefaultSet"

    /// The question's wording, in one place so the tests and the alert agree.
    enum Question {
        static let title = "Open ReTiCAMsgr when you log in?"
        static let message = "ReTiCAMsgr can start in the menu bar each time you log in to your Mac, "
            + "so messages reach you without opening it first. "
            + "You can change this at any time in Settings › Mac."
        static let accept = "Open at Login"
        static let decline = "No Thanks"
        static let refusedTitle = "ReTiCAMsgr wasn't added to your login items"
        static let refusedMessage = "macOS didn't accept the change. "
            + "You can add it in System Settings › General › Login Items."
    }

    /// True while the question is still owed. Hosted tests run inside the app and are never asked.
    /// An app that is already a login item (added by hand in System Settings) has its answer, and
    /// that is recorded so turning it off later does not bring the question up.
    static func shouldAsk(defaults: UserDefaults, service: LoginItemService, isTestHost: Bool) -> Bool {
        guard !isTestHost, !defaults.bool(forKey: didSetDefaultKey) else { return false }
        if service.isEnabled {
            defaults.set(true, forKey: didSetDefaultKey)
            return false
        }
        return true
    }

    /// Records the answer, so the question is never asked again, and adds the login item on yes.
    /// False when macOS refused to add it: still answered, and the caller says so.
    @discardableResult
    static func answer(_ launchAtLogin: Bool, defaults: UserDefaults, service: LoginItemService) -> Bool {
        defaults.set(true, forKey: didSetDefaultKey)
        guard launchAtLogin else { return true }
        return (try? service.register()) != nil
    }

    /// True when the system opened the app as a login item: it then starts in the menu bar only.
    /// Read in `applicationWillFinishLaunching`, while the launch event is the current one.
    static func launchEventIsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

/// The menu bar icon: the app icon's speech bubble with its star cut out, with a red dot while
/// anything is unread.
enum MenuBarIcon {
    static func hasUnread(_ counts: [String: Int]) -> Bool {
        counts.values.contains { $0 > 0 }
    }

    static func image(hasUnread: Bool) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        let glyph = NSImage(systemSymbolName: "star.bubble.fill", accessibilityDescription: "ReTiCAMsgr")!
            .withSymbolConfiguration(config)!
        guard hasUnread else {
            // A template follows the menu bar's light or dark look by itself.
            glyph.isTemplate = true
            return glyph
        }
        // Red can't live in a template, so this one draws the bubble itself, in the label colour of
        // whatever appearance is current when the menu bar draws it.
        let size = NSSize(width: glyph.size.width + 3, height: glyph.size.height + 2)
        let image = NSImage(size: size, flipped: false) { rect in
            let bubble = NSRect(x: 0, y: 0, width: glyph.size.width, height: glyph.size.height)
            glyph.draw(in: bubble)
            NSColor.labelColor.set()
            bubble.fill(using: .sourceAtop)
            let d: CGFloat = 7
            let dot = NSRect(x: rect.maxX - d, y: rect.maxY - d, width: d, height: d)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.accessibilityDescription = "ReTiCAMsgr, unread messages"
        return image
    }
}
#endif
