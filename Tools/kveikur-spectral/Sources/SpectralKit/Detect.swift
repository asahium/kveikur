import AVFAudio
import Foundation
import KveikurCore

public struct Flag: Codable, Equatable {
    public enum Kind: String, Codable {
        case lossyTranscode = "likely-lossy-transcode"
        case upsampled = "likely-upsampled"
        case paddedBitDepth = "padded-bit-depth"
    }

    public var kind: Kind
    /// 0...1; how well the evidence fits the pattern, not a probability.
    public var confidence: Double
    public var evidence: String
}

public struct TrackReport: Codable {
    public var codec: String
    public var lossless: Bool
    public var sampleRate: Double
    public var bitDepth: Int
    public var cutoffHz: Double?
    public var cliffDepthDB: Double
    public var transitionWidthHz: Double
    public var noiseFloorDB: Double
    public var windows: Int
    /// Only for 24-bit files: whether the 8 low bits are zero in every sample.
    public var lowByteZero: Bool?
    public var flags: [Flag]
    public var note: String?
}

public enum Detect {
    public static let minimumConfidence = 0.5

    /// 0 at `a`, 1 at `b`.
    static func ramp(_ x: Double, _ a: Double, _ b: Double) -> Double { max(0, min(1, (x - a) / (b - a))) }

    public static func khz(_ hz: Double) -> String { String(format: "%.1f kHz", hz / 1000) }

    /// Flags from a cutoff estimate. Measurements describe the signal: a sharp cutoff is what lossy encoders leave,
    /// but a mastering low-pass or an old converter can leave the same, hence "likely" and a confidence.
    public static func spectralFlags(_ c: Spectral.Cutoff, rate: Double, lossless: Bool) -> [Flag] {
        // Below 25 dB the edge is a soft roll-off into the noise floor, not a cliff.
        guard lossless, let fc = c.hz, c.depthDB >= 25 else { return [] }
        let nyquist = rate / 2
        let sharp = 0.5 * ramp(c.depthDB, 20, 50) + 0.5 * ramp(1500 - c.widthHz, 0, 1000)
        let shape = String(format: "cutoff at %@, level falls %.0f dB to the noise floor within %.1f kHz", khz(fc), c.depthDB, c.widthHz / 1000)
        var flags: [Flag] = []

        var upsampled: Flag?
        if rate >= 88_200, fc <= 24_500, fc >= 8000 {
            upsampled = Flag(kind: .upsampled, confidence: sharp,
                             evidence: "\(Int(rate / 100) / 10) kHz file with no content above \(khz(fc)) (Nyquist \(khz(nyquist))); \(shape)")
        }
        if let u = upsampled, u.confidence >= minimumConfidence { flags.append(u) }

        // Encoder low-passes: about 16, 19 and 20 kHz are the common ones; elsewhere the fit is a little weaker.
        let typical = [16_000.0, 19_000, 20_000].contains { abs(fc - $0) <= 600 }
        // Around 20 kHz and above, old converters and mastering filters make the same edge in genuine lossless files.
        let caution = fc >= 19_500 ? 0.8 : 1.0
        let confidence = sharp * (typical ? 1.0 : 0.8) * caution
        let wellBelowNyquist = fc < 20_700 && fc < 0.93 * nyquist
        // At high rates a cut near 20-22 kHz is explained by the upsampling flag already.
        let coveredByUpsample = upsampled.map { $0.confidence >= minimumConfidence && fc >= 19_500 } ?? false
        if wellBelowNyquist, !coveredByUpsample, fc >= 5000, confidence >= minimumConfidence {
            flags.append(Flag(kind: .lossyTranscode, confidence: confidence,
                              evidence: "sharp \(shape)" + (typical ? "; a common encoder low-pass" : "")))
        }
        return flags
    }

    /// Verdict on whether an integer 24-bit stream is really 16-bit data shifted up.
    /// `nonzero` is the number of non-zero samples seen, `lowByteSet` whether any sample had a non-zero low byte.
    public static func paddedFlag(lowByteSet: Bool, nonzero: Int, scanned: Int) -> Flag? {
        // A silent file can't tell; a real 24-bit file with all low bytes zero over many samples is not by chance.
        let confidence = min(1, Double(nonzero) / 50_000)
        guard !lowByteSet, confidence >= minimumConfidence else { return nil }
        return Flag(kind: .paddedBitDepth, confidence: confidence,
                    evidence: "8 low bits are zero in all \(scanned) samples (\(nonzero) non-zero): effectively 16-bit")
    }

    public static func analyze(url: URL, codec: String = "", lossless: Bool, bitDepth: Int? = nil) throws -> TrackReport {
        let decoder = try DecoderFactory.makeDecoder(for: url)
        let format = decoder.processingFormat
        let rate = format.sampleRate
        let depth = bitDepth.flatMap { $0 > 0 ? $0 : nil } ?? fileBitDepth(url)
        let n = Spectral.fftSize
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { throw NSError(domain: "Kveikur", code: 1) }
        let avg = try Spectral.average(rate: rate, length: decoder.lengthFrames) { start in
            try decoder.seek(to: start)
            guard try decoder.read(into: buffer), Int(buffer.frameLength) == n, let data = buffer.floatChannelData else { return nil }
            return (0..<Int(format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: n)) }
        }
        let (levels, width) = Spectral.bandLevels(avg)
        let cut = Spectral.estimateCutoff(levels: levels, bandHz: width, nyquist: rate / 2)
        var report = TrackReport(codec: codec, lossless: lossless, sampleRate: rate, bitDepth: depth, cutoffHz: cut.hz,
                                 cliffDepthDB: cut.depthDB, transitionWidthHz: cut.widthHz, noiseFloorDB: cut.floorDB,
                                 windows: avg.windows, lowByteZero: nil, flags: spectralFlags(cut, rate: rate, lossless: lossless))
        if !lossless, let fc = cut.hz {
            report.note = "lossy codec; cutoff at \(khz(fc))"
        }
        if lossless, depth == 24 {
            let r = try scanLowByte(url: url)
            report.lowByteZero = r.nonzero > 0 ? !r.lowByteSet : nil
            if let f = paddedFlag(lowByteSet: r.lowByteSet, nonzero: r.nonzero, scanned: r.scanned) { report.flags.append(f) }
        }
        return report
    }

    /// Reads the integer samples of a 24-bit file (float32 holds them exactly) until a non-zero low byte shows up.
    static func scanLowByte(url: URL) throws -> (lowByteSet: Bool, nonzero: Int, scanned: Int) {
        let decoder = try DecoderFactory.makeDecoder(for: url)
        let format = decoder.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536) else { throw NSError(domain: "Kveikur", code: 1) }
        var nonzero = 0, scanned = 0
        while try decoder.read(into: buffer), let data = buffer.floatChannelData {
            let frames = Int(buffer.frameLength)
            for c in 0..<Int(format.channelCount) {
                let p = data[c]
                for i in 0..<frames {
                    let v = Int32((p[i] * 8_388_608).rounded())
                    if v & 0xFF != 0 { return (true, nonzero + 1, scanned + 1) }
                    if v != 0 { nonzero += 1 }
                    scanned += 1
                }
            }
        }
        return (false, nonzero, scanned)
    }

    /// Bits per channel of the file's own format, when the index doesn't know.
    static func fileBitDepth(_ url: URL) -> Int {
        guard let f = try? AVAudioFile(forReading: CueTrackRef.audioFile(url)) else { return 0 }
        return Int(f.fileFormat.streamDescription.pointee.mBitsPerChannel)
    }
}
