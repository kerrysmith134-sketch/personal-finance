import XCTest
import YuzhangDomain
@testable import YuzhangProduct

/// 用户可见的错误文案：**统一人话化**，不漏机器标识。
///
/// 根因：App 里 40+ 处 `notice("…失败：\(error.localizedDescription)")`——
/// 而 Foundation 对**未实现 LocalizedError** 的错误给的是桥接占位串
/// `The operation couldn't be completed. (YuzhangData.DatabaseError error 0.)`：
/// 英文 + 模块名 + 类型名，全漏给用户（项目明确教训：不许把枚举名漏给用户）。
/// 这里给全 App 一个统一出口：先尊重错误自己的中文描述，再对
/// 解码/网络错误给可行动的短句，最后兜底绝不回吐桥接串。
final class ErrorCopyTests: XCTestCase {
    private struct OpaqueError: Error {}

    /// 已实现 LocalizedError 的错误：**原样尊重**（不要覆盖业务自己的话术）。
    func testLocalizedErrorPassthrough() {
        XCTAssertEqual(
            ErrorCopy.message(for: CategoryEditError.duplicateName("咖啡")),
            "已经有「咖啡」这个分类了"
        )
    }

    /// 解码失败（恢复备份最常见的坏路径）：给用户能懂的一句话，而不是
    /// "The data couldn't be read because it isn't in the correct format."
    func testDecodingErrorIsHuman() {
        let error = DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "not json")
        )
        let text = ErrorCopy.message(for: error)
        XCTAssertTrue(text.contains(where: { $0.isCJK }), text)
        XCTAssertFalse(text.contains("couldn't be read"), text)
        XCTAssertFalse(text.lowercased().contains("decoding"), text)
    }

    /// 网络错误按类型给可行动的话：断网/超时/连不上是三种不同的下一步。
    func testURLErrorsAreActionable() {
        let offline = ErrorCopy.message(for: URLError(.notConnectedToInternet))
        XCTAssertTrue(offline.contains("网络"), offline)

        let timeout = ErrorCopy.message(for: URLError(.timedOut))
        XCTAssertTrue(timeout.contains("超时"), timeout)

        let cannotConnect = ErrorCopy.message(for: URLError(.cannotConnectToHost))
        XCTAssertTrue(cannotConnect.contains("连不上"), cannotConnect)
    }

    /// 桥接占位串（未实现 LocalizedError 的 Swift 错误）**绝不回吐**：
    /// 既不能出现英文，也不能出现模块名/类型名。
    func testBridgePlaceholderIsReplacedByChinese() {
        // 桥接串**随系统语言**变化（英文 "couldn't be completed" / 中文 "未能完成操作"），
        // 但两种都带模块名/类型名——所以断言钉"不漏类型名"，不赌机器 locale。
        let bridged = (OpaqueError() as NSError).localizedDescription
        XCTAssertTrue(bridged.contains("OpaqueError"),
                      "前提：Foundation 的桥接串带类型名（\(bridged)）")

        let text = ErrorCopy.message(for: OpaqueError())
        XCTAssertFalse(text.contains("couldn't be completed"), text)
        XCTAssertFalse(text.contains("未能完成操作"), text)
        XCTAssertFalse(text.contains("OpaqueError"), text)
        XCTAssertTrue(text.contains(where: { $0.isCJK }), text)
    }

    /// 英文桥接串用弯撇号（"couldn’t"，U+2019）时同样要拦下——CI 的英文环境就是这个形态，
    /// 只比对直撇号会把 "(Module.Type error 1.)" 漏给用户。
    func testBridgePlaceholderWithCurlyApostropheIsReplaced() {
        let error = NSError(
            domain: "yuzhang.test", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The operation couldn\u{2019}t be completed. (YuzhangProduct.OpaqueFixture error 1.)"]
        )
        let text = ErrorCopy.message(for: error)
        XCTAssertFalse(text.contains("OpaqueFixture"), text)
        XCTAssertFalse(text.contains("couldn\u{2019}t be completed"), text)
        XCTAssertTrue(text.contains("操作没完成"), text)
    }

    /// 带自定义中文描述的 NSError：尊重它（不要把所有错误都吞成兜底话术）。
    func testCustomNSErrorDescriptionIsRespected() {
        let error = NSError(
            domain: "yuzhang.test", code: 42,
            userInfo: [NSLocalizedDescriptionKey: "这一笔已经被冲销过了"]
        )
        XCTAssertEqual(ErrorCopy.message(for: error), "这一笔已经被冲销过了")
    }

    /// 空描述也要给一句话（不能返回空串让界面出现"失败："）。
    func testEmptyDescriptionFallsBackToChinese() {
        let error = NSError(domain: "yuzhang.test", code: 7, userInfo: [NSLocalizedDescriptionKey: ""])
        let text = ErrorCopy.message(for: error)
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(text.contains(where: { $0.isCJK }), text)
    }
}

private extension Character {
    var isCJK: Bool { isASCII == false && isLetter }
}
