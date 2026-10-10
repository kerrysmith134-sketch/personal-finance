import SwiftUI
import YuzhangProduct
import UserNotifications

// 首次启动引导（PRD §9 Cold Start UX：Time to Financial Value < 60 秒）。
// 只问最少的问题；权限按需请求（语音在首次按住麦克风时请求，通知在开启周报时请求）。
// 一分钟内必须让用户完成第一笔记账（本页结束后直接进入首页输入框，已聚焦）。

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var page = 0

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            switch page {
            case 0:
                welcome
            case 1:
                howTo
            default:
                getStarted
            }
            Spacer()
            Button(page < 2 ? "继续" : "开始记账") {
                if page < 2 {
                    Haptics.selection()
                    withAnimation { page += 1 }
                } else {
                    Haptics.success()
                    model.completeOnboarding()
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
            Text("数据只存本机 · 无账号 · 不上传")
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

    private var getStarted: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("最后一件事").font(.title2.bold())
            Text("建议开启每周财务摘要：每周日晚 8 点，一条消息告诉你这周的钱去了哪。随时可在「我的」里关闭。")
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
