import Foundation
import Network

// MARK: - Frequency Manager Data Model (SDR++ misc_modules/frequency_manager)

public struct FrequencyBookmark: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var frequency: Double
    public var bandwidth: Double
    public var mode: DemodMode

    public init(id: UUID = UUID(), name: String, frequency: Double, bandwidth: Double, mode: DemodMode) {
        self.id = id
        self.name = name
        self.frequency = frequency
        self.bandwidth = bandwidth
        self.mode = mode
    }
}

public struct BookmarkList: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var showOnWaterfall: Bool = true
    public var bookmarks: [FrequencyBookmark] = []

    public init(id: UUID = UUID(), name: String, showOnWaterfall: Bool = true, bookmarks: [FrequencyBookmark] = []) {
        self.id = id
        self.name = name
        self.showOnWaterfall = showOnWaterfall
        self.bookmarks = bookmarks
    }

    public static let defaultDemoList = BookmarkList(
        name: "Demo Signals",
        showOnWaterfall: true,
        bookmarks: [
            FrequencyBookmark(name: "FM Stereo 99.5", frequency: 99_500_000, bandwidth: 200_000, mode: .wfm),
            FrequencyBookmark(name: "AM Test 99.9", frequency: 99_900_000, bandwidth: 10_000, mode: .am),
            FrequencyBookmark(name: "CW Beacon", frequency: 100_050_000, bandwidth: 500, mode: .cw),
            FrequencyBookmark(name: "USB Test", frequency: 100_150_000, bandwidth: 2_800, mode: .usb),
            FrequencyBookmark(name: "FM Mono 100.3", frequency: 100_300_000, bandwidth: 180_000, mode: .wfm),
            FrequencyBookmark(name: "NFM Repeater (100Hz PL)", frequency: 100_700_000, bandwidth: 12_500, mode: .nfm),
            FrequencyBookmark(name: "P25 Phase 1 (NAC 293)", frequency: 100_850_000, bandwidth: 12_500, mode: .p25)
        ]
    )
}

// MARK: - RigCtl Hamlib TCP Server (SDR++ misc_modules/rigctl_server)

public protocol RigCtlDelegate: AnyObject {
    func rigctlGetFrequency() -> Double
    func rigctlSetFrequency(_ freqHz: Double)
    func rigctlGetModeAndBandwidth() -> (mode: DemodMode, bandwidth: Double)
    func rigctlSetMode(_ mode: DemodMode, bandwidth: Double?)
    func rigctlStartRecorder()
    func rigctlStopRecorder()
    func rigctlSetPlayState(_ playing: Bool)
}

public final class RigCtlServer: @unchecked Sendable {
    public enum Status: String, Sendable {
        case idle = "Idle"
        case listening = "Listening"
        case connected = "Connected"
    }

    public weak var delegate: RigCtlDelegate?
    public var tuningEnabled: Bool = true
    public var recordingEnabled: Bool = false
    public private(set) var status: Status = .idle
    public var onStatusChange: ((Status) -> Void)?

    private var listener: NWListener?
    private var activeClient: NWConnection?
    private let queue = DispatchQueue(label: "SDRPlusPlus.RigCtlServer")
    private var commandBuffer = ""

    public init() {}

    public func start(port: UInt16 = 4532) throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "RigCtlServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
        }
        let listener = try NWListener(using: .tcp, on: nwPort)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.setStatus(.listening)
            case .failed, .cancelled:
                self.setStatus(.idle)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptClient(conn)
        }
        listener.start(queue: queue)
    }

    public func stop() {
        activeClient?.cancel()
        activeClient = nil
        listener?.cancel()
        listener = nil
        setStatus(.idle)
    }

    private func setStatus(_ newStatus: Status) {
        status = newStatus
        onStatusChange?(newStatus)
    }

    private func acceptClient(_ conn: NWConnection) {
        activeClient?.cancel()
        activeClient = conn
        commandBuffer = ""
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.setStatus(.connected)
                self.receiveLoop(conn)
            case .failed, .cancelled:
                if self.activeClient === conn {
                    self.activeClient = nil
                    self.setStatus(self.listener != nil ? .listening : .idle)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, let text = String(data: data, encoding: .utf8) {
                self.commandBuffer.append(text)
                while let nl = self.commandBuffer.firstIndex(of: "\n") {
                    let line = String(self.commandBuffer[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.commandBuffer.removeSubrange(...nl)
                    if !line.isEmpty {
                        let response = self.handleCommand(line)
                        if !response.isEmpty, let outData = response.data(using: .utf8) {
                            conn.send(content: outData, completion: .idempotent)
                        }
                        if line == "q" || line == "\\quit" {
                            conn.cancel()
                            return
                        }
                    }
                }
            }
            if error == nil && !isComplete {
                self.receiveLoop(conn)
            } else {
                conn.cancel()
            }
        }
    }

    /// Processes a single Hamlib rigctld command line (also directly unit-testable!).
    public func handleCommand(_ cmd: String) -> String {
        let parts = cmd.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let op = parts.first else { return "" }

        switch op {
        case "F", "\\set_freq":
            guard parts.count == 2, let freq = Double(parts[1]) else { return "RPRT 1\n" }
            if tuningEnabled { delegate?.rigctlSetFrequency(freq) }
            return "RPRT 0\n"

        case "f", "\\get_freq":
            let freq = delegate?.rigctlGetFrequency() ?? 100_000_000
            return "\(UInt64(max(0, freq.rounded())))\n"

        case "M", "\\set_mode":
            if parts.count >= 2 && parts[1] == "?" {
                return "FM WFM AM DSB USB CW LSB RAW\n"
            }
            guard parts.count == 3, let mode = DemodMode.fromRigctl(parts[1]), let bw = Double(parts[2]) else {
                return "RPRT 1\n"
            }
            if tuningEnabled {
                delegate?.rigctlSetMode(mode, bandwidth: bw > 0 ? bw : nil)
            }
            return "RPRT 0\n"

        case "m", "\\get_mode":
            let info = delegate?.rigctlGetModeAndBandwidth() ?? (.wfm, 200_000)
            return "\(info.mode.rigctlName)\n\(Int(info.bandwidth.rounded()))\n"

        case "V", "\\set_vfo":
            guard parts.count == 2 else { return "RPRT 1\n" }
            if parts[1] == "?" { return "VFO\n" }
            return parts[1] == "VFO" ? "RPRT 0\n" : "RPRT 1\n"

        case "v", "\\get_vfo":
            return "VFO\n"

        case "\\chk_vfo":
            return "CHKVFO 0\n"

        case "s":
            return "0\nVFOA\n"

        case "S":
            return "RPRT 0\n"

        case "AOS", "\\recorder_start":
            if recordingEnabled { delegate?.rigctlStartRecorder() }
            return "RPRT 0\n"

        case "LOS", "\\recorder_stop":
            if recordingEnabled { delegate?.rigctlStopRecorder() }
            return "RPRT 0\n"

        case "\\start":
            delegate?.rigctlSetPlayState(true)
            return "RPRT 0\n"

        case "\\stop":
            delegate?.rigctlSetPlayState(false)
            return "RPRT 0\n"

        case "\\get_powerstat":
            return "1\n"

        case "\\dump_state":
            return """
            0
            2
            1
            0.000000 10000000000.000000 0x2ef -1 -1 0x1 0x0
            0 0 0 0 0 0 0
            0 0 0 0 0 0 0
            0xef 1
            0xef 0
            0 0
            0x82 500
            0x82 200
            0x82 2000
            0x221 10000
            0x221 5000
            0x221 20000
            0x0c 2700
            0x0c 1400
            0x0c 3900
            0x40 160000
            0x40 120000
            0x40 200000
            0 0
            0
            0
            0
            0
            0
            0
            0
            0
            0x40000020
            0x20
            0
            0\n
            """

        case "q", "\\quit":
            return ""

        default:
            return "RPRT 1\n"
        }
    }
}

// MARK: - Persistent App Configuration (~/Library/Application Support/SDRPlusPlus/)

public struct SDRAppConfiguration: Codable, Sendable {
    public var centerFrequency: Double = 100_000_000
    public var vfoOffset: Double = -500_000 // Starts tuned right on 99.5 MHz Demo FM Stereo!
    public var selectedSource: SDRSourceType = .synthetic
    public var decimation: Int = 1
    public var iqCorrection: Bool = false
    public var invertIQ: Bool = false
    public var offsetMode: String = "None"
    public var manualOffset: Double = 0
    public var namedOffsets: [String: Double] = [:]

    public var fftMin: Float = -110.0
    public var fftMax: Float = -10.0
    public var fftSize: Int = 8192
    public var fftRate: Double = 25.0
    public var fftWindow: FFTWindowType = .nuttall
    public var fftHold: Bool = false
    public var fftHoldSpeed: Int = 60
    public var fftSmoothing: Bool = true
    public var fftSmoothingSpeed: Int = 80
    public var snrSmoothing: Bool = true
    public var snrSmoothingSpeed: Int = 30
    public var showWaterfall: Bool = true
    public var fullWaterfallUpdate: Bool = true
    public var colorMapName: String = "Classic"
    public var themeName: String = "Dark"
    public var bandPlanName: String = "USA"
    public var bandPlanEnabled: Bool = true
    public var bandPlanPosition: BandPlanPosition = .bottom
    public var tuningMode: TuningMode = .normal
    public var showSidebar: Bool = true
    public var fftHeightRatio: Double = 0.44
    public var masterVolume: Float = 0.70

    public var bookmarkDisplayMode: BookmarkDisplayMode = .top
    public var bookmarkLists: [BookmarkList] = [.defaultDemoList]

    public var radioSettings: RadioChannelSettings = RadioChannelSettings()

    public init() {}
}

public enum SDRConfigStore {
    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("SDRPlusPlus", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var recordingsDirectory: URL {
        let dir = appSupportDirectory.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var configFileURL: URL {
        appSupportDirectory.appendingPathComponent("config.json")
    }

    public static func load() -> SDRAppConfiguration {
        guard let data = try? Data(contentsOf: configFileURL),
              let decoded = try? JSONDecoder().decode(SDRAppConfiguration.self, from: data) else {
            return SDRAppConfiguration()
        }
        return decoded
    }

    public static func save(_ config: SDRAppConfiguration) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: configFileURL, options: .atomic)
        }
    }
}
