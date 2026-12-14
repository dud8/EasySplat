import Foundation

enum ReportSummary {
    static func sentence(_ report: ProjectReport, locale: Locale = .current) -> String? {
        let parts = [
            placement(report),
            report.geometry?.medianResidualPixels.map { "Median error \(ReportFormat.pixels($0, locale: locale)) px." },
            result(report, locale: locale)
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func placement(_ report: ProjectReport) -> String? {
        guard let registration = report.registration, registration.totalCount > 0 else { return nil }
        let total = registration.totalCount
        let placed = min(max(registration.registeredCount, 0), total)
        if report.capture?.inputKind == "mixed" {
            if placed == total, let video = report.capture?.selectedVideoFrameCount, (0...total).contains(video) {
                let photos = total - video
                let parts = [video > 0 ? plural(video, "frame") : nil, photos > 0 ? plural(photos, "photo") : nil]
                return "Placed " + parts.compactMap { $0 }.joined(separator: " and ") + "."
            }
            return "\(placed) of \(total) photos and frames placed."
        }
        let noun = ReportFormat.frameNoun(report.capture, count: total)
        if placed == total {
            return total == 1 ? "The one \(noun) was placed." : "All \(total) \(noun) placed."
        }
        if placed == 0 {
            return total == 1 ? "The \(noun) couldn’t be placed." : "None of the \(total) \(noun) could be placed."
        }
        return "\(placed) of \(total) \(noun) placed."
    }

    static func result(_ report: ProjectReport, locale: Locale = .current) -> String? {
        let splats = report.training?.finalSplatCount.flatMap { $0 > 0 ? splatCount($0, locale: locale) : nil }
        let time = report.timing.flatMap { $0.elapsedSeconds > 0 ? ReportFormat.spokenDuration($0.elapsedSeconds) : nil }
        switch (splats, time) {
        case let (splats?, time?): return "\(splats) in \(time)."
        case let (splats?, nil): return "\(splats)."
        case let (nil, time?): return "Made in \(time)."
        case (nil, nil): return nil
        }
    }

    static func splatCount(_ count: Int, locale: Locale = .current) -> String {
        guard count >= 1_000_000 else {
            return count == 1 ? "1 splat" : "\(ReportFormat.count(count, locale: locale)) splats"
        }
        let millions = (Double(count) / 1_000_000).formatted(.number.precision(.fractionLength(0...1)).locale(locale))
        return "\(millions) million splats"
    }

    private static func plural(_ value: Int, _ noun: String) -> String {
        "\(value) \(noun)\(value == 1 ? "" : "s")"
    }
}
