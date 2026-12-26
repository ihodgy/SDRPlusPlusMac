import Foundation
import Accelerate

/// High-performance Accelerate/vDSP Complex FFT Engine implementing SDR++'s spectrum computation:
/// windowing (Rectangular / Blackman / Nuttall), FFT-shift (DC centered), dBFS normalization,
/// exponential smoothing, peak hold with decay, and per-VFO SNR estimation.
public final class FFTEngine {
    public private(set) var fftSize: Int
    public private(set) var windowType: FFTWindowType

    private var log2n: vDSP_Length
    private var fftSetup: FFTSetup
    private var window: [Float]
    private var windowGain: Float

    private var ringBuffer: [ComplexFloat]
    private var ringWritePos: Int = 0
    private var samplesSinceLastFFT: Int = 0

    // Working buffers
    private var splitRe: [Float]
    private var splitIm: [Float]
    private var magSq: [Float]
    private var rawDb: [Float]
    private var smoothedDb: [Float]
    private var holdDb: [Float]
    private var hasInitializedSmooth = false

    // Display processing settings
    public var fftRate: Double = 20.0
    public var smoothingEnabled: Bool = false
    public var smoothingSpeed: Float = 0.5
    public var holdEnabled: Bool = false
    public var holdSpeed: Float = 0.3
    public var snrSmoothingEnabled: Bool = false
    public var snrSmoothingSpeed: Float = 0.1
    private var smoothedSNR: Float = 0

    public init(size: Int = 8192, windowType: FFTWindowType = .nuttall) {
        let clamped = FFTEngine.nearestPowerOfTwo(size)
        self.fftSize = clamped
        self.windowType = windowType
        self.log2n = vDSP_Length(log2(Double(clamped)))
        self.fftSetup = vDSP_create_fftsetup(self.log2n, FFTRadix(kFFTRadix2))!
        self.window = DSPWindows.makeWindow(windowType, size: clamped)
        self.windowGain = max(1e-6, self.window.reduce(0, +))
        self.ringBuffer = [ComplexFloat](repeating: ComplexFloat(), count: clamped)
        self.splitRe = [Float](repeating: 0, count: clamped)
        self.splitIm = [Float](repeating: 0, count: clamped)
        self.magSq = [Float](repeating: 0, count: clamped)
        self.rawDb = [Float](repeating: -120, count: clamped)
        self.smoothedDb = [Float](repeating: -120, count: clamped)
        self.holdDb = [Float](repeating: -120, count: clamped)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    public static func nearestPowerOfTwo(_ n: Int) -> Int {
        let clamped = min(max(n, 1024), 524_288)
        var p = 1024
        while p < clamped && p < 524_288 { p <<= 1 }
        return p
    }

    public func reconfigure(size: Int, windowType: FFTWindowType) {
        let newSize = FFTEngine.nearestPowerOfTwo(size)
        if newSize != fftSize {
            vDSP_destroy_fftsetup(fftSetup)
            fftSize = newSize
            log2n = vDSP_Length(log2(Double(newSize)))
            fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
            ringBuffer = [ComplexFloat](repeating: ComplexFloat(), count: newSize)
            ringWritePos = 0
            samplesSinceLastFFT = 0
            splitRe = [Float](repeating: 0, count: newSize)
            splitIm = [Float](repeating: 0, count: newSize)
            magSq = [Float](repeating: 0, count: newSize)
            rawDb = [Float](repeating: -120, count: newSize)
            smoothedDb = [Float](repeating: -120, count: newSize)
            holdDb = [Float](repeating: -120, count: newSize)
            hasInitializedSmooth = false
        }
        self.windowType = windowType
        self.window = DSPWindows.makeWindow(windowType, size: fftSize)
        self.windowGain = max(1e-6, self.window.reduce(0, +))
    }

    public func reset() {
        ringBuffer = [ComplexFloat](repeating: ComplexFloat(), count: fftSize)
        ringWritePos = 0
        samplesSinceLastFFT = 0
        hasInitializedSmooth = false
        holdDb = [Float](repeating: -140, count: fftSize)
        smoothedDb = [Float](repeating: -140, count: fftSize)
    }

    /// Feeds IQ samples into the circular FFT buffer and returns an FFT frame when ready according to `fftRate`.
    public func feed(samples: [ComplexFloat], count: Int, sampleRate: Double) -> (bins: [Float], holdBins: [Float])? {
        guard count > 0, sampleRate > 0 else { return nil }
        let n = fftSize
        for i in 0..<count {
            ringBuffer[ringWritePos] = samples[i]
            ringWritePos += 1
            if ringWritePos >= n { ringWritePos = 0 }
        }
        samplesSinceLastFFT += count
        let interval = max(256, Int(round(sampleRate / max(1.0, fftRate))))
        guard samplesSinceLastFFT >= interval else { return nil }
        samplesSinceLastFFT = 0
        return computeCurrentFrame()
    }

    /// Direct one-shot FFT computation on an exact buffer (useful for unit tests & offline inspection).
    public func computeSpectrum(from samples: [ComplexFloat]) -> [Float] {
        let n = fftSize
        let copyCount = min(samples.count, n)
        for i in 0..<copyCount {
            let w = window[i]
            splitRe[i] = samples[i].re * w
            splitIm[i] = samples[i].im * w
        }
        if copyCount < n {
            for i in copyCount..<n {
                splitRe[i] = 0
                splitIm[i] = 0
            }
        }
        return runFFTAndConvertToDB()
    }

    private func computeCurrentFrame() -> (bins: [Float], holdBins: [Float]) {
        let n = fftSize
        let start = ringWritePos
        for i in 0..<n {
            let idx = (start + i) % n
            let s = ringBuffer[idx]
            let w = window[i]
            splitRe[i] = s.re * w
            splitIm[i] = s.im * w
        }
        let bins = runFFTAndConvertToDB()

        if !hasInitializedSmooth {
            smoothedDb = bins
            holdDb = bins
            hasInitializedSmooth = true
        } else {
            if smoothingEnabled {
                let a = max(0.01, min(1.0, smoothingSpeed))
                let ia = 1.0 - a
                for i in 0..<n {
                    smoothedDb[i] = smoothedDb[i] * ia + bins[i] * a
                }
            } else {
                smoothedDb = bins
            }

            if holdEnabled {
                let decay = max(0.01, holdSpeed)
                for i in 0..<n {
                    let cur = smoothedDb[i]
                    if cur > holdDb[i] {
                        holdDb[i] = cur
                    } else {
                        holdDb[i] = max(cur, holdDb[i] - decay)
                    }
                }
            } else {
                holdDb = smoothedDb
            }
        }
        return (smoothedDb, holdDb)
    }

    private func runFFTAndConvertToDB() -> [Float] {
        let n = fftSize
        let half = n / 2
        let normScale = 1.0 / (windowGain * windowGain)

        splitRe.withUnsafeMutableBufferPointer { rePtr in
            splitIm.withUnsafeMutableBufferPointer { imPtr in
                var split = DSPSplitComplex(realp: rePtr.baseAddress!, imagp: imPtr.baseAddress!)
                vDSP_fft_zip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magSq, 1, vDSP_Length(n))
            }
        }

        // Convert to dBFS and FFT-shift so DC sits at index n/2
        for i in 0..<n {
            let shifted = (i + half) % n
            let p = max(magSq[shifted] * normScale, 1e-16)
            rawDb[i] = 10.0 * log10f(p)
        }
        return rawDb
    }

    /// Computes SNR (peak - average noise floor in dB) for a VFO window in the current spectrum.
    public func estimateVFOSNR(bins: [Float], sampleRate: Double, offsetHz: Double, bandwidthHz: Double) -> Float {
        guard !bins.isEmpty, sampleRate > 0 else { return 0 }
        let n = bins.count
        let lowHz = offsetHz - bandwidthHz / 2.0
        let highHz = offsetHz + bandwidthHz / 2.0
        let startBin = max(0, min(n - 1, Int(((lowHz / sampleRate) + 0.5) * Double(n))))
        let endBin = max(startBin, min(n - 1, Int(((highHz / sampleRate) + 0.5) * Double(n))))

        var peak: Float = -200
        var sum: Float = 0
        let span = max(1, endBin - startBin + 1)
        for i in startBin...endBin {
            let v = bins[i]
            if v > peak { peak = v }
            sum += v
        }
        let avg = sum / Float(span)
        let rawSNR = max(0, peak - avg)
        if snrSmoothingEnabled {
            let a = max(0.01, min(1.0, snrSmoothingSpeed))
            smoothedSNR = smoothedSNR * (1.0 - a) + rawSNR * a
            return smoothedSNR
        } else {
            smoothedSNR = rawSNR
            return rawSNR
        }
    }
}
