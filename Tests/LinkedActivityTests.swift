import Foundation

@main
enum LinkedActivityTests {
    static func main() {
        let mixer = LinkedActivity()
        let now = Date()
        func read(_ agent: ExternalAgent, renderer: String, conversations: [JSON]) -> ExternalAgentReading {
            ExternalAgentReading(agent: agent, snapshot: [
                "status": "connected", "renderer": renderer, "conversations": conversations,
                "account": ["accountStatus": "ready", "quota": [["minutes": 300, "remaining": 90]]],
            ])
        }
        func session(_ active: Bool, start: Int, end: Int) -> JSON {
            ["id": "same-id", "lastActivityAt": now.timeIntervalSince1970 * 1000,
             "work": ["mode": active ? "thinking" : "idle", "active": active],
             "turnStartSeq": start, "turnEnd": ["seq": end, "kind": "completed"],
             "closureCompanion": ["tokenUsage": ["turn": 45, "total": 300]]]
        }
        let dsh = read(.dsh, renderer: "dsh-a", conversations: [])
        let antigravity = read(.antigravity, renderer: "agy-a", conversations: [session(false, start: 2, end: 2)])
        let baseline = mixer.snapshot(codex: nil, external: [dsh, antigravity], now: now)
        precondition(baseline["turnStartSeq"] as? Int == 0)
        let dshWorking = read(.dsh, renderer: "dsh-a", conversations: [session(true, start: 1, end: 0)])
        let working = mixer.snapshot(codex: nil, external: [dshWorking, antigravity], now: now)
        precondition(working["turnStartSeq"] as? Int == 1)
        precondition(object(working["closureCompanion"])["focusKey"] as? String == "dsh:same-id")
        precondition((object(working["closureCompanion"])["accounts"] as? [JSON])?.count == 2)
        let finished = read(.dsh, renderer: "dsh-a", conversations: [session(false, start: 1, end: 1)])
        let done = mixer.snapshot(codex: nil, external: [finished], now: now)
        precondition(object(done["turnEnd"])["seq"] as? Int == 1)
        let restarted = read(.dsh, renderer: "dsh-b", conversations: [session(false, start: 4, end: 4)])
        let reset = mixer.snapshot(codex: nil, external: [restarted], now: now)
        precondition(object(reset["turnEnd"])["seq"] as? Int == 1)
        print("External task merging checks passed")
    }
}
