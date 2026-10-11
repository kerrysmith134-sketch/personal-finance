import XCTest
import Foundation
@testable import YuzhangProduct

// MARK: 双源交叉验证（本机识别 + 云端 OCR）

final class ReceiptVerificationTests: XCTestCase {
    private func result(_ lines: [String]) -> ReceiptOCR.Result {
        ReceiptOCR.Result(text: lines.joined(separator: "\n"), lines: lines)
    }

    /// 两个来源都抽出 ¥609.00 → 才算"验证通过"，置信度提到 high。
    /// 这两份是**真实**输出：设备端 Vision 37 行 + 百度 OCR 88 行。
    func testTwoRealSourcesAgreeOnPaidAmount() {
        let outcome = ReceiptVerification.reconcile(findings: [
            ("本机识别", result(ReceiptSummaryBlockTests.deviceVisionFurongtangLines)),
            ("百度 OCR", result(ReceiptSummaryBlockTests.baiduFurongtangLines)),
        ])
        XCTAssertEqual(outcome.agreement, .agreed)
        XCTAssertEqual(outcome.total?.amountMinor, 60_900)
        XCTAssertEqual(outcome.total?.confidence, .high, "两源一致才能给高置信")
        XCTAssertFalse(outcome.total?.mismatch == true, "一致时不该再标「请核对」")
        XCTAssertTrue(outcome.note.contains("本机识别"), "说明里要能看出是谁验证的：\(outcome.note)")
        XCTAssertTrue(outcome.note.contains("百度 OCR"))
        XCTAssertTrue(outcome.note.contains("609"), outcome.note)
        XCTAssertEqual(outcome.perSource.count, 2)
        XCTAssertEqual(outcome.perSource.map(\.amountMinor), [60_900, 60_900])
    }

    /// 两个来源不一致：**不得替用户拍板**，降级为低置信 + 请核对，并如实列出两边各读到什么。
    func testDisagreementIsSurfacedNotSilentlyResolved() {
        let outcome = ReceiptVerification.reconcile(findings: [
            ("本机识别", result(ReceiptSummaryBlockTests.deviceVisionFurongtangLines)),
            ("百度 OCR", result(["小馆", "拿铁 32.00", "蛋糕 18.00"])),
        ])
        XCTAssertEqual(outcome.agreement, .disagreed)
        XCTAssertEqual(outcome.total?.confidence, .low)
        XCTAssertTrue(outcome.total?.mismatch == true, "不一致必须标记为需要核对")
        XCTAssertTrue(outcome.note.contains("不一致"), outcome.note)
        XCTAssertTrue(outcome.note.contains("609"), "要把两边各自的数字都说出来：\(outcome.note)")
        XCTAssertTrue(outcome.note.contains("¥50"), "未满整元的金额由 MoneyText 统一格式化：\(outcome.note)")
        XCTAssertEqual(outcome.perSource.map(\.amountMinor), [60_900, 5_000])
    }

    /// 只有一个来源出数（另一个没读出来）→ 不能让人以为"验证过了"。
    func testSingleSourceSaysWhichOneFailed() {
        let outcome = ReceiptVerification.reconcile(findings: [
            ("本机识别", result(["没读到有用的字"])),
            ("百度 OCR", result(ReceiptSummaryBlockTests.baiduFurongtangLines)),
        ])
        XCTAssertEqual(outcome.agreement, .singleSource)
        XCTAssertEqual(outcome.total?.amountMinor, 60_900)
        XCTAssertTrue(outcome.note.contains("本机识别"), "要说明是哪个来源没出数：\(outcome.note)")
        XCTAssertTrue(outcome.note.contains("没读出金额"))
    }

    /// 只有一个来源（用户没开云端 OCR）时，行为与今天一致：按单一来源给结论。
    func testOnDeviceOnlyKeepsCurrentBehaviour() {
        let outcome = ReceiptVerification.reconcile(findings: [
            ("本机识别", result(ReceiptSummaryBlockTests.deviceVisionFurongtangLines)),
        ])
        XCTAssertEqual(outcome.agreement, .singleSource)
        XCTAssertEqual(outcome.total?.amountMinor, 60_900)
        XCTAssertEqual(outcome.total?.confidence, .medium, "单来源不该被抬到 high")
        XCTAssertFalse(outcome.note.contains("没读出金额"))
    }

    /// 两边都没抽出金额 → 明确要用户手填，而不是给个 0。
    func testNoAmountAtAllAsksTheUserToFillIn() {
        let outcome = ReceiptVerification.reconcile(findings: [
            ("本机识别", result(["一张看不清的纸", "感谢光临"])),
            ("百度 OCR", result(["感谢光临"])),
        ])
        XCTAssertEqual(outcome.agreement, .none)
        XCTAssertNil(outcome.total)
        XCTAssertTrue(outcome.note.contains("手动填"), outcome.note)
        XCTAssertEqual(outcome.perSource.map(\.amountMinor), [nil, nil])
    }

    /// 三个来源两两一致也要能算"一致"（将来接第二个云端源时不用改逻辑）。
    func testMoreThanTwoSourcesAgreeing() {
        let outcome = ReceiptVerification.reconcile(findings: [
            ("本机识别", result(ReceiptSummaryBlockTests.deviceVisionFurongtangLines)),
            ("百度 OCR", result(ReceiptSummaryBlockTests.baiduFurongtangLines)),
            ("备用来源", result(ReceiptSummaryBlockTests.baiduFurongtangLines)),
        ])
        XCTAssertEqual(outcome.agreement, .agreed)
        XCTAssertEqual(outcome.total?.amountMinor, 60_900)
        XCTAssertEqual(outcome.total?.confidence, .high)
    }
}
