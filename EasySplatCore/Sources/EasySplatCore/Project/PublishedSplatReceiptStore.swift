import Darwin
import Foundation

package enum PublishedSplatReceiptStoreError: Error, Equatable {
    case missing
    case unsafePath
    case unsafeFile
    case unreadableFile
    case unstableFile
    case tooLarge
    case malformed
    case unsupportedSchemaVersion(Int)
    case invalidReceipt
}

package enum PublishedSplatReceiptStore {
    package static let maximumBytes = 1_048_576

    package static func encode(_ receipt: PublishedSplatReceipt) throws -> Data {
        try validate(receipt)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(try wireDateString(date))
        }
        let data: Data
        do {
            data = try encoder.encode(receipt)
        } catch {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw PublishedSplatReceiptStoreError.tooLarge
        }
        return data
    }

    package static func decode(_ data: Data) throws -> PublishedSplatReceipt {
        guard !data.isEmpty else {
            throw PublishedSplatReceiptStoreError.malformed
        }
        guard data.count <= maximumBytes else {
            throw PublishedSplatReceiptStoreError.tooLarge
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            return try wireDate(try container.decode(String.self))
        }
        let receipt: PublishedSplatReceipt
        do {
            receipt = try decoder.decode(PublishedSplatReceipt.self, from: data)
        } catch let error as PublishedSplatReceiptStoreError {
            throw error
        } catch {
            if let envelope = try? decoder.decode(SchemaEnvelope.self, from: data),
               envelope.schemaVersion != PublishedSplatReceipt.currentSchemaVersion {
                throw PublishedSplatReceiptStoreError.unsupportedSchemaVersion(envelope.schemaVersion)
            }
            throw PublishedSplatReceiptStoreError.malformed
        }
        guard receipt.schemaVersion == PublishedSplatReceipt.currentSchemaVersion else {
            throw PublishedSplatReceiptStoreError.unsupportedSchemaVersion(receipt.schemaVersion)
        }
        try validate(receipt)
        return receipt
    }

    package static func load(projectPaths: ProjectPaths) throws -> PublishedSplatReceipt {
        do {
            _ = try projectPaths.validateReservedProjectPath(
                projectPaths.outputSplatReceiptURL,
                relativePath: "Output/splat_receipt.json"
            )
        } catch is ProjectPathError {
            throw PublishedSplatReceiptStoreError.unsafePath
        } catch {
            throw PublishedSplatReceiptStoreError.unreadableFile
        }
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(
                at: projectPaths.outputSplatReceiptURL,
                maximumBytes: maximumBytes
            )
        } catch {
            if BoundedFileReader.isMissingFileError(error) {
                throw PublishedSplatReceiptStoreError.missing
            }
            var st = stat()
            if Darwin.lstat(projectPaths.outputSplatReceiptURL.path, &st) == 0,
               (st.st_mode & S_IFMT) == S_IFREG,
               st.st_size > off_t(maximumBytes) {
                throw PublishedSplatReceiptStoreError.tooLarge
            }
            if BoundedFileReader.isSettledReadFailure(error) {
                throw PublishedSplatReceiptStoreError.unsafeFile
            }
            throw PublishedSplatReceiptStoreError.unreadableFile
        }
        return try decode(data)
    }
}

private extension PublishedSplatReceiptStore {
    struct SchemaEnvelope: Decodable {
        let schemaVersion: Int
    }

    static let zeroUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    static let v1ResidualProvenance = "colmap-text-tracks-v1"
    static let supportedWireDateRange: Range<Date> = {
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX")
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let lo = cal.date(from: DateComponents(timeZone: cal.timeZone, year: 1, month: 1, day: 1))!
        let hi = cal.date(from: DateComponents(timeZone: cal.timeZone, year: 10_000, month: 1, day: 1))!
        return lo..<hi
    }()

    static func wireDateString(_ date: Date) throws -> String {
        // Keep the fraction in Date's native epoch. Adding the Unix offset first can lose a bit.
        let interval = date.timeIntervalSinceReferenceDate
        guard interval.isFinite, supportedWireDateRange.contains(date) else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }
        var wholeSeconds = floor(interval)
        var nanoseconds = Int(((interval - wholeSeconds) * 1_000_000_000).rounded())
        if nanoseconds == 1_000_000_000 {
            wholeSeconds += 1
            nanoseconds = 0
        }
        let wholeDate = Date(timeIntervalSinceReferenceDate: wholeSeconds)
        guard nanoseconds >= 0, nanoseconds < 1_000_000_000,
              supportedWireDateRange.contains(wholeDate) else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }
        let prefix = wireDateFormatterLock.withLock {
            wireDateFormatter.string(from: wholeDate)
        }
        return nanoseconds == 0
            ? prefix + "Z"
            : prefix + "." + String(format: "%09d", nanoseconds) + "Z"
    }

    static func wireDate(_ value: String) throws -> Date {
        guard value.hasSuffix("Z") else {
            throw PublishedSplatReceiptStoreError.malformed
        }
        let body = String(value.dropLast())
        let pieces = body.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 1 || pieces.count == 2 else {
            throw PublishedSplatReceiptStoreError.malformed
        }
        guard let whole = wireDateFormatterLock.withLock({
            wireDateFormatter.date(from: String(pieces[0]))
        }),
              supportedWireDateRange.contains(whole) else {
            throw PublishedSplatReceiptStoreError.malformed
        }
        if pieces.count == 1 { return whole }
        let fraction = String(pieces[1])
        guard fraction.count == 9,
              fraction.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let nanoseconds = Int(fraction) else {
            throw PublishedSplatReceiptStoreError.malformed
        }
        let date = whole.addingTimeInterval(Double(nanoseconds) / 1_000_000_000)
        guard supportedWireDateRange.contains(date) else {
            throw PublishedSplatReceiptStoreError.malformed
        }
        return date
    }

    static let wireDateFormatterLock = NSLock()
    static let wireDateFormatter: DateFormatter = makeWireDateFormatter()

    static func makeWireDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.isLenient = false
        return formatter
    }

    static func validate(_ receipt: PublishedSplatReceipt) throws {
        guard receipt.schemaVersion == PublishedSplatReceipt.currentSchemaVersion else {
            throw PublishedSplatReceiptStoreError.unsupportedSchemaVersion(receipt.schemaVersion)
        }
        guard receipt.publicationID != zeroUUID,
              receipt.projectID != zeroUUID,
              supportedWireDateRange.contains(receipt.publishedAt),
              receipt.outputPath == PublishedSplatReceipt.canonicalOutputPath else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }

        let output = receipt.outputEvidence
        guard output.byteCount > 0,
              output.byteCount <= UInt64(Int64.max),
              let gaussianCount = UInt64(exactly: output.vertexCount),
              gaussianCount > 0,
              gaussianCount <= output.byteCount,
              ["ascii", "binary_little_endian", "binary_big_endian"].contains(output.format),
              isSHA256(output.sha256),
              output.sceneBounds.isValid else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }
        guard isSHA256(receipt.lineage.trainingManifestSHA256),
              isSHA256(receipt.lineage.trainingInputDigest),
              isSHA256(receipt.lineage.trainingGeometryDigest) else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }

        let presentation = receipt.presentation
        let plan = presentation.resolvedRunPlan
        do { try plan.validate() } catch { throw PublishedSplatReceiptStoreError.invalidReceipt }
        guard validText(plan.modelIdentifier),
              ["constrained", "standard", "performance"].contains(plan.memoryTier),
              plan.chunkSize >= 0,
              plan.geometryProcessResolution >= 0,
              plan.analysisFrameRate >= 0,
              plan.keyframeBudget > 0,
              plan.maximumImageDimension > 0,
              plan.colmapMaximumImageDimension > 0,
              plan.colmapMaximumImageDimension <= plan.maximumImageDimension,
              plan.refinementIterationLimit > 0,
              plan.trainerIterationLimit > 0,
              plan.plateauWindow > 0,
              plan.plateauWindow <= plan.trainerIterationLimit,
              plan.trainerMemoryBudgetBytes > 0,
              plan.colmapMaximumFeatureCount > 0,
              plan.colmapMaximumMatchCount > 0,
              Set(plan.requiredToolchainCapabilities).count == plan.requiredToolchainCapabilities.count,
              presentation.autoTunerSnapshot == PublishedAutoTunerSnapshot(resolvedRunPlan: plan) else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }

        let reconstruction = presentation.reconstruction
        guard reconstruction.totalViewCount > 0,
              reconstruction.registeredViewCount > 0,
              reconstruction.registeredViewCount <= reconstruction.totalViewCount,
              reconstruction.totalViewCount <= plan.keyframeBudget,
              reconstruction.pointCount > 0,
              reconstruction.observationCount >= reconstruction.pointCount,
              reconstruction.medianPixelResidual.isFinite,
              reconstruction.medianPixelResidual >= 0,
              reconstruction.medianPixelResidual <= GeometryArtifactStore.maximumMedianPixelResidual,
              reconstruction.p90PixelResidual.isFinite,
              reconstruction.p90PixelResidual >= reconstruction.medianPixelResidual,
              reconstruction.p90PixelResidual <= GeometryArtifactStore.maximumP90PixelResidual,
              reconstruction.secondLargestModelRegisteredViewCount >= 0,
              reconstruction.secondLargestModelRegisteredViewCount <= reconstruction.totalViewCount,
              reconstruction.secondLargestModelRegisteredViewCount <= reconstruction.registeredViewCount,
              reconstruction.residualProvenance == v1ResidualProvenance,
              validText(reconstruction.solverVersion),
              validText(reconstruction.modelVersion),
              validText(reconstruction.cameraModel) else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }

        let orientation = presentation.orientation
        guard let direction = orientation.openingDirection,
              isUnitDirection(direction) else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }
        switch orientation.status {
        case .verified:
            guard !orientation.allowsViewOnlyUprightFlip else {
                throw PublishedSplatReceiptStoreError.invalidReceipt
            }
        case .axisAlignedSignUnverified, .unresolved:
            guard orientation.allowsViewOnlyUprightFlip else {
                throw PublishedSplatReceiptStoreError.invalidReceipt
            }
        }

        let presentationDuration = presentation.trainingDurationSeconds
            + (presentation.createToViewerReadySeconds ?? 0)
        guard validText(presentation.trainerVersion),
              validText(presentation.runtimeVersion),
              presentation.completedIteration > 0,
              presentation.completedIteration <= plan.trainerIterationLimit,
              presentation.trainingDurationSeconds.isFinite,
              presentation.trainingDurationSeconds >= 0,
              presentation.createToViewerReadySeconds.map({
                  $0.isFinite && $0 >= presentation.trainingDurationSeconds
              }) ?? true,
              presentationDuration.isFinite else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }

        var seenStages = Set<PipelineStage>()
        var aggregateDuration = 0.0
        var trainSplatDuration: Double?
        let publishedAt = receipt.publishedAt.timeIntervalSinceReferenceDate
        for timing in presentation.stageTimings {
            let startedAt = timing.startedAt.timeIntervalSinceReferenceDate
            let endedAt = startedAt + timing.durationSeconds
            aggregateDuration += timing.durationSeconds
            let tol = max(publishedAt.ulp, startedAt.ulp, endedAt.ulp) * 2
            guard seenStages.insert(timing.stage).inserted,
                  supportedWireDateRange.contains(timing.startedAt),
                  startedAt.isFinite,
                  startedAt <= publishedAt + tol,
                  timing.durationSeconds.isFinite,
                  timing.durationSeconds >= 0,
                  endedAt.isFinite,
                  endedAt <= publishedAt + tol,
                  aggregateDuration.isFinite else {
                throw PublishedSplatReceiptStoreError.invalidReceipt
            }
            if timing.stage == .trainSplat {
                trainSplatDuration = timing.durationSeconds
            }
        }
        guard let trainSplatDuration,
              presentation.createToViewerReadySeconds.map({ $0 >= aggregateDuration }) ?? true,
              trainSplatDuration >= presentation.trainingDurationSeconds,
              (aggregateDuration + presentationDuration).isFinite else {
            throw PublishedSplatReceiptStoreError.invalidReceipt
        }
    }

    static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
        }
    }

    static func validText(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed == value
            && value.utf8.count <= 512
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func isUnitDirection(_ direction: CanonicalDirection) -> Bool {
        let values = [direction.x, direction.y, direction.z]
        guard values.allSatisfy(\.isFinite) else { return false }
        let sq = values.reduce(0) { $0 + $1 * $1 }
        return abs(sq - 1) <= 1e-6
    }
}
