import SwiftUI
import YuzhangProduct
import YuzhangShared
import UserNotifications

// 首次启动引导（PRD §9 Cold Start UX：Time to Financial Value < 60 秒）。
// 只问最少的问题；权限按需请求（语音在首次按住麦克风时请求，通知在开启周报时请求）。
// 一分钟内必须让用户完成第一笔记账（本页结束后直接进入首页输入框，已聚焦）。

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    /// QA/截图：yuzhang.debugOnboardingPage=N 直接从第 N 页开始（正常用户从 0 开始）。
    @State private var page = DebugFlags.int("yuzhang.debugOnboardingPage") ?? 0
    /// 期初现金（可选）：用户实测"首屏可放心使用永远是 0"——新用户没有收入记录，
    /// 余额必然是 0。引导时问一句，Safe-to-Spend 立刻就有意义。
    @State private var cashYuanText = ""

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            switch page {
            case 0:
                welcome
            case 1:
                howTo
            case 2:
                privacyNotice
            default:
                getStarted
            }
            Spacer()
            Button(page < 3 ? "继续" : "开始记账") {
                if page < 3 {
                    Haptics.selection()
                    withAnimation { page += 1 }
                } else {
                    Haptics.success()
                    let cash = cashYuanText
                    model.recordLegalConsent()
                    Task {
                        await model.completeOnboarding(cashYuanText: cash)
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 40)
        }
        .padding(.horizontal, 32)
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            Image("AppIconPreview")
                .resizable()
                .frame(width: 104, height: 104)
                .clipShape(RoundedRectangle(cornerRadius: 104 * 0.2237, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 14, y: 6)
                .symbolEffect(.bounce, options: .repeat(2))
            Text("语账").font(.largeTitle.bold())
            Text("说一句话，账就记好了")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text("账目只存本机 · 无账号 · 默认离线")
                .font(YZTypography.meta)
                .foregroundStyle(.tertiary)
        }
    }

    private var howTo: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("只要会说话，就会记账").font(.title2.bold())
            tipRow(icon: "mic.fill", title: "按住麦克风说", detail: "「咖啡 35」「昨天打车 48」")
            tipRow(icon: "keyboard", title: "或者直接打字", detail: "同样的自然语言")
            tipRow(icon: "hand.draw", title: "右滑确认 左滑删", detail: "金额分类都能改，改一次就记住")
            tipRow(icon: "chart.bar", title: "越用越懂你", detail: "问「这个月为什么花这么多」试试")
        }
    }

    /// 「开始之前」：隐私告知。
    ///
    /// 我们**不收集任何个人信息**，所以这不是"同意收集"的墙，而是**告知**：
    /// 数据在哪、什么时候联网、怎么删。放在最后一页（价值主张讲完之后、开始记账之前），
    /// 既尽到告知义务，也不挡在用户理解产品之前。
    private var privacyNotice: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("开始之前").font(.title2.bold())
            Text(LegalConsent.noticeReason(acceptedVersion: model.acceptedPolicyVersion))
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                noticeRow(icon: "iphone", text: "账目、小票、设置**只存在这台手机**，我们没有服务器。")
                noticeRow(icon: "person.crop.circle.badge.xmark", text: "没有账号、没有分析统计、不做跨 App 追踪。")
                noticeRow(icon: "wifi.slash", text: "联网功能**全部默认关闭、由你逐项开启**：云端 AI（Apple 免费云端模型 / 语账转发 / 你自己的服务商）、云端小票识别（你自己的百度密钥）。此外记录外币时会查一次汇率（只发货币对）。")
                noticeRow(icon: "trash", text: "「我的 → 危险区」可随时一键清空全部数据。")
            }

            NavigationLink {
                LegalDocumentScreen(title: "隐私政策", body_: LegalText.privacyPolicy)
            } label: {
                Label("查看完整隐私政策", systemImage: "doc.text")
                    .font(.subheadline)
            }
            .frame(minHeight: 44)

            Text("继续即表示你已阅读隐私政策。")
                .font(YZTypography.meta)
                .foregroundStyle(.tertiary)
        }
    }

    private func noticeRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.body).frame(width: 24)
            Text(.init(text)).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var getStarted: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("关于「智能」与边界").font(.title2.bold())
            // 期初现金：让"可放心使用"从第一秒起就不是 0（可跳过）
            VStack(alignment: .leading, spacing: 8) {
                Text("现在手头的现金大约有多少？（可选）").font(.subheadline)
                TextField("例如 5000", text: $cashYuanText)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Text("填了它，「可放心使用」立刻就有意义；跳过则从 0 开始，随时可在账本页「校准」。")
                    .font(YZTypography.meta).foregroundStyle(.tertiary)
            }
            Text("建议开启每周财务摘要：每周日晚 8 点，一条消息告诉你这周的钱去了哪。随时可在「我的」里关闭。")
            Text(LegalText.aiOptionalNotice)
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(LegalText.financialDisclaimer)
                .font(.footnote).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button {
                Task { await model.enableWeeklyPushFromOnboarding() }
            } label: {
                Label(model.weeklyPushEnabled ? "已开启每周摘要" : "开启每周摘要", systemImage: model.weeklyPushEnabled ? "checkmark.circle.fill" : "bell")
            }
            .buttonStyle(.bordered)
            Text("语音功能会在你第一次按住麦克风时请求权限。")
                .font(YZTypography.meta)
                .foregroundStyle(.tertiary)
        }
    }

    private func tipRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}
