@preconcurrency import AVFoundation
import CoreVideo
import Foundation
import VideoToolbox

struct SplatVideoSettings: Codable, Equatable, Sendable {
    enum Resolution: String, CaseIterable, Codable, Sendable {
        case hd720
        case hd1080
        case qhd1440
        case uhd2160

        var width: Int {
            switch self {
            case .hd720: 1280
            case .hd1080: 1920
            case .qhd1440: 2560
            case .uhd2160: 3840
            }
        }

        var height: Int { width * 9 / 16 }
    }

    enum Codec: String, CaseIterable, Codable, Sendable {
        case hevc
        case prores4444

        var fileExtension: String { self == .hevc ? "mp4" : "mov" }
        var fileType: AVFileType { self == .hevc ? .mp4 : .mov }
    }

    static let offeredResolutions: [Resolution] = [.hd1080, .uhd2160]
    static let frameRates = [30, 60]
    static let lengths = [4, 8, 12]

    var move: SplatCameraMove = .orbit
    var resolution: Resolution = .hd1080
    var framesPerSecond = 30
    var seconds = 8
    var codec: Codec = .hevc
    var transparentBackground = false

    var frameCount: Int { framesPerSecond * seconds }
    var keepsAlpha: Bool { codec == .prores4444 && transparentBackground }

    // TODO: maybe add a bitrate slider in advanced export later?
    var hevcBitRate: Int {
        Int(Double(resolution.width * resolution.height * framesPerSecond) * 0.12)
    }

    var normalized: SplatVideoSettings {
        var copy = self
        if !Self.frameRates.contains(copy.framesPerSecond) { copy.framesPerSecond = 30 }
        if !Self.lengths.contains(copy.seconds) { copy.seconds = 8 }
        return copy
    }
}

enum SplatVideoExportError: LocalizedError, Equatable {
    case writerUnavailable(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .writerUnavailable(let detail): "EasySplat couldn’t start the video: \(detail)"
        case .writeFailed(let detail): "EasySplat couldn’t write the video: \(detail)"
        }
    }
}

enum SplatVideoExporter {
    // use rec709 + sRGB transfer; bt709 transfer washes out the shadows in QuickTime
    static let colorProperties: [String: String] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]

    static func outputSettings(for settings: SplatVideoSettings) -> [String: Any] {
        var output: [String: Any] = [
            AVVideoWidthKey: settings.resolution.width,
            AVVideoHeightKey: settings.resolution.height,
            AVVideoColorPropertiesKey: colorProperties,
        ]
        switch settings.codec {
        case .hevc:
            output[AVVideoCodecKey] = AVVideoCodecType.hevc
            output[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: settings.hevcBitRate,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                AVVideoExpectedSourceFrameRateKey: settings.framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: settings.framesPerSecond,
            ] as [String: Any]
        case .prores4444:
            output[AVVideoCodecKey] = AVVideoCodecType.proRes4444
        }
        return output
    }

    static func export(
        session: OffscreenSplatSession,
        view: SplatExportView,
        settings requested: SplatVideoSettings,
        to url: URL,
        progress: @escaping @Sendable (_ frame: Int, _ total: Int) -> Void = { _, _ in }
    ) async throws {
        let settings = requested.normalized
        let width = settings.resolution.width
        let height = settings.resolution.height
        let total = settings.frameCount
        let path = SplatCameraPath(move: settings.move, view: view, width: width, height: height)
        let background: OffscreenSplatBackground = settings.keepsAlpha ? .transparent : .black

        // hide AVAssetWriter's ugly .sb-* temp folders in a scratch dir
        let scratch = url.deletingLastPathComponent()
            .appendingPathComponent(".easysplat.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let encoded = scratch.appendingPathComponent("video.\(settings.codec.fileExtension)")

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: encoded, fileType: settings.codec.fileType)
        } catch {
            throw SplatVideoExportError.writerUnavailable(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = true
        let output = outputSettings(for: settings)
        guard writer.canApply(outputSettings: output, forMediaType: .video) else {
            throw SplatVideoExportError.writerUnavailable("This Mac can’t encode these settings.")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: output)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
        )
        guard writer.canAdd(input) else {
            throw SplatVideoExportError.writerUnavailable("The video track was refused.")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw SplatVideoExportError.writerUnavailable(
                writer.error?.localizedDescription ?? "The writer did not start."
            )
        }
        writer.startSession(atSourceTime: .zero)

        let sink = VideoFrameSink(writer: writer, input: input, adaptor: adaptor)
        do {
            try await session.renderSequence(
                frameCount: total,
                width: width,
                height: height,
                frame: { index in
                    let shot = path.shot(at: settings.move.time(ofFrame: index, count: total))
                    return path.view.shot(
                        pose: shot.pose,
                        verticalFOV: shot.verticalFOV,
                        width: width,
                        height: height,
                        background: background
                    )
                },
                deliver: { frame in
                    try await sink.append(
                        frame,
                        at: CMTime(value: CMTimeValue(frame.index), timescale: CMTimeScale(settings.framesPerSecond)),
                        finishing: settings.codec == .prores4444
                    )
                    progress(frame.index + 1, total)
                }
            )
            try Task.checkCancellation()
            try await sink.finish()
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: encoded, to: url)
        } catch {
            sink.abandon()
            throw error
        }
    }
}

private final class VideoFrameSink: @unchecked Sendable {
    private enum State {
        case writing
        case finishing
        case cancelled
        case finished
    }

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let readiness: WriterReadiness
    private let stateLock = NSLock()
    private let writerLock = NSLock()
    private var state: State = .writing

    init(writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        readiness = WriterReadiness(writer: writer, input: input)
    }

    func append(_ frame: OffscreenSplatFrame, at time: CMTime, finishing: Bool) async throws {
        try await readiness.waitUntilReady()
        try checkWriter()
        guard let pool = adaptor.pixelBufferPool else {
            throw SplatVideoExportError.writeFailed("No pixel buffers are available.")
        }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created) == kCVReturnSuccess,
              let buffer = created else {
            throw SplatVideoExportError.writeFailed("No pixel buffers are available.")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            if finishing {
                frame.copy(into: base, bytesPerRow: bytesPerRow)
            } else {
                frame.copyUnfinished(into: base, bytesPerRow: bytesPerRow)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        guard adaptor.append(buffer, withPresentationTime: time) else {
            throw SplatVideoExportError.writeFailed(
                writer.error?.localizedDescription ?? "A frame was refused."
            )
        }
    }

    func finish() async throws {
        try Task.checkCancellation()
        let canStart = stateLock.withLock {
            guard state == .writing else { return false }
            state = .finishing
            return true
        }
        guard canStart else { throw CancellationError() }
        input.markAsFinished()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writerLock.lock()
                let shouldFinish = stateLock.withLock { state == .finishing }
                guard shouldFinish else {
                    writerLock.unlock()
                    continuation.resume()
                    return
                }
                writer.finishWriting {
                    self.stateLock.withLock {
                        if self.state == .finishing { self.state = .finished }
                    }
                    continuation.resume()
                }
                writerLock.unlock()
            }
        } onCancel: {
            abandon()
        }
        try Task.checkCancellation()
        try checkWriter()
        guard writer.status == .completed else {
            throw SplatVideoExportError.writeFailed("The video did not finish.")
        }
    }

    func abandon() {
        readiness.cancel()
        writerLock.lock()
        let shouldCancel = stateLock.withLock {
            guard state == .writing || state == .finishing else { return false }
            state = .cancelled
            return true
        }
        if shouldCancel, writer.status == .writing {
            writer.cancelWriting()
        }
        writerLock.unlock()
    }

    private func checkWriter() throws {
        if writer.status == .failed {
            throw SplatVideoExportError.writeFailed(
                writer.error?.localizedDescription ?? "The encoder failed."
            )
        }
    }
}

private final class WriterReadiness: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var observations: [NSKeyValueObservation] = []
    private let input: AVAssetWriterInput
    private let writer: AVAssetWriter

    init(writer: AVAssetWriter, input: AVAssetWriterInput) {
        self.writer = writer
        self.input = input
        observations = [
            input.observe(\.isReadyForMoreMediaData, options: [.new]) { [weak self] _, _ in
                self?.wake()
            },
            writer.observe(\.status, options: [.new]) { [weak self] _, _ in
                self?.wake()
            },
        ]
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    private var canProceed: Bool {
        input.isReadyForMoreMediaData || writer.status != .writing
    }

    func waitUntilReady() async throws {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if canProceed || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiter = continuation
                lock.unlock()
            }
        } onCancel: {
            wake()
        }
        try Task.checkCancellation()
    }

    func cancel() {
        wake()
    }

    private func wake() {
        lock.lock()
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume()
    }
}
