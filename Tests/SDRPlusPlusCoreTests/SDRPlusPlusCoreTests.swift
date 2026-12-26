import XCTest
@testable import SDRPlusPlusCore

final class SDRPlusPlusCoreTests: XCTestCase {

    func testResourcesLoadedFromSDRPlusPlus() {
        let res = SDRResources.shared
        XCTAssertGreaterThanOrEqual(res.colormaps.count, 10, "Should load bundled SDR++ colormaps")
        XCTAssertGreaterThanOrEqual(res.bandplans.count, 15, "Should load bundled SDR++ bandplans")
        XCTAssertGreaterThanOrEqual(res.themes.count, 4, "Should load bundled SDR++ themes")

        let classic = res.colormap(named: "Classic")
        XCTAssertEqual(classic.name, "Classic")
        XCTAssertEqual(classic.lut.count, 1024)

        let usa = res.bandplan(named: "USA")
        XCTAssertNotNil(usa)
        XCTAssertGreaterThan(usa?.bands.count ?? 0, 10)
    }

    func testFFTSpectrumPeakAccuracy() {
        let n = 4096
        let sampleRate = 1_024_000.0
        let toneHz = 128_000.0 // +1/8 sample rate -> bin = n/2 + n/8 = 2560
        let engine = FFTEngine(size: n, windowType: .nuttall)

        var iq = [ComplexFloat](repeating: ComplexFloat(), count: n)
        let twoPi = 2.0 * Double.pi
        for i in 0..<n {
            let ph = twoPi * toneHz * Double(i) / sampleRate
            iq[i] = ComplexFloat(Float(cos(ph)), Float(sin(ph)))
        }

        let bins = engine.computeSpectrum(from: iq)
        XCTAssertEqual(bins.count, n)

        let peakIdx = bins.indices.max(by: { bins[$0] < bins[$1] }) ?? -1
        let expectedBin = n / 2 + Int((toneHz / sampleRate) * Double(n))
        XCTAssertEqual(peakIdx, expectedBin, accuracy: 1)
        XCTAssertGreaterThan(bins[peakIdx], -10.0)
    }

    func testAMAndNFMDemodulation() {
        let sr = 192_000.0
        let count = 8192
        let twoPi = 2.0 * Double.pi

        // 1. Test AM demodulation of 1000 Hz tone at DC
        var amIQ = [ComplexFloat](repeating: ComplexFloat(), count: count)
        for i in 0..<count {
            let t = Double(i) / sr
            let env = Float(0.5 * (1.0 + 0.6 * sin(twoPi * 1000.0 * t)))
            amIQ[i] = ComplexFloat(env, 0)
        }
        let ch = RadioDemodulatorChannel(id: "test", name: "Test")
        ch.setSampleRates(inputSampleRate: sr, audioSampleRate: 48_000)
        var amSettings = RadioChannelSettings()
        amSettings.mode = .am
        amSettings.bandwidth = 10_000
        ch.applySettings(amSettings)

        let amOut = ch.processIQ(amIQ, count: count)
        XCTAssertFalse(amOut.isEmpty)
        let amRMS = sqrt(amOut.suffix(amOut.count / 2).map { $0.l * $0.l }.reduce(0, +) / Float(max(1, amOut.count / 2)))
        XCTAssertGreaterThan(amRMS, 0.05, "AM demodulator should recover audio energy")

        // 2. Test NFM demodulation of 1000 Hz FM modulated signal
        var fmIQ = [ComplexFloat](repeating: ComplexFloat(), count: count)
        var phase = 0.0
        for i in 0..<count {
            let t = Double(i) / sr
            let mod = sin(twoPi * 1000.0 * t)
            phase += twoPi * 4000.0 * mod / sr
            fmIQ[i] = ComplexFloat(Float(cos(phase)), Float(sin(phase)))
        }
        var nfmSettings = RadioChannelSettings()
        nfmSettings.mode = .nfm
        nfmSettings.bandwidth = 12_500
        ch.applySettings(nfmSettings)

        let fmOut = ch.processIQ(fmIQ, count: count)
        let fmRMS = sqrt(fmOut.suffix(fmOut.count / 2).map { $0.l * $0.l }.reduce(0, +) / Float(max(1, fmOut.count / 2)))
        XCTAssertGreaterThan(fmRMS, 0.05, "NFM demodulator should recover FM audio energy")
    }

    func testCTCSSDetectorIdentifies100HzTone() {
        let detector = CTCSSDetector(audioSampleRate: 48_000)
        let sr = 48_000.0
        let count = 24_000 // 0.5 seconds
        var mono = [Float](repeating: 0, count: count)
        for i in 0..<count {
            mono[i] = Float(0.5 * sin(2.0 * Double.pi * 100.0 * Double(i) / sr))
        }
        detector.feed(mono: mono, count: count)
        XCTAssertNotNil(detector.detectedToneHz)
        if let tone = detector.detectedToneHz {
            XCTAssertEqual(tone, 100.0, accuracy: 0.5)
        }
    }

    func testTunerNormalAndCenterModes() {
        var state = TunerState(
            centerFrequency: 100_000_000,
            bandwidth: 2_000_000,
            viewBandwidth: 2_000_000,
            viewOffset: 0,
            vfoOffset: 0,
            vfoBandwidth: 200_000
        )

        // Normal tuning within bandwidth keeps centerFrequency fixed and moves VFO offset
        SDRTuner.tune(mode: .normal, targetFrequency: 100_400_000, state: &state)
        XCTAssertEqual(state.centerFrequency, 100_000_000, accuracy: 1)
        XCTAssertEqual(state.vfoOffset, 400_000, accuracy: 1)

        // Normal tuning far outside bandwidth re-tunes centerFrequency
        SDRTuner.tune(mode: .normal, targetFrequency: 105_000_000, state: &state)
        XCTAssertEqual(state.vfoFrequency, 105_000_000, accuracy: 1)
        XCTAssertGreaterThan(state.centerFrequency, 103_000_000)

        // Center tuning puts VFO offset at 0 and moves centerFrequency to target
        SDRTuner.tune(mode: .center, targetFrequency: 99_500_000, state: &state)
        XCTAssertEqual(state.centerFrequency, 99_500_000, accuracy: 1)
        XCTAssertEqual(state.vfoOffset, 0, accuracy: 1)
    }

    func testWAVRecorderAndFileSourceRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let recorder = WAVRecorder()
        let filename = WAVRecorder.expandTemplate("$t_$f_test", mode: .baseband, frequencyHz: 100_500_000, useUTC: true)
        XCTAssertTrue(filename.contains("baseband_100500000Hz"))

        let url = try recorder.start(directory: tmpDir, filename: filename, sampleRate: 1_024_000, channels: 2, format: .int16)
        let samples = (0..<1024).map { i in ComplexFloat(Float(sin(Double(i) * 0.1)) * 0.5, Float(cos(Double(i) * 0.1)) * 0.5) }
        recorder.writeComplex(samples, count: samples.count)
        recorder.stop()

        let reader = WAVFileIQSource()
        try reader.loadFile(url: url)
        XCTAssertEqual(reader.sampleRate, 1_024_000, accuracy: 1)
        XCTAssertEqual(reader.detectedCenterFrequency ?? 0, 100_500_000, accuracy: 1)
    }

    func testRigCtlCommandProtocol() {
        final class MockDelegate: RigCtlDelegate {
            var freq: Double = 100_000_000
            var mode: DemodMode = .wfm
            var bw: Double = 200_000
            func rigctlGetFrequency() -> Double { freq }
            func rigctlSetFrequency(_ freqHz: Double) { freq = freqHz }
            func rigctlGetModeAndBandwidth() -> (mode: DemodMode, bandwidth: Double) { (mode, bw) }
            func rigctlSetMode(_ mode: DemodMode, bandwidth: Double?) {
                self.mode = mode
                if let bandwidth { self.bw = bandwidth }
            }
            func rigctlStartRecorder() {}
            func rigctlStopRecorder() {}
            func rigctlSetPlayState(_ playing: Bool) {}
        }

        let server = RigCtlServer()
        let mock = MockDelegate()
        server.delegate = mock

        XCTAssertEqual(server.handleCommand("f"), "100000000\n")
        XCTAssertEqual(server.handleCommand("F 145500000"), "RPRT 0\n")
        XCTAssertEqual(mock.freq, 145_500_000, accuracy: 1)
        XCTAssertEqual(server.handleCommand("M FM 12500"), "RPRT 0\n")
        XCTAssertEqual(server.handleCommand("m"), "FM\n12500\n")
        XCTAssertEqual(server.handleCommand("\\chk_vfo"), "CHKVFO 0\n")
        XCTAssertEqual(server.handleCommand("\\get_powerstat"), "1\n")
    }

    func testWFMStereoAndRingBufferZeroFlutterContinuity() {
        // Generate 0.4s of clean 1000 Hz FM stereo modulated IQ at 2.048 MHz in 10 ms chunks
        // and verify continuous, click-free, zero-underrun demodulated audio through StereoAudioRingBuffer.
        let sr = 2_048_000.0
        let blockSize = 20_480 // 10 ms
        let ch = RadioDemodulatorChannel(id: "wfm", name: "WFM")
        ch.setSampleRates(inputSampleRate: sr, audioSampleRate: 48_000)
        var settings = RadioChannelSettings()
        settings.mode = .wfm
        settings.bandwidth = 200_000
        settings.wfmStereo = true
        ch.applySettings(settings)

        let ring = StereoAudioRingBuffer(sampleRate: 48_000)
        let twoPi = 2.0 * Double.pi
        var fmPhase = 0.0
        var t = 0.0
        let dt = 1.0 / sr
        var iq = [ComplexFloat](repeating: ComplexFloat(), count: blockSize)

        var outL = [Float](repeating: 0, count: 512)
        var outR = [Float](repeating: 0, count: 512)
        var capturedL: [Float] = []

        // Stream 40 blocks (400 ms)
        for blk in 0..<40 {
            for i in 0..<blockSize {
                let tone = 0.5 * sin(twoPi * 1000.0 * t)
                let pilot = 0.1 * sin(twoPi * 19_000.0 * t)
                let mpx = tone + pilot
                fmPhase += twoPi * 75_000.0 * mpx * dt
                if fmPhase > twoPi { fmPhase -= twoPi }
                else if fmPhase < -twoPi { fmPhase += twoPi }
                iq[i] = ComplexFloat(Float(cos(fmPhase)), Float(sin(fmPhase)))
                t += dt
            }
            let audio = ch.processIQ(iq, count: blockSize)
            ring.write(audio)

            // Drain at 48 kHz after initial 80 ms prebuffer
            if blk >= 8 {
                outL.withUnsafeMutableBufferPointer { lPtr in
                    outR.withUnsafeMutableBufferPointer { rPtr in
                        ring.read(into: lPtr.baseAddress!, right: rPtr.baseAddress!, count: 480, gain: 1.0)
                    }
                }
                capturedL.append(contentsOf: outL.prefix(480))
            }
        }

        // Verify steady 1000 Hz zero-crossing frequency across the captured tail with no silence dropouts
        let tail = Array(capturedL.suffix(4800)) // 100 ms
        var crossings = 0
        var maxSilentRun = 0
        var curSilentRun = 0
        for i in 1..<tail.count {
            if tail[i - 1] <= 0 && tail[i] > 0 { crossings += 1 }
            if abs(tail[i]) < 1e-4 {
                curSilentRun += 1
                maxSilentRun = max(maxSilentRun, curSilentRun)
            } else {
                curSilentRun = 0
            }
        }
        // 100 ms of 1000 Hz tone should have ~100 rising zero crossings (±3) and zero silence dropouts
        XCTAssertEqual(crossings, 100, accuracy: 3, "Demodulated 1 kHz tone should have rock-steady pitch without wow/flutter")
        XCTAssertLessThan(maxSilentRun, 25, "Audio stream should have zero underrun silence gaps")
        XCTAssertTrue(ch.stereoPilotLocked, "19 kHz stereo pilot should stay steadily locked")
    }

    func testP25FECCodesBCHGolayHamming() {
        // 0. Verify canonical TIA-102.BAAA BCH(63,16,23) NID vector (NAC=0x293, DUID=0x0 -> 0x29300F3B5DF801C2)
        XCTAssertEqual(P25FEC.encodeBCH63_16(0x2930), 0x2930_0F3B_5DF8_01C2)

        // 1. BCH(63,16) round-trip + 5-bit error correction (NAC=0x293, DUID=LDU1=0x5)
        let data16: UInt16 = (0x293 << 4) | 0x5
        let cw64 = P25FEC.encodeBCH63_16(data16)
        let corrupted64 = cw64 ^ ((1 << 5) | (1 << 14) | (1 << 27) | (1 << 41) | (1 << 55))
        let decoded = P25FEC.decodeBCH63_16(corrupted64)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.nac, 0x293)
        XCTAssertEqual(decoded?.duid, 0x5)
        XCTAssertEqual(decoded?.errors, 5)

        // 2. Golay(23,12) round-trip + 3-bit error correction
        let gData: UInt16 = 0xA5C
        let gCW = P25FEC.encodeGolay23_12(gData)
        let gBad = gCW ^ ((1 << 2) | (1 << 10) | (1 << 19))
        let gDec = P25FEC.decodeGolay23_12(gBad)
        XCTAssertEqual(gDec.data, gData)
        XCTAssertEqual(gDec.errors, 3)

        // 3. Hamming(15,11) round-trip + 1-bit error correction
        let hData: UInt16 = 0x5A3
        let hCW = P25FEC.encodeHamming15_11(hData)
        let hDec = P25FEC.decodeHamming15_11(hCW ^ (1 << 7))
        XCTAssertEqual(hDec.data, hData)
        XCTAssertEqual(hDec.errors, 1)

        // 4. Exhaustive TIA-102.BAAA Hamming(10,6,3) single-bit error correction (LDU1 LCW / LDU2 ESS)
        for sym: UInt8 in 0..<64 {
            let cw10 = P25FEC.encodeHamming10_6(sym)
            let clean = P25FEC.decodeHamming10_6(cw10)
            XCTAssertEqual(clean.symbol6, sym)
            XCTAssertEqual(clean.errors, 0)
            for bit in 0..<10 {
                let fixed = P25FEC.decodeHamming10_6(cw10 ^ (1 << bit))
                XCTAssertEqual(fixed.symbol6, sym)
                XCTAssertEqual(fixed.errors, 1)
            }
        }

        // 5. Golay(24,12,8) round-trip + 3-bit error correction (TDULC)
        let g24Data: UInt16 = 0xC3A
        let g24CW = P25FEC.encodeGolay24_12(g24Data)
        let g24Dec = P25FEC.decodeGolay24_12(g24CW ^ ((1 << 3) | (1 << 11) | (1 << 20)))
        XCTAssertEqual(g24Dec.data, g24Data)
        XCTAssertEqual(g24Dec.errors, 3)

        // 6. TIA-102.BABA IMBE 88-bit <-> 72-dibit interleave + PN + Golay/Hamming FEC round-trip
        var bits88 = [UInt8](repeating: 0, count: 88)
        for i in 0..<88 { bits88[i] = UInt8((i * 7 + 3) & 1) }
        var imbeDibits = P25IMBEVocoder.encodeIMBE88To72Dibits(bits88)
        let (cleanBits, cleanErrs, cleanUncorr) = P25IMBEVocoder.decodeIMBE144To88(imbeDibits)
        XCTAssertEqual(cleanBits, bits88)
        XCTAssertEqual(cleanErrs, 0)
        XCTAssertFalse(cleanUncorr)
        // Flip 1 bit in dibit 0 (c_0 Golay) and 1 bit in dibit 3 (c_1 Golay) -> must recover exact 88 bits!
        imbeDibits[0] ^= 0x02
        imbeDibits[3] ^= 0x02
        let (fixedBits, fixedErrs, fixedUncorr) = P25IMBEVocoder.decodeIMBE144To88(imbeDibits)
        XCTAssertEqual(fixedBits, bits88)
        XCTAssertGreaterThan(fixedErrs, 0)
        XCTAssertFalse(fixedUncorr)
    }

    func testP25EndToEndRFModulationDecodeAndIMBEAudio() {
        // Build a standards-valid P25 Phase 1 HDU + LDU1 dibit sequence (NAC 0x293, TG 1001, RID 123456)
        let dibits = P25TestFrameBuilder.buildDemoVoiceSequence(
            nac: 0x293, tgid: 1001, sourceID: 123_456, algID: 0x80, pitchHz: 180.0
        )

        // Repeat twice + 20 flush symbols so C4FM 81-tap RRC pipeline flushes the final IMBE 9 + LCW
        let txDibits = dibits + dibits + [UInt8](repeating: 0, count: 20)

        // Modulate as 48 kHz baseband C4FM IQ (10 samples/symbol @ 4800 sym/s)
        let sr = 48_000.0
        let sps = 10
        let dt = 1.0 / sr
        let twoPi = 2.0 * Double.pi
        var iq = [ComplexFloat](repeating: ComplexFloat(), count: txDibits.count * sps)
        var phase = 0.0
        var smoothDev = 0.0
        for (symIdx, d) in txDibits.enumerated() {
            let targetDev = P25TestFrameBuilder.dibitToDeviationHz(d)
            for k in 0..<sps {
                smoothDev += (targetDev - smoothDev) * 0.65
                phase += twoPi * smoothDev * dt
                if phase > twoPi { phase -= twoPi }
                else if phase < -twoPi { phase += twoPi }
                iq[symIdx * sps + k] = ComplexFloat(Float(cos(phase)), Float(sin(phase)))
            }
        }

        let decoder = P25Decoder(sampleRate: sr)
        let audio = decoder.processIQ(iq, count: iq.count)
        let tel = decoder.snapshotTelemetry()

        XCTAssertTrue(tel.synced, "P25 C4FM decoder should lock onto Frame Sync")
        XCTAssertEqual(tel.nac, 0x293, "Should decode NAC 0x293")
        XCTAssertEqual(tel.talkgroupID, 1001, "Should decode Talkgroup 1001")
        XCTAssertEqual(tel.sourceID, 123_456, "Should decode Source Radio ID 123456")
        XCTAssertFalse(tel.isEncrypted)
        XCTAssertGreaterThanOrEqual(audio.count, 960 * 9, "Should synthesize 9 IMBE 20ms frames at 48 kHz")

        let rms = sqrt(audio.map { $0.l * $0.l }.reduce(0, +) / Float(max(1, audio.count)))
        XCTAssertGreaterThan(rms, 0.01, "Synthesized IMBE voice audio should contain audible energy")

        // Verify encrypted call muting (AES-256 = 0x84)
        let encDibits = P25TestFrameBuilder.buildDemoVoiceSequence(
            nac: 0x1F0, tgid: 2002, sourceID: 99_001, algID: 0x84, pitchHz: 180.0
        )
        let encDecoder = P25Decoder(sampleRate: sr)
        encDecoder.muteEncrypted = true
        let encAudio = encDecoder.processDibits(encDibits)
        let encTel = encDecoder.snapshotTelemetry()
        XCTAssertTrue(encTel.isEncrypted)
        XCTAssertEqual(encTel.talkgroupID, 2002)
        let encPeak = encAudio.map { abs($0.l) }.max() ?? 0
        XCTAssertEqual(encPeak, 0, accuracy: 1e-6, "Encrypted P25 voice should be muted when muteEncrypted is true")
    }

    func testP25Wideband2400kHzAdjacentChannelRejection() {
        // Simulate real 2.4 MHz RTL-SDR IQ containing a P25 C4FM signal at 0 Hz PLUS two +24 dB adjacent
        // interferers at +15 kHz and +48 kHz (which aliased straight into baseband on a single-stage decimator!).
        let sr = 2_400_000.0
        let ch = RadioDemodulatorChannel(id: "p25-wb", name: "P25 Wideband")
        ch.setSampleRates(inputSampleRate: sr, audioSampleRate: 48_000)
        var settings = RadioChannelSettings()
        settings.mode = .p25
        settings.bandwidth = 12_500
        ch.applySettings(settings)

        let seq = P25TestFrameBuilder.buildDemoVoiceSequence(
            nac: 0x256, tgid: 1, sourceID: 5, algID: 0x80, pitchHz: 170.0
        )
        let txDibits = seq + seq
        let sps = Int(sr / 4_800.0) // 500 samples/symbol @ 2.4 MHz
        let dt = 1.0 / sr
        let twoPi = 2.0 * Double.pi
        var p25Phase = 0.0
        var smoothDev = 0.0
        var int1Phase = 0.0
        var int2Phase = 0.0
        let int1Delta = twoPi * 15_000.0 * dt
        let int2Delta = twoPi * 48_000.0 * dt

        // Feed in realistic 32,768-sample RTL-SDR chunks
        var iqBlock = [ComplexFloat](repeating: ComplexFloat(), count: 32_768)
        var blockIdx = 0
        var totalAudio = 0

        for d in txDibits {
            let targetDev = P25TestFrameBuilder.dibitToDeviationHz(d)
            for _ in 0..<sps {
                smoothDev += (targetDev - smoothDev) * 0.025
                p25Phase += twoPi * smoothDev * dt
                if p25Phase > twoPi { p25Phase -= twoPi }
                else if p25Phase < -twoPi { p25Phase += twoPi }

                int1Phase += int1Delta
                if int1Phase > twoPi { int1Phase -= twoPi }
                int2Phase += int2Delta
                if int2Phase > twoPi { int2Phase -= twoPi }

                // Desired P25 carrier (0.15) + two 16x stronger (+24 dB) interferers at +15 kHz and +48 kHz
                let re = Float(0.15 * cos(p25Phase) + 2.4 * cos(int1Phase) + 2.4 * cos(int2Phase))
                let im = Float(0.15 * sin(p25Phase) + 2.4 * sin(int1Phase) + 2.4 * sin(int2Phase))
                iqBlock[blockIdx] = ComplexFloat(re, im)
                blockIdx += 1
                if blockIdx == 32_768 {
                    let audio = ch.processIQ(iqBlock, count: blockIdx)
                    totalAudio += audio.count
                    blockIdx = 0
                }
            }
        }
        if blockIdx > 0 {
            totalAudio += ch.processIQ(iqBlock, count: blockIdx).count
        }

        let tel = ch.p25Decoder.snapshotTelemetry()
        XCTAssertTrue(tel.synced, "P25 should lock cleanly despite +24 dB interferers at +15 kHz and +48 kHz")
        XCTAssertEqual(tel.nac, 0x256)
        XCTAssertEqual(tel.talkgroupID, 1)
        XCTAssertEqual(tel.sourceID, 5)
        XCTAssertLessThan(tel.bitErrorRatePercent, 1.0, "BER should be ~0% with multi-stage anti-aliasing filter")
        XCTAssertGreaterThanOrEqual(totalAudio, 960 * 9)
    }
}
