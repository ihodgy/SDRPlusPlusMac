import SwiftUI

/// Native SwiftUI implementation of SDR++'s Top-Bar SNR Meter (`core/src/gui/widgets/snr_meter.cpp`).
struct SNRMeterView: View {
    let snrDb: Float
    let accentColor: Color

    private let maxSNR: Float = 60.0

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 6) {
                Text("SNR")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1f dB", max(0, snrDb)))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
            }

            GeometryReader { geo in
                let fraction = CGFloat(max(0, min(1, snrDb / maxSNR)))
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.black.opacity(0.4))
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                        )

                    RoundedRectangle(cornerRadius: 3)
                        .fill(
                            LinearGradient(
                                colors: [accentColor, .cyan, .green, .yellow, .orange],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(2, geo.size.width * fraction))

                    // Tick marks every 10 dB
                    HStack(spacing: 0) {
                        ForEach(1..<6, id: \.self) { _ in
                            Spacer()
                            Rectangle()
                                .fill(Color.black.opacity(0.45))
                                .frame(width: 1)
                        }
                        Spacer()
                    }
                }
            }
            .frame(height: 10)
        }
    }
}

/// Compact Stereo Audio Peak Meter for Sink / Recorder panels.
struct StereoLevelMeterView: View {
    let levelLDb: Float
    let levelRDb: Float

    var body: some View {
        VStack(spacing: 3) {
            bar(db: levelLDb, label: "L")
            bar(db: levelRDb, label: "R")
        }
    }

    private func bar(db: Float, label: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 10)
            GeometryReader { geo in
                let norm = CGFloat(max(0, min(1, (db + 60.0) / 60.0)))
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.black.opacity(0.35))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(
                            LinearGradient(
                                colors: [.green, .yellow, .red],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: geo.size.width * norm)
                }
            }
            .frame(height: 6)
        }
    }
}
