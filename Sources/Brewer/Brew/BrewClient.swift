import Foundation
import Darwin

public enum BrewOperation: Sendable {
    case update
    case outdated
    case upgrade(OutdatedPackage)

    var arguments: [String] {
        switch self {
        case .update: ["update"]
        case .outdated: ["outdated", "--json=v2"]
        case .upgrade(let package): ["upgrade"] + (package.kind == .cask ? ["--cask"] : []) + [package.name]
        }
    }

    var command: String { "brew " + arguments.joined(separator: " ") }
    var package: OutdatedPackage? { if case .upgrade(let package) = self { package } else { nil } }
}

public struct BrewFailure: Error, LocalizedError, Sendable, Equatable {
    public let exitCode: Int32
    public let stderr: String
    public let command: String

    public var errorDescription: String? { "\(command) failed (exit \(exitCode))." }
    public var suggestsTerminal: Bool {
        let text = stderr.lowercased()
        return text.contains("sudo") || text.contains("password") || text.contains("administrator")
    }

    public init(exitCode: Int32, stderr: String, command: String) {
        self.exitCode = exitCode
        self.stderr = stderr
        self.command = command
    }
}

public enum BrewClientError: Error, LocalizedError, Sendable {
    case unavailable
    case failed(BrewFailure)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Homebrew was not found."
        case .failed(let failure): failure.errorDescription
        }
    }
}

public protocol BrewClient: Sendable {
    func run(_ operation: BrewOperation, output: @escaping @Sendable (String) -> Void) async throws -> [OutdatedPackage]
}

public struct ProcessBrewClient: BrewClient {
    public init() {}

    private var brewURL: URL? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func run(_ operation: BrewOperation, output: @escaping @Sendable (String) -> Void) async throws -> [OutdatedPackage] {
        guard let brewURL else { throw BrewClientError.unavailable }
        let environment = ProcessInfo.processInfo.environment.merging([
            "HOMEBREW_NO_AUTO_UPDATE": "1",
            "HOMEBREW_NO_ENV_HINTS": "1",
            "NONINTERACTIVE": "1"
        ]) { _, new in new }
        let result = try await execute(executableURL: brewURL, arguments: operation.arguments,
                                       streamJSON: operation.arguments.first == "outdated",
                                       command: operation.command, environment: environment, output: output)
        if operation.arguments.first == "outdated" { return try BrewOutputParser.parseOutdated(result.stdout) }
        return []
    }

    func execute(executableURL: URL, arguments: [String], streamJSON: Bool, command: String,
                 environment: [String: String] = ProcessInfo.processInfo.environment,
                 drainTimeout: TimeInterval = 2.5,
                 output: @escaping @Sendable (String) -> Void) async throws -> ProcessResult {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let collector = ProcessOutputCollector(streamJSON: streamJSON, drainTimeout: drainTimeout, output: output)
        collector.attach(stdoutPipe.fileHandleForReading, stream: .stdout)
        collector.attach(stderrPipe.fileHandleForReading, stream: .stderr)
        let waiter = ProcessWaiter(process: process)

        let status: Int32
        do {
            status = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try waiter.start()
                return try await waiter.wait()
            } onCancel: {
                waiter.cancel()
            }
            try Task.checkCancellation()
        } catch {
            await collector.finish(cancelled: true)
            throw error
        }
        await collector.finish(cancelled: false)
        guard status == 0 else {
            throw BrewClientError.failed(BrewFailure(exitCode: status, stderr: collector.stderrTail,
                                                       command: command))
        }
        return ProcessResult(exitCode: status, stdout: collector.stdout, stderr: collector.stderrTail)
    }
}

struct ProcessResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: String
}

final class ProcessWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var continuation: CheckedContinuation<Int32, Error>?
    private var completedStatus: Int32?
    private var cancelled = false

    init(process: Process) {
        self.process = process
        process.terminationHandler = { [weak self] process in self?.complete(status: process.terminationStatus) }
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        do { try process.run() }
        catch { process.terminationHandler = nil; throw error }
    }

    func wait() async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if cancelled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
            } else if let completedStatus {
                lock.unlock()
                continuation.resume(returning: completedStatus)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let running = process.isRunning
        let forceKill = DispatchWorkItem { [weak self] in self?.forceKillIfRunning() }
        forceKillWorkItem = running ? forceKill : nil
        lock.unlock()
        guard running else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: forceKill)
    }

    private var forceKillWorkItem: DispatchWorkItem?

    private func forceKillIfRunning() {
        lock.lock()
        let shouldKill = cancelled && process.isRunning
        let pid = process.processIdentifier
        lock.unlock()
        if shouldKill { _ = kill(pid, SIGKILL) }
    }

    private func complete(status: Int32) {
        lock.lock()
        guard completedStatus == nil else { lock.unlock(); return }
        completedStatus = status
        let continuation = self.continuation
        self.continuation = nil
        let forceKillWorkItem = self.forceKillWorkItem
        self.forceKillWorkItem = nil
        let wasCancelled = cancelled
        lock.unlock()
        forceKillWorkItem?.cancel()
        if wasCancelled { continuation?.resume(throwing: CancellationError()) }
        else { continuation?.resume(returning: status) }
    }
}

final class ProcessOutputCollector: @unchecked Sendable {
    enum Stream: Hashable { case stdout, stderr }
    private let queue = DispatchQueue(label: "io.github.m-tkg.Brewer.process-output")
    private let streamJSON: Bool
    private let output: @Sendable (String) -> Void
    private let drainTimeout: TimeInterval
    private var stdoutBytes = Data()
    private var stderrBytes = Data()
    private var stdoutPending = Data()
    private var stderrPending = Data()
    private var finished = false
    private var isFinishing = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var timeoutWorkItem: DispatchWorkItem?
    private var handles: [Stream: FileHandle] = [:]
    private var sources: [Stream: DispatchSourceRead] = [:]

    init(streamJSON: Bool, drainTimeout: TimeInterval = 2.5, output: @escaping @Sendable (String) -> Void) {
        self.streamJSON = streamJSON
        self.drainTimeout = drainTimeout
        self.output = output
    }

    func attach(_ handle: FileHandle, stream: Stream) {
        queue.sync {
            let descriptor = handle.fileDescriptor
            let flags = fcntl(descriptor, F_GETFL)
            if flags != -1 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
            handles[stream] = handle
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable(stream) }
            source.setCancelHandler { try? handle.close() }
            sources[stream] = source
            source.resume()
        }
    }

    var stdout: Data { queue.sync { stdoutBytes } }
    var stderrTail: String { queue.sync { String(decoding: stderrBytes, as: UTF8.self) } }

    func receiveForTesting(_ bytes: Data, stream: Stream) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.consume(bytes, stream: stream)
                continuation.resume()
            }
        }
    }

    private func readAvailable(_ stream: Stream) {
        guard !finished, let handle = handles[stream] else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                consume(Data(buffer.prefix(count)), stream: stream)
                continue
            }
            if count == 0 { close(stream); finishIfDrained(); return }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            close(stream)
            finishIfDrained()
            return
        }
    }

    private func consume(_ bytes: Data, stream: Stream) {
        switch stream {
        case .stdout:
            if streamJSON { stdoutBytes.append(bytes) }
            else { stdoutPending.append(bytes); emitPending(stream: .stdout) }
        case .stderr:
            stderrBytes.append(bytes)
            if stderrBytes.count > 8_192 { stderrBytes.removeFirst(stderrBytes.count - 8_192) }
            stderrPending.append(bytes)
            emitPending(stream: .stderr)
        }
    }

    private func emitPending(stream: Stream) {
        let pending = stream == .stdout ? stdoutPending : stderrPending
        let prefixLength = Self.completeUTF8PrefixLength(pending)
        guard prefixLength > 0 else { return }
        let text = String(decoding: pending.prefix(prefixLength), as: UTF8.self)
        if stream == .stdout { stdoutPending = Data(pending.suffix(from: prefixLength)) }
        else { stderrPending = Data(pending.suffix(from: prefixLength)) }
        if !text.isEmpty { output(text) }
    }

    static func completeUTF8PrefixLength(_ bytes: Data) -> Int {
        let values = Array(bytes)
        guard !values.isEmpty else { return 0 }
        var start = values.count
        while start > max(0, values.count - 3), values[start - 1] >= 0x80, values[start - 1] <= 0xBF {
            start -= 1
        }
        let available = values.count - start
        if start > 0, start < values.count {
            let lead = values[start - 1]
            let expected: Int
            switch lead {
            case 0xC2...0xDF: expected = 2
            case 0xE0...0xEF: expected = 3
            case 0xF0...0xF4: expected = 4
            default: expected = 0
            }
            if expected > available + 1 { return start - 1 }
        } else if start == values.count, values.last.map({ (0xC2...0xF4).contains($0) }) == true {
            return values.count - 1
        }
        return values.count
    }

    func finish(cancelled: Bool) async {
        await withCheckedContinuation { continuation in
            queue.async { self.beginFinish(continuation, cancelled: cancelled) }
        }
    }

    private func beginFinish(_ continuation: CheckedContinuation<Void, Never>, cancelled: Bool) {
        if finished { continuation.resume(); return }
        finishWaiters.append(continuation)
        if isFinishing {
            if cancelled {
                closeAll()
                flushPending()
                completeFinish()
            }
            return
        }
        isFinishing = true
        if cancelled {
            closeAll()
            flushPending()
            completeFinish()
        } else {
            for stream in Array(handles.keys) { readAvailable(stream) }
            if handles.isEmpty { flushPending(); completeFinish() }
            else {
                let timeout = DispatchWorkItem { [weak self] in self?.drainTimedOut() }
                timeoutWorkItem = timeout
                queue.asyncAfter(deadline: .now() + drainTimeout, execute: timeout)
            }
        }
    }

    private func drainTimedOut() {
        guard !finished else { return }
        closeAll()
        flushPending()
        completeFinish()
    }

    private func close(_ stream: Stream) {
        sources.removeValue(forKey: stream)?.cancel()
        handles.removeValue(forKey: stream)
    }

    private func closeAll() {
        for stream in Array(handles.keys) { close(stream) }
    }

    private func finishIfDrained() {
        if isFinishing, handles.isEmpty {
            flushPending()
            completeFinish()
        }
    }

    private func flushPending() {
        if streamJSON {
            if !stderrPending.isEmpty { output(String(decoding: stderrPending, as: UTF8.self)) }
            stderrPending.removeAll()
        } else {
            if !stdoutPending.isEmpty { output(String(decoding: stdoutPending, as: UTF8.self)) }
            if !stderrPending.isEmpty { output(String(decoding: stderrPending, as: UTF8.self)) }
            stdoutPending.removeAll()
            stderrPending.removeAll()
        }
    }

    private func completeFinish() {
        guard !finished else { return }
        finished = true
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        let continuations = finishWaiters
        finishWaiters.removeAll()
        continuations.forEach { $0.resume() }
    }
}

public actor MockBrewClient: BrewClient {
    public var packages: [OutdatedPackage]
    public private(set) var calls: [BrewOperationRecord] = []
    private var failure: BrewFailure?
    private var unexpectedFailure: String?
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var gates: [String: MockOperationGate] = [:]

    public init(packages: [OutdatedPackage] = [], failure: BrewFailure? = nil) {
        self.packages = packages
        self.failure = failure
    }

    public func run(_ operation: BrewOperation, output: @escaping @Sendable (String) -> Void) async throws -> [OutdatedPackage] {
        calls.append(BrewOperationRecord(operation))
        let ready = callWaiters.filter { calls.count >= $0.0 }
        callWaiters.removeAll { calls.count >= $0.0 }
        ready.forEach { $0.1.resume() }
        if let gate = gates[operation.command] { try await gate.wait() }
        output("Completed \(operation.command)\n")
        if let unexpectedFailure { throw MockUnexpectedFailure(message: unexpectedFailure) }
        if let failure { throw BrewClientError.failed(failure) }
        if case .outdated = operation { return packages }
        return []
    }

    public func recordedCalls() -> [BrewOperationRecord] { calls }

    public func pause(_ command: String) { gates[command] = MockOperationGate() }
    public func resume(_ command: String) async { await gates[command]?.release(); gates[command] = nil }
    public func setFailure(_ failure: BrewFailure?) { self.failure = failure }
    public func setUnexpectedFailure(_ message: String?) { unexpectedFailure = message }

    public func waitForCallCount(_ count: Int) async {
        if calls.count >= count { return }
        await withCheckedContinuation { callWaiters.append((count, $0)) }
    }
}

private actor MockOperationGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if released { continuation.resume() }
                else { waiters.append(continuation) }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    private func cancel() {
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }
}

public struct BrewOperationRecord: Sendable, Equatable {
    public let command: String
    init(_ operation: BrewOperation) { command = operation.command }
}

private struct MockUnexpectedFailure: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}
