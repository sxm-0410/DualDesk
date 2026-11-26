import SwiftUI

/// The main window and the menu bar item (F13).
///
/// The main window always opens on launch (ShellAppDelegate makes sure of it, also when macOS
/// state restoration remembered it as closed), reopens on a Dock click, from the menu bar item and
/// with Settings... (Cmd-,), and comes to the front on the current Space.
struct ShellScenes: Scene {
    @ObservedObject var model: AppModel

    var body: some Scene {
        Window("DualDesk", id: MainView.windowID) {
            MainView(model: model)
                .registersMainWindowOpener()
        }
        .windowResizability(.contentSize)
        .commands {
            // The main window holds every setting: Cmd-, brings it up instead of a second window.
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") { MainWindow.show() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }

        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            // Created at launch: registers openWindow so the closed main window can be reopened.
            Image(systemName: model.isRunning ? "display.2" : "display")
                .accessibilityLabel("DualDesk")
                .registersMainWindowOpener()
        }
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
        Button("Quit DualDesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
