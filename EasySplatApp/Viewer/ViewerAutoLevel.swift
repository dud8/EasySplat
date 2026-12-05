import Foundation
import simd

enum ViewerAutoLevel {
    static let maximumFlatness: Float = 0.3
    static let automaticFlatness: Float = 0.2
    static let minimumSpread: Float = 0.2
    static let maximumUpDisagreementDegrees: Float = 40
    static let alreadyLevelDegrees: Float = 1
    static let minimumCameraCount = 6

    static let huberCutoffDegrees: Float = 8
    static let minimumRightMiddleEigenvalue: Float = 0.03
    static let minimumRightEigengap: Float = 12
    static let automaticRightEigengap: Float = 20
    static let maximumMedianRollDegrees: Float = 10
    static let automaticMedianRollDegrees: Float = 6
    static let maximumP90RollDegrees: Float = 20
    static let automaticP90RollDegrees: Float = 15
    static let minimumSignAgreement: Float = 0.75
    static let automaticSignAgreement: Float = 0.85
    static let minimumMedianUpAgreement: Float = 0.20
    static let automaticMedianUpAgreement: Float = 0.25
    static let automaticMaximumPlaneDisagreementDegrees: Float = 20
    static let minimumUpConsensusConcentration: Float = 0.90
    static let maximumUpConsensusMedianSpreadDegrees: Float = 10
    static let maximumUpConsensusP90SpreadDegrees: Float = 20

    struct Plane: Equatable, Sendable {
        var normal: SIMD3<Float>
        var centroid: SIMD3<Float>
        var singularValues: SIMD3<Float>
        var isAutomaticEligible: Bool = false
        var flatness: Float { singularValues.y > 0 ? singularValues.z / singularValues.y : .infinity }
        var spread: Float { singularValues.x > 0 ? singularValues.y / singularValues.x : 0 }
    }

    enum Rejection: Error, Equatable, Sendable {
        case tooFewCameras
        case line
        case notFlat
        case disagreesWithCameras
    }

    struct Camera: Equatable, Sendable {
        var position: SIMD3<Float>
        var forward: SIMD3<Float>
        var up: SIMD3<Float>
    }

    enum Outcome: Equatable, Sendable {
        case level(ViewerLevel, correctionDegrees: Float)
        case alreadyLevel(correctionDegrees: Float)
        case outOfRange(pitchDegrees: Float, rollDegrees: Float)
        case rejected(Rejection)

        var level: ViewerLevel? {
            if case .level(let level, _) = self { return level }
            return nil
        }
    }

    static func plane(_ cameras: [Camera]) -> Result<Plane, Rejection> {
        let usable = cameras.compactMap { camera -> Camera? in
            guard finite(camera.position), finite(camera.forward), finite(camera.up) else { return nil }
            let forwardLenSq = simd_length_squared(camera.forward)
            let upLenSq = simd_length_squared(camera.up)
            guard forwardLenSq.isFinite, forwardLenSq > 1e-12,
                  upLenSq.isFinite, upLenSq > 1e-12 else { return nil }
            let forward = camera.forward / sqrt(forwardLenSq)
            let up = camera.up / sqrt(upLenSq)
            guard simd_length_squared(simd_cross(forward, up)) > 1e-8 else { return nil }
            return Camera(position: camera.position, forward: forward, up: up)
        }
        guard usable.count >= minimumCameraCount else { return .failure(.tooFewCameras) }

        let trajectory = fit(usable)
        let centroid = trajectory?.centroid
            ?? SIMD3<Float>(usable.reduce(SIMD3<Double>.zero) { $0 + SIMD3<Double>($1.position) } / Double(usable.count))
        let singularValues = trajectory?.singularValues ?? .zero
        let hasFlatTrajectory = trajectory.map {
            $0.spread >= minimumSpread && $0.flatness < maximumFlatness
        } ?? false

        let rights = usable.map { simd_normalize(simd_cross(SIMD3<Double>($0.forward), SIMD3<Double>($0.up))) }
        let ups = usable.map { simd_normalize(SIMD3<Double>($0.up)) }

        if let rightEstimate = robustRightNullspace(rights: rights, ups: ups) {
            let axisPasses = rightEstimate.middleEigenvalue >= Double(minimumRightMiddleEigenvalue)
                && rightEstimate.eigengap >= Double(minimumRightEigengap)
                && rightEstimate.medianResidualDegrees <= Double(maximumMedianRollDegrees)
                && rightEstimate.p90ResidualDegrees <= Double(maximumP90RollDegrees)
            let signPasses = rightEstimate.signAgreement >= Double(minimumSignAgreement)
                && rightEstimate.medianAbsUpAgreement >= Double(minimumMedianUpAgreement)

            if axisPasses && signPasses {
                let normal = SIMD3<Float>(rightEstimate.signedAxis)
                let flatPlaneConflicts: Bool = {
                    guard let trajectory,
                          trajectory.spread >= minimumSpread,
                          trajectory.flatness < automaticFlatness else { return false }
                    let acute = acos(min(1, abs(simd_dot(normal, trajectory.normal)))) * 180 / .pi
                    return acute > automaticMaximumPlaneDisagreementDegrees
                }()
                let automatic = rightEstimate.eigengap >= Double(automaticRightEigengap)
                    && rightEstimate.medianResidualDegrees <= Double(automaticMedianRollDegrees)
                    && rightEstimate.p90ResidualDegrees <= Double(automaticP90RollDegrees)
                    && rightEstimate.signAgreement >= Double(automaticSignAgreement)
                    && rightEstimate.medianAbsUpAgreement >= Double(automaticMedianUpAgreement)
                    && !flatPlaneConflicts
                return .success(Plane(
                    normal: normal,
                    centroid: centroid,
                    singularValues: singularValues,
                    isAutomaticEligible: automatic
                ))
            }

            if hasFlatTrajectory, let trajectory {
                let meanUp = ups.reduce(.zero, +) / Double(ups.count)
                let meanLength = simd_length(meanUp)
                if meanLength > 0,
                   simd_dot(SIMD3<Double>(trajectory.normal), meanUp / meanLength)
                    >= cos(Double(maximumUpDisagreementDegrees) * .pi / 180) {
                    let orbit = SplatCaptureClassifier.classify(
                        cameras: usable.map { SplatCaptureClassifier.Camera(position: $0.position, forward: $0.forward) },
                        up: trajectory.normal
                    )
                    if orbit.geometry.isInwardOrbit {
                        return .success(Plane(
                            normal: trajectory.normal,
                            centroid: trajectory.centroid,
                            singularValues: trajectory.singularValues,
                            isAutomaticEligible: trajectory.flatness < automaticFlatness
                        ))
                    }
                }
            }

            let rightCollinear = rightEstimate.middleEigenvalue < Double(minimumRightMiddleEigenvalue)
                || rightEstimate.eigengap < Double(minimumRightEigengap)
            if rightCollinear, let consensus = upConsensus(ups: ups) {
                return .success(Plane(
                    normal: SIMD3<Float>(consensus),
                    centroid: centroid,
                    singularValues: singularValues,
                    isAutomaticEligible: false
                ))
            }
        }

        return .failure(.disagreesWithCameras)
    }

    static func fit(_ cameras: [Camera]) -> Plane? {
        guard !cameras.isEmpty else { return nil }
        let centroid = cameras.reduce(SIMD3<Double>.zero) { $0 + SIMD3<Double>($1.position) } / Double(cameras.count)
        var covariance = simd_double3x3()
        for camera in cameras {
            let d = SIMD3<Double>(camera.position) - centroid
            covariance += simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
        }
        covariance = covariance * (1 / Double(cameras.count))
        let (values, vectors) = symmetricEigen(covariance)
        let singular = SIMD3<Float>(values.map { Float(max($0, 0).squareRoot()) })
        guard singular.x > 0, singular.x.isFinite else { return nil }
        var normal = SIMD3<Float>(vectors.2)
        let meanUp = cameras.map { simd_normalize($0.up) }.reduce(.zero, +)
        if simd_dot(normal, meanUp) < 0 { normal = -normal }
        return Plane(normal: simd_normalize(normal), centroid: SIMD3<Float>(centroid), singularValues: singular)
    }

    static func tilt(bringing normal: SIMD3<Float>, upWithHeading heading: SIMD3<Float>) -> (pitch: Float, roll: Float) {
        let up = SIMD3<Float>(0, 1, 0)
        let flat = SIMD3<Float>(heading.x, 0, heading.z)
        let flatLengthSquared = simd_length_squared(flat)
        let horizontalHeading = flatLengthSquared.isFinite && flatLengthSquared > 1e-12
            ? flat / sqrt(flatLengthSquared)
            : SIMD3<Float>(0, 0, -1)
        let right = simd_normalize(simd_cross(horizontalHeading, up))
        let n = simd_normalize(normal)
        let a = simd_dot(n, right)
        let b = simd_dot(n, horizontalHeading)
        let c = simd_dot(n, up)
        let d = hypot(b, c)
        let negA: Float = a == 0 ? 0 : -a
        let pitchRadians: Float
        let rollRadians: Float
        if c >= 0 {
            pitchRadians = atan2(b, c)
            rollRadians = atan2(negA, d)
        } else {
            pitchRadians = atan2(-b, -c)
            rollRadians = atan2(negA, -d)
        }
        let pitch = pitchRadians * 180 / .pi
        let roll = rollRadians * 180 / .pi
        return (pitch == 0 ? 0 : pitch, roll == 0 ? 0 : roll)
    }

    static func residualDegrees(of normal: SIMD3<Float>, under level: ViewerLevel, heading: SIMD3<Float>) -> Float {
        let rotation = SplatLevelingMath.rotation(
            pitchDegrees: level.pitchDegrees,
            rollDegrees: level.rollDegrees,
            yawDegrees: level.yawDegrees,
            heading: heading
        )
        let leveled = simd_normalize(rotation.act(normal))
        return acos(max(-1, min(1, leveled.y))) * 180 / .pi
    }

    static func outcome(
        plane fit: Result<Plane, Rejection>,
        flip _: simd_quatf,
        heading: SIMD3<Float>,
        current: ViewerLevel
    ) -> Outcome {
        let plane: Plane
        switch fit {
        case .failure(let rejection): return .rejected(rejection)
        case .success(let fitted): plane = fitted
        }
        let normal = plane.normal
        let correction = residualDegrees(of: normal, under: current, heading: heading)
        guard correction >= alreadyLevelDegrees else { return .alreadyLevel(correctionDegrees: correction) }
        let tilt = tilt(bringing: normal, upWithHeading: heading)
        let limit = SplatLevelingMath.limitDegrees
        guard abs(tilt.pitch) <= limit, abs(tilt.roll) <= limit else {
            return .outOfRange(pitchDegrees: tilt.pitch, rollDegrees: tilt.roll)
        }
        let level = ViewerLevel(
            pitchDegrees: SplatLevelingMath.stepped(tilt.pitch),
            rollDegrees: SplatLevelingMath.stepped(tilt.roll),
            yawDegrees: current.yawDegrees
        )
        return .level(level, correctionDegrees: correction)
    }

    static func appliesAutomatically(_ outcome: Outcome, plane: Result<Plane, Rejection>) -> Bool {
        guard case .level = outcome, case .success(let estimate) = plane else { return false }
        return estimate.isAutomaticEligible
    }

    static func cameras(_ overlay: [ViewerOverlayCamera]) -> [Camera] {
        overlay.map { Camera(position: $0.position, forward: $0.forward, up: -$0.imageDown) }
    }

    private struct RightNullspaceEstimate {
        var signedAxis: SIMD3<Double>
        var middleEigenvalue: Double
        var smallestEigenvalue: Double
        var eigengap: Double
        var medianResidualDegrees: Double
        var p90ResidualDegrees: Double
        var signAgreement: Double
        var medianAbsUpAgreement: Double
    }

    private static func robustRightNullspace(
        rights: [SIMD3<Double>],
        ups: [SIMD3<Double>]
    ) -> RightNullspaceEstimate? {
        guard rights.count == ups.count, !rights.isEmpty else { return nil }
        let huberCutoff = Double(huberCutoffDegrees) * .pi / 180
        var weights = Array(repeating: 1.0, count: rights.count)
        guard var scatter = weightedSmallestEigenvector(vectors: rights, weights: weights) else { return nil }
        for _ in 0..<3 {
            for index in rights.indices {
                let residual = asin(min(1, abs(simd_dot(rights[index], scatter.axis))))
                weights[index] = residual <= huberCutoff ? 1 : huberCutoff / max(residual, 1e-15)
            }
            guard let next = weightedSmallestEigenvector(vectors: rights, weights: weights) else { return nil }
            scatter = next
        }
        let residuals = rights.map { asin(min(1, abs(simd_dot($0, scatter.axis)))) * 180 / .pi }
        let dots = ups.map { simd_dot($0, scatter.axis) }
        let positives = dots.filter { $0 > 0 }.count
        let negatives = dots.filter { $0 < 0 }.count
        let signedAxis = negatives > positives ? -scatter.axis : scatter.axis
        let signAgreement = Double(max(positives, negatives)) / Double(dots.count)
        let medianAbsUp = percentile(dots.map(abs), fraction: 0.5)
        return RightNullspaceEstimate(
            signedAxis: simd_normalize(signedAxis),
            middleEigenvalue: scatter.middleEigenvalue,
            smallestEigenvalue: scatter.smallestEigenvalue,
            eigengap: scatter.middleEigenvalue / max(scatter.smallestEigenvalue, 1e-9),
            medianResidualDegrees: percentile(residuals, fraction: 0.5),
            p90ResidualDegrees: percentile(residuals, fraction: 0.9),
            signAgreement: signAgreement,
            medianAbsUpAgreement: medianAbsUp
        )
    }

    private static func weightedSmallestEigenvector(
        vectors: [SIMD3<Double>],
        weights: [Double]
    ) -> (axis: SIMD3<Double>, middleEigenvalue: Double, smallestEigenvalue: Double)? {
        var scatter = simd_double3x3()
        var totalWeight = 0.0
        for index in vectors.indices where weights[index] > 0 {
            let v = vectors[index]
            let w = weights[index]
            totalWeight += w
            scatter += simd_double3x3(columns: (v * (w * v.x), v * (w * v.y), v * (w * v.z)))
        }
        guard totalWeight.isFinite, totalWeight > 0 else { return nil }
        scatter = scatter * (1 / totalWeight)
        let (values, eigenvectors) = symmetricEigen(scatter)
        let e0 = max(0, values[0])
        let e1 = max(0, values[1])
        let e2 = max(0, values[2])
        let trace = e0 + e1 + e2
        guard trace.isFinite, trace > 1e-15 else { return nil }
        let axis = simd_normalize(eigenvectors.2)
        guard axis.x.isFinite, axis.y.isFinite, axis.z.isFinite else { return nil }
        return (axis, e1 / trace, e2 / trace)
    }

    private static func upConsensus(ups: [SIMD3<Double>]) -> SIMD3<Double>? {
        guard !ups.isEmpty else { return nil }
        let mean = ups.reduce(.zero, +) / Double(ups.count)
        let concentration = simd_length(mean)
        guard concentration.isFinite, concentration >= Double(minimumUpConsensusConcentration) else { return nil }
        let axis = mean / concentration
        let spreads = ups.map { acos(max(-1, min(1, simd_dot($0, axis)))) * 180 / .pi }
        guard percentile(spreads, fraction: 0.5) <= Double(maximumUpConsensusMedianSpreadDegrees),
              percentile(spreads, fraction: 0.9) <= Double(maximumUpConsensusP90SpreadDegrees) else {
            return nil
        }
        return axis
    }

    private static func percentile(_ values: [Double], fraction: Double) -> Double {
        guard !values.isEmpty else { return .infinity }
        let sorted = values.sorted()
        let rank = max(1, Int(ceil(fraction * Double(sorted.count))))
        return sorted[min(sorted.count - 1, rank - 1)]
    }

    static func symmetricEigen(
        _ matrix: simd_double3x3
    ) -> (values: [Double], vectors: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)) {
        var a = matrix
        var v = matrix_identity_double3x3
        for _ in 0..<32 {
            let off = abs(a[1][0]) + abs(a[2][0]) + abs(a[2][1])
            if off < 1e-18 { break }
            for (p, q) in [(0, 1), (0, 2), (1, 2)] {
                let apq = a[q][p]
                guard abs(apq) > 1e-30 else { continue }
                let theta = (a[q][q] - a[p][p]) / (2 * apq)
                let t = (theta >= 0 ? 1 : -1) / (abs(theta) + (theta * theta + 1).squareRoot())
                let c = 1 / (t * t + 1).squareRoot()
                let s = t * c
                var rotation = matrix_identity_double3x3
                rotation[p][p] = c
                rotation[q][q] = c
                rotation[q][p] = s
                rotation[p][q] = -s
                a = rotation.transpose * a * rotation
                v = v * rotation
            }
        }
        let order = [0, 1, 2].sorted { a[$0][$0] > a[$1][$1] }
        let values = order.map { a[$0][$0] }
        let vectors = order.map { simd_normalize(v[$0]) }
        return (values, (vectors[0], vectors[1], vectors[2]))
    }

    private static func finite(_ v: SIMD3<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }
}
