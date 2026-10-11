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

    /// 第 22 轮：**政策有实质性变更时必须再告知一次**。
    /// 这条逻辑早就写在 `LegalConsent.needsNotice` 里，但 App 里**没有任何界面读它**——
    /// 也就是说政策改版时用户永远不会被告知（合规上不允许）。
    /// 这一组把语义钉住，界面那侧由 `AboutPrivacyScreen` 的"待阅读"入口兑现。
    func testPolicyUpgradeRequiresFreshNotice() {
        let current = LegalText.privacyPolicyVersion
        // 没同意过 → 要告知
        XCTAssertTrue(LegalConsent.needsNotice(acceptedVersion: nil, currentVersion: current))
        // 同意过当前版本 → 不再打扰
        XCTAssertFalse(LegalConsent.needsNotice(acceptedVersion: current, currentVersion: current))
        // 政策升版（用户同意的是旧版）→ 必须再告知
        XCTAssertTrue(LegalConsent.needsNotice(acceptedVersion: "v0.9", currentVersion: current))
    }

    /// 版本号必须是有实质内容的字符串（空串会让"已同意"判定失效：空 == 空 就永远不需要告知）。
    func testPolicyVersionIsMeaningful() {
        XCTAssertFalse(LegalText.privacyPolicyVersion.isEmpty)
        XCTAssertTrue(LegalConsent.needsNotice(acceptedVersion: "", currentVersion: LegalText.privacyPolicyVersion),
                      "空版本号等于没同意过 → 必须告知（而不是被当成已同意）")
    }

    /// 第 22 轮：「每周摘要」的排期必须是**每周重复**且可取消。
    /// 此前排的是"下一次周日 + repeats:false + 随机 ID"：名不副实（一辈子只响一次），
    /// 重复开启会叠加多条，关了也取消不掉（没有 ID 可取消）。
    func testWeeklySummaryScheduleIsWeeklyAndCancellable() {
        XCTAssertEqual(WeeklySummarySchedule.weekday, 1, "Calendar 里 1 = 周日")
        XCTAssertEqual(WeeklySummarySchedule.hour, 20)
        let components = WeeklySummarySchedule.triggerComponents()
        XCTAssertEqual(components.weekday, 1)
        XCTAssertEqual(components.hour, 20)
        XCTAssertEqual(components.minute, 0)
        // 固定标识符：开启即替换、关闭可取消（随机 UUID 做不到这两件事）
        XCTAssertEqual(WeeklySummarySchedule.identifier, "yuzhang.weekly-summary")
    }
}
