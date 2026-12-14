import CryptoKit
import Darwin
import EasySplatCore
import Foundation

struct SplatPlyViewHint: Sendable, Equatable {
    let camera: ViewerOpeningCamera

    private static let marker = "comment easysplat_view_v1"
    private static let spzViewAttribute = "com.easysplat.view.v1"
    private static let maximumHeaderBytes = 64 * 1024
    private static let maximumHintBytes = 1024

    private enum HintError: Error {
        case invalidHeader
        case invalidHint
    }

    init(camera: ViewerOpeningCamera) {
        self.camera = camera
    }

    private func encodedCamera() throws -> Data? {
        let values = [camera.eye.x, camera.eye.y, camera.eye.z,
                      camera.forward.x, camera.forward.y, camera.forward.z,
                      camera.up.x, camera.up.y, camera.up.z, camera.verticalFOVRadians]
        var state = ViewerCameraState()
        guard values.allSatisfy(\.isFinite),
              state.applyOpeningCamera(camera, ifInteractionRevisionMatches: state.interactionRevision) else {
            return nil
        }
        return try JSONEncoder().encode(values)
    }

    func applying(to header: Data) throws -> Data {
        guard let data = try encodedCamera() else { return header }
        let hint = Self.marker + " " + data.base64EncodedString()
        guard hint.utf8.count <= Self.maximumHintBytes else { throw HintError.invalidHint }
        var lines = try Self.headerLines(header)
        lines.removeAll { $0 == Self.marker || $0.hasPrefix(Self.marker + " ") }
        lines.insert(hint, at: lines.count - 1)
        let result = Data((lines.joined(separator: "\n") + "\n").utf8)
        guard result.count <= Self.maximumHeaderBytes else { return header }
        return result
    }

    // Keep standard SPZ bytes readable by viewers that reject extensions.
    static func attachToSPZ(_ hint: Self?, at url: URL) {
        guard let file = try? openRegularFile(url) else { return }
        defer { try? file.close() }
        // replaceItemAt carries the destination's camera over if the new file lacks this attribute.
        let encoded = try? hint?.encodedCamera()
        let data = encoded.flatMap { $0.count <= maximumHintBytes ? $0 : nil } ?? Data()
        _ = data.withUnsafeBytes {
            fsetxattr(file.fileDescriptor, spzViewAttribute, $0.baseAddress, $0.count, 0, 0)
        }
    }

    private static func readCameraData(_ input: FileHandle, isSPZ: Bool) throws -> Data? {
        if isSPZ {
            var data = Data(count: maximumHintBytes)
            let size = data.withUnsafeMutableBytes {
                fgetxattr(input.fileDescriptor, spzViewAttribute, $0.baseAddress, $0.count, 0, 0)
            }
            guard size > 0, size <= data.count else { return nil }
            return data.prefix(size)
        }
        let header = try readHeader(input)
        let hints = try headerLines(header).filter { $0 == marker || $0.hasPrefix(marker + " ") }
        guard hints.count == 1, hints[0].utf8.count <= maximumHintBytes,
              hints[0].hasPrefix(marker + " ") else { return nil }
        return Data(base64Encoded: String(hints[0].dropFirst(marker.count + 1)))
    }

    static func read(from url: URL, bounds: ViewerSceneBounds, isSPZ: Bool = false) -> SplatPlyViewHint? {
        do {
            let input = try openRegularFile(url)
            defer { try? input.close() }
            guard let encoded = try readCameraData(input, isSPZ: isSPZ),
                  let values = try? JSONDecoder().decode([Float].self, from: encoded),
                  values.count == 10,
                  values.allSatisfy(\.isFinite) else { return nil }
            let hint = ViewerOpeningCamera(
                eye: SIMD3(values[0], values[1], values[2]),
                forward: SIMD3(values[3], values[4], values[5]),
                up: SIMD3(values[6], values[7], values[8]),
                verticalFOVRadians: values[9]
            )
            var state = ViewerCameraState(target: bounds.center, sceneRadius: bounds.radius)
            guard let camera = ViewerOpeningCamera(hint.storedView, bounds: bounds),
                  state.applyOpeningCamera(camera, ifInteractionRevisionMatches: state.interactionRevision) else {
                return nil
            }
            return SplatPlyViewHint(camera: camera)
        } catch {
            return nil
        }
    }

    @discardableResult
    static func publish(
        from source: URL,
        to destination: URL,
        expected: ExpectedPlyArtifactIdentity,
        viewHint: SplatPlyViewHint,
        destinationKind: PlyPublicationDestination = .userSelected,
        destinationExpectation: UserSelectedPlyDestinationExpectation? = nil
    ) throws -> ValidatedPlyArtifactEvidence {
        let publicationExpectation: UserSelectedPlyDestinationExpectation?
        if destinationKind == .userSelected {
            publicationExpectation = try destinationExpectation
                ?? ProjectArtifactValidator.captureUserSelectedPlyDestination(at: destination)
        } else {
            publicationExpectation = nil
        }
        if source.standardizedFileURL == destination.standardizedFileURL
            || source.resolvingSymlinksInPath().standardizedFileURL
                == destination.resolvingSymlinksInPath().standardizedFileURL {
            return try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination, expected: expected,
                destinationKind: destinationKind, destinationExpectation: publicationExpectation
            )
        }
        try Task.checkCancellation()
        let input = try openRegularFile(source)
        defer { try? input.close() }
        var pinnedSource = stat()
        guard fstat(input.fileDescriptor, &pinnedSource) == 0,
              pinnedSource.st_size >= 0,
              UInt64(pinnedSource.st_size) == expected.byteCount else {
            throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
        }
        if isSameFile(destination, as: pinnedSource) {
            return try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination, expected: expected,
                destinationKind: destinationKind, destinationExpectation: publicationExpectation
            )
        }

        let originalHeader: Data
        do {
            originalHeader = try readHeader(input)
        } catch HintError.invalidHeader {
            return try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination, expected: expected,
                destinationKind: destinationKind, destinationExpectation: publicationExpectation
            )
        }
        let header = try viewHint.applying(to: originalHeader)
        if header == originalHeader {
            return try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination, expected: expected,
                destinationKind: destinationKind, destinationExpectation: publicationExpectation
            )
        }

        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transformed = directory.appendingPathComponent("export.ply")
        guard FileManager.default.createFile(
            atPath: transformed.path, contents: nil, attributes: [.posixPermissions: 0o600]
        ) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: transformed)
        defer { try? output.close() }
        var digest = SHA256()
        var byteCount = UInt64(header.count)
        var originalDigest = SHA256()
        originalDigest.update(data: originalHeader)
        var originalByteCount = UInt64(originalHeader.count)
        try output.write(contentsOf: header)
        digest.update(data: header)
        while true {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty else { break }
            guard originalByteCount <= expected.byteCount,
                  UInt64(chunk.count) <= expected.byteCount - originalByteCount else {
                throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
            }
            try output.write(contentsOf: chunk)
            digest.update(data: chunk)
            byteCount += UInt64(chunk.count)
            originalDigest.update(data: chunk)
            originalByteCount += UInt64(chunk.count)
        }
        try output.close()
        var finalSource = stat()
        var namedSource = stat()
        guard fstat(input.fileDescriptor, &finalSource) == 0,
              Darwin.lstat(source.path, &namedSource) == 0,
              namedSource.st_dev == pinnedSource.st_dev, namedSource.st_ino == pinnedSource.st_ino,
              finalSource.st_dev == pinnedSource.st_dev, finalSource.st_ino == pinnedSource.st_ino,
              finalSource.st_mode == pinnedSource.st_mode, finalSource.st_size == pinnedSource.st_size,
              originalByteCount == expected.byteCount,
              originalDigest.finalize().map({ String(format: "%02x", $0) }).joined()
                == expected.sha256.lowercased() else {
            throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
        }
        let transformedIdentity = ExpectedPlyArtifactIdentity(
            byteCount: byteCount,
            vertexCount: expected.vertexCount,
            sha256: digest.finalize().map { String(format: "%02x", $0) }.joined()
        )
        try Task.checkCancellation()
        if isSameFile(destination, as: pinnedSource) {
            return try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination, expected: expected,
                destinationKind: destinationKind, destinationExpectation: publicationExpectation
            )
        }
        guard finalSource.st_mtimespec.tv_sec == pinnedSource.st_mtimespec.tv_sec,
              finalSource.st_mtimespec.tv_nsec == pinnedSource.st_mtimespec.tv_nsec,
              finalSource.st_ctimespec.tv_sec == pinnedSource.st_ctimespec.tv_sec,
              finalSource.st_ctimespec.tv_nsec == pinnedSource.st_ctimespec.tv_nsec else {
            throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
        }
        return try ProjectArtifactValidator.publishValidatedPly(
            from: transformed, to: destination, expected: transformedIdentity,
            destinationKind: destinationKind, destinationExpectation: publicationExpectation
        )
    }

    private static func isSameFile(_ destination: URL, as source: stat) -> Bool {
        var target = stat()
        return Darwin.fstatat(AT_FDCWD, destination.path, &target, 0) == 0
            && target.st_dev == source.st_dev && target.st_ino == source.st_ino
    }

    private static func openRegularFile(_ url: URL) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw HintError.invalidHeader
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func readHeader(_ input: FileHandle) throws -> Data {
        var data = Data()
        let endings = [Data("\nend_header\n".utf8), Data("\r\nend_header\r\n".utf8)]
        while data.count < maximumHeaderBytes {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: min(4096, maximumHeaderBytes - data.count)),
                  !chunk.isEmpty else { throw HintError.invalidHeader }
            data.append(chunk)
            if let end = endings.compactMap({ data.range(of: $0)?.upperBound }).min() {
                try input.seek(toOffset: UInt64(end))
                return Data(data[..<end])
            }
        }
        throw HintError.invalidHeader
    }

    private static func headerLines(_ header: Data) throws -> [String] {
        guard let text = String(data: header, encoding: .ascii) else { throw HintError.invalidHeader }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.first == "ply", lines.last == "end_header" else { throw HintError.invalidHeader }
        return lines
    }

    private static func makeTemporaryDirectory() throws -> URL {
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("EasySplatViewHint.XXXXXX").path.utf8CString)
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let pointer = buffer.baseAddress, mkdtemp(pointer) != nil else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
        }
    }
}
