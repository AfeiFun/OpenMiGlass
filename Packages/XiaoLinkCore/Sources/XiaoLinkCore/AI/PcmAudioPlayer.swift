import AVFoundation
import Foundation

/// 跨平台（macOS + iOS）流式 PCM 播放器，支持音频配置变更/中断自动恢复及 drain 超时保护
public final class PcmAudioPlayer: @unchecked Sendable {
    public enum AudioSessionPolicy: Sendable {
        /// 由调用方自行管理 AVAudioSession（如 LiveVideoChat / 路线 B）
        case external
        /// 蓝牙语音助手与同传：显式切到 .playback + .allowBluetoothA2DP + .duckOthers（支持后台锁屏播报、不报 CannotInterruptOthers），回合结束时主动释放以恢复其他 App 音乐
        case playbackMixWithDucking
    }

    private let queue = DispatchQueue(label: "com.miglassmod.pcm-player")
    private let durationLock = NSLock()
    private var _remainingPlaybackSeconds: Double = 0
    private var engine = AVAudioEngine()

    public var remainingPlaybackSeconds: Double {
        durationLock.withLock { _remainingPlaybackSeconds }
    }
    private var playerNode = AVAudioPlayerNode()
    private let audioSessionPolicy: AudioSessionPolicy
    private let onLog: (String) -> Void
    private var didActivateAudioSession = false

    private var currentSampleRate: Double = 0
    private var isStarted = false
    private var playbackEpoch: UInt64 = 0
    private var pendingBuffers = 0
    private var pendingDurationSeconds: Double = 0
    private var drainCallbacks: [() -> Void] = []
    private var drainWatchdog: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    public init(audioSessionPolicy: AudioSessionPolicy = .external, onLog: @escaping (String) -> Void = { _ in }) {
        self.audioSessionPolicy = audioSessionPolicy
        self.onLog = onLog
        engine.attach(playerNode)
        registerNotifications()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func write(pcm: Data, sampleRate: Int = 24_000) {
        guard !pcm.isEmpty else { return }
        queue.async { [weak self] in
            self?.enqueue(pcm: pcm, sampleRate: Double(sampleRate))
        }
    }

    public func drain(completion: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.pendingBuffers <= 0 || !self.engine.isRunning {
                self.pendingBuffers = 0
                self.pendingDurationSeconds = 0
                completion()
                return
            }
            self.drainCallbacks.append(completion)
            self.scheduleDrainWatchdog()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.playbackEpoch &+= 1
            self.playerNode.stop()
            self.pendingBuffers = 0
            self.pendingDurationSeconds = 0
            self.durationLock.withLock { self._remainingPlaybackSeconds = 0 }
            self.flushDrainCallbacks()
        }
    }

    public func shutdown(deactivateAudioSession: Bool = true, completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            defer { completion?() }
            guard let self else { return }
            self.playbackEpoch &+= 1
            self.playerNode.stop()
            self.engine.stop()
            self.isStarted = false
            self.currentSampleRate = 0
            self.pendingBuffers = 0
            self.pendingDurationSeconds = 0
            self.durationLock.withLock { self._remainingPlaybackSeconds = 0 }
            self.flushDrainCallbacks()
            #if os(iOS)
            if self.audioSessionPolicy == .playbackMixWithDucking && self.didActivateAudioSession {
                self.didActivateAudioSession = false
                if deactivateAudioSession {
                    let audioSession = AVAudioSession.sharedInstance()
                    // 若视频对话已切到 .playAndRecord 接管音频会话，不要误调 setActive(false) 把它关掉
                    if audioSession.category != .playAndRecord {
                        do {
                            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
                        } catch {
                            self.onLog(L("释放音频会话失败：\(error.localizedDescription)", "Failed to deactivate audio session: \(error.localizedDescription)"))
                        }
                    }
                }
            }
            #endif
        }
    }

    private func enqueue(pcm: Data, sampleRate: Double) {
        if !isStarted || !engine.isRunning || currentSampleRate != sampleRate {
            reconfigure(sampleRate: sampleRate)
        }
        guard isStarted, engine.isRunning,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            return
        }
        let frameCount = pcm.count / 2
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        if let channel = buffer.floatChannelData?[0] {
            pcm.withUnsafeBytes { raw in
                for i in 0..<frameCount {
                    let s = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    channel[i] = Float(Int16(littleEndian: s)) / 32768.0
                }
            }
        }

        let bufDuration = Double(frameCount) / max(1.0, sampleRate)
        let epoch = playbackEpoch
        pendingBuffers += 1
        pendingDurationSeconds += bufDuration
        let totalDur = pendingDurationSeconds
        durationLock.withLock { _remainingPlaybackSeconds = totalDur }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async {
                guard let self, self.playbackEpoch == epoch else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                self.pendingDurationSeconds = max(0, self.pendingDurationSeconds - bufDuration)
                let rem = self.pendingDurationSeconds
                self.durationLock.withLock { self._remainingPlaybackSeconds = rem }
                if self.pendingBuffers == 0 {
                    self.flushDrainCallbacks()
                }
            }
        }
    }

    private func reconfigure(sampleRate: Double) {
        playbackEpoch &+= 1
        playerNode.stop()
        engine.stop()
        engine.reset()
        engine.disconnectNodeOutput(playerNode)
        pendingBuffers = 0
        pendingDurationSeconds = 0
        durationLock.withLock { _remainingPlaybackSeconds = 0 }
        flushDrainCallbacks()

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            isStarted = false
            return
        }
        #if os(iOS)
        if audioSessionPolicy == .playbackMixWithDucking {
            let audioSession = AVAudioSession.sharedInstance()
            // 显式切到可混音压低 (.duckOthers) + A2DP，既支持锁屏后台激活（不触发 CannotInterruptOthers），
            // 也能从视频对话残留的 .playAndRecord 正确切回眼镜扬声器
            do {
                try audioSession.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP, .duckOthers])
                // 清除视频对话可能残留的 .speaker 强制输出覆盖，确保能路由到已连接的眼镜 A2DP 扬声器
                try? audioSession.overrideOutputAudioPort(.none)
                try audioSession.setActive(true)
                didActivateAudioSession = true
            } catch {
                onLog(L("配置后台播放音频会话失败：\(error.localizedDescription)", "Failed to configure playback audio session: \(error.localizedDescription)"))
            }
        }
        #endif
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            currentSampleRate = sampleRate
            isStarted = true
        } catch {
            isStarted = false
            onLog(L("音频引擎启动失败：\(error.localizedDescription)", "Audio engine failed to start: \(error.localizedDescription)"))
        }
    }

    private func scheduleDrainWatchdog() {
        drainWatchdog?.cancel()
        // 按尚未播完的时长 + 2.0s 裕量兜底（最高 120s），避免长回复提前开闸或中断后永久卡死
        let timeoutSeconds = max(2.0, min(120.0, pendingDurationSeconds + 2.0))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingBuffers = 0
            self.pendingDurationSeconds = 0
            self.durationLock.withLock { self._remainingPlaybackSeconds = 0 }
            self.flushDrainCallbacks()
        }
        drainWatchdog = work
        queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
    }

    private func flushDrainCallbacks() {
        drainWatchdog?.cancel()
        drainWatchdog = nil
        guard !drainCallbacks.isEmpty else { return }
        let cbs = drainCallbacks
        drainCallbacks.removeAll()
        cbs.forEach { $0() }
    }

    private func registerNotifications() {
        let nc = NotificationCenter.default
        let configObs = nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                let hadPending = self.pendingBuffers > 0
                self.isStarted = false
                self.pendingBuffers = 0
                self.pendingDurationSeconds = 0
                self.durationLock.withLock { self._remainingPlaybackSeconds = 0 }
                self.flushDrainCallbacks()
                // 仅当正在播放内容时才自动重启音频引擎；空闲时绝不拉起，防止路线 B 抢占系统音频
                if hadPending && self.currentSampleRate > 0 {
                    self.reconfigure(sampleRate: self.currentSampleRate)
                }
            }
        }
        observers.append(configObs)

        #if os(iOS)
        let interruptObs = nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = typeVal.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            self?.queue.async {
                guard let self else { return }
                if type == .began {
                    self.playerNode.stop()
                    self.engine.pause()
                    self.isStarted = false
                    self.pendingBuffers = 0
                    self.pendingDurationSeconds = 0
                    self.durationLock.withLock { self._remainingPlaybackSeconds = 0 }
                    self.flushDrainCallbacks()
                } else if type == .ended {
                    // 空闲播放器不自动重拉引擎，等下次 write() 时按需恢复
                    if self.pendingBuffers > 0 && self.currentSampleRate > 0 {
                        self.reconfigure(sampleRate: self.currentSampleRate)
                    }
                }
            }
        }
        let routeObs = nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                if !self.engine.isRunning {
                    self.isStarted = false
                    if self.pendingBuffers > 0 && self.currentSampleRate > 0 {
                        self.reconfigure(sampleRate: self.currentSampleRate)
                    }
                }
            }
        }
        observers.append(interruptObs)
        observers.append(routeObs)
        #endif
    }
}
