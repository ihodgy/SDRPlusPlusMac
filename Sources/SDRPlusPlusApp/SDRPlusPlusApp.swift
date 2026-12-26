import SwiftUI
import AppKit
import SDRPlusPlusCore

@main
struct SDRPlusPlusMacApp: App {
    @StateObject private var controller = SDRController()

    init() {
        // Ensure app activates cleanly even when launched directly from SwiftPM binary
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("SDR++") {
            ContentView(controller: controller)
                .frame(minWidth: 980, minHeight: 620)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1320, height: 820)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About SDR++") {
                    controller.showCredits = true
                }
            }

            CommandMenu("Receiver") {
                Button(controller.isPlaying ? "Stop Receiver" : "Start Receiver") {
                    controller.togglePlay()
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Open WAV IQ File…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.wav]
                    if panel.runModal() == .OK, let url = panel.url {
                        controller.selectSource(.file)
                        controller.loadWAVFile(url: url)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)

                Divider()

                Button("Step Frequency Up") {
                    controller.stepSelectedFrequency(steps: 1)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])

                Button("Step Frequency Down") {
                    controller.stepSelectedFrequency(steps: -1)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])

                Button("Add Bookmark at Current Frequency") {
                    controller.addCurrentFrequencyBookmark(name: "")
                }
                .keyboardShortcut("d", modifiers: .command)

                Divider()

                Button("Add Secondary Radio VFO") {
                    controller.addRadioVFO()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }

            CommandMenu("Display") {
                Button(controller.showSidebar ? "Hide Sidebar" : "Show Sidebar") {
                    controller.showSidebar.toggle()
                    controller.saveConfig()
                }
                .keyboardShortcut("b", modifiers: .command)

                Button(controller.showWaterfall ? "Hide Waterfall" : "Show Waterfall") {
                    controller.showWaterfall.toggle()
                    controller.saveConfig()
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])

                Button("Auto-Range Spectrum dB") {
                    controller.autoRangeFFT()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
            }
        }
    }
}
