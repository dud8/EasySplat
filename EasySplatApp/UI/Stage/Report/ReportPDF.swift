import AppKit
import CoreGraphics
import SwiftUI

@MainActor
enum ReportPDF {
    static let letter = CGSize(width: 612, height: 792)
    static let a4 = CGSize(width: 595.28, height: 841.89)
    static let footerReserve: CGFloat = 28
    /// The screen keeps the whole note; print stops here.
    static let maximumPrintedNoteCharacters = 200_000

    static func defaultPageSize(printInfo: NSPrintInfo = .shared, locale: Locale = .current) -> CGSize {
        let paper = printInfo.paperSize
        // smaller paper squeezes the grid until sections no longer fit a page
        if paper.width >= a4.width - 1, paper.height >= letter.height - 1 { return paper }
        let letterRegions: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "GT", "CR", "PA", "DO", "PR", "SV", "NI", "HN"]
        return letterRegions.contains(locale.region?.identifier ?? "") ? letter : a4
    }

    static func render(
        report: ProjectReport,
        thumbnails: ReportThumbnails,
        coverage: CoverageRing? = nil,
        notes: String,
        pageSize: CGSize = defaultPageSize()
    ) async -> Data? {
        let content = ReportContent(report: report)
        let trimmedNotes = String(notes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumPrintedNoteCharacters))
        let grid = ReportGrid.print(pageWidth: pageSize.width)
        let available = pageSize.height - ReportGrid.printMargin * 2 - footerReserve
        guard available > 0, grid.column > 0 else { return nil }
        var layout = ReportPrintLayout(grid: grid, available: available)
        let details = ReportDetails(content: content, isInteractive: false)
        // measuring needs the main actor, so give the sheet a turn between sections
        layout.add(ReportLede(content: content, coverage: coverage))
        await Task.yield()
        guard !Task.isCancelled else { return nil }
        if let unplaced = content.unplaced {
            let frames = ReportUnplacedPhotos.shownFrames(unplaced)
            let omitted = unplaced.frames.count(where: { !$0.isRegistered }) - frames.count
            await layout.addRows(frames) { subset, last in
                var batch = unplaced
                batch.frames = subset
                return ReportUnplacedPhotos(registration: batch, thumbnails: thumbnails, additionalOmitted: last ? omitted : 0)
            }
            guard !Task.isCancelled else { return nil }
        }
        if let timing = content.timing {
            layout.add(ReportPhaseLine(timing: timing))
            await Task.yield()
            guard !Task.isCancelled else { return nil }
        }
        await layout.addNotes(trimmedNotes)
        guard !Task.isCancelled else { return nil }
        if content.histogram != nil {
            layout.add(details.histogram)
            await Task.yield()
            guard !Task.isCancelled else { return nil }
        }
        if content.training != nil {
            layout.add(details.training)
            await Task.yield()
            guard !Task.isCancelled else { return nil }
        }
        await layout.addRows(content.heldOutViews, perRow: ReportHeldOutTable.perRow) { views, _ in
            details.heldOut(views)
        }
        guard !Task.isCancelled else { return nil }
        if !content.settings.isEmpty || !content.provenance.isEmpty {
            layout.add(details.settings)
            await Task.yield()
            guard !Task.isCancelled else { return nil }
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
            guard !Task.isCancelled else { return nil }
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
            await Task.yield()
            guard !Task.isCancelled else { return nil }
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
    static let notesFontSize: CGFloat = 10.5
    static let notesLineSpacing: CGFloat = 2
    let grid: ReportGrid
    let available: CGFloat
    var pages: [[AnyView]] = [[]]
    var used: CGFloat = 0
    // one hosting view for every probe
    private let probe = NSHostingView(rootView: AnyView(EmptyView()))

    init(grid: ReportGrid, available: CGFloat) {
        self.grid = grid
        self.available = available
    }

    private var remaining: CGFloat { available - used - (used > 0 ? Self.spacing : 0) }

    private func height<V: View>(_ section: V) -> CGFloat {
        probe.rootView = AnyView(section.frame(width: grid.width, alignment: .leading).printEnvironment(grid: grid))
        return probe.fittingSize.height.rounded(.up)
    }

    mutating func add<V: View>(_ section: V) {
        let size = height(section)
        guard size <= available else {
            // too tall for any page: alone on its own page, cut at the page's edge
            if used > 0 { pages.append([]) }
            pages[pages.count - 1].append(AnyView(
                section.fixedSize(horizontal: false, vertical: true)
                    .frame(height: available, alignment: .top)
                    .clipped()
            ))
            used = available
            return
        }
        if size > remaining {
            pages.append([])
            used = 0
        }
        pages[pages.count - 1].append(AnyView(section.fixedSize(horizontal: false, vertical: true)))
        used += size + (used > 0 ? Self.spacing : 0)
    }

    mutating func addRows<Item, Section: View>(
        _ items: [Item], perRow: Int = 1, section: ([Item], Bool) -> Section
    ) async {
        var start = 0
        while start < items.count {
            guard !Task.isCancelled else { return }
            let rows = (items.count - start + perRow - 1) / perRow
            func batch(_ count: Int) -> Section {
                let end = min(start + count * perRow, items.count)
                return section(Array(items[start..<end]), end == items.count)
            }
            let space = height(batch(1)) <= remaining ? remaining : available
            let count = max(1, Self.prefixLength(rows) { height(batch($0)) <= space })
            add(batch(count))
            start += count * perRow
            await Task.yield()
        }
    }

    mutating func addNotes(_ notes: String) async {
        guard !notes.isEmpty else { return }
        let width = grid.span(9)
        func section(_ text: String) -> some View {
            ReportSection("Notes") {
                Text(verbatim: text)
                    .font(.system(size: Self.notesFontSize))
                    .foregroundStyle(ReportPalette.print.ink)
                    .lineSpacing(Self.notesLineSpacing)
                    .frame(width: width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        let header = height(ReportSection("Notes") { Color.clear.frame(width: width, height: 0) })
        guard let lines = await ReportNoteLines.make(
            text: notes,
            width: width,
            font: .systemFont(ofSize: Self.notesFontSize),
            lineSpacing: Self.notesLineSpacing
        ) else { return }
        var line = 0
        while line < lines.count {
            guard !Task.isCancelled else { return }
            var space = remaining > available / 4 ? remaining : available
            var end = lines.end(from: line, fitting: space - header)
            if end == line, space < available {
                space = available
                end = lines.end(from: line, fitting: space - header)
            }
            end = max(end, line + 1)
            var part = lines.text(from: line, to: end)
            // SwiftUI can break a line differently from TextKit
            while end > line + 1, height(section(part)) > space {
                end -= 1
                part = lines.text(from: line, to: end)
                await Task.yield()
                guard !Task.isCancelled else { return }
            }
            if !part.isEmpty { add(section(part)) }
            line = end
            await Task.yield()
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

/// The note's lines as TextKit sets them, so a page break needs one SwiftUI probe instead of a search.
@MainActor
private struct ReportNoteLines {
    private let text: NSString
    private var ranges: [NSRange] = []
    private var tops: [CGFloat] = []
    private var bottoms: [CGFloat] = []

    var count: Int { ranges.count }

    private static let maximumChunkLength = 4_096

    static func make(text: String, width: CGFloat, font: NSFont, lineSpacing: CGFloat) async -> ReportNoteLines? {
        let nsText = text as NSString
        var result = ReportNoteLines(text: nsText)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
        let blankLineHeight = ceil(font.ascender - font.descender + font.leading) + lineSpacing

        var offset = 0
        var yOffset: CGFloat = 0
        while offset < nsText.length {
            guard !Task.isCancelled else { return nil }
            let end = nextChunkEnd(in: nsText, from: offset, limit: maximumChunkLength)
            let chunkRange = NSRange(location: offset, length: end - offset)
            let endsWithNewline = chunkRange.length > 0 && nsText.character(at: end - 1) == 0x0A
            let layoutRange = endsWithNewline
                ? NSRange(location: chunkRange.location, length: chunkRange.length - 1)
                : chunkRange
            let chunk = nsText.substring(with: layoutRange)
            if chunk.isEmpty {
                result.ranges.append(chunkRange)
                result.tops.append(yOffset)
                result.bottoms.append(yOffset + blankLineHeight)
                yOffset += blankLineHeight
            } else {
                let storage = NSTextStorage(string: chunk, attributes: attributes)
                let manager = NSLayoutManager()
                let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
                container.lineFragmentPadding = 0
                manager.addTextContainer(container)
                storage.addLayoutManager(manager)
                manager.ensureLayout(for: container)
                var glyph = 0
                while glyph < manager.numberOfGlyphs {
                    var glyphs = NSRange()
                    let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &glyphs)
                    guard glyphs.length > 0 else { break }
                    let local = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                    result.ranges.append(NSRange(location: offset + local.location, length: local.length))
                    result.tops.append(yOffset + rect.minY)
                    result.bottoms.append(yOffset + rect.maxY)
                    glyph = NSMaxRange(glyphs)
                }
                let usedHeight = manager.usedRect(for: container).maxY
                yOffset += (usedHeight > 0 ? usedHeight : blankLineHeight) + lineSpacing
            }
            offset = end
            if offset < nsText.length { await Task.yield() }
        }
        return result
    }

    private init(text: NSString) {
        self.text = text
    }

    private static func nextChunkEnd(in text: NSString, from offset: Int, limit: Int) -> Int {
        let total = text.length
        if offset + limit >= total { return total }
        let search = NSRange(location: offset, length: limit)
        let newline = text.range(of: "\n", options: .backwards, range: search)
        if newline.location != NSNotFound, NSMaxRange(newline) > offset {
            return NSMaxRange(newline)
        }
        let candidate = offset + limit
        let sequence = text.rangeOfComposedCharacterSequence(at: candidate - 1)
        if sequence.location > offset && NSMaxRange(sequence) > candidate {
            return sequence.location
        }
        return max(candidate, NSMaxRange(text.rangeOfComposedCharacterSequence(at: offset)))
    }

    /// One past the last line, from `start`, whose bottom stays within `height`.
    func end(from start: Int, fitting height: CGFloat) -> Int {
        guard start < count else { return start }
        let limit = tops[start] + height
        var low = start, high = count
        while low < high {
            let mid = (low + high) / 2
            if bottoms[mid] <= limit { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func text(from start: Int, to end: Int) -> String {
        guard start < end, end <= count else { return "" }
        let location = ranges[start].location
        let range = NSRange(location: location, length: NSMaxRange(ranges[end - 1]) - location)
        return text.substring(with: range).trimmingCharacters(in: .newlines)
    }
}
