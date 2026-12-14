import Darwin
import Foundation
import MetalSplatter

struct SplatFileStamp: Sendable, Equatable, Hashable {
    var device: UInt64
    var inode: UInt64
    var byteCount: Int64
    var modifiedSeconds: Int
    var modifiedNanoseconds: Int
    var changedSeconds: Int
    var changedNanoseconds: Int

    init?(fileAt url: URL) {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        device = UInt64(bitPattern: Int64(status.st_dev))
        inode = UInt64(status.st_ino)
        byteCount = Int64(status.st_size)
        modifiedSeconds = status.st_mtimespec.tv_sec
        modifiedNanoseconds = status.st_mtimespec.tv_nsec
        changedSeconds = status.st_ctimespec.tv_sec
        changedNanoseconds = status.st_ctimespec.tv_nsec
    }
}

final class DecodedSplatRegistry: @unchecked Sendable {
    static let shared = DecodedSplatRegistry()

    private struct Entry {
        weak var renderer: SplatRenderer?
        var stamp: SplatFileStamp
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var inFlight: [URL: [Waiter]] = [:]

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

    private func register(_ renderer: SplatRenderer, forKey key: URL, stamp: SplatFileStamp) {
        lock.withLock {
            entries = entries.filter { $0.value.renderer != nil }
            entries[key] = Entry(renderer: renderer, stamp: stamp)
        }
    }

    func transferRegistration(for url: URL, from source: SplatRenderer, to renderer: SplatRenderer) {
        let key = Self.key(url)
        lock.withLock {
            guard entries[key]?.renderer === source else { return }
            entries[key]?.renderer = renderer
        }
    }

    private func beginDecode(forKey key: URL) -> Bool {
        lock.withLock {
            guard inFlight[key] == nil else { return false }
            inFlight[key] = []
            return true
        }
    }

    private func endDecode(forKey key: URL) {
        let waiters = lock.withLock { inFlight.removeValue(forKey: key) ?? [] }
        waiters.forEach { $0.continuation.resume() }
    }

    func waitForDecode(of url: URL) async {
        let key = Self.key(url)
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResume = lock.withLock {
                    if Task.isCancelled || inFlight[key] == nil {
                        return true
                    }
                    inFlight[key]?.append(Waiter(id: id, continuation: continuation))
                    return false
                }
                if shouldResume { continuation.resume() }
            }
        } onCancel: {
            let cancelled = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard let index = inFlight[key]?.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                return inFlight[key]?.remove(at: index).continuation
            }
            cancelled?.resume()
        }
    }

    func decode(
        _ url: URL,
        into renderer: SplatRenderer,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws {
        let key = Self.key(url)
        let before = SplatFileStamp(fileAt: key)
        let owns = beginDecode(forKey: key)
        defer { if owns { endDecode(forKey: key) } }
        try renderer.readPLY(from: url, shouldCancel: shouldCancel)
        if let before, key == Self.key(url), before == SplatFileStamp(fileAt: key) {
            register(renderer, forKey: key, stamp: before)
        }
    }
}
