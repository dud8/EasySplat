import EasySplatCore
import Foundation

struct OutputPlyInfo: Equatable {
    var vertexCount: Int
    var sizeBytes: Int64

    static func load(from url: URL) -> OutputPlyInfo? {
        guard let header = ProjectArtifactValidator.readPlyHeader(at: url) else { return nil }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return OutputPlyInfo(vertexCount: header.vertexCount, sizeBytes: size)
    }
}
