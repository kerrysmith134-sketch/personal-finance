import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangData
import YuzhangShared

// YuzhangSeeder：演示/QA 数据播种（走真实管线：解析→Draft→确认→Ledger→学习）。
// 用法: swift run YuzhangSeeder <数据库路径>
// 模拟器: xcrun simctl get_app_container <UDID> com.yuzhang.app data 下的 Documents/yuzhang.sqlite

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("用法: swift run YuzhangSeeder <yuzhang.sqlite 路径>")
    exit(1)
}
let dbPath = arguments[1]

let store: LedgerStore
do {
    store = try LedgerStore(path: dbPath)
} catch {
    print("打开数据库失败: \(error)")
    exit(1)
}

try await store.seedDefaultCategories()
let existingAccounts = try await store.fetchAccounts()
let account: Account
if let first = existingAccounts.first {
    account = first
} else {
    account = try await store.createAccount(
        name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 300_000, isDefault: true
    )
}

let pipeline = RecordPipeline(
    ledger: store, merchants: store, categories: store,
    clock: SystemClock(), timeZone: TimeZone(identifier: "Asia/Shanghai")!,
    fx: FixedRateFXProvider(["JPY-CNY": 0.05, "USD-CNY": 7.15])
)

// 演示样本：覆盖分类学习、AA、收入、周几词、小数、大额
let samples: [(text: String, daysAgo: Int)] = [
    ("昨天打车 48", 1),
    ("星巴克 35", 2),
    ("中午和同事吃火锅花了 280，AA 后我付了 140", 3),
    ("工资到账 15000", 4),
    ("京东买了本书 59", 5),
    ("周五晚上看电影 80", 6),
    ("买了件衣服 299", 7),
    ("楼下超市 87.5", 8),
    ("房租 3500", 10),
    ("美团外卖 42", 0),
    ("咖啡 35", 0),
]

var seeded = 0
let now = Date()
for (index, sample) in samples.enumerated() {
    do {
        var draft = try await pipeline.draft(from: sample.text)
        draft.resolvedDate = now.addingTimeInterval(Double(-sample.daysAgo) * 86_400)
        // 播种输入带唯一后缀 → 幂等键唯一（可重复运行且不撞历史）
        _ = try await pipeline.confirm(
            draft,
            rawInput: "seed:\(index):\(sample.text)",
            source: .manual
        )
        seeded += 1
    } catch {
        print("跳过 \(sample.text): \(error)")
    }
}

let total = try await store.fetchTransactions().count
let version = try await store.currentLedgerVersion()
print("seeded \(seeded) 条（库内共 \(total) 笔，Ledger v\(version)）")
