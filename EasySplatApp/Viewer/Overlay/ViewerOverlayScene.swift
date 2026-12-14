import AppKit
import CoreGraphics
import Foundation
import simd

struct ViewerPinholeIntrinsics: Sendable, Equatable {
    var width: Int
    var height: Int
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float

    var isUsable: Bool {
        width > 0 && height > 0
            && fx.isFinite && fx > 0 && fy.isFinite && fy > 0
            && cx.isFinite && cy.isFinite
    }

    var aspectRatio: Float { Float(width) / Float(height) }

    var verticalFOVRadians: Float { 2 * atan(Float(height) / (2 * fy)) }
}

enum ViewerOverlayTint: Sendable, Equatable {
    case standard
    case color(SIMD4<Float>)
}

struct ViewerOverlayCamera: Sendable, Equatable, Identifiable {
    var id: Int
    var name: String
    var position: SIMD3<Float>
    var orientation: simd_quatf
    var intrinsics: ViewerPinholeIntrinsics
    var tint: ViewerOverlayTint = .standard
    var reprojectionError: Float?

    var right: SIMD3<Float> { orientation.act(SIMD3<Float>(1, 0, 0)) }
    var imageDown: SIMD3<Float> { orientation.act(SIMD3<Float>(0, 1, 0)) }
    var forward: SIMD3<Float> { orientation.act(SIMD3<Float>(0, 0, 1)) }
}

struct ViewerOverlayPoints: Sendable, Equatable {
    var positions: ContiguousArray<SIMD3<Float>>
    var colors: ContiguousArray<SIMD3<UInt8>>

    init(
        positions: ContiguousArray<SIMD3<Float>>,
        colors: ContiguousArray<SIMD3<UInt8>> = []
    ) {
        self.positions = positions
        self.colors = colors
    }
}

struct ViewerOverlayScene: Sendable, Equatable {
    var cameras: [ViewerOverlayCamera]
    var points: ViewerOverlayPoints?
    var modelOrientation: simd_quatf

    init(
        cameras: [ViewerOverlayCamera] = [],
        points: ViewerOverlayPoints? = nil,
        modelOrientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    ) {
        self.cameras = cameras
        self.points = points
        self.modelOrientation = modelOrientation
    }
}

struct ViewerOverlayOptions: Sendable, Equatable {
    var showsCameras = true
    var showsPoints = true
    var pointSizePixels: Float = 2.5
    var frustumDepth: Float?
    var highlightColor = SIMD4<Float>(1, 1, 1, 1)
    var frustumImageAlpha: Float = 0.92
    var isOverSplat = false
}

enum ViewerOverlayStyle {
    static let highlightedLineWidthPoints: Float = 1.75
    static let frustumDepthFraction: Float = 0.04
    static let pickRadiusPoints: Float = 8
    static let clickSlopPoints: CGFloat = 3
}

struct ViewerGuideContext {
    var eye: SIMD3<Float>
    var viewProjection: simd_float4x4
}

struct ViewerGuide: Equatable {
    enum Tone: Int, CaseIterable {
        case line = 0
        case active = 1
        case grid = 2
        case handle = 3
        case ringFront = 4
        case ringBack = 5
        case ringMutedFront = 6
        case ringMutedBack = 7
        case ringHoverFront = 8
        case ringHoverBack = 9
        case ringActive = 10
        case ringActiveBack = 11
    }

    struct Segment: Equatable {
        var a: SIMD3<Float>
        var b: SIMD3<Float>
        var tone: Tone = .line
    }

    struct Handle: Equatable {
        var position: SIMD3<Float>
        var isSquare: Bool
        var isActive = false
    }

    var segments: [Segment] = []
    var handles: [Handle] = []
    var gridOpacity: Float = 1
    var accentColor: SIMD4<Float> = ViewerGuideStyle.activeColor

    func color(for tone: Tone, increasedContrast: Bool = false) -> SIMD4<Float> {
        var color = baseColor(for: tone)
        if increasedContrast {
            color.w = min(1, color.w * ViewerGuideStyle.highContrastAlphaScale)
        }
        return color
    }

    private func baseColor(for tone: Tone) -> SIMD4<Float> {
        switch tone {
        case .line: ViewerGuideStyle.lineColor
        case .active: ViewerGuideStyle.activeColor
        case .grid: ViewerGuideStyle.gridColor
        case .handle: ViewerGuideStyle.handleColor
        case .ringFront: ViewerGuideStyle.ringFrontColor
        case .ringBack: ViewerGuideStyle.ringBackColor
        case .ringMutedFront: ViewerGuideStyle.ringMutedFrontColor
        case .ringMutedBack: ViewerGuideStyle.ringMutedBackColor
        case .ringHoverFront: ViewerGuideStyle.ringHoverFrontColor
        case .ringHoverBack: ViewerGuideStyle.ringHoverBackColor
        case .ringActive: accentColor
        case .ringActiveBack:
            SIMD4<Float>(
                accentColor.x,
                accentColor.y,
                accentColor.z,
                accentColor.w * ViewerGuideStyle.ringActiveBackAlpha
            )
        }
    }
}

enum ViewerGuideStyle {
    static let lineColor = SIMD4<Float>(1, 1, 1, 0.7)
    static let gridColor = SIMD4<Float>(1, 1, 1, 0.45)
    static let handleColor = SIMD4<Float>(1, 1, 1, 0.95)
    static let activeColor = SIMD4<Float>(1, 1, 1, 1)
    static let ringFrontColor = SIMD4<Float>(1, 1, 1, 0.68)
    static let ringBackColor = SIMD4<Float>(1, 1, 1, 0.22)
    static let ringMutedFrontColor = SIMD4<Float>(1, 1, 1, 0.26)
    static let ringMutedBackColor = SIMD4<Float>(1, 1, 1, 0.10)
    static let ringHoverFrontColor = SIMD4<Float>(1, 1, 1, 0.95)
    static let ringHoverBackColor = SIMD4<Float>(1, 1, 1, 0.36)
    static let ringActiveBackAlpha: Float = 0.45
    static let rimOpacity: Float = 0.35
    static let highContrastAlphaScale: Float = 1.4
    static let highContrastWidthPoints: Float = 0.5
    static let rotationHorizonOpacity: Float = 0.6
    static let handleSizePoints: Float = 9
    static let hitRadiusPoints: CGFloat = 22
    static let ringHitRadiusPoints: CGFloat = 12
    static let ringRadiusViewportFraction: CGFloat = 0.19
    static let ringMinimumRadiusPoints: CGFloat = 72
    static let ringMaximumRadiusPoints: CGFloat = 148
    static let gridFadeDelay: TimeInterval = 1
    static let gridFadeDuration = Theme.Motion.dissolveDuration

    @MainActor
    static var increasesContrast: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    static func lineWidthPoints(for tone: ViewerGuide.Tone, increasedContrast: Bool = false) -> Float {
        baseLineWidthPoints(for: tone) + (increasedContrast ? highContrastWidthPoints : 0)
    }

    private static func baseLineWidthPoints(for tone: ViewerGuide.Tone) -> Float {
        switch tone {
        case .line, .active, .handle: 1.25
        case .grid: 1
        case .ringFront: 1.5
        case .ringBack, .ringMutedBack: 1
        case .ringMutedFront, .ringHoverBack: 1.25
        case .ringHoverFront: 2
        case .ringActive: 2.25
        case .ringActiveBack: 1.5
        }
    }

    static func usesButtCaps(for tone: ViewerGuide.Tone) -> Bool {
        switch tone {
        case .line, .active, .handle: false
        case .grid, .ringFront, .ringBack, .ringMutedFront, .ringMutedBack,
             .ringHoverFront, .ringHoverBack, .ringActive, .ringActiveBack: true
        }
    }

    @MainActor
    static var stageAccentColor: SIMD4<Float> {
        var resolved = activeColor
        let appearance = Theme.stageAppearance ?? NSAppearance(named: .darkAqua)
        let resolve = {
            if let srgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                resolved = SIMD4<Float>(
                    Float(srgb.redComponent),
                    Float(srgb.greenComponent),
                    Float(srgb.blueComponent),
                    1
                )
            }
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(resolve)
        } else {
            resolve()
        }
        return resolved
    }
}
