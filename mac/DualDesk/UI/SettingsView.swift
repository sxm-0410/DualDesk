import AppKit
import SwiftUI

/// The Settings window (Cmd-, and DualDesk > Settings...): the persistent preferences.
///
/// Everything here is remembered across launches. The sharing settings are the same values the
/// main window shows (one `AppSettings`), so a change here applies live too and is what the next
/// launch starts with.
struct SettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section("General") {
                Toggle("Start at login", isOn: Binding(get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
                if let message = model.loginItemMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Show menu bar icon", isOn: $model.settings.showMenuBarIcon)
                LabeledContent("Viewer address") {
                    HStack {
                        Text(ViewerLink.displayAddress(model.viewerAddress)).textSelection(.enabled)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.viewerAddress, forType: .string)
                        }
                    }
                }
            }
            Section("Sharing") {
                Picker("Mode", selection: $model.settings.mode) {
                    ForEach(ShareMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                StreamControls(model: model)
            }
            Section("Extended display") {
                Picker("Position", selection: $model.settings.placement) {
                    ForEach(DisplayPlacement.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                Picker("Alignment", selection: $model.settings.alignment) {
                    Text("Start").tag(DisplayAlignment.start)
                    Text("Centre").tag(DisplayAlignment.center)
                    Text("End").tag(DisplayAlignment.end)
                }
                ResolutionControls(model: model)
            }
        }
        .formStyle(.grouped)
        // Another live opener while the main window is closed and the menu bar item is hidden.
        .registersMainWindowOpener()
        .frame(width: 460, height: 560) // the form scrolls if it ever needs more
    }
}

