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
}
