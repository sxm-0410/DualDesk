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

/// Everything the user can set in the shell; persisted (F14).
struct AppSettings: Equatable, Codable {
    var mode: ShareMode = .extend
    var placement: DisplayPlacement = .right
    var alignment: DisplayAlignment = .center
    var resolution: ResolutionChoice = .matchViewer
    /// Off by default so the virtual display is 1:1 with the viewer's pixels.
    var hiDPI: Bool = false
    var frameRate: Int = StreamSettings.defaultFrameRate
    var bitrateMbps: Double = StreamSettings.defaultBitrateMbps
    /// The menu bar item is a convenience; DualDesk stays a regular Dock app either way.
    var showMenuBarIcon: Bool = true

    var arrangement: DisplayArrangement { DisplayArrangement(placement: placement, alignment: alignment) }

    var streamSettings: StreamSettings { StreamSettings(bitrateMbps: bitrateMbps, frameRate: frameRate) }

    /// Values from an older or hand-edited store are snapped into range.
    func sanitized() -> AppSettings {
        var s = self
        s.frameRate = StreamSettings.snapFrameRate(frameRate)
        s.bitrateMbps = StreamSettings.clampBitrate(bitrateMbps)
        return s
    }

    init() {}

    // Tolerant decoding: a missing or unknown field falls back to its default instead of losing
    // every other remembered setting.
    private enum CodingKeys: String, CodingKey {
        case mode, placement, alignment, resolution, hiDPI, frameRate, bitrateMbps, showMenuBarIcon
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
