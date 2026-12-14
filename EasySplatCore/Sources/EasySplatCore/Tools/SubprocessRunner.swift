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
        try? ctx.stdoutPipe.fileHandleForWriting.close()
        try? ctx.stderrPipe.fileHandleForWriting.close()
        ctx.stdoutCollector.drainAndFinish { Self.readQueuedOutput(from: ctx.stdoutPipe.fileHandleForReading) }
        ctx.stderrCollector.drainAndFinish { Self.readQueuedOutput(from: ctx.stderrPipe.fileHandleForReading) }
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
        let completion = SubprocessAsyncCompletion()

        ctx.process.terminationHandler = { proc in
            ctx.stdoutPipe.fileHandleForReading.readabilityHandler = nil
            ctx.stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? ctx.stdoutPipe.fileHandleForWriting.close()
            try? ctx.stderrPipe.fileHandleForWriting.close()

            ctx.stdoutCollector.drainAndFinish { Self.readQueuedOutput(from: ctx.stdoutPipe.fileHandleForReading) }
            ctx.stderrCollector.drainAndFinish { Self.readQueuedOutput(from: ctx.stderrPipe.fileHandleForReading) }
            try? ctx.stdoutPipe.fileHandleForReading.close()
            try? ctx.stderrPipe.fileHandleForReading.close()
            if cancellationState.isCancellationRequested {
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

    private static func readQueuedOutput(from handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }

        // The tool has exited. Keep its terminal events even on Stop, without
        // waiting for EOF from a descendant that inherited the pipe.
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        let limit = 1_048_576
        while collected.count < limit {
            let remaining = limit - collected.count
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, remaining)) }
            if count > 0 {
                collected.append(contentsOf: buffer.prefix(count))
            } else if count == 0 || errno != EINTR {
                break
            }
        }
        return collected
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

    private enum Phase {
        case awaitingLaunch(cancelled: Bool)
        case running(process: Process, root: ProcessIdentity?, pgid: pid_t?, cancelled: Bool)
        case terminating(root: ProcessIdentity?, pgid: pid_t?)

        var isCancellationRequested: Bool {
            switch self {
            case .awaitingLaunch(let cancelled): cancelled
            case .running(_, _, _, let cancelled): cancelled
            case .terminating: true
            }
        }
    }

    private let lock = NSLock()
    private let cancellationCleanup = DispatchGroup()
    private var phase: Phase = .awaitingLaunch(cancelled: false)

    var isCancellationRequested: Bool { lock.withLock { phase.isCancellationRequested } }

    func launch(_ process: Process, operation: () throws -> Void) throws {
        lock.lock()
        guard case .awaitingLaunch(cancelled: false) = phase else {
            lock.unlock()
            throw CancellationError()
        }
        do {
            try operation()
            let identity = Self.containmentIdentity(for: process, root: nil, pgid: nil)
            phase = .running(process: process, root: identity.root, pgid: identity.pgid, cancelled: false)
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
    }

    func requestCancellation() {
        let request: (root: ProcessIdentity?, pgid: pid_t?)? = lock.withLock {
            switch phase {
            case .awaitingLaunch:
                phase = .awaitingLaunch(cancelled: true)
                return nil
            case .running(let process, let root, let pgid, _):
                let identity = Self.containmentIdentity(for: process, root: root, pgid: pgid)
                guard identity.root != nil || identity.pgid != nil else {
                    phase = .running(process: process, root: nil, pgid: nil, cancelled: true)
                    return nil
                }
                phase = .terminating(root: identity.root, pgid: identity.pgid)
                cancellationCleanup.enter()
                return identity
            case .terminating:
                return nil
            }
        }
        guard let request else { return }

        let initialTargets = Self.currentTargets(root: request.root, processGroupID: request.pgid)
        initialTargets.forEach { $0.send(SIGINT) }

        DispatchQueue.global(qos: .userInitiated).async { [cancellationCleanup] in
            Self.runEscalation(root: request.root, processGroupID: request.pgid, initiallyInterrupted: initialTargets)
            cancellationCleanup.leave()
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

    private static func containmentIdentity(
        for process: Process,
        root existingRoot: ProcessIdentity?,
        pgid existingPGID: pid_t?
    ) -> (root: ProcessIdentity?, pgid: pid_t?) {
        guard process.isRunning else { return (existingRoot, existingPGID) }
        let rootPID = process.processIdentifier
        let root = existingRoot ?? ProcessIdentity(rootPID)
        if let existingPGID { return (root, existingPGID) }
        let pgid = getpgid(rootPID)
        let isolated = (pgid == rootPID && pgid > 1 && pgid != getpgrp()) ? pgid : nil
        return (root, isolated)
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

#endif

private final class SubprocessAsyncCompletion: @unchecked Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<SubprocessResult, Error>)
        case completed(Result<SubprocessResult, Error>)
    }

    private let lock = NSLock()
    private var state: State = .idle

    func wait() async throws -> SubprocessResult {
        try await withCheckedThrowingContinuation { continuation in
            let completed: Result<SubprocessResult, Error>? = lock.withLock {
                switch state {
                case .completed(let result):
                    return result
                case .idle, .waiting:
                    state = .waiting(continuation)
                    return nil
                }
            }
            if let completed { continuation.resume(with: completed) }
        }
    }

    func finish(_ result: Result<SubprocessResult, Error>) {
        let cont: CheckedContinuation<SubprocessResult, Error>? = lock.withLock {
            switch state {
            case .completed:
                return nil
            case .idle:
                state = .completed(result)
                return nil
            case .waiting(let current):
                state = .completed(result)
                return current
            }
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
    private var finished = false

    init(onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }

    func appendAvailableData(from handle: FileHandle) {
        lockedAppendAndEmit {
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            return data
        }
    }

    func drainAndFinish(readRemaining: () -> Data) {
        lockedAppendAndEmit(readRemaining, flush: true)
    }

    func value() -> String { output.value() }

    private func lockedAppendAndEmit(_ readRemaining: () -> Data, flush: Bool = false) {
        lock.withLock {
            guard !finished else { return }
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
                finished = true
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
    private var storage: [UInt8] = []

    func append(_ text: String) {
        lock.withLock {
            let utf8 = text.utf8
            if utf8.count >= Self.maxBytes {
                var start = utf8.index(utf8.endIndex, offsetBy: -Self.maxBytes)
                while start < utf8.endIndex, (utf8[start] & 0xC0) == 0x80 {
                    utf8.formIndex(after: &start)
                }
                storage = Array(utf8[start...])
                return
            }
            storage.append(contentsOf: utf8)
            if storage.count > Self.maxBytes {
                var cut = storage.count - Self.maxBytes
                while cut < storage.count, (storage[cut] & 0xC0) == 0x80 {
                    cut += 1
                }
                storage.removeFirst(cut)
            }
        }
    }

    func value() -> String { lock.withLock { String(decoding: storage, as: UTF8.self) } }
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
    // a line with no break this long is emitted as it stands, so one runaway line can't grow without bound
    static let maximumLineBytes = 1 << 20

    private let lock = NSLock()
    // utf-8 of the unfinished line; CR and LF are single bytes that never occur inside a multi-byte scalar
    private var pending: [UInt8] = []
    // bytes of `pending` already searched for a break, so each chunk only scans what's new
    private var scanned = 0
    private var lastWasCR = false

    func append(_ chunk: String) -> [String] {
        lock.withLock {
            pending.append(contentsOf: chunk.utf8)
            var lines: [String] = []
            var start = 0
            if lastWasCR, scanned < pending.count {
                lastWasCR = false
                if pending[scanned] == 10 {
                    start = scanned + 1
                    scanned = start
                }
            }
            var searchFrom = scanned
            while true {
                if let breakIndex = pending[searchFrom...].firstIndex(where: { $0 == 10 || $0 == 13 }) {
                    lines.append(String(decoding: pending[start..<breakIndex], as: UTF8.self))
                    var end = breakIndex + 1
                    if pending[breakIndex] == 13 {
                        if end < pending.count {
                            if pending[end] == 10 { end += 1 }
                        } else {
                            lastWasCR = true
                        }
                    }
                    start = end
                    searchFrom = end
                } else if pending.count - start > Self.maximumLineBytes {
                    var cut = start + Self.maximumLineBytes
                    while cut > start, pending[cut] & 0xC0 == 0x80 { cut -= 1 }
                    lines.append(String(decoding: pending[start..<cut], as: UTF8.self))
                    start = cut
                    searchFrom = pending.count
                } else {
                    break
                }
            }
            pending.removeFirst(start)
            scanned = pending.count
            return lines
        }
    }

    func flush() -> String? {
        lock.withLock {
            lastWasCR = false
            guard !pending.isEmpty else { return nil }
            var line = String(decoding: pending, as: UTF8.self)
            pending.removeAll()
            scanned = 0
            if line.hasSuffix("\r") { line.removeLast() }
            return line.isEmpty ? nil : line
        }
    }
}
