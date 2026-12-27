import Foundation
import SQLite3

/// OpenCode 2 把所有登录账号保存在 SQLite 中，迁移后的 auth.json 不再更新。
/// 只查询 OpenAI OAuth 登录，不切换活动账号，也不取出 refresh token。
enum OpenCodeAuthStore {
    struct Entry {
        let access: String
        let accountID: String?
        let active: Bool
    }

    private struct ReadError: LocalizedError {
        var errorDescription: String? {
            LanguageManager.tr("无法读取 OpenCode 账号，请确认本机数据库可用后重试")
        }
    }

    static func databaseURL(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = env["OPENCODE_DB"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        let dataHome: URL
        if let path = env["XDG_DATA_HOME"], path.hasPrefix("/") {
            dataHome = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            dataHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        }
        return dataHome.appendingPathComponent("opencode/opencode.db")
    }

    static func load() throws -> [Entry] {
        let path = databaseURL().path
        guard FileManager.default.fileExists(atPath: path) else { return [] }

        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db = connection else { throw ReadError() }
        sqlite3_busy_timeout(db, 500)

        // active 仅用于排序和标记。未选中的账号同样可以查询额度。
        let sql = """
            SELECT json_extract(value, '$.access'), json_extract(value, '$.metadata.accountID'), active
            FROM credential
            WHERE integration_id = 'openai'
              AND CASE WHEN json_valid(value) THEN json_extract(value, '$.type') END = 'oauth'
            ORDER BY active DESC, time_updated DESC
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ReadError() }

        var entries: [Entry] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let access = sqlite3_column_text(statement, 0) else { continue }
                entries.append(Entry(
                    access: String(cString: access),
                    accountID: sqlite3_column_text(statement, 1).map { String(cString: $0) },
                    active: sqlite3_column_int(statement, 2) != 0
                ))
            case SQLITE_DONE: return entries
            default: throw ReadError()
            }
        }
    }
}
