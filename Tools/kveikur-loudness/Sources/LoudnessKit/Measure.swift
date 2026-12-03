import AVFAudio
import Foundation
import KveikurCore

public struct TrackMeasurement {
    /// Integrated, gated loudness; nil when the whole track is below the gate (silence).
    public var lufs: Double?
    public var samplePeak: Float
    public var truePeak: Float
    /// 400 ms block powers before gating, for album loudness.
    public var blocks: [Double]
    public var seconds: Double

    /// ReplayGain 2.0: reference level -18 LUFS.
    public var replayGainDB: Double? { lufs.map { Loudness.referenceLUFS - $0 } }
}

public struct AlbumMeasurement {
    public var lufs: Double?
    public var samplePeak: Float
    public var truePeak: Float
    public var replayGainDB: Double? { lufs.map { Loudness.referenceLUFS - $0 } }
}

public enum Loudness {
    public static let referenceLUFS = -18.0

    public static func dB(_ linear: Float) -> Double { 20 * log10(max(Double(linear), 1e-9)) }

    /// Streams `url` through the loudness and true-peak meters; one pass, flat memory.
    public static func measure(url: URL) throws -> TrackMeasurement {
        let decoder = try DecoderFactory.makeDecoder(for: url)
        let format = decoder.processingFormat
        guard format.channelCount <= 2 else {
            throw NSError(domain: "Kveikur", code: 20, userInfo: [NSLocalizedDescriptionKey:
                "\(format.channelCount) channels: only mono and stereo are measured (no surround weighting)"])
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536) else { throw NSError(domain: "Kveikur", code: 1) }
        let acc = Accumulator(rate: format.sampleRate, channels: Int(format.channelCount))
        while try decoder.read(into: buffer) {
            acc.feed(buffer)
        }
        return acc.result()
    }

    /// Same engines on in-memory samples (one array per channel).
    public static func measure(channels: [[Float]], rate: Double) -> TrackMeasurement {
        let acc = Accumulator(rate: rate, channels: channels.count)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels.count), interleaved: false)!
        let n = channels.first?.count ?? 0
        var start = 0
        while start < n {
            let len = min(65536, n - start)
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(len))!
            buf.frameLength = AVAudioFrameCount(len)
            for c in channels.indices {
                channels[c].withUnsafeBufferPointer { buf.floatChannelData![c].update(from: $0.baseAddress! + start, count: len) }
            }
            acc.feed(buf)
            start += len
        }
        return acc.result()
    }

    /// Album loudness over all audio of the tracks: the blocks are pooled and gated together (not the mean of track values);
    /// album peaks are the largest track peaks.
    public static func album(_ tracks: [TrackMeasurement]) -> AlbumMeasurement {
        let pooled = tracks.flatMap(\.blocks)
        return AlbumMeasurement(lufs: LoudnessMeter.integrated(blockPowers: pooled).map(Double.init),
                                samplePeak: tracks.map(\.samplePeak).max() ?? 0,
                                truePeak: tracks.map(\.truePeak).max() ?? 0)
    }

    private final class Accumulator {
        let meter: LoudnessMeter
        let peaks: TruePeakMeter
        let rate: Double
        let channels: Int
        var frames = 0

        init(rate: Double, channels: Int) {
            self.rate = rate
            self.channels = channels
            meter = LoudnessMeter(sampleRate: rate, channels: channels)
            peaks = TruePeakMeter(channels: channels)
        }

        func feed(_ buffer: AVAudioPCMBuffer) {
            guard let data = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            meter.process(data, frames: n)
            for c in 0..<channels { peaks.process(channel: c, data[c], frames: n) }
            frames += n
        }

        func result() -> TrackMeasurement {
            TrackMeasurement(lufs: meter.integrated().map(Double.init), samplePeak: peaks.samplePeak, truePeak: peaks.truePeak,
                             blocks: meter.blockPowers(), seconds: Double(frames) / rate)
        }
    }
}
