import Foundation
import SQLite3

/// Ephemeral turns have no transcript. A shared app-server can stay alive
/// after the individual session loop exits. Called under the store lock.
nonisolated final class CodexSessionStatus {
    static var defaultURL: URL {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return home.appendingPathComponent("logs_2.sqlite")
    }

    private let url: URL
    private var lastCheck: [String: Date] = [:]

    init(url: URL) { self.url = url }

    func finished(_ event: AgentHookEvent, now: Date) -> Bool {
        guard event.transcriptPath == nil, let turn = event.turnID, UUID(uuidString: turn) != nil,
              let pid = event.sourcePID, pid > 1,
              now.timeIntervalSince(event.occurredAt) >= AgentSessionStore.postToolTimeout else { return false }
        if let last = lastCheck[turn], now.timeIntervalSince(last) < 60 { return false }
        lastCheck = lastCheck.filter { now.timeIntervalSince($0.value) < 60 }
        lastCheck[turn] = now

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }

        // The hook's session ID can differ from the log thread ID. Resolve
        // the turn near the hook timestamp, then require that exact loop's
        // exit in the same server instance. Never return log text to Awake.
        let sql = """
            SELECT 1 FROM logs AS activity
            WHERE activity.ts BETWEEN ?1 - 5 AND ?1 + 5
              AND activity.process_uuid LIKE ?2
              AND activity.target IN ('codex_core::tools::parallel', 'codex_core::session::turn')
              AND instr(activity.feedback_log_body, 'session_loop{thread_id=' || activity.thread_id ||
                  '}:submission_dispatch{otel.name="op.dispatch.turn_input" submission.id="' || ?3 || '" ') = 1
              AND EXISTS (
                SELECT 1 FROM logs AS stop
                WHERE stop.thread_id = activity.thread_id AND stop.process_uuid = activity.process_uuid
                  AND (stop.ts, stop.ts_nanos) >= (activity.ts, activity.ts_nanos)
                  AND (stop.ts, stop.ts_nanos) >= (?1, ?4)
                  AND stop.target = 'codex_core::session::handlers'
                  AND stop.feedback_log_body = 'session_loop{thread_id=' || stop.thread_id || '}: Agent loop exited'
              ) LIMIT 1
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        let timestamp = event.occurredAt.timeIntervalSince1970
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_int64(statement, 1, Int64(floor(timestamp))) == SQLITE_OK,
              sqlite3_bind_text(statement, 2, "pid:\(pid):%", -1, transient) == SQLITE_OK,
              sqlite3_bind_text(statement, 3, turn, -1, transient) == SQLITE_OK,
              sqlite3_bind_int64(statement, 4, Int64((timestamp - floor(timestamp)) * 1e9)) == SQLITE_OK
        else { return false }
        return sqlite3_step(statement) == SQLITE_ROW
    }
}
