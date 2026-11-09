import XCTest
@testable import YuzhangData

/// 数据层错误的**人话**：`DatabaseError` 此前不是 LocalizedError，
/// `error.localizedDescription` 给的是桥接占位串
/// 「The operation couldn't be completed. (YuzhangData.DatabaseError error 0.)」——
/// 英文 + 模块名 + 类型名，App 里 40+ 处失败提示原样显示给用户。
/// 补上中文描述后，所有既有 `localizedDescription` 调用点自动变人话。
final class DatabaseErrorCopyTests: XCTestCase {
    func testDescriptionsAreChineseAndFreeOfMachineIdentifiers() {
        let errors: [DatabaseError] = [
            .openFailed("unable to open database file"),
            .executionFailed(sql: "SELECT 1", message: "no such table"),
        ]
        for error in errors {
            let text = error.localizedDescription
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("couldn't be completed"), text)
            XCTAssertFalse(text.contains("DatabaseError"), text)
            XCTAssertFalse(text.contains("YuzhangData"), text)
            XCTAssertTrue(text.contains(where: { $0.isCJK }), "应是中文：\(text)")
        }
    }

    /// SQL/底层消息**不进用户文案**（技术细节进日志；用户只需要知道"哪一步失败"）。
    func testTechnicalDetailDoesNotLeak() {
        let text = DatabaseError.executionFailed(sql: "SELECT * FROM secrets", message: "no such table: secrets")
            .localizedDescription
        XCTAssertFalse(text.contains("SELECT"), text)
        XCTAssertFalse(text.contains("secrets"), text)
    }
}

private extension Character {
    var isCJK: Bool { isASCII == false && isLetter }
}
