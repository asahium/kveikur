import AVFAudio
import XCTest
@testable import KveikurCore

/// Renders the real playback graph (player node, EQ, mixer) offline and compares samples with the decoded files.
final class OfflineRenderTests: XCTestCase, PlaybackEngineDelegate {
    private let lock = NSLock()
    private var path = SignalPath()
    private var started: [URL] = []
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("offline-render-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ engine: PlaybackEngine, didStart url: URL) { lock.withLock { started.append(url) } }
    func engineDidReachEnd(_ engine: PlaybackEngine) {}
    func engine(_ engine: PlaybackEngine, didFailToOpen url: URL, error: Error) { XCTFail("failed to open \(url): \(error)") }
    func engine(_ engine: PlaybackEngine, signalPathChanged path: SignalPath) { lock.withLock { self.path = path } }

    // MARK: Helpers

    private typealias Samples = [[Float]]

    private func makeEngine() -> PlaybackEngine {
        let engine = PlaybackEngine(offline: true)
        engine.delegate = self
        return engine
    }

    /// Integer sample values scaled by 2^-(bits-1), so every one is exact in Float32 and survives the file round trip.
    private func quantize(_ x: Double, bits: Int) -> Float {
        let scale = Double(1 << (bits - 1))
        return Float(max(-scale, min(scale - 1, (x * scale).rounded())) / scale) + 0
    }

    private func noiseAndSweep(frames: Int, rate: Double, bits: Int) -> Samples {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func noise() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(Int64(bitPattern: state) >> 11) / Double(1 << 52)
        }
        var left = [Float](), right = [Float]()
        var phase = 0.0
        for i in 0..<frames {
            let f = 20 + (rate / 2 - 1000) * Double(i) / Double(frames)
            phase += 2 * .pi * f / rate
            left.append(quantize(0.6 * sin(phase) + 0.2 * noise(), bits: bits))
            right.append(quantize(0.3 * sin(phase * 0.5) + 0.5 * noise(), bits: bits))
        }
        return [left, right]
    }

    private func sine(frames: Int, rate: Double, bits: Int = 16) -> Samples {
        [(0..<frames).map { quantize(0.5 * sin(2 * .pi * 997 * Double($0) / rate), bits: bits) },
         (0..<frames).map { quantize(0.4 * sin(2 * .pi * 1499 * Double($0) / rate + 1), bits: bits) }]
    }

    private func write(_ samples: Samples, range: Range<Int>? = nil, rate: Double, bits: Int = 16,
                       format: AudioFormatID = kAudioFormatLinearPCM, ext: String = "wav") throws -> URL {
        let url = dir.appendingPathComponent("\(UUID()).\(ext)")
        var settings: [String: Any] = [AVFormatIDKey: format, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2]
        if format == kAudioFormatLinearPCM {
            settings[AVLinearPCMBitDepthKey] = bits
            settings[AVLinearPCMIsFloatKey] = false
        } else if format == kAudioFormatAppleLossless {
            settings[AVEncoderBitDepthHintKey] = bits
        } else {
            settings[AVLinearPCMBitDepthKey] = bits
        }
        let r = range ?? 0..<samples[0].count
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(r.count))!
        buf.frameLength = AVAudioFrameCount(r.count)
        for c in 0..<2 {
            samples[c].withUnsafeBufferPointer { src in
                buf.floatChannelData![c].update(from: src.baseAddress! + r.lowerBound, count: r.count)
            }
        }
        try file.write(from: buf)
        return url
    }

    private func decode(_ url: URL) throws -> Samples {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buf)
        return (0..<Int(buf.format.channelCount)).map { Array(UnsafeBufferPointer(start: buf.floatChannelData![$0], count: Int(buf.frameLength))) }
    }

    private func samples(of buffer: AVAudioPCMBuffer?) -> Samples {
        guard let buffer else { return [[], []] }
        return (0..<Int(buffer.format.channelCount)).map { Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: Int(buffer.frameLength))) }
    }

    /// Bit patterns, so -0 vs 0 and NaN payloads count as differences too.
    private func assertIdentical(_ got: Samples, _ want: Samples, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, want.count, "\(label): channel count", file: file, line: line)
        for (c, (g, w)) in zip(got, want).enumerated() {
            XCTAssertEqual(g.count, w.count, "\(label): channel \(c) frame count", file: file, line: line)
            let n = min(g.count, w.count)
            if let i = (0..<n).first(where: { g[$0].bitPattern != w[$0].bitPattern }) {
                let wrong = (0..<n).filter { g[$0].bitPattern != w[$0].bitPattern }.count
                XCTFail("\(label): channel \(c) differs at frame \(i) (got \(g[i]), want \(w[i])), \(wrong) of \(n) frames differ",
                        file: file, line: line)
            }
        }
    }

    private func differs(_ a: Samples, _ b: Samples) -> Bool {
        zip(a, b).contains { x, y in x.count != y.count || zip(x, y).contains { $0.bitPattern != $1.bitPattern } }
    }

    private func render(_ engine: PlaybackEngine, frames: Int) -> Samples {
        engine.drain()
        return samples(of: engine.render(frames: frames))
    }

    private func signalPath() -> SignalPath {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        return lock.withLock { path }
    }

    private func waitForStarts(_ count: Int) {
        let end = Date().addingTimeInterval(10)
        while lock.withLock({ started.count }) < count, Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: Bit-perfect

    private func checkBitPerfect(rate: Double, bits: Int, frames: Int) throws {
        let source = noiseAndSweep(frames: frames, rate: rate, bits: bits)
        let url = try write(source, rate: rate, bits: bits)
        let decoded = try decode(url)
        assertIdentical(decoded, source, "\(bits)-bit \(rate) Hz decode vs generated")

        let engine = makeEngine()
        engine.play(url: url)
        assertIdentical(render(engine, frames: frames), decoded, "\(bits)-bit \(rate) Hz render vs decode")
        let p = signalPath()
        XCTAssertTrue(p.bitPerfect, p.label)
        engine.stop()
    }

    func testBitPerfect16Bit44k() throws { try checkBitPerfect(rate: 44100, bits: 16, frames: 44100 * 3) }
    func testBitPerfect24Bit44k() throws { try checkBitPerfect(rate: 44100, bits: 24, frames: 44100 * 3) }
    func testBitPerfect24Bit96k() throws { try checkBitPerfect(rate: 96000, bits: 24, frames: 96000 * 3) }

    func testDspBreaksBitPerfect() throws {
        let rate = 44100.0, frames = 44100 * 2
        let url = try write(noiseAndSweep(frames: frames, rate: rate, bits: 16), rate: rate)
        let reference = try decode(url)

        func run(_ name: String, expectGainDB: Float = 0, _ configure: (PlaybackEngine) -> Void) {
            let engine = makeEngine()
            configure(engine)
            engine.play(url: url)
            let out = render(engine, frames: frames)
            XCTAssertTrue(differs(out, reference), "\(name) must change the samples")
            let p = signalPath()
            XCTAssertFalse(p.bitPerfect, "\(name): \(p.label)")
            engine.stop()
        }

        run("EQ") { engine in
            var s = EQSettings()
            s.enabled = true
            s.preset = EQPreset.builtIn.first { $0.name == "Bass Boost" }!
            engine.setEQ(s)
        }
        run("volume 0.5") { $0.setVolume(0.5) }
        run("ReplayGain -6 dB") { $0.setGainProvider { _ in 0.5 } }
    }

    func testFlatEqualizerStaysBitPerfect() throws {
        let rate = 44100.0, frames = 44100 * 2
        let url = try write(noiseAndSweep(frames: frames, rate: rate, bits: 16), rate: rate)
        let reference = try decode(url)
        let engine = makeEngine()
        var s = EQSettings()
        s.enabled = true
        engine.setEQ(s)
        engine.play(url: url)
        assertIdentical(render(engine, frames: frames), reference, "flat EQ")
        XCTAssertTrue(signalPath().bitPerfect)
        engine.stop()
    }

    // MARK: Gapless

    private func checkGapless(format: AudioFormatID, ext: String) throws {
        let rate = 44100.0, total = 44100 * 4, split = 44100 * 2 + 137
        let signal = sine(frames: total, rate: rate)
        XCTAssertNotEqual(signal[0][split], 0, "the join must not sit on a zero crossing")
        XCTAssertNotEqual(signal[0][split - 1], 0)
        let first = try write(signal, range: 0..<split, rate: rate, format: format, ext: ext)
        let second = try write(signal, range: split..<total, rate: rate, format: format, ext: ext)

        let engine = makeEngine()
        engine.play(url: first)
        engine.setNext(second)
        assertIdentical(render(engine, frames: total), signal, "\(ext) gapless join")
        waitForStarts(2)
        XCTAssertEqual(lock.withLock { started }, [first, second])
        engine.stop()
    }

    func testGaplessWAV() throws { try checkGapless(format: kAudioFormatLinearPCM, ext: "wav") }
    func testGaplessFLAC() throws { try checkGapless(format: kAudioFormatFLAC, ext: "flac") }
    func testGaplessALAC() throws { try checkGapless(format: kAudioFormatAppleLossless, ext: "m4a") }

    func testGaplessWhenNextIsQueuedLate() throws {
        let rate = 44100.0, total = 44100 * 4, split = 44100 * 2 + 137
        let signal = sine(frames: total, rate: rate)
        let first = try write(signal, range: 0..<split, rate: rate)
        let second = try write(signal, range: split..<total, rate: rate)
        let engine = makeEngine()
        engine.play(url: first)
        var out = render(engine, frames: 44100)
        engine.setNext(second)
        let rest = render(engine, frames: total - 44100)
        out = zip(out, rest).map { $0 + $1 }
        assertIdentical(out, signal, "next queued while playing")
        engine.stop()
    }

    func testFormatChangeLosesNoSamples() throws {
        let a = sine(frames: 44100 * 2 + 137, rate: 44100)
        let b = sine(frames: 48000 * 2, rate: 48000)
        let urlA = try write(a, rate: 44100)
        let urlB = try write(b, rate: 48000)

        let engine = makeEngine()
        engine.play(url: urlA)
        engine.setNext(urlB)
        assertIdentical(render(engine, frames: a[0].count), a, "before the format change")
        waitForStarts(2)
        XCTAssertEqual(lock.withLock { started.last }, urlB, "the graph must be rebuilt for the second file")
        assertIdentical(render(engine, frames: b[0].count), b, "after the format change")
        let p = signalPath()
        XCTAssertEqual(p.sourceRate, 48000)
        XCTAssertTrue(p.bitPerfect, p.label)
        engine.stop()
    }
}
