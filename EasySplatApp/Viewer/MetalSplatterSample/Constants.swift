import Foundation
import SwiftUI

enum Constants {
    static let maxSimultaneousRenders = 3
#if !os(visionOS)
    static let fovy = Angle(degrees: 65)
#endif
    static let orbitSpeed: Float = 0.005
    static let flightSpeedPerSecond: Float = 0.45
    static let flightSlowMultiplier: Float = 0.2
    static let flightSprintMultiplier: Float = 3
    static let flightRampDuration: TimeInterval = 0.18
    static let flightRampMinimumScale: Float = 0.25
    // continuous frames run at a divisor of the display's refresh closest to these
    static let flightFramesPerSecond = 60
    static let constrainedFlightFramesPerSecond = 30
    static let maximumFlightFramesPerSecond = 240
    static let flightFrameTimeHeadroom = 1.25
    static let trainingPreviewFramesPerSecond = 12
    static let trainingPreviewInteractiveFramesPerSecond = 30
    static let trainingPreviewInteractionWindow: TimeInterval = 0.25
    // the preview never takes more than about a quarter of the GPU from the trainer
    static let trainingPreviewFrameTimeMultiple = 4.0

    // drawable pixel budgets; nil budget means native resolution at rest
    static let maximumDrawablePixels: CGFloat = 8_300_000
    static let maximumDrawableDimension: CGFloat = 16_384
    static let lowMemoryDrawablePixels: CGFloat = 5_000_000
    static let trainingPreviewDrawablePixels: CGFloat = 4_100_000
    static let constrainedDrawablePixelShare: CGFloat = 0.5
    static let interactionSettleDelay: TimeInterval = 0.15
    static let interactiveScales: [CGFloat] = [1, 0.75, 0.5]
    static let constrainedInteractiveScale: CGFloat = 0.75
    static let interactiveFrameBudgetShare = 0.7
    static let interactiveScaleStepUpFrames = 10
    static let gpuFrameTimeSmoothing = 0.2

    static let wheelPointsPerLine: CGFloat = 5
    static let wheelMaximumLinesPerEvent: CGFloat = 3

    static let renderFailureRetryInterval: TimeInterval = 1
    static let renderFailureRetryAttempts = 4
    static let renderFailuresBeforeNotice = 3
    // a view that gets no drawable retries on its own this many times, the gap doubling from the interval
    static let drawableRetryInterval: TimeInterval = 0.05
    static let drawableRetryAttempts = 4
}
