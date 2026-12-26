import SwiftUI
import AppKit
import SDRPlusPlusCore

/// Helper view to capture mouse scroll wheel events on individual frequency digits or the waterfall.
struct ScrollWheelCaptureView: NSViewRepresentable {
    var onScroll: (_ deltaY: CGFloat, _ modifiers: NSEvent.ModifierFlags) -> Void
    var onClickTopHalf: (() -> Void)? = nil
    var onClickBottomHalf: (() -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil

    func makeNSView(context: Context) -> ScrollNSView {
        let view = ScrollNSView()
        view.onScroll = onScroll
        view.onClickTopHalf = onClickTopHalf
        view.onClickBottomHalf = onClickBottomHalf
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: ScrollNSView, context: Context) {
        nsView.onScroll = onScroll
        nsView.onClickTopHalf = onClickTopHalf
        nsView.onClickBottomHalf = onClickBottomHalf
        nsView.onDoubleClick = onDoubleClick
    }

    final class ScrollNSView: NSView {
        var onScroll: ((CGFloat, NSEvent.ModifierFlags) -> Void)?
        var onClickTopHalf: (() -> Void)?
        var onClickBottomHalf: (() -> Void)?
        var onDoubleClick: (() -> Void)?
        override var isFlipped: Bool { true }

        override func scrollWheel(with event: NSEvent) {
            let dy = event.scrollingDeltaY
            if abs(dy) > 0.01 {
                onScroll?(dy, event.modifierFlags)
            } else {
                super.scrollWheel(with: event)
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let dbl = onDoubleClick {
                dbl()
                return
            }
            if onClickTopHalf != nil || onClickBottomHalf != nil {
                let pt = convert(event.locationInWindow, from: nil)
                if pt.y < bounds.height * 0.5 {
                    onClickTopHalf?()
                } else {
                    onClickBottomHalf?()
                }
            } else {
                super.mouseDown(with: event)
            }
        }
    }
}

/// SDR++ iconic 12-digit interactive Frequency Selector (`000.100.000.000`).
/// Hover any digit and scroll or click top/bottom half to adjust that exact decade,
/// or double-click / press Return icon for direct keyboard entry (e.g. "99.5M", "100700k").
struct FrequencySelectorView: View {
    let frequencyHz: Double
    let accentColor: Color
    let onChange: (Double) -> Void

    @State private var hoveredPower: Int? = nil
    @State private var isEditingText: Bool = false
    @State private var editText: String = ""
    @FocusState private var textFieldFocused: Bool

    private let digitPowers = Array((0..<12).reversed()) // 11 down to 0

    var body: some View {
        HStack(spacing: 4) {
            if isEditingText {
                TextField("e.g. 99.5M or 100700000", text: $editText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .frame(width: 220)
                    .focused($textFieldFocused)
                    .onSubmit { commitTextEdit() }
                    .onExitCommand { isEditingText = false }

                Button("Set") { commitTextEdit() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Cancel") { isEditingText = false }
                    .controlSize(.small)
            } else {
                let intFreq = UInt64(max(0, min(999_999_999_999, frequencyHz.rounded())))
                let digits = extractDigits(intFreq)

                HStack(spacing: 0) {
                    ForEach(0..<12, id: \.self) { idx in
                        let power = 11 - idx
                        let digit = digits[idx]
                        let isLeadingZero = isLeadingZeroAt(idx, digits: digits)

                        DigitCell(
                            digit: digit,
                            isLeadingZero: isLeadingZero,
                            isHovered: hoveredPower == power,
                            accentColor: accentColor,
                            onStep: { delta in
                                let step = pow(10.0, Double(power))
                                onChange(max(0, frequencyHz + Double(delta) * step))
                            },
                            onDoubleClick: { beginTextEdit() }
                        )
                        .onHover { hovering in
                            hoveredPower = hovering ? power : (hoveredPower == power ? nil : hoveredPower)
                        }

                        if idx == 2 || idx == 5 || idx == 8 {
                            Text(".")
                                .font(.system(size: 22, weight: .bold, design: .monospaced))
                                .foregroundStyle(isLeadingZero ? Color.secondary.opacity(0.35) : Color.secondary)
                                .padding(.horizontal, 1)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.black.opacity(0.32))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.12), lineWidth: 1)
                        )
                )
                .onTapGesture(count: 2) {
                    beginTextEdit()
                }
                .help("Click top/bottom of a digit or scroll to tune. Double-click to type a frequency.")

                Button {
                    beginTextEdit()
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .help("Type exact frequency (supports Hz, k, M, G)")
            }
        }
    }

    private func extractDigits(_ val: UInt64) -> [Int] {
        var v = val
        var arr = [Int](repeating: 0, count: 12)
        for i in stride(from: 11, through: 0, by: -1) {
            arr[i] = Int(v % 10)
            v /= 10
        }
        return arr
    }

    private func isLeadingZeroAt(_ idx: Int, digits: [Int]) -> Bool {
        if idx == 11 { return false }
        for i in 0...idx {
            if digits[i] != 0 { return false }
        }
        return true
    }

    private func beginTextEdit() {
        editText = String(format: "%.6fM", frequencyHz / 1_000_000.0)
        isEditingText = true
        textFieldFocused = true
    }

    private func commitTextEdit() {
        let trimmed = editText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: ",", with: "")
        var mult = 1.0
        var hasExplicitUnit = false
        var numStr = trimmed
        if numStr.hasSuffix("ghz") { mult = 1e9; hasExplicitUnit = true; numStr.removeLast(3) }
        else if numStr.hasSuffix("mhz") { mult = 1e6; hasExplicitUnit = true; numStr.removeLast(3) }
        else if numStr.hasSuffix("khz") { mult = 1e3; hasExplicitUnit = true; numStr.removeLast(3) }
        else if numStr.hasSuffix("hz") { mult = 1.0; hasExplicitUnit = true; numStr.removeLast(2) }
        else if numStr.hasSuffix("g") { mult = 1e9; hasExplicitUnit = true; numStr.removeLast() }
        else if numStr.hasSuffix("m") { mult = 1e6; hasExplicitUnit = true; numStr.removeLast() }
        else if numStr.hasSuffix("k") { mult = 1e3; hasExplicitUnit = true; numStr.removeLast() }

        let cleanedNum = numStr.trimmingCharacters(in: .whitespaces)
        if let val = Double(cleanedNum) {
            // If user typed a decimal (e.g. "484.875") or typical MHz value (< 6000) without a unit, treat as MHz
            if !hasExplicitUnit && (cleanedNum.contains(".") || (val > 0 && val < 6_000)) {
                mult = 1e6
            }
            onChange(max(0, val * mult))
        }
        isEditingText = false
    }
}

private struct DigitCell: View {
    let digit: Int
    let isLeadingZero: Bool
    let isHovered: Bool
    let accentColor: Color
    let onStep: (Int) -> Void
    let onDoubleClick: () -> Void

    @State private var scrollAccum: CGFloat = 0

    var body: some View {
        Text("\(digit)")
            .font(.system(size: 22, weight: .bold, design: .monospaced))
            .foregroundStyle(isHovered ? accentColor : (isLeadingZero ? Color.secondary.opacity(0.35) : Color.primary))
            .frame(width: 16, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(isHovered ? accentColor.opacity(0.28) : Color.clear)
            )
            .overlay(
                ScrollWheelCaptureView(
                    onScroll: { dy, _ in
                        scrollAccum += dy
                        if scrollAccum >= 2.0 {
                            onStep(1)
                            scrollAccum = 0
                        } else if scrollAccum <= -2.0 {
                            onStep(-1)
                            scrollAccum = 0
                        }
                    },
                    onClickTopHalf: { onStep(1) },
                    onClickBottomHalf: { onStep(-1) },
                    onDoubleClick: onDoubleClick
                )
            )
    }
}
