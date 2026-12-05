import EasySplatCore
import Foundation
import simd

struct StageProjectData: Sendable {
    var orderedNames: [String]
    var imageURLs: [String: URL]
    var exactComparisonURLs: [String: URL]
    var scene: SparseSceneSnapshot?
    var sourceToCanonical: simd_quatf
    var usesTrainingIntrinsics: Bool
    var canonicalUp: SIMD3<Float>? = ViewerSceneLevel.canonicalUp
    var evidence: ViewEvidence?
    var telemetry: TrainingTelemetry?
    var frameSources: [String: StageFrameSource] = [:]

    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    static func load(
        projectURL: URL,
        pointLimit: Int = LiveRunTuning.canonicalPointLimit,
        isCancelled: () -> Bool = { false }
    ) -> StageProjectData? {
        let paths = ProjectPaths(root: projectURL)
        let geometry = geometryManifest(paths: paths)
        let evidence = ViewEvidence.load(projectURL: projectURL)
        if isCancelled() { return nil }
        let canonical = SparseSceneSnapshot.load(projectURL: projectURL, maxPointCount: pointLimit)
        if isCancelled() { return nil }
        let training = trainingIntrinsics(paths: paths)
        let scene = canonical.map { scene in
            training.isEmpty ? scene : replacingIntrinsics(of: scene, with: training)
        }
        let names = orderedNames(
            evidence: evidence,
            geometry: geometry,
            scene: scene,
            paths: paths
        )
        let datasetImages = paths.trainingURL.appendingPathComponent("msplat_dataset/images", isDirectory: true)
        var exact: [String: URL] = [:]
        if scene != nil {
            for name in names where training[name] != nil {
                let url = datasetImages.appendingPathComponent(name)
                if isRegularFile(url) { exact[name] = url }
            }
        }
        if isCancelled() { return nil }
        return StageProjectData(
            orderedNames: names,
            imageURLs: imageURLs(for: names, paths: paths),
            exactComparisonURLs: exact,
            scene: scene,
            sourceToCanonical: geometry.flatMap { sourceToCanonical($0.canonicalOrientation) } ?? identity,
            usesTrainingIntrinsics: scene != nil && !training.isEmpty,
            canonicalUp: canonicalUp(geometry),
            evidence: evidence,
            telemetry: TrainingTelemetry.load(projectURL: projectURL),
            frameSources: StageFrameSource.load(paths: paths)
        )
    }

    static func loadCameras(projectURL: URL) -> (cameras: [ViewerOverlayCamera], canonicalUp: SIMD3<Float>?)? {
        guard let snapshot = SparseSceneSnapshot.load(projectURL: projectURL, maxPointCount: 0) else {
            return nil
        }
        let paths = ProjectPaths(root: projectURL)
        let training = trainingIntrinsics(paths: paths)
        let scene = training.isEmpty ? snapshot : replacingIntrinsics(of: snapshot, with: training)
        let overlay = StageOverlayBuilder.overlay(from: scene, tintMode: .reprojectionError, includesPoints: false)
        return (overlay.cameras, canonicalUp(geometryManifest(paths: paths)))
    }

    static func loadOpening(
        projectURL: URL
    ) -> (cameras: [ViewerOverlayCamera], canonicalUp: SIMD3<Float>?, focus: SplatFocusSource?)? {
        guard let snapshot = SparseSceneSnapshot.load(projectURL: projectURL, maxPointCount: SplatFocusSource.pointLimit) else {
            return nil
        }
        let paths = ProjectPaths(root: projectURL)
        let geometry = geometryManifest(paths: paths)
        let up = canonicalUp(geometry)
        let training = trainingIntrinsics(paths: paths)
        let scene = training.isEmpty ? snapshot : replacingIntrinsics(of: snapshot, with: training)
        let cameras = StageOverlayBuilder.overlay(from: scene, tintMode: .reprojectionError, includesPoints: false).cameras
        let requestedPath = (try? ProjectMetadataStore.load(from: paths.metadataURL))?
            .requestedRunOptions.capturePath ?? .automatic
        let solverCameras = training.isEmpty
            ? cameras
            : StageOverlayBuilder.overlay(from: snapshot, tintMode: .uniform, includesPoints: false).cameras
        let focus = SplatFocusSource.resolve(
            snapshot: snapshot,
            up: ViewerSceneLevel.up(cameras: solverCameras, canonicalUp: up),
            requestedPath: requestedPath,
            photoCount: SplatFocusSource.photoCount(projectURL: projectURL)
        )
        return (cameras, up, focus)
    }

    static func canonicalUp(_ geometry: GeometryArtifact?) -> SIMD3<Float>? {
        guard let orientation = geometry?.canonicalOrientation,
              orientation.status != .unresolved,
              orientation.sourceToCanonicalQuaternionWXYZ != nil else { return nil }
        return ViewerSceneLevel.canonicalUp
    }

    static func loadFrameList(
        projectURL: URL
    ) -> (names: [String], imageURLs: [String: URL], sources: [String: StageFrameSource]) {
        let paths = ProjectPaths(root: projectURL)
        let names = CaptureThumbnailLoader.stillImages(in: paths.framesSelectedURL).map(\.lastPathComponent)
        return (names, imageURLs(for: names, paths: paths), StageFrameSource.load(paths: paths))
    }

    static func sourceToCanonical(projectURL: URL) -> simd_quatf? {
        geometryManifest(paths: ProjectPaths(root: projectURL))
            .flatMap { sourceToCanonical($0.canonicalOrientation) }
    }

    static func sourceToCanonical(_ orientation: CanonicalOrientationArtifact) -> simd_quatf? {
        guard let q = orientation.sourceToCanonicalQuaternionWXYZ else {
            return orientation.status == .unresolved ? identity : nil
        }
        let rotation = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
        let length = simd_length(rotation.vector)
        guard length.isFinite, length > 0 else { return nil }
        return simd_normalize(rotation)
    }

    static func orderedNames(
        evidence: ViewEvidence?,
        geometry: GeometryArtifact?,
        scene: SparseSceneSnapshot?,
        paths: ProjectPaths
    ) -> [String] {
        var names = evidence?.views.map(\.imageName) ?? []
        if names.isEmpty, let geometry { names = geometry.orderedImageNames }
        if names.isEmpty {
            names = CaptureThumbnailLoader.stillImages(in: paths.framesSelectedURL).map(\.lastPathComponent)
        }
        var seen = Set(names)
        for name in (scene?.cameras.map(\.imageName) ?? []).sorted() where seen.insert(name).inserted {
            names.append(name)
        }
        return names.filter(isPlainName)
    }

    static func imageURLs(for names: [String], paths: ProjectPaths) -> [String: URL] {
        let directories = [paths.framesSelectedURL, paths.importedPhotosURL, paths.framesRawURL]
        var urls: [String: URL] = [:]
        for name in names where isPlainName(name) {
            for directory in directories {
                let url = directory.appendingPathComponent(name)
                if isRegularFile(url) {
                    urls[name] = url
                    break
                }
            }
        }
        return urls
    }

    static func trainingIntrinsics(paths: ProjectPaths) -> [String: SparseSceneSnapshot.Intrinsics] {
        let sparse = paths.trainingURL.appendingPathComponent("msplat_dataset/sparse/0", isDirectory: true)
        guard let model = try? SparseSceneSnapshot.load(modelDirectory: sparse, maxPointCount: 0) else {
            return [:]
        }
        var intrinsics: [String: SparseSceneSnapshot.Intrinsics] = [:]
        for view in model.cameras where isPinhole(view.intrinsics) {
            intrinsics[view.imageName] = view.intrinsics
        }
        return intrinsics
    }

    static func isPinhole(_ intrinsics: SparseSceneSnapshot.Intrinsics) -> Bool {
        ["PINHOLE", "SIMPLE_PINHOLE"].contains(intrinsics.model)
            || intrinsics.distortion.allSatisfy { $0 == 0 }
    }

    static func replacingIntrinsics(
        of scene: SparseSceneSnapshot,
        with intrinsics: [String: SparseSceneSnapshot.Intrinsics]
    ) -> SparseSceneSnapshot {
        let cameras = scene.cameras.map { view in
            guard let pinhole = intrinsics[view.imageName] else { return view }
            return SparseSceneSnapshot.View(
                imageID: view.imageID,
                imageName: view.imageName,
                position: view.position,
                orientation: view.orientation,
                intrinsics: pinhole,
                observationCount: view.observationCount,
                meanReprojectionError: view.meanReprojectionError
            )
        }
        return SparseSceneSnapshot(
            frame: scene.frame,
            cameras: cameras,
            pointPositions: scene.pointPositions,
            pointColors: scene.pointColors,
            pointErrors: scene.pointErrors,
            sourcePointCount: scene.sourcePointCount
        )
    }

    private static func geometryManifest(paths: ProjectPaths) -> GeometryArtifact? {
        guard let data = try? BoundedFileReader.readRegularFile(
            at: paths.geometryManifestURL,
            maximumBytes: 1 << 20
        ) else { return nil }
        return try? JSONDecoder().decode(GeometryArtifact.self, from: data)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    private static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\")
    }
}
