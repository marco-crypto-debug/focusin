import AppKit
import QuartzCore
import SwiftUI

/// Kiosk 鎖屏與高清廣播畫面控制器：
/// - 全屏無邊框視窗覆蓋所有顯示器，層級高於選單列與 Dock
/// - 系統級停用快捷鍵（presentationOptions）+ 事件級攔截（CGEventTap）
/// - 緊急解鎖流程（本地管理員輸密碼，⌘⇧U 喚起）
/// - 原生 CoreAnimation GPU 圖層直推（`CALayer.contents = CGImage`），消除每幀 SwiftUI 視圖樹重算開銷
@MainActor
final class KioskModeController: ObservableObject {
    static let shared = KioskModeController()

    @Published var isLocked = false
    @Published var unlockRequested = false
    /// 是否目前已收到有效廣播畫面（僅在首幀到達與串流結束時切換，避免每幀觸發 SwiftUI 全量重繪）。
    @Published var hasBroadcastFrame = false
    /// 向下相容屬性（低頻保留首幀/清空狀態）。
    @Published var broadcastImage: NSImage?
    /// 目前是否正由 CGEventTap 攔截輸入（決定鎖屏是否提示輔助功能授權）。
    @Published var isInputBlocked = false
    /// 鎖屏上的瞬時提示訊息（如「密碼錯誤」「未設定密碼」）。
    @Published var unlockHint: String?

    var onLockStateChanged: ((Bool) -> Void)?
    var onLog: ((String) -> Void)?

    private var lockWindows: [NSWindow] = []
    private var relockTimer: Timer?
    private let interceptor = InputInterceptor.shared
    private var observers: [NSObjectProtocol] = []

    // MARK: - 零 SwiftUI 重繪之 GPU 圖層直推管線
    private(set) var latestCGImage: CGImage?
    private let videoLayers = NSHashTable<CALayer>.weakObjects()
    private nonisolated let frameDeliveryLock = NSLock()
    private nonisolated(unsafe) var pendingDecodedCGImage: CGImage?
    private nonisolated(unsafe) var pendingImageGeneration: UInt64 = 0
    private nonisolated(unsafe) var deliveryGeneration: UInt64 = 0
    private nonisolated(unsafe) var frameDeliveryScheduled = false

    private init() {
        interceptor.onEmergencyUnlockRequested = { [weak self] in
            Task { @MainActor in self?.beginUnlockFlow() }
        }
    }

    private func appendLog(_ text: String) {
        onLog?(text)
    }

    // MARK: - 鎖定 / 解鎖

    func enterKiosk() {
        guard !isLocked else { return }

        // 注意：刻意「不」加入 `.disableSessionTermination`。
        // 該選項會停用 Apple 選單的「關機 / 重新啟動 / 登出」，導致使用者無法正常關機。
        // 系統電源事件本身已由 `QuitGuard.isSystemPowerOffRequest()` 放行，不需要在此封鎖。
        NSApp.presentationOptions = [
            .hideDock, .hideMenuBar,
            .disableProcessSwitching,
            .disableForceQuit,
            .disableAppleMenu,
            .disableHideApplication
        ]
        NSApp.activate(ignoringOtherApps: true)

        guard interceptor.install() else {
            isInputBlocked = false
            NSApp.presentationOptions = []
            promptAccessibility()
            appendLog("鎖定失敗：需要輔助功能權限")
            return
        }
        isInputBlocked = true

        isLocked = true
        unlockRequested = false
        unlockHint = nil
        // 持久化鎖定狀態：即使學生長按電源鍵重啟，開機後仍會自動恢復鎖定。
        KioskConfig.isLockPersisted = true
        // 注意：保留正在進行中的 latestCGImage / hasBroadcastFrame，讓廣播中鎖屏瞬間無黑屏銜接！

        DisplayKeepAlive.shared.engage()

        showLockWindows()
        registerLockObservers()
        onLockStateChanged?(true)
    }

    func exitKiosk() {
        guard isLocked else { return }
        relockTimer?.invalidate()
        relockTimer = nil
        removeLockObservers()
        interceptor.uninstall()
        lockWindows.forEach { $0.orderOut(nil) }
        lockWindows.removeAll()
        NSApp.presentationOptions = []
        isLocked = false
        KioskConfig.isLockPersisted = false
        DisplayKeepAlive.shared.release()
        unlockRequested = false
        isInputBlocked = false
        unlockHint = nil
        onLockStateChanged?(false)
    }

    // MARK: - 開機後恢復鎖定

    /// App 啟動時呼叫：若上次結束前處於鎖定狀態（例如學生長按電源鍵重啟），
    /// 自動重新進入 Kiosk，避免「重開機」成為繞過課堂鎖定的後門。
    /// 延遲 1.2 秒讓視窗與權限狀態就緒；若輔助使用權限尚未授予，`enterKiosk` 會提示。
    func restoreLockIfNeeded() {
        guard KioskConfig.isLockPersisted, !isLocked else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, !self.isLocked else { return }
            self.appendLog("偵測到上次為鎖定狀態，自動恢復 Kiosk 鎖定")
            self.enterKiosk()
        }
    }

    // MARK: - 緊急解鎖（⌘⇧U）

    func requestEmergencyUnlock() {
        beginUnlockFlow()
    }

    private func beginUnlockFlow() {
        guard isLocked, !unlockRequested else { return }

        guard KioskConfig.hasAdminPassword else {
            flashHint("未設定本地管理員密碼，無法緊急解鎖；請由教師下發解鎖指令。")
            return
        }

        unlockRequested = true
        interceptor.uninstall()
        isInputBlocked = false
        flashHint("請輸入本地管理員密碼（60 秒內未輸入將自動重新鎖定）")

        relockTimer?.invalidate()
        relockTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.abortUnlock() }
        }
    }

    @discardableResult
    func submitUnlock(_ password: String) -> Bool {
        guard KioskConfig.verify(password) else {
            relockTimer?.invalidate()
            relockTimer = nil
            unlockRequested = false
            reinstallBlocking(after: 0)
            flashHint("密碼錯誤，已恢復鎖定（再次按 ⌘⇧U 重試）")
            return false
        }
        exitKiosk()
        return true
    }

    private func abortUnlock() {
        guard isLocked else { return }
        unlockRequested = false
        reinstallBlocking(after: 0)
        flashHint("已逾時，重新鎖定")
    }

    private func reinstallBlocking(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isLocked else { return }
            if !self.interceptor.install() {
                self.isInputBlocked = false
                self.promptAccessibility()
            } else {
                self.isInputBlocked = true
            }
        }
    }

    private func flashHint(_ text: String) {
        unlockHint = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.unlockHint == text else { return }
            self.unlockHint = nil
        }
    }

    private func promptAccessibility() {
        let alert = NSAlert()
        alert.messageText = "需要輔助功能權限"
        alert.informativeText = "學生端需要「輔助功能」權限才能在鎖定時屏蔽本機鍵盤與滑鼠輸入，緊急解鎖（⌘⇧U）也依賴該權限。請在系統設定中開啟後重新鎖定。"
        alert.addButton(withTitle: "打開系統設定")
        alert.addButton(withTitle: "稍後")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
            )
        }
    }

    // MARK: - 全屏鎖窗

    private func showLockWindows() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            lockWindows.forEach { $0.orderOut(nil) }
            lockWindows.removeAll()
            return
        }

        lockWindows.forEach { $0.orderOut(nil) }
        lockWindows.removeAll()

        lockWindows = screens.map { screen in
            let window = LockWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.isOpaque = true
            window.backgroundColor = .black
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: KioskLockView(controller: self))
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return window
        }

        NSApp.activate(ignoringOtherApps: true)
        for window in lockWindows {
            window.makeKey()
            window.orderFrontRegardless()
        }
    }

    // MARK: - 鎖定期間的自愈機制

    private func registerLockObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isLocked, !self.unlockRequested else { return }
                self.showLockWindows()
            }
        })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isLocked else { return }
                NSApp.activate(ignoringOtherApps: true)
                for window in self.lockWindows { window.orderFrontRegardless() }
                guard !self.unlockRequested else { return }
                if self.interceptor.isActive {
                    self.isInputBlocked = true
                } else if self.interceptor.install() {
                    self.isInputBlocked = true
                } else {
                    self.isInputBlocked = false
                    self.promptAccessibility()
                }
            }
        })
    }

    private func removeLockObservers() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    // MARK: - 高速 GPU 廣播畫面直推

    func registerVideoLayer(_ layer: CALayer) {
        videoLayers.add(layer)
        if let cg = latestCGImage {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = cg
            CATransaction.commit()
        }
    }

    func unregisterVideoLayer(_ layer: CALayer) {
        videoLayers.remove(layer)
    }

    nonisolated func currentDeliveryGeneration() -> UInt64 {
        frameDeliveryLock.lock()
        let gen = deliveryGeneration
        frameDeliveryLock.unlock()
        return gen
    }

    /// 供背景解碼佇列直接投遞 `CGImage`：自動合併主執行緒未消化的舊幀，只渲染最新幀，延遲最低且絕不堆積。
    nonisolated func deliverDecodedCGImage(_ cgImage: CGImage, generation: UInt64? = nil) {
        frameDeliveryLock.lock()
        if let generation, generation != deliveryGeneration {
            frameDeliveryLock.unlock()
            return
        }
        pendingDecodedCGImage = cgImage
        pendingImageGeneration = deliveryGeneration
        let shouldSchedule = !frameDeliveryScheduled
        if shouldSchedule {
            frameDeliveryScheduled = true
        }
        frameDeliveryLock.unlock()

        if shouldSchedule {
            DispatchQueue.main.async { [weak self] in
                self?.flushPendingCGImageOnMain()
            }
        }
    }

    private func flushPendingCGImageOnMain() {
        frameDeliveryLock.lock()
        let cg = pendingDecodedCGImage
        let gen = pendingImageGeneration
        let currentGen = deliveryGeneration
        pendingDecodedCGImage = nil
        frameDeliveryScheduled = false
        frameDeliveryLock.unlock()

        guard let cg, gen == currentGen else { return }
        applyCGImage(cg)
    }

    private func applyCGImage(_ cgImage: CGImage) {
        latestCGImage = cgImage
        if !hasBroadcastFrame {
            hasBroadcastFrame = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in videoLayers.allObjects {
            layer.contents = cgImage
        }
        CATransaction.commit()
    }

    func setBroadcastImage(_ image: NSImage?) {
        guard let image else {
            clearBroadcastImage()
            return
        }
        var rect = CGRect(origin: .zero, size: image.size)
        if let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            applyCGImage(cg)
        } else {
            broadcastImage = image
            hasBroadcastFrame = true
        }
    }

    func clearBroadcastImage() {
        frameDeliveryLock.lock()
        deliveryGeneration &+= 1
        pendingDecodedCGImage = nil
        frameDeliveryLock.unlock()

        latestCGImage = nil
        broadcastImage = nil
        if hasBroadcastFrame {
            hasBroadcastFrame = false
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in videoLayers.allObjects {
            layer.contents = nil
        }
        CATransaction.commit()
    }
}

/// 無邊框但可以成為 Key 視窗（密碼輸入需要）。
private final class LockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
