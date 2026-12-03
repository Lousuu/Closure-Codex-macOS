import AppKit
import ServiceManagement
import WebKit

final class PetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class PetWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class Companion: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private static let agents = [
        "codex": ["com.openai.codex", "/Applications/ChatGPT.app"],
        "dsh": ["com.deepseek.dsh", "/Applications/DeepSeek Harness.app"],
        "antigravity": ["com.google.antigravity", "/Applications/Antigravity.app"],
        "workbuddy": ["", "/Applications/WorkBuddy.app"],
    ]
    private let args = Set(CommandLine.arguments.dropFirst())
    private let defaults = UserDefaults.standard
    private let monitorQueue = DispatchQueue(label: "closure.activity")
    private var nativeSettings: [String: Bool] = [:]
    private var webSettings: [String: String] = [:]
    private var panel: PetPanel?
    private var web: WKWebView?
    private var statusItem: NSStatusItem?
    private var cursorTimer: Timer?
    private var activityTimer: Timer?
    private var ready = false
    private var hidden = false
    private var pointerWaiting = false
    private var previousPointer: NSPoint?
    private var lastPointerRead = Date.distantPast
    private var lastState: JSON = [:]
    private var account: JSON?
    private var nextQuota = Date.distantPast
    private var quotaRunning = false
    private var smokeFinished = false
    private var forceRevealUntil = Date.distantPast
    private let home: URL
    private let activity: CodexActivity
    private let externalAgents = ExternalAgents()
    private let linkedActivity = LinkedActivity()

    override init() {
        let base = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        home = base.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        activity = CodexActivity(home: home)
        super.init()
    }

    private var smoke: Bool { args.contains("--smoke") || args.contains("--smoke-canvas") || args.contains("--smoke-live") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if args.contains("--probe-quota") || args.contains("--probe-activity") {
            runProbe()
            return
        }
        nativeSettings = smoke ? [:] : defaults.dictionary(forKey: "runtime") as? [String: Bool] ?? [:]
        webSettings = smoke ? [:] : defaults.dictionary(forKey: "web") as? [String: String] ?? [:]
        if nativeSettings["codexLinked"] == nil { nativeSettings["codexLinked"] = true }
        if nativeSettings["showOutsideCodex"] == nil { nativeSettings["showOutsideCodex"] = true }
        if smoke { nativeSettings["codexLinked"] = args.contains("--smoke-live") }

        guard let resources = Bundle.main.resourceURL else { fail("找不到桌宠资源。"); return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.setURLSchemeHandler(PetAssets(root: resources.appendingPathComponent("Web")), forURLScheme: PetAssets.scheme)
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "closure")
        let web = PetWebView(frame: .zero, configuration: configuration)
        self.web = web
        web.navigationDelegate = self
        web.underPageBackgroundColor = .clear
        web.setValue(false, forKey: "drawsBackground")
        let panel = PetPanel(contentRect: NSScreen.main?.visibleFrame ?? .zero,
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.panel = panel
        panel.contentView = web
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false

        makeMenu()
        loadPage()
        activityTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshActivity()
            self?.updateVisibility()
        }
        refreshActivity()
        let cursor = Timer(timeInterval: 1.0 / 40, repeats: true) { [weak self] _ in self?.samplePointer() }
        RunLoop.main.add(cursor, forMode: .common)
        cursorTimer = cursor
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontAppChanged),
                                                         name: NSWorkspace.didActivateApplicationNotification, object: nil)
        if smoke {
            DispatchQueue.main.asyncAfter(deadline: .now() + 16) { [weak self] in
                if self?.smokeFinished == false { self?.fail("桌宠启动或网页验证超时。") }
            }
        }
    }

    private func loadPage() {
        guard let web, let json = try? JSONSerialization.data(withJSONObject: webSettings),
              let value = String(data: json, encoding: .utf8) else { return }
        let scripts = web.configuration.userContentController
        scripts.removeAllUserScripts()
        scripts.addUserScript(WKUserScript(source: "window.closureStorage = " + value,
                                          injectionTime: .atDocumentStart, forMainFrameOnly: true))
        var page = URLComponents()
        page.scheme = PetAssets.scheme
        page.host = PetAssets.host
        page.path = "/index.html"
        page.queryItems = [
            URLQueryItem(name: "codexLinked", value: !enabledLinks.isEmpty ? "true" : "false"),
            URLQueryItem(name: "canvas", value: args.contains("--smoke-canvas") ? "1" : "0"),
        ]
        web.load(URLRequest(url: page.url!))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let local = url?.scheme == PetAssets.scheme && url?.host == PetAssets.host && url?.path == "/index.html"
        decisionHandler(local ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if (error as NSError).code != NSURLErrorCancelled { fail("无法载入桌宠页面。") }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == PetAssets.scheme,
              message.frameInfo.request.url?.host == PetAssets.host,
              let body = message.body as? JSON, let action = body["action"] as? String else {
            replyHandler(nil, "无效请求"); return
        }
        switch action {
        case "ready":
            if body["phase"] as? String == "failed" {
                fail(body["error"] as? String ?? "桌宠启动失败。")
            } else {
                ready = true
                previousPointer = nil
                updateVisibility()
                if smoke { self.runWebSmoke() }
            }
            replyHandler(true, nil)
        case "reload":
            replyHandler(true, nil)
            DispatchQueue.main.async { [weak self] in self?.loadPage() }
        case "storage":
            guard let key = body["key"] as? String, key.hasPrefix("dshcl-"), key.count < 100 else {
                replyHandler(nil, "无效设置"); return
            }
            let value = body["value"] as? String
            guard (value?.utf8.count ?? 0) < 131_072 else { replyHandler(nil, "设置过长"); return }
            webSettings[key] = value
            if !smoke { defaults.set(webSettings, forKey: "web") }
            replyHandler(true, nil)
        case "state":
            replyHandler(lastState, nil)
        case "settings":
            replyHandler(runtime(), nil)
        case "set":
            guard let key = body["key"] as? String, let enabled = body["enabled"] as? Bool else {
                replyHandler(nil, "无效设置"); return
            }
            replyHandler(set(key, enabled), nil)
        case "launch":
            guard let agent = body["agent"] as? String else { replyHandler(nil, "无效客户端"); return }
            launch(agent) { replyHandler($0, nil) }
        case "quit":
            replyHandler(true, nil)
            NSApp.terminate(nil)
        default:
            replyHandler(nil, "未知请求")
        }
    }

    private func runtime(error: String? = nil) -> JSON {
        var value = nativeSettings as JSON
        value["startAtLogin"] = SMAppService.mainApp.status == .enabled
        var integrations: [String: JSON] = [:]
        for (name, _) in Self.agents {
            if let agent = ExternalAgent(rawValue: name) {
                integrations[name] = ["status": externalAgents.status(agent,
                    enabled: nativeSettings[agent.setting] == true, available: agentURL(name) != nil)]
                continue
            }
            integrations[name] = ["status": name == "codex"
                                  ? (codexIsOpen || account != nil ? "connected" : "waiting")
                                  : (agentURL(name) == nil ? "unavailable" : "launchOnly")]
        }
        value["integrations"] = integrations
        value["ok"] = error == nil
        value["error"] = error
        value["startupError"] = error ?? ""
        return value
    }

    private func set(_ key: String, _ enabled: Bool) -> JSON {
        if key == "startAtLogin" {
            do {
                if enabled && SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                if !enabled && SMAppService.mainApp.status != .notRegistered { try SMAppService.mainApp.unregister() }
                if enabled && SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                    return runtime(error: "请在系统设置的登录项中允许可露希尔桌宠。")
                }
            } catch { return runtime(error: "登录项设置失败。请将桌宠移到「应用程序」后再试。") }
            return runtime()
        }
        let isExternal = ExternalAgent.allCases.contains(where: { $0.setting == key })
        guard ["codexLinked", "showOutsideCodex"].contains(key) || isExternal else { return runtime(error: "此设置尚未适配 macOS。") }
        nativeSettings[key] = enabled
        if !smoke { defaults.set(nativeSettings, forKey: "runtime") }
        if key == "codexLinked" {
            if !enabled { account = nil; lastState = [:] }
            nextQuota = .distantPast
        }
        if key == "codexLinked" || isExternal { refreshActivity() }
        updateVisibility()
        return runtime()
    }

    private var codexIsOpen: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty
    }

    private func agentURL(_ agent: String) -> URL? {
        guard let spec = Self.agents[agent] else { return nil }
        if !spec[0].isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spec[0]) { return url }
        return FileManager.default.fileExists(atPath: spec[1]) ? URL(fileURLWithPath: spec[1]) : nil
    }

    private func launch(_ agent: String, completion: @escaping (JSON) -> Void) {
        guard let app = agentURL(agent) else { completion(runtime(error: "没有找到该客户端。")); return }
        if let linked = ExternalAgent(rawValue: agent) {
            if let error = externalAgents.open(linked, at: app) {
                completion(runtime(error: error))
            } else {
                completion(set(linked.setting, true))
            }
            return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: .init()) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let owner = self else { return }
                if error != nil { completion(owner.runtime(error: "无法启动客户端。")); return }
                completion(agent == "codex" ? owner.set("codexLinked", true) : owner.runtime())
            }
        }
    }

    private var enabledLinks: Set<String> {
        Set((["codexLinked"] + ExternalAgent.allCases.map(\.setting)).filter { nativeSettings[$0] == true })
    }

    private func refreshActivity() {
        let enabled = enabledLinks
        let external = externalAgents.collect(Set(ExternalAgent.allCases.filter { enabled.contains($0.setting) }))
        let followCodex = enabled.contains("codexLinked")
        let linked = codexIsOpen
        let quota = account
        monitorQueue.async { [weak self] in
            guard let self else { return }
            let codex = followCodex ? activity.snapshot(account: quota, clientOpen: linked) : nil
            let snapshot = linkedActivity.snapshot(codex: codex, external: external)
            DispatchQueue.main.async { [weak self] in
                if self?.enabledLinks == enabled { self?.lastState = snapshot }
            }
        }
        guard followCodex else { return }
        guard !quotaRunning, Date() >= nextQuota else { return }
        quotaRunning = true
        nextQuota = Date().addingTimeInterval(60)
        CodexQuota.query(home: home) { [weak self] result in
            DispatchQueue.main.async {
                self?.quotaRunning = false
                if self?.nativeSettings["codexLinked"] == true { self?.account = result }
            }
        }
    }

    private func makeMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        item.button?.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "可露希尔桌宠")
        let menu = NSMenu()
        menu.addItem(withTitle: "显示桌宠", action: #selector(reveal), keyEquivalent: "")
        menu.addItem(withTitle: "桌宠设置", action: #selector(openSettings), keyEquivalent: "")
        menu.addItem(withTitle: "查看额度和 Token", action: #selector(showQuota), keyEquivalent: "")
        menu.addItem(withTitle: "隐藏桌宠", action: #selector(hidePet), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "复制 Codex 深色配色", action: #selector(copyPalette), keyEquivalent: "")
        menu.addItem(withTitle: "退出桌宠", action: #selector(quit), keyEquivalent: "q")
        for entry in menu.items where !entry.isSeparatorItem { entry.target = self }
        item.menu = menu
    }

    @objc private func reveal() {
        hidden = false
        forceRevealUntil = Date().addingTimeInterval(12)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            panel?.setFrame(screen.visibleFrame, display: true)
        }
        updateVisibility()
    }

    @objc private func openSettings() {
        reveal()
        web?.evaluateJavaScript("window.__dshClosurePet?.openPanel()")
    }

    @objc private func showQuota() {
        reveal()
        web?.evaluateJavaScript("window.__dshClosurePet?.showQuota()")
    }

    @objc private func hidePet() { hidden = true; updateVisibility() }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func copyPalette() {
        guard let url = Bundle.main.url(forResource: "closure-dark", withExtension: "txt"),
              let palette = try? String(contentsOf: url, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(palette, forType: .string)
    }

    @objc private func frontAppChanged() {
        forceRevealUntil = .distantPast
        updateVisibility()
    }

    @objc private func screenChanged() {
        let screen = panel?.screen ?? NSScreen.main
        if let screen { panel?.setFrame(screen.visibleFrame, display: true) }
        previousPointer = nil
    }

    private func updateVisibility() {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let externalInFront = ExternalAgent.allCases.contains {
            $0.bundleID == front && nativeSettings[$0.setting] == true
        }
        let show = ready && !hidden && (nativeSettings["showOutsideCodex"] == true ||
                                       front == "com.openai.codex" || externalInFront || Date() < forceRevealUntil)
        if show && panel?.isVisible != true { panel?.orderFrontRegardless() }
        if !show && panel?.isVisible == true { panel?.orderOut(nil) }
    }

    private func samplePointer() {
        guard let panel, panel.isVisible, let web, !pointerWaiting else { return }
        let p = NSEvent.mouseLocation
        guard p != previousPointer || Date().timeIntervalSince(lastPointerRead) > 0.16 else { return }
        previousPointer = p
        lastPointerRead = Date()
        let f = panel.frame
        pointerWaiting = true
        let x = p.x - f.minX
        let y = f.maxY - p.y
        web.evaluateJavaScript("window.closureCursor?.(\(x),\(y))") { [weak self] value, _ in
            guard let self else { return }
            pointerWaiting = false
            let ignores = !(value as? Bool ?? false)
            if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
        }
    }

    private func runProbe() {
        if args.contains("--probe-activity") {
            let state = activity.snapshot(account: nil, clientOpen: codexIsOpen)
            let usage = object(object(state["closureCompanion"])["tokenUsage"])
            print("activity: active=\(object(state["work"])["active"] as? Bool ?? false) turn=\(usage["turn"] != nil) total=\(usage["total"] != nil)")
            exit(0)
        }
        CodexQuota.query(home: home) { quota in
            let windows = (quota?["quota"] as? [JSON] ?? []).compactMap { $0["minutes"] as? Int }
            print("quota: windows=\(windows) credits=\(quota?["credits"] != nil)")
            exit(windows.isEmpty ? 1 : 0)
        }
    }

    private func runWebSmoke() {
        guard let web else { return }
        let liveCheck = args.contains("--smoke-live") ? """
        const cutoff = Date.now() + 13000;
        while (Date.now() < cutoff) {
          const state = await window.closureCompanion.getLinkedState();
          const companion = state.closureCompanion;
          if (companion?.quota?.length && Number.isSafeInteger(companion.tokenUsage?.total)) break;
          await new Promise(resolve => setTimeout(resolve, 200));
        }
        const live = (await window.closureCompanion.getLinkedState()).closureCompanion;
        if (!live?.quota?.length || !Number.isSafeInteger(live?.tokenUsage?.total)) throw Error('Live Codex data is unavailable');
        """ : ""
        let check = liveCheck + "\n" + """
        await new Promise(resolve => setTimeout(resolve, 300));
        if (window.__dshClosurePet.phase !== 'running') throw Error('renderer');
        const p = window.__dshClosurePet;
        if (p.animations.length < 4 || !p.position) throw Error('animation');
        let hit = null;
        const rect = document.getElementById('dsh-closure-pet').getBoundingClientRect();
        for (let y=rect.top; y<rect.bottom && !hit; y+=5)
          for (let x=rect.left; x<rect.right && !hit; x+=5)
            if (p.hitTest(x,y)) hit = {x,y};
        if (!hit) throw Error('No hit point ' + JSON.stringify({rect:rect.toJSON(), size:[innerWidth, innerHeight], mask:p.debug.hitMask, renderer:p.debug.mode}));
        if (window.closureCursor(hit.x, hit.y) !== true) throw Error('Host did not accept hit ' + JSON.stringify({hit, size:[innerWidth, innerHeight]}));
        if (window.closureCursor(-1, -1) !== false) throw Error('Host did not restore click-through');
        const canvas = document.querySelector('#dsh-closure-pet canvas');
        canvas.dispatchEvent(new MouseEvent('contextmenu', {bubbles:true,cancelable:true,
          button:2,clientX:hit.x,clientY:hit.y}));
        const menu = document.getElementById('dsh-closure-pet-settings');
        if (menu?.style.display !== 'block') throw Error('context menu');
        p.closePanel();
        p.applyState({work:{active:false,mode:'idle'}, closureCompanion:{
          tokenUsage:{turn:0,total:4500}, accounts:[{host:'codex',name:'Codex',
            connected:true,quota:[{minutes:300,remaining:76.5}],credits:{balance:'42'}}]
        }});
        canvas.dispatchEvent(new PointerEvent('pointerdown',
          {bubbles:true,cancelable:true,button:1,clientX:hit.x,clientY:hit.y}));
        const quota = document.getElementById('dsh-closure-pet-bubble')?.textContent.replace(/\\s+/g,'') ?? '';
        if (!quota.includes('76.5%') || !quota.includes('4,500Token')) throw Error('Middle button quota bubble');
        const oldX = p.position.x;
        const pointer = (name, x, y) => canvas.dispatchEvent(new PointerEvent(name,
          {bubbles:true, cancelable:true, button:0, pointerId:1, clientX:x, clientY:y}));
        pointer('pointerdown', hit.x, hit.y);
        pointer('pointermove', hit.x - 44, hit.y);
        if (p.position.x > oldX - 40) throw Error('Drag did not move the pet');
        pointer('pointerup', hit.x - 44, hit.y);
        if (document.documentElement.classList.contains('dshcl-dragging')) throw Error('Drag lock was not released');
        await new Promise(resolve => setTimeout(resolve, 290));
        p.hideBubble();
        p.openPanel();
        const slider = name => menu.querySelector(`input[aria-label="${name}"]`);
        const resize = (input, value) => {
          input.value = String(value);
          input.dispatchEvent(new Event('input', { bubbles: true }));
        };
        const bubble = document.getElementById('dsh-closure-pet-bubble');
        const bubbleText = bubble.querySelector('div');
        resize(slider('基础字号'), 24);
        resize(slider('气泡大小'), 0.75);
        const smallBubble = {width:parseInt(bubble.style.width), height:parseInt(bubble.style.height)};
        if (bubbleText.textContent !== '气泡预览' || bubbleText.style.fontSize !== '18px') throw Error('Small bubble preview');
        resize(slider('气泡大小'), 1.25);
        if (bubbleText.style.fontSize !== '30px' || parseInt(bubble.style.width) <= smallBubble.width ||
            parseInt(bubble.style.height) <= smallBubble.height) throw Error('Bubble geometry did not scale with the text');
        const coordinates = () => {
          const bounds = document.getElementById('dsh-closure-pet').getBoundingClientRect();
          return {x:bounds.left + bounds.width / 2, y:bounds.bottom, width:bounds.width};
        };
        const savedFeet = coordinates();
        const sameFeet = () => {
          const point = coordinates();
          return Math.abs(savedFeet.x - point.x) <= 1 && Math.abs(savedFeet.y - point.y) <= 1;
        };
        resize(slider('立绘大小'), 0.75);
        if (!sameFeet() || coordinates().width >= savedFeet.width) throw Error('Pet moved while shrinking');
        const { createLayout } = await import('/dsh-closure/assets/src/ui/layout.js');
        const restoredPet = {};
        createLayout({host:canvas.parentElement, canvas, settings:p.settings, pet:restoredPet}).placeFromStorage();
        if (restoredPet.pos.x !== Math.round(p.position.x) || restoredPet.pos.y !== Math.round(p.position.y)) {
          throw Error('Pet coordinates changed when restored');
        }
        resize(slider('立绘大小'), 1.5);
        const largePet = canvas.getBoundingClientRect();
        if (largePet.right > innerWidth + 1 || largePet.top < -1) throw Error('Scaled pet is off screen');
        resize(slider('立绘大小'), 1);
        if (!sameFeet()) throw Error('Pet did not return to its original coordinates');
        const saved = JSON.parse(localStorage.getItem('dshcl-pos'));
        if (saved.x !== Math.round(p.position.x) || saved.y !== Math.round(p.position.y)) throw Error('Scaled coordinates were not saved');
        p.closePanel();
        p.hideBubble();
        const { createAudio } = await import('/dsh-closure/assets/src/audio.js');
        const audio = createAudio(() => ({voice: true, voiceVolume: 0, voiceLanguage: 'zh'}));
        if (!await audio.playVoice('a34') || !audio.getVoiceState()) throw Error('voice playback');
        audio.stopVoice();
        if (audio.getVoiceState()) throw Error('voice stop');
        return {animations:p.animations.length, renderer:p.debug.mode, pointer:true, menu:true, quotaBubble:true, drag:true, voice:true,
                bubbleScaling:true, resizeAnchor:true};
        """
        Task { @MainActor in
            do {
                let value = try await web.callAsyncJavaScript(check, arguments: [:], in: nil, contentWorld: .page)
                smokeFinished = true
                print("Web smoke passed: \(String(describing: value))")
                exit(0)
            } catch {
                fail("网页验证失败：\(error.localizedDescription) \((error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? "")")
            }
        }
    }

    private func fail(_ message: String) {
        if smoke {
            smokeFinished = true
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = Companion()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
