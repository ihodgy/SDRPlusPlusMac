import Foundation

// MARK: - Recorder Module (SDR++ misc_modules/recorder)

public enum RecordingMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case baseband = "Baseband (IQ)"
    case audio = "Audio"
    public var id: String { rawValue }
}

public enum WAVSampleFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case int16 = "Int16"
    case float32 = "Float32"
    public var id: String { rawValue }

    public var bitsPerSample: UInt16 {
        switch self {
        case .int16: return 16
        case .float32: return 32
        }
    }

    public var audioFormatCode: UInt16 {
        switch self {
        case .int16: return 1 // PCM
        case .float32: return 3 // IEEE Float
        }
    }
}

public final class WAVRecorder: @unchecked Sendable {
    public private(set) var isRecording: Bool = false
    public private(set) var currentFileURL: URL?
    public private(set) var samplesWritten: UInt64 = 0
    public private(set) var bytesWritten: UInt64 = 0
    public private(set) var recordingSampleRate: Double = 48_000

    private var fileHandle: FileHandle?
    private var format: WAVSampleFormat = .int16
    private var channels: UInt16 = 2
    private let lock = NSLock()

    public init() {}

    public var durationSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return recordingSampleRate > 0 ? Double(samplesWritten) / recordingSampleRate : 0
    }

    public static func expandTemplate(_ template: String,
                                      mode: RecordingMode,
                                      frequencyHz: Double,
                                      useUTC: Bool) -> String {
        let cal = useUTC ? Calendar(identifier: .gregorian) : Calendar.current
        let tz = useUTC ? TimeZone(secondsFromGMT: 0)! : TimeZone.current
        let comps = cal.dateComponents(in: tz, from: Date())
        let typeTag = (mode == .baseband) ? "baseband" : "audio"
        let freqTag = "\(Int64(frequencyHz.rounded()))Hz"

        var out = template
        out = out.replacingOccurrences(of: "$t", with: typeTag)
        out = out.replacingOccurrences(of: "$f", with: freqTag)
        out = out.replacingOccurrences(of: "$h", with: String(format: "%02d", comps.hour ?? 0))
        out = out.replacingOccurrences(of: "$m", with: String(format: "%02d", comps.minute ?? 0))
        out = out.replacingOccurrences(of: "$s", with: String(format: "%02d", comps.second ?? 0))
        out = out.replacingOccurrences(of: "$d", with: String(format: "%02d", comps.day ?? 1))
        out = out.replacingOccurrences(of: "$M", with: String(format: "%02d", comps.month ?? 1))
        out = out.replacingOccurrences(of: "$y", with: String(format: "%04d", comps.year ?? 2026))
        if !out.lowercased().hasSuffix(".wav") { out += ".wav" }
        return out
    }

    public func start(directory: URL,
                      filename: String,
                      sampleRate: Double,
                      channels: UInt16 = 2,
                      format: WAVSampleFormat = .int16) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        if isRecording { stopLocked() }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(filename)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)

        self.fileHandle = handle
        self.format = format
        self.channels = channels
        self.recordingSampleRate = max(1_000, sampleRate)
        self.samplesWritten = 0
        self.bytesWritten = 0
        self.currentFileURL = url

        // Write placeholder 44-byte WAV header
        let header = buildWAVHeader(dataBytes: 0, sampleRate: UInt32(recordingSampleRate.rounded()),
                                    channels: channels, format: format)
        try handle.write(contentsOf: header)
        isRecording = true
        return url
    }

    public func writeComplex(_ samples: [ComplexFloat], count: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard isRecording, let handle = fileHandle, count > 0 else { return }

        var data: Data
        switch format {
        case .int16:
            var ints = [Int16](repeating: 0, count: count * 2)
            for i in 0..<count {
                ints[i * 2] = Int16(clamping: Int(max(-1.0, min(1.0, samples[i].re)) * 32767.0))
                ints[i * 2 + 1] = Int16(clamping: Int(max(-1.0, min(1.0, samples[i].im)) * 32767.0))
            }
            data = ints.withUnsafeBufferPointer { Data(buffer: $0) }
        case .float32:
            var floats = [Float](repeating: 0, count: count * 2)
            for i in 0..<count {
                floats[i * 2] = samples[i].re
                floats[i * 2 + 1] = samples[i].im
            }
            data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        }

        try? handle.write(contentsOf: data)
        samplesWritten += UInt64(count)
        bytesWritten += UInt64(data.count)
    }

    public func writeStereo(_ samples: [StereoSample], stereo: Bool, ignoreSilence: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard isRecording, let handle = fileHandle, !samples.isEmpty else { return }

        if ignoreSilence {
            var peak: Float = 0
            for s in samples { peak = max(peak, max(abs(s.l), abs(s.r))) }
            if peak < 1e-5 { return }
        }

        let count = samples.count
        var data: Data
        switch format {
        case .int16:
            if stereo {
                var ints = [Int16](repeating: 0, count: count * 2)
                for i in 0..<count {
                    ints[i * 2] = Int16(clamping: Int(max(-1.0, min(1.0, samples[i].l)) * 32767.0))
                    ints[i * 2 + 1] = Int16(clamping: Int(max(-1.0, min(1.0, samples[i].r)) * 32767.0))
                }
                data = ints.withUnsafeBufferPointer { Data(buffer: $0) }
            } else {
                var ints = [Int16](repeating: 0, count: count)
                for i in 0..<count {
                    let m = (samples[i].l + samples[i].r) * 0.5
                    ints[i] = Int16(clamping: Int(max(-1.0, min(1.0, m)) * 32767.0))
                }
                data = ints.withUnsafeBufferPointer { Data(buffer: $0) }
            }
        case .float32:
            if stereo {
                var floats = [Float](repeating: 0, count: count * 2)
                for i in 0..<count {
                    floats[i * 2] = samples[i].l
                    floats[i * 2 + 1] = samples[i].r
                }
                data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
            } else {
                var floats = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    floats[i] = (samples[i].l + samples[i].r) * 0.5
                }
                data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
            }
        }

        try? handle.write(contentsOf: data)
        samplesWritten += UInt64(count)
        bytesWritten += UInt64(data.count)
    }

    public func stop() {
        lock.lock()
        stopLocked()
        lock.unlock()
    }

    private func stopLocked() {
        guard isRecording, let handle = fileHandle else { return }
        let header = buildWAVHeader(
            dataBytes: UInt32(min(bytesWritten, UInt64(UInt32.max - 36))),
            sampleRate: UInt32(recordingSampleRate.rounded()),
            channels: channels,
            format: format
        )
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: header)
        try? handle.close()
        fileHandle = nil
        isRecording = false
    }

    private func buildWAVHeader(dataBytes: UInt32, sampleRate: UInt32, channels: UInt16, format: WAVSampleFormat) -> Data {
        var d = Data(capacity: 44)
        let blockAlign = channels * (format.bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let chunkSize = 36 &+ dataBytes

        func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }

        d.append(contentsOf: "RIFF".utf8)
        appendU32(chunkSize)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(format.audioFormatCode)
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(format.bitsPerSample)
        d.append(contentsOf: "data".utf8)
        appendU32(dataBytes)
        return d
    }
}
