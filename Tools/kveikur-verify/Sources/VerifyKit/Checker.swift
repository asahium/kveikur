import AVFAudio
import CryptoKit
import Foundation
import KveikurCore

public enum Kind: String, Codable, Sendable {
    /// FLAC whose decoded samples match the MD5 in STREAMINFO.
    case verified
    /// Decoded to the end without errors, no checksum to compare (every format but FLAC).
    case decoded
    /// FLAC that decoded fine but stores no MD5 (all zeros).
    case noChecksum
    case corrupt
    case decodeError
    case truncated

    public var isBroken: Bool { self == .corrupt || self == .decodeError || self == .truncated }
}

public struct FileResult: Codable, Equatable, Sendable {
    public var kind: Kind
    public var detail: String

    public init(_ kind: Kind, _ detail: String = "") {
        self.kind = kind
        self.detail = detail
    }
}

public enum FileChecker {
    static let chunkFrames: AVAudioFrameCount = 16384

    /// Decodes the whole file. FLAC is also compared with the MD5 stored in STREAMINFO.
    public static func check(_ url: URL) -> FileResult {
        if url.pathExtension.lowercased() == "flac" { return checkFLAC(url) }
        return checkDecoded(url)
    }

    static func head(_ url: URL, _ count: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: count)
    }

    // MARK: FLAC

    static func checkFLAC(_ url: URL) -> FileResult {
        guard let first = head(url, 1 << 16) else { return FileResult(.decodeError, "unreadable: can't open the file") }
        // An ID3v2 tag in front can be larger than the first read; look further for STREAMINFO then.
        var data = first
        if let info = FLACStreamInfo.parse(data) { return checkFLAC(url, info) }
        if data.starts(with: [0x49, 0x44, 0x33]), let more = head(url, 1 << 24) { data = more }
        guard let info = FLACStreamInfo.parse(data) else { return FileResult(.decodeError, "no STREAMINFO: not a FLAC stream") }
        return checkFLAC(url, info)
    }

    static func checkFLAC(_ url: URL, _ info: FLACStreamInfo) -> FileResult {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt32, interleaved: true)
        } catch {
            return FileResult(.decodeError, "unreadable: \(error.localizedDescription)")
        }
        let channels = Int(file.processingFormat.channelCount)
        guard channels == info.channels else {
            return FileResult(.decodeError, "decoder reports \(channels) channels, STREAMINFO says \(info.channels)")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames) else {
            return FileResult(.decodeError, "can't allocate a decode buffer")
        }
        var md5 = Insecure.MD5()
        var frames: Int64 = 0
        var bytes: [UInt8] = []
        while true {
            var failure: Error?
            var got: AVAudioFrameCount = 0
            // Reading at the end of the file throws, so stop at the length it declares.
            if file.framePosition >= file.length { break }
            autoreleasepool {
                do {
                    try file.read(into: buffer, frameCount: chunkFrames)
                    got = buffer.frameLength
                } catch { failure = error }
            }
            if let failure {
                let early = (failure as NSError).code == -39 ? " (stream ended early: cut short or damaged)" : ""
                return FileResult(.decodeError, "decode error after \(frames) of \(info.totalSamples) frames\(early): \(failure.localizedDescription)")
            }
            guard got > 0, let p = buffer.int32ChannelData?[0] else { break }
            let samples = UnsafeMutableBufferPointer(start: p, count: Int(got) * channels)
            FLACPacking.unjustify(samples, bitsPerSample: info.bitsPerSample)
            bytes.removeAll(keepingCapacity: true)
            FLACPacking.pack(UnsafeBufferPointer(samples), bitsPerSample: info.bitsPerSample, into: &bytes)
            md5.update(data: bytes)
            frames += Int64(got)
        }
        if info.totalSamples > 0, frames < info.totalSamples {
            return FileResult(.truncated, "decoded \(frames) of \(info.totalSamples) frames")
        }
        guard info.hasChecksum else { return FileResult(.noChecksum, "STREAMINFO MD5 is not set") }
        let got = Array(md5.finalize())
        if got == info.md5 { return FileResult(.verified, "MD5 matches") }
        return FileResult(.corrupt, "MD5 mismatch: stored \(hex(info.md5)), decoded \(hex(got))")
    }

    static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

    // MARK: Everything else

    static func checkDecoded(_ url: URL) -> FileResult {
        let decoder: AudioDecoder
        do {
            decoder = try DecoderFactory.makeDecoder(for: url)
        } catch {
            return FileResult(.decodeError, "unreadable: \(error.localizedDescription)")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: chunkFrames) else {
            return FileResult(.decodeError, "can't allocate a decode buffer")
        }
        var frames: Int64 = 0
        while true {
            var failure: Error?
            var more = false
            autoreleasepool {
                do { more = try decoder.read(into: buffer) } catch { failure = error }
            }
            if let failure {
                return FileResult(.decodeError, "decode error after \(frames) frames: \(failure.localizedDescription)")
            }
            guard more else { break }
            frames += Int64(buffer.frameLength)
        }
        var declared = decoder.lengthFrames
        if let wav = WAVHeader.declaredFrames(url) { declared = max(declared, wav) }
        // Lossy formats estimate their length from the bitrate, so allow a margin there.
        let lossy = ["mp3", "aac", "adts", "ogg", "oga", "opus"].contains(url.pathExtension.lowercased())
        let margin: Int64 = lossy ? declared / 50 + 4608 : 0
        if frames + margin < declared {
            return FileResult(.truncated, "decoded \(frames) of \(declared) frames")
        }
        if frames == 0 { return FileResult(.decodeError, "no audio decoded") }
        return FileResult(.decoded)
    }
}

/// What a WAV header promises, so a file cut short is noticed even when the decoder trusts what is left.
enum WAVHeader {
    static func declaredFrames(_ url: URL) -> Int64? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let top = try? h.read(upToCount: 12), top.count == 12,
              String(decoding: top.prefix(4), as: UTF8.self) == "RIFF",
              String(decoding: top[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        var blockAlign = 0
        for _ in 0..<64 {
            guard let c = try? h.read(upToCount: 8), c.count == 8 else { return nil }
            let id = String(decoding: c.prefix(4), as: UTF8.self)
            let size = c.dropFirst(4).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << UInt64(8 * $1.offset) }
            if id == "data" {
                guard blockAlign > 0, size > 0, size != 0xFFFF_FFFF else { return nil }
                return Int64(size) / Int64(blockAlign)
            }
            if id == "fmt ", let f = try? h.read(upToCount: Int(min(size, 64))), f.count >= 14 {
                blockAlign = Int(f[12]) | Int(f[13]) << 8
                let rest = Int64(size) - Int64(f.count) + Int64(size & 1)
                guard rest >= 0, (try? h.seek(toOffset: h.offset() + UInt64(rest))) != nil else { return nil }
                continue
            }
            guard (try? h.seek(toOffset: h.offset() + size + (size & 1))) != nil else { return nil }
        }
        return nil
    }
}
