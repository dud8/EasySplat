import EasySplatCore
import Foundation

struct RunSubstep: Equatable, Sendable {
    enum Kind: Equatable, Sendable, CaseIterable {
        case findingFeatures
        case pairingPhotos
        case matchingPhotos
        case placingCameras
        case adjustingCameras
        case checkingCameraSolve
        case checkingPhotos
        case preparingImages
        case startingTraining
        case checkingSplat
        case savingSplat
        case verifyingSplat

        var isKnownQuiet: Bool {
            switch self {
            case .adjustingCameras, .checkingCameraSolve, .checkingPhotos, .preparingImages,
                 .startingTraining, .checkingSplat, .savingSplat, .verifyingSplat:
                true
            case .findingFeatures, .pairingPhotos, .matchingPhotos, .placingCameras:
                false
            }
        }
    }

    struct Count: Equatable, Sendable {
        var done: Int
        var total: Int

        var fraction: Double { total > 0 ? min(max(Double(done) / Double(total), 0), 1) : 0 }
    }

    var kind: Kind
    var count: Count?

    var isKnownQuiet: Bool { kind.isKnownQuiet && count == nil }

    static func parse(stage: PipelineStage, message: String) -> RunSubstep? {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        func counted(_ kind: Kind) -> RunSubstep {
            RunSubstep(kind: kind, count: count(in: text))
        }
        switch stage {
        case .importInput, .extractFrames, .selectFrames, .done:
            return nil
        case .sfmFeatures:
            return text.hasPrefix("Finding features") ? counted(.findingFeatures) : nil
        case .sfmMatching:
            if text.hasPrefix("Matching views") { return counted(.matchingPhotos) }
            if text.hasPrefix("Finding revisited views") || text.hasPrefix("Planning") {
                return RunSubstep(kind: .pairingPhotos)
            }
            return nil
        case .sfmMapping:
            if text.hasPrefix("Adjusting cameras") { return RunSubstep(kind: .adjustingCameras) }
            if text.hasPrefix("Solving cameras (finalizing") { return RunSubstep(kind: .adjustingCameras) }
            if text.hasPrefix("Solving cameras") { return counted(.placingCameras) }
            if text.hasPrefix("Checking camera solve") || text.hasPrefix("Validating camera solve") {
                return RunSubstep(kind: .checkingCameraSolve)
            }
            return nil
        case .trainSplat:
            if text.hasPrefix("Training splat") { return nil }
            if text.hasPrefix("Checking photos") { return counted(.checkingPhotos) }
            if text.hasPrefix("Checking camera solve") { return RunSubstep(kind: .checkingCameraSolve) }
            if text.hasPrefix("Preparing corrected lens images") || text.hasPrefix("Preparing msplat dataset (images)") {
                return counted(.preparingImages)
            }
            if text.hasPrefix("Corrected lens images are ready") || text.hasPrefix("Preparing msplat dataset: ready") {
                return RunSubstep(kind: .preparingImages, count: Count(done: 1, total: 1))
            }
            if text.hasPrefix("Preparing msplat dataset") { return RunSubstep(kind: .preparingImages) }
            if text.hasPrefix("Training model with") { return RunSubstep(kind: .startingTraining) }
            if text.hasPrefix("Checking trained splat") { return RunSubstep(kind: .checkingSplat) }
            return nil
        case .exportSplat:
            return text.hasPrefix("Saving result") ? RunSubstep(kind: .savingSplat) : nil
        }
    }

    static func count(in text: String) -> Count? {
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            guard characters[index].isASCIIDigitCharacter else {
                index += 1
                continue
            }
            var end = index
            while end < characters.count, characters[end].isASCIIDigitCharacter || characters[end] == "," { end += 1 }
            if end < characters.count, characters[end] == "/" {
                var second = end + 1
                while second < characters.count, characters[second].isASCIIDigitCharacter || characters[second] == "," { second += 1 }
                let done = Int(String(characters[index..<end]).replacingOccurrences(of: ",", with: ""))
                let total = Int(String(characters[(end + 1)..<second]).replacingOccurrences(of: ",", with: ""))
                if let done, let total, total > 0 { return Count(done: done, total: total) }
            }
            index = end
        }
        return nil
    }
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
