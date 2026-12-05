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
    static let flightFramesPerSecond = 60
    static let idleFramesPerSecond = 24
    static let trainingPreviewFramesPerSecond = 12
}
