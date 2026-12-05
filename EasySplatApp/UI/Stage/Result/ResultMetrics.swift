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
        static let lockTravelGrace: Duration = .milliseconds(700)
    }
}
