import Darwin
import Foundation

extension PipelineRunner {
    func da3DevicePreference() -> String {
        "mps"
    }

    func da3MaxPointsPreference(detailProfile: DetailProfile) -> Int {
        switch detailProfile {
        case .fast:
            return 60_000
        case .balanced:
            return 100_000
        case .highDetail:
            return 150_000
        }
    }

    func da3CameraTypePreference(
        detailProfile: DetailProfile,
        capturePath: CapturePath,
        lensProjection: LensProjection = .automatic
    ) -> String {
        cameraModel(
            detailProfile: detailProfile,
            capturePath: capturePath,
            lensProjection: lensProjection
        )
    }

    func da3SharedCameraPreference(input: InputSpec, cameraGrouping: CameraGrouping = .automatic) -> Bool {
        switch cameraGrouping {
        case .automatic:
            return input.videoFiles.count == 1 && !input.hasPhotos
        case .sameCameraAndLens:
            return true
        case .mixedCamerasOrLenses:
            return false
        }
    }

    func shouldUseColmapGpu(colmapPath: URL) -> Bool {
        detectColmapGpuSupport(colmapPath: colmapPath)
    }

    private struct ColmapBinaryCacheKey: Hashable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
    }

    private static let colmapGpuCacheLock = NSLock()
    private nonisolated(unsafe) static var colmapGpuSupportCache: [ColmapBinaryCacheKey: Bool] = [:]

    func detectColmapGpuSupport(colmapPath: URL) -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: colmapPath.path) else { return false }
        var status = stat()
        let key: ColmapBinaryCacheKey? = if stat(colmapPath.path, &status) == 0 {
            ColmapBinaryCacheKey(
                path: colmapPath.standardizedFileURL.path,
                device: status.st_dev,
                inode: status.st_ino,
                size: status.st_size,
                mtimeSeconds: status.st_mtimespec.tv_sec,
                mtimeNanoseconds: status.st_mtimespec.tv_nsec
            )
        } else {
            nil
        }
        if let key, let cached = Self.colmapGpuCacheLock.withLock({ Self.colmapGpuSupportCache[key] }) {
            return cached
        }
        let runner = SubprocessRunner()
        let result = try? runner.run(colmapPath.path, ["-h"])
        guard result?.exitCode == 0 else { return false }
        let output = ((result?.stdout ?? "") + "\n" + (result?.stderr ?? "")).lowercased()
        let supported = !output.contains("without cuda") && output.contains("cuda")
        if let key {
            Self.colmapGpuCacheLock.withLock { Self.colmapGpuSupportCache[key] = supported }
        }
        return supported
    }

    func colmapErrorIndicatesGpuFailure(_ error: ColmapRunnerError) -> Bool {
        let output: String
        switch error {
        case let .failed(_, _, _, stdoutTail, stderrTail):
            output = (stderrTail + "\n" + stdoutTail).lowercased()
        case .executionEvidenceUnavailable:
            return false
        }
        if output.contains("without cuda") { return true }
        if output.contains("cuda") { return true }
        if output.contains("use_gpu") { return true }
        if output.contains("gpu") { return true }
        return false
    }
}
