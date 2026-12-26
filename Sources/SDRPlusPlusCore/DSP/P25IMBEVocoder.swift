import Foundation
import CMBELib

// MARK: - APCO P25 IMBE 7200x4400 Vocoder (TIA-102.BABA via statically-linked ISC mbelib)

public final class P25IMBEVocoder: @unchecked Sendable {
    public private(set) var engineName: String = "Built-in mbelib (TIA-102.BABA)"

    private var ctx: OpaquePointer?

    // 8 kHz -> 48 kHz 6x upsampling state (cubic interpolation + 3.5 kHz anti-image LPF)
    private let upsampleLPF = ButterworthLPF4(cutoffHz: 3_500, sampleRate: 48_000)
    private var upBuf = [Float](repeating: 0, count: 960)
    private var audio8k = [Float](repeating: 0, count: 160)
    private var hist0: Float = 0
    private var hist1: Float = 0
    private var hist2: Float = 0

    public init() {
        ctx = mbe_bridge_create()
    }

    deinit {
        if let ctx { mbe_bridge_destroy(ctx) }
    }

    public func reset() {
        if let ctx { mbe_bridge_reset(ctx) }
        hist0 = 0
        hist1 = 0
        hist2 = 0
        upsampleLPF.reset()
    }

    /// Generates a short smooth 10 ms fade-to-zero tail (480 stereo samples @ 48 kHz) when a call drops.
    public func makeFadeOutTail48k() -> [StereoSample] {
        let tailCount = 480
        var out = [StereoSample](repeating: StereoSample(), count: tailCount)
        let startLevel = hist2
        if abs(startLevel) < 1e-4 {
            reset()
            return []
        }
        for i in 0..<tailCount {
            let t = Float(i) / Float(tailCount)
            let v = startLevel * (1.0 - t) * (1.0 - t)
            out[i] = StereoSample(v, v)
        }
        reset()
        return out
    }

    // MARK: - TIA-102.BABA 144-bit IMBE De-interleaver, PN Descrambler, & FEC

    /// Decodes 144 received IMBE bits (72 dibits) -> 88 payload bits + total corrected errors.
    public static func decodeIMBE144To88(_ dibits72: [UInt8]) -> (bits88: [UInt8], errors: Int, uncorrectable: Bool) {
        guard dibits72.count >= 72 else {
            return ([UInt8](repeating: 0, count: 88), 16, true)
        }
        var out88 = [UInt8](repeating: 0, count: 88)
        var c0Errs: Int32 = 0
        let totalErrs = dibits72.withUnsafeBufferPointer { inPtr -> Int32 in
            out88.withUnsafeMutableBufferPointer { outPtr in
                mbe_bridge_deinterleave_ecc_imbe(inPtr.baseAddress, outPtr.baseAddress, &c0Errs)
            }
        }
        return (out88, Int(totalErrs), totalErrs > 6 || c0Errs > 3)
    }

    /// Encodes 88 IMBE payload bits -> 72 TIA-102.BABA dibits (Golay(23,12), Hamming(15,11),
    /// PN whitening, and TIA-102.BABA iW/iX/iY/iZ interleaving).
    public static func encodeIMBE88To72Dibits(_ bits88: [UInt8]) -> [UInt8] {
        guard bits88.count >= 88 else { return [UInt8](repeating: 0, count: 72) }
        var dibits = [UInt8](repeating: 0, count: 72)
        bits88.withUnsafeBufferPointer { inPtr in
            dibits.withUnsafeMutableBufferPointer { outPtr in
                mbe_bridge_encode_p25_imbe(inPtr.baseAddress, outPtr.baseAddress)
            }
        }
        return dibits
    }

    /// Synthesizes a 20 ms IMBE frame (72 dibits) into 960 stereo audio samples at 48 kHz!
    /// Returns `(stereo48k, bitErrors)`.
    public func decodeFrameToStereo48k(_ dibits72: [UInt8], muted: Bool) -> (samples: [StereoSample], errors: Int) {
        guard dibits72.count >= 72, let ctx else {
            return ([StereoSample](repeating: StereoSample(0, 0), count: 960), 16)
        }

        if muted {
            var c0Errs: Int32 = 0
            let errs = dibits72.withUnsafeBufferPointer { inPtr in
                mbe_bridge_deinterleave_ecc_imbe(inPtr.baseAddress, nil, &c0Errs)
            }
            return ([StereoSample](repeating: StereoSample(0, 0), count: 960), Int(errs))
        }

        var c0Errs: Int32 = 0
        var isMuted: Int32 = 0
        let totalErrs = dibits72.withUnsafeBufferPointer { inPtr -> Int32 in
            audio8k.withUnsafeMutableBufferPointer { outPtr in
                mbe_bridge_decode_p25_imbe(ctx, inPtr.baseAddress, outPtr.baseAddress, &c0Errs, &isMuted, nil)
            }
        }

        // Smooth cubic-Hermite 6x upsampling from 8 kHz (160 samples) -> 48 kHz (960 samples) + 3.5 kHz LPF
        var s0 = hist0
        var s1 = hist1
        var s2 = hist2
        for i in 0..<160 {
            let s3 = audio8k[i]
            let base = i * 6
            let c0 = s1
            let c1 = 0.5 * (s2 - s0)
            let c2 = s0 - 2.5 * s1 + 2.0 * s2 - 0.5 * s3
            let c3 = 0.5 * (s3 - s0) + 1.5 * (s1 - s2)
            for k in 0..<6 {
                let t = Float(k) / 6.0
                upBuf[base + k] = ((c3 * t + c2) * t + c1) * t + c0
            }
            s0 = s1
            s1 = s2
            s2 = s3
        }
        hist0 = s0
        hist1 = s1
        hist2 = s2

        upsampleLPF.processInPlace(&upBuf, count: 960)

        var stereo = [StereoSample](repeating: StereoSample(), count: 960)
        for i in 0..<960 {
            let v = max(-0.95, min(0.95, upBuf[i]))
            stereo[i] = StereoSample(v, v)
        }
        return (stereo, Int(totalErrs))
    }

    /// Helper to encode a standards-compliant TIA-102.BABA voiced test IMBE frame for demo RF & unit tests.
    public static func buildVoicedTestIMBEFrame(fundamentalHz: Double, gainLevel: Int = 44) -> [UInt8] {
        var dibits = [UInt8](repeating: 0, count: 72)
        dibits.withUnsafeMutableBufferPointer { outPtr in
            mbe_bridge_build_test_imbe(fundamentalHz, Int32(gainLevel), outPtr.baseAddress)
        }
        return dibits
    }
}
