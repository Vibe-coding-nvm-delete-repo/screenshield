import Foundation
import XCTest
@testable import ScreenShieldCore

final class ScreenShieldCoreTests: XCTestCase {
    private let primaryScreen = ScreenSnapshot(name: "Built-in", isPrimary: true, visibleFrame: RectBox(x: 0, y: 0, width: 1728, height: 1117))
    private let secondaryScreen1 = ScreenSnapshot(name: "Studio Display", isPrimary: false, visibleFrame: RectBox(x: 1728, y: 0, width: 2560, height: 1440))
    private let secondaryScreen2 = ScreenSnapshot(name: "LG 4K", isPrimary: false, visibleFrame: RectBox(x: 4288, y: 0, width: 1920, height: 1080))

    // MARK: - Settings Tests

    func testSettingsNormalizationAndRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-settings-\(UUID().uuidString)")
        let fileURL = tempDir.appendingPathComponent("settings.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var s = AppSettings()
        s.protectedAppNames = ["Discord.app", "discord", " ", "Slack.APP"]
        s.blockedDomains = ["https://www.Instagram.com/direct/", "INSTAGRAM.COM", "whatsapp.com"]
        s.upworkAppNames = []
        s.guardCooldownSeconds = 0
        try s.save(to: fileURL)

        let (loaded, warning) = AppSettings.load(from: fileURL)
        XCTAssertNil(warning)
        XCTAssertEqual(loaded.protectedAppNames, ["Discord", "Slack"])
        XCTAssertEqual(loaded.blockedDomains, ["instagram.com", "whatsapp.com"])
        XCTAssertEqual(loaded.upworkAppNames, ["Upwork"])
        XCTAssertEqual(loaded.guardCooldownSeconds, 15)
    }

    func testSettingsLoadCorruptFileRecoversDefaultsWithWarning() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("ss-corrupt-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try "{not valid json!!!".write(to: fileURL, atomically: true, encoding: .utf8)

        let (loaded, warning) = AppSettings.load(from: fileURL)
        XCTAssertNotNil(warning)
        XCTAssertTrue(loaded.excludeSelfFromCapture)
        XCTAssertEqual(loaded.upworkAppNames, ["Upwork"])
    }

    // MARK: - Catalog & Domain Matching Tests (All Hardened Deep-Audit Edge Cases)

    func testExtractSiteKeyIgnoresVersionsPricesAndFilenames() {
        XCTAssertEqual(ActiveCatalogService.extractSiteKeyFromTitle("Release v2.1.0 - Discord - Google Chrome"), "discord.com")
        XCTAssertEqual(ActiveCatalogService.extractSiteKeyFromTitle("Swift 5.9 Guide - Discord - Safari"), "discord.com")
        XCTAssertEqual(ActiveCatalogService.extractSiteKeyFromTitle("Budget $19.99 - Google Sheets - Google Chrome"), "Google Sheets")
        XCTAssertEqual(ActiveCatalogService.extractSiteKeyFromTitle("report.pdf - Google Drive - Google Chrome"), "Google Drive")
        XCTAssertEqual(ActiveCatalogService.extractSiteKey(title: "Some Title", url: "https://web.whatsapp.com/chat"), "web.whatsapp.com")
    }

    func testMatchesBlockedSiteAvoidsSubdomainFalsePositivesAndMatchesBrandSubdomains() {
        XCTAssertFalse(ActiveCatalogService.matchesBlockedSite(title: "Upwork Email Settings - Google Chrome", blockedDomains: ["mail.google.com"]))
        XCTAssertFalse(ActiveCatalogService.matchesBlockedSite(title: "React Docs - Getting Started - Safari", blockedDomains: ["docs.google.com"]))
        XCTAssertTrue(ActiveCatalogService.matchesBlockedSite(title: "Inbox (3) - Gmail - Google Chrome", blockedDomains: ["mail.google.com"]))
        XCTAssertTrue(ActiveCatalogService.matchesBlockedSite(title: "WhatsApp - Google Chrome", blockedDomains: ["web.whatsapp.com"]))
        XCTAssertTrue(ActiveCatalogService.matchesBlockedSite(title: "Slack | #general - Arc", blockedDomains: ["app.slack.com"]))
        XCTAssertTrue(ActiveCatalogService.matchesBlockedSite(title: "Private Chat", url: "https://ptb.discord.com/channels/@me", blockedDomains: ["discord.com"]))
    }

    func testCatalogBuildFilterAndBulkOperations() {
        var settings = AppSettings()
        settings.protectedAppNames = ["Discord"]
        settings.blockedDomains = ["discord.com"]

        let snapshot = DesktopSnapshot(
            windows: [
                WindowSnapshot(windowID: 1, pid: 101, appName: "Google Chrome", title: "WhatsApp - Google Chrome", activeTabURL: "https://web.whatsapp.com"),
                WindowSnapshot(windowID: 2, pid: 102, appName: "Discord", title: "Discord"),
                WindowSnapshot(windowID: 3, pid: 103, appName: "Xcode", title: "ScreenShield.xcodeproj"),
                WindowSnapshot(windowID: 4, pid: 999, appName: "ScreenShield", title: "ScreenShield")
            ],
            runningApps: [
                RunningAppSnapshot(pid: 101, appName: "Google Chrome"),
                RunningAppSnapshot(pid: 102, appName: "Discord"),
                RunningAppSnapshot(pid: 103, appName: "Xcode"),
                RunningAppSnapshot(pid: 999, appName: "ScreenShield")
            ],
            screens: [primaryScreen]
        )

        let all = ActiveCatalogService.buildCatalog(snapshot: snapshot, settings: settings, selfPID: 999)
        let allowed = ActiveCatalogService.filter(all, tab: .allowed, searchQuery: "")
        let blocked = ActiveCatalogService.filter(all, tab: .blocked, searchQuery: "")

        XCTAssertTrue(allowed.contains { $0.key == "Xcode" && $0.kind == .app })
        XCTAssertTrue(blocked.contains { $0.key == "Discord" && $0.kind == .app })
        XCTAssertFalse(all.contains { $0.key == "ScreenShield" })

        let added = ActiveCatalogService.bulkSetBlocked(settings: &settings, items: [(.app, "Spotify.app"), (.site, "https://www.reddit.com/r/swift")], block: true)
        XCTAssertEqual(added, 2)
        XCTAssertTrue(settings.protectedAppNames.contains("Spotify"))
        XCTAssertTrue(settings.blockedDomains.contains("reddit.com"))
    }

    // MARK: - Window Guard Engine Tests

    func testMinimizedOrHiddenBlockedAppStillHidesDockWithoutSpammingActions() {
        let engine = WindowGuardEngine(selfPID: 999)
        var settings = AppSettings()
        settings.nativeGuardEnabled = true
        settings.onlyActWhenUpworkRunning = true
        settings.alwaysHideDockWhenBlockedOpen = true
        settings.nativeGuardAction = .autoMinimize
        settings.protectedAppNames = ["Discord"]

        let snapshot = DesktopSnapshot(
            windows: [
                WindowSnapshot(windowID: 10, pid: 200, appName: "Discord", title: "Discord", isVisible: true, isMinimizedOrHidden: true, bounds: RectBox(x: 0, y: 0, width: 10, height: 10))
            ],
            runningApps: [
                RunningAppSnapshot(pid: 100, appName: "Upwork", bundleIdentifier: "com.upwork.Upwork"),
                RunningAppSnapshot(pid: 200, appName: "Discord", isHidden: true)
            ],
            screens: [primaryScreen]
        )

        let eval = engine.evaluate(snapshot: snapshot, settings: settings, now: Date())
        XCTAssertTrue(eval.upworkRunning)
        XCTAssertTrue(eval.exposedWindows.isEmpty)
        XCTAssertTrue(eval.actions.isEmpty)
        XCTAssertTrue(eval.shouldHideDock, "Dock must stay hidden while blocked app is hidden/minimized in Dock.")
    }

    func testUpworkDetectedByBundleIdentifierEvenIfLocalizedNameDiffers() {
        let engine = WindowGuardEngine(selfPID: 999)
        var settings = AppSettings()
        settings.onlyActWhenUpworkRunning = true
        settings.nativeGuardAction = .autoMinimize
        settings.protectedAppNames = ["Discord"]

        let snapshot = DesktopSnapshot(
            windows: [WindowSnapshot(windowID: 10, pid: 200, appName: "Discord", title: "Discord")],
            runningApps: [RunningAppSnapshot(pid: 100, appName: "Upwork Time Tracker", bundleIdentifier: "com.upwork.Upwork")],
            screens: [primaryScreen]
        )

        let eval = engine.evaluate(snapshot: snapshot, settings: settings, now: Date())
        XCTAssertTrue(eval.upworkRunning)
        XCTAssertEqual(eval.actions.count, 1)
        XCTAssertEqual(eval.actions[0].effectiveAction, .autoMinimize)
    }

    func testMoveToSecondaryMonitorSkipsWindowAlreadyOnThirdMonitorAndFailsClosedOnSingleDisplay() {
        let engine = WindowGuardEngine(selfPID: 999)
        var settings = AppSettings()
        settings.onlyActWhenUpworkRunning = false
        settings.nativeGuardAction = .moveToSecondaryMonitor
        settings.protectedAppNames = ["Discord"]

        let onThird = WindowSnapshot(windowID: 55, pid: 300, appName: "Discord", title: "Discord", bounds: RectBox(x: 4500, y: 150, width: 900, height: 700))
        let snap3 = DesktopSnapshot(windows: [onThird], runningApps: [], screens: [primaryScreen, secondaryScreen1, secondaryScreen2])
        let eval3 = engine.evaluate(snapshot: snap3, settings: settings, now: Date())
        XCTAssertTrue(eval3.actions.isEmpty, "Window already on a secondary display must not be moved.")

        let onPrimary = WindowSnapshot(windowID: 56, pid: 300, appName: "Discord", title: "Discord", bounds: RectBox(x: 200, y: 200, width: 900, height: 700))
        let snap1 = DesktopSnapshot(windows: [onPrimary], runningApps: [], screens: [primaryScreen])
        let eval1 = engine.evaluate(snapshot: snap1, settings: settings, now: Date())
        XCTAssertEqual(eval1.actions.count, 1)
        XCTAssertEqual(eval1.actions[0].effectiveAction, .alertOnly)
    }

    func testStackedAboveSecondaryMonitorQuartzCoordinateConversion() {
        // Primary MacBook screen: Cocoa frame (0, 0, 1728, 1117) -> Quartz (0, 0, 1728, 1117)
        // External Studio Display stacked ABOVE primary:
        // Cocoa visibleFrame (0, 1117, 2560, 1415) -> Quartz y = 1117 - (1117 + 1415) = -1415
        let primaryQuartz = RectBox.fromCocoaGlobal(x: 0, y: 0, width: 1728, height: 1092, primaryScreenHeight: 1117)
        let stackedAboveQuartz = RectBox.fromCocoaGlobal(x: 0, y: 1117, width: 2560, height: 1415, primaryScreenHeight: 1117)
        XCTAssertEqual(primaryQuartz.y, 25, accuracy: 0.1)
        XCTAssertEqual(stackedAboveQuartz.y, -1415, accuracy: 0.1)

        let primary = ScreenSnapshot(name: "Built-in", isPrimary: true, visibleFrame: primaryQuartz)
        let above = ScreenSnapshot(name: "Studio Display", isPrimary: false, visibleFrame: stackedAboveQuartz)

        let engine = WindowGuardEngine(selfPID: 999)
        var settings = AppSettings()
        settings.onlyActWhenUpworkRunning = false
        settings.nativeGuardAction = .moveToSecondaryMonitor
        settings.protectedAppNames = ["Discord"]

        // CGWindowListCopyWindowInfo reports a window on the upper display with negative Quartz Y
        let onUpperDisplay = WindowSnapshot(
            windowID: 77,
            pid: 300,
            appName: "Discord",
            title: "Discord",
            bounds: RectBox(x: 300, y: -1100, width: 900, height: 700)
        )
        let snap = DesktopSnapshot(windows: [onUpperDisplay], runningApps: [], screens: [primary, above])
        let eval = engine.evaluate(snapshot: snap, settings: settings, now: Date())
        XCTAssertTrue(eval.actions.isEmpty, "Window on vertically stacked secondary display (negative Quartz Y) must be recognized as already on secondary display.")
    }

    func testCooldownSuppressesRepeatActionsUntilElapsed() {
        let engine = WindowGuardEngine(selfPID: 999)
        var settings = AppSettings()
        settings.onlyActWhenUpworkRunning = false
        settings.guardCooldownSeconds = 10
        settings.nativeGuardAction = .alertOnly
        settings.protectedAppNames = ["Discord"]

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let snap = DesktopSnapshot(
            windows: [WindowSnapshot(windowID: 42, pid: 300, appName: "Discord", title: "Discord")],
            runningApps: [],
            screens: [primaryScreen]
        )

        XCTAssertEqual(engine.evaluate(snapshot: snap, settings: settings, now: t0).actions.count, 1)
        XCTAssertEqual(engine.evaluate(snapshot: snap, settings: settings, now: t0.addingTimeInterval(5)).actions.count, 0)
        XCTAssertEqual(engine.evaluate(snapshot: snap, settings: settings, now: t0.addingTimeInterval(11)).actions.count, 1)
    }

    // MARK: - Dock Shield Service Tests

    func testDockShieldIsIdempotentAndAlwaysRestoresOriginalState() {
        var osAutoHide = false
        var setCalls = 0

        let dock = DockShieldService(
            getState: { osAutoHide },
            setState: { next in
                osAutoHide = next
                setCalls += 1
                return true
            }
        )

        XCTAssertTrue(dock.applyDockShield(shouldHide: true))
        XCTAssertTrue(dock.applyDockShield(shouldHide: true))
        XCTAssertTrue(osAutoHide)
        XCTAssertEqual(setCalls, 1)

        dock.shutdown()
        XCTAssertFalse(osAutoHide)
        XCTAssertEqual(setCalls, 2)
    }

    func testDockShieldPreservesPreExistingUserAutoHide() {
        var osAutoHide = true
        var setCalls = 0

        let dock = DockShieldService(
            getState: { osAutoHide },
            setState: { next in
                osAutoHide = next
                setCalls += 1
                return true
            }
        )

        XCTAssertTrue(dock.applyDockShield(shouldHide: true))
        dock.shutdown()
        XCTAssertTrue(osAutoHide)
        XCTAssertEqual(setCalls, 0)
    }

    // MARK: - HistoryStore Burst Flush, Corrupt Line Tolerance & RFC 4180 CSV Tests

    func testHistoryStoreBurstFlushAndCorruptLineRecovery() throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("ss-hist-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        do {
            let store = HistoryStore(fileURL: tempFile, maxEntries: 500, loadExisting: false)
            for i in 0..<25 {
                store.record(type: .guardAction, target: "Discord", details: "Burst event #\(i)")
            }
            store.flushAndClose()
        }

        // Append corrupt JSON line to prove resilient reload
        let handle = try FileHandle(forWritingTo: tempFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{corrupt-line\n".utf8))
        try handle.close()

        let reloaded = HistoryStore(fileURL: tempFile, maxEntries: 500, loadExisting: true)
        XCTAssertEqual(reloaded.count, 25)
    }

    func testHistoryStoreExportCSVEscapesCommasAndQuotes() {
        let entry = HistoryEntry(
            timestamp: Date(timeIntervalSince1970: 1_760_000_000),
            type: .screenshot,
            target: "Upwork",
            details: "SS #1, \"quoted\" · 0 blocked"
        )
        let csv = HistoryStore.exportCSV([entry])
        XCTAssertTrue(csv.contains("Date,Time,Type,Target,Details"))
        XCTAssertTrue(csv.contains("\"SS #1, \"\"quoted\"\" · 0 blocked\""))
    }

    // MARK: - Upwork Screenshot Watcher Tests

    func testScreenshotWatcherDetectsImageDebouncesAndFormats50SecondsCleanly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-upwork-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var events: [UpworkScreenshotEvent] = []
        let watcher = UpworkScreenshotWatcher(watchDirectories: [dir], debounce: 3.0, startImmediately: false)
        watcher.onScreenshotDetected = { events.append($0) }

        XCTAssertTrue(watcher.isWatchingAnyFolder)
        XCTAssertEqual(watcher.formatLastScreenshot(), "Last SS: none yet")

        // Non-image ignored
        try "log".write(to: dir.appendingPathComponent("tracker.log"), atomically: true, encoding: .utf8)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        watcher.scanOnce(now: t0)
        XCTAssertTrue(events.isEmpty)

        // New PNG detected
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dir.appendingPathComponent("shot_01.png"))
        watcher.scanOnce(now: t0.addingTimeInterval(1))
        XCTAssertEqual(events.count, 1)

        // Rapid second image within debounce collapsed
        try Data([0xFF, 0xD8, 0xFF]).write(to: dir.appendingPathComponent("shot_02.jpg"))
        watcher.scanOnce(now: t0.addingTimeInterval(2))
        XCTAssertEqual(events.count, 1)

        // 50s later must NOT say "0m ago"
        let formatted50 = watcher.formatLastScreenshot(now: t0.addingTimeInterval(51))
        XCTAssertFalse(formatted50.contains("0m ago"))
        XCTAssertTrue(formatted50.contains("just now"))

        // Deduplication of nested directories
        let deduped = UpworkScreenshotWatcher.deduplicateNested([
            dir.appendingPathComponent("Upwork"),
            dir
        ])
        XCTAssertEqual(deduped.count, 1)
    }

    // MARK: - AppUpdateService Tests

    func testAppUpdateServiceUsesLatestEndpointAndComparesVersions() async {
        XCTAssertTrue(AppUpdateService.defaultReleaseAPIURL.absoluteString.hasSuffix("/releases/latest"))
        XCTAssertTrue(AppUpdateService.isRemoteVersionNewer(current: "v2.1.1", remote: "v2.2.0"))
        XCTAssertFalse(AppUpdateService.isRemoteVersionNewer(current: "v2.1.1", remote: "v2.1.1"))
        XCTAssertFalse(AppUpdateService.isRemoteVersionNewer(current: "v2.1.1", remote: "v2.1.0"))

        let json = """
        {
          "tag_name": "v2.2.0",
          "assets": [
            {
              "name": "ScreenShield-macOS.dmg",
              "browser_download_url": "https://github.com/example/ScreenShield-macOS.dmg",
              "digest": "sha256:ABCDEF"
            }
          ]
        }
        """
        let svc = AppUpdateService(currentVersion: "v2.1.1", fetchReleaseData: { Data(json.utf8) })
        let res = await svc.checkForUpdate()
        XCTAssertTrue(res.updateAvailable)
        XCTAssertEqual(res.remoteTag, "v2.2.0")
        XCTAssertEqual(res.assetName, "ScreenShield-macOS.dmg")
    }
}
