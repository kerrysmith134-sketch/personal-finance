import XCTest
import Foundation
@testable import YuzhangProduct

/// 第 36 轮 TDD：**Vision 的"双路 resume"崩溃**（崩溃级，用户看到的是"一扫小票就闪退"）。
///
/// 根因：`VNImageRequestHandler.perform` 在请求出错时**会抛**，而同一个错误也已经走了
/// Vision 的 completion 闭包 → 两条路都 `resume` → "SWIFT TASK CONTINUATION MISUSE" 断言 → 进程被 SIGTRAP 打死。
/// 崩溃日志确认的调用栈：`_assertionFailure` ← `CheckedContinuation.resume(throwing:)`
/// ← `ReceiptOCR.recognize` 的 completion 闭包。
/// 现在两条路都经 `OneShotContinuation`，只认第一次。
final class OneShotContinuationTests: XCTestCase {

    /// 第二次 resume 必须是**空操作**（而不是断言崩溃）。
    func testSecondResumeIsIgnored() async throws {
        let value = try await withCheckedThrowingContinuation { raw in
            let once = YuzhangProduct.ReceiptOCR.OneShotContinuation<Int>(raw)
            once.resume(returning: 42)                       // 第一次：生效
            once.resume(returning: 99)                       // 第二次：应被丢弃
            once.resume(throwing: OCRErrorProbe.boom)        // 错误路径：同样被丢弃
        }
        XCTAssertEqual(value, 42)
    }

    /// 先报错再成功也要以第一次为准（Vision 的真实顺序：completion 先报错，perform 再抛）。
    func testFirstThrowingResumeWins() async {
        do {
            let _: Int = try await withCheckedThrowingContinuation { raw in
                let once = YuzhangProduct.ReceiptOCR.OneShotContinuation<Int>(raw)
                once.resume(throwing: OCRErrorProbe.boom)
                once.resume(returning: 7)
            }
            XCTFail("应当以第一次（抛错）为准")
        } catch {
            XCTAssertTrue(error is OCRErrorProbe)
        }
    }

    /// 并发 resume 也只能生效一次（多线程路径）。
    func testConcurrentResumesOnlyOneWins() async throws {
        let value = try await withCheckedThrowingContinuation { raw in
            let once = YuzhangProduct.ReceiptOCR.OneShotContinuation<Int>(raw)
            DispatchQueue.concurrentPerform(iterations: 8) { index in
                once.resume(returning: index)
            }
        }
        XCTAssertTrue((0..<8).contains(value), "只可能是某一次的取值，不能崩")
    }

    /// 识别失败必须**抛错**而不是崩（这是本轮的验收点）。
    func testRecognizeThrowsOnUndecodableImageInsteadOfCrashing() async {
        let garbage = Data(repeating: 0x7B, count: 512)
        do {
            _ = try await ReceiptOCR.recognize(imageData: garbage)
            XCTFail("不可解码的图片应当抛错")
        } catch {
            XCTAssertTrue(error is ReceiptOCR.OCRError)
        }
    }
}

private enum OCRErrorProbe: Error { case boom }
