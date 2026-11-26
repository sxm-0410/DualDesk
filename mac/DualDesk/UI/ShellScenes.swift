import SwiftUI

/// The main window, the Settings window and the menu bar item (F13).
///
/// The main window always opens on launch (ShellAppDelegate makes sure of it, also when macOS
/// state restoration remembered it as closed), reopens on a Dock click, `open` and from the
/// optional menu bar item (it works the same with the item hidden; see MainWindow),
/// and comes to the front on the current Space. Settings... (Cmd-,) opens the Settings scene.
struct ShellScenes: Scene {
    @ObservedObject var model: AppModel

    var body: some Scene {
        Window("DualDesk", id: MainView.windowID) {
            MainView(model: model)
                .registersMainWindowOpener()
        }
        .defaultSize(width: MainView.defaultSize.width, height: MainView.defaultSize.height)
        // Resizable down to the view's minimum size; the form scrolls (fits a 13" screen).
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView(model: model)
        }

        // Optional (Settings > Show menu bar icon); the main window does not depend on it.
        // MenuBarExtra writes the binding back on every scene update (KVO on the status item);
        // a plain `$model.settings...` binding republishes all settings each time and recursed
        // until the stack overflowed, so the setter ignores writes that change nothing.
        MenuBarExtra(isInserted: Binding(get: { model.settings.showMenuBarIcon },
                                         set: { model.setShowMenuBarIcon($0) })) {
            MenuBarContent(model: model)
        } label: {
            // Created at launch when shown: one more registration of openWindow (MainWindow has
            // fallbacks for when the item is hidden).
            // Icon only while stopped; a short text (code, Connecting, Live) while sharing.
            HStack(spacing: 4) {
                Image(systemName: model.isRunning ? "display.2" : "display")
                if let title = MenuBarTitle.text(isRunning: model.isRunning, stream: model.streamState,
                                                 viewer: model.viewer, code: model.code) {
                    Text(title).monospacedDigit()
                }
            }
            .accessibilityLabel("DualDesk")
            .registersMainWindowOpener()
        }
    }
}

/// Opens the Settings window from the menu bar item, in front (`SettingsLink` does not activate
/// the app, so the window could open behind the frontmost app).
private struct SettingsMenuButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings...") {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// The short text next to the menu bar icon (pure, unit tested). nil (icon only) while stopped,
/// so the item stays narrow when idle.
enum MenuBarTitle {
    static func text(isRunning: Bool, stream: StreamState, viewer: ViewerInfo?, code: String?) -> String? {
        if stream == .needsScreenRecordingPermission { return "Permission" }
        guard isRunning else { return nil }
        if case .streaming = stream { return "Live" }
        if viewer != nil { return "Connecting" }
        return code // nil while a code is being registered
    }
}

struct MenuBarContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Text(model.statusLine)
        if let code = model.code {
            Text("Code: \(code)")
        }
        Divider()
        Button(model.isRunning ? "Stop" : "Start") { model.toggleRunning() }
        if model.isRunning, model.viewer != nil {
            Button("Disconnect viewer") { model.disconnectViewer() }
        }
        Picker("Mode", selection: $model.settings.mode) {
            ForEach(ShareMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.inline)
        Divider()
        Button("Show DualDesk window") { MainWindow.show() }
            .registersMainWindowOpener()
        SettingsMenuButton()
        Button("Quit DualDesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
