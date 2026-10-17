import XCTest
@testable import YuzhangProduct

/// **上架必需的对外说明**：AI 是可选的、以及财务边界。
///
/// 这两段文案不是"装饰"：
/// · 不说"不联网也能用"，用户会以为必须先申请 API Key 而直接放弃；
/// · 不说"不是理财顾问"，一个自称财务助理的 App 会让审核质疑定位，
///   也会让用户误以为这是投资建议。
final class LegalCopyTests: XCTestCase {

    /// AI 可选性：必须明说"不联网也能用"以及本机做了什么。
    func testAIOptionalNoticeSaysItWorksOffline() {
        let text = LegalText.aiOptionalNotice
        XCTAssertTrue(text.contains("不联网也能用"), text)
        XCTAssertTrue(text.contains("本机"), "要说清哪些能力在本机完成：\(text)")
        XCTAssertTrue(text.contains("Key"), "要提到 Key 是可选的：\(text)")
        XCTAssertTrue(text.contains("Apple"), "要说明有免费通道：\(text)")
    }

    /// 必须说明"模型算出来的数字要能被账本对上，否则拦下"——
    /// 这是本产品最核心的信任机制，用户有权知道。
    func testAIOptionalNoticeExplainsTheNumberFirewall() {
        let text = LegalText.aiOptionalNotice
        XCTAssertTrue(text.contains("拦下") || text.contains("对上"), text)
    }

    /// 免责声明必须点明"不是投资/税务/法律建议"，且不要把话说成"保证准确"。
    func testDisclaimerDisclaimsAdvice() {
        let text = LegalText.financialDisclaimer
        XCTAssertTrue(text.contains("不是理财顾问"), text)
        XCTAssertTrue(text.contains("投资"), text)
        XCTAssertTrue(text.contains("税务"), text)
        XCTAssertTrue(text.contains("法律"), text)
        XCTAssertTrue(text.contains("估算"), "要说明预测是估算：\(text)")
        XCTAssertFalse(text.contains("保证"), "不得承诺准确")
    }

    /// 两段文案都要非空且不太短（空文案会让界面看起来像坏了）。
    func testCopyIsNonTrivial() {
        XCTAssertGreaterThan(LegalText.aiOptionalNotice.count, 80)
        XCTAssertGreaterThan(LegalText.financialDisclaimer.count, 60)
    }
}
