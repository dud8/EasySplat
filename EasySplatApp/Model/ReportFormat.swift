import EasySplatCore
import Foundation
import UniformTypeIdentifiers

enum ReportFormat {
    static func count(_ value: Int, locale: Locale = .current) -> String {
        value.formatted(.number.locale(locale))
    }

    static func pixels(_ value: Double, locale: Locale = .current) -> String {
        value.formatted(.number.precision(.fractionLength(2)).locale(locale))
    }

    static func decibels(_ value: Double, locale: Locale = .current) -> String {
        value.formatted(.number.precision(.fractionLength(2)).locale(locale))
    }

    static func loss(_ value: Double, locale: Locale = .current) -> String {
        value.formatted(.number.precision(.significantDigits(4)).locale(locale))
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds < Double(Int.max) else { return "Unavailable" }
        if seconds > 0, seconds < 1 { return "<1s" }
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(total)s" }
        let (large, small, units) = total < 3600
            ? (total / 60, total % 60, ("m", "s"))
            : (total / 3600, total % 3600 / 60, ("h", "m"))
        return small == 0 ? "\(large)\(units.0)" : "\(large)\(units.0) \(small)\(units.1)"
    }

    static func videoUsed(_ used: Double, of total: Double) -> String {
        "\(VideoTrimText.seconds(used)) s of \(CaptureThumbnailLoader.durationText(seconds: total)) used"
    }

    static func memory(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func spokenDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds < Double(Int.max) else { return "Unavailable" }
        if seconds > 0, seconds < 1 { return "less than a second" }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        return formatter.string(from: seconds.rounded()) ?? duration(seconds)
    }

    static func resolution(_ size: ProjectReport.PixelSize) -> String {
        "\(size.width) × \(size.height)"
    }

    static func middleTruncated(_ text: String, keeping: Int = 8) -> String {
        guard text.count > keeping * 2 + 1 else { return text }
        return text.prefix(keeping) + "…" + text.suffix(keeping)
    }

    static func date(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .long, time: .omitted).locale(locale)
        style.timeZone = timeZone
        return date.formatted(style)
    }

    static func frameNoun(_ capture: ProjectReport.Capture?, count: Int) -> String {
        let singular = capture?.inputKind == "video" ? "frame" : "photo"
        return count == 1 ? singular : singular + "s"
    }

    static func reasonPhrase(_ raw: String?) -> String {
        let phrase = raw.flatMap(ViewEvidence.UnregisteredReason.init(rawValue:)).map(StageFrame.reasonPhrase)
            ?? "Reason not recorded"
        return phrase.prefix(1).uppercased() + phrase.dropFirst()
    }

    static func failedGroups(_ registration: ProjectReport.Registration) -> [(reason: String, frames: [ProjectReport.Frame])] {
        var order: [String] = []
        var frames: [String: [ProjectReport.Frame]] = [:]
        for frame in registration.frames where !frame.isRegistered {
            let reason = reasonPhrase(frame.unregisteredReason)
            if frames[reason] == nil { order.append(reason) }
            frames[reason, default: []].append(frame)
        }
        return order.map { ($0, frames[$0] ?? []) }
    }

    static func displayName(_ frame: ProjectReport.Frame) -> String {
        guard let source = frame.sourceName else { return frame.name }
        let type = UTType(filenameExtension: (source as NSString).pathExtension)
        guard type?.conforms(to: .movie) == true else { return source }
        let stem = (frame.name as NSString).deletingPathExtension
        let digits = String(stem.reversed().prefix(while: \.isNumber).reversed())
        guard let index = Int(digits), index < Int.max else { return frame.name }
        return "Frame \(index + 1)"
    }

    static func phaseDurations(_ timing: ProjectReport.Timing) -> [String] {
        timing.phases.map { "\(phaseTitle($0.name)) \(duration($0.seconds))" }
    }

    static func phaseTitle(_ raw: String) -> String {
        ReportPhase(rawValue: raw)?.title ?? raw
    }
}

struct ReportDefinition: Equatable, Identifiable, Sendable {
    enum Style: Sendable {
        case text, number, digest
    }

    var name: String
    var value: String
    var style: Style
    var id: String { name }

    static func settings(_ report: ProjectReport, locale: Locale = .current) -> [ReportDefinition] {
        var rows: [ReportDefinition] = []
        func add(_ name: String, _ value: String?, _ style: Style = .text) {
            if let value, !value.isEmpty { rows.append(.init(name: name, value: value, style: style)) }
        }
        let requested = report.settings?.requested
        let plan = report.settings?.plan
        add("Quality", requested?.detailProfile.map(Labels.detail))
        add("Capture", requested?.capturePath.map(Labels.capturePath))
        add("Camera", (plan?.cameraGrouping ?? requested?.cameraGrouping).map(Labels.cameraGrouping))
        add("Lens", requested?.lensProjection.map(Labels.lens))
        add("Order", (plan?.inputOrdering ?? requested?.inputOrdering).map(Labels.order))
        add("Performance", requested?.resourcePolicy.map(Labels.resources))
        if requested?.photoSelection == PhotoSelection.useAllValidPhotos.rawValue,
           ["photos", "mixed"].contains(report.capture?.inputKind) {
            add("Photos", RunOptionLabels.photoLabel(.useAllValidPhotos))
        }
        add("Keyframe cap", plan?.keyframeBudget.map { ReportFormat.count($0, locale: locale) }, .number)
        add("Image size cap", plan?.maximumImageDimension.map { "\(ReportFormat.count($0, locale: locale)) px" }, .number)
        add("Iteration cap", plan?.trainerIterationLimit.map { ReportFormat.count($0, locale: locale) }, .number)
        add("Plateau window", plan?.plateauWindow.map { ReportFormat.count($0, locale: locale) }, .number)
        add("Seed", plan?.runSeed.map { String($0) }, .number)
        add("Memory tier", plan?.memoryTier.map(Labels.memoryTier))
        if let capture = report.capture {
            add("Input", Labels.input(capture))
            add(capture.inputKind == "mixed" ? "Photo size" : "Input size", capture.inputResolution.map(ReportFormat.resolution), .number)
            add("Video size", capture.videoResolution.map(ReportFormat.resolution), .number)
            add("Frame size", capture.frameResolution.map(ReportFormat.resolution), .number)
            add("Video length", capture.videoDurationSeconds.map { total in
                capture.videoUsedSeconds.map { ReportFormat.videoUsed($0, of: total) } ?? ReportFormat.duration(total)
            }, .number)
        }
        return rows
    }

    static func provenance(_ report: ProjectReport, locale: Locale = .current) -> [ReportDefinition] {
        var rows: [ReportDefinition] = []
        func add(_ name: String, _ value: String?, _ style: Style = .text) {
            if let value, !value.isEmpty { rows.append(.init(name: name, value: value, style: style)) }
        }
        let provenance = report.provenance
        add("Pipeline", provenance.map { pipeline(solver: $0.solver) })
        add("Solver", provenance?.solver)
        add("Camera model", report.geometry?.cameraModel)
        add("Trainer", provenance?.trainer.map { "msplat " + $0 })
        add("Toolchain", provenance?.toolchainVersion.map { releaseVersion($0, appVersion: report.identity.appVersion) })
        add("Iterations", report.training?.completedIteration.map { ReportFormat.count($0, locale: locale) }, .number)
        add("SH degree", report.training?.shDegree.map(String.init), .number)
        add("File size", report.training?.outputByteCount.map(ReportFormat.fileSize), .number)
        if let graph = report.geometry?.pairGraph {
            add("Pairs tried", graph.attemptedPairCount.map { ReportFormat.count($0, locale: locale) }, .number)
            add("Components", graph.connectedComponentCount.map { ReportFormat.count($0, locale: locale) }, .number)
        }
        add("Sparse points", report.geometry?.pointCount.map { ReportFormat.count($0, locale: locale) }, .number)
        add("Observations", report.geometry?.observationCount.map { ReportFormat.count($0, locale: locale) }, .number)
        add("P90 error", report.geometry?.p90ResidualPixels.map { ReportFormat.pixels($0, locale: locale) + " px" }, .number)
        add("Total time", report.timing.map { ReportFormat.duration($0.elapsedSeconds) }, .number)
        add("Peak memory", report.timing?.peakMemoryBytes.map(ReportFormat.memory), .number)
        add("Mac", provenance?.hardware)
        add("Splat SHA-256", provenance?.outputSHA256, .digest)
        add("Receipt SHA-256", provenance?.receiptSHA256, .digest)
        return rows
    }

    static func pipeline(solver: String?) -> String {
        let name = solver?.split(separator: " ").first.map(String.init) ?? "COLMAP"
        return "\(name) + msplat"
    }

    static func releaseVersion(_ toolchain: String, appVersion: String) -> String {
        toolchain.first?.isNumber == true ? toolchain : appVersion
    }
}

enum Labels {
    static func detail(_ raw: String) -> String {
        DetailProfile(rawValue: raw).map(RunOptionLabels.detailLabel) ?? raw
    }

    static func capturePath(_ raw: String) -> String {
        CapturePath(rawValue: raw).map(RunOptionLabels.capturePathLabel) ?? raw
    }

    static func cameraGrouping(_ raw: String) -> String {
        CameraGrouping(rawValue: raw).map(RunOptionLabels.cameraLabel) ?? raw
    }

    static func lens(_ raw: String) -> String {
        LensProjection(rawValue: raw).map(RunOptionLabels.lensLabel) ?? raw
    }

    static func order(_ raw: String) -> String {
        InputOrdering(rawValue: raw).map(RunOptionLabels.orderLabel) ?? raw
    }

    static func resources(_ raw: String) -> String {
        ResourcePolicy(rawValue: raw).map(RunOptionLabels.resourceLabel) ?? raw
    }

    static func memoryTier(_ raw: String) -> String {
        raw.prefix(1).uppercased() + raw.dropFirst()
    }

    static func input(_ capture: ProjectReport.Capture) -> String {
        func plural(_ count: Int, _ noun: String) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
        switch capture.inputKind {
        case "photos":
            return capture.photoCount.map { plural($0, "photo") } ?? "Photos"
        case "video":
            return capture.videoCount.map { plural($0, "video") } ?? "Video"
        case "mixed":
            return [capture.videoCount.map { plural($0, "video") }, capture.photoCount.map { plural($0, "photo") }]
                .compactMap { $0 }.joined(separator: " and ")
        case "dataset":
            let name = capture.datasetFormat.flatMap(DatasetKind.init(rawValue:))?.displayName ?? "Dataset"
            return capture.photoCount.map { "\(name), \(plural($0, "photo"))" } ?? name
        default:
            return capture.inputKind
        }
    }
}
