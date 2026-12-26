import SwiftUI
import SDRPlusPlusCore

/// Main SDR++ Native macOS Window Layout:
/// Top Control Bar + Resizable Collapsible Sidebar + High-Speed Spectrum/Waterfall + Right Vertical Sliders.
struct ContentView: View {
    @ObservedObject var controller: SDRController
    @State private var sidebarWidth: CGFloat = 290

    private var accentColor: Color {
        let a = controller.currentTheme.accent
        return Color(red: a.rf, green: a.gf, blue: a.bf)
    }

    var body: some View {
        VStack(spacing: 0) {
            topControlBar
            Divider()

            HStack(spacing: 0) {
                if controller.showSidebar {
                    SidebarMenusView(controller: controller)
                        .frame(width: sidebarWidth)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))

                    // Resizable sidebar divider
                    Rectangle()
                        .fill(Color.white.opacity(0.12))
                        .frame(width: 4)
                        .onHover { inside in
                            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { val in
                                    sidebarWidth = max(240, min(460, sidebarWidth + val.translation.width))
                                }
                        )
                }

                SpectrumWaterfallWorkspaceView(controller: controller)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .preferredColorScheme(controller.currentTheme.isLight ? .light : .dark)
        .sheet(isPresented: $controller.showCredits) {
            CreditsSheetView()
        }
    }

    // MARK: - SDR++ Top Control Bar

    private var topControlBar: some View {
        HStack(spacing: 10) {
            // Sidebar toggle
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    controller.showSidebar.toggle()
                }
                controller.saveConfig()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 28, height: 26)
            }
            .buttonStyle(.bordered)
            .help("Toggle Sidebar (⌘B)")

            // Play / Stop Button
            Button {
                controller.togglePlay()
            } label: {
                Image(systemName: controller.isPlaying ? "stop.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(controller.isPlaying ? .white : .primary)
                    .frame(width: 32, height: 26)
            }
            .buttonStyle(.borderedProminent)
            .tint(controller.isPlaying ? .red : accentColor)
            .help(controller.isPlaying ? "Stop SDR (Space)" : "Start SDR (Space)")

            // Mute + Master Volume
            HStack(spacing: 5) {
                Button {
                    controller.masterMuted.toggle()
                    controller.updateMasterAudio()
                } label: {
                    Image(systemName: controller.masterMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(controller.masterMuted ? .red : .primary)
                }
                .buttonStyle(.borderless)
                .help("Mute / Unmute Audio")

                Slider(value: $controller.masterVolume, in: 0...1.0)
                    .frame(width: 110)
                    .onChange(of: controller.masterVolume) { _, _ in
                        controller.updateMasterAudio()
                    }
            }

            Divider().frame(height: 24)

            // 12-Digit Frequency Selector
            FrequencySelectorView(
                frequencyHz: controller.selectedFrequencyHz,
                accentColor: accentColor,
                onChange: { newFreq in
                    controller.tune(to: newFreq)
                }
            )

            // Tuning Mode Toggle (Normal vs Center)
            Button {
                controller.tuningMode = (controller.tuningMode == .normal) ? .center : .normal
                if controller.tuningMode == .center {
                    controller.tune(to: controller.selectedFrequencyHz, forceMode: .center)
                }
                controller.saveConfig()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.tuningMode == .center ? "scope" : "arrow.left.and.right")
                    Text(controller.tuningMode == .center ? "Center" : "Normal")
                        .font(.system(size: 11, weight: .medium))
                }
                .frame(height: 24)
            }
            .buttonStyle(.bordered)
            .tint(controller.tuningMode == .center ? accentColor : .secondary)
            .help(controller.tuningMode == .center
                  ? "Center Tuning: VFO locked to center of spectrum"
                  : "Normal Tuning: VFO moves freely inside spectrum bandwidth")

            Spacer(minLength: 8)

            // SNR Meter
            SNRMeterView(snrDb: controller.selectedVFO?.snrDb ?? 0, accentColor: accentColor)
                .frame(minWidth: 110, maxWidth: 200)

            // SDR++ Logo / About Button
            Button {
                controller.showCredits = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(accentColor)
                    Text("SDR++")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                }
            }
            .buttonStyle(.borderless)
            .help("About SDR++ for macOS")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// SDR++ About & Credits Dialog mirroring `core/src/gui/dialogs/credits.cpp`.
struct CreditsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(Color.accentColor)

            Text("SDR++ for macOS")
                .font(.title2.bold())

            Text("Native SwiftUI & Accelerate/vDSP Implementation of SDRPlusPlus")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Core Features Implemented:")
                    .font(.caption.bold())
                Text("• Real-time Accelerate/vDSP FFT Spectrum & Colormap Waterfall (14 colormaps)")
                Text("• Multi-VFO Analog & Digital Decoder: NFM, WFM Stereo (19kHz PLL), AM, DSB, USB, LSB, CW, RAW, APCO P25 Phase 1 (C4FM + IMBE)")
                Text("• CTCSS 50-Tone Squelch & Decoder, Power Squelch, Noise Blanker, De-emphasis")
                Text("• Sources: Built-in Modulated RF Generator, RTL-SDR (USB), RTL-TCP, WAV IQ, Network TCP/UDP, CoreAudio I/Q")
                Text("• Modules: WAV Audio/Baseband Recorder, Frequency Manager, Band Plans (22 regions), Scanner, Hamlib RigCtl Server")
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            Text("Original SDR++ created by Alexandre Rouma (Ryzerth) and contributors (GPLv3).")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Button("Close") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 480)
    }
}
