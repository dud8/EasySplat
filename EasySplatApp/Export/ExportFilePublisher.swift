import CryptoKit
import Darwin
import EasySplatCore
import Foundation

enum ExportPublicationError: LocalizedError, Equatable {
    case failed
    case conflict

    var errorDescription: String? {
        switch self {
        case .failed:
            CurrentSplatExportError.destinationPublicationFailed.errorDescription
        case .conflict:
            CurrentSplatExportError.destinationPublicationConflict.errorDescription
        }
    }
}

struct ExportWorkspace: Sendable {
    let directory: URL

    static func make(fileManager: FileManager = .default) throws -> ExportWorkspace {
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("EasySplat Export \(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return ExportWorkspace(directory: directory)
    }

    func file(named name: String) -> URL {
        directory.appendingPathComponent(name, isDirectory: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

enum ExportFilePublisher {
    static func publish(
        _ source: URL,
        to destination: URL,
        expecting destinationSnapshot: UserSelectedExportDestination? = nil,
        fileManager: FileManager = .default
    ) throws {
        do {
            let expectation = try destinationSnapshot ?? .capture(at: destination)
            let expected = try digest(of: source, cancellable: true)
            try expectation.publish(source, to: destination, fileManager: fileManager) { candidate in
                guard try digest(of: candidate, cancellable: true) == expected else {
                    throw ExportPublicationError.failed
                }
            }
        } catch ProjectArtifactError.publicationConflict {
            throw ExportPublicationError.conflict
        } catch is ProjectArtifactError {
            throw ExportPublicationError.failed
        }
    }

    static func digest(of url: URL, cancellable: Bool = false) throws -> String {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ExportPublicationError.failed }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size > 0 else { throw ExportPublicationError.failed }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var total = 0
        while true {
            if cancellable { try Task.checkCancellation() }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ExportPublicationError.failed }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            total += count
        }
        guard total == info.st_size else { throw ExportPublicationError.failed }
        return "\(total):" + SplatFilteredPlyExporter.hex(hasher.finalize())
    }
}
