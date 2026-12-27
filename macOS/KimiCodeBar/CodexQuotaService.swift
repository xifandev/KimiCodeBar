import Foundation

// MARK: - Codex (ChatGPT) 凭证与配额模型
//
// 设计参考 CodexBar（MIT，github.com/steipete/CodexBar）的精简版：
// 每次查询都从已选客户端按账号重读登录态。续期由原客户端负责，避免轮换
// refresh_token 导致 Codex CLI 或 OpenCode 掉线。

/// 保存账号身份和来源。旧版解码要求 accessToken 字段存在，新账号只写空串。
struct CodexCredential: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case codexCLI, openCode, both
    }

    private let accessToken = ""
    /// ChatGPT 账号 / 工作区 ID，调用用量接口时经 ChatGPT-Account-Id 头携带。
    var accountId: String?
    var userId: String?
    var email: String?
    var source: Source

    /// 同一团队工作区的多个成员可以共用 accountId，但各自的额度和登录态不同。
    var identity: String? {
        let workspace = accountId ?? ""
        if let userId, !userId.isEmpty { return "\(workspace):user:\(userId)" }
        if let email, !email.isEmpty { return "\(workspace):email:\(email.lowercased())" }
        return workspace.isEmpty ? nil : workspace
    }

    var displayName: String {
        if let email, !email.isEmpty { return email }
        if let accountId { return "ChatGPT · \(accountId.suffix(6))" }
        return "ChatGPT"
    }

    var loginHint: String {
        switch source {
        case .codexCLI: return LanguageManager.tr("请在 Codex CLI 运行 codex login 登录此账号后重试")
        case .openCode: return LanguageManager.tr("请在 OpenCode 中重新登录此 ChatGPT 账号后重试")
        case .both: return LanguageManager.tr("请在 Codex CLI 或 OpenCode 中重新登录此 ChatGPT 账号后重试")
        }
    }
}

extension CodexCredential {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // 旧版只存了 CLI 的凭据快照，从中恢复成员身份，后续保存不再携带令牌。
        let legacy = CodexTokenClaims(try values.decodeIfPresent(String.self, forKey: .accessToken))
        accountId = try values.decodeIfPresent(String.self, forKey: .accountId) ?? legacy?.accountId
        userId = try values.decodeIfPresent(String.self, forKey: .userId) ?? legacy?.userId
        email = try values.decodeIfPresent(String.self, forKey: .email) ?? legacy?.email
        source = try values.decodeIfPresent(Source.self, forKey: .source) ?? .codexCLI
    }
}

/// 单个限额窗口（5 小时 / 每周 / 每月共用同一结构）
struct CodexQuotaWindow: Equatable, Sendable {
    /// 已用百分比（0~100，服务端直接下发 used_percent）
    var usedPercent: Int
    var resetAt: Date?
    /// 窗口时长（秒）：300 分钟 = 5 小时会话窗，7 天 = 周窗，30 天 = 月窗
    var windowSeconds: Int?

    var remainingPercent: Int {
        max(0, min(100, 100 - usedPercent))
    }

    /// 剩余时间格式化（同 AntigravityQuotaBucket：如 "6d 23h"、"4h 20m"、"15m"）
    var resetTimeFormatted: String? {
        guard let resetAt else { return nil }
        let diff = resetAt.timeIntervalSince(Date())
        guard diff > 0 else { return LanguageManager.tr("即将重置") }

        let days = Int(diff) / 86400
        let hours = (Int(diff) % 86400) / 3600
        let minutes = (Int(diff) % 3600) / 60

        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        } else if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        } else {
            return "\(max(1, minutes))m"
        }
    }
}

struct CodexQuota: Equatable, Sendable {
    /// 套餐类型原始值（free / go / plus / pro / team / business / enterprise…）
    var planType: String?
    /// 5 小时会话窗口
    var session: CodexQuotaWindow?
    /// 每周窗口
    var weekly: CodexQuotaWindow?
    /// 每月窗口（部分账号不下发）
    var monthly: CodexQuotaWindow?
    /// 额外用量余额（美元），credits 关闭或 unlimited 时为 nil
    var creditsBalance: Double?
    var updatedAt: Date

    var hasAnyWindow: Bool {
        session != nil || weekly != nil || monthly != nil
    }

    /// 套餐显示名：品牌名不本地化；未知值首字母大写原样展示，避免官方新增套餐时显示错误名称
    var planDisplayName: String? {
        guard let planType, !planType.isEmpty else { return nil }
        switch planType.lowercased() {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "prolite", "pro_lite": return "Pro Lite"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "education", "edu": return "Edu"
        default:
            let pretty = planType.replacingOccurrences(of: "_", with: " ").capitalized
            return pretty.isEmpty ? nil : pretty
        }
    }
}

// MARK: - 本地凭证读取

/// 只用 JWT 内容区分本机登录，实际添加前还要请求服务端确认身份和额度。
private struct CodexTokenClaims {
    let accountId: String?
    let userId: String?
    let email: String?

    init?(_ token: String?) {
        guard let token, !token.isEmpty else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var encoded = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let auth = payload["https://api.openai.com/auth"] as? [String: Any]
        let profile = payload["https://api.openai.com/profile"] as? [String: Any]
        accountId = nonEmpty((payload["chatgpt_account_id"] ?? auth?["chatgpt_account_id"]) as? String)
        userId = nonEmpty((auth?["chatgpt_user_id"] ?? auth?["user_id"]) as? String)
        email = nonEmpty((payload["email"] ?? profile?["email"]) as? String)
    }
}

private func nonEmpty(_ value: String?) -> String? {
    let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed?.isEmpty == false ? trimmed : nil
}

/// 供添加弹窗显示的候选账号，不携带客户端令牌。
struct CodexLocalAccount: Identifiable, Sendable {
    let id: String
    var credential: CodexCredential
    var activeInOpenCode: Bool
}

enum CodexAuthStore {
    struct Sessions: Sendable {
        private(set) var accounts: [CodexLocalAccount] = []
        private(set) var tokens: [String: [String]] = [:]
        var readError: String?

        mutating func add(accessToken: String, accountId: String?, idToken: String? = nil,
                          source: CodexCredential.Source, active: Bool = false) {
            guard let token = nonEmpty(accessToken) else { return }
            let accessClaims = CodexTokenClaims(token)
            let idClaims = CodexTokenClaims(idToken)
            let id = nonEmpty(accountId) ?? idClaims?.accountId ?? accessClaims?.accountId
            // OpenCode 的 credential.id 是客户端记录 ID，不能作为 ChatGPT-Account-Id。
            guard source == .codexCLI || id != nil else { return }
            let email = idClaims?.email ?? accessClaims?.email
            let credential = CodexCredential(accountId: id, userId: accessClaims?.userId ?? idClaims?.userId,
                                             email: email, source: source)
            guard let key = credential.identity else { return }

            if let index = accounts.firstIndex(where: { $0.id == key }) {
                if accounts[index].credential.source != source {
                    accounts[index].credential.source = .both
                }
                if accounts[index].credential.email == nil { accounts[index].credential.email = email }
                if active { accounts[index].activeInOpenCode = true }
            } else {
                accounts.append(CodexLocalAccount(id: key, credential: credential, activeInOpenCode: active))
            }
            if tokens[key]?.contains(token) != true {
                tokens[key, default: []].append(token)
            }
        }
    }

    /// 添加弹窗只接收身份和来源，不持有令牌。用户确认后再按身份读取最新登录态。
    static func discover() async -> (accounts: [CodexLocalAccount], readError: String?) {
        let sessions = await read(source: .both)
        return (sessions.accounts, sessions.readError)
    }

    fileprivate static func read(source: CodexCredential.Source) async -> Sessions {
        var sessions = Sessions()
        if source != .codexCLI {
            do {
                for entry in try OpenCodeAuthStore.load() {
                    sessions.add(accessToken: entry.access, accountId: entry.accountID,
                                 source: .openCode, active: entry.active)
                }
            } catch {
                sessions.readError = error.localizedDescription
            }
        }
        if source != .openCode, let data = try? Data(contentsOf: authFileURL()),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tokens = json["tokens"] as? [String: Any],
           let access = tokens["access_token"] as? String {
            sessions.add(accessToken: access, accountId: tokens["account_id"] as? String,
                         idToken: tokens["id_token"] as? String, source: .codexCLI)
        }
        return sessions
    }

    /// auth.json 路径：尊重 CODEX_HOME 环境变量，默认 ~/.codex/auth.json
    static func authFileURL(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let codexHome = env["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !codexHome.isEmpty {
            return URL(fileURLWithPath: codexHome, isDirectory: true)
                .appendingPathComponent("auth.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("auth.json")
    }
}

// MARK: - 远程配额服务

final class CodexQuotaService: Sendable {
    static let shared = CodexQuotaService()

    /// ChatGPT 网页版自用的用量接口（非公开 API），返回 5 小时 / 每周（/每月）窗口与套餐信息
    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
    }

    /// 返回 nil 表示原登录已不可用。两个客户端都登录了同一账号时，鉴权失败可尝试另一份登录态。
    func fetchUsage(for credential: CodexCredential) async -> Result<CodexQuota, QuotaError>? {
        guard let key = credential.identity else { return nil }
        let sessions = await CodexAuthStore.read(source: credential.source)
        for token in sessions.tokens[key] ?? [] {
            guard !Task.isCancelled else { return nil }
            let result = await fetchUsage(accessToken: token, credential: credential)
            if case .failure(.httpError(let code, _)) = result, code == 401 || code == 403 { continue }
            return result
        }
        if let error = sessions.readError { return .failure(.providerError(error)) }
        return nil
    }

    /// 查询当前 ChatGPT 账号的 Codex 用量限额。
    /// token 失效（401/403）返回 httpError，由调用方把账号标记为「登录失效」。
    private func fetchUsage(accessToken: String, credential: CodexCredential) async -> Result<CodexQuota, QuotaError> {
        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("KimiCodeBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        if let accountId = credential.accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return .failure(.invalidResponse)
        }
        guard httpResponse.statusCode == 200 else {
            let code = httpResponse.statusCode
            if code == 401 || code == 403 { return .failure(.httpError(statusCode: code, message: "HTTP \(code)")) }
            return .failure(.providerError(LanguageManager.tr("ChatGPT 额度查询失败（HTTP %@）", arguments: ["\(code)"])))
        }
        guard let quota = Self.parse(data: data, credential: credential), quota.hasAnyWindow || quota.creditsBalance != nil else {
            return .failure(.invalidResponse)
        }
        return .success(quota)
    }

    // MARK: - 响应解析
    //
    // 响应结构（字段均宽松解析，单个字段异常不拖垮整体）：
    // {
    //   "account_id": "...", "plan_type": "plus",
    //   "rate_limit": {
    //     "primary_window":   { "used_percent": 12, "reset_at": 1730000000, "limit_window_seconds": 18000 },
    //     "secondary_window": { "used_percent": 34, "reset_at": 1730500000, "limit_window_seconds": 604800 }
    //   },
    //   "credits": { "has_credits": true, "unlimited": false, "balance": 12.34 }
    // }

    private static func parse(data: Data, credential: CodexCredential) -> CodexQuota? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let accountId = credential.accountId, let returnedID = json["account_id"] as? String, accountId != returnedID {
            return nil
        }
        if let userId = credential.userId, let returnedID = json["user_id"] as? String, userId != returnedID {
            return nil
        }
        let planType = json["plan_type"] as? String
        let rateLimit = json["rate_limit"] as? [String: Any]
        let primary = parseWindow(rateLimit?["primary_window"] as? [String: Any])
        let secondary = parseWindow(rateLimit?["secondary_window"] as? [String: Any])

        // 窗口分类：按 limit_window_seconds 反推（300 分钟=会话、7 天=周、30 天=月），
        // 时长缺失/未知时按位置兜底（primary→会话、secondary→周），与 CodexBar 同一策略
        var session: CodexQuotaWindow?
        var weekly: CodexQuotaWindow?
        var monthly: CodexQuotaWindow?
        for (window, fallback) in [(primary, "session"), (secondary, "weekly")] {
            guard let window else { continue }
            switch window.windowSeconds {
            case 5 * 3600: session = window
            case 7 * 24 * 3600: weekly = window
            case 30 * 24 * 3600: monthly = window
            default:
                if fallback == "session" { session = window } else { weekly = window }
            }
        }

        // credits.balance 兼容数字与字符串两种返回
        var creditsBalance: Double?
        if let credits = json["credits"] as? [String: Any],
           (credits["has_credits"] as? Bool) == true,
           (credits["unlimited"] as? Bool) != true {
            if let balance = credits["balance"] as? NSNumber {
                creditsBalance = max(0, balance.doubleValue)
            } else if let text = credits["balance"] as? String, let value = Double(text) {
                creditsBalance = max(0, value)
            }
        }

        return CodexQuota(
            planType: planType,
            session: session,
            weekly: weekly,
            monthly: monthly,
            creditsBalance: creditsBalance,
            updatedAt: Date()
        )
    }

    private static func parseWindow(_ dict: [String: Any]?) -> CodexQuotaWindow? {
        guard let dict,
              let usedPercent = (dict["used_percent"] as? NSNumber)?.intValue else {
            return nil
        }
        let resetAt = (dict["reset_at"] as? NSNumber).map {
            Date(timeIntervalSince1970: $0.doubleValue)
        }
        let windowSeconds = (dict["limit_window_seconds"] as? NSNumber)?.intValue
        return CodexQuotaWindow(
            usedPercent: max(0, min(100, usedPercent)),
            resetAt: resetAt,
            windowSeconds: windowSeconds
        )
    }
}
