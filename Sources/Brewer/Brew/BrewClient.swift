import Foundation
import Darwin

public enum BrewOperation: Sendable {
    case update
    case outdated
    case upgrade(OutdatedPackage)
    case install(PackageReference), uninstall(PackageReference), pin(String), unpin(String)
    case installed, search(PackageReference.Kind, String), info(PackageReference)
    case cleanup, cleanupPreview

    var arguments: [String] {
        switch self {
        case .update: ["update"]
        case .outdated: ["outdated", "--json=v2"]
        case .upgrade(let package): ["upgrade"] + (package.kind == .cask ? ["--cask"] : []) + [package.name]
        case .install(let package): ["install"] + package.kind.flag + [package.name]
        case .uninstall(let package): ["uninstall"] + package.kind.flag + [package.name]
        case .pin(let name): ["pin", name]
        case .unpin(let name): ["unpin", name]
        case .installed: ["info", "--json=v2", "--installed"]
        case .search(let kind, let query): ["search", kind == .cask ? "--cask" : "--formula", "--", query]
        case .info(let package): ["info", "--json=v2"] + package.kind.flag + [package.name]
        case .cleanup: ["cleanup"]
        case .cleanupPreview: ["cleanup", "-n"]
        }
    }

    var command: String { "brew " + arguments.joined(separator: " ") }
    var package: OutdatedPackage? { if case .upgrade(let package) = self { package } else { nil } }
}

public struct CleanupPreview: Sendable, Equatable {
    public let itemCount: Int
    public let bytesToFree: Int64?
    public var formattedSize: String? {
        guard let bytesToFree else { return nil }
        let units: [(Int64, String)] = [(1_073_741_824, "GB"), (1_048_576, "MB"), (1_024, "KB")]
        for (scale, unit) in units where bytesToFree >= scale {
            return String(format: "%.1f %@", Double(bytesToFree) / Double(scale), unit)
        }
        return "\(bytesToFree) bytes"
    }
    public static func parse(_ text: String) -> CleanupPreview {
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        let sizeLine = lines.first { $0.localizedCaseInsensitiveContains("would free approximately") }
        var bytes: Int64?
        if let sizeLine, let match = sizeLine.range(of: #"([0-9]+(?:\.[0-9]+)?)\s*(KB|MB|GB)"#, options: .regularExpression)?.lowerBound {
            let value = String(sizeLine[match...])
            if let range = value.range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression), let number = Double(value[range]) {
                let unit = value.dropFirst(range.upperBound.utf16Offset(in: value)).trimmingCharacters(in: .whitespaces).uppercased()
                let multiplier: Double = unit.hasPrefix("GB") ? 1_073_741_824 : unit.hasPrefix("MB") ? 1_048_576 : 1_024
                bytes = Int64(number * multiplier)
            }
        }
        let targets = lines.filter { line in
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !value.isEmpty && !value.hasPrefix("==>") && !value.hasPrefix("warning:") && !value.hasPrefix("error:")
        }
        return CleanupPreview(itemCount: targets.count, bytesToFree: bytes)
    }
}

public struct PackageReference: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable, Hashable { case formula, cask
        var flag: [String] { self == .cask ? ["--cask"] : [] }
    }
    public let name: String
    public let kind: Kind
    public var id: String { "\(kind.rawValue):\(name)" }
    public init(name: String, kind: Kind) { self.name = name; self.kind = kind }
}

public struct InstalledPackage: Identifiable, Hashable, Sendable {
    public let reference: PackageReference
    public let fullName: String?
    public let version: String
    public let description: String
    public let homepage: String
    public let tap: String
    public let pinned: Bool
    public let outdated: Bool
    public let installedOnRequest: Bool
    public let dependencies: [String]
    public var dependents: [String] = []
    public var id: String { reference.id }

    public init(reference: PackageReference, fullName: String? = nil, version: String, description: String, homepage: String,
                tap: String, pinned: Bool, outdated: Bool, installedOnRequest: Bool, dependencies: [String],
                dependents: [String] = []) {
        self.reference = reference; self.fullName = fullName; self.version = version; self.description = description
        self.homepage = homepage; self.tap = tap; self.pinned = pinned; self.outdated = outdated
        self.installedOnRequest = installedOnRequest; self.dependencies = dependencies; self.dependents = dependents
    }
}

public struct PackageSearchResult: Identifiable, Hashable, Sendable {
    public let reference: PackageReference
    public var id: String { reference.id }
    public init(reference: PackageReference) { self.reference = reference }
}

public enum InstalledPackageParser {
    public static func parse(_ data: Data) throws -> [InstalledPackage] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let formulae = root["formulae"] as? [[String: Any]] ?? []
        let casks = root["casks"] as? [[String: Any]] ?? []
        var result: [InstalledPackage] = []
        var dependencyAliases: [String: [String]] = [:]
        for item in formulae {
            let name = item["name"] as? String ?? item["full_name"] as? String ?? ""
            let installs = item["installed"] as? [[String: Any]] ?? []
            guard !name.isEmpty, let install = installs.last else { continue }
            let runtimeDependencies = install["runtime_dependencies"] as? [[String: Any]] ?? []
            let deps = runtimeDependencies.compactMap { $0["name"] as? String ?? $0["full_name"] as? String }
            for dep in runtimeDependencies {
                for key in [dep["name"] as? String, dep["full_name"] as? String].compactMap({ $0 }) {
                    dependencyAliases[key, default: []].append(name)
                }
            }
            let versions = item["versions"] as? [String: Any] ?? [:]
            result.append(InstalledPackage(reference: .init(name: name, kind: .formula), fullName: item["full_name"] as? String, version: install["version"] as? String ?? "",
                description: item["desc"] as? String ?? "", homepage: item["homepage"] as? String ?? "", tap: item["tap"] as? String ?? "",
                pinned: item["pinned"] as? Bool ?? false, outdated: item["outdated"] as? Bool ?? false,
                installedOnRequest: install["installed_on_request"] as? Bool ?? true, dependencies: deps))
            _ = versions
        }
        for item in casks {
            let name = item["token"] as? String ?? ""
            guard !name.isEmpty else { continue }
            result.append(InstalledPackage(reference: .init(name: name, kind: .cask), version: item["installed"] as? String ?? item["version"] as? String ?? "",
                description: item["desc"] as? String ?? "", homepage: item["homepage"] as? String ?? "", tap: item["tap"] as? String ?? "",
                pinned: item["pinned"] as? Bool ?? false, outdated: item["outdated"] as? Bool ?? false,
                installedOnRequest: true, dependencies: []))
        }
        return result.map { package in
            var copy = package
            if package.reference.kind == .formula {
                var aliases = Set([package.reference.name])
                if let fullName = package.fullName { aliases.insert(fullName) }
                copy.dependents = Set(aliases.flatMap { dependencyAliases[$0] ?? [] }).sorted()
            }
            return copy
        }.sorted { $0.reference.name.localizedStandardCompare($1.reference.name) == .orderedAscending }
    }

    public static func parseSearch(_ text: String, kind: PackageReference.Kind) -> [PackageSearchResult] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("==>") }
            .map { PackageSearchResult(reference: .init(name: $0, kind: kind)) }
    }

    public static func parseInfo(_ data: Data, reference: PackageReference) throws -> InstalledPackage? {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let items = root[reference.kind == .formula ? "formulae" : "casks"] as? [[String: Any]] ?? []
        guard let item = items.first else { return nil }
        if reference.kind == .cask {
            return InstalledPackage(reference: reference, fullName: item["full_token"] as? String, version: item["version"] as? String ?? "", description: item["desc"] as? String ?? "",
                homepage: item["homepage"] as? String ?? "", tap: item["tap"] as? String ?? "", pinned: false, outdated: false,
                installedOnRequest: true, dependencies: (item["depends_on"] as? [String: Any])?.keys.sorted() ?? [])
        }
        let versions = item["versions"] as? [String: Any] ?? [:]
        let install = (item["installed"] as? [[String: Any]])?.last
        let dependencies = (item["dependencies"] as? [String]) ?? []
        return InstalledPackage(reference: reference, fullName: item["full_name"] as? String, version: install?["version"] as? String ?? versions["stable"] as? String ?? "",
            description: item["desc"] as? String ?? "", homepage: item["homepage"] as? String ?? "", tap: item["tap"] as? String ?? "",
            pinned: item["pinned"] as? Bool ?? false, outdated: false, installedOnRequest: install?["installed_on_request"] as? Bool ?? true,
            dependencies: (install?["runtime_dependencies"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String ?? $0["full_name"] as? String }.ifEmpty(dependencies))
    }
}

private extension Array where Element == String { func ifEmpty(_ fallback: [String]) -> [String] { isEmpty ? fallback : self } }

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
    func installed(output: @escaping @Sendable (String) -> Void) async throws -> [InstalledPackage]
    func search(_ kind: PackageReference.Kind, query: String, output: @escaping @Sendable (String) -> Void) async throws -> [PackageSearchResult]
    func info(_ reference: PackageReference, output: @escaping @Sendable (String) -> Void) async throws -> InstalledPackage?
    func cleanupPreview() async throws -> CleanupPreview
}

public extension BrewClient {
    func installed(output: @escaping @Sendable (String) -> Void) async throws -> [InstalledPackage] { [] }
    func search(_ kind: PackageReference.Kind, query: String, output: @escaping @Sendable (String) -> Void) async throws -> [PackageSearchResult] { [] }
    func info(_ reference: PackageReference, output: @escaping @Sendable (String) -> Void) async throws -> InstalledPackage? { nil }
    func cleanupPreview() async throws -> CleanupPreview {
        let capture = BrewTextCapture()
        _ = try await run(.cleanupPreview) { capture.append($0) }
        return CleanupPreview.parse(capture.value)
    }
}

public struct ProcessBrewClient: BrewClient {
    public init() {}

    private var brewEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.merging([
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1", "NONINTERACTIVE": "1"
        ]) { _, new in new }
    }

    private var brewURL: URL? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func isNoSearchResults(_ error: Error) -> Bool {
        guard case BrewClientError.failed(let failure) = error else { return false }
        return failure.exitCode == 1 && failure.stderr.localizedCaseInsensitiveContains("No formulae or casks found")
    }

    public func run(_ operation: BrewOperation, output: @escaping @Sendable (String) -> Void) async throws -> [OutdatedPackage] {
        guard let brewURL else { throw BrewClientError.unavailable }
        let result = try await execute(executableURL: brewURL, arguments: operation.arguments,
                                       bufferStdout: ["outdated", "info"].contains(operation.arguments.first ?? ""),
                                       command: operation.command, environment: brewEnvironment, output: output)
        if operation.arguments.first == "outdated" { return try BrewOutputParser.parseOutdated(result.stdout) }
        return []
    }

    public func installed(output: @escaping @Sendable (String) -> Void) async throws -> [InstalledPackage] {
        guard let brewURL else { throw BrewClientError.unavailable }
        let result = try await execute(executableURL: brewURL, arguments: BrewOperation.installed.arguments, bufferStdout: true,
                                       command: BrewOperation.installed.command, environment: brewEnvironment, output: output)
        return try await Task.detached(priority: .userInitiated) { try InstalledPackageParser.parse(result.stdout) }.value
    }

    public func search(_ kind: PackageReference.Kind, query: String, output: @escaping @Sendable (String) -> Void) async throws -> [PackageSearchResult] {
        guard let brewURL else { throw BrewClientError.unavailable }
        let args = BrewOperation.search(kind, query).arguments
        do {
            let result = try await execute(executableURL: brewURL, arguments: args, bufferStdout: true,
                                           command: "brew " + args.joined(separator: " "), environment: brewEnvironment, output: output)
            return InstalledPackageParser.parseSearch(String(decoding: result.stdout, as: UTF8.self), kind: kind)
        } catch where Self.isNoSearchResults(error) {
            return []
        }
    }

    public func info(_ reference: PackageReference, output: @escaping @Sendable (String) -> Void) async throws -> InstalledPackage? {
        guard let brewURL else { throw BrewClientError.unavailable }
        let op = BrewOperation.info(reference)
        let result = try await execute(executableURL: brewURL, arguments: op.arguments, bufferStdout: true,
                                       command: op.command, environment: brewEnvironment, output: output)
        return try await Task.detached(priority: .userInitiated) { try InstalledPackageParser.parseInfo(result.stdout, reference: reference) }.value
    }

    public func cleanupPreview() async throws -> CleanupPreview {
        guard let brewURL else { throw BrewClientError.unavailable }
        let operation = BrewOperation.cleanupPreview
        let result = try await execute(executableURL: brewURL, arguments: operation.arguments, bufferStdout: true,
                                       command: operation.command, environment: brewEnvironment, output: { _ in })
        return CleanupPreview.parse(String(decoding: result.stdout, as: UTF8.self))
    }

    func execute(executableURL: URL, arguments: [String], bufferStdout: Bool, command: String,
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
        let collector = ProcessOutputCollector(bufferStdout: bufferStdout, drainTimeout: drainTimeout, output: output)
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
            // No checkCancellation here: if brew already exited 0, the work is done and
            // reporting it as cancelled would be wrong. ProcessWaiter throws for cancelled
            // runs that did not succeed.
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

    /// A run that exits 0 counts as succeeded even if cancellation arrived meanwhile;
    /// any other exit after a cancel request is reported as `CancellationError`.
    func wait() async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let completedStatus {
                let wasCancelled = cancelled
                lock.unlock()
                Self.resume(continuation, status: completedStatus, cancelled: wasCancelled)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    private static func resume(_ continuation: CheckedContinuation<Int32, Error>, status: Int32, cancelled: Bool) {
        if status != 0 && cancelled { continuation.resume(throwing: CancellationError()) }
        else { continuation.resume(returning: status) }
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
        if let continuation { Self.resume(continuation, status: status, cancelled: wasCancelled) }
    }
}

final class ProcessOutputCollector: @unchecked Sendable {
    enum Stream: Hashable { case stdout, stderr }
    private let queue = DispatchQueue(label: "io.github.m-tkg.Brewer.process-output")
    private let bufferStdout: Bool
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

    init(bufferStdout: Bool, drainTimeout: TimeInterval = 2.5, output: @escaping @Sendable (String) -> Void) {
        self.bufferStdout = bufferStdout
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
            if bufferStdout { stdoutBytes.append(bytes) }
            else { stdoutPending.append(bytes); emitPending(stream: .stdout) }
        case .stderr:
            stderrBytes.append(bytes)
            if stderrBytes.count > 8_192 {
                stderrBytes.removeFirst(stderrBytes.count - 8_192)
                // Don't start the tail in the middle of a multi-byte character.
                while let first = stderrBytes.first, first & 0xC0 == 0x80 { stderrBytes.removeFirst() }
            }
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
        if bufferStdout {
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
    public var installedPackages: [InstalledPackage]
    public private(set) var calls: [BrewOperationRecord] = []
    public private(set) var installedCallCount = 0
    public private(set) var searchCalls: [(PackageReference.Kind, String)] = []
    public private(set) var infoCalls: [PackageReference] = []
    public var searchResults: [PackageReference.Kind: [PackageSearchResult]]
    public var infoResults: [String: InstalledPackage]
    public var cleanupPreviewValue = CleanupPreview(itemCount: 0, bytesToFree: nil)
    public private(set) var cleanupPreviewCallCount = 0
    private var failure: BrewFailure?
    private var unexpectedFailure: String?
    private var callWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var infoCallWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var gates: [String: MockOperationGate] = [:]
    private var infoGates: [String: MockOperationGate] = [:]
    private var nextInstalledGate: MockOperationGate?
    private var pausedInstalledGate: MockOperationGate?
    private var installedCallWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var searchFailures: [PackageReference.Kind: BrewFailure] = [:]

    public init(packages: [OutdatedPackage] = [], installedPackages: [InstalledPackage] = [],
                searchResults: [PackageReference.Kind: [PackageSearchResult]] = [:],
                infoResults: [String: InstalledPackage] = [:], failure: BrewFailure? = nil) {
        self.packages = packages
        self.installedPackages = installedPackages
        self.searchResults = searchResults
        self.infoResults = infoResults
        self.failure = failure
    }

    public func installed(output: @escaping @Sendable (String) -> Void) async throws -> [InstalledPackage] {
        installedCallCount += 1
        let snapshot = installedPackages
        let ready = installedCallWaiters.filter { installedCallCount >= $0.0 }
        installedCallWaiters.removeAll { installedCallCount >= $0.0 }
        ready.forEach { $0.1.resume() }
        if let gate = nextInstalledGate {
            nextInstalledGate = nil
            pausedInstalledGate = gate
            try await gate.wait()
        }
        return snapshot
    }

    /// The next installed() call returns the list as it was when called, but only after resumeInstalled().
    public func pauseNextInstalled() { nextInstalledGate = MockOperationGate(ignoresCancellation: true) }
    public func resumeInstalled() async { await pausedInstalledGate?.release(); pausedInstalledGate = nil }
    public func waitForInstalledCallCount(_ count: Int) async {
        if installedCallCount >= count { return }
        await withCheckedContinuation { installedCallWaiters.append((count, $0)) }
    }

    public func search(_ kind: PackageReference.Kind, query: String, output: @escaping @Sendable (String) -> Void) async throws -> [PackageSearchResult] {
        searchCalls.append((kind, query))
        if let failure = searchFailures[kind] { throw BrewClientError.failed(failure) }
        return searchResults[kind] ?? []
    }

    public func info(_ reference: PackageReference, output: @escaping @Sendable (String) -> Void) async throws -> InstalledPackage? {
        infoCalls.append(reference)
        let ready = infoCallWaiters.filter { infoCalls.count >= $0.0 }
        infoCallWaiters.removeAll { infoCalls.count >= $0.0 }
        ready.forEach { $0.1.resume() }
        if let gate = infoGates[reference.id] { try await gate.wait() }
        return infoResults[reference.id]
    }

    public func cleanupPreview() async throws -> CleanupPreview {
        cleanupPreviewCallCount += 1
        if let failure { throw BrewClientError.failed(failure) }
        return cleanupPreviewValue
    }
    public func setCleanupPreview(_ preview: CleanupPreview) { cleanupPreviewValue = preview }

    public func setSearchFailure(_ failure: BrewFailure?, kind: PackageReference.Kind) {
        searchFailures[kind] = failure
    }

    public func setInstalledPackages(_ packages: [InstalledPackage]) { installedPackages = packages }
    public func pauseInfo(_ reference: PackageReference) { infoGates[reference.id] = MockOperationGate() }
    public func resumeInfo(_ reference: PackageReference) async { await infoGates[reference.id]?.release(); infoGates[reference.id] = nil }

    public func searchCallValues() -> [(PackageReference.Kind, String)] { searchCalls }
    public func infoCallValues() -> [PackageReference] { infoCalls }
    public func waitForInfoCallCount(_ count: Int) async {
        if infoCalls.count >= count { return }
        await withCheckedContinuation { infoCallWaiters.append((count, $0)) }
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
    public func pauseIgnoringCancellation(_ command: String) { gates[command] = MockOperationGate(ignoresCancellation: true) }
    public func resume(_ command: String) async { await gates[command]?.release(); gates[command] = nil }
    public func setFailure(_ failure: BrewFailure?) { self.failure = failure }
    public func setUnexpectedFailure(_ message: String?) { unexpectedFailure = message }

    public func waitForCallCount(_ count: Int) async {
        if calls.count >= count { return }
        await withCheckedContinuation { callWaiters.append((count, $0)) }
    }
}

private final class BrewTextCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    var value: String { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ text: String) { lock.lock(); storage += text; lock.unlock() }
}

private actor MockOperationGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private let ignoresCancellation: Bool

    init(ignoresCancellation: Bool = false) { self.ignoresCancellation = ignoresCancellation }

    func wait() async throws {
        if ignoresCancellation {
            // Mimics a brew process that finishes successfully even though a cancel was requested.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if released { continuation.resume() } else { waiters.append(continuation) }
            }
            return
        }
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
