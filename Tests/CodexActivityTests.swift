import Foundation
import SQLite3

@main
enum CodexActivityTests {
    static func main() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        let folder = home.appendingPathComponent("sessions/2000/01/01")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-test.jsonl")
        let now = Date()
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions.insert(.withFractionalSeconds)
        func line(_ payload: JSON) throws -> Data {
            let event: JSON = ["type": "event_msg", "timestamp": stamp.string(from: now), "payload": payload]
            return try JSONSerialization.data(withJSONObject: event) + Data([10])
        }
        try line(["type": "task_started", "turn_id": "initial"]).write(to: file)

        var db: OpaquePointer?
        precondition(sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &db) == SQLITE_OK)
        precondition(sqlite3_exec(db, "CREATE TABLE threads (rollout_path TEXT, archived INT, updated_at INT)", nil, nil, nil) == SQLITE_OK)
        let escaped = file.path.replacingOccurrences(of: "'", with: "''")
        precondition(sqlite3_exec(db, "INSERT INTO threads VALUES ('\(escaped)', 0, \(Int(now.timeIntervalSince1970)))", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let tracker = CodexActivity(home: home)
        func snapshot() -> JSON { tracker.snapshot(account: nil, clientOpen: true, now: now) }
        let initial = snapshot()
        precondition(object(initial["work"])["active"] as? Bool == true)
        precondition(initial["turnStartSeq"] as? Int == 0)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()
        let token = try line(["type": "token_count", "info": ["total_token_usage": ["total_tokens": 33]]])
        try writer.write(contentsOf: token.dropLast())
        precondition(object(object(snapshot()["closureCompanion"])["tokenUsage"])["total"] == nil)
        try writer.write(contentsOf: Data([10]))
        precondition(object(object(snapshot()["closureCompanion"])["tokenUsage"])["total"] as? Int == 33)
        try writer.write(contentsOf: line(["type": "task_complete", "turn_id": "initial"]))
        precondition(object(snapshot()["turnEnd"])["kind"] as? String == "completed")
        try writer.write(contentsOf: line(["type": "task_started", "turn_id": "next"]))
        try writer.write(contentsOf: line(["type": "token_count", "info": ["total_token_usage": ["total_tokens": 40]]]))
        precondition(object(object(snapshot()["closureCompanion"])["tokenUsage"])["turn"] as? Int == 7)
        try writer.write(contentsOf: line(["type": "task_complete", "turn_id": "initial"]))
        precondition(object(snapshot()["work"])["active"] as? Bool == true)
        try writer.write(contentsOf: line(["type": "approval_request"]))
        precondition(object(snapshot()["userInput"])["scene"] as? String == "question")
        try writer.write(contentsOf: line(["type": "turn_aborted", "turn_id": "next"]))
        precondition(object(snapshot()["turnEnd"])["kind"] as? String == "interrupted")
        precondition(object(snapshot()["work"])["active"] as? Bool == false)

        let quota = CodexQuota.parse(["rateLimits": [
            "primary": ["usedPercent": 25, "windowDurationMins": 300, "resetsAt": now.timeIntervalSince1970 + 60],
            "secondary": ["usedPercent": 105, "windowDurationMins": 10080, "resetsAt": now.timeIntervalSince1970 + 60],
            "credits": ["balance": "42"],
        ]], now: now)
        let windows = quota?["quota"] as? [JSON] ?? []
        precondition(windows.count == 1 && windows[0]["remaining"] as? Double == 75)
        precondition(object(quota?["credits"])["balance"] as? String == "42")
        print("Codex activity and quota regression checks passed.")
    }
}
