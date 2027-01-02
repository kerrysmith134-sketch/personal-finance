import XCTest
@testable import YuzhangProduct

/// UX 重构（docs/47 §6）：「我的」= Trust & Control Center。
/// 分组定义是纯值——这里锁住"每个入口恰好属于一个组、组顺序符合文档、组头有标题与说明"。
final class TrustCenterTests: XCTestCase {
    // 第 225 轮：所有入口恰好属于一个组，且每组的 sections 与 section.group 互逆。
    func testEverySectionBelongsToExactlyOneGroup() {
        var seen: [TrustCenterSectionID: Int] = [:]
        for group in TrustCenterGroup.allCases {
            for section in TrustCenterLayout.sections(in: group) {
                seen[section, default: 0] += 1
                XCTAssertEqual(section.group, group, "\(section.rawValue) 归属不一致")
            }
        }
        XCTAssertEqual(seen.count, TrustCenterSectionID.allCases.count, "有入口没被任何组接住")
        for (section, count) in seen { XCTAssertEqual(count, 1, "\(section.rawValue) 出现在多个组") }
    }

    // 第 226 轮：组顺序 = 知道 → 能做 → 做过 → 可靠 → 账本 → 数据隐私。
    func testGroupOrderMatchesDesign() {
        XCTAssertEqual(TrustCenterLayout.orderedGroups, [.knows, .canDo, .did, .reliable, .ledger, .dataPrivacy])
        XCTAssertEqual(Set(TrustCenterLayout.orderedGroups), Set(TrustCenterGroup.allCases), "组别不能漏")
    }

    // 第 227 轮：关键入口在对应组（画像在"知道"、授权在"能做"、动作时间线在"做过"、危险区在"隐私"）。
    func testKeyEntriesLiveInTheRightGroup() {
        XCTAssertEqual(TrustCenterSectionID.profile.group, .knows)
        XCTAssertEqual(TrustCenterSectionID.autonomy.group, .canDo)
        XCTAssertEqual(TrustCenterSectionID.actionTimeline.group, .did)
        XCTAssertEqual(TrustCenterSectionID.trustPanels.group, .reliable)
        XCTAssertEqual(TrustCenterSectionID.danger.group, .dataPrivacy)
        XCTAssertTrue(TrustCenterLayout.sections(in: .did).contains(.actionTimeline))
    }

    // 第 228 轮：组头文案齐全（标题 + 一句说明，不靠图标单独表意）。
    func testEveryGroupHasTitleAndCaption() {
        for group in TrustCenterGroup.allCases {
            XCTAssertFalse(group.title.isEmpty, "\(group.rawValue) 缺标题")
            XCTAssertFalse(group.caption.isEmpty, "\(group.rawValue) 缺说明")
        }
        XCTAssertEqual(Set(TrustCenterGroup.allCases.map(\.title)).count, TrustCenterGroup.allCases.count, "组标题不能重复")
    }
}
