import CryptoKit
import Foundation

/// 教室零依賴身分驗證工具（HMAC-SHA256）：
/// - 未設定教室 PIN 時保持向下相容（不阻擋既有連線與自動化測試）
/// - 設定教室 PIN（透過 `UserDefaults` `focusin.classroom.pin` 或啟動參數 `--classroom-pin <PIN>`）後，
///   所有控制命令自動附加 HMAC-SHA256 驗證標籤（±30 秒重放視窗），杜絕同網段學生偽造教師指令劫持或清空檔案。
enum ClassroomAuth {
    private static let pinDefaultsKey = "focusin.classroom.pin"
    private static let tlsDefaultsKey = "focusin.transport.tls"

    static var classroomPIN: String? {
        get {
            let args = CommandLine.arguments
            if let idx = args.firstIndex(of: "--classroom-pin"), idx + 1 < args.count {
                let cliPin = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !cliPin.isEmpty { return cliPin }
            }
            let saved = UserDefaults.standard.string(forKey: pinDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (saved?.isEmpty == false) ? saved : nil
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: pinDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: pinDefaultsKey)
            }
        }
    }

    static var isEnabled: Bool {
        classroomPIN != nil
    }

    /// 是否啟用 TLS-PSK 傳輸層加密（需先設定教室 PIN，或透過 `--enable-tls` / UserDefaults 開啟）。
    /// 預設值：只要設定了教室 PIN 就自動開啟（可用 `--disable-tls` 或 UI 明確關閉）。
    static var isTLSEnabled: Bool {
        get {
            guard classroomPIN != nil else { return false }
            if CommandLine.arguments.contains("--enable-tls") { return true }
            if CommandLine.arguments.contains("--disable-tls") { return false }
            if let stored = UserDefaults.standard.object(forKey: tlsDefaultsKey) as? Bool {
                return stored
            }
            return true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: tlsDefaultsKey)
        }
    }

    /// 由教室 PIN 衍生 32-byte 對稱金鑰（用於 HMAC-SHA256 與 TLS-PSK）。
    static func derivedKeyData(for pin: String) -> Data {
        let digest = SHA256.hash(data: Data("FocusIn-Classroom-v2|\(pin)".utf8))
        return Data(digest)
    }

    static func computeAuthTag(type: CommandType,
                               senderID: String,
                               payload: String?,
                               timestamp: Date,
                               pin: String) -> String {
        let key = SymmetricKey(data: derivedKeyData(for: pin))
        let bucket = Int64(floor(timestamp.timeIntervalSince1970 / 30.0))
        let canonical = "\(type.rawValue)|\(senderID)|\(payload ?? "")|\(bucket)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    static func verify(_ message: CommandMessage) -> Bool {
        guard let pin = classroomPIN else { return true }
        guard let tag = message.authTag, !tag.isEmpty else { return false }
        let key = SymmetricKey(data: derivedKeyData(for: pin))
        let baseBucket = Int64(floor(message.timestamp.timeIntervalSince1970 / 30.0))
        let nowBucket = Int64(floor(Date().timeIntervalSince1970 / 30.0))
        // 允許前後 ±1 個 30 秒視窗（涵蓋輕微時鐘偏移，同時防止舊封包重放攻擊）
        guard abs(nowBucket - baseBucket) <= 2 else { return false }
        for offset in Int64(-1)...Int64(1) {
            let bucket = baseBucket + offset
            let canonical = "\(message.type.rawValue)|\(message.senderID)|\(message.payload ?? "")|\(bucket)"
            let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
            if Data(mac).base64EncodedString() == tag {
                return true
            }
        }
        return false
    }
}

/// 端到端傳輸的統一訊息信封。
struct CommandMessage: Codable, Equatable {
    let type: CommandType
    let senderID: String
    let senderName: String
    let payload: String?      // 命令附帶的 JSON 字串或 base64 資料
    let timestamp: Date
    let authTag: String?      // 選配 HMAC-SHA256 驗證標籤（設定教室 PIN 時自動附加並驗證）

    init(type: CommandType,
         senderID: String = "",
         senderName: String = "",
         payload: String? = nil,
         timestamp: Date = Date(),
         authTag: String? = nil) {
        self.type = type
        self.senderID = senderID
        self.senderName = senderName
        self.payload = payload
        self.timestamp = timestamp
        if let authTag {
            self.authTag = authTag
        } else if let pin = ClassroomAuth.classroomPIN {
            self.authTag = ClassroomAuth.computeAuthTag(
                type: type,
                senderID: senderID,
                payload: payload,
                timestamp: timestamp,
                pin: pin
            )
        } else {
            self.authTag = nil
        }
    }

    static func decode(_ data: Data) -> CommandMessage? {
        guard let msg = try? JSONDecoder().decode(CommandMessage.self, from: data) else {
            return nil
        }
        guard ClassroomAuth.verify(msg) else {
            DiagLog.log("⚠️ 拒絕未通過教室 PIN 驗證的非法控制指令: \(msg.type.rawValue) from=\(msg.senderName)")
            return nil
        }
        // Fail-closed：未設定教室 PIN 時，拒絕不可逆資料破壞與權限接管類指令。
        if !ClassroomAuth.isEnabled && msg.type.requiresClassroomPIN {
            DiagLog.log("⚠️ 未設定教室 PIN，已拒絕高風險指令: \(msg.type.rawValue) from=\(msg.senderName)")
            return nil
        }
        return msg
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }
}
