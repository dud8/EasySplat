import MetalSplatter

enum ViewerStageKey: Equatable, Sendable {
    case renderMode(SplatRenderMode)
    case toggleCameras
    case toggleFrames
    case toggleFocus
    case toggleCropEditing
    case commit
    case previousCamera
    case nextCamera
    case toggleCompare
    case holdPhoto
    case cancel

    static let escapeKeyCode: UInt16 = 53
    static let spaceKeyCode: UInt16 = 49
    static let returnKeyCodes: Set<UInt16> = [36, 76]

    static func resolve(
        keyCode: UInt16,
        characters: String?,
        modifiers: ViewerKeyboardModifiers
    ) -> Self? {
        guard modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
        switch keyCode {
        case escapeKeyCode: return .cancel
        case spaceKeyCode: return modifiers.contains(.shift) ? nil : .holdPhoto
        case let code where returnKeyCodes.contains(code): return modifiers.contains(.shift) ? nil : .commit
        default: break
        }
        // AZERTY types the top-row digits with Shift
        if modifiers.contains(.shift) {
            guard let characters, characters.count == 1, ("1"..."5").contains(characters) else { return nil }
        }
        switch characters?.lowercased() {
        case "1": return .renderMode(.splat)
        case "2": return .renderMode(.albedo)
        case "3": return .renderMode(.ellipsoids)
        case "4": return .renderMode(.depth)
        case "5": return .renderMode(.points)
        case "c": return .toggleCameras
        case "v": return .toggleFrames
        case "b": return .toggleFocus
        case "k": return .toggleCropEditing
        case "[": return .previousCamera
        case "]": return .nextCamera
        case "\\": return .toggleCompare
        default: return nil
        }
    }

    var keyEquivalent: String? {
        switch self {
        case .renderMode(let mode): String(Self.modeOrder.firstIndex(of: mode).map { $0 + 1 } ?? 1)
        case .toggleCameras: "c"
        case .toggleFrames: "v"
        case .toggleFocus: "b"
        case .toggleCropEditing: "k"
        case .previousCamera: "["
        case .nextCamera: "]"
        case .toggleCompare: "\\"
        case .holdPhoto, .cancel, .commit: nil
        }
    }

    static let modeOrder: [SplatRenderMode] = [.splat, .albedo, .ellipsoids, .depth, .points]
}

enum ViewerKeyPhase: Equatable, Sendable {
    case down(isRepeat: Bool)
    case up
}

extension SplatRenderMode {
    var title: String {
        switch self {
        case .splat: "Splat"
        case .albedo: "Albedo"
        case .ellipsoids: "Ellipsoids"
        case .depth: "Depth"
        case .points: "Points"
        }
    }
}
