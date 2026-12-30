import Foundation
import SQLite3

/// OpenCode v2 records the outcome of the last execution even when a plugin
/// disconnects. Only query that session's metadata, never messages or parts.
/// Called under AgentSessionStore's lock.
nonisolated final class OpenCodeSessionStatus {
    static var defaultURL: URL {
        let data = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
        let root = data.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        return root.appendingPathComponent("opencode/opencode.db")
    }

    private let url: URL
    private var changes: [Date?] = []
    private var lastIdle: [String: Int64] = [:]

    init(url: URL) { self.url = url }

    func finished(_ event: AgentHookEvent) -> Bool {
        let dates = [url.path, url.path + "-wal"].map {
            (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
        }
        guard dates[0] != nil else { return false }
        if dates != changes {
            lastIdle.removeAll()
            changes = dates
        }
        let session = event.sessionID
        if lastIdle[session] == nil {
            // Retry on busy or unreadable databases. Never infer completion from a missing row.
            guard let timestamp = readIdleTime(session) else { return false }
            lastIdle[session] = timestamp
        }
        guard let timestamp = lastIdle[session], timestamp > 0 else { return false }
        return timestamp >= Int64((event.occurredAt.timeIntervalSince1970 * 1000).rounded())
    }

    private func readIdleTime(_ session: String) -> Int64? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // SQLite's NOFOLLOW also rejects symlinked parent directories on
        // macOS. Check the file itself and let SQLite resolve the parents.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            return nil
        }
        let sql = """
            SELECT time_idle FROM session_v2
            WHERE id = ? AND idle_outcome IN ('succeeded', 'failed', 'interrupted')
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        return session.withCString { value in
            defer { sqlite3_finalize(statement) }
            guard sqlite3_bind_text(statement, 1, value, -1, nil) == SQLITE_OK else { return nil }
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return sqlite3_column_int64(statement, 0)
            case SQLITE_DONE: return 0
            default: return nil
            }
        }
    }
}
