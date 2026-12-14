import EasySplatCore
import Foundation

extension AppModel {
    nonisolated static let maximumStageLogLineBytes = 4_096

    func handle(event: PipelineEvent) {
        let now = Date()
        switch event {
        case .stageStarted(let stage):
            updatePhaseStart(for: stage, at: now)
            transitionStage(to: stage, restarting: true)
            runActivity = .stage(stage, substep: nil, progress: nil)
            statusDetail = nil
            stageStartedAt = now
            notePipelineEvent(at: now)
            appendLogLine("[\(stage.displayName)] started")
        case .stageProgress(let stage, let fraction, let message):
            let previousStage = self.stage
            updatePhaseStart(for: stage, at: now)
            transitionStage(to: stage)
            if previousStage != stage || stageStartedAt == nil { stageStartedAt = now }
            let next = Self.normalizedProgress(fraction)
            let substep = RunSubstep.parse(stage: stage, message: message)
            let nextState: RunActivityState = .stage(stage, substep: substep, progress: next)
            if runActivity != nextState { runActivity = nextState }
            statusDetail = message
            notePipelineEvent(at: now)
            maybeAppendProgressLog(stage: stage, message: message)
        case .stageLog(let stage, let line, let isError):
            if self.stage != stage || stageStartedAt == nil {
                updatePhaseStart(for: stage, at: now)
                if self.stage != stage {
                    transitionStage(to: stage)
                }
                runActivity = .stage(stage, substep: self.stage == stage ? runSubstep : nil, progress: nil)
                stageStartedAt = now
            }
            let capped = Self.truncateToUTF8Bytes(line, maximumBytes: Self.maximumStageLogLineBytes)
            // throttle on the raw line; only lines that will show pay for sanitizing
            let raw = capped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return }
            if stage == lastStageLogStage {
                if raw == lastStageLogMessage { return }
                if !isError, now.timeIntervalSince(lastStageLogAt) < 0.5,
                   !shouldBypassStageLogThrottle(line: raw, isError: isError) { return }
            }
            let trimmed = Self.sanitizeLogLine(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            lastStageLogStage = stage
            lastStageLogMessage = raw
            lastStageLogAt = now
            notePipelineEvent(at: now)
            let prefix = isError ? "[err] " : ""
            appendLogLine("\(prefix)[\(stage.displayName)] \(trimmed)", isError: isError)
        case .stageFinished(let stage):
            transitionStage(to: stage)
            let nextState: RunActivityState = .stage(stage, substep: runSubstep, progress: 1.0)
            if runActivity != nextState { runActivity = nextState }
            notePipelineEvent(at: now)
            appendLogLine("[\(stage.displayName)] finished")
        case .trainingPreviewPublished(let url, _, let publication, let sceneBounds):
            guard isTrainingStageActive, acceptTrainingPreviewUnderCurrentMemoryPressure() else { return }
            setTrainingPreview(url: url, publication: publication, bounds: sceneBounds)
        case .trainingPreviewDisabled(let reason), .trainingPreviewWithheld(let reason):
            releaseTrainingPreview(reason: reason)
        case .trainingTelemetry(let sample):
            trainingTimeEstimate.record(
                time: now.timeIntervalSinceReferenceDate,
                iteration: sample.iteration,
                iterationLimit: sample.iterationLimit,
                splatCount: sample.gaussianCount
            )
            receiveLiveRunEvent(event)
        case .sfmMappingAttemptStarted, .sfmImageRegistered, .sfmSnapshotPublished, .trainingHoldoutEvaluated:
            receiveLiveRunEvent(event)
        case .pipelineFailed(_, let userMessage, let debugMessage):
            guard stopAction == nil else { return }
            let isTrainerRestart = validationRecovery == .restartIncompatibleTraining
            let message = isTrainerRestart ? Self.trainerRestartFailureMessage : userMessage
            runActivity = .failed(RunFailure(
                message: message,
                details: debugMessage,
                retry: isTrainerRestart ? .recover(.restartIncompatibleTraining) : .resume,
                stage: stage,
                origin: currentRunOrigin
            ))
            statusDetail = nil
            notePipelineEvent(at: now)
            appendLogLine("[err] \(userMessage)", isError: true)
        }
    }

    // the run clocks don't publish; a stalled run coming back republishes once so every
    // place showing "Nothing new for" clears without its own timer
    private func notePipelineEvent(at now: Date) {
        if let last = lastPipelineEventAt, now.timeIntervalSince(last) >= RunStatus.stallAfter {
            objectWillChange.send()
        }
        lastPipelineEventAt = now
    }

    func trainingTimeLeftText(now: Date = Date()) -> String? {
        guard stage == .trainSplat, runSubstep == nil else { return nil }
        return trainingTimeEstimate.text(at: now.timeIntervalSinceReferenceDate, canStopEarly: true)
    }

    private func transitionStage(to stage: PipelineStage, restarting: Bool = false) {
        if restarting || self.stage != stage {
            if stage == .trainSplat {
                startTrainingPreviewMemoryWatch()
                trainingTimeEstimate.reset()
            } else if self.stage == .trainSplat {
                stopTrainingPreviewMemoryWatch()
            }
        }
        setRunnerTrainingActive(stage == .trainSplat)
    }

    private nonisolated static func normalizedProgress(_ fraction: Double) -> Double? {
        guard fraction.isFinite, fraction >= 0 else { return nil }
        return min(fraction, 1.0)
    }

    nonisolated static func truncateToUTF8Bytes(_ line: String, maximumBytes: Int) -> String {
        guard line.utf8.count > maximumBytes else { return line }
        var bytes = 0
        var scalars = String.UnicodeScalarView()
        for scalar in line.unicodeScalars {
            let size = scalar.utf8.count
            if bytes + size > maximumBytes { break }
            bytes += size
            scalars.append(scalar)
        }
        return String(scalars) + "…"
    }

    func handleToolchainProgress(fraction: Double, message: String) {
        if phaseStartedAt == nil { phaseStartedAt = Date() }
        let next = Self.normalizedProgress(fraction)
        let nextState: RunActivityState = .preflight(step: .preparingTools, progress: next)
        if runActivity != nextState { runActivity = nextState }
        statusDetail = message
        maybeAppendToolchainProgressLog(fraction: fraction, message: message)
    }

    private func updatePhaseStart(for newStage: PipelineStage, at date: Date) {
        let previousPhase = stage.map(ProcessingPhase.forStage)
        let nextPhase = ProcessingPhase.forStage(newStage)
        if phaseStartedAt == nil
            || (previousPhase == nil && nextPhase != .prepare)
            || (previousPhase != nil && previousPhase != nextPhase) {
            phaseStartedAt = date
        }
    }

    func maybeAppendProgressLog(stage: PipelineStage, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = Date()

        if stage == .trainSplat {
            if trimmed.hasPrefix("Preparing msplat dataset (images)"), let ratio = parseProgressRatio(trimmed) {
                let bucket = bucketedPercent(current: ratio.current, total: ratio.total)
                guard bucket != lastTrainingImagesBucket else { return }
                lastTrainingImagesBucket = bucket
                appendProgressLogLine(stage: stage, message: trimmed, at: now)
                return
            }
            if trimmed.hasPrefix("Preparing msplat dataset (sparse)"), let ratio = parseProgressRatio(trimmed) {
                let bucket = bucketedPercent(current: ratio.current, total: ratio.total)
                guard bucket != lastTrainingSparseBucket else { return }
                lastTrainingSparseBucket = bucket
                appendProgressLogLine(stage: stage, message: trimmed, at: now)
                return
            }
            if trimmed.hasPrefix("Training splat") {
                guard let ratio = parseProgressRatio(trimmed) else { return }
                let bucket = bucketedSteps(current: ratio.current, bucketSize: trainingStepLogInterval)
                guard bucket != lastTrainingStepsBucket else { return }
                lastTrainingStepsBucket = bucket
                appendProgressLogLine(stage: stage, message: trimmed, at: now)
                return
            }
        }

        if stage == lastProgressLogStage && now.timeIntervalSince(lastProgressLogAt) < 1.5 { return }
        appendProgressLogLine(stage: stage, message: trimmed, at: now)
    }

    private func appendProgressLogLine(stage: PipelineStage, message: String, at now: Date) {
        lastProgressLogStage = stage
        lastProgressLogAt = now
        appendLogLine("[\(stage.displayName)] \(message)")
    }

    func parseProgressRatio(_ message: String) -> (current: Int, total: Int)? {
        let chars = Array(message)
        let separator = Array(" of ")
        var index = 0
        while index < chars.count {
            if chars[index].isNumber {
                let start = index
                var end = index
                while end < chars.count, chars[end].isNumber || chars[end] == "," { end += 1 }
                var secondStart: Int?
                if end < chars.count, chars[end] == "/" {
                    secondStart = end + 1
                } else if end + separator.count <= chars.count, Array(chars[end..<(end + separator.count)]) == separator {
                    secondStart = end + separator.count
                }
                if let secondStart {
                    var secondEnd = secondStart
                    while secondEnd < chars.count, chars[secondEnd].isNumber || chars[secondEnd] == "," { secondEnd += 1 }
                    if secondStart < secondEnd {
                        let left = String(chars[start..<end]).replacingOccurrences(of: ",", with: "")
                        let right = String(chars[secondStart..<secondEnd]).replacingOccurrences(of: ",", with: "")
                        if let current = Int(left), let total = Int(right) { return (current, total) }
                    }
                }
                index = end
            }
            index += 1
        }
        return nil
    }

    func bucketedPercent(current: Int, total: Int, bucketSize: Int = 10) -> Int {
        guard total > 0 else { return 0 }
        let percent = Int((Double(current) / Double(total) * 100.0).rounded(.down))
        return max(0, (percent / bucketSize) * bucketSize)
    }

    func bucketedSteps(current: Int, bucketSize: Int) -> Int {
        guard bucketSize > 0 else { return current }
        return max(0, (current / bucketSize) * bucketSize)
    }

    func appendLogLine(_ line: String, isError: Bool = false) {
        consoleLog.append(line, isError: isError || isTracebackLine(line))
    }

    func maybeAppendToolchainProgressLog(fraction: Double, message: String) {
        let trimmed = Self.sanitizeLogLine(message).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if !fraction.isFinite || fraction < 0 {
            guard trimmed != lastToolchainMilestoneMessage else { return }
            lastToolchainMilestoneMessage = trimmed
            appendLogLine("[Tools] \(trimmed)")
            return
        }

        let bucket = Int((min(max(fraction, 0.0), 1.0) * 100.0).rounded(.down) / 10.0) * 10
        let label = toolchainProgressLabel(from: trimmed)
        guard toolchainDownloadBucketByLabel[label] != bucket else { return }
        toolchainDownloadBucketByLabel[label] = bucket
        appendLogLine("[Tools] \(trimmed)")
    }

    func toolchainProgressLabel(from message: String) -> String {
        guard let open = message.firstIndex(of: "("),
              let close = message[open...].firstIndex(of: ")"),
              open < close else { return "tools" }
        let inner = message[message.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return inner.isEmpty ? "tools" : inner
    }

    nonisolated static func sanitizeLogLine(_ line: String) -> String {
        let scalars = Array(line.unicodeScalars)
        var output: [UnicodeScalar] = []
        output.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == 0x1B {
                if index + 1 < scalars.count, scalars[index + 1].value == 0x5B {
                    index += 2
                    while index < scalars.count {
                        let value = scalars[index].value
                        index += 1
                        if value >= 0x40 && value <= 0x7E { break }
                    }
                    continue
                }
                index += 1
                continue
            }
            if scalar.value < 32 || scalar.value == 127 {
                index += 1
                continue
            }
            output.append(scalar)
            index += 1
        }
        return String(String.UnicodeScalarView(output))
    }

    func shouldBypassStageLogThrottle(line: String, isError: Bool) -> Bool {
        if isError { return true }
        let lower = line.lowercased()
        if lower.hasPrefix("traceback (most recent call last):")
            || lower.hasPrefix("during handling of the above exception") { return true }
        return (line.hasPrefix("File \"") || line.hasPrefix("  File \"")) && line.contains(", line ")
    }

    // TODO: if msplat changes its traceback wording this misses the red highlight
    func isTracebackLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("traceback (most recent call last):")
            || lower.contains("runtimeerror:")
            || lower.contains("typeerror:")
            || lower.contains("valueerror:") { return true }
        return line.hasPrefix("File \"") || line.hasPrefix("  File \"")
    }

    func loadPipelineLogTail(projectURL: URL, maxLines: Int = 200, maxBytes: Int = 64 * 1024) -> [String] {
        Self.loadPipelineLogTail(projectURL: projectURL, maxLines: maxLines, maxBytes: maxBytes)
    }

    nonisolated static func loadPipelineLogTail(projectURL: URL, maxLines: Int = 200, maxBytes: Int = 64 * 1024) -> [String] {
        guard let logURL = try? ProjectPaths(root: projectURL).resolveProjectRelativePath("Logs/pipeline.log") else {
            return []
        }
        do {
            let tail = try BoundedFileReader.readRegularFileTail(at: logURL, maximumBytes: maxBytes)
            guard !tail.data.isEmpty else { return [] }
            var data = tail.data
            if !tail.startsAtFileBeginning, let firstNewline = data.firstIndex(of: 0x0A) {
                data = data.subdata(in: data.index(after: firstNewline)..<data.endIndex)
            }
            let rawLines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var cleaned: [String] = []
            cleaned.reserveCapacity(min(maxLines, rawLines.count))
            var last = ""
            for raw in rawLines {
                let sanitized = sanitizeLogLine(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sanitized.isEmpty, sanitized != last else { continue }
                cleaned.append(sanitized)
                last = sanitized
            }
            return cleaned.count > maxLines ? Array(cleaned.suffix(maxLines)) : cleaned
        } catch {
            return []
        }
    }
}
