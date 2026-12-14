import CoreGraphics
import EasySplatCore
import SwiftUI

struct ReportThumbnails: @unchecked Sendable {
    var images: [String: CGImage]
    var photoNames: [String: String] = [:]
    var isLoaded: Bool

    static let pixelBucket = 64

    init(images: [String: CGImage] = [:], isLoaded: Bool? = nil) {
        self.images = images
        self.isLoaded = isLoaded ?? !images.isEmpty
    }

    /// The long side for a tile of `ratio`, at least 2x so the same image serves the PDF.
    static func maxPixelSize(tileHeight: CGFloat, ratio: CGFloat, displayScale: CGFloat) -> Int {
        let ratio = ratio.isFinite && ratio > 0 ? ratio : 16.0 / 9.0
        let pixels = tileHeight * max(ratio, 1) * max(displayScale, 2)
        return Int((pixels / CGFloat(pixelBucket)).rounded(.up)) * pixelBucket
    }

    /// The widest frame the capture recorded; a wide video frame until anything is known.
    static func widestRatio(_ capture: ProjectReport.Capture?) -> CGFloat {
        var widest: CGFloat?
        for resolution in [capture?.inputResolution, capture?.frameResolution, capture?.videoResolution] {
            guard let resolution, resolution.width > 0, resolution.height > 0 else { continue }
            let ratio = CGFloat(resolution.width) / CGFloat(resolution.height)
            widest = max(widest ?? ratio, ratio)
        }
        return widest ?? 16.0 / 9.0
    }

    static func sources(projectURL: URL, names: [String]) async -> (urls: [String: URL], photoNames: [String: String]) {
        guard !names.isEmpty else { return ([:], [:]) }
        return await Task.detached(priority: .utility) {
            let paths = ProjectPaths(root: projectURL)
            let urls = StageProjectData.imageURLs(for: names, paths: paths)
            let sources = StageFrameSource.load(paths: paths)
            var photoNames: [String: String] = [:]
            for name in names {
                if case .photo(let original)? = sources[name] { photoNames[name] = original }
            }
            return (urls, photoNames)
        }.value
    }
}

struct ReportUnplacedPhotos: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    let registration: ProjectReport.Registration
    let thumbnails: ReportThumbnails
    var additionalOmitted = 0
    // a tile waiting for its photo takes the capture's shape, so arrivals don't rewrap the rows
    var placeholderRatio: CGFloat = 4.0 / 3.0

    static let maximumShown = 36
    static let tileHeight: CGFloat = 128
    static let spacing: CGFloat = 8

    static func shownFrames(_ registration: ProjectReport.Registration) -> [ProjectReport.Frame] {
        Array(ReportFormat.failedGroups(registration).flatMap(\.frames).prefix(maximumShown))
    }

    var body: some View {
        let groups = ReportFormat.failedGroups(registration)
        let shown = Set(Self.shownFrames(registration).map(\.name))
        let total = groups.reduce(0) { $0 + $1.frames.count } + additionalOmitted
        ReportSection("Not Placed") {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(groups, id: \.reason) { group in
                    let frames = group.frames.filter { shown.contains($0.name) }
                    if !frames.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            if groups.count > 1 || group.reason != ReportFormat.reasonPhrase(nil) {
                                Text(group.reason)
                                    .font(.system(size: grid.type(ReportMetrics.bodySize)))
                                    .foregroundStyle(palette.secondary)
                            }
                            ReportFlowLayout(spacing: Self.spacing) {
                                ForEach(frames, id: \.name) { tile($0, reason: group.reason) }
                            }
                            .frame(width: grid.width, alignment: .leading)
                        }
                    }
                }
                if total > shown.count {
                    Text("\(ReportFormat.count(total - shown.count)) more not shown")
                        .font(.system(size: grid.type(ReportMetrics.bodySize)))
                        .foregroundStyle(palette.secondary)
                }
            }
        }
    }

    private func aspect(of frame: ProjectReport.Frame) -> CGFloat {
        guard let image = thumbnails.images[frame.name], image.height > 0 else { return placeholderRatio }
        return CGFloat(image.width) / CGFloat(image.height)
    }

    private func tile(_ frame: ProjectReport.Frame, reason: String) -> some View {
        let name = (palette.isPrint ? nil : thumbnails.photoNames[frame.name]) ?? ReportFormat.displayName(frame)
        let ratio = aspect(of: frame)
        let width = min(grid.width, (grid.type(Self.tileHeight) * ratio).rounded())
        let height = min(grid.type(Self.tileHeight), width / max(ratio, .ulpOfOne))
        return VStack(alignment: .leading, spacing: 4) {
            Group {
                if let image = thumbnails.images[frame.name] {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .aspectRatio(contentMode: .fill)
                } else {
                    palette.neutral.opacity(0.15)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
            Text(name)
                .font(.system(size: grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: width, maxWidth: max(width, grid.span(4)), alignment: .leading)
                .fixedSize()
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue("Not placed, \(reason.lowercased())")
    }
}

struct ReportFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews: subviews, width: width)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let used = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? used, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews: subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: .init(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row {
        var indices: [Int] = []
        var y: CGFloat = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row(y: current.y + current.height + spacing)
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
