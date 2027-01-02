import Foundation
import XCTest
@testable import AirSyncCore

final class RingCopyRegressionTests: XCTestCase {
    private let batchSizes = [1000, 80, 20, 2500, 37]

    private func samples(_ count: Int, salt: UInt32) -> [Float] {
        // Include signed zero, subnormals and NaN payloads: transport copies must
        // preserve every bit and must not add arithmetic while deinterleaving.
        let patterns: [UInt32] = [0, 0x80000000, 1, 0x80000001, 0x3f000000, 0xbf400000, 0x7fc00001]
        var result: [Float] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let bits: UInt32
            if index % 11 == 0 {
                bits = patterns[(index / 11) % patterns.count]
            } else {
                let product: UInt32 = UInt32(index) &* 397
                let mantissa: UInt32 = (product &+ salt) & 0x007fffff
                bits = 0x3e000000 | mantissa
            }
            result.append(Float(bitPattern: bits))
        }
        return result
    }

    private func assertTail(_ ring: SPSCRingBuffer, _ reader: SPSCRingBuffer.ReaderCursor,
                            left: [Float], right: [Float], logicalTotal: Int,
                            file: StaticString = #filePath, line: UInt = #line) {
        let count = min(512, left.count)
        reader.reset(targetFillFrames: count)
        var output = [Float](repeating: -999, count: count * 2)
        let copied = output.withUnsafeMutableBufferPointer {
            reader.readInterleaved(into: $0.baseAddress!, frameCount: count)
        }
        XCTAssertEqual(copied, count, file: file, line: line)
        XCTAssertEqual(ring.totalFramesWritten, UInt64(logicalTotal), file: file, line: line)
        for index in 0..<count {
            XCTAssertEqual(output[index * 2].bitPattern, left[left.count - count + index].bitPattern, file: file, line: line)
            XCTAssertEqual(output[index * 2 + 1].bitPattern, right[right.count - count + index].bitPattern, file: file, line: line)
        }
    }

    func testInterleavedWrapOversizeAndMonoCopiesPreserveEveryBit() {
        for channels in [1, 2, 4] {
            let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
            let reader = ring.makeReader()
            var total = 0
            for count in batchSizes {
                let source = samples(count * channels, salt: UInt32(total))
                source.withUnsafeBufferPointer {
                    ring.writeInterleaved(from: $0.baseAddress!, frameCount: count, channels: channels)
                }
                total += count
                let left = (0..<count).map { source[$0 * channels] }
                let right = (0..<count).map { source[$0 * channels + (channels == 1 ? 0 : 1)] }
                assertTail(ring, reader, left: left, right: right, logicalTotal: total)
            }
        }
    }

    func testPlanarWrapOversizeAndNilRightCopiesPreserveEveryBit() {
        for duplicateLeft in [false, true] {
            let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
            let reader = ring.makeReader()
            var total = 0
            for count in batchSizes {
                let left = samples(count, salt: UInt32(total))
                let right = samples(count, salt: UInt32(total + 57))
                left.withUnsafeBufferPointer { leftBuffer in
                    right.withUnsafeBufferPointer { rightBuffer in
                        ring.writePlanar(left: leftBuffer.baseAddress!, right: duplicateLeft ? nil : rightBuffer.baseAddress!,
                                         frameCount: count)
                    }
                }
                total += count
                assertTail(ring, reader, left: left, right: duplicateLeft ? left : right, logicalTotal: total)
            }
        }
    }

    func testResampledRecoveryKeepsACompleteBlockAcrossWrap() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let frames = 64
        // The last 16 frames lie after the second wrap. All four readers have
        // been lapped, but intact history can supply each complete block.
        let cases: [(ratio: Double, required: Int)] = [(1, 64), (0.5, 34), (1.5, 97), (2, 129)]
        let readers = cases.map { _ in ring.makeReader() }
        let total = 2 * ring.capacityFrames + 16
        let input = (0..<total).flatMap { [Float($0), -Float($0)] }
        input.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: total) }

        for (reader, test) in zip(readers, cases) {
            var output = [Float](repeating: -1, count: 2 * frames + 2)
            let delivered = output.withUnsafeMutableBufferPointer {
                reader.readResampledInterleaved(into: $0.baseAddress! + 1, frameCount: frames,
                                                rateRatio: test.ratio, targetRecoverFill: 16)
            }
            XCTAssertEqual(output.first, -1)
            XCTAssertEqual(output.last, -1)
            XCTAssertEqual(delivered, frames, "ratio \(test.ratio)")
            guard delivered == frames else { continue }
            let start = total - test.required
            XCTAssertEqual(reader.overrunCount, 1)
            XCTAssertEqual(reader.droppedFrames, UInt64(start))
            XCTAssertEqual(reader.underrunCount, 0)
            for i in 0..<frames {
                let sample = Float(Double(start) + Double(i) * test.ratio)
                XCTAssertEqual(output[2 * i + 1], sample)
                XCTAssertEqual(output[2 * i + 2], -sample)
            }
        }
    }

    func testFractionalCursorCrossesLastSlotAndResumesAfterShortRead() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        ring.writeSilence(frameCount: ring.capacityFrames - 2)
        let reader = ring.makeReader()
        let ramp: [Float] = [0, 1, 2, 3, 4, 5, 6]
        var out = [Float](repeating: -1, count: 8)
        ramp.withUnsafeBufferPointer { src in
            ring.writePlanar(left: src.baseAddress!, right: nil, frameCount: 4)
            XCTAssertEqual(reader.readResampledInterleaved(into: &out, frameCount: 3, rateRatio: 0.5), 3)
            XCTAssertEqual(reader.fillFrames, 2.5)
            XCTAssertEqual(reader.readResampledInterleaved(into: &out, frameCount: 4, rateRatio: 0.5), 1)
            XCTAssertEqual(out, [1.5, 1.5, 0, 0, 0, 0, 0, 0])
            ring.writePlanar(left: src.baseAddress! + 4, right: nil, frameCount: 3)
            XCTAssertEqual(reader.readResampledInterleaved(into: &out, frameCount: 4, rateRatio: 0.5), 4)
            XCTAssertEqual(out, [2, 2, 2.5, 2.5, 3, 3, 3.5, 3.5])
        }
        XCTAssertEqual(reader.underrunCount, 1)
        XCTAssertEqual(reader.overrunCount, 0)
    }

    func testSilenceWrapAndOversizeWritesClearBothChannels() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let reader = ring.makeReader()
        var total = 0
        for count in batchSizes {
            let loud = [Float](repeating: 1, count: 1024 * 2)
            loud.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: 1024) }
            ring.writeSilence(frameCount: count)
            total += 1024 + count
            let zero = [Float](repeating: 0, count: count)
            assertTail(ring, reader, left: zero, right: zero, logicalTotal: total)
        }
    }

    func testIdlePrefilledCursorDoesNotBlockProducerBeforeFirstRead() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        ring.writeSilence(frameCount: 128)
        let idle = ring.makeReader(initialPreFillFrames: 128)
        let count = ring.capacityFrames + 32
        let input = (0..<count).map { Float($0) }
        input.withUnsafeBufferPointer {
            ring.writeInterleaved(from: $0.baseAddress!, frameCount: count, channels: 1)
        }
        XCTAssertEqual(ring.totalFramesWritten, UInt64(128 + count))
        XCTAssertEqual(idle.droppedFrames, 0)
        var out = [Float](repeating: -1, count: 16)
        XCTAssertEqual(idle.readInterleaved(into: &out, frameCount: 8, targetRecoverFill: 8), 8)
        XCTAssertEqual(out, input.suffix(8).flatMap { [$0, $0] })
        XCTAssertEqual(idle.overrunCount, 1)
        XCTAssertEqual(idle.droppedFrames, UInt64(128 + count - 8))
    }

    func testMassReaderRegistrationReclaimsNodesBeforeSteadyStateWrites() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let registrationCount = 10_000

        func createAndReleaseReader() {
            let reader = ring.makeReader()
            XCTAssertNotNil(reader)
        }
        for _ in 0..<registrationCount {
            createAndReleaseReader()
        }

        XCTAssertEqual(ring.readerNodeAllocationCount, UInt64(registrationCount))
        XCTAssertEqual(ring.readerNodeReclaimCount, UInt64(registrationCount))
        XCTAssertEqual(ring.liveReaderNodeCount, 0)

        let source: [Float] = [0.25, -0.25]
        source.withUnsafeBufferPointer {
            for _ in 0..<10_000 {
                ring.writeInterleaved(from: $0.baseAddress!, frameCount: 1, channels: 2)
            }
        }
        XCTAssertEqual(ring.totalFramesWritten, 10_000)
    }

    func testReaderRegistrationCanRetireWhileProducerWrites() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        DispatchQueue.concurrentPerform(iterations: 2) { lane in
            if lane == 0 {
                [Float](repeating: 0.125, count: 2).withUnsafeBufferPointer { source in
                    for _ in 0..<20_000 {
                        ring.writeInterleaved(from: source.baseAddress!, frameCount: 1, channels: 2)
                    }
                }
            } else {
                for _ in 0..<10_000 {
                    let reader = ring.makeReader()
                    _ = reader.fillFrames
                }
            }
        }

        XCTAssertEqual(ring.liveReaderNodeCount, 0)
        XCTAssertEqual(ring.readerNodeAllocationCount, ring.readerNodeReclaimCount)
        XCTAssertGreaterThan(ring.totalFramesWritten, 0)
        XCTAssertLessThanOrEqual(ring.totalFramesWritten, 20_000)
    }

    func testNonBinaryRateStopsAtInterpolationTailAndResumesWithFreshFrames() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let firstInput = (0..<23).flatMap { [Float($0), -Float($0)] }
        firstInput.withUnsafeBufferPointer {
            ring.writeInterleaved(from: $0.baseAddress!, frameCount: 23, channels: 2)
        }
        let reader = ring.makeReader(initialPreFillFrames: 23)

        var firstOutput = [Float](repeating: -99, count: 40)
        let firstDelivered = firstOutput.withUnsafeMutableBufferPointer {
            reader.readResampledInterleaved(into: $0.baseAddress!, frameCount: 20, rateRatio: 1.1)
        }
        XCTAssertEqual(firstDelivered, 20)
        XCTAssertTrue(firstOutput.allSatisfy { $0.isFinite })
        XCTAssertEqual(reader.underrunCount, 0)

        var exhaustedOutput = [Float](repeating: -99, count: 8)
        let exhausted = exhaustedOutput.withUnsafeMutableBufferPointer {
            reader.readResampledInterleaved(into: $0.baseAddress!, frameCount: 4, rateRatio: 1.1)
        }
        XCTAssertEqual(exhausted, 0)
        XCTAssertEqual(exhaustedOutput, Array(repeating: 0, count: 8))
        XCTAssertEqual(reader.underrunCount, 1)

        let secondInput = (23..<26).flatMap { [Float($0), -Float($0)] }
        secondInput.withUnsafeBufferPointer {
            ring.writeInterleaved(from: $0.baseAddress!, frameCount: 3, channels: 2)
        }
        var resumedOutput = [Float](repeating: -99, count: 8)
        let resumed = resumedOutput.withUnsafeMutableBufferPointer {
            reader.readResampledInterleaved(into: $0.baseAddress!, frameCount: 4, rateRatio: 1.1)
        }
        XCTAssertEqual(resumed, 2)
        XCTAssertTrue(Array(resumedOutput[0..<4]).allSatisfy { $0.isFinite })
        XCTAssertEqual(Array(resumedOutput[4...]), [0, 0, 0, 0])
    }
}
