#if os(macOS)
import SwiftUI
import Combine

/// What the menu bar has asked of the main window. Counters, not flags, so asking twice is two
/// requests; the chat list acts on each change (`MainWindowRequestHandlers`). Owned by the app
/// delegate, so the menu bar and the window share the one instance.
final class MainWindowRequests: ObservableObject {
    @Published private(set) var settings = 0
    @Published private(set) var newConversation = 0
    @Published private(set) var newGroup = 0

    func openSettings() { settings += 1 }
    func startConversation() { newConversation += 1 }
    func startGroup() { newGroup += 1 }
}

extension EnvironmentValues {
    /// Nil in previews and anywhere else without a menu bar.
    @Entry var mainWindowRequests: MainWindowRequests?
}

/// The Mac menu bar items a Mac user looks for: Settings… (⌘,) in the app menu, New Conversation
/// (⌘N) and New Group (⇧⌘N) in File, and a Help menu that leads somewhere. Without these the app
/// menu has no Settings item, and Help's one item says no help is available.
///
/// The items are always enabled. Before an identity is loaded there is no chat list to act on
/// them, and they only bring the window forward.
struct MainWindowCommands: Commands {
    let requests: MainWindowRequests
    @Environment(\.openWindow) private var openWindow

    /// The manual the in-app explanations already link to ("Learn more").
    static let manualURL = URL(string: "https://reticulum.network/manual/")!

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                bringWindowForward()
                requests.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        // One window, so no New Window: ⌘N starts a conversation, as in Messages.
        CommandGroup(replacing: .newItem) {
            Button("New Conversation") {
                bringWindowForward()
                requests.startConversation()
            }
            .keyboardShortcut("n", modifiers: .command)
            Button("New Group") {
                bringWindowForward()
                requests.startGroup()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .help) {
            Link("Reticulum Manual", destination: Self.manualURL)
        }
    }

    /// The window may be minimized: what was asked for must be seen.
    private func bringWindowForward() {
        openWindow(id: mainWindowID)
    }
}

/// The chat list's side of `MainWindowRequests`: runs the matching closure for each request.
struct MainWindowRequestHandlers: ViewModifier {
    @Environment(\.mainWindowRequests) private var requests
    let openSettings: () -> Void
    let newConversation: () -> Void
    let newGroup: () -> Void

    func body(content: Content) -> some View {
        if let requests {
            content.modifier(Listening(requests: requests, openSettings: openSettings,
                                       newConversation: newConversation, newGroup: newGroup))
        } else {
            content
        }
    }

    private struct Listening: ViewModifier {
        @ObservedObject var requests: MainWindowRequests
        let openSettings: () -> Void
        let newConversation: () -> Void
        let newGroup: () -> Void

        func body(content: Content) -> some View {
            content
                .onChange(of: requests.settings) { _, _ in openSettings() }
                .onChange(of: requests.newConversation) { _, _ in newConversation() }
                .onChange(of: requests.newGroup) { _, _ in newGroup() }
        }
    }
}
#endif
