import Foundation

/// 本地管理員密碼：只保存 PBKDF2-HMAC-SHA256 雜湊，絕不保存明文。
/// 密碼需在部署時透過學生端「狀態視窗」預設，或由教師端下發。
///
/// 舊版使用單輪 SHA-256 + 獨立 salt key；本版改為 PBKDF2（210,000 次迭代），
/// 並在舊密碼驗證成功後自動升級（rehash），無需使用者重新設定。
enum KioskConfig {
    private static let hashKey = "kiosk.adminPasswordHash"
    /// 舊版 salt key，僅用於一次性遷移。
    private static let legacySaltKey = "kiosk.adminPasswordSalt"
    /// 上次關機/重啟前是否處於鎖定狀態（用於開機後自動恢復 Kiosk）。
    private static let lockPersistedKey = "kiosk.lockPersisted"

    static var hasAdminPassword: Bool {
        UserDefaults.standard.string(forKey: hashKey) != nil
    }

    /// 設定或變更管理員密碼。
    /// - Parameter oldPassword: 已設定過密碼時必填（變更前先驗證舊密碼）；首次設定可傳 nil。
    static func setAdminPassword(_ password: String, oldPassword: String? = nil) throws {
        guard password.count >= 8 else { throw KioskError.weakPassword }
        // 已有密碼時，必須先通過舊密碼驗證才能變更
        if hasAdminPassword {
            guard let old = oldPassword, verify(old) else {
                throw KioskError.oldPasswordMismatch
            }
        }
        store(password)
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
        store(password)
        return true
    }

    /// 教師端下發的管理員密碼——直接覆蓋（教師端為權威來源，不驗舊密碼）。
    /// 同一密碼同時用於：學生端退出保護、緊急解鎖（⌘⇧U）。
    static func setAdminPasswordFromTeacher(_ password: String) throws {
        guard password.count >= 8 else { throw KioskError.weakPassword }
        store(password)
    }

    // MARK: - Kiosk 鎖定狀態持久化

    /// 上次結束前是否處於鎖定狀態。開機/重啟後由 `KioskModeController` 自動恢復鎖定，
    /// 避免學生用「長按電源鍵重啟」繞過課堂鎖屏。
    static var isLockPersisted: Bool {
        get { UserDefaults.standard.bool(forKey: lockPersistedKey) }
        set { UserDefaults.standard.set(newValue, forKey: lockPersistedKey) }
    }

    private static func store(_ password: String) {
        UserDefaults.standard.set(PasswordHasher.makeHash(password), forKey: hashKey)
        UserDefaults.standard.removeObject(forKey: legacySaltKey)
    }

    enum KioskError: LocalizedError {
        case weakPassword
        case oldPasswordMismatch

        var errorDescription: String? {
            switch self {
            case .weakPassword:
                return "管理員密碼需至少 8 個字元"
            case .oldPasswordMismatch:
                return "目前密碼不正確，無法變更"
            }
        }
    }
}
