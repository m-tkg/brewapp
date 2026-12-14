import Foundation
import Observation

public struct QueuedOperation: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let package: OutdatedPackage?
}

public struct PackageFailure: Identifiable, Sendable {
    public var id: String { packageID }
    public let packageID: String
    public let packageName: String
    public let failure: BrewFailure
}

@MainActor @Observable
public final class BrewerModel {
    public let client: any BrewClient
    public private(set) var packages: [OutdatedPackage] = []
    public private(set) var log = ""
    public private(set) var lastChecked: Date?
    public private(set) var running: QueuedOperation?
    public private(set) var waiting: [QueuedOperation] = []
    public private(set) var failures: [String: PackageFailure] = [:]
    public var selection = "Activity"

    @ObservationIgnored private var actions: [UUID: @MainActor () async -> Void] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var activeAction: Task<Void, Never>?
    @ObservationIgnored private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private let logSink: LogSink
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(client: any BrewClient = ProcessBrewClient()) {
        self.client = client
        self.logSink = LogSink()
        logSink.onDrain = { [weak self] chunk in self?.appendToLog(chunk, flushPending: false) }
    }

    public var busyPackageIDs: Set<String> {
        Set(waiting.compactMap { $0.package?.id } + (running?.package.map { [$0.id] } ?? []))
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

    public func upgrade(_ package: OutdatedPackage) {
        guard !package.pinned, !busyPackageIDs.contains(package.id) else { return }
        enqueue(title: "Upgrading \(package.name)", package: package) {
            guard await self.performUpgrade(package), !Task.isCancelled else { return }
            await self.refreshOutdatedNow()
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

    public func start() {
        guard pollingTask == nil else { return }
        refresh()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3_600)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    public func stop() { pollingTask?.cancel(); pollingTask = nil }

    public func waitUntilIdle() async {
        if worker == nil, waiting.isEmpty, running == nil { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func enqueue(title: String, package: OutdatedPackage? = nil,
                         action: @escaping @MainActor () async -> Void) {
        let item = QueuedOperation(id: UUID(), title: title, package: package)
        actions[item.id] = action
        waiting.append(item)
        startWorkerIfNeeded()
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
        do {
            try await run(.upgrade(package))
            failures[package.id] = nil
            return true
        } catch is CancellationError {
            appendToLog("\nUpgrade cancelled.\n")
            return false
        } catch {
            let failure = failureValue(error, package: package)
            failures[package.id] = PackageFailure(packageID: package.id, packageName: package.name, failure: failure)
            appendToLog("\n\(error.localizedDescription)\n")
            return false
        }
    }

    private func refreshOutdatedNow() async {
        do {
            let result = try await client.run(.outdated) { [logSink] text in logSink.receive(text) }
            packages = result
            lastChecked = .now
            let activeIDs = Set(result.map(\.id))
            failures = failures.filter { activeIDs.contains($0.key) }
        } catch is CancellationError {
            appendToLog("\nRefresh cancelled.\n")
        } catch {
            appendToLog("\n\(error.localizedDescription)\n")
        }
    }

    private func run(_ operation: BrewOperation) async throws {
        _ = try await client.run(operation) { [logSink] text in logSink.receive(text) }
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
