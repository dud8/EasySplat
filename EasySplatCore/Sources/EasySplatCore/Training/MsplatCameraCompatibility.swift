import Foundation

enum MsplatCameraCompatibility {
    enum Error: Swift.Error {
        case invalidCameraModel
    }

    static func preparationKind(
        modelDirectory: URL, recorded: MsplatDatasetPreparationKind?
    ) throws -> MsplatDatasetPreparationKind {
        let camerasURL = modelDirectory.appendingPathComponent("cameras.txt")
        let values = try camerasURL.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let fileSize = values.fileSize,
              fileSize > 0,
              fileSize <= 1_048_576 else {
            throw Error.invalidCameraModel
        }

        let contents = try String(contentsOf: camerasURL, encoding: .utf8)
        var foundCamera = false
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 5 else { throw Error.invalidCameraModel }
            foundCamera = true
            let model = String(fields[1])
            let parameters = fields.dropFirst(4).compactMap { Double($0) }
            guard parameters.count == fields.count - 4,
                  parameters.allSatisfy(\.isFinite) else {
                throw Error.invalidCameraModel
            }
            let distortionParameters: ArraySlice<Double>
            switch model {
            case "SIMPLE_PINHOLE" where parameters.count == 3,
                 "PINHOLE" where parameters.count == 4:
                distortionParameters = []
            case "SIMPLE_RADIAL" where parameters.count == 4:
                distortionParameters = parameters[3...]
            case "RADIAL" where parameters.count == 5:
                distortionParameters = parameters[3...]
            case "OPENCV" where parameters.count == 8:
                distortionParameters = parameters[4...]
            default:
                return .undistorted
            }
            // Correct once so training and photo comparison use the same pixels.
            // Older direct datasets left subpixel corrections to the trainer.
            if recorded != .direct, distortionParameters.contains(where: { $0 != 0 }) {
                return .undistorted
            }
            guard distortionParameters.contains(where: { abs($0) > 1e-12 }) else { continue }
            guard let width = Double(fields[2]), let height = Double(fields[3]),
                  width > 0, height > 0 else {
                throw Error.invalidCameraModel
            }
            let displacement = maximumDisplacementPixels(
                model: model,
                width: width,
                height: height,
                parameters: parameters
            )
            if !displacement.isFinite || displacement > negligibleDisplacementPixels {
                return .undistorted
            }
        }
        guard foundCamera else { throw Error.invalidCameraModel }
        return .direct
    }

    static let negligibleDisplacementPixels = 1.0

    static func maximumDisplacementPixels(
        model: String,
        width: Double,
        height: Double,
        parameters: [Double]
    ) -> Double {
        let fx: Double, fy: Double, cx: Double, cy: Double
        var k1 = 0.0, k2 = 0.0, p1 = 0.0, p2 = 0.0
        switch model {
        case "SIMPLE_RADIAL" where parameters.count >= 4:
            fx = parameters[0]; fy = parameters[0]
            cx = parameters[1]; cy = parameters[2]
            k1 = parameters[3]
        case "RADIAL" where parameters.count >= 5:
            fx = parameters[0]; fy = parameters[0]
            cx = parameters[1]; cy = parameters[2]
            k1 = parameters[3]; k2 = parameters[4]
        case "OPENCV" where parameters.count >= 8:
            fx = parameters[0]; fy = parameters[1]
            cx = parameters[2]; cy = parameters[3]
            k1 = parameters[4]; k2 = parameters[5]
            p1 = parameters[6]; p2 = parameters[7]
        default:
            return .infinity
        }
        guard fx > 0, fy > 0, fx.isFinite, fy.isFinite,
              cx.isFinite, cy.isFinite else { return .infinity }

        func displacement(atX u: Double, y v: Double) -> Double {
            let x = (u - cx) / fx
            let y = (v - cy) / fy
            let r2 = x * x + y * y
            let radial = k1 * r2 + k2 * r2 * r2
            let dx = x * radial + 2 * p1 * x * y + p2 * (r2 + 2 * x * x)
            let dy = y * radial + p1 * (r2 + 2 * y * y) + 2 * p2 * x * y
            return ((dx * fx) * (dx * fx) + (dy * fy) * (dy * fy)).squareRoot()
        }

        var worst = 0.0
        var sawNonFinite = false
        func consider(_ u: Double, _ v: Double) {
            let pixels = displacement(atX: u, y: v)
            if pixels.isFinite {
                worst = max(worst, pixels)
            } else {
                sawNonFinite = true
            }
        }

        let divisions = 64
        for i in 0...divisions {
            let u = width * Double(i) / Double(divisions)
            for j in 0...divisions {
                consider(u, height * Double(j) / Double(divisions))
            }
        }

        if k2 != 0 {
            let criticalR2 = -3 * k1 / (5 * k2)
            if criticalR2 > 0, criticalR2.isFinite {
                let r = criticalR2.squareRoot()
                let steps = 128
                for step in 0..<steps {
                    let theta = 2 * Double.pi * Double(step) / Double(steps)
                    let u = cx + r * fx * Foundation.cos(theta)
                    let v = cy + r * fy * Foundation.sin(theta)
                    guard u >= 0, u <= width, v >= 0, v <= height else { continue }
                    consider(u, v)
                }
            }
        }

        return sawNonFinite ? .infinity : worst
    }
}
