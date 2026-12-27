import Foundation

enum QuotaError: Error, Equatable {
    case invalidKeyFormat
    case providerError(String)
    case invalidURL
    case networkError(String)
    case httpError(statusCode: Int, message: String)
    case invalidResponse
}

struct QuotaDetail: Equatable {
    let used: Int
    let limit: Int
    let remaining: Int
    let resetTime: Date?
    let percentage: Int
}

struct BoosterWallet: Equatable {
    let status: String
    let isEnabled: Bool
    let currency: String
    let balanceYuan: Double
    let monthlyChargeLimitEnabled: Bool
    let monthlyChargeLimitCents: Int
    let monthlyUsedCents: Int
    let topupLimitCents: Int

    var monthlyChargeLimitYuan: Double { Double(monthlyChargeLimitCents) / 100.0 }
    var monthlyUsedYuan: Double { Double(monthlyUsedCents) / 100.0 }
    var topupLimitYuan: Double { Double(topupLimitCents) / 100.0 }
}

struct ResetCardItem: Equatable, Identifiable {
    let id: String
    let name: String
    let expiredAt: Date?
    let status: String

    /// 官方默认卡名兜底（card_name 为空时显示「额度重置卡」）
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? LanguageManager.tr("额度重置卡") : trimmed
    }

    /// 官方从卡名文本中正则提取百分比（如「50%」），用于确认弹窗提示恢复比例
    var monthlyPercentText: String? {
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?%"#) else { return nil }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let r = Range(match.range, in: name) else { return nil }
        return String(name[r])
    }
}

struct ResetCardEligibility: Equatable {
    let usable: Bool
    let reason: String
    let isLegacyPlan: Bool
    let resetCode5h: Bool
    let resetCode7d: Bool
}

struct ResetCardUseResult: Equatable {
    let card: ResetCardItem
    let quotaRefreshed: Bool
}

struct ResetCardAPIError: Error, Equatable {
    let message: String
    let code: String?
    let statusCode: Int
}

struct KimiQuota: Equatable {
    /// 7 天（周）用量。新会员体系（月度计费套餐）已取消每周额度，
    /// 后端响应中不再有该窗口，此时为 nil，UI 不展示周维度。
    let weekly: QuotaDetail?
    let fiveHour: QuotaDetail
    let totalQuota: QuotaDetail
    /// 月度总额度（新会员体系的月限额）。仅部分账号的后端响应包含该字段：
    /// 服务端只下发 used_ratio（0~1 小数）与 reset_time，无绝对数值，
    /// 这里存成 used=百分比、limit=100 的 QuotaDetail 以复用现有展示逻辑。nil 表示未返回，UI 不展示。
    let monthly: QuotaDetail?
    let membershipLevel: String?
    let boosterWallet: BoosterWallet?
    /// 可用重置卡数量（来自独立的 /quota-reset-cards 接口，拉取失败时为 0）
    var resetCardCount: Int = 0
    /// 可用重置卡中最早的到期时间（无可用卡或接口未返回有效时间时为 nil）
    var resetCardNextExpiry: Date? = nil
    /// 当前可用重置卡完整列表（供「使用」按钮核销选择）
    var resetCards: [ResetCardItem] = []
    /// 本次重置卡接口是否拉取失败（失败时由上层保留旧缓存数量，避免抖动清零）
    var resetCardFetchFailed: Bool = false
    /// 账号唯一标识（user 对象中的 id/phone/email，取第一个非空值；都没有则为 nil）。
    /// 仅用于多账号添加时的尽力去重，界面不展示。
    let userIdentifier: String?

    /// 会员等级显示名：API 返回 LEVEL_* 枚举，映射为 Kimi 官方会员名称（音乐速度术语，不做本地化）。
    /// 未知等级回退为去 LEVEL_ 前缀后的优雅格式（PRO_MAX → Pro Max），避免官方新增等级时显示错误名称。
    static func membershipDisplayName(_ level: String) -> String {
        switch level.uppercased() {
        case "LEVEL_FREE": return "Free"
        case "LEVEL_TRIAL", "TRIAL": return "Trial"
        case "LEVEL_BASIC": return "Adagio"
        case "LEVEL_STANDARD": return "Moderato"
        case "LEVEL_INTERMEDIATE": return "Allegretto"
        case "LEVEL_ADVANCED": return "Allegro"
        case "LEVEL_PREMIUM": return "Vivace"
        default:
            // 未知等级：去 LEVEL_ 前缀，逐词首字母大写（如 PRO_MAX → Pro Max），不做全大写展示
            let trimmed = level.replacingOccurrences(of: "LEVEL_", with: "", options: .caseInsensitive)
            let pretty = trimmed.replacingOccurrences(of: "_", with: " ").lowercased().capitalized
            return pretty.isEmpty ? LanguageManager.tr("未知") : pretty
        }
    }
}

/// 宽松字符串解析：兼容服务端把标识字段以数字形式返回的情况
private struct LenientString: Codable {
    let value: String?

    init(value: String?) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            value = string
        } else if let int = try? container.decode(Int.self) {
            value = String(int)
        } else if let double = try? container.decode(Double.self) {
            value = String(double)
        } else {
            value = nil
        }
    }
}

final class KimiCodeBarQuotaService {
    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// 不带毫秒部分的 ISO8601（新会员体系 usages 下的 reset_time 就是这种格式）
    private let isoFormatterNoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// 查询配额。token 可以是 API Key（sk-kimi- 前缀）或 OAuth access token，
    /// 两者均以同样的 `Authorization: Bearer` 头携带，服务端不做区分。
    func fetchQuota(token: String) async -> Result<KimiQuota, QuotaError> {
        guard !token.isEmpty else {
            return .failure(.invalidKeyFormat)
        }

        guard let url = URL(string: "https://api.kimi.com/coding/v1/usages") else {
            return .failure(.invalidURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        do {
            // 与 /usages 并发拉取，避免重置卡接口缓慢时串行拖慢额度卡片展示
            async let cardsResult = fetchAvailableResetCards(token: token)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.invalidResponse)
            }

            if http.statusCode != 200 {
                let message = Self.extractErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
                return .failure(.httpError(statusCode: http.statusCode, message: message))
            }

            guard var quota = parse(data) else {
                return .failure(.invalidResponse)
            }
            if let cards = await cardsResult {
                quota.resetCards = cards
                quota.resetCardCount = cards.count
                quota.resetCardNextExpiry = cards.compactMap(\.expiredAt).min()
            } else {
                quota.resetCardFetchFailed = true
            }
            return .success(quota)
        } catch {
            return .failure(.networkError(error.localizedDescription))
        }
    }

    private func fetchAvailableResetCards(token: String) async -> [ResetCardItem]? {
        guard let url = URL(string: "https://api.kimi.com/coding/v1/quota-reset-cards?page_size=100") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let available = json["available_cards"] as? [[String: Any]] else {
            return nil
        }
        return available.compactMap { Self.parseResetCard($0, parseDate: parseDate) }
    }

    nonisolated private static func parseResetCard(
        _ dict: [String: Any],
        parseDate: (String?) -> Date?
    ) -> ResetCardItem? {
        guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
        return ResetCardItem(
            id: id,
            name: dict["card_name"] as? String ?? "",
            expiredAt: parseDate(dict["expired_at"] as? String),
            status: dict["status"] as? String ?? "available"
        )
    }

    private var languageHeaderValue: String {
        LanguageManager.resolvedLanguage == .zhHans ? "zh-CN" : "en-US"
    }

    private func buildResetCardRequest(path: String, method: String) -> URLRequest? {
        guard let encodedID = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.kimi.com/coding/v1/quota-reset-cards/\(encodedID)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(languageHeaderValue, forHTTPHeaderField: "X-Language")
        return request
    }

    /// 使用前资格检查（官方第一步，只读）：GET /quota-reset-cards/{id}/eligibility
    func checkResetCardEligibility(cardID: String, token: String) async -> Result<ResetCardEligibility, ResetCardAPIError> {
        guard var request = buildResetCardRequest(path: "\(cardID)/eligibility", method: "GET") else {
            return .failure(ResetCardAPIError(message: "无效请求地址", code: nil, statusCode: -1))
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(ResetCardAPIError(message: LanguageManager.tr("网络错误"), code: nil, statusCode: -1))
            }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if http.statusCode != 200 {
                let err = Self.extractAPIError(json, statusCode: http.statusCode)
                return .failure(ResetCardAPIError(message: err.message, code: err.code, statusCode: http.statusCode))
            }
            guard let json, let usable = json["usable"] as? Bool else {
                return .failure(ResetCardAPIError(message: LanguageManager.tr("无法解析 API 返回数据"), code: nil, statusCode: http.statusCode))
            }
            let reason = (json["reason"] as? String) ?? (usable ? "none" : "unspecified")
            return .success(ResetCardEligibility(
                usable: usable,
                reason: reason,
                isLegacyPlan: json["is_legacy_plan"] as? Bool ?? false,
                resetCode5h: json["reset_code_5h"] as? Bool ?? false,
                resetCode7d: json["reset_code_7d"] as? Bool ?? false
            ))
        } catch {
            return .failure(ResetCardAPIError(message: error.localizedDescription, code: nil, statusCode: -1))
        }
    }

    /// 核销重置卡（官方确认后第二步）：POST /quota-reset-cards/{id}/use，无 body
    func useResetCard(cardID: String, token: String) async -> Result<ResetCardUseResult, ResetCardAPIError> {
        guard let url = URL(string: "https://api.kimi.com/coding/v1/quota-reset-cards/\(cardID)/use") else {
            return .failure(ResetCardAPIError(message: "无效请求地址", code: nil, statusCode: -1))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(languageHeaderValue, forHTTPHeaderField: "X-Language")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(ResetCardAPIError(message: LanguageManager.tr("网络错误"), code: nil, statusCode: -1))
            }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if http.statusCode != 200 {
                let err = Self.extractAPIError(json, statusCode: http.statusCode)
                return .failure(ResetCardAPIError(message: err.message, code: err.code, statusCode: http.statusCode))
            }
            guard let cardDict = json?["card"] as? [String: Any],
                  let card = Self.parseResetCard(cardDict, parseDate: parseDate) else {
                return .failure(ResetCardAPIError(message: LanguageManager.tr("无法解析 API 返回数据"), code: nil, statusCode: http.statusCode))
            }
            return .success(ResetCardUseResult(card: card, quotaRefreshed: json?["quota_refreshed"] as? Bool ?? false))
        } catch {
            return .failure(ResetCardAPIError(message: error.localizedDescription, code: nil, statusCode: -1))
        }
    }

    /// 与官方 CLI 一致的 error.code / message 提取（ue / C 函数规则）
    nonisolated private static func extractAPIError(_ json: [String: Any]?, statusCode: Int) -> (message: String, code: String?) {
        var code: String?
        if let dict = json {
            let rawError = dict["error"]
            let errorDict = rawError as? [String: Any]
            code = errorDict?["code"] as? String
            if code == nil { code = dict["code"] as? String }

            var message: String?
            for key in ["error_description", "message", "detail"] {
                if let v = dict[key] as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty {
                    message = v
                    break
                }
            }
            if message == nil, let errStr = rawError as? String, !errStr.isEmpty {
                message = errStr
            }
            if message == nil, let errorDict {
                for key in ["message", "error_description", "detail"] {
                    if let v = errorDict[key] as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty {
                        message = v
                        break
                    }
                }
            }
            if let message {
                return (message, code)
            }
        }
        return ("HTTP \(statusCode)", code)
    }

    func fetchDisplayText(token: String) async -> String {
        let result = await fetchQuota(token: token)
        switch result {
        case .success(let quota):
            if let weekly = quota.weekly {
                return LanguageManager.tr("周%1$d%% 5h %2$d%%", arguments: [weekly.percentage, quota.fiveHour.percentage])
            }
            if let monthly = quota.monthly {
                return LanguageManager.tr("30d %1$d%% · 5h %2$d%%", arguments: [monthly.percentage, quota.fiveHour.percentage])
            }
            return LanguageManager.tr("5h %d%%", arguments: [quota.fiveHour.percentage])
        case .failure:
            return "--"
        }
    }

    static func extractErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let msg = json["error"] as? String { return msg }
            if let msg = json["message"] as? String { return msg }
            if let detail = json["detail"] as? String { return detail }
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
        }
        if let text = String(data: data, encoding: .utf8), !text.isEmpty {
            return text
        }
        return nil
    }

    private func parse(_ data: Data) -> KimiQuota? {
        struct Response: Codable {
            struct Usage: Codable {
                let limit: String?
                let used: String?
                let remaining: String?
                let resetTime: String?
            }
            struct Limit: Codable {
                struct Window: Codable { let duration: Int }
                struct Detail: Codable {
                    let limit: String?
                    let used: String?
                    let remaining: String?
                    let resetTime: String?
                }
                let window: Window
                let detail: Detail
            }
            struct TotalQuota: Codable {
                let limit: String?
                let remaining: String?
            }
            /// 新会员体系的按窗口用量汇总：官方 CLI 只下发 used_ratio + reset_time，
            /// 没有绝对数值。月限额（limit_month_total）仅部分账号返回。
            struct Usages: Codable {
                struct RatioEntry: Codable {
                    let usedRatio: Double?
                    let resetTime: String?

                    // usages 下的子字段是蛇形命名（与 limits.detail 的 camelCase 不同）
                    enum CodingKeys: String, CodingKey {
                        case usedRatio = "used_ratio"
                        case resetTime = "reset_time"
                    }
                }
                let limit5h: RatioEntry?
                let limit7d: RatioEntry?
                let limitMonthTotal: RatioEntry?
                // 月额度中 Kimi Code 消耗的部分（新会员体系下发）。当前 UI 只展示总额度
                // limitMonthTotal（与 Kimi 网页/App 共用额度池，是真正会触顶的限额），
                // 该字段暂仅解析保留，未消费。
                let limitMonthCode: RatioEntry?

                enum CodingKeys: String, CodingKey {
                    case limit5h = "limit_5h"
                    case limit7d = "limit_7d"
                    case limitMonthTotal = "limit_month_total"
                    case limitMonthCode = "limit_month_code"
                }
            }
            struct User: Codable {
                struct Membership: Codable {
                    let level: String?
                }
                let membership: Membership?
                // 账号唯一标识候选字段，宽松解析（服务端可能以数字形式返回 id）
                let id: LenientString?
                let phone: LenientString?
                let email: LenientString?
            }
            struct BoosterWallet: Codable {
                struct Money: Codable {
                    let currency: String?
                    let priceInCents: String?
                }
                struct Balance: Codable {
                    let amount: String?
                    let amountLeft: String?
                    let unit: String?
                }
                let status: String?
                let balance: Balance?
                let monthlyChargeLimitEnabled: Bool?
                let monthlyChargeLimit: Money?
                let monthlyUsed: Money?
                let topupLimit: Money?
            }
            let usage: Usage?
            let limits: [Limit]?
            let totalQuota: TotalQuota?
            let usages: Usages?
            let user: User?
            let boosterWallet: BoosterWallet?
        }

        guard let resp = try? JSONDecoder().decode(Response.self, from: data) else {
            return nil
        }

        // 新会员体系的按窗口用量汇总只下发 used_ratio（0~1 小数）+ reset_time，
        // 换算为百分比存进 QuotaDetail（used=百分比、limit=100）以复用现有展示逻辑。
        func makePercentDetail(usedRatio: Double?, resetTime: String?) -> QuotaDetail? {
            guard let usedRatio else { return nil }
            let pct = max(0, min(100, Int((usedRatio * 100).rounded())))
            return QuotaDetail(
                used: pct,
                limit: 100,
                remaining: 100 - pct,
                resetTime: parseDate(resetTime),
                percentage: pct
            )
        }

        // 周用量：老套餐走 usage 对象的绝对数值；新会员体系（月度计费套餐）没有 7 天窗口，
        // usage 与 usages.limit_7d 都不返回，此时 weekly 为 nil，UI 按字段有无动态展示。
        // usage 对象存在但字段全空（服务端可能返回空壳对象）时视为未下发，继续回退 limit_7d。
        let weekly: QuotaDetail?
        if let usage = resp.usage, usage.limit != nil || usage.used != nil || usage.remaining != nil {
            weekly = makeDetail(
                limit: usage.limit,
                used: usage.used,
                remaining: usage.remaining,
                resetTime: usage.resetTime
            )
        } else if let entry = resp.usages?.limit7d {
            weekly = makePercentDetail(usedRatio: entry.usedRatio, resetTime: entry.resetTime)
        } else {
            weekly = nil
        }

        // 5 小时用量：优先 limits 数组（window 300 分钟）的绝对数值；
        // 数组缺失时回退 usages.limit_5h 的 used_ratio（与周/月维度同一兜底策略）。
        var fiveHour = QuotaDetail(used: 0, limit: 0, remaining: 0, resetTime: nil, percentage: 0)
        if let limit = resp.limits?.first(where: { $0.window.duration == 300 }) {
            fiveHour = makeDetail(
                limit: limit.detail.limit,
                used: limit.detail.used,
                remaining: limit.detail.remaining,
                resetTime: limit.detail.resetTime
            )
        } else if let detail = makePercentDetail(
            usedRatio: resp.usages?.limit5h?.usedRatio,
            resetTime: resp.usages?.limit5h?.resetTime
        ) {
            fiveHour = detail
        }

        let totalQuota = makeDetail(
            limit: resp.totalQuota?.limit,
            used: nil,
            remaining: resp.totalQuota?.remaining,
            resetTime: nil
        )

        // 月度总额度：后端未返回该字段（老计划可能不返回）时为 nil，UI 按字段有无动态展示。
        let monthly = makePercentDetail(
            usedRatio: resp.usages?.limitMonthTotal?.usedRatio,
            resetTime: resp.usages?.limitMonthTotal?.resetTime
        )

        let membershipLevel = resp.user?.membership?.level

        let boosterWallet: BoosterWallet? = {
            guard let raw = resp.boosterWallet else { return nil }
            let status = raw.status ?? "STATUS_UNKNOWN"
            let upperStatus = status.uppercased()
            let isEnabled = upperStatus == "STATUS_ACTIVE" || upperStatus == "STATUS_ENABLED"
            let currency = raw.monthlyChargeLimit?.currency
                ?? raw.monthlyUsed?.currency
                ?? raw.topupLimit?.currency
                ?? "CNY"
            let monthlyChargeLimitCents = Int(raw.monthlyChargeLimit?.priceInCents ?? "0") ?? 0
            let monthlyUsedCents = Int(raw.monthlyUsed?.priceInCents ?? "0") ?? 0
            // 真实余额来自 balance.amountLeft，单位为 1e-8 元（如 315250700 = ¥3.15）。
            // 仅在加油包处于启用状态时才读取该字段——未启用时接口可能返回一个与
            // 「月度上限 - 月度消费」相关的值（例如 ¥75），而非用户真正的钱包余额，
            // 此时应显示 ¥0。同时，接口未返回该字段时也不做估算。
            let balanceYuan: Double
            if isEnabled, let amountLeft = raw.balance?.amountLeft, let v = Double(amountLeft) {
                balanceYuan = max(0, v / 100_000_000.0)
            } else {
                balanceYuan = 0
            }
            return BoosterWallet(
                status: status,
                isEnabled: isEnabled,
                currency: currency,
                balanceYuan: balanceYuan,
                // proto3 JSON 中 false 会被省略，缺省即未启用月度上限（网页端显示「无限制」）
                monthlyChargeLimitEnabled: raw.monthlyChargeLimitEnabled ?? false,
                monthlyChargeLimitCents: monthlyChargeLimitCents,
                monthlyUsedCents: monthlyUsedCents,
                topupLimitCents: Int(raw.topupLimit?.priceInCents ?? "0") ?? 0
            )
        }()

        return KimiQuota(
            weekly: weekly,
            fiveHour: fiveHour,
            totalQuota: totalQuota,
            monthly: monthly,
            membershipLevel: membershipLevel,
            boosterWallet: boosterWallet,
            userIdentifier: [resp.user?.id?.value, resp.user?.phone?.value, resp.user?.email?.value]
                .compactMap { $0 }
                .first(where: { !$0.isEmpty })
        )
    }

    private func makeDetail(limit: String?, used: String?, remaining: String?, resetTime: String?) -> QuotaDetail {
        let li = Int(limit ?? "0") ?? 0
        let us: Int
        if let used = used, let v = Int(used) {
            us = v
        } else if let remaining = remaining, let v = Int(remaining) {
            us = max(0, li - v)
        } else {
            us = 0
        }
        let re = max(0, li - us)
        let pct = li > 0 ? Int(Double(us) / Double(li) * 100) : 0
        return QuotaDetail(used: us, limit: li, remaining: re, resetTime: parseDate(resetTime), percentage: pct)
    }

    private func parseDate(_ string: String?) -> Date? {
        guard let string = string else { return nil }
        if let date = isoFormatter.date(from: string) {
            return date
        }
        if let date = isoFormatterNoFraction.date(from: string) {
            return date
        }
        let fallback = DateFormatter()
        fallback.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return fallback.date(from: string)
    }
}

extension QuotaDetail {
    var timeUntilReset: String {
        guard let resetTime = resetTime else { return LanguageManager.tr("未知") }
        let now = Date()
        if resetTime <= now {
            return LanguageManager.tr("即将重置")
        }
        let components = Calendar.current.dateComponents([.day, .hour, .minute], from: now, to: resetTime)
        if let day = components.day, day > 0 {
            return LanguageManager.tr("%1$d天%2$d小时后重置", arguments: [day, components.hour ?? 0])
        }
        if let hour = components.hour, hour > 0 {
            return LanguageManager.tr("%1$d小时%2$d分钟后重置", arguments: [hour, components.minute ?? 0])
        }
        if let minute = components.minute, minute > 0 {
            return LanguageManager.tr("%d分钟后重置", arguments: [minute])
        }
        return LanguageManager.tr("即将重置")
    }

    var resetTimeText: String {
        guard let resetTime = resetTime else { return LanguageManager.tr("未知") }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: resetTime)
    }
}
