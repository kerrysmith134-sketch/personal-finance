import Foundation
import YuzhangDomain

// 中文自然语言记账·本地规则引擎（docs/04 §3，PRD §10.1 冻结管道的第一段）。
// 覆盖常见表达（目标 80%+），置信度 < 0.7 时由管线决定是否调用云端 LLM 补全。
// 全部确定性：同样输入 + 同样 referenceDate 永远得到同样输出（INV-17）。

public struct NLParserConfig: Sendable {
    /// 未标明币种时的默认币种（中国区优先；管线会再按账户币种覆盖）。
    public var defaultCurrency: CurrencyCode
    public var cloudThreshold: Double
    /// **用户纠正学到的「词 → 分类」**（来自 `learned_category_keywords` 表）。
    ///
    /// 语义边界（很重要，别搞反）：它是**兜底**，不是**优先**。
    /// 只有在内置词典（具体内容分类 + 泛化口径）**全都没命中**时才看它。
    /// 理由：内置词典是"通用语言知识"，用户学到的词是"个人偏好"；
    /// 若让个人偏好抢在通用知识前面，「单车」被误学过一次就会永久污染所有单车交易。
    /// 而"用户上次亲手把这个词归到某类"恰恰是词典没覆盖时的最佳证据。
    public var learnedCategoryKeywords: [(category: String, keyword: String)]

    public init(
        defaultCurrency: CurrencyCode = .cny, cloudThreshold: Double = 0.7,
        learnedCategoryKeywords: [(category: String, keyword: String)] = []
    ) {
        self.defaultCurrency = defaultCurrency
        self.cloudThreshold = cloudThreshold
        self.learnedCategoryKeywords = learnedCategoryKeywords
    }

    public static let standard = NLParserConfig()

    /// 便利构造：只换学到的词，其余沿用标准配置。
    public func withLearned(_ learned: [(category: String, keyword: String)]) -> NLParserConfig {
        var copy = self
        copy.learnedCategoryKeywords = learned
        return copy
    }
}

public struct ParsedRecord: Sendable {
    public let extraction: TransactionExtraction
    /// 置信度低于阈值，建议云端 LLM 补全（用户开启云端时）。
    public let needsCloudCompletion: Bool
    /// 残余文本（剔除金额/时间/类型后的首个名词段），供调试与 Golden Case。
    public let residualText: String
    /// 分类若来自**用户学到的词**，这里记下是哪个词。
    ///
    /// 为什么要传出来：用户推翻这个分类时，我们才知道"**是哪个学到的东西错了**"。
    /// 只记"分类被改了"是不够的——那答不出"要不要把这条学习收窄"。
    public let matchedLearnedKeyword: String?
}

public enum ChineseRuleParser {
    // MARK: - Regex 工具

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range)
    }

    private static func substring(_ text: String, _ range: NSRange) -> String? {
        Range(range, in: text).map { String(text[$0]) }
    }

    // MARK: - 入口

    /// 规则置信度的**加法权重表**（备忘录第 9 项标定入口）。
    ///
    /// 此前这 9 个数字散在 `parse()` 的 `+=` 里——想标定就得在解析器里捉迷藏，
    /// 而且没有任何数据支撑（标定需要"按置信度分桶的用户修改率"，见
    /// `FieldChange.confidence` 的落盘）。抽成 policy 后：
    ///   · 标定 = 改这里的字段（未来可做成配置）；
    ///   · 默认值 = 历史行为（`ConfidenceCalibrationTests` 的 golden 钉着）；
    ///   · 改任何权重、加任何信号，golden 先红。
    public struct ParserConfidencePolicy: Sendable {
        public var base: Double = 0.4
        public var typeKeywordFound: Double = 0.2
        public var typeKeywordMissing: Double = 0.05
        public var amountFound: Double = 0.25
        public var recurringHint: Double = 0.05
        public var dateHint: Double = 0.05
        public var destinationHint: Double = 0.05
        public var accountHint: Double = 0.05
        public var merchantHint: Double = 0.1
        /// 置信度帽子：规则永远不要自称 100%（确定性引擎也会在脏输入上翻车）。
        public var cap: Double = 0.95

        public init() {}

        public static let standard = ParserConfidencePolicy()
    }

    public static func parse(
        _ rawInput: String,
        config: NLParserConfig = .standard,
        policy: ParserConfidencePolicy = .standard
    ) -> ParsedRecord {
        var text = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        // 口语逐字报数先规整（「1 2 3 4 5块」「一二三四五块」→「12345块」）。
        // 必须在中文数字展开**之前**：展开会把「一二三四五」截成「五」，
        // 于是 12345 元被读成 5 元（用户实测踩到）。
        text = Self.normalizeSpokenDigits(text)
        // 口语「1块5 / 3块8」→「1.5块 / 3.8块」（R1 TDD：高频口语金额）
        text = text.replacingOccurrences(
            of: "(\\d+(?:\\.\\d+)?)块([0-9])(?!分)",
            with: "$1.$2块",
            options: .regularExpression
        )
        // 中文数字金额（R2 TDD）：两千/三千五/五百 → 阿拉伯数字。
        // 仅转换包含十/百/千的 ≥2 字连续数字段，或「N万/N块/N元」前缀，避免误伤普通文本。
        // 守卫放宽为"任意 ≥2 字的连续中文数字"：原先要求「数字+十百千」，
        // 「十五号」这种"十"打头的写法匹配不到，于是日期解析不出（压力语料扫出的）。
        // 真正的转换条件在 expandChineseNumerals 内部（含单位且 ≥2 字），这里只负责"值不值得跑一遍"。
        if text.range(of: "[一二三四五六七八九十百千万两]{2,}|万", options: .regularExpression) != nil {
            text = Self.expandChineseNumerals(text)
        }
        // 「1万5」这类口语尾数：要在中文数字展开**之后**做（「1万五」会先变成「1万五」→ 这里补成 15000）
        text = Self.expandColloquialTenThousands(text)

        var notes: [String] = []
        var confidence = policy.base

        // 1. 交易类型（transfer > income > expense，PRD §6.2）
        let (type, typeKeywordFound, matchedTypeKeyword) = detectType(text)
        if typeKeywordFound { confidence += policy.typeKeywordFound } else { confidence += policy.typeKeywordMissing }
        if typeKeywordFound == false {
            notes.append("若为转账请修改")
        }
        if type == .income, text.contains("退款") { notes.append("退款") }

        // 2. 金额（数量词、日期、时间点一律排除）
        let amountCandidates = scanAmounts(text, defaultCurrency: config.defaultCurrency)
        let isAA = Knowledge.detectAA(text)
        var chosen: MoneyCandidate?
        if let last = amountCandidates.last {
            chosen = isAA ? last : (amountCandidates.first { $0.minorUnits > 0 } ?? last)
            confidence += policy.amountFound
        }
        if isAA {
            notes.append("AA分摊")
            // AA 后实付金额 = 最后一个数字（PRD 场景 B）
        }

        // 3. 周期性标记（不是日期）
        if let recurring = matches(Knowledge.recurringPattern, in: text).first,
           let matched = substring(text, recurring.range) {
            notes.append("周期性：\(matched)")
            confidence += policy.recurringHint
        }

        // 4. 时间词
        //
        // 取**最长命中**，而不是"第一个匹配上的模式"。原因：模式表里「这个月」排在
        // 「\d{1,2}[日号]」之前，遇到「这个月15号」会先命中「这个月」，
        // 把"15号"整段丢掉，日期就落成了今天（压力语料扫出来的）。
        // 位置相同时取更长者，语义上永远更具体。
        var dateExpression: String?
        var best: (text: String, range: NSRange)?
        for pattern in Knowledge.timePatterns {
            for match in matches(pattern, in: text) {
                guard let matched = substring(text, match.range) else { continue }
                if let current = best {
                    if match.range.location < current.range.location
                        || (match.range.location == current.range.location && matched.count > current.text.count) {
                        best = (matched, match.range)
                    }
                } else {
                    best = (matched, match.range)
                }
            }
        }
        if let best {
            dateExpression = best.text
            confidence += policy.dateHint
        }

        // 4.5 转账对方线索（「给妈妈转了 2000」→ 妈妈；「转给房东 3500」→ 房东）
        var destinationHint: String?
        if type == .transfer {
            let destPattern = "(?:转给|打给|给)([一-龥a-zA-Z]{1,8}?)(?:转了|转账|转帐|打了|付了|，|,|。|\\s|\\d|$)"
            if let match = matches(destPattern, in: text).first,
               let group = substring(text, match.range(at: 1)), !group.isEmpty {
                destinationHint = group
                confidence += policy.destinationHint
            }
        }

        // 5. 账户线索
        var accountHint: String?
        if let hint = matches(Knowledge.accountPattern, in: text).first,
           let group = substring(text, hint.range(at: 1)) {
            accountHint = group
            confidence += policy.accountHint
        } else if let wallet = matches(Knowledge.walletPattern, in: text).first,
                  let group = substring(text, wallet.range(at: 1)) {
            accountHint = group
            confidence += policy.accountHint
        }

        // 6. 商户（M1 词典 > 活动型 > M2 动宾 > M3 残余名词段 > 类型名词兜底）
        let (merchant, residual) = extractMerchant(text: text, type: type, matchedTypeKeyword: matchedTypeKeyword)
        if merchant != nil { confidence += policy.merchantHint }

        // 7. 分类关键词（内容优先于内置商户默认；学习映射在管线层解析）
        var categoryHint: String?
        // 收入走独立口径（工资/奖金/红包…），不与支出分类互相污染
        if type == .income || type == .refund {
            // **报销到账不套收入分类**：它是冲抵垫款，不是一笔收入。
            // 旧实现会把「报销到账」归进「报销」这个**收入**分类，正是本轮修掉的错误口径。
            // 普通退款（收到退款 50）保持原行为——它确实常被当成一笔收入性入账。
            if type == .refund, Knowledge.isReimbursementArrival(text) || ReimbursementContext.mentions(text) {
                categoryHint = nil
            } else {
                let lower = text.lowercased()
                for (category, keywords) in Knowledge.incomeCategoryKeywords
                where keywords.contains(where: { lower.contains($0.lowercased()) }) {
                    categoryHint = category
                    break
                }
                if categoryHint == nil { categoryHint = Knowledge.fallbackIncomeCategory }
            }
        }
        // 社交语境优先：请客/招待/随礼/份子 是「关系」这件事，不是吃了什么。
        // 用户实测：「请朋友吃饭 300」被判成餐饮、「请同事喝咖啡」被判成咖啡饮品——
        // 一顿饭的**场合**比食材/饮品更能说明这笔钱花在什么关系上。
        if categoryHint == nil, let social = Self.socialContextCategory(in: text) {
            categoryHint = social
        }
        if categoryHint == nil {
            // 两轮匹配（此前按列表顺序取第一个命中，「健身卡年费」会被排在前面的「订阅/年费」抢走）：
            //   第一轮只看具体内容分类（数码/运动/教育…），第二轮才看泛化口径（订阅/购物/人情/日用）
            //   同一轮内取最长命中——更长 = 更具体（「充电器」比「线」可信）
            let patternCategories: Set<String> = ["订阅", "购物", "人情", "日用"]
            let lower = text.lowercased()
            func bestMatch(onlyConcrete: Bool) -> String? {
                var best: (category: String, length: Int)?
                for (category, keywords) in Knowledge.categoryKeywords {
                    if onlyConcrete && patternCategories.contains(category) { continue }
                    for keyword in keywords {
                        let keywordText = keyword.lowercased()
                        if lower.contains(keywordText), best == nil || keywordText.count > best!.length {
                            best = (category, keywordText.count)
                        }
                    }
                }
                return best?.category
            }
            categoryHint = bestMatch(onlyConcrete: true) ?? bestMatch(onlyConcrete: false)
        }
        // 内置词典全没命中 → 才看**用户纠正学到的词**（兜底，不抢判定，理由见 NLParserConfig）。
        // 同一轮内取最长命中：「共享单车」比「单车」更具体，谁长信谁。
        var matchedLearnedKeyword: String?
        if categoryHint == nil, !config.learnedCategoryKeywords.isEmpty {
            let lower = text.lowercased()
            var best: (category: String, keyword: String, length: Int)?
            for entry in config.learnedCategoryKeywords {
                let keywordText = entry.keyword.lowercased()
                guard !keywordText.isEmpty, lower.contains(keywordText) else { continue }
                if best == nil || keywordText.count > best!.length {
                    best = (entry.category, entry.keyword, keywordText.count)
                }
            }
            categoryHint = best?.category
            matchedLearnedKeyword = best?.keyword
        }
        if categoryHint == nil, let merchant {
            let normalized = MerchantNormalizer.normalize(merchant)
            for (builtin, category) in Knowledge.builtinMerchantCategories where normalized.contains(builtin) {
                categoryHint = category
                break
            }
        }

        confidence = min(confidence, policy.cap)

        let extraction = TransactionExtraction(
            amount: chosen,
            dateExpression: dateExpression,
            merchant: merchant,
            category: categoryHint,
            accountHint: accountHint,
            destinationHint: destinationHint,
            type: type,
            note: notes.isEmpty ? nil : notes.joined(separator: "；"),
            confidence: FieldConfidence(confidence)
        )

        return ParsedRecord(
            extraction: extraction,
            needsCloudCompletion: confidence < config.cloudThreshold,
            residualText: residual,
            matchedLearnedKeyword: matchedLearnedKeyword
        )
    }

    // MARK: - 类型识别

    private static func detectType(_ text: String) -> (TransactionType, Bool, String?) {
        for keyword in Knowledge.transferKeywords where text.contains(keyword) { return (.transfer, true, keyword) }
        // **报销要看语境**，不能只看"含报销两个字"——
        // 否则「买显示器 2000 要报销」会被判成 refund，变成一笔**负支出**（实测踩到）。
        // 判定交给 `ReimbursementContext.arrivalOrIntent`（到账 / 垫钱 / 只说报销按到账）。
        if ReimbursementContext.mentions(text),
           ReimbursementContext.arrivalOrIntent(text) == .arrival {
            return (.refund, true, "报销到账")
        }
        // 英文（i18n 起步）：拉丁关键词按小写比较（"Coffee $5" 也要认出 coffee）
        let loweredForLatin = text.lowercased()
        for keyword in Knowledge.incomeKeywords
        where text.contains(keyword) || loweredForLatin.contains(keyword.lowercased()) {
            return (.income, true, keyword)
        }
        // **结构性问题**：收入分类表（incomeCategoryKeywords）里已经有「月薪/薪水/年终奖/提成/压岁钱」，
        // 但类型判定只看 incomeKeywords 那张表，两张表互不相通——于是「月薪2万」被判成支出、
        // 而分类器又认得它是工资。这类"两张表必须一致"的地方，让类型判定直接复用分类表，
        // 以后往分类表加词就自动生效，不会再漏。
        //
        // ⚠️ 但「报销」必须**排除**在外：它还在收入分类表里（历史数据可能已归到那个分类），
        // 若在这里被当成收入，刚判好的 refund 会被覆盖回去——那正是上一版的错误。
        for (_, keywords) in Knowledge.incomeCategoryKeywords {
            for keyword in keywords where text.contains(keyword) {
                guard !Knowledge.reimbursementKeywords.contains(keyword) else { continue }
                return (.income, true, keyword)
            }
        }
        for keyword in Knowledge.expenseKeywords
        where text.contains(keyword) || loweredForLatin.contains(keyword.lowercased()) {
            return (.expense, true, keyword)
        }
        return (.expense, false, nil) // PRD §6.2：无法判断默认支出
    }

    // MARK: - 金额扫描

    /// 「1万5」「3万2」这类口语：万后面跟一位数表示"千"（1万5 = 15000）。
    /// 不处理的话通用扫描只会读到「1万」=10000，少掉尾数。
    /// 有意识地不处理「1万5千」这种叠写（口语输入里罕见，且规则一多容易互相打架）。
    static func expandColloquialTenThousands(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(
            // 尾数后面**不能跟单位/量词**：`贷款 20 万 5 年` 里的 5 属于"年"，
            // 不是"20万5千"的尾数（贪婪匹配会把本金算成 20.5 万——真实回归）。
            // 「块/元」不算排除项，因为"1万5块"恰恰是常见的口语说法。
            // 排除判断要**跳过空格**：`20 万 5 年` 里紧跟 5 的是空格，
            // 只看紧邻字符会漏判（真实回归：本金被算成 20.5 万，债务解析直接失败）。
            // 空格必须写在 lookahead **内部**：写在外面会被正则回溯掉
            // （`\s*` 回溯成"不吃空格"，lookahead 看到的就是空格本身、不在排除集里 → 命中）。
            // 这个坑我按"看起来对"的写法改了两次都没生效，最后用探针把中间结果打出来才定位到。
            pattern: "(\\d+)\\s*万\\s*([1-9一二三四五六七八九])"
                   + "(?!\\s*[0-9一二三四五六七八九十百千万年月日个点条张件位次杯瓶盒份碗盘套本台部斤克升米双只])"
        ) else { return input }
        let nsInput = input as NSString
        var out = ""
        var location = 0
        let digits: [Character: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
                                        "六": 6, "七": 7, "八": 8, "九": 9]
        while location < nsInput.length {
            let searchRange = NSRange(location: location, length: nsInput.length - location)
            guard let match = regex.firstMatch(in: input, range: searchRange) else {
                out += nsInput.substring(from: location)
                break
            }
            if match.range.location > location {
                out += nsInput.substring(with: NSRange(location: location, length: match.range.location - location))
            }
            let head = Int(nsInput.substring(with: match.range(at: 1))) ?? 0
            let tailText = nsInput.substring(with: match.range(at: 2))
            let tail = Int(tailText) ?? tailText.first.flatMap { digits[$0] } ?? 0
            out += String(head * 10_000 + tail * 1_000)
            location = match.range.location + match.range.length
        }
        return out
    }

    /// 口语逐字报数：「1 2 3 4 5块」「一 二 三 四 五块」「幺三五块」。
    /// 语音转写与方言习惯里非常常见（用户实测：`1 2 3 4 5块` 只读成 ¥1、`一二三四五块` 只读成 ¥5）。
    /// 做法：只把**紧邻块/元/毛/钱**的逐字数字串**规整成阿拉伯数字**，其余文本一字不动，
    /// 之后走既有金额解析——中文数字展开（「一万二千三百四十五块」含单位，天然不匹配）不受影响。
    /// 逐字串至少两位（「两块」是正常说法，不动）；支持 幺=1、两=2、零=0。
    static func normalizeSpokenDigits(_ text: String) -> String {
        var result = text
        let chineseMap: [Character: String] = [
            "零": "0", "幺": "1", "一": "1", "二": "2", "两": "2", "三": "3", "四": "4",
            "五": "5", "六": "6", "七": "7", "八": "8", "九": "9",
        ]
        let chineseSet = String(chineseMap.keys)
        // 中文逐字（先做：避免被阿拉伯规则误伤）
        let chinesePattern = "([\(chineseSet)])(?:[\\s,，、。]*([\(chineseSet)])){1,7}(?=[\\s]*[块元毛钱])"
        if let regex = try? NSRegularExpression(pattern: chinesePattern) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                let joined = result[range].compactMap { chineseMap[$0] }.joined()
                result.replaceSubrange(range, with: joined)
            }
        }
        // 单个中文数字直接跟块/元：「五块」「十块」「两块」也是高频口语。
        // 十=10 单独给值（它不是逐字位，是单位；但单字+币种时就是金额本身）。
        let singlePattern = "([\(chineseSet)]|十)(?=[\\s]*[块元毛钱])"
        if let regex = try? NSRegularExpression(pattern: singlePattern) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                // 前邻还是数字 → 这是复合数字（「四十五」的「五」），交给中文数字展开，别拆
                if range.lowerBound > result.startIndex {
                    let previous = result[result.index(before: range.lowerBound)]
                    if chineseMap[previous] != nil || "十百千万零".contains(previous) { continue }
                }
                guard let char = result[range].first,
                      let digit = char == "十" ? "10" : chineseMap[char] else { continue }
                result.replaceSubrange(range, with: digit)
            }
        }
        // 阿拉伯逐字（数字间可夹空格/逗号/顿号）
        let arabicPattern = "(?<![A-Za-z0-9])(\\d)(?:[\\s,，、。]*([0-9])){1,7}(?=[\\s]*[块元毛钱])"
        if let regex = try? NSRegularExpression(pattern: arabicPattern) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                let joined = result[range].filter { $0.isNumber }
                result.replaceSubrange(range, with: joined)
            }
        }
        return result
    }

    /// 社交语境的分类（关系/人情）。命中即优先于具体品类的分类。
    static func socialContextCategory(in text: String) -> String? {
        // 刻意**不含**「聚餐 / AA / 和同事吃」：一起吃饭 ≠ 请客（NL-003 黄金语料钉着：
        // 「和同事吃火锅…AA」仍是餐饮）。判据是「请/招待/礼」这层**关系动作**。
        let markers = ["请客", "招待", "随礼", "份子", "送礼", "请朋友", "请同事",
                       "请同学", "请客户", "请领导", "请人"]
        guard markers.contains(where: { text.contains($0) }) else { return nil }
        return "人情"
    }

    private static func scanAmounts(_ text: String, defaultCurrency: CurrencyCode) -> [MoneyCandidate] {
        let text = normalizeSpokenDigits(text)
        // 数字 + 可选小数 + 可选「万」+ 可选币种后缀；符号前缀单独处理
        let pattern =
            "(?:[¥￥]|RMB)\\s*((?:\\d{1,3}(?:,\\d{3})+|\\d+)(?:\\.\\d+)?)"          // ¥35
        + "|(?:[$＄])\\s*((?:\\d{1,3}(?:,\\d{3})+|\\d+)(?:\\.\\d+)?)"                // $35
        // 裸数字要求两侧都不是拉丁字母：否则 PS5/iPhone15/4K 里的 5/15/4 会被当成 ¥5/¥15/¥4
        // lookahead 必须同时排除数字：只排字母时 "10th" 会把 \\d+ 回溯成 "1"（后随字符是数字 0，
        // 不是字母 → 通过），于是 ¥3500 的房租被读成 ¥1（英文序数日语料抓到）。
        + "|(?<![A-Za-z])((?:\\d{1,3}(?:,\\d{3})+|\\d+)(?:\\.\\d+)?)(?![A-Za-z0-9])\\s*(万)?\\s*(美元|美金|日元|日圆|円|港币|港元|欧元|英镑|韩元|块钱|块|元)?" // 35 / 35美元 / 2万

        var results: [MoneyCandidate] = []
        for match in matches(pattern, in: text) {
            // 0 元不是有效金额候选（PRD：amount > 0）
            func isZero(_ group: String?) -> Bool {
                guard let g = group, let d = Double(g.replacingOccurrences(of: ",", with: "")) else { return false }
                return d == 0
            }
            if isZero(substring(text, match.range(at: 1))) || isZero(substring(text, match.range(at: 2)))
                || isZero(substring(text, match.range(at: 3))) { continue }
            // 符号前缀形式
            if let g1 = substring(text, match.range(at: 1)) {
                if let candidate = makeCandidate(g1, multiplier: 1, currency: "CNY", defaultCurrency: defaultCurrency) {
                    results.append(candidate)
                }
                continue
            }
            if let g2 = substring(text, match.range(at: 2)) {
                if let candidate = makeCandidate(g2, multiplier: 1, currency: "USD", defaultCurrency: defaultCurrency) {
                    results.append(candidate)
                }
                continue
            }
            guard let numberText = substring(text, match.range(at: 3)) else { continue }

            // 排除：日期（10月12日 / 8号）、数量词（两张/3杯）、时间点（3点）
            let after = Range(match.range, in: text).map { String(text[$0.upperBound...]) } ?? ""
            let trimmedAfter = after.drop { $0 == " " }
            if let first = trimmedAfter.first {
                // 「月日号点时分秒」= 日期/时间；「年」= 期限（30 年不是 ¥30）；
                // 「%」= 利率（4.1% 不是 ¥4.1）——都是真实语料里踩出来的
                if "月日号点时分秒年".contains(first) { continue }
                if first == "%" || first == "％" { continue }
                if let unitRegex = try? NSRegularExpression(pattern: "^(张|个|只|次|杯|瓶|盒|份|碗|盘|件|套|本|台|部|斤|克|升|米|双|条)"),
                   unitRegex.firstMatch(in: String(trimmedAfter), range: NSRange(String(trimmedAfter).startIndex..., in: String(trimmedAfter))) != nil {
                    continue
                }
            }
            // 数字本身是数量词的一部分（两张 → 数字 两 不是 \d，跳过；12张 → 12 已被上面排除）

            let multiplier: Decimal = substring(text, match.range(at: 4)) != nil ? 10_000 : 1
            let currencyWord = substring(text, match.range(at: 5))
            var currencyCode = defaultCurrency.rawValue
            if let word = currencyWord,
               let found = Knowledge.currencyWords.first(where: { $0.suffix == word }) {
                currencyCode = found.code
            } else if currencyWord == nil {
                currencyCode = defaultCurrency.rawValue
            }
            if let candidate = makeCandidate(numberText, multiplier: multiplier, currency: currencyCode, defaultCurrency: defaultCurrency) {
                results.append(candidate)
            }
        }
        return results
    }

    /// 中文数字求值（支持到万）：三千五=3500、三十二=32、两万=20000。
    static func chineseNumeralValue(_ s: Substring) -> Int? {
        var result = 0
        var current = 0
        var lastUnit = 1
        for ch in s {
            switch ch {
            case "零": continue
            case "一": current = 1
            case "二", "两": current = 2
            case "三": current = 3
            case "四": current = 4
            case "五": current = 5
            case "六": current = 6
            case "七": current = 7
            case "八": current = 8
            case "九": current = 9
            case "十": result += (current == 0 ? 1 : current) * 10; current = 0; lastUnit = 10
            case "百": result += (current == 0 ? 1 : current) * 100; current = 0; lastUnit = 100
            case "千": result += (current == 0 ? 1 : current) * 1000; current = 0; lastUnit = 1000
            case "万": result = (result + current) * 10000; current = 0; lastUnit = 10000
            default: return nil
            }
        }
        // 口语尾数：三千五 → 五×(1000/10)=500；三十二 → 二×(10/10)=2
        if current > 0 {
            result += current * (lastUnit >= 10 ? lastUnit / 10 : 1)
        }
        return result > 0 ? result : nil
    }

    static func expandChineseNumerals(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "[一二三四五六七八九十百千万两]+") else { return input }
        let nsInput = input as NSString
        var out = ""
        var location = 0
        // 用 UTF-16 偏移单调推进（R10 战役 2：Substring 索引混用曾导致死循环）
        while location < nsInput.length {
            let searchRange = NSRange(location: location, length: nsInput.length - location)
            guard let match = regex.firstMatch(in: input, range: searchRange) else {
                out += nsInput.substring(from: location)
                break
            }
            if match.range.location > location {
                out += nsInput.substring(with: NSRange(location: location, length: match.range.location - location))
            }
            let run = nsInput.substring(with: match.range)
            let afterLoc = match.range.location + match.range.length
            let after = afterLoc < nsInput.length ? String((input as NSString).substring(from: afterLoc).prefix(1)) : ""
            let followedByMoneyUnit = after == "万" || after == "块" || after == "元"
            // 注意必须含「万」：原先只查十/百/千，导致「一万二」「两万」这类
            // 整个词原样留下、扫描不到 → 金额为 nil（压力语料扫出来的）。
            let containsUnit = run.contains("十") || run.contains("百") || run.contains("千") || run.contains("万")
            if let value = chineseNumeralValue(run[...]), (containsUnit && run.count >= 2) || (followedByMoneyUnit && run.first != "十") {
                out += String(value)
                if after == "万" {
                    out += "万"
                    location = afterLoc + 1
                } else {
                    location = afterLoc
                }
            } else {
                out += run
                location = afterLoc
            }
        }
        return out
    }

    private static func makeCandidate(
        _ numberText: String,
        multiplier: Decimal,
        currency: String,
        defaultCurrency: CurrencyCode
    ) -> MoneyCandidate? {
        guard var value = Decimal(string: numberText.replacingOccurrences(of: ",", with: "")) else { return nil }
        value *= multiplier          // 万
        // **按币种的最小单位换算**（C-35）：日元/韩元没有小数位，一律 ×100 会放大 100 倍。
        // 与 CSV 导入路径（LedgerImporter.swift:149-156）同口径：`for _ in 0..<scale { scaled *= 10 }`。
        // 修前这里无条件 `value *= 100`——"12000 日元"会得到 1,200,000 minor（错 100 倍），
        // 且与导入路径（12,000 minor）矛盾。
        let code = CurrencyCode(rawValue: currency) ?? defaultCurrency
        let scale = code.minorUnitScale
        for _ in 0..<scale { value *= 10 }
        // Int64 溢出防护（R10 模糊测试发现：'99999999999999万' 直接 trap）——超界丢弃候选
        guard value <= Decimal(Int64.max), value >= 0 else { return nil }
        let rounded = NSDecimalNumber(decimal: value).rounding(accordingToBehavior:
            NSDecimalNumberHandler(roundingMode: .plain, scale: 0, raiseOnExactness: false, raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false))
        let minor = rounded.int64Value
        guard minor >= 0 else { return nil }
        return MoneyCandidate(minorUnits: minor, currency: code, confidence: FieldConfidence(0.9))
    }

    // MARK: - 商户提取

    private static func extractMerchant(
        text: String,
        type: TransactionType,
        matchedTypeKeyword: String?
    ) -> (String?, String) {
        let lower = text.lowercased()

        // M1：已知词典最长匹配
        for known in Knowledge.knownMerchants.sorted(by: { $0.count > $1.count }) {
            if lower.contains(known) {
                let display = known == "icloud" ? "iCloud" : (known == "uber" ? "Uber" : known)
                return (display, "")
            }
        }

        // M1.5：活动型商户（打车/加油/停车——动宾整体即商户）
        for activity in Knowledge.activityMerchants where text.contains(activity) {
            return (activity, "")
        }

        // M2：动宾结构 —— (吃|喝|买|点|叫|充)(了|值)?(个/一碗/数量/瓶)?(对象)
        let verbPattern = "(?:吃|喝|买|点|叫|充)(?:了|值)?(?:[个碗瓶件本杯只次盒份套部]|[一二三四五六七八九十两\\d]{1,3}(?:张|个|只|次|杯|瓶|盒|份|碗|盘|件|套|本|部|斤|克|升|米|双|条))?([一-龥a-zA-Z]{1,10}?)(?=花了|花费|用了|付了|支付|，|,|。|！|？|\\s|\\d|$|就|再|又)"
        if let match = matches(verbPattern, in: text).first,
           let object = substring(text, match.range(at: 1)), !object.isEmpty {
            return (object, "")
        }

        // M3：剔除金额/时间/类型词/账户线索后的残余名词段（取第一个非空段）
        var residual = text
        // 逐段拼接而不是写成一个超长 `+` 表达式：旧工具链（CI 的 Xcode 26.3 / Swift 6.3）
        // 对那个表达式报 "unable to type-check this expression in reasonable time"。
        var scrubPatterns: [String] = [Knowledge.quantityPattern]
        scrubPatterns.append(contentsOf: Knowledge.timePatterns)
        scrubPatterns.append(contentsOf: Knowledge.transferKeywords)
        scrubPatterns.append(contentsOf: Knowledge.incomeKeywords)
        scrubPatterns.append(contentsOf: Knowledge.expenseKeywords)
        scrubPatterns.append(contentsOf: Knowledge.activityMerchants)
        scrubPatterns.append(Knowledge.accountPattern)
        scrubPatterns.append(Knowledge.walletPattern)
        // 金额/币种残片（如 "¥35"、"12000 日元"）
        scrubPatterns.append("[¥￥$＄]?\\s*\\d+(?:\\.\\d+)?\\s*(?:万)?\\s*(?:美元|美金|日元|日圆|円|港币|港元|欧元|英镑|韩元|块钱|块|元)?")
        scrubPatterns.append(contentsOf: ["一笔", "AA", "平摊", "分摊"])
        for pattern in scrubPatterns {
            residual = residual.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        let trimSet = CharacterSet(charactersIn: "和跟与在到给就也都很有的")
        for run in matches("[一-龥a-zA-Z]{1,12}", in: residual) {
            if let runText = substring(residual, run.range) {
                let cleaned = runText.trimmingCharacters(in: trimSet)
                if !cleaned.isEmpty {
                    return (cleaned, residual)
                }
            }
        }

        // 兜底：收入语义优先用工资产词（「工资到账」「收到红包」），再退到类型名词
        for fallback in Knowledge.incomeMerchantFallback where text.contains(fallback) {
            return (fallback, residual)
        }
        if let keyword = matchedTypeKeyword {
            return (keyword, residual)
        }
        switch type {
        case .income: return ("收入", residual)
        case .transfer: return ("转账", residual)
        case .refund: return ("退款", residual)
        case .expense: return ("消费", residual)
        case .adjustment: return ("余额校准", residual)
        }
    }

    // MARK: - 一句话记多笔（分段）

    /// 把一句话拆成多笔候选段。
    ///
    /// 只有当**至少两段各含一个金额**时才算多笔（"午饭 30，晚饭 55"）；
    /// 否则原样返回单段——"给张三和李四 100" 只有一个金额，绝不能拆。
    /// 金额判定用与正式解析同一套（`parse` 的 amount），所以 "iPhone15" 这类
    /// 字母相邻数字天然不算。
    public static func splitIntoEntrySegments(_ text: String) -> [String] {
        splitIntoEntrySegmentsReporting(text).segments
    }

    /// 切分并**保留"没能成笔的段"**（B-01）：
    /// 修前这里直接把没金额的段 `filter` 掉，调用方连"少了一句"都不知道。
    /// 返回 `dropped` 的段必须被上游报告给用户（"这几句没读出金额"）。
    public static func splitIntoEntrySegmentsReporting(
        _ text: String
    ) -> (segments: [String], dropped: [String]) {
        let delimiters = CharacterSet(charactersIn: "，,；;、")
        var raw = text.components(separatedBy: delimiters)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // 「还有 / 以及」也常见于口语罗列（"咖啡 20 还有蛋糕 18"）。
        // 刻意**不拆「和」**：商户名里的「和」（西和县）误拆的代价高于收益。
        if raw.count < 2 {
            raw = text.replacingOccurrences(of: "还有", with: "，")
                      .replacingOccurrences(of: "以及", with: "，")
                      .components(separatedBy: "，")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        guard raw.count >= 2 else { return ([text], []) }
        let withAmount = raw.filter { parse($0).extraction.amount != nil }
        guard withAmount.count >= 2 else { return ([text], []) }
        // 没有金额的段（罗列时的引导词，如 "买了"）不成笔，但**必须被报告**
        let dropped = raw.filter { parse($0).extraction.amount == nil }
        return (withAmount, dropped)
    }
}
