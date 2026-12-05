import Foundation

public enum SfmBackend: String, Codable, Sendable, Equatable {
    case da3
    case colmap
    case importedPoses
}
