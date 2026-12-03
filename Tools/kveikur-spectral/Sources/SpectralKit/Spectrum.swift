import AVFAudio
import Foundation
import KveikurCore

/// Long-term average spectrum of a track and the estimate of its effective high-frequency cutoff.
public enum Spectral {
    public static let fftSize = 8192
    public static let maxWindows = 48
    /// Width of the bands the spectrum is reduced to before looking for the cutoff.
    public static let bandHz = 200.0

    public struct Average {
        public var rate: Double
        /// Mean power per FFT bin (fftSize / 2 bins, 0 ... Nyquist), averaged over windows and channels.
        public var power: [Double]
        public var windows: Int
    }

    /// Windows spread evenly over the track (no more than `maxWindows`, never overlapping more than the track forces),
    /// Hann-windowed, power averaged over windows and channels. Windows that are digital silence are skipped.
    /// `read(start)` returns `fftSize` frames of every channel starting at `start`, or nil.
    public static func average(rate: Double, length: Int64, read: (Int64) throws -> [[Float]]?) throws -> Average {
        let n = Int64(fftSize)
        guard length >= n else { throw SpectralError.tooShort }
        let count = Int(min(Int64(maxWindows), max(1, length / n)))
        let fft = PowerSpectrum(size: fftSize)
        var acc = [Double](repeating: 0, count: fftSize / 2)
        var scratch: [Float] = []
        var used = 0
        for i in 0..<count {
            let start = count == 1 ? 0 : Int64(Double(i) / Double(count - 1) * Double(length - n))
            guard let channels = try read(start), !channels.isEmpty, channels.allSatisfy({ $0.count == fftSize }) else { continue }
            var energy = 0.0
            for ch in channels { for v in ch { energy += Double(v * v) } }
            guard energy / Double(fftSize * channels.count) > 1e-8 else { continue } // below -80 dBFS rms
            for ch in channels {
                ch.withUnsafeBufferPointer { fft.power($0.baseAddress!, into: &scratch) }
                for k in 0..<scratch.count { acc[k] += Double(scratch[k]) / Double(channels.count) }
            }
            used += 1
        }
        guard used >= 4 else { throw SpectralError.silent }
        return Average(rate: rate, power: acc.map { $0 / Double(used) }, windows: used)
    }

    /// Mean power per band in dB and the actual band width in Hz (about `bandHz`, a whole number of bins).
    public static func bandLevels(_ avg: Average) -> (levels: [Double], bandHz: Double) {
        let binHz = avg.rate / Double(fftSize)
        let per = max(4, Int((bandHz / binHz).rounded()))
        var out: [Double] = []
        var i = 1 // skip DC
        while i + per <= avg.power.count {
            let mean = avg.power[i..<(i + per)].reduce(0, +) / Double(per)
            out.append(10 * log10(max(mean, 1e-18)))
            i += per
        }
        return (out, Double(per) * binHz)
    }

    public struct Cutoff: Codable, Equatable {
        /// Frequency where the level is halfway (in dB) between the passband just below and the noise floor above.
        public var hz: Double?
        /// Drop from the passband below the cutoff to the noise floor above it.
        public var depthDB: Double
        /// Frequency span in which the level falls from 80 % to 20 % of that drop.
        public var widthHz: Double
        public var floorDB: Double
        public var passbandDB: Double
    }

    /// Looks for the highest frequency that still stands out of the noise floor, and how abrupt the fall is.
    /// The floor is the median of the top 7 % of the spectrum, so a file with content up to Nyquist has no cutoff.
    public static func estimateCutoff(levels: [Double], bandHz: Double = Spectral.bandHz, nyquist: Double) -> Cutoff {
        let n = levels.count
        let none = Cutoff(hz: nil, depthDB: 0, widthHz: 0, floorDB: levels.last ?? 0, passbandDB: levels.last ?? 0)
        guard n >= 20 else { return none }
        func hz(_ i: Int) -> Double { (Double(i) + 0.5) * bandHz }
        func median(_ a: ArraySlice<Double>) -> Double { a.sorted()[a.count / 2] }
        let topStart = max(1, Int(Double(n) * 0.93))
        let floor = median(levels[topStart...])
        // Highest band standing 10 dB above the floor, with its lower neighbour too (a lone spur doesn't count).
        var edge = n - 1
        while edge >= 1, !(levels[edge] > floor + 10 && levels[edge - 1] > floor + 10) { edge -= 1 }
        // Content up to the top of the spectrum: no cutoff to speak of.
        guard edge >= 1, edge < topStart - 1 else {
            return Cutoff(hz: nil, depthDB: 0, widthHz: 0, floorDB: floor, passbandDB: median(levels[(n / 3)..<topStart]))
        }
        let lo = max(0, edge - Int(2000 / bandHz)), hi = max(lo + 1, edge - Int(500 / bandHz) + 1)
        let pass = median(levels[lo..<min(hi, n)])
        let depth = pass - floor
        let mid = floor + depth / 2
        var fc = edge
        while fc > 0, levels[fc] < mid { fc -= 1 }
        let upper = floor + 0.2 * depth, lower = pass - 0.2 * depth
        var up = fc
        while up < n - 1, levels[up] > upper { up += 1 }
        var down = fc
        while down > 0, levels[down] < lower { down -= 1 }
        return Cutoff(hz: hz(fc), depthDB: depth, widthHz: hz(up) - hz(down), floorDB: floor, passbandDB: pass)
    }
}

public enum SpectralError: Error, LocalizedError {
    case tooShort, silent

    public var errorDescription: String? {
        switch self {
        case .tooShort: return "shorter than one analysis window"
        case .silent: return "too little audio above -80 dBFS"
        }
    }
}
