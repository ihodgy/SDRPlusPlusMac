import Foundation

/// Frequency Scanner state machine mirroring SDR++ `misc_modules/scanner`.
public enum ScannerStatus: String, Sendable {
    case idle = "Idle"
    case scanning = "Scanning"
    case tuning = "Tuning"
    case receiving = "Receiving"
}

public final class ScannerEngine: @unchecked Sendable {
    public var startFreqHz: Double = 99_000_000
    public var stopFreqHz: Double = 101_000_000
    public var intervalHz: Double = 50_000
    public var passbandRatio: Double = 50.0 // %
    public var tuningTimeMs: Int = 250
    public var lingerTimeMs: Int = 1000
    public var thresholdDb: Float = -50.0

    public private(set) var isRunning: Bool = false
    public private(set) var status: ScannerStatus = .idle
    public private(set) var currentFreqHz: Double = 99_000_000

    private var scanUp: Bool = true
    private var lastTuneDate: Date = .distantPast
    private var lastSignalDate: Date = .distantPast
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "SDRPlusPlus.Scanner")

    public var onTune: ((Double) -> Void)?
    public var onQueryMaxLevelInPassband: ((_ freqHz: Double, _ passbandRatio: Double) -> Float?)?
    public var onStatusUpdate: ((ScannerStatus, Double) -> Void)?

    public init() {}

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.currentFreqHz = self.startFreqHz
            self.status = .tuning
            self.lastTuneDate = Date()
            self.onTune?(self.currentFreqHz)
            self.onStatusUpdate?(.tuning, self.currentFreqHz)

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
            t.setEventHandler { [weak self] in
                self?.tick()
            }
            self.timer = t
            t.resume()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            self.isRunning = false
            self.status = .idle
            self.onStatusUpdate?(.idle, self.currentFreqHz)
        }
    }

    public func skipBackward() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.scanUp = false
            self.stepFrequency()
        }
    }

    public func skipForward() {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.scanUp = true
            self.stepFrequency()
        }
    }

    private func stepFrequency() {
        let step = max(100, intervalHz)
        if scanUp {
            currentFreqHz += step
            if currentFreqHz > stopFreqHz { currentFreqHz = startFreqHz }
        } else {
            currentFreqHz -= step
            if currentFreqHz < startFreqHz { currentFreqHz = stopFreqHz }
        }
        status = .tuning
        lastTuneDate = Date()
        onTune?(currentFreqHz)
        onStatusUpdate?(status, currentFreqHz)
    }

    private func tick() {
        guard isRunning else { return }
        let now = Date()

        if status == .tuning {
            if now.timeIntervalSince(lastTuneDate) * 1000.0 >= Double(tuningTimeMs) {
                status = .scanning
                onStatusUpdate?(status, currentFreqHz)
            }
            return
        }

        let peakDb = onQueryMaxLevelInPassband?(currentFreqHz, passbandRatio) ?? -150.0
        if peakDb >= thresholdDb {
            lastSignalDate = now
            if status != .receiving {
                status = .receiving
                onStatusUpdate?(status, currentFreqHz)
            }
            return
        }

        if status == .receiving {
            if now.timeIntervalSince(lastSignalDate) * 1000.0 < Double(lingerTimeMs) {
                return
            }
        }

        stepFrequency()
    }
}
