import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 解析器压力语料：覆盖面刻意做大，期望值按**用户视角**写（不是按代码现状写），
/// 目的是让一次运行把所有偏差全部打出来，再批量修。
///
/// 与 `CategorizationCorpusTests` 的分工：那份是"分类口径"的回归防线（53 条精选），
/// 这份是**广度扫描**——口语说法、单位换算、时间表达、退款/转账、边界输入。
/// 经验：这类"随便一测就一堆"的问题，靠一个个碰效率太低，必须让测试一次性列全。
final class ParserStressCorpusTests: XCTestCase {
    private struct Case {
        let input: String
        let type: TransactionType
        /// nil = 不检查分类（口径有争议时只锁方向，避免把测试写成"给现状盖章"）。
        let category: String?
        let amountMinor: Int64?
        static func t(_ input: String, _ type: TransactionType, _ category: String? = nil, _ amountMinor: Int64? = nil) -> Case {
            Case(input: input, type: type, category: category, amountMinor: amountMinor)
        }
    }

    private var corpus: [Case] {
        [
            // MARK: 收入 · 工资类
            .t("工资到账15000", .income, "工资", 1_500_000),
            .t("发工资了 12000", .income, "工资", 1_200_000),
            .t("这个月薪水 9800", .income, "工资", 980_000),
            .t("月薪 2万", .income, nil, 2_000_000),
            .t("发薪日到账 13500", .income, "工资", 1_350_000),

            // MARK: 收入 · 奖金/提成
            .t("年终奖 5万", .income, "奖金", 5_000_000),
            .t("绩效奖金 3000", .income, "奖金", 300_000),
            .t("提成 800", .income, "奖金", 80_000),

            // MARK: 报销 / 退款（**2026-10-13 口径更正**）
            // 报销到账是"垫出去的钱回来了"，语义同退款：记 refund 去**冲减支出**，
            // **不是收入**。旧口径记成 income + 「报销」收入分类会造成
            // "支出 2000 + 收入 2000"（净支出本应为 0），并虚高储蓄率。
            .t("报销 300", .refund, nil, 30_000),
            .t("差旅报销到账 1200", .refund, nil, 120_000),
            .t("报销下来 640", .refund, nil, 64_000),
            .t("京东退货退款 199", .income, nil, 19_900),
            .t("退款到账 58", .income, "退款", 5_800),

            // MARK: 收入 · 红包/人情
            .t("收到红包 200", .income, "红包", 20_000),
            .t("压岁钱 1000", .income, "红包", 100_000),

            // MARK: 收入 · 投资与收益（用户实际踩过：炒股盈利被记成支出）
            .t("炒股盈利20000", .income, "理财收益", 2_000_000),
            .t("股票赚了 3000", .income, "理财收益", 300_000),
            .t("基金分红 120", .income, "理财收益", 12_000),
            .t("存款利息 56", .income, "理财收益", 5_600),
            .t("理财收益到账 350", .income, "理财收益", 35_000),
            .t("买基金赚了两千", .income, nil, 200_000),
            .t("股票账户盈利 15800", .income, nil, 1_580_000),

            // MARK: 收入 · 其他来源
            .t("兼职收入 800", .income, nil, 80_000),
            .t("稿费到账 2000", .income, nil, 200_000),
            .t("房租收入 4500", .income, nil, 450_000),
            .t("直播打赏收入 320", .income, nil, 32_000),
            .t("退税到账 680", .income, nil, 68_000),
            .t("卖旧手机收入 500", .income, nil, 50_000),

            // MARK: 支出 · 餐饮与咖啡
            .t("瑞幸拿铁 15", .expense, "咖啡饮品", 1_500),
            .t("星巴克 35", .expense, "咖啡饮品", 3_500),
            .t("奶茶 18", .expense, "咖啡饮品", 1_800),
            .t("午饭 25", .expense, "餐饮", 2_500),
            .t("和同事吃火锅 280", .expense, "餐饮", 28_000),
            .t("早饭 8块", .expense, "餐饮", 800),
            .t("夜宵烧烤 66", .expense, "餐饮", 6_600),
            .t("点了个外卖 32", .expense, "外卖", 3_200),
            .t("美团外卖 45", .expense, "外卖", 4_500),
            .t("饿了么 28", .expense, "外卖", 2_800),

            // MARK: 支出 · 交通（含加油/停车/打车）
            .t("给车加油 300", .expense, "加油", 30_000),
            .t("92号油 400", .expense, nil, 40_000),
            .t("打车回家 23", .expense, "交通", 2_300),
            .t("滴滴 36", .expense, "交通", 3_600),
            .t("地铁 4", .expense, "交通", 400),
            .t("公交 2", .expense, "交通", 200),
            .t("停车费 10", .expense, "交通", 1_000),
            .t("高铁票 553", .expense, "交通", 55_300),
            .t("机票 1680", .expense, nil, 168_000),

            // MARK: 支出 · 居住（含水电燃气物业）
            .t("交房租 3500", .expense, "住房", 350_000),
            .t("房贷还款 4823", .expense, nil, 482_300),
            .t("电费 88", .expense, "住房", 8_800),
            .t("水费 32", .expense, nil, 3_200),
            .t("燃气费 45", .expense, nil, 4_500),
            .t("物业费 260", .expense, nil, 26_000),

            // MARK: 支出 · 通讯与订阅
            .t("充话费 50", .expense, "通讯", 5_000),
            .t("宽带年费 599", .expense, "通讯", 59_900),
            .t("icloud订阅 21", .expense, "订阅", 2_100),
            .t("视频会员 25", .expense, "订阅", 2_500),
            .t("网易云会员 15", .expense, nil, 1_500),

            // MARK: 支出 · 购物与数码
            .t("买衣服 399", .expense, nil, 39_900),
            .t("优衣库买了两件T恤 258", .expense, "服饰", 25_800),
            .t("买了个键盘 499", .expense, "数码", 49_900),
            .t("充电器 79", .expense, nil, 7_900),

            // MARK: 支出 · 医疗/教育/宠物/健身
            .t("看病挂号 50", .expense, nil, 5_000),
            .t("买药 68", .expense, nil, 6_800),
            .t("牙医 1200", .expense, nil, 120_000),
            .t("买书 45", .expense, nil, 4_500),
            .t("报了个课程 2999", .expense, nil, 299_900),
            .t("猫粮 180", .expense, nil, 18_000),
            .t("健身卡年费 2400", .expense, nil, 240_000),

            // MARK: 支出 · 人情/日用/其他
            .t("随礼 500", .expense, nil, 50_000),
            .t("买礼物 288", .expense, nil, 28_800),
            .t("洗发水 39", .expense, nil, 3_900),
            .t("理发 45", .expense, nil, 4_500),
            .t("快递费 12", .expense, nil, 1_200),
            .t("买烟 25", .expense, nil, 2_500),
            .t("看电影 68", .expense, nil, 6_800),
            .t("洗车 30", .expense, nil, 3_000),

            // MARK: 转账（不应带支出分类）
            .t("转给妈妈 2000", .transfer, nil, 200_000),
            .t("给老婆转账 5000", .transfer, nil, 500_000),
            .t("还信用卡 3200", .transfer, nil, 320_000),
            .t("取现 500", .transfer, nil, 50_000),
            .t("存钱 1000", .transfer, nil, 100_000),
        ]
    }

    /// 一次性列出全部偏差（不是断言第一条就停）。
    func testStressCorpusReportsAllMismatches() {
        var failures: [String] = []
        for testCase in corpus {
            let extraction = ChineseRuleParser.parse(testCase.input).extraction
            if extraction.type != testCase.type {
                failures.append("[类型] \(testCase.input)：期望 \(testCase.type.rawValue)，实际 \(extraction.type?.rawValue ?? "nil")")
            }
            if let expected = testCase.category, extraction.category != expected {
                failures.append("[分类] \(testCase.input)：期望 \(expected)，实际 \(extraction.category ?? "nil")")
            }
            if let expected = testCase.amountMinor, extraction.amount?.minorUnits != expected {
                failures.append("[金额] \(testCase.input)：期望 \(expected)，实际 \(extraction.amount.map { String($0.minorUnits) } ?? "nil")")
            }
        }
        XCTAssertTrue(failures.isEmpty, "压力语料不一致 \(failures.count)/\(corpus.count) 项：\n" + failures.joined(separator: "\n"))
    }

    /// 边界输入：不能崩、不能凭空造出金额、不能把无意义输入记成有效账。
    func testDegenerateInputsAreHandledGracefully() {
        var failures: [String] = []
        // 空/空白/纯符号：不该产出金额
        for input in ["", "   ", "。", "？？？", "abc", "🎉🎉"] {
            let extraction = ChineseRuleParser.parse(input).extraction
            if let amount = extraction.amount {
                failures.append("[空输入] \"\(input)\" 不该产出金额，实际 \(amount.minorUnits)")
            }
        }
        // 只有金额、没有内容：方向按默认（支出），但金额必须对
        for (input, expected) in [("35", Int64(3_500)), ("35块", 3_500), ("35元", 3_500), ("0.5", 50)] {
            let extraction = ChineseRuleParser.parse(input).extraction
            if extraction.amount?.minorUnits != expected {
                failures.append("[纯金额] \"\(input)\"：期望 \(expected)，实际 \(extraction.amount.map { String($0.minorUnits) } ?? "nil")")
            }
        }
        // 0 元不是有效金额
        let zero = ChineseRuleParser.parse("花了 0 元").extraction
        if let amount = zero.amount, amount.minorUnits <= 0 {
            failures.append("[零金额] 不该产出非正金额，实际 \(amount.minorUnits)")
        }
        XCTAssertTrue(failures.isEmpty, "边界输入 \(failures.count) 项异常：\n" + failures.joined(separator: "\n"))
    }

    /// 金额单位换算：块/元/万/千/中文数字/逗号分隔。
    func testAmountUnitsAndFormats() {
        let cases: [(String, Int64)] = [
            ("午饭 25元", 2_500),
            ("午饭 25块", 2_500),
            ("房租 3万", 3_000_000),
            ("房租 3.5万", 3_500_000),
            ("奖金 1万5", 1_500_000),
            ("买电脑 12,999", 1_299_900),
            ("打车 15.5", 1_550),
            ("工资 一万二", 1_200_000),
            ("花了 三百", 30_000),
            ("iphone 6999元", 699_900),
        ]
        var failures: [String] = []
        for (input, expected) in cases {
            let extraction = ChineseRuleParser.parse(input).extraction
            if extraction.amount?.minorUnits != expected {
                failures.append("[金额] \"\(input)\"：期望 \(expected)，实际 \(extraction.amount.map { String($0.minorUnits) } ?? "nil")")
            }
        }
        XCTAssertTrue(failures.isEmpty, "金额格式 \(failures.count) 项异常：\n" + failures.joined(separator: "\n"))
    }

    /// 时间表达：不能把日期/数量当成金额，且日期要能解析出相对时间。
    func testTimeExpressions() {
        var failures: [String] = []
        for input in ["昨天咖啡 35", "前天打车 23", "今天午饭 25", "3号交房租 3500", "上个月电费 88"] {
            let extraction = ChineseRuleParser.parse(input).extraction
            if extraction.amount == nil {
                failures.append("[时间] \"\(input)\"：没解析出金额")
            }
            if let raw = extraction.amount?.minorUnits, raw == 300 || raw == 3_000 || raw == 3_000_000 {
                // 3 号 / 上个 月 这类数字被当成金额的典型错法
                if input.hasPrefix("3号") {
                    failures.append("[时间] \"\(input)\"：疑似把「3号」当成金额 \(raw)")
                }
            }
        }
        XCTAssertTrue(failures.isEmpty, "时间表达 \(failures.count) 项异常：\n" + failures.joined(separator: "\n"))
    }
}
