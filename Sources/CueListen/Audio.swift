import Accelerate
import AVFoundation

public enum ListenError: LocalizedError {
    case noAudio(String), noStems, noMatch, model(String), noVocals, cancelled

    public var errorDescription: String? {
        switch self {
        case .noAudio(let name): "Couldn't read any sound from “\(name)”."
        case .noStems: "This song's audio isn't downloaded. Open it once in Prime, then try again."
        case .noMatch: "This recording doesn't line up with the song in Prime from start to finish. "
            + "It's probably a live, radio or different-tempo version. Try another one."
        case .model(let why): "Couldn't start listening: \(why)"
        case .noVocals: "No singing was found that matches these slides."
        case .cancelled: "Stopped."
        }
    }
}

/// Mono audio at 16 kHz, what whisper listens to.
public enum Audio {
    public static let rate = 16_000

    /// The sound of an audio or video file.
    public static func load(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { throw ListenError.noAudio(url.lastPathComponent) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw ListenError.noAudio(url.lastPathComponent) }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let bytes = CMBlockBufferGetDataLength(block)
            let start = samples.count
            samples.append(contentsOf: repeatElement(0, count: bytes / 4))
            samples.withUnsafeMutableBytes {
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes / 4 * 4,
                                               destination: $0.baseAddress! + start * 4)
            }
            try Task.checkCancellation()
        }
        guard reader.status == .completed, !samples.isEmpty else { throw ListenError.noAudio(url.lastPathComponent) }
        return samples
    }

    static func fit(_ x: [Float], _ count: Int) -> [Float] {
        x.count >= count ? Array(x.prefix(count)) : x + [Float](repeating: 0, count: count - x.count)
    }

    static func peak(_ x: ArraySlice<Float>) -> Float {
        x.withUnsafeBufferPointer { vDSP.maximumMagnitude($0) }
    }
}

/// Power-of-two complex FFT.
final class FFT {
    let n: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup

    init(_ n: Int) {
        self.n = n
        log2n = vDSP_Length(n.trailingZeroBitCount)
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func run(_ re: inout [Float], _ im: inout [Float], inverse: Bool = false) {
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(setup, &split, 1, log2n, FFTDirection(inverse ? FFT_INVERSE : FFT_FORWARD))
            }
        }
    }
}

/// Finds where a recording sits against Prime's stems, and takes the instruments out of it.
public enum Vocals {
    /// How many samples later `x` appears in `ref` (negative: earlier), and how clear the match is:
    /// the correlation peak over its standard deviation.
    static func lag(_ ref: ArraySlice<Float>, _ x: ArraySlice<Float>) -> (samples: Int, clarity: Float) {
        var n = 1
        while n < ref.count + x.count { n *= 2 }
        let fft = FFT(n)
        var ar = Audio.fit(Array(ref), n), ai = [Float](repeating: 0, count: n)
        var br = Audio.fit(Array(x), n), bi = ai
        fft.run(&ar, &ai)
        fft.run(&br, &bi)
        // Phase only, so loud instruments don't outweigh the rest (GCC-PHAT).
        var mean: Float = 0
        for k in 0..<n {
            let re = ar[k] * br[k] + ai[k] * bi[k], im = ai[k] * br[k] - ar[k] * bi[k]
            ar[k] = re; ai[k] = im
            let mag = (re * re + im * im).squareRoot()
            br[k] = mag
            mean += mag / Float(n)
        }
        let floor = mean * 1e-3 + 1e-20
        for k in 0..<n { ar[k] /= br[k] + floor; ai[k] /= br[k] + floor }
        fft.run(&ar, &ai, inverse: true)
        var top: Float = 0, at: vDSP_Length = 0
        vDSP_maxvi(ar, 1, &top, &at, vDSP_Length(n))
        let k = Int(at)
        return (k > n / 2 ? k - n : k, top / max(vDSP.rootMeanSquare(ar), 1e-20))
    }

    /// Samples by which the song starts later in `ref` than in Prime. Checked all through the song:
    /// another edit, tempo or performance throws rather than giving times that drift.
    static func align(_ ref: [Float], with mix: [Float]) throws -> Int {
        func quarter(_ x: [Float]) -> [Float] { vDSP.downsample(x, decimationFactor: 4, filter: [0.25, 0.25, 0.25, 0.25]) }
        let coarse = lag(quarter(ref)[...], quarter(mix)[...]).samples * 4
        let window = 20 * Audio.rate, pad = 2 * Audio.rate
        var offsets: [Int] = []
        var checked = 0
        for start in stride(from: 10 * Audio.rate, to: mix.count - window, by: 30 * Audio.rate) {
            let part = mix[start..<start + window]
            let from = start + coarse - pad
            guard from >= 0, from + window + 2 * pad <= ref.count, Audio.peak(part) > 0.0015 else { continue }
            try Task.checkCancellation()
            let found = lag(ref[from..<from + window + 2 * pad], part)
            checked += 1
            if found.clarity >= 15 { offsets.append(coarse + found.samples - pad) }
        }
        offsets.sort()
        guard offsets.count >= 3, Double(offsets.count) >= 0.7 * Double(checked),
              offsets.last! - offsets.first! <= Audio.rate / 20 else { throw ListenError.noMatch }
        return offsets[offsets.count / 2]
    }

    /// `ref` with the best-fitting mix of the instrument stems subtracted, band by band, in
    /// stretches of about five seconds (so it follows the mix's own level and EQ changes).
    static func isolate(_ ref: [Float], removing stems: [[Float]]) throws -> [Float] {
        let size = 1024, hop = 256, bins = size / 2 + 1, m = stems.count
        let frames = (ref.count - size) / hop + 1
        guard frames > 0, m > 0 else { return ref }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)

        /// Interleaved by frame: [frame * bins + bin]
        func spectrum(_ x: [Float]) -> (re: [Float], im: [Float]) {
            var re = [Float](repeating: 0, count: frames * bins), im = re
            re.withUnsafeMutableBufferPointer { outR in
                im.withUnsafeMutableBufferPointer { outI in
                    let r = outR, i = outI
                    let parts = 8
                    DispatchQueue.concurrentPerform(iterations: parts) { p in
                        let fft = FFT(size)
                        var a = [Float](repeating: 0, count: size), b = a
                        for f in frames * p / parts..<frames * (p + 1) / parts {
                            for k in 0..<size { a[k] = x[f * hop + k] * window[k]; b[k] = 0 }
                            fft.run(&a, &b)
                            for k in 0..<bins { r[f * bins + k] = a[k]; i[f * bins + k] = b[k] }
                        }
                    }
                }
            }
            return (re, im)
        }
        var target = spectrum(ref)
        let source = target
        let parts = stems.map(spectrum)
        try Task.checkCancellation()

        let step = 344, side = 172, band = 4
        let blocks = (frames + step - 1) / step
        target.re.withUnsafeMutableBufferPointer { outR in
            target.im.withUnsafeMutableBufferPointer { outI in
                let tr = outR, ti = outI
                DispatchQueue.concurrentPerform(iterations: blocks) { block in
                    let start = block * step, stop = min(frames, start + step)
                    let from = max(0, start - side), to = min(frames, start + step + side)
                    var gr = [Double](repeating: 0, count: m * m), gi = gr
                    var hr = [Double](repeating: 0, count: m), hi = hr
                    for low in stride(from: 0, to: bins, by: band) {
                        let high = min(bins, low + band)
                        for a in 0..<m {
                            let (ar, ai) = parts[a]
                            for b in a..<m {
                                let (br, bi) = parts[b]
                                var sr: Float = 0, si: Float = 0
                                ar.withUnsafeBufferPointer { ar in ai.withUnsafeBufferPointer { ai in
                                br.withUnsafeBufferPointer { br in bi.withUnsafeBufferPointer { bi in
                                    for f in from..<to { for k in f * bins + low..<f * bins + high {
                                        sr += ar[k] * br[k] + ai[k] * bi[k]     // conj(a) * b
                                        si += ar[k] * bi[k] - ai[k] * br[k]
                                    } }
                                } } } }
                                gr[a * m + b] = Double(sr); gi[a * m + b] = Double(si)
                                gr[b * m + a] = Double(sr); gi[b * m + a] = -Double(si)
                            }
                            var sr: Float = 0, si: Float = 0
                            for f in from..<to { for k in f * bins + low..<f * bins + high {
                                sr += ar[k] * source.re[k] + ai[k] * source.im[k]
                                si += ar[k] * source.im[k] - ai[k] * source.re[k]
                            } }
                            hr[a] = Double(sr); hi[a] = Double(si)
                        }
                        let trace = (0..<m).reduce(0.0) { $0 + gr[$1 * m + $1] }
                        for a in 0..<m { gr[a * m + a] += trace * 1e-4 + 1e-9 }
                        solve(&gr, &gi, &hr, &hi, m)
                        for a in 0..<m {
                            let (ar, ai) = parts[a]
                            let cr = Float(hr[a]), ci = Float(hi[a])
                            for f in start..<stop { for k in f * bins + low..<f * bins + high {
                                tr[k] -= ar[k] * cr - ai[k] * ci
                                ti[k] -= ar[k] * ci + ai[k] * cr
                            } }
                        }
                    }
                }
            }
        }

        var out = [Float](repeating: 0, count: ref.count), norm = out
        let fft = FFT(size)
        var a = [Float](repeating: 0, count: size), b = a
        for f in 0..<frames {
            for k in 0..<bins { a[k] = target.re[f * bins + k]; b[k] = target.im[f * bins + k] }
            for k in bins..<size { a[k] = a[size - k]; b[k] = -b[size - k] }
            fft.run(&a, &b, inverse: true)
            for k in 0..<size {
                out[f * hop + k] += a[k] / Float(size) * window[k]
                norm[f * hop + k] += window[k] * window[k]
            }
        }
        for k in out.indices { out[k] /= max(norm[k], 0.1) }
        return out
    }

    /// Solves G x = h in place (complex, positive definite) by elimination; x ends up in h.
    private static func solve(_ gr: inout [Double], _ gi: inout [Double], _ hr: inout [Double], _ hi: inout [Double], _ m: Int) {
        for p in 0..<m {
            let d = max(gr[p * m + p], 1e-30)
            for r in p + 1..<max(m, p + 1) {
                let fr = gr[r * m + p] / d, fi = gi[r * m + p] / d
                guard fr != 0 || fi != 0 else { continue }
                for c in p..<m {
                    let xr = gr[p * m + c], xi = gi[p * m + c]
                    gr[r * m + c] -= fr * xr - fi * xi
                    gi[r * m + c] -= fr * xi + fi * xr
                }
                hr[r] -= fr * hr[p] - fi * hi[p]
                hi[r] -= fr * hi[p] + fi * hr[p]
            }
        }
        for p in stride(from: m - 1, through: 0, by: -1) {
            var xr = hr[p], xi = hi[p]
            for c in p + 1..<max(m, p + 1) {
                xr -= gr[p * m + c] * hr[c] - gi[p * m + c] * hi[c]
                xi -= gr[p * m + c] * hi[c] + gi[p * m + c] * hr[c]
            }
            let d = max(gr[p * m + p], 1e-30)
            hr[p] = xr / d; hi[p] = xi / d
        }
    }
}
