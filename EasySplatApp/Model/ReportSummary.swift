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
        let time = report.timing.flatMap { $0.totalSeconds > 0 ? duration($0.totalSeconds) : nil }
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

    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return plural(max(total, 1), "second") }
        let minutes = Int((Double(total) / 60).rounded())
        if minutes < 60 { return plural(minutes, "minute") }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest == 0 ? plural(hours, "hour") : plural(hours, "hour") + " " + plural(rest, "minute")
    }

    private static func plural(_ value: Int, _ noun: String) -> String {
        "\(value) \(noun)\(value == 1 ? "" : "s")"
    }
}
