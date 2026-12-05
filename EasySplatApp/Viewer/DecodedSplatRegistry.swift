import Darwin
import Foundation
import MetalSplatter

struct SplatFileStamp: Sendable, Equatable, Hashable {
    var device: UInt64
    var inode: UInt64
    var byteCount: Int64
    var modifiedNanoseconds: Int64
    var changedNanoseconds: Int64

    init?(fileAt url: URL) {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        device = UInt64(status.st_dev)
        inode = UInt64(status.st_ino)
        byteCount = Int64(status.st_size)
        modifiedNanoseconds = Int64(status.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(status.st_mtimespec.tv_nsec)
        changedNanoseconds = Int64(status.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(status.st_ctimespec.tv_nsec)
    }
}

final class DecodedSplatRegistry: @unchecked Sendable {
    static let shared = DecodedSplatRegistry()

    private struct Entry {
        weak var renderer: SplatRenderer?
        var stamp: SplatFileStamp
    }

    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var inFlight: [URL: [CheckedContinuation<Void, Never>]] = [:]

    private static func key(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }

    func renderer(for url: URL) -> SplatRenderer? {
        let key = Self.key(url)
        guard let stamp = SplatFileStamp(fileAt: key) else { return nil }
        return lock.withLock {
            guard let entry = entries[key] else { return nil }
            guard let renderer = entry.renderer else {
                entries[key] = nil
                return nil
            }
            return entry.stamp == stamp ? renderer : nil
        }
    }

    func register(_ renderer: SplatRenderer, for url: URL, stamp: SplatFileStamp) {
        lock.withLock {
            entries = entries.filter { $0.value.renderer != nil }
            entries[Self.key(url)] = Entry(renderer: renderer, stamp: stamp)
        }
    }

    func beginDecode(of url: URL) -> Bool {
        lock.withLock {
            let key = Self.key(url)
            guard inFlight[key] == nil else { return false }
            inFlight[key] = []
            return true
        }
    }

    func endDecode(of url: URL) {
        let waiters = lock.withLock { inFlight.removeValue(forKey: Self.key(url)) ?? [] }
        waiters.forEach { $0.resume() }
    }

    func waitForDecode(of url: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let queued = lock.withLock {
                let key = Self.key(url)
                guard inFlight[key] != nil else { return false }
                inFlight[key]?.append(continuation)
                return true
            }
            if !queued { continuation.resume() }
        }
    }

    func decode(
        _ url: URL,
        into renderer: SplatRenderer,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws {
        let before = SplatFileStamp(fileAt: url)
        let owns = beginDecode(of: url)
        defer { if owns { endDecode(of: url) } }
        try renderer.readPLY(from: url, shouldCancel: shouldCancel)
        if let before, before == SplatFileStamp(fileAt: url) {
            register(renderer, for: url, stamp: before)
        }
    }
}
