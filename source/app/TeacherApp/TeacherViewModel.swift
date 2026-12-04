import AppKit
import CoreWLAN
import Foundation
import Network
import ScreenCaptureKit

/// 非隔離（Non-isolated）高速影音分發路由器：
/// 讓背景硬體編碼佇列與音訊採集佇列在完全不觸碰 `@MainActor` 的前提下，
/// 對單次封裝好的緩衝執行多裝置零拷貝分發，徹底消除多機連線時的執行緒競爭與重複記憶體拷貝。
private final class BroadcastRouter {
    private let lock = NSLock()
    private var isActive = false
    private var useMulticast = false
    private var useRelayFZT2 = false
    private var targets: [PeerConnection] = []
    private var primaryTargets: [PeerConnection] = []
    private var secondaryTargets: [PeerConnection] = []
    private var directTargets: [PeerConnection] = []
    private var primarySeq: UInt32 = 0
    private var secondarySeq: UInt32 = 0
    private var chimeTargets: [PeerConnection] = []
    private var chimeWindowUntil: CFAbsoluteTime = 0

    let multicastVideo = MulticastTransport()
    let multicastAudio = MulticastTransport()

    // 壓測統計批次累加（避免每幀產生 Task { @MainActor }）
    private var batchFrames: Int = 0
    private var batchBytes: Int = 0
    private var lastBatchFlushTime: CFAbsoluteTime = 0

    func updateRouting(active: Bool,
                       useMulticast: Bool,
                       useRelayFZT2: Bool = false,
                       targets: [PeerConnection],
                       primaryTargets: [PeerConnection] = [],
                       secondaryTargets: [PeerConnection] = [],
                       directTargets: [PeerConnection] = []) {
        lock.lock()
        self.isActive = active
        self.useMulticast = useMulticast
        self.useRelayFZT2 = useRelayFZT2
        self.targets = targets
        self.primaryTargets = primaryTargets
        self.secondaryTargets = secondaryTargets
        self.directTargets = directTargets
        lock.unlock()
    }

    /// 供待機狀態（尚未開始廣播畫面時）一鍵發送喇叭測試音使用
    func armStandbyChimeTargets(_ peers: [PeerConnection], duration: TimeInterval = 1.5) {
        lock.lock()
        self.chimeTargets = peers
        self.chimeWindowUntil = CFAbsoluteTimeGetCurrent() + duration
        lock.unlock()
    }

    func clear() {
        lock.lock()
        isActive = false
        useRelayFZT2 = false
        targets.removeAll()
        primaryTargets.removeAll()
        secondaryTargets.removeAll()
        directTargets.removeAll()
        chimeTargets.removeAll()
        chimeWindowUntil = 0
        primarySeq = 0
        secondarySeq = 0
        batchFrames = 0
        batchBytes = 0
        lock.unlock()
        multicastVideo.stop()
        multicastAudio.stop()
    }

    private func recordStressSample(bytes: Int) {
        lock.lock()
        batchFrames += 1
        batchBytes += bytes
        let now = CFAbsoluteTimeGetCurrent()
        var flushFrames = 0
        var flushBytes = 0
        if now - lastBatchFlushTime >= 0.5 {
            flushFrames = batchFrames
            flushBytes = batchBytes
            batchFrames = 0
            batchBytes = 0
            lastBatchFlushTime = now
        }
        lock.unlock()

        if flushFrames > 0 {
            Task { @MainActor in
                StressTestManager.shared.recordFrameBatch(frames: flushFrames, bytes: flushBytes)
            }
        }
    }

    func distributeVideo(_ frameData: Data) {
        lock.lock()
        guard isActive, !useRelayFZT2 else {
            lock.unlock()
            return
        }
        let multicast = useMulticast
        let currentTargets = targets
        let seq = primarySeq
        primarySeq &+= 1
        lock.unlock()

        recordStressSample(bytes: frameData.count)

        // 統一封裝 FZT2（攜帶單調微秒採集時間戳，與 FZS2 音訊共用時鐘實現 ±12ms 影音同步）
        let isH264 = frameData.count >= 5 && frameData.prefix(4).elementsEqual(MulticastTransport.videoMagic)
        let isKeyframe = isH264 ? (frameData[frameData.startIndex + 4] == 1) : true
        let fzt2Wire = RelayFramePacket(
            tier: .primary,
            seq: seq,
            timestampUs: RelayFramePacket.nowMicros(),
            innerFZHV: frameData
        ).pack()

        if multicast {
            multicastVideo.send(fzt2Wire)
        } else if !currentTargets.isEmpty {
            for target in currentTargets {
                target.sendPrepackedFrame(fzt2Wire, isKeyframe: isKeyframe, isH264: isH264)
            }
        }
    }

    /// 兩級中繼分層同播路由器：
    /// - `primary`（>=1080p）封裝為 `FZT2(tier=0)` 並送往受保護主通道（及健康次通道）
    /// - `secondary`（720p）僅於次通道降規時封裝為 `FZT2(tier=1)` 送往降規中繼，完全不影響主通道與音訊
    func distributeSimulcastVideo(tier: StreamTier, fzhvData: Data) {
        lock.lock()
        guard isActive, !useMulticast, useRelayFZT2 else {
            lock.unlock()
            return
        }
        let pTargets = primaryTargets
        let sTargets = secondaryTargets
        let dTargets = directTargets
        let seq: UInt32
        if tier == .primary {
            seq = primarySeq
            primarySeq &+= 1
        } else {
            seq = secondarySeq
            secondarySeq &+= 1
        }
        lock.unlock()

        let isH264 = fzhvData.count >= 5 && fzhvData.prefix(4).elementsEqual(MulticastTransport.videoMagic)
        let isKeyframe = isH264 ? (fzhvData[fzhvData.startIndex + 4] == 1) : true

        if tier == .primary {
            recordStressSample(bytes: fzhvData.count)
            if !pTargets.isEmpty {
                let fzt2Wire = RelayFramePacket(
                    tier: .primary,
                    seq: seq,
                    timestampUs: RelayFramePacket.nowMicros(),
                    innerFZHV: fzhvData
                ).pack()
                for target in pTargets {
                    target.sendPrepackedFrame(fzt2Wire, isKeyframe: isKeyframe, isH264: isH264)
                }
            }
            if !dTargets.isEmpty {
                let packed = PeerConnection.packWireFrame(fzhvData)
                for target in dTargets {
                    target.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
                }
            }
        } else if !sTargets.isEmpty {
            let fzt2Wire = RelayFramePacket(
                tier: .secondary,
                seq: seq,
                timestampUs: RelayFramePacket.nowMicros(),
                innerFZHV: fzhvData
            ).pack()
            for target in sTargets {
                target.sendPrepackedFrame(fzt2Wire, isKeyframe: isKeyframe, isH264: isH264)
            }
        }
    }

    /// 分發單次封裝好的 SoundCast v2 (`FZS2`, 1456 bytes) 音訊封包：
    /// - 組播模式直走單一 UDP 資料報（< MTU 零分片）
    /// - 單播 / 中繼模式直接在既有主 WebSocket (`PeerConnection`) 非隊頭阻塞多工傳送
    func distributeSoundCast(_ packetData: Data) {
        lock.lock()
        let active = isActive
        let multicast = useMulticast
        let activeTargets = useRelayFZT2 ? (primaryTargets + secondaryTargets + directTargets) : targets
        let standbyTargets = (!active && CFAbsoluteTimeGetCurrent() <= chimeWindowUntil) ? chimeTargets : []
        lock.unlock()

        if active {
            if multicast {
                multicastAudio.send(packetData)
            } else {
                for target in activeTargets {
                    target.sendSoundCast(packetData)
                }
            }
        } else if !standbyTargets.isEmpty {
            for target in standbyTargets {
                target.sendSoundCast(packetData)
            }
        }
    }
}

/// 教師端視圖模型：Bonjour 裝置發現、多裝置連線管理、零拷貝高清廣播與命令同步。
@MainActor
final class TeacherViewModel: ObservableObject {
    @Published var peers: [StudentPeer] = [] {
        didSet {
            guard !isSuppressingPeerSync else { return }
            let oldKey = oldValue.map { "\($0.id):\($0.isSelected):\($0.isOnline):\($0.role.rawValue)" }
            let newKey = peers.map { "\($0.id):\($0.isSelected):\($0.isOnline):\($0.role.rawValue)" }
            if oldKey != newKey {
                electAndAssignRelays()
                if broadcastActive {
                    syncActiveBroadcastTargets()
                }
            }
        }
    }
    @Published var broadcastActive = false
    /// 多級中繼拓撲狀態（最多支援 4 台舞台中繼 `1 → 4 Relays → 50 Students`，Relay 1 為主通道永久保護 ≥1080p/2K）
    @Published var primaryRelayID: String? = nil
    @Published var secondaryRelayID: String? = nil
    @Published var extraRelayIDs: [String] = []
    @Published var relayTopologySummary: String = "直接廣播模式"
    @Published var relayTelemetries: [String: RelayTelemetryPayload] = [:]

    var activeRelayIDs: [String] {
        let ordered: [String] = [primaryRelayID, secondaryRelayID].compactMap { $0 } + extraRelayIDs
        var seen = Set<String>()
        return ordered.filter { id in
            guard !seen.contains(id) else { return false }
            seen.insert(id)
            guard let peer = peers.first(where: { $0.id == id && $0.role == .relay && $0.isOnline && $0.isSelected }),
                  connections[peer.id] != nil else {
                return false
            }
            return true
        }
    }

    var isRelayTopologyActive: Bool {
        !activeRelayIDs.isEmpty
    }

    var effectiveUseMulticast: Bool {
        isRelayTopologyActive ? false : (DeviceLimit.transportMode == .udp)
    }
    /// 廣播啟動失敗訊息（如未授權屏幕錄製），用於介面顯示權限指引。
    @Published var broadcastError: String?
    @Published var log: [String] = []
    /// 自動更新檢查結果（非 nil 代表 GitHub 有新版本）。
    @Published var updateAvailable: UpdateChecker.UpdateInfo?
    /// 各學生端即時網路延遲（ms），由 ping/pong 測得（批次合併更新減少多機 UI 重繪）。
    @Published var latencies: [String: Int] = [:]
    @Published var availableDisplays: [DisplayDescriptor] = []
    @Published var selectedDisplayIndex: Int = 0

    /// 是否處於鎖定狀態（教師端下發 lock 後為 true）
    @Published var isLocked = false
    /// 即時廣播畫面縮圖預覽（供 Studio UI 呈現）
    @Published var previewImage: NSImage?
    /// 廣播持續時間（秒）
    @Published var broadcastDuration: TimeInterval = 0
    /// 延遲歷史數據（供 Studio Sparkline 即時圖表繪製）
    @Published var latencyHistory: [Double] = [16, 14, 15, 18, 16, 15, 19, 16, 17, 16]
    /// 當前連線的 Wi-Fi 名稱（動態偵測）
    @Published var currentWiFiName: String = WiFiMonitor.getCurrentSSID()
    /// 是否已獲得螢幕錄製權限
    @Published var hasScreenRecordingPermission: Bool = CGPreflightScreenCaptureAccess()
    /// 是否正在檢查更新
    @Published var isCheckingUpdate: Bool = false
    /// 手動檢查更新狀態文字
    @Published var updateCheckStatusText: String? = nil
    @Published var isDownloadingUpdate: Bool = false
    @Published var updateDownloadProgress: Double = 0.0
    @Published var stagedUpdateAppURL: URL? = nil
    /// 系統音訊輸入即時電平（0.0 ... 1.0，供教師端音訊指示燈顯示）
    @Published var audioInputLevel: Float = 0

    /// 即時串流資訊標籤（供 Studio 頂欄與狀態卡顯示真實 Retina 解析度與碼率）
    var streamResolutionText: String {
        broadcastActive ? "\(broadcaster.activeWidth)×\(broadcaster.activeHeight) (\(broadcaster.activeFPS)fps)" : "Retina Adaptive"
    }
    var streamFPSText: String {
        broadcastActive ? "\(broadcaster.activeFPS)" : "30/60"
    }
    var streamBitrateText: String {
        broadcastActive ? String(format: "%.1f Mbps", broadcaster.activeBitrateMbps) : "Adaptive"
    }

    private var broadcastTimer: Timer?
    private var broadcastKeepAliveEngaged = false
    private var standbyPreviewTimer: Timer?
    private var wifiRefreshTimer: Timer?
    private var wiFiMonitor: WiFiMonitor?

    private var browser: PeerBrowser?
    private var connections: [String: PeerConnection] = [:]       // studentID -> unified command/video/audio connection
    private var activeStreamingIDs: Set<String> = []
    /// 重連狀態追蹤：studentID -> (endpoint, retryCount, timer)
    private var reconnectionState: [String: (NWEndpoint, Int, Timer?)] = [:]
    private let broadcaster = ScreenBroadcaster()
    private let router = BroadcastRouter()
    /// AP 組播探測（吞吐測試工具）
    private let multicastProbe = MulticastTransport()
    /// 探測報告：studentID -> 最新統計文字
    @Published var probeResults: [String: String] = [:]
    /// 探測進行中
    @Published var probeRunning = false
    private var probeThread: Thread?
    private var probeSeq: UInt32 = 0
    private var pingTimer: Timer?
    private var pendingLatencyUpdates: [String: Int] = [:]
    private var latencyFlushScheduled = false
    private var isSuppressingPeerSync = false
    private var lastPeerKeyframeRequestTime: [String: CFAbsoluteTime] = [:]
    private var lastSentRelayAssignments: [String: RelayAssignPayload] = [:]
    private var lockSyncedPeerIDs: Set<String> = []
    private var prevRelayCongestionCount: [String: UInt64] = [:]
    private var relayUplinkCongestionHits: [String: [CFAbsoluteTime]] = [:]
    private var relayCleanStreak: [String: Int] = [:]
    private var relayHighLatencyStreak: [String: Int] = [:]
    private var relayLastDegradedAt: [String: CFAbsoluteTime] = [:]

    private let teacherDeviceID: String = {
        if let saved = UserDefaults.standard.string(forKey: "teacher.deviceID") { return saved }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: "teacher.deviceID")
        return fresh
    }()

    /// alpha 除錯開關：以 `--autobroadcast` 啟動時，發現首台學生端即自動全選並開始廣播；`--autochime` 同步觸發測試和弦。
    private let autoBroadcast = CommandLine.arguments.contains("--autobroadcast")
    private let autoChime = CommandLine.arguments.contains("--autochime")
    private var autoBroadcastAttempted = false

    init() {
        let routerRef = router
        broadcaster.onFrame = { frameData in
            routerRef.distributeVideo(frameData)
        }
        broadcaster.onSimulcastFrame = { tier, fzhvData in
            routerRef.distributeSimulcastVideo(tier: tier, fzhvData: fzhvData)
        }
#if !FOCUSIN_STABLE
        broadcaster.onSoundCastPacket = { packetData in
            routerRef.distributeSoundCast(packetData)
        }
        broadcaster.onAudioLevel = { [weak self] level in
            Task { @MainActor in
                self?.audioInputLevel = level
            }
        }
#endif
        startDiscovery()
        checkForUpdates()
        startPingLoop()
        refreshDisplays()
        checkScreenRecordingPermission()
        refreshWiFiName()
        startWiFiMonitoring()
        startStandbyPreviewLoop()
        StressTestManager.shared.bind(viewModel: self)
        broadcaster.onPreviewImage = { [weak self] img in
            Task { @MainActor in
                self?.previewImage = img
            }
        }
    }

    func refreshDisplays() {
        Task {
            let displays = await broadcaster.refreshDisplays()
            self.availableDisplays = displays
            if !displays.isEmpty && selectedDisplayIndex >= displays.count {
                selectedDisplayIndex = 0
            }
        }
    }

    func selectDisplay(at index: Int) {
        guard index >= 0 && index < availableDisplays.count else { return }
        selectedDisplayIndex = index
        let target = availableDisplays[index]
        broadcaster.selectedDisplayID = target.id
        if broadcastActive {
            Task {
                do {
                    try await broadcaster.switchDisplay(to: target.id)
                    let payload = "\(target.index),\(target.id)"
                    send(CommandMessage(type: .switchDisplay, payload: payload))
                    appendLog("已切換廣播顯示器至：\(target.name)")
                } catch {
                    appendLog("切換顯示器失敗：\(error.localizedDescription)")
                }
            }
        } else {
            Task {
                await captureStandbyPreview()
            }
        }
    }

    // MARK: - 螢幕錄製權限與即時預覽

    func checkScreenRecordingPermission() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    }

    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.checkScreenRecordingPermission()
            Task { await self?.captureStandbyPreview() }
        }
    }

    func startStandbyPreviewLoop() {
        standbyPreviewTimer?.invalidate()
        standbyPreviewTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.captureStandbyPreview()
            }
        }
        Task { @MainActor in
            await captureStandbyPreview()
        }
    }

    func stopStandbyPreviewLoop() {
        standbyPreviewTimer?.invalidate()
        standbyPreviewTimer = nil
    }

    func captureStandbyPreview() async {
        checkScreenRecordingPermission()
        guard hasScreenRecordingPermission else { return }
        guard !broadcastActive else { return }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !content.displays.isEmpty else { return }

            let targetDisplay = content.displays.first(where: { [weak self] d in
                guard let self = self else { return false }
                if let selID = self.broadcaster.selectedDisplayID {
                    return d.displayID == selID
                }
                return true
            }) ?? content.displays[0]

            let myPID = ProcessInfo.processInfo.processIdentifier
            let filter: SCContentFilter
            if let myApp = content.applications.first(where: { $0.processID == myPID }) {
                filter = SCContentFilter(display: targetDisplay, excludingApplications: [myApp], exceptingWindows: [])
            } else {
                let myWindows = content.windows.filter { $0.owningApplication?.processID == myPID }
                filter = SCContentFilter(display: targetDisplay, excludingWindows: myWindows)
            }
            let config = SCStreamConfiguration()
            config.width = 720
            let aspect = Double(targetDisplay.height) / Double(max(targetDisplay.width, 1))
            config.height = max(Int(720.0 * aspect) & ~1, 100)
            config.showsCursor = true

            let cgImg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
            self.previewImage = nsImg
        } catch {
            if (error as NSError).code == -3801 {
                self.hasScreenRecordingPermission = false
            }
        }
    }

    // MARK: - Wi-Fi 名稱動態檢測

    func startWiFiMonitoring() {
        let monitor = WiFiMonitor()
        monitor.onWiFiChange = { [weak self] newName in
            Task { @MainActor in
                if self?.currentWiFiName != newName {
                    self?.currentWiFiName = newName
                }
            }
        }
        self.wiFiMonitor = monitor

        wifiRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshWiFiName()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wifiRefreshTimer = timer
    }

    func refreshWiFiName() {
        let name = WiFiMonitor.getCurrentSSID()
        if self.currentWiFiName != name {
            self.currentWiFiName = name
        }
    }

    // MARK: - 即時延遲（ping/pong 批次更新，降低多機重繪開銷）

    private func startPingLoop() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pingAll() }
        }
    }

    private func pingAll() {
        let stamp = String(Date().timeIntervalSinceReferenceDate)
        let msg = CommandMessage(type: .ping, payload: stamp)
        for connection in connections.values {
            connection.send(msg)
        }
    }

    var averageLatency: Int {
        guard !latencies.isEmpty else { return 0 }
        let sum = latencies.values.reduce(0, +)
        return max(sum / latencies.count, 0)
    }

    private func scheduleLatencyFlush() {
        guard !latencyFlushScheduled else { return }
        latencyFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.latencyFlushScheduled = false
            guard !self.pendingLatencyUpdates.isEmpty else { return }
            for (k, v) in self.pendingLatencyUpdates {
                self.latencies[k] = v
            }
            self.pendingLatencyUpdates.removeAll(keepingCapacity: true)
            self.updateLatencyHistory()
        }
    }

    private func updateLatencyHistory() {
        guard !latencies.isEmpty else { return }
        let avg = Double(averageLatency)
        latencyHistory.append(avg)
        if latencyHistory.count > 30 {
            latencyHistory.removeFirst(latencyHistory.count - 30)
        }
    }

    // MARK: - 多裝置連線與重連自愈邏輯

    private func wirePeerCallbacks(_ connection: PeerConnection, id: String, endpoint: NWEndpoint) {
        let broadcasterRef = broadcaster
        connection.onKeyframeNeeded = { [weak self, weak broadcasterRef] in
            broadcasterRef?.requestCongestionKeyframe()
            Task { @MainActor [weak self] in
                self?.handleRelayUplinkCongestion(id: id)
            }
        }
        connection.onStateChange = { [weak self, weak connection] state in
            guard case .ready = state, let self, let connection else { return }
            if case .hostPort(let host, let port)? = connection.connection.currentPath?.remoteEndpoint {
                let rawHost = Self.cleanHostString("\(host)")
                let rawPort = port.rawValue
                Task { @MainActor [weak self] in
                    self?.updateResolvedEndpoint(id: id, host: rawHost, port: rawPort)
                }
            }
        }
        connection.onCommand = { [weak self] message in
            Task { @MainActor in self?.handle(message, from: id) }
        }
        connection.onConnectionLost = { [weak self] in
            Task { @MainActor in
                self?.handleConnectionLost(id: id, endpoint: endpoint)
            }
        }
    }

    private static func cleanHostString(_ raw: String) -> String {
        if let pct = raw.firstIndex(of: "%") {
            return String(raw[..<pct])
        }
        return raw
    }

    private func updateResolvedEndpoint(id: String, host: String, port: UInt16) {
        guard !host.isEmpty, port > 0 else { return }
        guard let idx = peers.firstIndex(where: { $0.id == id }) else { return }
        let changed = (peers[idx].hostAddress != host) || (peers[idx].listenPort == nil)
        guard changed else { return }
        isSuppressingPeerSync = true
        peers[idx].hostAddress = host
        if peers[idx].listenPort == nil {
            peers[idx].listenPort = port
        }
        isSuppressingPeerSync = false
        if peers[idx].role == .student && isRelayTopologyActive {
            electAndAssignRelays()
        }
    }

    /// 排程重連，使用快速平滑退避（1s, 2s, 4s, 8s, 15s...）確保課堂 Wi-Fi 瞬斷秒級恢復
    private func scheduleReconnect(for id: String, name: String, endpoint: NWEndpoint) {
        let (_, retryCount, existingTimer) = reconnectionState[id] ?? (endpoint, 0, nil)
        existingTimer?.invalidate()

        if connections[id] != nil {
            reconnectionState.removeValue(forKey: id)
            return
        }

        let nextRetry = min(retryCount + 1, 12)
        let delay = min(pow(1.8, Double(nextRetry - 1)), 15.0)

        appendLog("排程重連 \(name)（第 \(nextRetry) 次，\(String(format: "%.1f", delay)) 秒後）")

        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.attemptReconnect(id: id, endpoint: endpoint, retryCount: nextRetry)
            }
        }
        reconnectionState[id] = (endpoint, nextRetry, timer)
    }

    private func attemptReconnect(id: String, endpoint: NWEndpoint, retryCount: Int) {
        guard connections[id] == nil else {
            reconnectionState.removeValue(forKey: id)
            return
        }
        reconnectionState[id]?.2?.invalidate()

        let connection = PeerConnection(connectTo: endpoint)
        wirePeerCallbacks(connection, id: id, endpoint: endpoint)
        connection.start()
        connections[id] = connection
        connection.send(CommandMessage.hello(role: .teacher, senderID: teacherDeviceID, senderName: "TeacherApp"))
    }

    private func handleConnectionLost(id: String, endpoint: NWEndpoint) {
        let peerName = peers.first(where: { $0.id == id })?.name ?? id
        StressTestManager.shared.recordDisconnect(peerName: peerName)

        connections[id]?.onConnectionLost = nil
        connections.removeValue(forKey: id)?.close()
        let wasStreaming = activeStreamingIDs.remove(id) != nil
        latencies.removeValue(forKey: id)
        lastPeerKeyframeRequestTime.removeValue(forKey: id)
        relayTelemetries.removeValue(forKey: id)
        lastSentRelayAssignments.removeValue(forKey: id)
        lockSyncedPeerIDs.remove(id)
        prevRelayCongestionCount.removeValue(forKey: id)
        relayUplinkCongestionHits.removeValue(forKey: id)
        relayCleanStreak.removeValue(forKey: id)
        relayHighLatencyStreak.removeValue(forKey: id)
        relayLastDegradedAt.removeValue(forKey: id)

        // 保留教師原本的勾選狀態（isSelected 不清空！），僅標記離線，重連成功後自動恢復廣播與鎖屏
        var wasSelectedOnline = false
        isSuppressingPeerSync = true
        if let idx = peers.firstIndex(where: { $0.id == id }) {
            wasSelectedOnline = peers[idx].isSelected && peers[idx].isOnline
            peers[idx].isOnline = false
            peers[idx].assignedRelayID = nil
        }
        isSuppressingPeerSync = false

        electAndAssignRelays()
        if broadcastActive && (wasStreaming || wasSelectedOnline) {
            syncActiveBroadcastTargets()
        }
        scheduleReconnect(for: id, name: peerName, endpoint: endpoint)
    }

    /// 學生上線或重連握手完成：自動同步鎖屏與正在進行的廣播串流
    private func markPeerOnline(id: String, name: String? = nil) {
        let wasReconnecting = reconnectionState[id] != nil
        reconnectionState[id]?.2?.invalidate()
        reconnectionState.removeValue(forKey: id)

        var resolvedName = name ?? id
        var isPeerSelected = false
        isSuppressingPeerSync = true
        if let idx = peers.firstIndex(where: { $0.id == id }) {
            if let name, !name.isEmpty {
                peers[idx].name = name
            }
            resolvedName = peers[idx].name
            peers[idx].isOnline = true
            isPeerSelected = peers[idx].isSelected
        }
        isSuppressingPeerSync = false

        if wasReconnecting {
            StressTestManager.shared.recordReconnect(peerName: resolvedName)
            appendLog("\(resolvedName) 重連成功")
        }

        if isPeerSelected {
            if isLocked && !lockSyncedPeerIDs.contains(id) {
                let assignedActive = peers.first(where: { $0.id == id })?.assignedRelayID
                if assignedActive == nil || !activeRelayIDs.contains(assignedActive!) {
                    lockSyncedPeerIDs.insert(id)
                    send(CommandMessage(type: .lock), to: [id])
                }
            }
            if broadcastActive {
                syncActiveBroadcastTargets()
            }
        }
    }

    // MARK: - 自動更新

    private func checkForUpdates() {
        UpdateChecker.checkForUpdate { [weak self] info, _ in
            guard let self, let info else { return }
            self.updateAvailable = info
            self.appendLog("發現新版本（\(info.version)），可前往 GitHub 下載")
        }
    }

    func checkForUpdatesManually() {
        isCheckingUpdate = true
        updateCheckStatusText = "正在檢查更新…"
        appendLog("正在檢查更新…")
        UpdateChecker.checkForUpdate { [weak self] info, isLatest in
            guard let self else { return }
            self.isCheckingUpdate = false
            if let info {
                self.updateAvailable = info
                self.updateCheckStatusText = "發現新版本（\(info.version)）"
                self.appendLog("發現新版本（\(info.version)）")
            } else if isLatest {
                self.updateCheckStatusText = "目前已是最新版本（\(UpdateChecker.localDisplayVersion)）"
                self.appendLog("已是最新版本（\(UpdateChecker.localDisplayVersion)）")
            } else {
                self.updateCheckStatusText = "檢查失敗（無法連線 GitHub）"
                self.appendLog("檢查失敗（無法連線 GitHub）")
            }
        }
    }

    func startInPlaceUpdate() {
        guard let info = updateAvailable, let url = URL(string: info.url), !isDownloadingUpdate else { return }
        isDownloadingUpdate = true
        stagedUpdateAppURL = nil
        appendLog("開始下載更新套件（\(info.version)）...")
        UpdateChecker.downloadAndPrepareInPlaceUpdate(from: url) { [weak self] progress, statusText in
            self?.updateDownloadProgress = progress
            self?.updateCheckStatusText = statusText
        } completion: { [weak self] result in
            guard let self else { return }
            self.isDownloadingUpdate = false
            switch result {
            case .success(let stagedURL):
                self.stagedUpdateAppURL = stagedURL
                self.updateCheckStatusText = "更新已就緒，點擊「立即重啟」即可完成更新"
                self.appendLog("更新已解壓就緒：\(stagedURL.path)")
            case .failure(let error):
                self.stagedUpdateAppURL = nil
                self.updateCheckStatusText = "更新準備失敗：\(error.localizedDescription)"
                self.appendLog("更新準備失敗：\(error.localizedDescription)")
            }
        }
    }

    func restartAndApplyUpdate() {
        guard let staged = stagedUpdateAppURL else { return }
        appendLog("正在啟動就地更新腳本並重啟...")
        do {
            try UpdateChecker.restartAndApplyUpdate(stagedAppURL: staged)
        } catch {
            appendLog("重啟更新失敗：\(error.localizedDescription)")
        }
    }

    // MARK: - 發現與連線

    private func startDiscovery() {
        let browser = PeerBrowser()
        browser.onPeerDiscovered = { [weak self] discovered in
            Task { @MainActor in
                self?.connect(to: discovered.endpoint, name: discovered.name, role: discovered.role)
                if let self, self.autoBroadcast, !self.autoBroadcastAttempted, !self.peers.isEmpty {
                    self.autoBroadcastAttempted = true
                    for i in self.peers.indices { self.peers[i].isSelected = true }
                    self.appendLog("自動廣播模式已開啟（--autobroadcast）")
                    self.startBroadcast()
                }
            }
        }
        browser.onPeerLost = { [weak self] endpoint in
            Task { @MainActor in self?.dropPeer(matching: endpoint) }
        }
        browser.start()
        self.browser = browser
        appendLog("正在搜索學生端（\(PeerTransport.serviceType)）…")
    }

    /// 供測試與顯式主機埠號直接連線（無須等待 mDNS）。
    func connectDirect(host: String,
                       port: UInt16,
                       name: String,
                       role: PeerNodeRole = .student,
                       selected: Bool = true) {
        let ep = PeerTransport.endpoint(host: host, port: port)
        connect(to: ep, name: name, role: role, explicitHost: host, explicitPort: port, explicitSelected: selected)
    }

    private func connect(to endpoint: NWEndpoint,
                         name: String,
                         role: PeerNodeRole = .student,
                         explicitHost: String? = nil,
                         explicitPort: UInt16? = nil,
                         explicitSelected: Bool? = nil) {
        let endpointKey = endpoint.debugDescription
        if let existingIdx = peers.firstIndex(where: { $0.endpoint.debugDescription == endpointKey || $0.name == name }) {
            let existingID = peers[existingIdx].id
            if let existingConn = connections[existingID],
               !existingConn.isClosedState,
               peers[existingIdx].endpoint == endpoint {
                if peers[existingIdx].role != role {
                    isSuppressingPeerSync = true
                    peers[existingIdx].role = role
                    if role == .relay {
                        peers[existingIdx].isSelected = true
                    }
                    isSuppressingPeerSync = false
                    electAndAssignRelays()
                    if broadcastActive {
                        syncActiveBroadcastTargets()
                    }
                }
                return
            }
            connections[existingID]?.onConnectionLost = nil
            connections[existingID]?.close()
            activeStreamingIDs.remove(existingID)
            lockSyncedPeerIDs.remove(existingID)
            reconnectionState[existingID]?.2?.invalidate()
            reconnectionState.removeValue(forKey: existingID)

            isSuppressingPeerSync = true
            peers[existingIdx].endpoint = endpoint
            peers[existingIdx].role = role
            if let explicitHost { peers[existingIdx].hostAddress = explicitHost }
            if let explicitPort { peers[existingIdx].listenPort = explicitPort }
            if role == .relay { peers[existingIdx].isSelected = true }
            isSuppressingPeerSync = false

            let connection = PeerConnection(connectTo: endpoint)
            wirePeerCallbacks(connection, id: existingID, endpoint: endpoint)
            connection.start()
            connections[existingID] = connection
            connection.send(CommandMessage.hello(role: .teacher, senderID: teacherDeviceID, senderName: "TeacherApp"))
            appendLog("重新連線節點: \(peers[existingIdx].name)")
            return
        }

        if peers.count >= DeviceLimit.currentLimit {
            appendLog("⚠️ 已達裝置上限（\(DeviceLimit.currentLimit) 台），忽略 \(name)")
            return
        }

        let id = UUID().uuidString
        let connection = PeerConnection(connectTo: endpoint)
        wirePeerCallbacks(connection, id: id, endpoint: endpoint)
        connection.start()
        connections[id] = connection
        connection.send(CommandMessage.hello(role: .teacher, senderID: teacherDeviceID, senderName: "TeacherApp"))
        // 若目前已在「全選廣播」中，中繼節點自動勾選，學生端依 autoBroadcast/autoChime 或明確參數決定
        let autoSelect = explicitSelected ?? (role == .relay || autoBroadcast || autoChime)
        isSuppressingPeerSync = true
        peers.append(StudentPeer(
            id: id,
            name: name,
            endpoint: endpoint,
            isSelected: autoSelect,
            isOnline: true,
            role: role,
            hostAddress: explicitHost,
            listenPort: explicitPort
        ))
        isSuppressingPeerSync = false
        electAndAssignRelays()
    }

    private func handle(_ message: CommandMessage, from id: String) {
        switch message.type {
        case .hello:
            let reg = RelayRegisterPayload.decode(from: message.payload, fallbackSenderID: message.senderID, fallbackSenderName: message.senderName)
            let resolvedRole = reg?.role ?? message.declaredRole
            var isRelay = false
            isSuppressingPeerSync = true
            if let idx = peers.firstIndex(where: { $0.id == id }) {
                if let resolvedRole {
                    peers[idx].role = resolvedRole
                    if resolvedRole == .relay {
                        peers[idx].isSelected = true
                    }
                }
                if let port = reg?.listenPort, port > 0 {
                    peers[idx].listenPort = port
                }
                isRelay = (peers[idx].role == .relay)
            }
            isSuppressingPeerSync = false

            send(CommandMessage.helloAck(role: .teacher, senderID: teacherDeviceID, senderName: "TeacherApp"), to: [id])
            if isRelay {
                send(CommandMessage.relayRegister(
                    RelayRegisterPayload(role: .teacher, nodeID: teacherDeviceID, nodeName: "TeacherApp"),
                    senderID: teacherDeviceID,
                    senderName: "TeacherApp"
                ), to: [id])
            }
            markPeerOnline(id: id, name: message.senderName)
            electAndAssignRelays()
            if broadcastActive {
                syncActiveBroadcastTargets()
            }
            appendLog("\(isRelay ? "中繼節點" : "學生")上線: \(message.senderName)（共 \(peers.filter(\.isOnline).count) 台在線）")
#if !FOCUSIN_STABLE
            if autoChime && !isRelay {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.sendTestAudioChime()
                }
            }
#endif
        case .helloAck:
            if let declared = message.declaredRole {
                isSuppressingPeerSync = true
                if let idx = peers.firstIndex(where: { $0.id == id }) {
                    peers[idx].role = declared
                    if declared == .relay {
                        peers[idx].isSelected = true
                    }
                }
                isSuppressingPeerSync = false
            }
            markPeerOnline(id: id, name: message.senderName.isEmpty ? nil : message.senderName)
            electAndAssignRelays()
            if broadcastActive {
                syncActiveBroadcastTargets()
            }
        case .relayTelemetry:
            if let telemetry = CommandMessage.decodeJSONPayload(RelayTelemetryPayload.self, from: message.payload) {
                relayTelemetries[id] = telemetry
                isSuppressingPeerSync = true
                if let idx = peers.firstIndex(where: { $0.id == id }) {
                    peers[idx].downstreamCount = telemetry.downstreamCount
                }
                isSuppressingPeerSync = false
                evaluateRelayTelemetryCongestion(id: id, telemetry: telemetry)
                refreshRelayTopologySummary()
            }
        case .wipeResult:
            let name = peers.first(where: { $0.id == id })?.name ?? "學生"
            appendLog("\(name) 回報：\(message.payload ?? "")")
        case .pong:
            if let payload = message.payload, let stamp = Double(payload) {
                let rtt = max(Int((Date().timeIntervalSinceReferenceDate - stamp) * 1000), 0)
                pendingLatencyUpdates[id] = rtt
                scheduleLatencyFlush()
                evaluateRelayPongLatency(id: id, rttMs: rtt)
            }
        case .multicastProbeReport:
            let name = peers.first(where: { $0.id == id })?.name ?? "學生"
            if let payload = message.payload {
                probeResults[name] = payload
            }
        case .requestKeyframe:
            guard broadcastActive, activeStreamingIDs.contains(id) else { break }
            let now = CFAbsoluteTimeGetCurrent()
            if let last = lastPeerKeyframeRequestTime[id], now - last < 1.5 {
                break
            }
            lastPeerKeyframeRequestTime[id] = now
            broadcaster.requestCongestionKeyframe()
        default:
            break
        }
    }

    // MARK: - 多級中繼選舉與 50 台負載均衡 (1 -> 2~4 Relays -> 50 Students)

    func electAndAssignRelays() {
        let candidateRelays = peers.filter { $0.role == .relay && $0.isOnline && $0.isSelected && connections[$0.id] != nil }
        let candidateIDs = Set(candidateRelays.map(\.id))

        // Primary Protection：若原本的 Relay 1 仍在線則保留，避免不必要切換
        let nextPrimary: String? = {
            if let cur = primaryRelayID, candidateIDs.contains(cur) {
                return cur
            }
            return candidateRelays.first?.id
        }()

        let nextSecondary: String? = {
            if let cur = secondaryRelayID, cur != nextPrimary, candidateIDs.contains(cur) {
                return cur
            }
            return candidateRelays.first(where: { $0.id != nextPrimary })?.id
        }()

        // 50 台場景支援最多 4 台舞台中繼（每台僅負擔 ~12~13 名學生，穩定輸出 2K/1080p）
        let usedCore = Set([nextPrimary, nextSecondary].compactMap { $0 })
        let nextExtras = candidateRelays
            .map(\.id)
            .filter { !usedCore.contains($0) }
            .prefix(2)

        primaryRelayID = nextPrimary
        secondaryRelayID = nextSecondary
        extraRelayIDs = Array(nextExtras)

        // Primary Protection：若原先次通道升格為主通道，強制恢復 .primary (>=1080p/2K)
        if let r1 = nextPrimary,
           let pIdx = peers.firstIndex(where: { $0.id == r1 }),
           peers[pIdx].activeTier != .primary {
            isSuppressingPeerSync = true
            peers[pIdx].activeTier = .primary
            isSuppressingPeerSync = false
            connections[r1]?.send(CommandMessage.relayDegrade(
                RelayDegradePayload(targetTier: .primary, reason: "primary-protection"),
                senderID: teacherDeviceID,
                senderName: "TeacherApp"
            ))
        }

        let activeRelays = [nextPrimary, nextSecondary].compactMap { $0 } + extraRelayIDs
        let selectedStudents = peers.filter { $0.role == .student && $0.isSelected && $0.isOnline }

        var targetsByRelay: [String: [RelayDownstreamTarget]] = [:]
        for relayID in activeRelays {
            targetsByRelay[relayID] = []
        }

        isSuppressingPeerSync = true
        if !activeRelays.isEmpty {
            for (idx, stu) in selectedStudents.enumerated() {
                let assigned = activeRelays[idx % activeRelays.count]
                if let pIdx = peers.firstIndex(where: { $0.id == stu.id }) {
                    peers[pIdx].assignedRelayID = assigned
                }
                targetsByRelay[assigned, default: []].append(RelayDownstreamTarget(
                    peerID: stu.id,
                    peerName: stu.name,
                    host: stu.hostAddress,
                    port: stu.listenPort
                ))
            }
        } else {
            for idx in peers.indices where peers[idx].role == .student {
                peers[idx].assignedRelayID = nil
            }
        }
        isSuppressingPeerSync = false

        for (slotIndex, relayID) in activeRelays.enumerated() {
            let slot = slotIndex + 1
            let targets = targetsByRelay[relayID] ?? []
            let assignPayload = RelayAssignPayload(
                relayID: relayID,
                relaySlot: slot,
                targets: targets,
                replaceExisting: true
            )
            if lastSentRelayAssignments[relayID] != assignPayload {
                lastSentRelayAssignments[relayID] = assignPayload
                connections[relayID]?.send(CommandMessage.relayAssign(
                    assignPayload,
                    senderID: teacherDeviceID,
                    senderName: "TeacherApp"
                ))
            }
        }

        refreshRelayTopologySummary()
    }

    private func refreshRelayTopologySummary() {
        let activeRelays = activeRelayIDs
        let onlineStudents = peers.filter { $0.role == .student && $0.isOnline }.count
        if activeRelays.isEmpty {
            relayTopologySummary = "直接廣播模式（\(onlineStudents) 台學生）"
        } else if let r2 = secondaryRelayID,
                  let r2Peer = peers.first(where: { $0.id == r2 }),
                  r2Peer.activeTier == .secondary {
            relayTopologySummary = "1 → \(activeRelays.count) 中繼（R1:1080p / R2:720p 降規）→ \(onlineStudents) 學生"
        } else {
            relayTopologySummary = "1 → \(activeRelays.count) 中繼 → \(onlineStudents) 學生"
        }
    }

    // MARK: - Tier-2 動態降規與主通道保護（Primary >=1080p Protection）

    func setRelayTier(_ tier: StreamTier, for relayID: String, reason: String = "adaptive") {
        // Primary Protection Invariant：Relay 1 絕不降規至 Secondary (720p)
        if relayID == primaryRelayID && tier == .secondary {
            appendLog("🛡️ Primary Relay 1 受保護，維持 ≥1080p（忽略降規：\(reason)）")
            return
        }
        guard let idx = peers.firstIndex(where: { $0.id == relayID && $0.role == .relay }) else { return }
        guard peers[idx].activeTier != tier else { return }

        isSuppressingPeerSync = true
        peers[idx].activeTier = tier
        isSuppressingPeerSync = false

        if tier == .secondary {
            relayLastDegradedAt[relayID] = CFAbsoluteTimeGetCurrent()
            relayCleanStreak[relayID] = 0
            appendLog("⚠️ 次通道 \(peers[idx].name) 觸發 Tier-2 降規至 720p（\(reason)），主通道維持 ≥1080p")
        } else {
            relayCleanStreak[relayID] = 0
            appendLog("✅ 次通道 \(peers[idx].name) 頻寬恢復，回升至 Primary ≥1080p（\(reason)）")
        }

        connections[relayID]?.send(CommandMessage.relayDegrade(
            RelayDegradePayload(targetTier: tier, targetPeerID: nil, reason: reason),
            senderID: teacherDeviceID,
            senderName: "TeacherApp"
        ))

        if broadcastActive {
            refreshRouterSnapshot()
            if tier == .secondary {
                broadcaster.requestSecondaryKeyframe()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.broadcaster.requestSecondaryKeyframe()
                }
            } else {
                broadcaster.requestKeyframe()
            }
        }
        refreshRelayTopologySummary()
    }

    private func handleRelayUplinkCongestion(id: String) {
        guard broadcastActive, id == secondaryRelayID else { return }
        guard let peer = peers.first(where: { $0.id == id && $0.role == .relay }),
              peer.activeTier == .primary else { return }

        let now = CFAbsoluteTimeGetCurrent()
        var hits = (relayUplinkCongestionHits[id] ?? []).filter { now - $0 <= 6.0 }
        hits.append(now)
        relayUplinkCongestionHits[id] = hits
        if hits.count >= 2 {
            relayUplinkCongestionHits[id] = []
            setRelayTier(.secondary, for: id, reason: "uplink-backpressure")
        }
    }

    private func evaluateRelayTelemetryCongestion(id: String, telemetry: RelayTelemetryPayload) {
        let prev = prevRelayCongestionCount[id] ?? telemetry.congestedEvents
        prevRelayCongestionCount[id] = telemetry.congestedEvents
        guard broadcastActive, id == secondaryRelayID else { return }
        guard let peer = peers.first(where: { $0.id == id && $0.role == .relay }) else { return }

        let delta = telemetry.congestedEvents >= prev ? (telemetry.congestedEvents - prev) : 0
        let rtt = latencies[id] ?? 0
        if delta >= 2 || (delta >= 1 && rtt > 100) {
            relayCleanStreak[id] = 0
            if peer.activeTier == .primary {
                setRelayTier(.secondary, for: id, reason: "relay-congestion+\(delta)")
            }
        } else if peer.activeTier == .secondary && delta == 0 && rtt < 80 {
            let streak = (relayCleanStreak[id] ?? 0) + 1
            relayCleanStreak[id] = streak
            let sinceDegrade = CFAbsoluteTimeGetCurrent() - (relayLastDegradedAt[id] ?? 0)
            if streak >= 4 && sinceDegrade >= 8.0 {
                setRelayTier(.primary, for: id, reason: "telemetry-recovered")
            }
        } else if delta > 0 {
            relayCleanStreak[id] = 0
        }
    }

    private func evaluateRelayPongLatency(id: String, rttMs: Int) {
        guard broadcastActive, id == secondaryRelayID else { return }
        guard let peer = peers.first(where: { $0.id == id && $0.role == .relay }) else { return }
        if rttMs > 150 {
            let streak = (relayHighLatencyStreak[id] ?? 0) + 1
            relayHighLatencyStreak[id] = streak
            if streak >= 3 && peer.activeTier == .primary {
                relayHighLatencyStreak[id] = 0
                setRelayTier(.secondary, for: id, reason: "high-rtt-\(rttMs)ms")
            }
        } else {
            relayHighLatencyStreak[id] = 0
        }
    }

    private func dropPeer(matching endpoint: NWEndpoint) {
        if let peer = peers.first(where: { $0.endpoint.debugDescription == endpoint.debugDescription }) {
            handleConnectionLost(id: peer.id, endpoint: endpoint)
        }
    }

    // MARK: - 命令下發

    var selectedIDs: [String] {
        peers.filter(\.isSelected).map(\.id)
    }

    private var selectedOnlineIDs: [String] {
        peers.filter { $0.isSelected && $0.isOnline && connections[$0.id] != nil }.map(\.id)
    }

    func effectiveBroadcastTargetIDs() -> [String] {
        let relays = activeRelayIDs
        if !relays.isEmpty {
            return relays
        }
        return selectedOnlineIDs
    }

    func send(_ message: CommandMessage, to ids: [String]? = nil) {
        let targets: [String]
        if let ids {
            targets = ids
        } else {
            let relays = activeRelayIDs
            if !relays.isEmpty {
                let relaySet = Set(relays)
                let unassigned = peers.filter {
                    $0.role == .student && $0.isSelected && $0.isOnline &&
                    ($0.assignedRelayID == nil || !relaySet.contains($0.assignedRelayID!))
                }.map(\.id)
                targets = relays + unassigned
            } else {
                targets = selectedIDs
            }
        }
        for id in targets {
            connections[id]?.send(message)
        }
    }

    func sendLock() {
        isLocked = true
        for p in peers where p.isSelected && p.isOnline {
            lockSyncedPeerIDs.insert(p.id)
        }
        send(CommandMessage(type: .lock))
        appendLog("已下發鎖定指令（\(selectedIDs.count) 台學生端）")
    }
    func sendUnlock() {
        isLocked = false
        lockSyncedPeerIDs.removeAll()
        send(CommandMessage(type: .unlock))
        appendLog("已下發解鎖指令（\(selectedIDs.count) 台學生端）")
    }
    func toggleLock() {
        if isLocked {
            sendUnlock()
        } else {
            sendLock()
        }
    }
    func sendShutdown() { send(CommandMessage(type: .shutdown)) }
    func sendRestart() { send(CommandMessage(type: .restart)) }
    func sendLaunchApp(bundleID: String) {
        send(CommandMessage(type: .launchApp, payload: bundleID))
    }
    func sendDeleteAllFiles() {
        send(CommandMessage(type: .deleteAllFiles))
        appendLog("已下發清空文件指令（Documents + Downloads）")
    }

    func sendBrightness(_ value: Double) {
        let payload = String(format: "%.2f", value)
        send(CommandMessage(type: .setBrightness, payload: payload))
        appendLog("已下發亮度指令：\(Int(value * 100))%")
    }

    func sendSetAdminPassword(_ password: String) {
        let all = Array(connections.keys)
        send(CommandMessage(type: .setAdminPassword, payload: password), to: all)
        appendLog("已下發管理員密碼（\(all.count) 台學生端）")
    }

    // MARK: - 屏幕廣播與多裝置動態分發

    @Published var broadcastQuality: BroadcastQuality = .high {
        didSet {
            guard oldValue != broadcastQuality else { return }
            broadcaster.quality = broadcastQuality
            appendLog("廣播畫質切換為「\(broadcastQuality.label)」")
            if broadcastActive { restartBroadcast() }
        }
    }

    @Published var broadcastWithAudio = true {
        didSet {
            guard oldValue != broadcastWithAudio else { return }
#if !FOCUSIN_STABLE
            broadcaster.setAudioMuted(!broadcastWithAudio)
            if !broadcastWithAudio {
                audioInputLevel = 0
            }
            appendLog(broadcastWithAudio ? "已開啟聲音廣播（48kHz 立體聲即時同步）" : "已靜音聲音廣播（畫面零中斷持續傳送）")
#else
            broadcaster.withAudio = false
#endif
        }
    }

#if !FOCUSIN_STABLE
    /// 一鍵向所有已勾選在線學生機（或中繼節點）發送 C5→G5 測試和弦，供課前或廣播中即時確認學生喇叭正常出聲。
    func sendTestAudioChime() {
        let onlineIDs = effectiveBroadcastTargetIDs()
        guard !onlineIDs.isEmpty else {
            appendLog("⚠️ 請先勾選至少一台在線學生機再發送測試音")
            return
        }
        if !broadcastActive {
            let standbyPeers = onlineIDs.compactMap { connections[$0] }
            router.armStandbyChimeTargets(standbyPeers, duration: 1.5)
        }
        broadcaster.emitTestAudioChime()
        appendLog("🔔 已向 \(onlineIDs.count) 台目標節點發送喇叭測試音（48kHz 雙音和弦）")
    }
#endif

    func toggleBroadcast() {
        if broadcastActive {
            stopBroadcast()
        } else {
            startBroadcast()
        }
    }

    private func refreshRouterSnapshot(forceActive: Bool? = nil) {
        let active = forceActive ?? broadcastActive
        let useUdp = effectiveUseMulticast
        let relays = activeRelayIDs
        let useRelayFZT2 = !useUdp && !relays.isEmpty
        let onlineIDs = effectiveBroadcastTargetIDs()
        let targetConns = onlineIDs.compactMap { connections[$0] }

        var pTargets: [PeerConnection] = []
        var sTargets: [PeerConnection] = []
        var dTargets: [PeerConnection] = []

        if useRelayFZT2 {
            let relaySet = Set(relays)
            for rid in relays {
                guard let conn = connections[rid] else { continue }
                let tier = peers.first(where: { $0.id == rid })?.activeTier ?? .primary
                if rid == primaryRelayID || tier == .primary {
                    pTargets.append(conn)
                } else {
                    sTargets.append(conn)
                }
            }
            for peer in peers where peer.role == .student && peer.isSelected && peer.isOnline {
                if let assigned = peer.assignedRelayID, relaySet.contains(assigned) {
                    continue
                }
                if let conn = connections[peer.id] {
                    dTargets.append(conn)
                }
            }
        }

        router.updateRouting(
            active: active,
            useMulticast: useUdp,
            useRelayFZT2: useRelayFZT2,
            targets: targetConns,
            primaryTargets: pTargets,
            secondaryTargets: sTargets,
            directTargets: dTargets
        )
        broadcaster.setSimulcast(
            armed: active && useRelayFZT2,
            secondaryActive: active && useRelayFZT2 && !sTargets.isEmpty
        )
    }

    /// 當廣播進行中勾選/取消勾選學生、或中繼節點拓撲切換時，即時同步接收名單、調整多機自適應碼率並秒補關鍵幀。
    private func syncActiveBroadcastTargets() {
        guard broadcastActive else { return }
        let useUdp = effectiveUseMulticast
        let channel = useUdp ? "multicast" : "unicast"
        let desiredIDs = Set(effectiveBroadcastTargetIDs())

        let addedIDs = desiredIDs.subtracting(activeStreamingIDs)
        let removedIDs = activeStreamingIDs.subtracting(desiredIDs)
        activeStreamingIDs = desiredIDs

        if !removedIDs.isEmpty {
            send(CommandMessage(type: .streamStop), to: Array(removedIDs))
        }

        refreshRouterSnapshot()
        broadcaster.updatePeerLoad(peerCount: max(1, desiredIDs.count), isMulticast: useUdp)

        if !addedIDs.isEmpty {
            send(CommandMessage(type: .streamStart, payload: channel), to: Array(addedIDs))
            // 立即補發 IDR 關鍵幀（含 SPS/PPS），讓後加入或剛重連的第 2~N 台節點瞬間顯示清晰畫面
            broadcaster.requestKeyframe()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.broadcaster.requestKeyframe()
            }
        }
    }

    private func engageBroadcastKeepAlive() {
        guard !broadcastKeepAliveEngaged else { return }
        broadcastKeepAliveEngaged = true
        DisplayKeepAlive.shared.engage()
    }

    private func releaseBroadcastKeepAlive() {
        guard broadcastKeepAliveEngaged else { return }
        broadcastKeepAliveEngaged = false
        DisplayKeepAlive.shared.release()
    }

    func startBroadcast() {
        broadcastError = nil
        checkScreenRecordingPermission()
        if !hasScreenRecordingPermission {
            requestScreenRecordingPermission()
            broadcastError = "請先授予「螢幕錄製」權限再開始廣播"
            appendLog("⚠️ 無法開始廣播：未授予螢幕錄製權限")
            return
        }
        stopStandbyPreviewLoop()
        if selectedIDs.isEmpty {
            broadcastError = "請先勾選至少一位學生再開始廣播"
            appendLog("⚠️ 無法開始廣播：請先勾選學生")
            return
        }
        if let msg = DeviceLimit.check(count: selectedIDs.count) {
            broadcastError = msg
            appendLog("⚠️ 無法開始廣播：\(msg)")
            return
        }

        engageBroadcastKeepAlive()
        electAndAssignRelays()
        let useUdp = effectiveUseMulticast
        let initialIDs = effectiveBroadcastTargetIDs()
        broadcaster.quality = broadcastQuality
#if FOCUSIN_STABLE
        broadcaster.withAudio = false
#else
        broadcaster.withAudio = broadcastWithAudio
#endif

        if useUdp {
            router.multicastVideo.startSender(port: MulticastTransport.videoPort, ifaceIP: nil)
#if !FOCUSIN_STABLE
            router.multicastAudio.startSender(port: MulticastTransport.audioPort, ifaceIP: nil)
#endif
        }

        activeStreamingIDs = Set(initialIDs)

        // 先通知學生端準備好解碼器與組播/單播接收通道，並預先打通路由器，確保首個關鍵幀與首包音訊零遺漏秒開！
        let channel = useUdp ? "multicast" : "unicast"
        send(CommandMessage(type: .streamStart, payload: channel), to: initialIDs)
        refreshRouterSnapshot(forceActive: true)

        broadcaster.start(peerCount: max(1, initialIDs.count), isMulticast: useUdp) { [weak self] in
            guard let self else { return }
            self.broadcastError = nil
            self.broadcastActive = true
            self.refreshRouterSnapshot()
            // 啟動完成後再請求一次 IDR 關鍵幀，確保學生端 streamStart 剛就緒即刻收到首幀
            self.broadcaster.requestKeyframe()
            self.broadcastDuration = 0
            self.broadcastTimer?.invalidate()
            self.broadcastTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.broadcastDuration += 1
                }
            }
            self.appendLog("開始廣播教師屏幕（畫質：\(self.broadcastQuality.label) · \(self.broadcaster.activeWidth)×\(self.broadcaster.activeHeight) @\(self.broadcaster.activeFPS)fps · 目標 \(initialIDs.count) 台）")
        } onError: { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.releaseBroadcastKeepAlive()
                self.send(CommandMessage(type: .streamStop), to: Array(self.activeStreamingIDs))
                self.activeStreamingIDs.removeAll()
                self.router.clear()
                self.broadcastActive = false
                self.audioInputLevel = 0
                self.broadcastError = message
                self.appendLog("廣播錯誤：\(message)")
                StressTestManager.shared.recordFault(message: message)
            }
        }
    }

    private func stopBroadcast() {
        releaseBroadcastKeepAlive()
        broadcastTimer?.invalidate()
        broadcastTimer = nil
        broadcastDuration = 0
        audioInputLevel = 0
        broadcaster.stop()
        router.clear()
        let notifyIDs = Array(activeStreamingIDs)
        activeStreamingIDs.removeAll()
        lastPeerKeyframeRequestTime.removeAll()
        relayUplinkCongestionHits.removeAll()
        relayCleanStreak.removeAll()
        relayHighLatencyStreak.removeAll()
        send(CommandMessage(type: .streamStop), to: notifyIDs)
        broadcastActive = false
        appendLog("已停止廣播")
        startStandbyPreviewLoop()
    }

    func restartBroadcast() {
        audioInputLevel = 0
        broadcaster.stop()
        router.clear()
        let notifyIDs = Array(activeStreamingIDs)
        activeStreamingIDs.removeAll()
        lastPeerKeyframeRequestTime.removeAll()
        relayUplinkCongestionHits.removeAll()
        relayCleanStreak.removeAll()
        relayHighLatencyStreak.removeAll()
        send(CommandMessage(type: .streamStop), to: notifyIDs)
        broadcastActive = false
        startBroadcast()
    }

    // MARK: - AP 組播探測（吞吐測試）

    func startMulticastProbe(rate: Double, maxRate: Double, step: Double, stageSeconds: Double) {
        guard !probeRunning else { return }
        let safeRate = rate.isFinite ? min(max(rate, 0.5), 1000.0) : 2.0
        let safeMaxRate = maxRate.isFinite ? min(max(maxRate, safeRate), 1000.0) : max(16.0, safeRate)
        let safeStep = step.isFinite ? min(max(step, 0.5), 500.0) : 2.0
        let safeStageSeconds = stageSeconds.isFinite ? min(max(stageSeconds, 1.0), 300.0) : 8.0

        probeRunning = true
        probeResults.removeAll()
        appendLog("組播探測開始：\(safeRate) → \(safeMaxRate) Mbps（每檔 \(safeStageSeconds)s）")

        send(CommandMessage(type: .multicastProbeStart,
                            payload: "\(safeRate),\(safeMaxRate),\(safeStep),\(safeStageSeconds)"))

        let probeTransport = self.multicastProbe
        probeTransport.startSender(port: MulticastTransport.probePort, ifaceIP: nil)
        probeSeq = 0
        probeThread = Thread { [weak self] in
            var current = safeRate
            var stageStart = Date()
            let payloadSize = MulticastProbeStats.defaultPayloadSize
            var localSeq: UInt32 = 0
            while current <= safeMaxRate {
                if Thread.current.isCancelled { break }
                let bytesPerSec = max(current * 1_000_000 / 8, 1.0)
                let interval = Double(payloadSize + MulticastProbeStats.headerSize) / bytesPerSec
                if Date().timeIntervalSince(stageStart) >= safeStageSeconds {
                    current += safeStep
                    stageStart = Date()
                    if current > safeMaxRate { break }
                    let stageVal = current
                    Task { @MainActor [weak self] in
                        self?.appendLog("組播探測升檔：\(stageVal) Mbps")
                    }
                    continue
                }
                let stageCode = UInt16(clamping: Int(current.rounded()))
                let packet = MulticastProbeStats.makeProbePacket(seq: localSeq,
                                                                 stage: stageCode,
                                                                 payloadSize: payloadSize)
                probeTransport.send(packet)
                localSeq &+= 1
                Thread.sleep(forTimeInterval: interval)
            }
            probeTransport.stop()
            let sentCount = localSeq
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.probeSeq = sentCount
                self.probeRunning = false
                self.appendLog("組播探測結束（教師端已發送 \(sentCount) 包）")
            }
        }
        probeThread?.name = "FocusIn.MulticastProbe"
        probeThread?.start()
    }

    func stopMulticastProbe() {
        probeThread?.cancel()
        probeThread = nil
        multicastProbe.stop()
        send(CommandMessage(type: .multicastProbeStop))
        probeRunning = false
        appendLog("組播探測已停止")
    }

    func appendLog(_ text: String) {
        log.append(text)
        if log.count > 200 {
            log.removeFirst(log.count - 200)
        }
    }
}

/// 一台已發現的學生／中繼裝置。
struct StudentPeer: Identifiable {
    let id: String
    var name: String
    var endpoint: NWEndpoint
    var isSelected: Bool
    var isOnline: Bool = true
    var role: PeerNodeRole = .student
    var hostAddress: String? = nil
    var listenPort: UInt16? = nil
    var assignedRelayID: String? = nil
    var downstreamCount: Int = 0
    var activeTier: StreamTier = .primary
}
