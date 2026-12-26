import Foundation

// MARK: - P25 Data Unit Types, Encryption Algorithms, Telemetry & Events

public enum P25DUID: UInt8, Sendable {
    case hdu   = 0x0
    case tdu   = 0x3
    case ldu1  = 0x5
    case tsdu  = 0x7
    case ldu2  = 0xA
    case pdu   = 0xC
    case tdulc = 0xF

    public var displayName: String {
        switch self {
        case .hdu:   return "HDU (Header)"
        case .tdu:   return "TDU (Terminator)"
        case .ldu1:  return "LDU1 (Voice + LC)"
        case .tsdu:  return "TSDU (Trunking)"
        case .ldu2:  return "LDU2 (Voice + ESS)"
        case .pdu:   return "PDU (Packet Data)"
        case .tdulc: return "TDULC (Term + LC)"
        }
    }

    public var shortName: String {
        switch self {
        case .hdu:   return "HDU"
        case .tdu:   return "TDU"
        case .ldu1:  return "LDU1"
        case .tsdu:  return "TSDU"
        case .ldu2:  return "LDU2"
        case .pdu:   return "PDU"
        case .tdulc: return "TDULC"
        }
    }
}

public enum P25ChannelStatus: UInt8, Sendable {
    case unknown = 0
    case busy = 1
    case inboundIdle = 2
    case idle = 3

    public var displayName: String {
        switch self {
        case .unknown: return "Unknown"
        case .busy: return "Busy"
        case .inboundIdle: return "Inbound Idle"
        case .idle: return "Idle"
        }
    }
}

public enum P25Algorithm {
    public static func name(for algID: UInt8) -> String {
        switch algID {
        case 0x80: return "Clear (Unencrypted)"
        case 0x81: return "DES-OFB"
        case 0x83: return "Triple-DES"
        case 0x84: return "AES-256"
        case 0x85: return "AES-128"
        case 0xAA: return "ADP / RC4"
        default:   return String(format: "Alg 0x%02X", algID)
        }
    }

    public static func isEncrypted(_ algID: UInt8) -> Bool {
        algID != 0x80 && algID != 0x00
    }
}

public struct P25Event: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let kind: String
    public let summary: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), kind: String, summary: String) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.summary = summary
    }
}

public struct P25Telemetry: Equatable, Sendable {
    public var synced: Bool = false
    public var invertedPolarity: Bool = false
    public var nac: UInt16? = nil
    public var duid: P25DUID? = nil
    public var channelStatus: P25ChannelStatus = .unknown
    public var talkgroupID: UInt16? = nil
    public var sourceID: UInt32? = nil
    public var targetID: UInt32? = nil
    public var algID: UInt8 = 0x80
    public var keyID: UInt16 = 0
    public var systemID: UInt16? = nil
    public var wacn: UInt32? = nil
    public var rfssID: UInt8? = nil
    public var siteID: UInt8? = nil
    public var voiceActive: Bool = false
    public var bitErrorRatePercent: Float = 0
    public var carrierOffsetHz: Float = 0
    public var framesDecoded: Int = 0
    public var vocoderEngine: String = "Built-in Swift IMBE"
    public var recentSymbols: [Float] = []
    public var events: [P25Event] = []

    public var isEncrypted: Bool { P25Algorithm.isEncrypted(algID) }
    public var nacHex: String { nac.map { String(format: "0x%03X", $0) } ?? "—" }
    public var encryptionLabel: String {
        if isEncrypted {
            return "\(P25Algorithm.name(for: algID)) (KID \(String(format: "0x%04X", keyID)))"
        }
        return "Clear"
    }

    public init() {}
}

// MARK: - Complete APCO P25 Phase 1 Streaming Frame Decoder (C4FM -> Deframer -> FEC -> IMBE Audio)

public final class P25Decoder: @unchecked Sendable {
    /// TIA-102.BAAA 48-bit Frame Sync pattern (24 dibits)
    public static let frameSyncNormal: UInt64   = 0x5575_F5FF_77FF
    /// Polarity-inverted Frame Sync (XOR 0xAAAA_AAAA_AAAA flips dibit sign +3<->-3, +1<->-1)
    public static let frameSyncInverted: UInt64 = 0x5575_F5FF_77FF ^ 0xAAAA_AAAA_AAAA

    public let c4fm = P25C4FMDemodulator(sampleRate: 48_000)
    public let vocoder = P25IMBEVocoder()

    public var muteEncrypted: Bool = true
    public var monitorRawWhenUnsynced: Bool = false
    public var nacFilter: UInt16? = nil // nil = accept all NACs

    private let rawResampler = StereoResampler(inRate: 48_000, outRate: 48_000)
    private let rawAudioLPF = ButterworthLPF4(cutoffHz: 3_400, sampleRate: 48_000)
    private var rawMonoBuf: [Float] = []
    private var rawInStereo: [StereoSample] = []
    private var rawOutStereo: [StereoSample] = []
    private var dibitsSinceVoiceFrame: Int = 0
    private var wasVoiceActive: Bool = false

    private let lock = NSLock()
    private var telemetry = P25Telemetry()

    // Deframer state machine
    private enum State {
        case searchingSync
        case readingNID
        case readingBody(duid: P25DUID, expectedDibits: Int)
    }

    private var state: State = .searchingSync
    private var syncShiftReg: UInt64 = 0
    private var syncRawRing = [Float](repeating: 0, count: 24)
    private var syncRawRingPos: Int = 0
    private var hasRawSymbols: Bool = false
    private var polarityInverted: Bool = false
    private var frameDibitIndex: Int = 0 // total dibits since start of Frame Sync (for stripping status symbols at 35, 71, 107...)
    private var nidBuffer: [UInt8] = []
    private var bodyBuffer: [UInt8] = []
    private var dibitsSinceSync: Int = 0
    private var berWindowErrors: Int = 0
    private var berWindowBits: Int = 0

    // Audio queue generated during this process() call
    private var pendingAudio: [StereoSample] = []

    public init(sampleRate: Double = 48_000) {
        c4fm.configure(sampleRate: sampleRate)
        telemetry.vocoderEngine = vocoder.engineName
    }

    public func configure(sampleRate: Double) {
        lock.lock()
        c4fm.configure(sampleRate: sampleRate)
        rawResampler.setRates(inRate: sampleRate, outRate: 48_000)
        rawAudioLPF.configure(cutoffHz: 3_400, sampleRate: sampleRate)
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        c4fm.reset()
        vocoder.reset()
        rawAudioLPF.reset()
        state = .searchingSync
        syncShiftReg = 0
        syncRawRing = [Float](repeating: 0, count: 24)
        syncRawRingPos = 0
        hasRawSymbols = false
        polarityInverted = false
        frameDibitIndex = 0
        nidBuffer.removeAll(keepingCapacity: true)
        bodyBuffer.removeAll(keepingCapacity: true)
        dibitsSinceSync = 0
        dibitsSinceVoiceFrame = 0
        wasVoiceActive = false
        berWindowErrors = 0
        berWindowBits = 0
        telemetry = P25Telemetry()
        telemetry.vocoderEngine = vocoder.engineName
        lock.unlock()
    }

    public func clearEvents() {
        lock.lock()
        telemetry.events.removeAll()
        lock.unlock()
    }

    public func snapshotTelemetry() -> P25Telemetry {
        lock.lock()
        defer { lock.unlock() }
        return telemetry
    }

    /// Processes baseband complex IQ (at 48 kHz channel rate) and returns decoded 48 kHz stereo voice audio.
    public func processIQ(_ iq: [ComplexFloat], count: Int) -> [StereoSample] {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return [] }

        let dibits = c4fm.process(iq, count: count)
        let rawSyms = c4fm.lastRawSymbols
        telemetry.recentSymbols = c4fm.recentSymbols
        telemetry.carrierOffsetHz = c4fm.carrierOffsetHz

        pendingAudio.removeAll(keepingCapacity: true)
        hasRawSymbols = (rawSyms.count == dibits.count)
        for i in 0..<dibits.count {
            if hasRawSymbols {
                syncRawRing[syncRawRingPos] = rawSyms[i]
                syncRawRingPos = (syncRawRingPos + 1) % 24
            }
            feedDibit(dibits[i])
        }

        // Voice hang timeout (~450 ms without IMBE frame -> end voice cleanly with fade-out)
        if telemetry.voiceActive && dibitsSinceVoiceFrame > 2_160 {
            telemetry.voiceActive = false
        }

        // Maintain sync timeout (~1.5s without valid NID -> lost sync)
        if dibitsSinceSync > 7_200 {
            telemetry.synced = false
            telemetry.voiceActive = false
            telemetry.channelStatus = .unknown
        }

        // Emit smooth 10 ms fade-to-silence tail and reset vocoder state when a voice call ends
        if wasVoiceActive && !telemetry.voiceActive {
            wasVoiceActive = false
            pendingAudio.append(contentsOf: vocoder.makeFadeOutTail48k())
        } else if telemetry.voiceActive {
            wasVoiceActive = true
        }

        // Optional raw FM discriminator monitor ONLY when completely unsynced (never interrupts active P25 calls or hang-time!)
        if pendingAudio.isEmpty && monitorRawWhenUnsynced && !telemetry.synced && !telemetry.voiceActive && c4fm.lastRFLevelDb > -48.0 {
            let n = c4fm.lastDiscrimCount
            if n > 0 {
                if rawMonoBuf.count < n { rawMonoBuf = [Float](repeating: 0, count: n) }
                if rawInStereo.count < n { rawInStereo = [StereoSample](repeating: StereoSample(), count: n) }
                let src = c4fm.lastDiscrimSamples
                for i in 0..<n { rawMonoBuf[i] = src[i] }
                rawAudioLPF.processInPlace(&rawMonoBuf, count: n)
                for i in 0..<n {
                    let v = max(-0.5, min(0.5, rawMonoBuf[i] * 0.18))
                    rawInStereo[i] = StereoSample(v, v)
                }
                let outN = rawResampler.process(rawInStereo, count: n, into: &rawOutStereo)
                return Array(rawOutStereo.prefix(outN))
            }
        }

        return pendingAudio
    }

    /// Direct dibit entry point (also directly unit-testable without RF modulation!).
    public func processDibits(_ dibits: [UInt8]) -> [StereoSample] {
        lock.lock()
        defer { lock.unlock() }
        pendingAudio.removeAll(keepingCapacity: true)
        hasRawSymbols = false
        for d in dibits { feedDibit(d) }
        return pendingAudio
    }

    private func feedDibit(_ rawDibit: UInt8) {
        let d = rawDibit & 0x03
        dibitsSinceSync += 1
        dibitsSinceVoiceFrame += 1

        switch state {
        case .searchingSync:
            syncShiftReg = ((syncShiftReg << 2) | UInt64(d)) & 0xFFFF_FFFF_FFFF
            let distNormal = (syncShiftReg ^ Self.frameSyncNormal).nonzeroBitCount
            let distInv = (syncShiftReg ^ Self.frameSyncInverted).nonzeroBitCount

            let syncThreshold = telemetry.synced ? 5 : 4
            if distNormal <= syncThreshold || distInv <= syncThreshold {
                polarityInverted = (distInv < distNormal)
                telemetry.invertedPolarity = polarityInverted
                if hasRawSymbols {
                    var ordered = [Float](repeating: 0, count: 24)
                    for k in 0..<24 {
                        ordered[k] = syncRawRing[(syncRawRingPos + k) % 24]
                    }
                    c4fm.calibrateFromFrameSync(rawSyncSymbols24: ordered, inverted: polarityInverted)
                }
                frameDibitIndex = 24 // 24 dibits of Frame Sync just finished
                nidBuffer.removeAll(keepingCapacity: true)
                state = .readingNID
            }

        case .readingNID:
            // Strip status symbol at index 35 (the 36th dibit from start of Frame Sync!)
            if isStatusSymbolPosition(frameDibitIndex) {
                let stDibit = applyPolarity(d)
                telemetry.channelStatus = P25ChannelStatus(rawValue: stDibit) ?? .unknown
                frameDibitIndex += 1
                return
            }
            frameDibitIndex += 1
            nidBuffer.append(applyPolarity(d))

            if nidBuffer.count == 32 {
                // Assemble 64-bit NID and run BCH(63,16) FEC
                var nid64: UInt64 = 0
                for b in nidBuffer { nid64 = (nid64 << 2) | UInt64(b & 0x03) }

                if let decoded = P25FEC.decodeBCH63_16(nid64) {
                    updateBER(errors: decoded.errors, bits: 63)

                    // Enforce optional NAC filter
                    if let filter = nacFilter, decoded.nac != filter {
                        state = .searchingSync
                        return
                    }

                    telemetry.synced = true
                    telemetry.nac = decoded.nac
                    telemetry.framesDecoded += 1
                    dibitsSinceSync = 0

                    guard let duid = P25DUID(rawValue: decoded.duid) else {
                        state = .searchingSync
                        return
                    }
                    telemetry.duid = duid
                    bodyBuffer.removeAll(keepingCapacity: true)

                    switch duid {
                    case .hdu:
                        // TIA-102.BAAA: 36 Golay(18,6) codewords = 648 bits = 324 data dibits
                        state = .readingBody(duid: .hdu, expectedDibits: 324)
                    case .ldu1:
                        // TIA-102.BAAA: 9 IMBE frames (9*72 = 648) + 24 LCW Hamming(10,6) (24*5 = 120) + 16 LSD = 784 data dibits
                        state = .readingBody(duid: .ldu1, expectedDibits: 784)
                    case .ldu2:
                        // TIA-102.BAAA: 9 IMBE frames (648) + 24 ESS Hamming(10,6) (120) + 16 LSD = 784 data dibits
                        state = .readingBody(duid: .ldu2, expectedDibits: 784)
                    case .tsdu:
                        // Up to 3 TSBKs (3 * 98 = 294 data dibits); decode incrementally per 98 dibits
                        state = .readingBody(duid: .tsdu, expectedDibits: 294)
                    case .tdulc:
                        // TIA-102.BAAA: 12 Golay(24,12) words (144 dibits) + 10 zero dibits = 154 data dibits
                        state = .readingBody(duid: .tdulc, expectedDibits: 154)
                    case .tdu:
                        telemetry.voiceActive = false
                        appendEvent(kind: "TDU", summary: "Call Ended (NAC \(telemetry.nacHex))")
                        state = .searchingSync
                    case .pdu:
                        appendEvent(kind: "PDU", summary: "Packet Data Unit (NAC \(telemetry.nacHex))")
                        state = .searchingSync
                    }
                } else {
                    state = .searchingSync
                }
            }

        case .readingBody(let duid, let expectedDibits):
            if isStatusSymbolPosition(frameDibitIndex) {
                let stDibit = applyPolarity(d)
                telemetry.channelStatus = P25ChannelStatus(rawValue: stDibit) ?? .unknown
                frameDibitIndex += 1
                return
            }
            frameDibitIndex += 1
            bodyBuffer.append(applyPolarity(d))

            // For TSDU, decode each 98-dibit TSBK as soon as it arrives (Last Block flag stops early!)
            if duid == .tsdu && (bodyBuffer.count == 98 || bodyBuffer.count == 196 || bodyBuffer.count == 294) {
                let start = bodyBuffer.count - 98
                let slice = Array(bodyBuffer[start..<(start + 98)])
                let isLastBlock = decodeTSBKBlock(slice)
                if isLastBlock || bodyBuffer.count >= expectedDibits {
                    state = .searchingSync
                    return
                }
            }

            // Incrementally decode each 20 ms IMBE voice frame as soon as its 72 dibits arrive during LDU1/LDU2!
            // Exact TIA-102.BAAA offsets (784 total data dibits):
            //   IMBE1: 0..72, IMBE2: 72..144, LCW1: 144..164, IMBE3: 164..236, LCW2: 236..256,
            //   IMBE4: 256..328, LCW3: 328..348, IMBE5: 348..420, LCW4: 420..440,
            //   IMBE6: 440..512, LCW5: 512..532, IMBE7: 532..604, LCW6: 604..624,
            //   IMBE8: 624..696, LSD: 696..712, IMBE9: 712..784
            if duid == .ldu1 || duid == .ldu2 {
                let imbeEndOffsets = [72, 144, 236, 328, 420, 512, 604, 696, 784]
                if imbeEndOffsets.contains(bodyBuffer.count) {
                    let start = bodyBuffer.count - 72
                    let frameDibits = Array(bodyBuffer[start..<bodyBuffer.count])
                    telemetry.voiceActive = true
                    dibitsSinceVoiceFrame = 0
                    let shouldMute = muteEncrypted && telemetry.isEncrypted
                    let (audio, errs) = vocoder.decodeFrameToStereo48k(frameDibits, muted: shouldMute)
                    updateBER(errors: errs, bits: 144)
                    pendingAudio.append(contentsOf: audio)
                }
            }

            if bodyBuffer.count >= expectedDibits {
                switch duid {
                case .hdu:
                    decodeHDU(bodyBuffer)
                case .ldu1:
                    decodeLDUControl(bodyBuffer, isLDU1: true)
                case .ldu2:
                    decodeLDUControl(bodyBuffer, isLDU1: false)
                case .tdulc:
                    decodeTDULC(bodyBuffer)
                default:
                    break
                }
                syncShiftReg = 0
                state = .searchingSync
            }
        }
    }

    @inline(__always)
    private func isStatusSymbolPosition(_ idx: Int) -> Bool {
        // TIA-102.BAAA: Status symbols occur every 36th dibit (indices 35, 71, 107, 143, ...)
        ((idx + 1) % 36) == 0
    }

    @inline(__always)
    private func applyPolarity(_ d: UInt8) -> UInt8 {
        polarityInverted ? (d ^ 0x02) : d
    }

    private func updateBER(errors: Int, bits: Int) {
        berWindowErrors += errors
        berWindowBits += bits
        if berWindowBits >= 1000 {
            telemetry.bitErrorRatePercent = Float(berWindowErrors) * 100.0 / Float(berWindowBits)
            berWindowErrors = 0
            berWindowBits = 0
        } else if berWindowBits > 0 {
            telemetry.bitErrorRatePercent = Float(berWindowErrors) * 100.0 / Float(berWindowBits)
        }
    }

    private func appendEvent(kind: String, summary: String) {
        let ev = P25Event(kind: kind, summary: summary)
        telemetry.events.insert(ev, at: 0)
        if telemetry.events.count > 60 {
            telemetry.events.removeLast(telemetry.events.count - 60)
        }
    }

    // MARK: - HDU / LDU1 / LDU2 / TDULC / TSDU Parsers

    /// Extracts 6-bit symbols from Golay(18,6) codewords (9 dibits each).
    private func decodeGolay18Symbols(_ dibits: [UInt8], count: Int) -> [UInt8] {
        var syms = [UInt8](repeating: 0, count: count)
        var totalErrs = 0
        for i in 0..<count {
            var rx18: UInt32 = 0
            let base = i * 9
            guard base + 9 <= dibits.count else { break }
            for k in 0..<9 { rx18 = (rx18 << 2) | UInt32(dibits[base + k] & 0x03) }
            let (s6, errs) = P25FEC.decodeGolay18_6(rx18)
            syms[i] = s6
            totalErrs += errs
        }
        updateBER(errors: totalErrs, bits: count * 18)
        return syms
    }

    private func pack6BitSymbolsToBytes(_ syms: [UInt8], byteCount: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        var bitBuf: UInt32 = 0
        var bitCount = 0
        var outIdx = 0
        for s in syms {
            bitBuf = (bitBuf << 6) | UInt32(s & 0x3F)
            bitCount += 6
            while bitCount >= 8 && outIdx < byteCount {
                bitCount -= 8
                bytes[outIdx] = UInt8((bitBuf >> bitCount) & 0xFF)
                outIdx += 1
            }
        }
        return bytes
    }

    private func decodeHDU(_ dibits: [UInt8]) {
        // 36 Golay(18,6) symbols -> first 20 data symbols = 120 bits = 15 bytes:
        // Bytes 0..8: MI (72-bit), Byte 9: MFID, Byte 10: ALGID, Bytes 11..12: KID, Bytes 13..14: TGID
        let syms = decodeGolay18Symbols(dibits, count: 36)
        let bytes = pack6BitSymbolsToBytes(Array(syms.prefix(20)), byteCount: 15)

        let algID = bytes[10]
        let kid = (UInt16(bytes[11]) << 8) | UInt16(bytes[12])
        let tgid = (UInt16(bytes[13]) << 8) | UInt16(bytes[14])

        telemetry.algID = algID
        telemetry.keyID = kid
        telemetry.talkgroupID = tgid
        telemetry.voiceActive = true

        let encText = P25Algorithm.isEncrypted(algID) ? " [\(P25Algorithm.name(for: algID))]" : ""
        appendEvent(kind: "HDU", summary: "Voice Header TG \(tgid) NAC \(telemetry.nacHex)\(encText)")
    }

    /// Extracts 6-bit symbols from Hamming(10,6,3) codewords (5 dibits each) used in LDU1 LCW and LDU2 ESS.
    private func decodeHamming10Symbols(_ dibits: [UInt8], count: Int) -> [UInt8] {
        var syms = [UInt8](repeating: 0, count: count)
        var totalErrs = 0
        for i in 0..<count {
            var rx10: UInt16 = 0
            let base = i * 5
            guard base + 5 <= dibits.count else { break }
            for k in 0..<5 { rx10 = (rx10 << 2) | UInt16(dibits[base + k] & 0x03) }
            let (s6, errs) = P25FEC.decodeHamming10_6(rx10)
            syms[i] = s6
            totalErrs += errs
        }
        updateBER(errors: totalErrs, bits: count * 10)
        return syms
    }

    private func decodeLDUControl(_ dibits: [UInt8], isLDU1: Bool) {
        // TIA-102.BAAA LDU1/LDU2 embedded control chunks: 6 chunks of 20 dibits (4 * Hamming(10,6) = 24 hex symbols)
        let ctrlOffsets = [144, 236, 328, 420, 512, 604]

        var ctrlDibits: [UInt8] = []
        ctrlDibits.reserveCapacity(120)
        for off in ctrlOffsets where off + 20 <= dibits.count {
            ctrlDibits.append(contentsOf: dibits[off..<(off + 20)])
        }

        if ctrlDibits.count == 120 {
            let syms = decodeHamming10Symbols(ctrlDibits, count: 24)
            if isLDU1 {
                let bytes = pack6BitSymbolsToBytes(Array(syms.prefix(12)), byteCount: 9)
                parseLinkControlWord(bytes)
            } else {
                // LDU2 Encryption Sync (ESS): 16 data symbols = 12 bytes (MI 9 bytes + ALGID 1 byte + KID 2 bytes)
                let essBytes = pack6BitSymbolsToBytes(Array(syms.prefix(16)), byteCount: 12)
                telemetry.algID = essBytes[9]
                telemetry.keyID = (UInt16(essBytes[10]) << 8) | UInt16(essBytes[11])
            }
        }
    }

    private func decodeTDULC(_ dibits: [UInt8]) {
        // TIA-102.BAAA TDULC: first 6 Golay(24,12) codewords (12 dibits each) carry 72-bit (9-byte) LCW
        var syms6: [UInt8] = []
        syms6.reserveCapacity(12)
        var totalErrs = 0
        for i in 0..<6 {
            let base = i * 12
            guard base + 12 <= dibits.count else { break }
            var rx24: UInt32 = 0
            for k in 0..<12 { rx24 = (rx24 << 2) | UInt32(dibits[base + k] & 0x03) }
            let (d12, errs) = P25FEC.decodeGolay24_12(rx24)
            syms6.append(UInt8((d12 >> 6) & 0x3F))
            syms6.append(UInt8(d12 & 0x3F))
            totalErrs += errs
        }
        updateBER(errors: totalErrs, bits: 6 * 24)
        let bytes = pack6BitSymbolsToBytes(syms6, byteCount: 9)
        parseLinkControlWord(bytes)
        telemetry.voiceActive = false
        appendEvent(kind: "TDULC", summary: "Call Ended TG \(telemetry.talkgroupID.map(String.init) ?? "—")")
    }

    private func parseLinkControlWord(_ bytes: [UInt8]) {
        guard bytes.count >= 9 else { return }
        let lcf = bytes[0] & 0x3F
        switch lcf {
        case 0x00: // Group Voice Channel User
            let tgid = (UInt16(bytes[4]) << 8) | UInt16(bytes[5])
            let srcID = (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 8) | UInt32(bytes[8])
            let changed = (telemetry.talkgroupID != tgid || telemetry.sourceID != srcID)
            telemetry.talkgroupID = tgid
            telemetry.sourceID = srcID
            if changed && (tgid > 0 || srcID > 0) {
                appendEvent(kind: "LCW", summary: "Group Call TG \(tgid) ← Radio \(srcID)")
            }
        case 0x03: // Unit-to-Unit Voice Channel User
            let target = (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 8) | UInt32(bytes[5])
            let srcID = (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 8) | UInt32(bytes[8])
            telemetry.targetID = target
            telemetry.sourceID = srcID
            appendEvent(kind: "LCW", summary: "Private Call Radio \(srcID) → \(target)")
        default:
            break
        }
    }

    /// Decodes a 98-dibit TSBK control channel block. Returns `true` if Last Block flag is set.
    private func decodeTSBKBlock(_ dibits98: [UInt8]) -> Bool {
        guard let bytes = P25FEC.decodeTSBK(dibits98), bytes.count >= 12 else {
            return true
        }
        let lastBlock = (bytes[0] & 0x80) != 0
        let opcode = bytes[0] & 0x3F

        switch opcode {
        case 0x00: // Group Voice Channel Grant
            let ch = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
            let tgid = (UInt16(bytes[4]) << 8) | UInt16(bytes[5])
            let src = (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 8) | UInt32(bytes[8])
            telemetry.talkgroupID = tgid
            telemetry.sourceID = src
            appendEvent(kind: "TSBK", summary: "Grant TG \(tgid) ← RID \(src) (Ch 0x\(String(format: "%04X", ch)))")

        case 0x02: // Group Voice Channel Grant Update
            let tg1 = (UInt16(bytes[4]) << 8) | UInt16(bytes[5])
            let tg2 = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
            telemetry.talkgroupID = tg1
            appendEvent(kind: "TSBK", summary: "Grant Update TG \(tg1)" + (tg2 > 0 && tg2 != tg1 ? ", TG \(tg2)" : ""))

        case 0x3A: // RFSS Status Broadcast
            let sysID = ((UInt16(bytes[3]) & 0x0F) << 8) | UInt16(bytes[4])
            let rfss = bytes[5]
            let site = bytes[6]
            telemetry.systemID = sysID
            telemetry.rfssID = rfss
            telemetry.siteID = site
            appendEvent(kind: "TSBK", summary: String(format: "RFSS Sys 0x%03X RFSS %d Site %d", sysID, rfss, site))

        case 0x3B: // Network Status Broadcast
            let wacn = (UInt32(bytes[3]) << 12) | (UInt32(bytes[4]) << 4) | (UInt32(bytes[5]) >> 4)
            let sysID = ((UInt16(bytes[5]) & 0x0F) << 8) | UInt16(bytes[6])
            telemetry.wacn = wacn
            telemetry.systemID = sysID
            appendEvent(kind: "TSBK", summary: String(format: "Network WACN 0x%05X Sys 0x%03X", wacn, sysID))

        default:
            appendEvent(kind: "TSBK", summary: String(format: "Opcode 0x%02X NAC %@", opcode, telemetry.nacHex))
        }
        return lastBlock
    }
}

// MARK: - Standards-Compliant P25 Phase 1 C4FM Test Frame Builder (for Demo RF & Unit Tests)

public enum P25TestFrameBuilder {
    /// Converts a dibit (0..3) to its TIA-102.BAAA C4FM deviation in Hz:
    /// 01 -> +1800, 00 -> +600, 10 -> -600, 11 -> -1800
    public static func dibitToDeviationHz(_ d: UInt8) -> Double {
        switch d & 0x03 {
        case 0b01: return 1_800.0
        case 0b00: return 600.0
        case 0b10: return -600.0
        default:   return -1_800.0
        }
    }

    private static func appendSyncAndNID(nac: UInt16, duid: P25DUID, to rawFrame: inout [UInt8]) {
        // 24 sync dibits
        let sync = P25Decoder.frameSyncNormal
        for shift in stride(from: 46, through: 0, by: -2) {
            rawFrame.append(UInt8((sync >> shift) & 0x03))
        }
        // 32 NID dibits (BCH 63,16 + parity)
        let data16 = ((nac & 0x0FFF) << 4) | UInt16(duid.rawValue & 0x0F)
        let nid64 = P25FEC.encodeBCH63_16(data16)
        for shift in stride(from: 62, through: 0, by: -2) {
            rawFrame.append(UInt8((nid64 >> shift) & 0x03))
        }
    }

    private static func insertStatusSymbols(into dataDibits: [UInt8], status: P25ChannelStatus = .busy) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(dataDibits.count + dataDibits.count / 35 + 4)
        var outIdx = 0
        for d in dataDibits {
            if ((outIdx + 1) % 36) == 0 {
                out.append(status.rawValue)
                outIdx += 1
            }
            out.append(d)
            outIdx += 1
        }
        return out
    }

    private static func encodeBytesToGolay18Dibits(_ bytes: [UInt8], symbolCount: Int) -> [UInt8] {
        // Unpack bytes into 6-bit symbols
        var syms = [UInt8](repeating: 0, count: symbolCount)
        var bitBuf: UInt32 = 0
        var bitCount = 0
        var symIdx = 0
        for b in bytes {
            bitBuf = (bitBuf << 8) | UInt32(b)
            bitCount += 8
            while bitCount >= 6 && symIdx < symbolCount {
                bitCount -= 6
                syms[symIdx] = UInt8((bitBuf >> bitCount) & 0x3F)
                symIdx += 1
            }
        }
        var dibits: [UInt8] = []
        dibits.reserveCapacity(symbolCount * 9)
        for s in syms {
            let cw18 = P25FEC.encodeGolay18_6(s)
            for shift in stride(from: 16, through: 0, by: -2) {
                dibits.append(UInt8((cw18 >> shift) & 0x03))
            }
        }
        return dibits
    }

    private static func encodeBytesToHamming10Dibits(_ bytes: [UInt8], symbolCount: Int) -> [UInt8] {
        var syms = [UInt8](repeating: 0, count: symbolCount)
        var bitBuf: UInt32 = 0
        var bitCount = 0
        var symIdx = 0
        for b in bytes {
            bitBuf = (bitBuf << 8) | UInt32(b)
            bitCount += 8
            while bitCount >= 6 && symIdx < symbolCount {
                bitCount -= 6
                syms[symIdx] = UInt8((bitBuf >> bitCount) & 0x3F)
                symIdx += 1
            }
        }
        var dibits: [UInt8] = []
        dibits.reserveCapacity(symbolCount * 5)
        for s in syms {
            let cw10 = P25FEC.encodeHamming10_6(s)
            for shift in stride(from: 8, through: 0, by: -2) {
                dibits.append(UInt8((cw10 >> shift) & 0x03))
            }
        }
        return dibits
    }

    /// Builds a complete valid P25 Phase 1 HDU + LDU1 dibit sequence (with status symbols inserted!).
    public static func buildDemoVoiceSequence(nac: UInt16 = 0x293,
                                              tgid: UInt16 = 1001,
                                              sourceID: UInt32 = 123_456,
                                              algID: UInt8 = 0x80,
                                              pitchHz: Double = 165.0) -> [UInt8] {
        var stream: [UInt8] = []

        // 1. HDU Frame
        var hduRaw: [UInt8] = []
        appendSyncAndNID(nac: nac, duid: .hdu, to: &hduRaw)
        var hduBytes = [UInt8](repeating: 0, count: 15)
        hduBytes[10] = algID
        hduBytes[13] = UInt8((tgid >> 8) & 0xFF)
        hduBytes[14] = UInt8(tgid & 0xFF)
        hduRaw.append(contentsOf: encodeBytesToGolay18Dibits(hduBytes, symbolCount: 36))
        stream.append(contentsOf: insertStatusSymbols(into: hduRaw, status: .busy))

        // 2. LDU1 Frame (9 IMBE voice frames + 6x20-dibit Hamming(10,6) LCW + 16-dibit LSD = 784 data dibits)
        var lduRaw: [UInt8] = []
        appendSyncAndNID(nac: nac, duid: .ldu1, to: &lduRaw)

        var lcwBytes = [UInt8](repeating: 0, count: 9)
        lcwBytes[0] = 0x00 // Group Voice Channel User
        lcwBytes[4] = UInt8((tgid >> 8) & 0xFF)
        lcwBytes[5] = UInt8(tgid & 0xFF)
        lcwBytes[6] = UInt8((sourceID >> 16) & 0xFF)
        lcwBytes[7] = UInt8((sourceID >> 8) & 0xFF)
        lcwBytes[8] = UInt8(sourceID & 0xFF)
        let lcwDibits = encodeBytesToHamming10Dibits(lcwBytes, symbolCount: 24) // 120 dibits = 6 * 20

        let imbeFrames: [[UInt8]] = (0..<9).map { idx in
            let f = pitchHz + Double(idx) * 8.0
            return P25IMBEVocoder.buildVoicedTestIMBEFrame(fundamentalHz: f, gainLevel: 48)
        }

        lduRaw.append(contentsOf: imbeFrames[0])
        lduRaw.append(contentsOf: imbeFrames[1])
        lduRaw.append(contentsOf: lcwDibits[0..<20])
        lduRaw.append(contentsOf: imbeFrames[2])
        lduRaw.append(contentsOf: lcwDibits[20..<40])
        lduRaw.append(contentsOf: imbeFrames[3])
        lduRaw.append(contentsOf: lcwDibits[40..<60])
        lduRaw.append(contentsOf: imbeFrames[4])
        lduRaw.append(contentsOf: lcwDibits[60..<80])
        lduRaw.append(contentsOf: imbeFrames[5])
        lduRaw.append(contentsOf: lcwDibits[80..<100])
        lduRaw.append(contentsOf: imbeFrames[6])
        lduRaw.append(contentsOf: lcwDibits[100..<120])
        lduRaw.append(contentsOf: imbeFrames[7])
        lduRaw.append(contentsOf: [UInt8](repeating: 0, count: 16)) // LSD
        lduRaw.append(contentsOf: imbeFrames[8])

        stream.append(contentsOf: insertStatusSymbols(into: lduRaw, status: .busy))
        return stream
    }
}
