import Foundation

public struct UpworkScreenshotEvent: Equatable, Sendable {
    public let detectedAt: Date
    public let fileName: String
    public let sessionCount: Int

    public init(detectedAt: Date, fileName: String, sessionCount: Int) {
        self.detectedAt = detectedAt
        self.fileName = fileName
        self.sessionCount = sessionCount
    }
}

/// Read-only watcher for Upwork Time Tracker's macOS screenshot cache folders.
/// Uses DispatchSource + lightweight recursive scan fallback so nested directories created after launch
/// are also caught with zero injection and zero CPU churn.
public final class UpworkScreenshotWatcher {
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp"]

    private let watchDirectories: [URL]
    private let debounce: TimeInterval
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.screenshield.upwork.watcher", qos: .utility)

    private var timer: DispatchSourceTimer?
    private var knownFiles: [String: Date] = [:]
    private var lastScreenshotDate: Date?
    private var sessionCount: Int = 0
    private var stopped = false

    public var onScreenshotDetected: ((UpworkScreenshotEvent) -> Void)?

    public var lastScreenshotAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return lastScreenshotDate
    }

    public var sessionScreenshotCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessionCount
    }

    public var isWatchingAnyFolder: Bool {
        watchDirectories.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    public init(
        watchDirectories: [URL]? = nil,
        debounce: TimeInterval = 3.0,
        pollInterval: TimeInterval = 2.0,
        startImmediately: Bool = true
    ) {
        self.watchDirectories = Self.deduplicateNested(watchDirectories ?? Self.defaultUpworkDirectories())
        self.debounce = debounce
        self.knownFiles = Self.snapshotImageFiles(in: self.watchDirectories)

        if startImmediately {
            start(pollInterval: pollInterval)
        }
    }

    deinit {
        stop()
    }

    public static func defaultUpworkDirectories() -> [URL] {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return [
            home.appendingPathComponent("Library/Application Support/Upwork", isDirectory: true),
            home.appendingPathComponent("Library/Caches/com.upwork.Upwork", isDirectory: true)
        ]
    }

    public static func deduplicateNested(_ dirs: [URL]) -> [URL] {
        let normalized = dirs
            .map { $0.standardizedFileURL }
            .sorted { $0.path.count < $1.path.count }
        var kept: [URL] = []
        for dir in normalized {
            let path = dir.path
            let alreadyCovered = kept.contains { parent in
                let prefix = parent.path.hasSuffix("/") ? parent.path : parent.path + "/"
                return path == parent.path || path.hasPrefix(prefix)
            }
            if !alreadyCovered {
                kept.append(dir)
            }
        }
        return kept
    }

    public func start(pollInterval: TimeInterval = 2.0) {
        lock.lock()
        guard !stopped, timer == nil else {
            lock.unlock()
            return
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            self?.scanOnce()
        }
        timer = t
        lock.unlock()
        t.resume()
    }

    public func stop() {
        lock.lock()
        stopped = true
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    /// Scans watched directories once and fires onScreenshotDetected if any new/modified image file appears.
    public func scanOnce(now: Date = Date()) {
        let current = Self.snapshotImageFiles(in: watchDirectories)
        var newestFile: String?

        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        for (path, modDate) in current {
            if let prev = knownFiles[path] {
                if modDate > prev {
                    newestFile = URL(fileURLWithPath: path).lastPathComponent
                }
            } else {
                newestFile = URL(fileURLWithPath: path).lastPathComponent
            }
        }
        knownFiles = current

        var eventToEmit: UpworkScreenshotEvent?
        if let file = newestFile {
            if let last = lastScreenshotDate, now.timeIntervalSince(last) < debounce {
                eventToEmit = nil
            } else {
                lastScreenshotDate = now
                sessionCount += 1
                eventToEmit = UpworkScreenshotEvent(detectedAt: now, fileName: file, sessionCount: sessionCount)
            }
        }
        let handler = onScreenshotDetected
        lock.unlock()

        if let evt = eventToEmit {
            handler?(evt)
        }
    }

    public func formatLastScreenshot(now: Date = Date()) -> String {
        guard let last = lastScreenshotAt else {
            return "Last SS: none yet"
        }

        let elapsed = now.timeIntervalSince(last)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")

        if elapsed < 60 {
            fmt.dateFormat = "HH:mm:ss"
            return "Last SS: just now (\(fmt.string(from: last)))"
        }

        fmt.dateFormat = "HH:mm"
        if elapsed < 3600 {
            let mins = Int(elapsed / 60.0)
            return "Last SS: \(mins)m ago (\(fmt.string(from: last)))"
        }

        return "Last SS: \(fmt.string(from: last))"
    }

    private static func snapshotImageFiles(in dirs: [URL]) -> [String: Date] {
        var result: [String: Date] = [:]
        let fm = FileManager.default
        for dir in dirs {
            guard fm.fileExists(atPath: dir.path) else { continue }
            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                let ext = fileURL.pathExtension.lowercased()
                guard imageExtensions.contains(ext) else { continue }
                if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                   vals.isRegularFile == true
                {
                    result[fileURL.path] = vals.contentModificationDate ?? Date.distantPast
                }
            }
        }
        return result
    }
}
