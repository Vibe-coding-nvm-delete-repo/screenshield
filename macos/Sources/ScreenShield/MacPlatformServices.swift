import AppKit
import ApplicationServices
import Carbon
import Foundation
import ScreenShieldCore
import ServiceManagement
import UserNotifications

public struct CaptureVerificationResult: Sendable {
    public let passed: Bool
    public let sharingTypeConfirmed: Bool
    public let sentinelPixelsFound: Int
    public let totalPixelsSampled: Int
    public let summary: String
    public let captureUnavailable: Bool
}

public struct PermissionStatus: Equatable, Sendable {
    public let accessibilityGranted: Bool
    public let screenRecordingGranted: Bool
}

public final class MacWindowInspector: @unchecked Sendable {
    public init() {}

    /// Captures NSScreen.screens on the main actor and converts Cocoa bottom-left visibleFrames
    /// into Quartz top-left global coordinates so they match CGWindowListCopyWindowInfo & AXPosition.
    @MainActor
    public static func captureScreenSnapshots() -> [ScreenSnapshot] {
        let primaryHeight = Double(NSScreen.screens.first?.frame.height ?? 1080)
        return NSScreen.screens.enumerated().map { idx, scr in
            let f = scr.visibleFrame
            let name = scr.localizedName.isEmpty ? "Display \(idx + 1)" : scr.localizedName
            let quartzFrame = RectBox.fromCocoaGlobal(
                x: Double(f.origin.x),
                y: Double(f.origin.y),
                width: Double(f.size.width),
                height: Double(f.size.height),
                primaryScreenHeight: primaryHeight
            )
            return ScreenSnapshot(
                name: name,
                isPrimary: idx == 0,
                visibleFrame: quartzFrame
            )
        }
    }

    public func captureDesktopSnapshot(
        screens: [ScreenSnapshot],
        includeBrowserTabs: Bool = false
    ) -> DesktopSnapshot {
        let running = NSWorkspace.shared.runningApplications.map { app in
            RunningAppSnapshot(
                pid: app.processIdentifier,
                appName: app.localizedName ?? app.executableURL?.deletingPathExtension().lastPathComponent ?? "",
                bundleIdentifier: app.bundleIdentifier,
                isHidden: app.isHidden,
                isRegularApp: app.activationPolicy == .regular
            )
        }
        let appByPID: [Int32: RunningAppSnapshot] = Dictionary(uniqueKeysWithValues: running.map { ($0.pid, $0) })

        var windows: [WindowSnapshot] = []
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        if let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
            for info in rawList {
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                if layer != 0 { continue }

                let pid = Int32(info[kCGWindowOwnerPID as String] as? Int ?? 0)
                guard pid > 0 else { continue }

                let ownerName = (info[kCGWindowOwnerName as String] as? String)
                    ?? appByPID[pid]?.appName
                    ?? ""
                guard !ownerName.isEmpty else { continue }

                let windowID = UInt32(info[kCGWindowNumber as String] as? Int ?? 0)
                let title = info[kCGWindowName as String] as? String ?? ""
                let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
                if alpha <= 0.01 { continue }

                var bounds = RectBox(x: 0, y: 0, width: 0, height: 0)
                if let boundsDict = info[kCGWindowBounds as String] as? [String: Any] {
                    bounds = RectBox(
                        x: (boundsDict["X"] as? Double) ?? 0,
                        y: (boundsDict["Y"] as? Double) ?? 0,
                        width: (boundsDict["Width"] as? Double) ?? 0,
                        height: (boundsDict["Height"] as? Double) ?? 0
                    )
                }

                let appInfo = appByPID[pid]
                windows.append(WindowSnapshot(
                    windowID: windowID,
                    pid: pid,
                    appName: ownerName,
                    bundleIdentifier: appInfo?.bundleIdentifier,
                    title: title,
                    isVisible: true,
                    isMinimizedOrHidden: appInfo?.isHidden ?? false,
                    bounds: bounds,
                    activeTabURL: nil
                ))
            }
        }

        // Enrich browser windows with active tab title/URL via lightweight AppleScript only if requested
        var browserTabs: [BrowserTabSnapshot] = []
        if includeBrowserTabs {
            browserTabs = readOpenBrowserTabsSafe(runningApps: running)
            if !browserTabs.isEmpty {
                var activeByBrowser: [String: BrowserTabSnapshot] = [:]
                for tab in browserTabs where tab.isActive {
                    activeByBrowser[tab.browserName.lowercased()] = tab
                }
                windows = windows.map { win in
                    guard ActiveCatalogService.isBrowser(win.appName),
                          let tab = activeByBrowser[win.appName.lowercased()] else {
                        return win
                    }
                    let mergedTitle = win.title.isEmpty ? tab.title : win.title
                    return WindowSnapshot(
                        windowID: win.windowID,
                        pid: win.pid,
                        appName: win.appName,
                        bundleIdentifier: win.bundleIdentifier,
                        title: mergedTitle,
                        isVisible: win.isVisible,
                        isMinimizedOrHidden: win.isMinimizedOrHidden,
                        bounds: win.bounds,
                        activeTabURL: tab.url
                    )
                }
            }
        }

        return DesktopSnapshot(
            windows: windows,
            runningApps: running,
            browserTabs: browserTabs,
            screens: screens
        )
    }

    private func readOpenBrowserTabsSafe(runningApps: [RunningAppSnapshot]) -> [BrowserTabSnapshot] {
        var tabs: [BrowserTabSnapshot] = []
        let activeNames = Set(runningApps.filter { $0.isRegularApp }.map { $0.appName })

        let chromiumBrowsers = ["Google Chrome", "Brave Browser", "Microsoft Edge", "Arc", "Vivaldi", "Opera"]
        for browser in chromiumBrowsers where activeNames.contains(browser) {
            let script = """
            tell application "\(browser)"
                if (count of windows) > 0 then
                    set t to active tab of front window
                    return (title of t) & "|||" & (URL of t)
                end if
            end tell
            """
            if let out = runAppleScriptWithTimeout(script, timeoutSec: 1.0) {
                let parts = out.components(separatedBy: "|||")
                if parts.count == 2 {
                    tabs.append(BrowserTabSnapshot(browserName: browser, title: parts[0], url: parts[1], isActive: true))
                }
            }
        }

        if activeNames.contains("Safari") {
            let script = """
            tell application "Safari"
                if (count of windows) > 0 then
                    set t to current tab of front window
                    return (name of t) & "|||" & (URL of t)
                end if
            end tell
            """
            if let out = runAppleScriptWithTimeout(script, timeoutSec: 1.0) {
                let parts = out.components(separatedBy: "|||")
                if parts.count == 2 {
                    tabs.append(BrowserTabSnapshot(browserName: "Safari", title: parts[0], url: parts[1], isActive: true))
                }
            }
        }

        return tabs
    }

    private func runAppleScriptWithTimeout(_ source: String, timeoutSec: TimeInterval) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", source]
        let outPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(timeoutSec)
        while task.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if task.isRunning {
            task.terminate()
            return nil
        }
        guard task.terminationStatus == 0 else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }
}

public enum MacWindowActions {
    /// Hides or minimizes a blocked macOS application using a reliable 3-tier cascade:
    /// 1) Official `NSRunningApplication.hide()` (instant, zero permissions needed when another app is visible).
    /// 2) Accessibility `kAXMinimizedAttribute = true` on every window of `pid` (works even when the blocked app
    ///    is the only visible regular app on screen or ScreenShield is running quietly in the menu bar).
    /// 3) Activate Finder + retry `app.hide()` so macOS allows hiding the previously sole visible app.
    @discardableResult
    public static func hideApplication(pid: Int32) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }

        // Tier 1: Direct NSRunningApplication.hide()
        if app.hide(), waitUntilHidden(app, maxSeconds: 0.25) {
            return true
        }

        // Tier 2: Minimize all windows via Accessibility (AXUIElement) if granted
        var minimizedAny = false
        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let axWindows = windowsRef as? [AXUIElement]
            {
                for win in axWindows {
                    if AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                        minimizedAny = true
                    }
                }
            }
        }

        // Tier 3: Ensure another regular app (Finder) can hold focus, then hide again
        if !app.isHidden {
            if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
                _ = finder.activate(options: [])
            }
            _ = app.hide()
            _ = waitUntilHidden(app, maxSeconds: 0.30)
        }

        return app.isHidden || minimizedAny
    }

    private static func waitUntilHidden(_ app: NSRunningApplication, maxSeconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(maxSeconds)
        while Date() < deadline {
            if app.isHidden { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return app.isHidden
    }

    /// Moves the frontmost window of `pid` onto `targetScreen` via macOS Accessibility (AXUIElement).
    @discardableResult
    public static func moveWindowToScreen(pid: Int32, windowBounds: RectBox, targetScreen: ScreenSnapshot) -> Bool {
        guard AXIsProcessTrusted() else { return false }

        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement],
              let firstWindow = axWindows.first else {
            return false
        }

        let w = windowBounds.width > 50 ? min(windowBounds.width, targetScreen.visibleFrame.width) : min(1100, targetScreen.visibleFrame.width)
        let h = windowBounds.height > 50 ? min(windowBounds.height, targetScreen.visibleFrame.height) : min(750, targetScreen.visibleFrame.height)
        // targetScreen.visibleFrame is already in Quartz top-left coordinates (matching AXPosition).
        let targetX = targetScreen.visibleFrame.x + max(0, (targetScreen.visibleFrame.width - w) / 2.0)
        let targetY = targetScreen.visibleFrame.y + max(0, (targetScreen.visibleFrame.height - h) / 2.0)

        var pos = CGPoint(x: targetX, y: targetY)
        var size = CGSize(width: w, height: h)
        guard let posVal = AXValueCreate(.cgPoint, &pos),
              let sizeVal = AXValueCreate(.cgSize, &size) else {
            return false
        }

        let r1 = AXUIElementSetAttributeValue(firstWindow, kAXPositionAttribute as CFString, posVal)
        let r2 = AXUIElementSetAttributeValue(firstWindow, kAXSizeAttribute as CFString, sizeVal)
        return r1 == .success || r2 == .success
    }

    private static let pauseKeywords = ["stop", "pause", "turn off"]

    public static func matchesPauseControl(_ title: String) -> Bool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if lower.contains("close") || lower.contains("minimize") || lower.contains("maximize") {
            return false
        }
        return pauseKeywords.contains { lower.contains($0) }
    }

    /// Searches Upwork's Accessibility tree for an active Stop/Pause button and presses it.
    public static func tryPauseUpwork(runningApps: [RunningAppSnapshot], upworkAppNames: [String]) -> (found: Bool, paused: Bool, message: String) {
        let targets = Set(upworkAppNames.map { $0.lowercased() })
        let upworkApps = runningApps.filter { app in
            targets.contains(app.appName.lowercased())
                || (app.bundleIdentifier?.lowercased().hasPrefix("com.upwork.") ?? false)
        }
        guard !upworkApps.isEmpty else {
            return (false, false, "No running Upwork Time Tracker found.")
        }
        guard AXIsProcessTrusted() else {
            return (true, false, "Grant Accessibility permission in System Settings to auto-pause Upwork.")
        }

        for app in upworkApps {
            let root = AXUIElementCreateApplication(app.pid)
            if let btn = findPauseButton(in: root, depth: 0) {
                let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
                if err == .success {
                    return (true, true, "Pressed Upwork Stop/Pause control via Accessibility.")
                }
            }
        }
        return (true, false, "Upwork window found, but no active Stop/Pause button matched.")
    }

    private static func findPauseButton(in element: AXUIElement, depth: Int) -> AXUIElement? {
        if depth > 6 { return nil }

        var roleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? ""

        if role == (kAXButtonRole as String) || role == (kAXCheckBoxRole as String) {
            var titleRef: CFTypeRef?
            var descRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
            _ = AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &descRef)
            let label = (titleRef as? String) ?? (descRef as? String) ?? ""
            if matchesPauseControl(label) {
                return element
            }
        }

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }

        for child in children.prefix(60) {
            if let match = findPauseButton(in: child, depth: depth + 1) {
                return match
            }
        }
        return nil
    }
}

public enum MacCaptureExclusion {
    @MainActor
    @discardableResult
    public static func apply(to window: NSWindow, exclude: Bool) -> Bool {
        let desired: NSWindow.SharingType = exclude ? .none : .readOnly
        window.sharingType = desired
        return window.sharingType == desired
    }

    /// Captures a screen region using macOS's official `/usr/sbin/screencapture` (compatible with macOS 13 through 15+ Sequoia)
    /// and counts pixels matching `sentinelRGB` within `tolerance`.
    public static func verifyRegionExcludesColor(
        quartzRect: CGRect,
        sentinelRGB: (r: UInt8, g: UInt8, b: UInt8) = (255, 0, 255),
        tolerance: Int = 12
    ) -> CaptureVerificationResult {
        guard quartzRect.width > 4, quartzRect.height > 4 else {
            return CaptureVerificationResult(
                passed: false,
                sharingTypeConfirmed: false,
                sentinelPixelsFound: 0,
                totalPixelsSampled: 0,
                summary: "Invalid verification bounds.",
                captureUnavailable: true
            )
        }

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("screenshield-verify-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let rx = Int(quartzRect.origin.x.rounded())
        let ry = Int(quartzRect.origin.y.rounded())
        let rw = max(8, Int(quartzRect.width.rounded()))
        let rh = max(8, Int(quartzRect.height.rounded()))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-R", "\(rx),\(ry),\(rw),\(rh)", tmpURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return CaptureVerificationResult(
                passed: false,
                sharingTypeConfirmed: true,
                sentinelPixelsFound: 0,
                totalPixelsSampled: 0,
                summary: "Screen capture unavailable (\(error.localizedDescription)).",
                captureUnavailable: true
            )
        }

        guard proc.terminationStatus == 0,
              FileManager.default.fileExists(atPath: tmpURL.path),
              let nsImage = NSImage(contentsOf: tmpURL),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return CaptureVerificationResult(
                passed: false,
                sharingTypeConfirmed: true,
                sentinelPixelsFound: 0,
                totalPixelsSampled: 0,
                summary: "Screen capture unavailable (grant Screen Recording permission or unlock display).",
                captureUnavailable: true
            )
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            return CaptureVerificationResult(
                passed: false,
                sharingTypeConfirmed: true,
                sentinelPixelsFound: 0,
                totalPixelsSampled: 0,
                summary: "Screen capture returned empty image (Screen Recording permission may be required).",
                captureUnavailable: true
            )
        }

        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CaptureVerificationResult(
                passed: false,
                sharingTypeConfirmed: true,
                sentinelPixelsFound: 0,
                totalPixelsSampled: 0,
                summary: "Could not inspect captured image buffer.",
                captureUnavailable: true
            )
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var matches = 0
        let total = width * height
        for i in stride(from: 0, to: buffer.count, by: 4) {
            let r = Int(buffer[i])
            let g = Int(buffer[i + 1])
            let b = Int(buffer[i + 2])
            if abs(r - Int(sentinelRGB.r)) <= tolerance
                && abs(g - Int(sentinelRGB.g)) <= tolerance
                && abs(b - Int(sentinelRGB.b)) <= tolerance
            {
                matches += 1
            }
        }

        let passed = total > 0 && matches == 0
        let summary = passed
            ? "PASS: 0/\(total) sentinel pixels leaked into macOS screenshot capture."
            : "FAIL: \(matches)/\(total) sentinel pixels were visible in macOS screenshot capture."

        return CaptureVerificationResult(
            passed: passed,
            sharingTypeConfirmed: true,
            sentinelPixelsFound: matches,
            totalPixelsSampled: total,
            summary: summary,
            captureUnavailable: false
        )
    }
}

public enum MacLoginItemService {
    public static func isEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    public static func setEnabled(_ enable: Bool) -> Bool {
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            return false
        }
    }
}

public enum MacPermissionsHelper {
    public static func currentStatus() -> PermissionStatus {
        PermissionStatus(
            accessibilityGranted: AXIsProcessTrusted(),
            screenRecordingGranted: CGPreflightScreenCaptureAccess()
        )
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openScreenRecordingSettings() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}

public enum MacNotificationHelper {
    public static func requestPermissionIfBundled() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public static func post(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

/// System-wide Cmd+Shift+H global hotkey via Carbon RegisterEventHotKey (zero Accessibility permission needed).
public final class MacGlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    private static var activeInstance: MacGlobalHotKey?

    public init() {}

    deinit {
        unregister()
    }

    @discardableResult
    public func register(onTrigger: @escaping () -> Void) -> Bool {
        unregister()
        self.onTrigger = onTrigger
        Self.activeInstance = self

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, _, _ in
            DispatchQueue.main.async {
                MacGlobalHotKey.activeInstance?.onTrigger?()
            }
            return noErr
        }

        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            nil,
            &eventHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x53534844), id: 1) // 'SSHD'
        // kVK_ANSI_H = 0x04
        let regStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_H),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        return handlerStatus == noErr && regStatus == noErr
    }

    public func unregister() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
    }
}
