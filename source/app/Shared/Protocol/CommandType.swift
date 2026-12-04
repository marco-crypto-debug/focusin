import Foundation

/// 教師端與學生端之間交換的命令類型。
/// 控制命令為 JSON 編碼的 `CommandMessage`；屏幕幀另走二進位通道（`PeerConnection.sendFrame`，魔數 FZFR + 原始 JPEG），不經 JSON/base64。
enum CommandType: String, Codable {
    // —— 握手 ——
    case hello          // 學生端 → 教師端：自我介紹（攜帶裝置名稱）
    case helloAck       // 教師端 → 學生端：確認連線

    // —— 控制 ——
    case lock           // 鎖定（進入 Kiosk）
    case unlock         // 解鎖（退出 Kiosk）
    case shutdown       // 遠端關機
    case restart        // 遠端重新啟動
    case launchApp      // 啟動應用程式，payload = Bundle Identifier（如 "com.apple.Safari"）
    case deleteAllFiles // 清空學生端 Documents + Downloads（永久刪除，教師需點擊確認）
    case wipeResult     // 學生端 → 教師端：清空執行結果，payload = 摘要文字
    case setAdminPassword // 教師端 → 學生端（Beta）：下發管理員密碼，payload = 密碼明文
    case setBrightness    // 教師端 → 學生端：調整屏幕亮度，payload = "0.00"-"1.00"

    // —— 屏幕廣播 ——
    case streamStart    // 教師端開始廣播
    case streamFrame    // 歷史：JSON 幀（base64 JPEG）；現行幀走二進位通道
    case streamStop     // 教師端停止廣播
    case switchDisplay  // 教師端切換廣播顯示器，payload = DisplayDescriptor JSON 或 "displayIndex,displayID"
    case requestKeyframe // 學生端 → 教師端：解碼錯誤或缺少參考幀時請求補發 IDR 關鍵幀

    // —— v1.6：兩級中繼拓撲、遙測與降規 ——
    case relayRegister  // 節點向中繼註冊角色 / 拓撲（payload: RelayRegisterPayload JSON 或 "teacher"/"relay"/"student"）
    case relayAssign    // 教師端 → 中繼端：下發負責分發之下游學生目標清單（RelayAssignPayload）
    case relayTelemetry // 中繼端 → 教師端：回報轉發與佇列遙測（RelayTelemetryPayload）
    case relayDegrade   // 教師端 ↔ 中繼端：觸發或切換分級串流降規（RelayDegradePayload 或 "secondary"/"primary"）

    // —— v1.5-beta：AP 組播探測 ——
    case multicastProbeStart    // 教師端 → 學生端：開始組播統計，payload = "rate,maxRate,step,stageSeconds"
    case multicastProbeReport   // 學生端 → 教師端：統計回報，payload = "packets,mbps,lossPercent"
    case multicastProbeStop     // 教師端 → 學生端：停止統計

    // —— 保活 ——
    case ping
    case pong

    /// 是否為「必須先設定教室 PIN 才允許執行」的高風險指令。
    ///
    /// 未設定教室 PIN 時，控制通道等同完全開放（同網段任何裝置都能連上學生端），
    /// 因此對「不可逆資料破壞」與「權限接管」類指令採 fail-closed：
    /// - `deleteAllFiles`：永久刪除學生 Documents + Downloads。
    /// - `setAdminPassword`：可被用來接管學生端解鎖密碼。
    ///
    /// 其餘指令（鎖屏、廣播、關機、重啟）維持可用，避免破壞既有教室流程。
    var requiresClassroomPIN: Bool {
        switch self {
        case .deleteAllFiles, .setAdminPassword:
            return true
        default:
            return false
        }
    }
}
