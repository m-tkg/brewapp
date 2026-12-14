import Foundation
import Darwin
import Testing
import ServiceManagement
@testable import Brewer

private final class TestBundleToken {}

@MainActor private final class MockLoginItems: LoginItemManaging {
    var status: SMAppService.Status = .notRegistered
    var registerError: Error?
    private(set) var registers = 0
    private(set) var unregisters = 0
    private(set) var openedSettings = 0
    func register() throws { registers += 1; if let registerError { throw registerError }; status = .enabled }
    func unregister() throws { unregisters += 1; status = .notRegistered }
    func openSettings() { openedSettings += 1 }
}

private actor DeterministicSleeper {
    private var intervals: [TimeInterval] = []
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var requestWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(_ interval: TimeInterval) async throws {
        intervals.append(interval)
        let ready = requestWaiters.filter { intervals.count >= $0.0 }
        requestWaiters.removeAll { intervals.count >= $0.0 }
        ready.forEach { $0.1.resume() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters.append($0) }
        } onCancel: {
            Task { await self.cancelOne() }
        }
    }

    func waitForRequests(_ count: Int) async {
        if intervals.count >= count { return }
        await withCheckedContinuation { requestWaiters.append((count, $0)) }
    }
    func values() -> [TimeInterval] { intervals }
    func releaseOne() { guard !waiters.isEmpty else { return }; waiters.removeFirst().resume() }
    private func cancelOne() { guard !waiters.isEmpty else { return }; waiters.removeFirst().resume(throwing: CancellationError()) }
}

private final class MutableTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ interval: TimeInterval) { lock.lock(); date.addTimeInterval(interval); lock.unlock() }
}

private struct TestFailure: Error { }

@Test func cleanupPreviewParsesCountAndDiskUnits() {
    let preview = CleanupPreview.parse("old-version\ncache-file\n==> This operation would free approximately 4.3GB of disk space.\n")
    #expect(preview.itemCount == 2)
    #expect(preview.bytesToFree == 4_617_089_843)
    #expect(preview.formattedSize == "4.3 GB")
    #expect(CleanupPreview.parse("==> Nothing to clean up.\n").itemCount == 0)
    #expect(CleanupPreview.parse("file\n==> This operation would free approximately 12MB of disk space.\n").bytesToFree == 12_582_912)
    #expect(CleanupPreview.parse("file\n==> This operation would free approximately 2KB of disk space.\n").bytesToFree == 2_048)
    #expect(CleanupPreview.parse("Warning: Skipping unavailable cache\nError: diagnostics only\n\n").itemCount == 0)
    #expect(CleanupPreview.parse("Would remove one\nWarning: skipping another\n").itemCount == 1)
}

@Test @MainActor func cleanupCheckIsReadOnlyAndDoesNotWriteActivityLog() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let defaults = MemoryPreferences()
    let client = MockBrewClient()
    await client.setCleanupPreview(CleanupPreview(itemCount: 3, bytesToFree: nil))
    let model = BrewerModel(client: client, historyStore: temporary.store, preferences: defaults)
    model.checkCleanup()
    await model.waitForReadTasks()
    #expect(model.cleanupPreview?.itemCount == 3)
    #expect(model.cleanupPreview?.bytesToFree == nil)
    #expect(model.running == nil && model.waiting.isEmpty)
    #expect(model.history.isEmpty)
    #expect(model.log.isEmpty)
    #expect(await client.cleanupPreviewCallCount == 1)
    #expect(await client.recordedCalls().isEmpty)
}

@Test @MainActor func checkIntervalResetsPollingWithoutAnImmediateRefresh() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let defaults = MemoryPreferences()
    let sleeper = DeterministicSleeper()
    let client = MockBrewClient()
    let model = BrewerModel(client: client, historyStore: temporary.store, preferences: defaults,
                            sleeper: { try await sleeper.sleep($0) })
    model.start()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    await sleeper.waitForRequests(1)
    model.setCheckInterval(60)
    await sleeper.waitForRequests(2)
    #expect(await sleeper.values() == [3_600, 60])
    #expect(await client.recordedCalls().count == 2)
    await sleeper.releaseOne()
    await client.waitForCallCount(4)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().dropFirst(2).map(\.command) == ["brew update", "brew outdated --json=v2"])
    model.stop()
}

@Test @MainActor func changingHistoryRetentionPrunesMemoryAndDiskImmediately() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let now = Date()
    func entry(_ name: String, age: TimeInterval) -> UpgradeHistoryEntry {
        UpgradeHistoryEntry(packageName: name, kind: .formula, startedAt: now.addingTimeInterval(-age), endedAt: now.addingTimeInterval(-age),
                            result: .succeeded, exitCode: 0, command: "brew upgrade \(name)", oldVersion: "1", newVersion: "2", output: "ok")
    }
    let expired = entry("expired", age: 10 * 86_400)
    let recent = entry("recent", age: 2 * 86_400)
    try temporary.store.save(expired, retentionDays: 30, now: now)
    try temporary.store.save(recent, retentionDays: 30, now: now)
    let defaults = MemoryPreferences()
    let model = BrewerModel(client: MockBrewClient(), historyStore: temporary.store, preferences: defaults, now: { now })
    await model.waitForHistoryPersistence()
    #expect(model.history.count == 2)
    model.setHistoryRetentionDays(7)
    #expect(model.history.map(\.packageName) == ["recent"])
    await model.waitForHistoryPersistence()
    #expect(temporary.store.load(retentionDays: 30, now: now).map(\.packageName) == ["recent"])
}

@Test @MainActor func periodicCheckPrunesExpiredHistoryUsingInjectedClockAndSleeper() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let start = Date()
    let entry = UpgradeHistoryEntry(packageName: "aging", kind: .formula, startedAt: start.addingTimeInterval(-6 * 86_400),
                                    endedAt: start.addingTimeInterval(-6 * 86_400), result: .succeeded, exitCode: 0,
                                    command: "brew upgrade aging", oldVersion: "1", newVersion: "2", output: "ok")
    try temporary.store.save(entry, retentionDays: 30, now: start)
    let defaults = MemoryPreferences()
    defaults.set(7, forKey: HistoryStore.retentionDaysKey)
    let clock = MutableTestClock(start)
    let sleeper = DeterministicSleeper()
    let client = MockBrewClient()
    let model = BrewerModel(client: client, historyStore: temporary.store, preferences: defaults,
                            sleeper: { try await sleeper.sleep($0) }, now: { clock.now() })
    await model.waitForHistoryPersistence()
    #expect(model.history.count == 1)
    model.start()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    await sleeper.waitForRequests(1)
    clock.advance(2 * 86_400)
    await sleeper.releaseOne()
    await client.waitForCallCount(4)
    await model.waitUntilIdle()
    await model.waitForHistoryPersistence()
    #expect(model.history.isEmpty)
    #expect(temporary.store.load(retentionDays: 30, now: clock.now()).isEmpty)
    model.stop()
}

@Test @MainActor func loginItemActionsAndErrorsAreModelObservable() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let defaults = MemoryPreferences()
    let manager = MockLoginItems()
    let model = BrewerModel(client: MockBrewClient(), historyStore: temporary.store, preferences: defaults, loginItems: manager)
    model.setLaunchAtLogin(true)
    #expect(model.loginItemStatus == .enabled && model.loginItemError == nil)
    #expect(manager.registers == 1)
    model.setLaunchAtLogin(false)
    #expect(model.loginItemStatus == .notRegistered && manager.unregisters == 1)
    manager.status = .requiresApproval
    model.refreshLoginItemStatus()
    model.openLoginItemSettings()
    #expect(model.loginItemStatus == .requiresApproval && manager.openedSettings == 1)
    manager.registerError = TestFailure()
    model.setLaunchAtLogin(true)
    #expect(model.loginItemError != nil)
}

@Test @MainActor func oneSidedSearchFailureKeepsResultsAndLogsSingleError() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let defaults = MemoryPreferences()
    let result = PackageSearchResult(reference: .init(name: "match", kind: .formula))
    let client = MockBrewClient(searchResults: [.formula: [result]])
    await client.setSearchFailure(BrewFailure(exitCode: 8, stderr: "network error", command: "brew search"), kind: .cask)
    let model = BrewerModel(client: client, historyStore: temporary.store, preferences: defaults)
    model.searchPackages("match")
    await model.waitForReadTasks()
    #expect(model.searchResults == [result])
    #expect(model.log.components(separatedBy: "failed (exit 8)").count == 2)
}

@Test @MainActor func cleanupUsesQueueRecordsHistoryAndRefreshesInventory() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let defaults = MemoryPreferences()
    let client = MockBrewClient()
    let model = BrewerModel(client: client, historyStore: temporary.store, preferences: defaults)
    model.cleanUp()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew cleanup", "brew outdated --json=v2"])
    #expect(await client.installedCallCount == 1)
    #expect(model.history.first?.operation == .cleanup)
    #expect(model.history.first?.packageName == "Homebrew")
    #expect(model.history.first?.oldVersion == nil && model.history.first?.newVersion == nil)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func cleanupFailureAndCancellationAreRecorded() async throws {
    let referenceFailure = BrewFailure(exitCode: 9, stderr: "permission denied", command: "brew cleanup")
    let failedStore = TemporaryHistoryStore()
    defer { failedStore.cleanup() }
    let failedDefaults = MemoryPreferences()
    let failedClient = MockBrewClient(failure: referenceFailure)
    let failedModel = BrewerModel(client: failedClient, historyStore: failedStore.store,
                                  preferences: failedDefaults)
    failedModel.cleanUp()
    await failedClient.waitForCallCount(1)
    await failedModel.waitUntilIdle()
    #expect(failedModel.history.first?.result == .failed)
    #expect(failedModel.history.first?.exitCode == 9)
    await failedModel.waitForHistoryPersistence()

    let cancelledStore = TemporaryHistoryStore()
    defer { cancelledStore.cleanup() }
    let cancelledDefaults = MemoryPreferences()
    let cancelledClient = MockBrewClient()
    await cancelledClient.pause("brew cleanup")
    let cancelledModel = BrewerModel(client: cancelledClient, historyStore: cancelledStore.store,
                                     preferences: cancelledDefaults)
    cancelledModel.cleanUp()
    await cancelledClient.waitForCallCount(1)
    let running = try #require(cancelledModel.running)
    cancelledModel.cancel(running.id)
    await cancelledModel.waitUntilIdle()
    #expect(cancelledModel.history.first?.result == .cancelled)
    #expect(cancelledModel.history.first?.operation == .cleanup)
    await cancelledModel.waitForHistoryPersistence()
}

@Test @MainActor func cleanupGuardsDuplicatesAndSuccessClearsFailureAndPreview() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let defaults = MemoryPreferences()
    let client = MockBrewClient(failure: BrewFailure(exitCode: 4, stderr: "failed", command: "brew cleanup"))
    let model = BrewerModel(client: client, historyStore: temporary.store, preferences: defaults)
    model.cleanUp()
    await client.waitForCallCount(1)
    await model.waitUntilIdle()
    #expect(model.failures["formula:Homebrew"] != nil)
    await client.setFailure(nil)
    await client.setCleanupPreview(CleanupPreview(itemCount: 2, bytesToFree: 10_000))
    model.checkCleanup()
    await model.waitForReadTasks()
    #expect(model.cleanupPreview?.itemCount == 2)
    await client.pause("brew cleanup")
    model.cleanUp()
    await client.waitForCallCount(2)
    model.cleanUp()
    #expect(model.waiting.isEmpty)
    #expect(model.running?.packageID == "formula:Homebrew")
    await client.resume("brew cleanup")
    await client.waitForCallCount(3)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().filter { $0.command == "brew cleanup" }.count == 2)
    #expect(model.failures["formula:Homebrew"] == nil)
    #expect(model.cleanupPreview == nil)
    #expect(model.history.first?.result == .succeeded)
    await model.waitForHistoryPersistence()
}

@Test func installedInventoryAndSearchParsersPreserveM3Fields() throws {
    let bundle = Bundle(for: TestBundleToken.self)
    let url = try #require(bundle.url(forResource: "installed", withExtension: "json"))
    let packages = try InstalledPackageParser.parse(Data(contentsOf: url))
    let formula = try #require(packages.first { !$0.dependencies.isEmpty })
    #expect(formula.reference.kind == .formula)
    #expect(!formula.version.isEmpty)
    #expect(formula.dependencies.contains("sample-lib"))
    #expect(!formula.pinned)
    let dependency = try #require(packages.first { $0.reference.name == formula.dependencies[0] })
    #expect(!dependency.installedOnRequest)
    #expect(dependency.dependents == [formula.reference.name])
    #expect(packages.contains { $0.installedOnRequest })
    let tapDependency = try #require(packages.first { $0.reference.name == "dep" && $0.reference.kind == .formula })
    #expect(tapDependency.fullName == "example/tap/dep")
    #expect(tapDependency.pinned)
    #expect(tapDependency.dependents == ["consumer"])
    #expect(packages.first { $0.reference.name == "dep" && $0.reference.kind == .cask }?.dependents.isEmpty == true)
    let cask = try #require(packages.first { $0.reference.kind == .cask })
    #expect(cask.version == "2.0.0")
    #expect(cask.outdated)
    #expect(InstalledPackageParser.parseSearch("==> Formulae\nfoo\n   \nbar\n\n==> Casks\n", kind: .formula).map { $0.reference.name } == ["foo", "bar"])
    #expect(BrewOperation.search(.formula, "query").arguments == ["search", "--formula", "--", "query"])
    #expect(BrewOperation.search(.cask, "query").arguments == ["search", "--cask", "--", "query"])
    #expect(BrewOperation.uninstall(.init(name: "cask", kind: .cask)).arguments == ["uninstall", "--cask", "cask"])
    #expect(ProcessBrewClient.isNoSearchResults(BrewClientError.failed(.init(exitCode: 1, stderr: "Error: No formulae or casks found for query", command: "brew search"))))
    #expect(!ProcessBrewClient.isNoSearchResults(BrewClientError.failed(.init(exitCode: 2, stderr: "No formulae or casks found", command: "brew search"))))
}

@Test @MainActor func packageActionsUseQueueRecordOperationAndRejectCaskPin() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let client = MockBrewClient()
    let model = BrewerModel(client: client, historyStore: temporary.store)
    let cask = PackageReference(name: "sample-app", kind: .cask)
    model.install(cask)
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew install --cask sample-app", "brew outdated --json=v2"])
    #expect(model.history.first?.operation == .install)
    #expect(model.history.first?.oldVersion == nil)

    let installedCask = InstalledPackage(reference: cask, version: "2", description: "", homepage: "", tap: "", pinned: false,
                                         outdated: false, installedOnRequest: true, dependencies: [])
    model.uninstall(cask)
    await client.waitForCallCount(4)
    await model.waitUntilIdle()
    model.setPinned(installedCask, pinned: true)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew install --cask sample-app", "brew outdated --json=v2",
                                                            "brew uninstall --cask sample-app", "brew outdated --json=v2"])
    #expect(await client.installedCallCount == 2)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func formulaMutationsUseExactQueuedCommandsAndRefresh() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let reference = PackageReference(name: "demo", kind: .formula)
    let installed = InstalledPackage(reference: reference, version: "1", description: "", homepage: "", tap: "",
                                     pinned: false, outdated: false, installedOnRequest: true, dependencies: [])
    let client = MockBrewClient(installedPackages: [installed])
    let model = BrewerModel(client: client, historyStore: temporary.store)

    model.install(reference)
    model.install(reference)
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    model.uninstall(reference)
    await client.waitForCallCount(4)
    await model.waitUntilIdle()
    model.setPinned(installed, pinned: true)
    await client.waitForCallCount(6)
    await model.waitUntilIdle()
    let pinned = InstalledPackage(reference: reference, version: "1", description: "", homepage: "", tap: "",
                                  pinned: true, outdated: false, installedOnRequest: true, dependencies: [])
    model.setPinned(pinned, pinned: false)
    await client.waitForCallCount(8)
    await model.waitUntilIdle()

    #expect(await client.recordedCalls().map(\.command) == [
        "brew install demo", "brew outdated --json=v2", "brew uninstall demo", "brew outdated --json=v2",
        "brew pin demo", "brew outdated --json=v2", "brew unpin demo", "brew outdated --json=v2"
    ])
    #expect(model.history.map(\.operation) == [.unpin, .pin, .uninstall, .install])
    #expect(model.history.last(where: { $0.operation == .install })?.newVersion == "1")
    #expect(await client.installedCallCount == 4)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func packageMutationFailureAndCancellationAreRecorded() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let failedClient = MockBrewClient(failure: BrewFailure(exitCode: 7, stderr: "permission denied", command: "brew install demo"))
    let failedModel = BrewerModel(client: failedClient, historyStore: temporary.store)
    let reference = PackageReference(name: "demo", kind: .formula)
    failedModel.install(reference)
    await failedClient.waitForCallCount(1)
    await failedModel.waitUntilIdle()
    #expect(failedModel.history.first?.result == .failed)
    #expect(failedModel.history.first?.exitCode == 7)
    #expect(failedModel.failures[reference.id]?.failure.suggestsTerminal == false)
    await failedModel.waitForHistoryPersistence()

    let cancelStore = TemporaryHistoryStore()
    defer { cancelStore.cleanup() }
    let cancelClient = MockBrewClient()
    await cancelClient.pause("brew install demo")
    let cancelModel = BrewerModel(client: cancelClient, historyStore: cancelStore.store)
    cancelModel.install(reference)
    await cancelClient.waitForCallCount(1)
    let running = try #require(cancelModel.running)
    cancelModel.cancel(running.id)
    await cancelModel.waitUntilIdle()
    #expect(cancelModel.history.first?.result == .cancelled)
    #expect(cancelModel.history.first?.newVersion == nil)
    await cancelModel.waitForHistoryPersistence()
}

private final class TemporaryHistoryStore {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("brewer-history-test-\(UUID().uuidString)", isDirectory: true)
    lazy var store = HistoryStore(directory: directory)

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

@Test func historyStoreLoadsM2UpgradeJSONWithStringVersion() throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    try FileManager.default.createDirectory(at: temporary.directory, withIntermediateDirectories: true)
    let json = #"{"id":"00000000-0000-0000-0000-000000000001","packageName":"legacy","kind":"formula","operation":"upgrade","startedAt":100,"endedAt":101,"result":"succeeded","exitCode":0,"command":"brew upgrade legacy","oldVersion":"1.0","newVersion":"2.0","output":"done"}"#
    try Data(json.utf8).write(to: temporary.directory.appendingPathComponent("legacy.json"))
    let entries = temporary.store.load(retentionDays: 10_000, now: Date(timeIntervalSince1970: 102))
    #expect(entries.count == 1)
    #expect(entries.first?.operation == .upgrade)
    #expect(entries.first?.oldVersion == "1.0")
}

@Test @MainActor func readOperationsAreIndependentAndDoNotCreateHistory() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let formula = PackageReference(name: "formula", kind: .formula)
    let cask = PackageReference(name: "cask", kind: .cask)
    let found = PackageSearchResult(reference: formula)
    let installed = InstalledPackage(reference: formula, version: "1", description: "", homepage: "", tap: "",
                                     pinned: false, outdated: false, installedOnRequest: true, dependencies: [])
    let client = MockBrewClient(installedPackages: [installed],
                                searchResults: [.formula: [found]],
                                infoResults: [cask.id: InstalledPackage(reference: cask, version: "2", description: "cask info", homepage: "", tap: "", pinned: false, outdated: false, installedOnRequest: true, dependencies: [])])
    let emptySearch = BrewFailure(exitCode: 1, stderr: "Error: No formulae or casks found for \"query\"", command: "brew search --cask -- query")
    await client.setSearchFailure(emptySearch, kind: .cask)
    let model = BrewerModel(client: client, historyStore: temporary.store)

    model.loadInstalled()
    model.searchPackages("query")
    await model.waitForReadTasks()
    #expect(model.installedPackages == [installed])
    #expect(model.searchResults == [found])
    #expect(model.running == nil && model.waiting.isEmpty)

    await client.setSearchFailure(emptySearch, kind: .formula)
    model.searchPackages("missing")
    await model.waitForReadTasks()
    #expect(model.searchResults.isEmpty)
    #expect(model.log.localizedCaseInsensitiveContains("failed (exit 1)"))

    await client.setSearchFailure(nil, kind: .formula)
    model.selectSearchResult(cask)
    await client.waitForInfoCallCount(1)
    await model.waitForReadTasks()
    #expect(model.searchDetail?.reference == cask)
    #expect(model.history.isEmpty)
    #expect(await client.searchCallValues().count == 4)
}

@Test @MainActor func staleSearchInfoCannotReplaceCurrentSelection() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let first = PackageReference(name: "first", kind: .formula)
    let second = PackageReference(name: "second", kind: .formula)
    let client = MockBrewClient(infoResults: [
        first.id: InstalledPackage(reference: first, version: "1", description: "first", homepage: "", tap: "", pinned: false, outdated: false, installedOnRequest: true, dependencies: []),
        second.id: InstalledPackage(reference: second, version: "2", description: "second", homepage: "", tap: "", pinned: false, outdated: false, installedOnRequest: true, dependencies: [])
    ])
    await client.pauseInfo(first)
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.selectSearchResult(first)
    await client.waitForInfoCallCount(1)
    model.selectSearchResult(second)
    await model.waitForReadTasks()
    #expect(model.selectedSearchPackage == second)
    #expect(model.searchDetail?.reference == second)
}

@Test @MainActor func packageMutationFailuresSurviveOutdatedRefresh() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let reference = PackageReference(name: "not-outdated", kind: .formula)
    let failure = BrewFailure(exitCode: 4, stderr: "operation failed", command: "brew install not-outdated")
    let client = MockBrewClient(failure: failure)
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.install(reference)
    await client.waitForCallCount(1)
    await model.waitUntilIdle()
    #expect(model.failures[reference.id] != nil)
    await client.setFailure(nil)
    model.refresh()
    await client.waitForCallCount(3)
    await model.waitUntilIdle()
    #expect(model.failures[reference.id] != nil)
    await model.waitForHistoryPersistence()
}

@Test func parsesAllFormulaAndCaskFieldsAndRejectsInvalidJSON() throws {
    let bundle = Bundle(for: TestBundleToken.self)
    let url = try #require(bundle.url(forResource: "outdated", withExtension: "json"))
    let packages = try BrewOutputParser.parseOutdated(Data(contentsOf: url))
    #expect(packages.count == 3)

    let formula = try #require(packages.first { $0.name == "ripgrep" })
    #expect(formula.kind == .formula)
    #expect(formula.installedVersions == ["14.0"])
    #expect(formula.currentVersion == "14.1")
    #expect(formula.pinned == false)

    let pinned = try #require(packages.first { $0.name == "pinned-formula" })
    #expect(pinned.pinned)

    let cask = try #require(packages.first { $0.name == "sample-app" })
    #expect(cask.kind == .cask)
    #expect(cask.installedVersions == ["2.0"])
    #expect(cask.currentVersion == "2.1")
    #expect(!cask.pinned)
    #expect(throws: (any Error).self) { try BrewOutputParser.parseOutdated(Data("{bad".utf8)) }
}

@Test func packageCodableRoundTripPreservesCaskKind() throws {
    let package = OutdatedPackage(name: "demo", installedVersions: ["1"], currentVersion: "2", kind: .cask)
    let decoded = try JSONDecoder().decode(OutdatedPackage.self, from: JSONEncoder().encode(package))
    #expect(decoded == package)
    #expect(decoded.kind == .cask)
}

@Test func historyStoreRoundTripsSortsPrunesSkipsCorruptionAndTruncatesUTF8() throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let directory = temporary.directory
    let store = temporary.store
    let now = Date()
    func entry(_ name: String, _ start: TimeInterval, _ end: TimeInterval? = nil, _ output: String = "ok") -> UpgradeHistoryEntry {
        UpgradeHistoryEntry(packageName: name, kind: .formula, startedAt: now.addingTimeInterval(start),
                            endedAt: now.addingTimeInterval(end ?? start), result: .succeeded, exitCode: 0,
                            command: "brew upgrade \(name)", oldVersion: "1", newVersion: "2", output: output)
    }
    let older = entry("older", -30)
    let newer = entry("newer", -10)
    try store.save(older, retentionDays: 90, now: now)
    try store.save(newer, retentionDays: 90, now: now)
    try Data("{bad".utf8).write(to: directory.appendingPathComponent("broken.json"))
    #expect(store.load(retentionDays: 90, now: now) == [newer, older])

    let longText = String(repeating: "🌊", count: HistoryStore.maxOutputBytes)
    let bounded = entry("large", 0, nil, longText)
    #expect(bounded.output.utf8.count <= HistoryStore.maxOutputBytes)
    #expect(bounded.output.hasPrefix("…(truncated)"))
    #expect(!bounded.output.contains("\u{FFFD}"))
    #expect(bounded.output.dropFirst("…(truncated)".count).allSatisfy { $0 == "🌊" })
}

@Test func historyStorePrunesExpiredFilesOnSaveAndLoad() throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let directory = temporary.directory
    let store = temporary.store
    let now = Date()
    func entry(_ name: String, endedAt: Date, startedAt: Date) -> UpgradeHistoryEntry {
        UpgradeHistoryEntry(packageName: name, kind: .formula, startedAt: startedAt, endedAt: endedAt,
                            result: .succeeded, exitCode: 0, command: "brew upgrade \(name)",
                            oldVersion: "1", newVersion: "2", output: "ok")
    }
    let oldDate = now.addingTimeInterval(-100 * 86_400)
    let expiredBySave = entry("save-expired", endedAt: oldDate, startedAt: oldDate)
    try store.save(expiredBySave, retentionDays: 365, now: now)
    #expect(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).count == 1)
    let fresh = entry("fresh", endedAt: now, startedAt: now)
    try store.save(fresh, retentionDays: 90, now: now)
    let afterSave = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    #expect(afterSave.count == 1)
    #expect(try JSONDecoder().decode(UpgradeHistoryEntry.self, from: Data(contentsOf: afterSave[0])) == fresh)

    let expiredByLoad = entry("load-expired", endedAt: oldDate, startedAt: now)
    try JSONEncoder().encode(expiredByLoad).write(to: directory.appendingPathComponent("expired-load.json"))
    #expect(store.load(retentionDays: 90, now: now) == [fresh])
    let afterLoad = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    #expect(afterLoad.count == 1)
    #expect(afterLoad[0].lastPathComponent != "expired-load.json")
}

@Test func brewFailureRetainsTerminalHintAndCommand() {
    let failure = BrewFailure(exitCode: 1, stderr: "sudo: a password is required", command: "brew upgrade --cask demo")
    #expect(failure.exitCode == 1)
    #expect(failure.suggestsTerminal)
    #expect(failure.command == "brew upgrade --cask demo")
}

@Test @MainActor func cancelAllDropsQueueAndStopsRunningUpgrade() async throws {
    let packages = ["a", "b", "c"].map {
        OutdatedPackage(name: $0, installedVersions: ["1"], currentVersion: "2", kind: .formula)
    }
    let client = MockBrewClient(packages: packages)
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.refresh()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    await client.pause("brew upgrade a")
    model.upgradeAll()
    await client.waitForCallCount(3)
    #expect(model.running?.package?.name == "a")
    #expect(model.waiting.count == 3)  // b, c and the trailing refresh
    model.cancelAll()
    #expect(model.waiting.isEmpty)
    await model.waitUntilIdle()
    await model.waitForHistoryPersistence()
    #expect(model.running == nil)
    #expect(model.busyPackageIDs.isEmpty)
    #expect(await client.recordedCalls().map(\.command) == ["brew update", "brew outdated --json=v2", "brew upgrade a"])
    #expect(model.history.map(\.packageName) == ["a"])
    #expect(model.history.first?.result == .cancelled)
}

@Test @MainActor func upgradeAllSkipsPinnedAndRefreshesOnceAtEnd() async {
    let packages = [
        OutdatedPackage(name: "kept", installedVersions: ["1"], currentVersion: "2", pinned: true, kind: .formula),
        OutdatedPackage(name: "formula", installedVersions: ["1"], currentVersion: "2", kind: .formula),
        OutdatedPackage(name: "cask", installedVersions: ["1"], currentVersion: "2", kind: .cask)
    ]
    let client = MockBrewClient(packages: packages)
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.refresh()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    await model.waitForHistoryPersistence()
    #expect(model.history.isEmpty)
    model.upgradeAll()
    await client.waitForCallCount(5)
    await model.waitUntilIdle()

    let commands = await client.recordedCalls().map(\.command)
    #expect(commands == ["brew update", "brew outdated --json=v2", "brew upgrade formula",
                         "brew upgrade --cask cask", "brew outdated --json=v2"])
    #expect(model.history.count == 2)
    #expect(Set(model.history.map(\.packageName)) == ["formula", "cask"])
    #expect(await client.installedCallCount == 1)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func modelQueueSerializesThreeItemsAndCancelsMiddleItem() async throws {
    let first = OutdatedPackage(name: "first", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let second = OutdatedPackage(name: "second", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let third = OutdatedPackage(name: "third", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let client = MockBrewClient()
    await client.pause("brew upgrade first")
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.upgrade(first)
    await client.waitForCallCount(1)
    model.upgrade(second)
    let queued = try #require(model.waiting.first)
    #expect(queued.package == second)
    model.cancel(queued.id)
    model.upgrade(third)
    #expect(model.waiting.map(\.package) == [third])
    await client.resume("brew upgrade first")
    await client.waitForCallCount(4)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew upgrade first", "brew outdated --json=v2",
                                                              "brew upgrade third", "brew outdated --json=v2"])
    await model.waitForHistoryPersistence()
}

@Test @MainActor func readSearchCompletesWhileUpgradeOwnsMutationQueue() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let package = OutdatedPackage(name: "blocked", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let reference = PackageReference(name: "query-result", kind: .formula)
    let client = MockBrewClient(searchResults: [.formula: [PackageSearchResult(reference: reference)]])
    await client.pause("brew upgrade blocked")
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.upgrade(package)
    await client.waitForCallCount(1)
    model.searchPackages("query")
    await model.waitForReadTasks()
    #expect(model.running?.package?.id == package.id)
    #expect(model.waiting.isEmpty)
    #expect(model.searchResults.map(\.reference) == [reference])
    #expect(model.history.isEmpty)
    await client.resume("brew upgrade blocked")
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    #expect(await client.installedCallCount == 1)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func cancellingRunningUpgradeDoesNotRunOutdated() async throws {
    let package = OutdatedPackage(name: "blocked", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let client = MockBrewClient()
    await client.pause("brew upgrade blocked")
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.upgrade(package)
    await client.waitForCallCount(1)
    let operation = try #require(model.running)
    model.cancel(operation.id)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew upgrade blocked"])
    await model.waitForHistoryPersistence()
}

@Test @MainActor func cancelledUpgradeAllRefreshDoesNotAffectFollowingIndividualUpgrade() async throws {
    let packages = [
        OutdatedPackage(name: "one", installedVersions: ["1"], currentVersion: "2", kind: .formula),
        OutdatedPackage(name: "two", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    ]
    let client = MockBrewClient(packages: packages)
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.refresh()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    await client.pause("brew upgrade one")
    model.upgradeAll()
    await client.waitForCallCount(3)
    let finalRefresh = try #require(model.waiting.last)
    model.cancel(finalRefresh.id)
    await client.resume("brew upgrade one")
    await client.waitForCallCount(4)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew update", "brew outdated --json=v2", "brew upgrade one", "brew upgrade two"])

    model.upgrade(packages[0])
    await client.waitForCallCount(6)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command).suffix(2) == ["brew upgrade one", "brew outdated --json=v2"])
    #expect(await client.installedCallCount == 1)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func failedUpgradeRetainsCommandAndFailureDetails() async {
    let client = MockBrewClient()
    await client.setUnexpectedFailure("Injected client failure")
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let model = BrewerModel(client: client, historyStore: temporary.store)
    let package = OutdatedPackage(name: "demo", installedVersions: ["1"], currentVersion: "2", kind: .cask)
    model.upgrade(package)
    await client.waitForCallCount(1)
    await model.waitUntilIdle()
    #expect(model.failures[package.id]?.failure.exitCode == -1)
    #expect(model.failures[package.id]?.failure.command == "brew upgrade --cask demo")
    #expect(model.failures[package.id]?.failure.stderr == "Injected client failure")
    await client.setUnexpectedFailure(nil)
    model.upgrade(package)
    await client.waitForCallCount(3)
    await model.waitUntilIdle()
    #expect(model.failures[package.id] == nil)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func upgradesRecordSuccessFailureAndCancellationOnly() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let client = MockBrewClient()
    let model = BrewerModel(client: client, historyStore: temporary.store)
    let good = OutdatedPackage(name: "good", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    model.upgrade(good)
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    #expect(model.history.count == 1)
    #expect(model.history[0].result == .succeeded)
    #expect(model.history[0].output == "Completed brew upgrade good\n")
    #expect(model.history[0].newVersion == "2")

    await client.setFailure(BrewFailure(exitCode: 7, stderr: "failed", command: "brew upgrade bad"))
    model.upgrade(OutdatedPackage(name: "bad", installedVersions: ["3"], currentVersion: "4", kind: .cask))
    await client.waitForCallCount(3)
    await model.waitUntilIdle()
    #expect(model.history.count == 2)
    #expect(model.history[0].result == .failed)
    #expect(model.history[0].exitCode == 7)
    #expect(model.history[0].newVersion == nil)
    #expect(model.history[0].output == "Completed brew upgrade --cask bad\n")
    #expect(!model.history[0].output.contains("good"))

    await client.setFailure(nil)
    await client.pause("brew upgrade stop")
    model.upgrade(OutdatedPackage(name: "stop", installedVersions: ["1"], currentVersion: "2", kind: .formula))
    await client.waitForCallCount(4)
    let operation = try #require(model.running)
    model.cancel(operation.id)
    await model.waitUntilIdle()
    #expect(model.history.count == 3)
    #expect(model.history[0].result == .cancelled)
    #expect(model.history[0].packageName == "stop")
    #expect(model.history[0].exitCode == nil)
    #expect(model.history[0].newVersion == nil)
    #expect(model.history[0].output.isEmpty)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func failedHistoryCanBeOpenedAfterRetryCancellation() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let client = MockBrewClient(failure: BrewFailure(exitCode: 2, stderr: "broken", command: "brew upgrade same"))
    let model = BrewerModel(client: client, historyStore: temporary.store)
    let package = OutdatedPackage(name: "same", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    model.upgrade(package)
    await client.waitForCallCount(1)
    await model.waitUntilIdle()
    let failure = try #require(model.failures[package.id])

    await client.setFailure(nil)
    await client.pause("brew upgrade same")
    model.upgrade(package)
    await client.waitForCallCount(2)
    let queued = try #require(model.running)
    model.cancel(queued.id)
    await model.waitUntilIdle()

    #expect(model.history.first?.result == .cancelled)
    model.openHistory(entryID: failure.historyEntryID)
    #expect(model.selection == "History")
    #expect(model.selectedHistoryID == failure.historyEntryID)
    #expect(model.history.first(where: { $0.id == model.selectedHistoryID })?.result == .failed)
    await model.waitForHistoryPersistence()
}

@Test @MainActor func deletingHistoryBeforeInitialLoadFinishesPreventsResurrection() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let store = temporary.store
    let entry = UpgradeHistoryEntry(packageName: "old", kind: .formula, startedAt: .now, endedAt: .now,
                                    result: .succeeded, exitCode: 0, command: "brew upgrade old",
                                    oldVersion: "1", newVersion: "2", output: "ok")
    try store.save(entry)
    let gate = HistoryLoadGate()
    let repository = HistoryRepository(store: store) { _ in await gate.holdAfterLoadSnapshot() }
    let model = BrewerModel(historyStore: store, historyRepository: repository)
    await gate.waitUntilEntered()
    model.deleteHistory(entry)
    await gate.release()
    await model.waitForHistoryPersistence()
    #expect(model.history.isEmpty)
    #expect(store.load().isEmpty)
}

@Test @MainActor func deleteAllDuringInitialLoadPreventsResurrection() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let store = temporary.store
    let entry = UpgradeHistoryEntry(packageName: "old", kind: .formula, startedAt: .now, endedAt: .now,
                                    result: .succeeded, exitCode: 0, command: "brew upgrade old",
                                    oldVersion: "1", newVersion: "2", output: "ok")
    try store.save(entry)
    let gate = HistoryLoadGate()
    let repository = HistoryRepository(store: store) { _ in await gate.holdAfterLoadSnapshot() }
    let model = BrewerModel(historyStore: store, historyRepository: repository)
    await gate.waitUntilEntered()
    model.deleteAllHistory()
    await gate.release()
    await model.waitForHistoryPersistence()
    #expect(model.history.isEmpty)
    #expect(store.load().isEmpty)
}

@Test func collectorStreamsSplitAndInvalidUTF8AndSuppressesJSONStdout() async {
    let recorder = OutputRecorder()
    let collector = ProcessOutputCollector(bufferStdout: false) { recorder.append($0) }
    await collector.receiveForTesting(Data([0xFF]), stream: .stdout)
    #expect(recorder.value == "�")
    await collector.finish(cancelled: true)

    let jsonRecorder = OutputRecorder()
    let jsonCollector = ProcessOutputCollector(bufferStdout: true) { jsonRecorder.append($0) }
    await jsonCollector.receiveForTesting(Data("{\"formulae\":[]}".utf8), stream: .stdout)
    await jsonCollector.receiveForTesting(Data("notice".utf8), stream: .stderr)
    await jsonCollector.receiveForTesting(Data([0xE2]), stream: .stderr)
    await jsonCollector.finish(cancelled: true)
    #expect(jsonRecorder.value == "notice�")
    #expect(String(decoding: jsonCollector.stdout, as: UTF8.self) == "{\"formulae\":[]}")
}

struct UTF8SplitCase: Sendable {
    let name: String
    let first: [UInt8]
    let second: [UInt8]
    let expected: String
}

@Test(arguments: [
    UTF8SplitCase(name: "empty", first: [], second: [], expected: ""),
    UTF8SplitCase(name: "ASCII", first: [0x41, 0x42], second: [0x43], expected: "ABC"),
    UTF8SplitCase(name: "invalid", first: [0xFF], second: [], expected: "�"),
    UTF8SplitCase(name: "two-byte split 1", first: [0xC3], second: [0xA9], expected: "é"),
    UTF8SplitCase(name: "three-byte split 1", first: [0xE2], second: [0x82, 0xAC], expected: "€"),
    UTF8SplitCase(name: "three-byte split 2", first: [0xE2, 0x82], second: [0xAC], expected: "€"),
    UTF8SplitCase(name: "four-byte split 1", first: [0xF0], second: [0x9F, 0x8C, 0x8A], expected: "🌊"),
    UTF8SplitCase(name: "four-byte split 2", first: [0xF0, 0x9F], second: [0x8C, 0x8A], expected: "🌊"),
    UTF8SplitCase(name: "four-byte split 3", first: [0xF0, 0x9F, 0x8C], second: [0x8A], expected: "🌊")
]) func collectorHandlesEveryUTF8ChunkBoundary(_ testCase: UTF8SplitCase) async {
    let recorder = OutputRecorder()
    let collector = ProcessOutputCollector(bufferStdout: false) { recorder.append($0) }
    await collector.receiveForTesting(Data(testCase.first), stream: .stdout)
    await collector.receiveForTesting(Data(testCase.second), stream: .stdout)
    await collector.finish(cancelled: true)
    #expect(recorder.value == testCase.expected, "Failed UTF-8 case: \(testCase.name)")
}

@Test func processWaiterCancellationAndInheritedPipeTimeout() async throws {
    let client = ProcessBrewClient()
    let start = ContinuousClock.now
    let childOutput = OutputRecorder()
    var childPID: Int32?
    defer {
        let pid = childPID ?? Int32(childOutput.value.trimmingCharacters(in: .whitespacesAndNewlines))
        if let pid { _ = kill(pid, SIGTERM) }
    }
    let result = try await client.execute(executableURL: URL(fileURLWithPath: "/bin/sh"),
                                         arguments: ["-c", "sleep 30 & child=$!; printf '%s' \"$child\"; exit 0"],
                                         bufferStdout: false, command: "test pipe timeout", drainTimeout: 0.1,
                                         output: { childOutput.append($0) })
    #expect(result.exitCode == 0)
    childPID = Int32(childOutput.value.trimmingCharacters(in: .whitespacesAndNewlines))
    #expect(ContinuousClock.now - start < .seconds(2))

    let signal = OutputRecorder()
    let command = Task {
        try await client.execute(executableURL: URL(fileURLWithPath: "/bin/sh"),
                                 arguments: ["-c", "trap '' TERM; printf started; exec sleep 30"],
                                 bufferStdout: false, command: "test process cancellation", output: { signal.append($0) })
    }
    #expect(await signal.waitForContains("started"))
    command.cancel()
    await #expect(throws: CancellationError.self) { try await command.value }
}

@Test func waiterKeepsSuccessfulExitWhenCancelledAfterCompletion() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "exit 0"]
    let waiter = ProcessWaiter(process: process)
    try waiter.start()
    #expect(try await waiter.wait() == 0)
    waiter.cancel()
    #expect(try await waiter.wait() == 0)
}

@Test func waiterReportsCancellationForFailedExitAfterCancel() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "exit 3"]
    let waiter = ProcessWaiter(process: process)
    try waiter.start()
    #expect(try await waiter.wait() == 3)
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.wait() }
}

@Test func stderrTailDoesNotStartMidCharacter() async {
    let collector = ProcessOutputCollector(bufferStdout: true) { _ in }
    // 3-byte characters whose total length is not a multiple of 3 after trimming to 8 KiB.
    await collector.receiveForTesting(Data(String(repeating: "あ", count: 4_000).utf8), stream: .stderr)
    let tail = collector.stderrTail
    #expect(!tail.isEmpty)
    #expect(!tail.contains("\u{FFFD}"))
    #expect(tail.allSatisfy { $0 == "あ" })
}

@Test @MainActor func upgradeThatSucceedsDespiteCancelIsRecordedAsSucceededAndRefreshes() async throws {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    let package = OutdatedPackage(name: "late", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let client = MockBrewClient()
    await client.pauseIgnoringCancellation("brew upgrade late")
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.upgrade(package)
    await client.waitForCallCount(1)
    let operation = try #require(model.running)
    model.cancel(operation.id)
    await client.resume("brew upgrade late")
    await model.waitUntilIdle()
    await model.waitForHistoryPersistence()
    #expect(model.history.first?.result == .succeeded)
    #expect(model.history.first?.newVersion == "2")
    #expect(await client.recordedCalls().map(\.command) == ["brew upgrade late", "brew outdated --json=v2"])
    #expect(await client.installedCallCount == 1)
}

@Test @MainActor func staleInstalledRefreshDoesNotOverwriteNewerLoad() async {
    let temporary = TemporaryHistoryStore()
    defer { temporary.cleanup() }
    func installed(_ name: String) -> InstalledPackage {
        InstalledPackage(reference: PackageReference(name: name, kind: .formula), version: "1", description: "", homepage: "",
                         tap: "", pinned: false, outdated: false, installedOnRequest: true, dependencies: [])
    }
    let client = MockBrewClient(installedPackages: [installed("old")])
    await client.pauseNextInstalled()
    let model = BrewerModel(client: client, historyStore: temporary.store)
    model.install(PackageReference(name: "new", kind: .formula))
    await client.waitForInstalledCallCount(1)  // post-install refresh is now paused with the old list
    await client.setInstalledPackages([installed("new"), installed("old")])
    model.loadInstalled()
    await model.waitForReadTasks()
    #expect(model.installedPackages.map(\.reference.name) == ["new", "old"])
    await client.resumeInstalled()
    await model.waitUntilIdle()
    await model.waitForHistoryPersistence()
    #expect(model.installedPackages.map(\.reference.name) == ["new", "old"])
}

private final class OutputRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    private var waiters: [(String, CheckedContinuation<Bool, Never>)] = []
    var value: String { lock.lock(); defer { lock.unlock() }; return storage }

    func append(_ text: String) {
        lock.lock()
        storage += text
        let ready = waiters.filter { storage.contains($0.0) }
        waiters.removeAll { storage.contains($0.0) }
        lock.unlock()
        ready.forEach { $0.1.resume(returning: true) }
    }

    func waitForContains(_ value: String) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if storage.contains(value) {
                lock.unlock()
                continuation.resume(returning: true)
            } else {
                waiters.append((value, continuation))
                lock.unlock()
            }
        }
    }
}

private actor HistoryLoadGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func holdAfterLoadSnapshot() async {
        entered = true
        let pending = entryWaiters
        entryWaiters.removeAll()
        pending.forEach { $0.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
