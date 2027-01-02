import XCTest
@testable import YuzhangProduct

/// UX 重构（docs/47 §3.1）：Tell / Ask / Delegate 由确定性意图路由分流。
final class GlobalAssistantRouterTests: XCTestCase {
    // 第 233 轮：带金额/记账动词、且不是问题 → tell。
    func testTellIntentsRouteToRecordFlow() {
        for text in ["咖啡 35", "昨天打车 48", "工资到账 15000", "午饭 30，晚饭 55", "楼下超市 87.5", "买了两杯咖啡 70"] {
            XCTAssertEqual(GlobalAssistantRouter.intent(for: text), .tell, text)
        }
    }

    // 第 234 轮：疑问（多少/为什么/该不该/如果/？…）→ ask——即使句子里有数字。
    func testQuestionsRouteToAsk() {
        for text in [
            "这个月还能花多少？", "为什么花这么多", "收入稳定吗", "该不该买 3000 的电脑",
            "如果每月少花 500 会怎样", "房贷 100 万 30 年 4.1% 每月还多少", "这个月怎么样？",
        ] {
            XCTAssertEqual(GlobalAssistantRouter.intent(for: text), .ask, text)
        }
    }

    // 第 235 轮：明确的委托语气 → delegate。
    func testDelegateIntentsRouteToDelegate() {
        for text in ["帮我把餐饮预算调到 2000", "以后咖啡都归餐饮", "提醒我周五交房租", "取消 iCloud 订阅", "记得下个月房租涨到 3600"] {
            XCTAssertEqual(GlobalAssistantRouter.intent(for: text), .delegate, text)
        }
    }

    // 第 236 轮：空输入兜底为 ask；意图元数据齐全（标题/图标/示例）。
    func testEmptyFallsBackToAskAndIntentMetadataIsComplete() {
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "   "), .ask)
        XCTAssertEqual(GlobalAssistantRouter.intent(for: ""), .ask)
        let examples = GlobalAssistantIntent.allCases.map(\.example)
        XCTAssertEqual(examples.count, Set(examples).count, "三种意图的示例不能重复")
        for intent in GlobalAssistantIntent.allCases {
            XCTAssertFalse(intent.title.isEmpty)
            XCTAssertFalse(intent.example.isEmpty)
            XCTAssertEqual(GlobalAssistantRouter.intent(for: intent.example), intent,
                           "示例本身必须被路由到它自己代表的意图：\(intent.example)")
        }
    }
}
