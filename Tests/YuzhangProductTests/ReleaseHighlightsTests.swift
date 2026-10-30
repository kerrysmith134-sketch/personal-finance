import XCTest
import Foundation
@testable import YuzhangProduct

/// 首页「最近上新」卡（2026-10-31 用户反馈：「做了这么久，看不出来和之前有任何差别」）。
/// 根因不是没做，是**做了看不见**——新能力埋在流程里，没有一次主动亮相。
/// 本卡把最近上新的能力直接摆上首页，看过（或点过）的条目不再出现。
final class ReleaseHighlightsTests: XCTestCase {
    private let all = ReleaseHighlights.all

    func testCatalogIsBoundedAndBranded() {
        XCTAssertFalse(all.isEmpty, "目录不能为空——空卡不渲染")
        XCTAssertLessThanOrEqual(all.count, 6, "超过 6 条就变成公告栏，没人读")
        for item in all {
            XCTAssertFalse(item.title.isEmpty)
            XCTAssertFalse(item.detail.isEmpty)
            XCTAssertFalse(item.icon.isEmpty)
        }
        // id 必须唯一（已看标记按 id 存）
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }

    func testUnseenFiltersSeenKeepingOrder() {
        let seen = Set([all[0].id, all[2].id])
        let unseen = ReleaseHighlights.unseen(all: all, seen: seen)
        XCTAssertEqual(unseen, Array(all.filter { !seen.contains($0.id) }),
                       "只滤掉已看，顺序保持目录顺序")
    }

    func testAllSeenMeansEmptyCard() {
        let everything = Set(all.map(\.id))
        XCTAssertTrue(ReleaseHighlights.unseen(all: all, seen: everything).isEmpty,
                      "全看过 → 卡片整个不出现（不是显示空壳）")
    }

    func testNothingSeenShowsEverything() {
        XCTAssertEqual(ReleaseHighlights.unseen(all: all, seen: []), all)
    }

    /// 持久化格式：逗号分隔字符串（UserDefaults 单值，避免为一句标记引入 JSON 编解码）。
    func testSeenRoundTripThroughDelimitedString() {
        let ids = ["a", "b,c", "d"]   // 含逗号的 id 也要能往返（防注入式损坏）
        let stored = ReleaseHighlights.encodeSeen(ids)
        let parsed = ReleaseHighlights.parseSeen(stored)
        XCTAssertEqual(parsed, Set(ids), "含分隔符的 id 必须无损往返，否则解析会拆坏标记")
    }

    func testParseEmptyStringIsEmptySet() {
        XCTAssertTrue(ReleaseHighlights.parseSeen("").isEmpty)
        XCTAssertTrue(ReleaseHighlights.parseSeen(nil).isEmpty)
    }
}
