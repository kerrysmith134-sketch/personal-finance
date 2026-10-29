import Foundation
import YuzhangShared
import YuzhangDomain

// 中文记账领域知识库（本地规则引擎的一部分，全部确定性、可测试）。
// 优先级链（docs/00 §6 裁决，覆盖冻结链中「商户规则 > 关键词」）：
//   用户显式指定 > 已学习商户映射 > 内容关键词 > 内置商户默认 > 其他
// 理由：平台型商户（淘宝/京东）信息量低，「淘宝买键盘」应按内容（键盘→数码）归类。

public enum Knowledge {
    // MARK: - 交易类型关键词（PRD §6.2 冻结规则）

    /// 转账方向词。**注意不要收「还款」这种泛化词**：「还房贷」是支出（住房），
    /// 只有明确指向账户的「还信用卡/还花呗」才是转账（钱从储蓄卡挪到信用卡）。
    static let transferKeywords: [String] = [
        "转给", "转了", "转账", "转帐", "打给", "转入", "转出", "转到",
        "还信用卡", "还花呗", "还白条", "取现", "取钱", "存钱", "存现金", "存进",
    ]
    /// 收入方向词。
    ///
    /// 踩过的坑：用户说「炒股盈利20000」被记成了**支出**——因为「盈利/赚/收益/分红/利息」
    /// 这类**投资与收益词**一个都不在表里，于是走到"无法判断默认支出"（PRD §6.2 的兜底）。
    /// 方向判错是最严重的错误（收入记成支出会同时污染收支两条统计），所以这里要覆盖全。
    /// 顺序无所谓，但**必须只放"钱进来"的词**：「卖出/提现」是资产腾挪（转账语义），不收。
    ///
    /// ⚠️ **"报销"刻意不在这里**（2026-10-13 更正）。它原先被当成收入词，
    /// 于是「报销 300」记成 income + 「报销」收入分类 —— 这有两个实质错误：
    ///   1. **虚高收入与储蓄率**：报销不是你挣的钱，是把你垫出去的钱还给你；
    ///   2. **完全没冲抵那笔支出**：买了 ¥2000 显示器再报销 ¥2000，
    ///      正确结果是"净支出 0"，而旧口径给出"支出 2000 + 收入 2000"，支出永远虚高。
    ///
    /// 现在它走 `refund`（见 `reimbursementKeywords`）：`CashflowEngine` 里
    /// `expense -= refund`，净额随之正确。用户原话：
    /// *"如果报销下来了就应该冲抵"* —— 冲抵是**减支出**，不是**加收入**。
    /// 英文类型词（i18n 起步）。**匹配走小写比较**（见 ChineseRuleParser 的类型判定），
    /// 所以这里全小写。注意子串风险可接受："paid" ⊂ "unpaid" 在记账语料里罕见。
    static let englishIncomeKeywords = ["received", "salary", "paycheck", "refund", "bonus", "dividend", "interest"]
    static let englishExpenseKeywords = ["spent", "paid", "bought", "lunch", "dinner", "coffee", "taxi", "groceries"]

    static let incomeKeywords: [String] = [
        "到账", "到帐", "收到", "工资", "红包", "退款", "收入", "奖金",
        // 投资与收益（炒股/基金/存款/理财）
        "盈利", "赚钱", "赚了", "赚到", "挣了", "挣到", "收益", "分红", "派息", "股息", "利息",
        "进账", "入账", "返现", "返还", "补贴", "中奖", "基金涨", "股票涨", "卖掉赚",
    ] + englishIncomeKeywords

    /// **报销到账**的词。这些是"垫出去的钱回来了"，语义同退款 —— 冲减支出，不计收入。
    ///
    /// 放在独立表而不是混进 `incomeKeywords`：两者的账务含义相反，
    /// 混在一起就没法在类型判定里区分（这正是上一版的错误来源）。
    static let reimbursementKeywords: [String] = ["报销", "报账", "报销到账", "报销下来"]

    /// 报销到账判据（实现放在 Domain，供 NL 与存储共用，避免两套规则漂移）。
    public static func isReimbursementArrival(_ text: String) -> Bool {
        ReimbursementContext.isArrival(text)
    }

    /// 这句话是"这笔要报销"（垫钱）吗。
    public static func isReimbursable(_ text: String) -> Bool {
        ReimbursementContext.isReimbursable(text)
    }
    static let expenseKeywords: [String] = ["花了", "花费", "花的", "买了", "买", "付了", "付钱", "支付", "支出", "消费", "点了", "充了", "交了"]
        + englishExpenseKeywords

    // MARK: - 内容关键词 → 分类（顺序即优先级，先命中先得）

    static let categoryKeywords: [(category: String, keywords: [String])] = [
        ("咖啡饮品", ["咖啡", "奶茶", "星巴克", "瑞幸", "拿铁", "美式", "瑞幸咖啡", "喜茶", "奈雪", "蜜雪",
                    "茶百道", "古茗", "霸王茶姬", "库迪", "manner", "tims"]),
        // 口语说法要写全：压力语料扫出「早饭」「夜宵」「烧烤」都没命中
        ("餐饮", ["火锅", "早餐", "早饭", "午饭", "晚饭", "午餐", "晚餐", "中饭", "吃饭", "夜宵", "宵夜",
                 "烧烤", "快餐", "小吃", "食堂", "便当", "米粉", "米饭", "面", "面条", "饺子", "包子",
                 "盖饭", "炒菜", "自助", "西餐", "日料", "寿司", "麻辣烫", "螺蛳粉", "汉堡", "披萨",
                 "肯德基", "麦当劳", "必胜客", "沙县", "米线", "烤肉", "food"]),
        ("外卖", ["外卖", "饿了么", "美团外卖", "美团", "叮咚", "朴朴", "盒马", "山姆"]),
        ("加油", ["加油", "中石化", "中石油", "壳牌", "充电桩", "充电费", "换电"]),
        // 「共享单车」是本轮用户实测的真实缺口：只说「单车」/品牌名都必须命中交通。
        // 两轮匹配里「交通」属具体内容分类，所以不会被「订阅/购物」这类泛化口径抢走。
        ("交通", ["打车", "出租", "出租车", "滴滴", "uber", "地铁", "公交", "停车", "停车费", "高铁",
                 "火车票", "火车", "动车", "公交卡", "单车", "共享单车", "哈啰", "哈罗", "青桔", "美团单车",
                 "摩拜", "共享电单车", "代驾", "过路费", "高速费", "油费", "机票", "航班", "轮渡",
                 "共享汽车", "租车"]),
        ("旅行", ["酒店", "民宿", "机票", "景点", "门票", "度假", "旅游", "旅行社", "青旅", "客栈",
                 "airbnb", "携程", "飞猪", "去哪儿"]),
        ("住房", ["房租", "房贷", "物业", "物业费", "水费", "电费", "燃气", "燃气费", "取暖", "暖气",
                 "中介费", "装修", "家具", "家政", "保洁"]),
        ("通讯", ["话费", "流量", "宽带", "充值话费", "手机费", "电话费", "流量包", "网费"]),
        ("订阅", ["订阅", "会员", "icloud", "年费", "包月", "续费", "月费", "订阅费", "vip", "会员费",
                 "spotify", "netflix", "爱奇艺", "腾讯视频", "优酷", "b站", "网易云"]),
        ("医疗", ["挂号", "医院", "体检", "药", "医疗", "药费", "买药", "药店", "门诊", "住院", "牙医",
                 "看牙", "疫苗", "医保", "诊所", "中医", "推拿", "理疗"]),
        ("教育", ["学费", "培训", "书", "课程", "书本", "教材", "辅导", "补习", "网课", "考试", "报名费",
                 "文具", "笔记本子", "驾校", "学车"]),
        ("宠物", ["猫粮", "狗粮", "宠物", "猫砂", "猫", "狗", "宠物医院", "驱虫", "疫苗猫", "宠物用品"]),
        ("运动", ["健身", "瑜伽", "游泳", "球", "健身房", "私教", "跑步", "羽毛球", "篮球", "足球",
                 "乒乓球", "网球", "滑雪", "登山", "球鞋", "运动服"]),
        ("娱乐", ["电影", "游戏", "ktv", "唱歌", "演出", "电影票", "演唱会", "话剧", "展览", "桌游",
                 "密室", "剧本杀", "酒吧", "网吧", "景区", "会员卡"]),
        // 「打印机墨盒」是本轮用户实测的第二个缺口：耗材/外设必须命中数码。
        ("数码", ["键盘", "电脑", "手机", "耳机", "相机", "数码", "显示器", "数据线", "充电器", "平板",
                 "鼠标", "音箱", "手环", "手表", "墨盒", "硒鼓", "碳粉", "打印机", "打印纸", "U盘", "u盘",
                 "硬盘", "内存", "显卡", "主板", "路由器", "摄像头", "麦克风", "投影仪", "kindle", "充电宝",
                 "数据线", "扩展坞", "转接头", "贴膜", "手机壳", "键盘膜", "网线", "鼠标垫", "散热", "风扇",
                 "智能手表", "电动牙刷", "剃须刀", "吹风机", "扫地机器人", "空气净化器", "加湿器"]),
        ("人情", ["红包", "礼金", "礼物", "份子钱", "随礼", "请客", "送礼", "生日礼", "结婚礼", "满月"]),
        ("服饰", ["衣服", "裤子", "鞋", "包", "服装", "T恤", "t恤", "优衣库", "外套", "裙子",
                 "帽子", "袜子", "衬衫", "卫衣", "内衣", "zara", "hm", "大衣", "羽绒服", "牛仔裤",
                 "短裤", "毛衣", "西装", "领带", "围巾", "手套", "腰带", "背包", "行李箱", "首饰",
                 "项链", "耳环", "戒指", "眼镜", "墨镜", "化妆", "口红", "面膜", "护肤品", "洗面奶",
                 "防晒", "香水"]),
        ("日用", ["纸", "洗发水", "牙膏", "台灯", "日用", "纸巾", "卫生纸", "抽纸", "洗衣液", "洗衣粉",
                 "沐浴露", "香皂", "牙刷", "毛巾", "浴巾", "垃圾袋", "保鲜膜", "洗洁精", "拖把", "扫把",
                 "收纳", "衣架", "拖鞋", "水杯", "保温杯", "雨伞", "电池", "灯泡", "剪刀", "指甲刀",
                 "湿巾", "驱蚊", "口罩", "消毒液", "柔顺剂"]),
        ("购物", ["超市", "便利店", "商场", "菜市场", "买菜", "生鲜", "水果", "蔬菜", "7-11", "全家",
                 "罗森", "永辉", "大润发", "沃尔玛", "costco", "物美", "华润", "盒马鲜生"]),
    ]

    // MARK: - 内置商户默认分类（仅当内容关键词未命中时使用）

    /// 平台型商户：商品/服务跨度极大，「京东→X」这类商户级默认分类会污染后续所有交易
    /// （京东买键盘应归数码、买书归教育）。因此这些商户**不参与商户级学习**，只按内容归类。
    static let platformMerchants: Set<String> = [
        "淘宝", "京东", "拼多多", "天猫", "亚马逊", "闲鱼", "抖音商城", "唯品会", "苏宁",
    ]

    /// 收入分类关键词（收入是独立口径，不能落到支出分类里）。
    static let incomeCategoryKeywords: [(category: String, keywords: [String])] = [
        ("工资", ["工资", "薪资", "月薪", "薪水", "发薪"]),
        ("奖金", ["奖金", "年终奖", "绩效", "提成"]),
        ("报销", ["报销", "报账"]),
        ("红包", ["红包", "压岁钱", "礼金"]),
        ("退款", ["退款", "退还", "返现"]),
        // 投资与收益类的说法要写全：用户实际说的是「炒股盈利」，
        // 而这里原本只有「股票收益」这种书面说法，口语说法一律漏掉。
        ("理财收益", ["利息", "分红", "派息", "股息", "理财", "基金", "股票", "炒股", "投资",
                      "盈利", "赚了", "赚到", "赚钱", "收益", "理财收益", "基金收益", "股票收益"]),
    ]

    static let fallbackIncomeCategory = "其他收入"

    static let builtinMerchantCategories: [(merchant: String, category: String)] = [
        ("星巴克", "咖啡饮品"), ("瑞幸", "咖啡饮品"), ("海底捞", "餐饮"),
        ("美团外卖", "外卖"), ("饿了么", "外卖"),
        ("滴滴", "交通"), ("uber", "交通"),
        ("淘宝", "购物"), ("京东", "购物"), ("拼多多", "购物"), ("天猫", "购物"),
        ("icloud", "订阅"),
    ]

    /// 商户词典（M1 最长匹配）。命中即作为商户名。
    static let knownMerchants: [String] = [
        "美团外卖", "饿了么", "星巴克", "瑞幸", "海底捞", "icloud", "uber", "滴滴", "淘宝", "京东", "拼多多", "天猫",
    ]

    /// 活动型商户：动宾整体即商户（打车/加油/停车），优先于 M2 动宾拆分。
    static let activityMerchants: [String] = ["打车", "加油", "停车", "洗衣", "剪发", "搬家", "按摩"]

    /// 收入商户回退优先序（「工资到账」「收到红包」没有可提取商户名时）。
    static let incomeMerchantFallback: [String] = ["工资", "红包", "退款", "奖金", "报销"]

    // MARK: - 数量词（从金额候选中排除：「两张」「三杯」不是金额）

    static let quantityPattern = "(?:两|二|三|四|五|六|七|八|九|十|\\d{1,3})\\s*(?:张|个|只|次|杯|瓶|盒|份|碗|盘|件|套|本|台|部|斤|克|升|米|双|条)"

    // MARK: - 时间词（按顺序匹配，先长后短）

    static let timePatterns: [String] = [
        "(?:今天|昨天|前天|大前天|明天|后天|大后天)(?:早上|上午|中午|下午|晚上|半夜)?",
        "昨晚", "今早", "去年",
        // 周几词必须在「上周/本周」裸词之前（否则「上周六」被截成「上周」，R15 发现）
        "(?:上周|这周|本周|下周|周|星期)[一二三四五六日天](?:早上|上午|中午|下午|晚上|半夜)?",
        "周末",
        // 「这个月15号」「上个月8号」这类复合表达必须在裸"上个月/这个月"**之前**，
        // 否则只会命中前半段、把"日"丢掉（压力语料扫出的）。
        "(?:这个月|本月|上个月|下个月)\\s*\\d{1,2}[日号]",
        "上个月", "这个月", "上周", "本周", "这周",
        // 「号/日」前必须自成一段、后不能接地址后缀：
        //   ① 门牌号「东长安街660号」会被 `\d{1,2}[日号]` 从第二个 6 起匹配出「60号」；
        //   ② 地址「科技路25号院」的「25号」是个**合法**日号，光靠合法性挡不住，
        //      必须靠它后面跟着「院/楼/室/栋…」来判断这是门牌而不是日期。
        // 真实照片踩到过：小票地址栏把记账日期推到了下个月（660 号 → 10 月 60 日 → 11 月 29 日）。
        // 英文（i18n 起步）：相对时间词 + 序数日（"on the 10th"）。
        // 序数的取值在 DateResolver.dayValue 里解析。
        // (?i:) 作用域大小写不敏感——"Yesterday lunch 45.5" 的句首大写也要命中（语料抓到过）
        "(?i:yesterday|tonight|today|last night|this morning|this afternoon|this evening)",
        "(?<!\\d)\\d{1,2}(?:st|nd|rd|th)\\b",
        "(?<!\\d)\\d{1,2}月\\d{1,2}[日号](?![院楼室栋幢座弄厦层])",
        "(?:(?<!\\d)\\d{1,2}|[一二三四五六七八九十]{1,3})[日号](?![院楼室栋幢座弄厦层])",
        "早上|上午|中午|下午|晚上|半夜",
    ]

    /// **建目标/储蓄意图**：一句话建目标的触发词（用户实测：语音说「存三万旅行基金」
    /// 走了记账路由——意图必须先于记账被识别）。命中后目标名 = 去掉触发词的残余，
    /// 由 ChineseRuleParser.goalIntent 返回。
    static let goalIntentKeywords = ["存目标", "建目标", "目标", "攒钱", "攒", "存下", "存起来", "储蓄计划", "存个", "存 "]

    /// **已发生/陈述**的标记：命中就不劫持，让用户的话按记账处理。
    ///
    /// 为什么必须有这层排除：触发词里有单字「攒」和带空格的「存 」，
    /// 而检测是**子串匹配**。于是「买菜攒了不少」「上个月存了 5000 块」这类
    /// **陈述句**也会被劫持成"建目标"——用户说的是已发生的账，却被路由去建一个
    /// 他没说要建的东西（实测复现：`GoalIntentProbeTests`）。
    ///
    /// 语义判据不是猜语气，而是**完成时态标记**：
    ///   · 「了/过/已经」→ 已发生，不是"打算存"；
    ///   · 「上个月/昨天/上周/前天/去年」→ 明确指向过去。
    /// 祈使句（「存 500」「帮我建个目标」「攒钱 5000」）不含这些，照常触发。
    static let goalIntentPastTenseMarkers = [
        "了", "过", "已经",
        "上个月", "上月", "上周", "昨天", "前天", "去年", "之前", "刚",
    ]

    public static func detectGoalIntent(in text: String) -> Bool {
        guard goalIntentKeywords.contains(where: { text.contains($0) }) else { return false }
        // 命中触发词，但句子在讲已发生的事 → 不劫持（这是记账，不是建目标）
        return !goalIntentPastTenseMarkers.contains { text.contains($0) }
    }

    /// 从目标句里提取**目标名**：去掉触发词、金额、日期后的残余文字。
    /// 「存 3 万旅行基金」→「旅行基金」；「攒钱 5000」→ nil（用默认名「储蓄目标」）。
    public static func goalName(from text: String) -> String? {
        var residual = text
        for keyword in goalIntentKeywords { residual = residual.replacingOccurrences(of: keyword, with: " ") }
        // 去掉金额段（数字/万/块/元/中文数字已展开成阿拉伯）与日期词
        residual = residual.replacingOccurrences(
            of: "\\d+(?:\\.\\d+)?(?:万)?(?:块|元)?|[一二三四五六七八九十百千万两零]+",
            with: " ", options: .regularExpression)
        for pattern in ["昨天", "今天", "明天", "这个月", "下个月", "每周", "每月"] {
            residual = residual.replacingOccurrences(of: pattern, with: " ")
        }
        let cleaned = residual
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: "")
        // 名字要像话：至少 2 个汉字、且不是纯"基金/存钱"这种残词也行——
        // 太短宁可用默认名，名字是给用户自己看的标签
        // 「存 3 万旅行基金」剥离触发词后开头残留「存」（触发的"存"和名字连在一起）——剥掉引导字头
        //
        // 只剥「存/攒」不够：请求语气词（「帮我建个目标」→ 会留下「帮我建个」）
        // 与量词残留（「存一笔钱」→ 「一」被数字规则剥掉，剩「笔钱」）也会变成垃圾名。
        // 按**长度优先**反复剥，剥完仍是空就用默认名。
        var trimmed = cleaned
        for prefix in goalNameLeadingFillers {
            while trimmed.hasPrefix(prefix), trimmed.count > prefix.count {
                trimmed = String(trimmed.dropFirst(prefix.count))
            }
        }
        let letters = trimmed.filter { $0.isLetter }
        guard letters.count >= 2 else { return nil }
        return trimmed
    }

    /// 目标名提取时要剥掉的**非名字前缀**（长的在前，按前缀反复剥）。
    ///
    /// 这些词是用户说话时的请求语气或量词，不是名字的一部分。
    /// 剥完如果没剩东西，`goalName` 返回 nil、调用方用默认名——
    /// 「帮我建个目标」宁可叫「储蓄目标」，也不该叫「帮我建个」。
    static let goalNameLeadingFillers: [String] = [
        "帮我", "麻烦", "给我", "一下",
        "建个", "搞个", "弄个", "开个", "立个", "设个", "存个", "攒个", "存下", "存起来",
        "建", "开", "立", "设", "存", "攒", "想", "要", "为", "给", "来",
        "一点", "一些", "一笔", "一笔钱", "点", "些", "笔",
    ]

    /// 转账的"隐含对方"：说法本身已经指明钱挪到哪个账户，不必再问用户。
    /// 顺序即优先级（更长的短语先匹配：「还信用卡」优先于「信用卡」）。
    static let transferDestinationSpecs: [(phrase: String, accountName: String, accountType: AccountType)] = [
        ("还信用卡", "信用卡", .creditCard),
        ("信用卡还款", "信用卡", .creditCard),
        ("还花呗", "花呗", .creditCard),
        ("还白条", "白条", .creditCard),
        ("取现", "现金", .cash),
        ("取钱", "现金", .cash),
        ("存现金", "储蓄卡", .bank),
        ("存钱", "储蓄卡", .bank),
    ]

    /// 周期性标记（不是日期，进 note）。
    static let recurringPattern = "每月|每个月|每周|每个星期|每年|按月"

    // MARK: - 币种

    static let currencyWords: [(suffix: String, code: String)] = [
        ("美元", "USD"), ("美金", "USD"), ("日元", "JPY"), ("日圆", "JPY"), ("円", "JPY"),
        ("港币", "HKD"), ("港元", "HKD"), ("欧元", "EUR"), ("英镑", "GBP"), ("韩元", "KRW"),
        ("块钱", "CNY"), ("块", "CNY"), ("元", "CNY"),
    ]

    // MARK: - 账户线索

    static let accountPattern = "(?:用|从|刷|通过)\\s*([一-龥a-zA-Z]{1,6}?)卡"
    static let walletPattern = "(微信|支付宝|花呗|现金)(?:支付|付)"

    // MARK: - AA 分摊

    static func detectAA(_ text: String) -> Bool {
        text.uppercased().contains("AA") || text.contains("平摊") || text.contains("分摊")
    }

    // MARK: - 分类兜底

    /// 与 `CategoryFallback.name` 同一处来源（别在这里再写一个字面量）。
    static let fallbackCategory = CategoryFallback.name
}


/// 首页输入条下方展示的**示例句子**。
///
/// 放在 NL 层而不是 UI 层，是因为它是一句"产品承诺"：**显示的每一句都必须真能记成账**
/// （与 AskSuggestions 的"提出的建议都要能落到意图上"同一条纪律）。
/// 放在这里，`RecordExamplesTests` 就能拿真实解析器逐句验证金额与分类。
public enum RecordExamples {
    /// 短示例（输入条下方一行）。刻意覆盖三种最常见的记法：日期缺省、交通、收入。
    public static var short: [String] { ["咖啡 35", "打车 26", "工资 18000"] }
}

/// 从**用户自己那句话**里取出金额（minor units）——用于给 LLM 补全的金额设一道"证据门槛"。
///
/// 为什么必须有：本地规则解析不出金额时（如「星巴克」），LLM 可以补一个数。
/// 但 LLM **可能编一个数**，而这条路径此前只校验了 `> 0`，随后就进草稿、可被确认入账——
/// 这是全项目唯一没有数字证据校驗的 LLM→金额通道，与 INV-02「LLM 不产生金融 Truth」冲突。
///
/// 判据刻意**简单且可解释**：用户句子里出现过的阿拉伯数字才算证据。
///   · 「咖啡 35」→ 3500 分 → 云端说 3500 可信，说 999 拒绝
///   · 「星巴克」  → 没有任何数字 → 云端金额一律拒绝（宁可留空让用户填）
/// 数字之外的单位/中文数词（「三十五块」）暂不在此识别：本地规则引擎负责那一类，
/// 走到 LLM 补全时若本地连数都没认出来，就不该凭一个模型输出把钱写进账本。
///
/// 放在 NL 层（Finance）而不是 Product：Finance 不能反向依赖 Product（INV-20），
/// 而"用户说了多少钱"属于领域语言理解，本来就在这一层。
public enum InputAmountEvidence {
    /// 句子里出现的所有数字金额（minor units，去重、升序）。
    public static func amountsMinor(in rawInput: String) -> [Int64] {
        var cleaned = rawInput.replacingOccurrences(of: ",", with: "")
        // 先剔除日期/时间片段：否则「2026/09/22 咖啡」会把 2026、09、22 都当成"用户说过的金额"，
        // 于是模型报 ¥22 或 ¥20.26 都能过关——日期不是金额主张。
        cleaned = Self.strippingDateLikeFragments(cleaned)
        var found: Set<Int64> = []
        for token in numericTokens(in: cleaned) {
            guard let value = Double(token), value.isFinite, value > 0, value <= 1e12 else { continue }
            // 口径统一到 `YuanConversion`（元 → 分的唯一实现）
            if let minor = YuanConversion.minorUnits(fromYuan: value) { found.insert(minor) }
        }
        return found.sorted()
    }

    static func strippingDateLikeFragments(_ text: String) -> String {
        var result = text
        for pattern in [
            // 带年月日的关系最明确：2026-09-22 / 2026/9/22 / 2026年9月22日 / 09-22 / 9/22
            "\\d{4}[-/.年]\\d{1,2}[-/.月]\\d{1,2}日?",
            "\\d{1,2}[-/]\\d{1,2}",              // 必须是斜杠或短横：点号会误伤 26.5（金额）
            "\\d{1,2}:\\d{2}(?::\\d{2})?",       // 19:46、19:46:47
        ] {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return result
    }

    /// `minor` 是否在用户原话里出现过（= 它是有据可依的，而不是模型凭空给的）。
    public static func admits(minor: Int64, in rawInput: String) -> Bool {
        guard minor > 0 else { return false }
        return amountsMinor(in: rawInput).contains(minor)
    }

    /// 抽取数字片段。与 Product 层的票据解析**故意不复用**同一份实现：
    /// 那边面向 OCR 版面（要去日期/门牌/工号），这边面向用户口语句子，规则本来就不同；
    /// 复用的代价是两边都要迁就对方，反而更容易出错。
    static func numericTokens(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "(?<![\\d.])[0-9]+(?:\\.[0-9]+)?") else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range])
        }
    }
}
