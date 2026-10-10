import Foundation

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

@MainActor @Observable
public final class SpeechInputService {
    public enum State: Equatable {
        case idle
        case denied          // 用户拒绝权限 → 引导去设置
        case unavailable     // 识别不可用
        case listening(transcript: String)
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var isSupported: Bool = false

    private let recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    public init(locale: Locale = Locale(identifier: "zh-CN")) {
        recognizer = SFSpeechRecognizer(locale: locale)
        isSupported = recognizer?.isAvailable == true
    }

    /// 开始聆听。权限被拒 → .denied；部分结果实时进 .listening(transcript:)。
    public func start() async {
        guard let recognizer, recognizer.isAvailable else {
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
        var micAuthorized = mic.recordPermission == .granted
        if !micAuthorized {
            micAuthorized = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                mic.requestRecordPermission { @Sendable granted in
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
        self.request = bufferRequest

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        // 真机闪退根因（崩溃日志确认）：本类 @MainActor，闭包被隐式推断为 MainActor 隔离，
        // 而 AVFoundation 在**实时音频线程**调用它 → Swift 6 隔离断言失败 → EXC_BREAKPOINT。
        // 修法：用显式 @Sendable 的非隔离闭包，并只捕获一个 @unchecked Sendable 的转发盒子。
        let tapBox = AudioTapBox(bufferRequest)
        let tapHandler: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
            tapBox.append(buffer)
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: tapHandler)
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            state = .failed(String(describing: error))
            return
        }

        state = .listening(transcript: "")
        recognitionTask = recognizer.recognitionTask(with: bufferRequest) { @Sendable [weak self] result, error in
            // 只把可跨隔离传递的值（String）带进 MainActor：
            // SFSpeechRecognitionResult 非 Sendable，直接送进 Task 会触发
            // Swift 6 的 region isolation 报错（设备构建 strict=complete 时暴露）
            let transcript = result?.bestTranscription.formattedString
            let failure = error.map { String(describing: $0) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let transcript {
                    if case .listening = self.state {
                        self.state = .listening(transcript: transcript)
                    }
                } else if let failure {
                    self.state = .failed(failure)
                }
            }
        }
    }

    /// 停止并返回识别全文。
    public func stop() async -> String {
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
        case failed(String)
    }

    public private(set) var state: State = .idle
    public private(set) var isSupported = false

    public init(locale: Locale = Locale(identifier: "zh-CN")) {}
    public func start() async { state = .unavailable }
    public func stop() async -> String { state = .idle; return "" }
}

#endif
