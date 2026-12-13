import Foundation

// MARK: - WorkBuddy 积分

/// WorkBuddy 积分查询结果：剩余积分 + 套餐名 + 最近到期信息。
struct WorkBuddyCredits: Equatable {
    let remaining: Double
    let tier: String
    /// 最近一批将到期积分的数量；没有可解析的到期时间时为 0
    let expiringCredits: Double
    /// 最近一批积分的到期时间；没有可解析的到期时间时为 nil
    let expiryDate: Date?

    /// 积分展示文本：截断到整数（不四舍五入），不显示小数
    var remainingText: String {
        "\(Int(floor(remaining)))"
    }

    /// 临期积分展示文本；没有临期信息时为 nil
    var expiringText: String? {
        guard let expiryDate, expiringCredits > 0 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        if calendar.isDate(expiryDate, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
            return LanguageManager.tr("今日 %@", arguments: [formatter.string(from: expiryDate)])
        }
        formatter.dateFormat = LanguageManager.resolvedLanguage == .en ? "MMM d" : "M月d日"
        return formatter.string(from: expiryDate)
    }

    /// 7 天内到期的积分视为临期
    var isExpiringSoon: Bool {
        guard let expiryDate else { return false }
        return expiryDate.timeIntervalSinceNow <= 7 * 86400
    }
}

enum WorkBuddyFetchOutcome: Equatable {
    case success(WorkBuddyCredits)
    case unauthorized
    case failed(String)
}

// MARK: - WorkBuddy 服务

final class WorkBuddyService {
    static let shared = WorkBuddyService()

    private let session: URLSession
    private let baseURL = "https://copilot.tencent.com"

    /// WorkBuddy 控制台（用量 / 套餐页），底部「控制台」按钮跳转入口
    static let consoleURL = URL(string: "https://www.workbuddy.cn/profile/plans-usage")!

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    // MARK: - 迁移旧格式

    /// 旧 workbuddy-accounts.json 的格式（迁移用）
    private struct OldWorkBuddyAccount: Codable {
        var nickname: String
        var uid: String
        var accessToken: String
        var refreshToken: String
        var domain: String
        var alias: String?
        var lastCheckinDate: String?
        var accountSnapshot: Data?
        var authSnapshot: Data?
    }

    /// 迁移旧 workbuddy-accounts.json → KimiAccountStore。
    /// 已迁移过的（accountIdentifier 匹配）跳过，迁移后重命名旧文件。
    static func migrateOldAccounts() {
        let oldFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kimi-code-bar/workbuddy-accounts.json")
        guard FileManager.default.fileExists(atPath: oldFile.path),
              let data = try? Data(contentsOf: oldFile),
              let oldAccounts = try? JSONDecoder().decode([OldWorkBuddyAccount].self, from: data),
              !oldAccounts.isEmpty else { return }

        let store = KimiAccountStore.shared
        for old in oldAccounts {
            // 已迁移则跳过
            if store.snapshot.accounts.contains(where: { $0.accountIdentifier == old.uid }) { continue }
            let cred = WorkBuddyCredential(
                uid: old.uid, nickname: old.nickname,
                accessToken: old.accessToken, refreshToken: old.refreshToken,
                domain: old.domain,
                accountSnapshot: old.accountSnapshot, authSnapshot: old.authSnapshot,
                lastCheckinDate: old.lastCheckinDate
            )
            store.addAccount(KimiAccount(
                id: UUID(), alias: old.alias, provider: .workbuddy,
                credential: .workbuddy(cred), accountIdentifier: old.uid
            ))
        }
        store.ensurePrimaryAccount()
        // 重命名旧文件防止重复迁移
        let migrated = oldFile.appendingPathExtension("migrated")
        try? FileManager.default.moveItem(at: oldFile, to: migrated)
    }

    // MARK: - 每日签到


    /// 今日日期字符串（北京时间 yyyy-MM-dd）
    static func todayString() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f.string(from: Date())
    }

    /// 每日签到结果：区分新领取 / 今日已签 / 活动未开放，避免活动关闭时误记为已签到。
    enum CheckinOutcome {
        case claimed
        case alreadyCheckedIn
        case inactive
        case failed(String)
    }

    /// 每日签到（幂等）。先查官方签到状态：今日已签或活动关闭时不再调用领取接口。
    func checkin(account: KimiAccount) async -> CheckinOutcome {
        guard let cred = account.workBuddyCredential else { return .failed("账号凭证缺失") }
        var currentCred = cred

        let status = await performAuthenticatedRequest(
            path: "/v2/billing/meter/checkin-activity-status",
            accountID: account.id,
            cred: &currentCred,
        )
        switch status {
        case .success(let data, _):
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["code"] as? NSNumber)?.intValue == 0,
                  let statusData = json["data"] as? [String: Any] else {
                return .failed("响应解析失败")
            }
            if (statusData["today_checked_in"] as? Bool) == true { return .alreadyCheckedIn }
            if (statusData["active"] as? Bool) == false { return .inactive }
        case .unauthorized: return .failed("登录失效")
        case .failed(let message): return .failed(message)
        }

        let result = await performAuthenticatedRequest(
            path: "/v2/billing/meter/daily-checkin",
            accountID: account.id,
            cred: &currentCred,
        )
        let data: Data
        switch result {
        case .success(let rawData, _): data = rawData
        case .unauthorized: return .failed("登录失效")
        case .failed(let message): return .failed(message)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failed("响应解析失败")
        }
        let code = (json["code"] as? NSNumber)?.intValue ?? -1
        let msg = (json["msg"] as? String) ?? ""

        if code == 0 { return .claimed }
        if code == 10001 { return .alreadyCheckedIn }
        let lowerMsg = msg.lowercased()
        if lowerMsg.contains("already") || msg.contains("已签") || msg.contains("已领") || msg.contains("今日已") {
            return .alreadyCheckedIn
        }
        return .failed(msg.isEmpty ? "code \(code)" : msg)
    }

    // MARK: - 查积分

    /// 查询指定账号的剩余积分 + 套餐名 + 最近到期信息。
    func fetchCredits(account: KimiAccount) async -> WorkBuddyFetchOutcome {
        guard var cred = account.workBuddyCredential else {
            return .failed("账号凭证缺失")
        }

        let result = await performAuthenticatedRequest(
            path: "/v2/billing/meter/get-user-resource",
            accountID: account.id,
            cred: &cred,
        )
        let data: Data
        switch result {
        case .success(let rawData, _): data = rawData
        case .unauthorized: return .unauthorized
        case .failed(let message): return .failed(message)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = (json["code"] as? NSNumber)?.intValue else {
            return .failed("响应解析失败")
        }
        if code != 0 {
            let msg = (json["msg"] as? String) ?? "code=\(code)"
            return .failed("服务端错误：\(msg)")
        }

        let resp = (json["data"] as? [String: Any])?["Response"] as? [String: Any]
        let d = resp?["Data"] as? [String: Any]
        let accounts = d?["Accounts"] as? [[String: Any]] ?? []

        var total: Double = 0
        var tierName = ""
        var nearestExpiry: Date?
        var nearestExpiryCredits: Double = 0
        for acc in accounts {
            let cycleRemain = preciseRemain(acc)
            total += cycleRemain
            if tierName.isEmpty, cycleRemain > 0,
               let name = acc["PackageName"] as? String, !name.isEmpty {
                tierName = name
            }
            guard cycleRemain > 0,
                  let expiry = parseBillingDate(acc["CycleEndTime"] ?? acc["ExpiredTime"]),
                  expiry > Date() else { continue }
            if nearestExpiry == nil || expiry < nearestExpiry! {
                nearestExpiry = expiry
                nearestExpiryCredits = cycleRemain
            }
        }
        if tierName.isEmpty {
            for acc in accounts {
                if let name = acc["PackageName"] as? String, !name.isEmpty {
                    tierName = name
                    break
                }
            }
        }

        return .success(WorkBuddyCredits(
            remaining: total,
            tier: simplifyTier(tierName),
            expiringCredits: nearestExpiryCredits,
            expiryDate: nearestExpiry
        ))
    }

    // MARK: - 带认证重试的请求

    private enum AuthenticatedResponse {
        case success(Data, WorkBuddyCredential)
        case unauthorized
        case failed(String)
    }

    /// 统一的认证请求：调用前按需刷新 Token，401 时刷新后重放一次。
    /// 积分查询与签到共用，保证两条后台链不会各自使用过期凭证。
    private func performAuthenticatedRequest(
        path: String,
        accountID: UUID,
        cred: inout WorkBuddyCredential,
    ) async -> AuthenticatedResponse {
        if isTokenExpiringSoon(cred.accessToken) {
            switch await refreshCredential(cred, accountID: accountID) {
            case .success(let refreshed): cred = refreshed
            case .sessionReset: return .unauthorized
            case .failed(let message): return .failed(message)
            }
        }

        var didRetryAfterRefresh = false
        while true {
            let request = makeRequest(path: path, cred: cred)
            let data: Data
            let http: HTTPURLResponse
            do {
                let (rawData, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    return .failed("服务端响应格式异常")
                }
                data = rawData
                http = httpResponse
            } catch {
                return .failed("网络错误：\(error.localizedDescription)")
            }

            // 403 可能是策略拒绝，不轮换凭据；401 仅尝试一次刷新，重试仍被拒也不能证明会话失效。
            if http.statusCode == 401 && !didRetryAfterRefresh {
                switch await refreshCredential(cred, accountID: accountID) {
                case .success(let refreshed):
                    didRetryAfterRefresh = true
                    cred = refreshed
                    continue
                case .sessionReset: return .unauthorized
                case .failed(let message): return .failed(message)
                }
            }
            if http.statusCode != 200 {
                return .failed("HTTP \(http.statusCode)")
            }
            return .success(data, cred)
        }
    }

    // MARK: - 刷新 Token（按账号单飞，避免并发轮换同一个 refresh token）

    private enum RefreshOutcome {
        case success(WorkBuddyCredential)
        case sessionReset
        case failed(String)
    }

    private let refreshLock = NSLock()
    private var refreshTasks: [UUID: Task<RefreshOutcome, Never>] = [:]

    private func refreshCredential(_ cred: WorkBuddyCredential, accountID: UUID) async -> RefreshOutcome {
        let task = refreshLock.withLock {
            if let existing = refreshTasks[accountID] { return existing }
            let created = Task { () -> RefreshOutcome in
                guard let current = KimiAccountStore.shared.freshAccount(id: accountID)?.workBuddyCredential,
                      current.uid == cred.uid else { return .failed(LanguageManager.tr("账号凭据已变更，请稍后重试")) }
                if current.accessToken != cred.accessToken || current.refreshToken != cred.refreshToken { return .success(current) }
                let outcome = await self.refreshToken(cred: cred)
                if case .success(let refreshed) = outcome,
                   !KimiAccountStore.shared.updateWorkBuddyCredentialAfterRefresh(id: accountID, previous: cred, refreshed: refreshed) {
                    return .failed(LanguageManager.tr("账号凭据已变更，请稍后重试"))
                }
                return outcome
            }
            refreshTasks[accountID] = created
            return created
        }

        let refreshed = await task.value
        refreshLock.withLock {
            if refreshTasks[accountID] == task { refreshTasks.removeValue(forKey: accountID) }
        }
        return refreshed
    }

    // MARK: - 刷新 Token

    private func refreshToken(cred: WorkBuddyCredential) async -> RefreshOutcome {
        guard !cred.refreshToken.isEmpty else { return .failed(LanguageManager.tr("账号凭证缺失")) }
        var req = URLRequest(url: URL(string: baseURL + "/v2/plugin/auth/token/refresh")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(cred.domain, forHTTPHeaderField: "X-Domain")
        req.setValue(cred.refreshToken, forHTTPHeaderField: "X-Refresh-Token")
        req.setValue("plugin", forHTTPHeaderField: "X-Auth-Refresh-Source")
        Self.applyIdentityHeaders(to: &req)
        req.httpBody = "{}".data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            return .failed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { return .failed(LanguageManager.tr("响应解析失败")) }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let code = (json?["code"] as? NSNumber)?.intValue
        if [200, 400, 401, 403].contains(http.statusCode), code == 12153 { return .sessionReset }
        guard (200..<300).contains(http.statusCode) else { return .failed("HTTP \(http.statusCode)") }
        if let code, code != 0 { return .failed("code \(code)") }
        guard let d = json?["data"] as? [String: Any],
              let newAT = d["accessToken"] as? String, !newAT.isEmpty else {
            return .failed(LanguageManager.tr("响应解析失败"))
        }
        var refreshed = cred
        if let value = d["refreshToken"] {
            guard let newRT = value as? String, !newRT.isEmpty else { return .failed(LanguageManager.tr("响应解析失败")) }
            refreshed.refreshToken = newRT
        }
        refreshed.accessToken = newAT
        return .success(refreshed)
    }

    // MARK: - 构建请求

    private static let workBuddyIdentityVersion = "5.11.3"

    private static func applyIdentityHeaders(to req: inout URLRequest) {
        req.setValue("WorkBuddy", forHTTPHeaderField: "X-IDE-Type")
        req.setValue("WorkBuddy", forHTTPHeaderField: "X-IDE-Name")
        req.setValue(workBuddyIdentityVersion, forHTTPHeaderField: "X-IDE-Version")
        req.setValue("SaaS", forHTTPHeaderField: "X-Product")
        req.setValue("true", forHTTPHeaderField: "X-Private-Data")
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "x-requested-with")
        req.setValue("1", forHTTPHeaderField: "x-codebuddy-request")
        req.setValue("WorkBuddy/\(workBuddyIdentityVersion)", forHTTPHeaderField: "User-Agent")
    }

    private func makeRequest(path: String, cred: WorkBuddyCredential) -> URLRequest {
        let url = URL(string: baseURL + path)!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        Self.applyIdentityHeaders(to: &req)

        if !cred.isApiKeyMode {
            req.setValue(cred.uid, forHTTPHeaderField: "X-User-Id")
            req.setValue(cred.domain, forHTTPHeaderField: "X-Domain")
            req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        }
        req.httpBody = "{}".data(using: .utf8)
        return req
    }

    // MARK: - JWT 工具

    private func isTokenExpiringSoon(_ token: String, withinHours hours: Double = 1) -> Bool {
        guard let expiry = tokenExpiryDate(token) else { return true }
        return expiry.timeIntervalSinceNow < hours * 3600
    }

    private func tokenExpiryDate(_ token: String) -> Date? {
        guard let payload = decodeJWTPayload(token),
              let exp = payload["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    private func decodeJWTPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var s = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        guard let data = Data(base64Encoded: s) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// 把积分包的到期时间解析为 Date；兼容服务端的 "yyyy-MM-dd HH:mm:ss"、ISO8601 与秒/毫秒时间戳。
    private func parseBillingDate(_ value: Any?) -> Date? {
        if let timestamp = value as? Double {
            return Date(timeIntervalSince1970: timestamp > 1e12 ? timestamp / 1000 : timestamp)
        }
        if let timestamp = value as? Int {
            return Date(timeIntervalSince1970: Double(timestamp) > 1e12 ? Double(timestamp) / 1000 : Double(timestamp))
        }
        guard let text = value as? String, !text.isEmpty else { return nil }
        if let timestamp = Double(text) {
            return Date(timeIntervalSince1970: timestamp > 1e12 ? timestamp / 1000 : timestamp)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }

    /// 读取积分包的 CycleCapacityRemainPrecise（字符串或数字）
    private func preciseRemain(_ acc: [String: Any]) -> Double {
        if let r = acc["CycleCapacityRemainPrecise"] as? Double { return r }
        if let r = acc["CycleCapacityRemainPrecise"] as? String, let v = Double(r) { return v }
        if let r = acc["CycleCapacityRemain"] as? Double { return r }
        if let r = acc["CycleCapacityRemain"] as? Int { return Double(r) }
        return 0
    }

    /// 套餐名简化：保留标准/高级/旗舰等付费档位，体验/裂变包归为免费版。
    private func simplifyTier(_ packageName: String) -> String {
        if packageName.isEmpty { return "" }
        if packageName.contains("旗舰") { return "旗舰版" }
        if packageName.contains("高级") || packageName.contains("Advanced") { return "高级版" }
        if packageName.contains("标准") || packageName.contains("Standard") || packageName.contains("专业")
            || packageName.contains("Pro") || packageName.contains("付费") {
            return "标准版"
        }
        if packageName.contains("体验") || packageName.contains("裂变") || packageName.contains("个人") {
            return "免费版"
        }
        return packageName.replacingOccurrences(of: "CodeBuddy", with: "")
    }
}
