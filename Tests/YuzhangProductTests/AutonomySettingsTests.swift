import XCTest
import Foundation
import YuzhangFinance
@testable import YuzhangProduct

/// 「语账能自己做什么」的**可编辑**设置。
///
/// 背景：它此前是一张只读表——用户看得见却改不了，而它决定的正是
/// "App 在无人确认下能自己做什么"。可编辑之后，安全上限必须由测试守住：
/// 会真的动钱的能力（转账、记账确认）**上限锁在"需确认"**，
/// 与冻结架构「Recommendation ≠ Authorization ≠ Execution」一致。
final class AutonomySettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        suiteName = "autonomy-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func settings() -> AutonomySettings { AutonomySettings(defaults: defaults) }

    /// 没设置过就用冻结默认（与 docs/01 §6 表一致）。
    func testUsesFrozenDefaultsWhenNothingChosen() {
        let subject = settings()
        XCTAssertEqual(subject.level(for: .categorization), .auto)
        XCTAssertEqual(subject.level(for: .goalSuggestion), .suggest)
        XCTAssertEqual(subject.level(for: .transaction), .confirm)
        XCTAssertFalse(subject.isUserSet(.categorization))
    }

    /// 改了就是改了（并标记为"已调整"），且能持久化到下一份实例。
    func testUserChoiceOverridesDefaultAndPersists() {
        settings().set(.suggest, for: .categorization)
        let next = settings()
        XCTAssertEqual(next.level(for: .categorization), .suggest)
        XCTAssertTrue(next.isUserSet(.categorization))
        // 未动过的项不受影响
        XCTAssertEqual(next.level(for: .reminder), .auto)
    }

    /// **核心约束**：转账/记账确认不能被调到"自动"——调了也会被夹回"需确认"。
    func testMoneyMovingCapabilitiesAreCappedAtConfirmation() {
        let subject = settings()
        for capability in [Capability.transaction, .transfer] {
            subject.set(.auto, for: capability)
            XCTAssertEqual(subject.level(for: capability), .confirm,
                           "\(capability) 不允许无人确认就动钱")
            subject.set(.delegate, for: capability)
            XCTAssertEqual(subject.level(for: capability), .confirm)
        }
    }

    /// 但可以把它们调**更保守**（这正是用户该有的自由）。
    func testMoneyMovingCapabilitiesCanBeMadeMoreConservative() {
        let subject = settings()
        subject.set(.observe, for: .transaction)
        XCTAssertEqual(subject.level(for: .transaction), .observe)
        subject.set(.suggest, for: .transfer)
        XCTAssertEqual(subject.level(for: .transfer), .suggest)
    }

    /// 非资金类可以调到"自动"（categorization 默认就是 auto），但不能到"可委托"。
    func testNonMoneyCapabilitiesReachAutoButNotDelegate() {
        let subject = settings()
        subject.set(.delegate, for: .insight)
        XCTAssertEqual(subject.level(for: .insight), .auto, "delegate 留给未来的显式授权流程")
        subject.set(.auto, for: .budgetChange)
        XCTAssertEqual(subject.level(for: .budgetChange), .auto)
    }

    /// 可选档位是升序前缀，界面直接拿它渲染选择器。
    func testSelectableLevelsAreAnAscendingPrefix() {
        let money = AutonomySettings.selectableLevels(for: .transfer)
        XCTAssertEqual(money.last, .confirm)
        XCTAssertFalse(money.contains(.auto))
        let other = AutonomySettings.selectableLevels(for: .categorization)
        XCTAssertEqual(other.last, .auto)
        XCTAssertEqual(other, Array(AutonomyLevel.order.prefix(other.count)))
        XCTAssertNotNil(AutonomySettings.capReason(for: .transfer))
        XCTAssertNil(AutonomySettings.capReason(for: .categorization))
    }

    /// 恢复默认要把显式选择清干净。
    func testResetRestoresFrozenDefaults() {
        let subject = settings()
        subject.set(.observe, for: .categorization)
        XCTAssertTrue(subject.isUserSet(.categorization))
        subject.resetToFrozenDefaults()
        XCTAssertEqual(subject.level(for: .categorization), .auto)
        XCTAssertFalse(subject.isUserSet(.categorization))
    }

    /// 每个能力都要有说明文案（界面上不能出现空白解释）。
    func testEveryLevelHasHumanReadableCopy() {
        for level in AutonomyLevel.order {
            XCTAssertFalse(AutonomySettings.describe(level).isEmpty, "\(level) 缺少说明")
        }
    }
}

// MARK: - 自主改进（自进化）的授权

extension AutonomySettingsTests {
    /// **默认只到「建议」**：系统发现规律会告诉你，但不自己改行为。
    ///
    /// 这条是"可靠"的核心默认值：分类错了改一下就好，
    /// 而"系统自己改了行为"错了会一路错下去。
    func testLearningDefaultsToSuggestNotAuto() {
        let policy = AutonomyPolicy()
        XCTAssertEqual(policy.level(for: .learning), .suggest, "自主改进默认只建议")
        XCTAssertFalse(
            AutonomyGate(levels: FrozenAutonomyLevels(policy: policy)).mayActWithoutAsking(.learning),
            "默认不该自动改行为"
        )
    }

    /// 上限允许到「自动」（用户可能确实想放开），但不超过它。
    func testLearningCanBeRaisedToAutoButNotBeyond() {
        XCTAssertEqual(AutonomySettings.maximumLevel(for: .learning), .auto)
        XCTAssertFalse(AutonomySettings.selectableLevels(for: .learning).contains(.delegate),
                       "可委托留给未来的显式授权流程，现在不该出现")
    }

    /// 它是**真的生效**的能力（不是"仅记录偏好"），否则又是一个假设置。
    func testLearningIsADeclaredEffectiveCapability() {
        XCTAssertTrue(AutonomySettings.takesEffect(.learning))
        XCTAssertNotNil(AutonomySettings.capReason(for: .learning), "要能解释为什么默认保守")
    }

    /// 每一项能力都必须有中文名（漏一项界面就会出现空白行）。
    func testEveryCapabilityHasADisplayName() {
        for capability in Capability.allCases {
            XCTAssertFalse(capability.displayName.isEmpty, "\(capability) 缺少中文名")
        }
    }

    /// U4：分类的效果说明必须与**来源感知**的新行为一致——
    /// 「同模式不再每笔都问」「新分类建议仍要点头」是用户能感知的行为差异，
    /// 文案若漂移回旧的"直接填分类"，用户会以为 AI 可以随意改分类了。
    func testCategorizationCopyDescribesSourceAwareBehavior() {
        let copy = AutonomySettings.effectDescription(for: .categorization)
        XCTAssertTrue(copy.contains("历史不一致"), "要说明新分类建议仍需点头：\(copy)")
        XCTAssertTrue(copy.contains("点头") || copy.contains("确认"), "要说明新建议的确认动作：\(copy)")
        XCTAssertTrue(copy.contains("不再每笔都问") || copy.contains("同类"), "要说明同模式不再打扰：\(copy)")
    }
}
