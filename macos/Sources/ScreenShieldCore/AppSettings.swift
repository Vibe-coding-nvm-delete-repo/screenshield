import Foundation

public enum NativeGuardAction: String, Codable, CaseIterable, Sendable {
    case alertOnly = "AlertOnly"
    case autoMinimize = "AutoMinimize"
    case moveToSecondaryMonitor = "MoveToSecondaryMonitor"
    case pauseUpworkAndAlert = "PauseUpworkAndAlert"

    public var label: String {
        switch self {
        case .alertOnly: return "Warn"
        case .autoMinimize: return "Hide App"
        case .moveToSecondaryMonitor: return "2nd Screen"
        case .pauseUpworkAndAlert: return "Pause Upwork"
        }
    }
}

public enum ShieldItemKind: String, Codable, Comparable, Sendable {
    case app = "App"
    case site = "Site"

    public static func < (lhs: ShieldItemKind, rhs: ShieldItemKind) -> Bool {
        lhs == .app && rhs == .site
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var excludeSelfFromCapture: Bool = true
    public var nativeGuardEnabled: Bool = true
    public var nativeGuardAction: NativeGuardAction = .autoMinimize
    public var onlyActWhenUpworkRunning: Bool = true
    public var alwaysHideDockWhenBlockedOpen: Bool = true
    public var protectedAppNames: [String] = ["Discord", "Discord PTB", "Discord Canary"]
    public var blockedDomains: [String] = ["discord.com"]
    public var upworkAppNames: [String] = ["Upwork"]
    public var minimizeToMenuBarOnClose: Bool = true
    public var enableGlobalHotkey: Bool = true
    public var runAtLogin: Bool = false
    public var guardCooldownSeconds: Int = 15

    public init() {}

    public static var defaultDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("ScreenShield", isDirectory: true)
    }

    public static var defaultSettingsURL: URL {
        defaultDirectoryURL.appendingPathComponent("settings.json")
    }

    public mutating func normalize() {
        protectedAppNames = Self.normalizeAppList(protectedAppNames, allowEmpty: true, fallback: [])
        blockedDomains = Self.normalizeDomainList(blockedDomains)
        upworkAppNames = Self.normalizeAppList(upworkAppNames, allowEmpty: false, fallback: ["Upwork"])
        if guardCooldownSeconds < 1 || guardCooldownSeconds > 300 {
            guardCooldownSeconds = 15
        }
    }

    public func normalized() -> AppSettings {
        var copy = self
        copy.normalize()
        return copy
    }

    public static func normalizeAppKey(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".app") {
            trimmed = String(trimmed.dropLast(4))
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func normalizeDomainKey(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty { return "" }

        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            trimmed = host.lowercased()
        } else if trimmed.contains("."), let url = URL(string: "https://" + trimmed), let host = url.host, !host.isEmpty {
            trimmed = host.lowercased()
        }

        if trimmed.hasPrefix("www.") {
            trimmed = String(trimmed.dropFirst(4))
        }
        return trimmed
    }

    private static func normalizeAppList(_ input: [String], allowEmpty: Bool, fallback: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in input {
            let cleaned = normalizeAppKey(item)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
            }
        }
        if result.isEmpty && !allowEmpty {
            return fallback
        }
        return result
    }

    private static func normalizeDomainList(_ input: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in input {
            let cleaned = normalizeDomainKey(item)
            guard !cleaned.isEmpty else { continue }
            if seen.insert(cleaned).inserted {
                result.append(cleaned)
            }
        }
        return result
    }

    public static func load(from url: URL = defaultSettingsURL) -> (settings: AppSettings, warning: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (AppSettings().normalized(), nil)
        }
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else {
                return (AppSettings().normalized(), "Settings file was empty; restored defaults.")
            }
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            return (decoded.normalized(), nil)
        } catch {
            return (AppSettings().normalized(), "Settings file could not be read (\(error.localizedDescription)); restored defaults.")
        }
    }

    public func save(to url: URL = defaultSettingsURL) throws {
        let clean = self.normalized()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(clean)
        try data.write(to: url, options: [.atomic])
    }
}
