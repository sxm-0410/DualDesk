import SwiftUI

/// The main window and the menu bar item (F13).
struct ShellScenes: Scene {
    @ObservedObject var model: AppModel

    var body: some Scene {
        Window("DualDesk", id: MainView.windowID) {
            MainView(model: model)
        }
        .windowResizability(.contentSize)

        MenuBarExtra("DualDesk", systemImage: model.isRunning ? "display.2" : "display") {
            MenuBarContent(model: model)
        }
    }
}

struct MenuBarContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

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
        Button("Show DualDesk window") {
            openWindow(id: MainView.windowID)
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Quit DualDesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
