import SwiftUI
import YuzhangDomain
import YuzhangFinance

#if os(iOS)
import UIKit

/// 触觉反馈（iOS 原生体验的细节层）。
public enum Haptics {
    public static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    public static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
    public static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    public static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
#else
public enum Haptics {
    public static func success() {}
    public static func warning() {}
    public static func light() {}
    public static func selection() {}
}
#endif

// 确认卡片 + 首页（docs/05 冻结 IA）。View 只渲染 ViewModelState，不写业务判断（INV-04）。
// 右滑确认 / 左滑丢弃（PRD §9.2），点击展开修改面板默认聚焦金额。

// MARK: - ViewModelState（Presentation Boundary）

@Observable
public final class RecordSession {
    public enum Phase: Equatable {
        case idle
        case drafting
        case pendingConfirmation
        case recorded
        case failed(String)
    }

    public private(set) var phase: Phase = .idle

    /// 触感反馈/动效用的便捷判断（UI 层据此给成功/失败反馈）。
    public var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }
    public private(set) var draft: TransactionDraft?
    public var editedAmountText: String = ""
    public private(set) var lastInput: String = ""

    public init() {}

    @MainActor
    public func beginDrafting(input: String) {
        lastInput = input
        phase = .drafting
    }

    public func showDraft(_ draft: TransactionDraft) {
        self.draft = draft
        if let amount = draft.resolvedAmount {
            editedAmountText = String(format: "%.2f", Double(amount.minorUnits) / 100)
        }
        phase = .pendingConfirmation
    }

    /// 编辑面板修改 draft（分类/账户/时间）。
    public func updateDraft(_ transform: (inout TransactionDraft) -> Void) {
        guard var draft else { return }
        transform(&draft)
        self.draft = draft
    }

    public func markRecorded() {
        phase = .recorded
        draft = nil
    }

    public func fail(_ message: String) {
        phase = .failed(message)
    }

    public func reset() {
        phase = .idle
        draft = nil
    }
}

// MARK: - 确认卡片

public struct ConfirmationCardView: View {
    @Binding var session: RecordSession
    @GestureState private var dragX: CGFloat = 0
    @State private var showSuccess = false
    let formatter: (Money) -> String
    /// 编辑面板的可选候选（PRD §9.2：金额与分类是最高频修改项）。
    var categories: [CategoryRecord] = []
    var accounts: [Account] = []
    let onConfirm: () -> Void
    let onDiscard: () -> Void

    public init(
        session: Binding<RecordSession>,
        formatter: @escaping (Money) -> String,
        categories: [CategoryRecord] = [],
        accounts: [Account] = [],
        onConfirm: @escaping () -> Void,
        onDiscard: @escaping () -> Void
    ) {
        _session = session
        self.formatter = formatter
        self.categories = categories
        self.accounts = accounts
        self.onConfirm = onConfirm
        self.onDiscard = onDiscard
    }

    public var body: some View {
        ZStack {
            if let draft = session.draft, session.phase == .pendingConfirmation {
                card(for: draft)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if showSuccess {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.green)
                    .symbolEffect(.bounce)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.35), value: session.phase)
        .onChange(of: session.phase) { _, newPhase in
            if newPhase == .recorded {
                Haptics.success()
                withAnimation { showSuccess = true }
                Task {
                    try? await Task.sleep(for: .seconds(0.8))
                    withAnimation { showSuccess = false }
                }
            }
        }
    }

    @ViewBuilder
    private func card(for draft: TransactionDraft) -> some View {
        VStack(alignment: .leading, spacing: YZSpacing.medium) {
            HStack {
                typeBadge(draft.type)
                Spacer()
                if draft.extraction.confidence.value >= 0.85 {
                    Text("已记住")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
            }

            if let merchant = draft.extraction.merchant {
                Text(merchant).font(YZTypography.title)
            }

            // 引擎的说明（例如"按你的自主授权设置，这次没替你分类"）。
            // 调低自主授权后行为会变，**必须能解释为什么**——否则用户只会以为坏了。
            ForEach(draft.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
            }

            TextField("金额", text: $session.editedAmountText)
                .font(YZTypography.amount)
                .monospacedDigit()
                .modifier(AmountKeyboard())

            HStack(spacing: YZSpacing.medium) {
                if !categories.isEmpty {
                    Picker(selection: Binding(
                        get: { draft.resolvedCategoryID },
                        set: { newValue in session.updateDraft { $0.resolvedCategoryID = newValue } }
                    )) {
                        Text("未分类").tag(CategoryID?.none)
                        ForEach(categories, id: \.id) { category in
                            Text(category.name).tag(CategoryID?.some(category.id))
                        }
                    } label: { Label("分类", systemImage: "tag") }
                    .pickerStyle(.menu)
                } else if let category = draft.extraction.category {
                    Label(category, systemImage: "tag")
                }
                if !accounts.isEmpty {
                    Picker(selection: Binding(
                        get: { draft.resolvedAccountID },
                        set: { newValue in session.updateDraft { $0.resolvedAccountID = newValue } }
                    )) {
                        ForEach(accounts, id: \.id) { account in
                            Text(account.name).tag(AccountID?.some(account.id))
                        }
                    } label: { Label("账户", systemImage: "creditcard") }
                    .pickerStyle(.menu)
                } else if let account = draft.extraction.accountHint {
                    Label(account, systemImage: "creditcard")
                }
                if let note = draft.extraction.note {
                    Text(note).foregroundStyle(.secondary)
                }
            }
            .font(YZTypography.meta)

            HStack {
                Button("丢弃", role: .destructive, action: onDiscard)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("确认入账", action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(YZSpacing.large)
        .background(
            (dragX > 20 ? Color.green.opacity(0.12) : dragX < -20 ? Color.red.opacity(0.10) : Color.clear),
            in: RoundedRectangle(cornerRadius: YZRadius.card)
        )
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card))
        .overlay(alignment: dragX > 40 ? .leading : dragX < -40 ? .trailing : .center) {
            if abs(dragX) > 40 {
                Image(systemName: dragX > 0 ? "checkmark.circle.fill" : "trash.circle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(dragX > 0 ? .green : .red)
                    .padding(.horizontal, YZSpacing.large)
                    .transition(.opacity)
            }
        }
        .offset(x: dragX)
        .gesture(
            DragGesture(minimumDistance: 12)
                .updating($dragX) { value, state, _ in
                    state = value.translation.width // 跟手
                }
                .onEnded { value in
                    // 右滑确认 / 左滑丢弃（PRD §9.2 冻结交互）
                    if value.translation.width > 60 {
                        Haptics.light()
                        onConfirm()
                    } else if value.translation.width < -60 {
                        Haptics.warning()
                        onDiscard()
                    } else {
                        Haptics.selection()
                    }
                }
        )
    }

    @ViewBuilder
    private func typeBadge(_ type: TransactionType) -> some View {
        let (text, symbol): (String, String) = switch type {
        case .expense: ("支出", "arrow.up.circle")
        case .income: ("收入", "arrow.down.circle")
        case .transfer: ("转账", "arrow.left.arrow.right.circle")
        case .refund: ("退款", "arrow.uturn.left.circle")
        }
        Label(text, systemImage: symbol).font(YZTypography.meta)
    }
}

// MARK: - 记账输入区（Tell）

public struct RecordInputView<Accessory: View>: View {
    @Binding var session: RecordSession
    @State private var input: String = ""
    @State private var speech = SpeechInputService()
    @FocusState private var inputFocused: Bool
    /// 控件边长**随文字大小缩放**：固定 42pt 在辅助功能大字号下会变成"小圆点配大字"，
    /// 图标也会因为固定 16pt 字号而完全不跟着变（无障碍验收实测出来的问题）。
    @ScaledMetric(relativeTo: .body) private var controlSide: CGFloat = YZSpacing.barControlSide
    let onSubmit: (String) -> Void
    /// QA/截图用：置 true 时自动开始聆听（消费后由本视图置回 false）。正常路径永远为 false。
    @Binding var autoStartListening: Bool
    /// QA/截图用：直接摆出某个语音状态（listening/heardNothing/denied/autoFinished…）。
    let debugSpeechState: String?
    /// 附件槽：由 App 注入（如票据识别）。默认空，包内不依赖具体能力。
    @ViewBuilder let accessory: () -> Accessory

    /// 空态示例：与其让用户面对一个空框猜"能说什么"，不如给三句真话。
    /// 点一下**直接记账**（不是填进框里）——示例是安全的，一步出结果最顺。
    // 示例句子的**唯一来源**在 NL 层（RecordExamples）：那里有测试保证"显示出来的每句都真能记账"。
    static var examples: [String] { RecordExamples.short }

    public init(
        session: Binding<RecordSession>,
        onSubmit: @escaping (String) -> Void,
        autoStartListening: Binding<Bool> = .constant(false),
        debugSpeechState: String? = nil,
        @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }
    ) {
        _session = session
        self.onSubmit = onSubmit
        _autoStartListening = autoStartListening
        self.debugSpeechState = debugSpeechState
        self.accessory = accessory
    }

    private var isListening: Bool {
        if case .listening = speech.state { return true }
        return false
    }

    private var transcript: String {
        if case .listening(let text) = speech.state { return text }
        return ""
    }

    /// 权限被拒 / 识别失败必须**说出来**。此前点麦克风什么都不发生，
    /// 用户分不清"没授权"还是"坏了"——静默失败是最伤信任的一类问题。
    /// 语音出问题时的说明文案。**要区分"没听到"和"没权限"**：
    /// 前者重说一次就行，后者只能去设置——给错按钮等于把用户送去一个没用的页面。
    private var speechNotice: (message: String, showsSettings: Bool)? {
        switch speech.state {
        case .denied: return ("没有麦克风或语音识别权限", true)
        case .heardNothing: return ("没听到声音，再说一次或直接打字", false)
        case .failed: return ("语音识别不可用，可以直接打字", false)
        default: return nil
        }
    }

    private var canSend: Bool {
        !isListening && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        // 一体化输入条：**语音 / 图片 / 文字在同一颗胶囊里**，三者同尺寸同基线。
        // 此前麦克风与附件各自带一个圆底、只剩中间一个窄输入框，看起来像"两个圆钮 + 一个框"，
        // 不像一个输入器；现在统一为：主操作（语音、发送）实心品牌色，附件描边品牌色。
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                micButton
                if isListening {
                    listeningField
                } else {
                    textField
                }
                accessory()
                if canSend { sendButton }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            .background(barBackground)
            .overlay(barStroke)
            .shadow(color: .black.opacity(0.16), radius: 10, y: 3)

            if let notice = speechNotice {
                failureRow(notice.message, showsSettings: notice.showsSettings)
            } else if !isListening, input.isEmpty {
                exampleRow
            }
        }
        .padding(.horizontal, YZSpacing.large)
        // 自动收尾（说完静音）→ 直接走记账，用户不必再点停止；
        // 这是本次修复的核心：此前只能手动点，用户反馈"语音必需点停止才停止"。
        .onChange(of: speech.state) { _, newState in
            guard case .autoFinished(let text) = newState else { return }
            speech.acknowledge()
            guard !text.isEmpty else { return }
            input = text
            submit()
        }
        // 开始打字就撤掉"没听到声音"的提示（用户已经改用键盘了，不必再占一行）
        .onChange(of: input) { _, _ in
            if case .heardNothing = speech.state { speech.acknowledge() }
        }
        // QA/截图：自动开始聆听一次（正常路径这个绑定恒为 false）
        .onAppear {
            if let raw = debugSpeechState {
                Task { await speech.debugForceState(raw) }
                return
            }
            guard autoStartListening else { return }
            autoStartListening = false
            Task { await speech.start() }
        }
        .animation(.snappy(duration: 0.24), value: isListening)
        .animation(.snappy(duration: 0.24), value: canSend)
        .animation(.snappy(duration: 0.24), value: speechNotice?.message)
    }

    // MARK: - 条内元素

    /// 语音：主操作，实心品牌色圆（聆听中变红并换成停止）。
    private var micButton: some View {
        Button(action: toggleListening) {
            Image(systemName: isListening ? "stop.fill" : "mic.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: controlSide, height: controlSide)
                .background((isListening ? Color.red : Color.accentColor).gradient, in: Circle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(YZPressable())
        .accessibilityLabel(isListening ? "停止聆听" : "说话记账")
        .accessibilityHint("不方便说话时可以直接打字")
    }

    /// 文字：一等公民，正文字号（17pt）——输入是主操作，不该比其他行更小。
    private var textField: some View {
        TextField("说一句，或打字：咖啡 35", text: $input)
            .font(.body)
            .focused($inputFocused)
            .submitLabel(.send)
            .onSubmit(submit)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 2)
    }

    /// 聆听中：波形 + 实时转写（内联显示，用户能立刻看出听到了什么）。
    private var listeningField: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.body.weight(.semibold))
                .foregroundStyle(.red)
                .symbolEffect(.variableColor.iterative, isActive: isListening)
            Text(transcript.isEmpty ? "聆听中…（说完会自动结束）" : transcript)
                .font(.body)
                .foregroundStyle(transcript.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 2)
    }

    /// 发送：有字才出现（不再有独立的「解析」按钮）。
    private var sendButton: some View {
        Button(action: submit) {
            Image(systemName: "arrow.up")
                .font(.body.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: controlSide, height: controlSide)
                .background(Color.accentColor.gradient, in: Circle())
        }
        .buttonStyle(YZPressable())
        .transition(.scale(scale: 0.6).combined(with: .opacity))
        .accessibilityLabel("记账")
    }

    private var exampleRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
            Text("试试").font(YZTypography.micro).foregroundStyle(.tertiary)
            ForEach(Self.examples, id: \.self) { example in
                Button {
                    Haptics.selection()
                    onSubmit(example)
                } label: {
                    Text(example)
                        .font(YZTypography.meta)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(YZPressable())
                .accessibilityLabel("记一笔 \(example)")
            }
        }
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func failureRow(_ message: String, showsSettings: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(YZTypography.micro).foregroundStyle(.orange)
            Text(message).font(YZTypography.meta).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if showsSettings {
                Button("去设置") { SystemSettings.open() }
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .transition(.opacity)
    }

    /// 与首页主卡同源的品牌底（浅一档）——输入条属于同一个视觉家族，不再是块灰色方框。
    private var barBackground: some View {
        Capsule().fill(
            LinearGradient(
                colors: [Color.accentColor.opacity(0.16), Color.accentColor.opacity(0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
    }

    private var barStroke: some View {
        Capsule().strokeBorder(
            isListening ? Color.red.opacity(0.55) : Color.accentColor.opacity(0.22),
            lineWidth: isListening ? 1.5 : 1
        )
    }

    // MARK: - 动作

    private func toggleListening() {
        Haptics.light()
        Task {
            if isListening {
                let spoken = await speech.stop()
                if !spoken.isEmpty {
                    input = spoken
                    submit()
                }
            } else {
                await speech.start()
            }
        }
    }

    private func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        input = ""
        inputFocused = false
        onSubmit(text)
    }
}

// MARK: - Home（State 首屏：Safe-to-Spend 第一卡）

public struct SafeToSpendCard: View {
    let state: HomeState

    public init(state: HomeState) { self.state = state }

    public var body: some View {
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Text("可放心使用").font(YZTypography.meta).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor.opacity(0.55))
            }
            switch state.safeToSpend {
            case .exact(let v):
                Text(YZMoney.format(minor: v))
                    .font(YZTypography.amount)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            case .approximate(let v):
                Text("约 " + YZMoney.format(minor: v, approximate: true))
                    .font(YZTypography.amount)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            case .unavailable:
                Text("暂无法可靠估算").font(YZTypography.title).foregroundStyle(.secondary)
            }
            Text("本月已支出 \(YZMoney.format(minor: state.monthSpentMinor)) · 收入 \(YZMoney.format(minor: state.monthIncomeMinor))")
                .font(YZTypography.meta)
                .foregroundStyle(.secondary)
            // 结果被截断为 0 时必须说明"是什么吃掉了额度"——
            // 否则「净值 2 万多却可放心使用 ¥0」看起来就是坏了
            if let explanation = state.explanation, explanation.isClamped {
                let top = explanation.deductions.prefix(2)
                    .map { "\($0.label) \(YZMoney.format(minor: $0.minor, approximate: true))" }
                    .joined(separator: " · ")
                if !top.isEmpty {
                    Text("已优先留出：\(top)")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                } else {
                    // 被截断到 0，但没有可列的扣减项（新用户常见：没有目标也没有现金底线）。
                    // 这时**不能留一个空的"已优先留出："**——那是半句话，看着像坏了。
                    Text("可用现金不足，先按 0 计")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.large)
        .background(
            LinearGradient(
                colors: [Color.accentColor.opacity(0.20), Color.accentColor.opacity(0.06)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.15), lineWidth: 1)
        )
        .padding(.horizontal, YZSpacing.large)
        .animation(.snappy, value: state.ledgerVersion)
    }

    private func fmt(_ v: Int64) -> String {
        // 同一处决定金额长什么样（此前这里固定两位小数，与其他页面不一致）
        YZMoney.format(minor: v)
    }
}

// MARK: - 设计 tokens（Sprint 84：语义 token，不定义页面色；金融数字 monospacedDigit）

public enum YZSpacing {
    public static let small: CGFloat = 8
    public static let medium: CGFloat = 12
    public static let large: CGFloat = 16
    /// 输入条内控件的边长（语音 / 附件 / 发送三者同尺寸）。
    /// 42pt 同时满足 44pt 触控目标的容差与胶囊内不显臃肿——三者一样大才像一个输入器。
    public static let barControlSide: CGFloat = 42
}

public enum YZRadius {
    public static let card: CGFloat = 16
}

/// 排版尺度（全部使用**语义字号**——随系统「文字大小」缩放，这是"看着舒服"的前提）。
/// 参照 iOS 正文基准：body 17 / subheadline 15 / footnote 13 / caption2 11。
/// 使用纪律：
///   - 区块标题 → sectionHeader(15 semibold)
///   - 列表行主文案 → primary(15) 或 .body(17)
///   - 行下说明、时间、次要信息 → meta(13)  ← 此前用 caption2(11) 太小
///   - 图表刻度等极次要标注 → micro(11)，仅在空间受限处使用
public enum YZTypography {
    public static let title: Font = .title3.weight(.semibold)
    /// 区块标题（此前用 caption=12，偏小）
    public static let sectionHeader: Font = .subheadline.weight(.semibold)
    /// 列表行主文案
    public static let primary: Font = .subheadline
    /// 行下说明、时间、次要信息（此前用 caption2=11）
    public static let meta: Font = .footnote
    /// 图表刻度等极次要标注
    public static let micro: Font = .caption2
    /// 兼容旧引用
    public static let caption: Font = .caption
    /// 金融数字专用：语义字号（随 Dynamic Type 缩放）+ 圆体（金融感）+ 等宽数字由调用处修饰
    public static let amount: Font = .system(.largeTitle, design: .rounded).weight(.semibold)
}

/// 按下时轻微缩放（iOS 原生"可按"的手感）。用于输入条内按钮与示例胶囊。
public struct YZPressable: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.snappy(duration: 0.14), value: configuration.isPressed)
    }
}

/// 输入条内**次级**控件（图片 / 票据）的统一外观：与语音同尺寸，但取描边而非实心，
/// 于是"主操作实心、附件描边"成为条内一致层级。
/// App 注入的附件按钮必须用它，否则尺寸/描边与条内其余控件脱节（正是"不协调"的来源）。
public struct YZBarControl: ViewModifier {
    let isBusy: Bool
    /// 与条内其他控件一起随文字大小缩放（尺寸口径只能有一处）。
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = YZSpacing.barControlSide

    public init(isBusy: Bool = false) { self.isBusy = isBusy }

    public func body(content: Content) -> some View {
        content
            .frame(width: side, height: side)
            .background(Color.accentColor.opacity(isBusy ? 0.18 : 0.10), in: Circle())
            .overlay(Circle().strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 1))
    }
}

public extension View {
    nonisolated func yzBarControl(isBusy: Bool = false) -> some View { modifier(YZBarControl(isBusy: isBusy)) }
}

/// 打开本 App 的系统设置（权限被拒后唯一的出路；不能只留一句"没权限"）。
public enum SystemSettings {
    public static func open() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #endif
    }
}

/// iOS 小数键盘；macOS 无此修饰符（跨平台编译）。
struct AmountKeyboard: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.keyboardType(.decimalPad)
        #else
        content
        #endif
    }
}
