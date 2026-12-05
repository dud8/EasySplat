import AppKit
import CoreGraphics
import SwiftUI

@MainActor
enum ReportPDF {
    static let letter = CGSize(width: 612, height: 792)
    static let a4 = CGSize(width: 595.28, height: 841.89)
    static let footerReserve: CGFloat = 28

    static func defaultPageSize(printInfo: NSPrintInfo = .shared, locale: Locale = .current) -> CGSize {
        let paper = printInfo.paperSize
        if paper.width >= 400, paper.height >= 500 { return paper }
        let letterRegions: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "GT", "CR", "PA", "DO", "PR", "SV", "NI", "HN"]
        return letterRegions.contains(locale.region?.identifier ?? "") ? letter : a4
    }

    static func render(
        report: ProjectReport,
        thumbnails: ReportThumbnails,
        coverage: CoverageRing? = nil,
        notes: String,
        pageSize: CGSize = defaultPageSize()
    ) -> Data? {
        let content = ReportContent(report: report)
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let grid = ReportGrid.print(pageWidth: pageSize.width)
        let available = pageSize.height - ReportGrid.printMargin * 2 - footerReserve
        func sheet(_ part: ReportPrintSheet.Part) -> ReportPrintSheet {
            ReportPrintSheet(content: content, thumbnails: thumbnails, coverage: coverage, notes: trimmedNotes, part: part)
        }

        let candidates: [[ReportPrintSheet.Part]] = [
            [.all],
            [.lede, [.charts, .tables]],
            [[.lede, .charts], .tables],
            [.lede, .charts, .tables]
        ]
        let pages = (candidates.first { layout in
            layout.allSatisfy { height(of: sheet($0), grid: grid) <= available }
        } ?? candidates.last ?? [.all]).filter { !sheet($0).isEmpty }

        let data = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: pageSize)
        let info: [CFString: Any] = [
            kCGPDFContextTitle: report.title,
            kCGPDFContextCreator: "EasySplat \(report.identity.appVersion)"
        ]
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, info as CFDictionary) else {
            return nil
        }
        for (index, part) in pages.enumerated() {
            let page = ReportPrintPage(
                report: report,
                pageNumber: index + 1,
                pageCount: pages.count,
                size: pageSize
            ) {
                sheet(part)
            }
            .printEnvironment(grid: grid)
            let renderer = ImageRenderer(content: page)
            renderer.proposedSize = ProposedViewSize(pageSize)
            renderer.render { _, draw in
                context.beginPDFPage(nil)
                draw(context)
                context.endPDFPage()
            }
        }
        context.closePDF()
        return data as Data
    }

    private static func height(of sheet: ReportPrintSheet, grid: ReportGrid) -> CGFloat {
        let host = NSHostingView(rootView: sheet.printEnvironment(grid: grid).frame(width: grid.width))
        return host.fittingSize.height
    }
}

private extension View {
    func printEnvironment(grid: ReportGrid) -> some View {
        environment(\.reportPalette, .print)
            .environment(\.reportGrid, grid)
            .environment(\.colorScheme, .light)
    }
}

struct ReportPrintPage<Content: View>: View {
    @Environment(\.reportPalette) private var palette
    let report: ProjectReport
    let pageNumber: Int
    let pageCount: Int
    let size: CGSize
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
            Spacer(minLength: 0)
            footer
        }
        .padding(ReportGrid.printMargin)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color.white)
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(report.title)
                .lineLimit(1)
            Spacer(minLength: 12)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                ForEach(trailing, id: \.self) { Text($0) }
            }
        }
        .font(.system(size: 8.5))
        .foregroundStyle(palette.secondary)
    }

    private var trailing: [String] {
        var parts: [String] = []
        if let created = report.identity.createdAt { parts.append(ReportFormat.date(created)) }
        parts.append("EasySplat \(report.identity.appVersion)")
        if pageCount > 1 { parts.append("\(pageNumber) of \(pageCount)") }
        return parts
    }
}

struct ReportPrintSheet: View {
    struct Part: OptionSet, Equatable {
        let rawValue: Int
        static let lede = Part(rawValue: 1)
        static let charts = Part(rawValue: 2)
        static let tables = Part(rawValue: 4)
        static let all: Part = [.lede, .charts, .tables]
    }

    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    let content: ReportContent
    let thumbnails: ReportThumbnails
    let coverage: CoverageRing?
    let notes: String
    let part: Part

    var isEmpty: Bool {
        !part.contains(.lede)
            && !(part.contains(.charts) && (!notes.isEmpty || content.hasCharts))
            && !(part.contains(.tables) && content.hasTables)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if part.contains(.lede) { lede }
            if part.contains(.charts) {
                if !notes.isEmpty { notesBlock }
                ReportDetails(content: content, isInteractive: false, parts: .charts)
            }
            if part.contains(.tables) {
                ReportDetails(content: content, isInteractive: false, parts: .tables)
            }
        }
        .frame(width: grid.width, alignment: .leading)
    }

    @ViewBuilder
    private var lede: some View {
        ReportLede(content: content, coverage: coverage)
        if let unplaced = content.unplaced {
            ReportUnplacedPhotos(registration: unplaced, thumbnails: thumbnails)
        }
        if let timing = content.timing {
            ReportPhaseLine(timing: timing)
        }
    }

    private var notesBlock: some View {
        ReportSection("Notes") {
            Text(notes)
                .font(.system(size: 10.5))
                .foregroundStyle(palette.ink)
                .lineSpacing(2)
                .frame(width: grid.span(9), alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
