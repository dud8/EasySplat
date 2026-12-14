import Darwin
import Foundation
import Synchronization

final class ColmapMapperSnapshotWatcher: Sendable {
    static let targetSnapshotCount = 40
    static let pollInterval: Duration = .milliseconds(500)
    static let maximumPublishedPointCount = 200_000
    static let maximumDrainBytes = 64 << 20

    static func snapshotFrequency(selectedImageCount: Int) -> Int {
        max(1, selectedImageCount / targetSnapshotCount)
    }

    private final class FinishFlag: Sendable {
        let value = Mutex(false)
    }

    private let task: Task<Void, Never>
    private let finishing = FinishFlag()

    init(
        directory: URL,
        attempt: Int,
        totalImageCount: Int,
        keepSnapshots: Bool,
        onSnapshot: @escaping @Sendable (SfmMapperSnapshot) -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void
    ) {
        let finishing = finishing
        task = Task.detached(priority: .utility) {
            var state = State()
            func publish(_ candidate: Candidate) {
                state.published.insert(candidate.name)
                do {
                    let scene = try SparseSceneSnapshot.load(
                        modelDirectory: candidate.url,
                        maxPointCount: Self.maximumPublishedPointCount
                    )
                    state.sequence += 1
                    onSnapshot(SfmMapperSnapshot(
                        attempt: attempt,
                        sequence: state.sequence,
                        totalImageCount: totalImageCount,
                        scene: scene
                    ))
                } catch {
                    onDiagnostic(
                        "EasySplat: skipped mapper snapshot \(candidate.name): \(error.localizedDescription)"
                    )
                }
            }
            while true {
                let mapperExited = finishing.value.withLock { $0 }
                let names = Self.snapshotDirectoryNames(in: directory)
                if mapperExited {
                    let pending = Self.unpublishedSnapshots(names: names, directory: directory, state: state)
                    let total = pending.reduce(0) { $0 + $1.byteCount }
                    let drained = total <= Self.maximumDrainBytes
                        ? pending
                        : pending.suffix(1).filter { $0.byteCount <= Self.maximumDrainBytes }
                    drained.forEach(publish)
                } else if let candidate = Self.scan(names: names, directory: directory, state: &state),
                          !state.published.contains(candidate.name) {
                    publish(candidate)
                }
                if !keepSnapshots {
                    Self.removeConsumed(names: names, directory: directory, state: state)
                }
                if mapperExited { break }
                try? await Task.sleep(for: Self.pollInterval)
            }
            if !keepSnapshots {
                try? FileManager.default.removeItem(at: directory)
                _ = Darwin.rmdir(directory.deletingLastPathComponent().path)
            }
        }
    }

    func stop() async {
        finishing.value.withLock { $0 = true }
        task.cancel()
        await task.value
    }

    private struct State {
        var newestName: String?
        var newestSignature: [String: FileSignature] = [:]
        var published: Set<String> = []
        var sequence = 0
    }

    private struct FileSignature: Equatable {
        let size: Int
        let modified: Date?
    }

    private struct Candidate {
        let name: String
        let url: URL
        let byteCount: Int
    }

    private static func unpublishedSnapshots(names: [String], directory: URL, state: State) -> [Candidate] {
        let start = names.lastIndex(where: { state.published.contains($0) }).map { $0 + 1 } ?? 0
        return names[start...].map { name in
            let url = directory.appendingPathComponent(name, isDirectory: true)
            let byteCount = signatures(in: url).values.reduce(0) { $0 + $1.size }
            return Candidate(name: name, url: url, byteCount: byteCount)
        }
    }

    private static func scan(names: [String], directory: URL, state: inout State) -> Candidate? {
        guard let newest = names.last else { return nil }
        let newestURL = directory.appendingPathComponent(newest, isDirectory: true)
        let files = signatures(in: newestURL)
        let stable = state.newestName == newest && state.newestSignature == files
        state.newestName = newest
        state.newestSignature = files
        let hasModel = ["cameras.bin", "images.bin", "points3D.bin"].allSatisfy {
            files[$0] != nil
        }
        let chosen: String
        if hasModel && stable {
            chosen = newest
        } else if names.count >= 2 {
            chosen = names[names.count - 2]
        } else {
            return nil
        }
        let url = directory.appendingPathComponent(chosen, isDirectory: true)
        let byteCount = (chosen == newest ? files : signatures(in: url))
            .values.reduce(0) { $0 + $1.size }
        return Candidate(name: chosen, url: url, byteCount: byteCount)
    }

    private static func removeConsumed(names: [String], directory: URL, state: State) {
        guard let newestPublished = names.lastIndex(where: { state.published.contains($0) }) else {
            return
        }
        for name in names[...newestPublished] {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name, isDirectory: true)
            )
        }
    }

    private static func snapshotDirectoryNames(in directory: URL) -> [String] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries.compactMap { entry -> String? in
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else {
                return nil
            }
            return entry.lastPathComponent
        }
        .sorted { lhs, rhs in
            lhs.count == rhs.count ? lhs < rhs : lhs.count < rhs.count
        }
    }

    private static func signatures(in directory: URL) -> [String: FileSignature] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }
        var result: [String: FileSignature] = [:]
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            result[entry.lastPathComponent] = FileSignature(
                size: values.fileSize ?? 0,
                modified: values.contentModificationDate
            )
        }
        return result
    }
}
