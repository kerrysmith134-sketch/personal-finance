import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 第 51-53 轮：置信度标定的地基（备忘录第 9 项）。
final class ConfidenceCalibrationTests: XCTestCase {

    // 第 51 轮（金样本）：把**当前**的加法魔数结果钉成 golden——
    // 抽成 ParserConfidencePolicy 后，默认 policy 的输出必须与这里逐字一致
    // （标定 = 改 policy 的字段，而不是改 9 处 +=；改坏任何权重这条会先红）。
    func testGoldenConfidenceForCanonicalInputs() {
        // 全信号：类型词 + 金额 + 日期 + 账户 + 商户
        let full = ChineseRuleParser.parse("昨天用支付宝给瑞幸 35")
        // 最小信号：只有金额
        let minimal = ChineseRuleParser.parse("咖啡 35")
        // 重构前采集的 golden：full 撞 0.95 帽子，minimal = 0.4+0.05+0.25+0.1。
        // 改任何权重、加任何信号、动累加顺序——这条先红。
        XCTAssertEqual(full.extraction.confidence.value, 0.95, accuracy: 1e-12)
        XCTAssertEqual(minimal.extraction.confidence.value, 0.8, accuracy: 1e-12)
    }

    // 第 52 轮：规则置信度数值要进学习事件——否则标定永远没有数据。
    // （此前只记"猜了什么/改成了什么"，没有"当时把握多少"，无法按置信度分桶统计。）
    func testCorrectionCarriesPredictedConfidence() {
        let predicted = TransactionExtraction(
            amount: MoneyCandidate(minorUnits: 3_500, currency: .cny, confidence: FieldConfidence(0.9)),
            category: "餐饮",
            type: .expense,
            confidence: FieldConfidence(0.8)
        )
        let event = CorrectionSensor.observe(
            predicted: predicted,
            confirmed: CorrectionSensor.ConfirmedValues(
                amountMinor: 3_500, categoryName: "交通",
                merchantName: nil, type: .expense,
                aiProposedAmount: true, aiProposedCategory: true,
                aiProposedMerchant: false, aiProposedType: true,
                learnedKeyword: nil
            ),
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
            modality: .text
        )
        let categoryChange = event.changes.first { $0.field.contains("category") }
        XCTAssertNotNil(categoryChange)
        XCTAssertEqual(categoryChange?.confidence ?? -1, 0.8, accuracy: 0.0001,
                       "预测时的置信度必须随观察落盘（按它分桶才能标定）")
    }

    // 第 53 轮：FieldChange 的 confidence 是可选字段——旧数据（没有该键）解码为 nil，
    // 不能让历史学习事件解码失败（learning_events 是 JSON 列）。
    func testFieldChangeDecodesLegacyJSONWithoutConfidence() throws {
        let json = #"{"field":"category","before":"餐饮","after":"交通","origin":"aiPrediction"}"#
        let change = try JSONDecoder().decode(FieldChange.self, from: Data(json.utf8))
        XCTAssertNil(change.confidence)
        XCTAssertEqual(change.field, "category")
    }
}
