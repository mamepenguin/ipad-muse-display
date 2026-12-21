import AVFoundation
import Foundation

/// 24 kHz mono PCM16LE audio capture + playback engine for iOS 12+.
final class MuseAudioEngine: VoicePcmSource, VoicePcmSink {
    static let sampleRate: Double = 24000
    static let frameSamples = 960
    static let frameBytes = frameSamples * 2 // 1920 bytes = 40ms

    var onCaptureFrame: ((Data) -> Void)?
    var onLog: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    // engineLock serializes AVAudioEngine/AVAudioPlayerNode lifecycle and playback calls.
    // dataLock protects lightweight shared state and MUST NOT be held while calling AVAudioEngine.
    // Never acquire engineLock from the real-time input tap callback.
    private let engineLock = NSLock()
    private let dataLock = NSLock()
    private let lifecycleQueue = DispatchQueue(label: "muse.audio.lifecycle", qos: .userInitiated)

    private var converter: AVAudioConverter?
    private var captureBytes: [UInt8] = []
    private var playerAttached = false
    private var started = false
    private var configObserver: NSObjectProtocol?
    private var restartScheduled = false
    private var suppressConfigUntil: TimeInterval = 0
    private var lastRestartAt: TimeInterval = 0
    private var formatMismatchRetries = 0
    private var sessionConfigured = false
    private var playbackGeneration: UInt64 = 0
    private var frameQueue: [Data] = []
    private let frameSem = DispatchSemaphore(value: 0)
    private var capturingForCall = false
    private var muted = false
    private var _lastInputRms = 0
    private var _inputCallbackCount = 0

    private var preRollFrames: [Data] = []
    private let maxPreRollFrames = 38 // ~1.52s

    let queueCapacityBytes = 24000 * 2 * 5
    private var _queuedBytes = 0
    var queuedBytes: Int {
        dataLock.lock()
        defer { dataLock.unlock() }
        return _queuedBytes
    }

    var isEngineRunning: Bool {
        return engine.isRunning
    }

    var lastInputRms: Int {
        dataLock.lock()
        defer { dataLock.unlock() }
        return _lastInputRms
    }

    var inputCallbackCount: Int {
        dataLock.lock()
        defer { dataLock.unlock() }
        return _inputCallbackCount
    }

    var isMuted: Bool {
        dataLock.lock()
        defer { dataLock.unlock() }
        return muted
    }

    func setMuted(_ value: Bool) {
        dataLock.lock()
        muted = value
        dataLock.unlock()
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func installConfigObserverIfNeeded() {
        dataLock.lock()
        let alreadyInstalled = (configObserver != nil)
        dataLock.unlock()
        guard !alreadyInstalled else { return }

        let obs = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            let now = Date().timeIntervalSinceReferenceDate
            self.dataLock.lock()
            let suppressed = now < self.suppressConfigUntil
            self.dataLock.unlock()
            if suppressed {
                return
            }
            if self.engine.isRunning {
                self.onLog?("AVAudioEngine configuration changed (still running)")
                return
            }
            self.scheduleRestart(reason: "AVAudioEngine stopped on configuration change")
        }
        dataLock.lock()
        configObserver = obs
        dataLock.unlock()
    }

    private func scheduleRestart(reason: String) {
        let now = Date().timeIntervalSinceReferenceDate
        dataLock.lock()
        if restartScheduled || (now - lastRestartAt) < 0.8 {
            dataLock.unlock()
            return
        }
        restartScheduled = true
        lastRestartAt = now
        dataLock.unlock()

        onLog?("\(reason) — restarting AudioEngine")
        lifecycleQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self else { return }
            self.dataLock.lock()
            self.restartScheduled = false
            self.dataLock.unlock()
            self.restart { [weak self] err in
                self?.onLog?("AudioEngine restart error: \(err.localizedDescription)")
            }
        }
    }

    @discardableResult
    func start(onError: @escaping (Error) -> Void) -> Bool {
        installConfigObserverIfNeeded()
        engineLock.lock()
        defer { engineLock.unlock() }
        return startLocked(onError: onError)
    }

    private func startLocked(onError: @escaping (Error) -> Void) -> Bool {
        if started && engine.isRunning {
            return true
        }

        if started {
            teardownEngineLocked()
        }

        dataLock.lock()
        suppressConfigUntil = Date().timeIntervalSinceReferenceDate + 0.8
        dataLock.unlock()

        let session = AVAudioSession.sharedInstance()
        do {
            if !sessionConfigured || session.category != .playAndRecord || session.mode != .default {
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
                try session.setPreferredIOBufferDuration(0.02)
                sessionConfigured = true
            }
            try session.setActive(true)
        } catch {
            onError(error)
            return false
        }

        if !playerAttached {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: playFormat)
            playerAttached = true
        }

        let inputNode = engine.inputNode
        let inFormat = inputNode.inputFormat(forBus: 0)
        let outFormat = inputNode.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              outFormat.sampleRate > 0, outFormat.channelCount > 0 else {
            onError(NSError(
                domain: "MuseAudio",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid hardware input format (in=\(inFormat.sampleRate)Hz/\(inFormat.channelCount)ch, out=\(outFormat.sampleRate)Hz/\(outFormat.channelCount)ch)"]
            ))
            return false
        }

        // Guard against transient sample-rate mismatch during route/config transitions on iOS 12.
        if abs(inFormat.sampleRate - outFormat.sampleRate) > 1.0 || inFormat.channelCount != outFormat.channelCount {
            onLog?(String(format: "AudioEngine format mismatch (in=%.0fHz/%uch out=%.0fHz/%uch) — resetting and retrying", inFormat.sampleRate, inFormat.channelCount, outFormat.sampleRate, outFormat.channelCount))
            engine.reset()
            engine.detach(playerNode)
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: playFormat)
            playerAttached = true
            let retryIn = engine.inputNode.inputFormat(forBus: 0)
            let retryOut = engine.inputNode.outputFormat(forBus: 0)
            guard retryIn.sampleRate > 0, retryIn.channelCount > 0,
                  abs(retryIn.sampleRate - retryOut.sampleRate) <= 1.0,
                  retryIn.channelCount == retryOut.channelCount else {
                if formatMismatchRetries < 3 {
                    formatMismatchRetries += 1
                    lifecycleQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        self?.restart { [weak self] err in
                            self?.onLog?("AudioEngine restart error: \(err.localizedDescription)")
                        }
                    }
                }
                return false
            }
        }
        formatMismatchRetries = 0

        dataLock.lock()
        converter = AVAudioConverter(from: inFormat, to: targetFormat)
        dataLock.unlock()

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.handleInputBuffer(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
            if engine.isRunning {
                playerNode.play()
            }
            started = true
            dataLock.lock()
            suppressConfigUntil = Date().timeIntervalSinceReferenceDate + 0.8
            dataLock.unlock()
            onLog?(String(format: "AudioEngine running (in=%.0fHz/%uch, route=%@)", inFormat.sampleRate, inFormat.channelCount, session.currentRoute.outputs.map { $0.portName }.joined(separator: ",")))
            return true
        } catch {
            inputNode.removeTap(onBus: 0)
            started = false
            onError(error)
            return false
        }
    }

    private func teardownEngineLocked() {
        engine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        engine.stop()
        started = false
        dataLock.lock()
        playbackGeneration &+= 1
        _queuedBytes = 0
        captureBytes.removeAll(keepingCapacity: true)
        dataLock.unlock()
    }

    func restart(onError: @escaping (Error) -> Void) {
        installConfigObserverIfNeeded()
        engineLock.lock()
        defer { engineLock.unlock() }
        teardownEngineLocked()
        _ = startLocked(onError: onError)
    }

    func beginCall(usePreRoll: Bool) {
        if !engine.isRunning {
            _ = start { [weak self] err in
                self?.onLog?("AudioEngine start on call error: \(err.localizedDescription)")
            }
        }
        dataLock.lock()
        frameQueue.removeAll()
        if usePreRoll && !preRollFrames.isEmpty {
            frameQueue.append(contentsOf: preRollFrames)
            for _ in preRollFrames {
                frameSem.signal()
            }
        }
        preRollFrames.removeAll()
        capturingForCall = true
        dataLock.unlock()
    }

    func endCall() {
        dataLock.lock()
        capturingForCall = false
        frameQueue.removeAll()
        dataLock.unlock()
        _ = flushPcm()
    }

    func nextFrame(timeout: TimeInterval) -> Data? {
        while true {
            dataLock.lock()
            if !frameQueue.isEmpty {
                let first = frameQueue.removeFirst()
                dataLock.unlock()
                return first
            }
            dataLock.unlock()
            if frameSem.wait(timeout: .now() + timeout) == .timedOut {
                return nil
            }
        }
    }

    func backlogBytes() -> Int? {
        dataLock.lock()
        defer { dataLock.unlock() }
        return frameQueue.count * Self.frameBytes
    }

    func writePcm(_ pcm: Data) -> Int {
        return writePcm(pcm, trackForGate: true)
    }

    private func writePcm(_ pcm: Data, trackForGate: Bool) -> Int {
        let sampleCount = pcm.count / 2
        guard sampleCount > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let ch = buf.floatChannelData?[0] else {
            return queuedBytes
        }
        buf.frameLength = AVAudioFrameCount(sampleCount)
        pcm.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<sampleCount {
                let lo = UInt16(ptr[i * 2])
                let hi = UInt16(ptr[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                ch[i] = Float(sample) / 32768.0
            }
        }

        let byteCount = sampleCount * 2
        engineLock.lock()
        defer { engineLock.unlock() }

        guard started && engine.isRunning else {
            scheduleRestart(reason: "writePcm while AudioEngine stopped")
            dataLock.lock()
            let cur = _queuedBytes
            dataLock.unlock()
            return cur
        }

        dataLock.lock()
        if trackForGate {
            _queuedBytes += byteCount
        }
        let total = _queuedBytes
        let gen = playbackGeneration
        dataLock.unlock()

        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(buf) { [weak self] in
            guard let self = self, trackForGate else { return }
            self.dataLock.lock()
            if self.playbackGeneration == gen {
                self._queuedBytes = max(0, self._queuedBytes - byteCount)
            }
            self.dataLock.unlock()
        }
        return total
    }

    @discardableResult
    func flushPcm() -> Int {
        engineLock.lock()
        defer { engineLock.unlock() }

        dataLock.lock()
        let dropped = _queuedBytes
        _queuedBytes = 0
        playbackGeneration &+= 1
        dataLock.unlock()

        if started && engine.isRunning {
            playerNode.stop()
            if engine.isRunning {
                playerNode.play()
            }
        } else if started {
            scheduleRestart(reason: "flushPcm while AudioEngine stopped")
        }
        return dropped
    }

    func playChime(startHz: Double, endHz: Double, duration: Double = 0.09, amplitude: Double = 5500.0) {
        let count = Int(Self.sampleRate * duration)
        guard count > 0 else { return }
        var pcm = Data(capacity: count * 2)
        var phase = 0.0
        for i in 0..<count {
            let t = Double(i) / Double(count)
            let freq = startHz + (endHz - startHz) * t
            phase += 2.0 * Double.pi * freq / Self.sampleRate
            let env = sin(Double.pi * t)
            let sample = Int16(max(-32767, min(32767, sin(phase) * env * amplitude)))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        // Do not count local chimes in queuedBytes so half-duplex gating never drops opening speech.
        _ = writePcm(pcm, trackForGate: false)
    }

    private func handleInputBuffer(_ buffer: AVAudioPCMBuffer) {
        dataLock.lock()
        var activeConverter = converter
        if activeConverter == nil || activeConverter!.inputFormat != buffer.format {
            activeConverter = AVAudioConverter(from: buffer.format, to: targetFormat)
            converter = activeConverter
        }
        dataLock.unlock()
        guard let converter = activeConverter else { return }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outCap = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else {
            return
        }

        let sampleCount = Int(outBuf.frameLength)
        let newBytes = sampleCount * 2
        let isMutedNow = isMuted

        var framesToEmit: [Data] = []
        var rms = 0
        if !isMutedNow {
            var sumSq: Double = 0
            for i in 0..<sampleCount {
                let d = Double(int16Ptr[i])
                sumSq += d * d
            }
            rms = Int((sumSq / Double(sampleCount)).squareRoot())
        }

        dataLock.lock()
        _inputCallbackCount += 1
        _lastInputRms = rms
        if isMutedNow {
            captureBytes.append(contentsOf: repeatElement(0, count: newBytes))
        } else {
            let rawPtr = UnsafeRawBufferPointer(start: int16Ptr, count: newBytes)
            captureBytes.append(contentsOf: rawPtr)
        }

        while captureBytes.count >= Self.frameBytes {
            let frame = Data(captureBytes[0..<Self.frameBytes])
            captureBytes.removeFirst(Self.frameBytes)

            let inCall = capturingForCall
            if inCall {
                if frameQueue.count < 100 {
                    frameQueue.append(frame)
                    frameSem.signal()
                }
            } else {
                preRollFrames.append(frame)
                if preRollFrames.count > maxPreRollFrames {
                    preRollFrames.removeFirst()
                }
                if !isMutedNow {
                    framesToEmit.append(frame)
                }
            }
        }
        dataLock.unlock()

        for frame in framesToEmit {
            onCaptureFrame?(frame)
        }
    }
}
