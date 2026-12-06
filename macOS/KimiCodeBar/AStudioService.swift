import Foundation
import AppKit

// MARK: - AStudio 积分

/// AStudio 积分查询结果：通用池 + 星火池余额 + 套餐名 + 最近到期信息。
/// 每日登录积分领取后 31 天内有效、可累积，与 WorkBuddy / MiniMax 同型。
struct AStudioCredits: Equatable, Sendable {
    /// 通用积分池余额（totalBalance）
    let remaining: Double
    /// 星火积分池余额（sparkTotalBalance），与通用池独立统计
    let sparkRemaining: Double
    let tier: String
    /// 每日登录积分的档位额度（体验版 100 / 标准版 200 / 高级版 400）
    let dailyLoginPoints: Double
    /// 最近一批将到期积分的数量；没有可解析的到期时间时为 0
    let expiringCredits: Double
    /// 最近一批积分的到期时间；没有可解析的到期时间时为 nil
    let expiryDate: Date?

    /// 展示口径：两个池子独立，用户看到的是通用池余额
    var remainingText: String { "\(Int(floor(remaining)))" }

    /// 临期积分展示文本；没有临期信息时为 nil
    var expiringText: String? {
        guard let expiryDate, expiringCredits > 0 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        let calendar = Calendar(identifier: .gregorian)
        if calendar.isDate(expiryDate, inSameDayAs: Date()) {
            formatter.dateFormat = "HH:mm"
            return LanguageManager.tr("今日 %@", arguments: [formatter.string(from: expiryDate)])
        }
        formatter.dateFormat = LanguageManager.resolvedLanguage == .en ? "MMM d" : "M月d日"
        return formatter.string(from: expiryDate)
    }

    /// 7 天内到期的积分视为临期（与 WorkBuddy / MiniMax 一致）
    var isExpiringSoon: Bool {
        guard let expiryDate else { return false }
        return expiryDate.timeIntervalSinceNow <= 7 * 86400
    }
}

enum AStudioFetchOutcome: Equatable {
    case success(AStudioCredits)
    case unauthorized
    case failed(String)
}

/// 每日登录积分领取结果。
/// AStudio 的「签到」= 登录初始化（init-app）+ 奖励弹窗领取（complete）两步：
/// 积分在 init-app 那一步入账，complete 只是关掉弹窗（通知），不是入账凭证。
enum AStudioCheckinOutcome: Equatable {
    /// 本轮观察到积分池正增长（不推断增长来源）
    case claimed(Int)
    /// 服务端确认弹窗领取成功，但本轮余额尚未刷新
    case claimedPendingRefresh
    /// 登录完成且没有待领取奖励，通常表示今天已经领过
    case alreadyCheckedIn
    /// 每日登录活动未启用
    case inactive
    case failed(String)
}

struct AStudioAccountProfile: Equatable {
    let accountId: String
    let displayName: String
}

private final class AStudioNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // 不跟随 3xx：避免 Cookie 被带往非目标主机
        completionHandler(nil)
    }
}

// MARK: - AStudio 服务

/// 讯飞 AStudio（Astron Studio）集成服务：
/// 1. 从本机 ~/.acode/acode/userdata/astron-session.json 读取当前登录账号
/// 2. 调官方账号面接口查双积分池余额 + 每日登录积分领取
///
/// 签到机制（社区实测）：`init-app` 结算当天登录奖励并入账，`client-popups/complete`
/// 只是关掉奖励弹窗；幂等由上游保证，同一天重复调用不会重复加分。
/// 账号数据统一存储在 KimiAccountStore（credentials.json）。
final class AStudioService {
    static let shared = AStudioService()

    /// 账号面 API 基础地址
    private let baseURL = "https://agent.xfyun.cn/xingchen-studio"

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.connectionProxyDictionary = [:]  // 禁用系统代理，直连
        session = URLSession(configuration: config, delegate: AStudioNoRedirectDelegate(), delegateQueue: nil)
    }

    /// AStudio 积分页（底部「控制台」按钮跳转入口）
    static let consoleURL = URL(string: "https://agent.xfyun.cn/")!

    // MARK: - 本地凭据

    /// 会话文件路径：可用 ASTUDIO_DATA_DIR 覆盖（与社区方案一致）
    private var sessionFileURL: URL {
        if let override = ProcessInfo.processInfo.environment["ASTUDIO_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("astron-session.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".acode/acode/userdata/astron-session.json")
    }

    /// 会话文件结构（客户端写入的明文 JSON）
    private struct SessionFile: Decodable {
        let accountId: String?
        let uid: String?
        let token: String?
        let ssoSessionId: String?
        let modelBearerToken: String?
        let loginMethod: String?
        let mobile: String?
        let banned: Bool?
    }

    /// 读取本机当前登录账号（不联网）。失败返回 nil。
    func readCurrentCredential() -> AStudioCredential? {
        let url = sessionFileURL
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SessionFile.self, from: data),
              let accountId = file.accountId, !accountId.isEmpty,
              let token = file.token, !token.isEmpty,
              let ssoSessionId = file.ssoSessionId, !ssoSessionId.isEmpty else {
            return nil
        }
        // banned 账号无法调用账号面接口，直接视为未登录
        if file.banned == true { return nil }
        return AStudioCredential(
            accountId: accountId,
            uid: file.uid ?? accountId,
            token: token,
            ssoSessionId: ssoSessionId,
            mobile: file.mobile,
            lastCheckinDate: nil
        )
    }

    /// 导入本机当前登录账号：读凭据 + 调接口校验可用性并识别套餐档位。
    func importCurrentAccount() async throws -> (credential: AStudioCredential, profile: AStudioAccountProfile) {
        guard let credential = readCurrentCredential() else {
            throw AStudioError.notSignedIn
        }
        guard let config = try? await fetchPlanConfig(credential: credential) else {
            throw AStudioError.unauthorized
        }
        let name = credential.mobile.map { maskMobile($0) } ?? "AStudio \(credential.accountId.suffix(4))"
        return (credential, AStudioAccountProfile(accountId: credential.accountId, displayName: name))
    }

    /// 手机号脱敏：保留前 3 后 4
    private func maskMobile(_ mobile: String) -> String {
        let digits = mobile.filter(\.isNumber)
        guard digits.count >= 11 else { return mobile }
        let prefix = digits.prefix(3)
        let suffix = digits.suffix(4)
        return "\(prefix)****\(suffix)"
    }

    // MARK: - 身份头

    /// 客户端版本号：跟随本机实际安装版本，避免客户端升级后请求头落后
    private static let studioVersion: String = {
        let url = URL(fileURLWithPath: "/Applications/AStudio.app/Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return "3.7.3"
        }
        return version
    }()

    /// macOS 客户端类型标识（Windows/Linux 为 21）
    private static let clientType = "22"

    /// 拼装 Cookie：ssoSessionId / sso_sessionid / account_id / token
    private func cookieHeader(_ credential: AStudioCredential) -> String {
        [
            "ssoSessionId=\(credential.ssoSessionId)",
            "sso_sessionid=\(credential.ssoSessionId)",
            "account_id=\(credential.accountId)",
            "token=\(credential.token)",
        ].joined(separator: "; ")
    }

    private func makeRequest(
        path: String,
        method: String,
        credential: AStudioCredential,
        body: [String: Any]? = nil
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(baseURL)/\(path)")!)
        request.httpMethod = method
        request.setValue(cookieHeader(credential), forHTTPHeaderField: "Cookie")
        request.setValue(Self.studioVersion, forHTTPHeaderField: "studioVersion")
        request.setValue(Self.clientType, forHTTPHeaderField: "clientType")
        request.setValue("AStudio/\(Self.studioVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        } else if method == "POST" {
            // init-app 是无 body 的 POST
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    // MARK: - 请求

    /// 成功信封必须同时满足 flag=true、code=0、data 非空（complete 允许 data 为 null）
    private func perform(
        path: String,
        method: String,
        credential: AStudioCredential,
        body: [String: Any]? = nil,
        allowsNullData: Bool = false
    ) async throws -> [String: Any] {
        let request = makeRequest(path: path, method: method, credential: credential, body: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AStudioError.invalidResponse
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw AStudioError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AStudioError.httpStatus(http.statusCode)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AStudioError.invalidResponse
        }
        // 会话失效：业务码 80000 或失败信封里提示重新登录
        let code = (json["code"] as? NSNumber)?.intValue ?? -1
        if code == 80000 { throw AStudioError.unauthorized }
        let flag = (json["flag"] as? Bool) ?? ((json["flag"] as? NSNumber)?.boolValue ?? false)
        guard flag, code == 0 else {
            let message = (json["message"] as? String) ?? (json["msg"] as? String) ?? "code \(code)"
            if message.contains("登录") || message.lowercased().contains("login") {
                throw AStudioError.unauthorized
            }
            throw AStudioError.serverError(message)
        }
        // 空数组是合法响应（今日已领完 / 无待领取弹窗），不能当失败处理
        if !allowsNullData {
            if let raw = json["data"], raw is NSNull {
                throw AStudioError.invalidResponse
            }
            if json["data"] == nil {
                throw AStudioError.invalidResponse
            }
        }
        return json
    }

    // MARK: - 套餐配置

    private struct PlanConfig {
        let dailyLoginEnabled: Bool
        let dailyLoginPoints: Double
        let tier: String
    }

    /// 读套餐配置：dailyLoginEnabled 仅布尔 false 视为活动关闭，非布尔值继续探测。
    /// 实测结构（2026-12 校验）：
    /// ```
    /// { "dailyLoginEnabled": true, "dailyLoginValidDays": 31,
    ///   "plans": [ { "planCode": "TRIAL", "planName": "体验版", "dailyLoginPoints": 100 }, ... ] }
    /// ```
    /// dailyLoginPoints 在 plans[] 里（按档位），不在顶层；套餐名同样取自 plans。
    private func fetchPlanConfig(credential: AStudioCredential) async throws -> PlanConfig {
        let json = try await perform(path: "membership/plan-config", method: "GET", credential: credential)
        let data = json["data"] as? [String: Any] ?? [:]
        let enabled: Bool
        if let value = data["dailyLoginEnabled"] as? Bool {
            enabled = value
        } else if let value = data["dailyLoginEnabled"] as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() {
            enabled = value.boolValue
        } else {
            enabled = true  // 非布尔值不视为关闭
        }
        // 档位额度从 plans[] 取；顶层字段仅作旧版兜底
        var dailyPoints = numericValue(data, keys: ["dailyLoginPoints", "daily_login_points"]) ?? 0
        var tier = (data["planName"] as? String) ?? (data["plan_name"] as? String) ?? ""
        if let plans = data["plans"] as? [[String: Any]] {
            // 无法从账号面拿到当前档位时，取额度最小的一档（体验版）作为保守展示
            let points = plans.compactMap { numericValue($0, keys: ["dailyLoginPoints"]) }
            if dailyPoints == 0, let minimum = points.min() { dailyPoints = minimum }
            if tier.isEmpty {
                tier = (plans.first?["planName"] as? String) ?? ""
            }
        }
        return PlanConfig(
            dailyLoginEnabled: enabled,
            dailyLoginPoints: dailyPoints,
            tier: tier
        )
    }

    // MARK: - 积分余额

    private struct BalanceSnapshot {
        let total: Double
        let spark: Double
        let expiryDate: Date?
        let expiringCredits: Double
    }

    /// 读双积分池余额（totalBalance 通用池 + sparkTotalBalance 星火池，两池独立）。
    /// 实测结构（2026-12 校验）：
    /// ```
    /// { "totalAmount": 1100, "totalBalance": 1099,
    ///   "activityTotal": 1100, "activityBalance": 1099,
    ///   "activityNextExpireTime": "2027-01-06T15:04:42",
    ///   "sparkTotalBalance": 0, ... }
    /// ```
    /// 每日登录积分入 activity 桶，到期时间在 activityNextExpireTime（ISO8601 无时区，按北京时间）。
    private func fetchBalance(credential: AStudioCredential) async throws -> BalanceSnapshot {
        let json = try await perform(path: "points/balance", method: "GET", credential: credential)
        let data = json["data"] as? [String: Any] ?? [:]

        // 到期时间：优先取 activity 桶（每日登录积分所在），其次任意一个非空桶
        let expiry = parseDate(data["activityNextExpireTime"])
            ?? parseDate(data["memberNextExpireTime"])
            ?? parseDate(data["buyNextExpireTime"])
        // 临期数量取对应桶的余额
        let expiringCredits: Double
        if parseDate(data["activityNextExpireTime"]) != nil {
            expiringCredits = numericValue(data, keys: ["activityBalance"]) ?? 0
        } else if parseDate(data["memberNextExpireTime"]) != nil {
            expiringCredits = numericValue(data, keys: ["memberBalance"]) ?? 0
        } else if parseDate(data["buyNextExpireTime"]) != nil {
            expiringCredits = numericValue(data, keys: ["buyBalance"]) ?? 0
        } else {
            expiringCredits = 0
        }

        return BalanceSnapshot(
            total: numericValue(data, keys: ["totalBalance", "total_balance"]) ?? 0,
            spark: numericValue(data, keys: ["sparkTotalBalance", "spark_total_balance"]) ?? 0,
            expiryDate: expiry,
            expiringCredits: expiringCredits
        )
    }

    // MARK: - 查积分（对外）

    func fetchCredits(credential: AStudioCredential) async -> AStudioFetchOutcome {
        do {
            let config = try await fetchPlanConfig(credential: credential)
            let balance = try await fetchBalance(credential: credential)
            return .success(AStudioCredits(
                remaining: balance.total,
                sparkRemaining: balance.spark,
                tier: simplifyTier(config.tier),
                dailyLoginPoints: config.dailyLoginPoints,
                expiringCredits: balance.expiringCredits,
                expiryDate: balance.expiryDate
            ))
        } catch AStudioError.unauthorized {
            return .unauthorized
        } catch let error as AStudioError {
            return .failed(error.localizedDescription)
        } catch {
            return .failed(LanguageManager.tr("网络错误：%@", arguments: [error.localizedDescription]))
        }
    }

    /// 套餐名简化：保留付费档位，体验版归为免费版
    private func simplifyTier(_ name: String) -> String {
        if name.isEmpty { return "" }
        if name.contains("高级") || name.contains("Pro") || name.contains("Enjoy") { return "高级版" }
        if name.contains("标准") || name.contains("基础") || name.contains("Standard") { return "标准版" }
        if name.contains("体验") || name.contains("试用") || name.contains("免费") || name.contains("Free") {
            return "免费版"
        }
        return name
    }

    // MARK: - 每日登录积分领取

    /// 领取每日登录积分（幂等）。
    /// 流程：plan-config → 余额前值 → init-app（入账发生在这步）→ pending → complete（关弹窗）
    ///      → 等 2.5 秒 → 余额后值 → 差值判据
    func checkin(credential: AStudioCredential) async -> AStudioCheckinOutcome {
        do {
            let config = try await fetchPlanConfig(credential: credential)
            guard config.dailyLoginEnabled else { return .inactive }

            let before = try await fetchBalance(credential: credential)

            // 活跃触发：桌面端每次启动都会调，服务端在这一步结算当天登录奖励并入账
            let initJSON = try await perform(
                path: "tenant-app/v2/init-app",
                method: "POST",
                credential: credential
            )
            // init-app 另要求 banned=false
            if let data = initJSON["data"] as? [String: Any],
               (data["banned"] as? Bool) == true {
                return .failed(LanguageManager.tr("账号已被服务端限制"))
            }

            // 关掉每日奖励弹窗（只是通知，不是入账凭证；幂等，重复调用照常成功）
            let popupCompleted = await completeRewardPopups(credential: credential)

            // 等待服务端刷新余额
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let after = try? await fetchBalance(credential: credential) else {
                // 余额读不到：服务端已确认领取就算成功，不伪报余额增长
                return popupCompleted ? .claimedPendingRefresh : .alreadyCheckedIn
            }

            let delta = (after.total - before.total) + (after.spark - before.spark)
            if delta > 0 {
                return .claimed(Int(delta))
            }
            if popupCompleted {
                return .claimedPendingRefresh
            }
            return .alreadyCheckedIn
        } catch AStudioError.unauthorized {
            return .failed(LanguageManager.tr("登录失效，请重新读取本机账号"))
        } catch let error as AStudioError {
            return .failed(error.localizedDescription)
        } catch {
            return .failed(LanguageManager.tr("网络错误：%@", arguments: [error.localizedDescription]))
        }
    }

    /// 读取待领取弹窗并只完成 DAILY_REWARD_DIALOG / 含 REWARD 的推广位。
    /// 返回是否至少成功 complete 了一条。
    private func completeRewardPopups(credential: AStudioCredential) async -> Bool {
        guard let json = try? await perform(
            path: "client-popups/pending",
            method: "GET",
            credential: credential
        ) else { return false }
        guard let data = json["data"] else { return false }
        let popups: [[String: Any]]
        if let list = data as? [[String: Any]] {
            popups = list
        } else if let wrapper = data as? [String: Any],
                  let list = wrapper["popups"] as? [[String: Any]] {
            popups = list
        } else {
            return false
        }

        var completedAny = false
        for popup in popups {
            let type = (popup["type"] as? String) ?? (popup["popupType"] as? String) ?? ""
            let bizType = (popup["bizType"] as? String) ?? (popup["biz_type"] as? String) ?? ""
            let isReward = type == "DAILY_REWARD_DIALOG"
                || type.contains("REWARD")
                || bizType.contains("REWARD")
            guard isReward else { continue }
            guard let popupID = popup["popupId"] as? String ?? popup["popup_id"] as? String,
                  let instanceKey = popup["instanceKey"] as? String ?? popup["instance_key"] as? String else {
                continue
            }
            // complete 成功时允许 data 为 null
            if let _ = try? await perform(
                path: "client-popups/complete",
                method: "POST",
                credential: credential,
                body: ["popupId": popupID, "instanceKey": instanceKey, "completed": true],
                allowsNullData: true
            ) {
                completedAny = true
            }
        }
        return completedAny
    }

    // MARK: - 客户端状态

    func isClientRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "cn.xfyun.acode"
                || $0.bundleURL?.lastPathComponent == "AStudio.app"
        }
    }

    // MARK: - JSON helpers

    private func numericValue(_ dictionary: [String: Any]?, keys: [String]) -> Double? {
        guard let dictionary else { return nil }
        for key in keys {
            if let value = dictionary[key] as? NSNumber,
               CFGetTypeID(value) != CFBooleanGetTypeID() {
                return value.doubleValue
            }
            if let value = dictionary[key] as? String, let number = Double(value) {
                return number
            }
        }
        return nil
    }

    /// 到期时间解析：兼容秒/毫秒时间戳与常见字符串格式
    private func parseDate(_ value: Any?) -> Date? {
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
        for format in [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ss",      // 服务端返回无时区后缀的 ISO8601（按北京时间）
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
            "yyyy-MM-dd",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }
}

private enum AStudioError: LocalizedError {
    case notSignedIn
    case unauthorized
    case invalidResponse
    case httpStatus(Int)
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return LanguageManager.tr("未检测到 AStudio 本地登录态")
        case .unauthorized:
            return LanguageManager.tr("AStudio 登录凭据已失效，请在客户端重新登录后再读取")
        case .invalidResponse:
            return LanguageManager.tr("AStudio 接口响应格式异常")
        case .httpStatus(let code):
            return LanguageManager.tr("AStudio 接口返回 HTTP %@", arguments: [String(code)])
        case .serverError(let message):
            return LanguageManager.tr("AStudio 接口返回错误：%@", arguments: [message])
        }
    }
}

// MARK: - AStudio 独立刷新轨道

/// AStudio 独立刷新轨道：不阻塞其它平台的刷新。
/// 与 QoderAccountManager / MiniMaxAccountManager 同构：积分刷新与签到调度链分离。
@MainActor
final class AStudioAccountManager: ObservableObject {
    static let shared = AStudioAccountManager()

    @Published private(set) var credits: [UUID: AStudioCredits] = [:]
    @Published private(set) var loadingIDs: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var checkinErrors: [UUID: String] = [:]
    /// 服务端未启用每日登录活动：探测确认后才记录，供卡片灰色信息标展示
    @Published private(set) var checkinBlocked: [UUID: String] = [:]

    private var isRefreshing = false
    private var checkinTask: Task<Void, Never>?

    private init() {}

    func refresh() {
        guard !isRefreshing else { return }
        let accounts = KimiAccountStore.shared.freshAccounts().filter { $0.provider == .aStudio }
        let ids = Set(accounts.map(\.id))
        credits = credits.filter { ids.contains($0.key) }
        errors = errors.filter { ids.contains($0.key) }
        checkinErrors = checkinErrors.filter { ids.contains($0.key) }
        checkinBlocked = checkinBlocked.filter { ids.contains($0.key) }
        guard !accounts.isEmpty else { return }
        isRefreshing = true

        Task { @MainActor in
            defer {
                isRefreshing = false
                startCheckinChain()
            }
            var succeededIDs = Set<UUID>()
            for (index, account) in accounts.enumerated() {
                loadingIDs.insert(account.id)
                guard let credential = KimiAccountStore.shared.freshAccount(id: account.id)?.aStudioCredential else {
                    errors[account.id] = LanguageManager.tr("AStudio 账号凭证缺失")
                    loadingIDs.remove(account.id)
                    continue
                }
                let outcome = await AStudioService.shared.fetchCredits(credential: credential)
                switch outcome {
                case .success(let value):
                    credits[account.id] = value
                    succeededIDs.insert(account.id)
                    errors.removeValue(forKey: account.id)
                case .unauthorized:
                    credits.removeValue(forKey: account.id)
                    errors[account.id] = LanguageManager.tr("AStudio 登录凭据已失效，请在客户端重新登录后再读取")
                case .failed(let message):
                    errors[account.id] = message
                }
                loadingIDs.remove(account.id)
                if index < accounts.count - 1 {
                    let delay = Double.random(in: 3...10)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
            KimiCodeBarModel.shared.applyCreditsAutoSort(for: .aStudio, succeeded: succeededIDs)
        }
    }

    /// 签到调度链：服务端状态是唯一权威，本地日期只作展示记录、不做跳过依据。
    /// 领取动作账号间随机间隔 3~10 分钟防风控；纯探测只间隔 3~10 秒。
    private func startCheckinChain() {
        guard checkinTask == nil else { return }
        checkinTask = Task { @MainActor in
            defer { checkinTask = nil }
            var attemptedThisPass = Set<UUID>()
            while !Task.isCancelled {
                let today = Self.todayString()
                let pending = KimiAccountStore.shared.freshAccounts().filter {
                    $0.provider == .aStudio && !attemptedThisPass.contains($0.id)
                }
                guard let account = pending.first,
                      let credential = account.aStudioCredential else { return }
                attemptedThisPass.insert(account.id)
                var didClaim = false
                let outcome = await AStudioService.shared.checkin(credential: credential)
                switch outcome {
                case .claimed, .claimedPendingRefresh:
                    didClaim = true
                    KimiAccountStore.shared.updateAStudioCheckinDate(id: account.id, date: today)
                    checkinErrors.removeValue(forKey: account.id)
                    checkinBlocked.removeValue(forKey: account.id)
                case .alreadyCheckedIn:
                    // 服务端确认本轮已领（含手动领取）：同步本地记录，供展示与核对
                    KimiAccountStore.shared.updateAStudioCheckinDate(id: account.id, date: today)
                    checkinErrors.removeValue(forKey: account.id)
                    checkinBlocked.removeValue(forKey: account.id)
                case .inactive:
                    checkinErrors.removeValue(forKey: account.id)
                    checkinBlocked[account.id] = LanguageManager.tr("暂未探测到每日登录送积分的资格")
                case .failed(let message):
                    checkinBlocked.removeValue(forKey: account.id)
                    checkinErrors[account.id] = message
                }
                let remaining = KimiAccountStore.shared.freshAccounts().filter {
                    $0.provider == .aStudio && !attemptedThisPass.contains($0.id)
                }
                guard !remaining.isEmpty else { return }
                let delay = didClaim ? Double.random(in: 3...10) * 60 : Double.random(in: 3...10)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    /// 北京时间自然日，仅作本地展示记录，不代表服务端刷新边界、也不用于跳过探测
    private static func todayString() -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)!
        let components = calendar.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}
