import Foundation
import Darwin

/// Idempotent macOS Dock auto-hide service.
/// Uses CoreDock (instant, zero-flash, zero-permission) via dlsym with System Events fallback,
/// and ALWAYS restores the user's original Dock auto-hide preference when unshielded or exiting.
public final class DockShieldService: @unchecked Sendable {
    private typealias CoreDockGetFn = @convention(c) () -> Bool
    private typealias CoreDockSetFn = @convention(c) (Bool) -> Int32

    private let getState: () -> Bool
    private let setState: (Bool) -> Bool
    private let lock = NSLock()

    private var originalAutoHide: Bool?
    private var currentlyShielded = false
    private var closed = false

    public var isDockCurrentlyShielded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentlyShielded
    }

    public init(
        getState: (() -> Bool)? = nil,
        setState: ((Bool) -> Bool)? = nil
    ) {
        self.getState = getState ?? Self.liveGetDockAutoHide
        self.setState = setState ?? Self.liveSetDockAutoHide
    }

    deinit {
        restoreOriginalState()
    }

    @discardableResult
    public func applyDockShield(shouldHide: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if closed { return false }
        if shouldHide == currentlyShielded { return true }

        if shouldHide {
            if originalAutoHide == nil {
                originalAutoHide = getState()
            }
            if originalAutoHide == true {
                currentlyShielded = true
                return true
            }
            let ok = setState(true)
            if ok {
                currentlyShielded = true
            }
            return ok
        }

        restoreLocked()
        return true
    }

    public func restoreOriginalState() {
        lock.lock()
        defer { lock.unlock() }
        restoreLocked()
    }

    public func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        if closed { return }
        restoreLocked()
        closed = true
    }

    private func restoreLocked() {
        guard currentlyShielded else { return }
        if let orig = originalAutoHide, orig == false {
            _ = setState(false)
        }
        currentlyShielded = false
    }

    public static var isCoreDockAvailable: Bool {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockGetAutoHideEnabled") != nil
            && dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSetAutoHideEnabled") != nil
    }

    public static func liveGetDockAutoHide() -> Bool {
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockGetAutoHideEnabled") {
            let fn = unsafeBitCast(sym, to: CoreDockGetFn.self)
            return fn()
        }
        let defaults = UserDefaults(suiteName: "com.apple.dock")
        return defaults?.bool(forKey: "autohide") ?? false
    }

    public static func liveSetDockAutoHide(_ enabled: Bool) -> Bool {
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CoreDockSetAutoHideEnabled") {
            let fn = unsafeBitCast(sym, to: CoreDockSetFn.self)
            return fn(enabled) == 0
        }
        return runSystemEventsDockAutoHide(enabled)
    }

    private static func runSystemEventsDockAutoHide(_ enabled: Bool) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", "tell application \"System Events\" to set autohide of dock preferences to \(enabled ? "true" : "false")"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }
}
