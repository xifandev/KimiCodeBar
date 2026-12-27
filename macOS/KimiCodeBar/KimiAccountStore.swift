import Foundation

// MARK: - 账号平台

/// 账号所属平台。
/// 扩展新平台时的接入点：
/// 1. 这里加 case 并填 displayName / iconName / logoImageName / supportedAuthMethods；
/// 2. KimiCodeBarModel.refreshAllAccounts 中按 provider 分派对应平台的配额服务
///    （kimi → service.fetchQuota，deepseek → deepseekService.fetchBalance）；
/// 3. 设置页账号行与面板卡片按 provider 渲染。
enum AccountProvider: String, Codable, CaseIterable, Identifiable {
    case kimi
    case deepseek
    case workbuddy
    case antigravity
    case qoderCN = "qoder-cn"
    case codex
    case minimaxCode = "minimax-code"
    case aStudio = "astudio"

    var id: String { rawValue }

    /// 品牌名，不做本地化
    var displayName: String {
        switch self {
        case .kimi: return "Kimi Code"
        case .deepseek: return "DeepSeek"
        case .workbuddy: return "WorkBuddy"
        case .antigravity: return "Antigravity"
        case .qoderCN: return "Qoder CN"
        case .codex: return "ChatGPT"
        case .minimaxCode: return "MiniMax Code"
        case .aStudio: return "AStudio"
        }
    }

    var iconName: String {
        switch self {
        case .kimi: return "k.circle"
        case .deepseek: return "d.circle"
        case .workbuddy: return "w.circle"
        case .antigravity: return "a.circle"
        case .qoderCN: return "qoder-logo"
        case .codex: return "c.circle"
        case .minimaxCode: return "m.circle"
        case .aStudio: return "a.circle"
        }
    }

    /// 账号行头像 / 平台卡 / 弹窗引用的官方品牌 logo（Assets.xcassets）。
    /// Kimi logo 自带 light/dark 双版，深浅模式自动切换。
    /// DeepSeek logo 品牌蓝在两种背景下都可见，单版本即可。
    /// Antigravity logo 官方图标。
    var logoImageName: String {
        switch self {
        case .kimi: return "kimi-logo"
        case .deepseek: return "deepseek-logo"
        case .workbuddy: return "workbuddy-logo"
        case .antigravity: return "antigravity-logo"
        case .qoderCN: return "qoder-logo"
        case .codex: return "chatgpt-logo"
        case .minimaxCode: return "minimax-logo"
        case .aStudio: return "astudio-logo"
        }
    }

    /// 该平台支持的登录方式
    var supportedAuthMethods: [AuthMethod] {
        switch self {
        case .kimi: return [.oauth, .apiKey]
        case .deepseek: return [.apiKey]
        case .workbuddy: return [.localRead]
        case .antigravity: return [.oauth]
        case .qoderCN: return [.localRead]
        case .codex: return [.localRead]
        case .minimaxCode: return [.localRead]
        case .aStudio: return [.localRead]
        }
    }
}

/// 账号登录方式
enum AuthMethod {
    case oauth
    case apiKey
    case localRead
}

/// 账号数据拉取结果：按平台区分，避免 KimiQuota 与 DeepSeekBalance 强行统一抽象。
/// refreshAllAccounts 的 task group 用它汇总各账号拉取结果。
enum AccountFetchResult: Sendable {
    case kimi(KimiQuota)
    case deepseek(DeepSeekBalance)
    case workbuddy(WorkBuddyCredits)
    case antigravity(AntigravityQuota)
    case qoderCN(QoderCredits)
    case codex(CodexQuota)
}

// MARK: - 账号凭证

/// 账号凭证：OAuth token 对（可刷新、可写入 CLI）或 API Key（静态密钥，直接当 Bearer token 用）。
enum AccountCredential: Codable, Equatable {
    case oauth(KimiOAuthToken)
    case apiKey(String)
    case workbuddy(WorkBuddyCredential)
    case antigravity(AntigravityCredential)
    case qoderCN(QoderCredential)
    case codex(CodexCredential)
    case minimaxCode(MiniMaxCredential)
    case aStudio(AStudioCredential)
}

struct WorkBuddyCredential: Codable, Equatable {
    var uid: String
    var nickname: String
    var accessToken: String
    var refreshToken: String
    var domain: String
    var accountSnapshot: Data?
    var authSnapshot: Data?
    var lastCheckinDate: String?

    var isApiKeyMode: Bool { accessToken.hasPrefix("ck_") }
    var hasSnapshot: Bool { accountSnapshot != nil && authSnapshot != nil }
}

/// Qoder CN 账号：保存客户端原始 safeStorage 密文快照（解密 token 不落盘）。
struct QoderCredential: Codable, Equatable {
    var uid: String
    /// 客户端 auth 文件密文快照
    var authSnapshot: Data
    var profileOverlaySnapshot: Data?
    /// 最近一次服务端确认本轮已领的日期（北京时间 yyyy-MM-dd），仅展示记录，不用于跳过探测
    var lastCheckinDate: String?
}

/// MiniMax Code 账号：Shared MCode OAuth 架构的 token 对。
/// access token 有效期仅 1 小时，refresh token 为轮换制（刷新后旧值立即作废，必须原子写回）。
struct MiniMaxCredential: Codable, Equatable {
    /// auth.json records 的 key（形如 `service\0account`），账号唯一标识
    var accountKey: String
    var accessToken: String
    var refreshToken: String
    /// access token 到期时间（毫秒时间戳）
    var expiresAtMs: Double
    /// 凭据代数：写回时 auth.json 与 auth-state.json 两边必须一致，否则客户端判定凭据不可用
    var generation: Int
    var loginEpoch: String?
    var clientID: String
    var scopes: [String]?
    var audience: String?
    /// 凭据所在目录（~/.minimax/auth/<buildEnv>/<region>/<clientId>），续期写回用
    var authDirectoryPath: String
    /// 最近一次服务端确认本轮已领的日期（北京时间 yyyy-MM-dd），仅展示记录，不用于跳过探测
    var lastCheckinDate: String?
}

/// AStudio 账号：桌面端会话 Cookie 三件套（token / accountId / ssoSessionId）。
struct AStudioCredential: Codable, Equatable {
    var accountId: String
    var uid: String
    var token: String
    var ssoSessionId: String
    /// 登录手机号（仅用于展示脱敏昵称）
    var mobile: String?
    /// 最近一次服务端确认本轮已领的日期（北京时间 yyyy-MM-dd），仅展示记录，不用于跳过探测
    var lastCheckinDate: String?
}

// MARK: - 账号模型

/// 一个受监控账号：平台 + 凭证 + 用户别名 + 可选的账号唯一标识（添加时去重用）。
struct KimiAccount: Codable, Equatable, Identifiable {
    var id: UUID
    /// 用户自定义别名；为空时界面回退显示「账号 N」
    var alias: String?
    /// 用户备注的手机号（设置页名称旁展示、点击复制，Qoder CN 另在面板昵称旁展示手机图标，便于区分多账号是谁的）；
    var phone: String?
    var provider: AccountProvider
    var credential: AccountCredential
    /// 账号唯一标识（来自 usages 接口 user 对象，如 id/phone/email；取不到为 nil，仅做尽力去重）
    var accountIdentifier: String?
    /// 是否在主面板卡片列表中显示（默认 true；隐藏仅影响面板展示，不删凭证、不影响账号管理）
    var isVisible: Bool = true

    /// 是否支持备注手机号（设置页重命名弹窗出现手机号输入框、名称旁展示可点击复制的手机号）
    var supportsPhoneNote: Bool {
        provider == .workbuddy || provider == .qoderCN
    }

    /// CLI 切换等只认 OAuth token 对的场景使用；API Key 账号为 nil
    var oauthToken: KimiOAuthToken? {
        if case .oauth(let token) = credential { return token }
        return nil
    }

    var workBuddyCredential: WorkBuddyCredential? {
        if case .workbuddy(let cred) = credential { return cred }
        return nil
    }

    /// Antigravity 凭证便捷访问
    var antigravityCredential: AntigravityCredential? {
        if case .antigravity(let cred) = credential { return cred }
        return nil
    }

    var qoderCredential: QoderCredential? {
        if case .qoderCN(let cred) = credential { return cred }
        return nil
    }

    /// Codex (ChatGPT) 凭证便捷访问
    var codexCredential: CodexCredential? {
        if case .codex(let cred) = credential { return cred }
        return nil
    }

    /// MiniMax Code 凭证便捷访问
    var miniMaxCredential: MiniMaxCredential? {
        if case .minimaxCode(let cred) = credential { return cred }
        return nil
    }

    /// AStudio 凭证便捷访问
    var aStudioCredential: AStudioCredential? {
        if case .aStudio(let cred) = credential { return cred }
        return nil
    }

    enum CodingKeys: String, CodingKey {
        case id
        case alias
        case phone
        case provider
        case credential
        case accountIdentifier = "account_identifier"
        case isVisible
    }
}

extension KimiAccount {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        alias = try container.decodeIfPresent(String.self, forKey: .alias)
        phone = try container.decodeIfPresent(String.self, forKey: .phone)
        provider = try container.decode(AccountProvider.self, forKey: .provider)
        credential = try container.decode(AccountCredential.self, forKey: .credential)
        accountIdentifier = try container.decodeIfPresent(String.self, forKey: .accountIdentifier)
        isVisible = try container.decodeIfPresent(Bool.self, forKey: .isVisible) ?? true
    }
}

// MARK: - 账号状态

/// 单个账号的配额加载状态
enum KimiAccountState: Equatable {
    /// 尚未加载
    case idle
    /// 加载中
    case loading
    /// 正常（配额已就绪）
    case loaded
    /// 加载失败（网络等原因），附带失败原因
    case failed(String)
    /// 登录失效（refresh_token 被吊销 / API Key 无效等），保留凭证等待用户重新授权或修改 Key
    case unauthorized
}

// MARK: - 账号存储

/// 多账号凭证存储：accounts 数组 + 主账号 ID，持久化到 credentials.json。
/// 所有写操作在锁内串行完成并原子落盘，避免多账号并行刷新 token 时写文件竞争。
///
/// 磁盘格式仅支持当前版本（provider + credential）。旧版格式（顶层 token 字段、
/// 或更早的单 token 文件）解码失败即视为无账号——用户量小且旧版均为单账号，
/// 升级后重新登录即可，不做迁移。
final class KimiAccountStore {
    static let shared = KimiAccountStore()

    /// credentials.json 的磁盘格式（账号数组 + 主账号 ID）
    struct FileFormat: Codable, Equatable {
        var accounts: [KimiAccount]
        var primaryAccountID: UUID?

        enum CodingKeys: String, CodingKey {
            case accounts
            case primaryAccountID = "primary_account_id"
        }
    }

    private let lock = NSLock()
    private var fileFormat: FileFormat

    private init() {
        fileFormat = Self.loadFromDisk() ?? FileFormat(accounts: [], primaryAccountID: nil)
    }

    // MARK: 路径

    /// Bar 专属的凭证存储路径。
    /// 注意：刻意与 Kimi Code 的 ~/.kimi-code/credentials/kimi-code.json 隔离，
    /// Bar 的授权、刷新、删除账号都只操作本文件，绝不读写 CLI 的凭证，
    /// 避免因 refresh_token 服务端轮换导致 CLI 凭证失效。
    static func credentialsFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("\(storageDirectoryName)/credentials.json")
    }

    /// 凭证目录名：DEV 版（com.kimicodebar.app.dev）用独立目录，
    /// 与正式版账号池完全隔离，互不影响。
    static var storageDirectoryName: String {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        return bundleID.hasSuffix(".dev") ? "KimiCodeBarDev" : "KimiCodeBar"
    }

    // MARK: 读取

    /// 当前内存中的账号快照
    var snapshot: FileFormat {
        lock.lock()
        defer { lock.unlock() }
        return fileFormat
    }

    func account(id: UUID) -> KimiAccount? {
        snapshot.accounts.first(where: { $0.id == id })
    }

    /// 从磁盘重读，覆盖内存状态。
    /// 用于刷新周期开始时同步其他 Bar 实例的写入。
    func reload() {
        guard let format = Self.loadFromDisk() else { return }
        lock.lock()
        fileFormat = format
        lock.unlock()
    }

    /// 直接从磁盘读取单个账号（不动内存状态）。
    /// 用于「刷新 token 前再读一次磁盘」的防御逻辑（按账号维度）。
    func freshAccount(id: UUID) -> KimiAccount? {
        Self.loadFromDisk()?.accounts.first(where: { $0.id == id })
    }

    /// 读磁盘上最新的账号列表（一次落盘读取，不触碰内存状态），
    /// 用于需要以最新落盘数据为准的操作（如积分自动排序）。
    func freshAccounts() -> [KimiAccount] {
        Self.loadFromDisk()?.accounts ?? snapshot.accounts
    }

    // MARK: 写入（全部串行 + 原子落盘）

    func addAccount(_ account: KimiAccount) {
        mutate { $0.accounts.append(account) }
    }

    /// 删除账号；若删除的是主账号，仅清空主账号 ID，顺延策略由调用方决定
    func removeAccount(id: UUID) {
        mutate {
            $0.accounts.removeAll(where: { $0.id == id })
            if $0.primaryAccountID == id {
                $0.primaryAccountID = nil
            }
        }
    }

    /// 整体替换账号顺序（自动排序后落盘；数组顺序即展示顺序与落盘顺序）
    func setAccountsOrder(_ accounts: [KimiAccount]) {
        mutate { $0.accounts = accounts }
    }

    /// 更新 OAuth 账号的 token（重新授权 / 刷新 token 后落盘）
    func updateOAuthToken(id: UUID, token: KimiOAuthToken) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .oauth(token)
        }
    }

    /// 更新 API Key 账号的密钥（修改 Key 后落盘）
    func updateApiKey(id: UUID, key: String) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .apiKey(key)
        }
    }

    func updateWorkBuddyCredential(id: UUID, credential: WorkBuddyCredential) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .workbuddy(credential)
        }
    }

    func mergeWorkBuddySession(id: UUID, previous: WorkBuddyCredential, change: (inout WorkBuddyCredential) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let disk = Self.loadFromDisk(),
              let index = disk.accounts.firstIndex(where: { $0.id == id && $0.provider == .workbuddy }),
              var value = disk.accounts[index].workBuddyCredential,
              value.uid == previous.uid, value.refreshToken == previous.refreshToken,
              value.accessToken == previous.accessToken else { return false }
        fileFormat = disk
        change(&value)
        if disk.accounts[index].workBuddyCredential != value {
            fileFormat.accounts[index].credential = .workbuddy(value)
            saveLocked()
        }
        guard let verified = Self.loadFromDisk() else { fileFormat = disk; return false }
        fileFormat = verified
        return verified.accounts.first(where: { $0.id == id })?.workBuddyCredential == value
    }

    func updateWorkBuddyCredentialAfterRefresh(id: UUID, previous: WorkBuddyCredential, refreshed: WorkBuddyCredential) -> Bool {
        mergeWorkBuddySession(id: id, previous: previous) {
            $0.accessToken = refreshed.accessToken
            $0.refreshToken = refreshed.refreshToken
        }
    }

    /// 更新 Antigravity 账号的凭证（token 刷新后落盘）
    func updateAntigravityCredential(id: UUID, credential: AntigravityCredential) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .antigravity(credential)
        }
    }

    func updateQoderCredential(id: UUID, credential: QoderCredential) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .qoderCN(credential)
        }
    }

    /// 在同一次磁盘合并中查重、关联登录来源，保留已有账号的 UUID、别名、显隐和主账号设置。
    func saveCodexAccount(_ account: CodexLocalAccount) -> UUID {
        var id = UUID()
        mutate { format in
            if let index = format.accounts.firstIndex(where: {
                $0.provider == .codex && $0.codexCredential?.identity == account.id
            }) {
                id = format.accounts[index].id
                var credential = account.credential
                if credential.email == nil { credential.email = format.accounts[index].codexCredential?.email }
                format.accounts[index].credential = .codex(credential)
                format.accounts[index].accountIdentifier = credential.accountId
            } else {
                format.accounts.append(KimiAccount(
                    id: id, provider: .codex, credential: .codex(account.credential),
                    accountIdentifier: account.credential.accountId
                ))
            }
        }
        return id
    }

    /// 更新 MiniMax Code 账号的凭证（token 续期后落盘）
    func updateMiniMaxCredential(id: UUID, credential: MiniMaxCredential) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .minimaxCode(credential)
        }
    }

    /// 更新 AStudio 账号的凭证（重新读取本机登录态后落盘）
    func updateAStudioCredential(id: UUID, credential: AStudioCredential) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].credential = .aStudio(credential)
        }
    }

    func updateWorkBuddyCheckinDate(id: UUID, date: String) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }),
                  case .workbuddy(var cred) = format.accounts[index].credential else { return }
            cred.lastCheckinDate = date
            format.accounts[index].credential = .workbuddy(cred)
        }
    }

    func updateQoderCheckinDate(id: UUID, date: String) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }),
                  case .qoderCN(var cred) = format.accounts[index].credential else { return }
            cred.lastCheckinDate = date
            format.accounts[index].credential = .qoderCN(cred)
        }
    }

    func updateMiniMaxCheckinDate(id: UUID, date: String) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }),
                  case .minimaxCode(var cred) = format.accounts[index].credential else { return }
            cred.lastCheckinDate = date
            format.accounts[index].credential = .minimaxCode(cred)
        }
    }

    func updateAStudioCheckinDate(id: UUID, date: String) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }),
                  case .aStudio(var cred) = format.accounts[index].credential else { return }
            cred.lastCheckinDate = date
            format.accounts[index].credential = .aStudio(cred)
        }
    }

    func updateAccountIdentifier(id: UUID, identifier: String?) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].accountIdentifier = identifier
        }
    }

    func setAlias(id: UUID, alias: String?) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].alias = alias
        }
    }

    func setPhone(id: UUID, phone: String?) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].phone = phone
        }
    }

    func setAccountVisible(id: UUID, isVisible: Bool) {
        mutate { format in
            guard let index = format.accounts.firstIndex(where: { $0.id == id }) else { return }
            format.accounts[index].isVisible = isVisible
        }
    }

    func setProviderAccountsVisible(provider: AccountProvider, isVisible: Bool) {
        mutate { format in
            for index in format.accounts.indices where format.accounts[index].provider == provider {
                format.accounts[index].isVisible = isVisible
            }
        }
    }

    func setPrimaryAccount(_ id: UUID?) {
        mutate { $0.primaryAccountID = id }
    }

    /// 主账号兜底：主账号 ID 为空或已不存在时，顺延为第一个账号；无账号时清空
    func ensurePrimaryAccount() {
        lock.lock()
        if let latest = Self.loadFromDisk() { fileFormat = latest }
        let before = fileFormat
        if fileFormat.accounts.isEmpty {
            fileFormat.primaryAccountID = nil
        } else {
            let valid = fileFormat.primaryAccountID.flatMap { pid in
                fileFormat.accounts.contains(where: { $0.id == pid }) ? pid : nil
            }
            if valid == nil {
                fileFormat.primaryAccountID = fileFormat.accounts.first?.id
            }
        }
        if fileFormat != before {
            saveLocked()
        }
        lock.unlock()
    }

    // MARK: 私有

    /// 串行化所有写操作：每次先合并磁盘上其它 Bar 实例的最新写入，再修改并原子落盘。
    /// 状态没有变化时不写盘，避免签到日期等幂更新反复触发文件替换。
    private func mutate(_ body: (inout FileFormat) -> Void) {
        lock.lock()
        if let latest = Self.loadFromDisk() { fileFormat = latest }
        let before = fileFormat
        body(&fileFormat)
        if fileFormat != before { saveLocked() }
        lock.unlock()
    }

    /// 从磁盘加载。返回 nil 表示文件不存在或格式不是当前版本（旧格式按无账号处理）。
    /// 加载时顺带做一次迁移：provider 为已下架渠道（如 doubao-work）的账号整条剔除，
    /// 否则单个账号解码失败会导致整个账号列表解码失败（按无账号处理，用户其余账号全丢）。
    private static func loadFromDisk() -> FileFormat? {
        let url = credentialsFileURL()
        guard let data = try? Data(contentsOf: url) else { return nil }
        var dataToDecode = data
        if var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           var accounts = object["accounts"] as? [[String: Any]] {
            let before = accounts.count
            accounts.removeAll { ($0["provider"] as? String) == "doubao-work" }
            if accounts.count != before {
                object["accounts"] = accounts
                if let migrated = try? JSONSerialization.data(withJSONObject: object) {
                    dataToDecode = migrated
                    // 迁移结果直接落盘，下次启动不再重复剔除
                    try? migrated.write(to: url, options: .atomic)
                }
            }
        }
        return try? JSONDecoder().decode(FileFormat.self, from: dataToDecode)
    }

    /// 原子写入：目录 0700，文件 0600。调用前必须已持有 lock（init 除外）。
    private func saveLocked() {
        let url = Self.credentialsFileURL()
        let directory = url.deletingLastPathComponent()

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(fileFormat)

            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier)")
            try data.write(to: tempURL, options: .atomic)

            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: url)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // 落盘失败不致命：内存状态已更新，下次写入会重试
        }
    }
}
