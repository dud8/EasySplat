import EasySplatCore
import Foundation

struct ProjectReport: Sendable, Codable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = Self.currentSchemaVersion
    var identity: Identity
    var capture: Capture?
    var registration: Registration?
    var geometry: Geometry?
    var training: Training?
    var timing: Timing?
    var settings: Settings?
    var provenance: Provenance?

    struct Identity: Sendable, Codable, Equatable {
        var title: String
        var projectID: String?
        var createdAt: Date?
        var appVersion: String
    }

    struct PixelSize: Sendable, Codable, Equatable {
        var width: Int
        var height: Int
    }

    struct Capture: Sendable, Codable, Equatable {
        var inputKind: String
        var datasetFormat: String?
        var photoCount: Int?
        var videoCount: Int?
        var videoDurationSeconds: Double?
        var videoUsedSeconds: Double?
        var selectedFrameCount: Int?
        var inputResolution: PixelSize?
        var frameResolution: PixelSize?
        var selectedVideoFrameCount: Int?
        var videoResolution: PixelSize?
    }

    struct Registration: Sendable, Codable, Equatable {
        var registeredCount: Int
        var totalCount: Int
        var source: String
        var frames: [Frame]
    }

    struct Frame: Sendable, Codable, Equatable {
        var name: String
        var sourceName: String?
        var isRegistered: Bool
        var meanResidualPixels: Double?
        var medianResidualPixels: Double?
        var unregisteredReason: String?
    }

    struct Geometry: Sendable, Codable, Equatable {
        var pointCount: Int?
        var observationCount: Int?
        var medianResidualPixels: Double?
        var p90ResidualPixels: Double?
        var cameraModel: String?
        var histogram: Histogram?
        var pairGraph: PairGraph?
    }

    struct Histogram: Sendable, Codable, Equatable {
        var binWidthPixels: Double
        var upperBoundPixels: Double
        var counts: [Int]
        var overflowCount: Int
    }

    struct PairGraph: Sendable, Codable, Equatable {
        var attemptedPairCount: Int?
        var connectedComponentCount: Int?
        var componentViewCounts: [Int]?
        var isolatedViewCount: Int?
        var degreeMedian: Int?
    }

    struct Training: Sendable, Codable, Equatable {
        var iterationLimit: Int?
        var completedIteration: Int?
        var finalLoss: Double?
        var finalSplatCount: Int?
        var shDegree: Int?
        var outputByteCount: Int64?
        var seriesSource: String?
        var series: [Sample]?
        var opacityResets: [Int]?
        var heldOut: HeldOut?
    }

    struct Sample: Sendable, Codable, Equatable {
        var iteration: Int
        var loss: Double?
        var splatCount: Int
        var elapsedSeconds: Double?
    }

    struct HeldOut: Sendable, Codable, Equatable {
        var meanPSNR: Double?
        var evaluatedCount: Int
        var cameraCount: Int
        var iteration: Int
        var views: [HeldOutView]
    }

    struct HeldOutView: Sendable, Codable, Equatable {
        var name: String
        var psnr: Double
    }

    struct Timing: Sendable, Codable, Equatable {
        var phases: [Phase]
        var stages: [Stage]
        var totalSeconds: Double
        var wallClockSeconds: Double?
        var geometryPeakMemoryBytes: Int64?
        var trainingPeakMemoryBytes: Int64?

        var elapsedSeconds: Double {
            max(wallClockSeconds ?? 0, totalSeconds)
        }

        var peakMemoryBytes: Int64? {
            [geometryPeakMemoryBytes, trainingPeakMemoryBytes].compactMap { $0 }.max()
        }
    }

    struct Phase: Sendable, Codable, Equatable {
        var name: String
        var seconds: Double
    }

    struct Stage: Sendable, Codable, Equatable {
        var name: String
        var seconds: Double
    }

    struct Settings: Sendable, Codable, Equatable {
        var requested: Requested?
        var plan: Plan?
    }

    struct Requested: Sendable, Codable, Equatable {
        var detailProfile: String?
        var capturePath: String?
        var cameraGrouping: String?
        var lensProjection: String?
        var inputOrdering: String?
        var resourcePolicy: String?
        var photoSelection: String?
    }

    struct Plan: Sendable, Codable, Equatable {
        var geometryBackend: String?
        var keyframeBudget: Int?
        var maximumImageDimension: Int?
        var trainerIterationLimit: Int?
        var plateauWindow: Int?
        var runSeed: UInt64?
        var memoryTier: String?
        var cameraGrouping: String?
        var inputOrdering: String?
    }

    struct Provenance: Sendable, Codable, Equatable {
        var solver: String?
        var solverRevision: String?
        var trainer: String?
        var trainerRuntime: String?
        var toolchainVersion: String?
        var hardware: String?
        var outputSHA256: String?
        var receiptSHA256: String?
        var publicationID: String?
    }
}

extension ProjectReport {
    static func loadWithNotes(projectURL: URL) async -> (report: ProjectReport, notes: String)? {
        let appVersion = EasySplatReleaseIdentity.version()
        return await Task.detached(priority: .userInitiated) {
            ReportAssembler.assembleWithNotes(
                projectURL: projectURL,
                appVersion: appVersion,
                hardware: ReportHardware.summaryLine()
            )
        }.value
    }

    var title: String { identity.title }
}
