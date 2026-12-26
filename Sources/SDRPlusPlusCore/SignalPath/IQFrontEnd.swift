import Foundation

/// Central IQ Front-End mirroring SDR++ `IQFrontEnd` (core/src/signal_path/iq_frontend.h):
/// Pre-processing (Power Decimation -> Invert IQ -> DC Blocker) ->
/// Priority Audio VFO Demodulators + Dedicated Async FFT Worker (never blocks audio!).
public final class IQFrontEnd: @unchecked Sendable {
    public let fftEngine: FFTEngine
    private let decimator = PowerDecimator()
    private let dcBlocker = DCBlockerComplex()
    private let lock = NSLock()
    private let fftLock = NSLock()
    private let fftQueue = DispatchQueue(label: "SDRPlusPlus.FFTWorker", qos: .utility)
    private var fftBusy: Bool = false

    private var rawSampleRate: Double = 2_400_000
    public var dcBlockingEnabled: Bool = false
    public var invertIQEnabled: Bool = false

    private var channels: [String: RadioDemodulatorChannel] = [:]
    private var preprocBuf: [ComplexFloat] = []

    /// Called on FFT worker thread whenever a new FFT frame is computed
    public var onFFTFrame: ((_ bins: [Float], _ holdBins: [Float], _ effectiveSampleRate: Double) -> Void)?
    /// Called on DSP worker thread for each channel's demodulated stereo audio
    public var onAudioSamples: ((_ channelID: String, _ samples: [StereoSample]) -> Void)?
    /// Optional baseband IQ tap (for IQ Recorder)
    public var onBasebandIQ: ((_ samples: [ComplexFloat], _ count: Int, _ sampleRate: Double) -> Void)?

    public init(fftSize: Int = 8192, windowType: FFTWindowType = .nuttall) {
        self.fftEngine = FFTEngine(size: fftSize, windowType: windowType)
    }

    public var effectiveSampleRate: Double {
        lock.lock()
        defer { lock.unlock() }
        return rawSampleRate / Double(max(1, decimator.currentRatio))
    }

    public func setSampleRate(_ sr: Double) {
        lock.lock()
        rawSampleRate = max(8_000, sr)
        let eff = rawSampleRate / Double(max(1, decimator.currentRatio))
        dcBlocker.setRate(Float(min(0.1, 50.0 / eff)))
        for ch in channels.values {
            ch.setSampleRates(inputSampleRate: eff, audioSampleRate: ch.audioSampleRate)
        }
        lock.unlock()
    }

    public func setDecimation(_ ratio: Int) {
        lock.lock()
        decimator.setRatio(ratio)
        let eff = rawSampleRate / Double(max(1, decimator.currentRatio))
        dcBlocker.setRate(Float(min(0.1, 50.0 / eff)))
        for ch in channels.values {
            ch.setSampleRates(inputSampleRate: eff, audioSampleRate: ch.audioSampleRate)
        }
        lock.unlock()

        fftLock.lock()
        fftEngine.reset()
        fftLock.unlock()
    }

    public func setFFTParameters(size: Int, window: FFTWindowType, rate: Double,
                                 smoothing: Bool, smoothingSpeed: Float,
                                 hold: Bool, holdSpeed: Float,
                                 snrSmoothing: Bool, snrSmoothingSpeed: Float) {
        fftLock.lock()
        fftEngine.reconfigure(size: size, windowType: window)
        fftEngine.fftRate = max(1, rate)
        fftEngine.smoothingEnabled = smoothing
        fftEngine.smoothingSpeed = smoothingSpeed
        fftEngine.holdEnabled = hold
        fftEngine.holdSpeed = holdSpeed
        fftEngine.snrSmoothingEnabled = snrSmoothing
        fftEngine.snrSmoothingSpeed = snrSmoothingSpeed
        fftLock.unlock()
    }

    public func registerChannel(_ channel: RadioDemodulatorChannel) {
        lock.lock()
        let eff = rawSampleRate / Double(max(1, decimator.currentRatio))
        channel.setSampleRates(inputSampleRate: eff, audioSampleRate: channel.audioSampleRate)
        channels[channel.id] = channel
        lock.unlock()
    }

    public func unregisterChannel(id: String) {
        lock.lock()
        channels.removeValue(forKey: id)
        lock.unlock()
    }

    public func channel(id: String) -> RadioDemodulatorChannel? {
        lock.lock()
        defer { lock.unlock() }
        return channels[id]
    }

    public func reset() {
        lock.lock()
        dcBlocker.reset()
        lock.unlock()
        fftLock.lock()
        fftEngine.reset()
        fftLock.unlock()
    }

    /// Entry point for IQ sample blocks coming from any SDRSource.
    /// Audio demodulation runs first with zero FFT blocking; FFT runs asynchronously on `fftQueue`.
    public func pushIQ(_ samples: [ComplexFloat], count: Int) {
        guard count > 0 else { return }
        lock.lock()
        let effCount = decimator.process(samples, count: count, into: &preprocBuf)
        let effSR = rawSampleRate / Double(max(1, decimator.currentRatio))

        if invertIQEnabled {
            for i in 0..<effCount {
                preprocBuf[i].im = -preprocBuf[i].im
            }
        }
        if dcBlockingEnabled {
            dcBlocker.processInPlace(&preprocBuf, count: effCount)
        }

        let activeChannels = Array(channels.values)
        let iqTap = onBasebandIQ
        let fftCB = onFFTFrame
        let audioCB = onAudioSamples
        let snapshotBuf = Array(preprocBuf.prefix(effCount))
        lock.unlock()

        // 1. Highest priority: Demodulate audio for every VFO immediately (never stalled by FFT)
        for ch in activeChannels {
            let audio = ch.processIQ(snapshotBuf, count: effCount)
            if !audio.isEmpty {
                audioCB?(ch.id, audio)
            }
        }

        // 2. Baseband IQ recording tap
        if let tap = iqTap {
            tap(snapshotBuf, effCount, effSR)
        }

        // 3. Asynchronous FFT calculation (drops frame if FFT worker is busy, never backs up audio!)
        fftLock.lock()
        let canDispatchFFT = !fftBusy
        if canDispatchFFT { fftBusy = true }
        fftLock.unlock()

        if canDispatchFFT {
            fftQueue.async { [weak self] in
                guard let self else { return }
                self.fftLock.lock()
                let result = self.fftEngine.feed(samples: snapshotBuf, count: effCount, sampleRate: effSR)
                self.fftBusy = false
                self.fftLock.unlock()
                if let (bins, hold) = result {
                    fftCB?(bins, hold, effSR)
                }
            }
        }
    }
}
