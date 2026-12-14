import Foundation

// outside the sandbox startAccessingSecurityScopedResource always returns false, so we cant treat false as fatal for swift run
final class SecurityScopedAccess {
    typealias Start = (URL) -> Bool
    typealias Stop = (URL) -> Void

    struct ClaimBatch {
        fileprivate let claimIDs: Set<UInt64>
    }

    struct ClaimSnapshot {
        fileprivate let claimIDs: Set<UInt64>
    }

    struct ClaimPin {
        fileprivate let claimIDs: [UInt64]
    }

    private struct HeldClaim {
        let id: UInt64
        let url: URL
        var pinCount: Int = 0
        var isReleasePending: Bool = false
    }

    private let start: Start
    private let stop: Stop
    private var held: [HeldClaim] = []
    private var nextClaimID: UInt64 = 0

    init(
        start: @escaping Start = { $0.startAccessingSecurityScopedResource() },
        stop: @escaping Stop = { $0.stopAccessingSecurityScopedResource() }
    ) {
        self.start = start
        self.stop = stop
    }

    deinit {
        for claim in held { stop(claim.url) }
    }

    var claimed: [URL] { held.map(\.url) }

    func snapshot(excluding batches: [ClaimBatch] = []) -> ClaimSnapshot {
        let excluded = batches.reduce(into: Set<UInt64>()) { $0.formUnion($1.claimIDs) }
        return ClaimSnapshot(claimIDs: Set(held.lazy.map(\.id).filter { !excluded.contains($0) }))
    }

    @discardableResult
    func claim(_ urls: [URL]) -> ClaimBatch {
        takeClaims(urls, reusingCoverageFrom: nil, deduplicateInput: false)
    }

    func beginClaimBatch(
        _ urls: [URL],
        reusingCoverageFrom snapshot: ClaimSnapshot?
    ) -> ClaimBatch {
        takeClaims(urls, reusingCoverageFrom: snapshot, deduplicateInput: true)
    }

    // exact roots only, dont skip releasing ~/Desktop just because a photo inside it was kept
    func releaseClaims(in batch: ClaimBatch, retainingExactRoots roots: [URL], keepingCoverOf selection: [URL] = []) {
        guard !batch.claimIDs.isEmpty, !held.isEmpty else { return }
        let retainedPaths = Set(roots.map { $0.standardizedFileURL.path })
        let letGo = held.lazy
            .filter { batch.claimIDs.contains($0.id) && !retainedPaths.contains($0.url.standardizedFileURL.path) }
            .map(\.id)
        settle(Set(letGo), keepingCoverOf: selection)
    }

    // keepingCoverOf defaults to the selection itself
    func releaseClaims(in snapshot: ClaimSnapshot, notCovering selection: [URL], keepingCoverOf staged: [URL]? = nil) {
        releaseClaims(snapshot.claimIDs, notCovering: selection, keepingCoverOf: staged)
    }

    // keeps every grant at or above these urls open, whoever else lets go of it, until unpinned
    func pin(coverageOf urls: [URL]) -> ClaimPin {
        let paths = Self.coveredPaths(of: urls)
        var ids: [UInt64] = []
        for index in held.indices where paths.contains(held[index].url.standardizedFileURL.path) {
            held[index].pinCount += 1
            ids.append(held[index].id)
        }
        return ClaimPin(claimIDs: ids)
    }

    // the grants stay held; the next prune decides them
    func unpin(_ pin: ClaimPin) {
        let unpinned = Set(pin.claimIDs)
        guard !unpinned.isEmpty else { return }
        for index in held.indices where unpinned.contains(held[index].id) && held[index].pinCount > 0 {
            held[index].pinCount -= 1
        }
    }

    private func takeClaims(
        _ urls: [URL],
        reusingCoverageFrom snapshot: ClaimSnapshot?,
        deduplicateInput: Bool
    ) -> ClaimBatch {
        var batchIDs = Set<UInt64>()
        var attemptedPaths = Set<String>()
        let priorRoots = Set(held.compactMap { claim in
            snapshot?.claimIDs.contains(claim.id) == true ? claim.url.standardizedFileURL.path : nil
        })

        for url in urls where url.isFileURL {
            let path = url.standardizedFileURL.path
            if deduplicateInput, !attemptedPaths.insert(path).inserted {
                continue
            }
            if !priorRoots.isEmpty, Self.enclosingPaths(of: path).contains(where: priorRoots.contains) {
                continue
            }
            guard start(url) else { continue }
            let id = allocateClaimID()
            held.append(HeldClaim(id: id, url: url))
            batchIDs.insert(id)
        }
        return ClaimBatch(claimIDs: batchIDs)
    }

    private func allocateClaimID() -> UInt64 {
        precondition(nextClaimID < UInt64.max, "Security-scope claim identifier exhausted")
        defer { nextClaimID += 1 }
        return nextClaimID
    }

    // returns the grants the selection no longer needs, stopped now or once their pins let go
    @discardableResult
    func releaseRootsNotCovering(_ selection: [URL]) -> [URL] {
        releaseClaims(Set(held.map(\.id)), notCovering: selection, keepingCoverOf: nil)
    }

    @discardableResult
    private func releaseClaims(_ claimIDs: Set<UInt64>, notCovering selection: [URL], keepingCoverOf staged: [URL]?) -> [URL] {
        guard !claimIDs.isEmpty, !held.isEmpty else { return [] }
        let selectedPaths = Self.coveredPaths(of: selection)
        var letGo = Set<UInt64>()
        var released: [URL] = []
        for claim in held where claimIDs.contains(claim.id) {
            if !selectedPaths.contains(claim.url.standardizedFileURL.path) {
                letGo.insert(claim.id)
                released.append(claim.url)
            } else if claim.isReleasePending {
                // already let go of and held only for coverage: goes once something else reaches its files
                letGo.insert(claim.id)
            }
        }
        if let staged {
            settle(letGo, keepingCoverOf: staged)
        } else {
            settle(letGo, keepingCoverOf: selection, coveredPaths: selectedPaths)
        }
        return released
    }

    // the one place a grant stops. a pinned one waits for the prune after its last unpin, and none stops while
    // it's the last held grant reaching something still selected; that one stays let go of until a later
    // settle finds the file reached some other way or no longer selected
    private func settle(_ letGo: Set<UInt64>, keepingCoverOf selection: [URL], coveredPaths known: Set<String>? = nil) {
        guard !letGo.isEmpty else { return }
        var keptPaths = Set<String>()
        var stoppable: [String: [UInt64]] = [:]
        for index in held.indices {
            let path = held[index].url.standardizedFileURL.path
            guard letGo.contains(held[index].id) else {
                keptPaths.insert(path)
                continue
            }
            held[index].isReleasePending = true
            if held[index].pinCount > 0 {
                keptPaths.insert(path)
            } else {
                stoppable[path, default: []].append(held[index].id)
            }
        }
        guard !stoppable.isEmpty else { return }
        var spared = Set<UInt64>()
        // only a grant at or above something selected can be the last way into it
        let selectedPaths = known ?? Self.coveredPaths(of: selection)
        if stoppable.keys.contains(where: selectedPaths.contains) {
            var reachedFolders = Set<String>()
            for url in selection {
                let path = url.standardizedFileURL.path
                if keptPaths.contains(path) { continue }
                let folder = (path as NSString).deletingLastPathComponent
                if reachedFolders.contains(folder) { continue }
                if Self.enclosingPaths(of: folder).contains(where: keptPaths.contains) {
                    reachedFolders.insert(folder)
                    continue
                }
                guard let cover = Self.enclosingPaths(of: path).first(where: { stoppable[$0] != nil }),
                      let id = stoppable.removeValue(forKey: cover)?.first else { continue }
                spared.insert(id)
                keptPaths.insert(cover)
            }
        }
        var retainedClaims: [HeldClaim] = []
        retainedClaims.reserveCapacity(held.count)
        for claim in held {
            if letGo.contains(claim.id), claim.pinCount == 0, !spared.contains(claim.id) {
                stop(claim.url)
            } else {
                retainedClaims.append(claim)
            }
        }
        held = retainedClaims
    }

    private static func coveredPaths(of urls: [URL]) -> Set<String> {
        var paths = Set<String>()
        for url in urls {
            for path in enclosingPaths(of: url.standardizedFileURL.path) {
                if !paths.insert(path).inserted { break }
            }
        }
        return paths
    }

    // Visit a file and its ancestors once instead of comparing every grant with every photo.
    private static func enclosingPaths(of path: String) -> some Sequence<String> {
        sequence(first: path) { current in
            let parent = (current as NSString).deletingLastPathComponent
            return parent.isEmpty || parent == current ? nil : parent
        }
    }

    func releaseAll(keepingCoverOf selection: [URL] = []) {
        for index in held.indices { held[index].pinCount = 0 }
        settle(Set(held.map(\.id)), keepingCoverOf: selection)
    }
}
