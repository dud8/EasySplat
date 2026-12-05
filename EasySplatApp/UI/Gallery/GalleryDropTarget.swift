import SwiftUI

extension View {
    func galleryDropTarget(
        isTargeted: Binding<Bool>,
        onDrop: @escaping @MainActor ([URL]) -> Void
    ) -> some View {
        fileDropTarget(
            isTargeted: isTargeted,
            outlineColor: .accentColor,
            onDropBatch: { batch in onDrop(batch.urls) }
        )
    }
}
