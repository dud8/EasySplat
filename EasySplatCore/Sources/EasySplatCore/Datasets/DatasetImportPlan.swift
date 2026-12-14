import Foundation

package enum DatasetContract {
    package static let nerfstudioManifestName = "transforms.json"
    package static let maximumEntryCount = 50_000
    package static let maximumRelativePathComponents = 64
    package static let maximumArchiveListingBytes = 128 * 1024 * 1024

    package static func archiveEntryNames(at url: URL) throws -> [String] {
        try ZipArchiveReader.boundedEntryNames(
            inArchiveAt: url,
            maximumEntryCount: maximumEntryCount,
            maximumListingBytes: maximumArchiveListingBytes,
            maximumPathComponents: maximumRelativePathComponents
        )
    }

    package static func archivePathIsWithinDepthLimit(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        var completedComponents = 0
        var currentComponentBytes = 0

        for byte in path.utf8 {
            if byte == UInt8(ascii: "/") {
                guard currentComponentBytes > 0 else { return false }
                completedComponents += 1
                guard completedComponents <= maximumRelativePathComponents else {
                    return false
                }
                currentComponentBytes = 0
            } else {
                currentComponentBytes += 1
            }
        }

        if currentComponentBytes > 0 {
            completedComponents += 1
        }
        return completedComponents > 0
            && completedComponents <= maximumRelativePathComponents
    }
}

package enum DatasetInputSource: Sendable, Equatable {
    case directory(selectedURL: URL, resolvedRoot: URL)
    case zip(URL)
}

public enum DatasetKind: String, Codable, Sendable, Equatable, CaseIterable {
    case colmap
    case nerfstudio
    case polycam
}

public enum DatasetGeometryRoute: String, Codable, Sendable, Equatable {
    case adoptDirect
    case seedTriangulate
}

public struct DatasetImageRef: Sendable, Equatable {
    public var entryID: String
    public var declaredPath: String

    public init(entryID: String, declaredPath: String) {
        self.entryID = entryID
        self.declaredPath = declaredPath
    }
}

public struct DatasetImportPlan: Sendable, Equatable {
    public struct PosedImage: Sendable, Equatable {
        public var id: Int
        public var pose: DatasetPoseConvention.ColmapPose
        public var cameraID: Int
        public var name: String

        public init(id: Int, pose: DatasetPoseConvention.ColmapPose, cameraID: Int, name: String) {
            self.id = id
            self.pose = pose
            self.cameraID = cameraID
            self.name = name
        }

        public init(_ image: ColmapTextImage) {
            self.init(id: image.id, pose: image.pose, cameraID: image.cameraID, name: image.name)
        }

        var colmapImage: ColmapTextImage {
            ColmapTextImage(id: id, pose: pose, cameraID: cameraID, name: name)
        }
    }

    public enum Geometry: Sendable, Equatable {
        case adoptDirect(ColmapTextModel)
        case seedTriangulate(cameras: [ColmapTextCamera], images: [PosedImage])

        public var route: DatasetGeometryRoute {
            switch self {
            case .adoptDirect: .adoptDirect
            case .seedTriangulate: .seedTriangulate
            }
        }

        public var model: ColmapTextModel {
            switch self {
            case .adoptDirect(let model):
                model
            case .seedTriangulate(let cameras, let images):
                ColmapTextModel(cameras: cameras, images: images.map(\.colmapImage))
            }
        }
    }

    public var kind: DatasetKind
    public var geometry: Geometry
    public var images: [DatasetImageRef]
    public var notes: [String]

    public var route: DatasetGeometryRoute { geometry.route }
    public var model: ColmapTextModel { geometry.model }

    public init(
        kind: DatasetKind,
        geometry: Geometry,
        images: [DatasetImageRef],
        notes: [String] = []
    ) {
        self.kind = kind
        self.geometry = geometry
        self.images = images
        self.notes = notes
    }
}

enum DatasetDeclaredPath {
    static func normalized(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }

        let candidateStart: String.Index
        if path.hasPrefix("./") {
            candidateStart = path.index(path.startIndex, offsetBy: 2)
        } else {
            candidateStart = path.startIndex
        }
        let rawCandidate = path[candidateStart...]
        guard rawPathIsStructurallySafe(rawCandidate.utf8) else { return nil }

        let candidate = String(rawCandidate).precomposedStringWithCanonicalMapping
        guard !candidate.isEmpty,
              !candidate.hasPrefix("/"),
              !candidate.contains("\\"),
              !candidate.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        return candidate
    }

    private static func rawPathIsStructurallySafe<Bytes: Collection>(
        _ bytes: Bytes
    ) -> Bool where Bytes.Element == UInt8 {
        guard !bytes.isEmpty else { return false }

        var completedComponents = 0
        var currentComponentBytes = 0
        var currentComponentContainsOnlyDots = true

        func componentIsUnsafe() -> Bool {
            currentComponentBytes == 0
                || (currentComponentContainsOnlyDots && currentComponentBytes <= 2)
        }

        for byte in bytes {
            guard byte != UInt8(ascii: "\\"),
                  byte >= 0x20,
                  byte != 0x7F else {
                return false
            }
            if byte == UInt8(ascii: "/") {
                guard !componentIsUnsafe() else { return false }
                completedComponents += 1
                guard completedComponents < DatasetContract.maximumRelativePathComponents else {
                    return false
                }
                currentComponentBytes = 0
                currentComponentContainsOnlyDots = true
            } else {
                currentComponentBytes += 1
                if byte != UInt8(ascii: ".") {
                    currentComponentContainsOnlyDots = false
                }
            }
        }

        guard !componentIsUnsafe() else { return false }
        return completedComponents + 1 <= DatasetContract.maximumRelativePathComponents
    }

    static func collisionKey(_ normalizedPath: String) -> String {
        normalizedPath.folding(
            options: [.caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }
}
