import Foundation
import Accelerate

// MARK: - Window Functions (SDR++ dsp/window)

public enum DSPWindows {
    public static func makeWindow(_ type: FFTWindowType, size: Int) -> [Float] {
        guard size > 1 else { return [1.0] }
        var w = [Float](repeating: 1.0, count: size)
        let denom = Double(size - 1)
        switch type {
        case .rectangular:
            return w
        case .blackman:
            for i in 0..<size {
                let x = 2.0 * Double.pi * Double(i) / denom
                w[i] = Float(0.42 - 0.5 * cos(x) + 0.08 * cos(2.0 * x))
            }
        case .nuttall:
            let a0 = 0.355768
            let a1 = 0.487396
            let a2 = 0.144232
            let a3 = 0.012604
            for i in 0..<size {
                let x = 2.0 * Double.pi * Double(i) / denom
                w[i] = Float(a0 - a1 * cos(x) + a2 * cos(2.0 * x) - a3 * cos(3.0 * x))
            }
        }
        return w
    }
}

// MARK: - Windowed-Sinc FIR Tap Design (SDR++ dsp/taps)

public enum DSPTaps {
    public static func lowPass(cutoff: Double, transitionWidth: Double, sampleRate: Double, maxTaps: Int = 127) -> [Float] {
        guard sampleRate > 0 else { return [1.0] }
        let normCutoff = min(max(cutoff / sampleRate, 0.001), 0.495)
        let normTrans = max(transitionWidth / sampleRate, 0.005)
        var n = Int(ceil(3.3 / normTrans))
        if n % 2 == 0 { n += 1 }
        n = min(max(n, 7), maxTaps)
        let mid = n / 2
        var taps = [Float](repeating: 0, count: n)
        var sum: Double = 0
        for i in 0..<n {
            let m = Double(i - mid)
            let sincVal: Double = (i == mid)
                ? 2.0 * normCutoff
                : sin(2.0 * Double.pi * normCutoff * m) / (Double.pi * m)
            let w = 0.42 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(n - 1))
                        + 0.08 * cos(4.0 * Double.pi * Double(i) / Double(n - 1))
            let val = sincVal * w
            taps[i] = Float(val)
            sum += val
        }
        if abs(sum) > 1e-9 {
            let inv = Float(1.0 / sum)
            for i in 0..<n { taps[i] *= inv }
        }
        return taps
    }

    public static func highPass(cutoff: Double, transitionWidth: Double, sampleRate: Double, maxTaps: Int = 127) -> [Float] {
        var lp = lowPass(cutoff: cutoff, transitionWidth: transitionWidth, sampleRate: sampleRate, maxTaps: maxTaps)
        let mid = lp.count / 2
        for i in 0..<lp.count { lp[i] = -lp[i] }
        lp[mid] += 1.0
        return lp
    }
}

// MARK: - Cascaded 4th-Order Butterworth IIR Low-Pass Filter (Zero-Allocation, >60 dB stopband rejection)

public final class ButterworthLPF4 {
    private struct Biquad {
        var b0: Float = 1, b1: Float = 0, b2: Float = 0
        var a1: Float = 0, a2: Float = 0
        var z1: Float = 0, z2: Float = 0

        mutating func configureLowPass(cutoffHz: Double, sampleRate: Double, q: Double) {
            let fc = min(max(cutoffHz, 50.0), sampleRate * 0.45)
            let w0 = 2.0 * Double.pi * fc / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = sinW0 / (2.0 * q)
            let a0 = 1.0 + alpha
            b0 = Float(((1.0 - cosW0) * 0.5) / a0)
            b1 = Float((1.0 - cosW0) / a0)
            b2 = b0
            a1 = Float((-2.0 * cosW0) / a0)
            a2 = Float((1.0 - alpha) / a0)
        }

        mutating func reset() { z1 = 0; z2 = 0 }

        @inline(__always)
        mutating func step(_ x: Float) -> Float {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    private var s1 = Biquad()
    private var s2 = Biquad()
    private var enabled: Bool = true

    public init(cutoffHz: Double = 15_000, sampleRate: Double = 240_000) {
        configure(cutoffHz: cutoffHz, sampleRate: sampleRate)
    }

    public func configure(cutoffHz: Double, sampleRate: Double) {
        guard sampleRate > 0 else { enabled = false; return }
        // 4th-order Butterworth Q factors: 0.5411961 and 1.3065630
        s1.configureLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate, q: 0.5411961)
        s2.configureLowPass(cutoffHz: cutoffHz, sampleRate: sampleRate, q: 1.3065630)
        enabled = true
    }

    public func reset() {
        s1.reset()
        s2.reset()
    }

    public func processInPlace(_ samples: inout [Float], count: Int) {
        guard enabled, count > 0 else { return }
        for i in 0..<count {
            let y1 = s1.step(samples[i])
            samples[i] = s2.step(y1)
        }
    }
}

// MARK: - DC Blocker (SDR++ dsp/correction/dc_blocker.h)

public final class DCBlockerComplex {
    private var rate: Float
    private var invRate: Float
    private var avgRe: Float = 0
    private var avgIm: Float = 0

    public init(rate: Float = 0.001) {
        self.rate = rate
        self.invRate = 1.0 - rate
    }

    public func setRate(_ rate: Float) {
        self.rate = max(1e-6, min(rate, 0.5))
        self.invRate = 1.0 - self.rate
    }

    public func reset() {
        avgRe = 0
        avgIm = 0
    }

    public func processInPlace(_ samples: inout [ComplexFloat], count: Int) {
        let r = rate
        let ir = invRate
        var ar = avgRe
        var ai = avgIm
        for i in 0..<count {
            let x = samples[i]
            ar = ar * ir + x.re * r
            ai = ai * ir + x.im * r
            samples[i] = ComplexFloat(x.re - ar, x.im - ai)
        }
        avgRe = ar
        avgIm = ai
    }
}

public final class DCBlockerReal {
    private var rate: Float
    private var invRate: Float
    private var avg: Float = 0

    public init(rate: Float = 0.001) {
        self.rate = rate
        self.invRate = 1.0 - rate
    }

    public func setRate(_ rate: Float) {
        self.rate = max(1e-6, min(rate, 0.5))
        self.invRate = 1.0 - self.rate
    }

    public func reset() { avg = 0 }

    public func processInPlace(_ samples: inout [Float], count: Int) {
        let r = rate
        let ir = invRate
        var a = avg
        for i in 0..<count {
            let x = samples[i]
            a = a * ir + x * r
            samples[i] = x - a
        }
        avg = a
    }
}

// MARK: - Frequency Translator / NCO Mixer (SDR++ dsp/channel/frequency_xlator.h)

public final class FrequencyTranslator {
    private var phase: Double = 0
    private var phaseDelta: Double = 0

    public init(offsetHz: Double = 0, sampleRate: Double = 48_000) {
        setOffset(offsetHz, sampleRate: sampleRate)
    }

    public func setOffset(_ offsetHz: Double, sampleRate: Double) {
        guard sampleRate > 0 else { phaseDelta = 0; return }
        phaseDelta = 2.0 * Double.pi * offsetHz / sampleRate
    }

    public func reset() { phase = 0 }

    /// Mixes complex input by e^(j * phase) using fast incremental complex rotation (re-normalized per block).
    public func process(_ input: [ComplexFloat], count: Int, into output: inout [ComplexFloat]) {
        if output.count < count { output = [ComplexFloat](repeating: ComplexFloat(), count: count) }
        if abs(phaseDelta) < 1e-12 {
            for i in 0..<count { output[i] = input[i] }
            return
        }
        let dRe = cos(phaseDelta)
        let dIm = sin(phaseDelta)
        var oscRe = cos(phase)
        var oscIm = sin(phase)
        for i in 0..<count {
            let x = input[i]
            let c = Float(oscRe)
            let s = Float(oscIm)
            output[i] = ComplexFloat(x.re * c - x.im * s, x.re * s + x.im * c)
            let nextRe = oscRe * dRe - oscIm * dIm
            let nextIm = oscRe * dIm + oscIm * dRe
            oscRe = nextRe
            oscIm = nextIm
        }
        phase = (phase + phaseDelta * Double(count)).truncatingRemainder(dividingBy: 2.0 * Double.pi)
    }
}

// MARK: - Zero-Allocation Real & Complex FIR Filters

public final class FIRFilterReal {
    private var taps: [Float]
    private var revTaps: [Float]
    private var history: [Float]
    private var padded: [Float] = []

    public init(taps: [Float] = [1.0]) {
        let t = taps.isEmpty ? [1.0] : taps
        self.taps = t
        self.revTaps = Array(t.reversed())
        self.history = [Float](repeating: 0, count: max(0, t.count - 1))
    }

    public func setTaps(_ newTaps: [Float]) {
        let t = newTaps.isEmpty ? [1.0] : newTaps
        self.taps = t
        self.revTaps = Array(t.reversed())
        self.history = [Float](repeating: 0, count: max(0, t.count - 1))
    }

    public func reset() {
        for i in 0..<history.count { history[i] = 0 }
    }

    public func process(_ input: [Float], count: Int, into output: inout [Float]) {
        guard count > 0 else { return }
        if output.count < count { output = [Float](repeating: 0, count: count) }
        let m = taps.count
        if m <= 1 {
            let g = taps.first ?? 1.0
            for i in 0..<count { output[i] = input[i] * g }
            return
        }
        let histLen = m - 1
        let needLen = histLen + count
        if padded.count < needLen { padded = [Float](repeating: 0, count: needLen) }
        for i in 0..<histLen { padded[i] = history[i] }
        for i in 0..<count { padded[histLen + i] = input[i] }

        padded.withUnsafeBufferPointer { padPtr in
            revTaps.withUnsafeBufferPointer { tapPtr in
                output.withUnsafeMutableBufferPointer { outPtr in
                    vDSP_conv(padPtr.baseAddress!, 1,
                              tapPtr.baseAddress!, 1,
                              outPtr.baseAddress!, 1,
                              vDSP_Length(count), vDSP_Length(m))
                }
            }
        }

        for i in 0..<histLen { history[i] = padded[count + i] }
    }
}

public final class DecimatingFIRComplex {
    private var taps: [Float]
    private var revTaps: [Float]
    private var decimation: Int
    private var histRe: [Float]
    private var histIm: [Float]
    private var bufRe: [Float] = []
    private var bufIm: [Float] = []
    private var phaseIndex: Int = 0

    public init(taps: [Float] = [1.0], decimation: Int = 1) {
        let t = taps.isEmpty ? [1.0] : taps
        self.taps = t
        self.revTaps = Array(t.reversed())
        self.decimation = max(1, decimation)
        let h = max(0, t.count - 1)
        self.histRe = [Float](repeating: 0, count: h)
        self.histIm = [Float](repeating: 0, count: h)
    }

    public func configure(taps: [Float], decimation: Int) {
        let t = taps.isEmpty ? [1.0] : taps
        self.taps = t
        self.revTaps = Array(t.reversed())
        self.decimation = max(1, decimation)
        let h = max(0, t.count - 1)
        self.histRe = [Float](repeating: 0, count: h)
        self.histIm = [Float](repeating: 0, count: h)
        self.phaseIndex = 0
    }

    public func reset() {
        for i in 0..<histRe.count { histRe[i] = 0; histIm[i] = 0 }
        phaseIndex = 0
    }

    /// Filters & decimates complex IQ stream with zero per-block allocations.
    public func process(_ input: [ComplexFloat], count: Int, into output: inout [ComplexFloat]) -> Int {
        guard count > 0 else { return 0 }
        let m = taps.count
        let histLen = m - 1
        let d = decimation
        let maxOut = (count + d) / d + 1
        if output.count < maxOut { output = [ComplexFloat](repeating: ComplexFloat(), count: maxOut) }

        let needLen = histLen + count
        if bufRe.count < needLen {
            bufRe = [Float](repeating: 0, count: needLen)
            bufIm = [Float](repeating: 0, count: needLen)
        }
        for i in 0..<histLen {
            bufRe[i] = histRe[i]
            bufIm[i] = histIm[i]
        }
        for i in 0..<count {
            bufRe[histLen + i] = input[i].re
            bufIm[histLen + i] = input[i].im
        }

        var outIdx = 0
        var idx = phaseIndex

        bufRe.withUnsafeBufferPointer { rePtr in
            bufIm.withUnsafeBufferPointer { imPtr in
                revTaps.withUnsafeBufferPointer { tapPtr in
                    while idx < count {
                        var accRe: Float = 0
                        var accIm: Float = 0
                        vDSP_dotpr(rePtr.baseAddress! + idx, 1, tapPtr.baseAddress!, 1, &accRe, vDSP_Length(m))
                        vDSP_dotpr(imPtr.baseAddress! + idx, 1, tapPtr.baseAddress!, 1, &accIm, vDSP_Length(m))
                        output[outIdx] = ComplexFloat(accRe, accIm)
                        outIdx += 1
                        idx += d
                    }
                }
            }
        }
        phaseIndex = idx - count

        for i in 0..<histLen {
            histRe[i] = bufRe[count + i]
            histIm[i] = bufIm[count + i]
        }
        return outIdx
    }
}

// MARK: - Power-of-2 Decimator (SDR++ dsp/multirate/power_decimator.h)

public final class PowerDecimator {
    private var ratio: Int = 1
    private var stageFilter: DecimatingFIRComplex = DecimatingFIRComplex()

    public init(ratio: Int = 1) {
        setRatio(ratio)
    }

    public func setRatio(_ ratio: Int) {
        let clamped = [1, 2, 4, 8, 16, 32, 64].contains(ratio) ? ratio : 1
        guard clamped != self.ratio else { return }
        self.ratio = clamped
        if clamped > 1 {
            let cutoff = 0.42 / Double(clamped)
            let taps = DSPTaps.lowPass(cutoff: cutoff, transitionWidth: cutoff * 0.45, sampleRate: 1.0, maxTaps: 63)
            stageFilter.configure(taps: taps, decimation: clamped)
        }
    }

    public var currentRatio: Int { ratio }

    public func process(_ input: [ComplexFloat], count: Int, into output: inout [ComplexFloat]) -> Int {
        if ratio <= 1 {
            if output.count < count { output = [ComplexFloat](repeating: ComplexFloat(), count: count) }
            for i in 0..<count { output[i] = input[i] }
            return count
        }
        return stageFilter.process(input, count: count, into: &output)
    }
}

// MARK: - Smooth Sample-Rate-Scaled AGC (SDR++ dsp/loop/agc.h)

public final class AGCReal {
    private var setPoint: Float
    private var attackAlpha: Float = 0.001
    private var decayAlpha: Float = 0.0001
    private var maxGain: Float
    private var env: Float = 0.1

    public init(setPoint: Float = 0.45, sampleRate: Double = 48_000, attackHz: Double = 50.0, decayHz: Double = 4.0, maxGain: Float = 200.0) {
        self.setPoint = setPoint
        self.maxGain = maxGain
        configure(sampleRate: sampleRate, attackHz: attackHz, decayHz: decayHz)
    }

    public func configure(sampleRate: Double, attackHz: Double = 50.0, decayHz: Double = 4.0) {
        let sr = max(1000.0, sampleRate)
        attackAlpha = Float(min(0.2, max(1e-5, attackHz / sr)))
        decayAlpha = Float(min(0.05, max(1e-6, decayHz / sr)))
    }

    public func reset() { env = 0.1 }

    public func processInPlace(_ samples: inout [Float], count: Int) {
        var e = env
        let att = attackAlpha
        let dec = decayAlpha
        let sp = setPoint
        let minEnv = sp / maxGain
        for i in 0..<count {
            let a = abs(samples[i])
            if a > e {
                e += (a - e) * att
            } else {
                e += (a - e) * dec
            }
            if !e.isFinite || e < minEnv { e = minEnv }
            let gain = min(maxGain, sp / e)
            samples[i] = max(-1.0, min(1.0, samples[i] * gain))
        }
        env = e
    }
}

public final class AGCComplex {
    private var setPoint: Float
    private var attackAlpha: Float = 0.001
    private var decayAlpha: Float = 0.0001
    private var maxGain: Float
    private var env: Float = 0.1

    public init(setPoint: Float = 0.6, sampleRate: Double = 48_000, attackHz: Double = 50.0, decayHz: Double = 4.0, maxGain: Float = 200.0) {
        self.setPoint = setPoint
        self.maxGain = maxGain
        configure(sampleRate: sampleRate, attackHz: attackHz, decayHz: decayHz)
    }

    public func configure(sampleRate: Double, attackHz: Double = 50.0, decayHz: Double = 4.0) {
        let sr = max(1000.0, sampleRate)
        attackAlpha = Float(min(0.2, max(1e-5, attackHz / sr)))
        decayAlpha = Float(min(0.05, max(1e-6, decayHz / sr)))
    }

    public func reset() { env = 0.1 }

    public func processInPlace(_ samples: inout [ComplexFloat], count: Int) {
        var e = env
        let att = attackAlpha
        let dec = decayAlpha
        let sp = setPoint
        let minEnv = sp / maxGain
        for i in 0..<count {
            let x = samples[i]
            let a = x.magnitude
            if a > e {
                e += (a - e) * att
            } else {
                e += (a - e) * dec
            }
            if !e.isFinite || e < minEnv { e = minEnv }
            let gain = min(maxGain, sp / e)
            samples[i] = ComplexFloat(x.re * gain, x.im * gain)
        }
        env = e
    }
}

// MARK: - De-emphasis IIR Filter (SDR++ dsp/filter/deephasis.h)

public final class DeemphasisFilter {
    private var alpha: Float = 1.0
    private var lastL: Float = 0
    private var lastR: Float = 0
    private var enabled: Bool = false

    public init() {}

    public func configure(mode: DeemphasisMode, sampleRate: Double) {
        guard let tau = mode.tauSeconds, sampleRate > 0 else {
            enabled = false
            return
        }
        let dt = 1.0 / sampleRate
        alpha = Float(dt / (tau + dt))
        enabled = true
    }

    public func reset() {
        lastL = 0
        lastR = 0
    }

    public func processInPlace(_ samples: inout [StereoSample], count: Int) {
        guard enabled else { return }
        let a = alpha
        let ia = 1.0 - a
        var ll = lastL
        var lr = lastR
        for i in 0..<count {
            ll = a * samples[i].l + ia * ll
            lr = a * samples[i].r + ia * lr
            samples[i] = StereoSample(ll, lr)
        }
        lastL = ll
        lastR = lr
    }
}

// MARK: - Noise Blanker & Power Squelch

public final class NoiseBlanker {
    public var enabled: Bool = false
    public var thresholdDb: Float = 10.0
    private var avgMag: Float = 0.01

    public init() {}

    public func processInPlace(_ samples: inout [ComplexFloat], count: Int) {
        guard enabled else { return }
        let factor = powf(10.0, thresholdDb / 20.0)
        var avg = avgMag
        for i in 0..<count {
            let mag = samples[i].magnitude
            if mag > avg * factor && avg > 1e-6 {
                samples[i] = ComplexFloat(0, 0)
            } else {
                avg = avg * 0.995 + mag * 0.005
            }
        }
        avgMag = max(avg, 1e-6)
    }
}

public final class PowerSquelch {
    public var enabled: Bool = false
    public var levelDb: Float = -50.0
    public private(set) var isOpen: Bool = true
    public private(set) var currentLevelDb: Float = -100.0
    private var smoothPower: Float = 1e-10

    public init() {}

    public func processInPlace(_ samples: inout [ComplexFloat], count: Int) {
        guard count > 0 else { return }
        var sumSq: Float = 0
        for i in 0..<count {
            sumSq += samples[i].magnitudeSquared
        }
        let meanSq = sumSq / Float(count)
        smoothPower = smoothPower * 0.7 + meanSq * 0.3
        let db = 10.0 * log10f(max(smoothPower, 1e-12))
        currentLevelDb = db

        if !enabled {
            isOpen = true
            return
        }
        if db >= levelDb {
            isOpen = true
        } else {
            isOpen = false
            for i in 0..<count { samples[i] = ComplexFloat(0, 0) }
        }
    }
}

// MARK: - CTCSS Tone Detector (All 50 Standard SDR++ Tones)

public final class CTCSSDetector {
    public static let standardTones: [Float] = [
        67.0, 69.3, 71.9, 74.4, 77.0, 79.7, 82.5, 85.4, 88.5, 91.5,
        94.8, 97.4, 100.0, 103.5, 107.2, 110.9, 114.8, 118.8, 123.0, 127.3,
        131.8, 136.5, 141.3, 146.2, 150.0, 151.4, 156.7, 159.8, 162.2, 165.5,
        167.9, 171.3, 173.8, 177.3, 179.9, 183.5, 186.2, 189.9, 192.8, 196.6,
        199.5, 203.5, 206.5, 210.7, 218.1, 225.7, 229.1, 233.6, 241.8, 250.3,
        254.1
    ]

    public private(set) var detectedToneHz: Float? = nil
    private var sampleBuffer: [Float] = []
    private let analysisRate: Double = 1000.0
    private let analysisWindow: Int = 256
    private var decimAccum: Float = 0
    private var decimCount: Int = 0
    private var decimFactor: Int = 48

    public init(audioSampleRate: Double = 48_000) {
        setSampleRate(audioSampleRate)
        sampleBuffer.reserveCapacity(analysisWindow)
    }

    public func setSampleRate(_ sr: Double) {
        decimFactor = max(1, Int(round(sr / analysisRate)))
    }

    public func reset() {
        sampleBuffer.removeAll(keepingCapacity: true)
        detectedToneHz = nil
        decimAccum = 0
        decimCount = 0
    }

    public func feed(mono: [Float], count: Int) {
        let df = decimFactor
        for i in 0..<count {
            decimAccum += mono[i]
            decimCount += 1
            if decimCount >= df {
                sampleBuffer.append(decimAccum / Float(df))
                decimAccum = 0
                decimCount = 0
                if sampleBuffer.count >= analysisWindow {
                    analyze()
                    sampleBuffer.removeFirst(analysisWindow / 2)
                }
            }
        }
    }

    private func analyze() {
        let n = sampleBuffer.count
        var mean: Float = 0
        for s in sampleBuffer { mean += s }
        mean /= Float(n)

        var totalEnergy: Float = 1e-12
        var centered = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let v = sampleBuffer[i] - mean
            centered[i] = v
            totalEnergy += v * v
        }

        let effectiveRate = 48_000.0 / Double(decimFactor)
        var bestPower: Float = 0
        var secondPower: Float = 0
        var bestTone: Float? = nil

        for tone in Self.standardTones {
            let omega = 2.0 * Double.pi * Double(tone) / effectiveRate
            let coeff = Float(2.0 * cos(omega))
            var s0: Float = 0, s1: Float = 0, s2: Float = 0
            for i in 0..<n {
                s0 = centered[i] + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
            if power > bestPower {
                secondPower = bestPower
                bestPower = power
                bestTone = tone
            } else if power > secondPower {
                secondPower = power
            }
        }

        let normBest = bestPower / (Float(n) * totalEnergy)
        if normBest > 0.08 && bestPower > secondPower * 1.4 && totalEnergy > 1e-5 {
            detectedToneHz = bestTone
        } else {
            detectedToneHz = nil
        }
    }
}

// MARK: - Cubic Hermite Stereo Audio Resampler (Smooth, Low-Distortion)

public final class StereoResampler {
    private var inRate: Double
    private var outRate: Double
    private var phase: Double = 0
    private var hist0: StereoSample = StereoSample()
    private var hist1: StereoSample = StereoSample()
    private var hist2: StereoSample = StereoSample()

    public init(inRate: Double = 48_000, outRate: Double = 48_000) {
        self.inRate = max(1, inRate)
        self.outRate = max(1, outRate)
    }

    public func setRates(inRate: Double, outRate: Double) {
        self.inRate = max(1, inRate)
        self.outRate = max(1, outRate)
    }

    public func reset() {
        phase = 0
        hist0 = StereoSample()
        hist1 = StereoSample()
        hist2 = StereoSample()
    }

    @inline(__always)
    private func hermite(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, _ t: Float) -> Float {
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((c3 * t + c2) * t + c1) * t + c0
    }

    public func process(_ input: [StereoSample], count: Int, into output: inout [StereoSample]) -> Int {
        guard count > 0 else { return 0 }
        if abs(inRate - outRate) < 1.0 {
            if output.count < count { output = [StereoSample](repeating: StereoSample(), count: count) }
            for i in 0..<count { output[i] = input[i] }
            updateHistory(input: input, count: count)
            return count
        }

        let step = inRate / outRate
        let estCount = Int(ceil(Double(count) / step)) + 4
        if output.count < estCount {
            output = [StereoSample](repeating: StereoSample(), count: estCount)
        }

        @inline(__always)
        func sampleAt(_ index: Int) -> StereoSample {
            if index >= 0 {
                return input[min(index, count - 1)]
            } else if index == -1 {
                return hist2
            } else if index == -2 {
                return hist1
            } else {
                return hist0
            }
        }

        var outIdx = 0
        var pos = phase
        while pos < Double(count) {
            let idx = Int(floor(pos))
            let frac = Float(pos - Double(idx))
            let s0 = sampleAt(idx - 2)
            let s1 = sampleAt(idx - 1)
            let s2 = sampleAt(idx)
            let s3 = sampleAt(idx + 1)
            output[outIdx] = StereoSample(
                hermite(s0.l, s1.l, s2.l, s3.l, frac),
                hermite(s0.r, s1.r, s2.r, s3.r, frac)
            )
            outIdx += 1
            pos += step
        }
        phase = pos - Double(count)
        updateHistory(input: input, count: count)
        return outIdx
    }

    private func updateHistory(input: [StereoSample], count: Int) {
        if count >= 3 {
            hist0 = input[count - 3]
            hist1 = input[count - 2]
            hist2 = input[count - 1]
        } else {
            for i in 0..<count {
                hist0 = hist1
                hist1 = hist2
                hist2 = input[i]
            }
        }
    }
}
