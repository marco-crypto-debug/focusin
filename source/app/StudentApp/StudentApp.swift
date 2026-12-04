import AppKit
import SwiftUI

@main
struct StudentApp: App {
    @StateObject private var listener = CommandListener()
    @NSApplicationDelegateAdaptor(StudentAppDelegate.self) private var appDelegate

    init() {
        // Pro License：啟動時檢查到期（每月 1 號自動停用）+ 每 6 小時重查
        LicenseManager.shared.checkExpiry()
        LicenseManager.shared.startAutoCheck()
    }

    var body: some Scene {
        WindowGroup {
            StatusView()
                .environmentObject(listener)
                .frame(minWidth: 860, minHeight: 580)
                .onAppear {
                    appDelegate.attach(listener: listener, appState: FocusInAppState.shared)
                }
        }
    }
}

/// 學生端 App Delegate：Menu Bar（control bar）常駐圖示 + 退出保護（穩定版）。
@MainActor
final class StudentAppDelegate: NSObject, NSApplicationDelegate {
    private var listener: CommandListener?
    private var appState: FocusInAppState?
    private var didInstallPowerOffObserver = false

    func attach(listener: CommandListener, appState: FocusInAppState) {
        self.listener = listener
        self.appState = appState
        installMenuBar()
        installPowerOffObserver()
    }

    /// 在 App 啟動時就安裝電源事件觀察者（不依賴主視窗是否曾出現），
    /// 確保「系統關機 / 重新啟動」永遠能繞過退出密碼。
    func applicationDidFinishLaunching(_ notification: Notification) {
        installPowerOffObserver()
        // 若上次結束前處於鎖定狀態（例如長按電源鍵重啟），開機後自動恢復 Kiosk。
        KioskModeController.shared.restoreLockIfNeeded()
    }

    private func installPowerOffObserver() {
        guard !didInstallPowerOffObserver else { return }
        didInstallPowerOffObserver = true
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { _ in
            QuitGuard.authorizeQuit()
        }
    }

    private func installMenuBar() {
        MenuBarManager.shared.install(icon: "desktopcomputer") { [weak self] in
            let menu = NSMenu()
            guard let self = self, let ls = self.listener else { return menu }

            let stateTitle: String
            if ls.isRelayMode {
                stateTitle = "● 中繼模式：上行 \(ls.hasUpstreamConnection ? "已連線" : "待命") · 下游 \(ls.relayDownstreamCount) 台"
            } else {
                stateTitle = ls.connectionCount > 0
                    ? "● \(ls.connectionCount) 位教師已連線"
                    : "○ 等待教師連線…"
            }
            let state = NSMenuItem(title: stateTitle, action: nil, keyEquivalent: "")
            state.isEnabled = false
            menu.addItem(state)

            let lock = NSMenuItem(title: ls.isLocked ? "屏幕已鎖定" : "屏幕未鎖定", action: nil, keyEquivalent: "")
            lock.isEnabled = false
            menu.addItem(lock)

            let relayToggle = NSMenuItem(
                title: ls.isRelayMode ? "關閉中繼節點模式" : "啟用中繼節點模式",
                action: #selector(self.mbToggleRelayMode),
                keyEquivalent: ""
            )
            relayToggle.target = self
            menu.addItem(relayToggle)
            menu.addItem(.separator())

            let w = NSMenuItem(title: "開啟主視窗", action: #selector(self.mbShowMainWindow), keyEquivalent: "o")
            w.target = self
            menu.addItem(w)
            let a = NSMenuItem(title: "進階設定", action: #selector(self.mbOpenAdvanced), keyEquivalent: ",")
            a.target = self
            menu.addItem(a)

            menu.addItem(.separator())

            let q = NSMenuItem(title: "退出 FocusIn", action: #selector(self.mbQuit), keyEquivalent: "q")
            q.target = self
            menu.addItem(q)
            return menu
        }
    }

    // MARK: - Menu Bar 動作

    @objc private func mbShowMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.canBecomeMain {
            w.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func mbOpenAdvanced() {
        appState?.tab = .advanced
        mbShowMainWindow()
    }

    @objc private func mbToggleRelayMode() {
        guard let ls = listener else { return }
        ls.setRelayMode(!ls.isRelayMode)
    }

    @objc private func mbQuit() {
        let allow = QuitGuard.shouldAllowQuit(
            appName: "FocusIn 學生端",
            hasConfigured: KioskConfig.hasAdminPassword,
            verifier: KioskConfig.verify,
            notConfiguredHint: "尚未設定管理員密碼。\n請先在「狀態視窗 → 進階設定 → 管理員密碼」設定，才能退出。"
        )
        if allow {
            QuitGuard.authorizeQuit()
            NSApp.terminate(nil)
        }
    }

    /// 退出保護：⌘Q / Dock / 選單一律需要管理員密碼。若為遠端或系統關機則允許直接退出。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if QuitGuard.isAuthorizedToQuit {
            return .terminateNow
        }
        let allow = QuitGuard.shouldAllowQuit(
            appName: "FocusIn 學生端",
            hasConfigured: KioskConfig.hasAdminPassword,
            verifier: KioskConfig.verify,
            notConfiguredHint: "尚未設定管理員密碼。\n請先在「狀態視窗 → 進階設定 → 管理員密碼」設定，才能退出。"
        )
        return allow ? .terminateNow : .terminateCancel
    }
}
