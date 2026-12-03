import Foundation
import KveikurCore
@testable import LoudnessKit
import XCTest

private func sine(_ hz: Double, db: Double, seconds: Double, rate: Double = 48000, phase: Double = 0) -> [Float] {
    let a = pow(10, db / 20)
    return (0..<Int(seconds * rate)).map { Float(a * sin(2 * .pi * hz * Double($0) / rate + phase)) }
}

/// 16-bit PCM WAV.
private func writeWAV(_ url: URL, channels: [[Float]], rate: Int) throws {
    let n = channels[0].count, ch = channels.count
    var d = Data()
    func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append("RIFF".data(using: .ascii)!); u32(36 + n * ch * 2); d.append("WAVEfmt ".data(using: .ascii)!)
    u32(16); u16(1); u16(ch); u32(rate); u32(rate * ch * 2); u16(ch * 2); u16(16)
    d.append("data".data(using: .ascii)!); u32(n * ch * 2)
    for i in 0..<n { for c in 0..<ch { u16(Int(UInt16(bitPattern: Int16(max(-1, min(1, channels[c][i])) * 32767)))) } }
    try d.write(to: url)
}

final class LoudnessKitTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-loudness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testSineLoudness() {
        let x = sine(1000, db: -20, seconds: 10)
        let stereo = Loudness.measure(channels: [x, x], rate: 48000)
        XCTAssertEqual(stereo.lufs!, -20, accuracy: 0.1)
        XCTAssertEqual(stereo.replayGainDB!, 2, accuracy: 0.1)
        XCTAssertEqual(Loudness.dB(stereo.samplePeak), -20, accuracy: 0.05)
        // Mono: one channel, weight 1 -> 3 LU lower.
        XCTAssertEqual(Loudness.measure(channels: [x], rate: 48000).lufs!, -23.01, accuracy: 0.1)
    }

    func testGatingIgnoresQuietPassages() {
        let x = sine(1000, db: -20, seconds: 8) + sine(1000, db: -45, seconds: 8) + [Float](repeating: 0, count: 48000 * 4)
        XCTAssertEqual(Loudness.measure(channels: [x, x], rate: 48000).lufs!, -20, accuracy: 0.1)
    }

    func testSilenceHasNoLoudness() {
        let z = [Float](repeating: 0, count: 48000 * 3)
        let m = Loudness.measure(channels: [z, z], rate: 48000)
        XCTAssertNil(m.lufs)
        XCTAssertNil(m.replayGainDB)
    }

    func testTruePeakExceedsSamplePeak() {
        let x = sine(12000, db: 0, seconds: 2, phase: .pi / 4)
        let m = Loudness.measure(channels: [x, x], rate: 48000)
        XCTAssertEqual(Loudness.dB(m.truePeak) - Loudness.dB(m.samplePeak), 3.01, accuracy: 0.1)
    }

    func testAlbumIsPooledAndGatedNotAveraged() {
        let a = Loudness.measure(channels: [sine(1000, db: -20, seconds: 10)] * 2, rate: 48000)
        let b = Loudness.measure(channels: [sine(1000, db: -28, seconds: 10)] * 2, rate: 48000)
        let album = Loudness.album([a, b])
        XCTAssertEqual(album.lufs!, -22.4, accuracy: 0.15)
        XCTAssertNotEqual(album.lufs!, (a.lufs! + b.lufs!) / 2, accuracy: 1.0)
        XCTAssertEqual(album.samplePeak, max(a.samplePeak, b.samplePeak))
        // A very quiet track falls under the relative gate of the album and doesn't count.
        let quiet = Loudness.measure(channels: [sine(1000, db: -50, seconds: 10)] * 2, rate: 48000)
        XCTAssertEqual(Loudness.album([a, quiet]).lufs!, a.lufs!, accuracy: 0.1)
    }

    func testMeasuresAFileLikeMemory() throws {
        let x = sine(1000, db: -20, seconds: 6, rate: 44100)
        let url = dir.appendingPathComponent("tone.wav")
        try writeWAV(url, channels: [x, x], rate: 44100)
        let m = try Loudness.measure(url: url)
        XCTAssertEqual(m.lufs!, -20, accuracy: 0.1)
        XCTAssertEqual(m.seconds, 6, accuracy: 0.01)
    }

    func testSurroundIsRefused() throws {
        // The core meter has no surround weighting, so a 6-channel file must not get a made-up number.
        let url = dir.appendingPathComponent("six.wav")
        try writeWAV(url, channels: [sine(1000, db: -20, seconds: 1)] * 6, rate: 48000)
        XCTAssertThrowsError(try Loudness.measure(url: url))
    }

    func testAppCacheFormatIsReadByReplayGainStore() throws {
        let track = dir.appendingPathComponent("tone.wav")
        try writeWAV(track, channels: [sine(1000, db: -20, seconds: 5)] * 2, rate: 48000)
        let stamp = LibraryIndex.fileStamp(track.path)!
        let support = dir.appendingPathComponent("support")
        try AppReplayGainCache.merge([track.path: .init(mtime: stamp.mtime, gain: 1.9, peak: 0.25)], directory: support)
        // A second merge keeps the first entry.
        try AppReplayGainCache.merge(["/other": .init(mtime: 1, gain: 0, peak: 1)], directory: support)

        let store = ReplayGainStore(directory: support)
        let info = try XCTUnwrap(store.info(for: track))
        XCTAssertEqual(info.trackGain, 1.9)
        XCTAssertEqual(info.trackPeak, 0.25)
        XCTAssertEqual(info.source, .analysis)
        // A changed file (different mtime) is not trusted.
        try AppReplayGainCache.merge([track.path: .init(mtime: stamp.mtime - 5, gain: 1.9, peak: 0.25)], directory: support)
        XCTAssertNil(ReplayGainStore(directory: support).info(for: track))
    }

    func testAppCacheRefusesToOverwriteUnreadableFile() throws {
        let support = dir.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: AppReplayGainCache.url(directory: support))
        XCTAssertThrowsError(try AppReplayGainCache.merge(["/a": .init(mtime: 1, gain: 0, peak: 1)], directory: support))
        XCTAssertEqual(try String(contentsOf: AppReplayGainCache.url(directory: support), encoding: .utf8), "not json")
    }

    func testResultsRoundTripAndInvalidation() throws {
        var r = ResultsFile()
        r.tracks["/a/1.flac"] = .init(mtime: 10, size: 5, lufs: -9, samplePeak: 0.9, truePeak: 1.0, seconds: 3, replayGainDB: -9)
        r.albums["/a"] = .init(signature: ResultsFile.signature([("/a/1.flac", 10, 5)]), lufs: -9, samplePeak: 0.9, truePeak: 1.0, replayGainDB: -9)
        try r.save(directory: dir)
        let back = ResultsFile.load(directory: dir)
        XCTAssertTrue(back.isCurrent("/a/1.flac", mtime: 10, size: 5))
        XCTAssertFalse(back.isCurrent("/a/1.flac", mtime: 11, size: 5))
        XCTAssertFalse(back.isCurrent("/a/1.flac", mtime: 10, size: 6))
        XCTAssertEqual(back.albums["/a"]?.signature, ["/a/1.flac|10.0|5"])
    }

    func testGroupingByFolderAndCueSheet() {
        let tracks = [
            IndexedTrack(path: "/m/A/1.flac", folder: "/m/A"), IndexedTrack(path: "/m/A/2.flac", folder: "/m/A"),
            IndexedTrack(path: "/m/B/disc.cue/01", folder: "/m/B"), IndexedTrack(path: "/m/B/disc.cue/02", folder: "/m/B"),
            IndexedTrack(path: "/m/B/other.cue/01", folder: "/m/B"), IndexedTrack(path: "/x/1.flac", folder: "/x"),
        ]
        let sel = LibraryIndex.select(tracks, roots: ["/m"], limits: [])
        XCTAssertEqual(sel.count, 5)
        let groups = LibraryIndex.group(sel)
        XCTAssertEqual(groups.map(\.key), ["/m/A", "/m/B/disc.cue", "/m/B/other.cue"])
        XCTAssertEqual(groups.map(\.tracks.count), [2, 2, 1])
        XCTAssertEqual(LibraryIndex.select(tracks, roots: ["/m"], limits: ["/m/A/1.flac"]).count, 1)
        XCTAssertEqual(LibraryIndex.select(tracks, roots: ["/m"], limits: ["/m/B"]).count, 3)
    }
}

private func * (lhs: [[Float]], rhs: Int) -> [[Float]] { Array(repeating: lhs[0], count: rhs) }
