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
        guard available > 0, grid.column > 0 else { return nil }
        var layout = ReportPrintLayout(grid: grid, available: available)
        let details = ReportDetails(content: content, isInteractive: false)
        do {
            try layout.add(ReportLede(content: content, coverage: coverage))
            if let unplaced = content.unplaced {
                let frames = ReportUnplacedPhotos.shownFrames(unplaced)
                let omitted = unplaced.frames.count(where: { !$0.isRegistered }) - frames.count
                try layout.addRows(frames) { subset, last in
                    var batch = unplaced
                    batch.frames = subset
                    return ReportUnplacedPhotos(registration: batch, thumbnails: thumbnails, additionalOmitted: last ? omitted : 0)
                }
            }
            if let timing = content.timing { try layout.add(ReportPhaseLine(timing: timing)) }
            try layout.addNotes(trimmedNotes)
            if content.histogram != nil { try layout.add(details.histogram) }
            if content.training != nil { try layout.add(details.training) }
            try layout.addRows(content.heldOutViews, perRow: ReportHeldOutTable.perRow) { views, _ in
                details.heldOut(views)
            }
            if !content.settings.isEmpty || !content.provenance.isEmpty { try layout.add(details.settings) }
        } catch {
            return nil
        }
        let pages = layout.pages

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
        for (index, sections) in pages.enumerated() {
            let page = ReportPrintPage(
                report: report,
                pageNumber: index + 1,
                pageCount: pages.count,
                size: pageSize
            ) {
                VStack(alignment: .leading, spacing: ReportPrintLayout.spacing) {
                    ForEach(sections.indices, id: \.self) { sections[$0] }
                }
                .frame(width: grid.width, alignment: .leading)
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

@MainActor
private struct ReportPrintLayout {
    static let spacing: CGFloat = 20
    let grid: ReportGrid
    let available: CGFloat
    var pages: [[AnyView]] = [[]]
    var used: CGFloat = 0

    private var remaining: CGFloat { available - used - (used > 0 ? Self.spacing : 0) }

    private func height<V: View>(_ section: V) -> CGFloat {
        let content = section.frame(width: grid.width, alignment: .leading).printEnvironment(grid: grid)
        return NSHostingView(rootView: content).fittingSize.height.rounded(.up)
    }

    mutating func add<V: View>(_ section: V) throws {
        let size = height(section)
        guard size <= available else { throw CocoaError(.fileWriteUnknown) }
        if size > remaining {
            pages.append([])
            used = 0
        }
        pages[pages.count - 1].append(AnyView(section.fixedSize(horizontal: false, vertical: true)))
        used += size + (used > 0 ? Self.spacing : 0)
    }

    mutating func addRows<Item, Section: View>(
        _ items: [Item], perRow: Int = 1, section: ([Item], Bool) -> Section
    ) throws {
        var start = 0
        while start < items.count {
            let rows = (items.count - start + perRow - 1) / perRow
            func batch(_ count: Int) -> Section {
                let end = min(start + count * perRow, items.count)
                return section(Array(items[start..<end]), end == items.count)
            }
            let space = height(batch(1)) <= remaining ? remaining : available
            let count = Self.prefixLength(rows) { height(batch($0)) <= space }
            guard count > 0 else { throw CocoaError(.fileWriteUnknown) }
            try add(batch(count))
            start += count * perRow
        }
    }

    mutating func addNotes(_ notes: String) throws {
        var rest = notes[...]
        while !rest.isEmpty {
            let width = grid.span(9)
            func section(_ text: Substring) -> some View {
                ReportSection("Notes") {
                    Text(verbatim: String(text))
                        .font(.system(size: 10.5))
                        .foregroundStyle(ReportPalette.print.ink)
                        .lineSpacing(2)
                        .frame(width: width, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            let space = remaining > available / 4 ? remaining : available
            let window = rest.prefix(8192)
            let length = Self.prefixLength(window.count) { height(section(window.prefix($0))) <= space }
            guard length > 0 else { throw CocoaError(.fileWriteUnknown) }
            var part = window.prefix(length)
            if part.endIndex != rest.endIndex, !rest[part.endIndex].isWhitespace {
                let lineBreak = part.suffix(length / 4).lastIndex(where: \.isNewline)
                if let boundary = lineBreak ?? part.lastIndex(where: \.isWhitespace), boundary > part.startIndex {
                    part = rest[..<boundary]
                }
            }
            try add(section(part))
            rest = rest[part.endIndex...]
            if rest.first?.isWhitespace == true { rest.removeFirst() }
        }
    }

    private static func prefixLength(_ limit: Int, fits: (Int) -> Bool) -> Int {
        if fits(limit) { return limit }
        var low = 0, high = limit
        while high - low > 1 {
            let mid = low + (high - low) / 2
            if fits(mid) { low = mid } else { high = mid }
        }
        return low
    }
}
