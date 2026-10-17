import Foundation

// 发往云端前的**号码类个人信息**擦除。
//
// 为什么在 provider 这一层做（而不是各调用点自己做）：全 App 只有这一个真正的出网点
// （SourceHygieneTests 的出网白名单可以证明），在这里擦一次就覆盖所有云端路径，
// 而且"承诺"与"实现"能被同一个位置锚住——docs/07 承诺「云端调用脱敏」，这里就是兑现。
//
// 边界（不粉饰）：只擦**号码类**标识（手机号/银行卡号/证件号）。
// 中文姓名没有可靠的无模型识别办法，不做假承诺——发给云端的内容以隐私说明
// （LegalText §三）披露的为准：「你提问所涉及的口径摘要或小票识别文本」。
// 金额不受影响：小额数字不匹配任何一条模式；号码防火墙（NumericFirewall）的
// 允许集合来自**工具输出**而不是提示词，所以擦除提示词不会影响数字校验。
public enum CloudScrubber {
    /// 顺序即优先级：证件号（18 位，末位可为 X）必须先于卡号（16 位以上）。
    static let patterns: [(regex: String, replacement: String)] = [
        ("(?<!\\d)\\d{17}[0-9Xx](?!\\d)", "〔证件号〕"),
        // 16 位以上的一整段数字必是卡号/流水号（金额到不了 16 位）；
        // **不设上限**——写成 {16,19} 时 20 位流水号会从缝里整条漏掉（测试抓到过）。
        ("(?<!\\d)\\d{16,}(?!\\d)", "〔卡号〕"),
        ("(?<!\\d)1[3-9]\\d{9}(?!\\d)", "〔手机号〕"),
    ]

    public static func scrub(_ text: String) -> String {
        var result = text
        for (pattern, replacement) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            result = regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: replacement
            )
        }
        return result
    }
}
