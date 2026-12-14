import SwiftUI

@MainActor
final class GalleryState: ObservableObject {
    @Published var searchText = ""
    @Published private(set) var findRequest = 0
    @Published var renameRequest = 0

    func requestFind() {
        findRequest += 1
    }
}

struct GalleryOpenOrigin {
    var frame: CGRect
    var poster: CGImage?
}

struct GalleryActions {
    var willOpen: @MainActor (ProjectSummary, GalleryOpenOrigin?) -> Void = { _, _ in }
    var newSplat: @MainActor () -> Void = {}
    var addInputs: @MainActor (DropURLLoadBatch) -> Void = { _ in }
}
