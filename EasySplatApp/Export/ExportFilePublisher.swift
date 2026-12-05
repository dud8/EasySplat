import CryptoKit
import Darwin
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

// NSSavePanel wont let you write a .tmp sibling in the sandbox, have to bounce thru
// .itemReplacementDirectory and swap from there
enum ExportFilePublisher {
    enum DestinationSnapshot: Equatable, Sendable {
        case absent
        case existing(device: dev_t, inode: ino_t, size: off_t, modified: timespec, changed: timespec)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.absent, .absent):
                return true
            case let (.existing(ld, li, ls, lm, lc), .existing(rd, ri, rs, rm, rc)):
                return ld == rd && li == ri && ls == rs
                    && lm.tv_sec == rm.tv_sec && lm.tv_nsec == rm.tv_nsec
                    && lc.tv_sec == rc.tv_sec && lc.tv_nsec == rc.tv_nsec
            default:
                return false
            }
        }

        static func capture(at url: URL) throws -> Self {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return .absent }
                throw ExportPublicationError.failed
            }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
                throw ExportPublicationError.conflict
            }
            return .existing(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                             modified: info.st_mtimespec, changed: info.st_ctimespec)
        }
    }

    static func publish(
        _ source: URL,
        to destination: URL,
        expecting destinationSnapshot: DestinationSnapshot? = nil,
        fileManager: FileManager = .default
    ) throws {
        let destinationSnapshot = try destinationSnapshot ?? .capture(at: destination)
        let expected = try digest(of: source)
        let staging: URL
        do {
            staging = try fileManager.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: destination,
                create: true
            )
        } catch {
            throw ExportPublicationError.failed
        }
        defer { try? fileManager.removeItem(at: staging) }
        let candidate = staging.appendingPathComponent(destination.lastPathComponent)
        do {
            try fileManager.copyItem(at: source, to: candidate)
        } catch {
            throw ExportPublicationError.failed
        }
        try Task.checkCancellation()

        guard try DestinationSnapshot.capture(at: destination) == destinationSnapshot else {
            throw ExportPublicationError.conflict
        }
        switch destinationSnapshot {
        case .existing:
            do {
                _ = try fileManager.replaceItemAt(destination, withItemAt: candidate)
            } catch {
                throw ExportPublicationError.failed
            }
        case .absent:
            do {
                try fileManager.moveItem(at: candidate, to: destination)
            } catch {
                throw ExportPublicationError.failed
            }
        }
        guard (try? digest(of: destination)) == expected else {
            throw ExportPublicationError.conflict
        }
    }

    static func digest(of url: URL) throws -> String {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ExportPublicationError.failed }
        defer { Darwin.close(descriptor) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var total = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ExportPublicationError.failed }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            total += count
        }
        return "\(total):" + SplatFilteredPlyExporter.hex(hasher.finalize())
    }
}
