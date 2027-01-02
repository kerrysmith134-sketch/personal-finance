import SwiftUI
import YuzhangDomain
import YuzhangFinance
import YuzhangProduct
import YuzhangShared

/// 「语账怎么学会的」——自学习/自进化的**自述**。
///
/// 用户把这个系统的核心定成"自学习、自进化"：
/// *"LLM 就像一个传感器，拿到数据，进行推理获得洞见，然后不断进化。"*
///
/// 这个页面的职责是**让进化可见、可审、可撤**。三条原则：
///   1. **每条结论都要能追到证据**（样本量 + 出错次数 + 反例数都摆出来）；
///   2. **不许吹**：没验证出效果就说"还在看"，不写成"已提升"；
///   3. **改坏了要显眼**：变差的那条用警告色置顶，并给"撤回"。
///
/// 第 2、3 条是"可靠"的全部含义——一个会自我改进的系统，如果只会报喜，
/// 用户唯一的选择就是不再信任它。
struct SelfEvolutionScreen: View {
    @Environment(AppModel.self) private var model
    @State private var report: SelfEvolutionReport?
    @State private var loading = true

    var body: some View {
        List {
            if loading {
                ProgressView().frame(minHeight: 44)
            } else if let report {
                // **样本数据必须显眼标注**：否则用户会把合成的洞见当成真学到的。
                if model.learningDataIsSample {
                    Section {
                        Label("下面是 QA 样本数据，不是你的真实习惯", systemImage: YZGlyph.testtube2.symbol)
                            .font(YZTypography.meta).foregroundStyle(.orange)
                            .frame(minHeight: 44)
                    }
                }

                // **进料口诊断放在最前面**：在"攒数据"阶段，最该先确认的是
                // "观察确实在记、且记的不是垃圾"，而不是看结论。
                if let quality = model.learningDataQuality {
                    Section {
                        HStack {
                            Label("已观察", systemImage: YZGlyph.eye.symbol)
                            Spacer()
                            Text("\(quality.totalEvents) 次")
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                        .frame(minHeight: 44)
                        HStack {
                            Label("其中需要改的", systemImage: YZGlyph.pencil.symbol)
                            Spacer()
                            Text("\(quality.correctedEvents) 次")
                                .foregroundStyle(.secondary).monospacedDigit()
                        }
                        .frame(minHeight: 44)
                        if !quality.byModality.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(quality.byModality, id: \.modality) { entry in
                                    HStack {
                                        Text(entry.modality.title).font(YZTypography.meta)
                                        Spacer()
                                        Text("\(entry.corrected)/\(entry.total) 次要改")
                                            .font(YZTypography.meta)
                                            .foregroundStyle(.secondary).monospacedDigit()
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        Text(LearningDataQuality.guidance(for: quality))
                            .font(YZTypography.meta)
                            .foregroundStyle(quality.looksDisconnected ? Color.orange : Color.secondary)
                    } header: {
                        Label("我看到的（进料口）", systemImage: YZGlyph.eye.symbol)
                    } footer: {
                        Text("这里只展示**这次需要改**的观察，用来确认我有没有在正常工作。"
                             + "数据不出本机。")
                    }

                    if !quality.hypotheses.isEmpty {
                        Section {
                            ForEach(quality.hypotheses.prefix(5)) { hypothesis in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(hypothesis.statement).font(YZTypography.meta)
                                    Text(hypothesis.isReady
                                         ? "证据够了，可以下结论"
                                         : "再记 \(hypothesis.remaining) 笔类似情况就能判断（已 \(hypothesis.observations) 笔）")
                                        .font(YZTypography.micro).foregroundStyle(.tertiary)
                                }
                                .frame(minHeight: 44)
                            }
                        } header: {
                            Label("正在攒证据的猜测", systemImage: YZGlyph.hourglass.symbol)
                        } footer: {
                            Text("这些还**不算结论**——样本不够时我不会下判断。")
                        }
                    }
                }

                Section {
                    Text(report.headline)
                        .font(YZTypography.primary)
                        .frame(minHeight: 44)
                } header: {
                    Label("现在的状态", systemImage: YZGlyph.brain.symbol)
                }

                // **改坏了的必须置顶且显眼**（这是"允许出错但必须发现"的出口）
                if !report.regressions.isEmpty {
                    Section {
                        ForEach(report.regressions, id: \.insightID) { backtest in
                            VStack(alignment: .leading, spacing: 6) {
                                Label("改动反而变差了", systemImage: YZGlyph.exclamationmarkTriangleFill.symbol)
                                    .font(YZTypography.primary).foregroundStyle(.orange)
                                Text(rateChange(backtest))
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                                Button("撤回这次改动") {
                                    Task { await model.revertLearning(backtest.insightID) }
                                }
                                .frame(minHeight: 44)
                            }
                            .padding(.vertical, 4)
                        }
                    } header: {
                        Label("需要你决定", systemImage: YZGlyph.exclamationmarkTriangle.symbol)
                    } footer: {
                        Text("我改过的地方没起到作用。撤回后我会回到改动前的做法，并记住这类改动对你无效。")
                    }
                }

                if !report.backtests.isEmpty {
                    Section {
                        ForEach(report.backtests, id: \.insightID) { backtest in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(backtest.verdict.title).font(YZTypography.primary)
                                    Spacer()
                                    Text(rateChange(backtest))
                                        .font(YZTypography.meta).foregroundStyle(.secondary)
                                }
                                Text("样本：改动前 \(backtest.beforeObservations) 次，改动后 \(backtest.afterObservations) 次")
                                    .font(YZTypography.micro).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                        }
                    } header: {
                        Label("改过之后有没有用", systemImage: YZGlyph.checkmarkSeal.symbol)
                    } footer: {
                        Text("这是自我验证：我只在出错率确实降到目标以下时才算「有效」。")
                    }
                }

                Section {
                    if report.insights.isEmpty {
                        Text("还没有足够的样本。我会继续观察，不会急着下结论。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    } else {
                        ForEach(report.insights, id: \.id) { insight in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(insight.statement).font(YZTypography.primary)
                                // **证据必须摆出来**：只给结论的"AI 洞见"无法被审阅
                                Text(evidence(insight))
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                                if let proposal = insight.proposal {
                                    Text(proposalText(proposal))
                                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                                    // **诚实说明这条现在会不会生效**。
                                    // 不写清的话，用户采纳后看到"没看到改进"会以为白费了，
                                    // 而实际是"改行为的通道还没接线"。
                                    if !proposal.isWiredUp {
                                        Text(proposal.effectivenessNote)
                                            .font(YZTypography.micro).foregroundStyle(.tertiary)
                                    }
                                    Button(alreadyApplied(insight) ? "已采纳" : "采纳这个改动") {
                                        Task { await model.adoptLearning(insight) }
                                    }
                                    .frame(minHeight: 44)
                                    .disabled(alreadyApplied(insight))
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    Label("我发现你的习惯", systemImage: YZGlyph.lightbulb.symbol)
                } footer: {
                    Text("样本不足时我不会下结论。每条结论都带着样本量、出错次数与反例数——你可以自己判断该不该信。")
                }
            }
        }
        .navigationTitle("语账怎么学会的")
        .task { await reload() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { debugMenu }
        }
        .refreshable { await reload() }
    }

    /// QA 菜单：只在设置了 `yuzhang.debugSelfEvolutionSample` 时出现。
    ///
    /// 存在的理由：整套机制依赖**跨天积累**的真实行为，开发阶段拿不到。
    /// 没有它就只能"读代码相信它是对的"——那是最差的验证方式。
    /// 默认关闭，因为合成数据一旦混进真实学习就是自欺。
    @ViewBuilder
    private var debugMenu: some View {
        if DebugFlags.bool("yuzhang.debugSelfEvolutionSample") {
            Menu {
                Button("灌入 QA 样本") { Task { await model.loadLearningSample(); await reload() } }
                Button("清除全部学习记录", role: .destructive) {
                    Task { await model.clearLearningData(); await reload() }
                }
            } label: {
                Image(systemName: YZGlyph.testtube2.symbol)
            }
        }
    }

    private func reload() async {
        loading = true
        report = await model.selfEvolutionReport()
        loading = false
    }

    private func alreadyApplied(_ insight: Insight) -> Bool {
        model.appliedInsightIDs.contains(insight.id)
    }

    private func evidence(_ insight: Insight) -> String {
        "样本 \(insight.observations) 次 · 出问题 \(insight.occurrences) 次 · 反例 \(insight.counterexamples) 次"
            + " · 置信度 \(Int(insight.confidence * 100))%"
    }

    private func rateChange(_ backtest: BacktestResult) -> String {
        "出错率 \(percent(backtest.beforeRate)) → \(percent(backtest.afterRate))（目标 \(percent(backtest.target))）"
    }

    private func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private func proposalText(_ proposal: Insight.Proposal) -> String {
        switch proposal.action {
        case .inform:
            return "改动：只提示我注意"
        case .adjustCapture(let method):
            return "改动：用\(method)记账时多给一步确认"
        case .adjustRouting(let field, _):
            return "改动：\(InsightEngine.humanField(field))改由端侧模型先判（离线、免费、更快）"
        case .narrowLearnedMapping(let keyword):
            return "改动：收窄「\(keyword)」的自动归类（它被反复推翻）"
        case .proposeMemory(let key):
            return "改动：记入长期记忆（\(key)）"
        }
    }
}
