import SwiftUI
import YuzhangDomain
import YuzhangFinance
import YuzhangProduct
import YuzhangShared

// C12-B：负债管理（信用账户条款 + 账单周期 + 最低还款 + 还债规划）。
// 纪律：这里只维护"条款与解释"，不改账本；利息/最低还款标注为估算。

struct LiabilityScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var editingAccount: Account?
    @State private var budgetText: String = ""
    @State private var budgetInitialized = false
    @State private var showAddMenu = false

    private var accountName: (AccountID) -> String {
        { id in model.accounts.first { $0.id == id }?.name ?? "账户" }
    }

    private var unconfiguredAccounts: [Account] {
        let configured = Set(model.liabilityTerms.map(\.accountID))
        return model.accounts.filter { !configured.contains($0.id) }
    }

    var body: some View {
        List {
            summarySection
            payoffPlanSection
            liabilitiesSection
            addSection
        }
        .navigationTitle("负债管理")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !budgetInitialized {
                budgetText = model.debtBudgetMinor > 0
                    ? plainYuan(model.debtBudgetMinor) : ""
                budgetInitialized = true
            }
        }
        .sheet(item: Binding(
            get: { editingAccount.map(LiabilityAccountBox.init) },
            set: { if $0 == nil { editingAccount = nil } }
        )) { box in
            LiabilityTermsEditor(
                account: box.account,
                existing: model.liabilityTerms.first { $0.accountID == box.account.id }
            )
            .environment(model)
        }
    }

    @ViewBuilder
    private var summarySection: some View {
        if let portfolio = model.liabilityPortfolio, !model.liabilityTerms.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(portfolio.headline)
                        .font(YZTypography.meta)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 18) {
                        metric("未还", YZMoney.format(minor: portfolio.totalOutstandingMinor))
                        if let limit = portfolio.totalCreditLimitMinor {
                            metric("额度", YZMoney.format(minor: limit))
                        }
                        if let apr = portfolio.weightedAPRBps {
                            metric("加权年化", String(format: "%.2f%%", Double(apr) / 100))
                        }
                    }
                    if let due = portfolio.nextDueDate {
                        Text("最近还款日：\\(due.formatted(.dateTime.month().day()))")
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            } header: {
                Text("负债全景")
            } footer: {
                Text("未还来自账本余额；额度/利率/账单日来自你登记的条款。利息与最低还款是估算。")
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(YZTypography.micro).foregroundStyle(.secondary)
            Text(value).font(YZTypography.meta.weight(.semibold)).monospacedDigit()
        }
    }

    @ViewBuilder
    private var payoffPlanSection: some View {
        Section {
            HStack {
                Text("每月还债预算")
                Spacer()
                TextField("例如 2000", text: $budgetText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .onSubmit { applyBudget() }
            }
            Picker("策略", selection: Binding(
                get: { model.debtStrategy },
                set: { model.setDebtStrategy($0) }
            )) {
                ForEach(DebtPayoffStrategy.allCases, id: \.self) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }
            if let plan = model.debtPayoffPlan {
                VStack(alignment: .leading, spacing: 4) {
                    Text(plan.note)
                        .font(YZTypography.micro)
                        .foregroundStyle(plan.feasible ? Color.secondary : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    if plan.feasible, let months = plan.months {
                        let orderText = plan.order.map { accountName($0) }.joined(separator: " → ")
                        Text("还清顺序：" + orderText)
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                        Text("约 \\(months) 个月还清；利息合计约 \\(YZMoney.format(minor: plan.totalInterestMinor))")
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("填每月能拿出来还债的钱，就能看「先还哪笔、多久还清」。")
                    .font(YZTypography.micro)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("还债规划")
        } footer: {
            Text("规划是模拟（按月计息、先最小还款再把余额集中还一笔），不自动扣款。")
        }
    }

    @ViewBuilder
    private var liabilitiesSection: some View {
        Section {
            ForEach(model.liabilityTerms, id: \.accountID) { terms in
                Button {
                    editingAccount = model.accounts.first { $0.id == terms.accountID }
                } label: {
                    liabilityRow(terms)
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await model.deleteLiabilityTerms(accountID: terms.accountID) }
                    } label: { Label("删除", systemImage: "trash") }
                }
            }
        } header: {
            Text("已登记负债")
        } footer: {
            Text("点一行可改额度/利率/账单日/还款日。负债账户的余额仍由账本交易决定。")
        }
    }

    private func liabilityRow(_ terms: LiabilityTerms) -> some View {
        let snapshot = model.liabilityPortfolio?.liabilities
            .first { $0.accountID == terms.accountID }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(accountName(terms.accountID))
                    .font(YZTypography.meta.weight(.semibold))
                Spacer()
                Text(terms.kind.displayName)
                    .font(YZTypography.micro)
                    .foregroundStyle(.secondary)
            }
            if let snapshot {
                HStack(spacing: 14) {
                    Text("未还 \\(YZMoney.format(minor: snapshot.outstandingMinor))")
                    if let available = snapshot.availableCreditMinor {
                        Text("可用 \\(YZMoney.format(minor: available))")
                    }
                    if let utilization = snapshot.utilization {
                        Text("用掉 \\(Int((utilization * 100).rounded()))%")
                    }
                }
                .font(YZTypography.micro)
                .foregroundStyle(.secondary)
                if snapshot.minimumPaymentDueMinor > 0 || snapshot.estimatedMonthlyInterestMinor > 0 {
                    Text("最低还款约 \\(YZMoney.format(minor: snapshot.minimumPaymentDueMinor)) · 利息估算约 \\(YZMoney.format(minor: snapshot.estimatedMonthlyInterestMinor))/月")
                        .font(YZTypography.micro)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Text("余额待刷新")
                    .font(YZTypography.micro)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var addSection: some View {
        Section {
            Menu {
                ForEach(unconfiguredAccounts, id: \.id) { account in
                    Button(account.name) { editingAccount = account }
                }
            } label: {
                Label("登记一笔负债条款", systemImage: "plus.circle")
            }
            .disabled(unconfiguredAccounts.isEmpty)
        } footer: {
            Text(unconfiguredAccounts.isEmpty
                 ? "所有账户都登记过了。"
                 : "给信用卡/贷款账户补上额度、账单日与利率，才能算可用额度与还债规划。")
        }
    }

    private func applyBudget() {
        let text = budgetText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        guard let yuan = Double(text), yuan >= 0,
              let minor = YuanConversion.minorUnits(fromYuan: yuan) else {
            budgetText = model.debtBudgetMinor > 0 ? plainYuan(model.debtBudgetMinor) : ""
            return
        }
        model.setDebtBudgetMinor(minor)
    }
}

/// 可编辑文本框里的"元"数字（不带 ¥/千分位）。
private func plainYuan(_ minor: Int64) -> String {
    String(format: "%.2f", Double(minor) / 100.0)
}

private struct LiabilityAccountBox: Identifiable {
    let account: Account
    var id: UUID { account.id.rawValue }
}

// MARK: - 条款编辑

private struct LiabilityTermsEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let account: Account
    let existing: LiabilityTerms?

    @State private var kind: LiabilityKind = .creditCard
    @State private var limitText = ""
    @State private var aprText = ""
    @State private var hasStatementDay = false
    @State private var statementDay = 5
    @State private var hasDueDay = false
    @State private var dueDay = 25
    @State private var minimumPercentText = ""
    @State private var minimumFloorText = ""
    @State private var initialized = false

    var body: some View {
        NavigationStack {
            Form {
                Section("负债类型") {
                    Picker("类型", selection: $kind) {
                        ForEach(LiabilityKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                }
                Section {
                    HStack {
                        Text("信用额度")
                        Spacer()
                        TextField("例如 10000", text: $limitText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("年化利率（%）")
                        Spacer()
                        TextField("例如 18.24", text: $aprText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("额度与利率")
                } footer: {
                    Text("利率按你账单上的年化利率填；填 0 表示免息分期。")
                }
                Section {
                    Toggle("有账单日", isOn: $hasStatementDay)
                    if hasStatementDay {
                        Stepper("账单日：每月 \\(statementDay) 日", value: $statementDay, in: 1...28)
                    }
                    Toggle("有还款日", isOn: $hasDueDay)
                    if hasDueDay {
                        Stepper("还款日：每月 \\(dueDay) 日", value: $dueDay, in: 1...28)
                    }
                } header: {
                    Text("账单周期")
                } footer: {
                    Text("账单日/还款日用于算当前周期与最近还款日；只支持 1–28 日（月末由日历处理）。")
                }
                Section {
                    HStack {
                        Text("最低还款（%）")
                        Spacer()
                        TextField("例如 10", text: $minimumPercentText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("最低还款下限")
                        Spacer()
                        TextField("例如 100", text: $minimumFloorText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("最低还款（可选）")
                } footer: {
                    Text("用于估算每月至少还多少；留空就不展示。")
                }
                if existing != nil {
                    Section {
                        Button("删除这条负债条款", role: .destructive) {
                            Task { await model.deleteLiabilityTerms(accountID: account.id) }
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("负债条款 · \\(account.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .onAppear { initializeIfNeeded() }
        }
    }

    private func initializeIfNeeded() {
        guard !initialized else { return }
        initialized = true
        guard let existing else { return }
        kind = existing.kind
        if let limit = existing.creditLimitMinor {
            limitText = plainYuan(limit)
        }
        aprText = String(format: "%.2f", Double(existing.aprBps) / 100)
        if let day = existing.statementDay { hasStatementDay = true; statementDay = day }
        if let day = existing.dueDay { hasDueDay = true; dueDay = day }
        if let bps = existing.minimumPaymentBps {
            minimumPercentText = String(format: "%.1f", Double(bps) / 100)
        }
        if let floor = existing.minimumPaymentMinor {
            minimumFloorText = plainYuan(floor)
        }
    }

    private func save() {
        let limit = minorValue(limitText)
        let aprPercent = Double(aprText.replacingOccurrences(of: ",", with: "")) ?? 0
        let aprBps = max(0, Int((aprPercent * 100).rounded()))
        let minPercent = Double(minimumPercentText.replacingOccurrences(of: ",", with: "") ?? "")
        let minBps = minPercent.map { max(0, Int(($0 * 100).rounded())) }
        let floor = minorValue(minimumFloorText)
        let terms = LiabilityTerms(
            accountID: account.id,
            kind: kind,
            creditLimitMinor: limit,
            aprBps: aprBps,
            statementDay: hasStatementDay ? statementDay : nil,
            dueDay: hasDueDay ? dueDay : nil,
            minimumPaymentBps: minBps,
            minimumPaymentMinor: floor,
            originalPrincipalMinor: existing?.originalPrincipalMinor,
            monthlyInstallmentMinor: existing?.monthlyInstallmentMinor,
            createdAt: existing?.createdAt ?? Date()
        )
        Task { await model.saveLiabilityTerms(terms) }
        dismiss()
    }

    private func minorValue(_ text: String) -> Int64? {
        let trimmed = text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let yuan = Double(trimmed), yuan > 0,
              let minor = YuanConversion.minorUnits(fromYuan: yuan) else { return nil }
        return minor
    }
}
