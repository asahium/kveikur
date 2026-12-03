import AVFAudio
@testable import KveikurCore
import XCTest

final class LoudnessTests: XCTestCase {
    private func sine(_ hz: Double, db: Double, seconds: Double, rate: Double = 48000, phase: Double = 0) -> [Float] {
        let a = pow(10, db / 20)
        return (0..<Int(seconds * rate)).map { Float(a * sin(2 * .pi * hz * Double($0) / rate + phase)) }
    }

    private func meter(_ channels: [[Float]], rate: Double = 48000) -> LoudnessMeter {
        let m = LoudnessMeter(sampleRate: rate, channels: channels.count)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels.count), interleaved: false)!
        let n = channels[0].count
        var start = 0
        while start < n {
            let len = min(65536, n - start)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(len))!
            buf.frameLength = AVAudioFrameCount(len)
            for c in channels.indices { for i in 0..<len { buf.floatChannelData![c][i] = channels[c][start + i] } }
            m.process(buf.floatChannelData!, frames: len)
            start += len
        }
        return m
    }

    func testSineStereoAndMono() {
        let x = sine(1000, db: -20, seconds: 10)
        // Both channels: the channel powers add, so a -20 dBFS sine reads -20 LUFS (K-weighting is +0.69 dB at 1 kHz).
        XCTAssertEqual(Double(meter([x, x]).integrated()!), -20, accuracy: 0.1)
        // One channel carries half the power: -3.01 LU.
        XCTAssertEqual(Double(meter([x]).integrated()!), -23.01, accuracy: 0.1)
        XCTAssertEqual(Double(meter([sine(1000, db: -20, seconds: 10, rate: 44100)] , rate: 44100).integrated()!), -23.01, accuracy: 0.1)
    }

    func testGatingExcludesQuietPassages() {
        let loud = sine(1000, db: -20, seconds: 10)
        let quiet = sine(1000, db: -50, seconds: 10)
        let silence = [Float](repeating: 0, count: 48000 * 5)
        let x = loud + quiet + silence
        let m = meter([x, x])
        XCTAssertEqual(Double(m.integrated()!), -20, accuracy: 0.1)
        // Without gating the quiet and silent parts would pull the mean far down.
        let blocks = m.blockPowers()
        let ungated = -0.691 + 10 * log10(blocks.reduce(0, +) / Double(blocks.count))
        XCTAssertLessThan(ungated, -23.5)
    }

    func testAlbumFromBlocksIsNotMeanOfTracks() {
        let a = sine(1000, db: -20, seconds: 10), b = sine(1000, db: -28, seconds: 10)
        let ma = meter([a, a]), mb = meter([b, b])
        let la = Double(ma.integrated()!), lb = Double(mb.integrated()!)
        let album = Double(LoudnessMeter.integrated(blockPowers: ma.blockPowers() + mb.blockPowers())!)
        // Powers 1 and 0.158 average to -22.4 LUFS (both pass the relative gate); the mean of LUFS values is -24.
        XCTAssertEqual(album, -22.4, accuracy: 0.15)
        XCTAssertEqual((la + lb) / 2, -24, accuracy: 0.15)
        XCTAssertGreaterThan(abs(album - (la + lb) / 2), 1.0)
    }

    func testTruePeakOfQuarterRateSine() {
        // fs/4 sine with 45 degrees phase: every sample is +-0.7071, the waveform peaks at 1.0 between samples.
        let x = sine(12000, db: 0, seconds: 1, phase: .pi / 4)
        let (sp, tp) = TruePeakMeter.measure([x])
        XCTAssertEqual(Double(sp), 0.7071, accuracy: 0.001)
        XCTAssertEqual(20 * log10(Double(tp / sp)), 3.01, accuracy: 0.1)
        // Same signal in two chunks gives the same answer (streaming state).
        let m = TruePeakMeter(channels: 1)
        x.withUnsafeBufferPointer {
            m.process(channel: 0, $0.baseAddress!, frames: 1000)
            m.process(channel: 0, $0.baseAddress! + 1000, frames: x.count - 1000)
        }
        XCTAssertEqual(m.truePeak, tp, accuracy: 1e-6)
    }

    func testTruePeakNeverBelowSamplePeakAndPassband() {
        let low = sine(1000, db: -6, seconds: 1)
        let (sp, tp) = TruePeakMeter.measure([low])
        XCTAssertGreaterThanOrEqual(tp, sp)
        XCTAssertEqual(Double(tp), pow(10, -6.0 / 20), accuracy: 0.01)
        // Near 20 kHz the FIR keeps the level within about 1 dB.
        let high = sine(20000, db: 0, seconds: 1, phase: 0.3)
        XCTAssertEqual(20 * log10(Double(TruePeakMeter.measure([high]).truePeak)), 0, accuracy: 1.0)
    }
}
