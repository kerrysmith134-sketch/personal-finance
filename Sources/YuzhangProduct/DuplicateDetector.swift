import Foundation
import YuzhangDomain

/// **疑似重复**检测（A-13）：确认入账后提醒"这可能是又记了一遍"，而不是替用户删除。
///
/// 为什么只提示不拦截：同一句话在一天里出现两次极其常见（两杯咖啡、两趟打车）。
/// 拦截会吞掉真实记录；不提示则用户可能重复记账、事后对不上。
/// 所以给一个**可解释的提示**，决定权留给用户。
public enum DuplicateDetector {
    public struct Suspect: Hashable, Sendable {
        public let transactionID: TransactionID
        public let occurredAt: Date
        public let amountMinor: Int64
    }

    /// 与刚记下的这笔"看起来像重复"的已有记录。
    ///
    /// 判定：原始输入（去空白）相同、不是同一笔、仍有效、时间差在窗口内。
    /// 金额不同也算疑似（用户可能改了口径但原话没变）——提示里会带上金额。
    public static func suspectedDuplicate(
        rawInput: String,
        recorded: Transaction,
        candidates: [Transaction],
        window: TimeInterval = 24 * 3_600
    ) -> Suspect? {
        let needle = normalize(rawInput)
        guard needle.count >= 2 else { return nil }
        return candidates
            .filter {
                $0.id != recorded.id
                    && $0.countsTowardTotals
                    && normalize($0.rawInput ?? "") == needle
                    && abs($0.occurredAt.timeIntervalSince(recorded.occurredAt)) <= window
            }
            .min { abs($0.occurredAt.timeIntervalSince(recorded.occurredAt))
                 < abs($1.occurredAt.timeIntervalSince(recorded.occurredAt)) }
            .map {
                Suspect(transactionID: $0.id, occurredAt: $0.occurredAt, amountMinor: $0.amount.minorUnits)
            }
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }
}
