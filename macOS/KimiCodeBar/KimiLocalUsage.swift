import SwiftUI
import SQLite3

// MARK: - 本机消耗量数据模型

/// 某一天的本地 Token 消耗（Kimi Code wire.jsonl 的 usage.record + MiniMax Code 调用 Kimi 的用量记录）
struct LocalUsageDay: Identifiable {
    var id: Date { date }
    let date: Date          // 当天 0 点（本地时区）
    var input: Int = 0      // 输入合计 = 非缓存 + 缓存读 + 缓存写
    var output: Int = 0     // 输出
    var cacheRead: Int = 0  // 缓存读（用于命中率）

    var totalTokens: Int { input + output }
}

/// 用量统计时间范围：累计（默认）/ 今日 / 7天
enum LocalUsageRange: String, CaseIterable, Identifiable {
    case all
    case today
    case week

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return LanguageManager.tr("累计")
        case .today: return LanguageManager.tr("今日")
        case .week: return LanguageManager.tr("7天")
        }
    }
}

// MARK: - 增量扫描状态

/// 持久化的扫描状态：每个 wire.jsonl 文件的上次读取字节偏移量 + 累计按天用量。
/// 存储在 ~/Library/Application Support/KimiCodeBar/scan-state.json。
/// 重启 App 后从磁盘恢复，避免全量重扫。
private struct ScanState: Codable {
    /// 相对路径 → 上次读到的字节偏移量
    var offsets: [String: Int] = [:]
    /// 累计按天用量（key = yyyy-MM-dd 日期字符串）
    var daysByKey: [String: LocalUsageDayCodable] = [:]
    /// 按小时用量（key = yyyy-MM-dd-HH），仅保留当天，用于「今日」波浪曲线
    var hoursByKey: [String: Int] = [:]
    /// MiniMax Code local_runtime_token_usage 已处理的最大自增 id（SQLite 主键水位，独立于 JSONL 字节偏移）
    var miniMaxLastRowID: Int = 0
}

private struct LocalUsageDayCodable: Codable {
    let date: TimeInterval   // 当天 0 点 timeIntervalSince1970
    var input: Int
    var output: Int
    var cacheRead: Int
}

/// 日期 key 格式化器（yyyy-MM-dd），用于状态字典的 key
private let scanDayKeyFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
}()

// MARK: - 本机消耗量服务

/// 扫描 Kimi Code 本地会话记录（sessions/<工作目录>/<会话>/agents/*/wire.jsonl 的 usage.record），
/// 并合并 MiniMax Code 本地用量库（local_runtime_token_usage）中调用 Kimi Code 接口的记录。
/// 原则：只读，绝不修改官方任何文件；不读取/落盘 API Key 或对话内容；尊重 KIMI_CODE_HOME、MINIMAX_DATA_DIR。
/// 策略：增量扫描 — 记录每个文件的字节偏移量，仅读取新增内容；
/// 状态持久化到 Application Support，重启后从上次位置继续；
/// 定时刷新、面板打开与手动刷新均会触发扫描，后台线程执行，不阻塞 UI。
///
/// 【核心口径：持续累加账本，只增不减】
/// 本卡展示的是用户尽可能真实的累计 Token 消耗量：已经计入 daysByKey 的历史消耗，
/// 即使对应会话文件日后被删除/清理，也绝不扣减。清理 offsets 仅用于压缩索引体积，
/// 严禁顺手删除 daysByKey 中的历史记录；只有文件被截断/重建异常时才允许整体全量重建。
@MainActor
final class KimiLocalUsageService: ObservableObject {
    static let shared = KimiLocalUsageService()

    @Published private(set) var days: [LocalUsageDay] = []
    /// 今日按小时用量（24 格，下标为小时），供「今日」波浪曲线使用
    @Published private(set) var todayHours: [Int] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasScanned = false

    private init() {}

    /// 面板打开时调用：增量扫描（未变化的文件零 IO 跳过，开销极低），
    /// 每次面板打开都直接统计一次，保证数据实时；isLoading 守卫防止并发扫描。
    func refreshIfNeeded() {
        guard !isLoading else { return }
        isLoading = true
        Task {
            let (scanned, hours, _) = await Task.detached(priority: .utility) {
                Self.scanSessionFiles()
            }.value
            days = scanned
            todayHours = hours
            hasScanned = true
            isLoading = false
        }
    }

    /// 按范围过滤：累计=全部，今日=今天 0 点起，7天=近 7 个自然日（含今天）
    func days(in range: LocalUsageRange) -> [LocalUsageDay] {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        switch range {
        case .all:
            return days
        case .today:
            return days.filter { $0.date >= todayStart }
        case .week:
            let start = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
            return days.filter { $0.date >= start }
        }
    }

    // MARK: 数字格式化（随显示语言：中文 亿/万，英文 B/M/K）

    static func formatTokenCount(_ count: Int) -> (value: String, unit: String) {
        if LanguageManager.resolvedLanguage == .zhHans {
            if count >= 100_000_000 { return (scaled(count, by: 100_000_000), "亿") }
            if count >= 10_000 { return (scaled(count, by: 10_000), "万") }
            return ("\(count)", "")
        }
        if count >= 1_000_000_000 { return (scaled(count, by: 1_000_000_000), "B") }
        if count >= 1_000_000 { return (scaled(count, by: 1_000_000), "M") }
        if count >= 1_000 { return (scaled(count, by: 1_000), "K") }
        return ("\(count)", "")
    }

    /// 缩放并保留精度：≥100 取整，否则保留一位小数
    private static func scaled(_ count: Int, by divisor: Double) -> String {
        let value = Double(count) / divisor
        return value >= 100 ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }

    // MARK: 扫描状态持久化

    /// scan-state.json 存储路径
    nonisolated private static var stateFileURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!
        // 与凭证目录一致按 Bundle 隔离（Dev 为 KimiCodeBarDev），避免 Dev 与正式版共用偏移量互相覆盖漏计/重复计
        let dir = appSupport.appendingPathComponent(KimiAccountStore.storageDirectoryName, isDirectory: true)
        // 确保目录存在
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("scan-state.json")
    }

    /// 从磁盘加载扫描状态（首次安装返回空状态）
    nonisolated private static func loadScanState() -> ScanState {
        guard let data = try? Data(contentsOf: stateFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ScanState()
        }
        // v1 状态没有按小时粒度：整体作废，触发一次全量重扫重建（含小时数据）
        guard (json["version"] as? Int ?? 1) >= 2 else { return ScanState() }
        var state = ScanState()
        if let offsets = json["offsets"] as? [String: Int] {
            state.offsets = offsets
        }
        if let hours = json["hours"] as? [String: Int] {
            state.hoursByKey = hours
        }
        if let days = json["days"] as? [String: [String: Any]] {
            for (key, dict) in days {
                state.daysByKey[key] = LocalUsageDayCodable(
                    date: dict["date"] as? TimeInterval ?? 0,
                    input: dict["input"] as? Int ?? 0,
                    output: dict["output"] as? Int ?? 0,
                    cacheRead: dict["cacheRead"] as? Int ?? 0
                )
            }
        }
        state.miniMaxLastRowID = json["minimaxLastRowID"] as? Int ?? 0
        return state
    }

    /// 将扫描状态写入磁盘
    nonisolated private static func saveScanState(_ state: ScanState) {
        let daysDict = state.daysByKey.mapValues { d -> [String: Any] in
            ["date": d.date, "input": d.input, "output": d.output, "cacheRead": d.cacheRead]
        }
        let obj: [String: Any] = [
            "version": 2,
            "offsets": state.offsets,
            "days": daysDict,
            "hours": state.hoursByKey,
            "minimaxLastRowID": state.miniMaxLastRowID
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? data.write(to: stateFileURL, options: .atomic)
    }

    // MARK: 扫描与解析（后台线程执行，增量模式）

    /// 增量扫描：只读取每个 wire.jsonl 自上次偏移量以来的新增内容。
    /// 累计结果随状态持久化，重启后从磁盘恢复继续累加。
    /// 返回：按天用量 + 今日按小时用量（24 格，下标为小时）+ 最新扫描状态。
    nonisolated private static func scanSessionFiles() -> ([LocalUsageDay], [Int], ScanState) {
        let environment = ProcessInfo.processInfo.environment
        let root = environment["KIMI_CODE_HOME"] ?? (NSHomeDirectory() + "/.kimi-code")
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let sessionsURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
        var files: [(url: URL, relPath: String, size: Int)] = []
        var seenRelPaths = Set<String>()
        if let enumerator = FileManager.default.enumerator(
            at: sessionsURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                guard fileURL.lastPathComponent == "wire.jsonl",
                      fileURL.path.contains("/agents/"),
                      let relPath = fileURL.path.relativeTo(root),
                      let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
                seenRelPaths.insert(relPath)
                files.append((fileURL, relPath, fileSize))
            }
        }

        // 从磁盘恢复上次状态；任一文件被截断/重建时清空累计从零全量重建，避免全量重读叠加到旧总量造成重复计数
        var state = loadScanState()
        if files.contains(where: { $0.size < (state.offsets[$0.relPath] ?? 0) }) {
            state = ScanState()
        }
        let calendar = Calendar.current

        for (fileURL, relPath, fileSize) in files {
            let prevOffset = state.offsets[relPath] ?? 0

            // 文件大小未变 → 跳过，零 IO
            if fileSize == prevOffset { continue }

            let fromOffset = prevOffset

            var consumedCount = 0
            autoreleasepool {
                guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return }
                defer { try? handle.close() }

                if fromOffset > 0 {
                    try? handle.seek(toOffset: UInt64(fromOffset))
                }
                let newData = handle.readDataToEndOfFile()
                guard let lastNewline = newData.lastIndex(of: 0x0A) else { return }
                let completeData = Data(newData.prefix(lastNewline + 1))
                guard let text = String(data: completeData, encoding: .utf8) else { return }
                consumedCount = lastNewline + 1

                text.enumerateLines { line, _ in
                    guard line.contains("\"usage.record\""),
                          let lineData = line.data(using: .utf8),
                          let event = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          event["type"] as? String == "usage.record",
                          let usage = event["usage"] as? [String: Any],
                          let timeMs = (event["time"] as? NSNumber)?.doubleValue else { return }

                    let eventDate = Date(timeIntervalSince1970: timeMs / 1000)
                    let day = calendar.startOfDay(for: eventDate)
                    let key = scanDayKeyFormatter.string(from: day)
                    var entry = state.daysByKey[key] ?? LocalUsageDayCodable(
                        date: day.timeIntervalSince1970, input: 0, output: 0, cacheRead: 0
                    )
                    let cacheRead = (usage["inputCacheRead"] as? NSNumber)?.intValue ?? 0
                    let input = ((usage["inputOther"] as? NSNumber)?.intValue ?? 0)
                        + cacheRead
                        + ((usage["inputCacheCreation"] as? NSNumber)?.intValue ?? 0)
                    let output = (usage["output"] as? NSNumber)?.intValue ?? 0
                    entry.input += input
                    entry.output += output
                    entry.cacheRead += cacheRead
                    state.daysByKey[key] = entry

                    // 小时粒度（服务「今日」波浪曲线）
                    let hourKey = String(format: "%@-%02d", key, calendar.component(.hour, from: eventDate))
                    state.hoursByKey[hourKey, default: 0] += input + output
                }
            }

            if consumedCount > 0 {
                state.offsets[relPath] = fromOffset + consumedCount
            }
        }

        // 合并 MiniMax Code 中调用 Kimi Code 接口的 Token 消耗（只读 SQLite，按自增 id 增量）
        scanMiniMaxKimiUsage(into: &state, calendar: calendar)

        // 仅清理已消失文件的「字节偏移索引」，防止 offsets 无限膨胀。
        // 注意（勿改）：这里刻意不删除 daysByKey 里的历史用量！本机消耗量采用持续累加口径，
        // 会话文件删除后其已消耗的 Token 仍计入总量，以保持用户累计消耗真实完整。
        for removedKey in Array(state.offsets.keys) where !seenRelPaths.contains(removedKey) {
            state.offsets.removeValue(forKey: removedKey)
        }

        // 小时粒度只服务「今日」曲线：裁剪掉今天之前的 bucket（key 前缀 yyyy-MM-dd 可直接比较）
        let todayKey = scanDayKeyFormatter.string(from: calendar.startOfDay(for: Date()))
        state.hoursByKey = state.hoursByKey.filter { $0.key.hasPrefix(todayKey) }

        // 持久化状态
        saveScanState(state)

        // 转为 LocalUsageDay 数组
        let days = state.daysByKey.values.map { c in
            LocalUsageDay(
                date: Date(timeIntervalSince1970: c.date),
                input: c.input,
                output: c.output,
                cacheRead: c.cacheRead
            )
        }.sorted { $0.date < $1.date }

        // 今日按小时用量（24 格，下标为小时）
        var todayHours = [Int](repeating: 0, count: 24)
        for (key, tokens) in state.hoursByKey {
            if let hour = Int(key.suffix(2)), todayHours.indices.contains(hour) {
                todayHours[hour] += tokens
            }
        }

        return (days, todayHours, state)
    }

    // MARK: - MiniMax Code 中的 Kimi Code 调用统计

    /// MiniMax Code 数据目录：优先环境变量覆盖，默认 ~/.minimax
    nonisolated private static func miniMaxDataRoot() -> String {
        let environment = ProcessInfo.processInfo.environment
        for key in ["MINIMAX_DATA_DIR", "MAVIS_DATA_DIR"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return NSHomeDirectory() + "/.minimax"
    }

    /// 从 config.yaml 提取 provider / custom_provider 两段下各供应商 ID 对应的 baseURL。
    /// 只读取 baseURL 行，不读取 apiKey 等凭据，也不落盘。
    nonisolated private static func miniMaxProviderBaseURLs(root: String) -> [String: String] {
        let configURL = URL(fileURLWithPath: root).appendingPathComponent("config.yaml")
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return [:] }

        var result: [String: String] = [:]
        var section: String? = nil
        var currentProvider: String? = nil

        text.enumerateLines { rawLine, _ in
            if !rawLine.isEmpty && !rawLine.hasPrefix(" ") && !rawLine.hasPrefix("\t") {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                section = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : nil
                currentProvider = nil
                return
            }
            guard section == "provider" || section == "custom_provider" else { return }
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { return }
            let indent = rawLine.prefix(while: { $0 == " " }).count
            if indent == 2 && trimmed.hasSuffix(":") {
                let key = String(trimmed.dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                currentProvider = key
                return
            }
            guard indent >= 4, let key = currentProvider, result[key] == nil,
                  trimmed.hasPrefix("baseURL:") else { return }
            let value = String(trimmed.dropFirst("baseURL:".count))
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            if !value.isEmpty { result[key] = value }
        }
        return result
    }

    /// 判断一条 MiniMax Code 用量是否调用 Kimi Code 接口：
    /// 优先按供应商配置的 baseURL 是否指向 api.kimi.com 判断（区分订阅接口与按量开放平台）；
    /// 供应商已从配置删除、查不到 baseURL 时，再按模型名兜底识别 Kimi 系列。
    nonisolated private static func isMiniMaxKimiUsage(model: String?, providerBaseURLs: [String: String]) -> Bool {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return false }
        var providerKey: String? = nil
        var modelID = model

        if model.hasPrefix("custom_provider:") {
            let rest = String(model.dropFirst("custom_provider:".count))
            if let slash = rest.firstIndex(of: "/") {
                providerKey = String(rest[..<slash])
                modelID = String(rest[rest.index(after: slash)...])
            } else {
                providerKey = rest
            }
        } else if let slash = model.firstIndex(of: "/") {
            providerKey = String(model[..<slash])
            modelID = String(model[model.index(after: slash)...])
        }

        if let providerKey, let baseURL = providerBaseURLs[providerKey], !baseURL.isEmpty {
            return baseURL.lowercased().contains("api.kimi.com")
        }

        let lowerModel = modelID.lowercased()
        return lowerModel.contains("kimi")
            || lowerModel.hasPrefix("k2.") || lowerModel.hasPrefix("k2-")
            || lowerModel.hasPrefix("k3.") || lowerModel.hasPrefix("k3-")
    }

    /// 增量读取 MiniMax Code 的 local_runtime_token_usage（桌面端与 CLI 共用），
    /// 仅累加 Kimi Code 接口的调用；游标前进覆盖所有读过的行（含非 Kimi 行），避免重复扫描。
    nonisolated private static func scanMiniMaxKimiUsage(into state: inout ScanState, calendar: Calendar) {
        let root = miniMaxDataRoot()
        let dbPath = URL(fileURLWithPath: root)
            .appendingPathComponent("v2/sqlite/runtime-state.sqlite").path
        guard FileManager.default.fileExists(atPath: dbPath) else { return }

        var db: OpaquePointer? = nil
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)

        var maxStmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(id), 0) FROM local_runtime_token_usage", -1, &maxStmt, nil) == SQLITE_OK else {
            if let maxStmt { sqlite3_finalize(maxStmt) }
            return
        }
        var maxID = 0
        if sqlite3_step(maxStmt) == SQLITE_ROW {
            maxID = Int(sqlite3_column_int64(maxStmt, 0))
        }
        sqlite3_finalize(maxStmt)

        // 数据库重建导致 id 回退时，只重置水位到新最大值，不重新叠加历史，避免重复计数
        if maxID <= state.miniMaxLastRowID {
            if maxID < state.miniMaxLastRowID { state.miniMaxLastRowID = maxID }
            return
        }

        let sql = """
            SELECT id, model, ts, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens
            FROM local_runtime_token_usage WHERE id > ?1 ORDER BY id
            """
        var stmt: OpaquePointer? = nil
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(state.miniMaxLastRowID))

        let providerBaseURLs = miniMaxProviderBaseURLs(root: root)
        var maxProcessedRowID = state.miniMaxLastRowID

        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowID = Int(sqlite3_column_int64(stmt, 0))
            maxProcessedRowID = max(maxProcessedRowID, rowID)

            let model: String? = sqlite3_column_type(stmt, 1) != SQLITE_NULL
                ? sqlite3_column_text(stmt, 1).map { String(cString: $0) }
                : nil
            guard isMiniMaxKimiUsage(model: model, providerBaseURLs: providerBaseURLs) else { continue }

            let rawTs = sqlite3_column_int64(stmt, 2)
            let timeSec: TimeInterval = rawTs < 10_000_000_000 ? TimeInterval(rawTs) : TimeInterval(rawTs) / 1000.0
            guard timeSec > 0 else { continue }

            let freshInput = max(0, Int(sqlite3_column_int64(stmt, 3)))
            let output = max(0, Int(sqlite3_column_int64(stmt, 4)))
            let cacheRead = max(0, Int(sqlite3_column_int64(stmt, 5)))
            let cacheWrite = max(0, Int(sqlite3_column_int64(stmt, 6)))
            // 与 Kimi Code 本机卡片口径一致：input = 非缓存输入 + 缓存读 + 缓存写
            let inputTotal = freshInput + cacheRead + cacheWrite
            guard inputTotal + output > 0 else { continue }

            let date = Date(timeIntervalSince1970: timeSec)
            let day = calendar.startOfDay(for: date)
            let key = scanDayKeyFormatter.string(from: day)
            var entry = state.daysByKey[key] ?? LocalUsageDayCodable(date: day.timeIntervalSince1970, input: 0, output: 0, cacheRead: 0)
            entry.input += inputTotal
            entry.output += output
            entry.cacheRead += cacheRead
            state.daysByKey[key] = entry

            let hourKey = String(format: "%@-%02d", key, calendar.component(.hour, from: date))
            state.hoursByKey[hourKey, default: 0] += inputTotal + output
        }

        state.miniMaxLastRowID = maxProcessedRowID
    }
}

// MARK: - 本机消耗量卡片

/// 「本机消耗量」卡片：使用 Token 大数字 + 缓存命中率 + 图表（悬停出 tooltip）。
/// 范围三档：累计（柱状图，默认）/ 今日（按小时波浪曲线）/ 7天（按天波浪曲线），选择持久化到 localUsageRange。
struct LocalUsageCard: View {
    @StateObject private var service = KimiLocalUsageService.shared
    @StateObject private var languageManager = LanguageManager.shared
    @AppStorage("localUsageRange") private var rangeRaw: String = LocalUsageRange.all.rawValue
    @State private var hoveredDay: LocalUsageDay?
    @State private var hoveredSegment: LocalUsageRange?
    @State private var hoveredWaveIndex: Int?
    @State private var shimmerPhase: CGFloat = -1

    private let chartHeight: CGFloat = 44
    private let tooltipZoneHeight: CGFloat = 26

    private static let monthDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter
    }()

    private var range: LocalUsageRange {
        LocalUsageRange(rawValue: rangeRaw) ?? .all
    }

    private var filteredDays: [LocalUsageDay] {
        service.days(in: range)
    }

    /// 首次扫描进行中（尚未拿到任何结果）：整张卡片内容区展示骨架屏；
    /// 后续刷新复用上次结果，不闪烁。
    private var isLoadingFirstTime: Bool {
        service.isLoading && !service.hasScanned
    }

    /// 图表展示的天数：
    /// - 累计档：最近 25 个「有记录的天」（按数量而非时间范围，近期用量少时
    ///   也能拉出历史柱子，图表密度稳定），大数字仍按全量累计
    /// - 7天档：固定 7 根柱子（今天往前 6 天），缺失的天补 0 值占位，避免只显示几根
    /// - 今日档：由 waveChart 处理，不走此处；7天档取 7 个日用量点给波浪曲线
    private var chartDays: [LocalUsageDay] {
        switch range {
        case .all:
            return Array(filteredDays.suffix(25))
        case .week:
            // 固定 7 根柱子：缺失的天补 0 值占位，柱状图始终对齐 7 天
            let calendar = Calendar.current
            let todayStart = calendar.startOfDay(for: Date())
            return (0..<7).reversed().map { offset in
                let date = calendar.date(byAdding: .day, value: -offset, to: todayStart)!
                if let day = filteredDays.first(where: { $0.date == date }) {
                    return day
                }
                return LocalUsageDay(date: date, input: 0, output: 0, cacheRead: 0)
            }
        case .today:
            return filteredDays
        }
    }

    /// 指标标签随范围联动：累计使用 Token / 今日使用 Token / 7 天使用 Token
    private var metricsLabelKey: String {
        switch range {
        case .all: return "累计使用 Token"
        case .today: return "今日使用 Token"
        case .week: return "7 天使用 Token"
        }
    }

    private var totalTokens: Int {
        filteredDays.reduce(0) { $0 + $1.totalTokens }
    }

    /// 所选范围无记录时命中率为 nil（显示 --）
    private var cacheHitRate: Double? {
        let input = filteredDays.reduce(0) { $0 + $1.input }
        guard input > 0 else { return nil }
        let cacheRead = filteredDays.reduce(0) { $0 + $1.cacheRead }
        return Double(cacheRead) / Double(input)
    }

    private var maxDayTokens: Int {
        chartDays.map(\.totalTokens).max() ?? 0
    }

    private var formattedTokens: (value: String, unit: String) {
        KimiLocalUsageService.formatTokenCount(totalTokens)
    }

    private var cacheHitRateText: String {
        guard let cacheHitRate else { return "--" }
        return String(format: "%.1f%%", cacheHitRate * 100)
    }

    /// 柱子密度随根数调整：累计（几十根）用窄柱密排，7天/今日用宽柱
    private var barSpacing: CGFloat { chartDays.count > 20 ? 2 : 6 }
    private var barCornerRadius: CGFloat { chartDays.count > 20 ? 1 : 3 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            if isLoadingFirstTime {
                // 首次扫描：内容区整体骨架（大数字 + 图表），避免 0 值闪现
                metricsSkeleton
                    .modifier(SkeletonShimmer(phase: shimmerPhase))
                chartSkeleton
                    .modifier(SkeletonShimmer(phase: shimmerPhase))
                    .onAppear {
                        withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                            shimmerPhase = 1
                        }
                    }
            } else {
                metricsRow
                chartArea
            }
        }
        .padding(14)
        .background(Color.kimiCardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: 标题 + 范围切换

    private var headerRow: some View {
        HStack {
            LText("Kimi Code 本机消耗量")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.kimiTextPrimary)
                .help(languageManager.tr("统计 Kimi Code 客户端，以及 MiniMax Code 中通过 Kimi Code 接口（api.kimi.com）发起的 Token 消耗"))

            Spacer()

            rangePicker
        }
    }

    private var rangePicker: some View {
        HStack(spacing: 2) {
            ForEach(LocalUsageRange.allCases) { item in
                let isSelected = range == item
                let isHovered = hoveredSegment == item
                Text(item.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : (isHovered ? Color.kimiTextPrimary : Color.kimiTextSecondary))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(isSelected ? Color.kimiBlue : Color.kimiTextPrimary.opacity(isHovered ? 0.08 : 0))
                    )
                    .contentShape(Capsule())
                    .onTapGesture { rangeRaw = item.rawValue }
                    .onHover { hoveredSegment = $0 ? item : nil }
                    .cursor(.pointingHand)
            }
        }
        .padding(2)
        .background(Color.kimiTextPrimary.opacity(0.06))
        .clipShape(Capsule())
    }

    // MARK: 指标行（使用 Token + 缓存命中率）

    private var metricsRow: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .lastTextBaseline, spacing: 2) {
                    Text(formattedTokens.value)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.kimiTextPrimary)
                    if !formattedTokens.unit.isEmpty {
                        Text(formattedTokens.unit)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.kimiTextPrimary)
                    }
                }

                LText(metricsLabelKey)
                    .font(.system(size: 11))
                    .foregroundStyle(.kimiTextTertiary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(cacheHitRateText)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Color.green)

                LText("缓存命中率")
                    .font(.system(size: 11))
                    .foregroundStyle(.kimiTextTertiary)
            }
        }
    }

    // MARK: 柱状图（按天，悬停出 tooltip）

    @ViewBuilder
    private var chartArea: some View {
        if filteredDays.isEmpty {
            // 空态：所选范围完全无记录（大数字同为 0，口径一致）
            LText("暂无会话记录")
                .font(.system(size: 13))
                .foregroundStyle(.kimiTextTertiary)
                .frame(maxWidth: .infinity)
                .frame(height: chartHeight + tooltipZoneHeight)
        } else if chartDays.isEmpty {
            // 理论上不可达（累计档按数量取，有记录必有柱子），防御性兜底
            LText("暂无记录")
                .font(.system(size: 13))
                .foregroundStyle(.kimiTextTertiary)
                .frame(maxWidth: .infinity)
                .frame(height: chartHeight + tooltipZoneHeight)
        } else if range == .today || range == .week {
            waveChart
        } else {
            barChart
        }
    }

    // MARK: 骨架屏（首次扫描未完成时展示，结构与 metricsRow / barChart 对齐）

    /// 与 metricsRow 布局一致：左侧大数字占位 + 右侧命中率占位
    private var metricsSkeleton: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                skeletonBlock(width: 84, height: 22)
                skeletonBlock(width: 60, height: 12)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                skeletonBlock(width: 50, height: 22)
                skeletonBlock(width: 48, height: 12)
            }
        }
    }

    /// 与 barChart 占位高度一致
    private var chartSkeleton: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.kimiTextPrimary.opacity(0.08))
            .frame(height: chartHeight + tooltipZoneHeight)
    }

    private func skeletonBlock(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(Color.kimiTextPrimary.opacity(0.10))
            .frame(width: width, height: height)
    }

    private var barChart: some View {
        GeometryReader { proxy in
            let count = chartDays.count
            let width = proxy.size.width
            // 记录天数较少（≤7 天）时柱子稍宽居中排列；记录较多时撑满槽位
            let isSparse = count <= 7
            let barWidth: CGFloat = 24
            let slotWidth = width / CGFloat(count)
            let chartBottomY = chartHeight + tooltipZoneHeight

            ZStack(alignment: .bottom) {
                ForEach(Array(chartDays.enumerated()), id: \.element.id) { index, day in
                    let cx = barCenterX(at: index, count: count, totalWidth: width)
                    let h = barHeight(for: day)

                    // 柱子
                    RoundedRectangle(cornerRadius: barCornerRadius)
                        .fill(barColor(for: day))
                        .frame(width: isSparse ? barWidth : slotWidth - barSpacing, height: h)
                        .position(x: cx, y: chartBottomY - h / 2)
                }

                if let hoveredDay {
                    tooltipView(for: hoveredDay)
                        .position(tooltipPosition(for: hoveredDay, in: proxy.size))
                }
            }
            // 整体 hover：根据鼠标 x 坐标命中柱子所在垂直列（全高），
            // 矮柱子也能轻松触发 tooltip，且避免多个透明 view 叠加导致命中分发错乱
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    hoveredDay = day(at: location.x, count: count, totalWidth: width)
                case .ended:
                    hoveredDay = nil
                }
            }
        }
        .frame(height: chartHeight + tooltipZoneHeight)
    }

    /// 根据鼠标 x 坐标反查命中的柱子：7天档按居中排列的窄柱计算，累计档按均分槽位计算。
    /// 鼠标落在柱子所在列（含柱子之间间隙）即命中，落在两侧留白返回 nil。
    private func day(at x: CGFloat, count: Int, totalWidth: CGFloat) -> LocalUsageDay? {
        let isSparse = count <= 7
        if isSparse {
            let barWidth: CGFloat = 24
            let gap: CGFloat = 8
            let totalBarsWidth = CGFloat(count) * barWidth + CGFloat(max(count - 1, 0)) * gap
            let leadingOffset = (totalWidth - totalBarsWidth) / 2
            let relX = x - leadingOffset
            guard relX >= 0, relX < totalBarsWidth else { return nil }
            let index = Int(relX / (barWidth + gap))
            return chartDays[min(max(index, 0), count - 1)]
        } else {
            let slotWidth = totalWidth / CGFloat(count)
            guard x >= 0, x < totalWidth else { return nil }
            let index = Int(x / slotWidth)
            return chartDays[min(max(index, 0), count - 1)]
        }
    }

    /// 柱子中心 x 坐标：7天档固定窄柱居中排列，累计档均分槽位
    private func barCenterX(at index: Int, count: Int, totalWidth: CGFloat) -> CGFloat {
        let isSparse = count <= 7
        if isSparse {
            let barWidth: CGFloat = 24
            let gap: CGFloat = 8
            let totalBarsWidth = CGFloat(count) * barWidth + CGFloat(max(count - 1, 0)) * gap
            let leadingOffset = (totalWidth - totalBarsWidth) / 2
            return leadingOffset + CGFloat(index) * (barWidth + gap) + barWidth / 2
        } else {
            let slotWidth = totalWidth / CGFloat(count)
            return slotWidth * (CGFloat(index) + 0.5)
        }
    }

    private func barHeight(for day: LocalUsageDay) -> CGFloat {
        guard maxDayTokens > 0 else { return 2 }
        // 0 值天保留 2px 占位，让柱子轮廓可见（7天档缺失天也能看出柱子）
        if day.totalTokens == 0 { return 2 }
        return max(2, CGFloat(day.totalTokens) / CGFloat(maxDayTokens) * chartHeight)
    }

    private func barColor(for day: LocalUsageDay) -> Color {
        if hoveredDay?.id == day.id { return .kimiBlue }
        return .kimiBlue.opacity(0.35)
    }

    private func tooltipView(for day: LocalUsageDay) -> some View {
        let formatted = KimiLocalUsageService.formatTokenCount(day.totalTokens)
        let dateText = Self.monthDayFormatter.string(from: day.date)
        return VStack(spacing: 0) {
            Text("\(dateText) · \(formatted.value)\(formatted.unit)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.kimiTextPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.kimiPanelBackground)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color.kimiTextPrimary.opacity(0.15), lineWidth: 0.5)
                )

            TooltipTriangle()
                .fill(Color.kimiPanelBackground)
                .frame(width: 10, height: 5)
        }
    }

    private func tooltipPosition(for day: LocalUsageDay, in size: CGSize) -> CGPoint {
        let count = chartDays.count
        let index = chartDays.firstIndex(where: { $0.id == day.id }) ?? 0
        let centerX = barCenterX(at: index, count: count, totalWidth: size.width)
        // tooltip 宽约 96，clamp 防止贴边时超出卡片
        let clampedX = min(max(centerX, 48), size.width - 48)
        return CGPoint(x: clampedX, y: tooltipZoneHeight / 2)
    }

    // MARK: 波浪曲线（今日按小时 / 7天按天，股市风格面积图）

    /// 今日曲线数据点：0 点到当前小时（未来小时不画）
    private var todayChartPoints: [(hour: Int, tokens: Int)] {
        let currentHour = Calendar.current.component(.hour, from: Date())
        return (0...currentHour).map { hour in
            (hour, hour < service.todayHours.count ? service.todayHours[hour] : 0)
        }
    }

    /// 波浪曲线各点 Token 数：今日为各小时，7天为近 7 个自然日（缺失天补 0）
    private var waveTokens: [Int] {
        if range == .week {
            return chartDays.map(\.totalTokens)
        }
        return todayChartPoints.map(\.tokens)
    }

    private var waveChart: some View {
        GeometryReader { proxy in
            let tokens = waveTokens
            let maxTokens = max(tokens.max() ?? 0, 1)
            // 曲线绘制区在顶部 tooltip 区之下
            let chartRect = CGRect(x: 0, y: tooltipZoneHeight, width: proxy.size.width, height: chartHeight)
            let coords = waveCurveCoords(tokens: tokens, maxTokens: maxTokens, in: chartRect)

            ZStack(alignment: .topLeading) {
                // 曲线下方蓝色面积渐变
                waveAreaPath(coords: coords, in: chartRect)
                    .fill(
                        LinearGradient(
                            colors: [Color.kimiBlue.opacity(0.30), Color.kimiBlue.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                // 蓝色平滑曲线
                smoothedLinePath(coords)
                    .stroke(Color.kimiBlue, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                if let hovered = hoveredWaveIndex, coords.indices.contains(hovered) {
                    let point = coords[hovered]
                    // 垂直指示线 + 数据点
                    Path { path in
                        path.move(to: CGPoint(x: point.x, y: chartRect.minY))
                        path.addLine(to: CGPoint(x: point.x, y: chartRect.maxY))
                    }
                    .stroke(Color.kimiBlue.opacity(0.35), lineWidth: 1)

                    Circle()
                        .fill(Color.kimiBlue)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.5))
                        .position(point)

                    waveTooltipView(index: hovered, tokens: tokens[hovered])
                        .position(waveTooltipPosition(for: hovered, count: coords.count, in: proxy.size))
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    guard !coords.isEmpty else { return }
                    let step = proxy.size.width / CGFloat(max(coords.count - 1, 1))
                    hoveredWaveIndex = min(max(Int((location.x / step).rounded()), 0), coords.count - 1)
                case .ended:
                    hoveredWaveIndex = nil
                }
            }
        }
        .frame(height: chartHeight + tooltipZoneHeight)
    }

    /// 数据点 → 曲线坐标（x 均分，y 按最大值归一，底部对齐）
    private func waveCurveCoords(tokens: [Int], maxTokens: Int, in rect: CGRect) -> [CGPoint] {
        tokens.enumerated().map { index, value in
            let x = tokens.count > 1
                ? rect.width * CGFloat(index) / CGFloat(tokens.count - 1)
                : rect.midX
            let y = rect.maxY - CGFloat(value) / CGFloat(maxTokens) * rect.height
            return CGPoint(x: x, y: y)
        }
    }

    /// Catmull-Rom 平滑曲线（经过每个数据点的波浪效果）
    private func smoothedLinePath(_ coords: [CGPoint]) -> Path {
        var path = Path()
        guard let first = coords.first else { return path }
        guard coords.count > 1 else {
            // 只有一个数据点（刚过 0 点）：画一小段横线避免空白
            path.move(to: CGPoint(x: first.x - 2, y: first.y))
            path.addLine(to: CGPoint(x: first.x + 2, y: first.y))
            return path
        }
        path.move(to: first)
        for index in 0..<(coords.count - 1) {
            let p0 = coords[max(index - 1, 0)]
            let p1 = coords[index]
            let p2 = coords[index + 1]
            let p3 = coords[min(index + 2, coords.count - 1)]
            let control1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
            let control2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
            path.addCurve(to: p2, control1: control1, control2: control2)
        }
        return path
    }

    /// 曲线下方闭合区域（面积填充）
    private func waveAreaPath(coords: [CGPoint], in rect: CGRect) -> Path {
        var path = smoothedLinePath(coords)
        guard let first = coords.first, let last = coords.last else { return path }
        path.addLine(to: CGPoint(x: last.x, y: rect.maxY))
        path.addLine(to: CGPoint(x: first.x, y: rect.maxY))
        path.closeSubpath()
        return path
    }

    @ViewBuilder
    private func waveTooltipView(index: Int, tokens: Int) -> some View {
        if range == .week, chartDays.indices.contains(index) {
            tooltipView(for: chartDays[index])
        } else {
            let formatted = KimiLocalUsageService.formatTokenCount(tokens)
            VStack(spacing: 0) {
                Text(String(format: "%02d:00 · %@%@", index, formatted.value, formatted.unit))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.kimiTextPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.kimiPanelBackground)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .stroke(Color.kimiTextPrimary.opacity(0.15), lineWidth: 0.5)
                    )

                TooltipTriangle()
                    .fill(Color.kimiPanelBackground)
                    .frame(width: 10, height: 5)
            }
        }
    }

    private func waveTooltipPosition(for index: Int, count: Int, in size: CGSize) -> CGPoint {
        let centerX = count > 1
            ? size.width * CGFloat(index) / CGFloat(count - 1)
            : size.width / 2
        // tooltip 宽约 96，clamp 防止贴边时超出卡片
        let clampedX = min(max(centerX, 48), size.width - 48)
        return CGPoint(x: clampedX, y: tooltipZoneHeight / 2)
    }
}

/// 路径辅助：计算相对于 base 的路径字符串
private extension String {
    func relativeTo(_ base: String) -> String? {
        guard hasPrefix(base) else { return nil }
        let rel = String(dropFirst(base.count))
        return rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
    }
}

/// tooltip 下方的小三角
private struct TooltipTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

// MARK: - 骨架屏闪光动效

/// 骨架屏 Shimmer 效果：渐变高光从左到右扫过，phase 由外部动画驱动（-1 → 1）。
private struct SkeletonShimmer: ViewModifier {
    let phase: CGFloat

    func body(content: Content) -> some View {
        content.overlay(
            GeometryReader { geo in
                LinearGradient(
                    colors: [
                        .clear,
                        Color.white.opacity(0.18),
                        .clear
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: geo.size.width * 0.5)
                .offset(x: (phase + 1) / 2 * (geo.size.width + geo.size.width * 0.5) - geo.size.width * 0.25)
                .blendMode(.plusLighter)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
