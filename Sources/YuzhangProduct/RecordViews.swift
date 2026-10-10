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
    let onSubmit: (String) -> Void
    /// 附件槽：由 App 注入（如票据识别）。默认空，包内不依赖具体能力。
    @ViewBuilder let accessory: () -> Accessory

    public init(
        session: Binding<RecordSession>,
        onSubmit: @escaping (String) -> Void,
        @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }
    ) {
        _session = session
        self.onSubmit = onSubmit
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

    public var body: some View {
        // 一体化输入条（iOS 原生形态）：
        // [🎙] 说话 ｜ [输入框（打字兜底，一等公民）] ｜ [➤ 有字才出现的发送]
        // 提交方式：键盘回车 / 内嵌箭头；不再有独立的「解析」按钮。
        HStack(spacing: 10) {
            Button(action: toggleListening) {
                Image(systemName: isListening ? "waveform" : "mic.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(
                        (isListening ? Color.red : Color.accentColor).gradient,
                        in: Circle()
                    )
                    .symbolEffect(.variableColor.iterative, isActive: isListening)
            }
            .accessibilityLabel(isListening ? "停止聆听" : "按住说话")

            accessory()

            if isListening {
                Text(transcript.isEmpty ? "聆听中…" : transcript)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("说一句，记笔账（例：咖啡 35）", text: $input)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit(submit)
            }

            if !isListening, !input.trimmingCharacters(in: .whitespaces).isEmpty {
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.tint)
                }
                .transition(.scale.combined(with: .opacity))
                .accessibilityLabel("提交解析")
            }
        }
        .padding(8)
        .background(.background.secondary, in: Capsule())
        .overlay(
            Capsule().strokeBorder(isListening ? Color.red.opacity(0.45) : Color.clear, lineWidth: 1.5)
        )
        .animation(.snappy(duration: 0.22), value: isListening)
        .animation(.snappy(duration: 0.22), value: input.isEmpty)
        .padding(.horizontal, YZSpacing.large)
    }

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
