import XCTest
@testable import YuzhangProduct

/// 第 26 轮：**权限被拒必须说出来并给出路**（不能静默失败）。
///
/// 缺陷来源：排期用 `try?`，权限被拒时静默——开关显示"已开启每周摘要"，
/// 而系统永远不会送达（与之前"点麦克风没反应"是同一类问题）。
final class NotificationPermissionCopyTests: XCTestCase {
    func testDeniedPermissionsHaveActionableCopy() {
        let message = try? XCTUnwrap(NotificationPermissionError.denied.errorDescription)
        let text = message ?? ""
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(text.contains("设置"), "要告诉用户去哪开：\(text)")
        XCTAssertTrue(text.contains("通知"), "要说清开什么权限：\(text)")
    }

    /// 每周摘要的排期口径：固定标识符 + 周日 20:00（可重复、可取消）。
    func testWeeklySummaryStillHasAStableIdentity() {
        XCTAssertEqual(WeeklySummarySchedule.identifier, "yuzhang.weekly-summary")
        XCTAssertEqual(WeeklySummarySchedule.weekday, 1)
        XCTAssertEqual(WeeklySummarySchedule.hour, 20)
    }
}
