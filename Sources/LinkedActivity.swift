import Foundation

final class LinkedActivity {
    private struct Signal {
        let name: String
        let field: String?

        func value(_ state: JSON) -> Int {
            if let field { return object(state[name])[field] as? Int ?? 0 }
            return state[name] as? Int ?? 0
        }
    }

    private let signals = [
        Signal(name: "turnStartSeq", field: nil),
        Signal(name: "turnEnd", field: "seq"),
        Signal(name: "tools", field: "ok"),
        Signal(name: "tools", field: "fail"),
        Signal(name: "errors", field: "count"),
        Signal(name: "userInput", field: "seq"),
    ]
    private var counts: [String: [Int]] = [:]
    private var sources = Set<String>()
    private var totals = [0, 0, 0, 0, 0, 0]
    private var lastEnd: JSON = ["kind": "completed"]
    private var lastError: JSON = [:]
    private var lastInput: JSON = [:]
    private struct Candidate {
        let key: String
        let focus: String
        let source: String
        let date: Double
        let state: JSON
        let account: JSON
        var active: Bool { object(state["work"])["active"] as? Bool == true }
    }

    func snapshot(codex: JSON?, external: [ExternalAgentReading], now: Date = Date()) -> JSON {
        var accounts: [JSON] = []
        var candidates: [Candidate] = []
        var presentSources = Set<String>()
        var next: [String: [Int]] = [:]
        let time = now.timeIntervalSince1970 * 1000
        if let codex {
            presentSources.insert("codex")
            next["codex"] = signals.map { $0.value(codex) }
            let companion = object(codex["closureCompanion"])
            let account = (companion["accounts"] as? [JSON])?.first ?? [:]
            if !account.isEmpty { accounts.append(account) }
            if let id = companion["focusKey"] as? String {
                candidates.append(Candidate(key: "codex", focus: "codex:" + id, source: "codex",
                    date: codex["lastActivityAt"] as? Double ?? 0, state: codex, account: account))
            }
        }
        for reading in external where reading.connected {
            let id = reading.agent.rawValue
            var account = object(reading.snapshot["account"])
            account["host"] = id
            account["name"] = reading.agent.title
            account["connected"] = true
            accounts.append(account)
            let generation = reading.snapshot["renderer"] as? String ?? reading.snapshot["instance"] as? String ?? ""
            let source = id + ":" + generation
            presentSources.insert(source)
            let sessions = reading.snapshot["conversations"] as? [JSON] ?? []
            for session in sessions {
                guard let key = session["id"] as? String, let at = session["lastActivityAt"] as? Double,
                      at > 0, at <= time + 5000 else { continue }
                candidates.append(Candidate(key: source + ":" + key,
                    focus: id + ":" + key, source: source, date: at, state: session, account: account))
            }
        }

        let chosen = candidates.filter { $0.active || time - $0.date < 1_800_000 }.max {
            if $0.active != $1.active { return !$0.active && $1.active }
            return ($0.date, $0.key) < ($1.date, $1.key)
        }
        for candidate in candidates {
            let current = signals.map { $0.value(candidate.state) }
            next[candidate.key] = current
            guard candidate.key == chosen?.key else { continue }
            let baseline = sources.contains(candidate.source) ? [0, 0, 0, 0, 0, 0] : current
            let delta = zip(current, counts[candidate.key] ?? baseline).map { max(0, $0 - $1) }
            for index in totals.indices { totals[index] += delta[index] }
            if delta[1] > 0 { lastEnd = object(candidate.state["turnEnd"]) }
            if delta[4] > 0 { lastError = object(candidate.state["errors"]) }
            if delta[5] > 0 { lastInput = object(candidate.state["userInput"]) }
        }
        counts = next
        sources = presentSources

        var companion = chosen?.account ?? accounts.first ?? [:]
        companion.removeValue(forKey: "focusKey")
        companion.removeValue(forKey: "tokenUsage")
        companion["quota"] = companion["quota"] ?? []
        companion["focusKey"] = chosen?.focus
        companion["accounts"] = accounts
        companion["following"] = !accounts.isEmpty
        if let chosen {
            companion["tokenUsage"] = object(chosen.state["closureCompanion"])["tokenUsage"]
        }
        var end = lastEnd
        end["seq"] = totals[1]
        if end["kind"] as? String == "error" { end["errorSeq"] = totals[4] }
        var error = lastError
        error["count"] = totals[4]
        var input = lastInput
        input["seq"] = totals[5]
        return [
            "closureCompanion": companion, "work": chosen?.state["work"] ?? ["mode": "idle", "active": false],
            "turnStartSeq": totals[0], "turnEnd": end, "tools": ["ok": totals[2], "fail": totals[3]],
            "errors": error, "userInput": input,
        ]
    }
}
