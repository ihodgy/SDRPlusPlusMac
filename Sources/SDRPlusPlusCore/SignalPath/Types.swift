import Foundation
import simd

// MARK: - Core Signal Types

public struct ComplexFloat: Equatable, Sendable {
    public var re: Float
    public var im: Float

    @inlinable
    public init(_ re: Float = 0, _ im: Float = 0) {
        self.re = re
        self.im = im
    }

    @inlinable
    public var magnitudeSquared: Float { re * re + im * im }

    @inlinable
    public var magnitude: Float { sqrtf(re * re + im * im) }

    @inlinable
    public var phase: Float { atan2f(im, re) }

    @inlinable
    public var conjugate: ComplexFloat { ComplexFloat(re, -im) }

    @inlinable
    public static func + (lhs: ComplexFloat, rhs: ComplexFloat) -> ComplexFloat {
        ComplexFloat(lhs.re + rhs.re, lhs.im + rhs.im)
    }

    @inlinable
    public static func - (lhs: ComplexFloat, rhs: ComplexFloat) -> ComplexFloat {
        ComplexFloat(lhs.re - rhs.re, lhs.im - rhs.im)
    }

    @inlinable
    public static func * (lhs: ComplexFloat, rhs: ComplexFloat) -> ComplexFloat {
        ComplexFloat(lhs.re * rhs.re - lhs.im * rhs.im,
                     lhs.re * rhs.im + lhs.im * rhs.re)
    }

    @inlinable
    public static func * (lhs: ComplexFloat, rhs: Float) -> ComplexFloat {
        ComplexFloat(lhs.re * rhs, lhs.im * rhs)
    }
}

public struct StereoSample: Equatable, Sendable {
    public var l: Float
    public var r: Float

    @inlinable
    public init(_ l: Float = 0, _ r: Float = 0) {
        self.l = l
        self.r = r
    }
}

// MARK: - SDR++ Enums

public enum DemodMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case nfm = 0
    case wfm = 1
    case am  = 2
    case dsb = 3
    case usb = 4
    case cw  = 5
    case lsb = 6
    case raw = 7
    case p25 = 8

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .nfm: return "NFM"
        case .wfm: return "WFM"
        case .am:  return "AM"
        case .dsb: return "DSB"
        case .usb: return "USB"
        case .cw:  return "CW"
        case .lsb: return "LSB"
        case .raw: return "RAW"
        case .p25: return "P25"
        }
    }

    public var rigctlName: String {
        switch self {
        case .nfm: return "FM"
        case .wfm: return "WFM"
        case .am:  return "AM"
        case .dsb: return "DSB"
        case .usb: return "USB"
        case .cw:  return "CW"
        case .lsb: return "LSB"
        case .raw: return "RAW"
        case .p25: return "PKTFM"
        }
    }

    public static func fromRigctl(_ name: String) -> DemodMode? {
        switch name.uppercased() {
        case "FM", "NFM": return .nfm
        case "WFM": return .wfm
        case "AM": return .am
        case "DSB": return .dsb
        case "USB": return .usb
        case "CW": return .cw
        case "LSB": return .lsb
        case "RAW": return .raw
        case "P25", "PKTFM": return .p25
        default: return nil
        }
    }

    public var defaultBandwidth: Double {
        switch self {
        case .nfm: return 12_500
        case .wfm: return 200_000
        case .am:  return 10_000
        case .dsb: return 10_000
        case .usb: return 2_800
        case .cw:  return 500
        case .lsb: return 2_800
        case .raw: return 48_000
        case .p25: return 12_500
        }
    }

    public var minBandwidth: Double {
        switch self {
        case .nfm: return 1_000
        case .wfm: return 50_000
        case .am:  return 1_000
        case .dsb: return 1_000
        case .usb: return 500
        case .cw:  return 100
        case .lsb: return 500
        case .raw: return 1_000
        case .p25: return 6_250
        }
    }

    public var maxBandwidth: Double {
        switch self {
        case .nfm: return 50_000
        case .wfm: return 250_000
        case .am:  return 50_000
        case .dsb: return 50_000
        case .usb: return 16_000
        case .cw:  return 4_000
        case .lsb: return 16_000
        case .raw: return 250_000
        case .p25: return 25_000
        }
    }

    public var defaultSnapInterval: Double {
        switch self {
        case .nfm: return 2_500
        case .wfm: return 100_000
        case .am:  return 1_000
        case .dsb: return 1_000
        case .usb: return 100
        case .cw:  return 100
        case .lsb: return 100
        case .raw: return 1_000
        case .p25: return 6_250
        }
    }

    public var vfoReference: VFOReference {
        switch self {
        case .usb: return .lower
        case .lsb: return .upper
        default: return .center
        }
    }
}

public enum VFOReference: Int, Codable, Sendable {
    case lower = 0
    case center = 1
    case upper = 2
}

public enum TuningMode: Int, Codable, Sendable {
    case normal = 0
    case center = 1
}

public enum FFTWindowType: Int, CaseIterable, Codable, Identifiable, Sendable {
    case rectangular = 0
    case blackman = 1
    case nuttall = 2

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .rectangular: return "Rectangular"
        case .blackman: return "Blackman"
        case .nuttall: return "Nuttall"
        }
    }
}

public enum DeemphasisMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case none = 0
    case us22 = 1
    case us50 = 2
    case us75 = 3

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "None"
        case .us22: return "22µs"
        case .us50: return "50µs"
        case .us75: return "75µs"
        }
    }

    public var tauSeconds: Double? {
        switch self {
        case .none: return nil
        case .us22: return 22e-6
        case .us50: return 50e-6
        case .us75: return 75e-6
        }
    }
}

public enum SquelchMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case off = 0
    case power = 1
    case ctcssMute = 2
    case ctcssDecode = 3

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .power: return "Power"
        case .ctcssMute: return "CTCSS (Mute)"
        case .ctcssDecode: return "CTCSS (Decode Only)"
        }
    }
}

public enum AMAGCMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case carrier = 0
    case audio = 1

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .carrier: return "Carrier"
        case .audio: return "Audio"
        }
    }
}

public enum BandPlanPosition: Int, CaseIterable, Codable, Identifiable, Sendable {
    case bottom = 0
    case top = 1

    public var id: Int { rawValue }
    public var displayName: String { self == .bottom ? "Bottom" : "Top" }
}

public enum BookmarkDisplayMode: Int, CaseIterable, Codable, Identifiable, Sendable {
    case off = 0
    case top = 1
    case bottom = 2

    public var id: Int { rawValue }
    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .top: return "Top"
        case .bottom: return "Bottom"
        }
    }
}

public enum FrequencyFormatter {
    public static func formatHz(_ freq: Double) -> String {
        let absFreq = abs(freq)
        if absFreq >= 1_000_000_000 {
            return String(format: "%.6f GHz", freq / 1_000_000_000)
        } else if absFreq >= 1_000_000 {
            return String(format: "%.6f MHz", freq / 1_000_000)
        } else if absFreq >= 1_000 {
            return String(format: "%.3f kHz", freq / 1_000)
        } else {
            return String(format: "%.0f Hz", freq)
        }
    }

    public static func formatCompactAxis(_ freq: Double) -> String {
        let absFreq = abs(freq)
        if absFreq >= 1_000_000_000 {
            return String(format: "%.4fG", freq / 1_000_000_000)
        } else if absFreq >= 1_000_000 {
            let mhz = freq / 1_000_000
            if abs(mhz.rounded() - mhz) < 1e-4 {
                return String(format: "%.1fM", mhz)
            }
            return String(format: "%.3fM", mhz)
        } else if absFreq >= 1_000 {
            return String(format: "%.1fk", freq / 1_000)
        } else {
            return String(format: "%.0f", freq)
        }
    }

    public static func formatBandwidth(_ bw: Double) -> String {
        if bw >= 1_000_000 {
            return String(format: "%.3f MHz", bw / 1_000_000)
        } else if bw >= 1_000 {
            return String(format: "%.1f kHz", bw / 1_000)
        } else {
            return String(format: "%.0f Hz", bw)
        }
    }

    /// Extracts frequency from SDR++ / HDSDR / SDR# WAV filenames (e.g. "baseband_100000000Hz_...")
    public static func extractFrequencyFromFilename(_ filename: String) -> Double? {
        let pattern = #"(\d+(?:\.\d+)?)\s*(Hz|kHz|MHz|GHz)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(filename.startIndex..., in: filename)
        guard let match = regex.firstMatch(in: filename, options: [], range: range),
              let numRange = Range(match.range(at: 1), in: filename),
              let unitRange = Range(match.range(at: 2), in: filename),
              let value = Double(filename[numRange]) else {
            return nil
        }
        switch filename[unitRange].lowercased() {
        case "ghz": return value * 1e9
        case "mhz": return value * 1e6
        case "khz": return value * 1e3
        default: return value
        }
    }
}
