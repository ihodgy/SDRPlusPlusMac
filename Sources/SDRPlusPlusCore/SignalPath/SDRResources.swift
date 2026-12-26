import Foundation

// MARK: - RGBA Color Helper

public struct RGBAColor: Equatable, Codable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init?(hex: String) {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") { clean.removeFirst() }
        guard clean.count == 6 || clean.count == 8,
              let value = UInt32(clean, radix: 16) else { return nil }
        if clean.count == 6 {
            self.r = UInt8((value >> 16) & 0xFF)
            self.g = UInt8((value >> 8) & 0xFF)
            self.b = UInt8(value & 0xFF)
            self.a = 255
        } else {
            self.r = UInt8((value >> 24) & 0xFF)
            self.g = UInt8((value >> 16) & 0xFF)
            self.b = UInt8((value >> 8) & 0xFF)
            self.a = UInt8(value & 0xFF)
        }
    }

    public var packedRGBA: UInt32 {
        UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16) | (UInt32(a) << 24)
    }

    public var rf: Double { Double(r) / 255.0 }
    public var gf: Double { Double(g) / 255.0 }
    public var bf: Double { Double(b) / 255.0 }
    public var af: Double { Double(a) / 255.0 }
}

// MARK: - Colormaps (from SDR++ root/res/colormaps/*.json)

public struct ColormapDefinition: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let author: String
    public let stops: [RGBAColor]
    /// Pre-interpolated 1024-entry RGBA lookup table for blazing fast waterfall rendering
    public let lut: [UInt32]

    public init(name: String, author: String, stops: [RGBAColor]) {
        self.name = name
        self.author = author
        self.stops = stops
        self.lut = ColormapDefinition.buildLUT(stops: stops, count: 1024)
    }

    private static func buildLUT(stops: [RGBAColor], count: Int) -> [UInt32] {
        guard !stops.isEmpty else {
            return Array(repeating: RGBAColor(r: 0, g: 0, b: 0, a: 255).packedRGBA, count: count)
        }
        if stops.count == 1 {
            return Array(repeating: stops[0].packedRGBA, count: count)
        }
        var table = [UInt32](repeating: 0, count: count)
        let maxIdx = Float(stops.count - 1)
        for i in 0..<count {
            let t = Float(i) / Float(count - 1) * maxIdx
            let low = min(Int(floorf(t)), stops.count - 2)
            let frac = t - Float(low)
            let c0 = stops[low]
            let c1 = stops[low + 1]
            let r = UInt8(clamping: Int(roundf(Float(c0.r) + (Float(c1.r) - Float(c0.r)) * frac)))
            let g = UInt8(clamping: Int(roundf(Float(c0.g) + (Float(c1.g) - Float(c0.g)) * frac)))
            let b = UInt8(clamping: Int(roundf(Float(c0.b) + (Float(c1.b) - Float(c0.b)) * frac)))
            table[i] = RGBAColor(r: r, g: g, b: b, a: 255).packedRGBA
        }
        return table
    }
}

private struct RawColormapJSON: Decodable {
    let name: String
    let author: String
    let map: [String]
}

// MARK: - Band Plans (from SDR++ root/res/bandplans/*.json)

public struct BandEntry: Codable, Identifiable, Sendable {
    public var id: String { "\(name)-\(start)-\(end)" }
    public let name: String
    public let type: String
    public let start: Double
    public let end: Double
}

public struct BandPlan: Codable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let countryName: String
    public let countryCode: String
    public let authorName: String
    public let authorURL: String
    public let bands: [BandEntry]

    enum CodingKeys: String, CodingKey {
        case name
        case countryName = "country_name"
        case countryCode = "country_code"
        case authorName = "author_name"
        case authorURL = "author_url"
        case bands
    }
}

// MARK: - Themes (from SDR++ root/res/themes/*.json)

public struct SDRTheme: Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let author: String
    public let windowBg: RGBAColor
    public let clearColor: RGBAColor
    public let waterfallBg: RGBAColor
    public let fftLine: RGBAColor
    public let fftHold: RGBAColor
    public let accent: RGBAColor
    public let text: RGBAColor
    public let isLight: Bool

    public static let fallbackDark = SDRTheme(
        name: "Dark",
        author: "Ryzerth",
        windowBg: RGBAColor(r: 18, g: 18, b: 20, a: 255),
        clearColor: RGBAColor(r: 17, g: 17, b: 17, a: 255),
        waterfallBg: RGBAColor(r: 0, g: 0, b: 0, a: 255),
        fftLine: RGBAColor(r: 102, g: 229, b: 255, a: 255),
        fftHold: RGBAColor(r: 255, g: 255, b: 0, a: 255),
        accent: RGBAColor(r: 61, g: 132, b: 224, a: 255),
        text: RGBAColor(r: 255, g: 255, b: 255, a: 255),
        isLight: false
    )
}

// MARK: - Resource Repository

public final class SDRResources: @unchecked Sendable {
    public static let shared = SDRResources()

    public let colormaps: [ColormapDefinition]
    public let bandplans: [BandPlan]
    public let themes: [SDRTheme]
    public let bandColors: [String: RGBAColor]

    private init() {
        self.bandColors = [
            "amateur": RGBAColor(hex: "#FF3B30FF")!,
            "aviation": RGBAColor(hex: "#34C759FF")!,
            "broadcast": RGBAColor(hex: "#0A84FFFF")!,
            "marine": RGBAColor(hex: "#32ADE6FF")!,
            "military": RGBAColor(hex: "#FFD60AFF")!,
            "ism": RGBAColor(hex: "#BF5AF2FF")!,
            "satellite": RGBAColor(hex: "#FF9F0AFF")!,
            "pmr": RGBAColor(hex: "#FF375FFF")!
        ]

        self.colormaps = SDRResources.loadColormaps()
        self.bandplans = SDRResources.loadBandPlans()
        self.themes = SDRResources.loadThemes()
    }

    public func colormap(named name: String) -> ColormapDefinition {
        colormaps.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            ?? colormaps.first(where: { $0.name == "Classic" })
            ?? ColormapDefinition(name: "Classic", author: "Youssef Touil", stops: [
                RGBAColor(hex: "#000020")!, RGBAColor(hex: "#1E90FF")!,
                RGBAColor(hex: "#FFFF00")!, RGBAColor(hex: "#FF0000")!
            ])
    }

    public func bandplan(named name: String) -> BandPlan? {
        bandplans.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            ?? bandplans.first(where: { $0.name == "USA" })
            ?? bandplans.first
    }

    public func theme(named name: String) -> SDRTheme {
        themes.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
            ?? themes.first(where: { $0.name == "Dark" })
            ?? .fallbackDark
    }

    public func colorForBandType(_ type: String) -> RGBAColor {
        bandColors[type.lowercased()] ?? RGBAColor(r: 160, g: 160, b: 180, a: 255)
    }

    private static func resourceSubdirectory(_ sub: String) -> URL? {
        // 1. Check macOS .app bundle Contents/Resources first (avoids SwiftPM Bundle.module crash in relocated .app bundles)
        if let resURL = Bundle.main.resourceURL {
            let direct = resURL.appendingPathComponent(sub)
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct
            }
            if let contents = try? FileManager.default.contentsOfDirectory(at: resURL, includingPropertiesForKeys: nil) {
                for item in contents where item.pathExtension == "bundle" {
                    let nested = item.appendingPathComponent(sub)
                    if FileManager.default.fileExists(atPath: nested.path) {
                        return nested
                    }
                    let nestedRes = item.appendingPathComponent("Contents/Resources/\(sub)")
                    if FileManager.default.fileExists(atPath: nestedRes.path) {
                        return nestedRes
                    }
                }
            }
        }
        // 2. Fallback to SwiftPM Bundle.module (used during `swift test` and `swift run`)
        if let url = Bundle.module.url(forResource: sub, withExtension: nil) {
            return url
        }
        return nil
    }

    private static func loadColormaps() -> [ColormapDefinition] {
        guard let dir = resourceSubdirectory("colormaps"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = JSONDecoder()
        var maps: [ColormapDefinition] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let raw = try? decoder.decode(RawColormapJSON.self, from: data) {
                let stops = raw.map.compactMap { RGBAColor(hex: $0) }
                maps.append(ColormapDefinition(name: raw.name, author: raw.author, stops: stops))
            }
        }
        return maps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func loadBandPlans() -> [BandPlan] {
        guard let dir = resourceSubdirectory("bandplans"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = JSONDecoder()
        var plans: [BandPlan] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let plan = try? decoder.decode(BandPlan.self, from: data) {
                plans.append(plan)
            }
        }
        return plans.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func loadThemes() -> [SDRTheme] {
        guard let dir = resourceSubdirectory("themes"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return [.fallbackDark]
        }
        var result: [SDRTheme] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = dict["name"] as? String else { continue }
            let author = dict["author"] as? String ?? "Unknown"
            func col(_ key: String, _ fallback: RGBAColor) -> RGBAColor {
                if let hex = dict[key] as? String, let parsed = RGBAColor(hex: hex) { return parsed }
                return fallback
            }
            let bg = col("WindowBg", SDRTheme.fallbackDark.windowBg)
            let isLight = (Int(bg.r) + Int(bg.g) + Int(bg.b)) / 3 > 140
            result.append(SDRTheme(
                name: name,
                author: author,
                windowBg: bg,
                clearColor: col("ClearColor", SDRTheme.fallbackDark.clearColor),
                waterfallBg: col("WaterfallBackground", SDRTheme.fallbackDark.waterfallBg),
                fftLine: col("PlotLines", SDRTheme.fallbackDark.fftLine),
                fftHold: col("FFTHoldColor", SDRTheme.fallbackDark.fftHold),
                accent: col("SliderGrab", SDRTheme.fallbackDark.accent),
                text: col("Text", SDRTheme.fallbackDark.text),
                isLight: isLight
            ))
        }
        if result.isEmpty { result.append(.fallbackDark) }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
