import XCTest
import Foundation
import os
@testable import YuzhangProduct

/// 第 5 轮 TDD：**"清空所有数据"必须真的清干净**。
///
/// 隐私政策写着"你可以删除全部数据"，界面提示是"已清空全部本地数据"。
/// 这类承诺最常见的失守方式是"账本删了、别处还有副本"：
/// 小票图片、系统搜索索引、小组件快照（一份金额副本）、设置里的金额。
final class LocalDataPurgerTests: XCTestCase {
    private final class Recorder: LocalDataPurging, @unchecked Sendable {
        // 用 OSAllocatedUnfairLock（作用域锁）：NSLock 在 async 上下文里不可用
        // （Swift 6 直接报 "unavailable from asynchronous contexts"）。
        private let counts = OSAllocatedUnfairLock(initialState: [String: Int]())

        var receiptClears: Int { counts.withLock { $0["receipts"] ?? 0 } }
        var indexClears: Int { counts.withLock { $0["index"] ?? 0 } }
        var snapshotClears: Int { counts.withLock { $0["snapshot"] ?? 0 } }

        func clearReceiptImages() async -> Int {
            counts.withLock { $0["receipts", default: 0] += 1 }
            return 3
        }
        func clearSearchIndex() async {
            counts.withLock { $0["index", default: 0] += 1 }
        }
        func clearWidgetSnapshot() async {
            counts.withLock { $0["snapshot", default: 0] += 1 }
        }
    }

    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        suite = "purger-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
    }

    /// 四个"副本"渠道都要被调用，结果要如实汇报。
    func testPurgesEverySideChannelAndReports() async {
        let recorder = Recorder()
        let report = await LocalDataPurger.purge(preferences: defaults, sideChannels: [recorder])
        XCTAssertEqual(recorder.receiptClears, 1)
        XCTAssertEqual(recorder.indexClears, 1)
        XCTAssertEqual(recorder.snapshotClears, 1)
        XCTAssertEqual(report.receiptImagesRemoved, 3)
        XCTAssertTrue(report.searchIndexCleared)
        XCTAssertTrue(report.widgetSnapshotCleared)
    }

    /// 属于"我的数据"的偏好要被清掉：安全底线（真实金额）、自主授权档位、运行指标。
    func testClearsUserDataPreferences() async {
        defaults.set(1_000_000, forKey: "yuzhang.cashBufferMinor")
        defaults.set("observe", forKey: "yuzhang.autonomy.transaction")
        defaults.set(820, forKey: "yuzhang.lastLaunchMs")

        let report = await LocalDataPurger.purge(preferences: defaults, sideChannels: [])

        XCTAssertNil(defaults.object(forKey: "yuzhang.cashBufferMinor"), "安全底线是一笔真实金额，要清")
        XCTAssertNil(defaults.object(forKey: "yuzhang.autonomy.transaction"))
        XCTAssertNil(defaults.object(forKey: "yuzhang.lastLaunchMs"))
        XCTAssertEqual(Set(report.preferenceKeysCleared),
                       ["yuzhang.cashBufferMinor", "yuzhang.autonomy.transaction", "yuzhang.lastLaunchMs"])
    }

    /// 引导状态**不清**：那是界面状态，不是用户交给我们保管的数据；
    /// 清掉会让用户莫名其妙重新走一遍引导。
    func testKeepsOnboardingAndConsentState() async {
        defaults.set(true, forKey: "yuzhang.onboarding.done")
        _ = await LocalDataPurger.purge(preferences: defaults, sideChannels: [])
        XCTAssertEqual(defaults.bool(forKey: "yuzhang.onboarding.done"), true)
    }

    /// 没有渠道注入时也不能崩（清空流程里渠道可能是可选的）。
    func testWorksWithoutSideChannels() async {
        let report = await LocalDataPurger.purge(preferences: defaults, sideChannels: [])
        XCTAssertEqual(report.receiptImagesRemoved, 0)
        XCTAssertTrue(report.preferenceKeysCleared.isEmpty)
    }

    /// 小组件快照：清了之后必须读不到（否则快照里还留着已删除的金额）。
    func testWidgetSnapshotClearRemovesTheFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-clear-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 用真实的快照构造（里面带的是"已渲染好的文案 + 数字"，清空后不该还有人读得到）
        let snapshot = WidgetSnapshot(
            safeToSpendText: "¥1,200", monthSpentText: "¥3,500",
            monthProgressPercent: 48, healthText: "净值 ¥12,000",
            updatedAt: Date(), budgetAlert: nil
        )
        XCTAssertTrue(WidgetSnapshotStore.write(snapshot, to: directory), "前置：快照写得进去")
        XCTAssertTrue(WidgetSnapshotStore.clear(in: directory))
        if case .missing = WidgetSnapshotStore.read(from: directory) {
            // 期望：文件确实不在了
        } else {
            XCTFail("清空后不该还能读到快照")
        }
        // 再清一次也不该报错（幂等）
        XCTAssertTrue(WidgetSnapshotStore.clear(in: directory))
    }
}
