import Foundation
import Observation
import ServiceManagement

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }

public struct QueuedOperation: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let package: OutdatedPackage?
    public let packageID: String?
}

public struct PackageFailure: Identifiable, Sendable {
    public enum Source: Sendable, Equatable { case upgrade, packageMutation }
    public var id: String { packageID }
    public let packageID: String
    public let failure: BrewFailure
    public let historyEntryID: UUID
    public let source: Source

    public init(packageID: String, failure: BrewFailure, historyEntryID: UUID, source: Source = .upgrade) {
        self.packageID = packageID; self.failure = failure; self.historyEntryID = historyEntryID; self.source = source
    }
}

@MainActor @Observable
public final class BrewerModel {
    public let client: any BrewClient
    public private(set) var packages: [OutdatedPackage] = []
    public private(set) var installedPackages: [InstalledPackage] = []
    public private(set) var searchResults: [PackageSearchResult] = []
    public private(set) var selectedSearchPackage: PackageReference?
    public private(set) var searchDetail: InstalledPackage?
    public private(set) var log = ""
    public private(set) var lastChecked: Date?
    public private(set) var cleanupPreview: CleanupPreview?
    public private(set) var cleanupChecking = false
    public private(set) var checkInterval: TimeInterval
    public private(set) var historyRetentionDays: Int
    public private(set) var loginItemStatus: SMAppService.Status
    public private(set) var loginItemError: String?
    public private(set) var running: QueuedOperation?
    public private(set) var waiting: [QueuedOperation] = []
    public private(set) var failures: [String: PackageFailure] = [:]
    public private(set) var history: [UpgradeHistoryEntry] = []
    public var selectedHistoryID: UUID?
    public var selection = "Activity"

    @ObservationIgnored private var actions: [UUID: @MainActor () async -> Void] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var activeAction: Task<Void, Never>?
    @ObservationIgnored private var installedTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var infoTask: Task<Void, Never>?
    @ObservationIgnored private var installedRequestID: UUID?
    @ObservationIgnored private var searchRequestID: UUID?
    @ObservationIgnored private var infoRequestID: UUID?
    @ObservationIgnored private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private let logSink: LogSink
    @ObservationIgnored private let historyRepository: HistoryRepository
    @ObservationIgnored private let preferences: any PreferencesStoring
    @ObservationIgnored private let loginItems: any LoginItemManaging
    @ObservationIgnored private let sleeper: @Sendable (TimeInterval) async throws -> Void
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var cleanupCheckTask: Task<Void, Never>?
    @ObservationIgnored private var historyIOTail: Task<Void, Never>?
    @ObservationIgnored private var historyGeneration = 0
    @ObservationIgnored private var deletedHistoryIDs: Set<UUID> = []
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(client: any BrewClient = ProcessBrewClient(), historyStore: HistoryStore? = nil,
                historyRepository: HistoryRepository? = nil, preferences: any PreferencesStoring = MemoryPreferences(),
                loginItems: any LoginItemManaging = SystemLoginItemManager(),
                sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                now: @escaping @Sendable () -> Date = { .now }) {
        self.client = client
        let environment = ProcessInfo.processInfo.environment
        let isTestHost = environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
        self.preferences = preferences
        self.loginItems = loginItems
        self.loginItemStatus = loginItems.status
        self.sleeper = sleeper
        self.now = now
        let configuredInterval = self.preferences.double(forKey: "checkIntervalSeconds")
        self.checkInterval = configuredInterval == 0 ? 3_600 : configuredInterval
        let retention = self.preferences.integer(forKey: HistoryStore.retentionDaysKey)
        self.historyRetentionDays = retention == 0 ? HistoryStore.defaultRetentionDays : retention
        let store = historyStore ?? (isTestHost ? .discarding : HistoryStore())
        self.historyRepository = historyRepository ?? HistoryRepository(store: store)
        self.logSink = LogSink()
        logSink.onDrain = { [weak self] chunk in self?.appendToLog(chunk, flushPending: false) }
        let repository = self.historyRepository
        let generation = self.historyGeneration
        historyIOTail = Task { @MainActor [weak self] in
            let loaded = await repository.load(retentionDays: self?.historyRetentionDays ?? HistoryStore.defaultRetentionDays)
            guard let self else { return }
            self.mergeLoadedHistory(loaded, generation: generation)
        }
    }

    public func refreshLoginItemStatus() { loginItemStatus = loginItems.status }
    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try loginItems.register() } else { try loginItems.unregister() }
            loginItemError = nil
        } catch { loginItemError = error.localizedDescription }
        refreshLoginItemStatus()
    }
    public func openLoginItemSettings() { loginItems.openSettings() }

    public var busyPackageIDs: Set<String> {
        Set(waiting.compactMap(\.packageID) + (running?.packageID.map { [$0] } ?? []))
    }

    public func refresh() {
        enqueue(title: "Checking for updates") {
            do {
                try await self.run(.update)
                await self.refreshOutdatedNow()
            } catch is CancellationError {
                self.appendToLog("\nCheck cancelled.\n")
            } catch {
                self.appendToLog("\n\(error.localizedDescription)\n")
            }
        }
    }

    public func setCheckInterval(_ interval: TimeInterval) {
        guard interval != checkInterval else { return }
        checkInterval = interval
        preferences.set(interval, forKey: "checkIntervalSeconds")
        if pollingTask != nil { restartPollingTimer() }
    }

    public func setHistoryRetentionDays(_ days: Int) {
        guard days != historyRetentionDays else { return }
        historyRetentionDays = days
        preferences.set(days, forKey: HistoryStore.retentionDaysKey)
        let cutoff = HistoryStore.cutoff(retentionDays: days, now: now())
        history.removeAll { $0.endedAt < cutoff }
        if let selectedHistoryID, !history.contains(where: { $0.id == selectedHistoryID }) { self.selectedHistoryID = nil }
        let timestamp = now()
        enqueueHistoryIO { await $0.prune(retentionDays: days, now: timestamp) }
    }

    public func checkCleanup() {
        guard cleanupCheckTask == nil else { return }
        cleanupChecking = true
        cleanupCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.cleanupPreview = try await self.client.cleanupPreview()
            } catch { self.appendToLog("\n\(error.localizedDescription)\n") }
            self.cleanupChecking = false
            self.cleanupCheckTask = nil
        }
    }

    public func cleanUp() {
        let packageID = "formula:Homebrew"
        guard !busyPackageIDs.contains(packageID) else { return }
        enqueue(title: "Cleaning up Homebrew", packageID: packageID) {
            let started = self.now(), id = UUID(), capture = UpgradeOutputCapture()
            var result: UpgradeHistoryEntry.Result = .succeeded
            var code: Int32? = 0
            do { _ = try await self.client.run(.cleanup) { [sink = self.logSink, capture] text in capture.append(text); sink.receive(text) } }
            catch is CancellationError { result = .cancelled; code = nil; self.appendToLog("\nCleanup cancelled.\n") }
            catch {
                result = .failed
                let failure: BrewFailure
                if case BrewClientError.failed(let value) = error { failure = value }
                else { failure = BrewFailure(exitCode: -1, stderr: error.localizedDescription, command: "brew cleanup") }
                code = failure.exitCode
                self.failures["formula:Homebrew"] = PackageFailure(packageID: "formula:Homebrew", failure: failure, historyEntryID: id, source: .packageMutation)
                self.appendToLog("\n\(error.localizedDescription)\n")
            }
            if result == .succeeded {
                self.failures[packageID] = nil
                self.cleanupPreview = nil
                await self.refreshAfterSuccessfulMutation()
            }
            self.insertHistory(UpgradeHistoryEntry(id: id, packageName: "Homebrew", kind: .formula, operation: .cleanup,
                startedAt: started, endedAt: self.now(), result: result, exitCode: code, command: "brew cleanup",
                oldVersion: nil, newVersion: nil, output: capture.value))
        }
    }

    public func upgrade(_ package: OutdatedPackage) {
        guard !package.pinned, !busyPackageIDs.contains(package.id) else { return }
        enqueue(title: "Upgrading \(package.name)", package: package) {
            guard await self.performUpgrade(package) else { return }
            await self.refreshAfterSuccessfulMutation()
        }
    }

    public func loadInstalled() {
        installedTask?.cancel()
        let requestID = UUID()
        installedRequestID = requestID
        installedTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let values = try await self.client.installed { _ in }
                guard !Task.isCancelled, self.installedRequestID == requestID else { return }
                self.installedPackages = values
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, self.installedRequestID == requestID else { return }
                self.appendToLog("\n\(error.localizedDescription)\n")
            }
        }
    }

    public func searchPackages(_ query: String) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        searchResults = []
        selectedSearchPackage = nil
        searchDetail = nil
        infoTask?.cancel()
        infoRequestID = nil
        guard !value.isEmpty else { return }
        let requestID = UUID()
        searchRequestID = requestID
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var results: [PackageSearchResult] = []
            var errors: [Error] = []
            do { results += try await self.client.search(.formula, query: value) { _ in } }
            catch is CancellationError { return }
            catch { errors.append(error) }
            do { results += try await self.client.search(.cask, query: value) { _ in } }
            catch is CancellationError { return }
            catch { errors.append(error) }
            guard !Task.isCancelled, self.searchRequestID == requestID else { return }
            if !errors.isEmpty { self.appendToLog("\n\(errors[0].localizedDescription)\n") }
            self.searchResults = results
        }
    }

    public func selectSearchResult(_ reference: PackageReference) {
        selectedSearchPackage = reference
        searchDetail = nil
        infoTask?.cancel()
        let requestID = UUID()
        infoRequestID = requestID
        infoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let detail = try await self.client.info(reference) { _ in }
                guard !Task.isCancelled, self.infoRequestID == requestID, self.selectedSearchPackage == reference else { return }
                self.searchDetail = detail
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, self.infoRequestID == requestID else { return }
                self.appendToLog("\n\(error.localizedDescription)\n")
            }
        }
    }

    public func install(_ reference: PackageReference) { packageAction(reference, operation: { .install($0) }, historyOperation: .install) }
    public func uninstall(_ reference: PackageReference) {
        packageAction(reference, operation: { .uninstall($0) }, historyOperation: .uninstall,
                      oldVersion: installedPackages.first(where: { $0.id == reference.id })?.version.nonEmpty)
    }
    public func setPinned(_ package: InstalledPackage, pinned: Bool) {
        guard package.reference.kind == .formula else { return }
        packageAction(package.reference, operation: { pinned ? .pin($0.name) : .unpin($0.name) }, historyOperation: pinned ? .pin : .unpin,
                      oldVersion: package.version.nonEmpty, newVersion: package.version.nonEmpty)
    }

    private func packageAction(_ reference: PackageReference, operation: (PackageReference) -> BrewOperation,
                               historyOperation: UpgradeHistoryEntry.Operation, oldVersion: String? = nil, newVersion: String? = nil) {
        guard !busyPackageIDs.contains(reference.id) else { return }
        let command = operation(reference)
        enqueue(title: command.command, packageID: reference.id) {
            let started = self.now(), id = UUID(), capture = UpgradeOutputCapture()
            var result: UpgradeHistoryEntry.Result = .succeeded
            var code: Int32? = 0
            do { _ = try await self.client.run(command) { [sink = self.logSink] text in capture.append(text); sink.receive(text) } }
            catch is CancellationError { result = .cancelled; code = nil }
            catch {
                result = .failed
                let value: BrewFailure
                if case BrewClientError.failed(let failure) = error { value = failure }
                else { value = BrewFailure(exitCode: -1, stderr: error.localizedDescription, command: command.command) }
                code = value.exitCode
                self.failures[reference.id] = PackageFailure(packageID: reference.id, failure: value, historyEntryID: id, source: .packageMutation)
                self.appendToLog("\n\(error.localizedDescription)\n")
            }
            var afterVersion = result == .succeeded ? newVersion : nil
            if result == .succeeded {
                self.failures[reference.id] = nil
                let refreshed = await self.refreshAfterSuccessfulMutation()
                if historyOperation == .install { afterVersion = refreshed?.first(where: { $0.id == reference.id })?.version.nonEmpty }
            }
            let entry = UpgradeHistoryEntry(id: id, packageName: reference.name, kind: reference.kind == .cask ? .cask : .formula,
                operation: historyOperation, startedAt: started, endedAt: self.now(), result: result, exitCode: code,
                command: command.command, oldVersion: oldVersion, newVersion: afterVersion, output: capture.value)
            self.insertHistory(entry)
        }
    }

    public func upgradeAll() {
        let selected = packages.filter { !$0.pinned && !busyPackageIDs.contains($0.id) }
        guard !selected.isEmpty else { return }
        for package in selected {
            enqueue(title: "Upgrading \(package.name)", package: package) {
                await self.performUpgrade(package)
            }
        }
        enqueue(title: "Refreshing outdated list") {
            await self.refreshOutdatedNow()
            await self.refreshInstalledNow()
        }
    }

    public func cancel(_ id: UUID) {
        if running?.id == id {
            activeAction?.cancel()
            return
        }
        waiting.removeAll { $0.id == id }
        actions[id] = nil
    }

    /// Drops every queued operation and stops the running one.
    public func cancelAll() {
        for item in waiting { actions[item.id] = nil }
        waiting.removeAll()
        activeAction?.cancel()
    }

    public func start() {
        guard pollingTask == nil else { return }
        refresh()
        restartPollingTimer()
    }

    private func restartPollingTimer() {
        pollingTask?.cancel()
        let sleep = sleeper
        pollingTask = Task { [weak self, sleep] in
            while !Task.isCancelled {
                guard let interval = self?.checkInterval else { return }
                do { try await sleep(interval) } catch { return }
                guard !Task.isCancelled else { return }
                self?.pruneExpiredHistoryInMemory()
                self?.refresh()
            }
        }
    }

    public func stop() { pollingTask?.cancel(); pollingTask = nil }

    public func openHistory(entryID: UUID) {
        selection = "History"
        selectedHistoryID = entryID
    }

    public func deleteHistory(_ entry: UpgradeHistoryEntry) {
        deletedHistoryIDs.insert(entry.id)
        history.removeAll { $0.id == entry.id }
        if selectedHistoryID == entry.id { selectedHistoryID = nil }
        enqueueHistoryIO { await $0.delete(entry) }
    }

    public func deleteAllHistory() {
        historyGeneration &+= 1
        deletedHistoryIDs.formUnion(history.map(\.id))
        history.removeAll()
        selectedHistoryID = nil
        enqueueHistoryIO { await $0.deleteAll() }
    }

    public func waitUntilIdle() async {
        if worker == nil, waiting.isEmpty, running == nil { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    func waitForHistoryPersistence() async { await historyIOTail?.value }

    func waitForReadTasks() async {
        await installedTask?.value
        await searchTask?.value
        await infoTask?.value
        await cleanupCheckTask?.value
    }

    private func enqueue(title: String, package: OutdatedPackage? = nil, packageID: String? = nil,
                         action: @escaping @MainActor () async -> Void) {
        let item = QueuedOperation(id: UUID(), title: title, package: package, packageID: packageID ?? package?.id)
        actions[item.id] = action
        waiting.append(item)
        startWorkerIfNeeded()
    }

    private func enqueueHistoryIO(_ operation: @escaping @Sendable (HistoryRepository) async -> Void) {
        let previous = historyIOTail
        let repository = historyRepository
        historyIOTail = Task { @MainActor in
            await previous?.value
            await operation(repository)
        }
    }

    private func mergeLoadedHistory(_ loaded: [UpgradeHistoryEntry], generation: Int) {
        guard generation == historyGeneration else { return }
        let currentIDs = Set(history.map(\.id))
        let cutoff = HistoryStore.cutoff(retentionDays: historyRetentionDays, now: now())
        history = (history + loaded.filter { !currentIDs.contains($0.id) && !deletedHistoryIDs.contains($0.id) && $0.endedAt >= cutoff })
            .sorted { $0.startedAt > $1.startedAt }
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drainQueue() }
    }

    private func drainQueue() async {
        while !waiting.isEmpty {
            let item = waiting.removeFirst()
            guard let action = actions.removeValue(forKey: item.id) else { continue }
            running = item
            logSink.flush()
            appendToLog("\n> \(item.title)\n")
            let task = Task { @MainActor in await action() }
            activeAction = task
            await task.value
            logSink.flush()
            activeAction = nil
            running = nil
        }
        logSink.flush()
        worker = nil
        let waiters = idleWaiters
        idleWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    @discardableResult
    private func performUpgrade(_ package: OutdatedPackage) async -> Bool {
        let startedAt = now()
        let entryID = UUID()
        let capture = UpgradeOutputCapture()
        var outcome: UpgradeHistoryEntry.Result = .succeeded
        var exitCode: Int32? = 0
        do {
            try await run(.upgrade(package), capture: capture)
            failures[package.id] = nil
        } catch is CancellationError {
            outcome = .cancelled
            exitCode = nil
            appendToLog("\nUpgrade cancelled.\n")
        } catch {
            outcome = .failed
            let failure = failureValue(error, package: package)
            exitCode = failure.exitCode
            failures[package.id] = PackageFailure(packageID: package.id, failure: failure, historyEntryID: entryID)
            appendToLog("\n\(error.localizedDescription)\n")
        }
        let entry = UpgradeHistoryEntry(id: entryID, packageName: package.name, kind: package.kind, startedAt: startedAt,
                                        endedAt: now(), result: outcome, exitCode: exitCode,
                                        command: BrewOperation.upgrade(package).command,
                                        oldVersion: package.installedVersions.isEmpty ? nil : package.installedVersions.joined(separator: ", "),
                                        newVersion: outcome == .succeeded ? package.currentVersion : nil,
                                        output: capture.value)
        insertHistory(entry)
        return outcome == .succeeded
    }

    private func insertHistory(_ entry: UpgradeHistoryEntry) {
        let cutoff = HistoryStore.cutoff(retentionDays: historyRetentionDays, now: now())
        history.removeAll { $0.endedAt < cutoff }
        if let selectedHistoryID, !history.contains(where: { $0.id == selectedHistoryID }) { self.selectedHistoryID = nil }
        history.insert(entry, at: 0)
        let retentionDays = historyRetentionDays
        let timestamp = now()
        enqueueHistoryIO { await $0.save(entry, retentionDays: retentionDays, now: timestamp) }
    }

    private func pruneExpiredHistoryInMemory() {
        let cutoff = HistoryStore.cutoff(retentionDays: historyRetentionDays, now: now())
        history.removeAll { $0.endedAt < cutoff }
        if let selectedHistoryID, !history.contains(where: { $0.id == selectedHistoryID }) { self.selectedHistoryID = nil }
        let days = historyRetentionDays
        let timestamp = now()
        enqueueHistoryIO { await $0.prune(retentionDays: days, now: timestamp) }
    }

    private func refreshOutdatedNow() async {
        do {
            let result = try await client.run(.outdated) { [logSink] text in logSink.receive(text) }
            packages = result
            lastChecked = now()
            let activeIDs = Set(result.map(\.id))
            failures = failures.filter { $0.value.source != .upgrade || activeIDs.contains($0.key) }
        } catch is CancellationError {
            appendToLog("\nRefresh cancelled.\n")
        } catch {
            appendToLog("\n\(error.localizedDescription)\n")
        }
    }

    /// Refreshes outdated and installed lists after brew changed something. Runs in its own
    /// task so a cancel that arrives after brew already succeeded doesn't skip the refresh.
    @discardableResult
    private func refreshAfterSuccessfulMutation() async -> [InstalledPackage]? {
        await Task { @MainActor in
            await self.refreshOutdatedNow()
            return await self.refreshInstalledNow()
        }.value
    }

    @discardableResult
    private func refreshInstalledNow() async -> [InstalledPackage]? {
        installedTask?.cancel()
        installedTask = nil
        let requestID = UUID()
        installedRequestID = requestID
        do {
            let result = try await client.installed { _ in }
            // A newer loadInstalled() may have started while we waited; keep its result.
            if installedRequestID == requestID { installedPackages = result }
            return result
        } catch is CancellationError { return nil }
        catch {
            appendToLog("\n\(error.localizedDescription)\n")
            return nil
        }
    }

    private func run(_ operation: BrewOperation, capture: UpgradeOutputCapture? = nil) async throws {
        _ = try await client.run(operation) { [logSink] text in
            capture?.append(text)
            logSink.receive(text)
        }
    }

    private func failureValue(_ error: Error, package: OutdatedPackage) -> BrewFailure {
        if case BrewClientError.failed(let failure) = error { return failure }
        return BrewFailure(exitCode: -1, stderr: error.localizedDescription,
                           command: BrewOperation.upgrade(package).command)
    }

    private func appendToLog(_ text: String, flushPending: Bool = true) {
        if flushPending { logSink.flush() }
        log += text
        if log.utf8.count > 240_000 {
            let bytes = Array(log.utf8)
            var start = max(0, bytes.count - 200_000)
            while start < bytes.count && (bytes[start] & 0xC0) == 0x80 { start += 1 }
            log = String(decoding: bytes[start...], as: UTF8.self)
        }
    }
}

private final class UpgradeOutputCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    var value: String { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ text: String) { lock.lock(); storage += text; lock.unlock() }
}

private final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    private var scheduled = false
    @MainActor init() {}
    @MainActor var onDrain: ((String) -> Void)?

    func receive(_ text: String) {
        lock.lock()
        chunks.append(text)
        guard !scheduled else { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            Task { @MainActor in self?.flush() }
        }
    }

    @MainActor func flush() {
        lock.lock()
        let value = chunks.joined()
        chunks.removeAll(keepingCapacity: true)
        scheduled = false
        lock.unlock()
        if !value.isEmpty { onDrain?(value) }
    }
}
