import Foundation

/// True peak per ITU-R BS.1770-4 Annex 2: 4x oversampling with a 48-tap polyphase FIR (12 taps per phase),
/// then the largest absolute value. The filter is applied at any sample rate; it is more than the Annex asks
/// for at 96 kHz and above, which only makes the estimate slightly more conservative.
public final class TruePeakMeter {
    private static let phases: [[Double]] = {
        let p0: [Double] = [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
                            0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, 0.0083007812500]
        let p1: [Double] = [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
                            0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375]
        // The other two phases are the time-reversed first two.
        return [p0, p1, p1.reversed(), p0.reversed()]
    }()

    private let taps = 12
    private var history: [[Double]]
    private var pos: [Int]
    public private(set) var samplePeak: Float = 0
    public private(set) var truePeak: Float = 0

    public init(channels: Int) {
        history = Array(repeating: [Double](repeating: 0, count: 24), count: max(1, channels))
        pos = Array(repeating: 0, count: max(1, channels))
    }

    /// Feeds `frames` samples of channel `c`; call in time order within a channel.
    public func process(channel c: Int, _ x: UnsafePointer<Float>, frames: Int) {
        let h = Self.phases
        var sp = samplePeak, tp = truePeak
        history[c].withUnsafeMutableBufferPointer { ring in
            var w = pos[c]
            for i in 0..<frames {
                let v = x[i]
                let a = abs(v)
                if a > sp { sp = a }
                // The ring is stored twice so the last 12 samples are always contiguous.
                ring[w] = Double(v)
                ring[w + taps] = Double(v)
                w = (w + 1) % taps
                // Newest sample sits at ring[w + taps - 1]; y = sum h[k] * x[n-k].
                for p in 0..<4 {
                    var acc = 0.0
                    let hp = h[p]
                    for k in 0..<taps { acc += hp[k] * ring[w + taps - 1 - k] }
                    let m = Float(abs(acc))
                    if m > tp { tp = m }
                }
            }
            pos[c] = w
        }
        samplePeak = sp
        truePeak = max(tp, sp)
    }

    public static func measure(_ channels: [[Float]]) -> (samplePeak: Float, truePeak: Float) {
        let m = TruePeakMeter(channels: channels.count)
        for (c, x) in channels.enumerated() where !x.isEmpty {
            x.withUnsafeBufferPointer { m.process(channel: c, $0.baseAddress!, frames: x.count) }
        }
        return (m.samplePeak, m.truePeak)
    }
}
