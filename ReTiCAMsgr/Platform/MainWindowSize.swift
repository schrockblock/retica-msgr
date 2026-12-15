#if os(macOS)
import SwiftUI

/// The main window's size. Left to itself a `Window` holding a `NavigationStack` opens at 900 × 450
/// (wide and short for one column of chats) and can be dragged down to nothing but its toolbar.
enum MainWindowSize {
    /// Where the window opens the first time; macOS remembers the user's own size after that.
    static let initial = CGSize(width: 620, height: 760)
    /// Wider than the app's sheets (`macSheetFrame`, 480 pt), so a sheet never overhangs its window.
    static let minimum = CGSize(width: 500, height: 400)
}

extension Scene {
    /// Opens the main window at `MainWindowSize.initial`.
    func mainWindowInitialSize() -> some Scene {
        defaultSize(MainWindowSize.initial)
    }
}

extension View {
    /// Keeps the main window from being resized below `MainWindowSize.minimum`: a `Window` takes
    /// its minimum from its content.
    func mainWindowMinimumSize() -> some View {
        frame(minWidth: MainWindowSize.minimum.width, minHeight: MainWindowSize.minimum.height)
    }
}
#endif
