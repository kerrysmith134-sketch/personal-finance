import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 分类口径全面审计（回归语料）。
/// 背景：用户发现「工资→其他」「京东→教育」后指出"这只是例子，继续全面检查"。
/// 本文件 = 一份真实说法语料 + 期望结果，跑出所有不一致并汇总报告；
/// 修复后永久作为分类口径的回归防线（防再次出现系统性污染）。
final class CategorizationCorpusTests: XCTestCase {
    private struct Case {
        let input: String
        let type: TransactionType
        let category: String?
        let amountMinor: Int64?
        /// 只检查类型不检查分类（例如转账没有支出分类）。
        static func t(_ input: String, _ type: TransactionType, _ category: String? = nil, _ amount: Int64? = nil) -> Case {
            Case(input: input, type: type, category: category, amountMinor: amount)
        }
    }

    private let cny = CurrencyCode.cny

    private var corpus: [Case] {
        [
            // 支出分类 · 每类至少一条真实说法
            .t("瑞幸拿铁 15", .expense, "咖啡饮品", 1_500),
            .t("星巴克 35", .expense, "咖啡饮品", 3_500),
            .t("奶茶 18", .expense, "咖啡饮品", 1_800),
            .t("午饭 25", .expense, "餐饮", 2_500),
            .t("和同事吃火锅 280", .expense, "餐饮", 28_000),
            .t("早餐 8", .expense, "餐饮", 800),
            .t("点了个外卖 32", .expense, "外卖", 3_200),
            .t("美团外卖 45", .expense, "外卖", 4_500),
            .t("给车加油 300", .expense, "加油", 30_000),
            .t("打车回家 23", .expense, "交通", 2_300),
            .t("地铁 4", .expense, "交通", 400),
            .t("停车费 10", .expense, "交通", 1_000),
            .t("高铁票 553", .expense, "交通", 55_300),
            .t("北京酒店两晚 856", .expense, "旅行", 85_600),
            .t("交房租 3500", .expense, "住房", 350_000),
            .t("电费 88", .expense, "住房", 8_800),
            .t("充话费 50", .expense, "通讯", 5_000),
            .t("宽带年费 599", .expense, "通讯", 59_900),
            .t("icloud订阅 21", .expense, "订阅", 2_100),
            .t("视频会员 25", .expense, "订阅", 2_500),
            .t("医院挂号 30", .expense, "医疗", 3_000),
            .t("买感冒药 26", .expense, "医疗", 2_600),
            .t("给孩子交学费 4800", .expense, "教育", 480_000),
            .t("英语课程 1999", .expense, "教育", 199_900),
            .t("猫粮 120", .expense, "宠物", 12_000),
            .t("健身卡年费 2080", .expense, "运动", 208_000),
            .t("游泳 60", .expense, "运动", 6_000),
            .t("看了一场电影 45", .expense, "娱乐", 4_500),
            .t("买了PS5游戏 389", .expense, "娱乐", 38_900),
            .t("买了个机械键盘 399", .expense, "数码", 39_900),
            .t("换新手机 5999", .expense, "数码", 599_900),
            // —— 2026-10-13 用户真机实测命中的两个缺口 ——
            // 「共享单车3元」当时判不出分类、「买打印机墨盒」不知道是数码。
            // 这两条是**真实反馈**，留着防止词典退化；同义说法一并锁住。
            .t("共享单车 3", .expense, "交通", 300),
            .t("哈啰单车 1.5", .expense, "交通", 150),
            .t("青桔单车 2", .expense, "交通", 200),
            .t("美团单车 1", .expense, "交通", 100),
            .t("骑共享单车 1.5", .expense, "交通", 150),
            .t("买打印机墨盒 89", .expense, "数码", 8_900),
            .t("墨盒 89", .expense, "数码", 8_900),
            .t("打印机硒鼓 199", .expense, "数码", 19_900),
            .t("买了个路由器 299", .expense, "数码", 29_900),
            .t("买个U盘 45", .expense, "数码", 4_500),
            .t("换了根数据线 25", .expense, "数码", 2_500),
            .t("买了条裤子 219", .expense, "服饰", 21_900),
            .t("买了双鞋 459", .expense, "服饰", 45_900),
            .t("买洗衣液纸巾 39", .expense, "日用", 3_900),
            .t("楼下超市买菜 86", .expense, "购物", 8_600),
            .t("便利店 15", .expense, "购物", 1_500),
            // 平台型商户：按内容归类
            .t("淘宝买了双跑鞋 329", .expense, "服饰", 32_900),
            .t("拼多多买了数据线 19", .expense, "数码", 1_900),
            .t("京东买了个显示器 899", .expense, "数码", 89_900),
            // 转账：没有支出分类
            .t("给妈妈转了 2000", .transfer, nil, 200_000),
            .t("转账到招行卡 5000", .transfer, nil, 500_000),
            // 收入：独立口径
            .t("工资到账 15000", .income, "工资", 1_500_000),
            .t("发工资 12000", .income, "工资", 1_200_000),
            .t("收到年终奖 20000", .income, "奖金", 2_000_000),
            .t("收到红包 200", .income, "红包", 20_000),
            .t("理财收益到账 350", .income, "理财收益", 35_000),
            // 用户实际说法（此前被记成支出）：投资与收益的口语说法
            .t("炒股盈利20000", .income, "理财收益", 2_000_000),
            .t("股票赚了 3000", .income, "理财收益", 300_000),
            .t("基金分红 120", .income, "理财收益", 12_000),
            .t("存款利息 56", .income, "理财收益", 5_600),
            .t("收到退款 89", .income, "退款", 8_900),
            // 金额写法
            .t("咖啡 1块5", .expense, "咖啡饮品", 150),
            .t("打车 两百", .expense, "交通", 20_000),
            .t("买书 三千", .expense, "教育", 300_000),
            // 量词不是金额
            .t("买了两张电影票 90", .expense, "娱乐", 9_000),
            .t("三杯咖啡 36", .expense, "咖啡饮品", 3_600),
        ]
    }

    /// 主测试：全量语料跑一遍，汇总所有不一致（而不是第一个失败就停）。
    func testCorpusClassificationMatchesExpectations() {
        var failures: [String] = []
        for testCase in corpus {
            let parsed = ChineseRuleParser.parse(testCase.input)
            let extraction = parsed.extraction

            if extraction.type != testCase.type {
                failures.append("[类型] \(testCase.input)：期望 \(testCase.type.rawValue)，实际 \(extraction.type?.rawValue ?? "nil")")
            }
            if let expectedCategory = testCase.category, extraction.category != expectedCategory {
                failures.append("[分类] \(testCase.input)：期望 \(expectedCategory)，实际 \(extraction.category ?? "nil")")
            }
            if testCase.category == nil, testCase.type == .transfer,
               let category = extraction.category {
                failures.append("[分类] \(testCase.input)：转账不应带分类，实际 \(category)")
            }
            if let expectedAmount = testCase.amountMinor, extraction.amount?.minorUnits != expectedAmount {
                failures.append("[金额] \(testCase.input)：期望 \(expectedAmount)，实际 \(extraction.amount.map { String($0.minorUnits) } ?? "nil")")
            }
        }
        XCTAssertTrue(failures.isEmpty, "语料不一致 \(failures.count) 项：\n" + failures.joined(separator: "\n"))
    }

    /// 结构性不变量（与具体语料无关，任何输入都应成立）。
    func testStructuralInvariants() {
        // 1) 收入永远不落支出分类
        for input in ["工资到账 15000", "收到红包 200", "理财收益 30", "收到退款 50"] {
            let parsed = ChineseRuleParser.parse(input)
            let incomeCategories = Set(Knowledge.incomeCategoryKeywords.map(\.category) + [Knowledge.fallbackIncomeCategory])
            guard let category = parsed.extraction.category else {
                continue
            }
            XCTAssertTrue(incomeCategories.contains(category), "\(input)：收入分类 \(category) 不在收入口径内")
        }
        // 2) 平台型商户绝不沉淀商户级分类（管线层已挡，这里验证解析层不产生「商户=平台」的分类暗示）
        for input in ["京东买了个键盘 399", "淘宝买了双鞋 200"] {
            let parsed = ChineseRuleParser.parse(input)
            XCTAssertNotNil(parsed.extraction.category, "\(input)：应按内容给出分类")
            XCTAssertNotEqual(parsed.extraction.category, "购物", "\(input)：平台商户不应退回「购物」兜底")
        }
        // 3) 金额恒正
        for testCase in corpus {
            let parsed = ChineseRuleParser.parse(testCase.input)
            if let amount = parsed.extraction.amount {
                XCTAssertGreaterThan(amount.minorUnits, 0, "\(testCase.input)：金额必须为正（Money 不变量）")
            }
        }
    }
}

// MARK: 现实语料回归：利率/期限不应被当成金额（贷款问题特有）

extension CategorizationCorpusTests {
    func testLoanPhraseDoesNotMistakeRateOrTermAsAmount() {
        // 「30 年」「4.1%」里的数字都不是金额：期限与利率有各自语义
        let parsed = DebtEngine.parseLoanQuestion("房贷 100 万 30 年 4.1% 划算吗")
        XCTAssertEqual(parsed?.months, 360)
        XCTAssertEqual(parsed?.annualRatePercent ?? 0, 4.1, accuracy: 0.001)
    }

    func testRateAndTermAreNotAmountCandidates() {
        let parsed = ChineseRuleParser.parse("房贷 30 年 4.1%")
        XCTAssertNil(parsed.extraction.amount, "只有期限与利率时不应解析出金额")
    }
}
