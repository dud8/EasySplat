import Foundation

struct ExportOptions: Codable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Codable, Sendable {
        case splat
        case video
        case image
    }

    enum SplatContent: String, CaseIterable, Codable, Sendable {
        case cleaned
        case original
    }

    static let defaultsKey = "EasySplatExportOptions"

    var kind: Kind = .splat
    var splatContent: SplatContent = .cleaned
    var splatFormat: SplatFormat = .ply
    var video = SplatVideoSettings()
    var imageSize: SplatStillSize = .window
    var imageTransparentBackground = false

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = ExportOptions()
        kind = (try? container.decode(Kind.self, forKey: .kind)) ?? fallback.kind
        splatContent = (try? container.decode(SplatContent.self, forKey: .splatContent)) ?? fallback.splatContent
        splatFormat = (try? container.decode(SplatFormat.self, forKey: .splatFormat)) ?? fallback.splatFormat
        video = ((try? container.decode(SplatVideoSettings.self, forKey: .video)) ?? fallback.video).normalized
        if !SplatVideoSettings.offeredResolutions.contains(video.resolution) { video.resolution = fallback.video.resolution }
        imageSize = (try? container.decode(SplatStillSize.self, forKey: .imageSize)) ?? fallback.imageSize
        imageTransparentBackground = (try? container.decode(Bool.self, forKey: .imageTransparentBackground))
            ?? fallback.imageTransparentBackground
    }

    static func load(from defaults: UserDefaults = .standard) -> ExportOptions {
        guard let data = defaults.data(forKey: defaultsKey),
              let options = try? JSONDecoder().decode(ExportOptions.self, from: data) else {
            return ExportOptions()
        }
        return options
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

enum ExportEstimate {
    static let debugBuildSlowdown: Double = 1

    static func secondsPerFrame(splats: Int, pixels: Int, codec: SplatVideoSettings.Codec) -> Double {
        let s = Double(splats)
        let p = Double(pixels)
        let encode = codec == .prores4444 ? p * 4e-9 : 0
        let seconds = 0.0015 + s * 4e-9 + p * (1.84e-9 + s * 1.25e-15) + encode
        #if DEBUG
        return seconds * debugBuildSlowdown
        #else
        return seconds
        #endif
    }

    static func proResBitsPerPixel(alpha: Bool) -> Double { alpha ? 8 : 6 }

    static func video(_ settings: SplatVideoSettings, splats: Int) -> (bytes: Int64, seconds: Double) {
        let pixels = settings.resolution.width * settings.resolution.height
        let frames = settings.frameCount
        let seconds = Double(frames) * secondsPerFrame(splats: splats, pixels: pixels, codec: settings.codec)
        let bits: Double = switch settings.codec {
        case .hevc: Double(settings.hevcBitRate) * Double(settings.seconds)
        case .prores4444: Double(pixels * frames) * proResBitsPerPixel(alpha: settings.keepsAlpha)
        }
        return (Int64(bits / 8), seconds)
    }

    static func plyBytes(splats: Int, fileBytes: Int64?, fileSplats: Int?) -> Int64? {
        guard let fileBytes, fileBytes > 0, let fileSplats, fileSplats > 0 else { return nil }
        return Int64(exactly: (Double(fileBytes) * Double(max(splats, 0)) / Double(fileSplats)).rounded())
    }

    static func approximateDuration(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded(.up)))
        if total < 60 { return "about \(total) \(total == 1 ? "second" : "seconds")" }
        return "about \(RunStatus.spoken(minutes: Int((Double(total) / 60).rounded())))"
    }
}
