import AppKit
import SwiftUI

enum Theme {
    static let cautionColor = NSColor(name: "Caution") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255, alpha: 1)
            : NSColor(srgbRed: 0xB4 / 255, green: 0x53 / 255, blue: 0x09 / 255, alpha: 1)
    }
    static let caution = Color(nsColor: cautionColor)

    // the system red is too light on a light window for small text; the stage is always dark
    static let failureColor = NSColor(name: "Failure") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .systemRed
            : NSColor(srgbRed: 0xC4 / 255, green: 0x1E / 255, blue: 0x16 / 255, alpha: 1)
    }
    static let failure = Color(nsColor: failureColor)

    static let focusRingWidth: CGFloat = 3
    static let focusRing = Color(nsColor: .keyboardFocusIndicatorColor)

    enum Spacing {
        static let tight: CGFloat = 4
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let large: CGFloat = 20
    }

    enum FontSize {
        static let caption: CGFloat = 11
        static let small: CGFloat = 12
        static let body: CGFloat = 13
        static let lede: CGFloat = 15
        static let title: CGFloat = 20
    }

    enum Radius {
        static let small: CGFloat = 3
        static let control: CGFloat = 6
        static let poster: CGFloat = 8
        static let large: CGFloat = 12
    }

    enum Stage {
        static let canvas = Color.black
        static let pane = Color(white: 0.085)
        static let table = Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255)
        static let bar = Color(red: 0x25 / 255, green: 0x25 / 255, blue: 0x27 / 255)
        static let placeholder = Color.white.opacity(0.06)
        static let inset: CGFloat = 12
    }

    enum StageBar {
        static let controlHeight: CGFloat = 24
        static let height = controlHeight + 2 * Stage.inset
        static let horizontalInset = Stage.inset
        static let spacing: CGFloat = 12
        static let background = Stage.bar
    }

    enum Sheet {
        static let margin: CGFloat = 20
        static let labelSpacing: CGFloat = 8
        static let rowSpacing: CGFloat = 12
        static let popUpWidth: CGFloat = 160
    }

    enum Inspector {
        static let minimumWidth: CGFloat = 264
        static let idealWidth: CGFloat = 276
        static let maximumWidth: CGFloat = 300
        static let padding: CGFloat = 16
        static let sectionGap: CGFloat = 14
        static let titleGap: CGFloat = 8
        static let rowSpacing: CGFloat = 8
        static let rowMinHeight: CGFloat = 22
        static let sliderGap: CGFloat = 2
        static let fieldWidth: CGFloat = 64
        static let fontSize = FontSize.small
    }

    enum Stroke {
        /// One device pixel.
        static func hairline(displayScale: CGFloat) -> CGFloat {
            1 / max(displayScale, 1)
        }
    }

    enum Strip {
        static let height: CGFloat = 84
        static let contactRowHeight: CGFloat = 62
        static let gap: CGFloat = 2
    }
}

struct DropOutline: View {
    let isShown: Bool
    let color: Color

    static let width: CGFloat = 1.5
    static let inset: CGFloat = 12

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
            .strokeBorder(color, lineWidth: Self.width)
            .padding(Self.inset)
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension View {
    @ViewBuilder
    func sheetPopUp() -> some View {
        let popUp = pickerStyle(.menu).labelsHidden()
        if #available(macOS 26.0, *) {
            popUp.buttonSizing(.flexible).frame(width: Theme.Sheet.popUpWidth)
        } else {
            popUp.frame(width: Theme.Sheet.popUpWidth)
        }
    }
}
