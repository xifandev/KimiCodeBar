import Foundation

// MARK: - Codex (ChatGPT) 凭证与配额模型
//
// 设计参考 CodexBar（MIT，github.com/steipete/CodexBar）的精简版：
// - 凭证完全复用本机 Codex CLI 的登录态（~/.codex/auth.json），用户无需在 Bar 内重新登录；
// - 每次刷新重读 auth.json——Codex CLI 会自己轮换 token，读文件总能拿到最新登录态；
// - 绝不自己消费 refresh_token：OpenAI 刷新会轮换 refresh_token，
//   我们刷新后旧 token 失效会把用户的 Codex CLI 踢下线。

/// Codex 账号凭证：读取自本机 Codex CLI 的 ~/.codex/auth.json。
/// 只持久化账号身份与凭据快照；刷新时重读文件取最新 token。
struct CodexCredential: Codable, Equatable {
    var accessToken: String
    /// ChatGPT 账号 ID（调用用量接口时经 ChatGPT-Account-Id 头携带；也是账号去重标识）
    var accountId: String?
    /// 从 id_token / access_token 的 JWT claim 中解析出的邮箱（可能为空），仅作显示用
    var email: String?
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

enum CodexAuthError: LocalizedError {
    /// auth.json 不存在（未安装 Codex CLI 或未登录）
    case notFound
    /// 文件存在但没有可用 token
    case missingTokens

    var errorDescription: String? {
        switch self {
        case .notFound, .missingTokens:
            return LanguageManager.tr("未检测到 Codex 登录信息，请先在终端运行 codex login")
        }
    }
}

enum CodexAuthStore {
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

    /// 读取并解析 auth.json。文件结构：
    /// { "tokens": { "access_token": "...", "refresh_token": "...", "id_token": "...", "account_id": "..." } }
    static func load() throws -> CodexCredential {
        let url = authFileURL()
        guard let data = try? Data(contentsOf: url) else {
            throw CodexAuthError.notFound
        }
        return try parse(data: data)
    }

    static func parse(data: Data) throws -> CodexCredential {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let accessToken = nonEmpty(tokens["access_token"] as? String) else {
            throw CodexAuthError.missingTokens
        }

        let idToken = nonEmpty(tokens["id_token"] as? String)
        // account_id 一般直接持久化在 auth.json；缺失时从 JWT claim 兜底解析
        let accountId = nonEmpty(tokens["account_id"] as? String)
            ?? jwtClaim("chatgpt_account_id", idToken: idToken, accessToken: accessToken)
        let email = jwtClaim("email", idToken: idToken, accessToken: nil)

        return CodexCredential(accessToken: accessToken, accountId: accountId, email: email)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// 解码 JWT payload 提取指定 claim（不校验签名，仅本地解析）
    private static func jwtClaim(_ key: String, idToken: String?, accessToken: String?) -> String? {
        for token in [idToken, accessToken].compactMap({ $0 }) {
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            var encoded = String(parts[1])
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
            guard let payloadData = Data(base64Encoded: encoded),
                  let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
            else { continue }

            if let value = nonEmpty(payload[key] as? String) {
                return value
            }
            // OpenAI 也把账号 ID 放在 namespaced claim 里
            if let auth = payload["https://api.openai.com/auth"] as? [String: Any],
               let value = nonEmpty(auth[key] as? String) {
                return value
            }
        }
        return nil
    }
}

// MARK: - 远程配额服务

final class CodexQuotaService: Sendable {
    static let shared = CodexQuotaService()

    /// ChatGPT 网页版自用的用量接口（非公开 API），返回 5 小时 / 每周（/每月）窗口与套餐信息
    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    private init() {}

    /// 查询当前 ChatGPT 账号的 Codex 用量限额。
    /// token 失效（401/403）返回 httpError，由调用方把账号标记为「登录失效」。
    func fetchUsage(accessToken: String, accountId: String?) async -> Result<CodexQuota, QuotaError> {
        var request = URLRequest(url: Self.usageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("KimiCodeBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        if let accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            return .failure(.invalidResponse)
        }
        guard httpResponse.statusCode == 200 else {
            let message = KimiCodeBarQuotaService.extractErrorMessage(from: data) ?? "HTTP \(httpResponse.statusCode)"
            return .failure(.httpError(statusCode: httpResponse.statusCode, message: message))
        }
        guard let quota = Self.parse(data: data), quota.hasAnyWindow || quota.creditsBalance != nil else {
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

    private static func parse(data: Data) -> CodexQuota? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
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
