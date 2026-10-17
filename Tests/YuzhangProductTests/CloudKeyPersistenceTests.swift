import XCTest
@testable import YuzhangProduct

/// **密钥绝不落明文**（TDD）。
///
/// 此前"钥匙串不可用"时会写 UserDefaults 明文作为兜底——与项目自己的
/// "密钥不该躺在 plist 里"纪律冲突，而这条路只在少数设备走到，平时看不见。
final class CloudKeyPersistenceTests: XCTestCase {

    func testSuccessfulSecureWriteIsStoredSecurely() {
        XCTAssertEqual(CloudKeyPersistence.decide(key: "sk-abc", secureStoreSucceeded: true), .storedSecurely)
    }

    /// 钥匙串不可用 → **只留内存**，不落盘。
    func testSecureStoreFailureBecomesMemoryOnly() {
        XCTAssertEqual(CloudKeyPersistence.decide(key: "sk-abc", secureStoreSucceeded: false), .memoryOnly)
    }

    /// 用户清空 Key → 清除（含抹掉历史明文副本）。
    func testEmptyKeyMeansCleared() {
        XCTAssertEqual(CloudKeyPersistence.decide(key: "", secureStoreSucceeded: true), .cleared)
        XCTAssertEqual(CloudKeyPersistence.decide(key: "", secureStoreSucceeded: false), .cleared,
                       "清空 Key 与钥匙串是否可用无关")
    }

    /// **核心不变量**：三种结果都不许写明文。
    ///
    /// 这条是"以后谁再加一条明文兜底就被拦住"的地方。
    func testNoOutcomeEverWritesPlaintext() {
        for outcome in [CloudKeyPersistence.Outcome.storedSecurely, .cleared, .memoryOnly] {
            XCTAssertFalse(CloudKeyPersistence.writesPlaintext(outcome),
                           "\(outcome) 不允许把密钥写进 UserDefaults")
        }
    }

    /// 没保存时**必须说**，而且要说清"重启后要重新输入"。
    func testMemoryOnlyExplainsItWasNotSaved() {
        let text = CloudKeyPersistence.notice(for: .memoryOnly)
        XCTAssertNotNil(text)
        XCTAssertTrue(text!.contains("没有保存"), "要说清没保存：\(text!)")
        XCTAssertTrue(text!.contains("重启"), "要预告重启后失效：\(text!)")
    }

    /// 保存成功/清除时不该再弹一条提示（另有"已保存"的统一提示）。
    func testNoNoticeForSuccessfulOutcomes() {
        XCTAssertNil(CloudKeyPersistence.notice(for: .storedSecurely))
        XCTAssertNil(CloudKeyPersistence.notice(for: .cleared))
    }
}
