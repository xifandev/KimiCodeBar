import Foundation
import AppKit
import CryptoKit
import CommonCrypto

// MARK: - MiniMax Code 积分

/// MiniMax Code 积分查询结果：剩余积分 + 套餐名 + 最近到期信息。
/// 签到积分自到账起 30 天有效、可累积，与 WorkBuddy 同型。
struct MiniMaxCredits: Equatable, Sendable {
    let remaining: Double
    let tier: String
    /// 最近一批将到期积分的数量；没有可解析的到期时间时为 0
    let expiringCredits: Double
    /// 最近一批积分的到期时间；没有可解析的到期时间时为 nil
    let expiryDate: Date?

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

    /// 7 天内到期的积分视为临期（与 WorkBuddy 一致）
    var isExpiringSoon: Bool {
        guard let expiryDate else { return false }
        return expiryDate.timeIntervalSinceNow <= 7 * 86400
    }
}

/// fetchCredits 的返回类型：区分正常 / 登录失效 / 其他失败，供 UI 给出对应状态提示。
enum MiniMaxFetchOutcome: Equatable {
    case success(MiniMaxCredits)
    case unauthorized
    case failed(String)
}

/// 每日签到结果。
/// - claimed：本次新领取
/// - alreadyCheckedIn：服务端确认今日已领（含用户在客户端手动领取）
/// - inactive：签到活动未开放
/// - failed：网络 / 业务错误
enum MiniMaxCheckinOutcome: Equatable {
    case claimed(Int)
    case alreadyCheckedIn
    case inactive
    case failed(String)
}

struct MiniMaxAccountProfile: Equatable {
    let accountKey: String
    let displayName: String
}

private final class MiniMaxNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // 跨源重定向会丢弃 Authorization 头，导致「假 401」。一律不跟随，由调用方直连正确域名。
        completionHandler(nil)
    }
}

// MARK: - MiniMax Code 服务

/// MiniMax Code 集成服务：
/// 1. 从本机 ~/.minimax/auth 读取当前登录账号（Shared MCode OAuth 架构）
/// 2. 调官方接口查积分 + 每日签到（带 x-timestamp / x-signature / yy 签名）
/// 3. access token 临期时按官方 refresh_token grant 续期并安全写回
///
/// 客户端自 2026-10-19 起改用 Shared MCode OAuth：凭据由主进程写入
/// `~/.minimax/auth/<buildEnv>/<region>/<clientId>/auth.json`，内含不透明 token
/// （`mmoat_` 前缀，非 JWT），鉴权头为 `Authorization: Bearer`。
///
/// 账号数据统一存储在 KimiAccountStore（credentials.json），本服务只负责
/// MiniMax 特有的 API 调用与本地 auth 文件操作。
final class MiniMaxService {
    static let shared = MiniMaxService()

    /// 国内站 API 源站（直连，绕开 agent.minimax.io 的 307 区域路由——跨源重定向会丢 Authorization 头）
    private let baseURL = "https://agent.minimax.cn"
    /// OAuth token 端点（refresh_token grant）
    private let tokenURL = "https://account.minimax.cn/oauth2/token"
    /// 客户端 ID（与 auth.json 的 clientId 一致）
    private let clientID = "mcode-public"

    private let session: URLSession

    /// 签名盐值：客户端前端 bundle（mavis-chat axios 拦截器）里的明文常量。
    /// 服务端改版时可能变化，届时签到会统一返回 HTTP 400 invalid signature——集中在此便于排查。
    private static let signatureSalt = "I*7Cf%WZ#S&%1RlZJ&C2"

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.connectionProxyDictionary = [:]  // 禁用系统代理，直连
        session = URLSession(configuration: config, delegate: MiniMaxNoRedirectDelegate(), delegateQueue: nil)
    }

    /// MiniMax Code 用量页（底部「控制台」按钮跳转入口）
    static let consoleURL = URL(string: "https://agent.minimax.cn/")!

    // MARK: - 本地凭据路径

    /// 数据根目录：默认 ~/.minimax，可用 MINIMAX_DATA_DIR 覆盖（与客户端一致）
    private var dataRoot: URL {
        if let override = ProcessInfo.processInfo.environment["MINIMAX_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".minimax", isDirectory: true)
    }

    /// 候选凭据目录：prod/cn 优先，其次 prod/en（海外账号）。
    /// 客户端按 region 分目录存放，签到接口只认同 region 签出的 token。
    private var candidateAuthDirectories: [URL] {
        ["prod/cn", "prod/en"].map {
            dataRoot
                .appendingPathComponent("auth", isDirectory: true)
                .appendingPathComponent($0, isDirectory: true)
                .appendingPathComponent(clientID, isDirectory: true)
        }
    }

    private func authFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("auth.json")
    }

    private func authStateFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("auth-state.json")
    }

    /// 当前客户端登录态所在的凭据目录（按 auth.json 修改时间取最新；只存在一个时即它）
    private var activeAuthDirectory: URL? {
        let existing = candidateAuthDirectories.filter {
            FileManager.default.fileExists(atPath: authFileURL(in: $0).path)
        }
        guard !existing.isEmpty else { return nil }
        if existing.count == 1 { return existing[0] }
        return existing.max { lhs, rhs in
            let l = (try? FileManager.default.attributesOfItem(atPath: authFileURL(in: lhs).path)[.modificationDate] as? Date) ?? .distantPast
            let r = (try? FileManager.default.attributesOfItem(atPath: authFileURL(in: rhs).path)[.modificationDate] as? Date) ?? .distantPast
            return l < r
        }
    }

    // MARK: - 凭据读取

    /// auth.json 的磁盘结构
    private struct AuthFile: Decodable {
        let schemaVersion: Int?
        let records: [String: Record]

        struct Record: Decodable {
            let accessToken: String?
            let refreshToken: String?
            let expiresAtMs: Double?
            let generation: Int?
            let loginEpoch: String?
            let clientId: String?
            let scopes: [String]?
            let audience: String?
            let tokenType: String?
        }
    }

    /// 读取指定目录的凭据记录（records 的 key 形如 `service\0account`）
    private func readAuthFile(in directory: URL) -> (key: String, record: AuthFile.Record)? {
        let url = authFileURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(AuthFile.self, from: data) else { return nil }
        // 只认 mcode-public 的 OAuth 记录；同一文件可能有其它 service 的记录
        guard let entry = file.records.first(where: { key, record in
            key.hasPrefix("com.minimax.mcode.oauth.") && (record.accessToken?.isEmpty == false)
        }) else { return nil }
        return (entry.key, entry.value)
    }

    /// 读取本机当前登录账号（不联网）。失败返回 nil。
    func readCurrentCredential() -> MiniMaxCredential? {
        guard let directory = activeAuthDirectory,
              let entry = readAuthFile(in: directory),
              let accessToken = entry.record.accessToken,
              let refreshToken = entry.record.refreshToken else { return nil }
        return MiniMaxCredential(
            accountKey: entry.key,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMs: entry.record.expiresAtMs ?? 0,
            generation: entry.record.generation ?? 0,
            loginEpoch: entry.record.loginEpoch,
            clientID: entry.record.clientId ?? clientID,
            scopes: entry.record.scopes,
            audience: entry.record.audience,
            authDirectoryPath: directory.path,
            lastCheckinDate: nil
        )
    }

    /// 导入本机当前登录账号：读凭据 + 调接口识别账号身份。
    func importCurrentAccount() async throws -> (credential: MiniMaxCredential, profile: MiniMaxAccountProfile) {
        guard var credential = readCurrentCredential() else {
            throw MiniMaxError.notSignedIn
        }
        // 顺带完成一次签到状态探测前的续期判断，确保拿到的 token 可用
        if isTokenExpiringSoon(credential) {
            if let refreshed = await refreshCredential(credential) {
                credential = refreshed
            }
        }
        guard let status = try? await fetchSigninStatus(credential: credential) else {
            throw MiniMaxError.unauthorized
        }
        let name = status.accountName ?? "MiniMax Code"
        return (credential, MiniMaxAccountProfile(accountKey: credential.accountKey, displayName: name))
    }

    // MARK: - 签名

    /// 复刻 JavaScript 的 encodeURIComponent：仅放行 A-Z a-z 0-9 与 - _ . ! ~ * ' ( )，
    /// 其余按 %XX（大写十六进制）编码。yy 签名依赖此编码，必须逐字节一致。
    private static func encodeURIComponent(_ value: String) -> String {
        var result = ""
        for byte in Array(value.utf8) {
            let scalar = Character(UnicodeScalar(byte))
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A)   // A-Z
                || (byte >= 0x61 && byte <= 0x7A)                // a-z
                || (byte >= 0x30 && byte <= 0x39)                // 0-9
                || "-_.!~*'()".contains(scalar)
            if isUnreserved {
                result.append(scalar)
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    private static func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 设备参数（顺序严格对齐客户端 mC() 构建顺序，影响 yy 签名）
    private static let deviceParamOrder = [
        "device_platform", "biz_id", "app_id", "version_code", "unix", "timezone_offset",
        "is_desktop", "desktop_version", "sys_language", "lang", "uuid", "device_id",
        "os_name", "browser_name", "device_memory", "cpu_core_num", "browser_language",
        "browser_platform", "user_id", "op_ticket", "screen_width", "screen_height",
    ]

    /// 客户端版本号：跟随本机实际安装版本，避免客户端升级后请求头落后；
    /// 未安装 / 读取失败时回退到已验证可用的版本。
    private static let clientVersion: String = {
        let url = URL(fileURLWithPath: "/Applications/MiniMax Code.app/Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return "3.1.24"
        }
        return version
    }()

    /// 构造带签名的请求。
    /// - x-timestamp：秒级时间戳
    /// - x-signature：md5(timestamp + 盐 + body)，GET 的 body 为空串
    /// - yy：md5(encodeURIComponent(path?query) + "_" + "{}" + md5(毫秒) + "ooui")
    /// 网关先查签名再查登录：缺签名头直接 HTTP 400 invalid signature，此时 token 根本没被检查。
    private func makeSignedRequest(
        path: String,
        method: String,
        body: String,
        credential: MiniMaxCredential,
        query: [String: String]
    ) -> URLRequest {
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let nowSec = nowMs / 1000

        // query 顺序必须与客户端一致（yy 签名覆盖完整 query 串）：
        // 设备参数按 deviceParamOrder 排列 → 业务参数（如 timezone_id）→ client=desktop
        // 注意 unix 已由 deviceParamOrder 消费，这里必须排除，否则 query 里会出现两个 unix，
        // 服务端按自身参数表重算 yy 签名时会对不上。
        var params = query
        params["unix"] = String(nowMs)
        var ordered: [(String, String)] = []
        for key in Self.deviceParamOrder {
            if key == "unix" {
                ordered.append((key, String(nowMs)))
                params.removeValue(forKey: key)
            } else if let value = params[key] {
                ordered.append((key, value))
                params.removeValue(forKey: key)
            }
        }
        for key in params.keys.sorted() where key != "client" {
            ordered.append((key, params[key]!))
        }
        ordered.append(("client", "desktop"))

        let queryString = ordered
            .map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.1)" }
            .joined(separator: "&")
        let hasSearchParamsPath = queryString.isEmpty ? path : "\(path)?\(queryString)"

        let signature = Self.md5Hex("\(nowSec)\(Self.signatureSalt)\(body)")
        let yy = Self.md5Hex(
            Self.encodeURIComponent(hasSearchParamsPath) + "_" + "{}" + Self.md5Hex(String(nowMs)) + "ooui"
        )

        var request = URLRequest(url: URL(string: baseURL + hasSearchParamsPath)!)
        request.httpMethod = method
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(String(nowSec), forHTTPHeaderField: "x-timestamp")
        request.setValue(signature, forHTTPHeaderField: "x-signature")
        request.setValue(yy, forHTTPHeaderField: "yy")
        request.setValue("https://agent.minimax.cn", forHTTPHeaderField: "origin")
        request.setValue("https://agent.minimax.cn/", forHTTPHeaderField: "referer")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) MiniMaxCode/\(Self.clientVersion) Chrome/124.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        if method != "GET" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.data(using: .utf8)
        }
        return request
    }

    /// 设备参数（与客户端一致的固定值 + 本机稳定标识）
    private func deviceParams() -> [String: String] {
        [
            "device_platform": "web",
            "biz_id": "3",
            "app_id": "3001",
            "version_code": "22201",
            "timezone_offset": "28800",
            "is_desktop": "1",
            "desktop_version": Self.clientVersion,
            "sys_language": "zh",
            "lang": "zh",
            "uuid": Self.deviceUUID(),
            "device_id": Self.deviceID(),
            "os_name": "macOS",
            "browser_name": "Chrome",
            "device_memory": "16",
            "cpu_core_num": String(ProcessInfo.processInfo.processorCount),
            "browser_language": "zh-CN",
            "browser_platform": "MacIntel",
            "user_id": "0",
            "op_ticket": "undefined",
            "screen_width": "1728",
            "screen_height": "1117",
        ]
    }

    /// 设备 uuid：复用客户端写入的稳定值，缺失时本地生成并持久化
    private static func deviceUUID() -> String {
        let own = KimiAccountStore.credentialsFileURL().deletingLastPathComponent()
            .appendingPathComponent("minimax-device-uuid")
        if let value = (try? String(contentsOf: own, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        let value = UUID().uuidString.lowercased()
        try? FileManager.default.createDirectory(
            at: own.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? value.write(to: own, atomically: true, encoding: .utf8)
        return value
    }

    /// 设备数字 ID：客户端从服务端注册得到，本地无稳定来源时用固定派生值
    private static func deviceID() -> String {
        let seed = deviceUUID()
        let digest = Insecure.MD5.hash(data: Data(seed.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        // 取前 16 位十六进制转十进制，保证是纯数字串（服务端只做格式校验）
        let prefix = String(hex.prefix(13))
        let value = UInt64(prefix, radix: 16) ?? 0
        return String(value)
    }

    // MARK: - 请求

    private struct APIResponse {
        let statusCode: Int
        let json: [String: Any]?
        let raw: Data
    }

    /// 发起一次带签名的请求。
    /// 业务码在 `base_resp.status_code`（不是 HTTP 状态码）——`invalid timezone_id` 也返回 HTTP 200，
    /// 只看 HTTP 状态码会把它当成成功。
    private func perform(
        path: String,
        method: String,
        body: String = "",
        credential: MiniMaxCredential,
        query: [String: String] = [:]
    ) async throws -> APIResponse {
        var allQuery = deviceParams()
        for (key, value) in query { allQuery[key] = value }
        let request = makeSignedRequest(
            path: path, method: method, body: body, credential: credential, query: allQuery
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MiniMaxError.invalidResponse
        }
        if http.statusCode == 400 {
            // 网关先查签名：400 基本只可能是签名头不对（token 未被检查）
            throw MiniMaxError.signatureRejected
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw MiniMaxError.unauthorized
        }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return APIResponse(statusCode: http.statusCode, json: json, raw: data)
    }

    /// 校验业务信封：`base_resp.status_code == 0` 才算成功
    private func businessCode(_ json: [String: Any]?) -> (code: Int, message: String) {
        guard let json else { return (-1, LanguageManager.tr("响应解析失败")) }
        let baseResp = json["base_resp"] as? [String: Any]
        let code = (baseResp?["status_code"] as? NSNumber)?.intValue ?? 0
        let message = (baseResp?["status_msg"] as? String) ?? ""
        return (code, message)
    }

    // MARK: - 签到

    /// 签到面板状态
    private struct SigninStatus {
        let todayClaimed: Bool
        let todayClaimable: Bool
        let dayNo: Int?
        let accountName: String?
    }

    private func fetchSigninStatus(credential: MiniMaxCredential) async throws -> SigninStatus {
        let response = try await perform(
            path: "/minimax-cloud/api/v1/signin/status",
            method: "GET",
            credential: credential,
            query: ["timezone_id": Self.timezoneID]
        )
        let (code, message) = businessCode(response.json)
        // 1406010011 = invalid timezone_id（缺 query 参数时也会走到）
        if code == 1406010011 { throw MiniMaxError.invalidTimezone }
        // 1022100011 = 登录态失效
        if code == 1022100011 { throw MiniMaxError.unauthorized }
        guard code == 0 else {
            throw MiniMaxError.serverError(message.isEmpty ? "code \(code)" : message)
        }
        guard let data = response.json?["data"] as? [String: Any],
              let days = data["days"] as? [[String: Any]] else {
            throw MiniMaxError.invalidResponse
        }
        // 「今日已领」判据是 is_today && status == 3；不能用「没有可领项」反推
        // （与 Qoder「领取成功后列表仍非空」同型教训）
        let today = days.first { ($0["is_today"] as? Bool) == true }
        let status = (today?["status"] as? NSNumber)?.intValue ?? 0
        let accountName = (response.json?["data"] as? [String: Any])?["user_name"] as? String
        return SigninStatus(
            todayClaimed: status == 3,
            todayClaimable: status == 2,
            dayNo: (today?["day_no"] as? NSNumber)?.intValue,
            accountName: accountName
        )
    }

    /// 时区标识（query 参数且必填；放 header 无效，不带报 invalid timezone_id）
    private static let timezoneID = TimeZone.current.identifier

    /// 每日签到（幂等）。先查官方签到状态：今日已签或活动关闭时不再调用领取接口。
    func checkin(credential: MiniMaxCredential) async -> MiniMaxCheckinOutcome {
        var cred = credential
        do {
            let status = try await fetchSigninStatus(credential: cred)
            if status.todayClaimed { return .alreadyCheckedIn }

            let response = try await perform(
                path: "/minimax-cloud/api/v1/signin/claim",
                method: "POST",
                body: "{}",
                credential: cred,
                query: ["timezone_id": Self.timezoneID]
            )
            let (code, message) = businessCode(response.json)
            if code == 1022100011 { return .failed(LanguageManager.tr("登录失效，请重新读取本机账号")) }
            guard code == 0 else {
                return .failed(message.isEmpty ? "code \(code)" : message)
            }
            guard let data = response.json?["data"] as? [String: Any] else {
                return .failed(LanguageManager.tr("响应解析失败"))
            }
            let claimResult = (data["claim_result"] as? NSNumber)?.intValue ?? 0
            // points 是该日总额；bonus_points 是其中的额外部分，不得相加（相加会虚高一倍）
            let points = (data["points"] as? NSNumber)?.intValue ?? 0
            switch claimResult {
            case 1: return .claimed(points)
            case 2: return .alreadyCheckedIn
            default:
                return points > 0 ? .claimed(points) : .failed(LanguageManager.tr("领取结果未确认"))
            }
        } catch MiniMaxError.unauthorized {
            // token 过期：尝试续期后重放一次
            if let refreshed = await refreshCredential(cred) {
                cred = refreshed
                return await checkinOnce(credential: cred)
            }
            return .failed(LanguageManager.tr("登录失效，请重新读取本机账号"))
        } catch MiniMaxError.signatureRejected {
            return .failed(LanguageManager.tr("签名校验失败（客户端可能已改版）"))
        } catch MiniMaxError.invalidTimezone {
            return .failed(LanguageManager.tr("时区参数被服务端拒绝"))
        } catch let error as MiniMaxError {
            return .failed(error.localizedDescription)
        } catch {
            return .failed(LanguageManager.tr("网络错误：%@", arguments: [error.localizedDescription]))
        }
    }

    /// 续期后重放的领取（不再递归，避免无限循环）
    private func checkinOnce(credential: MiniMaxCredential) async -> MiniMaxCheckinOutcome {
        do {
            let status = try await fetchSigninStatus(credential: credential)
            if status.todayClaimed { return .alreadyCheckedIn }
            let response = try await perform(
                path: "/minimax-cloud/api/v1/signin/claim",
                method: "POST",
                body: "{}",
                credential: credential,
                query: ["timezone_id": Self.timezoneID]
            )
            let (code, message) = businessCode(response.json)
            guard code == 0 else {
                return .failed(message.isEmpty ? "code \(code)" : message)
            }
            let data = response.json?["data"] as? [String: Any]
            let claimResult = (data?["claim_result"] as? NSNumber)?.intValue ?? 0
            let points = (data?["points"] as? NSNumber)?.intValue ?? 0
            if claimResult == 2 { return .alreadyCheckedIn }
            return points > 0 ? .claimed(points) : .alreadyCheckedIn
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - 查积分

    /// 查询指定账号的剩余积分 + 套餐名 + 最近到期信息。
    func fetchCredits(credential: MiniMaxCredential) async -> MiniMaxFetchOutcome {
        var cred = credential
        if isTokenExpiringSoon(cred) {
            if let refreshed = await refreshCredential(cred) { cred = refreshed }
        }
        do {
            let response = try await perform(
                path: "/minimax-cloud/api/v1/credit/details",
                method: "GET",
                credential: cred
            )
            let (code, message) = businessCode(response.json)
            if code == 1022100011 { return .unauthorized }
            guard code == 0 else {
                return .failed(message.isEmpty ? "code \(code)" : message)
            }
            guard let json = response.json else {
                return .failed(LanguageManager.tr("响应解析失败"))
            }
            return .success(parseCredits(json))
        } catch MiniMaxError.unauthorized {
            if let refreshed = await refreshCredential(cred) {
                return await fetchCreditsOnce(credential: refreshed)
            }
            return .unauthorized
        } catch let error as MiniMaxError {
            return .failed(error.localizedDescription)
        } catch {
            return .failed(LanguageManager.tr("网络错误：%@", arguments: [error.localizedDescription]))
        }
    }

    private func fetchCreditsOnce(credential: MiniMaxCredential) async -> MiniMaxFetchOutcome {
        do {
            let response = try await perform(
                path: "/minimax-cloud/api/v1/credit/details",
                method: "GET",
                credential: credential
            )
            let (code, _) = businessCode(response.json)
            guard code == 0, let json = response.json else {
                return .unauthorized
            }
            return .success(parseCredits(json))
        } catch {
            return .unauthorized
        }
    }

    /// 解析积分详情（实测结构，2026-12 校验）：
    /// ```
    /// { "base_resp": { "status_code": 0 },
    ///   "details": [ { "credit_type": 2, "granted_amount": "400.00",
    ///                  "remaining_amount": "396.16", "consumed_amount": "3.84",
    ///                  "granted_at_ms": 1796540020121, "expire_at_ms": 1799078400000 } ],
    ///   "total_count": 1 }
    /// ```
    /// ⚠️ 与 signin/status 不同：**details 直接在顶层，没有 `data` 包装**。
    /// 这里两种结构都兼容，避免服务端改版时整体失效。
    /// - 余额 = 各条明细 remaining_amount 之和（**字符串**数值，签到奖励入此桶）
    /// - 到期时间 = 最近一条未过期明细的 expire_at_ms（**毫秒**时间戳，30 天滚动窗口）
    private func parseCredits(_ json: [String: Any]) -> MiniMaxCredits {
        // 兼容顶层直出与 data 包装两种结构
        let data = (json["data"] as? [String: Any]) ?? json

        let details = (data["details"] as? [[String: Any]])
            ?? (data["items"] as? [[String: Any]])
            ?? []

        var remaining: Double = 0
        var expiryDate: Date?
        var expiringCredits: Double = 0

        for item in details {
            let itemRemaining = numericValue(item, keys: [
                "remaining_amount", "remainingAmount", "remain_amount",
                "remaining", "available", "balance",
            ]) ?? 0
            remaining += itemRemaining

            guard itemRemaining > 0 else { continue }
            guard let expiry = parseDate(
                item["expire_at_ms"] ?? item["expireAtMs"]
                    ?? item["expire_time"] ?? item["expireTime"] ?? item["expire_at"]
                    ?? item["expireAt"] ?? item["valid_until"] ?? item["validUntil"]
            ), expiry > Date() else { continue }
            if expiryDate == nil || expiry < expiryDate! {
                expiryDate = expiry
                expiringCredits = itemRemaining
            }
        }

        // 明细为空时退到顶层汇总字段
        if details.isEmpty {
            remaining = numericValue(data, keys: [
                "balance", "total_balance", "totalBalance", "remaining",
                "available", "points", "credit", "credits", "amount",
            ]) ?? 0
            if let expiry = parseDate(
                data["expire_at_ms"] ?? data["expireAtMs"]
                    ?? data["expire_time"] ?? data["expireTime"] ?? data["expire_at"]
                    ?? data["expireAt"] ?? data["valid_until"] ?? data["validUntil"]
            ), expiry > Date() {
                expiryDate = expiry
                expiringCredits = remaining
            }
        }

        let tier = (data["plan_name"] as? String)
            ?? (data["planName"] as? String)
            ?? (data["tier"] as? String)
            ?? ""
        return MiniMaxCredits(
            remaining: remaining,
            tier: simplifyTier(tier),
            expiringCredits: expiringCredits,
            expiryDate: expiryDate
        )
    }

    /// 套餐名简化：保留付费档位，体验 / 免费归为免费版
    private func simplifyTier(_ name: String) -> String {
        if name.isEmpty { return "" }
        if name.contains("Build") { return "Build" }
        if name.contains("Explore") { return "Explore" }
        if name.contains("Go") { return "Go" }
        if name.contains("免费") || name.contains("Free") || name.contains("体验") { return "免费版" }
        return name
    }

    // MARK: - Token 续期

    /// access token 是否临期（默认 10 分钟内视为临期，与社区方案 refreshSkewMs 一致）
    private func isTokenExpiringSoon(_ credential: MiniMaxCredential, withinSeconds: Double = 600) -> Bool {
        guard credential.expiresAtMs > 0 else { return true }
        return credential.expiresAtMs / 1000 - Date().timeIntervalSince1970 < withinSeconds
    }

    private let refreshLock = NSLock()
    private var refreshTasks: [String: Task<MiniMaxCredential?, Never>] = [:]

    /// 同一账号同一时刻只允许一个刷新请求；后续调用等待同一个任务，
    /// 避免 refresh token 被重复轮换（服务端每次刷新都换发新 token，旧值立即作废）。
    private func refreshCredential(_ credential: MiniMaxCredential) async -> MiniMaxCredential? {
        refreshLock.lock()
        if let existing = refreshTasks[credential.accountKey] {
            refreshLock.unlock()
            return await existing.value
        }
        let task = Task { await self.performRefresh(credential) }
        refreshTasks[credential.accountKey] = task
        refreshLock.unlock()

        let refreshed = await task.value
        refreshLock.lock()
        if refreshTasks[credential.accountKey] == task {
            refreshTasks.removeValue(forKey: credential.accountKey)
        }
        refreshLock.unlock()
        return refreshed
    }

    /// 官方 refresh_token grant（不需要 PKCE）。成功后必须原子写回 auth.json 与 auth-state.json：
    /// refresh token 是轮换制，只调 refresh 不写回会让客户端自登出。
    private func performRefresh(_ credential: MiniMaxCredential) async -> MiniMaxCredential? {
        guard !credential.refreshToken.isEmpty else { return nil }

        // 写回前先重读磁盘：客户端自己刷新过的话直接用磁盘上的新 token，绝不重复消费 refresh token
        let directory = URL(fileURLWithPath: credential.authDirectoryPath, isDirectory: true)
        if let latest = readAuthFile(in: directory),
           latest.key == credential.accountKey,
           let diskToken = latest.record.accessToken,
           diskToken != credential.accessToken,
           let diskRefresh = latest.record.refreshToken,
           let expires = latest.record.expiresAtMs,
           expires / 1000 - Date().timeIntervalSince1970 > 600 {
            return MiniMaxCredential(
                accountKey: credential.accountKey,
                accessToken: diskToken,
                refreshToken: diskRefresh,
                expiresAtMs: expires,
                generation: latest.record.generation ?? credential.generation,
                loginEpoch: latest.record.loginEpoch,
                clientID: latest.record.clientId ?? credential.clientID,
                scopes: latest.record.scopes,
                audience: latest.record.audience,
                authDirectoryPath: credential.authDirectoryPath,
                lastCheckinDate: credential.lastCheckinDate
            )
        }

        var request = URLRequest(url: URL(string: tokenURL)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let scope = credential.scopes?.joined(separator: " ") ?? "agent.default"
        let audience = credential.audience ?? "agent-backend"
        let form = [
            "grant_type=refresh_token",
            "refresh_token=\(credential.refreshToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? credential.refreshToken)",
            "client_id=\(credential.clientID)",
            "scope=\(scope.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? scope)",
            "audience=\(audience.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? audience)",
        ].joined(separator: "&")
        request.httpBody = form.data(using: .utf8)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            return nil
        }
        let refreshToken = (json["refresh_token"] as? String) ?? credential.refreshToken
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        let expiresAtMs = Date().timeIntervalSince1970 * 1000 + expiresIn * 1000

        var refreshed = credential
        refreshed.accessToken = accessToken
        refreshed.refreshToken = refreshToken
        refreshed.expiresAtMs = expiresAtMs
        refreshed.generation = credential.generation + 1

        // 写回磁盘：失败则不返回新凭证，避免内存与磁盘分叉导致客户端自登出
        guard writeBack(credential: refreshed, in: directory) else { return nil }
        return refreshed
    }

    /// 原子写回 auth.json + auth-state.json（generation 必须两边一致，否则客户端判定凭据不可用）
    private func writeBack(credential: MiniMaxCredential, in directory: URL) -> Bool {
        let authURL = authFileURL(in: directory)
        let stateURL = authStateFileURL(in: directory)
        guard let data = try? Data(contentsOf: authURL),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var records = object["records"] as? [String: Any],
              var record = records[credential.accountKey] as? [String: Any] else {
            return false
        }

        record["accessToken"] = credential.accessToken
        record["refreshToken"] = credential.refreshToken
        record["expiresAtMs"] = credential.expiresAtMs
        record["generation"] = credential.generation
        records[credential.accountKey] = record
        object["records"] = records

        guard let newData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return false
        }
        // 备份后再原子替换
        backupAuthFile(authURL)
        do {
            try newData.write(to: authURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
        } catch {
            return false
        }

        // auth-state.json 的 generation 必须与 credential 一致
        if let stateData = try? Data(contentsOf: stateURL),
           var state = try? JSONSerialization.jsonObject(with: stateData) as? [String: Any] {
            state["generation"] = credential.generation
            state["expiresAtMs"] = credential.expiresAtMs
            state.removeValue(forKey: "refresh")
            if let newState = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) {
                try? newState.write(to: stateURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
            }
        }
        return true
    }

    /// 备份凭据文件：目录 0700、文件 0600，仅保留最近 10 份
    private func backupAuthFile(_ url: URL) {
        let fileManager = FileManager.default
        let backupDir = url.deletingLastPathComponent()
            .appendingPathComponent("kimi-code-bar-backups", isDirectory: true)
        try? fileManager.createDirectory(
            at: backupDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let ts = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupURL = backupDir.appendingPathComponent("auth.\(ts).json")
        try? fileManager.copyItem(at: url, to: backupURL)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)

        guard let backups = try? fileManager.contentsOfDirectory(
            at: backupDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ).filter({ $0.lastPathComponent.hasPrefix("auth.") && $0.pathExtension == "json" }) else { return }
        let sorted = (try? backups.sorted {
            let lhs = try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
            let rhs = try $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
            return lhs > rhs
        }) ?? []
        for old in sorted.dropFirst(10) {
            try? fileManager.removeItem(at: old)
        }
    }

    // MARK: - 客户端状态

    func isClientRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.minimax.agent.cn"
                || $0.bundleURL?.lastPathComponent == "MiniMax Code.app"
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
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }
}

private enum MiniMaxError: LocalizedError {
    case notSignedIn
    case unauthorized
    case invalidResponse
    case signatureRejected
    case invalidTimezone
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return LanguageManager.tr("未检测到 MiniMax Code 本地登录态")
        case .unauthorized:
            return LanguageManager.tr("MiniMax Code 登录凭据已失效，请在客户端重新登录后再读取")
        case .invalidResponse:
            return LanguageManager.tr("MiniMax Code 接口响应格式异常")
        case .signatureRejected:
            return LanguageManager.tr("签名校验失败（客户端可能已改版）")
        case .invalidTimezone:
            return LanguageManager.tr("时区参数被服务端拒绝")
        case .serverError(let message):
            return LanguageManager.tr("MiniMax Code 接口返回错误：%@", arguments: [message])
        }
    }
}

// MARK: - MiniMax Code 独立刷新轨道

/// MiniMax Code 独立刷新轨道：不阻塞 Kimi / WorkBuddy / Qoder / AStudio 的刷新。
/// 与 QoderAccountManager 同构：积分刷新与签到调度链分离，签到账号间随机延时防风控。
@MainActor
final class MiniMaxAccountManager: ObservableObject {
    static let shared = MiniMaxAccountManager()

    @Published private(set) var credits: [UUID: MiniMaxCredits] = [:]
    @Published private(set) var loadingIDs: Set<UUID> = []
    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var checkinErrors: [UUID: String] = [:]
    /// 服务端未下发签到资格（活动关闭等）：探测确认后才记录，供卡片灰色信息标展示
    @Published private(set) var checkinBlocked: [UUID: String] = [:]

    private var isRefreshing = false
    private var checkinTask: Task<Void, Never>?

    private init() {}

    func refresh() {
        guard !isRefreshing else { return }
        let accounts = KimiAccountStore.shared.freshAccounts().filter { $0.provider == .minimaxCode }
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
                guard let credential = KimiAccountStore.shared.freshAccount(id: account.id)?.miniMaxCredential else {
                    errors[account.id] = LanguageManager.tr("MiniMax Code 账号凭证缺失")
                    loadingIDs.remove(account.id)
                    continue
                }
                let outcome = await MiniMaxService.shared.fetchCredits(credential: credential)
                switch outcome {
                case .success(let value):
                    credits[account.id] = value
                    succeededIDs.insert(account.id)
                    errors.removeValue(forKey: account.id)
                case .unauthorized:
                    credits.removeValue(forKey: account.id)
                    errors[account.id] = LanguageManager.tr("MiniMax Code 登录凭据已失效，请在客户端重新登录后再读取")
                case .failed(let message):
                    errors[account.id] = message
                }
                loadingIDs.remove(account.id)
                if index < accounts.count - 1 {
                    let delay = Double.random(in: 3...10)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
            KimiCodeBarModel.shared.applyCreditsAutoSort(for: .minimaxCode, succeeded: succeededIDs)
        }
    }

    /// 签到调度链：服务端状态是唯一权威，本地日期只作展示记录、不做跳过依据。
    /// 每个刷新周期全量探测（只读 GET）：可领就领；已领说明本轮已完成（含客户端手动领取），
    /// 同步本地记录。领取动作账号间随机间隔 3~10 分钟防风控。
    private func startCheckinChain() {
        guard checkinTask == nil else { return }
        checkinTask = Task { @MainActor in
            defer { checkinTask = nil }
            var attemptedThisPass = Set<UUID>()
            while !Task.isCancelled {
                let today = Self.todayString()
                let pending = KimiAccountStore.shared.freshAccounts().filter {
                    $0.provider == .minimaxCode && !attemptedThisPass.contains($0.id)
                }
                guard let account = pending.first,
                      let credential = account.miniMaxCredential else { return }
                attemptedThisPass.insert(account.id)
                var didClaim = false
                let outcome = await MiniMaxService.shared.checkin(credential: credential)
                switch outcome {
                case .claimed:
                    didClaim = true
                    KimiAccountStore.shared.updateMiniMaxCheckinDate(id: account.id, date: today)
                    checkinErrors.removeValue(forKey: account.id)
                    checkinBlocked.removeValue(forKey: account.id)
                case .alreadyCheckedIn:
                    // 服务端确认本轮已领（含手动领取）：同步本地记录，供展示与核对
                    KimiAccountStore.shared.updateMiniMaxCheckinDate(id: account.id, date: today)
                    checkinErrors.removeValue(forKey: account.id)
                    checkinBlocked.removeValue(forKey: account.id)
                case .inactive:
                    checkinErrors.removeValue(forKey: account.id)
                    checkinBlocked[account.id] = LanguageManager.tr("暂未探测到每日签到送积分的资格")
                case .failed(let message):
                    checkinBlocked.removeValue(forKey: account.id)
                    checkinErrors[account.id] = message
                }
                let remaining = KimiAccountStore.shared.freshAccounts().filter {
                    $0.provider == .minimaxCode && !attemptedThisPass.contains($0.id)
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
