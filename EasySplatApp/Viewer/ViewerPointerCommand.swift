enum ViewerDragMode: Equatable {
    case orbit
    case pan
    case freeLook
}

enum ViewerPointerCommand {
    static let secondaryButtonDragMode = ViewerDragMode.freeLook
    static let middleButtonDragMode = ViewerDragMode.pan

    static func dragMode(forPrimaryButtonWith modifiers: ViewerKeyboardModifiers) -> ViewerDragMode {
        if modifiers.contains(.control) { return .freeLook }
        if modifiers.contains(.option) { return .pan }
        return .orbit
    }
}
