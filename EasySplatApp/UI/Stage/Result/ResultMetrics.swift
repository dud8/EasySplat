import CoreGraphics
import Foundation
import SwiftUI

extension Theme {
    enum Result {
        static let retrainSheetWidth: CGFloat = 380

        static let wipeHandleDiameter: CGFloat = 22
        static let wipeLineWidth: CGFloat = 1
        static let wipeHitWidth: CGFloat = 24
        static let wipeKeyboardStep: CGFloat = 0.05
        static let wipeEdgeOpacity: Double = 0.35
        static let wipeHandleEdgeWidth: CGFloat = 1
        // a photo shown at a new size waits this long after the canvas stops changing before it decodes again
        static let comparisonResizeSettle: Duration = .milliseconds(150)
        static let lockTravelGrace: Duration = .milliseconds(700)
    }
}
