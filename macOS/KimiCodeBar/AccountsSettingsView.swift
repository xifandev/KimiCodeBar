import SwiftUI

// MARK: - 账号设置页

/// 设置窗口「账号管理」页：统一管理全部账号（列表 / 面板显示开关 / 设主 / 重命名 / 删除 / 重新授权 / 添加账号）。
/// 添加账号统一走「添加账号」弹窗选择平台。
/// 数据全部来自 KimiCodeBarModel.shared（统一账号管理数据层）。
struct AccountsSettingsView: View {
    @StateObject private var model = KimiCodeBarModel.shared
    @StateObject private var languageManager = LanguageManager.shared
    @StateObject private var miniMaxManager = MiniMaxAccountManager.shared
    @StateObject private var aStudioManager = AStudioAccountManager.shared

    // 重命名弹窗状态
    @State private var renamingAccount: KimiAccount?
    @State private var renameText = ""
    @State private var renamePhoneText = ""
    @State private var showRenameAlert = false

    // 删除确认弹窗状态
    @State private var accountPendingDeletion: KimiAccount?
    @State private var showDeleteConfirm = false

    // 添加账号：弹窗触发（弹窗内部自管平台选择 / API Key 表单 / 提交状态）
    @State private var showAddAccountSheet = false

    // 修改 API Key 弹窗状态
    @State private var editingKeyAccount: KimiAccount?
    @State private var editKeyInput = ""
    @State private var showEditKeyAlert = false
    @State private var editKeyError: String?

    // 分组折叠状态：多账号服务商默认折叠，点卡头展开（仅会话内记忆，不落盘）
    @State private var expandedProviders: Set<AccountProvider> = []
    @State private var hoveredProviderHeader: AccountProvider?
    @State private var hoveredVisibilityProvider: AccountProvider?

    /// 按服务商分组（保持账号原始顺序），多账号的组渲染成折叠卡，单账号平铺
    private var providerSections: [(provider: AccountProvider, accounts: [KimiAccount])] {
        var order: [AccountProvider] = []
        var grouped: [AccountProvider: [KimiAccount]] = [:]
        for account in model.accounts {
            if grouped[account.provider] == nil { order.append(account.provider) }
            grouped[account.provider, default: []].append(account)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    /// 独立刷新轨道的登录失效状态同步到账号行，设置页才能显示「登录失效」。
    private func accountState(for account: KimiAccount) -> KimiAccountState {
        switch account.provider {
        case .minimaxCode:
            return miniMaxManager.unauthorizedIDs.contains(account.id)
                ? .unauthorized
                : (model.accountStates[account.id] ?? .idle)
        case .aStudio:
            return aStudioManager.unauthorizedIDs.contains(account.id)
                ? .unauthorized
                : (model.accountStates[account.id] ?? .idle)
        default:
            return model.accountStates[account.id] ?? .idle
        }
    }

    /// 单个账号行（平铺与折叠组内共用）
    private func accountRowView(_ account: KimiAccount) -> some View {
        AccountRow(
            displayName: model.displayName(for: account),
            provider: account.provider,
            phone: account.phone,
            credential: account.credential,
            isPrimary: account.id == model.primaryAccountID,
            state: accountState(for: account),
            membershipLevel: model.accountQuotas[account.id]?.membershipLevel,
            reauthorizeDisabled: model.oauthLoginInProgress,
            isVisible: account.isVisible,
            onToggleVisible: { model.setAccountVisible(account.id, isVisible: $0) },
            onRename: {
                renamingAccount = account
                renamePhoneText = account.phone ?? ""
                if let alias = account.alias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
                    renameText = alias
                } else {
                    renameText = model.displayName(for: account)
                }
                showRenameAlert = true
            },
            onDelete: {
                accountPendingDeletion = account
                showDeleteConfirm = true
            },
            onReauthorize: { model.reauthorizeAccount(account.id) },
            onEditKey: {
                editingKeyAccount = account
                editKeyInput = ""
                showEditKeyAlert = true
            }
        )
    }

    /// 折叠组卡头：服务商 logo + 名称 + 账号数（异常数）+ 全部显示/隐藏快捷按钮 + 展开箭头
    private func providerGroupHeader(_ section: (provider: AccountProvider, accounts: [KimiAccount])) -> some View {
        let isExpanded = expandedProviders.contains(section.provider)
        let isHovered = hoveredProviderHeader == section.provider
        let isHoveredVisibility = hoveredVisibilityProvider == section.provider
        let allHidden = section.accounts.allSatisfy { !$0.isVisible }
        let unauthorizedCount = section.accounts.filter {
            if case .unauthorized = accountState(for: $0) { return true }
            return false
        }.count

        let toggleExpand: () -> Void = {
            withAnimation(.easeInOut(duration: 0.2)) {
                if isExpanded {
                    expandedProviders.remove(section.provider)
                } else {
                    expandedProviders.insert(section.provider)
                }
            }
        }

        return HStack(spacing: 10) {
            Button(action: toggleExpand) {
                HStack(spacing: 10) {
                    Image(section.provider.logoImageName)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20)

                    Text(section.provider.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.kimiTextPrimary)

                    LText("%d 个账号", section.accounts.count)
                        .font(.system(size: 11))
                        .foregroundStyle(.kimiTextTertiary)

                    if unauthorizedCount > 0 {
                        LText("%d 个异常", unauthorizedCount)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .cursor(.pointingHand)

            Button {
                model.setProviderAccountsVisible(provider: section.provider, isVisible: allHidden)
            } label: {
                LText(allHidden ? "全部显示" : "全部隐藏")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isHoveredVisibility ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.kimiTextPrimary.opacity(isHoveredVisibility ? 0.14 : 0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .cursor(.pointingHand)
            .help(languageManager.tr("一键切换该服务商全部账号在主面板的显示状态"))
            .onHover { hovering in
                hoveredVisibilityProvider = hovering ? section.provider : nil
            }

            Button(action: toggleExpand) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isExpanded ? Color.kimiBlue : Color.kimiTextTertiary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .frame(width: 20, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .cursor(.pointingHand)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.kimiTextPrimary.opacity((isHovered || isExpanded) ? 0.05 : 0))
        .onHover { hovering in
            hoveredProviderHeader = hovering ? section.provider : nil
        }
    }

    private var coreContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 顶部标题 + 添加账号按钮
                HStack(spacing: 16) {
                    LText("账号管理")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.kimiTextPrimary)

                    Spacer()

                    AccountPrimaryButton(
                        title: languageManager.tr("添加账号"),
                        disabled: model.oauthLoginInProgress
                    ) {
                        showAddAccountSheet = true
                    }
                }

                // 授权中 / 授权失败提示
                if model.oauthLoginInProgress, let auth = model.oauthDeviceAuth {
                    SettingsCard {
                        AddAccountAuthorizingView(auth: auth)
                    }
                }

                if let error = model.oauthLoginError {
                    SettingsCard {
                        ErrorMessageView(message: error)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }

                // 账号列表：按服务商分组，多账号服务商收进折叠卡，单账号平铺
                if model.accounts.isEmpty {
                    SettingsCard {
                        emptyState
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(providerSections, id: \.provider) { section in
                            if section.accounts.count > 1 {
                                SettingsCard {
                                    VStack(spacing: 0) {
                                        providerGroupHeader(section)

                                        if expandedProviders.contains(section.provider) {
                                            ForEach(section.accounts) { account in
                                                SettingsCardDivider()
                                                accountRowView(account)
                                            }
                                        }
                                    }
                                }
                            } else if let account = section.accounts.first {
                                SettingsCard {
                                    accountRowView(account)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 44)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.kimiPanelBackground)
        .alert(LanguageManager.tr("删除账号"), isPresented: $showDeleteConfirm) {
            Button(LanguageManager.tr("删除"), role: .destructive) {
                if let account = accountPendingDeletion {
                    model.removeAccount(account.id)
                }
            }
            Button(LanguageManager.tr("取消"), role: .cancel) {}
        } message: {
            if let account = accountPendingDeletion {
                Text(LanguageManager.tr(
                    "确定删除「%1$@」吗？只会删除 Bar 中保存的授权，不影响对应客户端的登录状态。",
                    arguments: [model.displayName(for: account)]
                ))
            }
        }
        .alert(LanguageManager.tr("修改 API Key"), isPresented: $showEditKeyAlert) {
            SecureField(editingKeyAccount?.provider == .deepseek ? "sk-..." : "sk-kimi-...", text: $editKeyInput)
            Button(LanguageManager.tr("保存")) {
                if let account = editingKeyAccount {
                    let key = editKeyInput
                    Task {
                        if let error = await model.updateApiKey(for: account.id, key: key) {
                            editKeyError = error
                        }
                    }
                }
            }
            Button(LanguageManager.tr("取消"), role: .cancel) {}
        } message: {
            Text(LanguageManager.tr("输入新的 API Key，验证通过后立即生效。"))
        }
    }

    var body: some View {
        coreContent
            .sheet(isPresented: $showAddAccountSheet) {
                AddAccountSheet(
                    onOAuthStart: {
                        showAddAccountSheet = false
                        model.startOAuthLogin()
                    },
                    onDismiss: { showAddAccountSheet = false }
                )
                .environmentObject(model)
            }
            .alert(LanguageManager.tr("重命名账号"), isPresented: $showRenameAlert) {
                TextField(LanguageManager.tr("别名"), text: $renameText)
                if renamingAccount?.supportsPhoneNote == true {
                    TextField(LanguageManager.tr("手机号"), text: $renamePhoneText)
                }
                Button(LanguageManager.tr("保存")) {
                    if let account = renamingAccount {
                        model.renameAccount(account.id, alias: renameText)
                        if account.supportsPhoneNote {
                            model.setAccountPhone(account.id, phone: renamePhoneText)
                        }
                    }
                }
                Button(LanguageManager.tr("取消"), role: .cancel) {}
            } message: {
                if renamingAccount?.supportsPhoneNote == true {
                    Text(LanguageManager.tr("为该账号设置便于区分的别名和备注手机号，手机号可留空。"))
                } else {
                    Text(LanguageManager.tr("为该账号设置一个便于区分的别名，留空则恢复默认名称。"))
                }
            }
            .alert(LanguageManager.tr("修改失败"), isPresented: Binding(
                get: { editKeyError != nil },
                set: { if !$0 { editKeyError = nil } }
            )) {
                Button(LanguageManager.tr("好"), role: .cancel) {}
            } message: {
                if let editKeyError {
                    Text(editKeyError)
                }
            }
    }

    // MARK: 空状态

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.kimiTextTertiary)

            LText("还没有添加账号")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.kimiTextPrimary)

            LText("添加账号后，即可在菜单栏查看各账号的配额使用情况")
                .font(.system(size: 12))
                .foregroundStyle(.kimiTextSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}

// MARK: - 添加账号弹窗

/// 「添加账号」独立弹窗：一页铺开，不分步导航。
/// 上方选平台（当前 Kimi Code / DeepSeek，预留扩展位），下方按平台动态渲染：
/// - Kimi Code：OAuth 授权 / API Key 两种方式卡片，选 API Key 后展开 Key 输入区
/// - DeepSeek：仅 API Key，跳过方式选择直接给 Key 输入区
/// 提交成功或取消都关闭弹窗；OAuth 触发后由父视图接管（弹窗先关闭）。
private struct AddAccountSheet: View {
    /// OAuth 触发：父视图关闭弹窗 + 启动 OAuth 流程
    let onOAuthStart: () -> Void
    /// 取消 / 提交成功后关闭
    let onDismiss: () -> Void

    @EnvironmentObject private var model: KimiCodeBarModel
    @StateObject private var languageManager = LanguageManager.shared

    @State private var selectedProvider: AccountProvider = .kimi
    /// Kimi Code 选中「API Key 登录」方式后展开输入区；DeepSeek 始终展开
    @State private var kimiMethodSelected: AuthMethod? = nil
    @State private var apiKeyInput = ""
    @State private var apiKeyAlias = ""
    @State private var isAddingApiKey = false
    @State private var apiKeyError: String?
    @State private var isReadingQoder = false
    @State private var isHoveredQoderRead = false
    @State private var isHoveredQoderCancel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 标题区
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(providerBadgeBackground)

                    providerLogo(selectedProvider)
                        .padding(5)
                }
                .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 1) {
                    LText("添加账号")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.kimiTextPrimary)

                    LText("选择平台与登录方式")
                        .font(.system(size: 11))
                        .foregroundStyle(.kimiTextSecondary)
                }

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.kimiTextSecondary)
                        .frame(width: 24, height: 24)
                        .background(Color.kimiTextPrimary.opacity(0.06))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            SettingsCardDivider()

            // 平台选择区
            VStack(alignment: .leading, spacing: 8) {
                LText("选择平台")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.kimiTextSecondary)

                // 2 列网格布局，超过 2 个平台自动换行；当前 3 个 → 2×2，第三格留空
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10)
                    ],
                    spacing: 10
                ) {
                    ForEach(AccountProvider.allCases) { provider in
                        providerCard(provider)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            SettingsCardDivider()

            // 动态内容区：按平台切换
            VStack(alignment: .leading, spacing: 10) {
                Text(dynamicSectionTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.kimiTextSecondary)

                if selectedProvider == .workbuddy {
                    workBuddyAddEntry
                } else if selectedProvider == .qoderCN {
                    qoderAddEntry
                } else if selectedProvider == .codex {
                    CodexAccountPicker(onDismiss: onDismiss)
                } else if selectedProvider == .minimaxCode {
                    miniMaxAddEntry
                } else if selectedProvider == .aStudio {
                    aStudioAddEntry
                } else if selectedProvider == .deepseek {
                    apiKeyInputArea
                } else if selectedProvider == .antigravity {
                    antigravityAddEntry
                } else {
                    // Kimi Code：方式卡片 + 选中 API Key 时展开输入区
                    VStack(spacing: 8) {
                        ForEach(selectedProvider.supportedAuthMethods, id: \.self) { method in
                            SettingsOptionCard(
                                title: methodTitle(method),
                                subtitle: methodSubtitle(method),
                                iconName: method == .oauth ? "person.badge.key" : "key",
                                isSelected: kimiMethodSelected == method
                            ) {
                                handleKimiMethodTap(method)
                            }
                        }

                        if kimiMethodSelected == .apiKey {
                            apiKeyInputArea
                                .padding(.top, 4)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            if let apiKeyError {
                SettingsCardDivider()
                ErrorMessageView(message: apiKeyError)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
        }
        .frame(width: 440)
        .background(Color.kimiCardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: 平台卡片

    private func providerCard(_ provider: AccountProvider) -> some View {
        let isSelected = selectedProvider == provider
        return Button(action: {
            selectedProvider = provider
            // 切换平台时重置 Kimi 的方式选择与错误
            kimiMethodSelected = nil
            apiKeyError = nil
        }) {
            HStack(spacing: 10) {
                providerLogo(provider)
                    .frame(width: 22, height: 22)
                    .padding(3)
                    .background(
                        Circle().fill(isSelected ? Color.kimiBlue.opacity(0.12) : Color.kimiTextPrimary.opacity(0.06))
                    )

                Text(provider.displayName)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(.kimiTextPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 4)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? .kimiBlue : .kimiTextTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected
                          ? Color.kimiBlue.opacity(0.08)
                          : Color.kimiTextPrimary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? Color.kimiBlue.opacity(0.5) : Color.kimiTextPrimary.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
    }

    @ViewBuilder
    private func providerLogo(_ provider: AccountProvider) -> some View {
        Image(provider.logoImageName)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
    }

    // MARK: Kimi 方式处理

    private func handleKimiMethodTap(_ method: AuthMethod) {
        if method == .oauth {
            onOAuthStart()
        } else {
            kimiMethodSelected = .apiKey
            apiKeyError = nil
        }
    }

    private func methodTitle(_ method: AuthMethod) -> String {
        switch method {
        case .oauth: return languageManager.tr("授权登录")
        case .apiKey: return languageManager.tr("API Key 登录")
        case .localRead: return languageManager.tr("读取本地")
        }
    }

    private func methodSubtitle(_ method: AuthMethod) -> String {
        switch method {
        case .oauth: return languageManager.tr("浏览器授权，推荐")
        case .apiKey: return languageManager.tr("手动填写 API Key")
        case .localRead: return languageManager.tr("无需输入，自动读取")
        }
    }

    /// 弹窗标题图标底色：跟随平台品牌色
    private var providerBadgeBackground: Color {
        switch selectedProvider {
        case .kimi:
            return .kimiTextPrimary.opacity(0.08)
        case .deepseek:
            return Color(red: 0.34, green: 0.53, blue: 1.00).opacity(0.10)
        case .workbuddy:
            return Color(red: 0.42, green: 0.30, blue: 1.00).opacity(0.10)
        case .antigravity:
            return Color(red: 0.20, green: 0.60, blue: 0.86).opacity(0.10)
        case .qoderCN:
            return Color(red: 0.30, green: 0.52, blue: 0.91).opacity(0.10)
        case .codex:
            return .kimiTextPrimary.opacity(0.08)
        case .minimaxCode:
            return Color(red: 0.35, green: 0.45, blue: 1.00).opacity(0.10)
        case .aStudio:
            return Color(red: 0.38, green: 0.32, blue: 0.95).opacity(0.10)
        }
    }

    /// 动态内容区的章节标题
    private var dynamicSectionTitle: String {
        switch selectedProvider {
        case .deepseek: return languageManager.tr("输入 DeepSeek API Key")
        case .workbuddy: return languageManager.tr("选择登录方式")
        case .antigravity: return languageManager.tr("登录 Google 账号")
        case .kimi: return languageManager.tr("选择登录方式")
        case .qoderCN: return languageManager.tr("选择添加方式")
        case .codex: return languageManager.tr("从 Codex CLI 和 OpenCode 读取")
        case .minimaxCode: return languageManager.tr("选择添加方式")
        case .aStudio: return languageManager.tr("选择添加方式")
        }
    }


    @State private var isReadingWorkBuddy = false

    private var workBuddyAddEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.kimiTextTertiary)
                LText("从 WorkBuddy 桌面端读取")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.kimiTextSecondary)
            }

            LText("需先在 WorkBuddy 客户端登录目标账号，再点下方按钮读取本地登录信息。")
                .font(.system(size: 11))
                .foregroundStyle(.kimiTextTertiary)

            HStack(spacing: 10) {
                Button(action: { submitWorkBuddyAdd() }) {
                    Text(isReadingWorkBuddy ? languageManager.tr("读取中…") : languageManager.tr("读取本地"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .disabled(isReadingWorkBuddy)

                if isReadingWorkBuddy {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                Button(action: onDismiss) {
                    Text(languageManager.tr("取消"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .disabled(isReadingWorkBuddy)
            }

            if let apiKeyError {
                ErrorMessageView(message: apiKeyError)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func submitWorkBuddyAdd() {
        isReadingWorkBuddy = true
        Task {
            let error = await MainActor.run {
                KimiCodeBarModel.shared.addWorkBuddyAccount()
            }
            isReadingWorkBuddy = false
            if let error {
                apiKeyError = error
            } else {
                onDismiss()
            }
        }
    }

    private var qoderAddEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            LText("从本机客户端读取")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.kimiTextSecondary)

            LText("需先在 Qoder CN 客户端登录目标账号，再读取本机加密登录态。令牌只在内存中用于查询积分和签到。")
                .font(.system(size: 11))
                .foregroundStyle(.kimiTextTertiary)

            keychainNotice

            HStack(spacing: 10) {
                Button(action: submitQoderAdd) {
                    Text(isReadingQoder ? languageManager.tr("读取中…") : languageManager.tr("读取本机"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHoveredQoderRead ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(isHoveredQoderRead ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { isHoveredQoderRead = $0 }
                .cursor(isReadingQoder ? .arrow : .pointingHand)
                .disabled(isReadingQoder)

                if isReadingQoder { ProgressView().controlSize(.small) }
                Spacer()
                Button(action: onDismiss) {
                    Text(languageManager.tr("取消"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHoveredQoderCancel ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(isHoveredQoderCancel ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { isHoveredQoderCancel = $0 }
                .cursor(isReadingQoder ? .arrow : .pointingHand)
                .disabled(isReadingQoder)
            }
        }
    }

    private func submitQoderAdd() {
        isReadingQoder = true
        Task {
            let error = await KimiCodeBarModel.shared.addQoderCNAccount()
            isReadingQoder = false
            if let error { apiKeyError = error } else { onDismiss() }
        }
    }

    /// 钥匙串授权提醒：Qoder 走本机加密登录态读取，macOS 会弹授权窗。
    /// 提前告知并建议「始终允许」（一次授权永久生效，避免每次启动重复索要密码）。
    private var keychainNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "key.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
            LText("读取时会弹出钥匙串授权，建议点「始终允许」")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.kimiTextPrimary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: MiniMax Code 添加入口

    /// MiniMax Code 平台添加入口：读取本机 ~/.minimax/auth 下的 Shared MCode OAuth 凭据。
    /// 明文 JSON，不触发钥匙串授权弹窗。
    @State private var isReadingMiniMax = false
    @State private var isHoveredMiniMaxRead = false
    @State private var isHoveredMiniMaxCancel = false

    private var miniMaxAddEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            LText("从本机客户端读取")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.kimiTextSecondary)

            LText("需先在 MiniMax Code 客户端登录目标账号，再读取本机登录态。读取后自动查询积分并每日签到。")
                .font(.system(size: 11))
                .foregroundStyle(.kimiTextTertiary)

            HStack(spacing: 10) {
                Button(action: submitMiniMaxAdd) {
                    Text(isReadingMiniMax ? languageManager.tr("读取中…") : languageManager.tr("读取本机"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHoveredMiniMaxRead ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(isHoveredMiniMaxRead ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { isHoveredMiniMaxRead = $0 }
                .cursor(isReadingMiniMax ? .arrow : .pointingHand)
                .disabled(isReadingMiniMax)

                if isReadingMiniMax { ProgressView().controlSize(.small) }
                Spacer()
                Button(action: onDismiss) {
                    Text(languageManager.tr("取消"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHoveredMiniMaxCancel ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(isHoveredMiniMaxCancel ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { isHoveredMiniMaxCancel = $0 }
                .cursor(isReadingMiniMax ? .arrow : .pointingHand)
                .disabled(isReadingMiniMax)
            }

            if let apiKeyError {
                ErrorMessageView(message: apiKeyError)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func submitMiniMaxAdd() {
        isReadingMiniMax = true
        Task {
            let error = await KimiCodeBarModel.shared.addMiniMaxCodeAccount()
            isReadingMiniMax = false
            if let error { apiKeyError = error } else { onDismiss() }
        }
    }

    // MARK: AStudio 添加入口

    /// AStudio 平台添加入口：读取本机 ~/.acode 下的桌面端会话文件。
    /// 明文 JSON，不触发钥匙串授权弹窗。
    @State private var isReadingAStudio = false
    @State private var isHoveredAStudioRead = false
    @State private var isHoveredAStudioCancel = false

    private var aStudioAddEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            LText("从本机客户端读取")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.kimiTextSecondary)

            LText("需先在 AStudio 客户端登录目标账号，再读取本机登录态。读取后自动查询积分并每日领取登录积分。")
                .font(.system(size: 11))
                .foregroundStyle(.kimiTextTertiary)

            HStack(spacing: 10) {
                Button(action: submitAStudioAdd) {
                    Text(isReadingAStudio ? languageManager.tr("读取中…") : languageManager.tr("读取本机"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHoveredAStudioRead ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(isHoveredAStudioRead ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { isHoveredAStudioRead = $0 }
                .cursor(isReadingAStudio ? .arrow : .pointingHand)
                .disabled(isReadingAStudio)

                if isReadingAStudio { ProgressView().controlSize(.small) }
                Spacer()
                Button(action: onDismiss) {
                    Text(languageManager.tr("取消"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isHoveredAStudioCancel ? Color.kimiTextPrimary : Color.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.kimiTextPrimary.opacity(isHoveredAStudioCancel ? 0.14 : 0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .onHover { isHoveredAStudioCancel = $0 }
                .cursor(isReadingAStudio ? .arrow : .pointingHand)
                .disabled(isReadingAStudio)
            }

            if let apiKeyError {
                ErrorMessageView(message: apiKeyError)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func submitAStudioAdd() {
        isReadingAStudio = true
        Task {
            let error = await KimiCodeBarModel.shared.addAStudioAccount()
            isReadingAStudio = false
            if let error { apiKeyError = error } else { onDismiss() }
        }
    }

    // MARK: Antigravity 添加入口

    @State private var isLoggingInAntigravity = false

    private var antigravityAddEntry: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.kimiTextTertiary)
                LText("点击下方按钮将在默认浏览器中打开 Google 授权页面，授权完成后自动添加该 Antigravity 账号。")
                    .font(.system(size: 12))
                    .foregroundStyle(.kimiTextSecondary)
            }
            .padding(10)
            .background(Color.kimiTextPrimary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 10) {
                AccountPrimaryButton(
                    title: isLoggingInAntigravity ? languageManager.tr("授权中…") : languageManager.tr("使用 Google 登录"),
                    disabled: isLoggingInAntigravity,
                    action: { submitAntigravityOAuth() }
                )

                if isLoggingInAntigravity {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                Button(action: onDismiss) {
                    Text(languageManager.tr("取消"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .disabled(isLoggingInAntigravity)
            }
        }
    }

    private func submitAntigravityOAuth() {
        isLoggingInAntigravity = true
        apiKeyError = nil
        Task {
            let error = await KimiCodeBarModel.shared.startAntigravityOAuthLogin()
            await MainActor.run {
                isLoggingInAntigravity = false
                if let error {
                    apiKeyError = error
                } else {
                    onDismiss()
                }
            }
        }
    }

    // MARK: API Key 输入区

    private var apiKeyInputArea: some View {
        VStack(alignment: .leading, spacing: 10) {
            SecureField(selectedProvider == .kimi ? "sk-kimi-..." : "sk-...", text: $apiKeyInput)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.kimiTextPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.kimiTextPrimary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            TextField(LanguageManager.tr("别名（可选）"), text: $apiKeyAlias)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.kimiTextPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.kimiTextPrimary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 10) {
                AccountPrimaryButton(
                    title: isAddingApiKey ? languageManager.tr("验证中…") : languageManager.tr("确认新增"),
                    disabled: apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingApiKey
                ) {
                    submitApiKey()
                }

                if isAddingApiKey {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                Button(action: onDismiss) {
                    Text(languageManager.tr("取消"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.kimiTextSecondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .disabled(isAddingApiKey)
            }
        }
    }

    // MARK: 提交

    private func submitApiKey() {
        isAddingApiKey = true
        apiKeyError = nil
        let provider = selectedProvider
        let key = apiKeyInput
        let alias = apiKeyAlias.isEmpty ? nil : apiKeyAlias
        Task {
            let error = await model.addApiKeyAccount(provider: provider, key: key, alias: alias)
            isAddingApiKey = false
            if let error {
                apiKeyError = error
            } else {
                onDismiss()
            }
        }
    }
}

// MARK: - 本机 ChatGPT 账号

private struct CodexAccountPicker: View {
    let onDismiss: () -> Void

    @EnvironmentObject private var model: KimiCodeBarModel
    @StateObject private var languageManager = LanguageManager.shared
    @State private var accounts: [CodexLocalAccount] = []
    @State private var selection: Set<String> = []
    @State private var hoveredID: String?
    @State private var readError: String?
    @State private var failures: [String: String] = [:]
    @State private var operation: Task<Void, Never>?

    private var isBusy: Bool { operation != nil }
    private var savedIDs: Set<String> {
        Set(model.accounts.compactMap { $0.codexCredential?.identity })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if accounts.isEmpty {
                LText("可同时添加多个 ChatGPT 账号查看额度。登录由原客户端管理，读取不会切换账号。")
                    .font(.system(size: 11))
                    .foregroundStyle(.kimiTextTertiary)
            } else {
                LText("勾选要查看额度的账号。再次选择已添加的账号会更新登录来源，保留原有设置。")
                    .font(.system(size: 11))
                    .foregroundStyle(.kimiTextSecondary)
                if accounts.count > 3 {
                    ScrollView { accountRows }.frame(height: 120)
                } else {
                    accountRows
                }
            }

            if let readError { ErrorMessageView(message: readError) }

            HStack(spacing: 10) {
                if !accounts.isEmpty {
                    AccountPrimaryButton(
                        title: isBusy ? languageManager.tr("验证中…") : languageManager.tr("添加所选（%@）", "\(selection.count)"),
                        disabled: selection.isEmpty || isBusy
                    ) {
                        let selected = accounts.filter { selection.contains($0.id) }
                        operation = Task { await submit(selected) }
                    }
                }
                AccountActionButton(
                    title: languageManager.tr(accounts.isEmpty ? "读取本机" : "重新读取"),
                    disabled: isBusy, action: scan
                )
                if isBusy { ProgressView().controlSize(.small) }
                Spacer()
                AccountActionButton(title: languageManager.tr("取消")) {
                    operation?.cancel()
                    onDismiss()
                }
            }
        }
        .onDisappear { operation?.cancel() }
    }

    private var accountRows: some View {
        VStack(spacing: 6) {
            ForEach(accounts) { account in
                let isHovered = hoveredID == account.id && !isBusy
                Toggle(isOn: Binding(
                    get: { selection.contains(account.id) },
                    set: { checked in
                        if checked { selection.insert(account.id) } else { selection.remove(account.id) }
                    }
                )) {
                    HStack(spacing: 6) {
                        Text(account.credential.displayName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.kimiTextPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(sourceLabel(account))
                            .font(.system(size: 10))
                            .foregroundStyle(account.activeInOpenCode ? Color.kimiBlue : Color.kimiTextSecondary)
                        if savedIDs.contains(account.id) {
                            StatusTag(text: languageManager.tr("已添加"), color: .kimiTextSecondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .toggleStyle(.checkbox)
                .padding(8)
                .background(Color.kimiTextPrimary.opacity(isHovered ? 0.12 : 0.05))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .disabled(isBusy)
                .opacity(isBusy ? 0.6 : 1)
                .cursor(isBusy ? .arrow : .pointingHand)
                .onHover { hoveredID = $0 ? account.id : nil }

                if let failure = failures[account.id] {
                    Text(failure)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func sourceLabel(_ account: CodexLocalAccount) -> String {
        let openCode = account.activeInOpenCode ? languageManager.tr("OpenCode 在用") : "OpenCode"
        switch account.credential.source {
        case .codexCLI: return "Codex CLI"
        case .openCode: return openCode
        case .both: return "Codex CLI + \(openCode)"
        }
    }

    private func scan() {
        failures = [:]
        readError = nil
        operation = Task {
            let sessions = await CodexAuthStore.discover()
            guard !Task.isCancelled else { return }
            accounts = sessions.accounts
            readError = sessions.readError
            if accounts.isEmpty && readError == nil {
                readError = languageManager.tr("未找到 ChatGPT 账号，请先在 OpenCode 中登录 ChatGPT 或在终端运行 codex login")
            }
            selection = Set(accounts.map(\.id)).subtracting(savedIDs)
            // 仅有一个新 CLI 账号时沿用一键添加。已有账号的来源必须显式勾选才能更新。
            if accounts.count == 1, accounts.first?.credential.source == .codexCLI,
               !selection.isEmpty, readError == nil {
                await submit(accounts)
            } else {
                operation = nil
            }
        }
    }

    private func submit(_ selected: [CodexLocalAccount]) async {
        let errors = await model.addCodexAccounts(selected)
        guard !Task.isCancelled else { return }
        operation = nil
        failures = errors
        selection = Set(errors.keys)
        if errors.isEmpty { onDismiss() }
    }
}

// MARK: - 账号行

private struct AccountRow: View {
    let displayName: String
    let provider: AccountProvider
    let phone: String?
    let credential: AccountCredential
    let isPrimary: Bool
    let state: KimiAccountState
    let membershipLevel: String?
    let reauthorizeDisabled: Bool
    let isVisible: Bool
    let onToggleVisible: (Bool) -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let onReauthorize: () -> Void
    let onEditKey: () -> Void

    @StateObject private var languageManager = LanguageManager.shared
    @State private var isHoveredVisibilityIcon = false
    @State private var isHoveredPhone = false
    @State private var isPhoneCopied = false

    /// 是否走 OAuth 流程（可重新授权）：Kimi OAuth、Antigravity OAuth 属于此类。
    /// ChatGPT 的「重新读取」只检查原账号的本机登录态。
    /// API Key 账号走「修改 Key」入口，不在此列。
    private var isOAuth: Bool {
        if case .oauth = credential { return true }
        if case .antigravity = credential { return true }
        if case .workbuddy = credential { return true }
        if case .codex = credential { return true }
        return false
    }

    /// API Key 脱敏展示：长 Key 取首尾各 4 位 + 4 颗星，短 Key 原样显示
    private var maskedApiKey: String? {
        guard case .apiKey(let key) = credential else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 12 else { return trimmed }
        let head = trimmed.prefix(4)
        let tail = trimmed.suffix(4)
        return "\(head)****\(tail)"
    }

    /// 账号头像：渲染对应平台官方 logo（Kimi 文字 logo / DeepSeek 鲸鱼），
    /// 圆角方块底色沿用品牌色微调。
    private var avatar: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(avatarBackground)

            Image(provider.logoImageName)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .padding(5)
        }
        .frame(width: 28, height: 28)
    }

    private var avatarBackground: Color {
        switch provider {
        case .kimi:
            return .kimiTextPrimary.opacity(0.08)
        case .deepseek:
            return Color(red: 0.34, green: 0.53, blue: 1.00).opacity(0.10)
        case .workbuddy:
            return Color(red: 0.42, green: 0.30, blue: 1.00).opacity(0.10)
        case .antigravity:
            return Color(red: 0.20, green: 0.60, blue: 0.86).opacity(0.10)
        case .qoderCN:
            return Color(red: 0.30, green: 0.52, blue: 0.91).opacity(0.10)
        case .codex:
            return .kimiTextPrimary.opacity(0.08)
        case .minimaxCode:
            return Color(red: 0.35, green: 0.45, blue: 1.00).opacity(0.10)
        case .aStudio:
            return Color(red: 0.38, green: 0.32, blue: 0.95).opacity(0.10)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                avatar

                // 单行：名称 + 脱敏 Key + 状态标签
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.kimiTextPrimary)
                        .lineLimit(1)

                    if provider == .workbuddy || provider == .qoderCN,
                       let trimmed = phone?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !trimmed.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(trimmed, forType: .string)
                            isPhoneCopied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                isPhoneCopied = false
                            }
                        } label: {
                            Text(trimmed)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(isPhoneCopied ? Color.green : (isHoveredPhone ? Color.kimiTextPrimary : Color.kimiTextTertiary))
                                .lineLimit(1)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(Color.kimiTextPrimary.opacity(isHoveredPhone ? 0.1 : 0))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .cursor(.pointingHand)
                        .onHover { isHoveredPhone = $0 }
                        .help(languageManager.tr(isPhoneCopied ? "已复制" : "点击复制手机号"))
                    }

                    // API Key 账号：脱敏 Key 紧跟名称后，不支持显隐切换
                    if !isOAuth, let masked = maskedApiKey {
                        Text(masked)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.kimiTextTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    // 会员等级体系调整期：API Key 渠道取到的等级不可靠，暂只对 OAuth 账号展示
                    if isOAuth, let membershipLevel, !membershipLevel.isEmpty {
                        StatusTag(text: KimiQuota.membershipDisplayName(membershipLevel), color: .purple)
                    }

                    if case .unauthorized = state {
                        StatusTag(text: languageManager.tr("登录失效"), color: .red)
                    }

                    if !isVisible {
                        StatusTag(text: languageManager.tr("已隐藏"), color: .kimiTextSecondary)
                    }
                }
            }
            .opacity(isVisible ? 1 : 0.55)

            Spacer(minLength: 8)

            // 右侧：面板显隐图标 + 全部操作按钮
            HStack(spacing: 8) {
                Button {
                    onToggleVisible(!isVisible)
                } label: {
                    Image(systemName: isVisible ? "eye" : "eye.slash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isHoveredVisibilityIcon ? Color.kimiTextPrimary : (isVisible ? Color.kimiTextSecondary : Color.kimiTextTertiary)
                        )
                        .frame(width: 26, height: 26)
                        .background(Color.kimiTextPrimary.opacity(isHoveredVisibilityIcon ? 0.12 : 0))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .help(languageManager.tr(isVisible ? "隐藏该账号在主面板的卡片" : "在主面板中显示该账号卡片"))
                .onHover { isHoveredVisibilityIcon = $0 }

                AccountActionButton(
                    title: languageManager.tr("重命名"),
                    action: onRename
                )

                if case .unauthorized = state {
                    // 重新授权/修改 Key 按钮：凭据由客户端管理，失效后需重新读取本机或删除账号
                    let isLocalRead = provider == .workbuddy || provider == .qoderCN
                        || provider == .minimaxCode || provider == .aStudio
                    if isOAuth, !isLocalRead {
                        AccountActionButton(
                            title: languageManager.tr(provider == .codex ? "重新读取" : "重新授权"),
                            color: .kimiBlue,
                            hoveredColor: .kimiBlue,
                            disabled: reauthorizeDisabled,
                            action: onReauthorize
                        )
                    } else if !isLocalRead {
                        AccountActionButton(
                            title: languageManager.tr("修改 Key"),
                            color: .kimiBlue,
                            hoveredColor: .kimiBlue,
                            action: onEditKey
                        )
                    }
                }

                AccountActionButton(
                    title: languageManager.tr("删除"),
                    destructive: true,
                    action: onDelete
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - 添加账号授权引导

/// 设备授权流程进行中的引导界面：授权码 + 复制 + 复制授权链接 + 取消。
/// 不自动呼出浏览器（浏览器可能登录着其他账号），由用户复制链接后自行选择浏览器打开。
/// 视觉对齐 BasicSettingsView 的 OAuth 授权中区域。
private struct AddAccountAuthorizingView: View {
    let auth: KimiDeviceAuthorization

    @StateObject private var model = KimiCodeBarModel.shared

    @State private var isHoveredCopyCode = false
    @State private var isHoveredCopyLink = false
    @State private var isHoveredOpen = false
    @State private var isCodeCopied = false
    @State private var isLinkCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 状态行
            HStack(spacing: 10) {
                LoadingRing()
                    .frame(width: 16, height: 16)

                LText("等待授权…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.kimiTextPrimary)

                Spacer()

                CancelChipButton(title: LanguageManager.tr("取消")) {
                    model.cancelOAuthLogin()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)

            SettingsCardDivider()

            // 授权码行
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    LText("授权码")
                        .font(.system(size: 12))
                        .foregroundStyle(.kimiTextSecondary)

                    Text(auth.userCode)
                        .font(.system(size: 20, weight: .bold, design: .monospaced))
                        .foregroundStyle(.kimiTextPrimary)
                        .textSelection(.enabled)
                }

                Spacer()

                Button(action: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(auth.userCode, forType: .string)
                    isCodeCopied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        isCodeCopied = false
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: isCodeCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        LText(isCodeCopied ? "已复制" : "复制")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(isHoveredCopyCode ? .kimiTextPrimary : .kimiTextSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(isHoveredCopyCode ? Color.kimiTextPrimary.opacity(0.14) : Color.kimiTextPrimary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .cursor(.pointingHand)
                .onHover { isHoveredCopyCode = $0 }

                if let urlString = auth.displayURL {
                    Button(action: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(urlString, forType: .string)
                        isLinkCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            isLinkCopied = false
                        }
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: isLinkCopied ? "checkmark" : "link")
                                .font(.system(size: 11, weight: .medium))
                            LText(isLinkCopied ? "已复制" : "复制授权链接")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(isHoveredCopyLink ? .white : .white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(isHoveredCopyLink ? Color.kimiBlue.opacity(0.85) : Color.kimiBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .cursor(.pointingHand)
                    .onHover { isHoveredCopyLink = $0 }

                    if let url = URL(string: urlString) {
                        Button(action: { NSWorkspace.shared.open(url) }) {
                            HStack(spacing: 4) {
                                Image(systemName: "safari")
                                    .font(.system(size: 11, weight: .medium))
                                LText("打开授权页")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(isHoveredOpen ? .kimiTextPrimary : .kimiTextSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(isHoveredOpen ? Color.kimiTextPrimary.opacity(0.14) : Color.kimiTextPrimary.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .cursor(.pointingHand)
                        .onHover { isHoveredOpen = $0 }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
        }
    }
}

// MARK: - 取消按钮（小号）

/// 卡片右上角的小号「取消」按钮：悬停高亮 + 手型光标。
private struct CancelChipButton: View {
    let title: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovered ? .kimiTextPrimary : .kimiTextSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isHovered ? Color.kimiTextPrimary.opacity(0.14) : Color.kimiTextPrimary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 主按钮（蓝色）

private struct AccountPrimaryButton: View {
    let title: String
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(disabled ? Color.kimiBlue.opacity(0.6) : (isHovered ? Color.kimiBlue.opacity(0.85) : Color.kimiBlue))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .cursor(disabled ? .arrow : .pointingHand)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 行操作按钮

/// 账号行内的小号操作按钮：悬停高亮 + 手型光标；禁用态降低视觉权重并恢复箭头光标。
private struct AccountActionButton: View {
    let title: String
    var color: Color = .kimiTextSecondary
    var hoveredColor: Color = .kimiTextPrimary
    var destructive: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(background)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .cursor(disabled ? .arrow : .pointingHand)
        .onHover { isHovered = $0 }
    }

    private var foreground: Color {
        if disabled { return .kimiTextTertiary }
        if destructive { return isHovered ? .red.opacity(0.9) : .red }
        return isHovered ? hoveredColor : color
    }

    private var background: Color {
        if disabled { return Color.kimiTextPrimary.opacity(0.04) }
        if destructive { return isHovered ? Color.red.opacity(0.18) : Color.red.opacity(0.12) }
        return isHovered ? Color.kimiTextPrimary.opacity(0.14) : Color.kimiTextPrimary.opacity(0.08)
    }
}
