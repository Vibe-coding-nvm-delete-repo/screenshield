import AppKit
import Foundation
import ScreenShieldCore
import SwiftUI

// MARK: - CLI Modes (--smoke-test and --self-test)

private func runSmokeTest() -> Int32 {
    var settings = AppSettings()
    settings.normalize()

    let memHistory = HistoryStore(fileURL: nil, loadExisting: false)
    let fakeDock = DockShieldService(getState: { false }, setState: { _ in true })
    let watcher = UpworkScreenshotWatcher(watchDirectories: [], startImmediately: false)
    let engine = WindowGuardEngine(selfPID: 999)

    let primary = ScreenSnapshot(name: "Built-in", isPrimary: true, visibleFrame: RectBox(x: 0, y: 0, width: 1728, height: 1117))
    let windows = [
        WindowSnapshot(windowID: 1, pid: 101, appName: "Discord", title: "Discord", isVisible: true, isMinimizedOrHidden: false),
        WindowSnapshot(windowID: 2, pid: 102, appName: "Google Chrome", title: "WhatsApp - Google Chrome", isVisible: true, isMinimizedOrHidden: false, activeTabURL: "https://web.whatsapp.com")
    ]
    let running = [
        RunningAppSnapshot(pid: 100, appName: "Upwork", bundleIdentifier: "com.upwork.Upwork"),
        RunningAppSnapshot(pid: 101, appName: "Discord"),
        RunningAppSnapshot(pid: 102, appName: "Google Chrome")
    ]
    let snapshot = DesktopSnapshot(windows: windows, runningApps: running, screens: [primary])

    let catalog = ActiveCatalogService.buildCatalog(snapshot: snapshot, settings: settings, selfPID: 999)
    guard !catalog.isEmpty else {
        fputs("SMOKE_TEST_FAIL: empty catalog\n", stderr)
        return 1
    }

    let eval = engine.evaluate(snapshot: snapshot, settings: settings, now: Date())
    guard eval.upworkRunning && eval.shouldHideDock && eval.actions.count == 1 else {
        fputs("SMOKE_TEST_FAIL: guard evaluation mismatch\n", stderr)
        return 1
    }

    _ = fakeDock.applyDockShield(shouldHide: true)
    fakeDock.shutdown()
    memHistory.record(type: .system, target: "SmokeTest", details: "Verified all core flows")
    let csv = HistoryStore.exportCSV(memHistory.query())
    guard csv.contains("SmokeTest") else {
        fputs("SMOKE_TEST_FAIL: csv export failed\n", stderr)
        return 1
    }
    watcher.stop()

    print("SMOKE_TEST_OK")
    return 0
}

@MainActor
private func runSelfTest() -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let rect = NSRect(x: 120, y: 120, width: 220, height: 140)
    let win = NSWindow(
        contentRect: rect,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.backgroundColor = NSColor(srgbRed: 1.0, green: 0.0, blue: 1.0, alpha: 1.0)
    win.level = .floating
    win.orderFrontRegardless()
    win.displayIfNeeded()

    let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080
    let quartzInner = CGRect(
        x: rect.origin.x + 20,
        y: primaryHeight - rect.maxY + 20,
        width: rect.width - 40,
        height: rect.height - 40
    )

    // Baseline: sharingType = .readOnly
    let baselineSetOk = MacCaptureExclusion.apply(to: win, exclude: false)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    let baselineCap = MacCaptureExclusion.verifyRegionExcludesColor(quartzRect: quartzInner)

    // Shielded: sharingType = .none
    let shieldedSetOk = MacCaptureExclusion.apply(to: win, exclude: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    let shieldedCap = MacCaptureExclusion.verifyRegionExcludesColor(quartzRect: quartzInner)

    win.orderOut(nil)

    let sharingVerified = baselineSetOk && shieldedSetOk && win.sharingType == .none
    let captureUnavailable = baselineCap.captureUnavailable || shieldedCap.captureUnavailable
    let baselineSawWindow = !baselineCap.captureUnavailable && baselineCap.sentinelPixelsFound > (baselineCap.totalPixelsSampled / 2)
    let shieldedHidWindow = !shieldedCap.captureUnavailable && shieldedCap.passed

    let status: String
    let overallPass: Bool
    let exitCode: Int32
    if !sharingVerified {
        status = "FAILED_SHARING_TYPE"
        overallPass = false
        exitCode = 1
    } else if captureUnavailable {
        status = "INCONCLUSIVE_CAPTURE_UNAVAILABLE"
        overallPass = false
        exitCode = 2
    } else if baselineSawWindow && shieldedHidWindow {
        status = "PROVEN_EXCLUDED"
        overallPass = true
        exitCode = 0
    } else {
        status = "FAILED_PIXEL_VERIFICATION"
        overallPass = false
        exitCode = 1
    }

    let report: [String: Any] = [
        "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
        "status": status,
        "sharingTypeVerified": sharingVerified,
        "desktopCaptureAvailable": !captureUnavailable,
        "baseline": [
            "sharingType": "readOnly",
            "sentinelPixelsCaptured": baselineCap.sentinelPixelsFound,
            "totalPixels": baselineCap.totalPixelsSampled,
            "windowVisibleInScreenshot": baselineSawWindow,
            "summary": baselineCap.summary
        ],
        "shielded": [
            "sharingType": "none",
            "sentinelPixelsCaptured": shieldedCap.sentinelPixelsFound,
            "totalPixels": shieldedCap.totalPixelsSampled,
            "excludedFromScreenshot": shieldedHidWindow,
            "summary": shieldedCap.summary
        ],
        "overallPass": overallPass
    ]

    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
       let json = String(data: data, encoding: .utf8)
    {
        print(json)
    }
    return exitCode
}

@MainActor
private func captureWindowPNG(window: NSWindow, to url: URL) -> Bool {
    // Prefer real WindowServer capture (-l <windowNumber>) so we test actual macOS compositing;
    // fall back to NSView bitmap display cache if -l is unavailable.
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", url.path]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    if (try? proc.run()) != nil {
        proc.waitUntilExit()
        if proc.terminationStatus == 0, FileManager.default.fileExists(atPath: url.path) {
            return true
        }
    }

    guard let contentView = window.contentView,
          let rep = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else {
        return false
    }
    contentView.cacheDisplay(in: contentView.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    do {
        try png.write(to: url)
        return true
    } catch {
        return false
    }
}

@MainActor
private func captureScreenRectPNG(quartzRect: CGRect, to url: URL) -> Bool {
    let rx = Int(quartzRect.origin.x.rounded())
    let ry = Int(quartzRect.origin.y.rounded())
    let rw = max(16, Int(quartzRect.width.rounded()))
    let rh = max(16, Int(quartzRect.height.rounded()))
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-R", "\(rx),\(ry),\(rw),\(rh)", url.path]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    guard (try? proc.run()) != nil else { return false }
    proc.waitUntilExit()
    return proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
}

private func imagePixelDifferenceRatio(urlA: URL, urlB: URL) -> Double {
    guard let imgA = NSImage(contentsOf: urlA)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let imgB = NSImage(contentsOf: urlB)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        return 0.0
    }
    let w = min(imgA.width, imgB.width)
    let h = min(imgA.height, imgB.height)
    guard w > 0, h > 0 else { return 0.0 }

    let bpr = w * 4
    var bufA = [UInt8](repeating: 0, count: h * bpr)
    var bufB = [UInt8](repeating: 0, count: h * bpr)
    let cs = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue

    guard let ctxA = CGContext(data: &bufA, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info),
          let ctxB = CGContext(data: &bufB, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info) else {
        return 0.0
    }
    ctxA.draw(imgA, in: CGRect(x: 0, y: 0, width: w, height: h))
    ctxB.draw(imgB, in: CGRect(x: 0, y: 0, width: w, height: h))

    var changed = 0
    let total = w * h
    for i in stride(from: 0, to: bufA.count, by: 4) {
        let dr = abs(Int(bufA[i]) - Int(bufB[i]))
        let dg = abs(Int(bufA[i + 1]) - Int(bufB[i + 1]))
        let db = abs(Int(bufA[i + 2]) - Int(bufB[i + 2]))
        if dr > 10 || dg > 10 || db > 10 {
            changed += 1
        }
    }
    return Double(changed) / Double(total)
}

/// Comprehensive live macOS end-to-end verification (never touches live Application Support):
/// 1) Real SwiftUI MainWindow + 5 tabs + Menu Bar NSStatusItem + Carbon Cmd+Shift+H hotkey
/// 2) Real PNG screenshots of the rendered GUI + live `sharingType = .none` invisibility proof on MainWindow
/// 3) Real macOS Dock auto-hide toggle & restore round-trip (`CoreDockGet/SetAutoHideEnabled`)
/// 4) Real macOS app discovery + `NSRunningApplication.hide()` on live TextEdit + Dock-stays-hidden check
/// 5) Real UpworkScreenshotWatcher live file write detection
@MainActor
private func runLiveE2EVerify(outputDir: String) -> Int32 {
    let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
    try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

    let app = NSApplication.shared
    app.setActivationPolicy(.regular)

    var allPassed = true

    // 1. Real GUI + ViewModel (isolated, zero touch to live Application Support)
    var settings = AppSettings()
    settings.protectedAppNames = ["Discord", "Slack"]
    settings.blockedDomains = ["discord.com", "whatsapp.com"]
    let memHistory = HistoryStore(fileURL: nil, loadExisting: false)
    let fakeDock = DockShieldService(getState: { false }, setState: { _ in true })
    let watcher = UpworkScreenshotWatcher(watchDirectories: [], startImmediately: false)
    let vm = ShieldViewModel(
        settings: settings,
        persistSettings: false,
        historyStore: memHistory,
        dockShield: fakeDock,
        screenshotWatcher: watcher,
        startTimers: false
    )

    // Seed realistic data for visual inspection of all tabs
    vm.upworkRunning = true
    vm.dockShielded = true
    vm.lastScreenshotText = "Last SS: just now (12:00:05)"
    vm.allCatalogEntries = [
        CatalogEntry(key: "Discord", displayName: "Discord", kind: .app, detail: "Discord — #general", isActiveNow: true, isBlocked: true),
        CatalogEntry(key: "Google Chrome", displayName: "Google Chrome", kind: .app, detail: "Upwork — Work Diary", isActiveNow: true, isBlocked: false),
        CatalogEntry(key: "Xcode", displayName: "Xcode", kind: .app, detail: "ScreenShield.xcodeproj", isActiveNow: true, isBlocked: false),
        CatalogEntry(key: "whatsapp.com", displayName: "whatsapp.com", kind: .site, detail: "Google Chrome · WhatsApp Web", isActiveNow: true, isBlocked: true),
        CatalogEntry(key: "github.com", displayName: "github.com", kind: .site, detail: "Safari · screenshield repo", isActiveNow: true, isBlocked: false),
        CatalogEntry(key: "Slack", displayName: "Slack", kind: .app, detail: "Not currently open", isActiveNow: false, isBlocked: true)
    ]
    let now = Date()
    memHistory.record(type: .screenshot, target: "Upwork", details: "SS #1 (shot_01.png) · Shield ACTIVE · Dock hidden · 0 blocked exposed", timestamp: now.addingTimeInterval(-30))
    memHistory.record(type: .guardAction, target: "Discord", details: "Hiding blocked 'Discord' window while Upwork protection is active.", timestamp: now.addingTimeInterval(-95))
    memHistory.record(type: .dock, target: "macOS Dock", details: "Auto-hidden (blocked app/site open)", timestamp: now.addingTimeInterval(-96))
    memHistory.record(type: .blockAllow, target: "whatsapp.com", details: "Added custom domain to Blocked list", timestamp: now.addingTimeInterval(-300))
    vm.refreshHistoryView()

    let window = NSWindow(
        contentRect: NSRect(x: 120, y: 120, width: 1080, height: 680),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
    )
    window.title = "ScreenShield"
    window.contentViewController = NSHostingController(rootView: ContentView(vm: vm))
    window.center()
    vm.hostWindow = window

    // Real Menu Bar NSStatusItem + real Carbon Cmd+Shift+H hotkey
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    statusItem.button?.image = NSImage(systemSymbolName: "checkmark.shield.fill", accessibilityDescription: "ScreenShield")
    let menuBarCreated = statusItem.button != nil

    let hotKey = MacGlobalHotKey()
    let hotkeyRegistered = hotKey.register {}
    hotKey.unregister()

    // Show window unshielded ONLY to capture GUI screenshots of tabs
    _ = MacCaptureExclusion.apply(to: window, exclude: false)
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.6))

    var capturedTabs: [String: Bool] = [:]
    let tabCaptures: [(ShieldFilterTab, String)] = [
        (.all, "01-all-apps.png"),
        (.blocked, "02-blocked.png"),
        (.history, "03-history.png"),
        (.settings, "04-settings.png")
    ]
    for (tab, fileName) in tabCaptures {
        vm.activeTab = tab
        if tab == .history { vm.refreshHistoryView() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        capturedTabs[fileName] = captureWindowPNG(window: window, to: outURL.appendingPathComponent(fileName))
    }

    // 2. Real MainWindow capture-exclusion proof (compare screen rect visible vs sharingType = .none)
    vm.activeTab = .all
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080
    let wf = window.frame
    let windowQuartzRect = CGRect(
        x: wf.origin.x + 20,
        y: primaryHeight - wf.maxY + 40,
        width: max(200, wf.width - 40),
        height: max(200, wf.height - 60)
    )
    let visibleRectURL = outURL.appendingPathComponent("05-mainwindow-visible.png")
    let shieldedRectURL = outURL.appendingPathComponent("06-mainwindow-shielded-invisible.png")
    let capturedVisibleRect = captureScreenRectPNG(quartzRect: windowQuartzRect, to: visibleRectURL)

    let sharingApplied = MacCaptureExclusion.apply(to: window, exclude: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.35))
    let capturedShieldedRect = captureScreenRectPNG(quartzRect: windowQuartzRect, to: shieldedRectURL)
    let mainWindowDiffRatio = (capturedVisibleRect && capturedShieldedRect)
        ? imagePixelDifferenceRatio(urlA: visibleRectURL, urlB: shieldedRectURL)
        : 0.0
    // When ScreenShield vanishes into the desktop wallpaper behind it, > 30% of pixels in its bounds change dramatically.
    let mainWindowVanished = sharingApplied && window.sharingType == .none && window.isVisible && mainWindowDiffRatio > 0.30

    window.orderOut(nil)
    NSStatusBar.system.removeStatusItem(statusItem)
    vm.shutdown()

    // 3. Real macOS Dock Auto-Hide live round-trip test
    let coreDockAvailable = DockShieldService.isCoreDockAvailable
    let origDockState = DockShieldService.liveGetDockAutoHide()
    let toggledOk = DockShieldService.liveSetDockAutoHide(!origDockState)
    Thread.sleep(forTimeInterval: 0.25)
    let readAfterToggle = DockShieldService.liveGetDockAutoHide()
    let restoredOk = DockShieldService.liveSetDockAutoHide(origDockState)
    Thread.sleep(forTimeInterval: 0.25)
    let readAfterRestore = DockShieldService.liveGetDockAutoHide()
    let dockRoundTripPassed = toggledOk && restoredOk && (readAfterToggle == !origDockState) && (readAfterRestore == origDockState)

    // 4. Real macOS App Discovery + NSRunningApplication.hide() on live TextEdit
    var appDiscovered = false
    var appHiddenByGuard = false
    var dockKeptHiddenWhileAppHidden = false
    var textEditPID: Int32 = 0

    let launchProc = Process()
    launchProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launchProc.arguments = ["-a", "TextEdit"]
    try? launchProc.run()
    launchProc.waitUntilExit()

    let waitDeadline = Date().addingTimeInterval(6.0)
    while Date() < waitDeadline {
        if let te = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.TextEdit" }) {
            textEditPID = te.processIdentifier
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            break
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

    if textEditPID > 0 {
        let screens = MacWindowInspector.captureScreenSnapshots()
        let inspector = MacWindowInspector()
        let snap1 = inspector.captureDesktopSnapshot(screens: screens, includeBrowserTabs: false)
        appDiscovered = snap1.runningApps.contains { $0.pid == textEditPID }

        var guardSettings = AppSettings()
        guardSettings.onlyActWhenUpworkRunning = false
        guardSettings.nativeGuardAction = .autoMinimize
        guardSettings.alwaysHideDockWhenBlockedOpen = true
        guardSettings.protectedAppNames = ["TextEdit"]

        let liveEngine = WindowGuardEngine(selfPID: ProcessInfo.processInfo.processIdentifier)
        let eval1 = liveEngine.evaluate(snapshot: snap1, settings: guardSettings, now: Date())

        let hideOk = MacWindowActions.hideApplication(pid: textEditPID)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        let isHiddenNow = NSRunningApplication(processIdentifier: textEditPID)?.isHidden ?? false
        let snap2 = inspector.captureDesktopSnapshot(screens: screens, includeBrowserTabs: false)
        let eval2 = liveEngine.evaluate(snapshot: snap2, settings: guardSettings, now: Date().addingTimeInterval(20))
        appHiddenByGuard = hideOk && (isHiddenNow || eval2.exposedWindows.isEmpty) && eval1.shouldHideDock
        dockKeptHiddenWhileAppHidden = eval2.exposedWindows.isEmpty && eval2.shouldHideDock

        NSRunningApplication(processIdentifier: textEditPID)?.terminate()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    // 5. Real UpworkScreenshotWatcher live file write test
    let tmpWatchDir = FileManager.default.temporaryDirectory.appendingPathComponent("ss-e2e-upwork-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmpWatchDir, withIntermediateDirectories: true)
    let liveWatcher = UpworkScreenshotWatcher(watchDirectories: [tmpWatchDir], debounce: 0.5, startImmediately: false)
    let testPNG = tmpWatchDir.appendingPathComponent("upwork_ss_01.png")
    try? Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: testPNG)
    liveWatcher.scanOnce()
    let watcherDetectedLive = liveWatcher.sessionScreenshotCount == 1 && liveWatcher.lastScreenshotAt != nil
    liveWatcher.stop()
    try? FileManager.default.removeItem(at: tmpWatchDir)

    let allGuiShotsCaptured = capturedTabs.values.allSatisfy { $0 }
    allPassed = menuBarCreated
        && hotkeyRegistered
        && allGuiShotsCaptured
        && mainWindowVanished
        && dockRoundTripPassed
        && appDiscovered
        && appHiddenByGuard
        && dockKeptHiddenWhileAppHidden
        && watcherDetectedLive

    let report: [String: Any] = [
        "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
        "menuBarStatusItemCreated": menuBarCreated,
        "globalHotkeyCmdShiftHRegistered": hotkeyRegistered,
        "guiScreenshotsCaptured": capturedTabs,
        "mainWindowSharingTypeNone": window.sharingType == .none,
        "mainWindowPixelDiffVisibleVsShielded": (mainWindowDiffRatio * 1000).rounded() / 1000,
        "mainWindowVanishedFromScreenshot": mainWindowVanished,
        "dockCoreDockSymbolAvailable": coreDockAvailable,
        "dockOriginalAutoHide": origDockState,
        "dockAfterToggle": readAfterToggle,
        "dockAfterRestore": readAfterRestore,
        "dockRoundTripPassed": dockRoundTripPassed,
        "liveAppDiscoveryTextEdit": appDiscovered,
        "liveAppHideTextEditPassed": appHiddenByGuard,
        "dockStayedHiddenWhileAppHidden": dockKeptHiddenWhileAppHidden,
        "liveScreenshotWatcherPassed": watcherDetectedLive,
        "overallE2EPass": allPassed
    ]

    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
       let json = String(data: data, encoding: .utf8)
    {
        try? data.write(to: outURL.appendingPathComponent("e2e-report.json"))
        print(json)
    }

    return allPassed ? 0 : 1
}

// MARK: - AppDelegate (Window, Menu Bar, Global Hotkey, Signal-Safe Dock Restore)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let startMinimized: Bool
    private var vm: ShieldViewModel!
    private var window: NSWindow!
    private var statusItem: NSStatusItem!
    private let globalHotKey = MacGlobalHotKey()
    private var forceQuit = false
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    init(startMinimized: Bool) {
        self.startMinimized = startMinimized
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let (loaded, warning) = AppSettings.load()
        vm = ShieldViewModel(settings: loaded)

        let rootView = ContentView(vm: vm)
        let hosting = NSHostingController(rootView: rootView)

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ScreenShield"
        window.minSize = NSSize(width: 860, height: 580)
        window.contentViewController = hosting
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()

        vm.hostWindow = window
        vm.applyCaptureExclusionToHostWindow()
        vm.onShieldStateChanged = { [weak self] in self?.refreshMenuBarTooltip() }
        vm.onHotkeyPreferenceChanged = { [weak self] enabled in self?.syncGlobalHotKey(enabled: enabled) }

        setupMenuBar()
        syncGlobalHotKey(enabled: vm.settings.enableGlobalHotkey)
        installSignalHandlers()
        MacNotificationHelper.requestPermissionIfBundled()

        if let warning {
            vm.statusBannerMessage = warning
        }

        if !startMinimized {
            showMainWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        globalHotKey.unregister()
        vm?.shutdown()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !forceQuit && vm.settings.minimizeToMenuBarOnClose {
            window.orderOut(nil)
            return false
        }
        return true
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "checkmark.shield.fill", accessibilityDescription: "ScreenShield")
            button.action = #selector(onStatusBarClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        refreshMenuBarTooltip()
    }

    private func buildMenuBarMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open ScreenShield (Cmd+Shift+H)", action: #selector(onMenuOpen), keyEquivalent: "")
        let lastSS = NSMenuItem(title: vm.lastScreenshotText, action: nil, keyEquivalent: "")
        lastSS.isEnabled = false
        menu.addItem(lastSS)
        menu.addItem(.separator())

        menu.addItem(withTitle: vm.settings.excludeSelfFromCapture ? "Pause Shield" : "Enable Shield", action: #selector(onMenuToggleShield), keyEquivalent: "")

        let snoozeItem = NSMenuItem(title: "Snooze Protection", action: nil, keyEquivalent: "")
        let snoozeSub = NSMenu()
        snoozeSub.addItem(withTitle: "15 minutes", action: #selector(onMenuSnooze15), keyEquivalent: "")
        snoozeSub.addItem(withTitle: "30 minutes", action: #selector(onMenuSnooze30), keyEquivalent: "")
        snoozeSub.addItem(withTitle: "1 hour", action: #selector(onMenuSnooze60), keyEquivalent: "")
        snoozeSub.addItem(.separator())
        snoozeSub.addItem(withTitle: "Resume Now", action: #selector(onMenuResume), keyEquivalent: "")
        snoozeItem.submenu = snoozeSub
        menu.addItem(snoozeItem)

        menu.addItem(withTitle: "Verify Protection Now", action: #selector(onMenuVerify), keyEquivalent: "")
        menu.addItem(withTitle: "Check for Updates (\(vm.updateService.currentVersion))", action: #selector(onMenuCheckUpdates), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ScreenShield", action: #selector(onMenuQuit), keyEquivalent: "q")

        for item in menu.items {
            item.target = self
            item.submenu?.items.forEach { $0.target = self }
        }
        return menu
    }

    @objc private func onStatusBarClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            toggleWindowVisibility()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            statusItem.menu = buildMenuBarMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggleWindowVisibility()
        }
    }

    @objc private func onMenuOpen() { showMainWindow() }
    @objc private func onMenuToggleShield() { vm.toggleCaptureExclusion() }
    @objc private func onMenuSnooze15() { vm.snoozeProtection(minutes: 15) }
    @objc private func onMenuSnooze30() { vm.snoozeProtection(minutes: 30) }
    @objc private func onMenuSnooze60() { vm.snoozeProtection(minutes: 60) }
    @objc private func onMenuResume() { vm.resumeFromSnooze(expired: false) }
    @objc private func onMenuVerify() { showMainWindow(); vm.runLiveVerification() }
    @objc private func onMenuCheckUpdates() { showMainWindow(); Task { await vm.checkForUpdatesInteractive() } }
    @objc private func onMenuQuit() {
        forceQuit = true
        NSApp.terminate(nil)
    }

    private func showMainWindow() {
        vm.applyCaptureExclusionToHostWindow()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func toggleWindowVisibility() {
        if window.isVisible && NSApp.isActive {
            window.orderOut(nil)
        } else {
            showMainWindow()
        }
    }

    private func syncGlobalHotKey(enabled: Bool) {
        if enabled {
            globalHotKey.register { [weak self] in
                Task { @MainActor [weak self] in self?.toggleWindowVisibility() }
            }
        } else {
            globalHotKey.unregister()
        }
    }

    private func refreshMenuBarTooltip() {
        let state = vm.isSnoozed
            ? "Snoozed (\(vm.snoozeCountdownText))"
            : (vm.settings.excludeSelfFromCapture ? "Protected" : "Paused")
        statusItem?.button?.toolTip = "ScreenShield — \(state)"
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.forceQuit = true
            self?.vm?.shutdown()
            NSApp.terminate(nil)
        }
        term.resume()
        sigTermSource = term

        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.forceQuit = true
            self?.vm?.shutdown()
            NSApp.terminate(nil)
        }
        intr.resume()
        sigIntSource = intr
    }
}

// MARK: - Top-Level Entry Point

let cliArgs = CommandLine.arguments
if cliArgs.contains("--smoke-test") {
    exit(runSmokeTest())
}

if cliArgs.contains("--self-test") {
    let code = MainActor.assumeIsolated { runSelfTest() }
    exit(code)
}

if let idx = cliArgs.firstIndex(of: "--e2e-verify") {
    let outDir = (idx + 1 < cliArgs.count) ? cliArgs[idx + 1] : "/tmp/screenshield-e2e"
    let code = MainActor.assumeIsolated { runLiveE2EVerify(outputDir: outDir) }
    exit(code)
}

let startMinimized = cliArgs.contains("--minimized")
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = MainActor.assumeIsolated { AppDelegate(startMinimized: startMinimized) }
app.delegate = delegate
app.run()
