import XCTest
@testable import YuzhangProduct

/// **小组件快照必须承认自己不可用**，而不是"看起来已实现"（TDD）。
///
/// 本轮实测到一件危险的事：带上 App Groups entitlement 真机构建**会成功**，
/// 但签名里其实没有 application-groups（profile 未包含该能力，Xcode 静默丢弃）。
/// 也就是"构建通过"完全不代表"功能生效"——
/// 若代码也不承认这一点，将来做小组件的人会以为通道已经通了。
final class WidgetSnapshotAvailabilityTests: XCTestCase {

    private func sample() -> WidgetSnapshot {
        WidgetSnapshot(
            safeToSpendText: "¥123.45", monthSpentText: "¥67.89",
            monthProgressPercent: 42, healthText: "正常",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            budgetAlert: nil
        )
    }

    /// 容器不可用时：写入**返回 false**（不假装成功），读取是 `.missing`（不是"空快照"）。
    func testUnavailableContainerDoesNotPretendToWrite() throws {
        // 用一个必然不存在的 App Group 容器来模拟"未配置 entitlement"：
        // 直接传一个不存在的目录路径（`write` 的 directory 参数）
        let badDirectory = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        let wrote = WidgetSnapshotStore.write(sample(), to: badDirectory)
        XCTAssertFalse(wrote, "目录不存在时写入必须返回 false，不能假装成功")

        let result = WidgetSnapshotStore.read(from: badDirectory)
        XCTAssertEqual(result, .missing, "读不到就是 .missing，而不是编一个空快照")
        XCTAssertNil(result.snapshot)
    }

    /// 命名目录可写时：写入成功且能读回同一份（证明上面的失败不是因为实现坏了）。
    func testWritableDirectoryRoundTrips() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "widget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertTrue(WidgetSnapshotStore.write(sample(), to: directory))
        let result = WidgetSnapshotStore.read(from: directory)
        XCTAssertEqual(result.snapshot?.safeToSpendText, "¥123.45")
    }

    /// **可用性是一个能问出来的显式状态**（而不是只能靠翻日志）。
    ///
    /// 本机当前没有 App Group（entitlement 未启用）→ 应为 false；
    /// 若将来在开发者后台注册了 group 并启用 entitlement，这条会变 true，
    /// 那时把断言改成 true 即可——它同时是"通道真的通了"的验收点。
    func testAvailabilityIsExplicitlyQueryable() {
        // 只断言"能问、且返回值与 containerURL 一致"，不写死 true/false
        // （不同签名环境结果不同，写死会让测试在别的机器上撒谎）
        XCTAssertEqual(WidgetSnapshotStore.isAvailable, WidgetSnapshotStore.containerURL != nil)
    }
}
