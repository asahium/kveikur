import Accelerate
import Foundation
import KveikurCore
@testable import SpectralKit
import XCTest

// MARK: Synthetic signals

/// Deterministic white noise, uniform in -1...1 (SplitMix64).
private func noise(_ n: Int, seed: UInt64) -> [Float] {
    var s = seed
    return (0..<n).map { _ in
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Float(Double(z >> 11) / Double(1 << 52) - 1)
    }
}

/// Blackman-windowed sinc low-pass, 2047 taps: transition about 100 Hz at 44.1 kHz, stopband below -74 dB.
private func lowpass(_ x: [Float], cutoff: Double, rate: Double) -> [Float] {
    let taps = 2047, m = taps / 2
    var h = [Float](repeating: 0, count: taps)
    let fc = cutoff / rate
    for i in 0..<taps {
        let k = Double(i - m)
        let sinc = k == 0 ? 2 * fc : sin(2 * .pi * fc * k) / (.pi * k)
        let w = 0.42 - 0.5 * cos(2 * .pi * Double(i) / Double(taps - 1)) + 0.08 * cos(4 * .pi * Double(i) / Double(taps - 1))
        h[i] = Float(sinc * w)
    }
    h.reverse()
    let n = x.count
    var padded = [Float](repeating: 0, count: n + taps - 1)
    for i in 0..<n { padded[i + m] = x[i] }
    var out = [Float](repeating: 0, count: n)
    vDSP_conv(padded, 1, h, 1, &out, 1, vDSP_Length(n), vDSP_Length(taps))
    return out
}

private func scaled(_ x: [Float], rms: Float) -> [Float] {
    var sum: Float = 0
    vDSP_svesq(x, 1, &sum, vDSP_Length(x.count))
    let g = rms / (sum / Float(x.count)).squareRoot()
    return x.map { $0 * g }
}

/// Integer PCM WAV (16 or 24 bit); `channels` hold the integer sample values.
private func writeWAV(_ url: URL, channels: [[Int32]], rate: Int, bits: Int) throws {
    let n = channels[0].count, ch = channels.count, bytes = bits / 8
    var d = Data()
    func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append("RIFF".data(using: .ascii)!); u32(36 + n * ch * bytes); d.append("WAVEfmt ".data(using: .ascii)!)
    u32(16); u16(1); u16(ch); u32(rate); u32(rate * ch * bytes); u16(ch * bytes); u16(bits)
    d.append("data".data(using: .ascii)!); u32(n * ch * bytes)
    var body = [UInt8]()
    body.reserveCapacity(n * ch * bytes)
    for i in 0..<n {
        for c in 0..<ch {
            let v = UInt32(bitPattern: channels[c][i])
            for b in 0..<bytes { body.append(UInt8((v >> UInt32(8 * b)) & 0xFF)) }
        }
    }
    d.append(contentsOf: body)
    try d.write(to: url)
}

final class SpectralKitTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-spectral-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Stereo file of independent noise channels, optionally low-passed, at `bits`.
    private func noiseFile(_ name: String, rate: Double, seconds: Double, cutoff: Double?, bits: Int = 16) throws -> URL {
        let n = Int(rate * seconds)
        let chans: [[Int32]] = [1, 2].map { seed in
            var x = noise(n, seed: UInt64(seed))
            if let c = cutoff { x = lowpass(x, cutoff: c, rate: rate) }
            x = scaled(x, rms: 0.1)
            let full = Float(1 << (bits - 1))
            return x.map { Int32(($0 * full).rounded()) }
        }
        let url = dir.appendingPathComponent(name)
        try writeWAV(url, channels: chans, rate: Int(rate), bits: bits)
        return url
    }

    func testLowpassedNoiseAt16kHzIsFlaggedAsLossy() throws {
        let url = try noiseFile("lp16.wav", rate: 44100, seconds: 12, cutoff: 16000)
        let r = try Detect.analyze(url: url, lossless: true, bitDepth: 16)
        print("RESULT lp16: cutoff", r.cutoffHz ?? -1, "depth", r.cliffDepthDB, "width", r.transitionWidthHz, r.flags)
        XCTAssertEqual(try XCTUnwrap(r.cutoffHz), 16000, accuracy: 300)
        XCTAssertGreaterThan(r.cliffDepthDB, 40)
        let f = try XCTUnwrap(r.flags.first { $0.kind == .lossyTranscode })
        XCTAssertGreaterThan(f.confidence, 0.8)
        XCTAssertTrue(f.evidence.contains("16."), f.evidence)
        XCTAssertNil(r.flags.first { $0.kind == .upsampled })
    }

    func testOtherEncoderBands() throws {
        for (cut, name) in [(19000.0, "lp19.wav"), (20000.0, "lp20.wav")] {
            let r = try Detect.analyze(url: noiseFile(name, rate: 44100, seconds: 10, cutoff: cut), lossless: true, bitDepth: 16)
            print("RESULT", name, r.cutoffHz ?? -1, r.cliffDepthDB, r.transitionWidthHz, r.flags.map { ($0.kind.rawValue, $0.confidence) })
            XCTAssertEqual(try XCTUnwrap(r.cutoffHz), cut, accuracy: 300)
            XCTAssertNotNil(r.flags.first { $0.kind == .lossyTranscode }, name)
        }
    }

    func testFullBandNoiseIsNotFlagged() throws {
        for rate in [44100.0, 96000] {
            let r = try Detect.analyze(url: noiseFile("full\(Int(rate)).wav", rate: rate, seconds: 10, cutoff: nil), lossless: true, bitDepth: 16)
            print("RESULT full", rate, r.cutoffHz as Any, r.flags)
            XCTAssertNil(r.cutoffHz)
            XCTAssertTrue(r.flags.isEmpty)
        }
    }

    func testGradualRolloffIsNotFlagged() {
        // Natural decay of 6 dB per kHz from 4 kHz down to a floor at -100 dB: no cliff.
        let bandHz = 200.0
        let levels = (0..<110).map { i -> Double in max(-100, -20 - 6 * (Double(i) * bandHz - 4000) / 1000) }
        let c = Spectral.estimateCutoff(levels: levels, bandHz: bandHz, nyquist: 22050)
        let flags = Detect.spectralFlags(c, rate: 44100, lossless: true)
        XCTAssertTrue(flags.isEmpty, "\(c) \(flags)")
    }

    func test96kFileWithContentBelow20kHzIsLikelyUpsampled() throws {
        let url = try noiseFile("up96.wav", rate: 96000, seconds: 10, cutoff: 20000, bits: 24)
        let r = try Detect.analyze(url: url, lossless: true, bitDepth: 24)
        print("RESULT up96:", r.cutoffHz ?? -1, r.cliffDepthDB, r.transitionWidthHz, r.flags.map { ($0.kind.rawValue, $0.confidence) })
        XCTAssertEqual(try XCTUnwrap(r.cutoffHz), 20000, accuracy: 400)
        let f = try XCTUnwrap(r.flags.first { $0.kind == .upsampled })
        XCTAssertGreaterThan(f.confidence, 0.8)
        // The same edge isn't also reported as a lossy transcode: a 20 kHz edge is what a CD-rate source leaves.
        XCTAssertNil(r.flags.first { $0.kind == .lossyTranscode })
        // Genuine 24-bit noise: not padded.
        XCTAssertNil(r.flags.first { $0.kind == .paddedBitDepth })
    }

    func testFullBand96kIsNotUpsampled() throws {
        let r = try Detect.analyze(url: noiseFile("hi96.wav", rate: 96000, seconds: 10, cutoff: 44000, bits: 24), lossless: true, bitDepth: 24)
        XCTAssertNil(r.flags.first { $0.kind == .upsampled })
    }

    func testPaddedAndGenuine24Bit() throws {
        let n = 44100 * 6
        let src = scaled(noise(n, seed: 7), rms: 0.1)
        // 16-bit data shifted into 24-bit: the low byte is zero everywhere.
        let padded = src.map { Int32(($0 * 32768).rounded()) << 8 }
        // 24-bit resolution: low byte used.
        let genuine = src.map { Int32(($0 * 8_388_608).rounded()) }
        XCTAssertTrue(genuine.contains { $0 & 0xFF != 0 })
        let pu = dir.appendingPathComponent("padded.wav"), gu = dir.appendingPathComponent("genuine.wav")
        try writeWAV(pu, channels: [padded, padded], rate: 44100, bits: 24)
        try writeWAV(gu, channels: [genuine, genuine], rate: 44100, bits: 24)

        let rp = try Detect.analyze(url: pu, lossless: true, bitDepth: 24)
        let flag = try XCTUnwrap(rp.flags.first { $0.kind == .paddedBitDepth })
        XCTAssertGreaterThan(flag.confidence, 0.9)
        XCTAssertEqual(rp.lowByteZero, true)

        let rg = try Detect.analyze(url: gu, lossless: true, bitDepth: 24)
        XCTAssertNil(rg.flags.first { $0.kind == .paddedBitDepth })
        XCTAssertEqual(rg.lowByteZero, false)
    }

    func testBitDepthIsReadFromTheFileWhenIndexLacksIt() throws {
        let src = scaled(noise(44100 * 5, seed: 3), rms: 0.1)
        let url = dir.appendingPathComponent("p.wav")
        let p = src.map { Int32(($0 * 32768).rounded()) << 8 }
        try writeWAV(url, channels: [p], rate: 44100, bits: 24)
        let r = try Detect.analyze(url: url, lossless: true)
        XCTAssertEqual(r.bitDepth, 24)
        XCTAssertNotNil(r.flags.first { $0.kind == .paddedBitDepth })
    }

    func testSilentFileIsNotPadded() {
        XCTAssertNil(Detect.paddedFlag(lowByteSet: false, nonzero: 0, scanned: 1_000_000))
        XCTAssertNil(Detect.paddedFlag(lowByteSet: true, nonzero: 10, scanned: 100))
        // A real low byte found only after many samples (a long quiet intro) still clears the verdict.
        XCTAssertNil(Detect.paddedFlag(lowByteSet: true, nonzero: 200_000, scanned: 200_000))
    }

    func testLossyCodecFilesAreNotFlagged() throws {
        let url = try noiseFile("lossy.wav", rate: 44100, seconds: 10, cutoff: 16000)
        let r = try Detect.analyze(url: url, codec: "MP3", lossless: false, bitDepth: 16)
        XCTAssertTrue(r.flags.isEmpty)
        XCTAssertNotNil(r.note)
    }

    func testTooShortAndSilent() throws {
        let short = dir.appendingPathComponent("s.wav")
        try writeWAV(short, channels: [[Int32](repeating: 100, count: 1000)], rate: 44100, bits: 16)
        XCTAssertThrowsError(try Detect.analyze(url: short, lossless: true, bitDepth: 16))
        let zero = dir.appendingPathComponent("z.wav")
        try writeWAV(zero, channels: [[Int32](repeating: 0, count: 44100 * 3)], rate: 44100, bits: 16)
        XCTAssertThrowsError(try Detect.analyze(url: zero, lossless: true, bitDepth: 16))
    }

    func testResultsRoundTrip() throws {
        let url = try noiseFile("rt.wav", rate: 44100, seconds: 5, cutoff: 16000)
        let r = try Detect.analyze(url: url, lossless: true, bitDepth: 16)
        var f = ResultsFile()
        f.tracks[url.path] = .init(mtime: 5, size: 9, report: r)
        try f.save(directory: dir)
        let back = ResultsFile.load(directory: dir)
        XCTAssertNotNil(back.current(url.path, mtime: 5, size: 9))
        XCTAssertNil(back.current(url.path, mtime: 6, size: 9))
        XCTAssertNil(back.current(url.path, mtime: 5, size: 10))
        let s = AlbumSummary(folder: "x", reports: [r])
        XCTAssertEqual(s.flaggedTracks, 1)
        XCTAssertEqual(s.flagCounts["likely-lossy-transcode"], 1)
    }

    func testGroupingFindsFoldersAndCueSheets() {
        let tracks = [
            IndexedTrack(path: "/m/A/1.flac", folder: "/m/A"), IndexedTrack(path: "/m/B/disc.cue/01", folder: "/m/B"),
            IndexedTrack(path: "/x/1.flac", folder: "/x"),
        ]
        let groups = LibraryIndex.group(LibraryIndex.select(tracks, roots: ["/m"], limits: []))
        XCTAssertEqual(groups.map(\.key), ["/m/A", "/m/B/disc.cue"])
    }
}
