import Foundation

public struct DevelopmentOverrides: Sendable, Equatable {
    public var localToolchainRoot: URL?
    public var candidateRoute: SfmBackend?
    public var stopAfterStage: PipelineStage?
    public var skipTraining: Bool
    public var benchmarkSeed: Int?
    public var keepSfmSnapshots: Bool
    public var reuseExpandedColmapMatches: Bool

    public init(
        localToolchainRoot: URL? = nil,
        candidateRoute: SfmBackend? = nil,
        stopAfterStage: PipelineStage? = nil,
        skipTraining: Bool = false,
        benchmarkSeed: Int? = nil,
        keepSfmSnapshots: Bool = false,
        reuseExpandedColmapMatches: Bool = true
    ) {
        self.localToolchainRoot = localToolchainRoot
        self.candidateRoute = candidateRoute
        self.stopAfterStage = stopAfterStage
        self.skipTraining = skipTraining
        self.benchmarkSeed = benchmarkSeed
        self.keepSfmSnapshots = keepSfmSnapshots
        self.reuseExpandedColmapMatches = reuseExpandedColmapMatches
    }

    public static let none = DevelopmentOverrides()

    public static func fromEnvironment(_ environment: [String: String]) -> DevelopmentOverrides {
        func value(_ key: String) -> String? {
            guard let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }

        let route = value("EASYSPLAT_CANDIDATE_ROUTE")
            .flatMap { SfmBackend(rawValue: $0.lowercased()) }
        let stopAfterStage = value("EASYSPLAT_STOP_AFTER_STAGE")
            .flatMap(PipelineStage.init(rawValue:))
        func flag(_ key: String) -> Bool {
            value(key).map { ["1", "true", "yes"].contains($0.lowercased()) } ?? false
        }
        let skipTraining = flag("EASYSPLAT_SKIP_TRAINING")
        let benchmarkSeed = value("EASYSPLAT_BENCHMARK_SEED").flatMap(Int.init)
        let localRoot = value("EASYSPLAT_LOCAL_TOOLCHAIN_ROOT")
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        #if DEBUG
        let reuseExpandedColmapMatches = value("EASYSPLAT_REUSE_EXPANDED_COLMAP_MATCHES") != "0"
        #else
        let reuseExpandedColmapMatches = true
        #endif

        return DevelopmentOverrides(
            localToolchainRoot: localRoot,
            candidateRoute: route,
            stopAfterStage: stopAfterStage,
            skipTraining: skipTraining,
            benchmarkSeed: benchmarkSeed,
            keepSfmSnapshots: flag("EASYSPLAT_KEEP_SFM_SNAPSHOTS"),
            reuseExpandedColmapMatches: reuseExpandedColmapMatches
        )
    }
}
