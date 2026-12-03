import AppKit
import OSLog

final class CompanionLaunchMonitor {
    private let targetID: String
    private let companionID: String
    private let companionURL: URL
    private let workspace = NSWorkspace.shared
    private let logger = Logger(subsystem: "org.closurecodex.companion.codex-launcher", category: "launch")
    private var observer: NSObjectProtocol?
    private var opening = false

    init(targetID: String, companionID: String, companionURL: URL) {
        self.targetID = targetID
        self.companionID = companionID
        self.companionURL = companionURL
    }

    func start() {
        observer = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self,
                  let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  application.bundleIdentifier == self.targetID else { return }
            self.launchCompanion()
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: targetID).isEmpty {
            launchCompanion()
        }
    }

    private func launchCompanion() {
        guard !opening, NSRunningApplication.runningApplications(withBundleIdentifier: companionID).isEmpty else { return }
        let url: URL
        if Bundle(url: companionURL)?.bundleIdentifier == companionID {
            url = companionURL
        } else if let installed = workspace.urlForApplication(withBundleIdentifier: companionID) {
            url = installed
        } else {
            logger.error("Companion application not found")
            return
        }

        opening = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = false
        workspace.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.opening = false
                if let error {
                    self.logger.error("Failed to open companion: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 4, arguments[1] != arguments[2], arguments[3].hasPrefix("/") else { exit(EX_USAGE) }
let monitor = CompanionLaunchMonitor(targetID: arguments[1], companionID: arguments[2],
                                     companionURL: URL(fileURLWithPath: arguments[3], isDirectory: true))
monitor.start()
RunLoop.main.run()
