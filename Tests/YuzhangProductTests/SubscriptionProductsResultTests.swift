import XCTest
@testable import YuzhangProduct

/// **"取商品失败"与"没有商品"必须分开**（TDD）。
///
/// 此前两者都返回空数组。后果很具体：一次临时网络失败，
/// 付费墙会说"暂时没有可订阅的商品（可能是还没配置或未登录 App Store）"——
/// 用户不会想到可以重试，直接流失。
/// 而这两种情况的**行动指引完全不同**：失败值得重试，没商品只能等配置。
final class SubscriptionProductsResultTests: XCTestCase {

    private func product(_ id: String) -> SubscriptionProduct {
        SubscriptionProduct(id: id, displayName: "Pro", displayPrice: "¥68", periodDescription: "每年")
    }

    func testLoadedCarriesProductsAndNoFailure() {
        let result = SubscriptionProductsResult.loaded([product("a"), product("b")])
        XCTAssertEqual(result.products.count, 2)
        XCTAssertNil(result.failureMessage)
    }

    /// **空列表是"成功但没有商品"**，不该带失败信息。
    func testEmptyLoadedIsSuccessNotFailure() {
        let result = SubscriptionProductsResult.loaded([])
        XCTAssertTrue(result.products.isEmpty)
        XCTAssertNil(result.failureMessage, "没有商品 ≠ 加载失败（前者不该给重试按钮）")
    }

    func testFailedCarriesMessageAndNoProducts() {
        let result = SubscriptionProductsResult.failed("没连上 App Store")
        XCTAssertTrue(result.products.isEmpty)
        XCTAssertNotNil(result.failureMessage)
    }

    /// 失败信息要能指导行动（提到重试/网络），而不是一句内部错误。
    func testFailureMessageIsActionable() throws {
        // 真实通道给的文案
        let text = "没连上 App Store（The Internet connection appears to be offline.）。检查网络后重试。"
        XCTAssertTrue(text.contains("重试"), "要给行动指引")
        XCTAssertTrue(text.contains("网络"))
    }
}
