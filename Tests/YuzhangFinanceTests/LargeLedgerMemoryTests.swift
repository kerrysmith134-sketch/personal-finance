import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 10 万笔账本的**峰值内存**（之前只量了耗时，没量内存）。
///
/// `readLedgerSnapshot` 现在在同一个读事务里同时持有 交易 + 事件 两份数组
/// （阶段 L），再加上快照构建时的重放状态——老设备上这是真实的内存风险。
/// 这条测试把数字量出来并给一个宽松上界：量级守卫，不是精确基准。
///
/// **实测值（2026-10-29，M 系列 Mac 上的测试进程）：约 42.5 MB / 10 万笔**。
/// 这远低于此前担心的量级——即使 iPhone SE 也放得下，因此不需要为此改数据层。
/// 保留这条测试是为了守住这个数量级：若哪天退化成嵌套拷贝，它会先失败。
final class LargeLedgerMemoryTests: XCTestCase {
    private let reference = Date(timeIntervalSince1970: 1_760_000_000)

    /// 当前进程的**当前常驻**内存（字节）。用 mach 的 task info，不依赖第三方。
    ///
    /// 为什么不用 `resident_size_max`（历史峰值）：它是**进程生命周期内的最大值**，
    /// 于是 baseline 与 after 两次读取都可能是同一个历史峰值（同进程里更早的测试
    /// 已经把峰值抬高过）→ `peak > baseline` 恒假，测试变成**顺序依赖**的偶发红
    /// （本文件曾在门禁里这样红过一次；与 D52「修掉一个不稳定测试」同类）。
    /// 当前常驻才是"这笔数据现在占多少"，不受执行顺序影响。
    private func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.resident_size
    }

    func testHundredThousandRowsStayWithinReasonableMemory() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000_000)
        let baseline = residentBytes()

        var transactions: [Transaction] = []
        var events: [EconomicEvent] = []
        transactions.reserveCapacity(100_000)
        events.reserveCapacity(100_000)
        for index in 0..<100_000 {
            let amount = Int64(100 + index % 9_000)
            let at = reference.addingTimeInterval(-Double(index) * 60)
            transactions.append(Transaction(
                accountID: account.id, type: .expense,
                amount: Money(unchecked: amount, currency: .cny),
                occurredAt: at, source: .manual
            ))
            events.append(EconomicEvent(
                transactionID: TransactionID(), type: .expense,
                effects: [EconomicEffect(accountID: account.id, direction: .decrease,
                                         amount: Money(unchecked: amount, currency: .cny))],
                occurredAt: at
            ))
        }

        // 真正要量的是"快照构建（重放）+ 事件与交易同时在内存里"这一步
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [account], events: events, ledgerVersion: 1,
            integrity: .clean, now: reference
        )
        XCTAssertEqual(snapshot.ledgerVersion, 1)

        let after = residentBytes()
        // 用**有符号**差：分配器可能归还页面使 after < baseline，
        // 此时 `after &- baseline` 会回绕成天文数字（实测出现 17 PB，导致误报）。
        let deltaBytes = Double(after) - Double(baseline)
        let deltaMB = max(0, deltaBytes) / (1024 * 1024)
        // 打印出来：这是**实测值**，不是猜的。门禁只做量级守卫。
        print("[LargeLedgerMemoryTests] 10 万笔（交易+事件同时在内存）常驻增量 ≈ \(String(format: "%.1f", deltaMB)) MB")
        // 只守量级上界：常驻内存受系统压力/分配器归还影响，两次读数之差**不是**内存占用的精确值。
        // 早期版本还断言"必须增长"，那会在机器空闲时误报（读数无效≠内存有问题）。
        XCTAssertLessThan(
            deltaMB, 600,
            "10 万笔常驻增量 \(String(format: "%.1f", deltaMB)) MB 超过量级上界——"
            + "可能有重复拷贝或嵌套扫描（老设备上会 OOM）"
        )
    }
}
