import Foundation
import Darwin
import Testing
@testable import Brewer

private final class TestBundleToken {}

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

@Test func brewFailureRetainsTerminalHintAndCommand() {
    let failure = BrewFailure(exitCode: 1, stderr: "sudo: a password is required", command: "brew upgrade --cask demo")
    #expect(failure.exitCode == 1)
    #expect(failure.suggestsTerminal)
    #expect(failure.command == "brew upgrade --cask demo")
}

@Test @MainActor func upgradeAllSkipsPinnedAndRefreshesOnceAtEnd() async {
    let packages = [
        OutdatedPackage(name: "kept", installedVersions: ["1"], currentVersion: "2", pinned: true, kind: .formula),
        OutdatedPackage(name: "formula", installedVersions: ["1"], currentVersion: "2", kind: .formula),
        OutdatedPackage(name: "cask", installedVersions: ["1"], currentVersion: "2", kind: .cask)
    ]
    let client = MockBrewClient(packages: packages)
    let model = BrewerModel(client: client)
    model.refresh()
    await client.waitForCallCount(2)
    await model.waitUntilIdle()
    model.upgradeAll()
    await client.waitForCallCount(5)
    await model.waitUntilIdle()

    let commands = await client.recordedCalls().map(\.command)
    #expect(commands == ["brew update", "brew outdated --json=v2", "brew upgrade formula",
                         "brew upgrade --cask cask", "brew outdated --json=v2"])
}

@Test @MainActor func modelQueueSerializesThreeItemsAndCancelsMiddleItem() async throws {
    let first = OutdatedPackage(name: "first", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let second = OutdatedPackage(name: "second", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let third = OutdatedPackage(name: "third", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let client = MockBrewClient()
    await client.pause("brew upgrade first")
    let model = BrewerModel(client: client)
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
}

@Test @MainActor func cancellingRunningUpgradeDoesNotRunOutdated() async throws {
    let package = OutdatedPackage(name: "blocked", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    let client = MockBrewClient()
    await client.pause("brew upgrade blocked")
    let model = BrewerModel(client: client)
    model.upgrade(package)
    await client.waitForCallCount(1)
    let operation = try #require(model.running)
    model.cancel(operation.id)
    await model.waitUntilIdle()
    #expect(await client.recordedCalls().map(\.command) == ["brew upgrade blocked"])
}

@Test @MainActor func cancelledUpgradeAllRefreshDoesNotAffectFollowingIndividualUpgrade() async throws {
    let packages = [
        OutdatedPackage(name: "one", installedVersions: ["1"], currentVersion: "2", kind: .formula),
        OutdatedPackage(name: "two", installedVersions: ["1"], currentVersion: "2", kind: .formula)
    ]
    let client = MockBrewClient(packages: packages)
    let model = BrewerModel(client: client)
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
}

@Test @MainActor func failedUpgradeRetainsCommandAndFailureDetails() async {
    let client = MockBrewClient()
    await client.setUnexpectedFailure("Injected client failure")
    let model = BrewerModel(client: client)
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
}

@Test func collectorStreamsSplitAndInvalidUTF8AndSuppressesJSONStdout() async {
    let recorder = OutputRecorder()
    let collector = ProcessOutputCollector(streamJSON: false) { recorder.append($0) }
    await collector.receiveForTesting(Data([0xFF]), stream: .stdout)
    #expect(recorder.value == "�")
    await collector.finish(cancelled: true)

    let jsonRecorder = OutputRecorder()
    let jsonCollector = ProcessOutputCollector(streamJSON: true) { jsonRecorder.append($0) }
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
    let collector = ProcessOutputCollector(streamJSON: false) { recorder.append($0) }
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
                                         streamJSON: false, command: "test pipe timeout", drainTimeout: 0.1,
                                         output: { childOutput.append($0) })
    #expect(result.exitCode == 0)
    childPID = Int32(childOutput.value.trimmingCharacters(in: .whitespacesAndNewlines))
    #expect(ContinuousClock.now - start < .seconds(2))

    let signal = OutputRecorder()
    let command = Task {
        try await client.execute(executableURL: URL(fileURLWithPath: "/bin/sh"),
                                 arguments: ["-c", "trap '' TERM; printf started; exec sleep 30"],
                                 streamJSON: false, command: "test process cancellation", output: { signal.append($0) })
    }
    #expect(await signal.waitForContains("started"))
    command.cancel()
    await #expect(throws: CancellationError.self) { try await command.value }
}

@Test func waiterHonorsCancellationAfterProcessCompletionBeforeWait() async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "exit 0"]
    let waiter = ProcessWaiter(process: process)
    try waiter.start()
    #expect(try await waiter.wait() == 0)
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.wait() }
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
