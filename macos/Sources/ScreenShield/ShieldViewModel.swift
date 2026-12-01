import AppKit
import Combine
import Foundation
import ScreenShieldCore
import UniformTypeIdentifiers

@MainActor
public final class ShieldViewModel: ObservableObject {
    @Published public var settings: AppSettings
    @Published public var activeTab: ShieldFilterTab = .all
    @Published public var searchQuery: String = ""
    @Published public var newSiteInput: String = ""
    @Published public var allCatalogEntries: [CatalogEntry] = []
    @Published public var selectedEntryIDs: Set<String> = []

    @Published public var historyFilter: HistoryFilterCategory = .all
    @Published public var historySearch: String = ""
    @Published public var historySortBy: HistorySortColumn = .timestamp
    @Published public var historySortAsc: Bool = false
    @Published public var visibleHistoryEntries: [HistoryEntry] = []
    @Published public var totalHistoryCount: Int = 0

    @Published public var snoozeUntil: Date? = nil
    @Published public var snoozeCountdownText: String = ""
    @Published public var upworkRunning: Bool = false
    @Published public var exposedCount: Int = 0
    @Published public var exposedNames: String = ""
    @Published public var dockShielded: Bool = false
    @Published public var lastScreenshotText: String = "Last SS: none yet"
    @Published public var activityLogLines: [String] = []
    @Published public var permissions: PermissionStatus = MacPermissionsHelper.currentStatus()
    @Published public var isCheckingUpdates: Bool = false
    @Published public var statusBannerMessage: String? = nil

    public let historyStore: HistoryStore
    public let dockShield: DockShieldService
    public let screenshotWatcher: UpworkScreenshotWatcher
    public let updateService: AppUpdateService

    private let inspector = MacWindowInspector()
    private let guardEngine = WindowGuardEngine()
    private let settingsURL: URL
    private let persistSettings: Bool

    private var excludeStateBeforeSnooze: Bool = true
    private var hasPendingSave: Bool = false
    private var saveWorkItem: DispatchWorkItem?
    private var guardTimer: Timer?
    private var snoozeTimer: Timer?
    private var watchdogTimer: Timer?
    private var guardInFlight = false
    private var refreshInFlight = false
    private var lastUpworkRunning = false
    private var lastDockShielded = false
    private var workspaceObservers: [NSObjectProtocol] = []

    public weak var hostWindow: NSWindow?
    public var onShieldStateChanged: (() -> Void)?
    public var onHotkeyPreferenceChanged: ((Bool) -> Void)?

    public var isSnoozed: Bool {
        if let until = snoozeUntil { return until > Date() }
        return false
    }

    public var filteredCatalogEntries: [CatalogEntry] {
        ActiveCatalogService.filter(allCatalogEntries, tab: activeTab, searchQuery: searchQuery)
    }

    public var totalCatalogCount: Int { allCatalogEntries.count }
    public var blockedCatalogCount: Int { allCatalogEntries.filter(\.isBlocked).count }
    public var allowedCatalogCount: Int { totalCatalogCount - blockedCatalogCount }

    public var guardStatusLine: String {
        let dockText = dockShielded ? " · Dock hidden" : ""
        if upworkRunning && exposedCount > 0 {
            return "Upwork tracking · \(exposedCount) blocked open · \(lastScreenshotText)\(dockText)"
        }
        if upworkRunning {
            return "Upwork tracking · \(lastScreenshotText)\(dockText)"
        }
        if exposedCount > 0 {
            return "Upwork off · \(exposedCount) blocked open · \(lastScreenshotText)"
        }
        return "Upwork off · \(lastScreenshotText)"
    }

    public init(
        settings: AppSettings,
        settingsURL: URL = AppSettings.defaultSettingsURL,
        persistSettings: Bool = true,
        historyStore: HistoryStore? = nil,
        dockShield: DockShieldService = DockShieldService(),
        screenshotWatcher: UpworkScreenshotWatcher? = nil,
        updateService: AppUpdateService = AppUpdateService(),
        startTimers: Bool = true
    ) {
        var initial = settings.normalized()
        if persistSettings && MacLoginItemService.isEnabled() {
            initial.runAtLogin = true
        }
        self.settings = initial
        self.settingsURL = settingsURL
        self.persistSettings = persistSettings
        self.historyStore = historyStore ?? HistoryStore(fileURL: persistSettings ? HistoryStore.defaultHistoryURL : nil, loadExisting: persistSettings)
        self.dockShield = dockShield
        self.screenshotWatcher = screenshotWatcher ?? UpworkScreenshotWatcher(startImmediately: startTimers)
        self.updateService = updateService

        let initialShield = initial.excludeSelfFromCapture ? "Shield active" : "Shield paused"
        recordHistory(.system, target: "ScreenShield", details: "Started (\(updateService.currentVersion)) · \(initialShield) · Dock guard ready.")
        refreshHistoryView()

        self.screenshotWatcher.onScreenshotDetected = { [weak self] evt in
            Task { @MainActor [weak self] in
                self?.handleUpworkScreenshot(evt)
            }
        }

        if startTimers {
            startBackgroundLoops()
        }
    }

    public func startBackgroundLoops() {
        guardTimer?.invalidate()
        guardTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.triggerGuardSweep()
            }
        }

        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enforceCaptureExclusionWatchdog()
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers = [
            wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.triggerGuardSweep() }
            },
            wsCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.triggerGuardSweep() }
            },
            wsCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.triggerGuardSweep() }
            }
        ]

        refreshCatalog()
        triggerGuardSweep()
    }

    public func shutdown() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers.removeAll()
        guardTimer?.invalidate()
        guardTimer = nil
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        screenshotWatcher.stop()
        flushPendingSaveSync()
        dockShield.shutdown()
        historyStore.flushAndClose()
    }

    public func applyCaptureExclusionToHostWindow() {
        guard let win = hostWindow else { return }
        _ = MacCaptureExclusion.apply(to: win, exclude: settings.excludeSelfFromCapture && !isSnoozed)
        onShieldStateChanged?()
    }

    private func enforceCaptureExclusionWatchdog() {
        guard let win = hostWindow, settings.excludeSelfFromCapture, !isSnoozed else { return }
        if win.sharingType != .none {
            _ = MacCaptureExclusion.apply(to: win, exclude: true)
        }
        permissions = MacPermissionsHelper.currentStatus()
        lastScreenshotText = screenshotWatcher.formatLastScreenshot()
    }

    public func toggleCaptureExclusion() {
        snoozeUntil = nil
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        snoozeCountdownText = ""

        settings.excludeSelfFromCapture.toggle()
        applyCaptureExclusionToHostWindow()
        scheduleDebouncedSave()
        recordHistory(
            .setting,
            target: "Capture Shield",
            details: settings.excludeSelfFromCapture ? "Changed: Paused -> Protected" : "Changed: Protected -> Paused"
        )
    }

    public func snoozeProtection(minutes: Int) {
        guard minutes > 0 else { return }
        if !isSnoozed {
            excludeStateBeforeSnooze = settings.excludeSelfFromCapture
        }
        snoozeUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        settings.excludeSelfFromCapture = false

        if dockShield.isDockCurrentlyShielded {
            dockShield.restoreOriginalState()
            dockShielded = false
            lastDockShielded = false
            recordHistory(.dock, target: "macOS Dock", details: "Restored to normal (protection snoozed)")
        } else {
            dockShield.restoreOriginalState()
        }

        applyCaptureExclusionToHostWindow()
        updateSnoozeCountdown()
        snoozeTimer?.invalidate()
        snoozeTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onSnoozeTick() }
        }

        recordHistory(.snooze, target: "Protection", details: "Snoozed for \(minutes) min")
    }

    public func resumeFromSnooze(expired: Bool = false) {
        guard snoozeUntil != nil || !settings.excludeSelfFromCapture else { return }
        snoozeUntil = nil
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        snoozeCountdownText = ""

        settings.excludeSelfFromCapture = true
        applyCaptureExclusionToHostWindow()
        triggerGuardSweep()
        recordHistory(
            .snooze,
            target: "Protection",
            details: expired ? "Snooze expired; Shield automatically re-armed" : "Snooze cancelled; Shield re-armed"
        )
    }

    private func onSnoozeTick() {
        guard let until = snoozeUntil else {
            snoozeTimer?.invalidate()
            snoozeTimer = nil
            return
        }
        if Date() >= until {
            resumeFromSnooze(expired: true)
            return
        }
        updateSnoozeCountdown()
    }

    private func updateSnoozeCountdown() {
        guard let until = snoozeUntil else {
            snoozeCountdownText = ""
            return
        }
        let rem = max(0, Int(until.timeIntervalSinceNow.rounded(.up)))
        if rem >= 3600 {
            snoozeCountdownText = String(format: "%dh %02dm", rem / 3600, (rem % 3600) / 60)
        } else {
            snoozeCountdownText = String(format: "%02d:%02d", rem / 60, rem % 60)
        }
        onShieldStateChanged?()
    }

    public func refreshCatalog() {
        guard !refreshInFlight else { return }
        refreshInFlight = true
        let snapSettings = settings.normalized()
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let screens = MacWindowInspector.captureScreenSnapshots()
        let insp = inspector

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let desktop = insp.captureDesktopSnapshot(screens: screens, includeBrowserTabs: true)
            let entries = ActiveCatalogService.buildCatalog(snapshot: desktop, settings: snapSettings, selfPID: selfPID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.allCatalogEntries = entries
                let validIDs = Set(entries.map(\.id))
                self.selectedEntryIDs.formIntersection(validIDs)
                self.permissions = MacPermissionsHelper.currentStatus()
                self.refreshInFlight = false
            }
        }
    }

    public func triggerGuardSweep() {
        guard !isSnoozed, !guardInFlight else { return }
        guardInFlight = true
        let snapSettings = settings.normalized()
        let screens = MacWindowInspector.captureScreenSnapshots()
        let insp = inspector
        let engine = guardEngine
        let dock = dockShield

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let desktop = insp.captureDesktopSnapshot(screens: screens, includeBrowserTabs: true)
            let eval = engine.evaluate(snapshot: desktop, settings: snapSettings, now: Date())
            dock.applyDockShield(shouldHide: eval.shouldHideDock)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyGuardEvaluation(eval, desktop: desktop, settings: snapSettings)
                self.guardInFlight = false
            }
        }
    }

    private func applyGuardEvaluation(_ eval: GuardEvaluation, desktop: DesktopSnapshot, settings: AppSettings) {
        if eval.upworkRunning != lastUpworkRunning {
            recordHistory(
                .guardAction,
                target: "Upwork",
                details: eval.upworkRunning ? "Upwork Time Tracker detected running" : "Upwork Time Tracker stopped"
            )
            lastUpworkRunning = eval.upworkRunning
        }

        let currentDock = dockShield.isDockCurrentlyShielded
        if currentDock != lastDockShielded {
            lastDockShielded = currentDock
            dockShielded = currentDock
            recordHistory(
                .dock,
                target: "macOS Dock",
                details: currentDock ? "Auto-hidden (blocked app/site open)" : "Restored to normal"
            )
        } else {
            dockShielded = currentDock
        }

        upworkRunning = eval.upworkRunning
        exposedCount = eval.exposedWindows.count
        exposedNames = Array(Set(eval.exposedWindows.map(\.appName))).prefix(3).joined(separator: ", ")
        lastScreenshotText = screenshotWatcher.formatLastScreenshot()

        for item in eval.actions {
            recordHistory(.guardAction, target: item.window.appName, details: item.reason)
            switch item.effectiveAction {
            case .autoMinimize:
                _ = MacWindowActions.hideApplication(pid: item.window.pid)
                MacNotificationHelper.post(title: "ScreenShield hid blocked app", body: item.reason)
            case .moveToSecondaryMonitor:
                if let target = item.targetScreen {
                    let moved = MacWindowActions.moveWindowToScreen(pid: item.window.pid, windowBounds: item.window.bounds, targetScreen: target)
                    if !moved {
                        MacNotificationHelper.post(title: "Grant Accessibility to move windows", body: item.reason)
                    }
                }
            case .pauseUpworkAndAlert:
                let pause = MacWindowActions.tryPauseUpwork(runningApps: desktop.runningApps, upworkAppNames: settings.upworkAppNames)
                recordHistory(.guardAction, target: "Upwork", details: pause.message)
                MacNotificationHelper.post(title: "Blocked app/site open", body: "\(item.reason) \(pause.message)")
            case .alertOnly:
                MacNotificationHelper.post(title: "Blocked app/site open", body: item.reason)
            }
        }
    }

    private func handleUpworkScreenshot(_ evt: UpworkScreenshotEvent) {
        let dockState = dockShield.isDockCurrentlyShielded ? "Dock hidden" : "Dock normal"
        let shieldState = isSnoozed ? "Shield SNOOZED" : (settings.excludeSelfFromCapture ? "Shield ACTIVE" : "Shield PAUSED")
        let exposure = exposedCount > 0 ? "\(exposedCount) blocked open (\(exposedNames))" : "0 blocked exposed"
        let details = "SS #\(evt.sessionCount) (\(evt.fileName)) · \(shieldState) · \(dockState) · \(exposure)"
        recordHistory(.screenshot, target: "Upwork", details: details, timestamp: evt.detectedAt)
        lastScreenshotText = screenshotWatcher.formatLastScreenshot()
    }

    public func toggleSingleItem(_ entry: CatalogEntry) {
        let nextBlocked = !entry.isBlocked
        if ActiveCatalogService.setBlocked(settings: &settings, kind: entry.kind, key: entry.key, block: nextBlocked) {
            rebuildCatalogBlockedFlags()
            scheduleDebouncedSave()
            guardEngine.resetCooldowns()
            recordHistory(
                .blockAllow,
                target: entry.displayName,
                details: nextBlocked ? "Changed: Allowed -> Blocked" : "Changed: Blocked -> Allowed"
            )
            triggerGuardSweep()
        }
    }

    public func addCustomBlockedSite() {
        let normalized = AppSettings.normalizeDomainKey(newSiteInput)
        guard !normalized.isEmpty else { return }
        newSiteInput = ""
        if ActiveCatalogService.setBlocked(settings: &settings, kind: .site, key: normalized, block: true) {
            rebuildCatalogBlockedFlags()
            scheduleDebouncedSave()
            guardEngine.resetCooldowns()
            recordHistory(.blockAllow, target: normalized, details: "Added custom domain to Blocked list")
            triggerGuardSweep()
        }
    }

    public func bulkUpdateSelected(block: Bool) {
        let chosen = allCatalogEntries.filter { selectedEntryIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let pairs = chosen.map { ($0.kind, $0.key) }
        let changed = ActiveCatalogService.bulkSetBlocked(settings: &settings, items: pairs, block: block)
        selectedEntryIDs.removeAll()
        if changed > 0 {
            rebuildCatalogBlockedFlags()
            scheduleDebouncedSave()
            guardEngine.resetCooldowns()
            let names = chosen.prefix(4).map(\.displayName).joined(separator: ", ")
            let suffix = chosen.count > 4 ? " (+\(chosen.count - 4) more)" : ""
            recordHistory(.blockAllow, target: "\(changed) item(s)", details: (block ? "Bulk Blocked: " : "Bulk Allowed: ") + names + suffix)
            triggerGuardSweep()
        }
    }

    private func rebuildCatalogBlockedFlags() {
        let blockedApps = Set(settings.protectedAppNames.map { $0.lowercased() })
        let blockedSites = Set(settings.blockedDomains.map { $0.lowercased() })

        var updated: [CatalogEntry] = []
        var seenSites = Set<String>()

        for e in allCatalogEntries {
            let isBlocked: Bool
            if e.kind == .app {
                isBlocked = blockedApps.contains(e.key.lowercased())
            } else {
                isBlocked = blockedSites.contains(e.key.lowercased())
                    || ActiveCatalogService.matchesBlockedSite(title: e.detail, blockedDomains: settings.blockedDomains)
            }
            if !e.isActiveNow && !isBlocked { continue }
            updated.append(CatalogEntry(
                key: e.key,
                displayName: e.displayName,
                kind: e.kind,
                detail: e.detail,
                isActiveNow: e.isActiveNow,
                isBlocked: isBlocked
            ))
            if e.kind == .site { seenSites.insert(e.key.lowercased()) }
        }

        for domain in settings.blockedDomains {
            if seenSites.insert(domain.lowercased()).inserted {
                updated.append(CatalogEntry(
                    key: domain,
                    displayName: domain,
                    kind: .site,
                    detail: "Blocked domain",
                    isActiveNow: false,
                    isBlocked: true
                ))
            }
        }

        allCatalogEntries = updated
    }

    public func updateSettings(_ mutate: (inout AppSettings) -> Void, logTarget: String, logDetail: String) {
        let prevLogin = settings.runAtLogin
        let prevHotkey = settings.enableGlobalHotkey
        mutate(&settings)
        settings.normalize()

        if !settings.alwaysHideDockWhenBlockedOpen {
            dockShield.restoreOriginalState()
            dockShielded = false
            lastDockShielded = false
        }

        if prevLogin != settings.runAtLogin && persistSettings {
            let ok = MacLoginItemService.setEnabled(settings.runAtLogin)
            if !ok {
                settings.runAtLogin = prevLogin
                statusBannerMessage = "Move ScreenShield.app to /Applications first to enable Start at Login."
            }
        }

        if prevHotkey != settings.enableGlobalHotkey {
            onHotkeyPreferenceChanged?(settings.enableGlobalHotkey)
        }

        guardEngine.resetCooldowns()
        applyCaptureExclusionToHostWindow()
        scheduleDebouncedSave()
        recordHistory(.setting, target: logTarget, details: logDetail)
        triggerGuardSweep()
    }

    public func runLiveVerification() {
        guard let win = hostWindow else { return }
        let sharingOk = win.sharingType == .none
        let frame = win.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.maxY
        let quartzRect = CGRect(
            x: frame.origin.x + 20,
            y: primaryHeight - frame.maxY + 20,
            width: min(160, max(40, frame.width - 40)),
            height: min(80, max(40, frame.height - 40))
        )

        let capture = MacCaptureExclusion.verifyRegionExcludesColor(quartzRect: quartzRect)
        let msg = """
        Shield Flag (NSWindow.sharingType): \(sharingOk ? "ACTIVE (.none)" : "OFF (.readOnly)")
        Dock Auto-Hide Shield: \(settings.alwaysHideDockWhenBlockedOpen ? "ENABLED" : "OFF")
        Screenshot Check: \(capture.summary)
        """
        recordHistory(.verify, target: "Capture Check", details: capture.summary)

        let alert = NSAlert()
        alert.messageText = (sharingOk && (capture.passed || capture.captureUnavailable)) ? "ScreenShield Verified" : "ScreenShield Check Result"
        alert.informativeText = msg
        alert.alertStyle = sharingOk ? .informational : .warning
        alert.runModal()
    }

    public func checkForUpdatesInteractive() async {
        isCheckingUpdates = true
        defer { isCheckingUpdates = false }

        let res = await updateService.checkForUpdate()
        recordHistory(.update, target: res.assetName, details: res.message)

        let alert = NSAlert()
        if res.updateAvailable, let urlStr = res.downloadURL, let url = URL(string: urlStr) {
            alert.messageText = "ScreenShield Update Available"
            alert.informativeText = "\(res.message)\n\nOpen the download link in your browser now?"
            alert.addButton(withTitle: "Download Update")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(url)
            }
        } else {
            alert.messageText = "ScreenShield \(updateService.currentVersion)"
            alert.informativeText = res.message
            alert.runModal()
        }
    }

    public func toggleHistorySort(_ column: HistorySortColumn) {
        if historySortBy == column {
            historySortAsc.toggle()
        } else {
            historySortBy = column
            historySortAsc = (column != .timestamp)
        }
        refreshHistoryView()
    }

    public func refreshHistoryView() {
        visibleHistoryEntries = historyStore.query(
            category: historyFilter,
            search: historySearch,
            sortBy: historySortBy,
            ascending: historySortAsc
        )
        totalHistoryCount = historyStore.count
    }

    public func copyFilteredHistoryCSV() {
        let csv = HistoryStore.exportCSV(visibleHistoryEntries)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(csv, forType: .string)
        appendLog("Copied \(visibleHistoryEntries.count) history row(s) as CSV.")
    }

    public func exportHistoryCSVWithDialog() {
        let panel = NSSavePanel()
        panel.title = "Export ScreenShield History"
        panel.nameFieldStringValue = "screenshield-history.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try HistoryStore.exportCSV(visibleHistoryEntries).write(to: url, atomically: true, encoding: .utf8)
                recordHistory(.system, target: "Export", details: "Exported \(visibleHistoryEntries.count) row(s) to \(url.lastPathComponent)")
            } catch {
                statusBannerMessage = "Could not export CSV: \(error.localizedDescription)"
            }
        }
    }

    public func clearHistory() {
        historyStore.clear()
        refreshHistoryView()
        appendLog("History cleared.")
    }

    public func copyActivityLog() {
        let text = activityLogLines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appendLog("Activity log copied to clipboard.")
    }

    public func clearActivityLog() {
        activityLogLines.removeAll()
    }

    private func recordHistory(_ type: HistoryEventType, target: String, details: String, timestamp: Date = Date()) {
        historyStore.record(type: type, target: target, details: details, timestamp: timestamp)
        appendLog("[\(type.displayLabel)] \(target): \(details)")
        refreshHistoryView()
    }

    private func appendLog(_ message: String) {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        activityLogLines.append("[\(fmt.string(from: Date()))] \(message)")
        if activityLogLines.count > 400 {
            activityLogLines.removeFirst(activityLogLines.count - 400)
        }
    }

    private func persistableSettingsSnapshot() -> AppSettings {
        var snap = settings.normalized()
        if isSnoozed {
            snap.excludeSelfFromCapture = excludeStateBeforeSnooze
        }
        return snap
    }

    private func scheduleDebouncedSave() {
        guard persistSettings else { return }
        hasPendingSave = true
        saveWorkItem?.cancel()
        let snap = persistableSettingsSnapshot()
        let url = settingsURL
        let item = DispatchWorkItem { [weak self] in
            try? snap.save(to: url)
            Task { @MainActor [weak self] in
                self?.hasPendingSave = false
            }
        }
        saveWorkItem = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    public func flushPendingSaveSync() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        guard persistSettings, hasPendingSave else { return }
        hasPendingSave = false
        try? persistableSettingsSnapshot().save(to: settingsURL)
    }
}
