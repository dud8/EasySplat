import EasySplatCore
import Foundation

struct PendingDataset: Equatable {
    let kind: DatasetKind
    let selectedURL: URL
    let resolvedRoot: URL
    let isZip: Bool
    var imageCount: Int?

    var inputSource: DatasetInputSource {
        isZip
            ? .zip(selectedURL)
            : .directory(selectedURL: selectedURL, resolvedRoot: resolvedRoot)
    }
}
