import Foundation

public struct UpgradeHistoryEntry: Codable, Identifiable, Sendable, Equatable {
    public enum Operation: String, Codable, Sendable { case upgrade, install, uninstall, pin, unpin, cleanup }
    public enum Result: String, Codable, Sendable { case succeeded, failed, cancelled }

    public let id: UUID
    public let packageName: String
    public let kind: OutdatedPackage.Kind
    public let operation: Operation
    public let startedAt: Date
    public let endedAt: Date
    public let result: Result
    public let exitCode: Int32?
    public let command: String
    public let oldVersion: String?
    public let newVersion: String?
    public let output: String

    public init(id: UUID = UUID(), packageName: String, kind: OutdatedPackage.Kind, operation: Operation = .upgrade,
                startedAt: Date, endedAt: Date, result: Result, exitCode: Int32?, command: String,
                oldVersion: String?, newVersion: String?, output: String) {
        self.id = id; self.packageName = packageName; self.kind = kind; self.operation = operation
        self.startedAt = startedAt; self.endedAt = endedAt; self.result = result; self.exitCode = exitCode
        self.command = command; self.oldVersion = oldVersion; self.newVersion = newVersion
        self.output = HistoryStore.truncated(output)
    }
}

public struct HistoryStore: Sendable {
    public static let retentionDaysKey = "historyRetentionDays"
    public static let defaultRetentionDays = 90
    public static let maxOutputBytes = 2 * 1024 * 1024
    public let directory: URL
    private let isEnabled: Bool

    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Brewer/history", isDirectory: true),
                isEnabled: Bool = true) {
        self.directory = directory
        self.isEnabled = isEnabled
    }

    public static let discarding = HistoryStore(directory: FileManager.default.temporaryDirectory, isEnabled: false)

    public func load(retentionDays: Int = Self.defaultRetentionDays, now: Date = .now) -> [UpgradeHistoryEntry] {
        guard isEnabled else { return [] }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        let cutoff = now.addingTimeInterval(-Double(max(0, retentionDays)) * 86_400)
        var entries: [UpgradeHistoryEntry] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), let entry = try? JSONDecoder().decode(UpgradeHistoryEntry.self, from: data) else { continue }
            if entry.endedAt < cutoff { try? fm.removeItem(at: url) } else { entries.append(entry) }
        }
        return entries.sorted { $0.startedAt > $1.startedAt }
    }

    public func save(_ entry: UpgradeHistoryEntry, retentionDays: Int = Self.defaultRetentionDays, now: Date = .now) throws {
        guard isEnabled else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let name = formatter.string(from: entry.startedAt).replacingOccurrences(of: ":", with: "-")
        let target = directory.appendingPathComponent("\(name)-\(entry.id.uuidString).json")
        let data = try JSONEncoder().encode(entry)
        try data.write(to: target, options: .atomic)
        pruneUsingStartedAt(retentionDays: retentionDays, now: now)
    }

    public static func cutoff(retentionDays: Int = defaultRetentionDays, now: Date = .now) -> Date {
        now.addingTimeInterval(-Double(max(0, retentionDays)) * 86_400)
    }

    private func pruneUsingStartedAt(retentionDays: Int, now: Date) {
        // Filenames use startedAt; upgrade operations are short relative to the retention window.
        // Startup load still checks endedAt exactly, so only save-time pruning uses this approximation.
        let cutoff = Self.cutoff(retentionDays: retentionDays, now: now)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss.SSS'Z'"
        for url in urls where url.pathExtension == "json" {
            let prefix = String(url.deletingPathExtension().lastPathComponent.prefix(24))
            guard let startedAt = formatter.date(from: prefix) else { continue }
            if startedAt < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }

    public func delete(_ entry: UpgradeHistoryEntry) {
        guard isEnabled else { return }
        try? FileManager.default.removeItem(at: fileURL(for: entry))
    }

    public func deleteAll() {
        guard isEnabled else { return }
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "json" { try? FileManager.default.removeItem(at: url) }
    }

    public func prune(retentionDays: Int, now: Date = .now) {
        guard isEnabled else { return }
        let cutoff = Self.cutoff(retentionDays: retentionDays, now: now)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), let entry = try? JSONDecoder().decode(UpgradeHistoryEntry.self, from: data) else { continue }
            if entry.endedAt < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func fileURL(for entry: UpgradeHistoryEntry) -> URL {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let name = formatter.string(from: entry.startedAt).replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("\(name)-\(entry.id.uuidString).json")
    }

    static func truncated(_ value: String) -> String {
        let marker = "…(truncated)"
        let markerBytes = Data(marker.utf8)
        let bytes = Data(value.utf8)
        guard bytes.count > maxOutputBytes else { return value }
        var start = bytes.count - (maxOutputBytes - markerBytes.count)
        while start < bytes.count && (bytes[start] & 0xC0) == 0x80 { start += 1 }
        return marker + String(decoding: bytes[start...], as: UTF8.self)
    }
}

public actor HistoryRepository {
    private let store: HistoryStore
    private let afterLoad: @Sendable ([UpgradeHistoryEntry]) async -> Void

    public init(store: HistoryStore, afterLoad: @escaping @Sendable ([UpgradeHistoryEntry]) async -> Void = { _ in }) {
        self.store = store
        self.afterLoad = afterLoad
    }

    public func load(retentionDays: Int = HistoryStore.defaultRetentionDays) async -> [UpgradeHistoryEntry] {
        let entries = store.load(retentionDays: retentionDays)
        await afterLoad(entries)
        return entries
    }

    public func save(_ entry: UpgradeHistoryEntry, retentionDays: Int = HistoryStore.defaultRetentionDays, now: Date = .now) {
        try? store.save(entry, retentionDays: retentionDays, now: now)
    }
    public func delete(_ entry: UpgradeHistoryEntry) { store.delete(entry) }
    public func deleteAll() { store.deleteAll() }
    public func prune(retentionDays: Int, now: Date = .now) { store.prune(retentionDays: retentionDays, now: now) }
}
