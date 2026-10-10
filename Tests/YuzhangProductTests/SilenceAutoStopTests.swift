import XCTest
import Foundation
@testable import YuzhangProduct

/// 语音"说完了自动结束"的规则。
///
/// 缺陷来源：用户反馈「语音必需点停止才停止」——说完话录音还在跑，只能手动点一下。
/// 规则本身是纯逻辑（不碰 AVAudioEngine / Speech），所以每一条分支都能直接验。
final class SilenceAutoStopTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_760_000_000)
    private var policy: SilenceAutoStopPolicy {
        SilenceAutoStopPolicy(silenceThreshold: 0.05, silenceDuration: 1.2,
                              minSpeech: 0.25, maxDuration: 30, noSpeechTimeout: 5)
    }

    /// 按 200ms 采样喂入（与服务的看门狗同节奏），返回最后一次判定。
    private func run(
        _ tracker: inout SilenceAutoStopPolicy.Tracker,
        samples: [(seconds: Double, hasSound: Bool)]
    ) -> SilenceAutoStopPolicy.Decision {
        var last: SilenceAutoStopPolicy.Decision = .keepListening
        for sample in samples {
            let now = start.addingTimeInterval(sample.seconds)
            tracker.ingest(hasSound: sample.hasSound, now: now)
            last = tracker.decision(now: now)
            if last != .keepListening { return last }
        }
        return last
    }

    private func samples(from: Double, to: Double, hasSound: Bool, step: Double = 0.2) -> [(Double, Bool)] {
        stride(from: from, through: to, by: step).map { ($0, hasSound) }
    }

    /// 说 1 秒 → 安静 1.2 秒以上 → 自动收尾（主路径）。
    func testStopsAfterSilenceOnceUserHasSpoken() {
        var tracker = SilenceAutoStopPolicy.Tracker(policy: policy)
        let timeline = samples(from: 0, to: 1.0, hasSound: true) + samples(from: 1.2, to: 2.6, hasSound: false)
        XCTAssertEqual(run(&tracker, samples: timeline), .finishedSpeaking)
    }

    /// 还在说就不能停（否则会把一句话截断）。
    func testKeepsListeningWhileSpeechContinues() {
        var tracker = SilenceAutoStopPolicy.Tracker(policy: policy)
        XCTAssertEqual(run(&tracker, samples: samples(from: 0, to: 8.0, hasSound: true)), .keepListening)
    }

    /// 刚安静一点点就停是错的（说话中间的换气不该被当成说完）。
    func testShortPauseInsideASentenceDoesNotStop() {
        var tracker = SilenceAutoStopPolicy.Tracker(policy: policy)
        let timeline = samples(from: 0, to: 1.0, hasSound: true)
            + samples(from: 1.2, to: 1.8, hasSound: false)      // 换气 0.6s
            + samples(from: 2.0, to: 3.0, hasSound: true)
        XCTAssertEqual(run(&tracker, samples: timeline), .keepListening)
    }

    /// 用户还没开口时**不能**因为"安静"就退出（那是"点一下就秒退"的经典 bug），
    /// 但也不能永远开着麦克风——超过 noSpeechTimeout 就按"没听到"收尾。
    func testDoesNotStopBeforeSpeakingButGivesUpEventually() {
        var tracker = SilenceAutoStopPolicy.Tracker(policy: policy)
        var early: SilenceAutoStopPolicy.Decision = .keepListening
        for second in stride(from: 0.2, through: 3.0, by: 0.2) {
            let now = start.addingTimeInterval(second)
            tracker.ingest(hasSound: false, now: now)
            early = tracker.decision(now: now)
        }
        XCTAssertEqual(early, .keepListening, "3 秒内不该放弃（要给用户反应时间）")

        let rest = samples(from: 3.2, to: 5.2, hasSound: false)
        XCTAssertEqual(run(&tracker, samples: rest), .heardNothing)
    }

    /// 短促噪声（咳嗽、桌子响）不算"说了话"，不该触发**静音收尾**。
    /// 它最终会走到"没听到"（超过放弃时长），但绝不会被当成"说完了"提前收工。
    func testBriefNoiseIsNotTreatedAsSpeech() {
        var tracker = SilenceAutoStopPolicy.Tracker(policy: policy)
        // 只在 0.2s 响了一下（累计 0.2s < minSpeech 0.25s），随后一直安静
        let early = [(0.2, true)] + samples(from: 0.4, to: 3.0, hasSound: false)
        XCTAssertEqual(run(&tracker, samples: early), .keepListening,
                       "只响了一下不该被当成\"说完\"（要给用户把话说下去的余地）")

        var after = SilenceAutoStopPolicy.Tracker(policy: policy)
        let giveUp = [(0.2, true)] + samples(from: 0.4, to: 5.4, hasSound: false)
        XCTAssertEqual(run(&after, samples: giveUp), .heardNothing,
                       "最终按\"没听到\"收尾（而不是\"说完了\"）")
    }

    /// 保险丝：一直说个不停也不会无限开着（30s 硬上限）。
    func testHardCapStopsEvenWithContinuousSpeech() {
        var tracker = SilenceAutoStopPolicy.Tracker(policy: policy)
        XCTAssertEqual(run(&tracker, samples: samples(from: 0, to: 30.2, hasSound: true)), .tooLong)
    }

    /// 阈值就是"有声音"的判定线：低于阈值等于静音。
    /// （服务用窗口峰值与它比较；这里锁住阈值本身的语义。）
    /// 默认阈值要与"安静房间里小声说话"兼容。
    /// 主信号是识别文本增长，RMS 只是补充；但阈值本身不能高到把正常说话当静音。
    func testDefaultThresholdIsLowEnoughForQuietSpeech() {
        XCTAssertLessThanOrEqual(SilenceAutoStopPolicy().silenceThreshold, 0.05)
    }

    func testThresholdSemantics() {
        XCTAssertGreaterThan(policy.silenceThreshold, 0, "阈值必须为正，否则任何底噪都算说话")
        XCTAssertGreaterThan(policy.silenceDuration, 0.5, "静音判定太短会把句子截断")
        XCTAssertGreaterThan(policy.noSpeechTimeout, policy.silenceDuration)
        XCTAssertGreaterThan(policy.maxDuration, policy.noSpeechTimeout)
    }
}
