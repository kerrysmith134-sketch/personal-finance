import XCTest
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// **交互层展示映射**（把 App 层那部分抽出来测）。
///
/// 这一层的失败特征：**静默显示错**——没有编译错、没有崩溃，
/// 只是图标不对、文案不对、或者"点了没反应"。而 App 层此前没有测试目标，
/// 所以只能靠用户撞出来。这组测试就是为了**遍历全部真实取值**，把这类问题提前拦住。
final class AppPresentationTests: XCTestCase {

    // MARK: 提醒来源 → 图标

    /// **每个真实来源都必须有自己的图标**。
    ///
    /// 这条抓到过一个实际缺口：App 里在用的 `budget` 没有映射，
    /// 于是"预算提醒"落到默认 sparkle——和"未知来源"长得一样。
    func testEveryKnownSourceHasItsOwnIcon() {
        let defaultIcon = AppPresentation.icon(forCandidateSource: "__unknown__")
        var seen: [String: String] = [:]
        for source in AppPresentation.knownCandidateSources {
            let icon = AppPresentation.icon(forCandidateSource: source)
            XCTAssertFalse(icon.isEmpty, "\(source) 的图标不能为空")
            XCTAssertNotEqual(icon, defaultIcon,
                              "\(source) 落到了默认图标（\(defaultIcon)）——它需要自己的图标，"
                                + "否则用户分不清这是哪类提醒")
            if let existing = seen[icon] {
                XCTFail("\(source) 与 \(existing) 用了同一个图标（\(icon)）——两类提醒看起来一样")
            }
            seen[icon] = source
        }
    }

    /// 已知来源要能被判定为已知（未知时界面仍可用默认图标兜住，但应当能被发现）。
    func testKnownSourceDetection() {
        for source in AppPresentation.knownCandidateSources {
            XCTAssertTrue(AppPresentation.isKnownCandidateSource(source))
        }
        XCTAssertFalse(AppPresentation.isKnownCandidateSource("brandNewSource"))
    }

    /// **App 层实际用到的来源都要在清单里**——这条防的是"加了新提醒类型但没登记"。
    ///
    /// 直接扫 App 源码里的 `source: "xxx"` 字面量，与清单比对。
    func testNoUnregisteredSourceLiteralExistsInAppCode() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let appRoot = root.appendingPathComponent("App/YuzhangApp")
        var source = ""
        for file in try FileManager.default.contentsOfDirectory(at: appRoot, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" {
            source += (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        let regex = try NSRegularExpression(pattern: "source: \"([a-zA-Z]+)\"")
        let ns = source as NSString
        let found = Set(regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) })
        XCTAssertFalse(found.isEmpty, "没扫到任何 source 字面量——检查逻辑失效了")
        let missing = found.subtracting(AppPresentation.knownCandidateSources)
        XCTAssertTrue(missing.isEmpty,
                      "App 里用了这些来源，但展示映射不认识它们：\(missing.sorted())"
                        + "——它们会落到默认图标，用户分不清是哪类提醒")
    }

    // MARK: 优先级 → 颜色

    /// **穷举所有优先级档位**，且每档颜色不同（否则 P0 看起来像 P4）。
    func testEveryPriorityHasADistinctTint() {
        var seen: [String: PriorityLevel] = [:]
        for priority in PriorityLevel.allCases {
            let tint = AppPresentation.tintName(for: priority)
            XCTAssertFalse(tint.isEmpty)
            if let existing = seen[tint] {
                XCTFail("\(priority) 与 \(existing) 用了同一个颜色（\(tint)）——严重程度无法区分")
            }
            seen[tint] = priority
        }
        XCTAssertEqual(seen.count, PriorityLevel.allCases.count)
    }

    /// 最高优先级必须是"红"（这是界面传达紧迫性的唯一手段）。
    func testHighestPriorityIsRed() {
        XCTAssertEqual(AppPresentation.tintName(for: .p0), "red")
    }

    // MARK: 降级原因 → 人话

    /// 每个已登记的原因都要翻成**人话**（不等于原文），且不出现内部代码风格。
    func testEveryKnownDegradedReasonIsTranslated() {
        for reason in AppPresentation.knownDegradedReasons {
            let text = AppPresentation.degradedReasonText(reason)
            XCTAssertNotEqual(text, reason, "「\(reason)」没有被翻译")
            XCTAssertFalse(text.isEmpty)
        }
    }

    /// **未知原因原样返回**，不许编造一句话。
    ///
    /// 理由：诊断信息失真的代价比"看起来不精致"大得多。
    func testUnknownDegradedReasonIsPassedThroughVerbatim() {
        let internalCode = "someNewInternalCode"
        XCTAssertEqual(AppPresentation.degradedReasonText(internalCode), internalCode)
    }

    /// 已取消的那条用中文原因（保证中英混排也能翻）。
    func testChineseReasonIsTranslated() {
        XCTAssertEqual(AppPresentation.degradedReasonText("已取消"), "这次查询被取消了")
    }

    // MARK: 交易类型 / 日期

    func testEveryTransactionTypeHasALabel() {
        for type in TransactionType.allCases {
            XCTAssertFalse(AppPresentation.typeLabel(type).isEmpty, "\(type) 缺少中文名")
        }
    }

    /// 类型名要**互不相同**（否则列表里收支看起来一样）。
    func testTransactionTypeLabelsAreDistinct() {
        let labels = TransactionType.allCases.map(AppPresentation.typeLabel)
        XCTAssertEqual(Set(labels).count, labels.count, "类型文案有重复：\(labels)")
    }

    func testShortDateLabelUsesChineseMonthDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 13))!
        XCTAssertEqual(
            AppPresentation.shortDateLabel(date, timeZone: calendar.timeZone),
            "10月13日"
        )
    }

    /// 日期按**注入的时区**渲染（否则跨时区会显示成前一天）。
    func testShortDateLabelRespectsInjectedTimeZone() {
        // UTC 的 2026-10-13 23:00 在上海已经是 10-14
        let utc = TimeZone(identifier: "UTC")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 23))!
        XCTAssertEqual(AppPresentation.shortDateLabel(date, timeZone: utc), "10月13日")
        XCTAssertEqual(
            AppPresentation.shortDateLabel(date, timeZone: TimeZone(identifier: "Asia/Shanghai")!),
            "10月14日"
        )
    }
}

// MARK: - 云端路由文案（隐私/成本承诺的可见面）

/// 这是在告诉用户"**用谁的模型、要不要花钱**"——属于隐私与成本承诺，
/// 措辞错了就是承诺错了。此前它直接读 UserDefaults 与单例，**测不到**。
final class CloudRoutePresentationTests: XCTestCase {

    /// **PCC 可用时先说它**：否则用户会以为必须自己配 Key（多花一份钱）。
    func testPCCAvailableTakesPrecedenceOverOwnKey() {
        XCTAssertEqual(
            AppPresentation.cloudRouteSummary(pccAvailable: true, cloudEnabled: true, hasAPIKey: true),
            "Apple 免费云端模型",
            "免费通道可用时不能显示成'你自己的 API Key'"
        )
    }

    func testOwnKeyIsReportedWhenPCCUnavailable() {
        XCTAssertEqual(
            AppPresentation.cloudRouteSummary(pccAvailable: false, cloudEnabled: true, hasAPIKey: true),
            "你自己的 API Key"
        )
    }

    /// 开了但没配 Key：要如实说"只走本机"，不能让用户以为云端在工作。
    func testEnabledWithoutKeySaysLocalOnly() {
        XCTAssertEqual(
            AppPresentation.cloudRouteSummary(pccAvailable: false, cloudEnabled: true, hasAPIKey: false),
            "未配置 Key（只走本机）"
        )
    }

    func testDisabledSaysFullyOffline() {
        XCTAssertEqual(
            AppPresentation.cloudRouteSummary(pccAvailable: false, cloudEnabled: false, hasAPIKey: false),
            "未开启（完全离线）"
        )
    }

    /// 四种状态的文案必须**互不相同**（否则用户分不清当前走哪条路）。
    func testAllFourStatesAreDistinct() {
        let summaries = [
            AppPresentation.cloudRouteSummary(pccAvailable: true, cloudEnabled: true, hasAPIKey: true),
            AppPresentation.cloudRouteSummary(pccAvailable: false, cloudEnabled: true, hasAPIKey: true),
            AppPresentation.cloudRouteSummary(pccAvailable: false, cloudEnabled: true, hasAPIKey: false),
            AppPresentation.cloudRouteSummary(pccAvailable: false, cloudEnabled: false, hasAPIKey: false),
        ]
        XCTAssertEqual(Set(summaries).count, 4, "四种状态要能区分：\(summaries)")
    }

    /// 完整说明要带上**真实模型名**（诊断时最关键的一问：这是哪个模型答的）。
    func testDescriptionIncludesTheModelName() {
        let text = AppPresentation.cloudRouteDescription(
            pccAvailable: false, pccUnavailableMessage: nil,
            cloudEnabled: true, hasAPIKey: true, model: "deepseek-chat"
        )
        XCTAssertTrue(text.contains("deepseek-chat"), "要说清是哪个模型：\(text)")
    }

    /// PCC 不可用时，完整说明要透出**具体原因**（而不是笼统一句"不可用"）。
    func testDescriptionSurfacesPCCUnavailableReason() {
        let text = AppPresentation.cloudRouteDescription(
            pccAvailable: false, pccUnavailableMessage: "此地区不可用",
            cloudEnabled: true, hasAPIKey: false, model: "x"
        )
        XCTAssertTrue(text.contains("此地区不可用"), "要透出原因：\(text)")
    }

    /// 完全离线时不该提"缺 Key"（用户根本没开云端，这不是问题）。
    func testOfflineStateDoesNotMentionMissingKey() {
        let text = AppPresentation.cloudRouteDescription(
            pccAvailable: false, pccUnavailableMessage: "无",
            cloudEnabled: false, hasAPIKey: false, model: "x"
        )
        XCTAssertFalse(text.contains("Key"), "没开云端就不该说缺 Key：\(text)")
    }
}
