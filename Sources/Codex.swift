import Foundation
import SQLite3

typealias JSON = [String: Any]

func decodeObject(_ data: Data) -> JSON? {
    (try? JSONSerialization.jsonObject(with: data)) as? JSON
}

func object(_ value: Any?) -> JSON { value as? JSON ?? [:] }

final class CodexActivity {
    private struct Conversation {
        var offset: UInt64 = 0
        var fileID: UInt64?
        var pending = Data()
        var skipPartial = false
        var isSubagent = false
        var modified = Date.distantPast
        var activity = Date.distantPast
        var speakingUntil = Date.distantPast
        var activeTurn: String?
        var total: Int?
        var baseline: Int?
        var turnUsage: Int?
    }

    private let home: URL
    private var conversations: [URL: Conversation] = [:]
    private var lastDiscovery = Date.distantPast
    private var start = 0
    private var end = 0
    private var completedTools = 0
    private var failedTools = 0
    private var errorCount = 0
    private var inputCount = 0
    private var inputScene = ""
    private var endedAs = "completed"

    init(home: URL) { self.home = home }

    func snapshot(account: JSON?, clientOpen: Bool, now: Date = Date()) -> JSON {
        if now.timeIntervalSince(lastDiscovery) >= 4 {
            discover(now)
            lastDiscovery = now
        }

        for file in Array(conversations.keys) {
            guard var conversation = conversations[file], !conversation.isSubagent else { continue }
            if !read(file, conversation: &conversation, live: conversation.offset > 0, now: now) {
                conversations.removeValue(forKey: file)
                continue
            }
            conversations[file] = conversation
        }

        let focus = conversations.filter { !$0.value.isSubagent && now.timeIntervalSince($0.value.activity) < 1800 }
            .max { $0.value.activity < $1.value.activity }
        let current = focus?.value
        let running = current?.activeTurn != nil && (clientOpen || now.timeIntervalSince(current?.activity ?? .distantPast) < 90)
        let speaking = (current?.speakingUntil ?? .distantPast) > now
        var companion = account ?? ["quota": []]
        let connected = clientOpen || account != nil || current != nil
        companion["focusKey"] = focus?.key.deletingPathExtension().lastPathComponent
        companion["following"] = connected
        var activeAccount = companion
        activeAccount["host"] = "codex"
        activeAccount["name"] = "Codex"
        activeAccount["connected"] = connected
        companion["accounts"] = connected ? [activeAccount] : []
        var tokenUsage: JSON = [:]
        tokenUsage["total"] = current?.total
        tokenUsage["turn"] = current?.turnUsage
        companion["tokenUsage"] = tokenUsage
        return [
            "work": ["active": running, "mode": running ? (speaking ? "outputting" : "thinking") : "idle"],
            "lastActivityAt": (current?.activity.timeIntervalSince1970 ?? 0) * 1000,
            "closureCompanion": companion,
            "turnStartSeq": start,
            "turnEnd": ["seq": end, "kind": endedAs, "errorSeq": errorCount],
            "tools": ["ok": completedTools, "fail": failedTools],
            "errors": ["count": errorCount],
            "userInput": ["seq": inputCount, "scene": inputScene],
        ]
    }

    private func discover(_ now: Date) {
        let manager = FileManager.default
        let sessions = home.appendingPathComponent("sessions")
        let calendar = Calendar.current
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        var paths = Set(indexedRollouts(since: now.addingTimeInterval(-36 * 3600)))
        for offset in 0...2 {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let path = String(format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            let folder = sessions.appendingPathComponent(path)
            for file in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? [] {
                paths.insert(file)
            }
        }
        let allowed = sessions.resolvingSymlinksInPath().path + "/"
        let candidates: [(URL, Date)] = paths.compactMap { file in
            guard file.pathExtension == "jsonl", file.lastPathComponent.hasPrefix("rollout-"),
                  let meta = try? file.resourceValues(forKeys: Set(keys)),
                  meta.isRegularFile == true, meta.isSymbolicLink != true,
                  let stamp = meta.contentModificationDate,
                  now.timeIntervalSince(stamp) < 36 * 3600,
                  file.resolvingSymlinksInPath().path.hasPrefix(allowed) else { return nil }
            return (file, stamp)
        }
        let recent = candidates.sorted { $0.1 > $1.1 }.prefix(28)
        conversations = Dictionary(uniqueKeysWithValues: recent.map { file, _ in (file, conversations[file] ?? Conversation()) })
    }

    private func indexedRollouts(since: Date) -> [URL] {
        let directory = (try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
        let indexes = directory.compactMap { url -> (Int, URL)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix("state_"),
                  let version = Int(name.dropFirst(6)) else { return nil }
            return (version, url)
        }
        guard let index = indexes.max(by: { $0.0 < $1.0 })?.1 else { return [] }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(index.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }

        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        let sql = "SELECT rollout_path FROM threads WHERE archived = 0 AND updated_at >= ? ORDER BY updated_at DESC LIMIT 48"
        guard sqlite3_prepare_v2(handle, sql, -1, &query, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(query, 1, Int64(since.timeIntervalSince1970))
        var results: [URL] = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let value = sqlite3_column_text(query, 0) else { continue }
            let path = String(cString: value)
            guard path.hasPrefix("/") else { continue }
            results.append(URL(fileURLWithPath: path))
        }
        return results
    }

    private func read(_ file: URL, conversation: inout Conversation, live: Bool, now: Date) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let mod = attrs[.modificationDate] as? Date else { return false }
        let fileID = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        if mod == conversation.modified && size == conversation.offset && fileID == conversation.fileID { return true }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let maximum: UInt64 = 3 * 1024 * 1024
        let reset = conversation.fileID != fileID || conversation.offset > size
        if reset {
            conversation = Conversation()
            conversation.fileID = fileID
            if let head = try? handle.read(upToCount: 64 * 1024),
               let line = head.split(separator: 10, maxSplits: 1).first,
               let meta = decodeObject(Data(line)), meta["type"] as? String == "session_meta" {
                let source = object(object(meta["payload"])["source"])
                conversation.isSubagent = source.keys.contains { $0.lowercased().replacingOccurrences(of: "_", with: "").contains("subagent") }
                if conversation.isSubagent { return true }
            }
        }
        if reset && size > maximum {
            conversation.offset = size - maximum
            conversation.skipPartial = true
        }
        do {
            try handle.seek(toOffset: conversation.offset)
            let bytes = try handle.read(upToCount: Int(min(maximum, size - conversation.offset))) ?? Data()
            conversation.offset += UInt64(bytes.count)
            conversation.modified = mod
            conversation.pending.append(bytes)
        } catch { return false }

        var lines = conversation.pending.split(separator: 10, omittingEmptySubsequences: false)
        conversation.pending = Data(lines.popLast() ?? Data.SubSequence())
        if conversation.skipPartial && !lines.isEmpty {
            lines.removeFirst()
            conversation.skipPartial = false
        }
        if conversation.pending.count > Int(maximum) {
            conversation.skipPartial = true
            conversation.pending.removeAll()
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions.insert(.withFractionalSeconds)
        for line in lines {
            guard let record = decodeObject(Data(line)),
                  record["type"] as? String == "event_msg" else { continue }
            let stamp = (record["timestamp"] as? String).flatMap(iso.date(from:)) ?? mod
            receive(object(record["payload"]), at: min(stamp, now), live: live && !reset, conversation: &conversation)
        }
        return true
    }

    private func receive(_ event: JSON, at: Date, live: Bool, conversation: inout Conversation) {
        guard let kind = event["type"] as? String else { return }
        let id = event["turn_id"] as? String
        switch kind {
        case "task_started", "turn_started":
            if let id, id == conversation.activeTurn { return }
            conversation.activeTurn = id ?? "running"
            conversation.baseline = conversation.total
            conversation.turnUsage = conversation.total == nil ? nil : 0
            if live { start += 1 }
        case "task_complete", "turn_complete", "turn_aborted":
            guard let active = conversation.activeTurn, id == nil || active == "running" || active == id else { return }
            conversation.activeTurn = nil
            if live {
                endedAs = kind == "turn_aborted" ? "interrupted" : "completed"
                if event["status"] as? String == "failed" {
                    endedAs = "error"
                    errorCount += 1
                }
                end += 1
            }
        case "error":
            guard live else { return }
            errorCount += 1
        case "request_user_input", "approval_request":
            if live { inputCount += 1; inputScene = "question" }
        case "user_input_answered", "approval_response":
            if live { inputCount += 1; inputScene = "answer" }
        case "agent_message":
            conversation.speakingUntil = at.addingTimeInterval(2)
        case "item_completed":
            let item = object(event["item"])
            switch item["type"] as? String {
            case "AgentMessage", "agentMessage":
                conversation.speakingUntil = at.addingTimeInterval(2)
            case "CommandExecution", "commandExecution", "FileChange", "fileChange", "McpToolCall", "mcpToolCall":
                guard live else { break }
                let status = (item["status"] as? String)?.lowercased() ?? ""
                if status == "failed" || (item["exit_code"] as? Int ?? 0) != 0 {
                    failedTools += 1
                } else if status == "completed" {
                    completedTools += 1
                }
            default:
                break
            }
        case "exec_command_end", "patch_apply_end", "mcp_tool_call_end":
            if live {
                let failed = event["success"] as? Bool == false || (event["exit_code"] as? Int ?? 0) != 0
                if failed { failedTools += 1 } else { completedTools += 1 }
            }
        case "token_count":
            let usage = object(event["info"])
            if let total = object(usage["total_token_usage"])["total_tokens"] as? Int, total >= 0 {
                if let baseline = conversation.baseline, total >= baseline {
                    conversation.turnUsage = total - baseline
                } else if conversation.activeTurn != nil && conversation.total == nil {
                    conversation.turnUsage = total
                    conversation.baseline = 0
                }
                conversation.total = total
            }
        default:
            return
        }
        conversation.activity = max(conversation.activity, at)
    }
}
