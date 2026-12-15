import Foundation

/// The words that differ between the iPhone and the Mac app: what the device is called and how the
/// user acts on it. Text that names either goes through here, so the Mac app never says "your
/// phone" or "tap". A value, not only `#if`, so a test on one platform can read the other's text.
public enum DeviceWording: Sendable, CaseIterable {
    case phone, mac

    /// The platform this build runs on.
    public static var current: DeviceWording {
        #if os(macOS)
        .mac
        #else
        .phone
        #endif
    }

    /// The user's own device, after "your".
    public var device: String {
        switch self {
        case .phone: "phone"
        case .mac: "Mac"
        }
    }

    /// The other person's device, after "their": they may be on anything.
    var theirDevice: String {
        switch self {
        case .phone: "phone"
        case .mac: "device"
        }
    }

    /// What the user can do without, when another path exists.
    var signal: String {
        switch self {
        case .phone: "phone signal"
        case .mac: "internet connection"
        }
    }

    /// Pressing a button, mid-sentence.
    public var tap: String {
        switch self {
        case .phone: "tap"
        case .mac: "click"
        }
    }

    /// Opening a message's menu, at the start of a sentence.
    var openMenu: String {
        switch self {
        case .phone: "Long-press"
        case .mac: "Right-click"
        }
    }

    /// The system's settings app. On the Mac, plain "Settings" is the app's own.
    public var systemSettings: String {
        switch self {
        case .phone: "Settings"
        case .mac: "System Settings"
        }
    }
}
