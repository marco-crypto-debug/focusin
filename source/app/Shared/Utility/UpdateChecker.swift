import AppKit
import Foundation

/// 自動更新檢查：App 啟動時查詢 GitHub（marco-210/FocusIn）是否有新版本。
///
/// 版本分流：
/// - 穩定版（bundle id 不含 `.alpha`/`.beta`）：查 `releases/latest`，與本機顯示版本（如 1.3）比較。
/// - Alpha（bundle id 含 `.alpha`）：查 `releases` 列表，取最新含 `alpha` 的 tag 比較。
/// - Beta（bundle id 含 `.beta`）：查 `releases` 列表，取最新含 `beta` 的 tag 比較。
///
/// 抗 rate limit：GitHub API 未認證僅 60 次/小時/IP，教室網絡極易超限；
/// API 失敗時穩定版自動退回「網頁重定向」解析最新 tag（不吃 API 配額），alpha 則靜默。
///
/// 兩端共用；教師端與學生端啟動時各呼叫一次 `checkForUpdate(notify:)`。
enum UpdateChecker {
    static let repo = "marco-210/FocusIn"
    static let repoPage = "https://github.com/\(repo)"
    static let channelDefaultsKey = "focusin.updateChannel"

    enum Channel: String {
        case stable = "stable"
        case preview = "preview"
    }

    static var preferredChannel: Channel? {
        guard let raw = UserDefaults.standard.string(forKey: channelDefaultsKey) else { return nil }
        return Channel(rawValue: raw)
    }

    static func setPreferredChannel(_ channel: Channel?) {
        if let channel {
            UserDefaults.standard.set(channel.rawValue, forKey: channelDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: channelDefaultsKey)
        }
    }

    /// 更新資訊：版本標記 + 下載/頁面網址。
    struct UpdateInfo {
        let version: String      // Release tag（如 v1.3 / v1.3-alpha）
        let url: String          // 對應端別 DMG 資產直鏈（無匹配時回退 release 頁面）
        let pageURL: String      // release 頁面（供按鈕跳轉）
        let isRelease: Bool
    }

    /// 本機是否 alpha 測試版（bundle id 含 `.alpha`）。
    static var isAlpha: Bool {
        Bundle.main.bundleIdentifier?.contains(".alpha") == true
    }

    /// 本機是否 beta 測試版（bundle id 含 `.beta`）。
    static var isBeta: Bool {
        Bundle.main.bundleIdentifier?.contains(".beta") == true
    }

    /// 本機是否 delta 測試版（bundle id 含 `.delta`；基於 beta，走同一更新流）。
    static var isDelta: Bool {
        Bundle.main.bundleIdentifier?.contains(".delta") == true
    }

    /// 本機是否教師端（bundle id 含 `teacher`）。
    static var isTeacher: Bool {
        Bundle.main.bundleIdentifier?.contains("teacher") == true
    }

    /// 本機版本標記（構建時注入的 commit SHA 前 7 碼）。
    static var localBuildSHA: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    /// 本機顯示版本（Info.plist 的 CFBundleShortVersionString）。
    static var localDisplayVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// GitHub API token（可選，用於提高 rate limit）。從 Info.plist 的 `GitHubAPIToken` 讀取。
    static var githubToken: String? {
        Bundle.main.infoDictionary?["GitHubAPIToken"] as? String
    }

    /// 版本標記規範化：去首碼 `v`、去空白、轉小寫，供顯示/比較。
    /// 例如 "v1.3" → "1.3"，本地 "1.3" → "1.3"。
    static func normalize(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("v") { t = String(t.dropFirst()) }
        return t.lowercased()
    }

    /// 語義化版本比較：`lhs` 是否比 `rhs` 舊（lhs < rhs）。
    /// 只取數字段（"1.3.4-alpha" → [1,3,4]），尾綴（-alpha/-beta）忽略——
    /// 版本分流已保證 alpha 只與 alpha 比較，故尾綴不影響判斷。
    static func isOlder(_ lhs: String, than rhs: String) -> Bool {
        func nums(_ s: String) -> [Int] {
            s.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        }
        let a = nums(lhs)
        let b = nums(rhs)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y }
        }
        return false   // 完全相同 → 不是更舊
    }

    /// 查詢遠端最新版本。網路失敗或無更新時 completion 收到 nil。
    static func check(completion: @escaping (UpdateInfo?) -> Void) {
        if let overrideChannel = preferredChannel {
            switch overrideChannel {
            case .stable:
                checkLatestRelease(completion: completion)
                return
            case .preview:
                if isAlpha {
                    checkAlphaRelease(completion: completion)
                } else if isDelta {
                    checkDeltaRelease(completion: completion)
                } else if isBeta {
                    checkBetaRelease(completion: completion)
                } else {
                    checkAnyPreviewRelease(completion: completion)
                }
                return
            }
        }
        if isAlpha {
            checkAlphaRelease(completion: completion)
        } else if isDelta {
            checkDeltaRelease(completion: completion)
        } else if isBeta {
            checkBetaRelease(completion: completion)
        } else {
            checkLatestRelease(completion: completion)
        }
    }

    // MARK: - 穩定版：releases/latest（API）→ 網頁重定向 fallback

    private static func checkLatestRelease(completion: @escaping (UpdateInfo?) -> Void) {
        fetchJSON("releases/latest") { json in
            if let dict = json as? [String: Any],
               let tag = dict["tag_name"] as? String {
                completion(makeInfo(from: dict, tag: tag))
                return
            }
            // API 失敗（rate limit / 離線）：用 GitHub 網頁重定向解析最新 tag，不吃 API 配額
            resolveLatestTagViaWebRedirect { tag in
                guard let tag else { completion(nil); return }
                completion(UpdateInfo(version: tag,
                                      url: assetURL(forTag: tag) ?? "\(repoPage)/releases/tag/\(tag)",
                                      pageURL: "\(repoPage)/releases/tag/\(tag)",
                                      isRelease: true))
            }
        }
    }

    /// 請求 `releases/latest` 並讀取重定向後的最終 URL，從 `/releases/tag/<tag>` 提取 tag。
    private static func resolveLatestTagViaWebRedirect(completion: @escaping (String?) -> Void) {
        var req = URLRequest(url: URL(string: "\(repoPage)/releases/latest")!)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("text/html", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { _, response, _ in
            guard let resp = response as? HTTPURLResponse,
                  let final = resp.url,
                  final.pathComponents.contains("tag"),
                  let tag = final.pathComponents.last else {
                completion(nil)
                return
            }
            completion(tag)
        }.resume()
    }

    // MARK: - Alpha/Beta：releases 列表取最新對應 tag

    private static func checkAlphaRelease(completion: @escaping (UpdateInfo?) -> Void) {
        fetchJSON("releases?per_page=10") { json in
            guard let array = json as? [[String: Any]] else { completion(nil); return }
            for release in array {
                guard let tag = release["tag_name"] as? String,
                      tag.lowercased().contains("alpha") else { continue }
                completion(makeInfo(from: release, tag: tag))
                return
            }
            completion(nil)
        }
    }

    private static func checkBetaRelease(completion: @escaping (UpdateInfo?) -> Void) {
        fetchJSON("releases?per_page=20") { json in
            guard let array = json as? [[String: Any]] else { completion(nil); return }
            for release in array {
                guard let tag = release["tag_name"] as? String,
                      tag.lowercased().contains("beta") else { continue }
                completion(makeInfo(from: release, tag: tag))
                return
            }
            completion(nil)
        }
    }

    /// Delta（基於 beta）：只匹配含 `delta` 的 release tag。
    private static func checkDeltaRelease(completion: @escaping (UpdateInfo?) -> Void) {
        fetchJSON("releases?per_page=20") { json in
            guard let array = json as? [[String: Any]] else { completion(nil); return }
            for release in array {
                guard let tag = release["tag_name"] as? String,
                      tag.lowercased().contains("delta") else { continue }
                completion(makeInfo(from: release, tag: tag))
                return
            }
            completion(nil)
        }
    }

    /// 使用者在穩定版手動切換為「預覽版」通道時，取最新一筆發行版（含預覽版）。
    private static func checkAnyPreviewRelease(completion: @escaping (UpdateInfo?) -> Void) {
        fetchJSON("releases?per_page=10") { json in
            guard let array = json as? [[String: Any]],
                  let latest = array.first,
                  let tag = latest["tag_name"] as? String else {
                completion(nil)
                return
            }
            completion(makeInfo(from: latest, tag: tag))
        }
    }

    // MARK: - 通用

    /// 組裝 UpdateInfo：自動匹配「本端別」的 DMG 資產直鏈（teacher/student × stable/alpha）。
    private static func makeInfo(from json: [String: Any], tag: String) -> UpdateInfo {
        let page = (json["html_url"] as? String) ?? "\(repoPage)/releases/latest"
        let direct = assetURL(in: json, tag: tag) ?? page
        return UpdateInfo(version: tag, url: direct, pageURL: page, isRelease: true)
    }

    /// 從 release JSON 的 assets 中，挑選與本端別匹配的 DMG 下載直鏈。
    private static func assetURL(in json: [String: Any], tag: String) -> String? {
        guard let assets = json["assets"] as? [[String: Any]] else { return nil }
        for asset in assets {
            guard let name = asset["name"] as? String, name.lowercased().hasSuffix(".dmg") else { continue }
            let lower = name.lowercased()
            let matches = isDelta
                ? lower.contains("delta") && lower.contains("teacher") == isTeacher
                : !lower.contains("delta")
                    && lower.contains("alpha") == isAlpha
                    && lower.contains("beta") == isBeta
                    && lower.contains("teacher") == isTeacher
            if matches,
               let url = asset["browser_download_url"] as? String {
                return url
            }
        }
        // Fallback：若目標預覽版 release 僅提供單一端別 DMG（如切換至預覽通道時）
        for asset in assets {
            guard let name = asset["name"] as? String, name.lowercased().hasSuffix(".dmg") else { continue }
            let lower = name.lowercased()
            if lower.contains("teacher") == isTeacher,
               let url = asset["browser_download_url"] as? String {
                return url
            }
        }
        return nil
    }

    /// 無 assets 資料時（fallback 路徑），依 tag 猜測 DMG 直鏈（GitHub release 資產 URL 規則）。
    private static func assetURL(forTag tag: String) -> String? {
        let prefix: String
        if isAlpha { prefix = "FocusIn-Alpha-" }
        else if isDelta { prefix = "FocusIn-Delta-" }
        else if isBeta { prefix = "FocusIn-Beta-" }
        else { prefix = "FocusIn-" }
        let role = isTeacher ? "Teacher" : "Student"
        return "https://github.com/\(repo)/releases/download/\(tag)/\(prefix)\(role).dmg"
    }

    /// GET GitHub API（可帶 token；失敗回傳 nil）。
    private static func fetchJSON(_ path: String, completion: @escaping (Any?) -> Void) {
        let url = URL(string: "https://api.github.com/repos/\(repo)/\(path)")!
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let token = githubToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, response, _ in
            guard let data,
                  let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                completion(nil)
                return
            }
            completion(try? JSONSerialization.jsonObject(with: data))
        }.resume()
    }

    /// 檢查並與本機版本比較。
    /// - completion(info, isLatest)：
    ///   - `info != nil`：偵測到新版本（比本機新），info 為更新資訊。
    ///   - `info == nil && isLatest == true`：已是最新版本。
    ///   - `info == nil && isLatest == false`：檢查失敗（離線 / API 不可用 / 無 Release）。
    /// 回呼一律在主執行緒。
    static func checkForUpdate(completion: @escaping (_ info: UpdateInfo?, _ isLatest: Bool) -> Void) {
        check { info in
            guard let info else {
                DispatchQueue.main.async {
                    DiagLog.log("更新檢查失敗（無網路或 API 不可用）")
                    completion(nil, false)
                }
                return
            }
            let isNewer: Bool
            if info.isRelease {
                // Release 路徑：語義化比較——本機比遠端舊 → 有新版本
                // （1.3.3 vs v1.3.4 → 舊 → 提示；1.3.4 vs v1.3.3 → 新 → 不提示；相等 → 不提示）
                isNewer = isOlder(localDisplayVersion, than: info.version)
            } else {
                // commit 路徑：本機構建 SHA 與遠端最新 SHA 比較
                if let local = localBuildSHA, !local.isEmpty {
                    isNewer = local != info.version
                } else {
                    // 舊版構建沒有 SHA：一律視為可更新，方便升級
                    isNewer = true
                }
            }
            DiagLog.log("更新檢查：遠端 \(info.version) vs 本機 \(localDisplayVersion)（\(normalize(info.version)) vs \(normalize(localDisplayVersion))）→ \(isNewer ? "有新版本" : "已是最新")")
            DispatchQueue.main.async {
                completion(isNewer ? info : nil, true)
            }
        }
    }

    // MARK: - 更新檔簽章驗證

    /// 驗證下載的 App 套件簽章有效，且簽章身分與目前執行中的 App 相同。
    /// 這是防止「GitHub 帳號被盜 → 推送惡意更新」的關鍵防線。
    static func verifyStagedAppSignature(_ appURL: URL) throws {
        // 1) codesign --verify --deep --strict
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--deep", "--strict", appURL.path]
        verify.standardError = Pipe()
        verify.standardOutput = Pipe()
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else {
            throw UpdateError.signatureInvalid
        }

        // 2) 簽章身分（Authority）必須與目前 App 一致
        guard let currentAuthority = signingAuthority(of: Bundle.main.bundleURL),
              let stagedAuthority = signingAuthority(of: appURL),
              !currentAuthority.isEmpty,
              currentAuthority == stagedAuthority else {
            throw UpdateError.signatureMismatch
        }
    }

    /// 取得 App 的第一個簽章 Authority（例如 "Developer ID Application: ..." 或自簽名稱）。
    private static func signingAuthority(of appURL: URL) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", "--verbose=4", appURL.path]
        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = pipe
        do {
            try proc.run()
        } catch {
            return nil
        }
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") where line.hasPrefix("Authority=") {
            return String(line.dropFirst("Authority=".count))
        }
        return nil
    }

    enum UpdateError: LocalizedError {
        case downloadFailed(Int)
        case invalidAssetType
        case mountFailed
        case noAppBundleFound
        case scriptExecutionFailed
        case signatureInvalid
        case signatureMismatch

        var errorDescription: String? {
            switch self {
            case .downloadFailed(let status): return "下載更新檔失敗（HTTP \(status)）"
            case .invalidAssetType: return "此版本未提供自動安裝映像檔，請前往發布頁面下載"
            case .mountFailed: return "無法掛載磁碟映像檔"
            case .noAppBundleFound: return "磁碟映像檔內未找到應用程式套件"
            case .scriptExecutionFailed: return "更新重啟腳本啟動失敗"
            case .signatureInvalid: return "更新檔簽章驗證失敗，已中止安裝（可能遭竄改）"
            case .signatureMismatch: return "更新檔簽章身分與目前版本不符，已中止安裝"
            }
        }
    }

    private final class AtomicDoneFlag {
        private let lock = NSLock()
        private var _done = false
        var isDone: Bool {
            lock.lock(); defer { lock.unlock() }
            return _done
        }
        func markDone() {
            lock.lock(); _done = true; lock.unlock()
        }
    }

    static func downloadAndPrepareInPlaceUpdate(
        from url: URL,
        progressHandler: @escaping (Double, String) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        guard url.pathExtension.lowercased() == "dmg" else {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
                completion(.failure(UpdateError.invalidAssetType))
            }
            return
        }
        let doneFlag = AtomicDoneFlag()
        let task = URLSession.shared.downloadTask(with: url) { tmpURL, response, error in
            doneFlag.markDone()
            if let error = error {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
                return
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                DispatchQueue.main.async {
                    completion(.failure(UpdateError.downloadFailed(http.statusCode)))
                }
                return
            }
            if let mime = response?.mimeType?.lowercased(), mime.contains("html") {
                DispatchQueue.main.async {
                    completion(.failure(UpdateError.invalidAssetType))
                }
                return
            }
            guard let tmpURL = tmpURL else {
                DispatchQueue.main.async {
                    completion(.failure(UpdateError.mountFailed))
                }
                return
            }

            // 必須在 URLSession 回呼返回前複製 tmpURL，否則系統會在回呼結束後立即刪除暫存檔！
            let fm = FileManager.default
            let uniqueID = UUID().uuidString
            let tempDir = fm.temporaryDirectory.appendingPathComponent("focusin_update_\(uniqueID)")
            let mountDir = tempDir.appendingPathComponent("mount")
            let dmgCopy = tempDir.appendingPathComponent("update.dmg")
            do {
                try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
                try fm.copyItem(at: tmpURL, to: dmgCopy)
            } catch {
                try? fm.removeItem(at: tempDir)
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
                return
            }

            DispatchQueue.main.async {
                progressHandler(0.9, "正在解壓並準備更新...")
            }

            DispatchQueue.global(qos: .userInitiated).async {
                do {

                    let attachProc = Process()
                    attachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    attachProc.arguments = ["attach", dmgCopy.path, "-nobrowse", "-mountpoint", mountDir.path, "-readonly"]
                    try attachProc.run()
                    attachProc.waitUntilExit()

                    guard attachProc.terminationStatus == 0 else {
                        throw UpdateError.mountFailed
                    }

                    let items = try fm.contentsOfDirectory(atPath: mountDir.path)
                    guard let appName = items.first(where: { $0.hasSuffix(".app") }) else {
                        let detachProc = Process()
                        detachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                        detachProc.arguments = ["detach", mountDir.path, "-force"]
                        try? detachProc.run()
                        detachProc.waitUntilExit()
                        throw UpdateError.noAppBundleFound
                    }

                    let srcApp = mountDir.appendingPathComponent(appName)

                    // 安全：套用更新前先驗證下載的 App 簽章，且簽章身分必須與目前執行中的 App 一致。
                    // 避免 GitHub 帳號被盜後推送惡意 DMG，或傳輸過程被替換。
                    try Self.verifyStagedAppSignature(srcApp)

                    let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
                    let stagingDir = appSupport.appendingPathComponent("FocusIn/StagedUpdate")
                    try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                    let stagedApp = stagingDir.appendingPathComponent(appName)

                    if fm.fileExists(atPath: stagedApp.path) {
                        try fm.removeItem(at: stagedApp)
                    }
                    try fm.copyItem(at: srcApp, to: stagedApp)

                    let detachProc = Process()
                    detachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    detachProc.arguments = ["detach", mountDir.path, "-force"]
                    try? detachProc.run()
                    detachProc.waitUntilExit()

                    let xattrProc = Process()
                    xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
                    xattrProc.arguments = ["-cr", stagedApp.path]
                    try? xattrProc.run()
                    xattrProc.waitUntilExit()

                    try? fm.removeItem(at: tempDir)

                    DispatchQueue.main.async {
                        progressHandler(1.0, "更新已就緒，點擊重啟即可完成")
                        completion(.success(stagedApp))
                    }
                } catch {
                    let detachProc = Process()
                    detachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                    detachProc.arguments = ["detach", mountDir.path, "-force"]
                    try? detachProc.run()
                    detachProc.waitUntilExit()

                    try? fm.removeItem(at: tempDir)

                    DispatchQueue.main.async {
                        completion(.failure(error))
                    }
                }
            }
        }

        let progress = task.progress
        DispatchQueue.global(qos: .utility).async {
            while !doneFlag.isDone && !progress.isFinished && !progress.isCancelled {
                let raw = progress.totalUnitCount > 0 ? progress.fractionCompleted : 0
                let f = min(0.85, max(0, raw) * 0.85)
                let pct = Int(f * 100)
                DispatchQueue.main.async {
                    if !doneFlag.isDone {
                        progressHandler(f, "正在下載更新 (\(pct)%)...")
                    }
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        task.resume()
    }

    static func restartAndApplyUpdate(stagedAppURL: URL, currentAppURL: URL = Bundle.main.bundleURL) throws {
        let fm = FileManager.default
        let scriptURL = fm.temporaryDirectory.appendingPathComponent("focusin_apply_\(UUID().uuidString).sh")
        let currentPID = ProcessInfo.processInfo.processIdentifier

        let script = """
        #!/bin/bash
        PID=$1
        TARGET_APP="$2"
        STAGED_APP="$3"

        COUNT=0
        while kill -0 "$PID" 2>/dev/null && [ $COUNT -lt 50 ]; do
            sleep 0.2
            COUNT=$((COUNT + 1))
        done

        if [ -d "$STAGED_APP" ] && [ -n "$TARGET_APP" ]; then
            rm -rf "$TARGET_APP"
            cp -R "$STAGED_APP" "$TARGET_APP"
            rm -rf "$STAGED_APP"
            xattr -cr "$TARGET_APP" 2>/dev/null || true
        fi

        open "$TARGET_APP"
        rm -f "$0"
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptURL.path, "\(currentPID)", currentAppURL.path, stagedAppURL.path]
        try proc.run()

        QuitGuard.authorizeQuit()
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    // MARK: - 直接下載 DMG (備用)

    /// 直接把最新 DMG 下載到 ~/Downloads 並掛載開啟（不再跳轉 GitHub 網頁）。
    /// - 下載期間 UI 顯示進度文字（progressHandler 回呼主執行緒）。
    /// - 完成後用 Finder 掛載 DMG，用戶拖入 Applications 即完成安裝。
    static func downloadAndOpen(_ url: URL, progressHandler: ((Float) -> Void)? = nil) {
        guard url.pathExtension.lowercased() == "dmg" else {
            NSWorkspace.shared.open(url)
            return
        }
        let doneFlag = AtomicDoneFlag()
        let task = URLSession.shared.downloadTask(with: url) { tmpURL, response, error in
            doneFlag.markDone()
            let httpOK = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
            guard let tmpURL, error == nil, httpOK else {
                DispatchQueue.main.async {
                    DiagLog.log("更新下載失敗：\(error?.localizedDescription ?? "HTTP 狀態異常")")
                    NSSound.beep()
                }
                return
            }
            let fm = FileManager.default
            let dest = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads")
                .appendingPathComponent(url.lastPathComponent)
            do {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: tmpURL, to: dest)
                DispatchQueue.main.async {
                    DiagLog.log("更新已下載：\(dest.path)")
                    NSWorkspace.shared.activateFileViewerSelecting([dest])
                    NSWorkspace.shared.open(dest)
                }
            } catch {
                // 移動失敗（跨磁碟等）：退回複製
                do {
                    try fm.copyItem(at: tmpURL, to: dest)
                    DispatchQueue.main.async {
                        DiagLog.log("更新已下載：\(dest.path)")
                        NSWorkspace.shared.activateFileViewerSelecting([dest])
                        NSWorkspace.shared.open(dest)
                    }
                } catch {
                    DispatchQueue.main.async {
                        DiagLog.log("更新儲存失敗：\(error.localizedDescription)")
                        NSSound.beep()
                    }
                }
            }
        }
        // 進度回報（downloadTask 進度透過 Progress 物件觀察）
        if let handler = progressHandler {
            let progress = task.progress
            DispatchQueue.global(qos: .utility).async {
                while !doneFlag.isDone && !task.progress.isFinished && !task.progress.isCancelled {
                    let f = progress.totalUnitCount > 0 ? Float(progress.fractionCompleted) : 0
                    DispatchQueue.main.async {
                        if !doneFlag.isDone { handler(f) }
                    }
                    Thread.sleep(forTimeInterval: 0.2)
                }
                DispatchQueue.main.async { handler(1) }
            }
        }
        task.resume()
    }
}
