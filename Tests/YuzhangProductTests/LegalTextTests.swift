import XCTest
import Foundation
@testable import YuzhangProduct

/// 政策文本与代码行为必须一致——写了却没做（或做了却没写）都是欺骗。
///
/// 这一组测试的价值在于：**隐私政策是最容易腐烂的文档**（代码变了、文案没改）。
/// 把它变成会失败的测试，就不会腐烂。
final class LegalTextTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func sourceText(under directory: String) throws -> String {
        let root = repositoryRoot.appendingPathComponent(directory)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return "" }
        var text = ""
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            text += (try? String(contentsOf: url, encoding: String.Encoding.utf8)) ?? ""
        }
        return text
    }

    /// 政策提到的两处联网，必须与源码里的真实出网面一致。
    func testPolicyMatchesActualNetworkSurface() throws {
        let policy = LegalText.privacyPolicy
        let sources = try sourceText(under: "Sources") + sourceText(under: "App")

        let usesCloudAI = sources.contains("OpenAICompatibleProvider")
        let usesFXFetch = sources.contains("api.frankfurter.app")

        if usesCloudAI {
            XCTAssertTrue(policy.contains("云端 AI"), "代码里有云端 AI，政策必须说明它")
            XCTAssertTrue(policy.contains("默认关闭"), "云端 AI 是默认关闭的，政策要说清")
        }
        if usesFXFetch {
            XCTAssertTrue(policy.contains("frankfurter.app"), "代码里有汇率查询，政策必须点名说明")
            XCTAssertTrue(policy.contains("货币对"), "要说明汇率查询只发货币对、不发账目数据")
        }
    }

    /// 政策承诺的删除能力，必须在代码里真实存在。
    func testPolicyPromisesOnlyWhatTheCodeCanDo() throws {
        // 两个目录都要搜：清空能力在 Sources，小票图片路径在 App 层
        let all = try sourceText(under: "Sources") + sourceText(under: "App")
        XCTAssertTrue(all.contains("func wipeAllData"),
                      "政策写了「一键清空全部数据」，代码里必须有对应能力")
        XCTAssertTrue(all.contains("receiptsDirectory") && all.contains("wipeAllData"),
                      "政策写了连小票图片一起删，代码里必须有清空时清理图片的路径")
    }

    /// 关键承诺不能丢：只存本机 / 无账号 / 不追踪 / 密钥在钥匙串。
    func testKeyPromisesArePresent() {
        let policy = LegalText.privacyPolicy
        for promise in ["没有账号体系", "不上传", "不做跨 App 追踪", "钥匙串", "清空所有数据"] {
            XCTAssertTrue(policy.contains(promise), "隐私政策缺少关键承诺：\(promise)")
        }
    }

    /// 必须声明"不构成建议"——这是产品红线（AI 不替用户做财务决定）。
    func testDisclaimerIsPresentInBothDocuments() {
        XCTAssertTrue(LegalText.termsOfService.contains("不构成"), "用户协议必须有不构成建议条款")
        XCTAssertTrue(LegalText.privacyPolicy.contains("不构成"), "隐私政策里 AI 一节也必须声明")
    }

    /// 两级文本都要有版本号与生效日期（上架材料要）
    func testDocumentsCarryVersionAndDate() {
        for document in [LegalText.privacyPolicy, LegalText.termsOfService] {
            XCTAssertTrue(document.contains(LegalText.privacyPolicyVersion))
            XCTAssertTrue(document.contains(LegalText.privacyPolicyEffectiveDate))
        }
    }
}
