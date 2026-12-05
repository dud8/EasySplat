import EasySplatCore

extension DatasetKind {
    var displayName: String {
        switch self {
        case .colmap:
            return "COLMAP project"
        case .nerfstudio:
            return "Nerfstudio dataset"
        case .polycam:
            return "Polycam export"
        }
    }
}
