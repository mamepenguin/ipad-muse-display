import AVFoundation
import Foundation
import UIKit

enum MuseRuntimeState {
    case unpaired
    case connecting(String)
    case standby(museName: String?, vmId: String)
    case calling
    case thinking
    case speaking
    case error(String)
}

protocol MuseRuntimeDelegate: AnyObject {
    func runtime(_ runtime: MuseRuntime, didUpdateState state: MuseRuntimeState)
    func runtime(_ runtime: MuseRuntime, didUpdateTranscript text: String, isFinal: Bool)
    func runtime(_ runtime: MuseRuntime, didUpdateMicLevel rms: Int)
    func runtime(_ runtime: MuseRuntime, didUpdateSilenceCountdown seconds: Int?)
    func runtime(_ runtime: MuseRuntime, didUpdateDisplayCard text: String)
    func runtime(_ runtime: MuseRuntime, didUpdateMedia snapshot: MediaSnapshot)
    func runtime(_ runtime: MuseRuntime, didUpdateAvatar assets: AvatarAssets)
    func runtime(_ runtime: MuseRuntime, didUpdateChatMessage text: String, isDone: Bool)
    func runtime(_ runtime: MuseRuntime, didReceiveChatImage data: Data, caption: String)
    func runtime(_ runtime: MuseRuntime, didUpdateAgentActivity text: String?)
    func runtime(_ runtime: MuseRuntime, didLog line: String)
}

final class MuseRuntime {
    weak var delegate: MuseRuntimeDelegate?

    let store: GadgetStateStore
    let identity: GadgetIdentity
    let audio = MuseAudioEngine()
    let media = MediaPlaybackController()
    private(set) var wakeWord: WakeWordRunner

    private let startedAt = Date()
    private let lock = NSLock()
    private var running = false
    private var currentSession: LinkSession?
    private var chatSubscriber: MainChatSubscriber?
    private var prewarmedVoiceSession: LinkSession?
    private var prewarmScheduled = false
    private var currentCall: RealtimeVoiceCall?
    private var activeTranscript = ""
    private var currentVmId = ""
    private var currentVmAuthToken = ""
    private var currentNoiseHost = ServerHosts.defaultNoiseHost
    private var currentNodeId = ""
    private var currentDeviceDesc: DeviceDescription?
    private var currentMuseName: String?
    private var currentAvatarAssets = AvatarAssets()
    private var lastTokenRefreshAttempt: Int64 = 0
    private var lastWakeAttempt: Int64 = 0
    private var audioStarted = false
    private var observersInstalled = false
    private var voiceSpeaking = false
    private var voiceWorking = false

    private static let tokenRefreshIntervalSec: Int64 = 2 * 3600 + 50 * 60 // 2h50m (< 3h)
    static let wakeSensitivityKey = "muse_ww_sensitivity"
    static let wakeEnabledKey = "muse_ww_enabled"

    init(store: GadgetStateStore) {
        self.store = store
        let legacySuffix = UserDefaults.standard.string(forKey: MuseBleConstants.legacySuffixKey)
        self.identity = store.loadOrCreateIdentity(preferredSuffix: legacySuffix)

        let savedSens = UserDefaults.standard.object(forKey: Self.wakeSensitivityKey) as? Int ?? 1
        self.wakeWord = WakeWordRunner(sensitivity: savedSens)
        if let enabled = UserDefaults.standard.object(forKey: Self.wakeEnabledKey) as? Bool {
            self.wakeWord.setEnabled(enabled)
        }
        wireWakeWordCallback(self.wakeWord)

        audio.onLog = { [weak self] line in
            self?.log(line)
        }
        audio.onCaptureFrame = { [weak self] frame in
            guard let self = self else { return }
            if !self.isCalling() {
                self.wakeWord.feed24kFrame(frame)
            }
        }
        wireMediaCallbacks()
        installSystemObservers()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    var isWakeEnabled: Bool {
        if let val = UserDefaults.standard.object(forKey: Self.wakeEnabledKey) as? Bool {
            return val
        }
        return true
    }

    var wakeSensitivity: Int {
        return UserDefaults.standard.object(forKey: Self.wakeSensitivityKey) as? Int ?? 1
    }

    var currentDisplayCard: String {
        return store.loadDisplayCard()
    }

    var isPrewarmedReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return prewarmedVoiceSession?.isReadyAndOpen == true
    }

    var avatarAssets: AvatarAssets {
        lock.lock()
        defer { lock.unlock() }
        return currentAvatarAssets
    }

    func setWakeEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.wakeEnabledKey)
        wakeWord.setEnabled(enabled && !isCalling())
    }

    func setWakeSensitivity(_ sensitivity: Int) {
        let clamped = max(0, min(2, sensitivity))
        UserDefaults.standard.set(clamped, forKey: Self.wakeSensitivityKey)
        let enabled = isWakeEnabled && !isCalling()
        let next = WakeWordRunner(sensitivity: clamped)
        next.setEnabled(enabled)
        wireWakeWordCallback(next)
        lock.lock()
        self.wakeWord = next
        lock.unlock()
        log("WakeWord sensitivity set to \(clamped) (ready=\(next.isAvailable))")
    }

    func startAudioIfNeeded() {
        lock.lock()
        if audioStarted && audio.isEngineRunning {
            lock.unlock()
            return
        }
        audioStarted = true
        lock.unlock()

        let ok = audio.start { [weak self] err in
            self?.lock.lock()
            self?.audioStarted = false
            self?.lock.unlock()
            self?.log("AudioEngine start error: \(err.localizedDescription)")
        }
        if ok {
            log("AudioEngine started (24kHz mono PCM16LE)")
        } else {
            lock.lock()
            audioStarted = false
            lock.unlock()
        }
        if wakeWord.isAvailable {
            log("WakeWord engine ready (\"Hey Muse\", sens=\(wakeSensitivity))")
        } else {
            log("WakeWord engine FAILED: \(wakeWord.lastError)")
        }
    }

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        // Load cached avatar immediately for instant display on boot.
        if let pairing = store.loadPairing() {
            let cached = AvatarSync.loadCached(baseDir: store.baseDirectory, ownerKey: ownerKey(for: pairing))
            if cached.hasAnyMedia {
                lock.lock()
                currentAvatarAssets = cached
                lock.unlock()
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.runtime(self, didUpdateAvatar: cached)
                }
            }
        }

        startAudioIfNeeded()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            let ww = self.wakeWord.stats()
            self.log(String(
                format: "Diag@3s: eng=%@ cb=%d rms=%d ww=%@ sens=%d avg=%.2fms peak=%.2f",
                self.audio.isEngineRunning ? "RUN" : "STOP",
                self.audio.inputCallbackCount,
                self.audio.lastInputRms,
                ww.available ? (ww.enabled ? "ON" : "OFF") : "N/A",
                self.wakeSensitivity,
                ww.avgMs,
                ww.peakScore
            ))
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        lock.lock()
        running = false
        let call = currentCall
        let session = currentSession
        let chatSub = chatSubscriber
        chatSubscriber = nil
        let prewarm = prewarmedVoiceSession
        prewarmedVoiceSession = nil
        lock.unlock()
        call?.requestHangup(reason: "service_stop")
        chatSub?.stop()
        prewarm?.stop()
        session?.stop()
    }

    func toggleCall() {
        if isCalling() {
            endVoiceCall()
        } else {
            startVoiceCall(usePreRoll: false)
        }
    }

    func bargeIn() {
        lock.lock()
        let call = currentCall
        lock.unlock()
        call?.bargeIn()
    }

    func startVoiceCall(usePreRoll: Bool) {
        lock.lock()
        guard currentCall == nil,
              let controlSession = currentSession,
              controlSession.isReadyAndOpen,
              let desc = currentDeviceDesc,
              !currentVmId.isEmpty,
              !currentVmAuthToken.isEmpty else {
            let hasSession = (currentSession?.isReadyAndOpen == true)
            lock.unlock()
            if !hasSession {
                log("Cannot start call: Noise link is not ready")
            }
            return
        }
        let vmId = currentVmId
        let vmToken = currentVmAuthToken
        let noiseHost = currentNoiseHost
        let nodeId = currentNodeId.isEmpty ? identity.setupNodeId : currentNodeId
        activeTranscript = ""

        // Reuse prewarmed voice session when available to eliminate handshake latency.
        let reusedSession: LinkSession?
        if let warm = prewarmedVoiceSession, warm.isReadyAndOpen {
            reusedSession = warm
            prewarmedVoiceSession = nil
        } else {
            prewarmedVoiceSession?.stop()
            prewarmedVoiceSession = nil
            reusedSession = nil
        }

        let voiceSession = reusedSession ?? LinkSession(
            noiseHost: noiseHost,
            vmId: vmId,
            vmAuthToken: vmToken,
            device: desc,
            registerDevice: false,
            appId: "hatch-web",
            onRegistered: { _ in },
            onLog: { [weak self] line in self?.log(line) },
            onCommand: { _, _ in ["ok": false, "error": "unsupported"] }
        )

        let call = RealtimeVoiceCall(
            session: voiceSession,
            deviceId: nodeId,
            silenceTimer: CallSilenceTimer(timeoutSeconds: 12.0, warnSeconds: 5.0) { [weak self] seconds in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.delegate?.runtime(self, didUpdateSilenceCountdown: seconds)
                }
            },
            halfDuplex: true
        ) { [weak self] ev in
            self?.handleVoiceEvent(ev)
        }
        currentCall = call
        lock.unlock()

        media.callWillStart()
        startAudioIfNeeded()
        wakeWord.setEnabled(false)
        audio.beginCall(usePreRoll: usePreRoll)
        audio.playChime(startHz: usePreRoll ? 520 : 440, endHz: usePreRoll ? 820 : 660, duration: 0.08, amplitude: 5200.0)
        emitState(.calling)
        log("Voice call starting (preRoll=\(usePreRoll), prewarmed=\(reusedSession != nil), eng=\(audio.isEngineRunning ? "RUN" : "STOP"), cb=\(audio.inputCallbackCount), rms=\(audio.lastInputRms))")

        if reusedSession == nil {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = voiceSession.runBlocking()
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let endReason: String
            if voiceSession.waitReady(timeout: 20.0) {
                do {
                    endReason = try call.runBlocking(source: self.audio, sink: self.audio)
                } catch {
                    endReason = "error: \(error.localizedDescription)"
                }
            } else {
                endReason = "error: voice Noise XX session failed to connect"
            }
            voiceSession.stop()
            self.audio.endCall()
            self.audio.playChime(startHz: 600, endHz: 360, duration: 0.12)
            self.wakeWord.reset()
            self.wakeWord.setEnabled(self.isWakeEnabled)
            self.media.callDidEnd()

            DispatchQueue.main.async {
                self.delegate?.runtime(self, didUpdateSilenceCountdown: nil)
            }

            self.lock.lock()
            self.currentCall = nil
            self.voiceSpeaking = false
            self.voiceWorking = false
            let name = self.currentMuseName
            let curVmId = self.currentVmId
            let stillOpen = (self.currentSession?.isReadyAndOpen == true)
            self.lock.unlock()

            self.log("Voice call ended (\(endReason))")
            if stillOpen {
                self.emitState(.standby(museName: name, vmId: curVmId))
                self.schedulePrewarm(delay: 1.5)
            }
        }
    }

    func endVoiceCall() {
        lock.lock()
        let call = currentCall
        lock.unlock()
        call?.requestHangup(reason: "user_hangup")
    }

    func clearCachedAvatar() {
        AvatarSync.clearCache(baseDir: store.baseDirectory)
        lock.lock()
        currentAvatarAssets = AvatarAssets()
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.runtime(self, didUpdateAvatar: AvatarAssets())
        }
    }

    private func wireWakeWordCallback(_ runner: WakeWordRunner) {
        runner.onWakeDetected = { [weak self] score in
            guard let self = self else { return }
            self.log(String(format: "WAKE WORD detected (\"Hey Muse\", peak=%.2f)", score))
            self.startVoiceCall(usePreRoll: true)
        }
    }

    private func wireMediaCallbacks() {
        media.fetchFile = { [weak self] path, maxBytes, load, write in
            guard let self = self else { throw MediaFailure(message: "cancelled") }
            self.lock.lock()
            let session = self.currentSession
            self.lock.unlock()
            guard let link = session, link.isReadyAndOpen else {
                throw MediaFailure(message: "download_failed: the link is not ready")
            }
            let requestPart: VmMediaDownload.RangeRequest = { requestPath, range in
                let reply = try link.requestWithHeaders(
                    method: "GET",
                    path: requestPath,
                    headers: [NoiseHeader(key: "Range", value: range)]
                )
                let headers = Dictionary(
                    reply.headers.map { ($0.key.lowercased(), $0.value) },
                    uniquingKeysWith: { first, _ in first }
                )
                return VmMediaDownload.Reply(status: reply.status, headers: headers, body: reply.body)
            }
            try VmMediaDownload.run(path: path, maxBytes: maxBytes, load: load, request: requestPart, write: write)
        }
        media.makeYouTube = { [weak self] videoID in
            let backend = YouTubeBackend(videoID: videoID)
            backend.onLog = { self?.log($0) }
            return backend
        }
        var lastLogged = MediaPlaybackState.idle
        media.onChange = { [weak self] snapshot in
            guard let self = self else { return }
            if snapshot.state != lastLogged {
                lastLogged = snapshot.state
                let source = snapshot.source.map { " \($0.name)" } ?? ""
                self.log("media: \(snapshot.state.rawValue)\(source)\(snapshot.error.map { " (\($0))" } ?? "")")
                self.recoverAudioEngine()
            }
            self.delegate?.runtime(self, didUpdateMedia: snapshot)
        }
    }

    /// A web page's sound can take the audio session without a matching "interruption ended", which
    /// would leave the microphone, and so "Hey Muse", dead.
    private func recoverAudioEngine() {
        guard isRunning(), !audio.isEngineRunning else { return }
        log("AudioEngine was stopped during media playback")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.startAudioIfNeeded()
        }
    }

    private func installSystemObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }
        if type == .began {
            media.interruptionBegan()
        }
        if type == .ended {
            log("Audio interruption ended — restarting AudioEngine")
            audio.restart { [weak self] err in
                self?.log("AudioEngine restart error: \(err.localizedDescription)")
            }
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
            return
        }
        if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
            log("Audio route changed — restarting AudioEngine")
            audio.restart { [weak self] err in
                self?.log("AudioEngine restart error: \(err.localizedDescription)")
            }
        }
    }

    @objc private func handleAppDidBecomeActive() {
        if isRunning() {
            audio.start { [weak self] err in
                self?.log("AudioEngine resume error: \(err.localizedDescription)")
            }
        }
    }

    private func schedulePrewarm(delay: TimeInterval) {
        lock.lock()
        guard !prewarmScheduled, running, currentCall == nil, currentSession?.isReadyAndOpen == true else {
            lock.unlock()
            return
        }
        prewarmScheduled = true
        lock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.prewarmScheduled = false
            guard self.running,
                  self.currentCall == nil,
                  self.prewarmedVoiceSession?.isReadyAndOpen != true,
                  let desc = self.currentDeviceDesc,
                  !self.currentVmId.isEmpty,
                  !self.currentVmAuthToken.isEmpty else {
                self.lock.unlock()
                return
            }
            let vmId = self.currentVmId
            let vmToken = self.currentVmAuthToken
            let noiseHost = self.currentNoiseHost
            let candidate = LinkSession(
                noiseHost: noiseHost,
                vmId: vmId,
                vmAuthToken: vmToken,
                device: desc,
                registerDevice: false,
                appId: "hatch-web",
                onRegistered: { _ in },
                onLog: { _ in },
                onCommand: { _, _ in ["ok": false, "error": "unsupported"] }
            )
            self.prewarmedVoiceSession = candidate
            self.lock.unlock()

            _ = candidate.runBlocking()

            self.lock.lock()
            if self.prewarmedVoiceSession === candidate {
                self.prewarmedVoiceSession = nil
            }
            self.lock.unlock()
        }
    }

    private func ownerKey(for pairing: SavedPairing) -> String {
        let digest = PairingCrypto.sha256(Data(pairing.refreshToken.utf8))
        return pairing.nodeId + ":" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func isCalling() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentCall != nil
    }

    private func runLoop() {
        while isRunning() {
            guard var pairing = store.loadPairing() else {
                emitState(.unpaired)
                Thread.sleep(forTimeInterval: 2.0)
                continue
            }

            let apiRoot = ServerHosts.apiRoot(pairing.apiUrlV2)
            let nowSec = Int64(Date().timeIntervalSince1970)
            if nowSec - pairing.accessTokenSavedAt >= Self.tokenRefreshIntervalSec && nowSec - lastTokenRefreshAttempt >= 60 {
                lastTokenRefreshAttempt = nowSec
                if let refreshed = tryRefreshToken(pairing: pairing, apiRoot: apiRoot) {
                    pairing = refreshed
                }
            }

            emitState(.connecting("Fetching VMs..."))
            var (vms, status) = MuseApi.fetchVms(accessToken: pairing.accessToken, apiRoot: apiRoot)
            if status == 401 {
                if let refreshed = tryRefreshToken(pairing: pairing, apiRoot: apiRoot) {
                    pairing = refreshed
                    (vms, status) = MuseApi.fetchVms(accessToken: pairing.accessToken, apiRoot: apiRoot)
                }
            }
            guard let vm = MuseApi.selectVm(vms, preferredVmId: pairing.preferredVmId) else {
                let msg = "fetch_vms failed (status=\(status.map(String.init) ?? "nil"), count=\(vms.count))"
                log(msg)
                emitState(.error(msg))
                Thread.sleep(forTimeInterval: 5.0)
                continue
            }

            let vmId = MuseApi.vmSessionId(vm)
            let noiseHost = ServerHosts.noiseAllowed(pairing.noiseHost) && !pairing.noiseHost.isEmpty
                ? pairing.noiseHost
                : ServerHosts.defaultNoiseHost
            let okKey = ownerKey(for: pairing)

            let desc = DeviceDescription(
                nodeId: pairing.nodeId,
                displayName: "iPad mini 2",
                version: MuseApiClient.appVersion,
                modelId: "ipad-mini-2-a7",
                modelName: "iPad mini 2 (iOS 12.5.7)",
                guide: """
                # iPad mini 2 Muse Smart Display

                A dedicated iOS 12.5.7 smart display running native Muse gadget protocol with local Hey Muse wake-word detection.

                - Supports hands-free realtime voice conversations and live captions.
                - Supports `device.health` to inspect uptime, memory, avatar cache, and wake-word status.
                - Supports `display.card` to pin or clear a short note on the ambient clock screen.
                - Supports `media.play`, `media.pause`, `media.stop` and `media.status` to play one sound or video on the iPad. Video fills the screen.

                ## Playing sound and video

                Give `media.play` exactly one source. URLs are not accepted.

                - `path`: a file saved on this VM, relative to the VM's file root, such as `workspace/song.mp3`. Audio: mp3, m4a, aac, wav, aif, aiff, up to 20 MB. Video: mp4, m4v, mov, up to 100 MB, H.264 up to 1080p with AAC sound.
                - `file_id`: the 12-character ID of a video on the `main` drive of the owner's Litloft: an mp4 or mov file, or a `.loft` link to YouTube, which plays as YouTube. Other drives are refused.
                - `youtube_id`: the 11-character ID of a YouTube video that is not in Litloft.

                How it behaves:

                - `media.play` answers as soon as the request is accepted, before anything plays. Call `media.status` several seconds later to confirm `playing`, or to read `error` when the state is `failed`. A video can stay `loading` for a while.
                - Nothing plays during a voice call. A `media.play` sent during a call stays `waiting_call` and starts when the call ends, so end the call after accepting a request to play something.
                - A call pauses playback (`pause_reason` is `call`) and it resumes after the call, unless `media.pause` or `media.stop` came during the call.
                - `media.play` with no parameters resumes a paused item or replays an ended one. With only `volume` it changes the volume and nothing else.
                - Volume starts at 100. The microphone hears the speaker, so lower it if "Hey Muse" is missed during playback. YouTube allows only 0 (mute) and 100.
                - The user can stop playback with a button on the screen, and pause a YouTube video with its own controls.
                """,
                commands: [
                    "device.health": [
                        "description": "Report uptime, resident memory, avatar status, and wake word stats.",
                        "required": [String: Any](),
                        "optional": [String: Any](),
                    ],
                    "display.card": [
                        "description": "Show or clear a short text note on the iPad ambient standby display.",
                        "required": [
                            "text": [
                                "type": "string",
                                "description": "Note text to pin on screen, or empty string to clear.",
                            ],
                        ],
                        "optional": [String: Any](),
                    ],
                    "media.play": [
                        "description": "Play a sound or video on the iPad. Give only one of path, file_id and youtube_id. With no parameters, resume or replay; with only volume, just set the volume. Returns once accepted, not once playing: check media.status. During a voice call it waits (waiting_call) and starts after the call. Returns state, source, position_s, duration_s, volume, pause_reason, error.",
                        "required": [String: Any](),
                        "optional": [
                            "path": [
                                "type": "string",
                                "description": "Audio or video file on this VM, relative to its file root, e.g. workspace/song.mp3 or workspace/clip.mp4. No URL, leading slash or .. segment. mp3, m4a, aac, wav, aif, aiff up to 20 MB; mp4, m4v, mov up to 100 MB.",
                            ],
                            "file_id": [
                                "type": "string",
                                "description": "12-character ID of a video on the Litloft main drive: an mp4 or mov file, or a .loft link to YouTube.",
                            ],
                            "youtube_id": [
                                "type": "string",
                                "description": "11-character YouTube video ID, not a URL.",
                            ],
                            "volume": [
                                "type": "integer",
                                "description": "0 to 100, kept until the app restarts. Starts at 100. YouTube: only 0 (mute) or 100.",
                            ],
                        ],
                    ],
                    "media.pause": [
                        "description": "Pause playback. Sent during a voice call, it also cancels the automatic start or resume after the call. Returns the same fields as media.status.",
                        "required": [String: Any](),
                        "optional": [String: Any](),
                    ],
                    "media.stop": [
                        "description": "Stop playback and discard the item. Returns the same fields as media.status.",
                        "required": [String: Any](),
                        "optional": [String: Any](),
                    ],
                    "media.status": [
                        "description": "Report playback: state (idle, loading, waiting_call, playing, paused, ended, failed), source (vm, litloft, youtube or null), position_s, duration_s, volume, pause_reason (user, call, interruption or null) and error.",
                        "required": [String: Any](),
                        "optional": [String: Any](),
                    ],
                ]
            )

            emitState(.connecting("Connecting Noise XX..."))
            var avatarSyncedForSession = false
            var chatStartedForSession = false
            weak var weakSession: LinkSession?
            let session = LinkSession(
                noiseHost: noiseHost,
                vmId: vmId,
                vmAuthToken: vm.vmAuthToken,
                device: desc,
                onRegistered: { [weak self] museName in
                    guard let self = self else { return }
                    self.lock.lock()
                    self.currentMuseName = museName
                    self.currentVmId = vmId
                    let inCall = (self.currentCall != nil)
                    self.lock.unlock()
                    self.log("link.register OK (muse=\(museName ?? "?"), vm=\(vmId.prefix(8)))")
                    if !inCall {
                        self.emitState(.standby(museName: museName, vmId: vmId))
                    }
                    self.schedulePrewarm(delay: 0.8)
                    if !chatStartedForSession, let sess = weakSession {
                        chatStartedForSession = true
                        let sub = MainChatSubscriber()
                        sub.onLog = { [weak self] line in self?.log(line) }
                        sub.onAssistantMessage = { [weak self] update in
                            guard let self = self else { return }
                            DispatchQueue.main.async {
                                self.delegate?.runtime(self, didUpdateChatMessage: update.text, isDone: update.isDone)
                            }
                        }
                        sub.onAssistantImage = { [weak self] img in
                            guard let self = self else { return }
                            DispatchQueue.main.async {
                                self.delegate?.runtime(self, didReceiveChatImage: img.imageData, caption: img.caption)
                            }
                        }
                        sub.onActivity = { [weak self] activity in
                            guard let self = self else { return }
                            let label: String?
                            if activity.isActive {
                                label = activity.text ?? Self.localizedActivity(activity.code)
                            } else {
                                label = nil
                            }
                            DispatchQueue.main.async {
                                self.delegate?.runtime(self, didUpdateAgentActivity: label)
                            }
                        }
                        self.lock.lock()
                        let prevSub = self.chatSubscriber
                        self.chatSubscriber = sub
                        self.lock.unlock()
                        prevSub?.stop()
                        DispatchQueue.global(qos: .utility).async {
                            sub.runBlocking(session: sess)
                        }
                    }
                    if !avatarSyncedForSession, let sess = weakSession {
                        avatarSyncedForSession = true
                        DispatchQueue.global(qos: .utility).async { [weak self] in
                            guard let self = self else { return }
                            let updated = AvatarSync.sync(
                                session: sess,
                                baseDir: self.store.baseDirectory,
                                ownerKey: okKey,
                                onLog: { [weak self] line in self?.log(line) },
                                onUpdate: { [weak self] assets in
                                    guard let self = self else { return }
                                    self.lock.lock()
                                    self.currentAvatarAssets = assets
                                    self.lock.unlock()
                                    DispatchQueue.main.async {
                                        self.delegate?.runtime(self, didUpdateAvatar: assets)
                                    }
                                }
                            )
                            self.lock.lock()
                            self.currentAvatarAssets = updated
                            self.lock.unlock()
                        }
                    }
                },
                onLog: { [weak self] line in self?.log(line) },
                onCommand: { [weak self] name, params in
                    guard let self = self else { return ["ok": false, "error": "gone"] }
                    return self.executeDeviceCommand(name: name, params: params)
                }
            )
            weakSession = session

            lock.lock()
            currentSession = session
            currentVmId = vmId
            currentVmAuthToken = vm.vmAuthToken
            currentNoiseHost = noiseHost
            currentNodeId = pairing.nodeId
            currentDeviceDesc = desc
            lock.unlock()

            let outcome = session.runBlocking()
            log("LinkSession ended: \(outcome.rawValue)")

            lock.lock()
            currentSession = nil
            let chatSub = chatSubscriber
            chatSubscriber = nil
            let warm = prewarmedVoiceSession
            prewarmedVoiceSession = nil
            currentCall?.requestHangup(reason: "link_closed")
            lock.unlock()
            chatSub?.stop()
            warm?.stop()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.runtime(self, didUpdateAgentActivity: nil)
            }

            if outcome == .authRejected {
                _ = tryRefreshToken(pairing: pairing, apiRoot: apiRoot)
            } else if outcome == .unpaired {
                log("Device unpaired by server")
                emitState(.error("Unpaired by Muse app"))
                Thread.sleep(forTimeInterval: 5.0)
            } else if outcome == .unreachable {
                let now = Int64(Date().timeIntervalSince1970)
                if now - lastWakeAttempt >= 30 {
                    lastWakeAttempt = now
                    let wake = MuseApi.wakeVm(accessToken: pairing.accessToken, vmId: vmId, apiRoot: apiRoot)
                    log("wakeVm(\(vmId.prefix(8))) -> status=\(wake.status.map(String.init) ?? "nil")")
                }
                Thread.sleep(forTimeInterval: 10.0)
            } else if isRunning() {
                Thread.sleep(forTimeInterval: 3.0)
            }
        }
    }

    private func executeDeviceCommand(name: String, params: [String: Any]) -> [String: Any] {
        switch name {
        case "device.health":
            let ww = wakeWord.stats()
            return [
                "ok": true,
                "payload": [
                    "uptime_s": Int(Date().timeIntervalSince(startedAt)),
                    "memory_mb": round(ww.memoryMB * 10) / 10,
                    "wakeword_available": ww.available,
                    "wakeword_enabled": ww.enabled,
                    "wakeword_avg_ms": round(ww.avgMs * 100) / 100,
                    "wakeword_peak": ww.peakScore,
                    "audio_engine_running": audio.isEngineRunning,
                    "avatar_ready": avatarAssets.hasAnyMedia,
                    "display_card_active": !store.loadDisplayCard().isEmpty,
                    "prewarmed_voice": isPrewarmedReady,
                    "ios_version": UIDevice.current.systemVersion,
                ],
            ]

        case "display.card":
            guard let text = params["text"] as? String else {
                return ["ok": false, "error": "missing text"]
            }
            let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280))
            store.saveDisplayCard(trimmed)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.runtime(self, didUpdateDisplayCard: trimmed)
            }
            log(trimmed.isEmpty ? "display.card cleared" : "display.card updated (\(trimmed.count) chars)")
            return ["ok": true, "payload": ["text": trimmed]]

        case "media.play", "media.pause", "media.stop", "media.status":
            return DispatchQueue.main.sync { media.perform(name, params: params) }

        default:
            return ["ok": false, "error": "unsupported command"]
        }
    }

    private func tryRefreshToken(pairing: SavedPairing, apiRoot: String) -> SavedPairing? {
        let refreshDeviceId = pairing.nodeId.isEmpty ? identity.setupNodeId : pairing.nodeId
        log("Refreshing device token (device_id=\(refreshDeviceId))...")
        let ans = MuseApi.refreshDeviceToken(
            refreshToken: pairing.refreshToken,
            deviceId: refreshDeviceId,
            apiRoot: apiRoot,
            sdkToken: store.loadSdkToken()
        )
        guard let newAccess = ans.accessToken, let newRefresh = ans.refreshToken else {
            log("Token refresh failed (status=\(ans.status.map(String.init) ?? "nil"), mayHaveRotated=\(MuseApi.mayHaveRotated(status: ans.status)))")
            return nil
        }
        let updated = SavedPairing(
            accessToken: newAccess,
            refreshToken: newRefresh,
            tokenType: pairing.tokenType,
            username: pairing.username,
            apiUrl: pairing.apiUrl,
            apiUrlV2: pairing.apiUrlV2,
            noiseHost: pairing.noiseHost,
            accessTokenSavedAt: Int64(Date().timeIntervalSince1970),
            sdkTokenHint: pairing.sdkTokenHint,
            nodeId: pairing.nodeId,
            preferredVmId: pairing.preferredVmId
        )
        if store.savePairing(updated) {
            log("Device token refreshed and saved")
            return updated
        }
        return nil
    }

    private func handleVoiceEvent(_ event: VoiceCallEvent) {
        switch event {
        case .ready:
            log("Voice session ready — listening!")
            emitState(.calling)
        case .workingChanged(let working):
            lock.lock()
            voiceWorking = working
            let speaking = voiceSpeaking
            lock.unlock()
            if !speaking {
                emitState(working ? .thinking : .calling)
            }
        case .transcriptDelta(_, let text):
            lock.lock()
            activeTranscript += text
            let full = activeTranscript
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.runtime(self, didUpdateTranscript: full, isFinal: false)
            }
        case .transcriptDone(_, let text):
            lock.lock()
            activeTranscript = text
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.runtime(self, didUpdateTranscript: text, isFinal: true)
            }
        case .audioLevel(let rms, let speaking):
            var nextState: MuseRuntimeState?
            lock.lock()
            if voiceSpeaking != speaking {
                voiceSpeaking = speaking
                if speaking {
                    nextState = .speaking
                } else if currentCall != nil {
                    nextState = voiceWorking ? .thinking : .calling
                }
            }
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.runtime(self, didUpdateMicLevel: rms)
                if let st = nextState {
                    self.delegate?.runtime(self, didUpdateState: st)
                }
            }
        case .playbackFlushed:
            lock.lock()
            activeTranscript = ""
            lock.unlock()
        case .inputSuppressed:
            break
        }
    }

    private static func localizedActivity(_ code: String) -> String {
        switch code {
        case "thinking", "planning": return "思考中..."
        case "researching": return "調査中..."
        case "generating": return "生成中..."
        case "executing", "processing": return "実行中..."
        case "responding": return "返信中..."
        default: return "作業中..."
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func emitState(_ state: MuseRuntimeState) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.runtime(self, didUpdateState: state)
        }
    }

    private func log(_ line: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.runtime(self, didLog: line)
        }
    }
}
