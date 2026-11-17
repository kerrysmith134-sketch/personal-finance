import XCTest
import Foundation
@testable import YuzhangFinance

/// S6：财务教育内容与推荐口径（阶段化、可执行、不推销）。
final class FinancialEducationTests: XCTestCase {

    func testStageSpecificLessonsComeFirst() {
        let rec = FinancialEducationEngine.recommend(
            stage: .cashflowTight, journey: .observer, readIDs: []
        )
        XCTAssertFalse(rec.lessons.isEmpty)
        XCTAssertEqual(rec.lessons.first?.stage, .cashflowTight,
                       "当前阶段专属内容应优先（渐进披露）")
        XCTAssertTrue(rec.lessons.contains { $0.id == "lesson.cashflow.minimum" })
        XCTAssertFalse(rec.lessons.contains { $0.stage == .debtHeavy },
                       "别的阶段的内容不应在当前阶段打扰")
    }

    func testJourneyLevelGatesAdvancedLessons() {
        let recorder = FinancialEducationEngine.recommend(
            stage: .growing, journey: .recorder, readIDs: []
        )
        XCTAssertFalse(recorder.lessons.contains { $0.id == "lesson.networth.track" },
                       "记录者不该先看到净值管理")
        XCTAssertFalse(recorder.lessons.contains { $0.id == "lesson.goal.small" })

        let manager = FinancialEducationEngine.recommend(
            stage: .growing, journey: .manager, readIDs: []
        )
        XCTAssertTrue(manager.lessons.contains { $0.id == "lesson.networth.track" },
                      "管理者 + 资产增长阶段 → 净值内容应出现")
    }

    func testReadLessonsAreNotRecommended() {
        let read: Set<String> = ["lesson.baseline.track", "lesson.cashflow.minimum"]
        let rec = FinancialEducationEngine.recommend(
            stage: .cashflowTight, journey: .observer, readIDs: read
        )
        XCTAssertFalse(rec.lessons.contains { read.contains($0.id) })
    }

    func testLimitAndDeterminism() {
        let first = FinancialEducationEngine.recommend(
            stage: .leaking, journey: .observer, readIDs: [], limit: 2
        )
        XCTAssertEqual(first.lessons.count, 2)
        let second = FinancialEducationEngine.recommend(
            stage: .leaking, journey: .observer, readIDs: [], limit: 2
        )
        XCTAssertEqual(first, second, "同输入必须稳定（可重放）")
    }

    func testAllLessonsAreExecutableAndUnique() {
        let ids = FinancialEducationCatalog.all.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "课程 id 不能重复")
        XCTAssertFalse(FinancialEducationCatalog.disclaimer.isEmpty)
        let forbidden = ["股票", "买入", "卖出", "收益率", "炒币", "基金推荐"]
        let corpus = FinancialEducationCatalog.all.flatMap {
            [$0.title, $0.summary, $0.action ?? ""] + $0.paragraphs
        }.joined()
        for word in forbidden {
            XCTAssertFalse(corpus.contains(word), "教育内容不能出现投资建议式表述：\(word)")
        }
        for lesson in FinancialEducationCatalog.all {
            XCTAssertFalse(lesson.paragraphs.isEmpty, "\(lesson.id) 没有正文")
            XCTAssertFalse(lesson.title.isEmpty)
        }
    }

    func testDebtStageRecommendsDebtLesson() {
        let rec = FinancialEducationEngine.recommend(
            stage: .debtHeavy, journey: .recorder, readIDs: []
        )
        XCTAssertTrue(rec.lessons.contains { $0.id == "lesson.debt.interest" })
    }
}
