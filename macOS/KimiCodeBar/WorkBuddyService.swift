import Foundation
import AppKit
import CryptoKit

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

/// fetchCredits 的返回类型，区分三种情况让 UI 给出对应状态提示：
/// - success：积分正常返回
/// - unauthorized：服务端 SSO session 失效（HTTP 401/403），需走 OAuth 重新登录
/// - failed：网络错误 / 响应解析失败等，附带错误描述
enum WorkBuddyFetchOutcome: Equatable {
    case success(WorkBuddyCredits)
    case unauthorized
    case failed(String)
}

// MARK: - WorkBuddy 服务

/// WorkBuddy 集成服务：
/// 1. 从本地 auth 文件读取当前登录账号（添加账号入口）
/// 2. 调 API 查积分 + 每日签到
/// 3. 切换账号（写快照回 auth 文件）
/// 4. 启动 / 重启 WorkBuddy 客户端
///
/// 账号数据统一存储在 KimiAccountStore（credentials.json），
/// 本服务只负责 WorkBuddy 特有的 API 调用和 auth 文件操作。
///
/// 当前固定适配 WorkBuddy 5.11.3。
/// auth 文件路径：~/Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info
final class WorkBuddyService {
    static let shared = WorkBuddyService()

    /// WorkBuddy 5.11.3 的 auth 文件（CodeBuddyExtension 写入的登录态）。
    /// 5.13.0 曾迁往 ~/.workbuddy/auth；当前固定使用旧版，不能受该目录及迁移标记影响。
    let authFileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info")

    /// 本机定制版统一路径：启动、版本读取与认证解密都使用同一 App。
    private static let preferredWorkBuddyAppURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/WorkBuddy 定制版.app")

    private let session: URLSession
    private let baseURL = "https://copilot.tencent.com"

    /// WorkBuddy 控制台（用量 / 套餐页），底部「控制台」按钮跳转入口
    static let consoleURL = URL(string: "https://www.workbuddy.cn/profile/plans-usage")!

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.connectionProxyDictionary = [:]  // 禁用系统代理，直连
        session = URLSession(configuration: config)
    }

    // MARK: - At-Rest 加密信封（WorkBuddy 5.6+）

    /// WorkBuddy 5.6 起 auth 文件的敏感字段改为加密信封：
    /// `{"$wbEncrypted": 1, "envelope": "<base64>"}`，envelope 解 base64 后为
    /// `{"suite":1,"keyId":"…","nonce":"…","authTag":"…","ciphertext":"…"}`（AES-256-GCM）。
    /// 密钥不落盘，通过 WorkBuddy 自带的 Electron 运行时调原生绑定取得（见 atRestKey）。
    private struct AtRestEnvelope: Decodable {
        let suite: Int
        let keyId: String
        let nonce: String
        let authTag: String
        let ciphertext: String
    }

    /// SHA256(atRestSecretKey) 派生的 AES-256-GCM 密钥，进程内缓存
    private var cachedAtRestKey: SymmetricKey?

    /// 取 WorkBuddy 的 at-rest 密钥：以 ELECTRON_RUN_AS_NODE 模式跑 WorkBuddy 自带的
    /// Electron 二进制，调原生绑定 electron_browser_workbuddy_storage.loggerGet() 拿到
    /// atRestSecretKey，再做一次 SHA256 得到 AES-256 密钥。WorkBuddy 未安装或官方改版时返回 nil。
    private func atRestKey() -> SymmetricKey? {
        if let cachedAtRestKey { return cachedAtRestKey }
        let js = #"try{process.stdout.write(process._linkedBinding('electron_browser_workbuddy_storage').loggerGet())}catch(e){process.exit(1)}"#
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wb-atrest-\(UUID().uuidString).js")
        guard let _ = try? js.write(to: scriptURL, atomically: true, encoding: .utf8) else { return nil }
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let task = Process()
        task.executableURL = Self.preferredWorkBuddyAppURL.appendingPathComponent("Contents/MacOS/Electron")
        task.arguments = [scriptURL.path]
        task.environment = [
            "ELECTRON_RUN_AS_NODE": "1",
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/local/bin",
        ]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard let _ = try? task.run() else { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
              let secret = json["atRestSecretKey"] as? String,
              let secretData = secret.data(using: .utf8) else { return nil }

        let key = SymmetricKey(data: SHA256.hash(data: secretData))
        cachedAtRestKey = key
        return key
    }

    /// 字段信封的 AAD（附加认证数据），构造与 WorkBuddy 内部一致：长度前缀 transcript
    private func fieldAAD(keyId: String, suite: Int) -> Data {
        func lengthPrefixed(_ s: String) -> Data {
            let bytes = Data(s.utf8)
            var len = UInt32(bytes.count).bigEndian
            return Data(bytes: &len, count: 4) + bytes
        }
        var aad = Data("WB-AAD\0".utf8)
        aad.append(0x01)
        aad.append(lengthPrefixed("WBEV1"))
        aad.append(lengthPrefixed("sym-v1"))
        var suiteBE = UInt32(suite).bigEndian
        aad.append(Data(bytes: &suiteBE, count: 4))
        aad.append(lengthPrefixed(keyId))
        aad.append(0x02)
        aad.append(0x00)
        aad.append(0x00)
        return aad
    }

    /// 读取 auth 文件里的字段值：5.5.x 及更早是明文字符串，5.6+ 是加密信封，两种都支持。
    func decryptField(_ value: Any?) -> String? {
        if let plain = value as? String { return plain }
        guard let wrapper = value as? [String: Any],
              (wrapper["$wbEncrypted"] as? Int) == 1,
              let envelopeBase64 = wrapper["envelope"] as? String,
              let envelopeData = Data(base64Encoded: envelopeBase64),
              let envelope = try? JSONDecoder().decode(AtRestEnvelope.self, from: envelopeData),
              let key = atRestKey(),
              let nonceData = Data(base64Encoded: envelope.nonce),
              let ciphertext = Data(base64Encoded: envelope.ciphertext),
              let tag = Data(base64Encoded: envelope.authTag),
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plainData = try? AES.GCM.open(box, using: key, authenticating: fieldAAD(keyId: envelope.keyId, suite: envelope.suite)) else {
            return nil
        }
        return String(data: plainData, encoding: .utf8)
    }

    /// 当前 auth 文件使用的 keyId（加密写回时与 WorkBuddy 当前密钥保持一致）
    private func currentKeyId() -> String? {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = json["auth"] as? [String: Any] else { return nil }
        for field in ["accessToken", "refreshToken"] {
            if let wrapper = auth[field] as? [String: Any],
               let envelopeBase64 = wrapper["envelope"] as? String,
               let envelopeData = Data(base64Encoded: envelopeBase64),
               let envelope = try? JSONDecoder().decode(AtRestEnvelope.self, from: envelopeData) {
                return envelope.keyId
            }
        }
        return nil
    }

    /// 把明文加密成 WorkBuddy 5.6+ 的字段信封；取不到密钥时返回 nil
    private func encryptField(_ plaintext: String) -> [String: Any]? {
        guard let key = atRestKey(), let keyId = currentKeyId(),
              let box = try? AES.GCM.seal(Data(plaintext.utf8), using: key, authenticating: fieldAAD(keyId: keyId, suite: 1)) else {
            return nil
        }
        let envelope: [String: Any] = [
            "suite": 1,
            "keyId": keyId,
            "nonce": box.nonce.withUnsafeBytes { Data($0) }.base64EncodedString(),
            "authTag": box.tag.base64EncodedString(),
            "ciphertext": box.ciphertext.base64EncodedString(),
        ]
        guard let envelopeData = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]) else {
            return nil
        }
        return ["$wbEncrypted": 1, "envelope": envelopeData.base64EncodedString()]
    }

    /// 当前 auth 文件是否使用加密字段（WorkBuddy 5.6+）
    private func authFileUsesEncryptedFields() -> Bool {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = json["auth"] as? [String: Any] else { return false }
        return ["accessToken", "refreshToken"].contains { field in
            (auth[field] as? [String: Any])?["$wbEncrypted"] != nil
        }
    }

    /// 写回 auth 文件用的字段值：当前为加密格式时必须成功加密，取不到密钥就返回 nil 终止切换；
    /// 仅旧版明文格式才允许回退明文，避免把敏感 Token 降级写入新版认证文件。
    private func fieldValueForWrite(_ plaintext: String) -> Any? {
        if let encrypted = encryptField(plaintext) { return encrypted }
        return authFileUsesEncryptedFields() ? nil : plaintext
    }

    // MARK: - 从本地 auth 文件添加账号

    /// 读取当前 WorkBuddy auth 文件，构建一个 KimiAccount（provider=.workbuddy）。
    /// 5.6+ 的加密字段走 decryptField 解密。调用方负责去重后存入 KimiAccountStore。失败返回 nil。
    func addCurrentAccount() -> KimiAccount? {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accountInfo = json["account"] as? [String: Any],
              let authInfo = json["auth"] as? [String: Any],
              let uid = accountInfo["uid"] as? String,
              let accessToken = decryptField(authInfo["accessToken"]),
              let refreshToken = decryptField(authInfo["refreshToken"]) else {
            return nil
        }

        let nickname = decryptField(accountInfo["nickname"]) ?? "Unknown"
        // 品牌 CodeBuddy→WorkBuddy 迁移后兜底同步（2026-11）；正常路径从 auth 文件读 domain，走不到兜底
        let domain = (authInfo["domain"] as? String) ?? "www.workbuddy.cn"
        let accountSnapshot = try? JSONSerialization.data(withJSONObject: accountInfo, options: [.sortedKeys])
        let authSnapshot = try? JSONSerialization.data(withJSONObject: authInfo, options: [.sortedKeys])

        let cred = WorkBuddyCredential(
            uid: uid, nickname: nickname,
            accessToken: accessToken, refreshToken: refreshToken,
            domain: domain,
            accountSnapshot: accountSnapshot, authSnapshot: authSnapshot,
            lastCheckinDate: nil
        )
        return KimiAccount(
            id: UUID(), alias: nil, provider: .workbuddy,
            credential: .workbuddy(cred), accountIdentifier: uid
        )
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

        // 状态接口失败不阻断领取：旧版或临时网络异常时仍以 daily-checkin 的最终结果为准。
        let status = await performAuthenticatedRequest(
            path: "/v2/billing/meter/checkin-activity-status",
            accountID: account.id,
            cred: &currentCred,
        )
        if case .success(let data, _) = status,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (json["code"] as? NSNumber)?.intValue == 0,
           let statusData = json["data"] as? [String: Any] {
            if (statusData["today_checked_in"] as? Bool) == true {
                return .alreadyCheckedIn
            }
            if (statusData["active"] as? Bool) == false {
                return .inactive
            }
        }

        let result = await performAuthenticatedRequest(
            path: "/v2/billing/meter/daily-checkin",
            accountID: account.id,
            cred: &currentCred,
        )
        let data: Data
        switch result {
        case .success(let rawData, _): data = rawData
        case .unauthorized: return .failed("登录失效，请重新读取本机账号")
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
    /// Token 快过期或签发超 1 天时自动换新；请求被 401 拒绝时刷新后重放一次。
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
        if isTokenExpiringSoon(cred.accessToken) || isTokenStale(cred.accessToken) {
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

    /// 同一账号同一时刻只允许一个刷新请求；后续调用等待同一个任务，避免 refresh token 被重复轮换。
    private func refreshCredential(_ cred: WorkBuddyCredential, accountID: UUID) async -> RefreshOutcome {
        refreshLock.lock()
        if let existing = refreshTasks[accountID] {
            refreshLock.unlock()
            return await existing.value
        }
        let task = Task { () -> RefreshOutcome in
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
        refreshTasks[accountID] = task
        refreshLock.unlock()

        let refreshed = await task.value
        refreshLock.lock()
        if refreshTasks[accountID] == task { refreshTasks.removeValue(forKey: accountID) }
        refreshLock.unlock()
        return refreshed
    }

    // MARK: - 刷新 Token

    /// 官方刷新端点（与桌面客户端一致）：POST /v2/plugin/auth/token/refresh，
    /// refreshToken 走 X-Refresh-Token 头。Keycloak 原生 refresh_token grant
    /// 在 console client 上已被服务端禁用（unauthorized_client），必须走此通道。
    /// 注意：服务端每次都会轮换 refreshToken，成功后需用新 token 对覆盖本地存储——
    /// 旧 refreshToken 随轮换作废，不保存新对会导致账号无法续期。
    /// 会话已被服务端重置时刷新返回 12153（refresh token issued before the user
    /// session started），这种情况只能重新登录，与社区方案（workbuddy-checkin /
    /// workbuddy-switch）的处理一致。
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

    /// 本机安装的 WorkBuddy.app 版本号，用于客户端身份头；取不到时兜底。
    /// 2026-10-23 起服务端对 billing/meter 接口强制校验客户端身份（缺失返回 403
    /// code=10085「请求不合法」，表现为一池账号全部「登录失效」），身份值需与官方客户端一致。
    private static let workBuddyIdentityVersion: String = {
        let url = WorkBuddyService.preferredWorkBuddyAppURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return "5.11.3"  // 当前固定适配版本；正常路径读本机 Info.plist 走不到兜底
        }
        return version
    }()

    /// 客户端身份头：与官方客户端保持一致，缺失会被服务端判为「请求不合法」(403/10085)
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

    // MARK: - 读取当前激活账号

    /// 读取 auth 文件里的 account.uid，用于判断哪个账号当前在 WorkBuddy 中登录。
    func currentActiveUID() -> String? {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = (json["account"] as? [String: Any])?["uid"] as? String else {
            return nil
        }
        return uid
    }

    /// 将面板别名写入客户端已有的 displayName 字段，仅改变界面展示，不修改昵称或凭证。
    func syncDisplayNameToCurrentAccount() {
        guard var json = readAuthJSONWithRetry(),
              let accountInfo = json["account"] as? [String: Any],
              let uid = accountInfo["uid"] as? String,
              let account = KimiAccountStore.shared.freshAccounts().first(where: {
                  $0.provider == .workbuddy && $0.workBuddyCredential?.uid == uid
              }) else { return }
        let alias = account.alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var changed = false

        func applyAlias(to object: inout [String: Any]) {
            if alias.isEmpty {
                changed = object.removeValue(forKey: "displayName") != nil || changed
            } else if object["displayName"] as? String != alias {
                object["displayName"] = alias
                changed = true
            }
        }

        var currentAccount = accountInfo
        applyAlias(to: &currentAccount)
        for key in ["accounts", "allAccounts"] {
            guard var list = json[key] as? [[String: Any]] else { continue }
            for index in list.indices where (list[index]["uid"] as? String) == uid {
                applyAlias(to: &list[index])
            }
            json[key] = list
        }
        guard changed, backupAuthFile() else { return }
        json["account"] = currentAccount
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: authFileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFileURL.path)
    }

    /// 仅用于比较已关联账号的本地快照，不作为身份认证。两种凭据都须属于同一会话，且轮换方向一致。
    private func sessionOrder(_ lhs: WorkBuddyCredential, _ rhs: WorkBuddyCredential) -> ComparisonResult? {
        guard lhs.uid == rhs.uid, lhs.domain == rhs.domain else { return nil }
        var orders: [ComparisonResult] = []
        for (left, right) in [(lhs.accessToken, rhs.accessToken), (lhs.refreshToken, rhs.refreshToken)] {
            guard let a = decodeJWTPayload(left), let b = decodeJWTPayload(right),
                  let sid = (a["sid"] ?? a["session_state"]) as? String, !sid.isEmpty,
                  sid == (b["sid"] ?? b["session_state"]) as? String,
                  let issuer = a["iss"] as? String, issuer == b["iss"] as? String,
                  let x = a["iat"] as? Double, let y = b["iat"] as? Double else { return nil }
            if left == right { continue }
            guard x != y else { return nil }
            orders.append(x > y ? .orderedDescending : .orderedAscending)
        }
        guard let order = orders.first, orders.allSatisfy({ $0 == order }) else { return nil }
        return order
    }

    /// 客户端退出后优先比较共同基线；双方均已轮换时，再检查同一会话的签发顺序。
    func protectOutgoingSession(targetUID: String) -> Bool {
        guard let uid = currentActiveUID(), !uid.isEmpty else { return false }
        if uid == targetUID { return true }
        let store = KimiAccountStore.shared
        guard let account = store.freshAccounts().first(where: { $0.provider == .workbuddy && $0.workBuddyCredential?.uid == uid }),
              let saved = account.workBuddyCredential,
              let live = addCurrentAccount()?.workBuddyCredential, live.uid == uid,
              !live.refreshToken.isEmpty, !live.accessToken.isEmpty else { return false }
        if live.refreshToken != saved.refreshToken || live.accessToken != saved.accessToken {
            var onlyClientChanged = false
            if let data = saved.authSnapshot,
               let base = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rt = decryptField(base["refreshToken"]), let at = decryptField(base["accessToken"]) {
                if live.refreshToken == rt && live.accessToken == at { return true }
                onlyClientChanged = saved.refreshToken == rt && saved.accessToken == at
            }
            if !onlyClientChanged {
                switch sessionOrder(live, saved) {
                case .orderedAscending: return true // 面板较新，不用客户端旧值覆盖。
                case .orderedDescending: break     // 客户端较新，继续执行比较后写入及回读。
                default: return false
                }
            }
        }
        return store.mergeWorkBuddySession(id: account.id, previous: saved) { value in
            let lastCheckin = value.lastCheckinDate
            value = live
            value.lastCheckinDate = lastCheckin
        }
    }

    // MARK: - 切换账号（写 auth 文件）

    /// 切换账号：调用方必须先结束 WorkBuddy 进程。
    /// 快照只保留账号资料；access/refresh Token 始终以账号池中最新值为准并重新加密写回，
    /// 避免历史快照里的旧 Token 覆盖后续刷新结果。
    @discardableResult
    func switchTo(account: KimiAccount) -> Bool {
        guard let cred = account.workBuddyCredential else { return false }
        guard var curJson = readAuthJSONWithRetry() else { return false }

        let previousUID = (curJson["account"] as? [String: Any])?["uid"] as? String
        if previousUID == cred.uid { return true }

        var accountObj = (curJson["account"] as? [String: Any]) ?? [:]
        var authObj = (curJson["auth"] as? [String: Any]) ?? [:]
        if let accountData = cred.accountSnapshot,
           let snapAccount = try? JSONSerialization.jsonObject(with: accountData) as? [String: Any] {
            accountObj = snapAccount
        }
        if let authData = cred.authSnapshot,
           let snapAuth = try? JSONSerialization.jsonObject(with: authData) as? [String: Any] {
            authObj = snapAuth
        }

        guard let encryptedNickname = fieldValueForWrite(cred.nickname),
              let encryptedAccessToken = fieldValueForWrite(cred.accessToken),
              let encryptedRefreshToken = fieldValueForWrite(cred.refreshToken) else {
            return false
        }

        accountObj["uid"] = cred.uid
        accountObj["nickname"] = encryptedNickname
        if let alias = account.alias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            accountObj["displayName"] = alias
        } else {
            accountObj.removeValue(forKey: "displayName")
        }
        authObj["accessToken"] = encryptedAccessToken
        authObj["refreshToken"] = encryptedRefreshToken
        authObj["domain"] = cred.domain
        authObj["tokenType"] = "Bearer"
        updateAuthTimestamps(&authObj, accessToken: cred.accessToken, refreshToken: cred.refreshToken)

        for key in ["accounts", "allAccounts"] {
            guard var list = curJson[key] as? [[String: Any]], !list.isEmpty else { continue }
            if let index = list.firstIndex(where: { ($0["uid"] as? String) == cred.uid }) {
                list[index].merge(accountObj) { _, new in new }
            } else {
                // 目标不在池里时只插入，绝不覆盖其他账号条目——覆盖会让原账号从
                // WorkBuddy 账号池里被抹掉，客户端 reconcile 也救不回来
                list.insert(accountObj, at: 0)
            }
            curJson[key] = list
        }

        guard backupAuthFile() else { return false }
        curJson["account"] = accountObj
        curJson["auth"] = authObj

        guard let newData = try? JSONSerialization.data(withJSONObject: curJson, options: [.prettyPrinted, .sortedKeys]) else {
            return false
        }
        do {
            try newData.write(to: authFileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authFileURL.path)
            guard currentActiveUID() == cred.uid else { return false }
            // 记录本次实际交给客户端的基线；若并发续期已更新账号池，不回退它。
            if let agreed = try? JSONSerialization.data(withJSONObject: authObj, options: [.sortedKeys]) {
                _ = KimiAccountStore.shared.mergeWorkBuddySession(id: account.id, previous: cred) { $0.authSnapshot = agreed }
            }
            return true
        } catch {
            return false
        }
    }

    /// 按 JWT 的 exp/iat 同步认证文件里的时间戳（毫秒），避免客户端按旧快照时间误判会话过期。
    private func updateAuthTimestamps(
        _ authObj: inout [String: Any],
        accessToken: String,
        refreshToken: String,
    ) {
        let now = Date().timeIntervalSince1970
        let accessExpiry = tokenExpiryDate(accessToken)
        let refreshExpiry = tokenExpiryDate(refreshToken)
        let issuedAt = decodeJWTPayload(accessToken)?["iat"] as? Double

        if let accessExpiry {
            authObj["expiresAt"] = Int(accessExpiry.timeIntervalSince1970 * 1000)
            authObj["expiresIn"] = Int(max(0, accessExpiry.timeIntervalSince1970 - now))
        }
        if let refreshExpiry {
            authObj["refreshExpiresAt"] = Int(refreshExpiry.timeIntervalSince1970 * 1000)
            authObj["refreshExpiresIn"] = Int(max(0, refreshExpiry.timeIntervalSince1970 - now))
        }
        authObj["lastRefreshTime"] = Int((issuedAt ?? now) * 1000)
    }

    private func readAuthJSONWithRetry() -> [String: Any]? {
        for attempt in 0..<3 {
            if let data = try? Data(contentsOf: authFileURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return json
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        return nil
    }

    /// 备份当前认证文件：目录 0700、文件 0600，仅保留最近 20 份。
    private func backupAuthFile() -> Bool {
        let fileManager = FileManager.default
        let backupDir = authFileURL.deletingLastPathComponent()
            .appendingPathComponent("auth-backups", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: backupDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupDir.path)
            let ts = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            let backupURL = backupDir.appendingPathComponent("workbuddy-desktop.\(ts).info")
            try fileManager.copyItem(at: authFileURL, to: backupURL)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)

            let backups = try fileManager.contentsOfDirectory(
                at: backupDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ).filter { $0.lastPathComponent.hasPrefix("workbuddy-desktop.") && $0.pathExtension == "info" }
            // 历史备份统一收紧权限；清理失败不影响本次切换
            for file in backups {
                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            let sorted = (try? backups.sorted {
                let lhs = try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
                let rhs = try $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast
                return lhs > rhs
            }) ?? []
            for old in sorted.dropFirst(20) {
                try? fileManager.removeItem(at: old)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - 启动 / 重启 WorkBuddy

    private static let workBuddyBundleIdentifiers: Set<String> = [
        "com.tencent.workbuddy.mac",   // WorkBuddy 5.11.3 实际 Bundle ID
        "com.tencent.WorkBuddy",       // 旧版兜底
    ]

    private var runningWorkBuddyApps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            Self.workBuddyBundleIdentifiers.contains($0.bundleIdentifier ?? "")
                || $0.bundleURL?.lastPathComponent == "WorkBuddy.app"
        }
    }

    private var workBuddyAppURL: URL? {
        let defaultURL = Self.preferredWorkBuddyAppURL
        if FileManager.default.fileExists(atPath: defaultURL.path) { return defaultURL }
        for identifier in Self.workBuddyBundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
                return url
            }
        }
        return nil
    }

    func isWorkBuddyRunning() -> Bool {
        !runningWorkBuddyApps.isEmpty
    }

    /// 请求 WorkBuddy 退出并等待进程真正结束；优雅退出超时后才强制结束。
    func terminateWorkBuddy() async -> Bool {
        let apps = runningWorkBuddyApps
        guard !apps.isEmpty else { return true }
        for app in apps { app.terminate() }
        for _ in 0..<50 {
            if !isWorkBuddyRunning() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        for app in apps where !app.isTerminated { app.forceTerminate() }
        for _ in 0..<30 {
            if !isWorkBuddyRunning() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !isWorkBuddyRunning()
    }

    /// 启动 WorkBuddy；返回是否成功拉起。
    @discardableResult
    func openWorkBuddy() async -> Bool {
        guard let url = workBuddyAppURL else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        // 从 Electron 工具启动本应用时，继承的运行模式可能让 WorkBuddy 作为 Node 启动后立刻退出。
        // Electron 只在变量非空时进入 Node 模式；显式覆盖，避免外部 Node 参数也传给客户端。
        configuration.environment = ["ELECTRON_RUN_AS_NODE": "", "NODE_OPTIONS": ""]
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return !app.isTerminated
        } catch {
            return false
        }
    }

    func restartWorkBuddy(completion: (@MainActor () -> Void)? = nil) {
        Task {
            guard await terminateWorkBuddy() else {
                await MainActor.run { completion?() }
                return
            }
            await openWorkBuddy()
            await MainActor.run { completion?() }
        }
    }

    // MARK: - JWT 工具

    private func isTokenExpiringSoon(_ token: String, withinHours hours: Double = 1) -> Bool {
        guard let expiry = tokenExpiryDate(token) else { return true }
        return expiry.timeIntervalSinceNow < hours * 3600
    }

    /// access token 签发是否超过 maxAgeDays 天。服务端不定期清理/重置会话（表现为
    /// 网关 401 / refresh 12153），实测被官方客户端使用过的会话更容易存活，因此用
    /// 官方刷新端点定期保活（社区方案 workbuddy-switch 每日保活 / workbuddy-checkin
    /// 过期前 24h 预刷新，同思路）。token 换新后 iat 刷新，实际间隔约为 maxAgeDays 天一次。
    private func isTokenStale(_ token: String, maxAgeDays: Double = 1) -> Bool {
        guard let iat = decodeJWTPayload(token)?["iat"] as? Double else { return false }
        return Date().timeIntervalSince1970 - iat > maxAgeDays * 86400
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
