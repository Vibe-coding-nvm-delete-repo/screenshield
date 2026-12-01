import Foundation

public struct GuardActionItem: Equatable, Sendable {
    public let window: WindowSnapshot
    public let effectiveAction: NativeGuardAction
    public let reason: String
    public let targetScreen: ScreenSnapshot?

    public init(
        window: WindowSnapshot,
        effectiveAction: NativeGuardAction,
        reason: String,
        targetScreen: ScreenSnapshot? = nil
    ) {
        self.window = window
        self.effectiveAction = effectiveAction
        self.reason = reason
        self.targetScreen = targetScreen
    }
}

public struct GuardEvaluation: Equatable, Sendable {
    public let upworkRunning: Bool
    public let exposedWindows: [WindowSnapshot]
    public let actions: [GuardActionItem]
    public let statusSummary: String
    public let shouldHideDock: Bool

    public init(
        upworkRunning: Bool,
        exposedWindows: [WindowSnapshot],
        actions: [GuardActionItem],
        statusSummary: String,
        shouldHideDock: Bool = false
    ) {
        self.upworkRunning = upworkRunning
        self.exposedWindows = exposedWindows
        self.actions = actions
        self.statusSummary = statusSummary
        self.shouldHideDock = shouldHideDock
    }
}

public final class WindowGuardEngine: @unchecked Sendable {
    private let selfPID: Int32
    private var lastActionByWindowID: [UInt32: Date] = [:]

    public init(selfPID: Int32 = ProcessInfo.processInfo.processIdentifier) {
        self.selfPID = selfPID
    }

    public func resetCooldowns() {
        lastActionByWindowID.removeAll()
    }

    public func evaluate(
        snapshot: DesktopSnapshot,
        settings: AppSettings,
        now: Date = Date()
    ) -> GuardEvaluation {
        let upworkRunning = isUpworkRunning(snapshot: snapshot, upworkAppNames: settings.upworkAppNames)
        let protectedLower = Set(settings.protectedAppNames.map { $0.lowercased() })

        var exposed: [WindowSnapshot] = []
        var anyBlockedInDock = false

        for win in snapshot.windows {
            guard win.pid != selfPID, win.isVisible else { continue }
            let isSizeable = win.bounds.width > 50 && win.bounds.height > 50
            if !win.isMinimizedOrHidden && !isSizeable { continue }

            let isBlockedApp = protectedLower.contains(win.appName.lowercased())
            let isBlockedSite = !settings.blockedDomains.isEmpty
                && ActiveCatalogService.isBrowser(win.appName)
                && ActiveCatalogService.matchesBlockedSite(
                    title: win.title,
                    url: win.activeTabURL,
                    blockedDomains: settings.blockedDomains
                )

            if !isBlockedApp && !isBlockedSite { continue }

            // Even minimized/hidden blocked apps remain visible as icons in the macOS Dock.
            anyBlockedInDock = true

            if !win.isMinimizedOrHidden && isSizeable {
                exposed.append(win)
            }
        }

        // Also check running GUI apps (even if completely hidden/minimized with 0 on-screen CGWindows)
        if !anyBlockedInDock {
            for app in snapshot.runningApps where app.isRegularApp && app.pid != selfPID {
                if protectedLower.contains(app.appName.lowercased()) {
                    anyBlockedInDock = true
                    break
                }
            }
        }

        if !settings.nativeGuardEnabled {
            return GuardEvaluation(
                upworkRunning: upworkRunning,
                exposedWindows: exposed,
                actions: [],
                statusSummary: "Shield guard is paused.",
                shouldHideDock: false
            )
        }

        if exposed.isEmpty && !anyBlockedInDock {
            let msg = upworkRunning
                ? "Clear: Upwork active, no blocked apps or sites open."
                : "Clear: No blocked apps or sites open."
            return GuardEvaluation(
                upworkRunning: upworkRunning,
                exposedWindows: [],
                actions: [],
                statusSummary: msg,
                shouldHideDock: false
            )
        }

        if settings.onlyActWhenUpworkRunning && !upworkRunning {
            let msg = exposed.isEmpty
                ? "Standby: Blocked item(s) hidden/minimized, Upwork is off."
                : "Standby: \(exposed.count) blocked item(s) open, Upwork is off."
            return GuardEvaluation(
                upworkRunning: false,
                exposedWindows: exposed,
                actions: [],
                statusSummary: msg,
                shouldHideDock: false
            )
        }

        let shouldHideDock = settings.alwaysHideDockWhenBlockedOpen && anyBlockedInDock

        if exposed.isEmpty {
            let msg = upworkRunning
                ? "Protected: Blocked item(s) hidden/minimized; Dock shield active."
                : "Protected: Blocked item(s) hidden/minimized."
            return GuardEvaluation(
                upworkRunning: upworkRunning,
                exposedWindows: [],
                actions: [],
                statusSummary: msg,
                shouldHideDock: shouldHideDock
            )
        }

        let firstSecondary = snapshot.screens.first(where: { !$0.isPrimary })
        let cooldown = TimeInterval(max(1, settings.guardCooldownSeconds))

        if lastActionByWindowID.count > 32 {
            lastActionByWindowID = lastActionByWindowID.filter { now.timeIntervalSince($0.value) < cooldown }
        }

        var actions: [GuardActionItem] = []

        for win in exposed {
            if let last = lastActionByWindowID[win.windowID], now.timeIntervalSince(last) < cooldown {
                continue
            }

            if settings.nativeGuardAction == .moveToSecondaryMonitor {
                guard let target = firstSecondary else {
                    actions.append(GuardActionItem(
                        window: win,
                        effectiveAction: .alertOnly,
                        reason: "Only \(snapshot.screens.count) display detected; cannot move \(win.appName) to a 2nd screen. Use Hide App instead."
                    ))
                    lastActionByWindowID[win.windowID] = now
                    continue
                }

                if isWindowOnAnySecondaryScreen(win.bounds, screens: snapshot.screens) {
                    continue
                }

                actions.append(GuardActionItem(
                    window: win,
                    effectiveAction: .moveToSecondaryMonitor,
                    reason: "Moving \(win.appName) to secondary display \(target.name).",
                    targetScreen: target
                ))
                lastActionByWindowID[win.windowID] = now
                continue
            }

            let reason: String
            switch settings.nativeGuardAction {
            case .autoMinimize:
                reason = "Hiding blocked '\(win.appName)' window while Upwork protection is active."
            case .pauseUpworkAndAlert:
                reason = "Blocked '\(win.appName)' window detected; attempting to pause Upwork Time Tracker."
            default:
                reason = "Blocked '\(win.appName)' window is visible to screenshots; hide or close it."
            }

            actions.append(GuardActionItem(window: win, effectiveAction: settings.nativeGuardAction, reason: reason))
            lastActionByWindowID[win.windowID] = now
        }

        let summary = actions.isEmpty
            ? "Blocked window(s) detected (\(exposed.count)); within cooldown or already on secondary display."
            : "Action triggered for \(actions.count) blocked window(s)."

        return GuardEvaluation(
            upworkRunning: upworkRunning,
            exposedWindows: exposed,
            actions: actions,
            statusSummary: summary,
            shouldHideDock: shouldHideDock
        )
    }

    public static func isWindowMostlyOnScreen(_ bounds: RectBox, screenArea: RectBox) -> Bool {
        guard bounds.width > 0 && bounds.height > 0 else { return false }
        return screenArea.contains(x: bounds.centerX, y: bounds.centerY)
    }

    private func isWindowOnAnySecondaryScreen(_ bounds: RectBox, screens: [ScreenSnapshot]) -> Bool {
        screens.contains { !$0.isPrimary && Self.isWindowMostlyOnScreen(bounds, screenArea: $0.visibleFrame) }
    }

    private func isUpworkRunning(snapshot: DesktopSnapshot, upworkAppNames: [String]) -> Bool {
        let targets = Set(upworkAppNames.map { $0.lowercased() })
        for app in snapshot.runningApps {
            if targets.contains(app.appName.lowercased()) { return true }
            if let bid = app.bundleIdentifier?.lowercased(), bid == "com.upwork.upwork" || bid.hasPrefix("com.upwork.") {
                return true
            }
        }
        for win in snapshot.windows {
            if targets.contains(win.appName.lowercased()) { return true }
            if let bid = win.bundleIdentifier?.lowercased(), bid == "com.upwork.upwork" || bid.hasPrefix("com.upwork.") {
                return true
            }
        }
        return false
    }
}
