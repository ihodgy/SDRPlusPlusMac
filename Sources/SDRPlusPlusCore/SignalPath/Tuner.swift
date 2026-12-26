import Foundation

/// Faithful port of SDR++ `tuner::normalTuning` and `tuner::centerTuning` (core/src/gui/tuner.cpp)
public struct TunerState: Equatable, Sendable {
    public var centerFrequency: Double
    public var bandwidth: Double
    public var viewBandwidth: Double
    public var viewOffset: Double
    public var vfoOffset: Double
    public var vfoBandwidth: Double

    public init(centerFrequency: Double,
                bandwidth: Double,
                viewBandwidth: Double,
                viewOffset: Double,
                vfoOffset: Double,
                vfoBandwidth: Double) {
        self.centerFrequency = centerFrequency
        self.bandwidth = bandwidth
        self.viewBandwidth = viewBandwidth
        self.viewOffset = viewOffset
        self.vfoOffset = vfoOffset
        self.vfoBandwidth = vfoBandwidth
    }

    public var vfoFrequency: Double {
        centerFrequency + vfoOffset
    }
}

public enum SDRTuner {
    public static func tune(mode: TuningMode, targetFrequency freq: Double, state: inout TunerState) {
        let clampedFreq = max(0, freq)
        switch mode {
        case .center:
            state.vfoOffset = 0
            state.viewOffset = 0
            state.centerFrequency = clampedFreq
        case .normal:
            normalTuning(targetFrequency: clampedFreq, state: &state)
        }
    }

    public static func normalTuning(targetFrequency freq: Double, state: inout TunerState) {
        let bw = max(1_000, state.bandwidth)
        let viewBW = min(bw, max(1_000, state.viewBandwidth))
        let currentTune = state.centerFrequency + state.vfoOffset
        let delta = freq - currentTune

        let newVFO = state.vfoOffset + delta
        let vfoBW = state.vfoBandwidth
        let vfoBottom = newVFO - vfoBW * 0.5
        let vfoTop = newVFO + vfoBW * 0.5

        let viewBottom = state.viewOffset - viewBW * 0.5
        let viewTop = state.viewOffset + viewBW * 0.5

        let bottom = -bw * 0.5
        let top = bw * 0.5

        // VFO still fits inside the current view
        if vfoBottom > viewBottom && vfoTop < viewTop {
            state.vfoOffset = newVFO
            return
        }

        // VFO too low for current SDR bandwidth -> re-tune SDR center frequency
        if vfoBottom < bottom {
            state.viewOffset = (bw * 0.5) - (viewBW * 0.5)
            let newVFOOffset = (bw * 0.5) - (vfoBW * 0.5) - (viewBW * 0.1)
            state.vfoOffset = newVFOOffset
            state.centerFrequency = max(0, freq - newVFOOffset)
            return
        }

        // VFO too high for current SDR bandwidth -> re-tune SDR center frequency
        if vfoTop > top {
            state.viewOffset = (viewBW * 0.5) - (bw * 0.5)
            let newVFOOffset = (vfoBW * 0.5) - (bw * 0.5) + (viewBW * 0.1)
            state.vfoOffset = newVFOOffset
            state.centerFrequency = max(0, freq - newVFOOffset)
            return
        }

        // VFO is still within SDR bandwidth but outside zoomed view
        if delta < 0 {
            let newViewOff = vfoTop - (viewBW * 0.5) + (viewBW * 0.1)
            if newViewOff - viewBW * 0.5 > bottom {
                state.viewOffset = newViewOff
                state.vfoOffset = newVFO
                return
            }
            state.viewOffset = (bw * 0.5) - (viewBW * 0.5)
            let newVFOOffset = (bw * 0.5) - (vfoBW * 0.5) - (viewBW * 0.1)
            state.vfoOffset = newVFOOffset
            state.centerFrequency = max(0, freq - newVFOOffset)
        } else {
            let newViewOff = vfoBottom + (viewBW * 0.5) - (viewBW * 0.1)
            if newViewOff + viewBW * 0.5 < top {
                state.viewOffset = newViewOff
                state.vfoOffset = newVFO
                return
            }
            state.viewOffset = (viewBW * 0.5) - (bw * 0.5)
            let newVFOOffset = (vfoBW * 0.5) - (bw * 0.5) + (viewBW * 0.1)
            state.vfoOffset = newVFOOffset
            state.centerFrequency = max(0, freq - newVFOOffset)
        }
    }
}
