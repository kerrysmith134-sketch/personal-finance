import XCTest
@testable import YuzhangData

/// **账本打不开的类型化归类**（TDD · 第 8 轮）。
///
/// 底层 `DatabaseError` 是 internal 的，App 层没法按类型翻译；
/// 所以由存储层归类成公开枚举，App 才能给出"能行动"的一句话。
final class LedgerOpenFailureTests: XCTestCase {

    func testDiskFullMessageIsClassified() {
        XCTAssertEqual(LedgerOpenFailure.classify("database or disk is full"), .diskFull)
        XCTAssertEqual(LedgerOpenFailure.classify("no space left on device"), .diskFull)
    }

    func testCorruptMessagesAreClassified() {
        XCTAssertEqual(LedgerOpenFailure.classify("file is not a database"), .corrupted)
        XCTAssertEqual(LedgerOpenFailure.classify("database disk image is malformed"), .corrupted)
    }

    func testUnknownMessageIsPreserved() {
        guard case .unknown(let raw) = LedgerOpenFailure.classify("something odd") else {
            return XCTFail("未知消息应归为 unknown")
        }
        XCTAssertEqual(raw, "something odd", "原始描述要保留，便于排查")
    }

    /// 归类不能把"普通错误"误判成需要特定处理的原因（误判会让提示语说错话）。
    func testOrdinaryErrorIsNotMisclassified() {
        for message in ["table already exists", "UNIQUE constraint failed", "busy"] {
            if case .unknown = LedgerOpenFailure.classify(message) {} else {
                XCTFail("「\(message)」不该被归到特定原因")
            }
        }
    }
}
