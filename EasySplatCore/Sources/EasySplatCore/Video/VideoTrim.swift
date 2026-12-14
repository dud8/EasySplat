import AVFoundation
import CoreMedia
import Foundation

public struct VideoTrimRange: Codable, Equatable, Hashable, Sendable {
    public static let minimumKeptSeconds: Double = 2

    public var startSeconds: Double
    public var endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }

    public var keptSeconds: Double { endSeconds - startSeconds }

    public func isValid(durationSeconds: Double) -> Bool {
        startSeconds.isFinite && endSeconds.isFinite && durationSeconds.isFinite
            && startSeconds >= 0
            && endSeconds <= durationSeconds + 1e-6
            && keptSeconds >= Self.minimumKeptSeconds - 1e-9
    }

    public func coversWhole(durationSeconds: Double) -> Bool {
        startSeconds <= 1e-3 && endSeconds >= durationSeconds - 1e-3
    }
}

public struct VideoInputTrim: Codable, Equatable, Hashable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let startTimeValue: Int64
    public let startTimeScale: Int32
    public let endTimeValue: Int64
    public let endTimeScale: Int32

    public init(start: CMTime, end: CMTime) {
        startTimeValue = start.value
        startTimeScale = start.timescale
        endTimeValue = end.value
        endTimeScale = end.timescale
        startSeconds = CMTimeGetSeconds(start)
        endSeconds = CMTimeGetSeconds(end)
    }

    public var keptSeconds: Double { endSeconds - startSeconds }

    public var range: VideoTrimRange {
        VideoTrimRange(startSeconds: startSeconds, endSeconds: endSeconds)
    }

    var startTime: CMTime { CMTime(value: startTimeValue, timescale: startTimeScale) }
    var endTime: CMTime { CMTime(value: endTimeValue, timescale: endTimeScale) }

    var timeRange: CMTimeRange {
        CMTimeRange(start: startTime, end: endTime)
    }

    func contains(presentationTime: CMTime?, seconds: Double) -> Bool {
        if let presentationTime,
           presentationTime.isValid,
           presentationTime.isNumeric,
           presentationTime.epoch == 0 {
            return CMTimeCompare(presentationTime, startTime) >= 0
                && CMTimeCompare(presentationTime, endTime) < 0
        }
        if startTimeScale > 0, endTimeScale > 0 {
            let start = CMTimeGetSeconds(startTime)
            let end = CMTimeGetSeconds(endTime)
            if start.isFinite, end.isFinite {
                return seconds >= start && seconds < end
            }
        }
        return seconds >= startSeconds && seconds < endSeconds
    }

    public func isValid(sourceDurationSeconds: Double) -> Bool {
        guard startTimeScale > 0, endTimeScale > 0,
              startTimeValue >= 0, endTimeValue > 0,
              startSeconds.isFinite, endSeconds.isFinite,
              sourceDurationSeconds.isFinite, sourceDurationSeconds > 0 else {
            return false
        }
        let start = startTime
        let end = endTime
        return CMTimeCompare(start, end) < 0
            && abs(CMTimeGetSeconds(start) - startSeconds) <= 1e-9
            && abs(CMTimeGetSeconds(end) - endSeconds) <= 1e-9
            && keptSeconds <= sourceDurationSeconds + 1e-6
            && keptSeconds >= VideoTrimRange.minimumKeptSeconds - 1e-9
    }

    func fits(_ trackTimeRange: CMTimeRange) -> Bool {
        CMTimeCompare(startTime, trackTimeRange.start) >= 0
            && CMTimeCompare(endTime, CMTimeRangeGetEnd(trackTimeRange)) <= 0
    }
}

public enum VideoTrimError: Error, Equatable, Sendable {
    case invalidRange
}

extension VideoInputTrim {
    static func snapping(
        _ request: VideoTrimRange,
        asset: AVAsset,
        track: AVAssetTrack,
        trackTimeRange: CMTimeRange,
        nominalFrameRate: Double
    ) throws -> VideoInputTrim? {
        let trackStart = trackTimeRange.start
        let trackEnd = CMTimeRangeGetEnd(trackTimeRange)
        let trackStartSeconds = CMTimeGetSeconds(trackStart)
        let trackEndSeconds = CMTimeGetSeconds(trackEnd)
        guard trackStart.isNumeric, trackEnd.isNumeric,
              trackStartSeconds.isFinite, trackEndSeconds.isFinite,
              trackEndSeconds > trackStartSeconds,
              request.isValid(durationSeconds: trackEndSeconds) else {
            throw VideoTrimError.invalidRange
        }
        let frameDuration = nominalFrameRate.isFinite && nominalFrameRate > 0
            ? 1 / nominalFrameRate
            : 1.0 / 30
        let window = max(0.5, 4 * frameDuration)

        func times(near seconds: Double) -> [CMTime] {
            framePresentationTimes(
                asset: asset,
                track: track,
                from: max(trackStartSeconds, seconds - window),
                to: min(trackEndSeconds, seconds + window)
            )
        }

        let start: CMTime
        if request.startSeconds <= trackStartSeconds + 1e-6 {
            start = trackStart
        } else {
            let nearby = times(near: request.startSeconds)
            if let floor = nearby.last(where: { $0.seconds <= request.startSeconds + 1e-9 }) {
                start = CMTimeCompare(floor, trackStart) < 0 ? trackStart : floor
            } else {
                start = gridTime(
                    request.startSeconds,
                    origin: trackStart,
                    frameDuration: frameDuration,
                    roundUp: false
                )
            }
        }

        let end: CMTime
        if request.endSeconds >= trackEndSeconds - 1e-6 {
            end = trackEnd
        } else {
            let nearby = times(near: request.endSeconds)
            // The end is exclusive. A saved frame boundary must survive another snap.
            if let ceiling = nearby.first(where: { $0.seconds >= request.endSeconds - 1e-9 }) {
                end = ceiling
            } else if !nearby.isEmpty, trackEndSeconds - request.endSeconds <= window {
                end = trackEnd
            } else {
                end = gridTime(
                    request.endSeconds,
                    origin: trackStart,
                    frameDuration: frameDuration,
                    roundUp: true
                )
            }
        }
        let clampedEnd = CMTimeCompare(end, trackEnd) > 0 ? trackEnd : end
        if CMTimeCompare(start, trackStart) <= 0, CMTimeCompare(clampedEnd, trackEnd) >= 0 {
            return nil
        }
        let trim = VideoInputTrim(start: start, end: clampedEnd)
        guard trim.isValid(sourceDurationSeconds: trackEndSeconds) else {
            throw VideoTrimError.invalidRange
        }
        return trim
    }

    private static func framePresentationTimes(
        asset: AVAsset,
        track: AVAssetTrack,
        from startSeconds: Double,
        to endSeconds: Double
    ) -> [CMTime] {
        guard endSeconds > startSeconds,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 600_000),
            end: CMTime(seconds: endSeconds, preferredTimescale: 600_000)
        )
        guard reader.startReading() else { return [] }
        defer {
            if reader.status == .reading { reader.cancelReading() }
        }
        var times: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            // Compressed PTS can be on the media timeline, before edit lists and
            // frame reordering. The decoder and the trim handles use the asset timeline.
            let time = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard time.isValid, time.isNumeric, time.epoch == 0,
                  time.seconds >= startSeconds, time.seconds < endSeconds else { continue }
            times.append(time)
        }
        return times.sorted { CMTimeCompare($0, $1) < 0 }
    }

    private static func gridTime(
        _ seconds: Double,
        origin: CMTime,
        frameDuration: Double,
        roundUp: Bool
    ) -> CMTime {
        let offset = (seconds - CMTimeGetSeconds(origin)) / frameDuration
        let frames = roundUp ? (offset - 1e-9).rounded(.up) : (offset + 1e-9).rounded(.down)
        return CMTimeAdd(
            origin,
            CMTime(seconds: max(0, frames) * frameDuration, preferredTimescale: 600_000)
        )
    }
}
