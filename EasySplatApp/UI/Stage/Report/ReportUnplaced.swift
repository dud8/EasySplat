import CoreGraphics
import SwiftUI

struct ReportThumbnails: @unchecked Sendable {
    var images: [String: CGImage]
    var isLoaded: Bool

    static let maxPixelSize = 320

    init(images: [String: CGImage] = [:], isLoaded: Bool? = nil) {
        self.images = images
        self.isLoaded = isLoaded ?? !images.isEmpty
    }

    static func load(projectURL: URL, names: [String]) async -> ReportThumbnails {
        guard !names.isEmpty else { return ReportThumbnails(isLoaded: true) }
        let urls = await Task.detached(priority: .utility) {
            StageProjectData.imageURLs(for: names, paths: .init(root: projectURL))
        }.value
        var images: [String: CGImage] = [:]
        for name in names {
            guard !Task.isCancelled else { break }
            if let url = urls[name], let image = await CaptureThumbnailLoader.thumbnail(at: url, maxPixelSize: maxPixelSize) {
                images[name] = image
            }
        }
        return ReportThumbnails(images: images, isLoaded: true)
    }
}

struct ReportUnplacedPhotos: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    let registration: ProjectReport.Registration
    let thumbnails: ReportThumbnails
    var additionalOmitted = 0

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
                    Text("\(total - shown.count) more not shown")
                        .font(.system(size: grid.type(ReportMetrics.bodySize)))
                        .foregroundStyle(palette.secondary)
                }
            }
        }
    }

    private func aspect(of frame: ProjectReport.Frame) -> CGFloat {
        guard let image = thumbnails.images[frame.name], image.height > 0 else { return 4.0 / 3.0 }
        return CGFloat(image.width) / CGFloat(image.height)
    }

    private func tile(_ frame: ProjectReport.Frame, reason: String) -> some View {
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
            Text(ReportFormat.displayName(frame))
                .font(.system(size: grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: width, maxWidth: max(width, grid.span(4)), alignment: .leading)
                .fixedSize()
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ReportFormat.displayName(frame))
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
