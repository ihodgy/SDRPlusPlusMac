import Foundation
import AVFoundation
import CoreAudio

public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let name: String
}

/// Jitter-buffered, adaptive-rate stereo audio ring buffer.
/// Eliminates underrun silence gaps, clock-drift skips, and wow/flutter between SDR and CoreAudio clocks.
public final class StereoAudioRingBuffer: @unchecked Sendable {
    private var buffer: [StereoSample]
    private let capacity: Int
    private let prebufferFrames: Int
    private let targetFillFrames: Double

    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var available: Int = 0
    private var isPrimed: Bool = false

    // Smooth fractional read phase & ultra-gentle PI clock-drift controller
    private var fracPos: Double = 0
    private var currentSample: StereoSample = StereoSample()
    private var nextSample: StereoSample = StereoSample()
    private var hasSeededSamples: Bool = false
    private var smoothedFill: Double = 0
    private var integralErr: Double = 0
    private var lastOutL: Float = 0
    private var lastOutR: Float = 0

    private let lock = NSLock()

    public init(sampleRate: Double = 48_000) {
        // 320 ms capacity, 80 ms target fill, 60 ms initial prebuffer
        let cap = max(8192, Int(round(sampleRate * 0.32)))
        self.capacity = cap
        self.prebufferFrames = Int(round(sampleRate * 0.06))
        self.targetFillFrames = sampleRate * 0.08
        self.smoothedFill = self.targetFillFrames
        self.buffer = [StereoSample](repeating: StereoSample(), count: cap)
    }

    public func clear() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        available = 0
        isPrimed = false
        fracPos = 0
        hasSeededSamples = false
        currentSample = StereoSample()
        nextSample = StereoSample()
        smoothedFill = targetFillFrames
        integralErr = 0
        lastOutL = 0
        lastOutR = 0
        lock.unlock()
    }

    public func write(_ samples: [StereoSample]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        let cap = capacity
        for s in samples {
            if available >= cap - 1 {
                // Only drop oldest if buffer hits full 320 ms ceiling
                readIndex = (readIndex + 1) % cap
                available -= 1
            }
            buffer[writeIndex] = s
            writeIndex = (writeIndex + 1) % cap
            available += 1
        }
        if !isPrimed && available >= prebufferFrames {
            isPrimed = true
            smoothedFill = Double(available)
        }
        lock.unlock()
    }

    /// Reads `count` stereo samples with gentle clock-drift tracking and click-free underrun fade.
    public func read(into left: UnsafeMutablePointer<Float>,
                     right: UnsafeMutablePointer<Float>,
                     count: Int,
                     gain: Float) {
        lock.lock()
        defer { lock.unlock() }

        guard isPrimed, available > 2 else {
            // Smoothly fade to zero instead of hard-dropping to silence (prevents clicks/flutter)
            var l = lastOutL
            var r = lastOutR
            for i in 0..<count {
                l *= 0.96
                r *= 0.96
                left[i] = l
                right[i] = r
            }
            lastOutL = l
            lastOutR = r
            if available == 0 {
                isPrimed = false
                hasSeededSamples = false
            }
            return
        }

        if !hasSeededSamples {
            currentSample = popSampleLocked()
            nextSample = popSampleLocked()
            fracPos = 0
            hasSeededSamples = true
        }

        // Ultra-slow fill-level smoothing (~4s time constant) + tiny crystal-drift trim (±0.06% max = < 1 cent, completely inaudible!)
        smoothedFill = smoothedFill * 0.996 + Double(available) * 0.004
        let fillError = (smoothedFill - targetFillFrames) / Double(capacity)
        integralErr = max(-0.0005, min(0.0005, integralErr + fillError * 0.000015))
        let rateTrim = max(-0.0006, min(0.0006, fillError * 0.0018 + integralErr))
        let step = 1.0 + rateTrim

        var outL = lastOutL
        var outR = lastOutR

        for i in 0..<count {
            while fracPos >= 1.0 {
                if available > 0 {
                    currentSample = nextSample
                    nextSample = popSampleLocked()
                    fracPos -= 1.0
                } else {
                    // Ran dry mid-block: re-enter prebuffer state smoothly
                    isPrimed = false
                    hasSeededSamples = false
                    for j in i..<count {
                        outL *= 0.96
                        outR *= 0.96
                        left[j] = outL
                        right[j] = outR
                    }
                    lastOutL = outL
                    lastOutR = outR
                    return
                }
            }

            let t = Float(fracPos)
            let sl = (currentSample.l + (nextSample.l - currentSample.l) * t) * gain
            let sr = (currentSample.r + (nextSample.r - currentSample.r) * t) * gain
            outL = max(-1.0, min(1.0, sl))
            outR = max(-1.0, min(1.0, sr))
            left[i] = outL
            right[i] = outR
            fracPos += step
        }

        lastOutL = outL
        lastOutR = outR
    }

    @inline(__always)
    private func popSampleLocked() -> StereoSample {
        let s = buffer[readIndex]
        readIndex = (readIndex + 1) % capacity
        available -= 1
        return s
    }
}

/// Native macOS CoreAudio Sink via AVAudioEngine with zero real-time heap allocations.
public final class CoreAudioSink: @unchecked Sendable {
    public private(set) var sampleRate: Double = 48_000
    public private(set) var isRunning: Bool = false

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private let lock = NSLock()

    private struct StreamEntry {
        let id: String
        let buffer: StereoAudioRingBuffer
        var volume: Float
        var muted: Bool
    }

    private var streams: [StreamEntry] = []
    // Pre-allocated real-time callback scratch buffers (zero allocations on audio thread)
    private var scratchL = [Float](repeating: 0, count: 8192)
    private var scratchR = [Float](repeating: 0, count: 8192)

    public var masterVolume: Float = 0.75
    public var masterMuted: Bool = false

    public private(set) var peakLevelL: Float = -90.0
    public private(set) var peakLevelR: Float = -90.0

    public init(sampleRate: Double = 48_000) {
        self.sampleRate = sampleRate
    }

    public func registerStream(id: String, volume: Float = 0.8, muted: Bool = false) {
        lock.lock()
        streams.removeAll { $0.id == id }
        streams.append(StreamEntry(id: id, buffer: StereoAudioRingBuffer(sampleRate: sampleRate), volume: volume, muted: muted))
        lock.unlock()
    }

    public func unregisterStream(id: String) {
        lock.lock()
        streams.removeAll { $0.id == id }
        lock.unlock()
    }

    public func setStreamVolume(id: String, volume: Float, muted: Bool) {
        lock.lock()
        if let idx = streams.firstIndex(where: { $0.id == id }) {
            streams[idx].volume = max(0, min(2.0, volume))
            streams[idx].muted = muted
        }
        lock.unlock()
    }

    public func enqueue(streamID: String, samples: [StereoSample]) {
        lock.lock()
        let buf = streams.first(where: { $0.id == streamID })?.buffer
        lock.unlock()
        buf?.write(samples)
    }

    public func clearAllBuffers() {
        lock.lock()
        let bufs = streams.map { $0.buffer }
        lock.unlock()
        for b in bufs { b.clear() }
    }

    public func start() throws {
        guard !isRunning else { return }
        clearAllBuffers()
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self else { return noErr }
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let frames = min(Int(frameCount), self.scratchL.count)
            for i in 0..<frames { outL[i] = 0; outR[i] = 0 }

            self.lock.lock()
            let mutedAll = self.masterMuted
            let mVol = self.masterVolume
            let activeStreams = self.streams
            self.lock.unlock()

            for entry in activeStreams {
                let effectiveGain: Float = (mutedAll || entry.muted) ? 0.0 : (entry.volume * mVol)
                self.scratchL.withUnsafeMutableBufferPointer { lPtr in
                    self.scratchR.withUnsafeMutableBufferPointer { rPtr in
                        entry.buffer.read(into: lPtr.baseAddress!, right: rPtr.baseAddress!, count: frames, gain: effectiveGain)
                    }
                }
                for i in 0..<frames {
                    outL[i] += self.scratchL[i]
                    outR[i] += self.scratchR[i]
                }
            }

            var pkL: Float = 1e-6
            var pkR: Float = 1e-6
            for i in 0..<frames {
                outL[i] = max(-1.0, min(1.0, outL[i]))
                outR[i] = max(-1.0, min(1.0, outR[i]))
                pkL = max(pkL, abs(outL[i]))
                pkR = max(pkR, abs(outR[i]))
            }
            self.peakLevelL = 20.0 * log10f(pkL)
            self.peakLevelR = 20.0 * log10f(pkR)
            return noErr
        }

        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
        isRunning = false
        clearAllBuffers()
    }

    public static func enumerateOutputDevices() -> [AudioOutputDevice] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize) == noErr else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var result: [AudioOutputDevice] = []
        for devID in deviceIDs {
            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(devID, &streamAddress, 0, nil, &streamSize) == noErr, streamSize > 0 {
                var nameAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceNameCFString,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var cfName: Unmanaged<CFString>?
                var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                if AudioObjectGetPropertyData(devID, &nameAddress, 0, nil, &nameSize, &cfName) == noErr,
                   let str = cfName?.takeRetainedValue() as String? {
                    result.append(AudioOutputDevice(id: devID, name: str))
                }
            }
        }
        return result
    }
}
