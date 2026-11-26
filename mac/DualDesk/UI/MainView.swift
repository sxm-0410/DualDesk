import SwiftUI

/// The main window: status, pairing code, QR, permission, mode and the live controls (Extend
/// arrangement and size, frame rate, quality, stats). Persistent preferences that are not needed
/// while sharing (Start at login, ...) live in the Settings window (`SettingsView`, Cmd-,).
/// The window is resizable; the form scrolls when it is taller than the window, so every control
/// stays reachable on a small screen.
struct MainView: View {
    static let windowID = "main"
    /// Initial size; the window can be resized between `minSize` and the screen.
    static let defaultSize = CGSize(width: 480, height: 640)
    static let minSize = CGSize(width: 420, height: 360)
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            PairingSection(model: model)
            if !model.screenRecordingGranted || model.streamState == .needsScreenRecordingPermission {
                PermissionSection(model: model)
            }
            ModeSection(model: model)
            if model.settings.mode == .extend {
                ExtendSection(model: model)
            }
            StreamSection(model: model)
        }
        .formStyle(.grouped)
        .frame(minWidth: Self.minSize.width, idealWidth: Self.defaultSize.width, maxWidth: .infinity,
               minHeight: Self.minSize.height, idealHeight: Self.defaultSize.height, maxHeight: .infinity)
    }
}

private struct PairingSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Pairing") {
            LabeledContent("Viewer address") {
                Text(ViewerLink.displayAddress(model.viewerAddress)).textSelection(.enabled)
            }
            if let code = model.code {
                HStack(alignment: .center, spacing: 16) {
                    Text(code)
                        .font(.system(size: 44, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    if let payload = model.qrPayload, let image = QRCode.image(for: payload) {
                        Image(decorative: image, scale: 1)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 120, height: 120)
                            .accessibilityLabel("QR code for \(payload)")
                    }
                }
                Text("Open the address on any device and type the code, or scan the QR code. Each code works once.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(model.statusLine)
            HStack {
                Button(model.isRunning ? "Stop" : "Start") { model.toggleRunning() }
                if model.isRunning, model.viewer != nil {
                    Button("Disconnect viewer") { model.disconnectViewer() }
                }
            }
        }
    }
}

private struct PermissionSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Screen Recording permission") {
            Text("DualDesk needs Screen Recording permission to capture your screen. Nothing is shared until it is granted.")
            Text("""
                1. Press Request access (macOS shows its prompt the first time), or Open System Settings.
                2. In Privacy & Security > Screen & System Audio Recording, switch DualDesk on.
                3. Relaunch DualDesk: macOS applies the permission to a new launch only.
                """)
                .font(.callout)
            Text("When a viewer first connects, macOS may also ask to let DualDesk find devices on your local network. Choose Allow, or the video cannot reach the viewer.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Request access") { model.requestScreenRecording() }
                Button("Open System Settings") { model.openScreenRecordingSettings() }
                Button("Relaunch DualDesk") { model.relaunch() }
            }
        }
    }
}

private struct ModeSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Mode") {
            Picker("Mode", selection: $model.settings.mode) {
                ForEach(ShareMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(model.settings.mode == .mirror
                 ? "The viewer shows your Mac's built-in display."
                 : "macOS gains a second display while a viewer is connected. It is removed when the viewer leaves or you press Stop.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.settings.mode == .extend, let error = model.displayError {
                Text(error).foregroundStyle(.red)
            }
        }
    }
}

/// Extend only: where the virtual display sits and how big it is, in one section.
private struct ExtendSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Extended display") {
            Picker("Position", selection: $model.settings.placement) {
                ForEach(DisplayPlacement.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Alignment", selection: $model.settings.alignment) {
                Text("Start").tag(DisplayAlignment.start)
                Text("Centre").tag(DisplayAlignment.center)
                Text("End").tag(DisplayAlignment.end)
            }
            .pickerStyle(.segmented)
            ArrangementPreviewView(
                anchor: model.anchorDisplaySize,
                display: CGSize(width: model.resolutionPlan.width, height: model.resolutionPlan.height),
                arrangement: model.settings.arrangement)
                .frame(height: 90)
            ResolutionControls(model: model)
        }
    }
}

/// Size picker, HiDPI and the resulting virtual display size (main window and Settings).
struct ResolutionControls: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Picker("Size", selection: $model.settings.resolution) {
            Text("Match viewer screen").tag(ResolutionChoice.matchViewer)
            ForEach(ResolutionPreset.allCases, id: \.self) { Text($0.label).tag(ResolutionChoice.preset($0)) }
        }
        Toggle("HiDPI (2x backing)", isOn: $model.settings.hiDPI)
        let plan = model.resolutionPlan
        Text(model.viewer == nil && model.settings.resolution == .matchViewer
             ? "Sized for the viewer when it connects."
             : "Virtual display: \(plan.width) x \(plan.height)\(plan.hiDPI ? " (HiDPI, \(plan.width * 2) x \(plan.height * 2) pixels)" : "")")
            .font(.caption)
        if let note = plan.note {
            Text(note).font(.caption).foregroundStyle(.orange)
        }
    }
}

private struct StreamSection: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Stream") {
            StreamControls(model: model)
            let lines = StatsText.lines(model.stats)
            if lines.isEmpty {
                Text("Live stats appear while a viewer is connected.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(lines, id: \.self) { Text($0).font(.caption.monospaced()) }
            }
            if let error = model.captureError {
                Text("Capture: \(error)").font(.caption).foregroundStyle(.red)
            }
        }
    }
}

/// Quality preset, frame rate and bitrate (main window and Settings); applied live and remembered.
/// A preset sets both values; changing either by hand switches the preset picker to Custom.
struct StreamControls: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Picker("Preset", selection: Binding(get: { model.settings.quality }, set: { model.setQuality($0) })) {
            ForEach(QualityChoice.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        Text(model.settings.quality.hint)
            .font(.caption)
            .foregroundStyle(.secondary)
        Picker("Frame rate", selection: $model.settings.frameRate) {
            ForEach(StreamSettings.supportedFrameRates, id: \.self) { Text("\($0) fps").tag($0) }
        }
        .pickerStyle(.segmented)
        LabeledContent("Quality: \(StreamSettings.format(model.settings.bitrateMbps)) Mbps") {
            Slider(value: $model.settings.bitrateMbps, in: StreamSettings.bitrateRangeMbps, step: 1)
        }
    }
}
