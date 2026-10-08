import XCTest
import YuzhangDomain
@testable import YuzhangAI

/// Model Router 冻结决策表（docs/01 §8）+ 管理操作不变量。
final class ModelRouterTests: XCTestCase {
    private func ctx(
        sufficient: Bool = false, length: Int = 10, numbers: Bool = true,
        multi: Bool = false, cloud: Bool = true, onDevice: Bool = true
    ) -> RouteContext {
        RouteContext(localConfidenceSufficient: sufficient, inputLength: length,
                     containsNumbers: numbers, multiClause: multi,
                     cloudEnabled: cloud, onDeviceAvailable: onDevice)
    }
    private func route(_ sufficient: Bool, cloud: Bool, onDevice: Bool) -> ModelTier {
        ModelRouter.route(ctx(sufficient: sufficient, cloud: cloud, onDevice: onDevice))
    }

    /// 冻结决策表：规则达标 → 本地；复杂 → 端侧优先；端侧不可用且开启云端 → 云端；其余本地兜底。
    func testDecisionTable() {
        XCTAssertEqual(route(true, cloud: true, onDevice: true), .localRules)
        XCTAssertEqual(route(false, cloud: true, onDevice: true), .onDevice)
        XCTAssertEqual(ModelRouter.route(ctx(sufficient: false, length: 20, cloud: true, onDevice: false)), .cloud, "长复杂输入 + 云端开启 → 云端")
        XCTAssertEqual(route(false, cloud: false, onDevice: false), .localRules, "未开启云端 → 本地兜底（INV-18）")
    }

    func testComplexitySignals() {
        let signals = ModelRouter.complexitySignals(for: "中午和同事吃火锅，AA后付了140")
        XCTAssertEqual(signals.length, 17)
        XCTAssertTrue(signals.numbers)
        XCTAssertTrue(signals.multiClause)
        let simple = ModelRouter.complexitySignals(for: "咖啡 35")
        XCTAssertFalse(simple.multiClause)
    }
}
