import EasySplatCore
import Foundation

enum StageFrameSource: Equatable, Sendable {
    case photo
    case video(timestamp: Double?)

    private struct Entry: Decodable {
        var outputFileName: String?
        var isVideo: Bool?
        var timestampSeconds: Double?
    }

    static let manifestByteLimit = 32 * 1_024 * 1_024

    static func load(paths: ProjectPaths) -> [String: StageFrameSource] {
        guard let data = try? BoundedFileReader.readRegularFile(
            at: paths.framesSelectedManifestURL,
            maximumBytes: manifestByteLimit
        ), let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [:] }
        var sources: [String: StageFrameSource] = [:]
        for entry in entries {
            guard let name = entry.outputFileName, sources[name] == nil else { continue }
            sources[name] = entry.isVideo == true ? .video(timestamp: entry.timestampSeconds) : .photo
        }
        return sources
    }

    static func displayName(of frame: StageFrame, source: StageFrameSource?) -> String {
        let number = frame.index + 1
        switch source {
        case .photo:
            return "Photo \(number)"
        case .video(let timestamp):
            guard let timestamp, timestamp.isFinite, timestamp >= 0 else { return "Frame \(number)" }
            let seconds = Int(timestamp.rounded(.down))
            return "Frame \(number) at \(seconds / 60):" + String(format: "%02d", seconds % 60)
        case nil:
            return frame.name
        }
    }
}
