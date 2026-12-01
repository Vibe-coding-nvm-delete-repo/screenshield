import Foundation

public enum ShieldFilterTab: String, CaseIterable, Identifiable, Sendable {
    case all = "All Apps & Sites"
    case allowed = "Allowed"
    case blocked = "Blocked"
    case history = "History"
    case settings = "Settings"

    public var id: String { rawValue }
}

public struct RectBox: Equatable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var centerX: Double { x + width / 2.0 }
    public var centerY: Double { y + height / 2.0 }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= (x + width) && py >= y && py <= (y + height)
    }

    /// Converts a Cocoa global rect (origin bottom-left of primary screen, Y up)
    /// into Quartz global coordinates (origin top-left of primary screen, Y down)
    /// matching CGWindowListCopyWindowInfo and AXPosition.
    public static func fromCocoaGlobal(
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        primaryScreenHeight: Double
    ) -> RectBox {
        RectBox(
            x: x,
            y: primaryScreenHeight - (y + height),
            width: width,
            height: height
        )
    }
}

public struct BrowserTabSnapshot: Equatable, Sendable {
    public let browserName: String
    public let title: String
    public let url: String?
    public let isActive: Bool

    public init(browserName: String, title: String, url: String? = nil, isActive: Bool = true) {
        self.browserName = browserName
        self.title = title
        self.url = url
        self.isActive = isActive
    }
}

public struct WindowSnapshot: Equatable, Sendable {
    public let windowID: UInt32
    public let pid: Int32
    public let appName: String
    public let bundleIdentifier: String?
    public let title: String
    public let isVisible: Bool
    public let isMinimizedOrHidden: Bool
    public let bounds: RectBox
    public let activeTabURL: String?

    public init(
        windowID: UInt32,
        pid: Int32,
        appName: String,
        bundleIdentifier: String? = nil,
        title: String,
        isVisible: Bool = true,
        isMinimizedOrHidden: Bool = false,
        bounds: RectBox = RectBox(x: 100, y: 100, width: 1000, height: 700),
        activeTabURL: String? = nil
    ) {
        self.windowID = windowID
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.isVisible = isVisible
        self.isMinimizedOrHidden = isMinimizedOrHidden
        self.bounds = bounds
        self.activeTabURL = activeTabURL
    }
}

public struct ScreenSnapshot: Equatable, Sendable {
    public let name: String
    public let isPrimary: Bool
    public let visibleFrame: RectBox

    public init(name: String, isPrimary: Bool, visibleFrame: RectBox) {
        self.name = name
        self.isPrimary = isPrimary
        self.visibleFrame = visibleFrame
    }
}

public struct RunningAppSnapshot: Equatable, Sendable {
    public let pid: Int32
    public let appName: String
    public let bundleIdentifier: String?
    public let isHidden: Bool
    public let isRegularApp: Bool

    public init(pid: Int32, appName: String, bundleIdentifier: String? = nil, isHidden: Bool = false, isRegularApp: Bool = true) {
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.isHidden = isHidden
        self.isRegularApp = isRegularApp
    }
}

public struct DesktopSnapshot: Equatable, Sendable {
    public let windows: [WindowSnapshot]
    public let runningApps: [RunningAppSnapshot]
    public let browserTabs: [BrowserTabSnapshot]
    public let screens: [ScreenSnapshot]

    public init(
        windows: [WindowSnapshot],
        runningApps: [RunningAppSnapshot],
        browserTabs: [BrowserTabSnapshot] = [],
        screens: [ScreenSnapshot]
    ) {
        self.windows = windows
        self.runningApps = runningApps
        self.browserTabs = browserTabs
        self.screens = screens
    }
}

public struct CatalogEntry: Equatable, Identifiable, Sendable {
    public let key: String
    public let displayName: String
    public let kind: ShieldItemKind
    public let detail: String
    public let isActiveNow: Bool
    public let isBlocked: Bool

    public var id: String { "\(kind.rawValue):\(key.lowercased())" }

    public init(key: String, displayName: String, kind: ShieldItemKind, detail: String, isActiveNow: Bool, isBlocked: Bool) {
        self.key = key
        self.displayName = displayName
        self.kind = kind
        self.detail = detail
        self.isActiveNow = isActiveNow
        self.isBlocked = isBlocked
    }
}

public enum ActiveCatalogService {
    public static let browserNames: Set<String> = [
        "google chrome", "chrome", "safari", "arc", "brave browser", "brave",
        "microsoft edge", "edge", "firefox", "opera", "vivaldi", "chromium"
    ]

    public static let ignoredSystemApps: Set<String> = [
        "finder", "dock", "windowserver", "control center", "notification center",
        "spotlight", "screenshield", "systemuiserver", "loginwindow", "universalcontrol"
    ]

    private static let browserTitleSuffixes: [String] = [
        " - Google Chrome",
        " — Google Chrome",
        " - Microsoft Edge",
        " — Microsoft Edge",
        " - Brave",
        " — Mozilla Firefox",
        " - Mozilla Firefox",
        " - Opera",
        " - Vivaldi",
        " - Safari",
        " — Safari",
        " - Arc"
    ]

    private static let nonDomainFileExtensions: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "md",
        "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "mp4", "mp3", "mov", "wav",
        "zip", "rar", "7z", "tar", "gz", "dmg", "pkg", "app", "exe", "dll", "sh", "command",
        "swift", "cs", "js", "ts", "jsx", "tsx", "py", "json", "xml", "yml", "yaml", "html", "css", "sql", "log"
    ]

    private static let genericAppSubdomains: Set<String> = [
        "www", "web", "app", "m", "mobile", "ptb", "canary", "chat", "my"
    ]

    public static func isBrowser(_ appName: String) -> Bool {
        browserNames.contains(appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func buildCatalog(
        snapshot: DesktopSnapshot,
        settings: AppSettings,
        selfPID: Int32
    ) -> [CatalogEntry] {
        let blockedApps = Set(settings.protectedAppNames.map { $0.lowercased() })
        let blockedSites = Set(settings.blockedDomains.map { $0.lowercased() })
        var entries: [String: CatalogEntry] = [:]

        // 1. Active desktop windows & active browser sites
        for win in snapshot.windows {
            guard win.pid != selfPID else { continue }
            let lowerName = win.appName.lowercased()
            if ignoredSystemApps.contains(lowerName) { continue }
            if !win.isMinimizedOrHidden && (win.bounds.width <= 50 || win.bounds.height <= 50) { continue }

            if isBrowser(win.appName) {
                addSite(title: win.title, url: win.activeTabURL, browserName: win.appName, blockedSites: blockedSites, blockedDomains: settings.blockedDomains, into: &entries)
            }

            let appKey = "app:\(lowerName)"
            if entries[appKey] == nil {
                let detail = win.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (win.isMinimizedOrHidden ? "Running (hidden/minimized)" : "Open window")
                    : win.title
                entries[appKey] = CatalogEntry(
                    key: win.appName,
                    displayName: win.appName,
                    kind: .app,
                    detail: detail,
                    isActiveNow: true,
                    isBlocked: blockedApps.contains(lowerName)
                )
            }
        }

        // 2. Running GUI apps (including hidden/minimized apps without on-screen windows)
        for app in snapshot.runningApps where app.isRegularApp && app.pid != selfPID {
            let lowerName = app.appName.lowercased()
            if ignoredSystemApps.contains(lowerName) || lowerName.isEmpty { continue }
            let appKey = "app:\(lowerName)"
            if entries[appKey] == nil {
                entries[appKey] = CatalogEntry(
                    key: app.appName,
                    displayName: app.appName,
                    kind: .app,
                    detail: app.isHidden ? "Running (hidden)" : "Running in Dock",
                    isActiveNow: true,
                    isBlocked: blockedApps.contains(lowerName)
                )
            }
        }

        // 3. Open browser tabs (from AppleScript / UI inspection)
        for tab in snapshot.browserTabs {
            addSite(title: tab.title, url: tab.url, browserName: tab.browserName, blockedSites: blockedSites, blockedDomains: settings.blockedDomains, into: &entries)
        }

        // 4. Configured blocked apps not currently open
        for blockedApp in settings.protectedAppNames {
            let appKey = "app:\(blockedApp.lowercased())"
            if entries[appKey] == nil {
                entries[appKey] = CatalogEntry(
                    key: blockedApp,
                    displayName: blockedApp,
                    kind: .app,
                    detail: "Not currently open",
                    isActiveNow: false,
                    isBlocked: true
                )
            }
        }

        // 5. Configured blocked sites not currently open
        for domain in settings.blockedDomains {
            let siteKey = "site:\(domain.lowercased())"
            if entries[siteKey] == nil {
                entries[siteKey] = CatalogEntry(
                    key: domain,
                    displayName: domain,
                    kind: .site,
                    detail: "Blocked domain",
                    isActiveNow: false,
                    isBlocked: true
                )
            }
        }

        return entries.values.sorted { a, b in
            if a.isActiveNow != b.isActiveNow { return a.isActiveNow && !b.isActiveNow }
            if a.kind != b.kind { return a.kind < b.kind }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    public static func filter(
        _ allEntries: [CatalogEntry],
        tab: ShieldFilterTab,
        searchQuery: String
    ) -> [CatalogEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQuery = !q.isEmpty

        if tab == .all && !hasQuery {
            return allEntries
        }

        return allEntries.filter { entry in
            if tab == .allowed && entry.isBlocked { return false }
            if tab == .blocked && !entry.isBlocked { return false }
            if hasQuery {
                return entry.displayName.localizedCaseInsensitiveContains(q)
                    || entry.key.localizedCaseInsensitiveContains(q)
                    || entry.detail.localizedCaseInsensitiveContains(q)
            }
            return true
        }
    }

    @discardableResult
    public static func setBlocked(
        settings: inout AppSettings,
        kind: ShieldItemKind,
        key: String,
        block: Bool
    ) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        switch kind {
        case .app:
            let normalized = AppSettings.normalizeAppKey(trimmed)
            guard !normalized.isEmpty else { return false }
            if block {
                if settings.protectedAppNames.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                    return false
                }
                settings.protectedAppNames.append(normalized)
                return true
            } else {
                let before = settings.protectedAppNames.count
                settings.protectedAppNames.removeAll { $0.caseInsensitiveCompare(normalized) == .orderedSame }
                return settings.protectedAppNames.count != before
            }

        case .site:
            let normalized = AppSettings.normalizeDomainKey(trimmed)
            guard !normalized.isEmpty else { return false }
            if block {
                if settings.blockedDomains.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                    return false
                }
                settings.blockedDomains.append(normalized)
                return true
            } else {
                let before = settings.blockedDomains.count
                settings.blockedDomains.removeAll { $0.caseInsensitiveCompare(normalized) == .orderedSame }
                return settings.blockedDomains.count != before
            }
        }
    }

    public static func bulkSetBlocked(
        settings: inout AppSettings,
        items: [(ShieldItemKind, String)],
        block: Bool
    ) -> Int {
        var changed = 0
        for (kind, key) in items {
            if setBlocked(settings: &settings, kind: kind, key: key, block: block) {
                changed += 1
            }
        }
        return changed
    }

    public static func extractSiteKey(title rawTitle: String, url rawURL: String? = nil) -> String {
        if let rawURL, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let host = AppSettings.normalizeDomainKey(rawURL)
            if tryParseExplicitDomainToken(host) != nil {
                return host
            }
        }
        return extractSiteKeyFromTitle(rawTitle)
    }

    public static func extractSiteKeyFromTitle(_ rawTitle: String) -> String {
        var cleaned = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }

        for suffix in browserTitleSuffixes {
            if cleaned.lowercased().hasSuffix(suffix.lowercased()) {
                cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        if cleaned.isEmpty
            || cleaned.caseInsensitiveCompare("New Tab") == .orderedSame
            || cleaned.caseInsensitiveCompare("Start Page") == .orderedSame
            || cleaned.caseInsensitiveCompare("Settings") == .orderedSame
        {
            return ""
        }

        let separators = CharacterSet(charactersIn: " |-—/()[],;")
        for token in cleaned.components(separatedBy: separators) where !token.isEmpty {
            if let dom = tryParseExplicitDomainToken(token) {
                return dom
            }
        }

        let lower = cleaned.lowercased()
        if containsWord(lower, "discord") { return "discord.com" }
        if containsWord(lower, "whatsapp") { return "whatsapp.com" }
        if containsWord(lower, "gmail") || lower.contains("google mail") { return "mail.google.com" }
        if containsWord(lower, "slack") { return "slack.com" }
        if containsWord(lower, "instagram") { return "instagram.com" }
        if containsWord(lower, "facebook") || containsWord(lower, "messenger") { return "facebook.com" }
        if containsWord(lower, "youtube") { return "youtube.com" }
        if containsWord(lower, "chatgpt") { return "chatgpt.com" }
        if containsWord(lower, "reddit") { return "reddit.com" }
        if containsWord(lower, "spotify") { return "spotify.com" }

        for sep in [" - ", " | ", " — "] {
            let parts = cleaned.components(separatedBy: sep)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if parts.count > 1, let last = parts.last {
                return last.count > 42 ? String(last.prefix(42)) : last
            }
        }

        return cleaned.count > 42 ? String(cleaned.prefix(42)) : cleaned
    }

    public static func matchesBlockedSite(title: String, url: String? = nil, blockedDomains: [String]) -> Bool {
        guard !blockedDomains.isEmpty else { return false }
        let extracted = extractSiteKey(title: title, url: url)
        let normalizedURLHost = url.map(AppSettings.normalizeDomainKey) ?? ""

        for domain in blockedDomains {
            let cleanDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleanDomain.isEmpty else { continue }

            if extracted.caseInsensitiveCompare(cleanDomain) == .orderedSame
                || extracted.lowercased().hasSuffix("." + cleanDomain)
                || normalizedURLHost.caseInsensitiveCompare(cleanDomain) == .orderedSame
                || normalizedURLHost.lowercased().hasSuffix("." + cleanDomain)
                || title.localizedCaseInsensitiveContains(cleanDomain)
            {
                return true
            }

            if let stem = extractBrandStem(cleanDomain), containsWord(title, stem) {
                return true
            }
        }
        return false
    }

    private static func addSite(
        title: String,
        url: String?,
        browserName: String,
        blockedSites: Set<String>,
        blockedDomains: [String],
        into entries: inout [String: CatalogEntry]
    ) {
        let siteKey = extractSiteKey(title: title, url: url)
        guard !siteKey.isEmpty else { return }

        let dictKey = "site:\(siteKey.lowercased())"
        if entries[dictKey] != nil { return }

        let isBlocked = blockedSites.contains(siteKey.lowercased())
            || matchesBlockedSite(title: title, url: url, blockedDomains: blockedDomains)
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (url ?? siteKey) : title
        entries[dictKey] = CatalogEntry(
            key: siteKey,
            displayName: siteKey,
            kind: .site,
            detail: "\(browserName) · \(label)",
            isActiveNow: true,
            isBlocked: isBlocked
        )
    }

    private static func tryParseExplicitDomainToken(_ rawToken: String) -> String? {
        guard rawToken.count >= 4, rawToken.contains(".") else { return nil }
        let candidate = AppSettings.normalizeDomainKey(rawToken)
        guard !candidate.isEmpty, candidate.contains(".") else { return nil }

        let labels = candidate.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2 else { return nil }

        guard let tld = labels.last, tld.count >= 2, tld.count <= 12, !nonDomainFileExtensions.contains(tld) else {
            return nil
        }
        guard tld.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 122 }) else {
            return nil
        }

        for lbl in labels {
            if lbl.isEmpty || lbl.hasPrefix("-") || lbl.hasSuffix("-") { return nil }
            for scalar in lbl.unicodeScalars {
                let v = scalar.value
                let ok = (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45
                if !ok { return nil }
            }
        }
        return candidate
    }

    private static func extractBrandStem(_ domain: String) -> String? {
        let labels = domain.split(separator: ".").map(String.init)
        if labels.count == 2 {
            return labels[0].count >= 4 ? labels[0] : nil
        }
        if labels.count >= 3 && genericAppSubdomains.contains(labels[0].lowercased()) {
            return labels[1].count >= 4 ? labels[1] : nil
        }
        return nil
    }

    public static func containsWord(_ text: String, _ word: String) -> Bool {
        let haystack = Array(text.lowercased().unicodeScalars)
        let needle = Array(word.lowercased().unicodeScalars)
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }

        let limit = haystack.count - needle.count
        for i in 0...limit {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched {
                let leftOk = i == 0 || !CharacterSet.alphanumerics.contains(haystack[i - 1])
                let rightIdx = i + needle.count
                let rightOk = rightIdx >= haystack.count || !CharacterSet.alphanumerics.contains(haystack[rightIdx])
                if leftOk && rightOk {
                    return true
                }
            }
        }
        return false
    }
}
