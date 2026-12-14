import Foundation

extension PipelineRunner {
    static func normalizedToolLogIsError(_ line: String, isError: Bool) -> Bool {
        guard isError else { return false }
        let trimmed = sanitizeToolLogLine(line).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let severity = glogSeverity(trimmed) else {
            return true
        }
        switch severity {
        case "I", "W":
            return false
        case "E", "F":
            return true
        default:
            return true
        }
    }

    static func shouldEmitToolLogLine(_ line: String, isError: Bool) -> Bool {
        let trimmed = sanitizeToolLogLine(line).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        let tracebackContext = looksLikeTracebackContextLine(trimmed)
        let hasAlertKeyword = lower.contains("warning")
            || lower.contains("warn")
            || lower.contains("error")
            || lower.contains("fatal")
            || lower.contains("failed")
        if looksLikeProgressBar(trimmed),
           !hasAlertKeyword {
            return false
        }
        if tracebackContext {
            return true
        }
        if isError {
            if hasAlertKeyword {
                return true
            }
            if glogSeverity(trimmed) == "I" {
                return false
            }
            return true
        }
        if trimmed.hasPrefix("EasySplat:") {
            return true
        }
        if let severity = glogSeverity(trimmed), severity != "I" {
            return true
        }
        if lower.contains("warning") || lower.contains("warn") {
            return true
        }
        if lower.contains("error") || lower.contains("fatal") || lower.contains("failed") {
            return true
        }
        return false
    }

    private static func looksLikeTracebackContextLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("traceback (most recent call last):") {
            return true
        }
        if lower.hasPrefix("during handling of the above exception") {
            return true
        }
        if trimmed.hasPrefix("File \"") && trimmed.contains(", line ") {
            return true
        }
        if trimmed.hasPrefix("  File \"") && trimmed.contains(", line ") {
            return true
        }
        if trimmed.hasPrefix("^") {
            return true
        }
        return false
    }

    private static func glogSeverity(_ line: String) -> Character? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 5 else { return nil }
        let chars = Array(trimmed)
        let severity = chars[0]
        switch severity {
        case "I", "W", "E", "F":
            break
        default:
            return nil
        }
        guard chars[1...4].allSatisfy(\.isNumber) else { return nil }
        return severity
    }

    static func sanitizeToolLogLine(_ line: String) -> String {
        stripLogEscapes(line, keepControlChars: false)
    }

    static func stripAnsiCodes(_ line: String) -> String {
        stripLogEscapes(line, keepControlChars: true)
    }

    private static func stripLogEscapes(_ line: String, keepControlChars: Bool) -> String {
        let scalars = Array(line.unicodeScalars)
        var output: [UnicodeScalar] = []
        output.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == 0x1B {
                if index + 1 < scalars.count {
                    let intro = scalars[index + 1].value
                    if intro == 0x5B {
                        index += 2
                        while index < scalars.count {
                            let v = scalars[index].value
                            index += 1
                            if v >= 0x40 && v <= 0x7E { break }
                        }
                        continue
                    } else if intro == 0x5D {
                        index += 2
                        while index < scalars.count {
                            let v = scalars[index].value
                            index += 1
                            if v == 0x07 || v == 0x9C { break }
                            if v == 0x1B, index < scalars.count, scalars[index].value == 0x5C {
                                index += 1
                                break
                            }
                        }
                        continue
                    }
                }
                index += 1
                continue
            }
            if keepControlChars || scalar.value == 9 || (scalar.value >= 32 && scalar.value != 127) {
                output.append(scalar)
            }
            index += 1
        }
        return String(String.UnicodeScalarView(output))
    }

    private static func looksLikeProgressBar(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower.contains("steps") && (lower.contains("/s") || lower.contains("remaining") || lower.contains("eta")) {
            return true
        }
        if lower.contains("it/s") && (lower.contains("remaining") || lower.contains("eta")) {
            return true
        }
        if trimmed.contains("░") || trimmed.contains("▓") || trimmed.contains("█") || trimmed.contains("▉") || trimmed.contains("▊") {
            return true
        }
        let nonWhitespace = trimmed.unicodeScalars.filter { !$0.properties.isWhitespace }.count
        guard nonWhitespace > 0 else { return false }
        let alnumCount = trimmed.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        return alnumCount * 3 < nonWhitespace
    }

    static func looksLikeErrorishLine(_ lowercasedLine: String) -> Bool {
        if lowercasedLine.contains("error") || lowercasedLine.contains("fatal") || lowercasedLine.contains("failed") {
            return true
        }
        if lowercasedLine.contains("panic") || lowercasedLine.contains("traceback") || lowercasedLine.contains("exception") {
            return true
        }
        if lowercasedLine.contains("warning") || lowercasedLine.contains("warn") {
            return true
        }
        return false
    }

}

final class StageTimingTracker: @unchecked Sendable {
    private struct StageState {
        var firstStartedAt: Date
        var accumulatedSeconds: TimeInterval
        var activeStart: (instant: ContinuousClock.Instant, wallClock: Date)?
        var pendingRecord: (startedAt: Date, durationSeconds: TimeInterval)?
    }

    private let lock = NSLock()
    private let clock = ContinuousClock()
    private var stages: [PipelineStage: StageState] = [:]

    init(
        initialImportDurationSeconds: TimeInterval = 0,
        importStartedAt: Date? = nil
    ) {
        let now = Date()
        let initial: TimeInterval
        let hasInitialBoundary: Bool
        if initialImportDurationSeconds.isFinite,
           initialImportDurationSeconds > 0 {
            initial = initialImportDurationSeconds
            hasInitialBoundary = true
        } else if initialImportDurationSeconds == 0,
                  importStartedAt != nil {
            initial = 0
            hasInitialBoundary = true
        } else if let importStartedAt {
            let wallDuration = now.timeIntervalSince(importStartedAt)
            initial = wallDuration.isFinite && wallDuration >= 0 ? wallDuration : 0
            hasInitialBoundary = initial > 0
        } else {
            initial = 0
            hasInitialBoundary = false
        }
        if hasInitialBoundary {
            stages[.importInput] = StageState(
                firstStartedAt: importStartedAt ?? now.addingTimeInterval(-initial),
                accumulatedSeconds: initial,
                activeStart: (instant: clock.now, wallClock: now),
                pendingRecord: nil
            )
        }
    }

    func start(_ stage: PipelineStage) {
        lock.lock()
        let now = clock.now
        let wallClock = Date()
        if var existing = stages[stage] {
            if let active = existing.activeStart {
                existing.accumulatedSeconds += Self.durationInSeconds(now - active.instant)
            }
            existing.activeStart = (instant: now, wallClock: wallClock)
            stages[stage] = existing
        } else {
            stages[stage] = StageState(
                firstStartedAt: wallClock,
                accumulatedSeconds: 0,
                activeStart: (instant: now, wallClock: wallClock),
                pendingRecord: nil
            )
        }
        lock.unlock()
    }

    func finish(_ stage: PipelineStage) -> String? {
        lock.lock()
        guard var state = stages[stage], let entry = state.activeStart else {
            lock.unlock()
            return nil
        }
        state.activeStart = nil
        state.accumulatedSeconds += Self.durationInSeconds(clock.now - entry.instant)
        let totalSeconds = state.accumulatedSeconds
        state.pendingRecord = (startedAt: state.firstStartedAt, durationSeconds: totalSeconds)
        stages[stage] = state
        lock.unlock()
        return Self.format(seconds: totalSeconds)
    }

    func elapsedSeconds(_ stage: PipelineStage) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let state = stages[stage], let active = state.activeStart else { return nil }
        return state.accumulatedSeconds + Self.durationInSeconds(clock.now - active.instant)
    }

    func consumeRecord(_ stage: PipelineStage) -> (startedAt: Date, durationSeconds: TimeInterval)? {
        lock.lock()
        defer { lock.unlock() }
        guard var state = stages[stage], let record = state.pendingRecord else { return nil }
        state.pendingRecord = nil
        stages[stage] = state
        return record
    }

    private static func durationInSeconds(_ duration: Duration) -> TimeInterval {
        return max(0, TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18)
    }

    private static func format(seconds: TimeInterval) -> String {
        let totalSeconds = Int(seconds.rounded(.down))

        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        if totalSeconds < 3600 {
            let minutes = totalSeconds / 60
            let rem = totalSeconds % 60
            return "\(minutes)m \(rem)s"
        }
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        return "\(hours)h \(minutes)m"
    }
}

final class PipelineLogger: @unchecked Sendable {
    private static let failureDetailLineLimit = 12

    private let eventsURL: URL
    private let logURL: URL
    private let emit: @Sendable (PipelineEvent) -> Void
    private let now: @Sendable () -> Date
    private let encoder: JSONEncoder
    private let logHandle: FileHandle?
    private let eventsHandle: FileHandle?
    private let lock = NSLock()
    private var lastProgressKeyByStage: [PipelineStage: String] = [:]

    init(
        eventsURL: URL,
        logURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        emit: @escaping @Sendable (PipelineEvent) -> Void
    ) {
        self.eventsURL = eventsURL
        self.logURL = logURL
        self.now = now
        self.emit = emit
        self.encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: eventsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.logHandle = try? SecureLogFileHandle.openForReplacing(at: logURL)
        self.eventsHandle = try? SecureLogFileHandle.openForReplacing(at: eventsURL)
        if self.logHandle == nil {
            FileHandle.standardError.write(Data("PipelineLogger: failed to open pipeline log at \(logURL.path)\n".utf8))
        }
        if self.eventsHandle == nil {
            FileHandle.standardError.write(Data("PipelineLogger: failed to open events log at \(eventsURL.path)\n".utf8))
        }
    }

    deinit {
        try? logHandle?.close()
        try? eventsHandle?.close()
    }

    func emit(_ event: PipelineEvent) {
        emit(event)
        if case .trainingPreviewPublished = event { return }
        if case .sfmSnapshotPublished = event { return }
        lock.lock()
        appendEvent(event)
        switch event {
        case let .stageStarted(stage):
            appendLogLine(stage: stage, line: "Stage started", isError: false)
        case let .stageProgress(stage, fraction, message):
            appendProgressLine(stage: stage, fraction: fraction, message: message)
        case let .stageLog(stage, line, isError):
            appendLogLine(stage: stage, line: line, isError: isError)
        case let .stageFinished(stage):
            appendLogLine(stage: stage, line: "Stage finished", isError: false)
        case .trainingPreviewPublished, .sfmSnapshotPublished,
             .sfmMappingAttemptStarted, .sfmImageRegistered, .trainingTelemetry,
             .trainingPreviewWithheld:
            break
        case .trainingHoldoutEvaluated(let evaluation):
            let psnr = evaluation.meanPSNR.map { String(format: "%.2f dB", $0) } ?? "unavailable"
            appendLogLine(
                stage: .trainSplat,
                line: "Held-out PSNR \(psnr) over \(evaluation.evaluatedCount) of \(evaluation.cameraCount) views.",
                isError: false
            )
        case .trainingPreviewDisabled(let reason):
            appendLogLine(
                stage: .trainSplat,
                line: "Live preview stopped: \(reason). Training is unaffected.",
                isError: false
            )
        case let .pipelineFailed(stage, userMessage, debugMessage):
            appendLogLine(stage: stage, line: userMessage, isError: true)
            let detail = debugMessage
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != userMessage }
            for line in detail.prefix(Self.failureDetailLineLimit) {
                appendLogLine(stage: stage, line: "Failure detail: \(line)", isError: true)
            }
            if detail.count > Self.failureDetailLineLimit {
                appendLogLine(
                    stage: stage,
                    line: "Failure detail: (\(detail.count - Self.failureDetailLineLimit) more lines in events.jsonl)",
                    isError: true
                )
            }
        }
        lock.unlock()
    }

    private func appendEvent(_ event: PipelineEvent) {
        guard let data = try? encoder.encode(event) else { return }
        var line = PipelineEventRecord.stamping(data, at: now())
        line.append(0x0A)
        guard let handle = eventsHandle else { return }
        do {
            try handle.write(contentsOf: line)
        } catch {
            return
        }
    }

    private func appendLogLine(stage: PipelineStage?, line: String, isError: Bool) {
        guard let handle = logHandle else { return }
        let prefix = isError ? "[err] " : ""
        let stagePrefix: String = {
            guard let stage else { return "" }
            return "[\(stage.displayName)] "
        }()
        if let data = "\(prefix)\(stagePrefix)\(line)\n".data(using: .utf8) {
            do {
                try handle.write(contentsOf: data)
            } catch {
                return
            }
        }
    }

    private func appendProgressLine(stage: PipelineStage, fraction: Double, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let line: String
        let key: String
        if !fraction.isFinite || fraction < 0 {
            line = trimmed
            key = trimmed
        } else {
            let pct = fraction >= 1 ? 100 : min(99, Int((fraction * 100).rounded()))
            line = "\(pct)% \(trimmed)"
            key = pct < 100 ? "\(pct)%" : line
        }
        if lastProgressKeyByStage[stage] == key {
            return
        }
        lastProgressKeyByStage[stage] = key
        appendLogLine(stage: stage, line: line, isError: false)
    }
}
