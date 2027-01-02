import Foundation
import Darwin
import Synchronization

/// One stable list node per live reader. Control-plane registration mutations
/// wait for the producer's current traversal before changing or reclaiming nodes.
fileprivate struct RingReadReservation: ~Copyable {
    let firstProtectedFrame = Atomic<UInt64>(UInt64.max)
    var next: UnsafeMutablePointer<RingReadReservation>?
}

/// Lock-free Single-Producer, Multi-Independent-Reader stereo planar Float32 ring buffer.
///
/// Real-time safety contract:
/// - Storage is allocated ONCE in `init` and freed ONLY in `deinit` (after audio threads stop).
/// - `writeInterleaved`, `writePlanar`, `readInterleaved`, `readResampledInterleaved`, and
///   `availableFrames` perform ZERO heap allocations, ZERO locks, ZERO Swift ARC operations.
/// - Synchronization uses C11 acquire/release atomics (`Synchronization.Atomic<UInt64>`).
public final class SPSCRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    private let mask: UInt64
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let writePos = Atomic<UInt64>(0)
    private let writeReservationEnd = Atomic<UInt64>(0)
    private let reservationHead = Atomic<UnsafeMutablePointer<RingReadReservation>?>(nil)
    private let registrationLock = NSLock()
    // The producer never takes registrationLock. An odd epoch excludes a new
    // reservation walk while control-plane removal waits for the current walk
    // to finish, which makes unlinking a retired node safe without a leak.
    // Order the gate and walker count together so removal and entry cannot
    // both miss each other on different atomics.
    private let reservationEpoch = Atomic<UInt64>(0)
    private let reservationWalkers = Atomic<UInt64>(0)
    private let readerNodeAllocations = Atomic<UInt64>(0)
    private let readerNodeReclaims = Atomic<UInt64>(0)
    private let liveReaderNodes = Atomic<UInt64>(0)
    private let producerOverruns = Atomic<UInt64>(0)
    private let producerDrops = Atomic<UInt64>(0)
    // Lock-free seqlock for consistent (writePos, writeTimeSeconds) pair for sawtooth-free continuous fill.
    private let timeSeq = Atomic<UInt64>(0)
    private let stampedWritePos = Atomic<UInt64>(0)
    private let stampedWriteTimeBits = Atomic<UInt64>(0)

    /// Independent reader state — one per output consumer path (each has its own cursor & counters).
    public final class ReaderCursor: @unchecked Sendable {
        fileprivate let ring: SPSCRingBuffer
        private let reservation: UnsafeMutablePointer<RingReadReservation>
        fileprivate let readPos = Atomic<UInt64>(0)
        fileprivate var fracPos: Double = 0.0
        private let fracPosBits = Atomic<UInt64>(0)
        private let _underrunCount = Atomic<UInt64>(0)
        private let _overrunCount = Atomic<UInt64>(0)
        private let _droppedFrames = Atomic<UInt64>(0)

        fileprivate init(ring: SPSCRingBuffer, initialReadPos: UInt64, reservation: UnsafeMutablePointer<RingReadReservation>) {
            self.ring = ring
            self.reservation = reservation
            self.readPos.store(initialReadPos, ordering: .relaxed)
        }

        deinit {
            ring.unregisterReader(reservation)
        }

        public var underrunCount: UInt64 { _underrunCount.load(ordering: .relaxed) }
        public var overrunCount: UInt64 {
            _overrunCount.load(ordering: .relaxed) &+ ring.producerOverruns.load(ordering: .relaxed)
        }
        public var droppedFrames: UInt64 {
            _droppedFrames.load(ordering: .relaxed) &+ ring.producerDrops.load(ordering: .relaxed)
        }

        /// Sequential consistency is deliberate: either the producer sees this reservation,
        /// or this reader sees its in-flight overwrite. A timing margin alone cannot guarantee
        /// safety if an audio callback is descheduled while copying samples.
        private func beginRead(at position: UInt64) -> Bool {
            reservation.pointee.firstProtectedFrame.store(position, ordering: .sequentiallyConsistent)
            let end = ring.writeReservationEnd.load(ordering: .sequentiallyConsistent)
            return end <= position || end - position <= UInt64(ring.capacityFrames)
        }

        private func endRead() {
            reservation.pointee.firstProtectedFrame.store(UInt64.max, ordering: .sequentiallyConsistent)
        }

        /// Current buffered frame count available to this reader (fractional part included).
        public var fillFrames: Double {
            let w = ring.writePos.load(ordering: .acquiring)
            let r = readPos.load(ordering: .acquiring)
            let frac = Double(bitPattern: fracPosBits.load(ordering: .relaxed))
            let avail = w >= r ? Double(w - r) : 0.0
            return max(0.0, avail - frac)
        }

        /// Timestamp-interpolated continuous fill level that eliminates discrete block-quantization
        /// sawtooth between asynchronous producer/consumer callback sizes (e.g. 128f AirPlay vs 512f BuiltIn).
        public func continuousFillFrames(atHostTimeSeconds nowSeconds: Double, nominalSampleRate: Double) -> Double {
            let r = readPos.load(ordering: .acquiring)
            let frac = Double(bitPattern: fracPosBits.load(ordering: .relaxed))
            guard nowSeconds.isFinite, nominalSampleRate.isFinite,
                  let (w, wTime) = ring.latestStampedWrite(), wTime > 0, nominalSampleRate > 0 else {
                return fillFrames
            }
            // Signed clamp handles concurrent producer callbacks whose hostTime is slightly ahead of consumer's.
            let elapsed = max(-0.05, min(0.05, nowSeconds - wTime))
            let base = w >= r ? Double(w - r) : 0.0
            return max(0.0, base - frac + elapsed * nominalSampleRate)
        }

        public var availableIntegerFrames: Int {
            let w = ring.writePos.load(ordering: .acquiring)
            let r = readPos.load(ordering: .acquiring)
            return w >= r ? Int(w - r) : 0
        }

        /// Consumer only. Refill from unread audio after a gap. Use one stamped write
        /// so a concurrent producer block cannot shift the new cursor by a whole block.
        func resumeAtTarget(_ target: Int, now: Double, sampleRate: Double, blockFrames: Int) -> Bool {
            guard let (end, time) = ring.latestStampedWrite() else { return false }
            let phase = (now - time) * sampleRate
            guard phase.isFinite, abs(phase) < Double(target) else { return false }
            let keep = Int((Double(target) - phase).rounded())
            guard keep >= blockFrames + 3, end >= UInt64(keep) else { return false }
            let next = end - UInt64(keep)
            let current = readPos.load(ordering: .relaxed)
            guard next > current || (next == current && fracPos == 0) else { return false }
            fracPos = 0
            fracPosBits.store(Double(0).bitPattern, ordering: .relaxed)
            readPos.store(next, ordering: .releasing)
            return true
        }

        /// Repositions this reader to trail the writer by `targetFillFrames` (capped to capacity).
        /// Call from consumer thread (or when consumer is stopped).
        public func reset(targetFillFrames: Int) {
            let w = ring.writePos.load(ordering: .acquiring)
            let clamped = UInt64(max(0, min(targetFillFrames, ring.capacityFrames - 16)))
            let newR = w >= clamped ? (w - clamped) : 0
            fracPos = 0.0
            fracPosBits.store(Double(0.0).bitPattern, ordering: .relaxed)
            readPos.store(newR, ordering: .releasing)
        }

        /// Reads `frameCount` exact (1:1) stereo frames into interleaved output (`L, R, L, R...`).
        /// If buffer overflows (writer lapped reader), advances reader and increments `overrunCount`.
        /// If buffer underruns, outputs available samples and zero-fills remainder + increments `underrunCount`.
        @discardableResult
        public func readInterleaved(
            into dst: UnsafeMutablePointer<Float>,
            frameCount: Int,
            targetRecoverFill: Int? = nil
        ) -> Int {
            guard frameCount > 0 else { return 0 }
            let w = ring.writePos.load(ordering: .acquiring)
            var r = readPos.load(ordering: .relaxed)
            // Keep generous headroom so concurrent producer writes cannot lap active read slots.
            let safetyMargin = min(ring.capacityFrames / 4, max(frameCount * 2 + 16, 2048))
            let maxSafeSpan = UInt64(ring.capacityFrames - safetyMargin)

            // Overrun check: writer got too close to lapping this reader
            if w > r && (w - r) > maxSafeSpan {
                let maxKeep = max(4, ring.capacityFrames - safetyMargin - 8)
                let keep = UInt64(min(maxKeep, max(frameCount, targetRecoverFill ?? (ring.capacityFrames / 2))))
                let newR = w >= keep ? (w - keep) : 0
                let dropped = newR > r ? (newR - r) : 0
                r = newR
                fracPos = 0.0
                fracPosBits.store(Double(0.0).bitPattern, ordering: .relaxed)
                _overrunCount.wrappingAdd(1, ordering: .relaxed)
                _droppedFrames.wrappingAdd(dropped, ordering: .relaxed)
            }

            let avail = w >= r ? Int(w - r) : 0
            let toRead = min(frameCount, avail)
            fracPos = 0
            fracPosBits.store(0, ordering: .relaxed)
            defer { endRead() }
            guard beginRead(at: r) else {
                memset(dst, 0, frameCount * 2 * MemoryLayout<Float>.size)
                _overrunCount.wrappingAdd(1, ordering: .relaxed)
                return 0
            }
            let m = ring.mask
            let lBuf = ring.left
            let rBuf = ring.right

            for i in 0..<toRead {
                let idx = Int((r &+ UInt64(i)) & m)
                dst[i * 2] = lBuf[idx]
                dst[i * 2 + 1] = rBuf[idx]
            }
            if toRead < frameCount {
                for i in toRead..<frameCount {
                    dst[i * 2] = 0
                    dst[i * 2 + 1] = 0
                }
                _underrunCount.wrappingAdd(1, ordering: .relaxed)
            }

            readPos.store(r &+ UInt64(toRead), ordering: .releasing)
            return toRead
        }

        /// Reads `frameCount` stereo frames using 4-point Catmull-Rom cubic Hermite ASRC
        /// advancing by `rateRatio` input frames per output frame (e.g. `1.0 ± 0.001`).
        ///
        /// Real-time safe: zero allocations, zero locks.
        @discardableResult
        public func readResampledInterleaved(
            into dst: UnsafeMutablePointer<Float>,
            frameCount: Int,
            rateRatio: Double,
            targetRecoverFill: Int? = nil
        ) -> Int {
            guard frameCount > 0 else { return 0 }
            let ratio = max(0.5, min(2.0, rateRatio.isFinite ? rateRatio : 1.0))
            let w = ring.writePos.load(ordering: .acquiring)
            var r = readPos.load(ordering: .relaxed)
            // Keep generous headroom (including look-behind for cubic kernel) so concurrent producer cannot lap reader.
            let safetyMargin = min(ring.capacityFrames / 4, max(Int(ceil(Double(frameCount) * ratio)) * 2 + 32, 2048))
            let maxSafeSpan = UInt64(ring.capacityFrames - safetyMargin)

            // Overrun recovery (leave look-behind margin for cubic kernel)
            if w > r && (w - r) > maxSafeSpan {
                let maxKeep = max(8, ring.capacityFrames - safetyMargin - 16)
                let defaultKeep = max(frameCount * 2, ring.capacityFrames / 4)
                // Recovery starts at an integer position. A small target must
                // still leave the final output's input window intact, otherwise
                // the very same block reports both an overrun and an underrun.
                let required = ratio == 1 ? frameCount : Int(Double(frameCount - 1) * ratio) + 3
                let preferred = max(8, min(targetRecoverFill ?? defaultKeep, maxKeep))
                let keep = min(maxSafeSpan, UInt64(max(required, preferred)))
                let newR = w >= keep ? (w - keep) : 0
                let dropped = newR > r ? (newR - r) : 0
                r = newR
                fracPos = 0.0
                fracPosBits.store(Double(0.0).bitPattern, ordering: .relaxed)
                _overrunCount.wrappingAdd(1, ordering: .relaxed)
                _droppedFrames.wrappingAdd(dropped, ordering: .relaxed)
            }

            // Need at least 3 frames ahead of integer readPos + fracPos for cubic interpolation (indices -1, 0, +1, +2).
            let avail = w >= r ? Int(w - r) : 0
            defer { endRead() }
            // Cubic interpolation also reads the sample immediately preceding readPos.
            guard beginRead(at: r > 0 ? r - 1 : 0) else {
                memset(dst, 0, frameCount * 2 * MemoryLayout<Float>.size)
                _overrunCount.wrappingAdd(1, ordering: .relaxed)
                return 0
            }
            let m = ring.mask
            let lBuf = ring.left
            let rBuf = ring.right
            var pos = fracPos
            var produced = 0
            // The kernel reads floor(pos) + 2. Fractional positions in the last
            // complete window are valid too. Exact copies need no lookahead.
            let endOffset = Double(avail - 2)

            if ratio == 1.0 && pos == 0.0 {
                let count = min(frameCount, avail)
                for i in 0..<count {
                    let idx = Int((r &+ UInt64(i)) & m)
                    dst[i * 2] = lBuf[idx]
                    dst[i * 2 + 1] = rBuf[idx]
                }
                if count < frameCount {
                    memset(dst + count * 2, 0, (frameCount - count) * 2 * MemoryLayout<Float>.size)
                    _underrunCount.wrappingAdd(1, ordering: .relaxed)
                }
                readPos.store(r &+ UInt64(count), ordering: .releasing)
                return count
            }

            for i in 0..<frameCount {
                if pos >= endOffset {
                    // Underrun mid-callback: zero rest
                    for j in i..<frameCount {
                        dst[j * 2] = 0
                        dst[j * 2 + 1] = 0
                    }
                    _underrunCount.wrappingAdd(1, ordering: .relaxed)
                    break
                }
                let intOff = UInt64(floor(pos))
                let t = Float(pos - Double(intOff))
                let base = r &+ intOff
                let i1 = Int(base & m)
                // Avoid reading unwritten tail slot when base == 0 at very start of stream
                let i0 = base > 0 ? Int((base &- 1) & m) : i1
                let i2 = Int((base &+ 1) & m)
                let i3 = Int((base &+ 2) & m)

                dst[i * 2] = Self.catmullRom(lBuf[i0], lBuf[i1], lBuf[i2], lBuf[i3], t: t)
                dst[i * 2 + 1] = Self.catmullRom(rBuf[i0], rBuf[i1], rBuf[i2], rBuf[i3], t: t)
                pos += ratio
                produced += 1
            }

            let wholeAdvance = UInt64(floor(pos))
            let newR: UInt64
            if r &+ wholeAdvance >= w {
                newR = w
                fracPos = 0.0
            } else {
                newR = r &+ wholeAdvance
                fracPos = pos - Double(wholeAdvance)
            }
            fracPosBits.store(fracPos.bitPattern, ordering: .relaxed)
            readPos.store(newR, ordering: .releasing)
            return produced
        }

        @inline(__always)
        private static func catmullRom(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, t: Float) -> Float {
            let a0 = -0.5 * y0 + 1.5 * y1 - 1.5 * y2 + 0.5 * y3
            let a1 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
            let a2 = -0.5 * y0 + 0.5 * y2
            let a3 = y1
            return ((a0 * t + a1) * t + a2) * t + a3
        }
    }

    /// Round up to a power of two, bounded to 32 MiB of stereo Float32 storage.
    /// The upper bound covers three seconds even at 768 kHz.
    public init(minimumCapacityFrames: Int = 262_144) {
        let requested = min(minimumCapacityFrames, 1 << 22)
        var cap = 1024
        while cap < requested {
            cap <<= 1
        }
        self.capacityFrames = cap
        self.mask = UInt64(cap - 1)
        self.left = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        self.right = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        self.left.initialize(repeating: 0, count: cap)
        self.right.initialize(repeating: 0, count: cap)
    }

    deinit {
        // Each cursor owns the ring. Only the last owner can reclaim the list.
        var node = reservationHead.load(ordering: .relaxed)
        while let current = node {
            node = current.pointee.next
            current.deinitialize(count: 1)
            current.deallocate()
        }
        left.deinitialize(count: capacityFrames)
        right.deinitialize(count: capacityFrames)
        left.deallocate()
        right.deallocate()
    }

    /// Current monotonic total frames written by the producer.
    public var totalFramesWritten: UInt64 {
        writePos.load(ordering: .acquiring)
    }

    // Test-only lifecycle ledger. These counters are control-plane diagnostics
    // and are never touched by an audio callback.
    var readerNodeAllocationCount: UInt64 {
        readerNodeAllocations.load(ordering: .relaxed)
    }

    var readerNodeReclaimCount: UInt64 {
        readerNodeReclaims.load(ordering: .relaxed)
    }

    var liveReaderNodeCount: UInt64 {
        liveReaderNodes.load(ordering: .relaxed)
    }

    /// Creates an independent reader cursor starting `initialPreFillFrames` behind current writePos.
    public func makeReader(initialPreFillFrames: Int = 0) -> ReaderCursor {
        registrationLock.lock()
        defer { registrationLock.unlock() }

        let w = writePos.load(ordering: .acquiring)
        let pre = UInt64(max(0, min(initialPreFillFrames, capacityFrames - 8)))
        let startR = w >= pre ? (w - pre) : 0
        // Allocate off the audio thread. Typed nodes avoid ARC on each producer traversal.
        let reservation = UnsafeMutablePointer<RingReadReservation>.allocate(capacity: 1)
        reservation.initialize(to: RingReadReservation(next: reservationHead.load(ordering: .sequentiallyConsistent)))
        // Protect the prefill window before publishing the node. A producer
        // already walking the old head may miss this node, so do not return the
        // cursor until that walk has drained.
        reservation.pointee.firstProtectedFrame.store(startR, ordering: .sequentiallyConsistent)
        reservationHead.store(reservation, ordering: .sequentiallyConsistent)
        readerNodeAllocations.wrappingAdd(1, ordering: .relaxed)
        liveReaderNodes.wrappingAdd(1, ordering: .relaxed)
        while reservationWalkers.load(ordering: .sequentiallyConsistent) != 0 {
            sched_yield()
        }
        // Registration is complete. An idle cursor must not pin the producer
        // until its first callback. beginRead protects actual copies and the
        // normal overrun path recovers history lost before that first read.
        reservation.pointee.firstProtectedFrame.store(UInt64.max, ordering: .sequentiallyConsistent)
        return ReaderCursor(ring: self, initialReadPos: startR, reservation: reservation)
    }

    /// Retires and reclaims one reader node after the producer has left any
    /// traversal that could still hold its address. This runs from ReaderCursor
    /// deinit on the control side, never from an audio callback.
    private func unregisterReader(_ target: UnsafeMutablePointer<RingReadReservation>) {
        registrationLock.lock()
        target.pointee.firstProtectedFrame.store(UInt64.max, ordering: .sequentiallyConsistent)

        let previousEpoch = reservationEpoch.load(ordering: .sequentiallyConsistent)
        precondition((previousEpoch & 1) == 0, "reader registration mutation must be serialized")
        reservationEpoch.wrappingAdd(1, ordering: .sequentiallyConsistent)
        while reservationWalkers.load(ordering: .sequentiallyConsistent) != 0 {
            sched_yield()
        }

        var previous: UnsafeMutablePointer<RingReadReservation>?
        var current = reservationHead.load(ordering: .sequentiallyConsistent)
        while let node = current {
            if node == target {
                let next = node.pointee.next
                if let previous {
                    previous.pointee.next = next
                } else {
                    reservationHead.store(next, ordering: .sequentiallyConsistent)
                }
                node.deinitialize(count: 1)
                node.deallocate()
                readerNodeReclaims.wrappingAdd(1, ordering: .relaxed)
                liveReaderNodes.wrappingAdd(UInt64.max, ordering: .relaxed)
                break
            }
            previous = node
            current = node.pointee.next
        }
        reservationEpoch.wrappingAdd(1, ordering: .sequentiallyConsistent)
        registrationLock.unlock()
    }

    @inline(__always)
    private func beginReservationWalk() -> Bool {
        let epoch = reservationEpoch.load(ordering: .sequentiallyConsistent)
        guard (epoch & 1) == 0 else { return false }
        reservationWalkers.wrappingAdd(1, ordering: .sequentiallyConsistent)
        if reservationEpoch.load(ordering: .sequentiallyConsistent) == epoch {
            return true
        }
        reservationWalkers.wrappingAdd(UInt64.max, ordering: .sequentiallyConsistent)
        return false
    }

    @inline(__always)
    private func endReservationWalk() {
        reservationWalkers.wrappingAdd(UInt64.max, ordering: .sequentiallyConsistent)
    }

    /// Reserves a producer write without waiting for any reader. Only an overlapping, currently
    /// executing read can limit a write; inactive/lagging readers retain normal overrun recovery.
    private func reserveWrite(at position: UInt64, requestedFrames: Int) -> Int {
        // A control-plane reader removal is currently unlinking a node. Do not
        // wait on the real-time thread or inspect a list being edited. Dropping
        // this one producer block preserves the active reader's safety window.
        guard beginReservationWalk() else { return 0 }
        defer { endReservationWalk() }
        let requestedEnd = position &+ UInt64(requestedFrames)
        writeReservationEnd.store(requestedEnd, ordering: .sequentiallyConsistent)
        var allowed = requestedFrames
        var node = reservationHead.load(ordering: .sequentiallyConsistent)
        while let reservation = node {
            let first = reservation.pointee.firstProtectedFrame.load(ordering: .sequentiallyConsistent)
            if first != UInt64.max {
                let safeEnd = first &+ UInt64(capacityFrames)
                let remaining = safeEnd > position ? safeEnd - position : 0
                allowed = min(allowed, Int(min(remaining, UInt64(requestedFrames))))
            }
            node = reservation.pointee.next
        }
        if allowed < requestedFrames {
            producerOverruns.wrappingAdd(1, ordering: .relaxed)
            producerDrops.wrappingAdd(UInt64(requestedFrames - allowed), ordering: .relaxed)
            writeReservationEnd.store(position &+ UInt64(allowed), ordering: .sequentiallyConsistent)
        }
        return allowed
    }

    /// Lock-free seqlock read of consistent `(writePos, writeHostTimeSeconds)` with full ARM64 acquire fences.
    fileprivate func latestStampedWrite() -> (UInt64, Double)? {
        for _ in 0..<4 {
            let s1 = timeSeq.load(ordering: .acquiring)
            if (s1 & 1) != 0 || s1 == 0 { continue }
            let wp = stampedWritePos.load(ordering: .relaxed)
            let tb = stampedWriteTimeBits.load(ordering: .relaxed)
            // Acquire fence ensures payload loads complete before s2 is loaded (prevents ARM64 reordering).
            atomicMemoryFence(ordering: .acquiring)
            let s2 = timeSeq.load(ordering: .relaxed)
            if s1 == s2, tb != 0 {
                return (wp, Double(bitPattern: tb))
            }
        }
        return nil
    }

    private func recordWriteTimestamp(newWritePos: UInt64, hostTimeSeconds: Double?) {
        // Publish an invalid stamp for untimed writes rather than extrapolating
        // across a discontinuity. A ring with no clock stamps needs no updates.
        let s = timeSeq.load(ordering: .relaxed)
        let time = hostTimeSeconds ?? 0
        let valid = time.isFinite && time > 0
        if !valid && s == 0 { return }
        timeSeq.store(s &+ 1, ordering: .relaxed) // odd = write in progress
        // Release fence ensures odd state is visible before payload writes become visible.
        atomicMemoryFence(ordering: .releasing)
        stampedWritePos.store(newWritePos, ordering: .relaxed)
        stampedWriteTimeBits.store(valid ? time.bitPattern : 0, ordering: .relaxed)
        timeSeq.store(s &+ 2, ordering: .releasing) // even = consistent
    }

    /// Writes `frameCount` interleaved frames (`srcStride >= 1`). Mono inputs are duplicated to L & R.
    /// Real-time safe: zero allocations, zero locks.
    public func writeInterleaved(
        from src: UnsafePointer<Float>,
        frameCount: Int,
        channels: Int = 2,
        hostTimeSeconds: Double? = nil
    ) {
        guard frameCount > 0, channels >= 1 else { return }
        let w = writePos.load(ordering: .relaxed)
        let frameCount = reserveWrite(at: w, requestedFrames: frameCount)
        guard frameCount > 0 else { return }
        // Only the final capacity-sized window survives an oversized write. Keep
        // the original logical advance/reservation, but avoid repeatedly writing
        // slots that the same call would immediately overwrite.
        let skipped = max(0, frameCount - capacityFrames)
        let count = frameCount - skipped
        let start = Int((w &+ UInt64(skipped)) & mask)
        let firstCount = min(count, capacityFrames - start)
        let source = src.advanced(by: skipped * channels)
        writeInterleavedSpan(from: source, channels: channels, destination: start, count: firstCount)
        if firstCount < count {
            writeInterleavedSpan(from: source.advanced(by: firstCount * channels), channels: channels,
                                 destination: 0, count: count - firstCount)
        }
        let nextW = w &+ UInt64(frameCount)
        writePos.store(nextW, ordering: .releasing)
        recordWriteTimestamp(newWritePos: nextW, hostTimeSeconds: hostTimeSeconds)
    }

    /// Writes `frameCount` non-interleaved planar frames (`srcR == nil` duplicates L to R).
    public func writePlanar(
        left srcL: UnsafePointer<Float>,
        right srcR: UnsafePointer<Float>?,
        frameCount: Int,
        hostTimeSeconds: Double? = nil
    ) {
        guard frameCount > 0 else { return }
        let w = writePos.load(ordering: .relaxed)
        let frameCount = reserveWrite(at: w, requestedFrames: frameCount)
        guard frameCount > 0 else { return }
        let skipped = max(0, frameCount - capacityFrames)
        let count = frameCount - skipped
        let start = Int((w &+ UInt64(skipped)) & mask)
        let firstCount = min(count, capacityFrames - start)
        let sourceL = srcL.advanced(by: skipped)
        let sourceR = (srcR ?? srcL).advanced(by: skipped)
        left.advanced(by: start).update(from: sourceL, count: firstCount)
        right.advanced(by: start).update(from: sourceR, count: firstCount)
        if firstCount < count {
            left.update(from: sourceL.advanced(by: firstCount), count: count - firstCount)
            right.update(from: sourceR.advanced(by: firstCount), count: count - firstCount)
        }
        let nextW = w &+ UInt64(frameCount)
        writePos.store(nextW, ordering: .releasing)
        recordWriteTimestamp(newWritePos: nextW, hostTimeSeconds: hostTimeSeconds)
    }

    /// Writes `frameCount` silent (zero) frames — useful for pre-filling target delay cleanly.
    public func writeSilence(frameCount: Int) {
        guard frameCount > 0 else { return }
        let w = writePos.load(ordering: .relaxed)
        let frameCount = reserveWrite(at: w, requestedFrames: frameCount)
        guard frameCount > 0 else { return }
        let skipped = max(0, frameCount - capacityFrames)
        let count = frameCount - skipped
        let start = Int((w &+ UInt64(skipped)) & mask)
        let firstCount = min(count, capacityFrames - start)
        memset(left.advanced(by: start), 0, firstCount * MemoryLayout<Float>.size)
        memset(right.advanced(by: start), 0, firstCount * MemoryLayout<Float>.size)
        if firstCount < count {
            memset(left, 0, (count - firstCount) * MemoryLayout<Float>.size)
            memset(right, 0, (count - firstCount) * MemoryLayout<Float>.size)
        }
        writePos.store(w &+ UInt64(frameCount), ordering: .releasing)
        recordWriteTimestamp(newWritePos: w &+ UInt64(frameCount), hostTimeSeconds: nil)
    }

    /// A contiguous destination span needs no per-frame wrap mask. The common
    /// stereo stride is explicit so the compiler can vectorize deinterleaving.
    @inline(__always)
    private func writeInterleavedSpan(from src: UnsafePointer<Float>, channels: Int,
                                      destination: Int, count: Int) {
        let dstL = left.advanced(by: destination)
        let dstR = right.advanced(by: destination)
        if channels == 2 {
            for index in 0..<count {
                dstL[index] = src[index * 2]
                dstR[index] = src[index * 2 + 1]
            }
        } else if channels == 1 {
            dstL.update(from: src, count: count)
            dstR.update(from: src, count: count)
        } else {
            for index in 0..<count {
                dstL[index] = src[index * channels]
                dstR[index] = src[index * channels + 1]
            }
        }
    }
}
