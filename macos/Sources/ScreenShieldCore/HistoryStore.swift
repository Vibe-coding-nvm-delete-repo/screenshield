import Foundation

public enum HistoryEventType: String, Codable, CaseIterable, Sendable {
    case screenshot = "Screenshot"
    case guardAction = "Guard"
    case blockAllow = "BlockAllow"
    case setting = "Setting"
    case dock = "Dock"
    case verify = "Verify"
    case snooze = "Snooze"
    case update = "Update"
    case system = "System"

    public var displayLabel: String {
        switch self {
        case .blockAllow: return "Block/Allow"
        default: return rawValue
        }
    }
}

public enum HistoryFilterCategory: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case screenshots = "Screenshots"
    case guardEvents = "Guard"
    case changes = "Changes"

    public var id: String { rawValue }
}

public enum HistorySortColumn: String, CaseIterable, Sendable {
    case timestamp
    case type
    case target
    case details
}

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let type: HistoryEventType
    public let target: String
    public let details: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), type: HistoryEventType, target: String, details: String) {
        self.id = id
        self.timestamp = timestamp
        self.type = type
        self.target = target
        self.details = details
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp = "Timestamp"
        case type = "Type"
        case target = "Target"
        case details = "Details"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.timestamp = try c.decode(Date.self, forKey: .timestamp)
        self.type = try c.decode(HistoryEventType.self, forKey: .type)
        self.target = try c.decode(String.self, forKey: .target)
        self.details = try c.decode(String.self, forKey: .details)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(timestamp, forKey: .timestamp)
        try c.encode(type, forKey: .type)
        try c.encode(target, forKey: .target)
        try c.encode(details, forKey: .details)
    }
}

/// Thread-safe, persistent JSONL history store with serialized disk writes and synchronous flush on close.
public final class HistoryStore {
    public static let defaultMaxEntries = 5000

    public static var defaultHistoryURL: URL {
        AppSettings.defaultDirectoryURL.appendingPathComponent("history.jsonl")
    }

    private let fileURL: URL?
    private let maxEntries: Int
    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.screenshield.history.io", qos: .utility)
    private var entries: [HistoryEntry] = []
    private var closed = false

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    public init(fileURL: URL? = nil, maxEntries: Int = defaultMaxEntries, loadExisting: Bool = true) {
        self.fileURL = fileURL
        self.maxEntries = max(50, maxEntries)
        if loadExisting, let url = fileURL {
            loadFromDisk(url: url)
        }
    }

    deinit {
        flushAndClose()
    }

    public var count: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return entries.count
    }

    @discardableResult
    public func record(
        type: HistoryEventType,
        target: String,
        details: String,
        timestamp: Date = Date()
    ) -> HistoryEntry {
        let entry = HistoryEntry(timestamp: timestamp, type: type, target: target, details: details)
        var needsCompaction = false
        var snapshotForRewrite: [HistoryEntry]?

        stateLock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
            needsCompaction = true
            snapshotForRewrite = entries
        }
        let isClosed = closed
        stateLock.unlock()

        if let url = fileURL, !isClosed {
            if needsCompaction, let snap = snapshotForRewrite {
                ioQueue.async {
                    Self.rewriteFile(snap, to: url)
                }
            } else {
                ioQueue.async {
                    Self.appendLine(entry, to: url)
                }
            }
        }
        return entry
    }

    public func query(
        category: HistoryFilterCategory = .all,
        search: String = "",
        sortBy: HistorySortColumn = .timestamp,
        ascending: Bool = false
    ) -> [HistoryEntry] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasQuery = !q.isEmpty

        stateLock.lock()
        var filtered = entries.filter { entry in
            guard matchesCategory(entry.type, category) else { return false }
            if hasQuery {
                return entry.target.localizedCaseInsensitiveContains(q)
                    || entry.details.localizedCaseInsensitiveContains(q)
                    || entry.type.displayLabel.localizedCaseInsensitiveContains(q)
            }
            return true
        }
        stateLock.unlock()

        filtered.sort { a, b in
            let cmp: ComparisonResult
            switch sortBy {
            case .type:
                cmp = a.type.displayLabel.localizedCaseInsensitiveCompare(b.type.displayLabel)
            case .target:
                cmp = a.target.localizedCaseInsensitiveCompare(b.target)
            case .details:
                cmp = a.details.localizedCaseInsensitiveCompare(b.details)
            case .timestamp:
                cmp = a.timestamp < b.timestamp ? .orderedAscending : (a.timestamp > b.timestamp ? .orderedDescending : .orderedSame)
            }

            let resolved: ComparisonResult
            if cmp == .orderedSame {
                resolved = a.timestamp < b.timestamp ? .orderedAscending : (a.timestamp > b.timestamp ? .orderedDescending : .orderedSame)
            } else {
                resolved = cmp
            }
            return ascending ? (resolved == .orderedAscending) : (resolved == .orderedDescending)
        }

        return filtered
    }

    public func clear() {
        stateLock.lock()
        entries.removeAll()
        let isClosed = closed
        stateLock.unlock()

        if let url = fileURL, !isClosed {
            ioQueue.async {
                Self.rewriteFile([], to: url)
            }
        }
    }

    public func flush() {
        ioQueue.sync {}
    }

    public func flushAndClose() {
        stateLock.lock()
        let alreadyClosed = closed
        closed = true
        stateLock.unlock()
        if !alreadyClosed {
            ioQueue.sync {}
        }
    }

    public static func exportCSV(_ entries: [HistoryEntry]) -> String {
        let dateFmt = DateFormatter()
        dateFmt.locale = Locale(identifier: "en_US_POSIX")
        dateFmt.dateFormat = "yyyy-MM-dd"

        let timeFmt = DateFormatter()
        timeFmt.locale = Locale(identifier: "en_US_POSIX")
        timeFmt.dateFormat = "HH:mm:ss"

        var lines: [String] = ["Date,Time,Type,Target,Details"]
        lines.reserveCapacity(entries.count + 1)

        for e in entries {
            let row = [
                dateFmt.string(from: e.timestamp),
                timeFmt.string(from: e.timestamp),
                escapeCSV(e.type.displayLabel),
                escapeCSV(e.target),
                escapeCSV(e.details)
            ].joined(separator: ",")
            lines.append(row)
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func escapeCSV(_ value: String) -> String {
        if value.isEmpty { return "" }
        let needsQuotes = value.contains(",") || value.contains("\"") || value.contains("\r") || value.contains("\n")
        if !needsQuotes { return value }
        return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func matchesCategory(_ type: HistoryEventType, _ category: HistoryFilterCategory) -> Bool {
        switch category {
        case .all: return true
        case .screenshots: return type == .screenshot
        case .guardEvents: return type == .guardAction || type == .dock || type == .verify
        case .changes: return type == .blockAllow || type == .setting || type == .snooze || type == .update
        }
    }

    private func loadFromDisk(url: URL) {
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else { return }

        let decoder = Self.makeDecoder()
        var loaded: [HistoryEntry] = []
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(HistoryEntry.self, from: data) {
                loaded.append(entry)
            }
        }
        if loaded.count > maxEntries {
            loaded.removeFirst(loaded.count - maxEntries)
        }

        stateLock.lock()
        entries = loaded
        stateLock.unlock()
    }

    private static func appendLine(_ entry: HistoryEntry, to url: URL) {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = makeEncoder()
            var data = try encoder.encode(entry)
            data.append(0x0A) // '\n'

            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: [.atomic])
            }
        } catch {
            // Best-effort persistence; never crash UI on transient I/O lock.
        }
    }

    private static func rewriteFile(_ snap: [HistoryEntry], to url: URL) {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = makeEncoder()
            var out = Data()
            for entry in snap {
                if let data = try? encoder.encode(entry) {
                    out.append(data)
                    out.append(0x0A)
                }
            }
            try out.write(to: url, options: [.atomic])
        } catch {
            // Best-effort persistence.
        }
    }
}
