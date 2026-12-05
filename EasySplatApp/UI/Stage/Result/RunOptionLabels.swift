import EasySplatCore

enum RunOptionLabels {
    private nonisolated static let minorWords: Set<String> = [
        "a", "an", "the", "and", "but", "or", "nor", "for", "so", "yet",
        "as", "at", "by", "in", "of", "off", "on", "out", "per", "to", "up", "via",
    ]

    nonisolated static func menuTitle(_ label: String) -> String {
        let words = label.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        return words.enumerated().map { index, word in
            let isEnd = index == 0 || index == words.count - 1
            guard isEnd || !minorWords.contains(word.lowercased()) else { return word.lowercased() }
            return word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    nonisolated static func capturePathLabel(_ path: CapturePath) -> String {
        switch path {
        case .automatic: "Automatic"
        case .orbit: "Around a subject"
        case .walkthrough: "Through a space"
        case .largeArea: "Across a large area"
        }
    }

    nonisolated static func detailLabel(_ detail: DetailProfile) -> String {
        switch detail {
        case .fast: "Draft"
        case .balanced: "Standard"
        case .highDetail: "High"
        }
    }

    nonisolated static func cameraLabel(_ camera: CameraGrouping) -> String {
        switch camera {
        case .automatic: "Automatic"
        case .sameCameraAndLens: "Single camera"
        case .mixedCamerasOrLenses: "Mixed cameras or lenses"
        }
    }

    nonisolated static func lensLabel(_ lens: LensProjection) -> String {
        switch lens {
        case .automatic: "Automatic"
        case .perspective: "Standard lens"
        case .fisheye: "Fisheye lens"
        }
    }

    nonisolated static func photoLabel(_ photos: PhotoSelection) -> String {
        switch photos {
        case .automatic: "Best subset"
        case .useAllValidPhotos: "Every valid photo"
        }
    }

    nonisolated static func orderLabel(_ order: InputOrdering) -> String {
        switch order {
        case .automatic: "Automatic"
        case .continuous: "In sequence"
        case .unordered: "Any order"
        }
    }

    nonisolated static func resourceLabel(_ resource: ResourcePolicy) -> String {
        switch resource {
        case .automatic: "Automatic"
        case .conserveMemory: "Conserve memory"
        case .maximumPerformance: "Maximum performance"
        }
    }
}
