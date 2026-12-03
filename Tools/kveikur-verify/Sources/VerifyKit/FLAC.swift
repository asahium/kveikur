import Foundation

/// The fields of a FLAC STREAMINFO block that the check needs.
public struct FLACStreamInfo: Equatable {
    public var sampleRate: Int
    public var channels: Int
    public var bitsPerSample: Int
    /// 0 means "unknown".
    public var totalSamples: Int64
    public var md5: [UInt8]

    /// An all-zero MD5 means the encoder did not compute one.
    public var hasChecksum: Bool { md5.contains { $0 != 0 } }

    /// Bytes per sample in the MD5 input: ceil(bits / 8).
    public var bytesPerSample: Int { (bitsPerSample + 7) / 8 }

    public init(sampleRate: Int, channels: Int, bitsPerSample: Int, totalSamples: Int64, md5: [UInt8]) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.totalSamples = totalSamples
        self.md5 = md5
    }

    /// Offset of the 16 MD5 bytes inside a file, or nil when there is no STREAMINFO at the start.
    public static func md5Offset(in head: Data) -> Int? {
        let b = [UInt8](head)
        guard let i = start(b), b.count >= i + 4 + 4 + 34 else { return nil }
        return i + 4 + 4 + 18
    }

    /// Offset of the "fLaC" marker; an ID3v2 tag in front is skipped.
    private static func start(_ b: [UInt8]) -> Int? {
        var i = 0
        if b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
            i = 10 + (Int(b[6] & 0x7F) << 21 | Int(b[7] & 0x7F) << 14 | Int(b[8] & 0x7F) << 7 | Int(b[9] & 0x7F))
        }
        guard b.count >= i + 8, Array(b[i..<i + 4]) == [0x66, 0x4C, 0x61, 0x43] else { return nil }
        return i
    }

    /// Reads STREAMINFO from the start of a FLAC file. nil if there is none.
    public static func parse(_ head: Data) -> FLACStreamInfo? {
        let b = [UInt8](head)
        guard var i = start(b), b.count >= i + 4 + 4 + 34 else { return nil }
        i += 4
        guard b[i] & 0x7F == 0, Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) == 34 else { return nil }
        let s = Array(b[(i + 4)..<(i + 38)])
        // 16 min block, 16 max block, 24 min frame, 24 max frame, then 20 + 3 + 5 + 36 bits.
        var packed: UInt64 = 0
        for k in 10..<18 { packed = packed << 8 | UInt64(s[k]) }
        let info = FLACStreamInfo(
            sampleRate: Int(packed >> 44), channels: Int((packed >> 41) & 7) + 1,
            bitsPerSample: Int((packed >> 36) & 31) + 1, totalSamples: Int64(packed & 0xF_FFFF_FFFF),
            md5: Array(s[18..<34]))
        return info.sampleRate > 0 ? info : nil
    }
}

/// Packs integer samples the way the FLAC format defines the MD5 input: interleaved, signed little-endian,
/// `ceil(bits / 8)` bytes per sample.
public enum FLACPacking {
    /// `samples` are right-justified values (a 16-bit sample is in -32768...32767).
    public static func pack(_ samples: UnsafeBufferPointer<Int32>, bitsPerSample bits: Int, into out: inout [UInt8]) {
        let n = (bits + 7) / 8
        out.reserveCapacity(out.count + samples.count * n)
        for s in samples {
            for k in 0..<n { out.append(UInt8(truncatingIfNeeded: s >> Int32(8 * k))) }
        }
    }

    /// Core Audio hands out Int32 samples left-justified (a 16-bit sample sits in the top 16 bits).
    public static func unjustify(_ samples: UnsafeMutableBufferPointer<Int32>, bitsPerSample bits: Int) {
        let shift = Int32(32 - min(max(bits, 1), 32))
        guard shift > 0 else { return }
        for i in samples.indices { samples[i] >>= shift }
    }
}
