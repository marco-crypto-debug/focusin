import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Network

/// 非隔離（Non-isolated）串行視訊接收與硬體解碼管線：
/// 保證所有單播 / 組播 H.264 影格嚴格按序送入 VideoToolbox 硬解，杜絕主執行緒跳轉與併發亂序花屏，
/// 並以 `VTCreateCGImageFromCVPixelBuffer`（~0.02ms）直推 CoreAnimation 圖層。
final class StudentVideoPipeline {
    private enum StreamMode {
        case none
        case unicast
        case multicast
    }

    private struct TimedVideoFrame {
        let image: CGImage
        let timestampUs: UInt64
        let kioskGen: UInt64
        let pipelineGen: UInt64
    }

    private let decodeQueue = DispatchQueue(label: "focusin.student.videodecode", qos: .userInteractive)
    private let decoder = H264Decoder()
    private let multicastVideo = MulticastTransport()
    private let stateLock = NSLock()
    private var _generation: UInt64 = 0
    private var _isAcceptingFrames = false
    private var activeMode: StreamMode = .none
    private var hasValidReference = false
    private var isActive = false
    private var droppedPFramesWithoutRef = 0
    private var lastKeyframeRequestTime: CFTimeInterval = 0
    private let keyframeRequestCooldown: CFTimeInterval = 1.5
    private let deliveryGenerationProvider: () -> UInt64
    private let audioClockProvider: () -> UInt64?
    private let onDecodedImage: (CGImage, UInt64) -> Void
    var onFirstFrameArrived: (() -> Void)?
    var onKeyframeNeeded: (() -> Void)?

    // A/V 唇音同步定時呈現佇列（僅在 decodeQueue 存取，最多暫存 8 幀，±12ms 精準對齊喇叭播放時鐘）
    private var activeDecodingTimestampUs: UInt64 = 0
    private var pendingTimedFrames: [TimedVideoFrame] = []
    private var syncTimer: DispatchSourceTimer?
    private let maxSyncQueueFrames = 8
    private let syncToleranceUs: Int64 = 12_000
    private let maxSyncHoldUs: Int64 = 220_000

    init(deliveryGenerationProvider: @escaping () -> UInt64,
         audioClockProvider: @escaping () -> UInt64? = { nil },
         onDecodedImage: @escaping (CGImage, UInt64) -> Void) {
        self.deliveryGenerationProvider = deliveryGenerationProvider
        self.audioClockProvider = audioClockProvider
        self.onDecodedImage = onDecodedImage
        decoder.onDecodeError = { [weak self] in
            // 若組播偶發丟包或解碼異常導致參考幀損壞，立即暫停後續 P 幀渲染、請求補發關鍵幀並等待下一個關鍵幀無痕自愈
            self?.decodeQueue.async {
                guard let self else { return }
                self.hasValidReference = false
                self.droppedPFramesWithoutRef = 0
                self.maybeRequestKeyframe()
            }
        }
    }

    private func currentGeneration() -> (gen: UInt64, accepting: Bool) {
        stateLock.lock()
        let result = (_generation, _isAcceptingFrames)
        stateLock.unlock()
        return result
    }

    private func setAccepting(_ accepting: Bool) -> UInt64 {
        stateLock.lock()
        _isAcceptingFrames = accepting
        let gen = _generation
        stateLock.unlock()
        return gen
    }

    private func bumpGeneration(accepting: Bool) -> UInt64 {
        stateLock.lock()
        _generation &+= 1
        _isAcceptingFrames = accepting
        let gen = _generation
        stateLock.unlock()
        return gen
    }

    private func maybeRequestKeyframe() {
        guard isActive, currentGeneration().accepting else { return }
        let now = CACurrentMediaTime()
        if lastKeyframeRequestTime > 0 && (now - lastKeyframeRequestTime) < keyframeRequestCooldown {
            return
        }
        lastKeyframeRequestTime = now
        onKeyframeNeeded?()
    }

    /// 依喇叭當前音訊時鐘決定立即渲染或精準延遲呈現（無聲音時自動零延遲直出）。
    private func scheduleOrDeliverSyncedFrame(_ cg: CGImage, timestampUs: UInt64, kioskGen: UInt64, pipelineGen: UInt64) {
        guard currentGeneration().gen == pipelineGen else { return }
        guard timestampUs > 0, let audioClockUs = audioClockProvider() else {
            if !pendingTimedFrames.isEmpty {
                clearSyncQueueLocked()
            }
            onDecodedImage(cg, kioskGen)
            return
        }

        let aheadUs = Int64(bitPattern: timestampUs &- audioClockUs)
        if aheadUs <= syncToleranceUs || aheadUs > maxSyncHoldUs {
            onDecodedImage(cg, kioskGen)
            return
        }

        if pendingTimedFrames.count >= maxSyncQueueFrames {
            pendingTimedFrames.removeFirst()
        }
        pendingTimedFrames.append(TimedVideoFrame(
            image: cg,
            timestampUs: timestampUs,
            kioskGen: kioskGen,
            pipelineGen: pipelineGen
        ))
        armSyncTimerLocked()
    }

    private func armSyncTimerLocked() {
        guard syncTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: decodeQueue)
        timer.schedule(deadline: .now() + .milliseconds(4), repeating: .milliseconds(4), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.drainTimedFramesLocked()
        }
        syncTimer = timer
        timer.resume()
    }

    private func drainTimedFramesLocked() {
        guard !pendingTimedFrames.isEmpty else {
            syncTimer?.cancel()
            syncTimer = nil
            return
        }
        let state = currentGeneration()
        guard isActive && state.accepting else {
            clearSyncQueueLocked()
            return
        }
        guard let audioClockUs = audioClockProvider() else {
            if let latest = pendingTimedFrames.last, latest.pipelineGen == state.gen {
                onDecodedImage(latest.image, latest.kioskGen)
            }
            clearSyncQueueLocked()
            return
        }

        var latestReady: TimedVideoFrame? = nil
        while let head = pendingTimedFrames.first {
            if head.pipelineGen != state.gen {
                pendingTimedFrames.removeFirst()
                continue
            }
            let aheadUs = Int64(bitPattern: head.timestampUs &- audioClockUs)
            if aheadUs <= syncToleranceUs || aheadUs > maxSyncHoldUs {
                latestReady = pendingTimedFrames.removeFirst()
            } else {
                break
            }
        }
        if let ready = latestReady {
            onDecodedImage(ready.image, ready.kioskGen)
        }
        if pendingTimedFrames.isEmpty {
            syncTimer?.cancel()
            syncTimer = nil
        }
    }

    private func clearSyncQueueLocked() {
        pendingTimedFrames.removeAll(keepingCapacity: true)
        syncTimer?.cancel()
        syncTimer = nil
    }

    func startUnicast() {
        let gen = setAccepting(true)
        let kioskGen = deliveryGenerationProvider()
        decodeQueue.async { [weak self] in
            guard let self, self.currentGeneration().gen == gen else { return }
            if self.isActive && self.activeMode == .unicast {
                return
            }
            self.clearSyncQueueLocked()
            self.multicastVideo.stop()
            self.activeMode = .unicast
            self.hasValidReference = false
            self.droppedPFramesWithoutRef = 0
            self.lastKeyframeRequestTime = 0
            self.isActive = true
            self.decoder.start { [weak self] pixelBuffer in
                guard let self, self.currentGeneration().gen == gen else { return }
                if let cg = H264Decoder.makeCGImage(from: pixelBuffer) {
                    self.scheduleOrDeliverSyncedFrame(cg, timestampUs: self.activeDecodingTimestampUs, kioskGen: kioskGen, pipelineGen: gen)
                }
            }
        }
    }

    func startMulticast() {
        let gen = setAccepting(true)
        let kioskGen = deliveryGenerationProvider()
        decodeQueue.async { [weak self] in
            guard let self, self.currentGeneration().gen == gen else { return }
            if self.isActive && self.activeMode == .multicast {
                return
            }
            self.clearSyncQueueLocked()
            self.multicastVideo.stop()
            self.activeMode = .multicast
            self.hasValidReference = false
            self.droppedPFramesWithoutRef = 0
            self.lastKeyframeRequestTime = 0
            self.isActive = true
            self.decoder.start { [weak self] pixelBuffer in
                guard let self, self.currentGeneration().gen == gen else { return }
                if let cg = H264Decoder.makeCGImage(from: pixelBuffer) {
                    self.scheduleOrDeliverSyncedFrame(cg, timestampUs: self.activeDecodingTimestampUs, kioskGen: kioskGen, pipelineGen: gen)
                }
            }
            self.multicastVideo.startReceiver(port: MulticastTransport.videoPort, ifaceIP: nil) { [weak self] data in
                self?.ingestFrame(data)
            }
        }
    }

    func ingestFrame(_ frameData: Data, timestampUs explicitTimestampUs: UInt64 = 0) {
        let queuedGen = currentGeneration().gen
        let kioskGen = deliveryGenerationProvider()
        decodeQueue.async { [weak self] in
            guard let self, !frameData.isEmpty else { return }
            let state = self.currentGeneration()
            guard state.gen == queuedGen else { return }

            // 若封包帶有 FZT2 標頭（單播／中繼／組播統一時間戳），自動拆包取得精準採集時間戳與內層 FZHV
            let effectiveData: Data
            let frameTimestampUs: UInt64
            if let fzt2 = RelayFramePacket.unpack(frameData) {
                effectiveData = fzt2.innerFZHV
                frameTimestampUs = explicitTimestampUs > 0 ? explicitTimestampUs : fzt2.timestampUs
            } else {
                effectiveData = frameData
                frameTimestampUs = explicitTimestampUs
            }

            let unpacked = MulticastTransport.unpackH264Frame(effectiveData)
            let isJPEG = unpacked == nil && effectiveData.count > 2 &&
                effectiveData[effectiveData.startIndex] == 0xFF && effectiveData[effectiveData.startIndex + 1] == 0xD8

            // 容錯：若影格比 streamStart JSON 早幾毫秒抵達，僅在收到關鍵幀/獨立幀時自動啟動解碼器，防止停播後殘餘 P 幀誤重啟
            if !self.isActive {
                guard (unpacked?.key == true) || isJPEG else { return }
                let gen = self.setAccepting(true)
                self.activeMode = .unicast
                self.isActive = true
                self.hasValidReference = false
                self.droppedPFramesWithoutRef = 0
                self.lastKeyframeRequestTime = 0
                self.decoder.start { [weak self] pixelBuffer in
                    guard let self, self.currentGeneration().gen == gen else { return }
                    if let cg = H264Decoder.makeCGImage(from: pixelBuffer) {
                        self.scheduleOrDeliverSyncedFrame(cg, timestampUs: self.activeDecodingTimestampUs, kioskGen: kioskGen, pipelineGen: gen)
                    }
                }
                self.onFirstFrameArrived?()
            } else {
                guard state.accepting else { return }
            }

            if let h264 = unpacked {
                if !self.hasValidReference && !h264.key {
                    self.droppedPFramesWithoutRef += 1
                    if self.droppedPFramesWithoutRef >= 3 {
                        self.maybeRequestKeyframe()
                    }
                    return
                }
                if h264.key {
                    self.hasValidReference = true
                    self.droppedPFramesWithoutRef = 0
                }
                self.activeDecodingTimestampUs = frameTimestampUs
                self.decoder.decode(h264.annexB, isKeyframe: h264.key, sps: h264.sps, pps: h264.pps)
            } else if isJPEG {
                if let source = CGImageSourceCreateWithData(effectiveData as CFData, nil),
                   let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    guard self.currentGeneration().accepting else { return }
                    self.scheduleOrDeliverSyncedFrame(cg, timestampUs: frameTimestampUs, kioskGen: kioskGen, pipelineGen: queuedGen)
                }
            }
        }
    }

    func stop() {
        _ = bumpGeneration(accepting: false)
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.clearSyncQueueLocked()
            self.isActive = false
            self.activeMode = .none
            self.hasValidReference = false
            self.droppedPFramesWithoutRef = 0
            self.lastKeyframeRequestTime = 0
            self.activeDecodingTimestampUs = 0
            self.multicastVideo.stop()
            self.decoder.stop()
        }
    }
}

struct StudentLaunchOptions {
    let studentName: String?
    let port: UInt16
    let hasExplicitPort: Bool
    let relayPort: UInt16?
    let isRelay: Bool
    let relayDualDisplay: Bool
    let downstreamEndpoints: [(host: String, port: UInt16)]
    let upstreamEndpoint: (host: String, port: UInt16)?

    private static func value(for flag: String, in args: [String]) -> String? {
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }

    private static func parseHostPort(_ raw: String) -> (host: String, port: UInt16)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let after = trimmed[trimmed.index(after: closeIdx)...]
            if after.hasPrefix(":"), let port = UInt16(after.dropFirst()), port > 0 {
                return (host, port)
            }
            return nil
        }
        guard let colon = trimmed.lastIndex(of: ":") else { return nil }
        let host = String(trimmed[..<colon])
        let portStr = String(trimmed[trimmed.index(after: colon)...])
        guard !host.isEmpty, let port = UInt16(portStr), port > 0 else { return nil }
        return (host, port)
    }

    static func fromCommandLine(_ args: [String] = CommandLine.arguments) -> StudentLaunchOptions {
        let studentName = value(for: "--student-name", in: args).flatMap { $0.isEmpty ? nil : $0 }
        let explicitPort = value(for: "--port", in: args).flatMap { UInt16($0) }
        let relayPort = value(for: "--relay-port", in: args).flatMap { UInt16($0) }
        let effectivePort = explicitPort ?? relayPort ?? PeerTransport.defaultPort
        let isRelay = args.contains("--relay")
        let dualDisplay = args.contains("--relay-dual-display")

        var downstreams: [(host: String, port: UInt16)] = []
        let downstreamRaw = value(for: "--relay-downstream", in: args) ?? value(for: "--downstream", in: args)
        if let downstreamRaw {
            for token in downstreamRaw.split(separator: ",") {
                if let parsed = parseHostPort(String(token)) {
                    downstreams.append(parsed)
                }
            }
        }
        let upstream = value(for: "--upstream", in: args).flatMap { parseHostPort($0) }

        return StudentLaunchOptions(
            studentName: studentName,
            port: effectivePort,
            hasExplicitPort: explicitPort != nil,
            relayPort: relayPort,
            isRelay: isRelay,
            relayDualDisplay: dualDisplay,
            downstreamEndpoints: downstreams,
            upstreamEndpoint: upstream
        )
    }
}

private final class DualDisplayFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled: Bool

    init(_ initial: Bool) {
        self.enabled = initial
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func set(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }
}

/// 學生端核心：公布 Bonjour 服務、接受教師連線、分發命令並觸發本機系統動作。
@MainActor
final class CommandListener: ObservableObject {
    @Published var deviceName: String
    @Published var isLocked = false
    @Published var isBroadcasting = false
    @Published var connectionCount = 0
    @Published var log: [String] = []
    /// 當前連線的 Wi-Fi 名稱（動態偵測）
    @Published var currentWiFiName: String = WiFiMonitor.getCurrentSSID()
    /// 本機 IP 位址
    @Published var localIP: String = WiFiMonitor.getLocalIPAddress()
    /// 是否正在檢查更新
    @Published var isCheckingUpdate: Bool = false
    /// 手動檢查更新狀態文字
    @Published var updateCheckStatusText: String? = nil
    @Published var isDownloadingUpdate: Bool = false
    @Published var updateDownloadProgress: Double = 0.0
    @Published var stagedUpdateAppURL: URL? = nil
    /// 自動更新檢查結果（非 nil 代表 GitHub 有新版本）。
    @Published var updateAvailable: UpdateChecker.UpdateInfo?
    /// SoundCast v2 即時音訊接收與播放遙測
    @Published var isReceivingAudio: Bool = false
    @Published var audioOutputLevel: Float = 0
    @Published var audioPacketsReceived: UInt64 = 0

    // MARK: - 中繼模式狀態
    @Published var isRelayMode: Bool = false
    @Published var isRelayDualDisplay: Bool = false
    @Published var hasUpstreamConnection: Bool = false
    @Published var upstreamTeacherName: String? = nil
    @Published var relayDownstreamCount: Int = 0
    @Published var relayDownstreamNames: [String] = []
    @Published var relayForwardedVideoCount: UInt64 = 0
    @Published var relayForwardedAudioCount: UInt64 = 0
    @Published var relayCachedIDRCount: Int = 0
    @Published var activeStreamTier: StreamTier = .primary
    @Published var listeningPort: UInt16 = PeerTransport.defaultPort

    private var advertiser: PeerAdvertiser?
    private var relayDownstreamAdvertiser: PeerAdvertiser?
    private var connections: [PeerConnection] = []
    private var explicitUpstreamPeer: PeerConnection?
    private var wiFiMonitor: WiFiMonitor?
    /// 教師為廣播開闢的「音訊專屬通道」（hello payload = "audio"），不計入教師連線數。
    private var audioPeers: [PeerConnection] = []
    private let kiosk = KioskModeController.shared
    private let audio = BroadcastAudioPlayer()
#if !FOCUSIN_STABLE
    private let soundCastPlayer = SoundCastPlayer()
#endif
    private let videoPipeline: StudentVideoPipeline
    private let multicastAudio = MulticastTransport()
    private let customPort: UInt16?
    private let launchOptions: StudentLaunchOptions
    private let relayEngine: RelayEngine
    private let dualDisplayFlag: DualDisplayFlag
    private var streamKeepAliveEngaged = false

    private var deviceID: String {
        Self.resolveDeviceID(studentName: launchOptions.studentName)
    }

    private static func resolveDeviceID(studentName: String?) -> String {
        if let customName = studentName, !customName.isEmpty {
            return "sim-\(customName)"
        }
        if let id = UserDefaults.standard.string(forKey: "student.deviceID") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "student.deviceID")
        return id
    }

    private static func cliArgValue(_ flag: String) -> String? {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }

    init() {
        let opts = StudentLaunchOptions.fromCommandLine()
        self.launchOptions = opts

        let resolvedName: String
        if let customName = opts.studentName, !customName.isEmpty {
            resolvedName = customName
        } else {
            resolvedName = Host.current().localizedName ?? "Mac"
        }
        self.deviceName = resolvedName
        self.customPort = opts.port
        self.listeningPort = opts.port
        self.isRelayMode = opts.isRelay
        self.isRelayDualDisplay = opts.relayDualDisplay
        self.dualDisplayFlag = DualDisplayFlag(opts.relayDualDisplay)

        let resolvedID = Self.resolveDeviceID(studentName: opts.studentName)
        self.relayEngine = RelayEngine(nodeID: resolvedID, nodeName: resolvedName)

        let kioskRef = kiosk
#if !FOCUSIN_STABLE
        let syncSoundCastRef = soundCastPlayer
        self.videoPipeline = StudentVideoPipeline(
            deliveryGenerationProvider: { kioskRef.currentDeliveryGeneration() },
            audioClockProvider: { syncSoundCastRef.currentAudioClockUs() },
            onDecodedImage: { cg, gen in
                kioskRef.deliverDecodedCGImage(cg, generation: gen)
            }
        )
#else
        self.videoPipeline = StudentVideoPipeline(
            deliveryGenerationProvider: { kioskRef.currentDeliveryGeneration() },
            onDecodedImage: { cg, gen in
                kioskRef.deliverDecodedCGImage(cg, generation: gen)
            }
        )
#endif

        kiosk.onLockStateChanged = { [weak self] locked in
            Task { @MainActor in self?.isLocked = locked }
        }
        kiosk.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        videoPipeline.onFirstFrameArrived = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.isBroadcasting = true
                self.engageStreamKeepAliveIfNeeded()
            }
        }
        videoPipeline.onKeyframeNeeded = { [weak self] in
            Task { @MainActor [weak self] in
                self?.sendKeyframeRequestToTeacher()
            }
        }
#if !FOCUSIN_STABLE
        soundCastPlayer.onTelemetry = { [weak self] active, peak, packets in
            Task { @MainActor in
                guard let self else { return }
                self.isReceivingAudio = active
                self.audioOutputLevel = peak
                self.audioPacketsReceived = packets
            }
        }
#endif

        let pipelineRef = videoPipeline
        let dualFlagRef = dualDisplayFlag
#if !FOCUSIN_STABLE
        let soundCastRef = soundCastPlayer
#endif
        relayEngine.onLocalFrame = { fzhvData in
            guard dualFlagRef.get() else { return }
            pipelineRef.ingestFrame(fzhvData)
        }
#if !FOCUSIN_STABLE
        relayEngine.onLocalSoundCast = { packetData in
            guard dualFlagRef.get() else { return }
            soundCastRef.receive(packetData: packetData)
        }
#endif
        relayEngine.onUpstreamCommand = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.isRelayMode, self.isRelayDualDisplay else { return }
                self.applyDualDisplayUpstreamCommand(message)
            }
        }
        relayEngine.onTopologyChanged = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshRelayPublishedState()
            }
        }
        relayEngine.onTelemetry = { [weak self] snap in
            Task { @MainActor [weak self] in
                self?.refreshRelayPublishedState(from: snap)
            }
        }
        relayEngine.onLog = { [weak self] text in
            Task { @MainActor [weak self] in
                self?.appendLog(text)
            }
        }

        if opts.isRelay {
            relayEngine.setListenPort(opts.port)
            relayEngine.start()
        }

        startService()

        if let actual = advertiser?.actualPort {
            listeningPort = actual
            relayEngine.setListenPort(actual)
        }

        if opts.isRelay {
            startSecondaryRelayAdvertiserIfNeeded()
            for target in opts.downstreamEndpoints {
                relayEngine.connectDownstream(host: target.host, port: target.port)
            }
            if let upstream = opts.upstreamEndpoint {
                relayEngine.connectUpstream(host: upstream.host, port: upstream.port)
            }
        } else if let upstream = opts.upstreamEndpoint {
            connectToExplicitUpstream(host: upstream.host, port: upstream.port)
        }

        checkForUpdates()
        startWiFiMonitoring()
    }

    func startWiFiMonitoring() {
        let monitor = WiFiMonitor()
        monitor.onWiFiChange = { [weak self] newSSID in
            Task { @MainActor in
                self?.currentWiFiName = newSSID
                self?.localIP = WiFiMonitor.getLocalIPAddress()
            }
        }
        self.wiFiMonitor = monitor
    }

    func clearLog() {
        log.removeAll()
    }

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

    // MARK: - 服務與中繼模式切換

    private func startService() {
        do {
            let role: PeerNodeRole = isRelayMode ? .relay : .student
            let advertiser = PeerAdvertiser(
                serviceName: deviceName,
                preferredPort: customPort,
                role: role,
                nodeID: deviceID
            )
            try advertiser.start { [weak self] rawConnection in
                Task { @MainActor [weak self] in
                    guard let self else {
                        rawConnection.cancel()
                        return
                    }
                    self.acceptPeerConnection(rawConnection)
                }
            }
            self.advertiser = advertiser
            appendLog("正在監聽 \(PeerTransport.serviceType)（role=\(role.rawValue)）")
        } catch {
            appendLog("公布服務啟動失敗: \(error)")
        }
    }

    private func startSecondaryRelayAdvertiserIfNeeded() {
        guard isRelayMode,
              let extraPort = launchOptions.relayPort,
              extraPort > 0,
              extraPort != listeningPort else {
            return
        }
        do {
            let extra = PeerAdvertiser(
                serviceName: "\(deviceName)-Downlink",
                preferredPort: extraPort,
                role: .relay,
                nodeID: deviceID
            )
            try extra.start { [weak self] rawConnection in
                Task { @MainActor [weak self] in
                    guard let self, self.isRelayMode else {
                        rawConnection.cancel()
                        return
                    }
                    self.relayEngine.acceptConnection(rawConnection)
                }
            }
            self.relayDownstreamAdvertiser = extra
            appendLog("中繼次要監聽埠已啟動（port=\(extraPort)）")
        } catch {
            appendLog("中繼次要監聽埠啟動失敗: \(error)")
        }
    }

    private func connectToExplicitUpstream(host: String, port: UInt16) {
        let pipelineRef = videoPipeline
        let audioRef = audio
#if !FOCUSIN_STABLE
        let soundCastRef = soundCastPlayer
#endif
        let peer = PeerConnection(connectTo: host, port: port)
        peer.onCommand = { [weak self, weak peer] message in
            Task { @MainActor in
                guard let self, let peer else { return }
                self.handle(message, from: peer)
            }
        }
        peer.onFrame = { frameData in
            pipelineRef.ingestFrame(frameData)
        }
        peer.onFZT2 = { [weak self] fzt2Data in
            guard let pkt = RelayFramePacket.unpack(fzt2Data) else { return }
            pipelineRef.ingestFrame(pkt.innerFZHV, timestampUs: pkt.timestampUs)
            Task { @MainActor [weak self] in
                guard let self, self.activeStreamTier != pkt.tier else { return }
                self.activeStreamTier = pkt.tier
                let msg = "學生端串流層級切換 StreamTier=\(pkt.tier.label)"
                DiagLog.log(msg)
                self.appendLog(msg)
            }
        }
#if !FOCUSIN_STABLE
        peer.onSoundCast = { packetData in
            soundCastRef.receive(packetData: packetData)
        }
#endif
        peer.onAirPlayAudio = { packet in
            audioRef.playAirPlay(packet: packet)
        }
        peer.onAudio = { pcm, format in
            audioRef.play(pcm: pcm, format: format)
        }
        peer.onConnectionLost = { [weak self, weak peer] in
            Task { @MainActor in
                guard let self, let peer else { return }
                self.connections.removeAll { $0 === peer }
                if self.explicitUpstreamPeer === peer {
                    self.explicitUpstreamPeer = nil
                }
                self.connectionCount = self.connections.count
                if self.connections.isEmpty && self.isBroadcasting {
                    self.stopAllStreams()
                }
            }
        }
        explicitUpstreamPeer = peer
        connections.append(peer)
        connectionCount = connections.count
        peer.start()
        peer.send(CommandMessage.hello(role: .student, senderID: deviceID, senderName: deviceName))
    }

    func setRelayMode(_ enabled: Bool, dualDisplay: Bool? = nil) {
        if let dualDisplay {
            setRelayDualDisplay(dualDisplay)
        }
        guard enabled != isRelayMode else { return }
        isRelayMode = enabled

        if enabled {
            let oldConns = connections
            let oldAudio = audioPeers
            connections.removeAll()
            audioPeers.removeAll()
            connectionCount = 0
            for c in oldConns {
                c.onConnectionLost = nil
                c.close()
            }
            for a in oldAudio {
                a.onConnectionLost = nil
                a.close()
            }
            if !isRelayDualDisplay {
                stopAllStreams()
            }
            let effectivePort = advertiser?.actualPort ?? customPort ?? PeerTransport.defaultPort
            listeningPort = effectivePort
            relayEngine.setListenPort(effectivePort)
            relayEngine.start()
            advertiser?.updateRole(.relay, nodeID: deviceID)
            startSecondaryRelayAdvertiserIfNeeded()
            refreshRelayPublishedState()
            appendLog("已切換為中繼節點模式（port=\(effectivePort)）")
        } else {
            relayDownstreamAdvertiser?.stop()
            relayDownstreamAdvertiser = nil
            relayEngine.stop()
            hasUpstreamConnection = false
            upstreamTeacherName = nil
            relayDownstreamCount = 0
            relayDownstreamNames = []
            relayForwardedVideoCount = 0
            relayForwardedAudioCount = 0
            relayCachedIDRCount = 0
            connectionCount = connections.count
            advertiser?.updateRole(.student, nodeID: deviceID)
            appendLog("已切回一般學生端模式")
        }
    }

    func setRelayDualDisplay(_ enabled: Bool) {
        isRelayDualDisplay = enabled
        dualDisplayFlag.set(enabled)
        if !enabled && isRelayMode {
            stopAllStreams()
        }
    }

    private func refreshRelayPublishedState(from snapshot: RelayEngine.TelemetrySnapshot? = nil) {
        guard isRelayMode else { return }
        let snap = snapshot ?? relayEngine.snapshotTelemetry()
        let downs = relayEngine.downstreamSnapshot()
        hasUpstreamConnection = snap.upstreamConnected
        upstreamTeacherName = snap.upstreamConnected ? (relayEngine.currentUpstreamName() ?? "教師端") : nil
        relayDownstreamCount = snap.downstreamCount
        relayDownstreamNames = downs.map(\.name)
        relayForwardedVideoCount = snap.videoFramesForwarded
        relayForwardedAudioCount = snap.audioPacketsForwarded
        relayCachedIDRCount = relayEngine.cachedIDRCount()
        connectionCount = snap.upstreamConnected ? 1 : 0
    }

    func acceptPeerConnection(_ rawConnection: NWConnection) {
        if isRelayMode {
            relayEngine.acceptConnection(rawConnection)
            return
        }

        let pipelineRef = videoPipeline
        let audioRef = audio
#if !FOCUSIN_STABLE
        let soundCastRef = soundCastPlayer
#endif
        let peer = PeerConnection(accepted: rawConnection)
        peer.onCommand = { [weak self, weak peer] message in
            Task { @MainActor in
                guard let self, let peer else { return }
                self.handle(message, from: peer)
            }
        }
        peer.onFrame = { frameData in
            pipelineRef.ingestFrame(frameData)
        }
        peer.onFZT2 = { [weak self] fzt2Data in
            guard let pkt = RelayFramePacket.unpack(fzt2Data) else { return }
            pipelineRef.ingestFrame(pkt.innerFZHV, timestampUs: pkt.timestampUs)
            Task { @MainActor [weak self] in
                guard let self, self.activeStreamTier != pkt.tier else { return }
                self.activeStreamTier = pkt.tier
                let msg = "學生端串流層級切換 StreamTier=\(pkt.tier.label)"
                DiagLog.log(msg)
                self.appendLog(msg)
            }
        }
#if !FOCUSIN_STABLE
        peer.onSoundCast = { packetData in
            soundCastRef.receive(packetData: packetData)
        }
#endif
        peer.onAirPlayAudio = { packet in
            audioRef.playAirPlay(packet: packet)
        }
        peer.onAudio = { pcm, format in
            audioRef.play(pcm: pcm, format: format)
        }
        peer.onConnectionLost = { [weak self, weak peer] in
            Task { @MainActor in
                guard let self, let peer else { return }
                let wasAudio = self.audioPeers.contains(where: { $0 === peer })
                self.audioPeers.removeAll { $0 === peer }
                self.connections.removeAll { $0 === peer }
                self.connectionCount = self.connections.count
                if !wasAudio {
                    if self.connections.isEmpty && self.isBroadcasting {
                        self.stopAllStreams()
                    }
                    self.appendLog("教師連線已中斷")
                }
            }
        }
        self.connections.append(peer)
        self.connectionCount = self.connections.count
        peer.start()
        peer.send(CommandMessage.hello(role: .student, senderID: self.deviceID, senderName: self.deviceName))
        self.appendLog("教師已連線（\(self.connectionCount) 台）")
    }

    private func sendKeyframeRequestToTeacher() {
        guard isBroadcasting else { return }
        let targets = connections.filter { !$0.isClosedState }
        guard !targets.isEmpty else { return }
        let msg = CommandMessage(type: .requestKeyframe, senderID: deviceID, senderName: deviceName)
        for peer in targets {
            peer.send(msg)
        }
    }

    // MARK: - 命令分發

    private func handle(_ message: CommandMessage, from peer: PeerConnection) {
        switch message.type {
        case .hello:
            if message.payload == "audio" {
                connections.removeAll { $0 === peer }
                connectionCount = connections.count
                if !audioPeers.contains(where: { $0 === peer }) {
                    audioPeers.append(peer)
                }
                appendLog("音訊通道已建立")
            } else {
                appendLog("收到握手（\(message.declaredRole?.rawValue ?? "教師")）")
                peer.send(CommandMessage.helloAck(role: .student, senderID: deviceID, senderName: deviceName))
            }

        case .helloAck:
            break

        case .relayAssign:
            if let assign = CommandMessage.decodeJSONPayload(RelayAssignPayload.self, from: message.payload),
               let firstTarget = assign.targets.first(where: { $0.host != nil && $0.port != nil }),
               let host = firstTarget.host, let port = firstTarget.port {
                connectToExplicitUpstream(host: host, port: port)
            }

        case .ping:
            peer.send(CommandMessage(type: .pong, senderID: deviceID, senderName: deviceName, payload: message.payload))

        case .lock:
            appendLog("收到鎖定指令")
            kiosk.enterKiosk()

        case .unlock:
            appendLog("收到解鎖指令")
            kiosk.exitKiosk()

        case .shutdown:
            appendLog("收到關機指令")
            QuitGuard.authorizeQuit()
            kiosk.exitKiosk()
            runSystemEventScript("tell application \"System Events\" to shut down")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                NSApp.terminate(nil)
            }

        case .restart:
            appendLog("收到重新啟動指令")
            QuitGuard.authorizeQuit()
            kiosk.exitKiosk()
            runSystemEventScript("tell application \"System Events\" to restart")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                NSApp.terminate(nil)
            }

        case .launchApp:
            if let bundleID = message.payload {
                launchApp(bundleID: bundleID)
            }

        case .deleteAllFiles:
            appendLog("收到清空文件指令（Documents + Downloads）")
            let result = FileWipeManager.wipeUserFolders()
            appendLog(result)
            peer.send(CommandMessage(type: .wipeResult, senderID: deviceID, senderName: deviceName, payload: result))

        case .setAdminPassword:
            if let password = message.payload {
                do {
                    try KioskConfig.setAdminPasswordFromTeacher(password)
                    appendLog("已接收教師端下發的管理員密碼")
                } catch {
                    appendLog("管理員密碼設定失敗：密碼需至少 4 字元")
                }
            }

        case .setBrightness:
            if let payload = message.payload, let value = Float(payload) {
                BrightnessManager.shared.set(value)
                appendLog("收到亮度指令：\(Int(value * 100))%")
            }

        case .wipeResult:
            break

        case .switchDisplay:
            if let payload = message.payload {
                appendLog("收到切換顯示器通知：\(payload)")
            }

        case .streamStart:
            isBroadcasting = true
            engageStreamKeepAliveIfNeeded()
            if message.payload == "multicast" {
                videoPipeline.startMulticast()
                startMulticastAudio()
                appendLog("組播畫面與音訊接收已啟動（\(MulticastTransport.group):\(MulticastTransport.videoPort)）")
            } else {
                videoPipeline.startUnicast()
                startUnicastAudio()
                appendLog("單播高清畫面接收已啟動（H.264 硬解 over WebSocket）")
            }

        case .streamFrame:
            break

        case .streamStop:
            stopAllStreams()

        case .requestKeyframe:
            break

        case .relayDegrade:
            if let degrade = RelayDegradePayload.decode(from: message.payload) {
                activeStreamTier = degrade.targetTier
                let msg = "收到 relayDegrade 通知：StreamTier=\(degrade.targetTier.label)"
                DiagLog.log(msg)
                appendLog(msg)
            }

        case .multicastProbeStart:
            startMulticastProbe(params: message.payload)
        case .multicastProbeReport:
            break
        case .multicastProbeStop:
            stopMulticastProbe()

        default:
            break
        }
    }

    private func applyDualDisplayUpstreamCommand(_ message: CommandMessage) {
        switch message.type {
        case .lock:
            kiosk.enterKiosk()
        case .unlock:
            kiosk.exitKiosk()
        case .setBrightness:
            if let payload = message.payload, let value = Float(payload) {
                BrightnessManager.shared.set(value)
            }
        case .streamStart:
            isBroadcasting = true
            engageStreamKeepAliveIfNeeded()
            videoPipeline.startUnicast()
            startUnicastAudio()
        case .streamStop:
            stopAllStreams()
        default:
            break
        }
    }

    private func engageStreamKeepAliveIfNeeded() {
        guard !streamKeepAliveEngaged else { return }
        streamKeepAliveEngaged = true
        DisplayKeepAlive.shared.engage()
    }

    private func releaseStreamKeepAliveIfNeeded() {
        guard streamKeepAliveEngaged else { return }
        streamKeepAliveEngaged = false
        DisplayKeepAlive.shared.release()
    }

    private func stopAllStreams() {
        isBroadcasting = false
        isReceivingAudio = false
        audioOutputLevel = 0
        activeStreamTier = .primary
        videoPipeline.stop()
        stopMulticastAudio()
        stopUnicastAudio()
        kiosk.clearBroadcastImage()
        releaseStreamKeepAliveIfNeeded()
    }

    // MARK: - 組播 / 單播音訊控制

    private func startMulticastAudio() {
        multicastAudio.stop()
        let audioRef = audio
#if !FOCUSIN_STABLE
        soundCastPlayer.ensureStarted()
        let soundCastRef = soundCastPlayer
#else
        audio.start()
#endif
        multicastAudio.startReceiver(port: MulticastTransport.audioPort, ifaceIP: nil) { data in
#if !FOCUSIN_STABLE
            if data.count >= PeerConnection.soundCastHeaderSize && data.prefix(4).elementsEqual(PeerConnection.soundCastMagic) {
                soundCastRef.receive(packetData: data)
                return
            }
#endif
            if let packet = MulticastTransport.unpackAirPlayAudio(data) {
                audioRef.playAirPlay(packet: packet)
            } else if let legacy = MulticastTransport.unpackAudio(data) {
                audioRef.play(pcm: legacy.pcm, format: legacy.format)
            }
        }
    }

    private func stopMulticastAudio() {
        multicastAudio.stop()
        audio.stop()
#if !FOCUSIN_STABLE
        soundCastPlayer.stopSession()
#endif
    }

    private func startUnicastAudio() {
#if !FOCUSIN_STABLE
        soundCastPlayer.ensureStarted()
#endif
    }

    private func stopUnicastAudio() {
        audio.stop()
#if !FOCUSIN_STABLE
        soundCastPlayer.stopSession()
#endif
    }

    // MARK: - AP 組播探測

    private let probeReceiver = MulticastTransport()
    private let probeStats = MulticastProbeStats()
    private var probeReportTimer: Timer?
    private var probeSendingPeer: PeerConnection?

    private func startMulticastProbe(params: String?) {
        probeStats.resetForProbe()
        probeSendingPeer = connections.first
        let statsRef = probeStats
        probeReceiver.startReceiver(port: MulticastTransport.probePort, ifaceIP: nil) { data in
            statsRef.record(packet: data)
        }
        appendLog("組播探測統計已啟動（\(MulticastTransport.group):\(MulticastTransport.probePort)）")
        probeReportTimer?.invalidate()
        probeReportTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reportProbeStats() }
        }
        _ = params
    }

    private func reportProbeStats() {
        let (mbps, loss, packets) = probeStats.windowStats()
        let report = "\(packets),\(String(format: "%.2f", mbps)),\(String(format: "%.1f", loss))"
        if let peer = probeSendingPeer {
            peer.send(CommandMessage(type: .multicastProbeReport, senderID: deviceID,
                                     senderName: deviceName, payload: report))
        }
    }

    private func stopMulticastProbe() {
        probeReportTimer?.invalidate()
        probeReportTimer = nil
        probeReceiver.stop()
        appendLog("組播探測統計已停止")
    }

    // MARK: - 系統動作

    private func launchApp(bundleID: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            appendLog("未找到應用程式: \(bundleID)")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                Task { @MainActor in self.appendLog("啟動失敗: \(error.localizedDescription)") }
            }
        }
    }

    private func runSystemEventScript(_ source: String) {
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            appendLog("系統命令執行失敗 (System Events): \(error)")
            let isShutDown = source.contains("shut down")
            let finderScript = isShutDown
                ? "tell application \"Finder\" to shut down"
                : "tell application \"Finder\" to restart"
            var finderError: NSDictionary?
            NSAppleScript(source: finderScript)?.executeAndReturnError(&finderError)
            if let finderError {
                appendLog("系統命令執行失敗 (Finder): \(finderError)")
                let fallbackScript = isShutDown
                    ? "do shell script \"shutdown -h now\" with administrator privileges"
                    : "do shell script \"shutdown -r now\" with administrator privileges"
                var fbError: NSDictionary?
                NSAppleScript(source: fallbackScript)?.executeAndReturnError(&fbError)
                if let fbError {
                    appendLog("系統命令執行失敗 (fallback): \(fbError)")
                }
            }
        }
    }

    private func appendLog(_ text: String) {
        log.append(text)
        if log.count > 200 {
            log.removeFirst(log.count - 200)
        }
    }
}
