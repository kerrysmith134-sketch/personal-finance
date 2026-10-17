import XCTest
import YuzhangShared
@testable import YuzhangProduct

/// **账本打不开时对用户说什么**（TDD · 第 8 轮）。
///
/// 用户实测反馈"提示已不可用"——查下来根因是：`bootstrap` 失败后错误被存进一个
/// **从未被显示**的属性，用户看到的是空白首页，只能得出"这 App 坏了"。
final class BootstrapFailureCopyTests: XCTestCase {

    /// 每种原因都要有**能据此行动**的话，而不是"出错了"。
    func testEveryFailureHasActionableCopy() {
        let cases: [(LedgerOpenFailureKind, String)] = [
            (.diskFull, "存储"),
            (.versionTooNew, "更新"),
            (.corrupted, "备份"),
            (.unknown, "重试"),
        ]
        for (kind, expected) in cases {
            let copy = BootstrapFailureCopy.copy(failure: kind, rawDescription: "raw")
            XCTAssertFalse(copy.headline.isEmpty)
            // 用户读的是"标题 + 详情"整体，所以合起来检查关键词
            let combined = copy.headline + copy.detail
            XCTAssertTrue(combined.contains(expected),
                          "\(kind) 的文案应当提到「\(expected)」：\(combined)")
        }
    }

    /// **磁盘满**：可重试，且必须说明"账目没被删"（否则用户会以为钱的数据没了）。
    func testDiskFullReassuresDataIsSafe() {
        let copy = BootstrapFailureCopy.copy(failure: .diskFull, rawDescription: "x")
        XCTAssertTrue(copy.isRetryable)
        XCTAssertTrue(copy.detail.contains("没有被删除"), copy.detail)
    }

    /// **版本过新**：不可重试，且必须劝阻删 App（删了账目一起没）。
    func testVersionTooNewSaysDoNotDeleteTheApp() {
        let copy = BootstrapFailureCopy.copy(failure: .versionTooNew, rawDescription: "x")
        XCTAssertFalse(copy.isRetryable, "重试没用——要更新 App")
        XCTAssertTrue(copy.detail.contains("不要"), copy.detail)
        XCTAssertTrue(copy.detail.contains("删"), copy.detail)
    }

    /// **损坏**：指向备份恢复，且劝阻删 App。
    func testCorruptedPointsToBackupRestore() {
        let copy = BootstrapFailureCopy.copy(failure: .corrupted, rawDescription: "x")
        XCTAssertTrue(copy.detail.contains("备份"), copy.detail)
        XCTAssertFalse(copy.isRetryable)
    }

    /// 未知原因：保留原始描述便于排查，且可重试。
    func testUnknownKeepsRawDescriptionAndIsRetryable() {
        let copy = BootstrapFailureCopy.copy(failure: .unknown, rawDescription: "SQLITE_IOERR")
        XCTAssertTrue(copy.isRetryable)
        XCTAssertTrue(copy.detail.contains("SQLITE_IOERR"), copy.detail)
    }

    /// 没有类型化原因时也要给文案（不能返回 nil 让界面空白）。
    func testNilFailureStillProducesCopy() {
        let copy = BootstrapFailureCopy.copy(failure: nil, rawDescription: "boom")
        XCTAssertFalse(copy.headline.isEmpty)
        XCTAssertTrue(copy.isRetryable)
    }
}
