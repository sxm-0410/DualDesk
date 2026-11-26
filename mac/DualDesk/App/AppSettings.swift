import Foundation

/// What the viewer shows (F5, F6).
enum ShareMode: String, CaseIterable, Codable {
    /// Stream the built-in display; no virtual display.
    case mirror
    /// Create the "DualDesk Display" virtual monitor while a viewer is connected and stream it.
    case extend

    var label: String {
        switch self {
        case .mirror: return "Mirror"
        case .extend: return "Extend"
        }
    }
}

/// Fixed virtual display sizes (F8). Sizes are desktop points; with HiDPI the framebuffer is 2x.
enum ResolutionPreset: String, CaseIterable, Codable {
    case p720 = "1280x720"
    case p900 = "1600x900"
    case p1080 = "1920x1080"
    case p1440 = "2560x1440"

    var width: Int {
        switch self {
        case .p720: return 1280
        case .p900: return 1600
        case .p1080: return 1920
        case .p1440: return 2560
        }
    }

    var height: Int {
        switch self {
        case .p720: return 720
        case .p900: return 900
        case .p1080: return 1080
        case .p1440: return 1440
        }
    }

    var label: String { "\(width) x \(height)" }
}

/// "Match viewer screen" (default) or one preset.
enum ResolutionChoice: Equatable, Codable, Hashable {
    case matchViewer
    case preset(ResolutionPreset)
}

/// The quality picker: one of the engine's `QualityPreset`s, or the user's own frame rate and
/// bitrate ("Custom"). Persisted by raw value.
enum QualityChoice: String, CaseIterable, Codable {
    case sharp, balanced, smooth, custom

    init(_ preset: QualityPreset?) {
        switch preset {
        case .sharp: self = .sharp
        case .balanced: self = .balanced
        case .smooth: self = .smooth
        case nil: self = .custom
        }
    }

    /// The engine preset; nil for `.custom`.
    var preset: QualityPreset? {
        switch self {
        case .sharp: return .sharp
        case .balanced: return .balanced
        case .smooth: return .smooth
        case .custom: return nil
        }
    }

    var label: String {
        switch self {
        case .sharp: return "Sharp"
        case .balanced: return "Balanced"
        case .smooth: return "Smooth"
        case .custom: return "Custom"
        }
    }

    /// One plain-language line: what the choice favors.
    var hint: String {
        switch self {
        case .sharp: return "Favors crisp text: 30 fps with more detail in every frame. Best for reading and writing."
        case .balanced: return "Sharp text at 60 fps. On a weak network it drops frames, never detail."
        case .smooth: return "Favors fluid motion at 60 fps. On a weak network the picture softens instead of stuttering."
        case .custom: return "Your own frame rate and quality. Pick a preset to set both again."
        }
    }
}

/// Everything the user can set in the shell; persisted (F14).
struct AppSettings: Equatable, Codable {
    var mode: ShareMode = .extend
    var placement: DisplayPlacement = .right
    var alignment: DisplayAlignment = .center
    var resolution: ResolutionChoice = .matchViewer
    /// Off by default so the virtual display is 1:1 with the viewer's pixels.
    var hiDPI: Bool = false
    /// Changing the frame rate or bitrate by hand switches `quality` to `.custom` (no silent
    /// drift from a preset); `applyQuality` sets all three together.
    var frameRate: Int = StreamSettings.defaultFrameRate {
        didSet { if frameRate != oldValue { quality = .custom } }
    }
    var bitrateMbps: Double = StreamSettings.defaultBitrateMbps {
        didSet { if bitrateMbps != oldValue { quality = .custom } }
    }
    /// The quality picker's value (default Balanced: 60 fps, 20 Mbps).
    var quality: QualityChoice = .balanced
    /// The menu bar item is a convenience; DualDesk stays a regular Dock app either way.
    var showMenuBarIcon: Bool = true

    var arrangement: DisplayArrangement { DisplayArrangement(placement: placement, alignment: alignment) }

    /// What the engine is configured with: the preset (including its congestion behaviour) or,
    /// for Custom, the frame rate and bitrate (frames are dropped before resolution).
    var streamSettings: StreamSettings {
        if let preset = quality.preset { return StreamSettings(preset: preset) }
        return StreamSettings(bitrateMbps: bitrateMbps, frameRate: frameRate)
    }

    /// Selects `choice`: a preset sets the frame rate and bitrate to its values; Custom keeps them.
    mutating func applyQuality(_ choice: QualityChoice) {
        if let preset = choice.preset {
            frameRate = preset.frameRate
            bitrateMbps = preset.bitrateMbps
        }
        quality = choice // last: the didSets above mark it Custom
    }

    /// Values from an older or hand-edited store are snapped into range; a preset whose values
    /// do not match the stored frame rate and bitrate becomes Custom (the values win).
    func sanitized() -> AppSettings {
        var s = self
        let choice = quality
        s.frameRate = StreamSettings.snapFrameRate(frameRate)
        s.bitrateMbps = StreamSettings.clampBitrate(bitrateMbps)
        if let preset = choice.preset, preset.frameRate == s.frameRate, preset.bitrateMbps == s.bitrateMbps {
            s.quality = choice
        } else {
            s.quality = .custom
        }
        return s
    }

    init() {}

    // Tolerant decoding: a missing or unknown field falls back to its default instead of losing
    // every other remembered setting.
    private enum CodingKeys: String, CodingKey {
        case mode, placement, alignment, resolution, hiDPI, frameRate, bitrateMbps, quality, showMenuBarIcon
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        mode = (try? c.decode(ShareMode.self, forKey: .mode)) ?? d.mode
        placement = (try? c.decode(DisplayPlacement.self, forKey: .placement)) ?? d.placement
        alignment = (try? c.decode(DisplayAlignment.self, forKey: .alignment)) ?? d.alignment
        resolution = (try? c.decode(ResolutionChoice.self, forKey: .resolution)) ?? d.resolution
        hiDPI = (try? c.decode(Bool.self, forKey: .hiDPI)) ?? d.hiDPI
        frameRate = (try? c.decode(Int.self, forKey: .frameRate)) ?? d.frameRate
        bitrateMbps = (try? c.decode(Double.self, forKey: .bitrateMbps)) ?? d.bitrateMbps
        showMenuBarIcon = (try? c.decode(Bool.self, forKey: .showMenuBarIcon)) ?? d.showMenuBarIcon
        // A store from before the picker (or an unknown value): the preset the stored frame rate
        // and bitrate equal (60 fps 20 Mbps is Balanced, 30 fps 25 Mbps Sharp), else Custom.
        quality = (try? c.decode(QualityChoice.self, forKey: .quality))
            ?? QualityChoice(StreamSettings(bitrateMbps: bitrateMbps, frameRate: frameRate).preset)
    }
}

/// UserDefaults persistence for `AppSettings` (one JSON value under one key).
struct SettingsStore {
    static let key = "DualDesk.settings.v1"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Launch-only override for manual and scripted checks of a Debug build:
    /// `--settings-suite <name>` keeps the settings in that UserDefaults suite instead of the
    /// app's own domain (which the installed app shares). Ignored in Release builds.
    static let suiteArgument = "--settings-suite"

    /// The suite named by `--settings-suite <name>`, if any (pure, unit tested).
    static func overrideSuiteName(arguments: [String]) -> String? {
        guard let i = arguments.firstIndex(of: suiteArgument), i + 1 < arguments.count else { return nil }
        let name = arguments[i + 1]
        return name.isEmpty || name.hasPrefix("-") ? nil : name
    }

    /// The store the app uses: the standard domain, or (Debug only) the override suite.
    static func forLaunch(arguments: [String] = CommandLine.arguments) -> SettingsStore {
        #if DEBUG
        if let name = overrideSuiteName(arguments: arguments), let suite = UserDefaults(suiteName: name) {
            return SettingsStore(defaults: suite)
        }
        #endif
        return SettingsStore()
    }

    func load() -> AppSettings {
        guard let data = defaults.data(forKey: Self.key),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else { return AppSettings() }
        return settings.sanitized()
    }

    func save(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

/// The address the viewer opens and what the QR code encodes (F2).
enum ViewerLink {
    static let address = PairingClient.Configuration.defaultBaseURL.absoluteString

    /// `<address>/?code=<code>`: the viewer pre-fills the code; the user still presses Connect.
    static func qrPayload(address: String = address, code: String) -> String {
        var base = address
        while base.hasSuffix("/") { base.removeLast() }
        return "\(base)/?code=\(code)"
    }

    /// The address without scheme or trailing slash, for display.
    static func displayAddress(_ address: String = address) -> String {
        var s = address
        for prefix in ["https://", "http://"] where s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
