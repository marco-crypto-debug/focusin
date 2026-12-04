import AppKit
import Carbon
import Foundation

/// 正式版（含原 Beta 功能）：**管理員密碼**（= 退出密碼）——無密碼無法「主動退出」FocusIn。
///
/// 統一密碼架構：
/// - 教師端：在「管理員密碼」區塊設定/變更 → 存本模組（UserDefaults：quit.adminPasswordHash，
///   只存 PBKDF2-HMAC-SHA256 雜湊，絕不存明文），同時透過 `setAdminPassword` 命令下發所有已連線學生端。
/// - 學生端：收到的密碼存入 `KioskConfig`——同一密碼用於學生端退出保護與緊急解鎖（⌘⇧U）。
///
/// 攔截點：`applicationShouldTerminate`（覆蓋 ⌘Q、選單 Quit、Dock 右鍵 Quit）。
///
/// **系統關機 / 重新啟動 / 登出「不」攔截**：
/// 使用者要求「關機與重新啟動要能單獨繞開密碼鎖」。系統電源事件會透過
/// `NSAppleEventManager.currentAppleEvent` 的 `kAEQuitReason` 屬性辨識
/// （`kAEShutDown` / `kAERestart` / `kAELogOut` / `kAEReallyLogOut`），
/// 這些情況一律直接放行，避免 macOS 關機流程被密碼視窗卡住。
enum QuitGuard {
    private static let hashKey = "quit.adminPasswordHash"
    /// 舊版（單輪 SHA-256）salt key，僅用於一次性遷移。
    private static let legacySaltKey = "quit.adminPasswordSalt"

    /// 是否已由系統程序（如遠端關機/重新啟動、就地更新重啟）授權直接退出，無需彈出密碼提示。
    private(set) static var isAuthorizedToQuit: Bool = false

    /// 授權免密碼退出（遠端關機、重啟、就地更新重啟時呼叫）。
    static func authorizeQuit() {
        isAuthorizedToQuit = true
    }

    static var hasPassword: Bool {
        UserDefaults.standard.string(forKey: hashKey) != nil
    }

    /// 設定或變更退出密碼。已設定過時必須先通過舊密碼驗證。
    static func setPassword(_ password: String, oldPassword: String? = nil) throws {
        guard password.count >= 8 else { throw QuitError.weakPassword }
        if hasPassword {
            guard let old = oldPassword, verify(old) else { throw QuitError.oldPasswordMismatch }
        }
        UserDefaults.standard.set(PasswordHasher.makeHash(password), forKey: hashKey)
        // 舊格式 salt 已無用途，清除避免殘留。
        UserDefaults.standard.removeObject(forKey: legacySaltKey)
    }

    static func verify(_ password: String) -> Bool {
        guard let stored = UserDefaults.standard.string(forKey: hashKey) else { return false }
        if PasswordHasher.isModernHash(stored) {
            return PasswordHasher.verify(password, storedHash: stored)
        }
        // 舊格式遷移：SHA256(salt + password)，成功後立即升級為 PBKDF2。
        guard let saltHex = UserDefaults.standard.string(forKey: legacySaltKey) else { return false }
        let salt = Data(hex: saltHex)
        guard PasswordHasher.verifyLegacySHA256(password, salt: salt, storedHex: stored) else {
            return false
        }
        UserDefaults.standard.set(PasswordHasher.makeHash(password), forKey: hashKey)
        UserDefaults.standard.removeObject(forKey: legacySaltKey)
        return true
    }

    // MARK: - 系統電源事件辨識

    /// 目前這次 `applicationShouldTerminate` 是否由「系統關機 / 重新啟動 / 登出」觸發。
    ///
    /// 透過 Apple Event 的 `kAEQuitReason` 屬性判斷，這是 Apple 官方論壇建議的可靠做法：
    /// 使用者主動 ⌘Q 時不會帶此屬性；系統電源事件則會帶 `kAEShutDown` / `kAERestart` 等值。
    static func isSystemPowerOffRequest() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        guard event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication) else {
            return false
        }
        guard let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else {
            return false
        }
        switch reason.typeCodeValue {
        case kAEShutDown, kAERestart, kAELogOut, kAEReallyLogOut,
             kAEShowRestartDialog, kAEShowShutdownDialog:
            return true
        default:
            return false
        }
    }

    /// 統一的「是否可以退出」判斷：
    /// 1. 系統關機 / 重新啟動 / 登出 → 一律放行（不彈密碼）。
    /// 2. 未設定密碼 → 彈窗說明並拒絕退出（鎖定意圖：不能無密碼退出）。
    /// 3. 彈出密碼驗證窗 → 正確才允許退出；錯誤彈窗提示並拒絕。
    static func shouldAllowQuit(appName: String,
                                hasConfigured: Bool,
                                verifier: (String) -> Bool,
                                notConfiguredHint: String) -> Bool {
        if isAuthorizedToQuit || isSystemPowerOffRequest() {
            return true
        }
        guard hasConfigured else {
            let alert = NSAlert()
            alert.messageText = "無法退出"
            alert.informativeText = notConfiguredHint
            alert.alertStyle = .warning
            alert.addButton(withTitle: "好")
            alert.runModal()
            return false
        }
        return verifyWithPrompt(appName: appName, verifier: verifier)
    }

    /// 彈出「輸入密碼以退出」視窗。
    static func verifyWithPrompt(appName: String, verifier: (String) -> Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "需要密碼才能退出"
        alert.informativeText = "「\(appName)」已啟用退出保護。\n請輸入密碼以允許退出。\n\n（系統關機 / 重新啟動不受此限制）"
        alert.alertStyle = .warning
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "退出密碼"
        alert.accessoryView = field
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        let ok = verifier(field.stringValue)
        if !ok {
            let err = NSAlert()
            err.messageText = "密碼錯誤"
            err.informativeText = "無法退出。請再試一次。"
            err.alertStyle = .critical
            err.addButton(withTitle: "好")
            err.runModal()
        }
        return ok
    }

    enum QuitError: Swift.Error, LocalizedError {
        case weakPassword
        case oldPasswordMismatch

        var errorDescription: String? {
            switch self {
            case .weakPassword: return "密碼至少需要 8 個字元"
            case .oldPasswordMismatch: return "舊密碼不正確"
            }
        }
    }
}
