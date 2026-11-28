import CoreAudio
import Darwin
import Foundation
import XCTest
@testable import AirSyncCore

/// The exact same file is compiled against the historical and candidate libraries in CI.
/// This calls the production C IOProcs with synthetic timestamps/buffers; it never opens
/// a device, tap, microphone or permission dialog. Times exclude allocation and test startup.
final class RTCallbackBenchmarkTests: XCTestCase {
    private struct Report: Encodable {
        let evidenceTag = "SIMULATED_CALLBACK"
        let workloadID = "p1b-callback-v1"
        let sampleRate = 48_000.0
        let clockDriftPPM = 9.18
        let producerFrames = 128
        let consumerFrames = 512
        let initialDelayMs = 300.0
        let gain = 0.8
        let consumerBlocks: Int
        let scheduledProducerCallbacks: UInt64
        let producerCallbacks: UInt64
        let nonSilentProducerCallbacks: UInt64
        let consumerCallbacks: UInt64
        let underruns: UInt64
        let overruns: UInt64
        let wallSeconds: Double
        let cpuSeconds: Double
        let outputChecksum: Double
        let tailRMS: Double
        let maximumStereoError: Double
        let finalFillMs: Double
        let finalCorrectionPPM: Double
    }

    private func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return .nan }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }

    private func runWorkload(consumerBlocks: Int) -> Report {
        let sampleRate = 48_000.0
        let producerFrames = 128
        let consumerFrames = 512
        let ctx = RTContext(sampleRate: sampleRate, initialLocalDelayFrames: sampleRate * 0.300,
                            initialHomePodDelayFrames: 0, localGain: 0.8, localMuted: false,
                            useDecoupledRing: true, useP2: false)
        let input = UnsafeMutablePointer<Float>.allocate(capacity: producerFrames * 2)
        let output = UnsafeMutablePointer<Float>.allocate(capacity: consumerFrames * 2)
        input.initialize(repeating: 0, count: producerFrames * 2)
        output.initialize(repeating: 0, count: consumerFrames * 2)
        defer {
            input.deinitialize(count: producerFrames * 2); input.deallocate()
            output.deinitialize(count: consumerFrames * 2); output.deallocate()
        }
        // One exact sine period per producer block makes repeated blocks continuous.
        for index in 0..<producerFrames {
            let value = Float(sin(2 * Double.pi * Double(index) / Double(producerFrames))) * 0.125
            input[index * 2] = value
            input[index * 2 + 1] = -value
        }
        var inputABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(producerFrames * 2 * MemoryLayout<Float>.size), mData: input))
        var outputABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(consumerFrames * 2 * MemoryLayout<Float>.size), mData: output))
        var emptyABL = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: 0, mData: nil))
        var producerStamp = AudioTimeStamp()
        var consumerStamp = AudioTimeStamp()
        // Separate dummy timestamps avoid overlapping Swift inout accesses.
        var inputStamp = AudioTimeStamp()
        var outputStamp = AudioTimeStamp()
        producerStamp.mFlags = .hostTimeValid
        consumerStamp.mFlags = .hostTimeValid
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksPerSecond = 1_000_000_000.0 * Double(timebase.denom) / Double(timebase.numer)
        let producerPeriod = Double(producerFrames) / (sampleRate * (1 + 9.18e-6))
        let consumerPeriod = Double(consumerFrames) / sampleRate
        var nextProducerTime = producerPeriod
        var producerCalls: UInt64 = 0
        var checksum = 0.0
        let context = Unmanaged.passUnretained(ctx).toOpaque()
        let cpuStart = cpuSeconds()
        let wallStart = DispatchTime.now().uptimeNanoseconds
        for step in 1...consumerBlocks {
            let consumerTime = Double(step) * consumerPeriod
            while nextProducerTime <= consumerTime {
                producerStamp.mHostTime = UInt64((10 + nextProducerTime) * ticksPerSecond)
                _ = p1RingProducerIOProc(0, &producerStamp, &inputABL, &inputStamp,
                                         &emptyABL, &outputStamp, context)
                producerCalls += 1
                nextProducerTime += producerPeriod
            }
            consumerStamp.mHostTime = UInt64((10 + consumerTime) * ticksPerSecond)
            _ = p1RingConsumerIOProc(0, &consumerStamp, &emptyABL, &inputStamp,
                                     &outputABL, &outputStamp, context)
            // Consume a changing output sample to keep the actual rendered signal observable.
            checksum += Double(output[(step % consumerFrames) * 2])
        }
        let wall = Double(DispatchTime.now().uptimeNanoseconds - wallStart) / 1_000_000_000
        let cpu = cpuSeconds() - cpuStart
        var energy = 0.0
        var stereoError = 0.0
        for index in 0..<consumerFrames {
            let left = Double(output[index * 2])
            let right = Double(output[index * 2 + 1])
            energy += left * left
            stereoError = max(stereoError, abs(left + right))
        }
        let fill = Double(bitPattern: ctx.lastFillFramesBits.load(ordering: .relaxed))
        let correction = Double(bitPattern: ctx.lastRatePPMBits.load(ordering: .relaxed))
        return Report(consumerBlocks: consumerBlocks, scheduledProducerCallbacks: producerCalls,
                      producerCallbacks: ctx.tapCallbacks.load(ordering: .relaxed),
                      nonSilentProducerCallbacks: ctx.nonSilentCallbacks.load(ordering: .relaxed),
                      consumerCallbacks: ctx.outputCallbacks.load(ordering: .relaxed),
                      underruns: ctx.reader?.underrunCount ?? UInt64.max,
                      overruns: ctx.reader?.overrunCount ?? UInt64.max,
                      wallSeconds: wall, cpuSeconds: cpu, outputChecksum: checksum,
                      tailRMS: sqrt(energy / Double(consumerFrames)), maximumStereoError: stereoError,
                      finalFillMs: fill / sampleRate * 1000, finalCorrectionPPM: correction)
    }

    func testP1BCallbackWorkload() throws {
        guard ProcessInfo.processInfo.environment["AIRSYNC_RUN_RT_BENCHMARK"] == "1" else {
            throw XCTSkip("Run separately in the interleaved historical/candidate RT microbenchmark")
        }
        _ = runWorkload(consumerBlocks: 4096)
        let report = runWorkload(consumerBlocks: 60_000)
        XCTAssertEqual(report.consumerCallbacks, UInt64(report.consumerBlocks))
        XCTAssertEqual(report.producerCallbacks, report.scheduledProducerCallbacks)
        XCTAssertEqual(report.nonSilentProducerCallbacks, report.producerCallbacks)
        XCTAssertGreaterThanOrEqual(report.producerCallbacks, UInt64(report.consumerBlocks * 4))
        XCTAssertEqual(report.underruns, 0)
        XCTAssertEqual(report.overruns, 0)
        XCTAssertTrue(report.outputChecksum.isFinite)
        XCTAssertTrue(report.tailRMS.isFinite)
        XCTAssertGreaterThan(report.tailRMS, 0.05)
        XCTAssertLessThan(report.tailRMS, 0.09)
        XCTAssertEqual(report.maximumStereoError, 0, accuracy: 1e-7)
        XCTAssertTrue(report.wallSeconds.isFinite && report.wallSeconds > 0)
        XCTAssertTrue(report.cpuSeconds.isFinite && report.cpuSeconds > 0)
        XCTAssertTrue(report.finalFillMs.isFinite && abs(report.finalFillMs - 25) < 1)
        XCTAssertTrue(report.finalCorrectionPPM.isFinite && abs(report.finalCorrectionPPM) <= 500.001)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(report)
        print("AIRSYNC_RT_BENCHMARK=" + String(decoding: data, as: UTF8.self))
    }
}
