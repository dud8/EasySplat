import Foundation
#if canImport(Darwin)
import Darwin
#endif

public protocol SubprocessRunning: Sendable {
    func run(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        removingEnvironmentKeys: Set<String>,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) throws -> SubprocessResult

    func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        removingEnvironmentKeys: Set<String>,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) async throws -> SubprocessResult

    func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        removingEnvironmentKeys: Set<String>,
        onTermination: @escaping @Sendable (SubprocessResult) throws -> Void,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) async throws -> SubprocessResult
}

public extension SubprocessRunning {
    func run(
        _ launchPath: String,
        _ arguments: [String],
        onStdout: @escaping @Sendable (String) -> Void = { _ in },
        onStderr: @escaping @Sendable (String) -> Void = { _ in }
    ) throws -> SubprocessResult {
        try run(launchPath, arguments, currentDirectory: nil, environment: [:], removingEnvironmentKeys: [], onStdout: onStdout, onStderr: onStderr)
    }

    func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        onStdout: @escaping @Sendable (String) -> Void = { _ in },
        onStderr: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SubprocessResult {
        try await runAsync(launchPath, arguments, currentDirectory: nil, environment: [:], removingEnvironmentKeys: [], onStdout: onStdout, onStderr: onStderr)
    }

    func run(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) throws -> SubprocessResult {
        try run(launchPath, arguments, currentDirectory: currentDirectory, environment: environment, removingEnvironmentKeys: [], onStdout: onStdout, onStderr: onStderr)
    }

    func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) async throws -> SubprocessResult {
        try await runAsync(launchPath, arguments, currentDirectory: currentDirectory, environment: environment, removingEnvironmentKeys: [], onStdout: onStdout, onStderr: onStderr)
    }

    func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        removingEnvironmentKeys: Set<String>,
        onTermination: @escaping @Sendable (SubprocessResult) throws -> Void,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) async throws -> SubprocessResult {
        let result = try await runAsync(
            launchPath, arguments, currentDirectory: currentDirectory,
            environment: environment, removingEnvironmentKeys: removingEnvironmentKeys,
            onStdout: onStdout, onStderr: onStderr
        )
        try onTermination(result)
        return result
    }
}

public struct SubprocessEnvironmentReceipt: Sendable, Equatable {
    public let explicitOverrides: [String: String]
    public let removedKeys: Set<String>
    public let effectiveValuesForControlledKeys: [String: String]

    public init(
        explicitOverrides: [String: String],
        removedKeys: Set<String>,
        effectiveValuesForControlledKeys: [String: String]
    ) {
        self.explicitOverrides = explicitOverrides
        self.removedKeys = removedKeys
        self.effectiveValuesForControlledKeys = effectiveValuesForControlledKeys
    }
}

public struct SubprocessResult: Sendable {
    public let exitCode: Int32
    public let terminationReason: Process.TerminationReason
    public let stdout: String
    public let stderr: String
    public let environmentReceipt: SubprocessEnvironmentReceipt?

    public init(
        exitCode: Int32,
        terminationReason: Process.TerminationReason,
        stdout: String,
        stderr: String,
        environmentReceipt: SubprocessEnvironmentReceipt? = nil
    ) {
        self.exitCode = exitCode
        self.terminationReason = terminationReason
        self.stdout = stdout
        self.stderr = stderr
        self.environmentReceipt = environmentReceipt
    }
}

public final class SubprocessRunner: @unchecked Sendable, SubprocessRunning {
    public init() {}

    static func ambientSensitiveEnvironmentKeys(
        in environment: [String: String] = RuntimeEnvironment.current
    ) -> Set<String> {
        let exact: Set<String> = [
            "ALL_PROXY", "AWS_CONFIG_FILE", "AWS_SHARED_CREDENTIALS_FILE", "CURL_CA_BUNDLE",
            "GH_TOKEN", "GIT_ASKPASS", "GIT_SSH", "GIT_SSH_COMMAND",
            "GITHUB_PERSONAL_ACCESS_TOKEN", "GITHUB_TOKEN", "HTTP_PROXY", "HTTPS_PROXY",
            "NETRC", "NO_PROXY", "REQUESTS_CA_BUNDLE", "SSH_ASKPASS", "SSH_AUTH_SOCK",
            "SSL_CERT_DIR", "SSL_CERT_FILE",
        ]
        let suffixes = [
            "_ACCESS_KEY", "_API_KEY", "_CLIENT_SECRET", "_CREDENTIAL", "_CREDENTIALS",
            "_PASSWD", "_PASSWORD", "_PRIVATE_KEY", "_SECRET", "_TOKEN",
        ]
        return Set(environment.keys.filter { key in
            let upper = key.uppercased()
            return exact.contains(upper) || upper.hasPrefix("DYLD_") || upper.hasPrefix("GIT_CONFIG_")
                || suffixes.contains { upper.hasSuffix($0) }
        })
    }

    static func sanitizedAmbientEnvironment(
        _ environment: [String: String] = RuntimeEnvironment.current
    ) -> [String: String] {
        let sensitive = ambientSensitiveEnvironmentKeys(in: environment)
        return environment.filter { !sensitive.contains($0.key) }
    }

    private static func resolvedEnvironment(
        with overrides: [String: String],
        removing keys: Set<String>
    ) -> (environment: [String: String], receipt: SubprocessEnvironmentReceipt) {
        var env = RuntimeEnvironment.current
        let removed = ambientSensitiveEnvironmentKeys(in: env).union(keys)
        for key in removed { env.removeValue(forKey: key) }
        env.merge(overrides) { _, new in new }
        let controlled = removed.union(overrides.keys)
        let effective = Dictionary(uniqueKeysWithValues: controlled.compactMap { k in env[k].map { (k, $0) } })
        return (env, SubprocessEnvironmentReceipt(
            explicitOverrides: overrides, removedKeys: removed, effectiveValuesForControlledKeys: effective
        ))
    }

    private static func configureProcess(
        launchPath: String,
        arguments: [String],
        currentDirectory: URL?,
        environment: [String: String],
        removingEnvironmentKeys: Set<String>,
        onStdout: @escaping @Sendable (String) -> Void,
        onStderr: @escaping @Sendable (String) -> Void
    ) -> (
        process: Process,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        stdoutCollector: SubprocessStreamCollector,
        stderrCollector: SubprocessStreamCollector,
        receipt: SubprocessEnvironmentReceipt
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        let envResolution = resolvedEnvironment(with: environment, removing: removingEnvironmentKeys)
        process.environment = envResolution.environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutCollector = SubprocessStreamCollector(onLine: onStdout)
        let stderrCollector = SubprocessStreamCollector(onLine: onStderr)
        stdoutPipe.fileHandleForReading.readabilityHandler = { stdoutCollector.appendAvailableData(from: $0) }
        stderrPipe.fileHandleForReading.readabilityHandler = { stderrCollector.appendAvailableData(from: $0) }

        return (process, stdoutPipe, stderrPipe, stdoutCollector, stderrCollector, envResolution.receipt)
    }

    private static func closePipes(_ stdoutPipe: Pipe, _ stderrPipe: Pipe) {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
    }

    public func run(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String] = [:],
        removingEnvironmentKeys: Set<String>,
        onStdout: @escaping @Sendable (String) -> Void = { _ in },
        onStderr: @escaping @Sendable (String) -> Void = { _ in }
    ) throws -> SubprocessResult {
        let ctx = Self.configureProcess(
            launchPath: launchPath, arguments: arguments, currentDirectory: currentDirectory,
            environment: environment, removingEnvironmentKeys: removingEnvironmentKeys,
            onStdout: onStdout, onStderr: onStderr
        )
        do {
            try ctx.process.run()
        } catch {
            Self.closePipes(ctx.stdoutPipe, ctx.stderrPipe)
            throw error
        }
        ctx.process.waitUntilExit()
        ctx.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        ctx.stderrPipe.fileHandleForReading.readabilityHandler = nil
        ctx.stdoutCollector.drainAndFinish { ctx.stdoutPipe.fileHandleForReading.readDataToEndOfFile() }
        ctx.stderrCollector.drainAndFinish { ctx.stderrPipe.fileHandleForReading.readDataToEndOfFile() }
        Self.closePipes(ctx.stdoutPipe, ctx.stderrPipe)

        return SubprocessResult(
            exitCode: ctx.process.terminationStatus,
            terminationReason: ctx.process.terminationReason,
            stdout: ctx.stdoutCollector.value(),
            stderr: ctx.stderrCollector.value(),
            environmentReceipt: ctx.receipt
        )
    }

    public func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String] = [:],
        removingEnvironmentKeys: Set<String>,
        onStdout: @escaping @Sendable (String) -> Void = { _ in },
        onStderr: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SubprocessResult {
        try await runAsync(
            launchPath, arguments, currentDirectory: currentDirectory,
            environment: environment, removingEnvironmentKeys: removingEnvironmentKeys,
            onTermination: { _ in }, onStdout: onStdout, onStderr: onStderr
        )
    }

    public func runAsync(
        _ launchPath: String,
        _ arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String] = [:],
        removingEnvironmentKeys: Set<String>,
        onTermination: @escaping @Sendable (SubprocessResult) throws -> Void,
        onStdout: @escaping @Sendable (String) -> Void = { _ in },
        onStderr: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SubprocessResult {
        let ctx = Self.configureProcess(
            launchPath: launchPath, arguments: arguments, currentDirectory: currentDirectory,
            environment: environment, removingEnvironmentKeys: removingEnvironmentKeys,
            onStdout: onStdout, onStderr: onStderr
        )
        let cancellationState = SubprocessCancellationState()
        let pipeFinalization = SubprocessPipeFinalization()
        let completion = SubprocessAsyncCompletion()

        ctx.process.terminationHandler = { proc in
            let cancelledFirst = cancellationState.beginPipeFinalization { pipeFinalization.cancelPendingReads() }
            ctx.stdoutPipe.fileHandleForReading.readabilityHandler = nil
            ctx.stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? ctx.stdoutPipe.fileHandleForWriting.close()
            try? ctx.stderrPipe.fileHandleForWriting.close()

            if cancelledFirst {
                ctx.stdoutCollector.finishBufferedOutput()
                ctx.stderrCollector.finishBufferedOutput()
            } else {
                // drain stdout and stderr on separate queues or python/colmap fills the pipe buffer
                // and both processes just sit there staring at each other forever
                let drains = DispatchGroup()
                drains.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    ctx.stdoutCollector.drainAndFinish { pipeFinalization.readRemaining(from: ctx.stdoutPipe.fileHandleForReading) }
                    drains.leave()
                }
                drains.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    ctx.stderrCollector.drainAndFinish { pipeFinalization.readRemaining(from: ctx.stderrPipe.fileHandleForReading) }
                    drains.leave()
                }
                drains.wait()
            }
            try? ctx.stdoutPipe.fileHandleForReading.close()
            try? ctx.stderrPipe.fileHandleForReading.close()
            if cancellationState.finishPipeFinalization() {
                cancellationState.waitForCleanup()
            }
            let result = SubprocessResult(
                exitCode: proc.terminationStatus,
                terminationReason: proc.terminationReason,
                stdout: ctx.stdoutCollector.value(),
                stderr: ctx.stderrCollector.value(),
                environmentReceipt: ctx.receipt
            )
            do {
                try onTermination(result)
                completion.finish(.success(result))
            } catch {
                completion.finish(.failure(error))
            }
        }

        let result = try await withTaskCancellationHandler(operation: {
            do {
                try Task.checkCancellation()
                try cancellationState.launch(ctx.process) { try ctx.process.run() }
            } catch {
                Self.closePipes(ctx.stdoutPipe, ctx.stderrPipe)
                completion.finish(.failure(error))
                throw error
            }
            return try await completion.wait()
        }, onCancel: {
            cancellationState.requestCancellation()
        })

        if Task.isCancelled {
            cancellationState.requestCancellation()
            cancellationState.waitForCleanup()
            throw CancellationError()
        }
        return result
    }
}

#if canImport(Darwin)
private final class SubprocessCancellationState: @unchecked Sendable {
    private struct ProcessIdentity: Hashable, Sendable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        init?(_ pid: pid_t) {
            guard pid > 1, pid != getpid() else { return nil }
            var info = proc_bsdinfo()
            let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard size == MemoryLayout<proc_bsdinfo>.size else { return nil }
            self.pid = pid
            startSeconds = info.pbi_start_tvsec
            startMicroseconds = info.pbi_start_tvusec
        }

        var isCurrentProcess: Bool { ProcessIdentity(pid) == self }

        func send(_ signal: Int32) {
            guard isCurrentProcess else { return }
            _ = kill(pid, signal)
        }
    }

    private let lock = NSLock()
    private let cancellationCleanup = DispatchGroup()
    private var cancellationRequested = false
    private var terminationRequested = false
    private var rootIdentity: ProcessIdentity?
    private var isolatedProcessGroupID: pid_t?
    private var pipeCancellationHook: (@Sendable () -> Void)?
    private weak var launchedProcess: Process?

    func launch(_ process: Process, operation: () throws -> Void) throws {
        lock.lock()
        guard !cancellationRequested else {
            lock.unlock()
            throw CancellationError()
        }
        do {
            try operation()
            launchedProcess = process
            for _ in 0..<4 where rootIdentity == nil || isolatedProcessGroupID == nil {
                refreshContainmentIdentity()
                if rootIdentity != nil && isolatedProcessGroupID != nil { break }
                if !process.isRunning { break }
                Thread.sleep(forTimeInterval: 0.001)
            }
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
    }

    func requestCancellation() {
        let request: (shouldTerminate: Bool, root: ProcessIdentity?, pgid: pid_t?, pipeHook: (@Sendable () -> Void)?) =
            lock.withLock {
                cancellationRequested = true
                refreshContainmentIdentity()
                let hook = pipeCancellationHook
                guard !terminationRequested, rootIdentity != nil || isolatedProcessGroupID != nil else {
                    return (false, nil, nil, hook)
                }
                terminationRequested = true
                cancellationCleanup.enter()
                return (true, rootIdentity, isolatedProcessGroupID, hook)
            }
        request.pipeHook?()
        guard request.shouldTerminate else { return }

        let initialTargets = Self.currentTargets(root: request.root, processGroupID: request.pgid)
        initialTargets.forEach { $0.send(SIGINT) }

        DispatchQueue.global(qos: .userInitiated).async { [cancellationCleanup] in
            Self.runEscalation(root: request.root, processGroupID: request.pgid, initiallyInterrupted: initialTargets)
            cancellationCleanup.leave()
        }
    }

    func beginPipeFinalization(onCancellation: @escaping @Sendable () -> Void) -> Bool {
        let wasCancelled = lock.withLock {
            pipeCancellationHook = onCancellation
            return cancellationRequested
        }
        if wasCancelled { onCancellation() }
        return wasCancelled
    }

    func finishPipeFinalization() -> Bool {
        lock.withLock {
            pipeCancellationHook = nil
            return cancellationRequested
        }
    }

    func waitForCleanup() {
        _ = cancellationCleanup.wait(timeout: .now() + 2)
    }

    private static func runEscalation(
        root: ProcessIdentity?,
        processGroupID: pid_t?,
        initiallyInterrupted: Set<ProcessIdentity>
    ) {
        let started = Date()
        var interrupted = initiallyInterrupted
        var terminated: Set<ProcessIdentity> = []
        var killed: Set<ProcessIdentity> = []
        while true {
            let elapsed = Date().timeIntervalSince(started)
            let targets = currentTargets(root: root, processGroupID: processGroupID)
            if targets.isEmpty { return }
            for target in targets {
                if target == root {
                    if elapsed >= 15, killed.insert(target).inserted { target.send(SIGKILL) }
                    else if elapsed >= 12, terminated.insert(target).inserted { target.send(SIGTERM) }
                } else if elapsed >= 0.75, killed.insert(target).inserted { target.send(SIGKILL) }
                else if elapsed >= 0.25, terminated.insert(target).inserted { target.send(SIGTERM) }
                else if interrupted.insert(target).inserted { target.send(SIGINT) }
            }
            if root?.isCurrentProcess != true, elapsed >= 1.5, targets.allSatisfy({ killed.contains($0) }) { return }
            if elapsed >= 15.5 { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func refreshContainmentIdentity() {
        guard let process = launchedProcess, process.isRunning else { return }
        let rootPID = process.processIdentifier
        if rootIdentity == nil { rootIdentity = ProcessIdentity(rootPID) }
        guard isolatedProcessGroupID == nil else { return }
        let pgid = getpgid(rootPID)
        if pgid == rootPID, pgid > 1, pgid != getpgrp() {
            isolatedProcessGroupID = pgid
        }
    }

    private static func currentTargets(root: ProcessIdentity?, processGroupID: pid_t?) -> Set<ProcessIdentity> {
        if let processGroupID {
            var targets = processGroupMembers(processGroupID)
            if let root, root.isCurrentProcess { targets.insert(root) }
            return targets
        }
        guard let root, root.isCurrentProcess else { return [] }
        return Set([root]).union(descendants(of: root.pid))
    }

    private static func processGroupMembers(_ processGroupID: pid_t) -> Set<ProcessIdentity> {
        guard processGroupID > 1, processGroupID != getpgrp() else { return [] }
        let estimated = max(proc_listallpids(nil, 0), 0)
        guard estimated > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimated) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard listed > 0 else { return [] }
        return Set(pids.prefix(Int(listed)).compactMap { pid in
            guard pid > 1, pid != getpid(), getpgid(pid) == processGroupID else { return nil }
            return ProcessIdentity(pid)
        })
    }

    private static func descendants(of rootPID: pid_t) -> [ProcessIdentity] {
        var discovered: Set<ProcessIdentity> = []
        var visited: Set<pid_t> = [rootPID]
        var pending: [pid_t] = [rootPID]
        while let parent = pending.popLast() {
            for child in childPIDs(of: parent) where visited.insert(child).inserted {
                guard let identity = ProcessIdentity(child) else { continue }
                discovered.insert(identity)
                pending.append(child)
            }
        }
        return discovered.sorted { $0.pid < $1.pid }
    }

    private static func childPIDs(of parent: pid_t) -> [pid_t] {
        var capacity = 16
        while capacity <= 4_096 {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let count = proc_listchildpids(parent, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.stride))
            guard count >= 0 else { return [] }
            if count < capacity || capacity == 4_096 {
                return Array(buffer.prefix(Int(count))).filter { $0 > 1 }
            }
            capacity *= 2
        }
        return []
    }
}

private final class SubprocessPipeFinalization: @unchecked Sendable {
    private let lock = NSLock()
    private var cancellationRequested = false

    func cancelPendingReads() {
        lock.withLock { cancellationRequested = true }
    }

    func readRemaining(from handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }

        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while !lock.withLock({ cancellationRequested }) {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                collected.append(contentsOf: buffer.prefix(Int(n)))
                continue
            }
            if n == 0 { break }
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EWOULDBLOCK else { break }
            var pending = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            _ = Darwin.poll(&pending, 1, 25)
        }
        return collected
    }
}
#endif

private final class SubprocessAsyncCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SubprocessResult, Error>?
    private var result: Result<SubprocessResult, Error>?

    func wait() async throws -> SubprocessResult {
        try await withCheckedThrowingContinuation { continuation in
            let completed: Result<SubprocessResult, Error>? = lock.withLock {
                if let result { return result }
                self.continuation = continuation
                return nil
            }
            if let completed { continuation.resume(with: completed) }
        }
    }

    func finish(_ result: Result<SubprocessResult, Error>) {
        let cont: CheckedContinuation<SubprocessResult, Error>? = lock.withLock {
            guard self.result == nil else { return nil }
            self.result = result
            let current = self.continuation
            self.continuation = nil
            return current
        }
        cont?.resume(with: result)
    }
}

private final class SubprocessStreamCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let output = OutputBuffer()
    private let lineBuffer = SubprocessLineBuffer()
    private let decoder = Utf8StreamDecoder()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }

    func appendAvailableData(from handle: FileHandle) {
        lockedAppendAndEmit { handle.availableData }
    }

    func drainAndFinish(readRemaining: () -> Data) {
        lockedAppendAndEmit(readRemaining, flush: true)
    }

    func finishBufferedOutput() {
        lockedAppendAndEmit({ Data() }, flush: true)
    }

    func value() -> String { output.value() }

    private func lockedAppendAndEmit(_ readRemaining: () -> Data, flush: Bool = false) {
        lock.withLock {
            let data = readRemaining()
            var lines: [String] = []
            if !data.isEmpty {
                let text = decoder.decode(data)
                if !text.isEmpty {
                    output.append(text)
                    lines.append(contentsOf: lineBuffer.append(text))
                }
            }
            if flush {
                if let rem = decoder.flush(), !rem.isEmpty {
                    output.append(rem)
                    lines.append(contentsOf: lineBuffer.append(rem))
                }
                if let rem = lineBuffer.flush() { lines.append(rem) }
            }
            for line in lines { onLine(line) }
        }
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private static let maxBytes = 1_048_576
    private let lock = NSLock()
    private var storage = ""

    func append(_ text: String) {
        lock.withLock {
            storage += text
            if storage.utf8.count > Self.maxBytes {
                storage = TextByteLimiter.validUTF8Suffix(storage, byteLimit: Self.maxBytes)
            }
        }
    }

    func value() -> String { lock.withLock { storage } }
}

private final class Utf8StreamDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    func decode(_ data: Data) -> String {
        lock.withLock {
            pending.append(data)
            let cut = validUtf8PrefixLength(pending)
            guard cut > 0 else { return "" }
            let prefix = pending.prefix(cut)
            pending.removeFirst(cut)
            return String(decoding: prefix, as: UTF8.self)
        }
    }

    func flush() -> String? {
        lock.withLock {
            guard !pending.isEmpty else { return nil }
            let remainder = pending
            pending.removeAll(keepingCapacity: true)
            return String(decoding: remainder, as: UTF8.self)
        }
    }

    private func validUtf8PrefixLength(_ data: Data) -> Int {
        let count = data.count
        guard count > 0 else { return 0 }
        var continuations = 0
        var idx = count - 1
        while idx >= 0, (data[data.index(data.startIndex, offsetBy: idx)] & 0xC0) == 0x80 {
            continuations += 1
            idx -= 1
        }
        let startIndex: Int
        if continuations == 0 {
            startIndex = count - 1
        } else {
            if continuations > 3 { return count }
            guard idx >= 0 else { return 0 }
            startIndex = idx
        }
        let startByte = data[data.index(data.startIndex, offsetBy: startIndex)]
        let expected: Int? = if (startByte & 0x80) == 0 { 1 }
            else if (startByte & 0xE0) == 0xC0 { 2 }
            else if (startByte & 0xF0) == 0xE0 { 3 }
            else if (startByte & 0xF8) == 0xF0 { 4 }
            else { nil }
        guard let expected else { return count }
        return (count - startIndex) < expected ? startIndex : count
    }
}

final class SubprocessLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var remainder = ""

    func append(_ chunk: String) -> [String] {
        lock.withLock {
            remainder += chunk
            var lines: [String] = []
            while let scalarIndex = remainder.unicodeScalars.firstIndex(where: { $0.value == 10 || $0.value == 13 }),
                  let delimiterStart = scalarIndex.samePosition(in: remainder) {
                lines.append(String(remainder[..<delimiterStart]))
                var scalarEnd = remainder.unicodeScalars.index(after: scalarIndex)
                if remainder.unicodeScalars[scalarIndex].value == 13,
                   scalarEnd < remainder.unicodeScalars.endIndex,
                   remainder.unicodeScalars[scalarEnd].value == 10 {
                    scalarEnd = remainder.unicodeScalars.index(after: scalarEnd)
                }
                let delimiterEnd = scalarEnd.samePosition(in: remainder) ?? remainder.endIndex
                remainder.removeSubrange(remainder.startIndex..<delimiterEnd)
            }
            return lines
        }
    }

    func flush() -> String? {
        lock.withLock {
            guard !remainder.isEmpty else { return nil }
            var line = remainder
            remainder = ""
            if line.hasSuffix("\r") { line.removeLast() }
            return line.isEmpty ? nil : line
        }
    }
}
