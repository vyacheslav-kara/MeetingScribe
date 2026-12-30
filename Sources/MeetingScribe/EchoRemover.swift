import Accelerate
import AVFoundation

/// Removes the other participants' voices from the microphone track when the call played through speakers.
///
/// The system audio track is exactly what the speakers played, so it serves as the reference: for each
/// few seconds this finds how that sound reached the microphone (delay, room, tone), subtracts it, and
/// turns down what little is left. Your own voice isn't in the reference, so it stays.
enum EchoRemover {
    static let rate = 16_000.0 // what speech recognition needs; the original file is kept as well

    private static let size = 512, hop = 128, bins = 257
    private static let taps = 24, lead = 3 // 190 ms of room echo, starting just before the main arrival
    private static let block = 128_000, margin = 64_000 // clean 8 s at a time, learning from 16 s
    private static let fade = 2_048

    struct Report {
        /// Share of the time with sound from the speakers where the mic clearly heard it.
        var echoShare = 0.0
    }

    /// Writes the cleaned microphone track, on the same timeline as `mic`.
    /// Returns nil and writes nothing if the mic didn't pick up the speakers (headphones).
    static func clean(mic: URL, micOffset: Double, reference: URL, referenceOffset: Double,
                      to output: URL) throws -> Report? {
        let micReader = try MonoReader(mic), refReader = try MonoReader(reference)
        // Sample positions below count from the start of the mic file.
        let shift = Int((micOffset - referenceOffset) * rate)
        let total = micReader.length
        guard total > size else { return nil }

        let partial = output.deletingPathExtension().appendingPathExtension("partial.m4a")
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        var file: AVAudioFile? = try AVAudioFile(forWriting: partial, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ])

        let fourier = Fourier()
        var delay = 0, active = 0, echoing = 0
        var tail = [Float](repeating: 0, count: fade) // end of the previous block, to blend into this one
        for start in stride(from: 0, to: total, by: block) {
            try Task.checkCancellation()
            let count = block + 2 * margin
            let from = start - margin
            let x = try micReader.samples(from: from, count: count)
            let near = try refReader.samples(from: from + shift, count: count)

            var cleaned = x
            if vDSP.rootMeanSquare(near) > 0.0005 {
                active += 1
                if let found = fourier.delay(of: near, in: x) {
                    delay = found
                    echoing += 1
                }
                if echoing > 0 {
                    let ref = try refReader.samples(from: from + shift - delay, count: count)
                    cleaned = subtract(ref, from: x, fourier)
                }
            }

            var out = Array(cleaned[margin..<(margin + block)])
            if start > 0 {
                for i in 0..<fade {
                    let a = Float(i) / Float(fade)
                    out[i] = tail[i] * (1 - a) + out[i] * a
                }
            }
            tail = Array(cleaned[(margin + block)..<(margin + block + fade)])
            let n = min(block, total - start)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            out.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
            try file?.write(from: buffer)
        }
        file = nil // finish the file
        let report = Report(echoShare: active > 0 ? Double(echoing) / Double(active) : 0)
        guard report.echoShare > 0.1 else { return nil }
        _ = try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: partial, to: output)
        return report
    }

    // MARK: Subtraction

    private static func subtract(_ ref: [Float], from mic: [Float], _ fourier: Fourier) -> [Float] {
        var x = fourier.spectrogram(mic)
        let r = fourier.spectrogram(ref)
        let frames = x.frames
        var echoPower = [Float](repeating: 0, count: bins * frames)
        let before = loudness(x)

        x.re.withUnsafeMutableBufferPointer { xr in
            x.im.withUnsafeMutableBufferPointer { xi in
                echoPower.withUnsafeMutableBufferPointer { power in
                    r.re.withUnsafeBufferPointer { rr in
                        r.im.withUnsafeBufferPointer { ri in
                            nonisolated(unsafe) let xr = xr.baseAddress!, xi = xi.baseAddress!, power = power.baseAddress!
                            nonisolated(unsafe) let rr = rr.baseAddress!, ri = ri.baseAddress!
                            DispatchQueue.concurrentPerform(iterations: bins) { k in
                                let o = k * frames
                                removeEcho(xr + o, xi + o, rr + o, ri + o, power + o, frames)
                            }
                        }
                    }
                }
            }
        }
        suppress(&x, echoPower)
        mute(&x, whereEchoOnly: before)
        return fourier.audio(x, count: mic.count)
    }

    /// One frequency band: least-squares fit of the mic to the last `taps` frames of the reference, then subtract.
    private static func removeEcho(_ xr: UnsafeMutablePointer<Float>, _ xi: UnsafeMutablePointer<Float>,
                                   _ rr: UnsafePointer<Float>, _ ri: UnsafePointer<Float>,
                                   _ power: UnsafeMutablePointer<Float>, _ frames: Int) {
        let n = taps, first = taps, last = frames - lead // frames where every tap exists
        // Tap i looks at reference frame t + lead - i.
        func ref(_ t: Int, _ i: Int) -> (Double, Double) { (Double(rr[t + lead - i]), Double(ri[t + lead - i])) }
        var ar = [Double](repeating: 0, count: n * n), ai = ar
        var br = [Double](repeating: 0, count: n), bi = br
        for i in 0..<n {
            var sr = 0.0, si = 0.0, cr = 0.0, ci = 0.0
            for t in first..<last {
                let (pr, pi) = ref(t, 0), (qr, qi) = ref(t, i)
                sr += pr * qr + pi * qi; si += pr * qi - pi * qr // conj(r0) * ri
                let mr = Double(xr[t]), mi = Double(xi[t])
                cr += qr * mr + qi * mi; ci += qr * mi - qi * mr // conj(ri) * x
            }
            ar[i] = sr; ai[i] = si; br[i] = cr; bi[i] = ci
        }
        guard ar[0] > 1e-9 else { return }
        // The other rows are the first one shifted by a frame, except at the ends.
        for i in 1..<n {
            for j in i..<n {
                let (ar0, ai0) = ref(first - 1, i - 1), (br0, bi0) = ref(first - 1, j - 1)
                let (ar1, ai1) = ref(last - 1, i - 1), (br1, bi1) = ref(last - 1, j - 1)
                ar[i * n + j] = ar[(i - 1) * n + j - 1] + (ar0 * br0 + ai0 * bi0) - (ar1 * br1 + ai1 * bi1)
                ai[i * n + j] = ai[(i - 1) * n + j - 1] + (ar0 * bi0 - ai0 * br0) - (ar1 * bi1 - ai1 * br1)
            }
        }
        let ridge = ar[0] * 1e-3 + 1e-9
        for i in 0..<n { ar[i * n + i] += ridge }
        guard solve(&ar, &ai, &br, &bi, n) else { return }

        for t in 0..<frames {
            var er: Float = 0, ei: Float = 0
            for i in 0..<n where t + lead - i >= 0 && t + lead - i < frames {
                let wr = Float(br[i]), wi = Float(bi[i]), pr = rr[t + lead - i], pi = ri[t + lead - i]
                er += wr * pr - wi * pi
                ei += wr * pi + wi * pr
            }
            xr[t] -= er; xi[t] -= ei
            power[t] = er * er + ei * ei
        }
    }

    /// Solves A w = b for a Hermitian A given by its upper triangle (LDLᴴ elimination).
    private static func solve(_ ar: inout [Double], _ ai: inout [Double],
                              _ br: inout [Double], _ bi: inout [Double], _ n: Int) -> Bool {
        for k in 0..<n {
            let d = ar[k * n + k]
            guard d > 0, d.isFinite else { return false }
            for i in (k + 1)..<max(n, k + 1) {
                // Row i -= conj(A[k][i]) / d * row k
                let fr = ar[k * n + i] / d, fi = -ai[k * n + i] / d
                for j in i..<n {
                    ar[i * n + j] -= fr * ar[k * n + j] - fi * ai[k * n + j]
                    ai[i * n + j] -= fr * ai[k * n + j] + fi * ar[k * n + j]
                }
                br[i] -= fr * br[k] - fi * bi[k]
                bi[i] -= fr * bi[k] + fi * br[k]
            }
        }
        for k in stride(from: n - 1, through: 0, by: -1) {
            var sr = br[k], si = bi[k]
            for j in (k + 1)..<max(n, k + 1) {
                sr -= ar[k * n + j] * br[j] - ai[k * n + j] * bi[j]
                si -= ar[k * n + j] * bi[j] + ai[k * n + j] * br[j]
            }
            br[k] = sr / ar[k * n + k]; bi[k] = si / ar[k * n + k]
        }
        return true
    }

    /// Turns down what subtraction left behind (speaker distortion, long reverb), band by band.
    private static func suppress(_ x: inout Spectrogram, _ echo: [Float]) {
        let frames = x.frames
        // Smooth both powers over a few frames and bins, so the gain follows speech and not noise.
        var left = [Float](repeating: 0, count: bins * frames)
        for i in left.indices { left[i] = x.re[i] * x.re[i] + x.im[i] * x.im[i] }
        let leftSmooth = smooth(left, frames, release: 0.6), echoSmooth = smooth(echo, frames, release: 0.85)

        var gain = [Float](repeating: 1, count: bins * frames)
        for k in 0..<bins {
            let o = k * frames
            // Typical remainder while the speakers are playing. You are quiet for much of any 16 s,
            // so a low percentile describes echo alone.
            let level = echoSmooth[o..<(o + frames)].max() ?? 0
            guard level > 0 else { continue }
            var ratios: [Float] = []
            for t in o..<(o + frames) where echoSmooth[t] > level * 0.01 { ratios.append(leftSmooth[t] / echoSmooth[t]) }
            guard ratios.count > 20 else { continue }
            ratios.sort()
            let leak = min(1, ratios[ratios.count * 35 / 100]) * 4
            for t in o..<(o + frames) {
                gain[t] = max(0.02, 1 - leak * echoSmooth[t] / max(leftSmooth[t], 1e-12))
            }
        }
        for i in gain.indices { x.re[i] *= gain[i]; x.im[i] *= gain[i] }
    }

    /// Where only the speakers were heard, cleaning removes 24 dB or more; where you spoke, almost nothing.
    /// Silence the first kind entirely, or speech recognition invents words from the faint remains.
    private static func mute(_ x: inout Spectrogram, whereEchoOnly before: [Float]) {
        let after = loudness(x), frames = x.frames
        var voice = (0..<frames).map { after[$0] > before[$0] * 0.05 } // -13 dB
        // Ignore blips under 150 ms, then keep 200 ms around speech so words aren't clipped.
        var t = 0
        while t < frames {
            var end = t
            while end < frames, voice[end] == voice[t] { end += 1 }
            if voice[t], end - t < 19, t > 0, end < frames { for i in t..<end { voice[i] = false } }
            t = end
        }
        let reach = 25
        var sinceVoice = reach + 8, distance = [Int](repeating: reach + 8, count: frames)
        for t in 0..<frames { sinceVoice = voice[t] ? 0 : sinceVoice + 1; distance[t] = min(distance[t], sinceVoice) }
        sinceVoice = reach + 8
        for t in (0..<frames).reversed() { sinceVoice = voice[t] ? 0 : sinceVoice + 1; distance[t] = min(distance[t], sinceVoice) }
        for t in 0..<frames where distance[t] > reach {
            let gain = max(0, 1 - Float(distance[t] - reach) / 8)
            for k in 0..<bins { x.re[k * frames + t] *= gain; x.im[k * frames + t] *= gain }
        }
    }

    /// Power in the speech range for each frame, averaged over 200 ms.
    private static func loudness(_ x: Spectrogram) -> [Float] {
        let frames = x.frames
        var power = [Float](repeating: 0, count: frames)
        for k in 6..<128 {
            let o = k * frames
            for t in 0..<frames { power[t] += x.re[o + t] * x.re[o + t] + x.im[o + t] * x.im[o + t] }
        }
        return (0..<frames).map { t in
            let a = max(0, t - 12), b = min(frames - 1, t + 12)
            var sum: Float = 0
            for i in a...b { sum += power[i] }
            return sum / Float(b - a + 1)
        }
    }

    private static func smooth(_ p: [Float], _ frames: Int, release: Float) -> [Float] {
        var out = p
        for k in 0..<bins {
            let lo = max(0, k - 1) * frames, hi = min(bins - 1, k + 1) * frames, o = k * frames
            var state: Float = 0
            for t in 0..<frames {
                let v = (p[lo + t] + 2 * p[o + t] + p[hi + t]) / 4
                state = max(state * release, state * 0.5 + v * 0.5)
                out[o + t] = state
            }
        }
        return out
    }

    // MARK: Transforms

    /// Frames of one band are next to each other: index = band * frames + frame.
    private struct Spectrogram {
        var re: [Float], im: [Float]
        let frames: Int
    }

    private final class Fourier {
        private let small = vDSP.FFT(log2n: 9, radix: .radix2, ofType: DSPSplitComplex.self)!
        private let large = vDSP.FFT(log2n: 19, radix: .radix2, ofType: DSPSplitComplex.self)!
        private let window: [Float] = (0..<size).map { sin(.pi * (Float($0) + 0.5) / Float(size)) }

        func spectrogram(_ s: [Float]) -> Spectrogram {
            let frames = (s.count - size) / hop + 1
            var out = Spectrogram(re: .init(repeating: 0, count: bins * frames),
                                  im: .init(repeating: 0, count: bins * frames), frames: frames)
            var frame = [Float](repeating: 0, count: size)
            for t in 0..<frames {
                for i in 0..<size { frame[i] = s[t * hop + i] * window[i] }
                let (re, im) = forward(small, frame)
                out.re[t] = re[0]; out.re[(bins - 1) * frames + t] = im[0] // packed: DC and Nyquist share a slot
                for k in 1..<(bins - 1) { out.re[k * frames + t] = re[k]; out.im[k * frames + t] = im[k] }
            }
            return out
        }

        func audio(_ s: Spectrogram, count: Int) -> [Float] {
            var out = [Float](repeating: 0, count: count)
            var re = [Float](repeating: 0, count: size / 2), im = re
            // vDSP's round trip scales by 2N, and squared windows overlap to 2 at a quarter-size hop.
            let scale = 1 / Float(size * 2 * 2)
            for t in 0..<s.frames {
                re[0] = s.re[t]; im[0] = s.re[(bins - 1) * s.frames + t]
                for k in 1..<(bins - 1) { re[k] = s.re[k * s.frames + t]; im[k] = s.im[k * s.frames + t] }
                let frame = inverse(small, re, im)
                for i in 0..<size { out[t * hop + i] += frame[i] * window[i] * scale }
            }
            return out
        }

        /// How many samples after `ref` the same sound shows up in `mic`, or nil if it doesn't.
        func delay(of ref: [Float], in mic: [Float]) -> Int? {
            let n = 1 << 19
            let pad = { (s: [Float]) in s + [Float](repeating: 0, count: n - s.count) }
            let (ar, ai) = forward(large, pad(ref)), (br, bi) = forward(large, pad(mic))
            var re = [Float](repeating: 0, count: n / 2), im = re
            // Use phase only, in the speech range: gives one sharp peak instead of a smear.
            for k in Int(300 / rate * Double(n))..<Int(4000 / rate * Double(n)) {
                let r = ar[k] * br[k] + ai[k] * bi[k], i = ar[k] * bi[k] - ai[k] * br[k]
                let m = (r * r + i * i).squareRoot()
                if m > 1e-12 { re[k] = r / m; im[k] = i / m }
            }
            let c = inverse(large, re, im)
            var best = 0, peak: Float = 0
            // Up to 300 ms, for Bluetooth speakers. Never negative: a mic sound that shows up *later* in the
            // reference is your own voice coming back from someone else's speakers, and must be kept.
            for lag in 0...4_800 where abs(c[lag]) > peak { peak = abs(c[lag]); best = lag }
            let noise = vDSP.rootMeanSquare(c)
            return peak > noise * 9 ? best : nil
        }

        private func forward(_ fft: vDSP.FFT<DSPSplitComplex>, _ s: [Float]) -> ([Float], [Float]) {
            var ir = [Float](repeating: 0, count: s.count / 2), ii = ir, or = ir, oi = ir
            for i in 0..<(s.count / 2) { ir[i] = s[2 * i]; ii[i] = s[2 * i + 1] }
            Self.split(&ir, &ii) { a in Self.split(&or, &oi) { b in fft.forward(input: a, output: &b) } }
            return (or, oi)
        }

        private func inverse(_ fft: vDSP.FFT<DSPSplitComplex>, _ re: [Float], _ im: [Float]) -> [Float] {
            var ir = re, ii = im, or = [Float](repeating: 0, count: re.count), oi = or
            Self.split(&ir, &ii) { a in Self.split(&or, &oi) { b in fft.inverse(input: a, output: &b) } }
            var out = [Float](repeating: 0, count: re.count * 2)
            for i in 0..<re.count { out[2 * i] = or[i]; out[2 * i + 1] = oi[i] }
            return out
        }

        private static func split(_ re: inout [Float], _ im: inout [Float], _ body: (inout DSPSplitComplex) -> Void) {
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { i in
                    var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    body(&s)
                }
            }
        }
    }

    /// Reads any audio file as 16 kHz mono, front to back, keeping only the part in use in memory.
    private final class MonoReader {
        let length: Int
        private let file: AVAudioFile
        private let converter: AVAudioConverter
        private var buffer: [Float] = []
        private var bufferStart = 0
        private var ended = false

        init(_ url: URL) throws {
            file = try AVAudioFile(forReading: url)
            let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            guard let c = AVAudioConverter(from: file.processingFormat, to: mono) else {
                throw AppError("Can't read \(url.lastPathComponent).")
            }
            converter = c
            length = Int(Double(file.length) * rate / file.processingFormat.sampleRate)
        }

        /// Silence outside the file. May go back by at most a few seconds from the previous call.
        func samples(from: Int, count: Int) throws -> [Float] {
            while !ended, bufferStart + buffer.count < from + count { try readMore() }
            let keep = from - 4 * block
            if keep > bufferStart + block {
                let drop = min(buffer.count, keep - bufferStart)
                buffer.removeFirst(drop)
                bufferStart += drop
            }
            var out = [Float](repeating: 0, count: count)
            let a = max(from, bufferStart), b = min(from + count, bufferStart + buffer.count)
            if a < b { out.replaceSubrange((a - from)..<(b - from), with: buffer[(a - bufferStart)..<(b - bufferStart)]) }
            return out
        }

        private func readMore() throws {
            let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 65_536)!
            var failure: NSError?
            let status = converter.convert(to: out, error: &failure) { [file] count, state in
                let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)!
                guard file.framePosition < file.length, (try? file.read(into: input, frameCount: count)) != nil,
                      input.frameLength > 0 else {
                    state.pointee = .endOfStream
                    return nil
                }
                state.pointee = .haveData
                return input
            }
            if let failure { throw failure }
            if out.frameLength > 0 {
                buffer.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
            }
            if status == .endOfStream || out.frameLength == 0 { ended = true }
        }
    }
}
