import Foundation

enum ReportExport {
    static func json(_ report: ProjectReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }

    static let latexColumns = ["Scene", "Views", "Splats", "Median residual (px)", "PSNR (dB)", "Time (s)"]

    static func latexRow(_ report: ProjectReport) -> String {
        let posix = Locale(identifier: "en_US_POSIX")
        func fixed(_ value: Double?, _ digits: Int) -> String {
            value.map { $0.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(posix)) } ?? "--"
        }
        let views = report.registration.map { "\($0.registeredCount)/\($0.totalCount)" } ?? "--"
        let splats = report.training?.finalSplatCount.map {
            $0.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
        } ?? "--"
        let cells = [
            latexEscaped(report.identity.title),
            views,
            splats,
            fixed(report.geometry?.medianResidualPixels, 2),
            fixed(report.training?.heldOut?.meanPSNR, 2),
            fixed(report.timing?.elapsedSeconds, 1)
        ]
        return "% " + latexColumns.joined(separator: " & ") + " \\\\\n" + cells.joined(separator: " & ") + " \\\\"
    }

    static func latexEscaped(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "\\": result += "\\textbackslash{}"
            case "&": result += "\\&"
            case "%": result += "\\%"
            case "$": result += "\\$"
            case "#": result += "\\#"
            case "_": result += "\\_"
            case "{": result += "\\{"
            case "}": result += "\\}"
            case "~": result += "\\textasciitilde{}"
            case "^": result += "\\textasciicircum{}"
            case "\n", "\r": result += " "
            default: result.append(character)
            }
        }
        return result
    }
}
