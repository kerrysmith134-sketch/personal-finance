import XCTest
import Foundation
import YuzhangFinance
@testable import YuzhangProduct

/// 轮 21–22：**跨模块一致性**（源码级契约扫描）。
///
/// 这类缺陷历史上反复出现：引擎新增一种 episodeKey / 一种能力，而路由表或
/// 上限表没跟上 → 通知点进去"什么都不是"（用户实测报过），或能力被调到不该有的档位。
/// 用源码扫描把它们变成编译期外的可执行契约。
final class CrossModuleConsistencyTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/YuzhangFinanceTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
    }

    private func swiftFiles(under relative: String) -> [URL] {
        let root = repositoryRoot.appendingPathComponent(relative)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    // MARK: - 轮 21：每个真实产出的 episodeKey 都能路由到对的地方

    /// 扫描 Sources 里所有 `episodeKey: "…"` 字面量（引擎实际产出的键），
    /// 断言它们**不会落到周报兜底**——除非是明确"没有专属页面"的通用键。
    /// 历史 bug：首页待报销卡用裸键 "reimbursement"，路由表漏了前缀 → 通知误跳周报。
    func testEveryEngineProducedEpisodeKeyRoutesSomewhereUseful() throws {
        // 明确"没有专属页面、回周报即可"的键（改这个名单要写理由）
        let intentionallyGeneric: Set<String> = [
            "debug-force-nudge",   // QA 钩子
        ]
        var produced: [String] = []
        for file in swiftFiles(under: "Sources") {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.components(separatedBy: .newlines) {
                guard let range = line.range(of: "episodeKey: \"") ?? line.range(of: "episodeKey: \\\"") else { continue }
                let tail = line[range.upperBound...]
                guard let end = tail.firstIndex(of: "\"") ?? tail.firstIndex(of: "\\") else { continue }
                let raw = String(tail[..<end])
                // 只收**以字面量前缀开头**的键（含插值的取前缀部分即可路由）
                let key = raw.trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { produced.append(key) }
            }
        }
        XCTAssertFalse(produced.isEmpty, "扫描不到任何 episodeKey —— 扫描器失效了（比漏路由更糟）")

        var unrouted: [String] = []
        for key in produced where !intentionallyGeneric.contains(key) {
            let route = NotificationRoute.forEpisodeKey(key)
            if route == .review { unrouted.append(key) }
        }
        XCTAssertTrue(
            unrouted.isEmpty,
            "这些引擎产出的 episodeKey 会误跳周报（没有专属页面/路由表漏了前缀）：\n"
                + unrouted.joined(separator: "\n")
        )
    }

    /// 路由推导必须**确定性**（同键同路由）且大小写敏感前缀不被误判。
    func testRoutingIsDeterministicAndCaseSensitive() {
        for key in ["budgetRunningOut-1", "categorySpike:咖啡", "staleReimbursement:abc",
                    "verifiedSaving:12", "sub-netflix", "plan-drift-42"] {
            XCTAssertEqual(NotificationRoute.forEpisodeKey(key), NotificationRoute.forEpisodeKey(key))
        }
        // 大小写不同不是同一前缀 → 回兜底（不猜）
        XCTAssertEqual(NotificationRoute.forEpisodeKey("BudgetRunningOut"), .review)
    }

    // MARK: - 轮 22：自主授权上限与默认档位自洽

    /// 每个能力的**默认档 ≤ 上限**；会真动钱的两种能力上限锁死在「需确认」。
    /// 这条防止"默认值被调高后越过安全上限"（界面看着能选，实际语义越权）。
    func testAutonomyDefaultsNeverExceedMaximum() {
        for capability in Capability.allCases {
            let max = AutonomySettings.maximumLevel(for: capability)
            let selectable = AutonomySettings.selectableLevels(for: capability)
            XCTAssertTrue(selectable.contains(max), "\(capability) 上限 \(max) 不在可选档位里")
            XCTAssertEqual(selectable.last, max, "\(capability) 可选档位应以上限收尾")
            // 默认值由 AutonomyGate 冻结表给出；这里用设置对象的初始读取做一致性检查
            let settings = AutonomySettings(defaults: UserDefaults(suiteName: "autonomy.consistency.\(UUID().uuidString)")!)
            XCTAssertLessThanOrEqual(
                AutonomyLevel.order.firstIndex(of: settings.level(for: capability))!,
                AutonomyLevel.order.firstIndex(of: max)!,
                "\(capability) 默认档高于安全上限"
            )
        }
    }

    /// 动钱能力**不许**被设为自动：即使存储里被写入越界值，读取也必须钳到上限。
    func testMoneyMovingCapabilitiesAreClampedToConfirm() {
        let suiteName = "autonomy.clamp.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(AutonomyLevel.auto.rawValue, forKey: "yuzhang.autonomy.transfer")
        defaults.set(AutonomyLevel.auto.rawValue, forKey: "yuzhang.autonomy.transaction")
        let settings = AutonomySettings(defaults: defaults)
        XCTAssertEqual(settings.level(for: .transfer), AutonomySettings.maximumLevel(for: .transfer),
                       "转账档位被越界写入时必须钳到上限（不能自动动钱）")
        XCTAssertEqual(settings.level(for: .transaction), AutonomySettings.maximumLevel(for: .transaction))
        defaults.removePersistentDomain(forName: suiteName)
    }
}
