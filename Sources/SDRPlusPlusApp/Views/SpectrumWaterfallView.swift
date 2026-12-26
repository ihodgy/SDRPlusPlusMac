import SwiftUI
import AppKit
import SDRPlusPlusCore

/// High-performance interactive SDR++ Spectrum + Frequency Axis + Band Plan + Bookmarks + Waterfall display
/// plus the iconic right-hand vertical Zoom / Max / Min slider column.
struct SpectrumWaterfallWorkspaceView: View {
    @ObservedObject var controller: SDRController

    @State private var hoverLocation: CGPoint? = nil
    @State private var dragMode: DragMode = .none
    @State private var dragStartCenterFreq: Double = 0
    @State private var dragStartX: CGFloat = 0
    @State private var dragVFOID: String? = nil
    @State private var isResizingSplit: Bool = false

    private enum DragMode {
        case none
        case moveVFO
        case resizeLeftBW
        case resizeRightBW
        case panCenterFreq
    }

    private var lowVisibleFreq: Double {
        controller.centerFrequency + controller.viewOffset - controller.viewBandwidth * 0.5
    }

    private var highVisibleFreq: Double {
        controller.centerFrequency + controller.viewOffset + controller.viewBandwidth * 0.5
    }

    private var theme: SDRTheme { controller.currentTheme }

    var body: some View {
        HStack(spacing: 0) {
            // Main Spectrum + Axis + Waterfall column
            GeometryReader { geo in
                let totalH = max(200, geo.size.height)
                let axisH: CGFloat = 24
                let splitterH: CGFloat = controller.showWaterfall ? 6 : 0
                let fftH: CGFloat = controller.showWaterfall
                    ? max(120, min(totalH - 120, totalH * CGFloat(controller.fftHeightRatio)))
                    : max(120, totalH - axisH)
                let wfH: CGFloat = controller.showWaterfall ? max(80, totalH - fftH - axisH - splitterH) : 0

                VStack(spacing: 0) {
                    // 1. FFT Spectrum Canvas + Overlays
                    ZStack {
                        spectrumCanvas(width: geo.size.width, height: fftH)

                        // Scroll wheel capture on FFT area
                        ScrollWheelCaptureView { dy, mods in
                            let dir: Double = dy > 0 ? 1.0 : -1.0
                            controller.stepSelectedFrequency(
                                steps: dir,
                                fine: mods.contains(.option),
                                coarse: mods.contains(.shift)
                            )
                        }
                    }
                    .frame(width: geo.size.width, height: fftH)
                    .contentShape(Rectangle())
                    .gesture(spectrumDragGesture(width: geo.size.width))
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let pt): hoverLocation = pt
                        case .ended: hoverLocation = nil
                        }
                    }
                    .contextMenu { spectrumContextMenu }

                    // 2. Draggable Frequency Scale Axis
                    frequencyAxisCanvas(width: geo.size.width, height: axisH)
                        .frame(width: geo.size.width, height: axisH)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { val in
                                    if dragMode != .panCenterFreq {
                                        dragMode = .panCenterFreq
                                        dragStartCenterFreq = controller.centerFrequency
                                        dragStartX = val.startLocation.x
                                    }
                                    let dx = Double(val.location.x - dragStartX)
                                    let hzPerPx = controller.viewBandwidth / max(1, Double(geo.size.width))
                                    controller.setCenterFrequencyDirect(dragStartCenterFreq - dx * hzPerPx)
                                }
                                .onEnded { _ in dragMode = .none }
                        )
                        .help("Drag horizontally to pan SDR center frequency")

                    // 3. Resizable Divider + Waterfall
                    if controller.showWaterfall {
                        Rectangle()
                            .fill(isResizingSplit ? Color.accentColor : Color.white.opacity(0.15))
                            .frame(height: splitterH)
                            .onHover { inside in
                                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 1)
                                    .onChanged { val in
                                        isResizingSplit = true
                                        let newH = fftH + val.translation.height
                                        controller.fftHeightRatio = max(0.20, min(0.80, Double(newH / totalH)))
                                    }
                                    .onEnded { _ in
                                        isResizingSplit = false
                                        controller.saveConfig()
                                    }
                            )

                        ZStack {
                            waterfallCanvas(width: geo.size.width, height: wfH)

                            ScrollWheelCaptureView { dy, mods in
                                let dir: Double = dy > 0 ? 1.0 : -1.0
                                controller.stepSelectedFrequency(
                                    steps: dir,
                                    fine: mods.contains(.option),
                                    coarse: mods.contains(.shift)
                                )
                            }
                        }
                        .frame(width: geo.size.width, height: wfH)
                        .contentShape(Rectangle())
                        .gesture(spectrumDragGesture(width: geo.size.width))
                        .contextMenu { spectrumContextMenu }
                    }
                }
            }

            Divider()

            // Right-Hand Vertical Controls Column (Zoom / Max / Min + Auto) matching SDR++
            rightSliderColumn
                .frame(width: 58)
                .background(Color(nsColor: .windowBackgroundColor).opacity(0.85))
        }
    }

    // MARK: - FFT Spectrum Canvas

    private func spectrumCanvas(width: CGFloat, height: CGFloat) -> some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let minDb = Double(controller.fftMin)
            let maxDb = Double(controller.fftMax)
            let dbRange = max(10.0, maxDb - minDb)

            // Background
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(Color(red: theme.waterfallBg.rf, green: theme.waterfallBg.gf, blue: theme.waterfallBg.bf))
            )

            // Horizontal dB Gridlines
            let dbStep: Double = dbRange > 80 ? 20 : 10
            let firstDb = ceil(minDb / dbStep) * dbStep
            var db = firstDb
            while db <= maxDb {
                let y = h * CGFloat(1.0 - (db - minDb) / dbRange)
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: w, y: y))
                context.stroke(line, with: .color(Color.white.opacity(0.11)), lineWidth: 0.75)

                let label = Text("\(Int(db)) dB")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
                context.draw(label, at: CGPoint(x: 24, y: max(8, y - 6)))
                db += dbStep
            }

            // Vertical Frequency Gridlines
            let tickStep = niceFrequencyStep(spanHz: controller.viewBandwidth, pixelWidth: Double(w))
            let firstTick = ceil(lowVisibleFreq / tickStep) * tickStep
            var f = firstTick
            while f <= highVisibleFreq {
                let x = freqToX(f, width: w)
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0))
                line.addLine(to: CGPoint(x: x, y: h))
                context.stroke(line, with: .color(Color.white.opacity(0.08)), lineWidth: 0.75)
                f += tickStep
            }

            // Band Plan Overlay
            if controller.bandPlanEnabled, let plan = controller.currentBandPlan {
                let barH: CGFloat = 18
                let yTop: CGFloat = (controller.bandPlanPosition == .top) ? 2 : (h - barH - 2)
                for band in plan.bands {
                    if band.end < lowVisibleFreq || band.start > highVisibleFreq { continue }
                    let x0 = max(0, freqToX(band.start, width: w))
                    let x1 = min(w, freqToX(band.end, width: w))
                    guard x1 - x0 >= 2 else { continue }
                    let c = SDRResources.shared.colorForBandType(band.type)
                    let baseColor = Color(red: c.rf, green: c.gf, blue: c.bf)
                    let rect = CGRect(x: x0, y: yTop, width: x1 - x0, height: barH)
                    context.fill(Path(rect), with: .color(baseColor.opacity(0.24)))
                    context.stroke(Path(rect), with: .color(baseColor.opacity(0.75)), lineWidth: 1)

                    if x1 - x0 > 46 {
                        let txt = Text(band.name)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.92))
                        context.draw(txt, at: CGPoint(x: (x0 + x1) * 0.5, y: yTop + barH * 0.5))
                    }
                }
            }

            // FFT Peak Hold Trace (if enabled)
            if controller.fftHold && !controller.fftHoldBins.isEmpty {
                let holdPath = buildSpectrumPath(bins: controller.fftHoldBins, width: w, height: h, minDb: minDb, dbRange: dbRange)
                let hc = theme.fftHold
                context.stroke(
                    holdPath,
                    with: .color(Color(red: hc.rf, green: hc.gf, blue: hc.bf).opacity(0.75)),
                    lineWidth: 1.0
                )
            }

            // Live FFT Spectrum Trace + Gradient Fill
            if !controller.fftBins.isEmpty {
                let linePath = buildSpectrumPath(bins: controller.fftBins, width: w, height: h, minDb: minDb, dbRange: dbRange)
                var fillPath = linePath
                fillPath.addLine(to: CGPoint(x: w, y: h))
                fillPath.addLine(to: CGPoint(x: 0, y: h))
                fillPath.closeSubpath()

                let lc = theme.fftLine
                let lineColor = Color(red: lc.rf, green: lc.gf, blue: lc.bf)
                context.fill(
                    fillPath,
                    with: .linearGradient(
                        Gradient(colors: [lineColor.opacity(0.35), lineColor.opacity(0.03)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: h)
                    )
                )
                context.stroke(linePath, with: .color(lineColor), lineWidth: 1.25)
            }

            // Bookmark Flags on FFT
            if controller.bookmarkDisplayMode != .off {
                let yFlag: CGFloat = (controller.bookmarkDisplayMode == .top) ? 24 : (h - 28)
                for bm in controller.visibleBookmarks {
                    if bm.frequency < lowVisibleFreq || bm.frequency > highVisibleFreq { continue }
                    let x = freqToX(bm.frequency, width: w)
                    var stem = Path()
                    stem.move(to: CGPoint(x: x, y: 0))
                    stem.addLine(to: CGPoint(x: x, y: h))
                    context.stroke(stem, with: .color(Color.yellow.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                    let badgeRect = CGRect(x: x - 4, y: yFlag - 9, width: CGFloat(min(130, max(44, bm.name.count * 6 + 12))), height: 16)
                    context.fill(Path(roundedRect: badgeRect, cornerRadius: 3), with: .color(Color.yellow.opacity(0.88)))
                    let label = Text(bm.name)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.black)
                    context.draw(label, at: CGPoint(x: badgeRect.midX, y: badgeRect.midY))
                }
            }

            // VFO Passband Overlays
            for vfo in controller.vfos {
                let isSelected = (vfo.id == controller.selectedVFOID)
                let (lowF, carrierF, highF) = vfoBounds(vfo)
                let xLow = freqToX(lowF, width: w)
                let xCarrier = freqToX(carrierF, width: w)
                let xHigh = freqToX(highF, width: w)

                let rect = CGRect(x: min(xLow, xHigh), y: 0, width: max(2, abs(xHigh - xLow)), height: h)
                let vc = vfo.color
                let fillCol = Color(red: vc.rf, green: vc.gf, blue: vc.bf).opacity(isSelected ? 0.24 : 0.13)
                context.fill(Path(rect), with: .color(fillCol))

                // Bandwidth edge handles
                let edgeColor = isSelected ? Color.white.opacity(0.65) : Color.white.opacity(0.28)
                var leftEdge = Path()
                leftEdge.move(to: CGPoint(x: xLow, y: 0))
                leftEdge.addLine(to: CGPoint(x: xLow, y: h))
                context.stroke(leftEdge, with: .color(edgeColor), lineWidth: 1)

                var rightEdge = Path()
                rightEdge.move(to: CGPoint(x: xHigh, y: 0))
                rightEdge.addLine(to: CGPoint(x: xHigh, y: h))
                context.stroke(rightEdge, with: .color(edgeColor), lineWidth: 1)

                // Carrier red tune line
                var centerLine = Path()
                centerLine.move(to: CGPoint(x: xCarrier, y: 0))
                centerLine.addLine(to: CGPoint(x: xCarrier, y: h))
                context.stroke(centerLine, with: .color(isSelected ? Color.red : Color.orange.opacity(0.75)), lineWidth: isSelected ? 1.5 : 1.0)

                // VFO label chip
                let tagText = "\(vfo.name) (\(vfo.settings.mode.displayName))"
                let tag = Text(tagText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.7))
                context.draw(tag, at: CGPoint(x: min(w - 45, max(45, xCarrier)), y: 11))
            }

            // Crosshair readout on hover
            if let pt = hoverLocation, pt.x >= 0, pt.x <= w, pt.y >= 0, pt.y <= h {
                var vLine = Path()
                vLine.move(to: CGPoint(x: pt.x, y: 0))
                vLine.addLine(to: CGPoint(x: pt.x, y: h))
                context.stroke(vLine, with: .color(Color.white.opacity(0.25)), style: StrokeStyle(lineWidth: 0.75, dash: [4, 4]))

                var hLine = Path()
                hLine.move(to: CGPoint(x: 0, y: pt.y))
                hLine.addLine(to: CGPoint(x: w, y: pt.y))
                context.stroke(hLine, with: .color(Color.white.opacity(0.25)), style: StrokeStyle(lineWidth: 0.75, dash: [4, 4]))

                let freqAtCursor = xToFreq(pt.x, width: w)
                let dbAtCursor = maxDb - (Double(pt.y / h) * dbRange)
                let info = "\(FrequencyFormatter.formatHz(freqAtCursor))  |  \(String(format: "%.1f dB", dbAtCursor))"
                let boxW: CGFloat = 190
                let boxX = min(w - boxW - 8, max(8, pt.x + 10))
                let boxY = max(8, pt.y - 24)
                let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: 18)
                context.fill(Path(roundedRect: boxRect, cornerRadius: 4), with: .color(Color.black.opacity(0.75)))
                let txt = Text(info)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white)
                context.draw(txt, at: CGPoint(x: boxRect.midX, y: boxRect.midY))
            }
        }
    }

    // MARK: - Frequency Scale Axis Canvas

    private func frequencyAxisCanvas(width: CGFloat, height: CGFloat) -> some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.11)))

            let tickStep = niceFrequencyStep(spanHz: controller.viewBandwidth, pixelWidth: Double(w))
            let minorStep = tickStep / 5.0
            let firstMinor = ceil(lowVisibleFreq / minorStep) * minorStep
            var mf = firstMinor
            while mf <= highVisibleFreq {
                let x = freqToX(mf, width: w)
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: 0))
                tick.addLine(to: CGPoint(x: x, y: 4))
                context.stroke(tick, with: .color(Color.white.opacity(0.35)), lineWidth: 1)
                mf += minorStep
            }

            let firstTick = ceil(lowVisibleFreq / tickStep) * tickStep
            var f = firstTick
            while f <= highVisibleFreq {
                let x = freqToX(f, width: w)
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: 0))
                tick.addLine(to: CGPoint(x: x, y: 8))
                context.stroke(tick, with: .color(Color.white.opacity(0.75)), lineWidth: 1)

                let label = Text(FrequencyFormatter.formatCompactAxis(f))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.85))
                context.draw(label, at: CGPoint(x: x, y: h - 7))
                f += tickStep
            }
        }
    }

    // MARK: - Waterfall Canvas

    private func waterfallCanvas(width: CGFloat, height: CGFloat) -> some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let rect = CGRect(origin: .zero, size: size)

            if let cgImg = controller.waterfallImage {
                context.draw(Image(decorative: cgImg, scale: 1.0), in: rect)
            } else {
                context.fill(Path(rect), with: .color(.black))
            }

            // VFO passband overlay lines across waterfall
            for vfo in controller.vfos {
                let isSelected = (vfo.id == controller.selectedVFOID)
                let (lowF, carrierF, highF) = vfoBounds(vfo)
                let xLow = freqToX(lowF, width: w)
                let xCarrier = freqToX(carrierF, width: w)
                let xHigh = freqToX(highF, width: w)

                let bandRect = CGRect(x: min(xLow, xHigh), y: 0, width: max(2, abs(xHigh - xLow)), height: h)
                context.fill(Path(bandRect), with: .color(Color.white.opacity(isSelected ? 0.12 : 0.06)))

                var cLine = Path()
                cLine.move(to: CGPoint(x: xCarrier, y: 0))
                cLine.addLine(to: CGPoint(x: xCarrier, y: h))
                context.stroke(cLine, with: .color(isSelected ? Color.red.opacity(0.85) : Color.orange.opacity(0.5)), lineWidth: 1.2)
            }
        }
    }

    // MARK: - Right Vertical Slider Column (Zoom / Max / Min)

    private var rightSliderColumn: some View {
        VStack(spacing: 10) {
            verticalControl(
                title: "Zoom",
                valueLabel: FrequencyFormatter.formatBandwidth(controller.viewBandwidth),
                value: Binding(
                    get: { 1.0 - controller.zoomSlider },
                    set: { controller.updateZoomSlider(1.0 - $0) }
                ),
                range: 0.0...1.0
            )

            verticalControl(
                title: "Max",
                valueLabel: "\(Int(controller.fftMax))",
                value: Binding(
                    get: { Double(controller.fftMax) },
                    set: {
                        controller.fftMax = max(controller.fftMin + 10, Float($0))
                        controller.rebuildWaterfallColorsIfEnabled()
                    }
                ),
                range: -150.0...10.0
            )

            verticalControl(
                title: "Min",
                valueLabel: "\(Int(controller.fftMin))",
                value: Binding(
                    get: { Double(controller.fftMin) },
                    set: {
                        controller.fftMin = min(controller.fftMax - 10, Float($0))
                        controller.rebuildWaterfallColorsIfEnabled()
                    }
                ),
                range: -160.0...0.0
            )

            Button("Auto") {
                controller.autoRangeFFT()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("Auto-range Min/Max dB to current spectrum")
            .padding(.bottom, 8)
        }
        .padding(.top, 8)
        .padding(.horizontal, 4)
    }

    private func verticalControl(title: String, valueLabel: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            VerticalSlider(value: value, range: range)
                .frame(width: 24)
            Text(valueLabel)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - Gestures & Context Menu

    private func spectrumDragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { val in
                let x = val.location.x
                let startX = val.startLocation.x

                if dragMode == .none {
                    // Check if user clicked a bookmark badge near top/bottom
                    if abs(val.translation.width) < 3 && abs(val.translation.height) < 3 {
                        for bm in controller.visibleBookmarks {
                            let bx = freqToX(bm.frequency, width: width)
                            if abs(startX - bx) < 8 && (val.startLocation.y < 36) {
                                controller.applyBookmark(bm)
                                return
                            }
                        }
                    }

                    // Check VFO edge handles first
                    for vfo in controller.vfos {
                        let (lowF, _, highF) = vfoBounds(vfo)
                        let xLow = freqToX(lowF, width: width)
                        let xHigh = freqToX(highF, width: width)
                        if abs(startX - xLow) <= 7 {
                            dragMode = .resizeLeftBW
                            dragVFOID = vfo.id
                            controller.selectedVFOID = vfo.id
                            break
                        } else if abs(startX - xHigh) <= 7 {
                            dragMode = .resizeRightBW
                            dragVFOID = vfo.id
                            controller.selectedVFOID = vfo.id
                            break
                        }
                    }
                    if dragMode == .none {
                        dragMode = .moveVFO
                        dragVFOID = controller.selectedVFOID
                    }
                }

                let freqAtX = xToFreq(x, width: width)
                guard let targetID = dragVFOID,
                      let vfo = controller.vfos.first(where: { $0.id == targetID }) else { return }

                switch dragMode {
                case .moveVFO:
                    let newOffset = freqAtX - controller.centerFrequency
                    controller.setVFOOffset(id: targetID, offsetHz: newOffset, snap: true)
                case .resizeLeftBW:
                    let carrierF = controller.centerFrequency + vfo.offsetHz
                    let newBW: Double
                    switch vfo.settings.mode.vfoReference {
                    case .center: newBW = abs(carrierF - freqAtX) * 2.0
                    case .upper:  newBW = max(100, carrierF - freqAtX)
                    case .lower:  newBW = vfo.settings.bandwidth
                    }
                    controller.setBandwidth(newBW, forVFO: targetID)
                case .resizeRightBW:
                    let carrierF = controller.centerFrequency + vfo.offsetHz
                    let newBW: Double
                    switch vfo.settings.mode.vfoReference {
                    case .center: newBW = abs(freqAtX - carrierF) * 2.0
                    case .lower:  newBW = max(100, freqAtX - carrierF)
                    case .upper:  newBW = vfo.settings.bandwidth
                    }
                    controller.setBandwidth(newBW, forVFO: targetID)
                default:
                    break
                }
            }
            .onEnded { _ in
                dragMode = .none
                dragVFOID = nil
                controller.saveConfig()
            }
    }

    @ViewBuilder
    private var spectrumContextMenu: some View {
        Button("Add Bookmark at Current Frequency") {
            controller.addCurrentFrequencyBookmark(name: "")
        }
        Button("Center View on Selected VFO") {
            if let vfo = controller.selectedVFO {
                controller.tune(to: controller.centerFrequency + vfo.offsetHz, forceMode: .center)
            }
        }
        Divider()
        Button("Auto-Range Spectrum dB") {
            controller.autoRangeFFT()
        }
        Button(controller.showWaterfall ? "Hide Waterfall" : "Show Waterfall") {
            controller.showWaterfall.toggle()
            controller.saveConfig()
        }
    }

    // MARK: - Coordinate Math Helpers

    private func freqToX(_ freqHz: Double, width: CGFloat) -> CGFloat {
        let span = max(1.0, highVisibleFreq - lowVisibleFreq)
        return CGFloat((freqHz - lowVisibleFreq) / span) * width
    }

    private func xToFreq(_ x: CGFloat, width: CGFloat) -> Double {
        let ratio = Double(x / max(1, width))
        return lowVisibleFreq + ratio * (highVisibleFreq - lowVisibleFreq)
    }

    private func vfoBounds(_ vfo: VFOInstanceModel) -> (low: Double, carrier: Double, high: Double) {
        let carrier = controller.centerFrequency + vfo.offsetHz
        let bw = vfo.settings.bandwidth
        switch vfo.settings.mode.vfoReference {
        case .center: return (carrier - bw * 0.5, carrier, carrier + bw * 0.5)
        case .lower:  return (carrier, carrier, carrier + bw)
        case .upper:  return (carrier - bw, carrier, carrier)
        }
    }

    private func buildSpectrumPath(bins: [Float], width: CGFloat, height: CGFloat, minDb: Double, dbRange: Double) -> Path {
        var path = Path()
        let n = bins.count
        guard n > 1, width > 2 else { return path }
        let sr = max(1.0, controller.effectiveSampleRate)
        let halfSR = sr * 0.5
        let lowRatio = max(0.0, min(1.0, (controller.viewOffset - controller.viewBandwidth * 0.5 + halfSR) / sr))
        let highRatio = max(lowRatio, min(1.0, (controller.viewOffset + controller.viewBandwidth * 0.5 + halfSR) / sr))

        let startF = lowRatio * Double(n - 1)
        let endF = highRatio * Double(n - 1)
        let spanF = max(1.0, endF - startF)

        let pixelSteps = min(Int(width), 1200)
        guard pixelSteps > 1 else { return path }

        for px in 0..<pixelSteps {
            let x = (CGFloat(px) / CGFloat(pixelSteps - 1)) * width
            let f0 = startF + (Double(px) / Double(pixelSteps)) * spanF
            let f1 = startF + (Double(px + 1) / Double(pixelSteps)) * spanF
            let i0 = max(0, min(n - 1, Int(floor(f0))))
            let i1 = max(i0, min(n - 1, Int(ceil(f1))))
            var peak: Float = -200
            for idx in i0...i1 {
                if bins[idx] > peak { peak = bins[idx] }
            }
            let norm = max(0.0, min(1.0, (Double(peak) - minDb) / dbRange))
            let y = height * CGFloat(1.0 - norm)
            if px == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }

    private func niceFrequencyStep(spanHz: Double, pixelWidth: Double) -> Double {
        let targetLabels = max(3.0, pixelWidth / 115.0)
        let rawStep = max(10.0, spanHz / targetLabels)
        let mag = pow(10.0, floor(log10(rawStep)))
        let norm = rawStep / mag
        let nice: Double
        if norm < 1.5 { nice = 1 }
        else if norm < 3.5 { nice = 2 }
        else if norm < 7.5 { nice = 5 }
        else { nice = 10 }
        return nice * mag
    }
}

/// Native custom vertical slider for SDR++'s Zoom / Max / Min column.
struct VerticalSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        GeometryReader { geo in
            let h = max(20, geo.size.height)
            let span = max(1e-9, range.upperBound - range.lowerBound)
            let norm = CGFloat(max(0, min(1, (value - range.lowerBound) / span)))
            let thumbY = h * (1.0 - norm)

            ZStack {
                Capsule()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 5)

                VStack {
                    Spacer(minLength: 0)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: max(2, h * norm))
                }

                Circle()
                    .fill(Color.white)
                    .shadow(radius: 1.5)
                    .frame(width: 13, height: 13)
                    .position(x: geo.size.width * 0.5, y: max(7, min(h - 7, thumbY)))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let ratio = 1.0 - Double(max(0, min(h, drag.location.y)) / h)
                        value = range.lowerBound + ratio * span
                    }
            )
        }
    }
}
