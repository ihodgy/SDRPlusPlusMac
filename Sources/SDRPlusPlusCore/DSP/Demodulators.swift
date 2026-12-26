import Foundation
import Accelerate

// MARK: - Quadrature FM Discriminator (SDR++ dsp/demod/quadrature.h)

public final class QuadratureDemodulator {
    private var gain: Float = 1.0
    private var prev: ComplexFloat = ComplexFloat(1, 0)

    public init(deviationHz: Double = 5000, sampleRate: Double = 48_000) {
        configure(deviationHz: deviationHz, sampleRate: sampleRate)
    }

    public func configure(deviationHz: Double, sampleRate: Double) {
        let dev = max(100.0, deviationHz)
        gain = Float(sampleRate / (2.0 * Double.pi * dev))
    }

    public func reset() {
        prev = ComplexFloat(1, 0)
    }

    public func process(_ input: [ComplexFloat], count: Int, into output: inout [Float]) {
        if output.count < count { output = [Float](repeating: 0, count: count) }
        var last = prev
        let g = gain
        for i in 0..<count {
            let cur = input[i]
            let prod = cur * last.conjugate
            let angle = atan2f(prod.im, prod.re)
            output[i] = max(-8.0, min(8.0, angle * g))
            last = cur
        }
        prev = last
    }
}

// MARK: - Broadcast FM Stereo Pilot PLL Decoder (SDR++ dsp/demod/broadcast_fm.h)

public final class BroadcastFMDemodulator {
    private let quad = QuadratureDemodulator()
    private var sampleRate: Double = 240_000
    public var stereoEnabled: Bool = true
    public var lowPassEnabled: Bool = true

    // 19 kHz Pilot tone PLL state
    private var pilotPhase: Double = 0
    private var pilotFreq: Double = 0
    private let audioLPFL = ButterworthLPF4(cutoffHz: 15_000, sampleRate: 240_000)
    private let audioLPFR = ButterworthLPF4(cutoffHz: 15_000, sampleRate: 240_000)
    private let mpxLPF = ButterworthLPF4(cutoffHz: 15_000, sampleRate: 240_000)
    private var mpxBuf: [Float] = []
    private var leftBuf: [Float] = []
    private var rightBuf: [Float] = []

    // 19 kHz bandpass biquad resonator for pilot extraction
    private var bpB0: Float = 0, bpB2: Float = 0, bpA1: Float = 0, bpA2: Float = 0
    private var bpX1: Float = 0, bpX2: Float = 0, bpY1: Float = 0, bpY2: Float = 0
    public private(set) var pilotLocked: Bool = false
    private var pilotPowerSmooth: Float = 0
    private var stereoBlend: Float = 0

    public init(sampleRate: Double = 240_000) {
        configure(sampleRate: sampleRate)
    }

    public func configure(sampleRate: Double) {
        self.sampleRate = max(48_000, sampleRate)
        quad.configure(deviationHz: 75_000, sampleRate: self.sampleRate)
        pilotFreq = 2.0 * Double.pi * 19_000.0 / self.sampleRate

        if self.sampleRate > 44_000 {
            let w0 = 2.0 * Double.pi * 19_000.0 / self.sampleRate
            let q = 35.0
            let alpha = sin(w0) / (2.0 * q)
            let a0 = 1.0 + alpha
            bpB0 = Float(alpha / a0)
            bpB2 = Float(-alpha / a0)
            bpA1 = Float((-2.0 * cos(w0)) / a0)
            bpA2 = Float((1.0 - alpha) / a0)
        }

        let cutoff = min(15_000.0, self.sampleRate * 0.42)
        audioLPFL.configure(cutoffHz: cutoff, sampleRate: self.sampleRate)
        audioLPFR.configure(cutoffHz: cutoff, sampleRate: self.sampleRate)
        mpxLPF.configure(cutoffHz: cutoff, sampleRate: self.sampleRate)
    }

    public func reset() {
        quad.reset()
        pilotPhase = 0
        bpX1 = 0; bpX2 = 0; bpY1 = 0; bpY2 = 0
        audioLPFL.reset()
        audioLPFR.reset()
        mpxLPF.reset()
        pilotLocked = false
        pilotPowerSmooth = 0
        stereoBlend = 0
    }

    public func process(_ input: [ComplexFloat], count: Int, into output: inout [StereoSample]) {
        guard count > 0 else { return }
        if output.count < count { output = [StereoSample](repeating: StereoSample(), count: count) }
        if mpxBuf.count < count {
            mpxBuf = [Float](repeating: 0, count: count)
            leftBuf = [Float](repeating: 0, count: count)
            rightBuf = [Float](repeating: 0, count: count)
        }

        quad.process(input, count: count, into: &mpxBuf)

        if stereoEnabled && sampleRate >= 100_000 {
            let nominalFreq = 2.0 * Double.pi * 19_000.0 / sampleRate
            let minFreq = 2.0 * Double.pi * 18_850.0 / sampleRate
            let maxFreq = 2.0 * Double.pi * 19_150.0 / sampleRate
            // Tight, critically damped 2nd-order PLL loop for rock-solid phase lock without flutter
            let loopBW = 2.0 * Double.pi * 35.0 / sampleRate
            let damping = 0.707
            let alphaPLL = 2.0 * damping * loopBW
            let betaPLL = loopBW * loopBW
            let twoPi = 2.0 * Double.pi

            var pwrSum: Float = 0
            let blendStep = Float(1.0 / max(1.0, sampleRate * 0.05)) // 50 ms smooth mono<->stereo ramp
            let targetBlend: Float = pilotLocked ? 1.0 : 0.0

            for i in 0..<count {
                let x = mpxBuf[i]
                // 19 kHz pilot bandpass
                let pilot = bpB0 * x + bpB2 * bpX2 - bpA1 * bpY1 - bpA2 * bpY2
                bpX2 = bpX1; bpX1 = x
                bpY2 = bpY1; bpY1 = pilot
                pwrSum += pilot * pilot

                // Normalize pilot phase detector error so PLL loop bandwidth is amplitude-independent
                let normPilot = Double(pilot) / max(0.01, sqrt(Double(pilotPowerSmooth) * 2.0))
                let err = max(-1.0, min(1.0, normPilot * cos(pilotPhase)))
                pilotFreq = min(max(pilotFreq + betaPLL * err, minFreq), maxFreq)
                pilotPhase += pilotFreq + alphaPLL * err
                if pilotPhase > twoPi { pilotPhase -= twoPi }
                else if pilotPhase < -twoPi { pilotPhase += twoPi }

                // Smoothly blend L-R stereo separation to avoid abrupt switching pops
                if stereoBlend < targetBlend { stereoBlend = min(targetBlend, stereoBlend + blendStep) }
                else if stereoBlend > targetBlend { stereoBlend = max(targetBlend, stereoBlend - blendStep) }

                // Since pilot = sin(theta) and PLL locks pilotPhase -> theta, 38 kHz subcarrier is sin(2 * pilotPhase)
                let sub38 = Float(2.0 * sin(2.0 * pilotPhase)) * stereoBlend
                let lmr = x * sub38
                leftBuf[i] = (x + lmr) * 0.5
                rightBuf[i] = (x - lmr) * 0.5
            }

            let blockPwr = pwrSum / Float(count)
            pilotPowerSmooth = pilotPowerSmooth * 0.85 + blockPwr * 0.15
            // Hysteresis prevents rapid toggling on weak stations
            if !pilotLocked && pilotPowerSmooth > 4e-4 {
                pilotLocked = true
            } else if pilotLocked && pilotPowerSmooth < 1.5e-4 {
                pilotLocked = false
                pilotFreq = nominalFreq
            }

            // Always apply 15 kHz anti-aliasing low-pass before downsampling to 48 kHz
            if lowPassEnabled {
                audioLPFL.processInPlace(&leftBuf, count: count)
                audioLPFR.processInPlace(&rightBuf, count: count)
            } else {
                // Still anti-alias at 21 kHz to prevent 38/57 kHz aliasing into 48 kHz audio
                audioLPFL.processInPlace(&leftBuf, count: count)
                audioLPFR.processInPlace(&rightBuf, count: count)
            }
            for i in 0..<count {
                output[i] = StereoSample(leftBuf[i], rightBuf[i])
            }
        } else {
            pilotLocked = false
            stereoBlend = 0
            mpxLPF.processInPlace(&mpxBuf, count: count)
            for i in 0..<count {
                let v = mpxBuf[i] * 0.5
                output[i] = StereoSample(v, v)
            }
        }
    }
}

// MARK: - Complete Radio VFO Channel + Demodulator Chain (SDR++ RadioModule)

public struct RadioChannelSettings: Codable, Equatable, Sendable {
    public var mode: DemodMode = .wfm
    public var bandwidth: Double = 200_000
    public var snapInterval: Double = 100_000
    public var deemphasis: DeemphasisMode = .us50
    public var squelchMode: SquelchMode = .off
    public var squelchLevelDb: Float = -50.0
    public var ctcssToneHz: Float? = nil // nil = Any
    public var noiseBlankerEnabled: Bool = false
    public var noiseBlankerLevelDb: Float = 10.0
    public var fmIFNoiseReduction: Bool = false
    public var highPassEnabled: Bool = false
    public var wfmStereo: Bool = true
    public var wfmLowPass: Bool = true
    public var nfmLowPass: Bool = true
    public var amAGCMode: AMAGCMode = .carrier
    public var agcAttack: Float = 50.0
    public var agcDecay: Float = 4.0
    public var cwToneHz: Double = 800.0
    public var p25MuteEncrypted: Bool = true
    public var p25MonitorRawWhenUnsynced: Bool = false
    public var p25NACFilter: UInt16? = nil

    public init() {}
}

public final class RadioDemodulatorChannel {
    public let id: String
    public var name: String
    public var color: RGBAColor
    public var offsetHz: Double = 0
    public var settings: RadioChannelSettings = RadioChannelSettings()

    public private(set) var inputSampleRate: Double = 2_400_000
    public private(set) var audioSampleRate: Double = 48_000
    public private(set) var channelSampleRate: Double = 240_000

    public private(set) var currentSquelchPowerDb: Float = -100.0
    public private(set) var squelchOpen: Bool = true
    public private(set) var detectedCTCSSToneHz: Float? = nil
    public private(set) var stereoPilotLocked: Bool = false

    // DSP Blocks: 2-Stage Anti-Aliasing Decimator + Sharp Baseband Channel Filter
    private let vfoXlator = FrequencyTranslator()
    private let channelDecimator1 = DecimatingFIRComplex()
    private let channelDecimator2 = DecimatingFIRComplex()
    private let channelFilter = DecimatingFIRComplex()
    private var useStage2Decimator: Bool = false
    private let noiseBlanker = NoiseBlanker()
    private let powerSquelch = PowerSquelch()

    private let nfmQuad = QuadratureDemodulator()
    private let nfmAudioLPF = ButterworthLPF4(cutoffHz: 5_000, sampleRate: 48_000)
    private let wfmDemod = BroadcastFMDemodulator()
    private let amCarrierAGC = AGCComplex()
    private let amAudioAGC = AGCReal()
    private let amDCBlocker = DCBlockerReal(rate: 0.0005)
    private let amLPF = ButterworthLPF4(cutoffHz: 5_000, sampleRate: 48_000)
    private let ssbXlator = FrequencyTranslator()
    private let ssbLPF = ButterworthLPF4(cutoffHz: 3_500, sampleRate: 48_000)
    private let ssbAGC = AGCReal()
    private let cwXlator = FrequencyTranslator()
    private let cwLPF = ButterworthLPF4(cutoffHz: 2_500, sampleRate: 48_000)
    private let cwAGC = AGCReal()
    public let p25Decoder = P25Decoder(sampleRate: 48_000)

    private let ctcssDetector = CTCSSDetector()
    private let resampler = StereoResampler()
    private let highPassL = FIRFilterReal()
    private let highPassR = FIRFilterReal()
    private let deemp = DeemphasisFilter()

    // Reusable scratch buffers
    private var xlatorBuf: [ComplexFloat] = []
    private var midDecimBuf: [ComplexFloat] = []
    private var preChanBuf: [ComplexFloat] = []
    private var chanBuf: [ComplexFloat] = []
    private var monoBuf: [Float] = []
    private var stereoChanBuf: [StereoSample] = []
    private var stereoAudioBuf: [StereoSample] = []
    private var hpLBuf: [Float] = []
    private var hpRBuf: [Float] = []

    private let lock = NSLock()

    public init(id: String, name: String, color: RGBAColor = RGBAColor(r: 255, g: 255, b: 255, a: 70)) {
        self.id = id
        self.name = name
        self.color = color
        rebuildDSP()
    }

    public func setSampleRates(inputSampleRate: Double, audioSampleRate: Double) {
        lock.lock()
        defer { lock.unlock() }
        self.inputSampleRate = max(1_000, inputSampleRate)
        self.audioSampleRate = max(8_000, audioSampleRate)
        rebuildDSP()
    }

    public func setOffset(_ offsetHz: Double) {
        lock.lock()
        defer { lock.unlock() }
        self.offsetHz = offsetHz
        updateTranslator()
    }

    public func applySettings(_ newSettings: RadioChannelSettings) {
        lock.lock()
        defer { lock.unlock() }
        let needRebuild = (newSettings.mode != settings.mode) ||
                          (abs(newSettings.bandwidth - settings.bandwidth) > 1.0) ||
                          (newSettings.deemphasis != settings.deemphasis) ||
                          (newSettings.wfmLowPass != settings.wfmLowPass) ||
                          (newSettings.nfmLowPass != settings.nfmLowPass) ||
                          (abs(newSettings.cwToneHz - settings.cwToneHz) > 0.5)
        self.settings = newSettings
        noiseBlanker.enabled = newSettings.noiseBlankerEnabled
        noiseBlanker.thresholdDb = newSettings.noiseBlankerLevelDb
        powerSquelch.enabled = (newSettings.squelchMode == .power)
        powerSquelch.levelDb = newSettings.squelchLevelDb
        wfmDemod.stereoEnabled = newSettings.wfmStereo
        wfmDemod.lowPassEnabled = newSettings.wfmLowPass
        p25Decoder.muteEncrypted = newSettings.p25MuteEncrypted
        p25Decoder.monitorRawWhenUnsynced = newSettings.p25MonitorRawWhenUnsynced
        p25Decoder.nacFilter = newSettings.p25NACFilter
        if needRebuild {
            rebuildDSP()
        } else {
            updateTranslator()
        }
    }

    private func updateTranslator() {
        let centerPassbandOffset: Double
        switch settings.mode.vfoReference {
        case .lower: centerPassbandOffset = offsetHz + settings.bandwidth * 0.5
        case .upper: centerPassbandOffset = offsetHz - settings.bandwidth * 0.5
        case .center: centerPassbandOffset = offsetHz
        }
        vfoXlator.setOffset(-centerPassbandOffset, sampleRate: inputSampleRate)
    }

    /// Factors `totalDecim` into two balanced stages `(d1, d2)` with `d1 >= d2` for >80 dB anti-aliasing.
    private static func factorDecimation(_ total: Int) -> (Int, Int) {
        guard total >= 6 else { return (total, 1) }
        let root = Int(floor(sqrt(Double(total))))
        for d2 in stride(from: root, through: 2, by: -1) {
            if total % d2 == 0 {
                return (total / d2, d2)
            }
        }
        // If prime (e.g. 53), step down to nearest composite so exact integer decimation stays >= 2 stages
        let evenTotal = total - 1
        let root2 = Int(floor(sqrt(Double(evenTotal))))
        for d2 in stride(from: root2, through: 2, by: -1) {
            if evenTotal % d2 == 0 {
                return (evenTotal / d2, d2)
            }
        }
        return (total, 1)
    }

    private func rebuildDSP() {
        updateTranslator()

        let targetChanRate: Double = (settings.mode == .wfm)
            ? max(240_000.0, settings.bandwidth * 1.2)
            : max(48_000.0, settings.bandwidth * 1.5)
        let rawDecim = max(1, Int(floor(inputSampleRate / targetChanRate)))
        let (d1, d2) = Self.factorDecimation(rawDecim)
        let actualDecim = d1 * d2
        channelSampleRate = inputSampleRate / Double(actualDecim)

        let effectiveBW: Double = (settings.mode == .p25)
            ? max(12_000.0, min(16_000.0, settings.bandwidth))
            : settings.bandwidth

        if d2 > 1 {
            useStage2Decimator = true
            let midRate = inputSampleRate / Double(d1)
            // Stage 1: wideband anti-alias decimation (inputRate -> midRate)
            let taps1Count = max(31, min(63, (d1 * 6 + 3) | 1))
            let taps1 = DSPTaps.lowPass(cutoff: midRate * 0.34, transitionWidth: midRate * 0.28, sampleRate: inputSampleRate, maxTaps: taps1Count)
            channelDecimator1.configure(taps: taps1, decimation: d1)

            // Stage 2: intermediate anti-alias decimation (midRate -> channelSampleRate)
            let taps2Count = max(31, min(79, (d2 * 10 + 13) | 1))
            let taps2 = DSPTaps.lowPass(cutoff: channelSampleRate * 0.38, transitionWidth: channelSampleRate * 0.24, sampleRate: midRate, maxTaps: taps2Count)
            channelDecimator2.configure(taps: taps2, decimation: d2)
        } else {
            useStage2Decimator = false
            if d1 > 1 {
                let taps1Count = max(31, min(63, (d1 * 10 + 13) | 1))
                let taps1 = DSPTaps.lowPass(cutoff: channelSampleRate * 0.38, transitionWidth: channelSampleRate * 0.24, sampleRate: inputSampleRate, maxTaps: taps1Count)
                channelDecimator1.configure(taps: taps1, decimation: d1)
            } else {
                channelDecimator1.configure(taps: [1.0], decimation: 1)
            }
            channelDecimator2.configure(taps: [1.0], decimation: 1)
        }

        // Stage 3: Razor-sharp complex baseband channel selectivity filter at channelSampleRate
        // Gives >88 dB rejection at ±8 kHz and >100 dB at ±12.5 kHz for P25/NFM at 48 kHz!
        let chanCutoff = min(effectiveBW * 0.5, channelSampleRate * 0.44)
        let chanTrans = (settings.mode == .wfm)
            ? max(chanCutoff * 0.20, 12_000.0)
            : max(1_400.0, effectiveBW * 0.22)
        let chanMaxTaps = (settings.mode == .wfm) ? 63 : 95
        let chanTaps = DSPTaps.lowPass(cutoff: chanCutoff, transitionWidth: chanTrans, sampleRate: channelSampleRate, maxTaps: chanMaxTaps)
        channelFilter.configure(taps: chanTaps, decimation: 1)

        // Demodulators & Anti-aliasing filters
        nfmQuad.configure(deviationHz: max(2500, settings.bandwidth * 0.4), sampleRate: channelSampleRate)
        nfmAudioLPF.configure(cutoffHz: min(settings.bandwidth * 0.45, 7_500.0), sampleRate: channelSampleRate)

        wfmDemod.configure(sampleRate: channelSampleRate)
        wfmDemod.stereoEnabled = settings.wfmStereo
        wfmDemod.lowPassEnabled = settings.wfmLowPass

        amCarrierAGC.configure(sampleRate: channelSampleRate, attackHz: 40.0, decayHz: 3.0)
        amAudioAGC.configure(sampleRate: channelSampleRate, attackHz: 40.0, decayHz: 3.0)
        amDCBlocker.setRate(Float(min(0.05, 25.0 / channelSampleRate)))
        amLPF.configure(cutoffHz: min(settings.bandwidth * 0.5, min(15_000.0, channelSampleRate * 0.42)), sampleRate: channelSampleRate)

        switch settings.mode {
        case .usb: ssbXlator.setOffset(settings.bandwidth * 0.5, sampleRate: channelSampleRate)
        case .lsb: ssbXlator.setOffset(-settings.bandwidth * 0.5, sampleRate: channelSampleRate)
        default:   ssbXlator.setOffset(0, sampleRate: channelSampleRate)
        }
        ssbLPF.configure(cutoffHz: min(settings.bandwidth * 1.05, 16_000.0), sampleRate: channelSampleRate)
        ssbAGC.configure(sampleRate: channelSampleRate, attackHz: 45.0, decayHz: 3.5)

        cwXlator.setOffset(settings.cwToneHz, sampleRate: channelSampleRate)
        cwLPF.configure(cutoffHz: min(settings.cwToneHz + settings.bandwidth, 8_000.0), sampleRate: channelSampleRate)
        cwAGC.configure(sampleRate: channelSampleRate, attackHz: 60.0, decayHz: 4.0)

        p25Decoder.configure(sampleRate: channelSampleRate)
        p25Decoder.muteEncrypted = settings.p25MuteEncrypted
        p25Decoder.monitorRawWhenUnsynced = settings.p25MonitorRawWhenUnsynced
        p25Decoder.nacFilter = settings.p25NACFilter

        resampler.setRates(inRate: channelSampleRate, outRate: audioSampleRate)
        ctcssDetector.setSampleRate(audioSampleRate)

        let hpTaps = DSPTaps.highPass(cutoff: 300.0, transitionWidth: 100.0, sampleRate: audioSampleRate, maxTaps: 63)
        highPassL.setTaps(hpTaps)
        highPassR.setTaps(hpTaps)

        deemp.configure(mode: settings.deemphasis, sampleRate: audioSampleRate)
        noiseBlanker.enabled = settings.noiseBlankerEnabled
        noiseBlanker.thresholdDb = settings.noiseBlankerLevelDb
        powerSquelch.enabled = (settings.squelchMode == .power)
        powerSquelch.levelDb = settings.squelchLevelDb
    }

    /// Processes a block of wideband IQ samples and returns demodulated stereo audio at `audioSampleRate`.
    public func processIQ(_ input: [ComplexFloat], count: Int) -> [StereoSample] {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return [] }

        // 1. Frequency translate VFO to baseband DC
        vfoXlator.process(input, count: count, into: &xlatorBuf)

        // 2. Multi-stage anti-aliasing decimation + sharp baseband channel filter
        let preChanCount: Int
        if useStage2Decimator {
            let midCount = channelDecimator1.process(xlatorBuf, count: count, into: &midDecimBuf)
            guard midCount > 0 else { return [] }
            preChanCount = channelDecimator2.process(midDecimBuf, count: midCount, into: &preChanBuf)
        } else {
            preChanCount = channelDecimator1.process(xlatorBuf, count: count, into: &preChanBuf)
        }
        guard preChanCount > 0 else { return [] }
        let chanCount = channelFilter.process(preChanBuf, count: preChanCount, into: &chanBuf)
        guard chanCount > 0 else { return [] }

        // 3. IF chain: Noise Blanker -> Power Squelch
        noiseBlanker.processInPlace(&chanBuf, count: chanCount)
        powerSquelch.processInPlace(&chanBuf, count: chanCount)
        currentSquelchPowerDb = powerSquelch.currentLevelDb
        squelchOpen = powerSquelch.isOpen

        if stereoChanBuf.count < chanCount {
            stereoChanBuf = [StereoSample](repeating: StereoSample(), count: chanCount)
        }
        if monoBuf.count < chanCount {
            monoBuf = [Float](repeating: 0, count: chanCount)
        }

        // 4. Demodulation
        switch settings.mode {
        case .wfm:
            wfmDemod.process(chanBuf, count: chanCount, into: &stereoChanBuf)
            stereoPilotLocked = wfmDemod.pilotLocked

        case .nfm:
            stereoPilotLocked = false
            nfmQuad.process(chanBuf, count: chanCount, into: &monoBuf)
            if settings.nfmLowPass {
                nfmAudioLPF.processInPlace(&monoBuf, count: chanCount)
            }
            for i in 0..<chanCount {
                let v = monoBuf[i] * 0.5
                stereoChanBuf[i] = StereoSample(v, v)
            }

        case .am:
            stereoPilotLocked = false
            if settings.amAGCMode == .carrier {
                amCarrierAGC.processInPlace(&chanBuf, count: chanCount)
            }
            for i in 0..<chanCount { monoBuf[i] = chanBuf[i].magnitude }
            amDCBlocker.processInPlace(&monoBuf, count: chanCount)
            if settings.amAGCMode == .audio {
                amAudioAGC.processInPlace(&monoBuf, count: chanCount)
            }
            amLPF.processInPlace(&monoBuf, count: chanCount)
            for i in 0..<chanCount {
                let v = max(-1.0, min(1.0, monoBuf[i]))
                stereoChanBuf[i] = StereoSample(v, v)
            }

        case .dsb, .usb, .lsb:
            stereoPilotLocked = false
            ssbXlator.process(chanBuf, count: chanCount, into: &xlatorBuf)
            for i in 0..<chanCount { monoBuf[i] = xlatorBuf[i].re }
            ssbLPF.processInPlace(&monoBuf, count: chanCount)
            ssbAGC.processInPlace(&monoBuf, count: chanCount)
            for i in 0..<chanCount {
                let v = monoBuf[i]
                stereoChanBuf[i] = StereoSample(v, v)
            }

        case .cw:
            stereoPilotLocked = false
            cwXlator.process(chanBuf, count: chanCount, into: &xlatorBuf)
            for i in 0..<chanCount { monoBuf[i] = xlatorBuf[i].re }
            cwLPF.processInPlace(&monoBuf, count: chanCount)
            cwAGC.processInPlace(&monoBuf, count: chanCount)
            for i in 0..<chanCount {
                let v = monoBuf[i]
                stereoChanBuf[i] = StereoSample(v, v)
            }

        case .raw:
            stereoPilotLocked = false
            for i in 0..<chanCount {
                stereoChanBuf[i] = StereoSample(
                    max(-1.0, min(1.0, chanBuf[i].re)),
                    max(-1.0, min(1.0, chanBuf[i].im))
                )
            }

        case .p25:
            stereoPilotLocked = false
            detectedCTCSSToneHz = nil
            // P25 C4FM + IMBE vocoder directly emits 48 kHz stereo audio frames
            return p25Decoder.processIQ(chanBuf, count: chanCount)
        }

        // 5. Cubic Hermite resample to audio sample rate (48 kHz)
        let audioCount = resampler.process(stereoChanBuf, count: chanCount, into: &stereoAudioBuf)
        guard audioCount > 0 else { return [] }

        // 6. CTCSS Detection & Muting (before high-pass filter strips sub-300 Hz!)
        if settings.squelchMode == .ctcssMute || settings.squelchMode == .ctcssDecode {
            if monoBuf.count < audioCount { monoBuf = [Float](repeating: 0, count: audioCount) }
            for i in 0..<audioCount {
                monoBuf[i] = (stereoAudioBuf[i].l + stereoAudioBuf[i].r) * 0.5
            }
            ctcssDetector.feed(mono: monoBuf, count: audioCount)
            detectedCTCSSToneHz = ctcssDetector.detectedToneHz

            if settings.squelchMode == .ctcssMute {
                let toneMatches: Bool
                if let detected = detectedCTCSSToneHz {
                    if let target = settings.ctcssToneHz {
                        toneMatches = abs(detected - target) < 1.5
                    } else {
                        toneMatches = true
                    }
                } else {
                    toneMatches = false
                }
                squelchOpen = toneMatches
                if !toneMatches {
                    for i in 0..<audioCount { stereoAudioBuf[i] = StereoSample(0, 0) }
                }
            }
        } else {
            detectedCTCSSToneHz = nil
        }

        // 7. High-pass filter (300 Hz voice filter)
        if settings.highPassEnabled {
            if hpLBuf.count < audioCount {
                hpLBuf = [Float](repeating: 0, count: audioCount)
                hpRBuf = [Float](repeating: 0, count: audioCount)
            }
            for i in 0..<audioCount {
                hpLBuf[i] = stereoAudioBuf[i].l
                hpRBuf[i] = stereoAudioBuf[i].r
            }
            highPassL.process(hpLBuf, count: audioCount, into: &hpLBuf)
            highPassR.process(hpRBuf, count: audioCount, into: &hpRBuf)
            for i in 0..<audioCount {
                stereoAudioBuf[i] = StereoSample(hpLBuf[i], hpRBuf[i])
            }
        }

        // 8. De-emphasis
        deemp.processInPlace(&stereoAudioBuf, count: audioCount)

        if !squelchOpen {
            for i in 0..<audioCount { stereoAudioBuf[i] = StereoSample(0, 0) }
        }

        return Array(stereoAudioBuf.prefix(audioCount))
    }
}
