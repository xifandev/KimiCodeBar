import Foundation
import AppKit
import CryptoKit

struct WorkBuddyCredits: Equatable {
    let remaining: Double
    let tier: String
    let expiringCredits: Double
    let expiryDate: Date?

    var remainingText: String {
        "\(Int(floor(remaining)))"
    }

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

final class WorkBuddyService {
    static let shared = WorkBuddyService()

    let authFileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info")

    private static let preferredWorkBuddyAppURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Code/WorkBuddyLite/WorkBuddy Lite.app")

    private let session: URLSession
    private let baseURL = "https://copilot.tencent.com"

    static let consoleURL = URL(string: "https://www.workbuddy.cn/profile/plans-usage")!

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
    }

    private struct AtRestEnvelope: Decodable {
        let suite: Int
        let keyId: String
        let nonce: String
        let authTag: String
        let ciphertext: String
    }

    private var cachedAtRestKey: SymmetricKey?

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

    private func authFileUsesEncryptedFields() -> Bool {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = json["auth"] as? [String: Any] else { return false }
        return ["accessToken", "refreshToken"].contains { field in
            (auth[field] as? [String: Any])?["$wbEncrypted"] != nil
        }
    }

    private func fieldValueForWrite(_ plaintext: String) -> Any? {
        if let encrypted = encryptField(plaintext) { return encrypted }
        return authFileUsesEncryptedFields() ? nil : plaintext
    }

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

    static func migrateOldAccounts() {
        let oldFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".kimi-code-bar/workbuddy-accounts.json")
        guard FileManager.default.fileExists(atPath: oldFile.path),
              let data = try? Data(contentsOf: oldFile),
              let oldAccounts = try? JSONDecoder().decode([OldWorkBuddyAccount].self, from: data),
              !oldAccounts.isEmpty else { return }

        let store = KimiAccountStore.shared
        for old in oldAccounts {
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
        let migrated = oldFile.appendingPathExtension("migrated")
        try? FileManager.default.moveItem(at: oldFile, to: migrated)
    }

    static func todayString() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return f.string(from: Date())
    }

    enum CheckinOutcome {
        case claimed
        case alreadyCheckedIn
        case inactive
        case failed(String)
    }

    func checkin(account: KimiAccount) async -> CheckinOutcome {
        guard let cred = account.workBuddyCredential else { return .failed("账号凭证缺失") }
        var currentCred = cred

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

        let now = Date()
        let activeAccounts = accounts.filter { acc in
            let units = [acc["CapacityUnit"], acc["OriginUnit"]].compactMap { $0 as? String }
            guard units.isEmpty || units.allSatisfy({ $0.caseInsensitiveCompare("credits") == .orderedSame }) else {
                return false
            }
            guard let expiry = parseBillingDate(acc["CycleEndTime"] ?? acc["ExpiredTime"]) else { return true }
            return expiry > now
        }

        var total: Double = 0
        var tierName = ""
        var nearestExpiry: Date?
        var nearestExpiryCredits: Double = 0
        for acc in activeAccounts {
            let cycleRemain = preciseRemain(acc)
            total += cycleRemain
            if tierName.isEmpty, cycleRemain > 0,
               let name = acc["PackageName"] as? String, !name.isEmpty {
                tierName = name
            }
            guard cycleRemain > 0,
                  let expiry = parseBillingDate(acc["CycleEndTime"] ?? acc["ExpiredTime"]) else { continue }
            if nearestExpiry == nil || expiry < nearestExpiry! {
                nearestExpiry = expiry
                nearestExpiryCredits = cycleRemain
            }
        }
        if tierName.isEmpty {
            for acc in activeAccounts {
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

    private enum AuthenticatedResponse {
        case success(Data, WorkBuddyCredential)
        case unauthorized
        case failed(String)
    }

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

    private enum RefreshOutcome {
        case success(WorkBuddyCredential)
        case sessionReset
        case failed(String)
    }

    private let refreshLock = NSLock()
    private var refreshTasks: [UUID: Task<RefreshOutcome, Never>] = [:]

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

    private static let workBuddyIdentityVersion: String = {
        let url = WorkBuddyService.preferredWorkBuddyAppURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleShortVersionString"] as? String,
              !version.isEmpty else {
            return "5.11.3"
        }
        return version
    }()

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

    func currentActiveUID() -> String? {
        guard let data = try? Data(contentsOf: authFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = (json["account"] as? [String: Any])?["uid"] as? String else {
            return nil
        }
        return uid
    }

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
                case .orderedAscending: return true
                case .orderedDescending: break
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
            if let agreed = try? JSONSerialization.data(withJSONObject: authObj, options: [.sortedKeys]) {
                _ = KimiAccountStore.shared.mergeWorkBuddySession(id: account.id, previous: cred) { $0.authSnapshot = agreed }
            }
            return true
        } catch {
            return false
        }
    }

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

    private static let workBuddyBundleIdentifiers: Set<String> = [
        "com.tencent.workbuddy.mac",
        "com.tencent.WorkBuddy",
    ]

    private var runningWorkBuddyApps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            Self.workBuddyBundleIdentifiers.contains($0.bundleIdentifier ?? "")
                || $0.bundleURL?.lastPathComponent == Self.preferredWorkBuddyAppURL.lastPathComponent
                || $0.bundleURL?.lastPathComponent == "WorkBuddy.app"
        }
    }

    private var workBuddyAppURL: URL? {
        let defaultURL = Self.preferredWorkBuddyAppURL
        if FileManager.default.fileExists(atPath: defaultURL.path) { return defaultURL }
        // Lite shares its bundle ID with the official app. Don't silently switch installations.
        if FileManager.default.fileExists(atPath: defaultURL.deletingLastPathComponent().path) { return nil }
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

    @discardableResult
    func openWorkBuddy() async -> Bool {
        guard let url = workBuddyAppURL else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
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

    private func isTokenExpiringSoon(_ token: String, withinHours hours: Double = 1) -> Bool {
        guard let expiry = tokenExpiryDate(token) else { return true }
        return expiry.timeIntervalSinceNow < hours * 3600
    }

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

    private func preciseRemain(_ acc: [String: Any]) -> Double {
        if let r = acc["CycleCapacityRemainPrecise"] as? Double { return r }
        if let r = acc["CycleCapacityRemainPrecise"] as? String, let v = Double(r) { return v }
        if let r = acc["CycleCapacityRemain"] as? Double { return r }
        if let r = acc["CycleCapacityRemain"] as? Int { return Double(r) }
        return 0
    }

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


/// MacBot 账号池使用状态（与 MacBot 端 WorkBuddyPoolUsage 字段一一对应），只读解析用于面板标识。
struct WorkBuddyPoolUsageSnapshot: Codable {
    struct ActiveItem: Codable {
        let uid: String
        let label: String
        let model: String
        let taskTitle: String
    }

    let updatedAt: Double
    let lastSelectedUID: String?
    let lastSelectedLabel: String?
    let lastModel: String?
    let activeItems: [ActiveItem]

    static func loadFromDisk() -> WorkBuddyPoolUsageSnapshot? {
        let url = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".kimi-code-bar/workbuddy-pool-usage.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WorkBuddyPoolUsageSnapshot.self, from: data)
    }
}


/// 向 MacBot 等本机工作台导出只读账号池快照（只含 accessToken，绝不含 refreshToken）。
/// 快照文件固定路径，Dev 默认开启写入，正式版默认关闭，避免两个实例互相覆盖。
enum WorkBuddyPoolExporter {
    struct Snapshot: Codable {
        let version: Int
        let updatedAt: Double
        let source: String
        let accounts: [Account]
    }

    struct Account: Codable {
        let id: String
        let uid: String
        let label: String
        let nickname: String
        let accessToken: String
        let domain: String
        let tokenExpiresAt: Double?
        let refreshExpiresAt: Double?
        let remainingCredits: Double?
        let expiringCredits: Double?
        let expiringDate: Double?
        let tier: String?
        let status: String
        let lastCheckinDate: String?
    }

    static let enabledDefaultsKey = "workBuddyPoolExportEnabled"
    static let sharedFileURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent(".kimi-code-bar/workbuddy-pool.json")

    private static let writeQueue = DispatchQueue(label: "com.kimicodebar.workbuddy-pool-export")

    static var isEnabled: Bool {
        if let value = UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool { return value }
        return Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
    }

    @MainActor static func exportFromLiveState(credits: [UUID: WorkBuddyCredits], states: [UUID: KimiAccountState]) {
        guard isEnabled else { return }
        let accounts = KimiAccountStore.shared.freshAccounts().filter {
            $0.provider == .workbuddy && $0.workBuddyCredential?.supportsCodeBuddyCLI == true
        }
        export(accounts: accounts, credits: credits, states: states)
    }

    static func export(accounts: [KimiAccount], credits: [UUID: WorkBuddyCredits], states: [UUID: KimiAccountState]) {
        guard isEnabled else { return }
        let source = Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "KimiCodeBarDev" : "KimiCodeBar"
        // 账号列表由调用方在主线程读取；组装、JWT 解析、编码与原子写放到后台串行队列，保持顺序且不占主线程。
        writeQueue.async {
            var items: [Account] = []
            for account in accounts {
                guard let cred = account.workBuddyCredential else { continue }
                let credit = credits[account.id]
                let state = states[account.id] ?? .idle
                let status = state == .unauthorized ? "unauthorized" : "ok"
                let label: String
                if let alias = account.alias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
                    label = alias
                } else if !cred.nickname.isEmpty {
                    label = cred.nickname
                } else {
                    label = String(cred.uid.suffix(6))
                }
                items.append(Account(
                    id: account.id.uuidString,
                    uid: cred.uid,
                    label: label,
                    nickname: cred.nickname,
                    accessToken: cred.accessToken,
                    domain: cred.domain,
                    tokenExpiresAt: tokenExpiry(cred.accessToken),
                    refreshExpiresAt: tokenExpiry(cred.refreshToken),
                    remainingCredits: credit?.remaining,
                    expiringCredits: credit?.expiringCredits,
                    expiringDate: credit?.expiryDate?.timeIntervalSince1970,
                    tier: credit?.tier.isEmpty == false ? credit?.tier : nil,
                    status: status,
                    lastCheckinDate: cred.lastCheckinDate
                ))
            }
            let snapshot = Snapshot(
                version: 1,
                updatedAt: Date().timeIntervalSince1970,
                source: source,
                accounts: items
            )
            write(snapshot)
        }
    }

    private static func write(_ snapshot: Snapshot) {
        let url = sharedFileURL
        let directory = url.deletingLastPathComponent()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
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
        }
    }

    private static func tokenExpiry(_ token: String) -> Double? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var s = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        guard let data = Data(base64Encoded: s),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = payload["exp"] as? Double else { return nil }
        return exp
    }
}

extension WorkBuddyCredential {
    var supportsCodeBuddyCLI: Bool {
        !isApiKeyMode && !accessToken.isEmpty &&
        ["www.workbuddy.cn", "workbuddy.cn", "copilot.tencent.com", "www.codebuddy.cn"].contains(domain)
    }
}

