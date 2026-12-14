import Combine
import EasySplatCore
import Foundation

// manual objectWillChange! @Published on a big array turns every log line into copying
// the whole array
@MainActor
final class ConsoleLogStore: ObservableObject {
    nonisolated static let lineLimit = 20_000
    nonisolated static let errorLineLimit = 20_000

    // trimmed in batches past the limit so a full buffer doesn't memmove 20k strings per line
    nonisolated static let trimBatch = 1_000

    private(set) var lines: [String] = []
    private(set) var errorLines: [String] = []
    // parsed once on arrival, index for index with the raw arrays, so a rebuild never re-parses
    private(set) var parsedLines: [ConsoleLine] = []
    private(set) var parsedErrorLines: [ConsoleLine] = []
    private(set) var droppedLineCount = 0
    private(set) var droppedErrorLineCount = 0
    private(set) var generation = 0
    // bursts of appended lines notify the text view directly so ConsoleView.body only runs on empty/non-empty or generation changes
    let liveLinesDidAppend = PassthroughSubject<Void, Never>()

    func append(_ line: String, isError: Bool) {
        if lines.isEmpty { objectWillChange.send() }
        let parsed = ConsoleLine.parse(line)
        lines.append(line)
        parsedLines.append(parsed)
        if lines.count >= Self.lineLimit + Self.trimBatch {
            let excess = lines.count - Self.lineLimit
            lines.removeFirst(excess)
            parsedLines.removeFirst(excess)
            droppedLineCount += excess
        }
        if isError {
            errorLines.append(line)
            parsedErrorLines.append(parsed)
            if errorLines.count >= Self.errorLineLimit + Self.trimBatch {
                let excess = errorLines.count - Self.errorLineLimit
                errorLines.removeFirst(excess)
                parsedErrorLines.removeFirst(excess)
                droppedErrorLineCount += excess
            }
        }
        liveLinesDidAppend.send()
    }

    func replaceLines(_ newLines: [String]) {
        objectWillChange.send()
        generation += 1
        droppedLineCount = 0
        lines = Array(newLines.suffix(Self.lineLimit))
        parsedLines = lines.map(ConsoleLine.parse)
    }

    func replaceErrorLines(_ newLines: [String]) {
        objectWillChange.send()
        generation += 1
        droppedErrorLineCount = 0
        errorLines = Array(newLines.suffix(Self.errorLineLimit))
        parsedErrorLines = errorLines.map(ConsoleLine.parse)
    }
}

enum ConsoleSource: Equatable {
    case live
    case projectLog(URL)
    case none

    nonisolated static func resolve(
        isRunActive: Bool,
        isRunInBackground: Bool,
        hasLiveLines: Bool,
        viewedProjectURL: URL?
    ) -> ConsoleSource {
        if isRunActive { return .live }
        if hasLiveLines, !isRunInBackground { return .live }
        if let viewedProjectURL { return .projectLog(viewedProjectURL) }
        return .none
    }
}

enum ConsoleFilter: String, CaseIterable, Identifiable {
    case all
    case reconstruction
    case training
    case errors

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All Lines"
        case .reconstruction: "Placing Photos"
        case .training: "Training"
        case .errors: "Errors"
        }
    }

    nonisolated static let savedErrorPrefix = "[err]"

    nonisolated func includes(_ line: ConsoleLine) -> Bool {
        switch self {
        case .all: true
        case .reconstruction: line.stage.map(ProcessingPhase.forStage) == .reconstruct
        case .training: line.stage == .trainSplat
        case .errors: line.severity != .info
        }
    }
}

struct ConsoleLine: Equatable, Sendable {
    enum Severity: Equatable, Sendable {
        case info
        case warning
        case error
    }

    var tag: String
    var message: String
    var stage: PipelineStage?
    var severity: Severity

    nonisolated static let failureDetailPrefix = "Failure detail:"

    // the one search predicate: filter, highlight and copy all agree on what matches
    nonisolated static func matches(_ raw: String, _ query: String) -> Bool {
        raw.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    // severity in words, so colour is never the only mark
    nonisolated static func marker(for severity: Severity) -> String {
        switch severity {
        case .info: ""
        case .warning: "Warning "
        case .error: "Error "
        }
    }

    nonisolated var displayText: String { Self.marker(for: severity) + tag + message }

    // a failure detail right after a stage warning turns that warning into the failure
    nonisolated var upgradesPreviousWarning: Bool {
        severity == .error && message.hasPrefix(Self.failureDetailPrefix)
    }

    nonisolated static func parse(_ raw: String) -> ConsoleLine {
        var rest = Substring(raw)
        let errorPrefix = ConsoleFilter.savedErrorPrefix + " "
        let isFlagged = rest.hasPrefix(errorPrefix)
        if isFlagged { rest = rest.dropFirst(errorPrefix.count) }
        var tag = ""
        var stage: PipelineStage?
        if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            let name = rest[rest.index(after: rest.startIndex)..<close]
            stage = stagesByName[String(name)]
            if stage != nil {
                var end = rest.index(after: close)
                if end < rest.endIndex, rest[end] == " " { end = rest.index(after: end) }
                tag = String(rest[..<end])
                rest = rest[end...]
            }
        }
        let message = String(rest)
        let severity: Severity
        if !isFlagged {
            severity = .info
        } else if stage == nil || message.hasPrefix(failureDetailPrefix) {
            severity = .error
        } else {
            severity = .warning
        }
        return ConsoleLine(tag: tag, message: message, stage: stage, severity: severity)
    }

    private nonisolated static let stagesByName: [String: PipelineStage] = Dictionary(
        PipelineStage.allCases.map { ($0.displayName, $0) },
        uniquingKeysWith: { first, _ in first }
    )
}

enum ConsoleProjectLog {
    nonisolated static let maximumBytes = 512 * 1024
    nonisolated static let maximumLineLength = 4_096

    nonisolated static func readTail(projectURL: URL) async -> (lines: [String], parsed: [ConsoleLine]) {
        await Task.detached(priority: .userInitiated) {
            let lines = tailLines(projectURL: projectURL)
            return (lines, lines.map(ConsoleLine.parse))
        }.value
    }

    nonisolated static func tailLines(projectURL: URL) -> [String] {
        let paths = ProjectPaths(root: projectURL)
        guard let logURL = try? paths.resolveProjectRelativePath("Logs/pipeline.log"),
              let tail = try? BoundedFileReader.readRegularFileTail(
                at: logURL,
                maximumBytes: maximumBytes
              ) else {
            return []
        }
        var data = tail.data
        if !tail.startsAtFileBeginning, let newline = data.firstIndex(of: 0x0A) {
            data = data.subdata(in: data.index(after: newline)..<data.endIndex)
        }
        return normalizeLines(String(decoding: data, as: UTF8.self))
    }

    nonisolated static func normalizeLines(_ raw: String, maxLineLength: Int = maximumLineLength) -> [String] {
        let scalars = Array(raw.unicodeScalars)
        var lines: [String] = []
        var current: [UnicodeScalar] = []
        var truncated = false
        var index = 0

        func flushLine() {
            if !current.isEmpty {
                if truncated { current.append("\u{2026}") }
                lines.append(String(String.UnicodeScalarView(current)))
                current.removeAll(keepingCapacity: true)
            }
            truncated = false
        }

        while index < scalars.count {
            let value = scalars[index].value
            if value == 0x0A {
                flushLine()
                index += 1
                continue
            }
            if value == 0x0D {
                flushLine()
                index += (index + 1 < scalars.count && scalars[index + 1].value == 0x0A) ? 2 : 1
                continue
            }
            if value == 0x1B {
                if index + 1 < scalars.count, scalars[index + 1].value == 0x5B {
                    index += 2
                    while index < scalars.count {
                        let code = scalars[index].value
                        if code == 0x0A || code == 0x0D { break }
                        index += 1
                        if code >= 0x40 && code <= 0x7E { break }
                    }
                    continue
                }
                if index + 1 < scalars.count, scalars[index + 1].value == 0x5D {
                    index += 2
                    while index < scalars.count {
                        let code = scalars[index].value
                        if code == 0x0A || code == 0x0D { break }
                        if code == 0x07 {
                            index += 1
                            break
                        }
                        if code == 0x1B, index + 1 < scalars.count, scalars[index + 1].value == 0x5C {
                            index += 2
                            break
                        }
                        index += 1
                    }
                    continue
                }
                index += 1
                continue
            }
            if value < 32 || value == 127 {
                index += 1
                continue
            }
            if current.count < maxLineLength {
                current.append(scalars[index])
            } else {
                truncated = true
            }
            index += 1
        }
        flushLine()
        return lines.count > ConsoleLogStore.lineLimit ? Array(lines.suffix(ConsoleLogStore.lineLimit)) : lines
    }
}
