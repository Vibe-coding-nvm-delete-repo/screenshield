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
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 700),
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

let startMinimized = cliArgs.contains("--minimized")
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = MainActor.assumeIsolated { AppDelegate(startMinimized: startMinimized) }
app.delegate = delegate
app.run()
