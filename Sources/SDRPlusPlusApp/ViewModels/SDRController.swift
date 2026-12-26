import Foundation
import SwiftUI
import CoreGraphics
import AppKit
import SDRPlusPlusCore

/// Represents an active VFO / Radio Decoder instance in the UI.
public struct VFOInstanceModel: Identifiable {
    public let id: String
    public var name: String
    public var offsetHz: Double
    public var color: RGBAColor
    public var settings: RadioChannelSettings
    public var volume: Float
    public var muted: Bool
    public var snrDb: Float = 0
    public var squelchPowerDb: Float = -100
    public var squelchOpen: Bool = true
    public var detectedCTCSSHz: Float? = nil
    public var stereoPilotLocked: Bool = false
}

/// Fast CPU-backed RGBA Waterfall Image Generator supporting SDR++ colormaps & full waterfall re-colorization.
public final class WaterfallBitmapBuffer {
    public let width: Int
    public let height: Int
    private var historyDb: [[Float]]
    private var pixels: [UInt32]
    private var rowCount: Int = 0

    public init(width: Int = 1024, height: Int = 280) {
        self.width = width
        self.height = height
        self.historyDb = Array(repeating: [Float](repeating: -140, count: width), count: height)
        self.pixels = [UInt32](repeating: 0xFF000000, count: width * height)
    }

    public func clear() {
        historyDb = Array(repeating: [Float](repeating: -140, count: width), count: height)
        pixels = [UInt32](repeating: 0xFF000000, count: width * height)
        rowCount = 0
    }

    /// Resamples a slice of FFT bins `[lowRatio...highRatio]` into `width` pixels, pushes to top row, and returns a fresh `CGImage`.
    public func pushLine(bins: [Float],
                         lowRatio: Double,
                         highRatio: Double,
                         minDb: Float,
                         maxDb: Float,
                         lut: [UInt32]) -> CGImage? {
        guard !bins.isEmpty else { return makeImage() }
        let n = bins.count
        let startF = max(0.0, min(1.0, lowRatio)) * Double(n - 1)
        let endF = max(startF, min(1.0, highRatio)) * Double(n - 1)
        let spanF = max(1.0, endF - startF)

        // Shift history down by 1 row
        if height > 1 {
            for r in stride(from: height - 1, through: 1, by: -1) {
                historyDb[r] = historyDb[r - 1]
            }
            // Shift RGBA pixels down by 1 row
            let rowBytes = width * MemoryLayout<UInt32>.size
            pixels.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                memmove(base.advanced(by: rowBytes), base, rowBytes * (height - 1))
            }
        }

        let range = max(1.0, maxDb - minDb)
        let lutMax = Float(lut.count - 1)

        var newRow = [Float](repeating: -140, count: width)
        for x in 0..<width {
            let f0 = startF + (Double(x) / Double(width)) * spanF
            let f1 = startF + (Double(x + 1) / Double(width)) * spanF
            let i0 = max(0, min(n - 1, Int(floor(f0))))
            let i1 = max(i0, min(n - 1, Int(ceil(f1))))
            // Max-hold bin decimation preserves narrow carriers visually just like SDR++!
            var peak: Float = -200
            for idx in i0...i1 {
                let v = bins[idx]
                if v > peak { peak = v }
            }
            newRow[x] = peak
            let norm = max(0.0, min(1.0, (peak - minDb) / range))
            let lutIdx = Int(norm * lutMax)
            pixels[x] = lut[lutIdx]
        }
        historyDb[0] = newRow
        rowCount = min(height, rowCount + 1)
        return makeImage()
    }

    public func rebuildAllColors(minDb: Float, maxDb: Float, lut: [UInt32]) -> CGImage? {
        let range = max(1.0, maxDb - minDb)
        let lutMax = Float(lut.count - 1)
        for y in 0..<height {
            let row = historyDb[y]
            let rowOffset = y * width
            for x in 0..<width {
                let norm = max(0.0, min(1.0, (row[x] - minDb) / range))
                pixels[rowOffset + x] = lut[Int(norm * lutMax)]
            }
        }
        return makeImage()
    }

    public func makeImage() -> CGImage? {
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// Main Observable ViewModel coordinating SDR++ signal path, sources, audio sink, modules, and SwiftUI state.
@MainActor
public final class SDRController: ObservableObject, RigCtlDelegate {
    // MARK: - Playback & Global Tuning State
    @Published public var isPlaying: Bool = false
    @Published public var showSidebar: Bool = true
    @Published public var showCredits: Bool = false
    @Published public var tuningMode: TuningMode = .normal
    @Published public var centerFrequency: Double = 100_000_000
    @Published public var effectiveSampleRate: Double = 2_048_000
    @Published public var viewBandwidth: Double = 2_048_000
    @Published public var viewOffset: Double = 0
    @Published public var zoomSlider: Double = 1.0 // 1.0 = full bandwidth, 0.0 = zoomed in

    // MARK: - Spectrum & Waterfall Display State
    @Published public var fftBins: [Float] = []
    @Published public var fftHoldBins: [Float] = []
    @Published public var waterfallImage: CGImage?
    @Published public var fftMin: Float = -110.0
    @Published public var fftMax: Float = -10.0
    @Published public var fftSize: Int = 8192
    @Published public var fftRate: Double = 25.0
    @Published public var fftWindow: FFTWindowType = .nuttall
    @Published public var fftHold: Bool = false
    @Published public var fftHoldSpeed: Int = 60
    @Published public var fftSmoothing: Bool = true
    @Published public var fftSmoothingSpeed: Int = 80
    @Published public var snrSmoothing: Bool = true
    @Published public var snrSmoothingSpeed: Int = 30
    @Published public var showWaterfall: Bool = true
    @Published public var fullWaterfallUpdate: Bool = true
    @Published public var fftHeightRatio: Double = 0.44
    @Published public var selectedColorMapName: String = "Classic"
    @Published public var selectedThemeName: String = "Dark"
    @Published public var selectedBandPlanName: String = "USA"
    @Published public var bandPlanEnabled: Bool = true
    @Published public var bandPlanPosition: BandPlanPosition = .bottom

    // MARK: - Source State
    @Published public var selectedSourceType: SDRSourceType = .synthetic
    @Published public var sourceStatus: String = "Ready (Simulated RF Environment)"
    @Published public var sourceError: String? = nil
    @Published public var decimation: Int = 1
    @Published public var iqCorrection: Bool = false
    @Published public var invertIQ: Bool = false
    @Published public var offsetMode: String = "None"
    @Published public var manualOffset: Double = 0
    @Published public var namedOffsets: [String: Double] = [:]

    // Source-specific controls
    @Published public var syntheticSampleRate: Double = 2_048_000
    @Published public var syntheticNoiseFloorDb: Float = -82.0

    @Published public var wavFilePath: String = ""
    @Published public var wavFloat32Mode: Bool = false
    @Published public var wavLoopPlayback: Bool = true

    @Published public var rtlTCPHost: String = "127.0.0.1"
    @Published public var rtlTCPPort: Int = 1234
    @Published public var rtlTCPSampleRate: Double = 2_400_000
    @Published public var rtlTCPManualGain: Bool = false
    @Published public var rtlTCPGainDb: Double = 20.0
    @Published public var rtlTCPPPM: Int = 0
    @Published public var rtlTCPAGC: Bool = false
    @Published public var rtlTCPDirectSampling: Int = 0
    @Published public var rtlTCPOffsetTuning: Bool = false
    @Published public var rtlTCPBiasTee: Bool = false

    @Published public var rtlUSBDevices: [RTLSDRDeviceInfo] = []
    @Published public var rtlUSBLibraryAvailable: Bool = false
    @Published public var rtlUSBSelectedIndex: UInt32 = 0
    @Published public var rtlUSBSampleRate: Double = 2_400_000
    @Published public var rtlUSBManualGain: Bool = false
    @Published public var rtlUSBGainDb: Double = 20.0
    @Published public var rtlUSBPPM: Int = 0
    @Published public var rtlUSBAGC: Bool = false
    @Published public var rtlUSBBiasTee: Bool = false

    @Published public var netHost: String = "127.0.0.1"
    @Published public var netPort: Int = 7355
    @Published public var netSampleRate: Double = 1_024_000
    @Published public var netProtocol: NetworkIQProtocol = .udp
    @Published public var netFormat: NetworkIQFormat = .int16

    // MARK: - VFO / Radio State
    @Published public var vfos: [VFOInstanceModel] = []
    @Published public var selectedVFOID: String = "Radio"

    // MARK: - Audio Sink State
    @Published public var masterVolume: Float = 0.70
    @Published public var masterMuted: Bool = false
    @Published public var audioOutputDevices: [AudioOutputDevice] = []
    @Published public var selectedAudioDeviceName: String = "System Default"
    @Published public var audioPeakL: Float = -90
    @Published public var audioPeakR: Float = -90

    // MARK: - Recorder State
    @Published public var recordingMode: RecordingMode = .audio
    @Published public var recordingSampleFormat: WAVSampleFormat = .int16
    @Published public var recordingStereo: Bool = true
    @Published public var recordingIgnoreSilence: Bool = false
    @Published public var recordingUseUTC: Bool = false
    @Published public var recordingNameTemplate: String = "$t_$f_$h-$m-$s_$d-$M-$y"
    @Published public var recordingDirectory: URL = SDRConfigStore.recordingsDirectory
    @Published public var isRecording: Bool = false
    @Published public var recordingDurationSec: Double = 0
    @Published public var lastRecordedFile: String = ""

    // MARK: - Frequency Manager State
    @Published public var bookmarkLists: [BookmarkList] = [.defaultDemoList]
    @Published public var selectedBookmarkListID: UUID = BookmarkList.defaultDemoList.id
    @Published public var bookmarkDisplayMode: BookmarkDisplayMode = .top

    // MARK: - Scanner State
    @Published public var scannerStartMHz: Double = 99.0
    @Published public var scannerStopMHz: Double = 101.0
    @Published public var scannerIntervalHz: Double = 50_000
    @Published public var scannerPassbandRatio: Double = 50
    @Published public var scannerTuningTimeMs: Int = 250
    @Published public var scannerLingerTimeMs: Int = 1000
    @Published public var scannerThresholdDb: Float = -55.0
    @Published public var scannerRunning: Bool = false
    @Published public var scannerStatus: ScannerStatus = .idle

    // MARK: - RigCtl Server State
    @Published public var rigctlPort: Int = 4532
    @Published public var rigctlTuningEnabled: Bool = true
    @Published public var rigctlRecordingEnabled: Bool = false
    @Published public var rigctlStatus: RigCtlServer.Status = .idle

    // MARK: - P25 Decoder State
    @Published public var p25Telemetry: P25Telemetry = P25Telemetry()
    @Published public var p25NACFilterText: String = ""

    // MARK: - Module Visibility
    @Published public var enabledModules: Set<String> = [
        "Source", "Radio", "P25 Decoder", "Recorder", "Sinks", "Frequency Manager",
        "Scanner", "Rigctl Server", "Band Plan", "Display", "Theme", "VFO Color", "Module Manager"
    ]

    // MARK: - Internal Engine Objects
    public let iqFrontEnd = IQFrontEnd(fftSize: 8192, windowType: .nuttall)
    public let audioSink = CoreAudioSink(sampleRate: 48_000)
    public let wavRecorder = WAVRecorder()
    public let scannerEngine = ScannerEngine()
    public let rigctlServer = RigCtlServer()

    private let syntheticSource = SyntheticRFSource()
    private let wavSource = WAVFileIQSource()
    private let rtlTCPSource = RTLTCPSource()
    private let rtlUSBSource = RTLSDRUSBSource()
    private let networkSource = NetworkIQSource()
    private let audioSource = AudioInputIQSource()

    private final class ScannerBinsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var bins: [Float] = []
        func set(_ newBins: [Float]) {
            lock.lock()
            bins = newBins
            lock.unlock()
        }
        func get() -> [Float] {
            lock.lock()
            defer { lock.unlock() }
            return bins
        }
    }

    private let waterfallBuffer = WaterfallBitmapBuffer(width: 1024, height: 280)
    private var uiTimer: Timer?
    private let scannerBinsBox = ScannerBinsBox()
    private var nextRadioIndex = 2

    public init() {
        loadSavedConfig()
        setupCoreObjects()
        refreshAudioDevices()
        refreshRTLSDRDevices()
        startUITimer()
    }

    deinit {
        syntheticSource.stop()
        wavSource.stop()
        rtlTCPSource.stop()
        rtlUSBSource.stop()
        networkSource.stop()
        audioSource.stop()
        audioSink.stop()
        wavRecorder.stop()
        scannerEngine.stop()
        rigctlServer.stop()
    }

    // MARK: - Computed Helpers

    public var currentTheme: SDRTheme {
        SDRResources.shared.theme(named: selectedThemeName)
    }

    public var currentColormap: ColormapDefinition {
        SDRResources.shared.colormap(named: selectedColorMapName)
    }

    public var currentBandPlan: BandPlan? {
        SDRResources.shared.bandplan(named: selectedBandPlanName)
    }

    public var selectedVFO: VFOInstanceModel? {
        vfos.first(where: { $0.id == selectedVFOID }) ?? vfos.first
    }

    public var selectedVFOIndex: Int? {
        vfos.firstIndex(where: { $0.id == selectedVFOID })
    }

    public var selectedFrequencyHz: Double {
        if let vfo = selectedVFO {
            return centerFrequency + vfo.offsetHz
        }
        return centerFrequency
    }

    public var effectiveOffsetHz: Double {
        if offsetMode == "None" { return 0 }
        if offsetMode == "Manual" { return manualOffset }
        return namedOffsets[offsetMode] ?? 0
    }

    public var activeSource: SDRSource {
        switch selectedSourceType {
        case .synthetic: return syntheticSource
        case .rtlSDR: return rtlUSBSource
        case .rtlTCP: return rtlTCPSource
        case .file: return wavSource
        case .network: return networkSource
        case .audio: return audioSource
        }
    }

    public var visibleBookmarks: [FrequencyBookmark] {
        guard bookmarkDisplayMode != .off else { return [] }
        return bookmarkLists.filter { $0.showOnWaterfall }.flatMap { $0.bookmarks }
    }

    // MARK: - Setup & Wiring

    private func loadSavedConfig() {
        let cfg = SDRConfigStore.load()
        centerFrequency = cfg.centerFrequency
        selectedSourceType = cfg.selectedSource
        decimation = cfg.decimation
        iqCorrection = cfg.iqCorrection
        invertIQ = cfg.invertIQ
        offsetMode = cfg.offsetMode
        manualOffset = cfg.manualOffset
        namedOffsets = cfg.namedOffsets

        fftMin = cfg.fftMin
        fftMax = cfg.fftMax
        fftSize = cfg.fftSize
        fftRate = cfg.fftRate
        fftWindow = cfg.fftWindow
        fftHold = cfg.fftHold
        fftHoldSpeed = cfg.fftHoldSpeed
        fftSmoothing = cfg.fftSmoothing
        fftSmoothingSpeed = cfg.fftSmoothingSpeed
        snrSmoothing = cfg.snrSmoothing
        snrSmoothingSpeed = cfg.snrSmoothingSpeed
        showWaterfall = cfg.showWaterfall
        fullWaterfallUpdate = cfg.fullWaterfallUpdate
        selectedColorMapName = cfg.colorMapName
        selectedThemeName = cfg.themeName
        selectedBandPlanName = cfg.bandPlanName
        bandPlanEnabled = cfg.bandPlanEnabled
        bandPlanPosition = cfg.bandPlanPosition
        tuningMode = cfg.tuningMode
        showSidebar = cfg.showSidebar
        fftHeightRatio = cfg.fftHeightRatio
        masterVolume = cfg.masterVolume
        bookmarkDisplayMode = cfg.bookmarkDisplayMode
        if !cfg.bookmarkLists.isEmpty {
            bookmarkLists = cfg.bookmarkLists
            selectedBookmarkListID = cfg.bookmarkLists[0].id
        }

        // Create primary Radio VFO
        let primaryVFO = VFOInstanceModel(
            id: "Radio",
            name: "Radio",
            offsetHz: cfg.vfoOffset,
            color: RGBAColor(r: 255, g: 255, b: 255, a: 60),
            settings: cfg.radioSettings,
            volume: 0.85,
            muted: false
        )
        vfos = [primaryVFO]
        selectedVFOID = primaryVFO.id
    }

    public func saveConfig() {
        var cfg = SDRAppConfiguration()
        cfg.centerFrequency = centerFrequency
        cfg.vfoOffset = selectedVFO?.offsetHz ?? 0
        cfg.selectedSource = selectedSourceType
        cfg.decimation = decimation
        cfg.iqCorrection = iqCorrection
        cfg.invertIQ = invertIQ
        cfg.offsetMode = offsetMode
        cfg.manualOffset = manualOffset
        cfg.namedOffsets = namedOffsets
        cfg.fftMin = fftMin
        cfg.fftMax = fftMax
        cfg.fftSize = fftSize
        cfg.fftRate = fftRate
        cfg.fftWindow = fftWindow
        cfg.fftHold = fftHold
        cfg.fftHoldSpeed = fftHoldSpeed
        cfg.fftSmoothing = fftSmoothing
        cfg.fftSmoothingSpeed = fftSmoothingSpeed
        cfg.snrSmoothing = snrSmoothing
        cfg.snrSmoothingSpeed = snrSmoothingSpeed
        cfg.showWaterfall = showWaterfall
        cfg.fullWaterfallUpdate = fullWaterfallUpdate
        cfg.colorMapName = selectedColorMapName
        cfg.themeName = selectedThemeName
        cfg.bandPlanName = selectedBandPlanName
        cfg.bandPlanEnabled = bandPlanEnabled
        cfg.bandPlanPosition = bandPlanPosition
        cfg.tuningMode = tuningMode
        cfg.showSidebar = showSidebar
        cfg.fftHeightRatio = fftHeightRatio
        cfg.masterVolume = masterVolume
        cfg.bookmarkDisplayMode = bookmarkDisplayMode
        cfg.bookmarkLists = bookmarkLists
        if let first = vfos.first {
            cfg.radioSettings = first.settings
        }
        SDRConfigStore.save(cfg)
    }

    private func setupCoreObjects() {
        // Register initial VFO channel in DSP engine
        for vfo in vfos {
            let ch = RadioDemodulatorChannel(id: vfo.id, name: vfo.name, color: vfo.color)
            ch.setOffset(vfo.offsetHz)
            ch.applySettings(vfo.settings)
            iqFrontEnd.registerChannel(ch)
            audioSink.registerStream(id: vfo.id, volume: vfo.volume, muted: vfo.muted)
        }

        audioSink.masterVolume = masterVolume
        audioSink.masterMuted = masterMuted

        applyIQFrontEndSettings()
        applyFFTSettings()

        // Wire IQFrontEnd callbacks
        iqFrontEnd.onFFTFrame = { [weak self] bins, holdBins, effSR in
            guard let self else { return }
            self.scannerBinsBox.set(bins)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleIncomingFFT(bins: bins, holdBins: holdBins, effSR: effSR)
            }
        }

        iqFrontEnd.onAudioSamples = { [weak self] channelID, samples in
            guard let self else { return }
            self.audioSink.enqueue(streamID: channelID, samples: samples)
            if self.wavRecorder.isRecording, self.recordingMode == .audio, channelID == self.selectedVFOID {
                self.wavRecorder.writeStereo(samples, stereo: self.recordingStereo, ignoreSilence: self.recordingIgnoreSilence)
            }
        }

        iqFrontEnd.onBasebandIQ = { [weak self] samples, count, _ in
            guard let self else { return }
            if self.wavRecorder.isRecording, self.recordingMode == .baseband {
                self.wavRecorder.writeComplex(samples, count: count)
            }
        }

        // Wire all sources to IQFrontEnd
        let allSources: [SDRSource] = [syntheticSource, wavSource, rtlTCPSource, rtlUSBSource, networkSource, audioSource]
        for src in allSources {
            src.onSamples = { [weak self] samples, count in
                self?.iqFrontEnd.pushIQ(samples, count: count)
            }
            src.onStatusChange = { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.sourceStatus = msg
                }
            }
        }

        // Wire Scanner
        scannerEngine.onTune = { [weak self] freq in
            Task { @MainActor [weak self] in
                self?.tune(to: freq)
            }
        }
        scannerEngine.onQueryMaxLevelInPassband = { [weak self] freq, ratio in
            guard let self else { return -150 }
            return self.queryPeakDb(atFrequency: freq, passbandRatio: ratio)
        }
        scannerEngine.onStatusUpdate = { [weak self] st, _ in
            Task { @MainActor [weak self] in
                self?.scannerStatus = st
            }
        }

        // Wire RigCtl
        rigctlServer.delegate = self
        rigctlServer.onStatusChange = { [weak self] st in
            Task { @MainActor [weak self] in
                self?.rigctlStatus = st
            }
        }

        updateEffectiveSampleRate(activeSource.sampleRate)
    }

    private func startUITimer() {
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.audioPeakL = self.audioSink.peakLevelL
                self.audioPeakR = self.audioSink.peakLevelR
                if self.wavRecorder.isRecording {
                    self.recordingDurationSec = self.wavRecorder.durationSeconds
                }
                // Update VFO diagnostics (CTCSS, squelch, stereo lock, P25 telemetry)
                for idx in self.vfos.indices {
                    let id = self.vfos[idx].id
                    if let ch = self.iqFrontEnd.channel(id: id) {
                        self.vfos[idx].squelchPowerDb = ch.currentSquelchPowerDb
                        self.vfos[idx].squelchOpen = ch.squelchOpen
                        self.vfos[idx].detectedCTCSSHz = ch.detectedCTCSSToneHz
                        self.vfos[idx].stereoPilotLocked = ch.stereoPilotLocked
                        if id == self.selectedVFOID {
                            self.p25Telemetry = ch.p25Decoder.snapshotTelemetry()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Playback Control

    public func togglePlay() {
        setPlayState(!isPlaying)
    }

    public func setPlayState(_ play: Bool) {
        if play == isPlaying { return }
        sourceError = nil
        if play {
            configureSelectedSourceBeforeStart()
            do {
                try audioSink.start()
                try activeSource.start()
                activeSource.tune(frequencyHz: centerFrequency + effectiveOffsetHz)
                updateEffectiveSampleRate(activeSource.sampleRate)
                isPlaying = true
            } catch {
                sourceError = error.localizedDescription
                isPlaying = false
            }
        } else {
            activeSource.stop()
            audioSink.stop()
            iqFrontEnd.reset()
            isPlaying = false
            if isRecording { stopRecording() }
            if scannerRunning { stopScanner() }
        }
    }

    public func selectSource(_ type: SDRSourceType) {
        guard !isPlaying else { return }
        selectedSourceType = type
        sourceError = nil
        sourceStatus = activeSource.statusMessage
        updateEffectiveSampleRate(activeSource.sampleRate)
        saveConfig()
    }

    private func configureSelectedSourceBeforeStart() {
        switch selectedSourceType {
        case .synthetic:
            syntheticSource.setSampleRate(syntheticSampleRate)
            syntheticSource.noiseFloorDb = syntheticNoiseFloorDb
        case .file:
            wavSource.float32Mode = wavFloat32Mode
            wavSource.loopPlayback = wavLoopPlayback
        case .rtlTCP:
            rtlTCPSource.host = rtlTCPHost
            rtlTCPSource.port = UInt16(clamping: rtlTCPPort)
            rtlTCPSource.sampleRate = rtlTCPSampleRate
            rtlTCPSource.gainModeManual = rtlTCPManualGain
            rtlTCPSource.gainTenthDb = Int((rtlTCPGainDb * 10.0).rounded())
            rtlTCPSource.ppmCorrection = rtlTCPPPM
            rtlTCPSource.rtlAGC = rtlTCPAGC
            rtlTCPSource.directSampling = rtlTCPDirectSampling
            rtlTCPSource.offsetTuning = rtlTCPOffsetTuning
            rtlTCPSource.biasTee = rtlTCPBiasTee
        case .rtlSDR:
            rtlUSBSource.selectedDeviceIndex = rtlUSBSelectedIndex
            rtlUSBSource.sampleRate = rtlUSBSampleRate
            rtlUSBSource.manualGainMode = rtlUSBManualGain
            rtlUSBSource.gainTenthDb = Int((rtlUSBGainDb * 10.0).rounded())
            rtlUSBSource.ppmCorrection = rtlUSBPPM
            rtlUSBSource.rtlAGC = rtlUSBAGC
            rtlUSBSource.biasTee = rtlUSBBiasTee
        case .network:
            networkSource.host = netHost
            networkSource.port = UInt16(clamping: netPort)
            networkSource.sampleRate = netSampleRate
            networkSource.transport = netProtocol
            networkSource.format = netFormat
        case .audio:
            break
        }
    }

    public func applyLiveRTLTCPSettings() {
        rtlTCPSource.gainModeManual = rtlTCPManualGain
        rtlTCPSource.gainTenthDb = Int((rtlTCPGainDb * 10.0).rounded())
        rtlTCPSource.ppmCorrection = rtlTCPPPM
        rtlTCPSource.rtlAGC = rtlTCPAGC
        rtlTCPSource.directSampling = rtlTCPDirectSampling
        rtlTCPSource.offsetTuning = rtlTCPOffsetTuning
        rtlTCPSource.biasTee = rtlTCPBiasTee
        rtlTCPSource.applyAllSettings()
    }

    public func applyLiveRTLUSBSettings() {
        rtlUSBSource.manualGainMode = rtlUSBManualGain
        rtlUSBSource.gainTenthDb = Int((rtlUSBGainDb * 10.0).rounded())
        rtlUSBSource.ppmCorrection = rtlUSBPPM
        rtlUSBSource.rtlAGC = rtlUSBAGC
        rtlUSBSource.biasTee = rtlUSBBiasTee
        rtlUSBSource.applyHardwareSettings()
    }

    public func loadWAVFile(url: URL) {
        do {
            try wavSource.loadFile(url: url)
            wavFilePath = url.path
            wavFloat32Mode = wavSource.float32Mode
            updateEffectiveSampleRate(wavSource.sampleRate)
            if let detectedFreq = wavSource.detectedCenterFrequency {
                centerFrequency = detectedFreq
                for idx in vfos.indices {
                    vfos[idx].offsetHz = 0
                    iqFrontEnd.channel(id: vfos[idx].id)?.setOffset(0)
                }
            }
            sourceError = nil
        } catch {
            sourceError = error.localizedDescription
        }
    }

    public func refreshRTLSDRDevices() {
        rtlUSBSource.refreshDevices()
        rtlUSBLibraryAvailable = rtlUSBSource.libraryAvailable
        rtlUSBDevices = rtlUSBSource.availableDevices
    }

    public func refreshAudioDevices() {
        audioOutputDevices = CoreAudioSink.enumerateOutputDevices()
    }

    // MARK: - Tuning & Zooming

    public func updateEffectiveSampleRate(_ rawSR: Double) {
        iqFrontEnd.setSampleRate(rawSR)
        iqFrontEnd.setDecimation(decimation)
        let eff = iqFrontEnd.effectiveSampleRate
        effectiveSampleRate = eff
        viewBandwidth = eff
        viewOffset = 0
        zoomSlider = 1.0
        clampAllVFOs()
    }

    public func tune(to targetFreqHz: Double, forceMode: TuningMode? = nil) {
        let mode = forceMode ?? tuningMode
        guard let idx = selectedVFOIndex else {
            centerFrequency = max(0, targetFreqHz)
            activeSource.tune(frequencyHz: centerFrequency + effectiveOffsetHz)
            saveConfig()
            return
        }

        var state = TunerState(
            centerFrequency: centerFrequency,
            bandwidth: effectiveSampleRate,
            viewBandwidth: viewBandwidth,
            viewOffset: viewOffset,
            vfoOffset: vfos[idx].offsetHz,
            vfoBandwidth: vfos[idx].settings.bandwidth
        )
        SDRTuner.tune(mode: mode, targetFrequency: targetFreqHz, state: &state)
        centerFrequency = state.centerFrequency
        viewOffset = clampViewOffset(state.viewOffset)
        vfos[idx].offsetHz = state.vfoOffset
        iqFrontEnd.channel(id: vfos[idx].id)?.setOffset(state.vfoOffset)
        activeSource.tune(frequencyHz: centerFrequency + effectiveOffsetHz)
        saveConfig()
    }

    public func setCenterFrequencyDirect(_ newCenter: Double) {
        centerFrequency = max(0, newCenter)
        activeSource.tune(frequencyHz: centerFrequency + effectiveOffsetHz)
        saveConfig()
    }

    public func setVFOOffset(id: String, offsetHz: Double, snap: Bool = false) {
        guard let idx = vfos.firstIndex(where: { $0.id == id }) else { return }
        var finalOff = offsetHz
        if snap {
            let snapStep = max(1.0, vfos[idx].settings.snapInterval)
            let absFreq = centerFrequency + offsetHz
            let snapped = (absFreq / snapStep).rounded() * snapStep
            finalOff = snapped - centerFrequency
        }
        let halfBW = effectiveSampleRate * 0.5
        finalOff = max(-halfBW, min(halfBW, finalOff))
        vfos[idx].offsetHz = finalOff
        iqFrontEnd.channel(id: id)?.setOffset(finalOff)
        if tuningMode == .center && id == selectedVFOID {
            tune(to: centerFrequency + finalOff, forceMode: .center)
        }
    }

    public func stepSelectedFrequency(steps: Double, fine: Bool = false, coarse: Bool = false) {
        guard let vfo = selectedVFO else { return }
        var step = vfo.settings.snapInterval
        if coarse { step *= 10.0 }
        else if fine { step *= 0.1 }
        let target = ((selectedFrequencyHz + step * steps) / max(1, step)).rounded() * max(1, step)
        tune(to: target)
    }

    public func updateZoomSlider(_ value: Double) {
        zoomSlider = max(0.0, min(1.0, value))
        let factor = zoomSlider * zoomSlider
        let delta = max(0, effectiveSampleRate - 1_000.0)
        viewBandwidth = min(effectiveSampleRate, 1_000.0 + factor * delta)
        if let vfo = selectedVFO {
            viewOffset = clampViewOffset(vfo.offsetHz)
        } else {
            viewOffset = clampViewOffset(viewOffset)
        }
    }

    public func panViewOffset(deltaHz: Double) {
        viewOffset = clampViewOffset(viewOffset + deltaHz)
    }

    public func autoRangeFFT() {
        guard !fftBins.isEmpty else { return }
        let sorted = fftBins.sorted()
        let p10 = sorted[max(0, Int(Double(sorted.count) * 0.10))]
        let p99 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.995))]
        fftMin = max(-160, min(-20, (p10 - 8).rounded()))
        fftMax = max(fftMin + 20, min(10, (p99 + 12).rounded()))
        rebuildWaterfallColorsIfEnabled()
        saveConfig()
    }

    private func clampViewOffset(_ offset: Double) -> Double {
        let maxOff = max(0, (effectiveSampleRate - viewBandwidth) * 0.5)
        return max(-maxOff, min(maxOff, offset))
    }

    private func clampAllVFOs() {
        let halfBW = effectiveSampleRate * 0.5
        for idx in vfos.indices {
            vfos[idx].offsetHz = max(-halfBW, min(halfBW, vfos[idx].offsetHz))
            iqFrontEnd.channel(id: vfos[idx].id)?.setOffset(vfos[idx].offsetHz)
        }
    }

    // MARK: - VFO & Radio Channel Management

    public func addRadioVFO() {
        let name = "Radio \(nextRadioIndex)"
        nextRadioIndex += 1
        let palette: [RGBAColor] = [
            RGBAColor(r: 100, g: 200, b: 255, a: 70),
            RGBAColor(r: 255, g: 180, b: 80, a: 70),
            RGBAColor(r: 140, g: 255, b: 140, a: 70),
            RGBAColor(r: 255, g: 120, b: 220, a: 70)
        ]
        let color = palette[vfos.count % palette.count]
        var settings = RadioChannelSettings()
        settings.mode = .nfm
        settings.bandwidth = DemodMode.nfm.defaultBandwidth
        settings.snapInterval = DemodMode.nfm.defaultSnapInterval

        let vfo = VFOInstanceModel(
            id: name,
            name: name,
            offsetHz: 0,
            color: color,
            settings: settings,
            volume: 0.75,
            muted: false
        )
        let ch = RadioDemodulatorChannel(id: vfo.id, name: vfo.name, color: vfo.color)
        ch.setOffset(vfo.offsetHz)
        ch.applySettings(vfo.settings)
        iqFrontEnd.registerChannel(ch)
        audioSink.registerStream(id: vfo.id, volume: vfo.volume, muted: vfo.muted)
        vfos.append(vfo)
        selectedVFOID = vfo.id
    }

    public func removeRadioVFO(id: String) {
        guard vfos.count > 1, let idx = vfos.firstIndex(where: { $0.id == id }) else { return }
        iqFrontEnd.unregisterChannel(id: id)
        audioSink.unregisterStream(id: id)
        vfos.remove(at: idx)
        if selectedVFOID == id {
            selectedVFOID = vfos[0].id
        }
    }

    public func updateSelectedVFO(_ mutate: (inout VFOInstanceModel) -> Void) {
        guard let idx = selectedVFOIndex else { return }
        mutate(&vfos[idx])
        let vfo = vfos[idx]
        if let ch = iqFrontEnd.channel(id: vfo.id) {
            ch.color = vfo.color
            ch.setOffset(vfo.offsetHz)
            ch.applySettings(vfo.settings)
        }
        audioSink.setStreamVolume(id: vfo.id, volume: vfo.volume, muted: vfo.muted)
        saveConfig()
    }

    public func setDemodMode(_ mode: DemodMode, forVFO id: String? = nil) {
        let targetID = id ?? selectedVFOID
        guard let idx = vfos.firstIndex(where: { $0.id == targetID }) else { return }
        vfos[idx].settings.mode = mode
        vfos[idx].settings.bandwidth = mode.defaultBandwidth
        vfos[idx].settings.snapInterval = mode.defaultSnapInterval
        if mode == .wfm {
            vfos[idx].settings.deemphasis = .us50
        } else if mode == .nfm {
            vfos[idx].settings.deemphasis = .none
        }
        iqFrontEnd.channel(id: targetID)?.applySettings(vfos[idx].settings)
        saveConfig()
    }

    public func setBandwidth(_ bw: Double, forVFO id: String? = nil) {
        let targetID = id ?? selectedVFOID
        guard let idx = vfos.firstIndex(where: { $0.id == targetID }) else { return }
        let mode = vfos[idx].settings.mode
        let clamped = max(mode.minBandwidth, min(mode.maxBandwidth, bw))
        vfos[idx].settings.bandwidth = clamped
        iqFrontEnd.channel(id: targetID)?.applySettings(vfos[idx].settings)
    }

    public func setVFOVolume(id: String, volume: Float, muted: Bool) {
        guard let idx = vfos.firstIndex(where: { $0.id == id }) else { return }
        vfos[idx].volume = volume
        vfos[idx].muted = muted
        audioSink.setStreamVolume(id: id, volume: volume, muted: muted)
    }

    public func updateMasterAudio() {
        audioSink.masterVolume = masterVolume
        audioSink.masterMuted = masterMuted
        saveConfig()
    }

    // MARK: - Frontend & Display Settings Sync

    public func applyIQFrontEndSettings() {
        iqFrontEnd.dcBlockingEnabled = iqCorrection
        iqFrontEnd.invertIQEnabled = invertIQ
        iqFrontEnd.setDecimation(decimation)
        let eff = iqFrontEnd.effectiveSampleRate
        if abs(eff - effectiveSampleRate) > 1.0 {
            effectiveSampleRate = eff
            viewBandwidth = min(viewBandwidth, eff)
            if zoomSlider >= 0.99 { viewBandwidth = eff }
            viewOffset = clampViewOffset(viewOffset)
        }
        activeSource.tune(frequencyHz: centerFrequency + effectiveOffsetHz)
        saveConfig()
    }

    public func applyFFTSettings() {
        let rate = max(1.0, fftRate)
        let holdSpd = Float(fftHoldSpeed) / Float(rate * 10.0)
        let smoothSpd = min(1.0, Float(fftSmoothingSpeed) / Float(rate * 10.0))
        let snrSpd = min(1.0, Float(snrSmoothingSpeed) / Float(rate * 10.0))
        iqFrontEnd.setFFTParameters(
            size: fftSize,
            window: fftWindow,
            rate: rate,
            smoothing: fftSmoothing,
            smoothingSpeed: smoothSpd,
            hold: fftHold,
            holdSpeed: holdSpd,
            snrSmoothing: snrSmoothing,
            snrSmoothingSpeed: snrSpd
        )
        saveConfig()
    }

    public func rebuildWaterfallColorsIfEnabled() {
        guard fullWaterfallUpdate else { return }
        waterfallImage = waterfallBuffer.rebuildAllColors(minDb: fftMin, maxDb: fftMax, lut: currentColormap.lut)
    }

    private func handleIncomingFFT(bins: [Float], holdBins: [Float], effSR: Double) {
        self.fftBins = bins
        self.fftHoldBins = holdBins
        if abs(self.effectiveSampleRate - effSR) > 1.0 {
            self.effectiveSampleRate = effSR
        }

        // Update SNR for each VFO
        for idx in vfos.indices {
            let vfo = vfos[idx]
            vfos[idx].snrDb = iqFrontEnd.fftEngine.estimateVFOSNR(
                bins: bins,
                sampleRate: effSR,
                offsetHz: vfo.offsetHz,
                bandwidthHz: vfo.settings.bandwidth
            )
        }

        // Push line to waterfall bitmap
        if showWaterfall {
            let half = effSR * 0.5
            let lowRatio = (viewOffset - viewBandwidth * 0.5 + half) / effSR
            let highRatio = (viewOffset + viewBandwidth * 0.5 + half) / effSR
            waterfallImage = waterfallBuffer.pushLine(
                bins: bins,
                lowRatio: lowRatio,
                highRatio: highRatio,
                minDb: fftMin,
                maxDb: fftMax,
                lut: currentColormap.lut
            )
        }
    }

    // MARK: - Recorder Controls

    public func startRecording() {
        guard !isRecording else { return }
        let freq = (recordingMode == .baseband) ? centerFrequency : selectedFrequencyHz
        let filename = WAVRecorder.expandTemplate(recordingNameTemplate, mode: recordingMode,
                                                  frequencyHz: freq, useUTC: recordingUseUTC)
        let sr = (recordingMode == .baseband) ? effectiveSampleRate : audioSink.sampleRate
        let channels: UInt16 = (recordingMode == .baseband) ? 2 : (recordingStereo ? 2 : 1)
        do {
            let url = try wavRecorder.start(directory: recordingDirectory, filename: filename,
                                            sampleRate: sr, channels: channels, format: recordingSampleFormat)
            isRecording = true
            recordingDurationSec = 0
            lastRecordedFile = url.lastPathComponent
        } catch {
            sourceError = "Recording failed: \(error.localizedDescription)"
        }
    }

    public func stopRecording() {
        wavRecorder.stop()
        isRecording = false
    }

    // MARK: - Frequency Manager Actions

    public func applyBookmark(_ bm: FrequencyBookmark) {
        setDemodMode(bm.mode)
        setBandwidth(bm.bandwidth)
        tune(to: bm.frequency)
    }

    public func addCurrentFrequencyBookmark(name: String) {
        guard let listIdx = bookmarkLists.firstIndex(where: { $0.id == selectedBookmarkListID }) else { return }
        let vfo = selectedVFO
        let bm = FrequencyBookmark(
            name: name.isEmpty ? FrequencyFormatter.formatHz(selectedFrequencyHz) : name,
            frequency: selectedFrequencyHz,
            bandwidth: vfo?.settings.bandwidth ?? 200_000,
            mode: vfo?.settings.mode ?? .wfm
        )
        bookmarkLists[listIdx].bookmarks.append(bm)
        saveConfig()
    }

    public func deleteBookmark(id: UUID) {
        guard let listIdx = bookmarkLists.firstIndex(where: { $0.id == selectedBookmarkListID }) else { return }
        bookmarkLists[listIdx].bookmarks.removeAll { $0.id == id }
        saveConfig()
    }

    public func addBookmarkList(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let list = BookmarkList(name: trimmed, showOnWaterfall: true, bookmarks: [])
        bookmarkLists.append(list)
        selectedBookmarkListID = list.id
        saveConfig()
    }

    public func deleteSelectedBookmarkList() {
        guard bookmarkLists.count > 1 else { return }
        bookmarkLists.removeAll { $0.id == selectedBookmarkListID }
        selectedBookmarkListID = bookmarkLists[0].id
        saveConfig()
    }

    // MARK: - Scanner Controls

    public func startScanner() {
        scannerEngine.startFreqHz = scannerStartMHz * 1_000_000
        scannerEngine.stopFreqHz = scannerStopMHz * 1_000_000
        scannerEngine.intervalHz = scannerIntervalHz
        scannerEngine.passbandRatio = scannerPassbandRatio
        scannerEngine.tuningTimeMs = scannerTuningTimeMs
        scannerEngine.lingerTimeMs = scannerLingerTimeMs
        scannerEngine.thresholdDb = scannerThresholdDb
        scannerRunning = true
        scannerEngine.start()
    }

    public func stopScanner() {
        scannerEngine.stop()
        scannerRunning = false
        scannerStatus = .idle
    }

    private nonisolated func queryPeakDb(atFrequency freqHz: Double, passbandRatio: Double) -> Float? {
        let bins = scannerBinsBox.get()
        guard !bins.isEmpty else { return nil }
        // Approximate using current effectiveSampleRate around centerFrequency
        // For safety read via simple snapshot; scanner ticks on background queue
        let n = bins.count
        var peak: Float = -150
        let centerBin = n / 2
        let halfSpan = max(2, Int(Double(n) * 0.005 * (passbandRatio / 50.0)))
        let low = max(0, centerBin - halfSpan)
        let high = min(n - 1, centerBin + halfSpan)
        for i in low...high { peak = max(peak, bins[i]) }
        return peak
    }

    // MARK: - RigCtl Server Controls

    public func startRigCtlServer() {
        rigctlServer.tuningEnabled = rigctlTuningEnabled
        rigctlServer.recordingEnabled = rigctlRecordingEnabled
        do {
            try rigctlServer.start(port: UInt16(clamping: rigctlPort))
        } catch {
            sourceError = "Rigctl Server: \(error.localizedDescription)"
        }
    }

    public func stopRigCtlServer() {
        rigctlServer.stop()
    }

    // MARK: - P25 Decoder Controls

    public func applyP25NACFilter() {
        let cleaned = p25NACFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "0x", with: "")
        let parsed: UInt16? = cleaned.isEmpty ? nil : UInt16(cleaned, radix: 16).map { $0 & 0x0FFF }
        updateSelectedVFO { $0.settings.p25NACFilter = parsed }
    }

    public func clearP25Events() {
        iqFrontEnd.channel(id: selectedVFOID)?.p25Decoder.clearEvents()
        p25Telemetry.events.removeAll()
    }

    public func resetP25Decoder() {
        iqFrontEnd.channel(id: selectedVFOID)?.p25Decoder.reset()
        p25Telemetry = P25Telemetry()
    }

    // MARK: - RigCtlDelegate

    public nonisolated func rigctlGetFrequency() -> Double {
        DispatchQueue.main.sync { self.selectedFrequencyHz }
    }

    public nonisolated func rigctlSetFrequency(_ freqHz: Double) {
        Task { @MainActor in self.tune(to: freqHz) }
    }

    public nonisolated func rigctlGetModeAndBandwidth() -> (mode: DemodMode, bandwidth: Double) {
        DispatchQueue.main.sync {
            let vfo = self.selectedVFO
            return (vfo?.settings.mode ?? .wfm, vfo?.settings.bandwidth ?? 200_000)
        }
    }

    public nonisolated func rigctlSetMode(_ mode: DemodMode, bandwidth: Double?) {
        Task { @MainActor in
            self.setDemodMode(mode)
            if let bw = bandwidth { self.setBandwidth(bw) }
        }
    }

    public nonisolated func rigctlStartRecorder() {
        Task { @MainActor in self.startRecording() }
    }

    public nonisolated func rigctlStopRecorder() {
        Task { @MainActor in self.stopRecording() }
    }

    public nonisolated func rigctlSetPlayState(_ playing: Bool) {
        Task { @MainActor in self.setPlayState(playing) }
    }
}
