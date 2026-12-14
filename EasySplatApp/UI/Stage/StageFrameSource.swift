import EasySplatCore
import Foundation

enum StageFrameSource: Equatable, Sendable {
    case photo(name: String?)
    case video(timestamp: Double?)

    private struct Entry: Decodable {
        var outputFileName: String?
        var sourceProjectRelativePath: String?
        var isVideo: Bool?
        var timestampSeconds: Double?
        var videoSource: VideoSource?
    }

    private struct VideoSource: Decodable {
        let trackStartSeconds: Double?
    }

    static let manifestByteLimit = 32 * 1_024 * 1_024

    static func load(paths: ProjectPaths) -> [String: StageFrameSource] {
        guard let data = try? BoundedFileReader.readRegularFile(
            at: paths.framesSelectedManifestURL,
            maximumBytes: manifestByteLimit
        ), let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [:] }
        var photos: [String: String] = [:]
        if entries.contains(where: { $0.isVideo != true }),
           let project = try? ProjectMetadataStore.load(from: paths.metadataURL) {
            for photo in project.photoInputReceipts ?? [] { photos[photo.projectRelativePath] = photo.safeDisplayName }
        }
        var sources: [String: StageFrameSource] = [:]
        for entry in entries {
            guard let name = entry.outputFileName, sources[name] == nil else { continue }
            if entry.isVideo == true {
                // Sample timestamps use the asset timeline. The displayed clip starts at zero.
                let start = entry.videoSource?.trackStartSeconds ?? 0
                sources[name] = .video(timestamp: entry.timestampSeconds.map { $0 - start })
            } else {
                sources[name] = .photo(name: entry.sourceProjectRelativePath.flatMap { photos[$0] })
            }
        }
        return sources
    }

    static func displayName(of frame: StageFrame, source: StageFrameSource?) -> String {
        let number = (frame.index + 1).formatted()
        switch source {
        case .photo(let name):
            return name ?? "Photo \(number)"
        case .video(let timestamp):
            guard let timestamp, timestamp >= 0,
                  let seconds = Int(exactly: timestamp.rounded(.down)) else { return "Frame \(number)" }
            return "Frame \(number) at \(CaptureThumbnailLoader.durationText(seconds: TimeInterval(seconds)))"
        case nil:
            return frame.name
        }
    }
}
