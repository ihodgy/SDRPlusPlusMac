import Foundation
import AVFoundation
import Network
import Darwin

// MARK: - SDR Source Protocol & Identifiers

public enum SDRSourceType: String, CaseIterable, Identifiable, Codable, Sendable {
    case synthetic = "Signal Generator (Demo)"
    case rtlSDR = "RTL-SDR (USB)"
    case rtlTCP = "RTL-TCP"
    case file = "File (WAV IQ)"
    case network = "Network (TCP/UDP)"
    case audio = "Audio Input (I/Q)"

    public var id: String { rawValue }
}

public protocol SDRSource: AnyObject {
    var sourceType: SDRSourceType { get }
    var sampleRate: Double { get }
    var isRunning: Bool { get }
    var statusMessage: String { get }
    var onSamples: (([ComplexFloat], Int) -> Void)? { get set }
    var onStatusChange: ((String) -> Void)? { get set }

    func start() throws
    func stop()
    func tune(frequencyHz: Double)
}

// MARK: - 1. Built-in Synthetic RF Signal Generator (Real Modulated Signals!)

/// Generates a live RF spectrum centered around the tuned frequency with real modulated signals:
/// - 99.500 MHz: WFM Stereo Broadcast (19 kHz pilot + L/R musical synthesis)
/// - 100.300 MHz: WFM Mono Broadcast (melody)
/// - 100.700 MHz: NFM Repeater with 100.0 Hz CTCSS tone + audio tones
/// - 99.900 MHz: AM Broadcast/Aviation signal (1 kHz + 440 Hz tone)
/// - 100.150 MHz: USB Voice-band test carrier
/// - 100.050 MHz: CW Morse beacon ("CQ DE SDRPP K")
public final class SyntheticRFSource: SDRSource, @unchecked Sendable {
    public let sourceType: SDRSourceType = .synthetic
    public var sampleRate: Double = 2_048_000
    public private(set) var isRunning: Bool = false
    public private(set) var statusMessage: String = "Ready (Simulated RF Environment)"
    public var onSamples: (([ComplexFloat], Int) -> Void)?
    public var onStatusChange: ((String) -> Void)?

    public var noiseFloorDb: Float = -82.0

    private let lock = NSLock()
    private var centerFreqHz: Double = 100_000_000
    private var workerThread: Thread?
    private var shouldStop = false

    // Oscillator phases
    private var timeSec: Double = 0
    private var fm1Phase: Double = 0
    private var fm2Phase: Double = 0
    private var nfmPhase: Double = 0
    private var p25Phase: Double = 0
    private var p25SymbolPos: Double = 0
    private var p25PrevDevHz: Double = 0
    private var rngState: UInt32 = 0x12345678

    // Standards-valid P25 Phase 1 HDU + LDU1 dibit stream (NAC 0x293, TG 1001, RID 123456)
    private static let demoP25Dibits: [UInt8] = P25TestFrameBuilder.buildDemoVoiceSequence(
        nac: 0x293, tgid: 1001, sourceID: 123_456, algID: 0x80, pitchHz: 175.0
    )

    // Morse pattern for "CQ DE SDRPP K "
    private static let morsePattern: [Bool] = {
        let code = "-.-. --.-   -.. .   ... -.. .-. .--. .--.   -.-     "
        var bits: [Bool] = []
        for ch in code {
            switch ch {
            case ".": bits += [true, false]
            case "-": bits += [true, true, true, false]
            case " ": bits += [false, false]
            default: break
            }
        }
        return bits
    }()

    public init(sampleRate: Double = 2_048_000) {
        self.sampleRate = sampleRate
    }

    public func setSampleRate(_ sr: Double) {
        lock.lock()
        sampleRate = sr
        lock.unlock()
    }

    public func tune(frequencyHz: Double) {
        lock.lock()
        centerFreqHz = frequencyHz
        lock.unlock()
    }

    public func start() throws {
        lock.lock()
        if isRunning { lock.unlock(); return }
        shouldStop = false
        isRunning = true
        statusMessage = "Streaming Simulated RF (\(FrequencyFormatter.formatBandwidth(sampleRate)))"
        let cb = onStatusChange
        let msg = statusMessage
        lock.unlock()
        cb?(msg)

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "SDRPlusPlus.SyntheticRF"
        thread.qualityOfService = .userInteractive
        workerThread = thread
        thread.start()
    }

    public func stop() {
        lock.lock()
        shouldStop = true
        isRunning = false
        statusMessage = "Stopped"
        let cb = onStatusChange
        lock.unlock()
        workerThread = nil
        cb?("Stopped")
    }

    @inline(__always)
    private func nextFastNoise() -> Float {
        // Xorshift32 -> approximate Gaussian via sum of 3 uniforms
        var sum: Float = 0
        for _ in 0..<3 {
            rngState ^= rngState << 13
            rngState ^= rngState >> 17
            rngState ^= rngState << 5
            let u = Float(rngState & 0xFFFF) / 32768.0 - 1.0
            sum += u
        }
        return sum * 0.577
    }

    private func runLoop() {
        let blockRate: Double = 100.0 // 10 ms blocks for ultra-smooth low-jitter streaming
        let twoPi = 2.0 * Double.pi
        var buffer: [ComplexFloat] = []

        // Carrier phase accumulators for each station
        var cWFM1: Double = 0
        var cWFM2: Double = 0
        var cNFM: Double = 0
        var cAM: Double = 0
        var cUSB: Double = 0
        var cCW: Double = 0
        var cP25: Double = 0

        let chordFreqs: [(Double, Double)] = [
            (261.63, 329.63), // C4 + E4
            (293.66, 392.00), // D4 + G4
            (329.63, 440.00), // E4 + A4
            (349.23, 523.25)  // F4 + C5
        ]

        // Absolute monotonic deadline accumulator eliminates cumulative sleep drift & flutter!
        var nextDeadline = CFAbsoluteTimeGetCurrent()

        while true {
            lock.lock()
            if shouldStop {
                lock.unlock()
                break
            }
            let sr = sampleRate
            let cf = centerFreqHz
            let nAmp = powf(10.0, noiseFloorDb / 20.0)
            let callback = onSamples
            lock.unlock()

            let blockSize = min(32_768, max(512, Int(round(sr / blockRate))))
            if buffer.count != blockSize {
                buffer = [ComplexFloat](repeating: ComplexFloat(), count: blockSize)
            }

            let dt = 1.0 / sr
            let blockDuration = Double(blockSize) / sr
            nextDeadline += blockDuration

            // Determine which synthetic stations fall inside [-sr/2, +sr/2]
            let halfSR = sr * 0.48
            let offWFM1 = 99_500_000.0 - cf
            let offWFM2 = 100_300_000.0 - cf
            let offNFM  = 100_700_000.0 - cf
            let offAM   = 99_900_000.0 - cf
            let offUSB  = 100_150_000.0 - cf
            let offCW   = 100_050_000.0 - cf
            let offP25  = 100_850_000.0 - cf

            let hasWFM1 = abs(offWFM1) < halfSR
            let hasWFM2 = abs(offWFM2) < halfSR
            let hasNFM  = abs(offNFM) < halfSR
            let hasAM   = abs(offAM) < halfSR
            let hasUSB  = abs(offUSB) < halfSR
            let hasCW   = abs(offCW) < halfSR
            let hasP25  = abs(offP25) < halfSR

            let dWFM1 = twoPi * offWFM1 * dt
            let dWFM2 = twoPi * offWFM2 * dt
            let dNFM  = twoPi * offNFM * dt
            let dAM   = twoPi * offAM * dt
            let dUSB  = twoPi * offUSB * dt
            let dCW   = twoPi * offCW * dt
            let dP25  = twoPi * offP25 * dt
            let p25SymStep = 4_800.0 * dt
            let p25Dibits = Self.demoP25Dibits
            let p25Len = p25Dibits.count

            // Current musical note index (changes every 1.2s)
            let chordIdx = Int(timeSec / 1.2) % chordFreqs.count
            let (fL, fR) = chordFreqs[chordIdx]
            let morseIdx = Int(timeSec / 0.065) % Self.morsePattern.count
            let cwKeyDown = Self.morsePattern[morseIdx]

            for i in 0..<blockSize {
                let t = timeSec
                var re = nextFastNoise() * nAmp
                var im = nextFastNoise() * nAmp

                // 1. WFM Stereo @ 99.500 MHz (with 19 kHz pilot + 38 kHz L-R)
                if hasWFM1 {
                    let left = 0.45 * sin(twoPi * fL * t) + 0.25 * sin(twoPi * (fL * 1.5) * t)
                    let right = 0.45 * sin(twoPi * fR * t) + 0.25 * sin(twoPi * (fR * 2.0) * t)
                    let lpr = 0.45 * (left + right)
                    let lmr = 0.45 * (left - right)
                    let pilot = 0.1 * sin(twoPi * 19_000.0 * t)
                    let mpx = lpr + pilot + lmr * sin(twoPi * 38_000.0 * t)
                    fm1Phase += twoPi * 75_000.0 * mpx * dt
                    if fm1Phase > twoPi { fm1Phase -= twoPi }
                    else if fm1Phase < -twoPi { fm1Phase += twoPi }
                    let ph = cWFM1 + fm1Phase
                    re += 0.28 * Float(cos(ph))
                    im += 0.28 * Float(sin(ph))
                    cWFM1 += dWFM1
                }

                // 2. WFM Broadcast @ 100.300 MHz
                if hasWFM2 {
                    let audio = 0.5 * sin(twoPi * 440.0 * t) * (0.6 + 0.4 * sin(twoPi * 2.0 * t))
                              + 0.3 * sin(twoPi * 660.0 * t)
                    fm2Phase += twoPi * 60_000.0 * audio * dt
                    if fm2Phase > twoPi { fm2Phase -= twoPi }
                    else if fm2Phase < -twoPi { fm2Phase += twoPi }
                    let ph = cWFM2 + fm2Phase
                    re += 0.18 * Float(cos(ph))
                    im += 0.18 * Float(sin(ph))
                    cWFM2 += dWFM2
                }

                // 3. NFM Repeater @ 100.700 MHz (with 100.0 Hz CTCSS sub-audible tone + 880 Hz tone)
                if hasNFM {
                    let voice = 0.55 * sin(twoPi * 880.0 * t) * (sin(twoPi * 1.5 * t) > -0.2 ? 1.0 : 0.0)
                    let ctcss = 0.25 * sin(twoPi * 100.0 * t)
                    nfmPhase += twoPi * 4_500.0 * (voice + ctcss) * dt
                    if nfmPhase > twoPi { nfmPhase -= twoPi }
                    else if nfmPhase < -twoPi { nfmPhase += twoPi }
                    let ph = cNFM + nfmPhase
                    re += 0.14 * Float(cos(ph))
                    im += 0.14 * Float(sin(ph))
                    cNFM += dNFM
                }

                // 4. AM Station @ 99.900 MHz (carrier + 70% modulated dual tone)
                if hasAM {
                    let mod = 1.0 + 0.5 * sin(twoPi * 1000.0 * t) + 0.25 * sin(twoPi * 400.0 * t)
                    let amp = Float(0.12 * mod)
                    re += amp * Float(cos(cAM))
                    im += amp * Float(sin(cAM))
                    cAM += dAM
                }

                // 5. USB Signal @ 100.150 MHz (single upper sideband tones at +700Hz and +1400Hz)
                if hasUSB {
                    let usbPh1 = cUSB + twoPi * 700.0 * t
                    let usbPh2 = cUSB + twoPi * 1400.0 * t
                    re += 0.06 * Float(cos(usbPh1)) + 0.04 * Float(cos(usbPh2))
                    im += 0.06 * Float(sin(usbPh1)) + 0.04 * Float(sin(usbPh2))
                    cUSB += dUSB
                }

                // 6. CW Morse Beacon @ 100.050 MHz ("CQ DE SDRPP K")
                if hasCW {
                    if cwKeyDown {
                        re += 0.10 * Float(cos(cCW))
                        im += 0.10 * Float(sin(cCW))
                    }
                    cCW += dCW
                }

                // 7. APCO P25 Phase 1 C4FM @ 100.850 MHz (NAC 0x293, TG 1001, RID 123456)
                if hasP25 {
                    let symIdx = Int(p25SymbolPos) % p25Len
                    let targetDev = P25TestFrameBuilder.dibitToDeviationHz(p25Dibits[symIdx])
                    // Smooth raised-cosine-like symbol transition (prevents out-of-band splatter)
                    p25PrevDevHz += (targetDev - p25PrevDevHz) * min(1.0, 28_000.0 * dt)
                    p25Phase += twoPi * p25PrevDevHz * dt
                    if p25Phase > twoPi { p25Phase -= twoPi }
                    else if p25Phase < -twoPi { p25Phase += twoPi }
                    let ph = cP25 + p25Phase
                    re += 0.16 * Float(cos(ph))
                    im += 0.16 * Float(sin(ph))
                    cP25 += dP25
                    p25SymbolPos += p25SymStep
                    if p25SymbolPos >= Double(p25Len) { p25SymbolPos -= Double(p25Len) }
                }

                buffer[i] = ComplexFloat(re, im)
                timeSec += dt
            }

            // Wrap carrier phases cleanly
            cWFM1 = cWFM1.truncatingRemainder(dividingBy: twoPi)
            cWFM2 = cWFM2.truncatingRemainder(dividingBy: twoPi)
            cNFM  = cNFM.truncatingRemainder(dividingBy: twoPi)
            cAM   = cAM.truncatingRemainder(dividingBy: twoPi)
            cUSB  = cUSB.truncatingRemainder(dividingBy: twoPi)
            cCW   = cCW.truncatingRemainder(dividingBy: twoPi)
            cP25  = cP25.truncatingRemainder(dividingBy: twoPi)

            callback?(buffer, blockSize)

            let now = CFAbsoluteTimeGetCurrent()
            let remaining = nextDeadline - now
            if remaining > 0.0005 {
                Thread.sleep(forTimeInterval: remaining)
            } else if remaining < -0.10 {
                // Re-anchor deadline if system slept or paused
                nextDeadline = now
            }
        }
    }
}

// MARK: - 2. WAV IQ File Source (SDR++ file_source)

public final class WAVFileIQSource: SDRSource, @unchecked Sendable {
    public let sourceType: SDRSourceType = .file
    public private(set) var sampleRate: Double = 1_024_000
    public private(set) var isRunning: Bool = false
    public private(set) var statusMessage: String = "No file selected"
    public var onSamples: (([ComplexFloat], Int) -> Void)?
    public var onStatusChange: ((String) -> Void)?

    public var fileURL: URL?
    public var float32Mode: Bool = false
    public var loopPlayback: Bool = true
    public private(set) var detectedCenterFrequency: Double?
    public private(set) var bitsPerSample: UInt16 = 16
    public private(set) var audioFormat: UInt16 = 1 // 1 = PCM, 3 = IEEE Float

    private var dataOffset: UInt64 = 44
    private var dataSize: UInt64 = 0
    private var shouldStop = false
    private var workerThread: Thread?
    private let lock = NSLock()

    public init() {}

    public func loadFile(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        guard let header = try handle.read(upToCount: 4096), header.count >= 44 else {
            throw NSError(domain: "WAVFileIQSource", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid WAV header"])
        }
        guard String(data: header.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: header.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            throw NSError(domain: "WAVFileIQSource", code: 2, userInfo: [NSLocalizedDescriptionKey: "Not a RIFF WAVE file"])
        }

        var offset = 12
        var foundFmt = false
        var foundData = false
        var sr: UInt32 = 1_024_000
        var fmt: UInt16 = 1
        var bps: UInt16 = 16
        var dOffset: UInt64 = 44
        var dSize: UInt64 = 0

        while offset + 8 <= header.count {
            let chunkID = String(data: header.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = header.withUnsafeBytes { $0.load(fromByteOffset: offset + 4, as: UInt32.self) }
            if chunkID == "fmt " && offset + 24 <= header.count {
                fmt = header.withUnsafeBytes { $0.load(fromByteOffset: offset + 8, as: UInt16.self) }
                sr = header.withUnsafeBytes { $0.load(fromByteOffset: offset + 12, as: UInt32.self) }
                bps = header.withUnsafeBytes { $0.load(fromByteOffset: offset + 22, as: UInt16.self) }
                foundFmt = true
            } else if chunkID == "data" {
                dOffset = UInt64(offset + 8)
                dSize = UInt64(chunkSize)
                foundData = true
                break
            }
            offset += 8 + Int(chunkSize) + (Int(chunkSize) % 2)
        }

        guard foundFmt, foundData, sr > 0 else {
            throw NSError(domain: "WAVFileIQSource", code: 3, userInfo: [NSLocalizedDescriptionKey: "Incomplete WAV chunks"])
        }

        lock.lock()
        self.fileURL = url
        self.sampleRate = Double(sr)
        self.audioFormat = fmt
        self.bitsPerSample = bps
        self.float32Mode = (fmt == 3 || bps == 32)
        self.dataOffset = dOffset
        self.dataSize = dSize
        self.detectedCenterFrequency = FrequencyFormatter.extractFrequencyFromFilename(url.lastPathComponent)
        self.statusMessage = "\(url.lastPathComponent) (\(FrequencyFormatter.formatBandwidth(Double(sr))), \(bps)-bit)"
        let msg = statusMessage
        lock.unlock()
        onStatusChange?(msg)
    }

    public func tune(frequencyHz: Double) {
        // WAV IQ files have a fixed center frequency
    }

    public func start() throws {
        lock.lock()
        guard let url = fileURL else {
            lock.unlock()
            throw NSError(domain: "WAVFileIQSource", code: 4, userInfo: [NSLocalizedDescriptionKey: "No WAV IQ file loaded"])
        }
        if isRunning { lock.unlock(); return }
        shouldStop = false
        isRunning = true
        statusMessage = "Playing \(url.lastPathComponent)"
        let msg = statusMessage
        lock.unlock()
        onStatusChange?(msg)

        let thread = Thread { [weak self] in
            self?.streamFile(url: url)
        }
        thread.name = "SDRPlusPlus.WAVFileSource"
        thread.qualityOfService = .userInteractive
        workerThread = thread
        thread.start()
    }

    public func stop() {
        lock.lock()
        shouldStop = true
        isRunning = false
        statusMessage = fileURL != nil ? "Paused \(fileURL!.lastPathComponent)" : "Stopped"
        let msg = statusMessage
        lock.unlock()
        workerThread = nil
        onStatusChange?(msg)
    }

    private func streamFile(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            stop()
            return
        }
        defer { try? handle.close() }
        try? handle.seek(toOffset: dataOffset)

        let sr = max(1_000.0, sampleRate)
        let blockSize = min(32_768, max(512, Int(round(sr / 100.0))))
        var complexBuf = [ComplexFloat](repeating: ComplexFloat(), count: blockSize)
        var nextDeadline = CFAbsoluteTimeGetCurrent()

        while true {
            lock.lock()
            let stopFlag = shouldStop
            let isFloat = float32Mode || audioFormat == 3
            let bps = bitsPerSample
            let loop = loopPlayback
            let cb = onSamples
            lock.unlock()
            if stopFlag { break }

            let bytesPerComplex: Int
            if isFloat { bytesPerComplex = 8 }
            else if bps == 8 { bytesPerComplex = 2 }
            else { bytesPerComplex = 4 }

            let byteCount = blockSize * bytesPerComplex
            guard let chunk = try? handle.read(upToCount: byteCount), !chunk.isEmpty else {
                if loop {
                    try? handle.seek(toOffset: dataOffset)
                    continue
                } else {
                    break
                }
            }

            let samplesRead = chunk.count / bytesPerComplex
            chunk.withUnsafeBytes { raw in
                if isFloat {
                    let fPtr = raw.bindMemory(to: Float.self)
                    for i in 0..<samplesRead {
                        complexBuf[i] = ComplexFloat(fPtr[i * 2], fPtr[i * 2 + 1])
                    }
                } else if bps == 8 {
                    let uPtr = raw.bindMemory(to: UInt8.self)
                    for i in 0..<samplesRead {
                        complexBuf[i] = ComplexFloat(
                            (Float(uPtr[i * 2]) - 128.0) / 128.0,
                            (Float(uPtr[i * 2 + 1]) - 128.0) / 128.0
                        )
                    }
                } else {
                    let iPtr = raw.bindMemory(to: Int16.self)
                    for i in 0..<samplesRead {
                        complexBuf[i] = ComplexFloat(
                            Float(iPtr[i * 2]) / 32768.0,
                            Float(iPtr[i * 2 + 1]) / 32768.0
                        )
                    }
                }
            }

            if samplesRead > 0 {
                cb?(complexBuf, samplesRead)
            }

            nextDeadline += Double(samplesRead) / sr
            let now = CFAbsoluteTimeGetCurrent()
            let remaining = nextDeadline - now
            if remaining > 0.0005 {
                Thread.sleep(forTimeInterval: remaining)
            } else if remaining < -0.10 {
                nextDeadline = now
            }
        }
    }
}

// MARK: - 3. RTL-TCP Network Source (SDR++ rtl_tcp_source)

public final class RTLTCPSource: SDRSource, @unchecked Sendable {
    public let sourceType: SDRSourceType = .rtlTCP
    public var sampleRate: Double = 2_400_000
    public private(set) var isRunning: Bool = false
    public private(set) var statusMessage: String = "Disconnected"
    public var onSamples: (([ComplexFloat], Int) -> Void)?
    public var onStatusChange: ((String) -> Void)?

    public var host: String = "127.0.0.1"
    public var port: UInt16 = 1234
    public var gainModeManual: Bool = false
    public var gainTenthDb: Int = 200 // 20.0 dB
    public var ppmCorrection: Int = 0
    public var rtlAGC: Bool = false
    public var directSampling: Int = 0
    public var offsetTuning: Bool = false
    public var biasTee: Bool = false

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "SDRPlusPlus.RTLTCP", qos: .userInteractive)
    private var headerParsed = false
    private var pendingFrequency: Double = 100_000_000
    private var iqScratch: [ComplexFloat] = []
    private var leftoverByte: UInt8? = nil

    public init() {}

    public func start() throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "RTLTCPSource", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        connection = conn
        headerParsed = false
        leftoverByte = nil
        isRunning = true
        updateStatus("Connecting to \(host):\(port)...")

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.updateStatus("Connected to \(self.host):\(self.port)")
                self.applyAllSettings()
                self.receiveNext()
            case .failed(let err):
                self.isRunning = false
                self.updateStatus("Error: \(err.localizedDescription)")
            case .cancelled:
                self.isRunning = false
                self.updateStatus("Disconnected")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    public func stop() {
        connection?.cancel()
        connection = nil
        isRunning = false
        updateStatus("Disconnected")
    }

    public func tune(frequencyHz: Double) {
        pendingFrequency = frequencyHz
        sendCommand(0x01, param: UInt32(clamping: Int64(frequencyHz.rounded())))
    }

    public func applyAllSettings() {
        sendCommand(0x02, param: UInt32(clamping: Int64(sampleRate.rounded())))
        sendCommand(0x01, param: UInt32(clamping: Int64(pendingFrequency.rounded())))
        sendCommand(0x03, param: gainModeManual ? 1 : 0)
        if gainModeManual {
            sendCommand(0x04, param: UInt32(max(0, gainTenthDb)))
        }
        sendCommand(0x05, param: UInt32(bitPattern: Int32(ppmCorrection)))
        sendCommand(0x08, param: rtlAGC ? 1 : 0)
        sendCommand(0x09, param: UInt32(directSampling))
        sendCommand(0x0A, param: offsetTuning ? 1 : 0)
        sendCommand(0x0E, param: biasTee ? 1 : 0)
    }

    private func sendCommand(_ cmd: UInt8, param: UInt32) {
        guard let conn = connection, isRunning else { return }
        var packet = Data(capacity: 5)
        packet.append(cmd)
        var bigEndianParam = param.bigEndian
        withUnsafeBytes(of: &bigEndianParam) { packet.append(contentsOf: $0) }
        conn.send(content: packet, completion: .idempotent)
    }

    private func receiveNext() {
        guard let conn = connection, isRunning else { return }
        if !headerParsed {
            // Read 12-byte RTL0 dongle header first
            conn.receive(minimumIncompleteLength: 12, maximumLength: 12) { [weak self] data, _, _, error in
                guard let self, error == nil, let data, data.count == 12 else {
                    self?.stop()
                    return
                }
                self.headerParsed = true
                let magic = String(data: data.subdata(in: 0..<4), encoding: .ascii) ?? ""
                if magic == "RTL0" {
                    self.updateStatus("RTL-TCP Active (\(self.host):\(self.port))")
                }
                self.receiveNext()
            }
            return
        }

        let chunkBytes = max(4096, Int(sampleRate / 50.0) * 2)
        conn.receive(minimumIncompleteLength: 2048, maximumLength: min(chunkBytes, 131_072)) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.updateStatus("Stream error: \(error.localizedDescription)")
                self.stop()
                return
            }
            if let data, !data.isEmpty {
                var fullData: Data
                if let odd = self.leftoverByte {
                    fullData = Data(capacity: data.count + 1)
                    fullData.append(odd)
                    fullData.append(data)
                    self.leftoverByte = nil
                } else {
                    fullData = data
                }
                if fullData.count % 2 == 1 {
                    self.leftoverByte = fullData.last
                }
                let count = fullData.count / 2
                if count > 0 {
                    if self.iqScratch.count < count {
                        self.iqScratch = [ComplexFloat](repeating: ComplexFloat(), count: count)
                    }
                    fullData.withUnsafeBytes { raw in
                        let ptr = raw.bindMemory(to: UInt8.self)
                        for i in 0..<count {
                            self.iqScratch[i] = ComplexFloat(
                                (Float(ptr[i * 2]) - 127.5) / 128.0,
                                (Float(ptr[i * 2 + 1]) - 127.5) / 128.0
                            )
                        }
                    }
                    self.onSamples?(self.iqScratch, count)
                }
            }
            if !isComplete && self.isRunning {
                self.receiveNext()
            } else {
                self.stop()
            }
        }
    }

    private func updateStatus(_ msg: String) {
        statusMessage = msg
        onStatusChange?(msg)
    }
}

// MARK: - 4. Generic Network IQ Source (TCP / UDP, Int8 / Int16 / Float32)

public enum NetworkIQFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case int8 = "Int8"
    case int16 = "Int16"
    case float32 = "Float32"
    public var id: String { rawValue }
}

public enum NetworkIQProtocol: String, CaseIterable, Identifiable, Codable, Sendable {
    case tcp = "TCP"
    case udp = "UDP"
    public var id: String { rawValue }
}

public final class NetworkIQSource: SDRSource, @unchecked Sendable {
    public let sourceType: SDRSourceType = .network
    public var sampleRate: Double = 1_024_000
    public private(set) var isRunning: Bool = false
    public private(set) var statusMessage: String = "Idle"
    public var onSamples: (([ComplexFloat], Int) -> Void)?
    public var onStatusChange: ((String) -> Void)?

    public var host: String = "127.0.0.1"
    public var port: UInt16 = 7355
    public var transport: NetworkIQProtocol = .udp
    public var format: NetworkIQFormat = .int16

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "SDRPlusPlus.NetworkIQ", qos: .userInteractive)
    private var iqScratch: [ComplexFloat] = []

    public init() {}

    public func start() throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "NetworkIQSource", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
        }
        let params: NWParameters = (transport == .tcp) ? .tcp : .udp
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        connection = conn
        isRunning = true
        updateStatus("Connecting \(transport.rawValue) \(host):\(port)...")

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.updateStatus("Receiving \(self.transport.rawValue) \(self.format.rawValue)")
                self.receiveNext()
            case .failed(let err):
                self.isRunning = false
                self.updateStatus("Error: \(err.localizedDescription)")
            case .cancelled:
                self.isRunning = false
                self.updateStatus("Idle")
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    public func stop() {
        connection?.cancel()
        connection = nil
        isRunning = false
        updateStatus("Idle")
    }

    public func tune(frequencyHz: Double) {}

    private func receiveNext() {
        guard let conn = connection, isRunning else { return }
        conn.receive(minimumIncompleteLength: 512, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil { self.stop(); return }
            if let data, !data.isEmpty {
                self.decodeAndPush(data)
            }
            if !isComplete && self.isRunning {
                self.receiveNext()
            }
        }
    }

    private func decodeAndPush(_ data: Data) {
        switch format {
        case .int8:
            let count = data.count / 2
            guard count > 0 else { return }
            if iqScratch.count < count { iqScratch = [ComplexFloat](repeating: ComplexFloat(), count: count) }
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Int8.self)
                for i in 0..<count {
                    iqScratch[i] = ComplexFloat(Float(p[i * 2]) / 128.0, Float(p[i * 2 + 1]) / 128.0)
                }
            }
            onSamples?(iqScratch, count)
        case .int16:
            let count = data.count / 4
            guard count > 0 else { return }
            if iqScratch.count < count { iqScratch = [ComplexFloat](repeating: ComplexFloat(), count: count) }
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    iqScratch[i] = ComplexFloat(Float(p[i * 2]) / 32768.0, Float(p[i * 2 + 1]) / 32768.0)
                }
            }
            onSamples?(iqScratch, count)
        case .float32:
            let count = data.count / 8
            guard count > 0 else { return }
            if iqScratch.count < count { iqScratch = [ComplexFloat](repeating: ComplexFloat(), count: count) }
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: Float.self)
                for i in 0..<count {
                    iqScratch[i] = ComplexFloat(p[i * 2], p[i * 2 + 1])
                }
            }
            onSamples?(iqScratch, count)
        }
    }

    private func updateStatus(_ msg: String) {
        statusMessage = msg
        onStatusChange?(msg)
    }
}

// MARK: - 5. macOS Audio Input I/Q Source (SDR++ audio_source)

public final class AudioInputIQSource: SDRSource, @unchecked Sendable {
    public let sourceType: SDRSourceType = .audio
    public private(set) var sampleRate: Double = 48_000
    public private(set) var isRunning: Bool = false
    public private(set) var statusMessage: String = "Ready (CoreAudio Stereo I/Q)"
    public var onSamples: (([ComplexFloat], Int) -> Void)?
    public var onStatusChange: ((String) -> Void)?

    private var engine: AVAudioEngine?

    public init() {}

    public func start() throws {
        stop()
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let format = input.outputFormat(forBus: 0)
        sampleRate = max(8_000, format.sampleRate)

        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] pcm, _ in
            guard let self, let channelData = pcm.floatChannelData else { return }
            let frames = Int(pcm.frameLength)
            guard frames > 0 else { return }
            let chCount = Int(pcm.format.channelCount)
            var iq = [ComplexFloat](repeating: ComplexFloat(), count: frames)
            let left = channelData[0]
            if chCount >= 2 {
                let right = channelData[1]
                for i in 0..<frames {
                    iq[i] = ComplexFloat(left[i], right[i])
                }
            } else {
                for i in 0..<frames {
                    iq[i] = ComplexFloat(left[i], 0)
                }
            }
            self.onSamples?(iq, frames)
        }

        try eng.start()
        engine = eng
        isRunning = true
        statusMessage = "Streaming CoreAudio (\(Int(sampleRate)) Hz)"
        onStatusChange?(statusMessage)
    }

    public func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        isRunning = false
        statusMessage = "Stopped"
        onStatusChange?(statusMessage)
    }

    public func tune(frequencyHz: Double) {}
}

// MARK: - 6. RTL-SDR USB Source via Dynamic dlopen of librtlsdr (SDR++ rtl_sdr_source)

public struct RTLSDRDeviceInfo: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let name: String
}

public final class RTLSDRUSBSource: SDRSource, @unchecked Sendable {
    public let sourceType: SDRSourceType = .rtlSDR
    public var sampleRate: Double = 2_400_000
    public private(set) var isRunning: Bool = false
    public private(set) var statusMessage: String = "Checking librtlsdr..."
    public var onSamples: (([ComplexFloat], Int) -> Void)?
    public var onStatusChange: ((String) -> Void)?

    public var selectedDeviceIndex: UInt32 = 0
    public var manualGainMode: Bool = false
    public var gainTenthDb: Int = 200
    public var ppmCorrection: Int = 0
    public var rtlAGC: Bool = false
    public var directSampling: Int = 0
    public var offsetTuning: Bool = false
    public var biasTee: Bool = false

    public private(set) var libraryAvailable: Bool = false
    public private(set) var availableDevices: [RTLSDRDeviceInfo] = []

    // Dynamic C function signatures for librtlsdr
    private typealias FnGetDeviceCount = @convention(c) () -> UInt32
    private typealias FnGetDeviceName = @convention(c) (UInt32) -> UnsafePointer<CChar>?
    private typealias FnOpen = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UInt32) -> Int32
    private typealias FnClose = @convention(c) (OpaquePointer?) -> Int32
    private typealias FnSetSampleRate = @convention(c) (OpaquePointer?, UInt32) -> Int32
    private typealias FnSetCenterFreq = @convention(c) (OpaquePointer?, UInt32) -> Int32
    private typealias FnSetTunerBandwidth = @convention(c) (OpaquePointer?, UInt32) -> Int32
    private typealias FnGetTunerGains = @convention(c) (OpaquePointer?, UnsafeMutablePointer<Int32>?) -> Int32
    private typealias FnSetGainMode = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnSetGain = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnSetFreqCorrection = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnSetAGCMode = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnSetDirectSampling = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnSetOffsetTuning = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnSetBiasTee = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias FnResetBuffer = @convention(c) (OpaquePointer?) -> Int32
    private typealias RtlAsyncCallback = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt32, UnsafeMutableRawPointer?) -> Void
    private typealias FnReadAsync = @convention(c) (OpaquePointer?, RtlAsyncCallback?, UnsafeMutableRawPointer?, UInt32, UInt32) -> Int32
    private typealias FnCancelAsync = @convention(c) (OpaquePointer?) -> Int32

    private var libHandle: UnsafeMutableRawPointer?
    private var fnGetDeviceCount: FnGetDeviceCount?
    private var fnGetDeviceName: FnGetDeviceName?
    private var fnOpen: FnOpen?
    private var fnClose: FnClose?
    private var fnSetSampleRate: FnSetSampleRate?
    private var fnSetCenterFreq: FnSetCenterFreq?
    private var fnSetTunerBandwidth: FnSetTunerBandwidth?
    private var fnGetTunerGains: FnGetTunerGains?
    private var fnSetGainMode: FnSetGainMode?
    private var fnSetGain: FnSetGain?
    private var fnSetFreqCorrection: FnSetFreqCorrection?
    private var fnSetAGCMode: FnSetAGCMode?
    private var fnSetDirectSampling: FnSetDirectSampling?
    private var fnSetOffsetTuning: FnSetOffsetTuning?
    private var fnSetBiasTee: FnSetBiasTee?
    private var fnResetBuffer: FnResetBuffer?
    private var fnReadAsync: FnReadAsync?
    private var fnCancelAsync: FnCancelAsync?

    private var device: OpaquePointer?
    private var supportedGains: [Int32] = []
    private var shouldStop = false
    private var workerThread: Thread?
    private var asyncDoneSemaphore: DispatchSemaphore?
    private let dspQueue = DispatchQueue(label: "SDRPlusPlus.RTLSDR.DSP", qos: .userInteractive)
    private var pendingDSPBlocks: Int = 0
    private var iqScratch: [ComplexFloat] = []
    private var pendingFrequency: Double = 100_000_000
    private let lock = NSLock()

    // Precomputed uint8 -> float LUT matching SDR++ ((float)v - 127.4f) / 128.0f
    private static let u8ToFloatLUT: [Float] = (0..<256).map { (Float($0) - 127.4) / 128.0 }

    public init() {
        loadLibrary()
        refreshDevices()
    }

    deinit {
        stop()
        if let h = libHandle { dlclose(h) }
    }

    private func loadLibrary() {
        let candidates = [
            "/opt/homebrew/lib/librtlsdr.dylib",
            "/usr/local/lib/librtlsdr.dylib",
            "librtlsdr.dylib"
        ]
        for path in candidates {
            if let h = dlopen(path, RTLD_NOW) {
                libHandle = h
                fnGetDeviceCount = unsafeBitCast(dlsym(h, "rtlsdr_get_device_count"), to: FnGetDeviceCount?.self)
                fnGetDeviceName = unsafeBitCast(dlsym(h, "rtlsdr_get_device_name"), to: FnGetDeviceName?.self)
                fnOpen = unsafeBitCast(dlsym(h, "rtlsdr_open"), to: FnOpen?.self)
                fnClose = unsafeBitCast(dlsym(h, "rtlsdr_close"), to: FnClose?.self)
                fnSetSampleRate = unsafeBitCast(dlsym(h, "rtlsdr_set_sample_rate"), to: FnSetSampleRate?.self)
                fnSetCenterFreq = unsafeBitCast(dlsym(h, "rtlsdr_set_center_freq"), to: FnSetCenterFreq?.self)
                fnSetTunerBandwidth = unsafeBitCast(dlsym(h, "rtlsdr_set_tuner_bandwidth"), to: FnSetTunerBandwidth?.self)
                fnGetTunerGains = unsafeBitCast(dlsym(h, "rtlsdr_get_tuner_gains"), to: FnGetTunerGains?.self)
                fnSetGainMode = unsafeBitCast(dlsym(h, "rtlsdr_set_tuner_gain_mode"), to: FnSetGainMode?.self)
                fnSetGain = unsafeBitCast(dlsym(h, "rtlsdr_set_tuner_gain"), to: FnSetGain?.self)
                fnSetFreqCorrection = unsafeBitCast(dlsym(h, "rtlsdr_set_freq_correction"), to: FnSetFreqCorrection?.self)
                fnSetAGCMode = unsafeBitCast(dlsym(h, "rtlsdr_set_agc_mode"), to: FnSetAGCMode?.self)
                fnSetDirectSampling = unsafeBitCast(dlsym(h, "rtlsdr_set_direct_sampling"), to: FnSetDirectSampling?.self)
                fnSetOffsetTuning = unsafeBitCast(dlsym(h, "rtlsdr_set_offset_tuning"), to: FnSetOffsetTuning?.self)
                fnSetBiasTee = unsafeBitCast(dlsym(h, "rtlsdr_set_bias_tee"), to: FnSetBiasTee?.self)
                fnResetBuffer = unsafeBitCast(dlsym(h, "rtlsdr_reset_buffer"), to: FnResetBuffer?.self)
                fnReadAsync = unsafeBitCast(dlsym(h, "rtlsdr_read_async"), to: FnReadAsync?.self)
                fnCancelAsync = unsafeBitCast(dlsym(h, "rtlsdr_cancel_async"), to: FnCancelAsync?.self)
                libraryAvailable = (fnOpen != nil && fnReadAsync != nil && fnCancelAsync != nil)
                return
            }
        }
        libraryAvailable = false
        statusMessage = "Install librtlsdr (brew install librtlsdr) to use USB RTL-SDR"
    }

    public func refreshDevices() {
        guard libraryAvailable, let countFn = fnGetDeviceCount, let nameFn = fnGetDeviceName else {
            availableDevices = []
            return
        }
        let count = countFn()
        var list: [RTLSDRDeviceInfo] = []
        for idx in 0..<count {
            let name = nameFn(idx).map { String(cString: $0) } ?? "RTL-SDR #\(idx)"
            list.append(RTLSDRDeviceInfo(id: idx, name: "[\(idx)] \(name)"))
        }
        availableDevices = list
        statusMessage = list.isEmpty ? "No RTL-SDR USB devices detected" : "\(list.count) RTL-SDR device(s) found"
        onStatusChange?(statusMessage)
    }

    public func start() throws {
        guard libraryAvailable, let openFn = fnOpen, let resetFn = fnResetBuffer, let readAsyncFn = fnReadAsync else {
            throw NSError(domain: "RTLSDRUSBSource", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "librtlsdr not found. Run `brew install librtlsdr`."])
        }
        stop()
        var dev: OpaquePointer?
        let rc = openFn(&dev, selectedDeviceIndex)
        guard rc == 0, let opened = dev else {
            throw NSError(domain: "RTLSDRUSBSource", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "Failed to open RTL-SDR device #\(selectedDeviceIndex)"])
        }
        device = opened
        querySupportedGains(dev: opened)
        applyHardwareSettings()
        _ = resetFn(opened)

        let doneSem = DispatchSemaphore(value: 0)
        lock.lock()
        shouldStop = false
        isRunning = true
        pendingDSPBlocks = 0
        asyncDoneSemaphore = doneSem
        statusMessage = "RTL-SDR Active (#\(selectedDeviceIndex), Async USB)"
        let msg = statusMessage
        lock.unlock()
        onStatusChange?(msg)

        // Compute SDR++-style async buffer length (multiple of 512 bytes, ~10-13ms per callback)
        let bytesPerChunk = max(16_384, min(65_536, Int(round(sampleRate / (100.0 * 512.0))) * 1024))
        let retainedCtx = Unmanaged.passRetained(self).toOpaque()

        let thread = Thread {
            let callback: RtlAsyncCallback = { buf, len, ctx in
                guard let buf, len >= 2, let ctx else { return }
                let source = Unmanaged<RTLSDRUSBSource>.fromOpaque(ctx).takeUnretainedValue()
                source.handleAsyncUSBChunk(buf: buf, len: Int(len))
            }
            // 16 concurrent async libusb bulk transfers prevent RTL2832U FIFO overflows completely!
            _ = readAsyncFn(opened, callback, retainedCtx, 16, UInt32(bytesPerChunk))
            Unmanaged<RTLSDRUSBSource>.fromOpaque(retainedCtx).release()
            doneSem.signal()
        }
        thread.name = "SDRPlusPlus.RTLSDR.AsyncUSB"
        thread.qualityOfService = .userInteractive
        workerThread = thread
        thread.start()
    }

    public func stop() {
        lock.lock()
        shouldStop = true
        isRunning = false
        let dev = device
        let sem = asyncDoneSemaphore
        device = nil
        asyncDoneSemaphore = nil
        lock.unlock()

        if let dev, let cancelFn = fnCancelAsync {
            _ = cancelFn(dev)
        }
        if let sem {
            _ = sem.wait(timeout: .now() + .seconds(2))
        }
        workerThread = nil
        if let dev, let closeFn = fnClose {
            _ = closeFn(dev)
        }
        statusMessage = availableDevices.isEmpty ? "Stopped" : "Ready"
        onStatusChange?(statusMessage)
    }

    public func tune(frequencyHz: Double) {
        pendingFrequency = frequencyHz
        if let dev = device, let fn = fnSetCenterFreq {
            _ = fn(dev, UInt32(clamping: Int64(frequencyHz.rounded())))
        }
    }

    private func querySupportedGains(dev: OpaquePointer) {
        guard let fn = fnGetTunerGains else { supportedGains = []; return }
        let count = Int(fn(dev, nil))
        guard count > 0 else { supportedGains = []; return }
        var gains = [Int32](repeating: 0, count: count)
        _ = gains.withUnsafeMutableBufferPointer { ptr in
            fn(dev, ptr.baseAddress)
        }
        supportedGains = gains
    }

    private func nearestSupportedGain(_ targetTenthDb: Int) -> Int32 {
        guard !supportedGains.isEmpty else { return Int32(targetTenthDb) }
        var best = supportedGains[0]
        var bestDiff = abs(Int(best) - targetTenthDb)
        for g in supportedGains {
            let d = abs(Int(g) - targetTenthDb)
            if d < bestDiff {
                bestDiff = d
                best = g
            }
        }
        return best
    }

    public func applyHardwareSettings() {
        guard let dev = device else { return }
        _ = fnSetSampleRate?(dev, UInt32(clamping: Int64(sampleRate.rounded())))
        _ = fnSetTunerBandwidth?(dev, 0) // Auto IF bandwidth matching SDR++
        _ = fnSetCenterFreq?(dev, UInt32(clamping: Int64(pendingFrequency.rounded())))
        _ = fnSetGainMode?(dev, manualGainMode ? 1 : 0)
        if manualGainMode {
            _ = fnSetGain?(dev, nearestSupportedGain(gainTenthDb))
        }
        _ = fnSetFreqCorrection?(dev, Int32(ppmCorrection))
        _ = fnSetAGCMode?(dev, rtlAGC ? 1 : 0)
        _ = fnSetDirectSampling?(dev, Int32(directSampling))
        _ = fnSetOffsetTuning?(dev, offsetTuning ? 1 : 0)
        _ = fnSetBiasTee?(dev, biasTee ? 1 : 0)
    }

    /// Runs on the libusb async callback thread: copies raw bytes in <50 µs and returns IMMEDIATELY
    /// so libusb re-arms the USB transfer before the RTL2832U hardware FIFO can ever overflow!
    private func handleAsyncUSBChunk(buf: UnsafeMutablePointer<UInt8>, len: Int) {
        lock.lock()
        if shouldStop || pendingDSPBlocks >= 16 {
            lock.unlock()
            return
        }
        pendingDSPBlocks += 1
        lock.unlock()

        // Fast memcpy out of libusb buffer so libusb can immediately reuse it
        let rawCopy = Data(bytes: buf, count: len)
        dspQueue.async { [weak self] in
            guard let self else { return }
            self.processRawUSBData(rawCopy)
        }
    }

    private func processRawUSBData(_ data: Data) {
        lock.lock()
        pendingDSPBlocks = max(0, pendingDSPBlocks - 1)
        let stopFlag = shouldStop
        let cb = onSamples
        lock.unlock()
        if stopFlag { return }

        let count = data.count / 2
        guard count > 0 else { return }
        if iqScratch.count < count {
            iqScratch = [ComplexFloat](repeating: ComplexFloat(), count: count)
        }
        let lut = Self.u8ToFloatLUT
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                iqScratch[i] = ComplexFloat(lut[Int(ptr[i * 2])], lut[Int(ptr[i * 2 + 1])])
            }
        }
        cb?(iqScratch, count)
    }
}
