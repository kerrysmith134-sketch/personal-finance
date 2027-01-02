import SwiftUI
import YuzhangAI
import YuzhangDomain
import YuzhangFinance
import YuzhangProduct
import YuzhangShared

// 「我的」＝设置与身份。按**用户会问的问题**分区，而不是按代码模块堆。
//
// 重做原因（用户："我的页面里面特别杂乱…真正需要设置的需要可编辑"）：
//   1. 17 个区块 + 末尾 6 个互不相关的 DisclosureGroup 平铺，看不出层级；
//   2. 「关于」出现两次（一个 Section 一个折叠），「隐私」也出现两次
//      （政策链接 + 隐私折叠）→ 合并成一条入口「关于、隐私与条款」；
//   3. 「自主授权」只是一张只读档位表——而它决定的正是"App 能自己做什么"，
//      是最该可编辑的设置（且必须带安全上限，见 AutonomySettings）；
//   4. 「管理分类」只能左滑重命名/右滑删除，**不能新增**；
//   5. 账户不能改名（接口早就有，只是没接到界面）；
//   6. 「重复记账」的入口被嵌在 `if let profile = model.profile` 里——
//      数据不够时整个入口会**消失**（用户找不到设置，还以为功能没了）。

/// 版本号从构建产物读（而不是在界面里写死一个会与构建漂移的字符串）。
enum AppVersion {
    static var short: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—" }
    static var display: String { "\(short) (build \(build)) · 架构冻结 v1.0" }
}

/// 设置页的下一层。用 value-based 导航（而不是内联 destination）：
/// ① 目标页只写一次；② QA 能直接推入任一层（`yuzhang.debugMeRoute`），否则藏在层级里的页面截不到。
enum MeRoute: String, Hashable, CaseIterable {
    case profile, categories, learned, beneficiary, selfEvolution, firewall, autonomy, cloudAI, cloudOCR, airRuns, decisionTransparency, about, iconCatalog

    /// QA/截图：`yuzhang.debugMeRoute = autonomy` 启动即推入该设置子页。
    static var debugInitial: MeRoute? {
        guard let raw = DebugFlags.string("yuzhang.debugMeRoute") else { return nil }
        return MeRoute(rawValue: raw)
    }
}

struct MeScreen: View {
    @Environment(AppModel.self) private var model
    @State private var path = NavigationPath()
    @State private var newAccountName = ""
    /// 新账户币种（默认 CNY；外币账户支持海外消费场景）。
    @State private var newAccountCurrency: CurrencyCode = .cny
    @State private var renameAccountTarget: Account?
    @State private var renameAccountText = ""
    @State private var showExportShare = false
    @State private var showBillImporter = false
    @State private var showBackupImporter = false
    @State private var showBufferEditor = false
    @State private var bufferInput = ""
    @State private var showWipeConfirm = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            List {
                // Trust & Control Center（docs/47 §6）：我的 = 用户控制代理的控制中心。
                // 六组顺序由 Product 的 `TrustCenterLayout` 定义（纯值、有单测）：
                // 知道 → 能做 → 做过 → 可靠 → 账本 → 数据隐私。旧的设置项一个不少，只是重新归组。

                // ① 语账知道什么（What it knows）
                trustGroupHeader(.knows)
                profileSection
                categorySection
                learnedSection
                beneficiarySection
                selfEvolutionSection
                firewallSection
                educationSection

                // ② 它能做什么（What it can do）
                trustGroupHeader(.canDo)
                autonomySection
                autonomySuggestionsSection

                // ③ 它做过什么（What it did）：代理动作审计时间线。
                // 注意：`actionAuditSection` 此前写了却从未挂到界面上——用户只能看设置、
                // 看不到"代理到底做过什么"。这里补上（有记录才显示组头）。
                if !model.actionHistory.isEmpty {
                    trustGroupHeader(.did)
                    actionAuditSection
                }

                // ④ 它有多可靠（How reliable it is）
                trustGroupHeader(.reliable)
                trustPanelsSection
                aiRunsSection
                journeySection

                // ⑤ 账本与计划（Ledger & plans）
                trustGroupHeader(.ledger)
                accountsSection
                plansSection
                bufferSection
                billNegotiationSection

                // ⑥ 数据与隐私（Data & privacy）
                trustGroupHeader(.dataPrivacy)
                cloudAISection
                notificationSection
                dataSection
                subscriptionSection
                aboutSection
                dangerSection
            }
            .navigationDestination(for: MeRoute.self) { route in
                switch route {
                case .profile: ProfileScreen()
                case .categories: CategoryManagerScreen()
                case .learned: LearnedMappingsScreen()
                case .beneficiary: BeneficiaryScreen()
                case .selfEvolution: SelfEvolutionScreen()
                case .firewall: LearningFirewallScreen()
                case .autonomy: AutonomySettingsScreen()
                case .cloudAI: CloudAISettingsScreen()
                case .cloudOCR: CloudOCRSettingsScreen()
                case .airRuns: AIRunsScreen()
                case .decisionTransparency: DecisionTransparencyScreen()
                case .about: AboutPrivacyScreen()
                case .iconCatalog: YZIconCatalogPreview()
                }
            }
            .navigationTitle("我的")
            .task {
                // QA/截图：直接推到指定设置子页
                if let route = MeRoute.debugInitial { path.append(route) }
                // 导入记录（最近 5 次）：进入我的页时刷新一次
                await model.loadImportHistory()
            }
            .task {
                // QA/截图：滚到指定区块（我的页也很长）
                guard let target = DebugFlags.string("yuzhang.debugScrollTo"), !target.isEmpty else { return }
                try? await Task.sleep(for: .seconds(1.2))
                proxy.scrollTo(target, anchor: .top)
            }
            .sheet(isPresented: $showExportShare, onDismiss: { model.exportFileURL = nil }) {
                if let url = model.exportFileURL {
                    ShareSheet(items: [url])
                }
            }
            .fileImporter(isPresented: $showBillImporter, allowedContentTypes: [.commaSeparatedText, .plainText, .data]) { result in
                if case let .success(url) = result {
                    let secured = url.startAccessingSecurityScopedResource()
                    defer { if secured { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { model.importMessage = await model.importBillFile(data) }
                    }
                }
            }
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json, .data]) { result in
                if case let .success(url) = result {
                    let secured = url.startAccessingSecurityScopedResource()
                    defer { if secured { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { model.importMessage = await model.restoreBackupFile(data) }
                    }
                }
            }
            .alert("安全底线（元）", isPresented: $showBufferEditor) {
                TextField("例如 20000", text: $bufferInput)
                    .keyboardType(.numberPad)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    let yuan = Int64(bufferInput.trimmingCharacters(in: .whitespaces)) ?? 0
                    Task { await model.setCashBuffer(yuan: yuan > 0 ? yuan : nil) }
                }
            } message: {
                Text("留出这笔钱以外的部分才算「可放心使用」。清空则取消设置。")
            }
            .alert("重命名账户", isPresented: Binding(
                get: { renameAccountTarget != nil },
                set: { if !$0 { renameAccountTarget = nil } }
            )) {
                TextField("账户名", text: $renameAccountText)
                Button("取消", role: .cancel) { renameAccountTarget = nil }
                Button("保存") {
                    if let target = renameAccountTarget {
                        Task { await model.renameAccount(target, to: renameAccountText) }
                    }
                    renameAccountTarget = nil
                }
            }
            }
        }
    }

    /// Trust Center 组头：标题 + 一句人话说明（回答"为什么这些入口放一起"）。
    ///
    /// 用**独立一节的第一行**而不是 `Section { EmptyView() } header:`：
    /// 空内容的 section header 在辅助功能树里可能不暴露（UI 测试实测找不到），
    /// 做成普通行后 VoiceOver 与自动化都能稳定读到。
    private func trustGroupHeader(_ group: TrustCenterGroup) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(group.caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .textCase(nil)
            .padding(.top, 6)
            .listRowSeparator(.hidden)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: - 一、钱

    private var accountsSection: some View {
        Section {
            // 数据还没读出来时给占位：显示成"空列表"会让用户以为账户没了
            if !model.didCompleteFirstRefresh, model.accounts.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取账户…").font(YZTypography.meta).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            ForEach(model.accounts, id: \.id) { account in
                HStack(spacing: 12) {
                    Image(systemName: YZGlyph.creditcardFill.symbol)
                        .font(YZTypography.primary)
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Text(account.name)
                    if account.isDefault {
                        Text("默认").font(YZTypography.meta).padding(3)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer()
                    // 显示重放后的当前余额（与账本页一致）；账户管理场景看的就是「现在有多少钱」。
                    // 算不出来时显示「—」而不是期初余额（B-23/C-45）。
                    Text(model.formattedBalance(for: account) ?? "—")
                        .monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)   // 辅助功能大字号下宁可缩一点也不折行
                }
                // 账户能改名、能设默认——此前只有"设默认"，改名接口早有却没接上界面
                .swipeActions(edge: .leading) {
                    Button {
                        renameAccountTarget = account
                        renameAccountText = account.name
                    } label: { Label("重命名", systemImage: YZGlyph.pencil.symbol) }
                    .tint(.blue)
                }
                .swipeActions(edge: .trailing) {
                    if !account.isDefault {
                        Button {
                            Task { await model.setDefaultAccount(account) }
                        } label: { Label("设默认", systemImage: YZGlyph.star.symbol) }
                        .tint(.yellow)
                    }
                }
            }
            HStack {
                TextField("新账户名称", text: $newAccountName)
                // 外币账户：海外消费场景（美元信用卡/日元现金）。
                // 默认 CNY；菜单直接列 CurrencyCatalog（账户只需选一次，不必搜索交互）。
                Menu {
                    ForEach(CurrencyCatalog.options) { option in
                        Button {
                            newAccountCurrency = option.code
                        } label: {
                            Label("\(option.chineseName)（\(option.code.rawValue)）",
                                  systemImage: newAccountCurrency == option.code ? "checkmark" : "")
                        }
                    }
                } label: {
                    Text(newAccountCurrency.rawValue)
                        .font(YZTypography.meta.weight(.semibold))
                        .foregroundStyle(newAccountCurrency == .cny ? Color.secondary : Color.orange)
                }
                Button("添加") {
                    Task {
                        await model.addAccount(name: newAccountName, currency: newAccountCurrency)
                        newAccountName = ""
                        newAccountCurrency = .cny
                    }
                }
                .disabled(newAccountName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Label("账户", systemImage: YZGlyph.creditcard.symbol)
        } footer: {
            Text("左滑重命名，右滑设为默认。")
        }
    }

    private var plansSection: some View {
        Section {
            NavigationLink {
                RecurringPlansScreen()
            } label: {
                HStack(spacing: 10) {
                    Label("订阅 / 房贷 / 房租…", systemImage: YZGlyph.repeatSymbol.symbol)
                    Spacer()
                    if model.recurringPlans.isEmpty {
                        Text("未设置").font(YZTypography.meta).foregroundStyle(.tertiary)
                    } else {
                        Text("\(model.recurringPlans.filter(\.isActive).count) 个进行中")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    // 不加自定义箭头：NavigationLink 自带 disclosure indicator，
                    // 自己再加一个就出现两个箭头（截图里看到过「未设置 › ›」）。
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("重复记账", systemImage: YZGlyph.arrowTriangle2Circlepath.symbol)
        } footer: {
            // 这条**不能**依赖画像数据：此前它被包在 `if let profile` 里，
            // 数据不够时入口整体消失（用户找不到设置，只会以为功能没了）。
            Text("到期只生成待确认草稿，不会自动入账。")
        }
    }

    private var bufferSection: some View {
        Section {
            Button {
                bufferInput = model.bufferMinorValue().map { String($0 / 100) } ?? ""
                showBufferEditor = true
            } label: {
                HStack {
                    Self.itemRow("最低现金保有", icon: "shield.lefthalf.filled", tint: .teal)
                    Spacer()
                    Text(model.bufferMinorValue().map { YZMoney.format(minor: $0) } ?? "未设置")
                        .foregroundStyle(.secondary)
                    Image(systemName: YZGlyph.chevronRight.symbol).font(.caption).foregroundStyle(.tertiary)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(YZPressable())
        } header: {
            Label("安全底线", systemImage: YZGlyph.shieldLefthalfFilled.symbol)
        } footer: {
            Text("设了它，「可放心使用」就是精确值；不设则只能给近似档。")
        }
    }

    // MARK: - 二、理解与授权

    private var profileSection: some View {
        Section {
            NavigationLink(value: MeRoute.profile) {
                HStack {
                    Self.itemRow("我的财务画像", icon: "person.text.rectangle fill", tint: .purple)
                    Spacer()
                    Text(model.profile?.sufficiency ?? "积累中").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("语账怎么看我的钱", systemImage: YZGlyph.personTextRectangle.symbol)
        } footer: {
            // 画像从"塞在设置页里的一大块"改为下钻页：它是**推导出的内容**，不是设置项
            Text("收入节奏、消费结构、行为模式与数据充分度。")
        }
    }

    private var categorySection: some View {
        Section {
            NavigationLink(value: MeRoute.categories) {
                HStack {
                    Self.itemRow("管理分类", icon: "tag.fill", tint: .teal)
                    Spacer()
                    Text("\(model.categories.count) 个").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("分类", systemImage: YZGlyph.tag.symbol)
        } footer: {
            Text("可新增、重命名、删除。删除后该分类的账目会归入「其他」，账本不丢数据。")
        }
    }

    /// 「为谁花的」——身份标签报表的入口。
    ///
    /// 放在「语账如何理解我」前面：它是**回顾**（钱花给谁了），
    /// 而 learned 是**机制**（AI 学到了什么）。回顾比机制更常被点。
    private var beneficiarySection: some View {
        Section {
            NavigationLink(value: MeRoute.beneficiary) {
                HStack {
                    Self.itemRow("为谁花的", icon: "person.2", tint: .indigo)
                    Spacer()
                    Text(model.beneficiaryTags.isEmpty ? "还没用过" : "\(model.beneficiaryTags.count) 个标签")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("为谁花的", systemImage: YZGlyph.person2.symbol)
        } footer: {
            Text("说「给儿子买书 68」就会自动记上归属。共享开销（超市、水电）不归属也没关系——"
                 + "它们会算进「未归属」，不会被硬分给某个人。")
        }
    }

    /// 「语账怎么学会的」——自学习/自进化的自述入口。
    ///
    /// 放在设置靠前的位置：用户把这个系统当"会自我改进的东西"，
    /// 那它就必须能随时回答"你学到了什么、改了有没有用"。
    private var selfEvolutionSection: some View {
        Section {
            NavigationLink(value: MeRoute.selfEvolution) {
                HStack {
                    Self.itemRow("语账怎么学会的", icon: "brain", tint: .purple)
                    Spacer()
                    Text(model.appliedInsightIDs.isEmpty ? "还在观察" : "已改 \(model.appliedInsightIDs.count) 处")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("自学习", systemImage: YZGlyph.brain.symbol)
        } footer: {
            Text("我把你的每次修改当作观察，从中找出规律，再改动自己的行为——"
                 + "而且会**回头验证改动有没有用**。没效果或反而变差的，我会说出来并撤回。")
        }
    }

    private var learnedSection: some View {
        Section {
            NavigationLink(value: MeRoute.learned) {
                HStack {
                    Self.itemRow("已记住的商户分类", icon: "brain.head.profile", tint: .teal)
                    Spacer()
                    Text(model.learnedMappings.isEmpty ? "还没有" : "\(model.learnedMappings.count) 项")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("语账如何理解我", systemImage: YZGlyph.brainHeadProfile.symbol)
        } footer: {
            Text("这些映射来自你的确认，随时可撤销（AI 学到的东西你能收回）。")
        }
    }

    private var firewallSection: some View {
        Section {
            NavigationLink(value: MeRoute.firewall) {
                HStack {
                    Self.itemRow("学习判决记录", icon: "shield.checkered", tint: .indigo)
                    Spacer()
                    Text(model.learningLog.isEmpty ? "暂无判决" : "\(model.learningLog.count) 条")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("学习防火墙", systemImage: YZGlyph.shieldCheckered.symbol)
        } footer: {
            Text("语账只把「证据充足、前后一致、与你显式设定不冲突」的行为记入长期记忆；被拒的也留档。")
        }
    }

    private var autonomySection: some View {
        Section {
            NavigationLink(value: MeRoute.autonomy) {
                HStack {
                    Self.itemRow("自主授权", icon: "slider.horizontal.3", tint: .orange)
                    Spacer()
                    Text(autonomySummaryText).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("语账能自己做什么", systemImage: YZGlyph.sliderHorizontal3.symbol)
        } footer: {
            Text("可逐项调整。会真的动钱的能力（记账确认、转账）上限锁在「动手前一定先问」，只能调更保守。")
        }
    }

    /// 摘要要能反映用户改过的项（所以读 `autonomyRevision`，否则 @Observable 感知不到内部变化）。
    private var autonomySummaryText: String {
        let changed = Capability.allCases.filter { model.autonomy.isUserSet($0) }.count
        _ = model.autonomyRevision
        return changed == 0 ? "默认档位" : "已调整 \(changed) 项"
    }

    // MARK: - 三、AI

    private var cloudAISection: some View {
        Section {
            NavigationLink(value: MeRoute.cloudAI) {
                HStack {
                    Self.itemRow("云端 AI", icon: "cloud.fill", tint: .blue)
                    Spacer()
                    Text(model.cloudAIEnabled ? "已开启" : "未开启").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            NavigationLink(value: MeRoute.cloudOCR) {
                HStack {
                    Self.itemRow("小票识别来源", icon: "doc.text.viewfinder", tint: .teal)
                    Spacer()
                    Text(model.cloudOCREnabled ? "本机 + 百度" : "仅本机").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("AI", systemImage: YZGlyph.sparkles.symbol)
        } footer: {
            Text("默认本地规则 + 端侧能力（免费、离线、私有）；云端仅在低置信度时补充。")
        }
    }

    private var aiRunsSection: some View {
        Section {
            NavigationLink(value: MeRoute.airRuns) {
                HStack {
                    Self.itemRow("AI 运行记录", icon: "cpu", tint: .indigo)
                    Spacer()
                    Text(model.recentAIRuns.isEmpty ? "暂无" : "\(model.recentAIRuns.count) 条")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            NavigationLink(value: MeRoute.decisionTransparency) {
                HStack {
                    Self.itemRow("决策透明", icon: "wand.and.stars", tint: .teal)
                    Spacer()
                    Text(model.recentInterventions.isEmpty ? "暂无" : "\(model.recentInterventions.count) 条")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } footer: {
            Text("每次云端调用都留档（审计链）：调了什么模型、什么时候、成没成。决策透明则记录语账为什么提醒你、以及你的回应。")
        }
    }

    // MARK: - 四、数据与换机

    private var notificationSection: some View {
        Section {
            Toggle("每周摘要", isOn: Binding(
                get: { model.weeklyPushEnabled },
                set: { value in Task { await model.setWeeklyPush(value) } }
            ))
            .frame(minHeight: 44)
            // 权限被拒时必须说出来：否则开关显示"已开启"，而通知永远不会送达
            if model.notificationPermissionDenied {
                HStack(spacing: 8) {
                    Image(systemName: YZGlyph.exclamationmarkTriangleFill.symbol)
                        .font(YZTypography.micro).foregroundStyle(.orange)
                    Text("系统通知权限被拒绝，摘要与提醒不会送达")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("去设置") { SystemSettings.open() }
                        .font(YZTypography.meta.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .frame(minHeight: 44)
            }
        } header: {
            Label("通知", systemImage: YZGlyph.bell.symbol)
        } footer: {
            // 说清它到底控制什么：摘要每周日 20:00；只有需要你注意的事才单独提醒（无事不打扰）
            Text("开启后每周日 20:00 推送一次本周摘要；只有需要你注意的事才会单独提醒。随时可以关掉。")
        }
        .task { await model.refreshNotificationPermission() }
    }

    private var dataSection: some View {
        Section {
            // 两个导出按钮都要**先产出文件再弹面板**：
            // 此前「导出 CSV」只开 sheet 不生成内容（面板里是空的），
            // 「导出 JSON 备份」写完不提示——都属于"点了没反应"。
            Button {
                model.exportCSV()
                if model.exportFileURL != nil { showExportShare = true }
            } label: { Self.itemRow("导出 CSV", icon: "tablecells", tint: .teal) }

            Button {
                Task {
                    model.exportBackup()
                    if model.exportFileURL != nil { showExportShare = true }
                }
            } label: { Self.itemRow("导出 JSON 备份", icon: "shippingbox.fill", tint: .indigo) }

            Button { showBackupImporter = true } label: {
                Self.itemRow("从 JSON 备份恢复", icon: "arrow.counterclockwise.circle.fill", tint: .green)
            }
            Button { showBillImporter = true } label: {
                Self.itemRow("导入支付宝/微信账单", icon: "arrow.down.doc.fill", tint: .orange)
            }

            HStack {
                Self.itemRow("iCloud 同步", icon: "arrow.triangle.2.circlepath.icloud", tint: .blue)
                Spacer()
                Text("未启用").foregroundStyle(.secondary)
            }

            if let message = model.importMessage {
                Text(message).font(YZTypography.meta).foregroundStyle(.secondary)
            }
            // 导入记录：`import_batches` 一直在写、承诺过"之后能查到"，但此前无界面读它。
            // 收起态只给条数（不占版面），展开看每次导入的结果与异常状态。
            if !model.importHistory.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.importHistory) { batch in
                            Text(ImportHistoryPresentation.summary(
                                for: batch, timeZone: model.displayTimeZone
                            ))
                            .font(YZTypography.meta)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Label("导入记录（最近 \(model.importHistory.count) 次）",
                          systemImage: YZGlyph.clockArrowCirclepath.symbol)
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Label("数据与换机", systemImage: YZGlyph.squareAndArrowUpOnSquare.symbol)
        } footer: {
            // iCloud 原本是一个独立 Section（只有一个"未启用"）——并进数据区，它本来就是换机手段之一
            Text("换手机或重装前先导出备份；在新设备上「从 JSON 备份恢复」即可迁移：账目、账户与余额会完整带过来，分类与商户按名字重建并重新关联（只补齐缺失记录，不覆盖已有数据）。用旧版本导出的备份没有分类/商户名，恢复后那些账会显示为未分类，报告里会说明多少笔。自动多设备同步需要 iCloud 容器（需付费开发者账号）。")
        }
    }

    // MARK: - 五、订阅

    private var subscriptionSection: some View {
        Section {
            Button {
                model.showPaywall = true
            } label: {
                HStack(spacing: 10) {
                    Self.itemRow("语账 Pro", icon: "sparkles", tint: .teal)
                    Spacer()
                    Text(model.subscriptionStatusText)
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(YZPressable())
        } header: {
            Label("订阅", systemImage: YZGlyph.sparkles.symbol)
        }
        // 供 QA 截图定位（我的页很长）
        .id("subscription")
    }

    // MARK: - 授权建议（C2：只建议，不擅自改档位）

    @ViewBuilder
    private var autonomySuggestionsSection: some View {
        if !model.autonomyTierSuggestions.isEmpty {
            Section {
                ForEach(Array(model.autonomyTierSuggestions.enumerated()), id: \.offset) { _, suggestion in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(suggestion.capability.displayName)：\(AutonomySettings.label(suggestion.current)) → \(AutonomySettings.label(suggestion.suggested))")
                            .font(YZTypography.meta.weight(.semibold))
                        Text(suggestion.reason)
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            model.applyAutonomyTierSuggestion(suggestion)
                        } label: {
                            Label(suggestion.isUpgrade ? "减少确认" : "更保守一点", systemImage: suggestion.isUpgrade ? "arrow.up.circle" : "arrow.down.circle")
                                .font(YZTypography.micro)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("授权建议")
            } footer: {
                Text("基于最近动作的接受/撤销率；只在你点按后生效，可随时改回。")
            }
        }
    }

    // MARK: - 省钱准备（C1：账单议价话术包）

    @ViewBuilder
    private var billNegotiationSection: some View {
        let plans = model.billNegotiationPlans
        if !plans.isEmpty {
            Section {
                ForEach(Array(plans.enumerated()), id: \.offset) { _, plan in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("联系前先准备")
                                .font(YZTypography.micro.weight(.semibold))
                            ForEach(Array(plan.preparations.enumerated()), id: \.offset) { _, line in
                                Text("• \(line)").font(YZTypography.micro)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text("可以照着说")
                                .font(YZTypography.micro.weight(.semibold))
                            ForEach(Array(plan.scriptLines.enumerated()), id: \.offset) { _, line in
                                Text("「\(line)」").font(YZTypography.micro)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text("对方常见说法")
                                .font(YZTypography.micro.weight(.semibold))
                            ForEach(Array(plan.objections.enumerated()), id: \.offset) { _, item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.remark).font(YZTypography.micro)
                                        .foregroundStyle(.secondary)
                                    Text("→ \(item.response)").font(YZTypography.micro)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Text("谈不成也有退路")
                                .font(YZTypography.micro.weight(.semibold))
                            ForEach(Array(plan.fallbacks.enumerated()), id: \.offset) { _, line in
                                Text("• \(line)").font(YZTypography.micro)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(plan.disclaimer)
                                .font(YZTypography.micro)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 4)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("和「\(plan.merchantName)」聊聊")
                                .font(YZTypography.meta.weight(.semibold))
                            Text("固定支出 \(YZMoney.format(minor: plan.amountMinor))——谈不降也能降级/暂停")
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("省钱准备")
            } footer: {
                Text("只做沟通准备，不保证对方降价；语账不会替你去谈。")
            }
        }
    }

    // MARK: - 学一点（财务教育，S6）

    /// 内容随「财务阶段 + 成长等级」变化：月光族不会先看到净值管理；
    /// 已读的不再推；每篇都带一个可立即做的小动作（而不是只讲道理）。
    @ViewBuilder
    private var educationSection: some View {
        if !model.educationLessons.isEmpty {
            Section {
                ForEach(model.educationLessons) { lesson in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(lesson.paragraphs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(YZTypography.meta)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let action = lesson.action {
                                Label(action, systemImage: YZGlyph.checklist.symbol)
                                    .font(YZTypography.meta.weight(.medium))
                                    .foregroundStyle(.green)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Button {
                                model.markEducationLessonRead(lesson)
                            } label: {
                                Label("标记已读", systemImage: YZGlyph.checkmarkCircle.symbol)
                                    .font(YZTypography.meta)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 4)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(lesson.title)
                                .font(YZTypography.meta.weight(.semibold))
                            Text(lesson.summary)
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityHint("展开查看正文与一个可立即做的小动作")
                }
            } header: {
                Text("学一点")
            } footer: {
                Text(model.educationDisclaimer)
            }
            .accessibilityIdentifier("me.education")
        }
    }

    // MARK: - 信任面板（数据质量 / 代理可靠性 / 财务改善）

    /// 三个 S5 面板合在一处：全部数字来自账本/信封/引擎，可复核；
    /// 数据质量有阻断级问题时明确说"结论会被限制"（Fail Closed 的用户可见面）。
    @ViewBuilder
    private var trustPanelsSection: some View {
        if let quality = model.dataQuality, let reliability = model.agentReliability,
           let improvement = model.financialImprovement {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("数据质量 \(quality.score) 分")
                        .font(YZTypography.meta.weight(.semibold))
                    Text(quality.headline)
                        .font(YZTypography.micro)
                        .foregroundStyle(quality.canGiveDeterministicAdvice ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if !quality.canGiveDeterministicAdvice {
                        Text("在修好之前，语账不会把估算说成确定结论。")
                            .font(YZTypography.micro)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(quality.issues.prefix(3).enumerated()), id: \.offset) { _, issue in
                        Label(issue.detail, systemImage: issue.severity == .blocking
                              ? "exclamationmark.triangle.fill" : "info.circle")
                            .font(YZTypography.micro)
                            .foregroundStyle(issue.severity == .blocking ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text("代理可靠性")
                        .font(YZTypography.meta.weight(.semibold))
                    Text(reliability.headline)
                        .font(YZTypography.micro)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(reliability.capabilities.prefix(4).enumerated()), id: \.offset) { _, cap in
                        if let success = cap.successRate {
                            Text("\(cap.capability.displayName)：成功 \(Int((success * 100).rounded()))%（共 \(cap.settled) 次）")
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(Array(reliability.incidents.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(YZTypography.micro)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text("财务改善")
                        .font(YZTypography.meta.weight(.semibold))
                    ForEach(Array(improvement.lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(improvement.disclaimer)
                        .font(YZTypography.micro)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            } header: {
                Text("信任与改善")
            } footer: {
                Text("这三个面板的数字都来自账本与动作记录，可以点进「它做过什么」复核。")
            }
            .accessibilityIdentifier("me.trustPanels")
        }
    }

    // MARK: - 财务成长与阶段（YuZhang 2.0）

    /// 成长不是打卡积分：等级由记录天数/分类/预算目标/缓冲/资产负债/净值趋势决定。
    /// 这里把"为什么是这个等级、下一级还差什么、当前阶段首要任务"全部解释清楚。
    @ViewBuilder
    private var journeySection: some View {
        if let journey = model.journeyProgress {
            Section {
                if let stage = model.financialStage {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前阶段：\(stage.stage.title)")
                            .font(YZTypography.meta.weight(.semibold))
                        ForEach(Array(stage.evidence.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let priority = stage.priorities.first {
                            Text("首先：\(priority)")
                                .font(YZTypography.micro)
                                .foregroundStyle(.green)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("财务成长：L\(journey.level.rawValue) · \(journey.level.title)")
                        .font(YZTypography.meta.weight(.semibold))
                    Text(journey.level.summary)
                        .font(YZTypography.micro)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(journey.evidence.enumerated()), id: \.offset) { _, line in
                        Text("• \(line)")
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(journey.nextRequirements.enumerated()), id: \.offset) { _, line in
                        Text("下一步：\(line)")
                            .font(YZTypography.micro)
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            } header: {
                Text("财务成长")
            } footer: {
                Text("等级来自真实行为与财务状态，不是打卡积分；补上「下一步」里的项，它才会升。")
            }
            .accessibilityIdentifier("me.journey")
        }
    }

    // MARK: - 代理动作审计（它做过什么，PRD v3 / S1）

    /// 审计时间线：代理做过的每件事（含被拒绝/失败/撤销），状态与事件链都可查。
    @ViewBuilder
    private var actionAuditSection: some View {
        if model.actionHistory.isEmpty {
            EmptyView()
        } else {
            Section {
                // S3：本周运营结算（代理做了什么/省了多少/错在哪——结果导向的展示面）
                if let review = model.weeklyOpsReview {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(review.headline)
                            .font(YZTypography.meta.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(Array(review.details.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                if !model.suppressedActionReasons.isEmpty || !model.actionExplanations.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("它的说明")
                            .font(YZTypography.micro.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array((model.suppressedActionReasons + model.actionExplanations).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                ForEach(Array(model.actionHistory.prefix(10)), id: \.id) { envelope in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(envelope.capability.displayName)
                                .font(YZTypography.meta.weight(.semibold))
                            Spacer()
                            Text(Self.actionStateText(envelope.state))
                                .font(YZTypography.micro)
                                .foregroundStyle(Self.actionStateColor(envelope.state))
                        }
                        Text(envelope.previewText)
                            .font(YZTypography.meta)
                            .fixedSize(horizontal: false, vertical: true)
                        let events = model.actionAuditByEnvelope[envelope.id.rawValue]?.map(\.event) ?? []
                        if !events.isEmpty {
                            Text(events.joined(separator: " → "))
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let reason = envelope.failureReason, envelope.state == .failed || envelope.state == .needsReview {
                            Text("原因：\(reason)")
                                .font(YZTypography.micro)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("它做过什么")
            } footer: {
                Text("代理的每个动作都留有记录：提议 → 授权 → 执行 → 验证；已完成的可以撤销。")
            }
        }
    }

    private static func actionStateText(_ state: EnvelopeState) -> String {
        switch state {
        case .proposed: return "待你决定"
        case .authorized: return "已授权"
        case .executing: return "执行中"
        case .verified: return "已完成"
        case .failed: return "失败"
        case .needsReview: return "待核对"
        case .expired: return "未做/过期"
        case .revoked: return "已撤销"
        }
    }

    private static func actionStateColor(_ state: EnvelopeState) -> Color {
        switch state {
        case .verified: return .green
        case .failed, .needsReview: return .orange
        case .proposed: return .teal
        case .revoked, .expired: return .secondary
        case .authorized, .executing: return .blue
        }
    }

    // MARK: - 六、关于、隐私与条款（一条入口）

    private var aboutSection: some View {
        Section {
            NavigationLink(value: MeRoute.about) {
                HStack {
                    Self.itemRow("关于、隐私与条款", icon: "info.circle.fill", tint: .gray)
                    Spacer()
                    // 政策有实质性变更时必须**再告知一次**（合规要求）。
                    // 此前这条逻辑只有代码、没有界面入口——政策改版用户永远不知道。
                    if model.needsPrivacyNotice {
                        Text("待阅读")
                            .font(YZTypography.micro.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Text("v\(AppVersion.short)").foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
            }
        } footer: {
            Text("隐私政策、用户协议、数据去向与版本信息。")
        }
    }

    // MARK: - 七、危险区

    private var dangerSection: some View {
        Section {
            Button(role: .destructive) {
                showWipeConfirm = true
            } label: {
                Label("清空所有数据", systemImage: YZGlyph.trash.symbol)
                    .frame(minHeight: 44)
            }
            .confirmationDialog("确定清空所有数据？", isPresented: $showWipeConfirm, titleVisibility: .visible) {
                Button("清空全部数据", role: .destructive) {
                    Task { await model.wipeAllData() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除：全部账目、账户、目标、重复计划、小票图片、系统搜索索引、小组件快照、安全底线与自主授权设置、云端 AI 密钥、百度 OCR 密钥。此操作不可撤销，也没有服务端副本可恢复。（只想删某几笔，用账本页左滑删除。）")
            }
        } header: {
            Label("危险区", systemImage: YZGlyph.exclamationmarkTriangle.symbol)
        }
    }
}

extension MeScreen {
    /// 行前彩色小图标（设置行统一视觉）。
    @ViewBuilder
    static func itemRow(_ title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(YZTypography.meta)
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(title).foregroundStyle(.primary)
        }
    }

    /// 财务画像的单个指标格（值缺失时显示「积累中」而非空白/编造）。
    @ViewBuilder
    static func profileMetric(_ title: String, _ value: String?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(YZTypography.meta).foregroundStyle(.secondary)
            Text(value ?? "积累中")
                .font(.headline)
                .foregroundStyle(value == nil ? Color.secondary : tint)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 关于、隐私与条款（政策 + 隐私事实 + 版本，合并原「关于与条款」与两个折叠）

struct AboutPrivacyScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if model.needsPrivacyNotice {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("隐私政策已更新", systemImage: YZGlyph.exclamationmarkBubbleFill.symbol)
                            .font(YZTypography.primary.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("当前版本 \(LegalText.privacyPolicyVersion)（\(LegalText.privacyPolicyEffectiveDate) 生效）。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    Button("我已阅读并同意") { model.recordLegalConsent() }
                        .frame(minHeight: 44)
                } footer: {
                    Text("政策有实质性变更时会再告知一次；同意只记录版本号，不收集任何个人信息。")
                }
            }

            Section {
                NavigationLink {
                    LegalDocumentScreen(title: "隐私政策", body_: LegalText.privacyPolicy)
                } label: { Label("隐私政策", systemImage: YZGlyph.handRaised.symbol).frame(minHeight: 44) }
                NavigationLink {
                    LegalDocumentScreen(title: "用户协议", body_: LegalText.termsOfService)
                } label: { Label("用户协议", systemImage: YZGlyph.docPlaintext.symbol).frame(minHeight: 44) }
            } header: {
                Text("条款")
            } footer: {
                Text("政策里写着「数据只存本机」，下面的隐私事实就是这句话的当前状态。")
            }

            Section {
                LabeledContent {
                    Text("仅本机（SQLite）").foregroundStyle(.secondary)
                } label: { Label("数据存储", systemImage: YZGlyph.internaldriveFill.symbol) }
                LabeledContent {
                    Text("无").foregroundStyle(.secondary)
                } label: { Label("追踪", systemImage: YZGlyph.eyeSlashFill.symbol) }
                LabeledContent {
                    Text("无").foregroundStyle(.secondary)
                } label: { Label("收集", systemImage: YZGlyph.handRaisedFill.symbol) }
                LabeledContent {
                    Text(model.networkUsageSummary).foregroundStyle(.secondary)
                } label: { Label("联网状态", systemImage: YZGlyph.wifi.symbol) }
                LabeledContent {
                    Text(WidgetSnapshotStore.availabilitySummary).foregroundStyle(.secondary)
                } label: { Label("小组件", systemImage: YZGlyph.squareGrid2x2.symbol) }
                // 启动自检的结论：此前它只存着从不显示（死状态）。
                // 自检发现问题时用户有权知道——哪怕只是"有一处不一致"。
                // 现在显示**具体几条**被隔离（每次刷新重建的计数），而不是笼统一句"有问题"。
                LabeledContent {
                    Text(model.integrityStatusText)
                        .foregroundStyle(.secondary)
                        // 有问题才上色（橙色 = 需注意，不是错误红）
                        .foregroundStyle(model.integrityHasIssues ? Color.orange : Color.secondary)
                        .multilineTextAlignment(.trailing)
                } label: { Label("账本自检", systemImage: YZGlyph.stethoscope.symbol) }
                Toggle(isOn: Binding(
                    get: { model.spotlightIndexingEnabled },
                    set: { model.spotlightIndexingEnabled = $0 }
                )) {
                    Label("在系统搜索里显示账目", systemImage: YZGlyph.magnifyingglass.symbol)
                }
            } header: {
                Text("隐私事实")
            } footer: {
                // 如实告知：这一项会把**商户与金额**写进 iOS 的搜索索引（可在锁屏搜索里被看到）。
                Text("关闭后不会再写入，并会**删除已写入的索引**；系统搜索里将搜不到你的账目。")
                Text("账本自检每次启动跑一次：核对账目与余额是否对得上。发现问题时顶部会提示，并把统计标成「可能偏低」。")
                    .padding(.top, 4)
            }

            Section {
                LabeledContent("版本", value: AppVersion.display)
                LabeledContent("账本版本", value: "\(model.ledgerVersion)")
                // 冷启动实测（真机性能验证用——不必翻容器就能读到）
                LabeledContent("上次冷启动", value: LaunchMetrics.displayText)
                if let stages = LaunchMetrics.lastStagesSummary {
                    Text(stages).font(YZTypography.meta).foregroundStyle(.secondary)
                }
                // 「可放心使用」链路诊断：用户报"一直暂无法可靠估算"时，
                // 这一行截图就能定位是哪个闸门挡的（数据/快照/完整性/历史天数）。
                VStack(alignment: .leading, spacing: 2) {
                    Text("可放心使用诊断")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                    Text(model.safeToSpendDiagnosis)
                        .font(YZTypography.micro).foregroundStyle(.tertiary)
                }
            } header: {
                Text("关于")
            }
        }
        .navigationTitle("关于、隐私与条款")
    }
}

// MARK: - 自主授权（可编辑：逐项选择档位，带安全上限）

struct AutonomySettingsScreen: View {
    @Environment(AppModel.self) private var model
    /// 选择器用局部状态驱动：`AutonomySettings` 内部是 UserDefaults，@Observable 感知不到写入，
    /// 靠 `.id()` 整页重建会连滚动位置一起丢。这里只把"用户刚改过的项"记在本地。
    @State private var chosen: [Capability: AutonomyLevel] = [:]

    var body: some View {
        List {
            Section {
                ForEach(Capability.allCases, id: \.self) { capability in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(displayName(capability))
                            Spacer()
                            Picker("档位", selection: binding(for: capability)) {
                                ForEach(AutonomySettings.selectableLevels(for: capability), id: \.self) { level in
                                    Text(AutonomySettings.describe(level)).tag(level)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        // ① 当前这一档**是否真的改变行为**（不然用户会以为调了就收紧了权限）
                        Text(AutonomySettings.effectDescription(for: capability))
                            .font(YZTypography.micro)
                            .foregroundStyle(AutonomySettings.takesEffect(capability) ? .secondary : .tertiary)
                        // ② 上限的原因要说出来，否则"为什么不能选自动"看起来像 bug
                        if let reason = AutonomySettings.capReason(for: capability) {
                            Text(reason).font(YZTypography.micro).foregroundStyle(.tertiary)
                        }
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("语账能自己做什么")
            } footer: {
                Text("档位越高越主动。涉及真实资金变动的能力上限锁在「动手前一定先问」——你可以调得更保守，不能让它无人确认就动钱。")
            }

            Section {
                Button("恢复默认档位") {
                    model.resetAutonomy()
                    chosen = [:]
                }
                .frame(minHeight: 44)
            } footer: {
                Text("默认档位来自冻结架构：分类/提醒/洞察自动，目标建议只建议，预算与记账需确认。")
            }
        }
        .navigationTitle("自主授权")
    }

    private func binding(for capability: Capability) -> Binding<AutonomyLevel> {
        Binding(
            get: { chosen[capability] ?? model.autonomy.level(for: capability) },
            set: { newValue in
                chosen[capability] = newValue
                model.setAutonomy(newValue, for: capability)
            }
        )
    }

    /// 能力名**只此一处**（`Capability.displayName`）。这里保留一层薄转发是为了
    /// 不改调用点；**不要**在这再写一份 switch——两份名字迟早会漂移。
    private func displayName(_ capability: Capability) -> String {
        capability.displayName
    }
}

// MARK: - 我的财务画像（从设置页里的一大块改为下钻页：它是推导内容，不是设置项）

struct ProfileScreen: View {
    @Environment(AppModel.self) private var model

    /// PersonalModelModules 标签键 → 中文标题（行为画像小节用）。
    static func moduleTitle(_ key: String) -> String {
        switch key {
        case "ExpenseModel": return "消费结构"
        case "CashBufferModel": return "现金缓冲"
        case "SavingsModel": return "储蓄行为"
        case "GoalBehaviorModel": return "目标投入"
        case "DebtBehaviorModel": return "债务"
        case "SpendingElasticityModel": return "消费弹性"
        case "DecisionPreferenceModel": return "决策偏好"
        case "EffortPreferenceModel": return "记账投入"
        case "AttentionPreferenceModel": return "注意力偏好"
        case "FinancialIdentity": return "财务身份"
        case "CalibrationState": return "预测校准"
        default: return key
        }
    }

    var body: some View {
        List {
            if let profile = model.profile {
                Section {
                    let columns = [GridItem(.flexible(), alignment: .leading),
                                   GridItem(.flexible(), alignment: .leading)]
                    LazyVGrid(columns: columns, spacing: 12) {
                        MeScreen.profileMetric("月收入", profile.monthlyIncomeMinor.map { YZMoney.format(minor: $0, approximate: true) }, tint: .green)
                        MeScreen.profileMetric("固定支出", profile.monthlyFixedMinor > 0 ? YZMoney.format(minor: profile.monthlyFixedMinor, approximate: true) : nil, tint: .orange)
                        MeScreen.profileMetric("月均支出", profile.monthlyAverageExpenseMinor.map { YZMoney.format(minor: $0, approximate: true) }, tint: .indigo)
                        MeScreen.profileMetric("储蓄率", profile.savingsRatePercent.map { String(format: "%.0f%%", $0) }, tint: .teal)
                        MeScreen.profileMetric("日均消费", profile.dailyPaceMinor > 0 ? YZMoney.format(minor: profile.dailyPaceMinor) : nil, tint: .purple)
                        MeScreen.profileMetric("周末强度", profile.weekendIntensity.map { String(format: "%.1f×", $0) }, tint: .pink)
                    }
                    .padding(.vertical, 4)

                    ForEach(profile.insights, id: \.self) { line in
                        Label(line, systemImage: YZGlyph.sparkle.symbol)
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("画像")
                } footer: {
                    Text("画像由确定性引擎从你近 90 天的账本推导（数据充分度 \(profile.sufficiency)），不推测、不猜测。")
                }

                if !profile.topMerchants.isEmpty {
                    Section("常去的商户") {
                        ForEach(profile.topMerchants, id: \.name) { merchant in
                            HStack {
                                Text(merchant.name).font(.subheadline)
                                Spacer()
                                Text("\(merchant.count) 笔").font(YZTypography.meta).foregroundStyle(.tertiary)
                                // 商户金额是账本事实（旁边的"2 笔"也是精确的），不用近似值。
                                Text(YZMoney.format(minor: merchant.amountMinor))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let personal = model.personalModel {
                    Section {
                        LabeledContent("成熟度", value: personal.maturityStage)
                        ForEach(personal.patterns, id: \.key) { pattern in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: YZGlyph.waveformPathEcg.symbol)
                                    .font(YZTypography.meta).foregroundStyle(.indigo).frame(width: 14)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(pattern.statement).font(YZTypography.meta)
                                    Text("\(pattern.evidenceCount) 次证据 · 置信 \(Int(pattern.confidence * 100))% · 近 \(pattern.scopeDays) 天")
                                        .font(YZTypography.micro).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        if personal.patterns.isEmpty {
                            Text("行为模式还在积累（至少需要约一周的记账）")
                                .font(YZTypography.meta).foregroundStyle(.tertiary)
                        }
                    } header: {
                        Text("个人模型")
                    } footer: {
                        Text("只有「证据充足、前后一致、与你显式设定不冲突」的行为才会记进来。")
                    }

                // 决策与预测层（L4/L5）：个人模型的高层产物，此前只进了快照没有露脸。
                let decisionStyle = personal.decisionModel.decisionPattern
                    ?? personal.decisionModel.tradeoffPattern
                    ?? personal.decisionModel.effortPattern
                if decisionStyle != nil {
                    Section("你的决策风格") {
                        if let d = personal.decisionModel.decisionPattern {
                            LabeledContent("决策", value: d)
                        }
                        if let t = personal.decisionModel.tradeoffPattern {
                            LabeledContent("权衡", value: t)
                        }
                        if let e = personal.decisionModel.effortPattern {
                            LabeledContent("习惯", value: e)
                        }
                    }
                }
                if let stability = personal.predictive.incomeStability,
                   let volatility = personal.predictive.expenseVolatility {
                    Section {
                        LabeledContent("收入稳定度", value: "\(Int(stability * 100))%")
                        LabeledContent("支出波动", value: volatility < 0.3 ? "低（好预测）" : (volatility < 0.6 ? "中等" : "高"))
                        if let days = personal.predictive.incomeIntervalDays {
                            LabeledContent("收入周期", value: "约 \(days) 天")
                        }
                        LabeledContent("周期承诺", value: YZMoney.format(minor: personal.predictive.recurringCommitmentsMinor) + "/月")
                    } header: {
                        Text("可预测性")
                    } footer: {
                        Text("这两项决定预测的可信度：越稳定，月末结余与目标进度预测越准。")
                    }
                }

                // 行为画像（PersonalModelModules 11 模块）：此前每次刷新都算、算完即弃——
                // 用户永远看不到自己的风险姿态 / 消费弹性 / 财务身份 / 预测校准度。
                // 只渲染真实产出 label 的模块；数据不足的模块本身不产出（nil 语义），不编造。
                if !model.personalModelModules.isEmpty {
                    Section {
                        ForEach(model.personalModelModules.keys.sorted(), id: \.self) { key in
                            LabeledContent(Self.moduleTitle(key), value: model.personalModelModules[key] ?? "—")
                        }
                    } header: {
                        Text("行为画像")
                    } footer: {
                        Text("由确定性引擎从你的账本算出；某项数据不足时不显示，不编造。")
                    }
                }

                // V5 订阅看板（半闭环的"看"半边）：识别出的订阅/固定支出，
                // 逐项列月费与下次预期日期——"取消后没再扣款"的验证 savings 由下次刷新自动算。
                if !model.verifiedSavings.isEmpty {
                    Section {
                        ForEach(model.verifiedSavings, id: \.merchantID) { saving in
                            let name = model.merchantNames[saving.merchantID] ?? "订阅"
                            HStack {
                                Image(systemName: YZGlyph.checkmarkSealFill.symbol)
                                    .foregroundStyle(.green).frame(width: 14)
                                Text(name).font(YZTypography.meta)
                                Spacer()
                                Text("年化 " + YZMoney.format(minor: saving.annualMinor))
                                    .font(YZTypography.meta).monospacedDigit()
                            }
                        }
                    } header: {
                        Text("已验证节省")
                    } footer: {
                        Text("这些订阅本该扣款，但账本里没有再出现——省下的钱是账本证实的，不是 AI 的口头承诺。")
                    }
                }

                if !model.recurring.isEmpty {
                    Section {
                        ForEach(model.recurring, id: \.merchantID) { series in
                            let name = model.merchantNames[series.merchantID] ?? "商户"
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(name).font(YZTypography.meta.weight(.medium))
                                    Spacer()
                                    Text(YZMoney.format(minor: series.medianAmountMinor) + "/月")
                                        .font(YZTypography.meta).monospacedDigit()
                                }
                                Text(series.kind == .subscription ? "订阅" : "固定支出")
                                    .font(YZTypography.micro).foregroundStyle(.tertiary)
                                Text("下次预期：\(DateFormatter.monthDay.string(from: series.nextExpectedAt))")
                                    .font(YZTypography.micro).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 40)
                        }
                        let monthlyTotal = model.recurring
                            .filter { $0.currency == .cny }
                            .reduce(Int64(0)) { $0 + $1.medianAmountMinor }
                        LabeledContent("合计", value: YZMoney.format(minor: monthlyTotal) + "/月")
                            .font(YZTypography.meta.weight(.semibold))
                    } header: {
                        Text("订阅与固定支出（自动识别）")
                    } footer: {
                        Text("由语账从你的账本自动识别（同商户、金额相近、周期出现）。取消某项后，下月账本里没再出现，就算入「已验证节省」。")
                    }
                }
                }
            } else {
                ContentUnavailableView(
                    "画像还在积累",
                    systemImage: YZGlyph.personTextRectangle.symbol,
                    description: Text("记上几笔之后，这里会给出你的收入节奏与消费结构。")
                )
            }
        }
        .navigationTitle("我的财务画像")
    }
}

// MARK: - 云端模型预设

/// 一键填好「接口地址 + 模型名」。都是 OpenAI 兼容协议，所以只是两行默认值。
/// 收录标准：用户实际拿来联调过的端点（填错了只会得到"云端不可用"，排查成本不低）。
struct CloudProviderPreset: Identifiable {
    let id: String
    let title: String
    let baseURL: String
    let model: String

    static let all: [CloudProviderPreset] = [
        CloudProviderPreset(id: "agnes-cn", title: "Agnes 中国站",
                            baseURL: "https://api.agnes-ai.cn/v1", model: "agnes-3.0-flash"),
        CloudProviderPreset(id: "agnes-intl", title: "Agnes 国际站",
                            baseURL: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash"),
        CloudProviderPreset(id: "mimo", title: "小米 MiMo",
                            baseURL: "https://api.xiaomimimo.com/v1", model: "mimo-v2.5"),
        CloudProviderPreset(id: "deepseek", title: "DeepSeek",
                            baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
    ]

    static func matching(_ baseURL: String) -> CloudProviderPreset? {
        all.first { $0.baseURL == baseURL }
    }
}

// MARK: - 小票识别来源（本机 / 本机 + 云端 OCR）

/// 为什么单独一页并且默认关闭：开启云端 OCR 意味着**小票图片会离开设备**，
/// 而产品默认承诺是"数据只存本机、图片不上传"。这种改变隐私边界的事必须用户自己点头，
/// 而且要把"图片会上传到哪儿、用来干什么"写清楚，不能藏在开关文案里。
struct CloudOCRSettingsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section {
                Toggle("开启云端小票识别（百度 OCR）", isOn: Binding(
                    get: { model.cloudOCREnabled },
                    set: { model.cloudOCREnabled = $0 }
                ))
                .frame(minHeight: 44)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("开启后：拍照识别小票时会把**这张图片**上传到百度云做文字识别，"
                         + "然后与本机识别结果交叉核对，两边一致才给高置信。")
                    Text("关闭时：只用本机识别，图片不出设备（默认）。")
                    Text("账户名、你的账本数据不会因此上传。")
                }
            }

            if model.cloudOCREnabled {
                Section {
                    TextField("AppID（可选，仅备注用）", text: Binding(
                        get: { model.baiduAppID },
                        set: { model.baiduAppID = $0 }
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    SecureField("API Key", text: Binding(
                        get: { model.baiduAPIKey },
                        set: { model.baiduAPIKey = $0 }
                    ))
                    SecureField("Secret Key", text: Binding(
                        get: { model.baiduSecretKey },
                        set: { model.baiduSecretKey = $0 }
                    ))
                    Button("保存并生效") { model.saveCloudOCRSettings() }
                        .frame(minHeight: 44)
                } header: {
                    Text("百度 OCR 密钥")
                } footer: {
                    let complete = BaiduOCRText.Credentials(
                        apiKey: model.baiduAPIKey, secretKey: model.baiduSecretKey
                    ).isComplete
                    Label(
                        complete ? "已填好，下次拍小票就会走双源核对" : "还没填全密钥，开启后仍只会用本机识别",
                        systemImage: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(YZTypography.meta)
                    .foregroundStyle(complete ? Color.secondary : Color.orange)
                }
            }
        }
        .navigationTitle("小票识别来源")
    }
}

// MARK: - 云端 AI 设置（从折叠面板改为独立页）

struct CloudAISettingsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var relayTestMessage: String?

    /// 转发连通性测试：与自带 Key 的「测试连接」同一个探针（一句固定话、不读账本），
    /// 只是打到转发端点、用转发令牌。探测本身不涉及账目数据。
    static func testRelay(model: AppModel) async -> String {
        let result = await ConnectionTester.test(config: OpenAICompatibleConfig(
            baseURL: CloudAIService.relayBaseURL,
            apiKey: model.relayToken,
            model: CloudAIService.relayModel
        ))
        switch result {
        case .ok(_, let latency, _):
            return "转发可用（\(latency)ms）"
        case .unauthorized(let status):
            return "令牌被拒（\(status)）：检查转发令牌是否填对"
        case .notFound(let status):
            return "找不到转发端点（\(status)）：服务可能还没上线"
        case .modelRejected(_, let message):
            return "模型被拒：\(message)"
        case .rateLimitedOrUnpaid(let status):
            return "被限流或额度不足（\(status)）"
        default:
            return "暂时连不上转发服务（内测中属正常）"
        }
    }

    var body: some View {
        List {
            // 智能归类：**免费**（归类是记账体验的一部分，不是 Pro 的深度功能）。
            // 与下面的「云端 AI」分开，是因为两者门控不同；写在一起会让免费用户
            // 以为归类也要付费，从而一次都不开。
            Section {
                Toggle("让 AI 归类每一笔", isOn: Binding(
                    get: { model.smartCategorizationEnabled },
                    set: { model.setSmartCategorization($0) }
                ))
                HStack {
                    Text("当前状态")
                    Spacer()
                    Text(model.smartCategorizationActive ? "AI 归类已生效" : "本地规则归类")
                        .foregroundStyle(model.smartCategorizationActive ? Color.green : Color.secondary)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("智能归类")
            } footer: {
                Text("免费。开启后每笔记账由 AI 从你的分类里选一个：很确定就直接定，"
                     + "拿不准才在确认卡上问你；你改了会记住。关掉则完全按本地词表归类。")
            }

            Section {
                // 门控 3/3：AI 问答与解释属 Pro（深度功能；算力由 Apple/PCC 或用户自带 Key 承担）
                if !model.allows(.cloudAI) {
                    ProLockedCard(feature: .cloudAI)
                }
                // **现在到底走哪条路**必须写在最上面：用户最想知道的是"我还需要自己申请 Key 吗"。
                // 可用 PCC 时答案是"不需要"，这正是 Apple 免费云端模型带来的体验差别。
                HStack {
                    Text("当前使用")
                    Spacer()
                    Text(model.cloudAIRouteSummary)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                Toggle("开启云端 AI", isOn: Binding(
                    get: { model.cloudAIEnabled },
                    set: { model.cloudAIEnabled = $0 }
                ))
                // 只显示锁定卡是不够的：开关若不禁用，免费用户开了照样出网用 Pro 功能，
                // 付费墙的承诺（"Pro 含 AI 问答"）就与实际行为不一致（3.1.2 / 虚假宣传）。
                .disabled(!model.allows(.cloudAI))
                if model.cloudAIEnabled {
                    Picker("云端方式", selection: Binding(
                        get: { model.cloudTier },
                        set: { model.cloudTier = $0 }
                    )) {
                        ForEach(CloudAIServiceTier.allCases, id: \.self) { tier in
                            Text(tier.displayName).tag(tier)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                }
            } footer: {
                Text("默认：本地规则 + 端侧 AI（免费/离线/私有）。云端仅在低置信度时补充。"
                     + "若系统提供 Apple 免费云端模型，则无需任何 API Key。")
            }

            if model.cloudAIEnabled, model.cloudTier == .relay {
                // 同意页（App Store 5.1.2(i)）：点名供应商、说明用途、首次传输前明确同意。
                // 同意在网关层生效（CloudAIService.canUseRelay），不是一道 UI 禁用状态。
                Section {
                    Text(CloudAIService.relayDisclosure).font(YZTypography.meta)
                    if model.relayConsentGranted {
                        Label("已同意（版本 \(CloudAIService.relayConsentVersion)）", systemImage: YZGlyph.checkmarkSealFill.symbol)
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                        Button("撤回同意", role: .destructive) { model.revokeRelayConsent() }
                            .frame(minHeight: 44)
                    } else {
                        Button("同意并开启（接收方：relay.yuzhang.app 与上游模型服务商）") {
                            model.grantRelayConsent()
                        }
                        .frame(minHeight: 44)
                    }
                    SecureField("转发访问令牌（内测发放）", text: Binding(
                        get: { model.relayToken },
                        set: { model.relayToken = $0 }
                    ))
                    Button("测试转发连通") {
                        Task { relayTestMessage = await Self.testRelay(model: model) }
                    }
                    .frame(minHeight: 44)
                    if let relayTestMessage {
                        Text(relayTestMessage).font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    Label("转发服务在内测中：服务上线前请求会失败，界面会如实提示，不会有数据发去任何地方。",
                          systemImage: YZGlyph.hourglass.symbol)
                        .font(YZTypography.meta).foregroundStyle(.orange)
                } header: {
                    Text("转发同意")
                }
            }

            if model.cloudAIEnabled, model.cloudTier == .ownKey {
                Section {
                    Menu {
                        ForEach(CloudProviderPreset.all) { preset in
                            Button(preset.title) {
                                model.cloudBaseURL = preset.baseURL
                                model.cloudModel = preset.model
                            }
                        }
                    } label: {
                        HStack {
                            Text("常用预设")
                            Spacer()
                            Text(CloudProviderPreset.matching(model.cloudBaseURL)?.title ?? "自定义")
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                    TextField("API 地址", text: Binding(
                        get: { model.cloudBaseURL },
                        set: { model.cloudBaseURL = $0 }
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    TextField("模型名", text: Binding(
                        get: { model.cloudModel },
                        set: { model.cloudModel = $0 }
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    SecureField("API Key", text: Binding(
                        get: { model.cloudAPIKey },
                        set: { model.cloudAPIKey = $0 }
                    ))
                    Button("保存并生效") { Task { await model.saveCloudSettings() } }
                        .frame(minHeight: 44)
                    // **联通测试**：保存只写配置，不代表连得上。这里真的发一次最小请求，
                    // 并把失败原因分辨清楚（401=Key 错 / 404=地址错 / 429=限流…）。
                    Button {
                        Task { await model.testCloudConnection() }
                    } label: {
                        HStack {
                            if model.connectionTestInFlight { ProgressView().controlSize(.small) }
                            Text(model.connectionTestInFlight ? "正在测试…" : "测试连接")
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(model.connectionTestInFlight
                              || model.cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let verdict = model.connectionTestVerdict {
                        Label(verdict, systemImage: model.connectionTestPassed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(YZTypography.meta)
                            .foregroundStyle(model.connectionTestPassed ? Color.green : Color.orange)
                    }
                } header: {
                    Text("接口")
                } footer: {
                    // 说实话：开关开着但没配好时，实际仍走本地规则
                    let status = CloudAIStatus.resolve(
                        enabled: model.cloudAIEnabled,
                        hasKey: !model.cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        baseURL: model.cloudBaseURL,
                        model: model.cloudModel
                    )
                    Label(status.headline, systemImage: status.isDegraded ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(YZTypography.meta)
                        .foregroundStyle(status.isDegraded ? Color.orange : Color.secondary)
                    // 密钥的**存放位置**也要如实说：Keychain 写失败时，为了不让密钥"丢了"，
                    // 旧值会保留在 UserDefaults（明文 plist）。这是有意的取舍，但不能悄悄发生——
                    // 用户有权知道"我的 Key 现在不是加密存的"，并知道怎么纠正。
                    if model.cloudKeyStoredInPlaintext {
                        Label("这把 Key 目前存在**明文的偏好设置**里（系统钥匙串不可用，为避免丢失只能先留着）。"
                              + "在钥匙串恢复后重新保存一次即可移入安全存储。",
                              systemImage: YZGlyph.exclamationmarkShieldFill.symbol)
                            .font(YZTypography.meta)
                            .foregroundStyle(Color.orange)
                    }
                }
            }
        }
        .navigationTitle("云端 AI")
    }
}

// MARK: - AI 运行记录（审计链）

struct AIRunsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if model.recentAIRuns.isEmpty {
                ContentUnavailableView(
                    "暂无云端调用",
                    systemImage: YZGlyph.cpu.symbol,
                    description: Text("本地规则引擎不联网，所以不会产生这里记录。开启云端 AI 后每次调用都会留档。")
                )
            } else {
                // 近 7 天模板契约回落率：v2/v3 上线后的关键观测面——
                // 模型写不好模板会静默退回本地，没有这行就只能猜"AI 为什么时灵时不灵"。
                let stats = AIRunDiagnostics.templateContractStats(
                    in: model.recentAIRuns, now: Date(), windowDays: 7
                )
                if let summary = stats.summary {
                    HStack(spacing: 8) {
                        Image(systemName: stats.failed > 0 ? "exclamationmark.triangle" : "checkmark.seal")
                            .foregroundStyle(stats.failed > 0 ? Color.orange : Color.green)
                        Text(summary).font(YZTypography.meta).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(YZSpacing.medium)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                }
                ForEach(model.recentAIRuns, id: \.id) { run in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(run.model).font(YZTypography.meta)
                            // 契约徽章：区分 v2/v3 模板契约与旧契约（排查回落率用）。
                            let badge = AIRunDiagnostics.contractBadge(promptVersion: run.promptVersion)
                            if !badge.isEmpty {
                                Text(badge).font(YZTypography.meta.weight(.semibold))
                                    .foregroundStyle(.teal)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.teal.opacity(0.12), in: Capsule())
                            }
                            Spacer()
                            let status = AIRunDiagnostics.statusLabel(run)
                            Text(status.text).font(YZTypography.meta)
                                .foregroundStyle(status.isError ? Color.orange : Color.green)
                        }
                        Text(DateFormatter.short.string(from: run.startedAt))
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                        // 失败要能回答"为什么"：此前只显示状态，用户/开发者都靠猜。
                        if run.status == .failed {
                            Text(AIRunDiagnostics.failureReason(run))
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .navigationTitle("AI 运行记录")
        .task { await model.loadAIRuns() }
    }
}

/// 决策透明页（A3）：把控制塔的三条留档摆出来——
/// **为什么选这条干预**（优先级判决）、**静默了什么**（Episode 生命周期）、
/// **我回了什么**（干预结果与采纳率）。此前这些行只写不读，审计链断在存储层。
struct DecisionTransparencyScreen: View {
    @Environment(AppModel.self) private var model

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    var body: some View {
        List {
            if model.recentInterventions.isEmpty {
                ContentUnavailableView(
                    "暂无干预记录",
                    systemImage: YZGlyph.wandAndStars.symbol,
                    description: Text("语账只在判断「现在有值得你动手的事」时才打扰。用一段时间后，这里会列出每一次提醒的理由与你的回应。")
                )
            } else {
                Section {
                    LabeledContent("已回流结果", value: "\(model.recentInterventions.filter { $0.outcome != nil }.count) / \(model.recentInterventions.count)")
                    LabeledContent("采纳率", value: model.interventionPrecisionText)
                } header: {
                    Text("干预精确度")
                } footer: {
                    Text("采纳率 =（你点了「知道了」或标为有用的）÷（你明确回过话的）。没回话的不计入分母。")
                }

                Section("我的回应") {
                    ForEach(model.recentInterventions, id: \.id) { iv in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(iv.title).font(YZTypography.primary)
                                Spacer()
                                Text(outcomeLabel(iv.outcome))
                                    .font(YZTypography.meta)
                                    .foregroundStyle(outcomeTint(iv.outcome))
                            }
                            Text("\(iv.priority) · \(iv.channel) · \(Self.dateFormatter.string(from: iv.createdAt))")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                }

                if !model.recentPriorityDecisions.isEmpty {
                    Section {
                        ForEach(model.recentPriorityDecisions) { d in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(d.episodeKey).font(YZTypography.primary).lineLimit(1)
                                    Spacer()
                                    Text("#\(d.rank)")
                                        .font(YZTypography.meta.weight(.semibold)).monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Text(d.reason).font(YZTypography.meta).foregroundStyle(.secondary)
                                Text(String(format: "得分 %.2f · 与 %d 条候选比较 · %@", d.score, d.competing, Self.dateFormatter.string(from: d.at)))
                                    .font(YZTypography.micro).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                        }
                    } header: {
                        Text("为什么选中它")
                    } footer: {
                        Text("每次打扰之前，控制塔都会给全部候选打分排序；这里留的是被选中那条的理由。")
                    }
                }
            }
        }
        .navigationTitle("决策透明")
        .task { await model.loadDecisionTransparency() }
    }

    private func outcomeLabel(_ outcome: String?) -> String {
        switch outcome {
        case "acted": return "知道了"
        case "explicitlyHelpful": return "有用"
        case "dismissed": return "不用了"
        case "snoozed": return "稍后"
        case nil, "": return "待回话"
        default: return outcome!
        }
    }

    private func outcomeTint(_ outcome: String?) -> Color {
        switch outcome {
        case "acted", "explicitlyHelpful": return .green
        case "dismissed": return .secondary
        case "snoozed": return .orange
        default: return .secondary
        }
    }
}
