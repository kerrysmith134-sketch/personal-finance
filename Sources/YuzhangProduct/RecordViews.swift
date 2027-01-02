import SwiftUI
import YuzhangDomain
import YuzhangFinance

#if os(iOS)
import UIKit

/// 触觉反馈（iOS 原生体验的细节层）。
@MainActor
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
@MainActor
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

// MARK: - 记账输入区（Tell）

public struct RecordInputView<Accessory: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
    /// 闭包在 MainActor 上求值（调用点全在 body 里）——闭包内可安全访问 MainActor 状态。
    @ViewBuilder let accessory: @MainActor () -> Accessory

    /// 空态示例：与其让用户面对一个空框猜"能说什么"，不如给三句真话。
    /// 点一下**直接记账**（不是填进框里）——示例是安全的，一步出结果最顺。
    // 示例句子的**唯一来源**在 NL 层（RecordExamples）：那里有测试保证"显示出来的每句都真能记账"。
    static var examples: [String] { RecordExamples.short }

    public init(
        session: Binding<RecordSession>,
        onSubmit: @escaping (String) -> Void,
        autoStartListening: Binding<Bool> = .constant(false),
        debugSpeechState: String? = nil,
        @ViewBuilder accessory: @escaping @MainActor () -> Accessory = { EmptyView() }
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
        // 设备不支持**离线**识别：我们承诺过"音频不上传"，所以这不是故障而是诚实降级。
        case .unavailable: return ("这台设备暂时不支持离线语音识别，可以直接打字", false)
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
        .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.24)), value: isListening)
        .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.24)), value: canSend)
        .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.24)), value: speechNotice?.message)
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
            Image(systemName: YZGlyph.waveform.symbol)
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
            Image(systemName: YZGlyph.arrowUp.symbol)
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
            Image(systemName: YZGlyph.exclamationmarkTriangleFill.symbol)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(state: HomeState) { self.state = state }

    public var body: some View {
        // U3 可访问性：「约」前缀与脚注对 VoiceOver 是分立文本，逐条读会断句
        //（"约" / "十二万" / "本月已支出…"）。合成一句话读，数字仍是同一个事实。
        let spokenValue: String
        switch state.safeToSpend {
        case .exact(let v): spokenValue = YZMoney.format(minor: v)
        case .approximate(let v): spokenValue = "约 " + YZMoney.format(minor: v, approximate: true)
        case .unavailable: spokenValue = "暂无法可靠估算"
        }
        return VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Text("可放心使用").font(YZTypography.meta).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: YZGlyph.waveform.symbol)
                    .font(YZTypography.icon(14))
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
            // 本月零流水时补上月实况（月初/新装机的 ¥0·¥0 会被读成"数据没接上"）。
            if let context = state.zeroMonthContext {
                Text(context)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
            } else {
                Text("本月已支出 \(YZMoney.format(minor: state.monthSpentMinor)) · 收入 \(YZMoney.format(minor: state.monthIncomeMinor))")
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
            }
            // 规则抽在 `HomeState.deductionFootnote`（可单测）；这里只负责显示。
            if let footnote = state.deductionFootnote {
                Text(footnote)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
            } else if let guidance = state.unavailableGuidance {
                Text(guidance)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("可放心使用 \(spokenValue)，\(state.zeroMonthContext ?? "本月已支出 \(YZMoney.format(minor: state.monthSpentMinor))，收入 \(YZMoney.format(minor: state.monthIncomeMinor))")")
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.large)
        .yzBrandCard(.strong)
        .padding(.horizontal, YZSpacing.large)
        .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy), value: state.ledgerVersion)
    }
}

// MARK: - 设计 tokens（Sprint 84：语义 token，不定义页面色；金融数字 monospacedDigit）

public enum YZSpacing {
    public static let small: CGFloat = 8
    public static let medium: CGFloat = 12
    public static let large: CGFloat = 16
    /// 输入条内控件的边长（语音 / 附件 / 发送三者同尺寸）。
    /// **44pt**：Apple HIG 的触控目标下限，也是无障碍验收的硬指标
    /// （此前是 42pt，虽然只差 2pt，但在"最小可点尺寸"这种硬要求上不该打折扣；
    /// 三个控件一样大，44pt 在胶囊里依然不显臃肿）。
    public static let barControlSide: CGFloat = 44
}

public enum YZRadius {
    public static let card: CGFloat = 16
    /// 图标底板（小方块）圆角——全 App 统一 10（此前 8/9/10/12 四种并存）。
    public static let tile: CGFloat = 10
    /// 指标格 / 内嵌小卡圆角。
    public static let cell: CGFloat = 12
}

// MARK: - U1 设计系统封装
//
// 此前卡片容器（RoundedRectangle + background.secondary）在代码里手抄 17+ 处、
// 图标底板圆角 4 种、渐变 stops 四处微差——任何一次半径/内距调整要改十几处，
// 且新写的卡片几乎必然与旧的差一点（"不协调"的真正来源）。
// 下面三个封装 + 一套渐变，把"卡片长什么样"收敛到一个地方。

/// 品牌渐变的两档浓度（首页主卡用 strong，分析/上新用 subtle）。
/// 用 enum 而非 tuple 作参数类型：tuple 会让 `.strong` 被解析成 tuple 成员而报错。
public enum YZBrandLevel {
    /// 强：首页主卡（可放心使用）。此前 0.20/0.06 + 描边 0.15。
    case strong
    /// 弱：分析概览 / 上新 / 确认卡。此前四处各自为 0.14/0.05、0.14/0.04、纯色 0.08 + 描边 0.35。
    case subtle

    var stops: [Double] {
        switch self {
        case .strong: return [0.20, 0.06]
        case .subtle: return [0.14, 0.05]
        }
    }
    var stroke: Double {
        switch self {
        case .strong, .subtle: return 0.15
        }
    }
}

/// 品牌渐变卡底：统一四处卡片的渐变 stops 与描边粗细。
/// 描边从确认卡的 0.35 收到 0.15——0.35 比其它卡重一倍，是"那张卡更凶"的来源。
public struct YZBrandCardBackground: ViewModifier {
    let level: YZBrandLevel
    public init(level: YZBrandLevel = .subtle) { self.level = level }
    public func body(content: Content) -> some View {
        content
            .background(
                LinearGradient(
                    colors: [Color.accentColor.opacity(level.stops[0]),
                             Color.accentColor.opacity(level.stops[1])],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(level.stroke), lineWidth: 1)
            )
    }
}

/// 中性卡片容器（次级信息卡）：把手抄 17 处的那句话收敛成一个修饰符。
public struct YZCard: ViewModifier {
    var fill: AnyShapeStyle = AnyShapeStyle(.background.secondary)
    public init(fill: AnyShapeStyle = AnyShapeStyle(.background.secondary)) { self.fill = fill }
    public func body(content: Content) -> some View {
        content
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }
}

/// 图标底板：统一尺寸（列表行 34 / 设置行 26）与圆角。
public struct YZIconTile: View {
    let systemName: String
    var size: CGFloat = 34
    var tint: Color = .accentColor
    public init(systemName: String, size: CGFloat = 34, tint: Color = .accentColor) {
        self.systemName = systemName
        self.size = size
        self.tint = tint
    }
    public var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: YZRadius.tile, style: .continuous))
    }
}

extension View {
    /// 中性卡片容器。
    public func yzCard() -> some View { modifier(YZCard()) }
    /// 品牌渐变卡底。
    public func yzBrandCard(_ level: YZBrandLevel = .subtle) -> some View {
        modifier(YZBrandCardBackground(level: level))
    }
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

    // MARK: 装饰图标（U3 可访问性）
    //
    // 此前图标用 `.system(size: 12~15)`——固定点数不随 Dynamic Type 缩放，
    // 用户放大文字后图标一动不动，视觉比例失衡（文字变大、图标没变）。
    //
    // 为什么是**倍率**而不是 Font：`Font` 无法从另一个 Font 推出数值，
    // 而 `@ScaledMetric` 装饰的属性又不能在 struct 间传递。倍率是纯数值，
    // 调用处写 `.font(.system(size: YZTypography.iconFactor * 14, ...))`，
    // 基准点数留在调用处（那是"它该多大"的设计决策），缩放口径只有这一处。
    ///
    /// 基准 body = 17pt：用户开到 AX5（约 ×2.3）时 14pt 图标变成 ~32pt。
    public static let iconFactor: CGFloat = 17 / 14

    /// 条内/卡片内装饰图标的推荐字号（随 Dynamic Type）。基准 14pt。
    public static func icon(_ size: CGFloat = 14, weight: Font.Weight = .semibold) -> Font {
        .system(size: size * iconFactor, weight: weight)
    }
}

/// 按下时轻微缩放（iOS 原生"可按"的手感）。用于输入条内按钮与示例胶囊。
public struct YZPressable: ButtonStyle {
    /// U3 可访问性：「减弱动态效果」下不缩放（缩放是位移类动画），只留轻微降透明度。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.94 : 1))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.14)), value: configuration.isPressed)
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
    @MainActor func yzBarControl(isBusy: Bool = false) -> some View { modifier(YZBarControl(isBusy: isBusy)) }
}

/// 打开本 App 的系统设置（权限被拒后唯一的出路；不能只留一句"没权限"）。
@MainActor
public enum SystemSettings {
    public static func open() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #endif
    }
}

