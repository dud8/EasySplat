import EasySplatCore
import Foundation
import simd
import SwiftUI

struct CoverageRing: Equatable, Sendable {
    var azimuths: [Double]

    static let openGapDegrees: Double = 45
    static let minimumHorizontalShare: Float = 0.05

    static func make(
        positions: [SIMD3<Float>],
        center: SIMD3<Float>,
        up: SIMD3<Float>,
        reference: SIMD3<Float>
    ) -> CoverageRing? {
        let length = simd_length(up)
        guard length.isFinite, length > 1e-6 else { return nil }
        let up = up / length
        guard let zero = horizontal(reference - center, up: up) else { return nil }
        let side = simd_cross(up, zero)
        let angles = positions.compactMap { position -> Double? in
            guard let direction = horizontal(position - center, up: up) else { return nil }
            let angle = Double(atan2(simd_dot(direction, side), simd_dot(direction, zero)))
            return angle < 0 ? angle + 2 * .pi : angle
        }
        guard angles.count >= 2 else { return nil }
        return CoverageRing(azimuths: angles.sorted())
    }

    private static func horizontal(_ offset: SIMD3<Float>, up: SIMD3<Float>) -> SIMD3<Float>? {
        let flat = offset - simd_dot(offset, up) * up
        let flatLength = simd_length(flat)
        guard flatLength.isFinite, flatLength > minimumHorizontalShare * simd_length(offset), flatLength > 1e-9 else {
            return nil
        }
        return flat / flatLength
    }

    var widestGap: (start: Double, width: Double) {
        let sorted = azimuths.sorted()
        guard let first = sorted.first, let last = sorted.last else { return (0, 2 * .pi) }
        var gap = (start: last, width: first + 2 * .pi - last)
        for (lower, upper) in zip(sorted, sorted.dropFirst()) where upper - lower > gap.width {
            gap = (lower, upper - lower)
        }
        return gap
    }

    var openArc: (start: Double, width: Double)? {
        let gap = widestGap
        return gap.width * 180 / .pi >= Self.openGapDegrees ? gap : nil
    }

    var caption: String? {
        guard let arc = openArc else { return nil }
        return "\(Int((arc.width * 180 / .pi).rounded()))° gap"
    }

    var spokenSummary: String {
        guard let arc = openArc else { return "Photos were placed from all around." }
        return "Photos were placed from all around except for a gap of \(Int((arc.width * 180 / .pi).rounded())) degrees."
    }
}

extension CoverageRing {
    static func load(projectURL: URL) -> CoverageRing? {
        guard let snapshot = SparseSceneSnapshot.load(projectURL: projectURL, maxPointCount: 0),
              !snapshot.cameras.isEmpty else { return nil }
        let paths = ProjectPaths(root: projectURL)
        let requestedPath = (try? ProjectMetadataStore.load(from: paths.metadataURL))?
            .requestedRunOptions.capturePath ?? .automatic
        let geometry = (try? BoundedFileReader.readRegularFile(at: paths.geometryManifestURL, maximumBytes: 1 << 20))
            .flatMap { try? JSONDecoder().decode(GeometryArtifact.self, from: $0) }
        let overlay = StageOverlayBuilder.overlay(from: snapshot, tintMode: .uniform, includesPoints: false).cameras
        let up = ViewerSceneLevel.up(cameras: overlay, canonicalUp: StageProjectData.canonicalUp(geometry))
        let classification = SplatCaptureClassifier.classify(snapshot, up: up, requestedPath: requestedPath)
        guard case .inwardOrbit(let center, _, let orbitUp) = classification.geometry else { return nil }
        let positions = snapshot.cameras.map(\.position)
        let index = ViewerCaptureOpening.representativeIndex(
            origins: positions,
            axes: snapshot.cameras.map(\.forward),
            target: center
        ) ?? 0
        return make(positions: positions, center: center, up: orbitUp, reference: positions[index])
    }
}

struct CoverageDial: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let ring: CoverageRing
    var diameter: CGFloat = 64
    var ink: Color = .primary

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2 - 4
            let open = ring.openArc ?? (start: 0, width: 0)
            let from = open.start + open.width
            let span = 2 * .pi - open.width
            let steps = 96
            var track = Path()
            for step in 0...steps {
                let angle = from + span * Double(step) / Double(steps)
                let point = CGPoint(x: center.x + sin(angle) * radius, y: center.y + cos(angle) * radius)
                if step == 0 { track.move(to: point) } else { track.addLine(to: point) }
            }
            context.stroke(track, with: .color(ink.opacity(contrast == .increased ? 0.45 : 0.22)), lineWidth: 1)
            var ticks = Path()
            for angle in ring.azimuths {
                let direction = CGVector(dx: sin(angle), dy: cos(angle))
                ticks.move(to: CGPoint(x: center.x + direction.dx * (radius - 3.5), y: center.y + direction.dy * (radius - 3.5)))
                ticks.addLine(to: CGPoint(x: center.x + direction.dx * (radius + 3.5), y: center.y + direction.dy * (radius + 3.5)))
            }
            context.stroke(ticks, with: .color(ink.opacity(contrast == .increased ? 1 : 0.7)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
            let dot: CGFloat = 2.5
            context.fill(Path(ellipseIn: CGRect(x: center.x - dot, y: center.y - dot, width: dot * 2, height: dot * 2)), with: .color(ink.opacity(0.6)))
        }
        .frame(width: diameter, height: diameter)
        .accessibilityElement()
        .accessibilityLabel("Directions the placed photos were taken from")
        .accessibilityValue(ring.spokenSummary)
    }
}
