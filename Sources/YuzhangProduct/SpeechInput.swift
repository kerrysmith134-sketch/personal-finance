import Foundation
import os

// MARK: - 静音自动停止（纯逻辑，跨平台可测）

/// 什么时候**自动**结束一次语音输入。
///
/// 用户反馈："语音必需点停止才停止"——说完话录音还在跑，只能手动点一下，很别扭。
/// 这里把"该不该停"抽成纯策略（不碰 AVAudioEngine / Speech），以便逐条验证：
///
///   - 说过话之后，静音持续 `silenceDuration` → 收（这是主要路径）；
///   - 一直没听到人声，超过 `noSpeechTimeout` → 收（否则麦克风会一直开着，既不礼貌也费电）；
///   - 总时长超过 `maxDuration` → 收（保险丝，防止一直说个不停却听不到停顿）；
///   - **不能**在用户还没开口时就因为"安静"而结束（那是每按一次都秒退的经典 bug），
///     所以静音判定要有 `minSpeech` 的最低说话量门槛。
public struct SilenceAutoStopPolicy: Equatable, Sendable {
    /// 这个窗口里"有声音"的判定阈值（RMS）。低于它算静音。
    public var silenceThreshold: Float
    /// 说完之后安静多久算说完了。
    public var silenceDuration: TimeInterval
    /// 至少说过这么久才算"真的说了话"（挡住咳嗽、椅子响这类短促噪声）。
    public var minSpeech: TimeInterval
    /// 单次聆听的硬上限。
    public var maxDuration: TimeInterval
    /// 一直没人说话时放弃的时长。
    public var noSpeechTimeout: TimeInterval

    public init(
        silenceThreshold: Float = 0.03,
        silenceDuration: TimeInterval = 1.2,
        minSpeech: TimeInterval = 0.25,
        maxDuration: TimeInterval = 30,
        noSpeechTimeout: TimeInterval = 5
    ) {
        self.silenceThreshold = silenceThreshold
        self.silenceDuration = silenceDuration
        self.minSpeech = minSpeech
        self.maxDuration = maxDuration
        self.noSpeechTimeout = noSpeechTimeout
    }

    public enum Decision: Equatable, Sendable {
        case keepListening
        /// 说了话、然后安静了 → 正常收尾。
        case finishedSpeaking
        /// 太久了（保险丝）。
        case tooLong
        /// 压根没听到人声。
        case heardNothing
    }

    /// 采样器：调用方每隔一小段（如 200ms）喂一次"这一小段里有没有声音"。
    /// 以"窗口"而不是"瞬时"采样，是为了不受采样抖动影响（音频回调的节奏不固定）。
    public struct Tracker: Sendable {
        public let policy: SilenceAutoStopPolicy
        /// 累计"有声音"的时长（秒）。
        public private(set) var speechSeconds: TimeInterval = 0
        /// 是否已经听到过一句像样的发言。
        public var hasSpoken: Bool { speechSeconds >= policy.minSpeech }
        private var startedAt: Date?
        private var lastSoundAt: Date?
        private var lastSampleAt: Date?

        public init(policy: SilenceAutoStopPolicy = SilenceAutoStopPolicy()) {
            self.policy = policy
        }

        public mutating func ingest(hasSound: Bool, now: Date) {
            if startedAt == nil {
                startedAt = now
                lastSampleAt = now
            }
            let delta = max(0, now.timeIntervalSince(lastSampleAt ?? now))
            lastSampleAt = now
            if hasSound {
                speechSeconds += delta
                lastSoundAt = now
            }
        }

        public func decision(now: Date) -> Decision {
            guard let startedAt else { return .keepListening }
            if now.timeIntervalSince(startedAt) >= policy.maxDuration { return .tooLong }
            guard hasSpoken else {
                return now.timeIntervalSince(startedAt) >= policy.noSpeechTimeout ? .heardNothing : .keepListening
            }
            // 说过话了：看"最后一次有声"到现在安静了多久
            let silentFor = now.timeIntervalSince(lastSoundAt ?? startedAt)
            return silentFor >= policy.silenceDuration ? .finishedSpeaking : .keepListening
        }
    }
}

#if os(iOS)
import Speech
import AVFoundation

// 语音输入（PRD §9.2 最高频场景）：Speech Framework 设备端转写，音频不上传（PRD §13.1）。
// 点按开始/结束；识别失败回落文本输入（风险表：嘈杂环境）。整体 MainActor 隔离。iOS 专属实现。

/// 音频线程 → 识别请求的安全转发盒。
/// 为什么需要：`SFSpeechAudioBufferRecognitionRequest` 非 Sendable，而 tap 回调必须
/// 是非隔离的 @Sendable 闭包（否则在音频线程触发 Swift 6 隔离断言并崩溃）。
/// append 由 AVFoundation 在音频线程调用，是该 API 的既定用法。
private final class AudioTapBox: @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest
    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
    func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
}

/// 音频线程写、MainActor 读的"窗口峰值"。
/// 用锁而不是 actor：音频回调在实时线程上，**不能 await**（锁是这里唯一可用的同步原语）。
/// 每次取走都清零，于是 MainActor 每次拿到的就是"这一小段里最大的声音"。
private final class AudioLevelBox: @unchecked Sendable {
    private let peak = OSAllocatedUnfairLock(initialState: Float(0))

    func record(_ value: Float) {
        peak.withLock { if value > $0 { $0 = value } }
    }

    func takePeak() -> Float {
        peak.withLock { let value = $0; $0 = 0; return value }
    }
}

/// 从音频缓冲算 RMS（音量强度）。纯数学，在音频线程做，因此不碰任何隔离状态。
func audioRMS(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let channels = buffer.floatChannelData else { return 0 }
    let frames = Int(buffer.frameLength)
    guard frames > 0 else { return 0 }
    let samples = channels[0]
    var sum: Float = 0
    for index in 0..<frames {
        let value = samples[index]
        sum += value * value
    }
    return (sum / Float(frames)).squareRoot()
}

@MainActor @Observable
public final class SpeechInputService {
    public enum State: Equatable {
        case idle
        case denied          // 用户拒绝权限 → 引导去设置
        case unavailable     // 识别不可用
        case listening(transcript: String)
        /// 自动收尾：说了话然后安静下来（UI 直接拿去记账，不需要用户再点一次）。
        case autoFinished(transcript: String)
        /// 自动收尾：压根没听到声音（要如实说，不能让用户以为"点了没反应"）。
        case heardNothing
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var isSupported: Bool = false

    private let recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var levelBox: AudioLevelBox?
    private var autoStopTask: Task<Void, Never>?
    private var tracker = SilenceAutoStopPolicy.Tracker()

    /// 自动收尾的策略参数（默认值即用户实测的默认；测试可直接构造 Tracker 验证规则）。
    public let autoStopPolicy: SilenceAutoStopPolicy

    public init(locale: Locale = Locale(identifier: "zh-CN"), autoStopPolicy: SilenceAutoStopPolicy = SilenceAutoStopPolicy()) {
        recognizer = SFSpeechRecognizer(locale: locale)
        isSupported = recognizer?.isAvailable == true
        self.autoStopPolicy = autoStopPolicy
    }

    /// 开始聆听。权限被拒 → .denied；部分结果实时进 .listening(transcript:)。
    public func start() async {
        guard let recognizer, recognizer.isAvailable else {
            state = .unavailable
            return
        }
        // 端侧能力守卫：`requiresOnDeviceRecognition = true` 只保证"绝不走服务器"，
        // 端侧不可用时请求会直接失败。与其让用户看到通用的"语音识别不可用"，
        // 不如**提前**判出来并明确降级（这台设备暂不支持离线语音识别，可以直接打字）。
        // 端侧能力随设备/语言包变化，所以每次 start 都查。
        guard recognizer.supportsOnDeviceRecognition else {
            state = .unavailable
            return
        }
        var speechAuthorized = SFSpeechRecognizer.authorizationStatus() == .authorized
        if !speechAuthorized {
            speechAuthorized = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        }
        guard speechAuthorized else { state = .denied; return }

        let mic = AVAudioSession.sharedInstance()
        var micAuthorized = AVAudioApplication.shared.recordPermission == .granted
        if !micAuthorized {
            micAuthorized = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                AVAudioApplication.requestRecordPermission { @Sendable granted in
                    continuation.resume(returning: granted)
                }
            }
        }
        guard micAuthorized else { state = .denied; return }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            state = .failed(String(describing: error))
            return
        }

        let bufferRequest = SFSpeechAudioBufferRecognitionRequest()
        bufferRequest.shouldReportPartialResults = true
        // 隐私承诺（LegalText §四："语音在设备端转成文字"）必须由代码兑现：
        // 不设这个开关，iOS 可能会把音频送到 Apple 服务器做识别。
        // 设为 true 后，端侧识别不可用时请求会直接失败 → state 变 .failed → 回落文本输入，
        // 而不是悄悄联网。这与"识别失败回落文本输入"的既有设计正好一致。
        bufferRequest.requiresOnDeviceRecognition = true
        self.request = bufferRequest

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        // 真机闪退根因（崩溃日志确认）：本类 @MainActor，闭包被隐式推断为 MainActor 隔离，
        // 而 AVFoundation 在**实时音频线程**调用它 → Swift 6 隔离断言失败 → EXC_BREAKPOINT。
        // 修法：用显式 @Sendable 的非隔离闭包，并只捕获一个 @unchecked Sendable 的转发盒子。
        let tapBox = AudioTapBox(bufferRequest)
        let levelBox = AudioLevelBox()
        self.levelBox = levelBox
        let tapHandler: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
            tapBox.append(buffer)
            levelBox.record(audioRMS(buffer))     // 音量强度：只用于"说完没有"的判定
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: tapHandler)
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            state = .failed(String(describing: error))
            return
        }

        tracker = SilenceAutoStopPolicy.Tracker(policy: autoStopPolicy)
        state = .listening(transcript: "")
        startAutoStopWatchdog()
        recognitionTask = recognizer.recognitionTask(with: bufferRequest) { @Sendable [weak self] result, error in
            // 只把可跨隔离传递的值（String）带进 MainActor：
            // SFSpeechRecognitionResult 非 Sendable，直接送进 Task 会触发
            // Swift 6 的 region isolation 报错（设备构建 strict=complete 时暴露）
            let transcript = result?.bestTranscription.formattedString
            let failure = error.map { String(describing: $0) }
            // 识别器自己说"这句完了"（服务端识别在停顿后会置 isFinal）——这是第二个独立信号，
            // 不必等我们的音量看门狗。
            let isFinal = result?.isFinal ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let transcript {
                    if case .listening = self.state {
                        self.state = .listening(transcript: transcript)
                        if isFinal { self.finishAutomatically() }
                    }
                } else if let failure {
                    // 用户主动停止时也会带 error（cancelled），此时不该覆盖成失败
                    if case .listening = self.state { self.state = .failed(failure) }
                }
            }
        }
    }

    /// 音量看门狗：每 200ms 判断"这一小段里用户说了话没有"，交给纯策略决定是否收尾。
    ///
    /// 判"说了话"用**两个信号取或**：
    ///   1) 识别文本在增长 —— 主信号。它才是"真的听懂了人话"，
    ///      而 RMS 会被手机远近、环境噪声影响（安静房间里小声说话，RMS 可能一直很低，
    ///      只看 RMS 会误判成"没听到"并丢掉已经识别出来的字）；
    ///   2) 窗口峰值过阈值 —— 补充信号，用于识别器还没出字的开头那一段。
    private func startAutoStopWatchdog() {
        autoStopTask?.cancel()
        autoStopTask = Task { @MainActor [weak self] in
            var lastTranscript = ""
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { return }
                guard case .listening(let current) = self.state, let levelBox = self.levelBox else { return }
                let transcriptGrew = current != lastTranscript
                lastTranscript = current
                let loudEnough = levelBox.takePeak() >= self.autoStopPolicy.silenceThreshold
                self.tracker.ingest(hasSound: transcriptGrew || loudEnough, now: Date())
                switch self.tracker.decision(now: Date()) {
                case .keepListening:
                    continue
                case .finishedSpeaking, .tooLong, .heardNothing:
                    // 三种判定的区别只是"为什么收"，收尾本身交给同一处：
                    // 有转写就记账，没有才说"没听到"——绝不能在识别出字的情况下丢掉它。
                    self.finishAutomatically()
                }
            }
        }
    }

    /// 自动收尾：说完就结束，**不需要用户再点一次停止**。
    private func finishAutomatically() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let text = await self.stop()
            if text.isEmpty {
                self.state = .heardNothing
            } else {
                Haptics.success()               // 自动结束要有个"收下了"的反馈
                self.state = .autoFinished(transcript: text)
            }
        }
    }

    /// QA/截图：把服务直接置于某个状态。
    /// 为什么需要：模拟器里**语音识别权限无法用 `simctl privacy` 授予**
    /// （该命令没有 speech-recognition 这一项），弹窗又没法程序化点击，
    /// 于是"聆听中""说完自动结束""没听到"这些界面根本截不到。
    /// 正常路径永远不调用它。
    public func debugForceState(_ raw: String) async {
        switch raw {
        case "listening": state = .listening(transcript: "")
        case "listeningWithText": state = .listening(transcript: "咖啡 35")
        case "heardNothing": state = .heardNothing
        case "denied": state = .denied
        case "failed": state = .failed("no audio input")
        case "autoFinished":
            // 延时再置，让 onChange 真的触发一次（验证"自动收尾 → 直接记账"这段接线）
            try? await Task.sleep(for: .milliseconds(1200))
            state = .autoFinished(transcript: "咖啡 35")
        default:
            break
        }
    }

    /// UI 消费完"自动收尾/没听到"之后复位为 idle。
    /// 必须有这一步：否则同一次自动收尾会在后续任何重绘里被重复提交。
    public func acknowledge() {
        switch state {
        case .autoFinished, .heardNothing:
            state = .idle
        default:
            break
        }
    }

    /// 停止并返回识别全文。
    public func stop() async -> String {
        autoStopTask?.cancel()
        autoStopTask = nil
        recognitionTask?.finish()
        recognitionTask = nil
        request?.endAudio()
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if case let .listening(transcript) = state {
            state = .idle
            return transcript
        }
        state = .idle
        return ""
    }
}

#else

// macOS 存根：同 API，语音为 iOS 专属能力（App 只以 iOS 上架）。
@MainActor @Observable
public final class SpeechInputService {
    public enum State: Equatable {
        case idle, denied, unavailable
        case listening(transcript: String)
        case autoFinished(transcript: String)
        case heardNothing
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var isSupported = false
    public let autoStopPolicy: SilenceAutoStopPolicy

    public init(locale: Locale = Locale(identifier: "zh-CN"), autoStopPolicy: SilenceAutoStopPolicy = SilenceAutoStopPolicy()) {
        self.autoStopPolicy = autoStopPolicy
    }
    public func start() async { state = .unavailable }
    public func stop() async -> String { state = .idle; return "" }
    public func acknowledge() { state = .idle }
    public func debugForceState(_ raw: String) async {
        switch raw {
        case "listening": state = .listening(transcript: "")
        case "listeningWithText": state = .listening(transcript: "咖啡 35")
        case "heardNothing": state = .heardNothing
        case "denied": state = .denied
        case "failed": state = .failed("no audio input")
        default: break
        }
    }
}

#endif
