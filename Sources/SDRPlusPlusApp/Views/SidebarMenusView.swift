import SwiftUI
import AppKit
import SDRPlusPlusCore

/// Reusable SDR++ collapsible sidebar section card with macOS native styling.
struct SidebarModuleSection<Content: View>: View {
    let title: String
    let systemImage: String
    @State private var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    init(_ title: String, systemImage: String, initiallyOpen: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self._isExpanded = State(initialValue: initiallyOpen)
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.06))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }

            Divider().opacity(0.35)
        }
    }
}

/// Complete SDR++ Sidebar containing all built-in modules.
struct SidebarMenusView: View {
    @ObservedObject var controller: SDRController

    @State private var newOffsetName: String = ""
    @State private var newOffsetValue: Double = 0
    @State private var showAddOffsetPopover: Bool = false

    @State private var newBookmarkName: String = ""
    @State private var newBookmarkListName: String = ""
    @State private var showAddListPopover: Bool = false
    @State private var bookmarkSearch: String = ""

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if controller.enabledModules.contains("Source") {
                    sourceSection
                }
                if controller.enabledModules.contains("Radio") {
                    radioSection
                }
                if controller.enabledModules.contains("P25 Decoder") {
                    p25DecoderSection
                }
                if controller.enabledModules.contains("Recorder") {
                    recorderSection
                }
                if controller.enabledModules.contains("Sinks") {
                    sinksSection
                }
                if controller.enabledModules.contains("Frequency Manager") {
                    frequencyManagerSection
                }
                if controller.enabledModules.contains("Scanner") {
                    scannerSection
                }
                if controller.enabledModules.contains("Rigctl Server") {
                    rigctlSection
                }
                if controller.enabledModules.contains("Band Plan") {
                    bandPlanSection
                }
                if controller.enabledModules.contains("Display") {
                    displaySection
                }
                if controller.enabledModules.contains("Theme") || controller.enabledModules.contains("VFO Color") {
                    themeAndVFOSection
                }
                if controller.enabledModules.contains("Module Manager") {
                    moduleManagerSection
                }
            }
        }
        .controlSize(.small)
    }

    // MARK: - 1. Source Section

    private var sourceSection: some View {
        SidebarModuleSection("Source", systemImage: "antenna.radiowaves.left.and.right", initiallyOpen: true) {
            Picker("Source", selection: Binding(
                get: { controller.selectedSourceType },
                set: { controller.selectSource($0) }
            )) {
                ForEach(SDRSourceType.allCases) { src in
                    Text(src.rawValue).tag(src)
                }
            }
            .labelsHidden()
            .disabled(controller.isPlaying)

            // Source-specific controls
            sourceSpecificControls

            // Status / Error
            Text(controller.sourceStatus)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(2)

            if let err = controller.sourceError {
                Text(err)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            Divider().opacity(0.3)

            // Common SDR++ IQ Frontend controls
            HStack {
                Toggle("IQ Correction", isOn: $controller.iqCorrection)
                    .onChange(of: controller.iqCorrection) { _, _ in controller.applyIQFrontEndSettings() }
                Spacer()
                Toggle("Invert IQ", isOn: $controller.invertIQ)
                    .onChange(of: controller.invertIQ) { _, _ in controller.applyIQFrontEndSettings() }
            }

            HStack(spacing: 4) {
                Text("Offset Mode").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.offsetMode) {
                    Text("None").tag("None")
                    Text("Manual").tag("Manual")
                    ForEach(controller.namedOffsets.keys.sorted(), id: \.self) { key in
                        Text(key).tag(key)
                    }
                }
                .labelsHidden()
                .frame(width: 115)
                .onChange(of: controller.offsetMode) { _, _ in controller.applyIQFrontEndSettings() }

                Button {
                    newOffsetName = "Upconverter"
                    newOffsetValue = -125_000_000
                    showAddOffsetPopover = true
                } label: {
                    Image(systemName: "plus")
                }
                .popover(isPresented: $showAddOffsetPopover) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Add Frequency Offset").font(.headline)
                        TextField("Name", text: $newOffsetName).frame(width: 180)
                        TextField("Offset (Hz)", value: $newOffsetValue, format: .number).frame(width: 180)
                        HStack {
                            Spacer()
                            Button("Cancel") { showAddOffsetPopover = false }
                            Button("Add") {
                                let name = newOffsetName.trimmingCharacters(in: .whitespaces)
                                if !name.isEmpty && name != "None" && name != "Manual" {
                                    controller.namedOffsets[name] = newOffsetValue
                                    controller.offsetMode = name
                                    controller.applyIQFrontEndSettings()
                                }
                                showAddOffsetPopover = false
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(12)
                }
            }

            if controller.offsetMode == "Manual" {
                HStack {
                    Text("Offset (Hz)").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Hz", value: $controller.manualOffset, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                        .onSubmit { controller.applyIQFrontEndSettings() }
                }
            }

            HStack {
                Text("Decimation").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.decimation) {
                    Text("None").tag(1)
                    Text("2x").tag(2)
                    Text("4x").tag(4)
                    Text("8x").tag(8)
                    Text("16x").tag(16)
                    Text("32x").tag(32)
                    Text("64x").tag(64)
                }
                .labelsHidden()
                .frame(width: 100)
                .disabled(controller.isPlaying)
                .onChange(of: controller.decimation) { _, _ in controller.applyIQFrontEndSettings() }
            }
        }
    }

    @ViewBuilder
    private var sourceSpecificControls: some View {
        switch controller.selectedSourceType {
        case .synthetic:
            HStack {
                Text("Sample Rate").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.syntheticSampleRate) {
                    Text("1.024 MHz").tag(1_024_000.0)
                    Text("2.048 MHz").tag(2_048_000.0)
                    Text("2.400 MHz").tag(2_400_000.0)
                    Text("4.096 MHz").tag(4_096_000.0)
                }
                .labelsHidden()
                .frame(width: 115)
                .disabled(controller.isPlaying)
                .onChange(of: controller.syntheticSampleRate) { _, sr in
                    controller.updateEffectiveSampleRate(sr)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Noise Floor").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(controller.syntheticNoiseFloorDb)) dB").font(.system(size: 10, design: .monospaced))
                }
                Slider(value: $controller.syntheticNoiseFloorDb, in: -110 ... -40)
            }
            Text("Includes live WFM Stereo (99.5M), AM (99.9M), CW Beacon (100.05M), USB (100.15M), WFM (100.3M), NFM+CTCSS (100.7M).")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)

        case .file:
            HStack(spacing: 4) {
                Text(controller.wavFilePath.isEmpty ? "No WAV file chosen" : URL(fileURLWithPath: controller.wavFilePath).lastPathComponent)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Browse…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.wav]
                    panel.allowsMultipleSelection = false
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let url = panel.url {
                        controller.loadWAVFile(url: url)
                    }
                }
                .disabled(controller.isPlaying)
            }
            HStack {
                Toggle("Float32 Mode", isOn: $controller.wavFloat32Mode)
                Spacer()
                Toggle("Loop", isOn: $controller.wavLoopPlayback)
            }

        case .rtlTCP:
            HStack(spacing: 4) {
                TextField("Host", text: $controller.rtlTCPHost)
                    .textFieldStyle(.roundedBorder)
                    .disabled(controller.isPlaying)
                TextField("Port", value: $controller.rtlTCPPort, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                    .disabled(controller.isPlaying)
            }
            HStack {
                Text("Sample Rate").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.rtlTCPSampleRate) {
                    Text("1.024 MHz").tag(1_024_000.0)
                    Text("2.048 MHz").tag(2_048_000.0)
                    Text("2.400 MHz").tag(2_400_000.0)
                    Text("3.200 MHz").tag(3_200_000.0)
                }
                .labelsHidden().frame(width: 115)
                .disabled(controller.isPlaying)
            }
            HStack {
                Toggle("Manual Gain", isOn: $controller.rtlTCPManualGain)
                    .onChange(of: controller.rtlTCPManualGain) { _, _ in controller.applyLiveRTLTCPSettings() }
                Spacer()
                Text(String(format: "%.1f dB", controller.rtlTCPGainDb)).font(.system(size: 10, design: .monospaced))
            }
            Slider(value: $controller.rtlTCPGainDb, in: 0...49.6)
                .disabled(!controller.rtlTCPManualGain)
                .onChange(of: controller.rtlTCPGainDb) { _, _ in controller.applyLiveRTLTCPSettings() }
            HStack {
                Toggle("RTL AGC", isOn: $controller.rtlTCPAGC)
                    .onChange(of: controller.rtlTCPAGC) { _, _ in controller.applyLiveRTLTCPSettings() }
                Spacer()
                Toggle("Bias Tee", isOn: $controller.rtlTCPBiasTee)
                    .onChange(of: controller.rtlTCPBiasTee) { _, _ in controller.applyLiveRTLTCPSettings() }
            }
            HStack {
                Text("PPM").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("PPM", value: $controller.rtlTCPPPM, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 64)
                    .onSubmit { controller.applyLiveRTLTCPSettings() }
            }

        case .rtlSDR:
            HStack {
                if controller.rtlUSBDevices.isEmpty {
                    Text(controller.rtlUSBLibraryAvailable ? "No USB devices" : "librtlsdr missing")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    Picker("Device", selection: $controller.rtlUSBSelectedIndex) {
                        ForEach(controller.rtlUSBDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }
                    .labelsHidden()
                    .disabled(controller.isPlaying)
                }
                Spacer()
                Button {
                    controller.refreshRTLSDRDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh RTL-SDR USB devices")
            }
            HStack {
                Text("Sample Rate").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.rtlUSBSampleRate) {
                    Text("1.024 MHz").tag(1_024_000.0)
                    Text("2.048 MHz").tag(2_048_000.0)
                    Text("2.400 MHz").tag(2_400_000.0)
                }
                .labelsHidden().frame(width: 115).disabled(controller.isPlaying)
            }
            HStack {
                Toggle("Manual Gain", isOn: $controller.rtlUSBManualGain)
                    .onChange(of: controller.rtlUSBManualGain) { _, _ in controller.applyLiveRTLUSBSettings() }
                Spacer()
                Text(String(format: "%.1f dB", controller.rtlUSBGainDb)).font(.system(size: 10, design: .monospaced))
            }
            Slider(value: $controller.rtlUSBGainDb, in: 0...49.6)
                .disabled(!controller.rtlUSBManualGain)
                .onChange(of: controller.rtlUSBGainDb) { _, _ in controller.applyLiveRTLUSBSettings() }
            HStack {
                Toggle("RTL AGC", isOn: $controller.rtlUSBAGC)
                    .onChange(of: controller.rtlUSBAGC) { _, _ in controller.applyLiveRTLUSBSettings() }
                Spacer()
                Toggle("Bias Tee", isOn: $controller.rtlUSBBiasTee)
                    .onChange(of: controller.rtlUSBBiasTee) { _, _ in controller.applyLiveRTLUSBSettings() }
            }

        case .network:
            HStack(spacing: 4) {
                TextField("Host", text: $controller.netHost).textFieldStyle(.roundedBorder).disabled(controller.isPlaying)
                TextField("Port", value: $controller.netPort, format: .number).textFieldStyle(.roundedBorder).frame(width: 60).disabled(controller.isPlaying)
            }
            HStack {
                Picker("Proto", selection: $controller.netProtocol) {
                    ForEach(NetworkIQProtocol.allCases) { p in Text(p.rawValue).tag(p) }
                }.labelsHidden().disabled(controller.isPlaying)
                Picker("Fmt", selection: $controller.netFormat) {
                    ForEach(NetworkIQFormat.allCases) { f in Text(f.rawValue).tag(f) }
                }.labelsHidden().disabled(controller.isPlaying)
            }
            HStack {
                Text("Sample Rate").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("Hz", value: $controller.netSampleRate, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 100).disabled(controller.isPlaying)
            }

        case .audio:
            Text("Captures stereo L/R audio input via CoreAudio as baseband I/Q samples.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    // MARK: - 2. Radio Section (All 8 SDR++ Demodulators + Squelch + CTCSS + Mode Options)

    private var radioSection: some View {
        SidebarModuleSection("Radio", systemImage: "radio", initiallyOpen: true) {
            if controller.vfos.count > 1 {
                Picker("Active VFO", selection: $controller.selectedVFOID) {
                    ForEach(controller.vfos) { vfo in
                        Text("\(vfo.name) (\(vfo.settings.mode.displayName))").tag(vfo.id)
                    }
                }
                .labelsHidden()
            }

            if let vfo = controller.selectedVFO {
                // 3x3 Demodulator Mode Grid (8 Analog + P25 Phase 1)
                let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)
                LazyVGrid(columns: columns, spacing: 4) {
                    ForEach(DemodMode.allCases) { mode in
                        let selected = (vfo.settings.mode == mode)
                        Button {
                            controller.setDemodMode(mode)
                        } label: {
                            Text(mode.displayName)
                                .font(.system(size: 11, weight: selected ? .bold : .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(selected ? Color.accentColor : Color.white.opacity(0.12))
                        .foregroundStyle(selected ? .white : .primary)
                    }
                }

                // Bandwidth
                HStack {
                    Text("Bandwidth").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Hz", value: Binding(
                        get: { vfo.settings.bandwidth },
                        set: { controller.setBandwidth($0) }
                    ), format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 96)
                    Text("Hz").font(.system(size: 10)).foregroundStyle(.secondary)
                }

                Slider(
                    value: Binding(
                        get: { vfo.settings.bandwidth },
                        set: { controller.setBandwidth($0) }
                    ),
                    in: vfo.settings.mode.minBandwidth...vfo.settings.mode.maxBandwidth
                )

                // Snap Interval
                HStack {
                    Text("Snap Interval").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Hz", value: Binding(
                        get: { vfo.settings.snapInterval },
                        set: { val in
                            controller.updateSelectedVFO { $0.settings.snapInterval = max(1, val) }
                        }
                    ), format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 96)
                    Text("Hz").font(.system(size: 10)).foregroundStyle(.secondary)
                }

                // De-emphasis (WFM / NFM)
                if vfo.settings.mode == .wfm || vfo.settings.mode == .nfm {
                    HStack {
                        Text("De-emphasis").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { vfo.settings.deemphasis },
                            set: { mode in controller.updateSelectedVFO { $0.settings.deemphasis = mode } }
                        )) {
                            ForEach(DeemphasisMode.allCases) { m in Text(m.displayName).tag(m) }
                        }
                        .labelsHidden().frame(width: 100)
                    }
                }

                // Squelch Mode + Controls
                if vfo.settings.mode != .raw && vfo.settings.mode != .p25 {
                    HStack {
                        Text("Squelch").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { vfo.settings.squelchMode },
                            set: { m in controller.updateSelectedVFO { $0.settings.squelchMode = m } }
                        )) {
                            ForEach(SquelchMode.allCases) { m in Text(m.displayName).tag(m) }
                        }
                        .labelsHidden().frame(width: 145)
                    }

                    if vfo.settings.squelchMode == .power {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Squelch Level").font(.system(size: 10)).foregroundStyle(.secondary)
                                Spacer()
                                Text(String(format: "%.1f dB", vfo.settings.squelchLevelDb))
                                    .font(.system(size: 10, design: .monospaced))
                                Circle()
                                    .fill(vfo.squelchOpen ? Color.green : Color.red)
                                    .frame(width: 7, height: 7)
                            }
                            Slider(value: Binding(
                                get: { vfo.settings.squelchLevelDb },
                                set: { v in controller.updateSelectedVFO { $0.settings.squelchLevelDb = v } }
                            ), in: -100...0)
                        }
                    }

                    if vfo.settings.squelchMode == .ctcssMute || vfo.settings.squelchMode == .ctcssDecode {
                        if vfo.settings.squelchMode == .ctcssMute {
                            HStack {
                                Text("CTCSS Tone").font(.system(size: 11)).foregroundStyle(.secondary)
                                Spacer()
                                Picker("", selection: Binding<Float>(
                                    get: { vfo.settings.ctcssToneHz ?? -1 },
                                    set: { val in
                                        controller.updateSelectedVFO { $0.settings.ctcssToneHz = (val < 0) ? nil : val }
                                    }
                                )) {
                                    Text("Any").tag(Float(-1))
                                    ForEach(CTCSSDetector.standardTones, id: \.self) { tone in
                                        Text(String(format: "%.1f Hz", tone)).tag(tone)
                                    }
                                }
                                .labelsHidden().frame(width: 105)
                            }
                        }

                        HStack {
                            Text("Received Tone:").font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            if let tone = vfo.detectedCTCSSHz {
                                Text(String(format: "%.1f Hz", tone))
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(vfo.squelchOpen ? .green : .orange)
                            } else {
                                Text("None").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Noise Blanker
                HStack {
                    Toggle("Noise Blanker", isOn: Binding(
                        get: { vfo.settings.noiseBlankerEnabled },
                        set: { v in controller.updateSelectedVFO { $0.settings.noiseBlankerEnabled = v } }
                    ))
                    Spacer()
                    if vfo.settings.noiseBlankerEnabled {
                        Text(String(format: "%.0f dB", vfo.settings.noiseBlankerLevelDb))
                            .font(.system(size: 10, design: .monospaced))
                    }
                }
                if vfo.settings.noiseBlankerEnabled {
                    Slider(value: Binding(
                        get: { vfo.settings.noiseBlankerLevelDb },
                        set: { v in controller.updateSelectedVFO { $0.settings.noiseBlankerLevelDb = v } }
                    ), in: 2...30)
                }

                // High Pass & Demod-specific options
                HStack {
                    Toggle("High Pass (300 Hz)", isOn: Binding(
                        get: { vfo.settings.highPassEnabled },
                        set: { v in controller.updateSelectedVFO { $0.settings.highPassEnabled = v } }
                    ))
                    Spacer()
                }

                // Mode-specific options
                if vfo.settings.mode == .wfm {
                    HStack {
                        Toggle("Stereo", isOn: Binding(
                            get: { vfo.settings.wfmStereo },
                            set: { v in controller.updateSelectedVFO { $0.settings.wfmStereo = v } }
                        ))
                        Spacer()
                        if vfo.settings.wfmStereo {
                            Label(vfo.stereoPilotLocked ? "19kHz Locked" : "Mono",
                                  systemImage: vfo.stereoPilotLocked ? "dot.radiowaves.left.and.right" : "circle")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(vfo.stereoPilotLocked ? .green : .secondary)
                        }
                    }
                    Toggle("Low Pass (15 kHz)", isOn: Binding(
                        get: { vfo.settings.wfmLowPass },
                        set: { v in controller.updateSelectedVFO { $0.settings.wfmLowPass = v } }
                    ))
                } else if vfo.settings.mode == .am {
                    HStack {
                        Text("AGC Mode").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { vfo.settings.amAGCMode },
                            set: { m in controller.updateSelectedVFO { $0.settings.amAGCMode = m } }
                        )) {
                            ForEach(AMAGCMode.allCases) { m in Text(m.displayName).tag(m) }
                        }
                        .labelsHidden().frame(width: 100)
                    }
                } else if vfo.settings.mode == .cw {
                    HStack {
                        Text("CW Tone (Hz)").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        TextField("Hz", value: Binding(
                            get: { vfo.settings.cwToneHz },
                            set: { hz in controller.updateSelectedVFO { $0.settings.cwToneHz = max(100, min(3000, hz)) } }
                        ), format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 80)
                    }
                } else if vfo.settings.mode == .p25 {
                    HStack {
                        Image(systemName: "waveform.badge.magnifyingglass")
                            .foregroundStyle(Color.accentColor)
                        Text("APCO P25 Phase 1 C4FM active (see P25 Decoder panel)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - 2B. P25 Phase 1 Decoder Section

    private var p25DecoderSection: some View {
        SidebarModuleSection("P25 Decoder", systemImage: "dot.radiowaves.right", initiallyOpen: true) {
            let isP25Active = (controller.selectedVFO?.settings.mode == .p25)
            let t = controller.p25Telemetry

            if !isP25Active {
                Button {
                    controller.setDemodMode(.p25)
                } label: {
                    Label("Enable P25 Phase 1 Mode (12.5 kHz)", systemImage: "antenna.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            // Status & Sync Bar
            HStack(spacing: 6) {
                Circle()
                    .fill(t.synced ? (t.voiceActive ? Color.green : Color.cyan) : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Text(t.synced ? (t.voiceActive ? "VOICE SYNC" : "SYNCED") : "SEARCHING")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(t.synced ? (t.voiceActive ? .green : .cyan) : .secondary)
                Spacer()
                if t.synced {
                    Text(t.invertedPolarity ? "INV" : "NORM")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.12)))
                    Text(String(format: "BER %.1f%%", t.bitErrorRatePercent))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(t.bitErrorRatePercent > 5.0 ? .orange : .secondary)
                }
            }

            // Live 4-Level C4FM Symbol Constellation / Eye Plot
            P25C4FMEyeView(symbols: t.recentSymbols, synced: t.synced)
                .frame(height: 56)

            // Key P25 Metadata Readouts
            VStack(spacing: 4) {
                p25InfoRow("NAC", t.nacHex)
                p25InfoRow("DUID", t.duid?.displayName ?? "—")
                p25InfoRow("Talkgroup", t.talkgroupID.map { "\($0)" } ?? "—", highlight: t.talkgroupID != nil)
                p25InfoRow("Source ID", t.sourceID.map { "\($0)" } ?? "—")
                p25InfoRow("Encryption", t.encryptionLabel, warning: t.isEncrypted)
                p25InfoRow("Status / Offset", "\(t.channelStatus.displayName)  (\(Int(t.carrierOffsetHz)) Hz)")
                if let sysID = t.systemID {
                    let wacnStr = t.wacn.map { String(format: "WACN 0x%05X ", $0) } ?? ""
                    let siteStr = (t.rfssID != nil && t.siteID != nil) ? " R\(t.rfssID!)/S\(t.siteID!)" : ""
                    p25InfoRow("Trunk Sys", "\(wacnStr)0x\(String(format: "%03X", sysID))\(siteStr)")
                }
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))

            // P25 Controls
            if let vfo = controller.selectedVFO {
                Toggle("Mute Encrypted Voice", isOn: Binding(
                    get: { vfo.settings.p25MuteEncrypted },
                    set: { val in controller.updateSelectedVFO { $0.settings.p25MuteEncrypted = val } }
                ))
                Toggle("Monitor Raw FM When Unsynced", isOn: Binding(
                    get: { vfo.settings.p25MonitorRawWhenUnsynced },
                    set: { val in controller.updateSelectedVFO { $0.settings.p25MonitorRawWhenUnsynced = val } }
                ))
            }

            HStack(spacing: 4) {
                Text("NAC Filter").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("Any (hex)", text: $controller.p25NACFilterText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))
                    .frame(width: 82)
                    .onSubmit { controller.applyP25NACFilter() }
                Button("Apply") { controller.applyP25NACFilter() }
            }

            HStack {
                Text("Vocoder: \(t.vocoderEngine)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { controller.resetP25Decoder() }
                Button("Clear") { controller.clearP25Events() }
            }

            // Recent P25 Call / TSBK Event Log
            if !t.events.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recent Activity (\(t.framesDecoded) frames)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(t.events.prefix(15)) { ev in
                                HStack(alignment: .top, spacing: 4) {
                                    Text(ev.kind)
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 34, alignment: .leading)
                                    Text(ev.summary)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.24)))
                }
            }
        }
    }

    private func p25InfoRow(_ label: String, _ value: String, highlight: Bool = false, warning: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 10.5, weight: (highlight || warning) ? .bold : .medium, design: .monospaced))
                .foregroundStyle(warning ? Color.red : (highlight ? Color.green : Color.primary))
                .lineLimit(1)
        }
    }

    // MARK: - 3. Recorder Section

    private var recorderSection: some View {
        SidebarModuleSection("Recorder", systemImage: "record.circle", initiallyOpen: false) {
            Picker("Mode", selection: $controller.recordingMode) {
                ForEach(RecordingMode.allCases) { m in Text(m.rawValue).tag(m) }
            }
            .pickerStyle(.segmented)
            .disabled(controller.isRecording)

            HStack {
                Text("Format").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.recordingSampleFormat) {
                    ForEach(WAVSampleFormat.allCases) { f in Text(f.rawValue).tag(f) }
                }
                .labelsHidden().frame(width: 100).disabled(controller.isRecording)
            }

            if controller.recordingMode == .audio {
                HStack {
                    Toggle("Stereo", isOn: $controller.recordingStereo).disabled(controller.isRecording)
                    Spacer()
                    Toggle("Ignore Silence", isOn: $controller.recordingIgnoreSilence)
                }
            }

            HStack {
                Text("Template").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField("Template", text: $controller.recordingNameTemplate)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10, design: .monospaced))
                    .disabled(controller.isRecording)
            }

            HStack {
                Text(controller.recordingDirectory.lastPathComponent)
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url {
                        controller.recordingDirectory = url
                    }
                }.disabled(controller.isRecording)
                Button("Reveal") {
                    NSWorkspace.shared.open(controller.recordingDirectory)
                }
            }

            StereoLevelMeterView(levelLDb: controller.audioPeakL, levelRDb: controller.audioPeakR)

            Button {
                if controller.isRecording { controller.stopRecording() }
                else { controller.startRecording() }
            } label: {
                HStack {
                    Image(systemName: controller.isRecording ? "stop.fill" : "record.circle.fill")
                    Text(controller.isRecording
                         ? String(format: "Stop Recording (%.1fs)", controller.recordingDurationSec)
                         : "Record WAV")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.isRecording ? .red : .accentColor)

            if !controller.lastRecordedFile.isEmpty {
                Text("File: \(controller.lastRecordedFile)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }

    // MARK: - 4. Sinks Section

    private var sinksSection: some View {
        SidebarModuleSection("Sinks", systemImage: "speaker.wave.2", initiallyOpen: false) {
            HStack {
                Text("Audio Output").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button { controller.refreshAudioDevices() } label: { Image(systemName: "arrow.clockwise") }
            }
            Picker("Device", selection: $controller.selectedAudioDeviceName) {
                Text("System Default").tag("System Default")
                ForEach(controller.audioOutputDevices) { dev in
                    Text(dev.name).tag(dev.name)
                }
            }.labelsHidden()

            ForEach(controller.vfos) { vfo in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(vfo.name).font(.system(size: 11, weight: .medium))
                        Spacer()
                        Button {
                            controller.setVFOVolume(id: vfo.id, volume: vfo.volume, muted: !vfo.muted)
                        } label: {
                            Image(systemName: vfo.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .foregroundStyle(vfo.muted ? .red : .primary)
                        }.buttonStyle(.borderless)
                    }
                    Slider(value: Binding(
                        get: { vfo.volume },
                        set: { controller.setVFOVolume(id: vfo.id, volume: $0, muted: vfo.muted) }
                    ), in: 0...1.5)
                }
            }
            StereoLevelMeterView(levelLDb: controller.audioPeakL, levelRDb: controller.audioPeakR)
        }
    }

    // MARK: - 5. Frequency Manager Section

    private var frequencyManagerSection: some View {
        SidebarModuleSection("Frequency Manager", systemImage: "bookmark", initiallyOpen: true) {
            HStack(spacing: 4) {
                Picker("List", selection: $controller.selectedBookmarkListID) {
                    ForEach(controller.bookmarkLists) { list in
                        Text(list.name).tag(list.id)
                    }
                }
                .labelsHidden()

                Button {
                    newBookmarkListName = ""
                    showAddListPopover = true
                } label: { Image(systemName: "plus") }
                .popover(isPresented: $showAddListPopover) {
                    VStack(spacing: 8) {
                        Text("New Bookmark List").font(.headline)
                        TextField("List Name", text: $newBookmarkListName).frame(width: 170)
                        HStack {
                            Button("Cancel") { showAddListPopover = false }
                            Button("Create") {
                                controller.addBookmarkList(name: newBookmarkListName)
                                showAddListPopover = false
                            }.buttonStyle(.borderedProminent)
                        }
                    }.padding(12)
                }

                Button {
                    controller.deleteSelectedBookmarkList()
                } label: { Image(systemName: "trash") }
                .disabled(controller.bookmarkLists.count <= 1)
            }

            HStack {
                Text("Waterfall Labels").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.bookmarkDisplayMode) {
                    ForEach(BookmarkDisplayMode.allCases) { m in Text(m.displayName).tag(m) }
                }
                .labelsHidden().frame(width: 90)
                .onChange(of: controller.bookmarkDisplayMode) { _, _ in controller.saveConfig() }
            }

            HStack(spacing: 4) {
                TextField("Bookmark name…", text: $newBookmarkName)
                    .textFieldStyle(.roundedBorder)
                Button("Add") {
                    controller.addCurrentFrequencyBookmark(name: newBookmarkName)
                    newBookmarkName = ""
                }
                .buttonStyle(.borderedProminent)
            }

            if let list = controller.bookmarkLists.first(where: { $0.id == controller.selectedBookmarkListID }) {
                if list.bookmarks.count > 4 {
                    TextField("Filter bookmarks…", text: $bookmarkSearch)
                        .textFieldStyle(.roundedBorder)
                }
                let filtered = list.bookmarks.filter {
                    bookmarkSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(bookmarkSearch)
                }
                VStack(spacing: 2) {
                    ForEach(filtered) { bm in
                        HStack(spacing: 6) {
                            Button {
                                controller.applyBookmark(bm)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(bm.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                        Text("\(FrequencyFormatter.formatHz(bm.frequency)) • \(bm.mode.displayName)")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 3)
                                .padding(.horizontal, 5)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.05)))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                controller.deleteBookmark(id: bm.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 6. Scanner Section

    private var scannerSection: some View {
        SidebarModuleSection("Scanner", systemImage: "waveform.path.ecg", initiallyOpen: false) {
            HStack {
                Text("Start (MHz)").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("MHz", value: $controller.scannerStartMHz, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 90).disabled(controller.scannerRunning)
            }
            HStack {
                Text("Stop (MHz)").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("MHz", value: $controller.scannerStopMHz, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 90).disabled(controller.scannerRunning)
            }
            HStack {
                Text("Step (Hz)").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("Hz", value: $controller.scannerIntervalHz, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 90).disabled(controller.scannerRunning)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Level Threshold").font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(controller.scannerThresholdDb)) dB").font(.system(size: 10, design: .monospaced))
                }
                Slider(value: $controller.scannerThresholdDb, in: -130...0)
                    .onChange(of: controller.scannerThresholdDb) { _, v in controller.scannerEngine.thresholdDb = v }
            }
            HStack {
                Button("<<") { controller.scannerEngine.skipBackward() }
                    .frame(maxWidth: .infinity).disabled(!controller.scannerRunning)
                Button(">>") { controller.scannerEngine.skipForward() }
                    .frame(maxWidth: .infinity).disabled(!controller.scannerRunning)
            }
            Button {
                if controller.scannerRunning { controller.stopScanner() }
                else { controller.startScanner() }
            } label: {
                Text(controller.scannerRunning ? "Stop Scanner" : "Start Scanner")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.scannerRunning ? .orange : .accentColor)

            HStack {
                Text("Status:").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(controller.scannerStatus.rawValue)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(scannerStatusColor)
            }
        }
    }

    private var scannerStatusColor: Color {
        switch controller.scannerStatus {
        case .idle: return .secondary
        case .scanning: return .yellow
        case .tuning: return .cyan
        case .receiving: return .green
        }
    }

    // MARK: - 7. RigCtl Server Section

    private var rigctlSection: some View {
        SidebarModuleSection("Rigctl Server", systemImage: "network", initiallyOpen: false) {
            HStack {
                Text("TCP Port").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                TextField("Port", value: $controller.rigctlPort, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 80)
                    .disabled(controller.rigctlStatus != .idle)
            }
            HStack {
                Toggle("Tuning", isOn: $controller.rigctlTuningEnabled)
                    .onChange(of: controller.rigctlTuningEnabled) { _, v in controller.rigctlServer.tuningEnabled = v }
                Spacer()
                Toggle("Recording", isOn: $controller.rigctlRecordingEnabled)
                    .onChange(of: controller.rigctlRecordingEnabled) { _, v in controller.rigctlServer.recordingEnabled = v }
            }
            Button {
                if controller.rigctlStatus == .idle { controller.startRigCtlServer() }
                else { controller.stopRigCtlServer() }
            } label: {
                Text(controller.rigctlStatus == .idle ? "Start Server" : "Stop Server")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.rigctlStatus == .idle ? .accentColor : .red)

            HStack {
                Text("Status:").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(controller.rigctlStatus.rawValue)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(controller.rigctlStatus == .connected ? .green :
                                     (controller.rigctlStatus == .listening ? .yellow : .secondary))
            }
        }
    }

    // MARK: - 8. Band Plan Section

    private var bandPlanSection: some View {
        SidebarModuleSection("Band Plan", systemImage: "chart.bar.doc.horizontal", initiallyOpen: false) {
            Toggle("Show Band Plan", isOn: $controller.bandPlanEnabled)
                .onChange(of: controller.bandPlanEnabled) { _, _ in controller.saveConfig() }

            HStack {
                Text("Region").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.selectedBandPlanName) {
                    ForEach(SDRResources.shared.bandplans) { bp in
                        Text(bp.name).tag(bp.name)
                    }
                }
                .labelsHidden().frame(width: 140)
                .onChange(of: controller.selectedBandPlanName) { _, _ in controller.saveConfig() }
            }

            HStack {
                Text("Position").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.bandPlanPosition) {
                    ForEach(BandPlanPosition.allCases) { p in Text(p.displayName).tag(p) }
                }
                .labelsHidden().frame(width: 100)
                .onChange(of: controller.bandPlanPosition) { _, _ in controller.saveConfig() }
            }

            if let plan = controller.currentBandPlan {
                Text("\(plan.countryName) — by \(plan.authorName)")
                    .font(.system(size: 9.5)).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 9. Display Section

    private var displaySection: some View {
        SidebarModuleSection("Display", systemImage: "waveform", initiallyOpen: false) {
            Toggle("Show Waterfall", isOn: $controller.showWaterfall)
                .onChange(of: controller.showWaterfall) { _, _ in controller.saveConfig() }
            Toggle("Full Waterfall Update", isOn: $controller.fullWaterfallUpdate)
                .onChange(of: controller.fullWaterfallUpdate) { _, _ in controller.saveConfig() }

            HStack {
                Toggle("FFT Hold", isOn: $controller.fftHold)
                    .onChange(of: controller.fftHold) { _, _ in controller.applyFFTSettings() }
                Spacer()
                TextField("Spd", value: $controller.fftHoldSpeed, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 55)
                    .onSubmit { controller.applyFFTSettings() }
            }

            HStack {
                Toggle("FFT Smoothing", isOn: $controller.fftSmoothing)
                    .onChange(of: controller.fftSmoothing) { _, _ in controller.applyFFTSettings() }
                Spacer()
                TextField("Spd", value: $controller.fftSmoothingSpeed, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 55)
                    .onSubmit { controller.applyFFTSettings() }
            }

            HStack {
                Toggle("SNR Smoothing", isOn: $controller.snrSmoothing)
                    .onChange(of: controller.snrSmoothing) { _, _ in controller.applyFFTSettings() }
                Spacer()
                TextField("Spd", value: $controller.snrSmoothingSpeed, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 55)
                    .onSubmit { controller.applyFFTSettings() }
            }

            HStack {
                Text("FFT Size").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.fftSize) {
                    ForEach([1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072], id: \.self) { sz in
                        Text("\(sz)").tag(sz)
                    }
                }
                .labelsHidden().frame(width: 100)
                .onChange(of: controller.fftSize) { _, _ in controller.applyFFTSettings() }
            }

            HStack {
                Text("FFT Window").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.fftWindow) {
                    ForEach(FFTWindowType.allCases) { w in Text(w.displayName).tag(w) }
                }
                .labelsHidden().frame(width: 115)
                .onChange(of: controller.fftWindow) { _, _ in controller.applyFFTSettings() }
            }

            HStack {
                Text("FFT Framerate").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(controller.fftRate)) FPS").font(.system(size: 10, design: .monospaced))
            }
            Slider(value: $controller.fftRate, in: 5...60, step: 1)
                .onChange(of: controller.fftRate) { _, _ in controller.applyFFTSettings() }

            HStack {
                Text("Color Map").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.selectedColorMapName) {
                    ForEach(SDRResources.shared.colormaps) { cm in
                        Text(cm.name).tag(cm.name)
                    }
                }
                .labelsHidden().frame(width: 125)
                .onChange(of: controller.selectedColorMapName) { _, _ in
                    controller.rebuildWaterfallColorsIfEnabled()
                    controller.saveConfig()
                }
            }

            // Live colormap gradient preview strip
            let stops = controller.currentColormap.stops.map { Color(red: $0.rf, green: $0.gf, blue: $0.bf) }
            LinearGradient(colors: stops.isEmpty ? [.black, .blue, .yellow, .red] : stops,
                           startPoint: .leading, endPoint: .trailing)
                .frame(height: 10)
                .clipShape(RoundedRectangle(cornerRadius: 3))
            Text("Color map author: \(controller.currentColormap.author)")
                .font(.system(size: 9.5)).foregroundStyle(.secondary)
        }
    }

    // MARK: - 10. Theme & VFO Color Section

    private var themeAndVFOSection: some View {
        SidebarModuleSection("Theme & VFO Color", systemImage: "paintpalette", initiallyOpen: false) {
            HStack {
                Text("Theme").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $controller.selectedThemeName) {
                    ForEach(SDRResources.shared.themes) { t in Text(t.name).tag(t.name) }
                }
                .labelsHidden().frame(width: 125)
                .onChange(of: controller.selectedThemeName) { _, _ in controller.saveConfig() }
            }

            if let vfo = controller.selectedVFO {
                HStack {
                    Text("VFO Passband Color").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    ColorPicker("", selection: Binding(
                        get: {
                            Color(red: vfo.color.rf, green: vfo.color.gf, blue: vfo.color.bf)
                        },
                        set: { newCol in
                            if let ns = NSColor(newCol).usingColorSpace(.deviceRGB) {
                                let rgba = RGBAColor(
                                    r: UInt8(clamping: Int(ns.redComponent * 255)),
                                    g: UInt8(clamping: Int(ns.greenComponent * 255)),
                                    b: UInt8(clamping: Int(ns.blueComponent * 255)),
                                    a: 70
                                )
                                controller.updateSelectedVFO { $0.color = rgba }
                            }
                        }
                    ))
                    .labelsHidden()
                }
            }
        }
    }

    // MARK: - 11. Module Manager Section

    private var moduleManagerSection: some View {
        SidebarModuleSection("Module Manager", systemImage: "puzzlepiece.extension", initiallyOpen: false) {
            HStack {
                Text("Radio VFO Instances").font(.system(size: 11, weight: .medium))
                Spacer()
                Button("+ Add VFO") {
                    controller.addRadioVFO()
                }
            }
            ForEach(controller.vfos) { vfo in
                HStack {
                    Circle()
                        .fill(Color(red: vfo.color.rf, green: vfo.color.gf, blue: vfo.color.bf))
                        .frame(width: 8, height: 8)
                    Text("\(vfo.name) (\(vfo.settings.mode.displayName))")
                        .font(.system(size: 11))
                    Spacer()
                    if controller.vfos.count > 1 {
                        Button {
                            controller.removeRadioVFO(id: vfo.id)
                        } label: {
                            Image(systemName: "minus.circle").foregroundStyle(.red)
                        }.buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}

/// Real-time 4-level C4FM Symbol Eye / Deviation Scatter Plot (+3, +1, -1, -3).
struct P25C4FMEyeView: View {
    let symbols: [Float]
    let synced: Bool

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 5),
                         with: .color(Color.black.opacity(0.45)))

            // Nominal C4FM symbol levels: +1.0 (+3), +0.333 (+1), -0.333 (-1), -1.0 (-3)
            let levels: [Float] = [1.0, 0.3333, -0.3333, -1.0]
            for lv in levels {
                let y = h * CGFloat(0.5 - Double(lv) * 0.34)
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: w, y: y))
                context.stroke(line, with: .color(Color.white.opacity(0.14)), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
            }

            guard !symbols.isEmpty else {
                let txt = Text("4-Level C4FM Eye")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.35))
                context.draw(txt, at: CGPoint(x: w * 0.5, y: h * 0.5))
                return
            }

            let dotColor = synced ? Color.green : Color.cyan.opacity(0.75)
            let count = symbols.count
            for i in 0..<count {
                let x = (CGFloat(i) / CGFloat(max(1, count - 1))) * (w - 8) + 4
                let s = max(-1.35, min(1.35, symbols[i]))
                let y = h * CGFloat(0.5 - Double(s) * 0.34)
                let rect = CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3)
                context.fill(Path(ellipseIn: rect), with: .color(dotColor))
            }
        }
    }
}
