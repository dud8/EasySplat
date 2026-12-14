import Foundation

/// Orders the splat draw sequence by depth, in linear time and independently of how nearly
/// sorted the previous frame left it.
///
/// Each element is one `UInt64`: an order-preserving image of the Float32 sort key in the
/// high 32 bits, the splat index in the low 32. Only the key half is ever examined, so equal
/// keys keep the order they arrived in -- and since the array is built in index order, the
/// published draw order is a pure function of the camera and the scene. A comparison sort
/// gives no such guarantee: a real scene holds more splats than the key has distinguishable
/// Float32 values, so keys collide in the thousands, and `Array.sort` is not stable.
///
/// The linear cost is the point. A comparison sort's running time depends on the disorder of
/// its input, and the input here is the previous frame's output: a rotation-invariant key
/// leaves it almost sorted, a key that tracks the camera does not. That is the whole reason
/// the two orderings had such different sort latencies at the same splat count.
enum SplatDepthRadixSort {
    private static let radixBits = 8
    private static let buckets = 1 << radixBits
    private static let bucketMask = UInt64(buckets - 1)
    /// The four byte positions of the key half.
    private static let shifts = [32, 40, 48, 56]

    /// Maps a Float32 onto a `UInt32` whose unsigned ordering matches the float's ordering.
    /// Positives get their sign bit set; negatives are inverted whole, which reverses the
    /// descending order that sign-magnitude gives them.
    ///
    /// Total on every bit pattern, so a NaN key sorts somewhere rather than corrupting the
    /// pass -- the result is a valid permutation of the input either way. Where in the order
    /// it lands is unspecified. Splat positions are validated finite at load, but the camera
    /// reaches this through a public `CameraDescriptor` that accepts any matrix, and a
    /// singular one can produce a non-finite forward vector; the sort stays well defined and
    /// the picture is the caller's problem.
    @inline(__always)
    static func orderPreservingBits(_ value: Float) -> UInt32 {
        let bits = value.bitPattern
        return (bits & 0x8000_0000) != 0 ? ~bits : (bits | 0x8000_0000)
    }

    @inline(__always)
    static func pack(key: Float, index: UInt32) -> UInt64 {
        UInt64(orderPreservingBits(key)) << 32 | UInt64(index)
    }

    @inline(__always)
    static func index(of packed: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: packed)
    }

    /// Work is split into runs of this many elements once there is more than one.
    static let parallelChunkSize = 65_536

    /// Calls `body` once per chunk of `0..<count`, across cores when there is more than one
    /// chunk. Chunks are disjoint, so `body` may write its own range without a lock.
    static func forEachChunk(count: Int, _ body: (Range<Int>) -> Void) {
        guard count > parallelChunkSize else {
            if count > 0 { body(0..<count) }
            return
        }
        let chunks = (count + parallelChunkSize - 1) / parallelChunkSize
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            let start = chunk * parallelChunkSize
            body(start..<min(start + parallelChunkSize, count))
        }
    }

    /// Sorts `keys` ascending in place. `scratch` must hold at least `count` elements; its
    /// contents afterwards are undefined.
    static func sort(
        _ keys: UnsafeMutablePointer<UInt64>,
        scratch: UnsafeMutablePointer<UInt64>,
        count: Int
    ) {
        var histograms: [Int] = []
        sort(keys, scratch: scratch, count: count, histograms: &histograms)
    }

    /// Sorts `keys` ascending in place while reusing `histograms` across calls to avoid
    /// per-sort allocations in the parallel path.
    static func sort(
        _ keys: UnsafeMutablePointer<UInt64>,
        scratch: UnsafeMutablePointer<UInt64>,
        count: Int,
        histograms: inout [Int]
    ) {
        guard count > 1 else { return }
        guard count <= parallelChunkSize else {
            sortInChunks(keys, scratch: scratch, count: count, histograms: &histograms)
            return
        }

        // One pass builds every histogram. Reading the array four times to count would cost
        // more than the scatters do.
        let requiredCounts = buckets * shifts.count
        if histograms.count < requiredCounts {
            histograms = [Int](repeating: 0, count: requiredCounts)
        }
        histograms.withUnsafeMutableBufferPointer { buffer in
            guard let counts = buffer.baseAddress else { return }
            counts.initialize(repeating: 0, count: requiredCounts)
            for element in 0..<count {
                let packed = keys[element]
                for (digit, shift) in shifts.enumerated() {
                    counts[digit * buckets + Int((packed >> UInt64(shift)) & bucketMask)] += 1
                }
            }

            var source = keys
            var destination = scratch
            for (digit, shift) in shifts.enumerated() {
                let base = digit * buckets
                // A digit every element shares carries no information; skipping it saves a
                // full scatter, which is what makes a narrow depth range cheap.
                if counts[base + Int((source[0] >> UInt64(shift)) & bucketMask)] == count {
                    continue
                }
                var offset = 0
                for bucket in 0..<buckets {
                    let size = counts[base + bucket]
                    counts[base + bucket] = offset
                    offset += size
                }
                for element in 0..<count {
                    let packed = source[element]
                    let bucket = base + Int((packed >> UInt64(shift)) & bucketMask)
                    destination[counts[bucket]] = packed
                    counts[bucket] += 1
                }
                swap(&source, &destination)
            }
            // An odd number of scatters leaves the result in the scratch buffer.
            if source != keys {
                keys.update(from: source, count: count)
            }
        }
    }

    /// The same passes split across cores. Each chunk counts its own digits, and a bucket's
    /// slots are handed out chunk by chunk in index order, so every chunk scatters into its
    /// own disjoint run and equal keys still land in the order they arrived in.
    private static func sortInChunks(
        _ keys: UnsafeMutablePointer<UInt64>,
        scratch: UnsafeMutablePointer<UInt64>,
        count: Int,
        histograms: inout [Int]
    ) {
        let chunkSize = parallelChunkSize
        let chunks = (count + chunkSize - 1) / chunkSize
        let requiredCounts = chunks * buckets
        if histograms.count < requiredCounts {
            histograms = [Int](repeating: 0, count: requiredCounts)
        }
        var chunkDiffs = [UInt64](repeating: 0, count: chunks)
        let reference = keys[0]

        histograms.withUnsafeMutableBufferPointer { buffer in
            guard let counts = buffer.baseAddress else { return }
            var source = keys
            var destination = scratch
            var globalDiff: UInt64 = 0
            var computedGlobalDiff = false

            for (digit, shift) in shifts.enumerated() {
                let digitShift = UInt64(shift)
                if computedGlobalDiff, ((globalDiff >> digitShift) & bucketMask) == 0 {
                    continue
                }
                let from = source
                let into = destination
                if digit == 0 {
                    chunkDiffs.withUnsafeMutableBufferPointer { diffs in
                        guard let diffsBase = diffs.baseAddress else { return }
                        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                            let histogram = counts + chunk * buckets
                            histogram.initialize(repeating: 0, count: buckets)
                            let start = chunk * chunkSize
                            let end = min(start + chunkSize, count)
                            var diff: UInt64 = 0
                            for element in start..<end {
                                let packed = from[element]
                                diff |= packed ^ reference
                                histogram[Int((packed >> digitShift) & bucketMask)] += 1
                            }
                            diffsBase[chunk] = diff
                        }
                    }
                    for chunk in 0..<chunks {
                        globalDiff |= chunkDiffs[chunk]
                    }
                    computedGlobalDiff = true
                    if ((globalDiff >> digitShift) & bucketMask) == 0 {
                        continue
                    }
                } else {
                    // Per-chunk histograms cannot be reused across earlier scatters because
                    // scattering moves elements between chunks; recount the current layout.
                    DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                        let histogram = counts + chunk * buckets
                        histogram.initialize(repeating: 0, count: buckets)
                        let start = chunk * chunkSize
                        let end = min(start + chunkSize, count)
                        for element in start..<end {
                            histogram[Int((from[element] >> digitShift) & bucketMask)] += 1
                        }
                    }
                }

                var offset = 0
                for bucket in 0..<buckets {
                    for chunk in 0..<chunks {
                        let slot = chunk * buckets + bucket
                        let size = counts[slot]
                        counts[slot] = offset
                        offset += size
                    }
                }
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let offsets = counts + chunk * buckets
                    let start = chunk * chunkSize
                    let end = min(start + chunkSize, count)
                    for element in start..<end {
                        let packed = from[element]
                        let bucket = Int((packed >> digitShift) & bucketMask)
                        into[offsets[bucket]] = packed
                        offsets[bucket] += 1
                    }
                }
                swap(&source, &destination)
            }
            if source != keys {
                keys.update(from: source, count: count)
            }
        }
    }
}
