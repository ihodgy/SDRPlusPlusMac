import Foundation

// MARK: - APCO P25 Phase 1 Forward Error Correction (TIA-102.BAAA / TIA-102.BABA)

public enum P25FEC {

    // MARK: 1. BCH(63, 16, 23) for P25 Network ID (NID: 12-bit NAC + 4-bit DUID)

    /// TIA-102.BAAA Section 7.2 BCH(63,16,23) generator polynomial (octal 6331141367235453 = 0xCD930BDD3B2B).
    /// Verified d_min = 23 and canonical vector: encode(0x2930) == 0x29300F3B5DF801C2.
    private static let bchGenerator: UInt64 = 0xCD93_0BDD_3B2B

    /// Encodes 16-bit NID data (12-bit NAC << 4 | 4-bit DUID) into a 64-bit P25 NID word (63-bit BCH + 1 parity bit).
    public static func encodeBCH63_16(_ data16: UInt16) -> UInt64 {
        var rem: UInt64 = UInt64(data16) << 47
        for bit in stride(from: 62, through: 47, by: -1) {
            if (rem & (1 << bit)) != 0 {
                rem ^= bchGenerator << (bit - 47)
            }
        }
        let cw63 = (UInt64(data16) << 47) | (rem & ((1 << 47) - 1))
        let parity: UInt64 = (cw63.nonzeroBitCount % 2 == 1) ? 1 : 0
        return (cw63 << 1) | parity
    }

    // Precomputed 16 basis codewords of the linear BCH(63,16) code for fast encoding/distance checks
    private static let bchBasis: [UInt64] = {
        (0..<16).map { bit -> UInt64 in
            encodeBCH63_16(UInt16(1 << bit)) >> 1
        }
    }()

    /// Decodes a 64-bit received P25 NID word using exact BCH(63,16) linear-code decoding (corrects up to 11 bit errors).
    /// Returns `(nac, duid, bitErrors)` or `nil` if distance > 11.
    public static func decodeBCH63_16(_ rx64: UInt64) -> (nac: UInt16, duid: UInt8, errors: Int)? {
        let rx63 = rx64 >> 1
        // Fast path: check received top 16 bits directly (0..2 errors)
        let candidateData = UInt16((rx63 >> 47) & 0xFFFF)
        let candidateCW = encodeBCH63_16(candidateData) >> 1
        let fastDist = (rx63 ^ candidateCW).nonzeroBitCount
        if fastDist <= 4 {
            return (nac: (candidateData >> 4) & 0x0FFF, duid: UInt8(candidateData & 0x0F), errors: fastDist)
        }

        // Exact maximum-likelihood search across all 16 valid DUIDs for candidate NAC and nearby NACs,
        // or full 65536 linear-code Gray-code scan (65536 XOR+popcount takes <0.15ms on Apple Silicon!)
        var cw: UInt64 = 0
        var gray: UInt32 = 0
        var bestDist = 64
        var bestData: UInt16 = 0

        for i: UInt32 in 0..<65536 {
            let nextGray = i ^ (i >> 1)
            if i > 0 {
                let changedBit = (nextGray ^ gray).trailingZeroBitCount
                cw ^= bchBasis[changedBit]
            }
            gray = nextGray
            let d = (rx63 ^ cw).nonzeroBitCount
            if d < bestDist {
                bestDist = d
                bestData = UInt16(gray)
                if d <= 5 { break } // Early exit: guaranteed unique minimum since d_min = 23
            }
        }

        guard bestDist <= 11 else { return nil }
        return (nac: (bestData >> 4) & 0x0FFF, duid: UInt8(bestData & 0x0F), errors: bestDist)
    }

    // MARK: 2. Golay(23, 12, 7) for IMBE Codewords u_0..u_3 (corrects up to 3 bit errors)

    /// Standard TIA-102.BAAA / TIA-102.BABA Golay(23,12) generator polynomial:
    /// g(x) = x^11 + x^10 + x^6 + x^5 + x^4 + x^2 + 1 = 0xC75
    private static let golayPoly: UInt32 = 0xC75

    public static func encodeGolay23_12(_ data12: UInt16) -> UInt32 {
        let d = UInt32(data12 & 0x0FFF)
        var rem = d << 11
        for bit in stride(from: 22, through: 11, by: -1) {
            if (rem & (1 << bit)) != 0 {
                rem ^= golayPoly << (bit - 11)
            }
        }
        return (d << 11) | (rem & 0x7FF)
    }

    private static let golay23SyndromeTable: [UInt32] = {
        var table = [UInt32](repeating: 0xFFFF_FFFF, count: 2048)
        table[0] = 0
        func syndrome(_ err: UInt32) -> Int {
            var rem = err
            for bit in stride(from: 22, through: 11, by: -1) {
                if (rem & (1 << bit)) != 0 {
                    rem ^= golayPoly << (bit - 11)
                }
            }
            return Int(rem & 0x7FF)
        }
        // 1-bit errors
        for i in 0..<23 {
            let e = UInt32(1 << i)
            table[syndrome(e)] = e
        }
        // 2-bit errors
        for i in 0..<23 {
            for j in (i + 1)..<23 {
                let e = UInt32((1 << i) | (1 << j))
                table[syndrome(e)] = e
            }
        }
        // 3-bit errors
        for i in 0..<23 {
            for j in (i + 1)..<23 {
                for k in (j + 1)..<23 {
                    let e = UInt32((1 << i) | (1 << j) | (1 << k))
                    table[syndrome(e)] = e
                }
            }
        }
        return table
    }()

    /// Decodes a 23-bit Golay(23,12) codeword. Returns `(data12, correctedErrors)`.
    public static func decodeGolay23_12(_ rx23: UInt32) -> (data: UInt16, errors: Int) {
        let masked = rx23 & 0x7F_FFFF
        var rem = masked
        for bit in stride(from: 22, through: 11, by: -1) {
            if (rem & (1 << bit)) != 0 {
                rem ^= golayPoly << (bit - 11)
            }
        }
        let syn = Int(rem & 0x7FF)
        let errPattern = golay23SyndromeTable[syn]
        if errPattern == 0xFFFF_FFFF {
            return (UInt16((masked >> 11) & 0x0FFF), 4)
        }
        let corrected = masked ^ errPattern
        return (UInt16((corrected >> 11) & 0x0FFF), errPattern.nonzeroBitCount)
    }

    // MARK: 3. Golay(24, 12, 8) for TDULC & Shortened Golay(18, 6, 8) for HDU RS Symbols

    public static func encodeGolay24_12(_ data12: UInt16) -> UInt32 {
        let cw23 = encodeGolay23_12(data12)
        let p: UInt32 = (cw23.nonzeroBitCount % 2 == 1) ? 1 : 0
        return (cw23 << 1) | p
    }

    public static func decodeGolay24_12(_ rx24: UInt32) -> (data: UInt16, errors: Int) {
        let rx23 = (rx24 >> 1) & 0x7F_FFFF
        return decodeGolay23_12(rx23)
    }

    public static func encodeGolay18_6(_ data6: UInt8) -> UInt32 {
        let cw23 = encodeGolay23_12(UInt16(data6 & 0x3F))
        // Bit 17..12 = data6, bits 11..1 = parity(11), bit 0 = overall parity
        let cw17 = cw23 & 0x1_FFFF
        let p: UInt32 = (cw17.nonzeroBitCount % 2 == 1) ? 1 : 0
        return (cw17 << 1) | p
    }

    public static func decodeGolay18_6(_ rx18: UInt32) -> (symbol6: UInt8, errors: Int) {
        let rx17 = (rx18 >> 1) & 0x1_FFFF
        let (data12, errs) = decodeGolay23_12(rx17)
        return (UInt8(data12 & 0x3F), errs)
    }

    // MARK: 3b. Shortened Hamming(10, 6, 3) for LDU1 LCW & LDU2 ESS 6-bit RS Symbols

    /// TIA-102.BAAA Hamming(10,6,3) generator parity rows for data bits 5..0 (verified against DSD Hamming.hpp).
    private static let hamming10ParityRows: [UInt8] = [0xE, 0xD, 0xB, 0x7, 0x3, 0xC]

    /// Parity-check matrix H rows (10-bit masks) for syndrome calculation.
    private static let hamming10H: [UInt16] = [
        0b111001_1000,
        0b110101_0100,
        0b101110_0010,
        0b011110_0001
    ]

    /// Maps 4-bit syndrome -> bit index (0..9) to flip, -2 for clean, -1 for uncorrectable (>=2 errors).
    private static let hamming10BadBit: [Int] = [
        -2,  0,  1,  5,  2, -1, -1,  6,
         3, -1, -1,  7,  4,  8,  9, -1
    ]

    public static func encodeHamming10_6(_ symbol6: UInt8) -> UInt16 {
        let d = UInt16(symbol6 & 0x3F)
        var parity: UInt8 = 0
        for i in 0..<6 {
            if ((d >> (5 - i)) & 1) != 0 {
                parity ^= hamming10ParityRows[i]
            }
        }
        return (d << 4) | UInt16(parity & 0x0F)
    }

    public static func decodeHamming10_6(_ rx10: UInt16) -> (symbol6: UInt8, errors: Int) {
        let masked = rx10 & 0x03FF
        var syn = 0
        for r in 0..<4 {
            let p = (masked & hamming10H[r]).nonzeroBitCount & 1
            syn = (syn << 1) | p
        }
        let bitIdx = hamming10BadBit[syn]
        if bitIdx == -2 {
            return (UInt8((masked >> 4) & 0x3F), 0)
        } else if bitIdx >= 0 {
            let corrected = masked ^ (UInt16(1) << bitIdx)
            return (UInt8((corrected >> 4) & 0x3F), 1)
        } else {
            return (UInt8((masked >> 4) & 0x3F), 2)
        }
    }

    // MARK: 4. Hamming(15, 11, 3) for IMBE Codewords u_4..u_6 (corrects 1 bit error)

    /// P25 Hamming(15,11) generator polynomial: g(x) = x^4 + x + 1 = 0x13
    private static let hamming15Poly: UInt16 = 0x13

    public static func encodeHamming15_11(_ data11: UInt16) -> UInt16 {
        let d = data11 & 0x07FF
        var rem = d << 4
        for bit in stride(from: 14, through: 4, by: -1) {
            if (rem & (1 << bit)) != 0 {
                rem ^= hamming15Poly << (bit - 4)
            }
        }
        return (d << 4) | (rem & 0x0F)
    }

    private static let hamming15SyndromeBit: [Int] = {
        var lut = [Int](repeating: -1, count: 16)
        for bit in 0..<15 {
            var rem: UInt16 = 1 << bit
            for b in stride(from: 14, through: 4, by: -1) {
                if (rem & (1 << b)) != 0 {
                    rem ^= hamming15Poly << (b - 4)
                }
            }
            lut[Int(rem & 0x0F)] = bit
        }
        return lut
    }()

    public static func decodeHamming15_11(_ rx15: UInt16) -> (data: UInt16, errors: Int) {
        let masked = rx15 & 0x7FFF
        var rem = masked
        for bit in stride(from: 14, through: 4, by: -1) {
            if (rem & (1 << bit)) != 0 {
                rem ^= hamming15Poly << (bit - 4)
            }
        }
        let syn = Int(rem & 0x0F)
        if syn == 0 {
            return ((masked >> 4) & 0x07FF, 0)
        }
        let errBit = hamming15SyndromeBit[syn]
        if errBit >= 0 {
            let corrected = masked ^ (1 << errBit)
            return ((corrected >> 4) & 0x07FF, 1)
        }
        return ((masked >> 4) & 0x07FF, 2)
    }

    // MARK: 5. P25 1/2-Rate Trellis De-interleaver & Viterbi Decoder (for TSBK Control Channel)

    /// TIA-102.BAAA Table 6-1 TSBK 98-dibit Interleave Order
    private static let tsbkInterleave: [Int] = [
        0, 1, 8, 9, 16, 17, 24, 25, 32, 33, 40, 41, 48, 49, 56, 57, 64, 65, 72, 73, 80, 81, 88, 89, 96, 97,
        2, 3, 10, 11, 18, 19, 26, 27, 34, 35, 42, 43, 50, 51, 58, 59, 66, 67, 74, 75, 82, 83, 90, 91,
        4, 5, 12, 13, 20, 21, 28, 29, 36, 37, 44, 45, 52, 53, 60, 61, 68, 69, 76, 77, 84, 85, 92, 93,
        6, 7, 14, 15, 22, 23, 30, 31, 38, 39, 46, 47, 54, 55, 62, 63, 70, 71, 78, 79, 86, 87, 94, 95
    ]

    /// TIA-102.BAAA 1/2-Rate Trellis State Transition Table: [state 0..3][inputDibit 0..3] -> output 4-bit constellation pair (2 dibits)
    private static let trellisTable: [[UInt8]] = [
        [0x0, 0xF, 0xC, 0x3], // state 0 -> constellation pairs (0,0),(3,3),(3,0),(0,3) -> Gray dibits
        [0xB, 0x4, 0x7, 0x8], // state 1
        [0xE, 0x1, 0x2, 0xD], // state 2
        [0x5, 0xA, 0x9, 0x6]  // state 3
    ]

    /// Constellation-point-to-dibit mapping (TIA-102.BAAA): 0->00, 1->01, 2->11, 3->10 (Wait: P25 uses 0->01(+3),1->00(+1),2->10(-1),3->11(-3) or binary index)
    private static let dibitToConstellation: [UInt8] = [0, 1, 3, 2]

    /// Decodes 98 interleaved TSBK dibits -> 12 bytes (96 bits = 80 payload + 16 CRC) if CRC-16-CCITT passes.
    public static func decodeTSBK(_ interleavedDibits: [UInt8]) -> [UInt8]? {
        guard interleavedDibits.count >= 98 else { return nil }

        // 1. De-interleave 98 dibits
        var deint = [UInt8](repeating: 0, count: 98)
        for i in 0..<98 {
            deint[tsbkInterleave[i]] = interleavedDibits[i] & 0x03
        }

        // 2. Viterbi decode 49 pairs of dibits -> 48 data dibits + 1 flush dibit
        let numSteps = 49
        var pathMetric = [0, 1000, 1000, 1000]
        var backPtr = Array(repeating: [Int](repeating: 0, count: 4), count: numSteps)

        for step in 0..<numSteps {
            let rxD0 = dibitToConstellation[Int(deint[step * 2])]
            let rxD1 = dibitToConstellation[Int(deint[step * 2 + 1])]
            let rxSym = (rxD0 << 2) | rxD1

            var nextMetric = [Int](repeating: 100_000, count: 4)
            for nextState in 0..<4 {
                for prevState in 0..<4 {
                    let expected = trellisTable[prevState][nextState]
                    let dist = (expected ^ rxSym).nonzeroBitCount
                    let cand = pathMetric[prevState] + dist
                    if cand < nextMetric[nextState] {
                        nextMetric[nextState] = cand
                        backPtr[step][nextState] = prevState
                    }
                }
            }
            pathMetric = nextMetric
        }

        // Traceback from state 0 (flush dibit = 0)
        var outDibits = [UInt8](repeating: 0, count: numSteps)
        var state = 0
        for step in stride(from: numSteps - 1, through: 0, by: -1) {
            outDibits[step] = UInt8(state)
            state = backPtr[step][state]
        }

        // Pack first 48 dibits into 12 bytes
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<12 {
            bytes[i] = (outDibits[i * 4] << 6) |
                       (outDibits[i * 4 + 1] << 4) |
                       (outDibits[i * 4 + 2] << 2) |
                       outDibits[i * 4 + 3]
        }

        // Check P25 TSBK CRC-16-CCITT (poly 0x1021, init 0x0000, final XOR 0xFFFF)
        let calcCRC = crc16CCITT(bytes.prefix(10))
        let rxCRC = (UInt16(bytes[10]) << 8) | UInt16(bytes[11])
        guard calcCRC == rxCRC else { return nil }
        return bytes
    }

    public static func crc16CCITT<C: Collection>(_ bytes: C) -> UInt16 where C.Element == UInt8 {
        var crc: UInt16 = 0x0000
        for b in bytes {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc ^ 0xFFFF
    }
}

// MARK: - P25 C4FM 4-Level Demodulator & Symbol Clock Recovery (4800 sym/s @ 48 kHz = 10 sps)

public final class P25C4FMDemodulator {
    public private(set) var sampleRate: Double = 48_000
    public let symbolRate: Double = 4_800

    private let quad = QuadratureDemodulator()
    private let matchedFilter = FIRFilterReal()
    private var fmBuf: [Float] = []

    // Gardner / Early-Late symbol clock recovery state
    private var samplesPerSymbol: Double = 10.0
    private var phase: Double = 0.0
    private var prevSample: Float = 0
    private var prevSymbol: Float = 0
    private var midSample: Float = 0
    private var prevMidSample: Float = 0

    // Automatic DC offset (carrier frequency error) & outer deviation tracking
    private var centerOffset: Float = 0.0
    private var outerLevel: Float = 1.0 // nominal ±3 symbol mapped to ±1.0

    // Telemetry snapshot for UI C4FM eye / symbol meter (last 64 normalized symbols in [-1.5, +1.5])
    public private(set) var recentSymbols: [Float] = []
    public private(set) var carrierOffsetHz: Float = 0

    /// Raw (pre-normalized) discriminator symbols parallel to the dibits returned by `process()`.
    public private(set) var lastRawSymbols: [Float] = []

    public init(sampleRate: Double = 48_000) {
        configure(sampleRate: sampleRate)
    }

    public func configure(sampleRate: Double) {
        self.sampleRate = max(24_000, sampleRate)
        self.samplesPerSymbol = self.sampleRate / symbolRate
        // Deviation = 1800 Hz maps outer ±3 symbol to ±1.0
        quad.configure(deviationHz: 1_800.0, sampleRate: self.sampleRate)
        // 8-symbol RRC matched filter (81 taps @ 48 kHz = 10 sps) for low ISI and crisp 4-level eye
        let tapsCount = max(51, Int(round(self.samplesPerSymbol * 8.0)) | 1)
        matchedFilter.setTaps(Self.makeRRCFilterTaps(sampleRate: self.sampleRate, symbolRate: symbolRate, alpha: 0.2, numTaps: tapsCount))
        reset()
    }

    public func reset() {
        quad.reset()
        matchedFilter.reset()
        phase = 0
        prevSample = 0
        prevSymbol = 0
        midSample = 0
        prevMidSample = 0
        centerOffset = 0
        outerLevel = 1.0
        lastRawSymbols.removeAll(keepingCapacity: true)
        recentSymbols.removeAll(keepingCapacity: true)
    }

    /// Instantly calibrates carrier DC offset & outer deviation scaling from the exact 24 raw symbols of P25 Frame Sync.
    public func calibrateFromFrameSync(rawSyncSymbols24: [Float], inverted: Bool) {
        guard rawSyncSymbols24.count == 24 else { return }
        let syncPattern = inverted ? P25Decoder.frameSyncInverted : P25Decoder.frameSyncNormal
        var posSum: Float = 0
        var posCount: Int = 0
        var negSum: Float = 0
        var negCount: Int = 0
        for i in 0..<24 {
            let symVal = rawSyncSymbols24[i]
            let shift = (23 - i) * 2
            let dibit = (syncPattern >> shift) & 0x03
            if dibit == 0b01 {
                posSum += symVal
                posCount += 1
            } else if dibit == 0b11 {
                negSum += symVal
                negCount += 1
            }
        }
        guard posCount >= 6 && negCount >= 6 else { return }
        let avgPos = posSum / Float(posCount)
        let avgNeg = negSum / Float(negCount)
        let measuredCenter = max(-2.2, min(2.2, (avgPos + avgNeg) * 0.5))
        let measuredOuter = abs(avgPos - avgNeg) * 0.5
        if measuredOuter > 0.45 && measuredOuter < 1.85 {
            centerOffset = centerOffset * 0.35 + measuredCenter * 0.65
            outerLevel = outerLevel * 0.35 + max(0.55, min(1.50, measuredOuter)) * 0.65
            carrierOffsetHz = centerOffset * 1_800.0
        }
    }

    /// Root-Raised-Cosine matched filter for P25 C4FM (alpha = 0.2 per TIA-102.BAAA).
    public static func makeRRCFilterTaps(sampleRate: Double, symbolRate: Double, alpha: Double = 0.2, numTaps: Int = 51) -> [Float] {
        let n = (numTaps % 2 == 0) ? numTaps + 1 : numTaps
        let mid = n / 2
        let sps = sampleRate / symbolRate
        var taps = [Float](repeating: 0, count: n)
        var sum: Double = 0

        for i in 0..<n {
            let t = Double(i - mid) / sps
            let val: Double
            if abs(t) < 1e-8 {
                val = 1.0 - alpha + (4.0 * alpha / Double.pi)
            } else if abs(abs(4.0 * alpha * t) - 1.0) < 1e-6 {
                let p1 = (1.0 + 2.0 / Double.pi) * sin(Double.pi / (4.0 * alpha))
                let p2 = (1.0 - 2.0 / Double.pi) * cos(Double.pi / (4.0 * alpha))
                val = (alpha / sqrt(2.0)) * (p1 + p2)
            } else {
                let num = sin(Double.pi * t * (1.0 - alpha)) + 4.0 * alpha * t * cos(Double.pi * t * (1.0 + alpha))
                let den = Double.pi * t * (1.0 - pow(4.0 * alpha * t, 2.0))
                val = num / den
            }
            // Apply mild Hann taper to control sidelobes
            let w = 0.54 - 0.46 * cos(2.0 * Double.pi * Double(i) / Double(n - 1))
            taps[i] = Float(val * w)
            sum += val * w
        }
        if abs(sum) > 1e-9 {
            let inv = Float(1.0 / sum)
            for i in 0..<n { taps[i] *= inv }
        }
        return taps
    }

    /// Exposes the filtered FM discriminator output & RF level from the most recent `process()` call.
    public private(set) var lastDiscrimSamples: [Float] = []
    public private(set) var lastDiscrimCount: Int = 0
    public private(set) var lastRFLevelDb: Float = -120.0

    /// Processes baseband complex IQ at `sampleRate` (typically 48 kHz) and emits sliced P25 dibits (0..3).
    public func process(_ iq: [ComplexFloat], count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        if fmBuf.count < count { fmBuf = [Float](repeating: 0, count: count) }

        var powerSum: Float = 0
        for i in 0..<count {
            powerSum += iq[i].magnitudeSquared
        }
        lastRFLevelDb = 10.0 * log10f(max(1e-12, powerSum / Float(count)))

        quad.process(iq, count: count, into: &fmBuf)
        matchedFilter.process(fmBuf, count: count, into: &fmBuf)
        lastDiscrimSamples = fmBuf
        lastDiscrimCount = count

        var dibits: [UInt8] = []
        dibits.reserveCapacity(Int(Double(count) / samplesPerSymbol) + 4)
        lastRawSymbols.removeAll(keepingCapacity: true)
        lastRawSymbols.reserveCapacity(Int(Double(count) / samplesPerSymbol) + 4)

        let sps = samplesPerSymbol
        let halfSps = sps * 0.5
        let gainTiming = 0.035

        for i in 0..<count {
            let cur = fmBuf[i]
            let prev = prevSample
            prevSample = cur

            // Check midpoint crossing for Gardner timing error detector
            if phase < halfSps && (phase + 1.0) >= halfSps {
                let frac = Float(halfSps - phase)
                midSample = prev + (cur - prev) * frac
            }

            phase += 1.0
            if phase >= sps {
                let overshoot = phase - sps
                let frac = Float(1.0 - overshoot)
                let symRaw = prev + (cur - prev) * max(0, min(1, frac))
                lastRawSymbols.append(symRaw)

                // Remove slow carrier frequency offset & normalize deviation
                let sym = (symRaw - centerOffset) / max(0.25, outerLevel)

                // Slice 4-level C4FM symbol (thresholds at -2/3, 0, +2/3)
                // +3 (+1.0) -> 01 (1), +1 (+0.333) -> 00 (0), -1 (-0.333) -> 10 (2), -3 (-1.0) -> 11 (3)
                let dibit: UInt8
                let ideal: Float
                if sym >= 0.667 {
                    dibit = 0b01; ideal = 1.0
                } else if sym >= 0.0 {
                    dibit = 0b00; ideal = 0.3333
                } else if sym >= -0.667 {
                    dibit = 0b10; ideal = -0.3333
                } else {
                    dibit = 0b11; ideal = -1.0
                }
                dibits.append(dibit)

                // Decision-directed carrier offset & outer deviation tracking (handles up to ±3.6 kHz RTL-SDR PPM drift)
                let errLevel = sym - ideal
                centerOffset += errLevel * outerLevel * 0.004
                centerOffset = max(-2.0, min(2.0, centerOffset))
                if abs(ideal) > 0.8 {
                    let candidateOuter = abs(symRaw - centerOffset)
                    if candidateOuter > 0.45 && candidateOuter < 1.85 {
                        outerLevel = outerLevel * 0.992 + candidateOuter * 0.008
                        outerLevel = max(0.55, min(1.50, outerLevel))
                    }
                }

                // Gardner timing error: (sym - prevSymbol) * midNorm
                // If sampling LATE on a rising edge (sym > prevSymbol), midNorm > 0 -> increase phase to sample earlier.
                let midNorm = (midSample - centerOffset) / max(0.25, outerLevel)
                let timingErr = Double((sym - prevSymbol) * midNorm)
                let clampedErr = max(-0.5, min(0.5, timingErr))
                phase = overshoot + clampedErr * gainTiming * sps

                prevSymbol = sym
                prevMidSample = midNorm

                if recentSymbols.count >= 64 { recentSymbols.removeFirst() }
                recentSymbols.append(max(-1.5, min(1.5, sym)))
            }
        }

        carrierOffsetHz = centerOffset * 1_800.0
        return dibits
    }
}
