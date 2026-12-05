import EasySplatCore
import Foundation

// manual objectWillChange! @Published on a big array turns every log line into copying
// the whole array
@MainActor
final class ConsoleLogStore: ObservableObject {
    nonisolated static let lineLimit = 20_000
    nonisolated static let errorLineLimit = 20_000

    private(set) var lines: [String] = []
    private(set) var errorLines: [String] = []
    private(set) var droppedLineCount = 0
    private(set) var droppedErrorLineCount = 0
    private(set) var generation = 0

    func append(_ line: String, isError: Bool) {
        objectWillChange.send()
        lines.append(line)
        if lines.count > Self.lineLimit {
            let excess = lines.count - Self.lineLimit
            lines.removeFirst(excess)
            droppedLineCount += excess
        }
        guard isError else { return }
        errorLines.append(line)
        if errorLines.count > Self.errorLineLimit {
            let excess = errorLines.count - Self.errorLineLimit
            errorLines.removeFirst(excess)
            droppedErrorLineCount += excess
        }
    }

    func replaceLines(_ newLines: [String]) {
        objectWillChange.send()
        generation += 1
        droppedLineCount = 0
        lines = Array(newLines.suffix(Self.lineLimit))
    }

    func replaceErrorLines(_ newLines: [String]) {
        objectWillChange.send()
        generation += 1
        droppedErrorLineCount = 0
        errorLines = Array(newLines.suffix(Self.errorLineLimit))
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

    nonisolated static func readTail(projectURL: URL) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            tailLines(projectURL: projectURL)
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
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }
}
