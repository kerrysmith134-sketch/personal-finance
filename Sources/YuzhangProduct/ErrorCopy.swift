import Foundation
import YuzhangShared

// 用户可见错误文案的**统一出口**。
//
// 背景（真泄漏）：App 里 40+ 处 `notice("…失败：\(error.localizedDescription)")`。
// Foundation 对**未实现 LocalizedError** 的错误给的是桥接占位串：
//   The operation couldn't be completed. (YuzhangData.DatabaseError error 0.)
// ——英文 + 模块名 + 类型名，全部漏给用户（项目明确教训：不许把枚举名漏给用户）。
//
// 分工（三层，从尊重到兜底）：
//   1. 错误自己会说人话（LocalizedError.errorDescription）→ **原样尊重**，
//      不覆盖业务话术（如「已经有「咖啡」这个分类了」）；
//   2. 已知可分类的系统错误（解码 / 网络）→ 给**可行动**的短句
//      （备份格式坏 / 断网 / 超时 / 连不上是四种不同的下一步）；
//   3. 其余（含桥接占位串）→ 中文兜底 + 技术细节只进日志，
//      绝不让用户看到 "couldn't be completed" 或类型名。

public enum ErrorCopy {
    /// 用户可见的一句话。永不为空。
    public static func message(for error: Error) -> String {
        // 1) 业务自己的中文描述优先。
        if let localized = (error as? LocalizedError)?.errorDescription,
           !localized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return localized
        }
        // 2) 系统错误的可行动短句。
        if error is DecodingError {
            return "数据格式不对（可能不是语账导出的文件，或文件已损坏）"
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "网络断了，连不上服务"
            case .timedOut:
                return "网络超时，稍后再试"
            case .cannotFindHost, .cannotConnectToHost:
                return "连不上服务器"
            case .userAuthenticationRequired:
                return "认证失效，请重新登录或检查密钥"
            default:
                return "网络请求失败（\(urlError.code.rawValue)）"
            }
        }
        // 3) Foundation 桥接描述：中文保留，桥接占位串换人话。
        let described = (error as NSError).localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !described.isEmpty else {
            return "操作没完成，请重试；如果一直这样，把日志发给我们"
        }
        // 桥接占位串：**随系统语言**可能是英文或中文——
        //   英文："The operation couldn't be completed. (Module.Type error 0.)"
        //   中文："未能完成操作。（Module.Type错误0。）"
        // 两种都带模块名/类型名，绝不能漏给用户（测试不赌机器 locale，见 ErrorCopyTests）。
        // 注意英文串里的撇号可能是弯引号（’ U+2019，"couldn’t"）——CI 的英文环境就是它，
        // 只比对直引号会漏判并把类型名漏给用户 → 先归一化撇号再判。
        let normalized = described.replacingOccurrences(of: "\u{2019}", with: "'")
        if normalized.contains("couldn't be completed")
            || described.contains("未能完成操作") {
            return "操作没完成，请重试；如果一直这样，把日志发给我们"
        }
        return described
    }
}
