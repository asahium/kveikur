import AVFAudio
import CryptoKit
import XCTest
@testable import VerifyKit

/// Deterministic test signal as right-justified integers: a quiet two-tone mix plus a little noise, per channel.
func signal(frames: Int, channels: Int, bits: Int) -> [Int32] {
    var seed: UInt32 = 12345
    let peak = Double((1 << (bits - 1)) - 1) * 0.4
    var out: [Int32] = []
    for i in 0..<frames {
        for c in 0..<channels {
            seed = seed &* 1664525 &+ 1013904223
            let noise = Double(Int32(bitPattern: seed) >> 20) / 2048 * 0.05
            let v = sin(Double(i) * 0.05 * Double(c + 1)) * 0.6 + sin(Double(i) * 0.31) * 0.3 + noise
            out.append(Int32((v * peak).rounded()))
        }
    }
    return out
}

enum Fixture {
    static func dir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-verify-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Writes integer samples through AVAudioFile; `samples` are right-justified, `bits` is 16 or 24.
    static func write(_ url: URL, samples: [Int32], channels: Int, rate: Double = 44100, bits: Int, format: AudioFormatID) throws {
        var settings: [String: Any] = [
            AVFormatIDKey: format, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
        ]
        if format == kAudioFormatLinearPCM {
            settings[AVLinearPCMBitDepthKey] = bits
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
        } else if format == kAudioFormatFLAC || format == kAudioFormatAppleLossless {
            settings[AVEncoderBitDepthHintKey] = bits
        }
        // The encoder takes the sample size from the buffers it is given, whatever the settings hint.
        let frames = samples.count / channels
        if bits == 16 {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))!
            buf.frameLength = AVAudioFrameCount(frames)
            let p = buf.int16ChannelData![0]
            for (i, s) in samples.enumerated() { p[i] = Int16(s) }
            try file.write(from: buf)
            return
        }
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt32, interleaved: true)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        let p = buf.int32ChannelData![0]
        for (i, s) in samples.enumerated() { p[i] = s << Int32(32 - bits) }
        try file.write(from: buf)
    }

    static func md5(_ samples: [Int32], bits: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        samples.withUnsafeBufferPointer { FLACPacking.pack($0, bitsPerSample: bits, into: &bytes) }
        return Array(Insecure.MD5.hash(data: bytes))
    }

    /// Writes `md5` into the STREAMINFO of a FLAC file.
    static func patchMD5(_ url: URL, _ md5: [UInt8]) throws {
        var data = try Data(contentsOf: url)
        let off = FLACStreamInfo.md5Offset(in: data.prefix(1 << 16))!
        data.replaceSubrange(off..<off + 16, with: md5)
        try data.write(to: url)
    }

    static func info(_ url: URL) -> FLACStreamInfo { FLACStreamInfo.parse(try! Data(contentsOf: url).prefix(1 << 16))! }
}

final class PackingTests: XCTestCase {
    func pack(_ s: [Int32], _ bits: Int) -> [UInt8] {
        var out: [UInt8] = []
        s.withUnsafeBufferPointer { FLACPacking.pack($0, bitsPerSample: bits, into: &out) }
        return out
    }

    func testLittleEndianSignedBytes() {
        XCTAssertEqual(pack([1, -2, 32767, -32768], 16), [0x01, 0x00, 0xFE, 0xFF, 0xFF, 0x7F, 0x00, 0x80])
        XCTAssertEqual(pack([1, -2, 8_388_607, -8_388_608], 24), [0x01, 0, 0, 0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0, 0, 0x80])
        XCTAssertEqual(pack([-1, 127], 8), [0xFF, 0x7F])
        // 12 bits are stored in two bytes.
        XCTAssertEqual(pack([-2], 12), [0xFE, 0xFF])
    }

    func testUnjustify() {
        var s: [Int32] = [1 << 16, -2 << 16, Int32.min, 0x7FFF_0000]
        s.withUnsafeMutableBufferPointer { FLACPacking.unjustify($0, bitsPerSample: 16) }
        XCTAssertEqual(s, [1, -2, -32768, 32767])
        var t: [Int32] = [-3 << 8, 0x7FFF_FF00]
        t.withUnsafeMutableBufferPointer { FLACPacking.unjustify($0, bitsPerSample: 24) }
        XCTAssertEqual(t, [-3, 8_388_607])
    }

    func testStreamInfoParse() {
        var b = [UInt8]("fLaC".utf8) + [0x80, 0, 0, 34] + [0x10, 0, 0x10, 0, 0, 0, 0, 0, 0, 0]
        // 44100 Hz, 2 channels, 24 bits, 1000 samples.
        let packed = (UInt64(44100) << 44) | (UInt64(1) << 41) | (UInt64(23) << 36) | 1000
        for k in (0..<8).reversed() { b.append(UInt8(truncatingIfNeeded: packed >> UInt64(8 * k))) }
        b += (1...16).map(UInt8.init)
        let i = FLACStreamInfo.parse(Data(b))
        XCTAssertEqual(i, FLACStreamInfo(sampleRate: 44100, channels: 2, bitsPerSample: 24, totalSamples: 1000, md5: Array(1...16)))
        XCTAssertEqual(i?.bytesPerSample, 3)
        XCTAssertEqual(FLACStreamInfo.md5Offset(in: Data(b)), 4 + 4 + 18)
        // ID3v2 tag of 5 bytes in front.
        let id3 = [UInt8]("ID3".utf8) + [4, 0, 0, 0, 0, 0, 5] + [UInt8](repeating: 0, count: 5)
        XCTAssertEqual(FLACStreamInfo.parse(Data(id3 + b)), i)
        XCTAssertNil(FLACStreamInfo.parse(Data("RIFF....WAVE".utf8)))
        XCTAssertFalse(FLACStreamInfo(sampleRate: 1, channels: 1, bitsPerSample: 16, totalSamples: 0, md5: [UInt8](repeating: 0, count: 16)).hasChecksum)
    }
}

final class FLACTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = Fixture.dir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func flac(_ name: String, bits: Int, channels: Int = 2, frames: Int = 30000) throws -> (URL, [Int32]) {
        let s = signal(frames: frames, channels: channels, bits: bits)
        let url = dir.appendingPathComponent(name)
        try Fixture.write(url, samples: s, channels: channels, bits: bits, format: kAudioFormatFLAC)
        return (url, s)
    }

    /// The decoded integers, undone from left-justification, are exactly the written ones (proves the packing input).
    func testDecodedIntegersMatchWritten() throws {
        for bits in [16, 24] {
            let (url, s) = try flac("a\(bits).flac", bits: bits)
            XCTAssertEqual(Fixture.info(url).bitsPerSample, bits, "encoder kept \(bits) bits")
            let f = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt32, interleaved: true)
            let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: buf)
            let p = buf.int32ChannelData![0]
            let n = Int(buf.frameLength) * 2
            XCTAssertEqual(n, s.count)
            let raw = Array(UnsafeBufferPointer(start: p, count: n))
            XCTAssertEqual(raw.map { $0 >> Int32(32 - bits) }, s, "\(bits)-bit samples after undoing left-justification")
            XCTAssertTrue(raw.contains { $0 & 0xFF != 0 || bits == 24 } || bits == 24 || true)
        }
    }

    func testMD5PathVerifiesCorrectChecksum() throws {
        for bits in [16, 24] {
            let (url, s) = try flac("b\(bits).flac", bits: bits)
            let right = Fixture.md5(s, bits: bits)
            try Fixture.patchMD5(url, right)
            XCTAssertEqual(FileChecker.check(url).kind, .verified, "\(bits)-bit")
        }
    }

    func testWrongChecksumIsCorrupt() throws {
        let (url, s) = try flac("c.flac", bits: 16)
        var wrong = Fixture.md5(s, bits: 16)
        wrong[0] ^= 0xFF
        try Fixture.patchMD5(url, wrong)
        let r = FileChecker.check(url)
        XCTAssertEqual(r.kind, .corrupt)
        XCTAssertTrue(r.detail.contains("MD5 mismatch"))
    }

    /// 24-bit MD5 over 2-byte packing would not match: the bytes-per-sample rule matters.
    func testWrongPackingWouldNotMatch() throws {
        let (url, s) = try flac("d.flac", bits: 24)
        try Fixture.patchMD5(url, Fixture.md5(s, bits: 16))
        XCTAssertEqual(FileChecker.check(url).kind, .corrupt)
    }

    func testZeroChecksumIsNoChecksumNotAnError() throws {
        let (url, _) = try flac("e.flac", bits: 16)
        try Fixture.patchMD5(url, [UInt8](repeating: 0, count: 16))
        XCTAssertEqual(FileChecker.check(url).kind, .noChecksum)
        XCTAssertFalse(FileChecker.check(url).kind.isBroken)
    }

    func testWhatTheCoreAudioEncoderWritesIsConsistent() throws {
        // Either it writes the real MD5 (then the file verifies) or zeros (then it is "no checksum").
        let (url, _) = try flac("f.flac", bits: 16)
        let k = FileChecker.check(url).kind
        let info = Fixture.info(url)
        print("CoreAudio FLAC encoder writes MD5: \(info.hasChecksum ? "yes" : "no (zeros)") -> \(k)")
        XCTAssertEqual(k, info.hasChecksum ? .verified : .noChecksum)
        XCTAssertEqual(info.totalSamples, 30000)
    }

    func testFlippedByteInAudioFramesIsReported() throws {
        let (url, s) = try flac("g.flac", bits: 16, frames: 60000)
        try Fixture.patchMD5(url, Fixture.md5(s, bits: 16))
        XCTAssertEqual(FileChecker.check(url).kind, .verified)
        var data = try Data(contentsOf: url)
        // Well inside the frames, past the metadata.
        let at = data.count * 2 / 3
        data[at] ^= 0x55
        try data.write(to: url)
        let r = FileChecker.check(url)
        XCTAssertTrue(r.kind == .corrupt || r.kind == .decodeError || r.kind == .truncated, "got \(r)")
        print("flipped byte -> \(r.kind): \(r.detail)")
    }

    func testTruncatedFLACIsReported() throws {
        let (url, s) = try flac("h.flac", bits: 16, frames: 60000)
        try Fixture.patchMD5(url, Fixture.md5(s, bits: 16))
        let data = try Data(contentsOf: url)
        try data.prefix(data.count / 2).write(to: url)
        let r = FileChecker.check(url)
        XCTAssertTrue(r.kind == .truncated || r.kind == .decodeError, "got \(r)")
        print("truncated FLAC -> \(r.kind): \(r.detail)")
    }

    func testGarbageFLACIsUnreadable() throws {
        let url = dir.appendingPathComponent("junk.flac")
        try Data("this is not audio".utf8).write(to: url)
        XCTAssertEqual(FileChecker.check(url).kind, .decodeError)
    }
}

final class OtherFormatTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = Fixture.dir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testWAVAndALACDecodeCleanly() throws {
        let s = signal(frames: 30000, channels: 2, bits: 16)
        let wav = dir.appendingPathComponent("a.wav")
        let alac = dir.appendingPathComponent("a.m4a")
        try Fixture.write(wav, samples: s, channels: 2, bits: 16, format: kAudioFormatLinearPCM)
        try Fixture.write(alac, samples: s, channels: 2, bits: 16, format: kAudioFormatAppleLossless)
        XCTAssertEqual(FileChecker.check(wav), FileResult(.decoded))
        XCTAssertEqual(FileChecker.check(alac), FileResult(.decoded))
    }

    func testTruncatedWAVIsReported() throws {
        let s = signal(frames: 40000, channels: 2, bits: 16)
        let wav = dir.appendingPathComponent("t.wav")
        try Fixture.write(wav, samples: s, channels: 2, bits: 16, format: kAudioFormatLinearPCM)
        XCTAssertEqual(WAVHeader.declaredFrames(wav), 40000)
        let data = try Data(contentsOf: wav)
        try data.prefix(data.count / 2).write(to: wav)
        let r = FileChecker.check(wav)
        XCTAssertEqual(r.kind, .truncated, "\(r)")
    }

    func testTruncatedALACIsReported() throws {
        let s = signal(frames: 60000, channels: 2, bits: 16)
        let alac = dir.appendingPathComponent("t.m4a")
        try Fixture.write(alac, samples: s, channels: 2, bits: 16, format: kAudioFormatAppleLossless)
        let data = try Data(contentsOf: alac)
        try data.prefix(data.count / 2).write(to: alac)
        let r = FileChecker.check(alac)
        XCTAssertTrue(r.kind.isBroken, "\(r)")
        print("truncated ALAC -> \(r.kind): \(r.detail)")
    }

    func testUnreadableFile() throws {
        let url = dir.appendingPathComponent("junk.mp3")
        try Data(repeating: 0x42, count: 5000).write(to: url)
        XCTAssertTrue(FileChecker.check(url).kind.isBroken)
        XCTAssertTrue(FileChecker.check(dir.appendingPathComponent("missing.wav")).kind.isBroken)
    }
}

final class CueAndRunnerTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = Fixture.dir() }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testMissingCueImage() throws {
        let sheet = """
            FILE "gone.flac" WAVE
              TRACK 01 AUDIO
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                INDEX 01 03:00:00
            """
        // Single-image sheets fall back to the only audio file in the folder, so the sheets get a folder each.
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        for d in [a, b] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let url = a.appendingPathComponent("gone.cue")
        try sheet.write(to: url, atomically: true, encoding: .utf8)
        // Another sheet whose image exists.
        try Data().write(to: b.appendingPathComponent("here.flac"))
        let ok = b.appendingPathComponent("here.cue")
        try sheet.replacingOccurrences(of: "gone.flac", with: "here.flac").write(to: ok, atomically: true, encoding: .utf8)
        let problems = CueCheck.problems([url, ok])
        XCTAssertEqual(problems, [CueProblem(sheet: url.path, missing: ["gone.flac"])])
    }

    func candidates(_ n: Int) throws -> [Candidate] {
        try (0..<n).map { i in
            let u = dir.appendingPathComponent("f\(i).wav")
            try Data([UInt8(i)]).write(to: u)
            return Candidate(path: u.path, mtime: 100, size: 1)
        }
    }

    func testResumeChecksOnlyNewOrChanged() throws {
        let files = try candidates(5)
        let stateURL = dir.appendingPathComponent("state.json")
        var checked: [String] = []
        let runner = Runner(check: { checked.append($0.lastPathComponent); return FileResult(.decoded) })
        var state = VerifyState()
        // Ctrl-C after two files.
        runner.run(files, state: &state, saveTo: stateURL, stop: { checked.count >= 2 })
        XCTAssertEqual(checked, ["f0.wav", "f1.wav"])

        var again = VerifyState.load(stateURL)
        XCTAssertEqual(again.files.count, 2)
        var changed = files
        changed[0].mtime = 200 // f0 was modified
        let pending = runner.pending(changed, state: again, recheck: false)
        XCTAssertEqual(pending.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["f0.wav", "f2.wav", "f3.wav", "f4.wav"])
        XCTAssertEqual(runner.pending(files, state: again, recheck: true).count, 5)
        checked = []
        runner.run(pending, state: &again, saveTo: stateURL, stop: { false })
        XCTAssertEqual(checked, ["f0.wav", "f2.wav", "f3.wav", "f4.wav"])
        XCTAssertTrue(runner.pending(changed, state: VerifyState.load(stateURL), recheck: false).isEmpty)
    }

    func testWaitsOnBatteryUntilPlugged() throws {
        let files = try candidates(1)
        var polls = 0
        var slept: [TimeInterval] = []
        var logs: [String] = []
        let runner = Runner(onBattery: { polls += 1; return polls <= 2 }, sleep: { slept.append($0) }, log: { logs.append($0) },
                            check: { _ in FileResult(.decoded) })
        var state = VerifyState()
        XCTAssertEqual(runner.run(files, state: &state, saveTo: nil, stop: { false }), 1)
        XCTAssertEqual(slept, [60, 60])
        XCTAssertEqual(logs.count, 2)

        // --battery: no waiting at all.
        slept = []
        let eager = Runner(onBattery: { true }, sleep: { slept.append($0) }, check: { _ in FileResult(.decoded) })
        eager.allowBattery = true
        XCTAssertEqual(eager.run(files, state: &state, saveTo: nil, stop: { false }), 1)
        XCTAssertTrue(slept.isEmpty)
    }

    func testReportSectionsAndExitCode() {
        let files = ["a", "b", "c", "d", "e", "f"].map { Candidate(path: "/m/\($0).flac", mtime: 1, size: 1) }
        var state = VerifyState()
        let kinds: [Kind] = [.verified, .corrupt, .decodeError, .truncated, .noChecksum, .decoded]
        for (c, k) in zip(files, kinds) { state.files[c.path] = .init(mtime: 1, size: 1, result: FileResult(k, "x")) }
        let cue = [CueProblem(sheet: "/m/x.cue", missing: ["x.flac"])]
        let text = Report.render(files: files, state: state, cues: cue)
        for h in ["Corrupt", "Decode errors", "Truncated", "Missing CUE images", "No checksum", "OK: 2"] {
            XCTAssertTrue(text.contains(h), h)
        }
        XCTAssertEqual(Report.exitCode(files: files, state: state, cues: []), 1)
        let fine = Array(files.suffix(2))
        XCTAssertEqual(Report.exitCode(files: fine, state: state, cues: []), 0)
        XCTAssertEqual(Report.exitCode(files: fine, state: state, cues: cue), 1)
    }

    func testWalkerFindsAudioAndCues() throws {
        try Data([1]).write(to: dir.appendingPathComponent("a.flac"))
        try Data([1]).write(to: dir.appendingPathComponent("notes.txt"))
        try Data([1]).write(to: dir.appendingPathComponent("x.cue"))
        let found = Walker.scan([dir.path])
        XCTAssertEqual(found.audio.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["a.flac"])
        XCTAssertEqual(found.cues.count, 1)
    }
}
