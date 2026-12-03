import AppKit

enum ExternalAgent: String, CaseIterable {
    case dsh, antigravity

    var title: String { self == .dsh ? "DSH" : "Antigravity" }
    var setting: String { rawValue + "Linked" }
    var bundleID: String { self == .dsh ? "com.deepseek.dsh" : "com.google.antigravity" }

    var running: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    }
}

struct ExternalAgentReading {
    let agent: ExternalAgent
    let snapshot: JSON
    var connected: Bool { snapshot["status"] as? String == "connected" }
}

final class ExternalAgents {
    private let manager = FileManager.default
    private let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Closure Companion/External Links", isDirectory: true)
    private var launching: [ExternalAgent: Date] = [:]
    private var leases: [ExternalAgent: Date] = [:]

    static func node() -> URL? {
        [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/primary-runtime/dependencies/node/bin/node",
        ]
            .first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }

    func open(_ agent: ExternalAgent, at url: URL) -> String? {
        if starting(agent) { return nil }
        if !agent.running.isEmpty {
            if owns(agent) {
                agent.running.first?.activate()
                return nil
            }
            return "请先在菜单栏退出 \(agent.title)（⌘Q），再从桌宠点「启动」。"
        }
        guard let node = Self.node() else { return "启动联动需要 Node.js，请安装 Node.js 22 或更新版本。" }
        guard let bundle = Bundle(url: url), bundle.bundleIdentifier == agent.bundleID,
              let executable = bundle.executableURL,
              let bridge = Bundle.main.url(forResource: "ExternalAgentBridge", withExtension: "cjs", subdirectory: "Links") else {
            return "缺少 \(agent.title) 联动组件，请重新构建桌宠。"
        }

        do {
            try prepareDirectory()
            try renew(agent)
            let process = Process()
            process.executableURL = node
            process.arguments = [bridge.path, agent.rawValue, executable.path, directory.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            launching[agent] = Date().addingTimeInterval(12)
            return nil
        } catch {
            return "无法启动 \(agent.title) 联动助手。"
        }
    }

    func collect(_ enabled: Set<ExternalAgent>, now: Date = Date()) -> [ExternalAgentReading] {
        for agent in ExternalAgent.allCases {
            if enabled.contains(agent) {
                if leases[agent].map({ now.timeIntervalSince($0) > 4 }) ?? true {
                    try? prepareDirectory()
                    try? renew(agent, now: now)
                }
            } else if leases.removeValue(forKey: agent) != nil {
                try? manager.removeItem(at: leaseURL(agent))
            }
        }
        return enabled.compactMap { agent in
            guard let value = snapshot(agent, now: now),
                  value["status"] as? String == "connected" else { return nil }
            return ExternalAgentReading(agent: agent, snapshot: value)
        }
    }

    func status(_ agent: ExternalAgent, enabled: Bool, available: Bool) -> String {
        guard available else { return "unavailable" }
        guard enabled else { return "disabled" }
        if owns(agent) {
            return snapshot(agent, now: Date())?["status"] as? String == "connected" ? "connected" : "waiting"
        }
        if starting(agent) { return "waiting" }
        if !agent.running.isEmpty { return "restartRequired" }
        return Self.node() == nil ? "nodeRequired" : "waiting"
    }

    private func starting(_ agent: ExternalAgent) -> Bool {
        if owns(agent) {
            launching.removeValue(forKey: agent)
            return false
        }
        return (launching[agent] ?? .distantPast) > Date()
    }

    private func owns(_ agent: ExternalAgent) -> Bool {
        snapshot(agent, now: Date()) != nil
    }

    private func snapshot(_ agent: ExternalAgent, now: Date) -> JSON? {
        let file = directory.appendingPathComponent(agent.rawValue + ".json")
        guard let meta = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              meta.isRegularFile == true, meta.isSymbolicLink != true,
              let size = meta.fileSize, (1...1_048_576).contains(size),
              let data = try? Data(contentsOf: file), let value = decodeObject(data),
              let updated = value["updatedAt"] as? Double,
              (-5...15).contains(now.timeIntervalSince1970 - updated / 1000),
              value["status"] as? String != "disconnected",
              let pid = value["pid"] as? Int32,
              agent.running.contains(where: { $0.processIdentifier == pid }) else { return nil }
        return value
    }

    private func prepareDirectory() throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
    }

    private func leaseURL(_ agent: ExternalAgent) -> URL {
        directory.appendingPathComponent(agent.rawValue + ".lease")
    }

    private func renew(_ agent: ExternalAgent, now: Date = Date()) throws {
        try Data().write(to: leaseURL(agent), options: .atomic)
        leases[agent] = now
    }
}
