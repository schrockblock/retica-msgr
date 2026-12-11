#if os(macOS)
import SwiftUI
import ServiceManagement

/// The one-time question about starting at login (`LaunchAtLogin`), as an alert on the main window.
/// Return takes "Open at Login"; Escape takes "No Thanks". Either answer is recorded, so it is
/// never shown again. If macOS refuses the registration a second alert says where to add it by
/// hand.
struct LaunchAtLoginQuestion: ViewModifier {
    @Binding var isPresented: Bool
    var defaults: UserDefaults = .standard
    var service: LoginItemService = SMAppService.mainApp
    @State private var refused = false

    func body(content: Content) -> some View {
        content
            .alert(LaunchAtLogin.Question.title, isPresented: $isPresented) {
                Button(LaunchAtLogin.Question.accept) {
                    refused = !LaunchAtLogin.answer(true, defaults: defaults, service: service)
                }
                .keyboardShortcut(.defaultAction)
                Button(LaunchAtLogin.Question.decline, role: .cancel) {
                    LaunchAtLogin.answer(false, defaults: defaults, service: service)
                }
            } message: {
                Text(LaunchAtLogin.Question.message)
            }
            .alert(LaunchAtLogin.Question.refusedTitle, isPresented: $refused) {
                Button("OK") {}
                    .keyboardShortcut(.defaultAction)
            } message: {
                Text(LaunchAtLogin.Question.refusedMessage)
            }
    }
}
#endif
