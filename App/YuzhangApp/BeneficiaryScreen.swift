import SwiftUI
import YuzhangDomain
import YuzhangShared
import YuzhangProduct

/// 「为谁花的」——身份标签报表。
///
/// 设计要点（与 `BeneficiaryReport` 的测试一一对应）：
///   · **「未归属」永远在最后一行**，即使它是 0。它消失的那一刻，
///     界面就只能拿"各人合计"冒充总支出——那正是我们明确要避免的错误展示。
///   · 顶部文案**不说"总共"**：总额在首页，这里回答的是"分给谁了"。
///   · 点进任一行看明细，明细与合计同口径（同一个 `BeneficiaryEngine`）。

/// 时间范围（报表最常用的三个视图）。
enum BeneficiaryRange: String, CaseIterable, Identifiable {
    case thisMonth, thisYear, all
    var id: String { rawValue }

    var title: String {
        switch self {
        case .thisMonth: return "本月"
        case .thisYear: return "本年"
        case .all: return "全部"
        }
    }

    func interval(now: Date, calendar: Calendar) -> DateInterval? {
        switch self {
        case .all:
            return nil
        case .thisMonth:
            guard let start = calendar.date(
                from: calendar.dateComponents([.year, .month], from: now)
            ), let end = calendar.date(byAdding: .month, value: 1, to: start) else { return nil }
            return DateInterval(start: start, end: end)
        case .thisYear:
            guard let start = calendar.date(
                from: calendar.dateComponents([.year], from: now)
            ), let end = calendar.date(byAdding: .year, value: 1, to: start) else { return nil }
            return DateInterval(start: start, end: end)
        }
    }
}

struct BeneficiaryScreen: View {
    @Environment(AppModel.self) private var model
    @State private var range: BeneficiaryRange = .thisMonth

    private var period: DateInterval? {
        range.interval(now: Date(), calendar: calendar)
    }

    /// 与账本口径一致：`SystemClock` 用的就是 `.current`，报表不能自己另取一个时区。
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    private var summary: BeneficiarySummary {
        BeneficiaryEngine.summary(
            transactions: model.transactions, tags: model.beneficiaryTags,
            currency: .cny, period: period
        )
    }

    private var rows: [BeneficiaryReportRow] {
        BeneficiaryReportBuilder.rows(for: summary)
    }

    var body: some View {
        List {
            Section {
                Picker("范围", selection: $range) {
                    ForEach(BeneficiaryRange.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
            }

            Section {
                ForEach(rows) { row in
                    NavigationLink {
                        BeneficiaryDetailScreen(
                            tagID: row.tagID, title: row.name, period: period
                        )
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: row.isUnattributed ? "questionmark.circle" : "person.crop.circle")
                                .font(YZTypography.primary)
                                .foregroundStyle(row.isUnattributed ? Color.secondary : Color.accentColor)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name).font(YZTypography.primary)
                                Text("\(row.count) 笔")
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(YZMoney.format(minor: row.amountMinor))
                                .font(.body.weight(.semibold)).monospacedDigit()
                        }
                        .frame(minHeight: 44)
                    }
                }
            } header: {
                Label("为谁花的", systemImage: YZGlyph.person2.symbol)
            } footer: {
                Text(BeneficiaryReportBuilder.headline(for: summary))
            }
        }
        .navigationTitle("为谁花的")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    BeneficiaryTagManagerScreen()
                } label: {
                    Text("管理")
                }
            }
        }
    }
}

/// 某个标签（或未归属）的明细。
struct BeneficiaryDetailScreen: View {
    @Environment(AppModel.self) private var model
    let tagID: BeneficiaryTagID?
    let title: String
    let period: DateInterval?

    private var transactions: [YuzhangDomain.Transaction] {
        BeneficiaryEngine.transactions(
            forTag: tagID, transactions: model.transactions,
            currency: .cny, period: period
        )
    }

    var body: some View {
        List {
            if transactions.isEmpty {
                // 空态要给可行动的话，而不是干巴巴一句"没有数据"
                Text(tagID == nil
                     ? "这段时间里没有未归属的支出。"
                     : "这段时间里还没有「\(title)」的支出。说一句「给\(title)买…」就会记上。")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
            } else {
                ForEach(transactions, id: \.id) { transaction in
                    // 点一笔 → 改它的归属（"这笔其实是给女儿的"）。
                    // 这是**已记账**之后的改口，所以要真的改到位并立刻反映到报表。
                    NavigationLink {
                        BeneficiaryAssignScreen(transaction: transaction)
                    } label: {
                        HStack(spacing: 12) {
                            CategoryBadge(
                                name: transaction.categoryID.map(model.categoryName) ?? CategoryFallback.name,
                                size: 26
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(transaction.rawInput ?? transaction.note ?? "支出")
                                    .font(YZTypography.meta).lineLimit(1)
                                Text(transaction.occurredAt.formatted(.dateTime.month().day()))
                                    .font(YZTypography.micro).foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Text(YZMoney.format(minor: transaction.amount.minorUnits))
                                .font(YZTypography.meta).monospacedDigit()
                            Image(systemName: YZGlyph.chevronRight.symbol)
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44)
                    }
                }
                Section {
                    HStack {
                        Text("合计").font(YZTypography.meta).foregroundStyle(.secondary)
                        Spacer()
                        Text(YZMoney.format(minor: transactions.reduce(0) { $0 + $1.amount.minorUnits }))
                            .font(YZTypography.primary.weight(.semibold)).monospacedDigit()
                    }
                }
            }
        }
        .navigationTitle(title)
    }
}


/// 给**某一笔已记账的交易**指定归属。
///
/// 为什么单独一页而不是内联菜单：这里要能**新建标签**（"这笔是给老妈的"，而"老妈"还没建过），
/// 内联菜单里塞文本输入会让记账详情页变重。
struct BeneficiaryAssignScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let transaction: YuzhangDomain.Transaction
    @State private var newTagName = ""

    private var currentTagID: BeneficiaryTagID? {
        // 从最新账本里读，避免用调用方传入的旧快照（改完再进来要显示新值）
        model.transactions.first { $0.id == transaction.id }?.beneficiaryTagID
    }

    var body: some View {
        List {
            Section {
                row(name: BeneficiaryReportBuilder.unattributedName, tagID: nil)
                ForEach(model.beneficiaryTags, id: \.id) { tag in
                    row(name: tag.name, tagID: tag.id)
                }
            } header: {
                Text("这笔算给谁")
            } footer: {
                Text("归属只影响「为谁花的」报表，**不会改动金额**。"
                     + "共享开销（超市、水电）留成「未归属」就好。")
            }

            Section {
                HStack {
                    TextField("新标签，比如「老妈」", text: $newTagName)
                        .frame(minHeight: 44)
                    Button("新建并选中") {
                        Task {
                            await model.addBeneficiaryTag(named: newTagName)
                            if let created = model.beneficiaryTags.first(where: { $0.name == newTagName
                                .trimmingCharacters(in: .whitespacesAndNewlines) }) {
                                await model.setBeneficiary(of: transaction, to: created.id)
                            }
                            newTagName = ""
                        }
                    }
                    .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } footer: {
                Text("新标签建好后会立刻选中。")
            }
        }
        .navigationTitle("改归属")
    }

    @ViewBuilder
    private func row(name: String, tagID: BeneficiaryTagID?) -> some View {
        Button {
            Task {
                await model.setBeneficiary(of: transaction, to: tagID)
                dismiss()
            }
        } label: {
            HStack {
                Text(name)
                Spacer()
                if currentTagID == tagID {
                    Image(systemName: YZGlyph.checkmark.symbol).foregroundStyle(Color.accentColor)
                }
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }
}

/// 标签管理（新建 / 改名 / 删除）。
///
/// 删除时**必须说清"账目不会丢"**——否则用户不敢删（他会以为连账目一起删了）。
struct BeneficiaryTagManagerScreen: View {
    @Environment(AppModel.self) private var model
    @State private var newTagName = ""
    @State private var renameTarget: BeneficiaryTag?
    @State private var renameText = ""
    @State private var deleteTarget: BeneficiaryTag?

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("新标签，比如「儿子」", text: $newTagName)
                        .frame(minHeight: 44)
                    Button("添加") {
                        Task {
                            await model.addBeneficiaryTag(named: newTagName)
                            newTagName = ""
                        }
                    }
                    .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } footer: {
                Text("不用手动建也行——说「给儿子买书 68」会自动认出来并建好。")
            }

            Section {
                if model.beneficiaryTags.isEmpty {
                    Text("还没有标签。")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                } else {
                    ForEach(model.beneficiaryTags, id: \.id) { tag in
                        HStack {
                            Text(tag.name).frame(minHeight: 44)
                            Spacer()
                            Button("改名") { renameTarget = tag; renameText = tag.name }
                                .buttonStyle(.borderless)
                            Button("删除", role: .destructive) { deleteTarget = tag }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("现有标签")
            } footer: {
                Text("改名会让历史账目一起显示新名字（引用的是同一个标签）。"
                     + "删除标签**不会删掉任何账目**，那些支出会回到「未归属」。")
            }
        }
        .navigationTitle("身份标签")
        .alert("改名", isPresented: Binding(
            get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("标签名", text: $renameText)
            Button("保存") {
                if let target = renameTarget {
                    Task { await model.renameBeneficiaryTag(target, to: renameText) }
                }
                renameTarget = nil
            }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
        .alert("删除「\(deleteTarget?.name ?? "")」？", isPresented: Binding(
            get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let target = deleteTarget {
                    Task { await model.deleteBeneficiaryTag(target) }
                }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("原来归给它的账目都会保留，只是变成「未归属」。")
        }
    }
}

/// 确认卡上的归属选择（**待确认**的草稿，还没落库）。
///
/// 与 `BeneficiaryAssignScreen` 分开：那个改的是**已记账**的交易（走 store），
/// 这个只改草稿上的选择（走 AppModel 的 pendingDrafts），确认时才写库。
/// 两件事的时机不同，混在一个视图里会让"到底改了没有"变得含糊。
struct PendingBeneficiaryPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let entryID: UUID

    private var currentTagID: BeneficiaryTagID? {
        model.pendingDrafts.first { $0.id == entryID }?.beneficiaryTagID
    }

    private var isSuppressed: Bool {
        model.pendingDrafts.first { $0.id == entryID }?.suppressBeneficiary ?? false
    }

    var body: some View {
        List {
            Section {
                option(name: BeneficiaryReportBuilder.unattributedName, tagID: nil)
                ForEach(model.beneficiaryTags, id: \.id) { tag in
                    option(name: tag.name, tagID: tag.id)
                }
                if model.beneficiaryTags.isEmpty {
                    Text("还没有标签。先用「给儿子买书 68」这样说一次，会自动建好；"
                         + "也可以去「为谁花的 → 管理」里手动建。")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            } header: {
                Text("这笔算给谁")
            } footer: {
                Text("不选也没关系——它会计入「未归属」，共享开销通常就在那里。")
            }
        }
        .navigationTitle("分给谁")
    }

    @ViewBuilder
    private func option(name: String, tagID: BeneficiaryTagID?) -> some View {
        Button {
            model.setPendingBeneficiary(entryID, tagID: tagID)
            dismiss()
        } label: {
            HStack {
                Text(name)
                Spacer()
                if tagID == nil ? isSuppressed : currentTagID == tagID {
                    Image(systemName: YZGlyph.checkmark.symbol).foregroundStyle(Color.accentColor)
                }
            }
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }
}
