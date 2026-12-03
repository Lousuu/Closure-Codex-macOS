import Foundation

enum CodexQuota {
    static func executable() -> URL? {
        let paths = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
        ]
        return paths.first(where: FileManager.default.isExecutableFile(atPath:)).map { URL(fileURLWithPath: $0) }
    }

    static func query(home: URL, completion: @escaping (JSON?) -> Void) {
        let queue = DispatchQueue(label: "closure.codex-quota")
        queue.async {
            guard let executable = executable() else { completion(nil); return }
            let run = QuotaRequest(executable: executable, home: home, queue: queue, completion: completion)
            run.start()
        }
    }

    static func parse(_ result: JSON, now: Date = Date()) -> JSON? {
        let available = object(object(result["rateLimitsByLimitId"])["codex"])
        let limits = available.isEmpty ? object(result["rateLimits"]) : available
        guard !limits.isEmpty, (limits["limitId"] as? String ?? "codex") == "codex" else { return nil }
        let windows: [JSON] = ["primary", "secondary"].compactMap { key in
            let item = object(limits[key])
            guard let used = (item["usedPercent"] as? NSNumber)?.doubleValue, (0...100).contains(used),
                  let minutes = item["windowDurationMins"] as? Int, minutes > 0,
                  let reset = (item["resetsAt"] as? NSNumber)?.doubleValue, reset > now.timeIntervalSince1970 else { return nil }
            return ["minutes": minutes, "remaining": 100 - used, "resetsAt": reset * 1000]
        }
        var payload: JSON = ["quota": windows]
        let credits = object(limits["credits"])
        let balance = credits["balance"] as? String ?? ""
        if credits["unlimited"] as? Bool == true {
            payload["credits"] = ["unlimited": true, "balance": ""]
        } else if balance.count <= 25, let amount = Double(balance), amount.isFinite {
            payload["credits"] = ["unlimited": false, "balance": balance]
        }
        return payload
    }
}

private final class QuotaRequest {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue: DispatchQueue
    private var completion: ((JSON?) -> Void)?
    private var buffer = Data()
    private var timeout: DispatchWorkItem?

    init(executable: URL, home: URL, queue: DispatchQueue, completion: @escaping (JSON?) -> Void) {
        self.queue = queue
        self.completion = completion
        process.executableURL = executable
        process.arguments = ["app-server", "--listen", "stdio://"]
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = home.path
        environment.removeValue(forKey: "CODEX_THREAD_ID")
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start() {
        do { try process.run() } catch { finish(nil); return }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            self?.queue.async { [weak self] in self?.receive(bytes) }
        }
        let deadline = DispatchWorkItem { [self] in finish(nil) }
        timeout = deadline
        queue.asyncAfter(deadline: .now() + 12, execute: deadline)
        send(["id": 1, "method": "initialize", "params": [
            "clientInfo": ["name": "closure_companion_macos", "version": "0.1.0"]
        ]])
    }

    private func send(_ message: JSON) {
        do {
            let bytes = try JSONSerialization.data(withJSONObject: message)
            try input.fileHandleForWriting.write(contentsOf: bytes + Data([10]))
        } catch { finish(nil) }
    }

    private func receive(_ bytes: Data) {
        if bytes.isEmpty { finish(nil); return }
        buffer.append(bytes)
        while let newline = buffer.firstIndex(of: 10) {
            let parsed = decodeObject(Data(buffer[..<newline]))
            buffer.removeSubrange(...newline)
            switch parsed?["id"] as? Int {
            case 1:
                guard parsed?["result"] != nil else { finish(nil); return }
                send(["method": "initialized"])
                send(["id": 2, "method": "account/rateLimits/read", "params": ["excludeResetCreditDetails": true]])
            case 2:
                finish(CodexQuota.parse(object(parsed?["result"])))
                return
            default: break
            }
        }
        if buffer.count > 1024 * 1024 { finish(nil) }
    }

    private func finish(_ result: JSON?) {
        guard let respond = completion else { return }
        completion = nil
        timeout?.cancel()
        timeout = nil
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        respond(result)
    }
}
