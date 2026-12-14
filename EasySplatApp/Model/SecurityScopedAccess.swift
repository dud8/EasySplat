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

    private struct HeldClaim {
        let id: UInt64
        let url: URL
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

    func snapshot() -> ClaimSnapshot {
        ClaimSnapshot(claimIDs: Set(held.map(\.id)))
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
    func releaseClaims(in batch: ClaimBatch, retainingExactRoots roots: [URL]) {
        guard !batch.claimIDs.isEmpty, !held.isEmpty else { return }
        let retainedPaths = Set(roots.map { $0.standardizedFileURL.path })
        var retainedClaims: [HeldClaim] = []
        for claim in held {
            if !batch.claimIDs.contains(claim.id)
                || retainedPaths.contains(claim.url.standardizedFileURL.path) {
                retainedClaims.append(claim)
            } else {
                stop(claim.url)
            }
        }
        held = retainedClaims
    }

    func releaseClaims(in snapshot: ClaimSnapshot, notCovering selection: [URL]) {
        releaseClaims(snapshot.claimIDs, notCovering: selection)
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

    func releaseRootsNotCovering(_ selection: [URL]) {
        releaseClaims(Set(held.map(\.id)), notCovering: selection)
    }

    private func releaseClaims(_ claimIDs: Set<UInt64>, notCovering selection: [URL]) {
        guard !claimIDs.isEmpty, !held.isEmpty else { return }
        var selectedPaths = Set<String>()
        for url in selection {
            for path in Self.enclosingPaths(of: url.standardizedFileURL.path) {
                if !selectedPaths.insert(path).inserted { break }
            }
        }
        var retainedClaims: [HeldClaim] = []
        for claim in held {
            if !claimIDs.contains(claim.id)
                || selectedPaths.contains(claim.url.standardizedFileURL.path) {
                retainedClaims.append(claim)
            } else {
                stop(claim.url)
            }
        }
        held = retainedClaims
    }

    // Visit a file and its ancestors once instead of comparing every grant with every photo.
    private static func enclosingPaths(of path: String) -> some Sequence<String> {
        sequence(first: path) { current in
            let parent = (current as NSString).deletingLastPathComponent
            return parent.isEmpty || parent == current ? nil : parent
        }
    }

    func releaseAll() {
        for claim in held { stop(claim.url) }
        held.removeAll()
    }
}
