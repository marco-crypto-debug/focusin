import CryptoKit
import Foundation

/// 本地管理員密碼：只保存加鹽 SHA-256 雜湊，絕不保存明文。
/// 密碼需在部署時透過學生端「狀態視窗」預設。
enum KioskConfig {
    private static let hashKey = "kiosk.adminPasswordHash"
    private static let saltKey = "kiosk.adminPasswordSalt"

    static var hasAdminPassword: Bool {
        UserDefaults.standard.string(forKey: hashKey) != nil
    }

    /// 設定或變更管理員密碼。
    /// - Parameter oldPassword: 已設定過密碼時必填（變更前先驗證舊密碼）；首次設定可傳 nil。
    static func setAdminPassword(_ password: String, oldPassword: String? = nil) throws {
        guard password.count >= 4 else { throw KioskError.weakPassword }
        // 已有密碼時，必須先通過舊密碼驗證才能變更
        if hasAdminPassword {
            guard let old = oldPassword, verify(old) else {
                throw KioskError.oldPasswordMismatch
            }
        }
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        UserDefaults.standard.set(salt.hexString, forKey: saltKey)
        UserDefaults.standard.set(hash(password, salt: salt), forKey: hashKey)
    }

    static func verify(_ password: String) -> Bool {
        guard let saltHex = UserDefaults.standard.string(forKey: saltKey),
              let storedHash = UserDefaults.standard.string(forKey: hashKey) else {
            return false
        }
        let salt = Data(hex: saltHex)
        return hash(password, salt: salt) == storedHash
    }

    /// 教師端下發的管理員密碼——直接覆蓋（教師端為權威來源，不驗舊密碼）。
    /// 同一密碼同時用於：學生端退出保護、緊急解鎖（⌘⇧U）。
    static func setAdminPasswordFromTeacher(_ password: String) throws {
        guard password.count >= 4 else { throw KioskError.weakPassword }
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        UserDefaults.standard.set(salt.hexString, forKey: saltKey)
        UserDefaults.standard.set(hash(password, salt: salt), forKey: hashKey)
    }

    private static func hash(_ password: String, salt: Data) -> String {
        let digest = SHA256.hash(data: salt + Data(password.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    enum KioskError: LocalizedError {
        case weakPassword
        case oldPasswordMismatch

        var errorDescription: String? {
            switch self {
            case .weakPassword:
                return "管理員密碼需至少 4 個字元"
            case .oldPasswordMismatch:
                return "目前密碼不正確，無法變更"
            }
        }
    }
}

extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count % 2 == 0 else {
            self = Data()
            return
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(trimmed.count / 2)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            guard let next = trimmed.index(index, offsetBy: 2, limitedBy: trimmed.endIndex),
                  let byte = UInt8(trimmed[index..<next], radix: 16) else {
                self = Data()
                return
            }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}
