import SwiftUI

extension View {
    func galleryDropTarget(
        isTargeted: Binding<Bool>,
        onDrop: @escaping @MainActor @Sendable (DropURLLoadBatch) -> Void
    ) -> some View {
        fileDropTarget(
            isTargeted: isTargeted,
            outlineColor: .accentColor,
            onDropBatch: onDrop
        )
    }
}
