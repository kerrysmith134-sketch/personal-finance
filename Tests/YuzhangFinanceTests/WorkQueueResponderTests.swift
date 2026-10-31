import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance

/// **"知道了 / 不用了"点了之后必须有事发生**（TDD）。
///
/// 用户实测反馈：*"检测到了报销，但是「知道了」「不用了」点了没反应"*。
/// 根因是处理函数在没有干预记录时**静默 return**——按钮看起来是坏的。
///
/// 这组测试盯的就是那条规则：**任何一次回应都必须至少做一件用户能感知的事**。
final class WorkQueueResponderTests: XCTestCase {

    /// **核心**：没有干预记录时（"待报销"就是这么来的），
    /// 仍然要"说一声"并把条目拿掉——不能什么都 不做。
    func testResponseWithoutInterventionRecordStillHasVisibleEffect() {
        let actions = WorkQueueResponder.actions(
            for: "reimbursement-abc", episodeKey: "reimbursement",
            interventionID: nil, outcome: .acted
        )
        XCTAssertFalse(actions.isEmpty, "必须有副作用（静默返回就是那个 bug）")
        XCTAssertTrue(actions.contains { $0.hasVisibleEffect },
                      "至少要有用户能感知的效果（条目消失或一句提示）：\(actions)")
        XCTAssertTrue(actions.contains(.removeFromQueue(itemID: "reimbursement-abc")),
                      "用户表过态了，就不该继续占着队列")
    }

    /// 有干预记录时：回流 + 移除（两件事都要）。
    func testResponseWithInterventionRecordRecordsAndRemoves() {
        let id = UUID().uuidString
        let actions = WorkQueueResponder.actions(
            for: "item-1", episodeKey: "ep-1", interventionID: id, outcome: .dismissed
        )
        XCTAssertTrue(actions.contains(.recordOutcome(interventionID: id, outcome: .dismissed)))
        XCTAssertTrue(actions.contains(.removeFromQueue(itemID: "item-1")))
        XCTAssertTrue(actions.contains { $0.hasVisibleEffect }, "条目消失就是可见效果")
    }

    /// "只回流但不移除"是**不合格**的：用户看不到任何变化——那仍然像"点了没反应"。
    func testRecordingOutcomeAloneIsNotVisibleSoRemovalIsRequired() {
        XCTAssertFalse(WorkQueueResponseAction.recordOutcome(
            interventionID: UUID().uuidString, outcome: .acted
        ).hasVisibleEffect,
        "写一条用户看不见的记录不算'有反应'——所以有记录时也**必须**同时移除")
    }

    /// 没表过态（例如 `.viewed`）时不该把条目拿走（用户只是在看）。
    func testNonCommittalOutcomeKeepsTheItem() {
        let actions = WorkQueueResponder.actions(
            for: "item-2", episodeKey: "ep-2", interventionID: UUID().uuidString, outcome: .viewed
        )
        XCTAssertFalse(actions.contains { if case .removeFromQueue = $0 { return true } else { return false } },
                       "只是'看过'不该把提醒抹掉")
        XCTAssertTrue(actions.contains { $0.hasVisibleEffect } == false,
                      "此时没有可见效果是**预期**的（用户没有表态）")
    }

    /// 表态要把 Episode 推到**终态**——这是审计事实，不是 App 层顺手写的副作用。
    /// 「不用了」= dismissed（到此为止），「知道了」= acknowledged（还在观察）。
    /// 推错会让决策透明页显示一个并不存在的结论。
    func testCommittalOutcomeAdvancesEpisodeToTerminalState() {
        let dismissed = WorkQueueResponder.actions(
            for: "i", episodeKey: "sub-renewal", interventionID: nil, outcome: .dismissed
        )
        XCTAssertTrue(dismissed.contains(.advanceEpisode(episodeKey: "sub-renewal", toState: .dismissed)),
                      "「不用了」应当把这条 Episode 结掉：\(dismissed)")

        let acted = WorkQueueResponder.actions(
            for: "i", episodeKey: "sub-renewal", interventionID: nil, outcome: .acted
        )
        XCTAssertTrue(acted.contains(.advanceEpisode(episodeKey: "sub-renewal", toState: .acknowledged)),
                      "「知道了」是 acknowledged（还在观察，不是 dismissed）：\(acted)")
    }

    /// 没表态就不动 Episode——「看过」不该把一件事标成有结论。
    func testNonCommittalOutcomeDoesNotAdvanceEpisode() {
        let actions = WorkQueueResponder.actions(
            for: "i", episodeKey: "ep", interventionID: UUID().uuidString, outcome: .viewed
        )
        XCTAssertFalse(actions.contains { if case .advanceEpisode = $0 { return true } else { return false } },
                       "只是「看过」不该推进 Episode 状态")
    }

    /// 三种表态都要能被表达（避免将来加表态时漏掉分支）。
    func testAllCommittalOutcomesRemoveTheItem() {
        for outcome in [InterventionOutcome.acted, .dismissed] {
            let actions = WorkQueueResponder.actions(
                for: "x", episodeKey: "y", interventionID: nil, outcome: outcome
            )
            XCTAssertTrue(
                actions.contains { if case .removeFromQueue = $0 { return true } else { return false } },
                "\(outcome) 应当把条目拿走"
            )
        }
    }
}

/// **"点了「不用了」它又冒出来"**——同一个用户反馈的另一半。
///
/// 「待报销」是每次刷新时**由账本现算**并插入队列的，不记住表态就会反复出现。
final class ReimbursementCardVisibilityTests: XCTestCase {
    private let a = UUID(), b = UUID()

    func testNothingOutstandingMeansNoCard() {
        XCTAssertFalse(ReimbursementCardVisibility.shouldShow(outstandingIDs: [], dismissedSignature: nil))
        XCTAssertFalse(ReimbursementCardVisibility.shouldShow(outstandingIDs: [], dismissedSignature: "anything"))
    }

    func testFirstTimeShows() {
        XCTAssertTrue(ReimbursementCardVisibility.shouldShow(outstandingIDs: [a], dismissedSignature: nil))
    }

    /// **核心**：同一个集合、已经表过态 → 不再显示（否则就是"点了没用"）。
    func testDismissedSameSetDoesNotShowAgain() {
        let signature = ReimbursementCardVisibility.signature(outstandingIDs: [a, b])
        XCTAssertFalse(ReimbursementCardVisibility.shouldShow(outstandingIDs: [a, b], dismissedSignature: signature),
                       "同一批待报销，表过态就不该再弹")
    }

    /// 指纹与顺序无关（否则换个顺序就算"变了"，又会弹出来）。
    func testSignatureIsOrderIndependent() {
        XCTAssertEqual(
            ReimbursementCardVisibility.signature(outstandingIDs: [a, b]),
            ReimbursementCardVisibility.signature(outstandingIDs: [b, a])
        )
    }

    /// **集合一变就要重新提醒**：又垫了一笔新的 → 用户会想知道总数变了。
    func testNewOutstandingItemShowsAgain() {
        let signature = ReimbursementCardVisibility.signature(outstandingIDs: [a])
        XCTAssertTrue(ReimbursementCardVisibility.shouldShow(outstandingIDs: [a, b], dismissedSignature: signature),
                      "多了一笔待报销，应当重新提醒")
    }

    /// 某笔被冲抵后集合变小 → 也重新提醒（剩下的那笔仍需跟进）。
    func testShrunkSetShowsAgain() {
        let signature = ReimbursementCardVisibility.signature(outstandingIDs: [a, b])
        XCTAssertTrue(ReimbursementCardVisibility.shouldShow(outstandingIDs: [a], dismissedSignature: signature))
    }
}
