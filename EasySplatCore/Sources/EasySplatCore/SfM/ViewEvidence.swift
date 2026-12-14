import Foundation

public struct ViewEvidence: Sendable, Equatable, Codable {
    public static let currentSchemaVersion = 1
    static let maximumBytes = 16 << 20

    public enum UnregisteredReason: String, Sendable, Equatable, Codable {
        case tooFewKeypoints
        case noVerifiedMatches
        case disconnectedComponent
        case rejectedByMapper
        case notAttempted
        case unknown
    }

    public struct View: Sendable, Equatable, Codable {
        public let imageName: String
        public let isRegistered: Bool
        public let keypointCount: Int?
        public let verifiedPairCount: Int?
        public let observationCount: Int?
        public let meanReprojectionError: Double?
        public let medianReprojectionError: Double?
        public let unregisteredReason: UnregisteredReason?
    }

    public struct ResidualHistogram: Sendable, Equatable, Codable {
        public static let binWidthPixels = 0.1
        public static let upperBoundPixels = 4.0

        public let binWidthPixels: Double
        public let upperBoundPixels: Double
        public let counts: [Int]
        public let overflowCount: Int

        fileprivate var isValid: Bool {
            guard binWidthPixels == Self.binWidthPixels, upperBoundPixels == Self.upperBoundPixels,
                  counts.count == Int((Self.upperBoundPixels / Self.binWidthPixels).rounded()) else { return false }
            let limit = Int.max / (counts.count + 1)
            return (0...limit).contains(overflowCount) && counts.allSatisfy { (0...limit).contains($0) }
        }

        struct Accumulator {
            private static let binCount = Int((upperBoundPixels / binWidthPixels).rounded())
            private var counts = [Int](repeating: 0, count: binCount)
            private var overflow = 0

            mutating func add(_ residual: Double) {
                guard residual < upperBoundPixels else {
                    overflow += 1
                    return
                }
                let bin = Int((residual * Double(Self.binCount) / upperBoundPixels).rounded(.down))
                if bin >= Self.binCount {
                    overflow += 1
                } else {
                    counts[max(0, bin)] += 1
                }
            }

            func finish() -> ResidualHistogram {
                ResidualHistogram(counts: counts, overflow: overflow)
            }
        }

        private init(counts: [Int], overflow: Int) {
            binWidthPixels = Self.binWidthPixels
            upperBoundPixels = Self.upperBoundPixels
            self.counts = counts
            overflowCount = overflow
        }

        init(residuals: some Sequence<Double>) {
            var accumulator = Accumulator()
            for residual in residuals { accumulator.add(residual) }
            self = accumulator.finish()
        }
    }

    struct ViewResidualStatistics: Sendable, Codable {
        let count: Int
        let mean: Double?
        let median: Double?

        init(_ values: [Double]) {
            count = values.count
            let sorted = values.sorted()
            mean = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
            median = sorted.isEmpty ? nil : (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        }
    }

    struct ResidualSummary: Sendable, Codable {
        let registeredImageNames: [String]
        let statisticsByImageName: [String: ViewResidualStatistics]
        let histogram: ResidualHistogram

        init(
            registeredImageNames: [String],
            statisticsByImageName: [String: ViewResidualStatistics],
            histogram: ResidualHistogram
        ) {
            self.registeredImageNames = registeredImageNames
            self.statisticsByImageName = statisticsByImageName
            self.histogram = histogram
        }

        init(_ residuals: ColmapResidualAnalyzer.ViewResiduals) {
            self.init(
                registeredImageNames: residuals.registeredImageNames,
                statisticsByImageName: residuals.residualsByImageName.mapValues(ViewResidualStatistics.init),
                histogram: ResidualHistogram(residuals: residuals.residualsByImageName.values.joined())
            )
        }
    }

    public let schemaVersion: Int
    public let modelImagesSHA256: String
    public let views: [View]
    public let residualHistogram: ResidualHistogram

    public var registeredCount: Int { views.filter(\.isRegistered).count }

    public static func load(projectURL: URL) -> ViewEvidence? {
        let paths = ProjectPaths(root: projectURL)
        guard let data = try? BoundedFileReader.readRegularFile(
                  at: paths.viewEvidenceURL,
                  maximumBytes: maximumBytes
              ),
              let evidence = try? JSONDecoder().decode(ViewEvidence.self, from: data),
              evidence.schemaVersion == currentSchemaVersion,
              evidence.residualHistogram.isValid,
              let geometry = try? SparseSceneSnapshot.loadGeometryManifest(paths: paths),
              geometry.modelHashes["images.txt"] == evidence.modelImagesSHA256 else {
            return nil
        }
        return evidence
    }

    static func build(
        selectedImageNames: [String],
        residuals: ColmapResidualAnalyzer.ViewResiduals,
        imageRecords: [Int: ColmapDatabaseProgressPoller.ImageRecord]?,
        pairGraph: VerifiedPairGraph?,
        modelImagesSHA256: String,
        lowKeypointThreshold: Int
    ) -> ViewEvidence {
        build(
            selectedImageNames: selectedImageNames,
            residualSummary: ResidualSummary(residuals),
            imageRecords: imageRecords,
            pairGraph: pairGraph,
            modelImagesSHA256: modelImagesSHA256,
            lowKeypointThreshold: lowKeypointThreshold
        )
    }

    static func build(
        selectedImageNames: [String],
        residualSummary: ResidualSummary,
        imageRecords: [Int: ColmapDatabaseProgressPoller.ImageRecord]?,
        pairGraph: VerifiedPairGraph?,
        modelImagesSHA256: String,
        lowKeypointThreshold: Int
    ) -> ViewEvidence {
        let registered = Set(residualSummary.registeredImageNames)
        let keypointsByName: [String: Int]? = imageRecords.map { records in
            Dictionary(
                records.values.map { ($0.name, $0.keypointCount) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        let graph = pairGraph

        var views: [View] = []
        views.reserveCapacity(selectedImageNames.count)
        for name in selectedImageNames {
            let keypoints = keypointsByName?[name]
            let degree = graph?.degree(of: name)
            if registered.contains(name) {
                let statistics = residualSummary.statisticsByImageName[name]
                views.append(View(
                    imageName: name,
                    isRegistered: true,
                    keypointCount: keypoints,
                    verifiedPairCount: degree,
                    observationCount: statistics?.count ?? 0,
                    meanReprojectionError: statistics?.mean,
                    medianReprojectionError: statistics?.median,
                    unregisteredReason: nil
                ))
                continue
            }
            let reason: UnregisteredReason
            if let keypoints, keypoints < lowKeypointThreshold {
                reason = .tooFewKeypoints
            } else if let graph {
                if !graph.imageNames.contains(name) {
                    reason = .notAttempted
                } else if degree == 0 {
                    reason = .noVerifiedMatches
                } else if !graph.componentContainsAny(of: name, registered) {
                    reason = .disconnectedComponent
                } else {
                    reason = .rejectedByMapper
                }
            } else {
                reason = .unknown
            }
            views.append(View(
                imageName: name,
                isRegistered: false,
                keypointCount: keypoints,
                verifiedPairCount: degree,
                observationCount: nil,
                meanReprojectionError: nil,
                medianReprojectionError: nil,
                unregisteredReason: reason
            ))
        }
        return ViewEvidence(
            schemaVersion: currentSchemaVersion,
            modelImagesSHA256: modelImagesSHA256,
            views: views,
            residualHistogram: residualSummary.histogram
        )
    }

    static func save(_ evidence: ViewEvidence, paths: ProjectPaths) throws {
        let url = try paths.validateReservedProjectPath(
            paths.viewEvidenceURL,
            relativePath: ProjectPaths.viewEvidenceRelativePath
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(evidence)
        guard data.count <= maximumBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try data.write(to: url, options: [.atomic])
    }

    struct VerifiedPairGraph {
        let imageNames: Set<String>
        private let neighbors: [String: Set<String>]

        init(imageNames: [String], verifiedPairs: [(String, String)]) {
            self.imageNames = Set(imageNames)
            var neighbors: [String: Set<String>] = [:]
            for (first, second) in verifiedPairs where first != second {
                neighbors[first, default: []].insert(second)
                neighbors[second, default: []].insert(first)
            }
            self.neighbors = neighbors
        }

        init(_ evidence: PairGraphEvidence) {
            self.init(
                imageNames: evidence.imageNames,
                verifiedPairs: evidence.acceptedInspection.spatiallyVerifiedPairs.map {
                    ($0.firstImageName, $0.secondImageName)
                }
            )
        }

        func degree(of name: String) -> Int? {
            imageNames.contains(name) ? neighbors[name]?.count ?? 0 : nil
        }

        func componentContainsAny(of name: String, _ targets: Set<String>) -> Bool {
            var visited: Set<String> = [name]
            var frontier = [name]
            while let next = frontier.popLast() {
                if targets.contains(next) { return true }
                for neighbor in neighbors[next] ?? [] where visited.insert(neighbor).inserted {
                    frontier.append(neighbor)
                }
            }
            return false
        }
    }
}
