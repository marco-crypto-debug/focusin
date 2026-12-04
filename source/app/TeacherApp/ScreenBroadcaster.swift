import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// 廣播畫質模式（教師端介面可切換，兼顧 Retina 文字銳利度與多機吞吐穩定性）。
enum BroadcastQuality: String, CaseIterable, Identifiable {
    case auto, low, mid, high

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自動"
        case .low:  return "低"
        case .mid:  return "中"
        case .high: return "高"
        }
    }
}

/// 教師屏幕採集與硬體編碼引擎：
/// - 全版本統一走 ScreenCaptureKit (NV12) → VideoToolbox H.264 CABAC 硬體編碼（零拷貝直通）
/// - 偵測顯示器真實 Retina 物理像素並偶數對齊，細字與程式碼邊緣銳利不發虛
/// - 內建靜止畫面銳化補幀（滑動停止 220ms 自動補送高清精修幀）與新學生加入秒開關鍵幀保活
/// - 多裝置自適應碼率調節 + 16-bit 立體聲低頻寬音訊聚合
final class ScreenBroadcaster: NSObject {
    /// 每幀 `FZHV` H.264 封包回呼（在編碼回呼佇列觸發）。
    var onFrame: ((Data) -> Void)?
    /// 兩級分層同播回呼（`StreamTier.primary` >= 1080p 與 `StreamTier.secondary` 720p）。
    var onSimulcastFrame: ((StreamTier, Data) -> Void)?
    var onMultiDisplayFrame: ((MultiDisplayStreamPacket) -> Void)?
    var onStartError: ((String) -> Void)?
    /// 即時畫面縮圖預覽回呼（供教師端 Studio UI 本地預覽使用）
    var onPreviewImage: ((NSImage?) -> Void)?

#if !FOCUSIN_STABLE
    private let soundCast = SoundCastCapturer()
    /// SoundCast v2 (`FZS2`) 16-bit 48kHz 立體聲封包輸出回呼
    var onSoundCastPacket: ((Data) -> Void)? {
        didSet { soundCast.onPacket = onSoundCastPacket }
    }
    /// 即時音訊輸入電平回呼（0.0 ... 1.0，供教師端 VU 指示器顯示）
    var onAudioLevel: ((Float) -> Void)? {
        didSet { soundCast.onLevelUpdate = onAudioLevel }
    }

    /// 廣播進行中即時切換靜音/開啟聲音（無需重啟 SCStream，畫面零黑屏零中斷）
    func setAudioMuted(_ muted: Bool) {
        withAudio = !muted
        soundCast.setMuted(muted)
    }

    /// 發送 420ms C5→G5 測試和弦音訊，供教師一鍵確認學生端喇叭正常發聲
    func emitTestAudioChime() {
        soundCast.emitTestChime()
    }
#endif

    /// 目前畫質模式（教師端切換後，廣播中會即時重啟套用）。
    private var _quality: BroadcastQuality = .high
    var quality: BroadcastQuality {
        get {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            return _quality
        }
        set {
            lifecycleLock.lock()
            _quality = newValue
            lifecycleLock.unlock()
        }
    }
    /// 是否同步傳送聲音（教師端可關閉，僅傳畫面）。
    private var _withAudio = true
    var withAudio: Bool {
        get {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            return _withAudio
        }
        set {
            lifecycleLock.lock()
            _withAudio = newValue
            lifecycleLock.unlock()
        }
    }

    /// 目前即時串流參數（供 Studio UI 儀表板顯示）
    private var _activeWidth: Int = 1920
    private var _activeHeight: Int = 1080
    private var _activeFPS: Int = 30
    var activeWidth: Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _activeWidth
    }
    var activeHeight: Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _activeHeight
    }
    var activeFPS: Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _activeFPS
    }
    var activeBitrateMbps: Double {
        Double(h264Encoder.currentBitrate) / 1_000_000.0
    }
    var activeSecondaryWidth: Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _activeSecondaryWidth
    }
    var activeSecondaryHeight: Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _activeSecondaryHeight
    }
    var activeSecondaryFPS: Int {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return _activeSecondaryFPS
    }
    var activeSecondaryBitrateMbps: Double {
        Double(secondaryEncoder.currentBitrate) / 1_000_000.0
    }

    private var _activePeerCount: Int = 1
    private var _activeIsMulticast: Bool = false
    private var _activeNativeWidth: Int = 1920
    private var _activeNativeHeight: Int = 1080
    private var _simulcastArmed: Bool = false
    private var _secondaryStreamActive: Bool = false
    private var _activeSecondaryWidth: Int = 1280
    private var _activeSecondaryHeight: Int = 720
    private var _activeSecondaryFPS: Int = 15
    private var lastSecondaryDispatchTime: CFTimeInterval = 0
    private var secondaryNeedsKeyframe = false

    private var _availableDisplays: [SCDisplay] = []
    var availableDisplays: [SCDisplay] {
        get {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            return _availableDisplays
        }
        set {
            lifecycleLock.lock()
            _availableDisplays = newValue
            lifecycleLock.unlock()
        }
    }
    private var _selectedDisplayID: CGDirectDisplayID?
    var selectedDisplayID: CGDirectDisplayID? {
        get {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            return _selectedDisplayID
        }
        set {
            lifecycleLock.lock()
            _selectedDisplayID = newValue
            lifecycleLock.unlock()
        }
    }
    private var _activeFilter: SCContentFilter?
    private var _hasAudioOutput = false

    private let lifecycleLock = NSLock()
    private var sessionGeneration: UInt64 = 0
    private var configGeneration: UInt64 = 0
    private var stream: SCStream?
    private var keepaliveTimer: DispatchSourceTimer?
    private let h264Encoder = H264Encoder()
    private let secondaryEncoder = H264Encoder()
    private let captureQueue = DispatchQueue(label: "focusin.screen.capture", qos: .userInitiated)
    private let secondaryQueue = DispatchQueue(label: "focusin.screen.secondary", qos: .userInitiated)
    private let previewQueue = DispatchQueue(label: "focusin.screen.preview", qos: .utility)
    private var lastCongestionKeyframeTime: CFTimeInterval = 0

    // —— 次串流 (720p) 硬體縮放與緩衝池（僅在 secondaryQueue 上存取）——
    private var secondaryTransferSession: VTPixelTransferSession?
    private var secondaryPixelPool: CVPixelBufferPool?
    private var secondaryPoolWidth: Int = 0
    private var secondaryPoolHeight: Int = 0
    private var secondaryEncoderRunning = false

    private let previewLock = NSLock()
    private var lastPreviewTimestamp: CFTimeInterval = 0
    private var _previewInFlight = false

    // —— 靜止畫面銳化補幀與新裝置關鍵幀保活（僅在 captureQueue 上存取）——
    private var latestPixelBuffer: CVPixelBuffer?
    private var lastCaptureTime: CFTimeInterval = 0
    private var lastEncodeActivityTime: CFTimeInterval = 0
    private var didSendStaticRefinement = false
    private var pendingKeyframeOnIdle = false

    deinit {
        let (activeStream, timerToCancel): (SCStream?, DispatchSourceTimer?) = lifecycleLock.withLock {
            sessionGeneration &+= 1
            configGeneration &+= 1
            let s = stream
            stream = nil
            _hasAudioOutput = false
            let t = keepaliveTimer
            keepaliveTimer = nil
            return (s, t)
        }
        timerToCancel?.cancel()
        activeStream?.stopCapture { _ in }
#if !FOCUSIN_STABLE
        soundCast.stopSession()
#endif
        h264Encoder.stop()
        secondaryEncoder.stop()
        if let ts = secondaryTransferSession {
            VTPixelTransferSessionInvalidate(ts)
            secondaryTransferSession = nil
        }
        secondaryPixelPool = nil
    }

    // MARK: - Retina 物理像素與多裝置自適應參數計算

    /// 取得顯示器真實物理像素尺寸（解決 `SCDisplay.width` 僅回傳邏輯點導致 Retina 降半模糊的問題）。
    static func nativePixelDimensions(for display: SCDisplay) -> (width: Int, height: Int, backingScale: Double) {
        if let mode = CGDisplayCopyDisplayMode(display.displayID),
           mode.pixelWidth >= display.width, mode.pixelWidth > 0, mode.pixelHeight > 0 {
            let scale = Double(mode.pixelWidth) / Double(max(display.width, 1))
            return (mode.pixelWidth, mode.pixelHeight, max(1.0, scale))
        }
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == display.displayID {
                let s = max(1.0, Double(screen.backingScaleFactor))
                return (Int((Double(display.width) * s).rounded()),
                        Int((Double(display.height) * s).rounded()),
                        s)
            }
        }
        let fallbackScale = display.width <= 2048 ? 2.0 : 1.0
        return (Int(Double(display.width) * fallbackScale),
                Int(Double(display.height) * fallbackScale),
                fallbackScale)
    }

    /// 計算採集像素尺寸與目標幀率（嚴格保證寬高為偶數，避免 H.264 4:2:0 奇數邊界模糊與失真）。
    /// 針對 50 台教室目標：中繼模式（1→2/4 中繼）與組播模式於高／自動檔位皆可穩定輸出 2K (2560×1440) @ 30fps，
    /// 直連單播最高 50 台亦嚴格鎖定 ≥ 1920×1080 (1080p) 解析度下限。
    static func computeCaptureDimensions(nativeWidth: Int,
                                         nativeHeight: Int,
                                         quality: BroadcastQuality,
                                         peerCount: Int,
                                         isMulticast: Bool) -> (width: Int, height: Int, fps: Int) {
        let safeNativeW = max(640, nativeWidth)
        let safeNativeH = max(360, nativeHeight)

        let maxTargetWidth: Int
        let fps: Int
        switch quality {
        case .high:
            if isMulticast {
                // 組播含 XOR FEC：全班 50 台共用單一 2K 串流
                maxTargetWidth = 2560
                fps = 30
            } else if peerCount <= 2 {
                // 1~2 台單播（含 1→2 中繼模式）解鎖 2K+ Retina 60fps
                maxTargetWidth = 2560
                fps = 60
            } else if peerCount <= 4 {
                // 1→4 中繼模式（承載 50 台學生）：穩定 2K (2560×1440) @ 30fps
                maxTargetWidth = 2560
                fps = 30
            } else if peerCount <= 12 {
                maxTargetWidth = 1920
                fps = 30
            } else {
                // 直連單播 13~50 台：維持 ≥1080p 24fps
                maxTargetWidth = 1920
                fps = 24
            }
        case .auto:
            if isMulticast || peerCount <= 4 {
                maxTargetWidth = 2560
                fps = 30
            } else if peerCount <= 12 {
                maxTargetWidth = 1920
                fps = 30
            } else {
                maxTargetWidth = 1920
                fps = 24
            }
        case .mid:
            maxTargetWidth = 1920
            fps = (!isMulticast && peerCount > 16) ? 24 : 30
        case .low:
            maxTargetWidth = 1280
            fps = (!isMulticast && peerCount > 24) ? 20 : 24
        }

        let enforce1080pFloor = (maxTargetWidth >= 1920 && safeNativeW >= 1920 && safeNativeH >= 1080)
        let minHeightScale = enforce1080pFloor ? (1080.0 / Double(safeNativeH)) : 0.0
        let scale = min(1.0, max(Double(maxTargetWidth) / Double(safeNativeW), minHeightScale))
        var evenW = max(2, Int((Double(safeNativeW) * scale).rounded()) & ~1)
        var evenH = max(2, Int((Double(safeNativeH) * scale).rounded()) & ~1)
        if enforce1080pFloor {
            evenW = max(1920, evenW)
            evenH = max(1080, evenH)
        }
        return (evenW, evenH, fps)
    }

    /// 依畫質檔位、解析度、幀率與當前連線目標數計算最佳 H.264 目標碼率（bps）。
    static func computeTargetBitrate(width: Int,
                                     height: Int,
                                     fps: Int,
                                     quality: BroadcastQuality,
                                     peerCount: Int,
                                     isMulticast: Bool) -> Int {
        let pixelRatio = max(0.4, min(2.4, Double(width * height) / Double(1920 * 1080)))
        let fpsBoost = fps > 30 ? 1.35 : 1.0

        let singlePeerBase: Double
        let floorBitrate: Int
        switch quality {
        case .high:
            singlePeerBase = 14_000_000 * pixelRatio * fpsBoost
            floorBitrate = 3_500_000
        case .auto:
            singlePeerBase = 10_500_000 * pixelRatio * fpsBoost
            floorBitrate = 2_600_000
        case .mid:
            singlePeerBase = 6_500_000 * pixelRatio
            floorBitrate = 2_000_000
        case .low:
            singlePeerBase = 3_200_000 * pixelRatio
            floorBitrate = 1_200_000
        }

        if isMulticast {
            // 組播模式（含 12.5% XOR FEC 冗餘）：開放至 12 Mbps 以支撐 50 台同步 2K (2560×1440) 高清文字與影片
            let multicastCap: Int
            switch quality {
            case .high: multicastCap = 12_000_000
            case .auto: multicastCap = 9_000_000
            case .mid:  multicastCap = 6_000_000
            case .low:  multicastCap = 3_000_000
            }
            return max(min(floorBitrate, multicastCap), min(Int(singlePeerBase), multicastCap))
        }

        // 單播 / 中繼模式：因音訊已由 AAC-ELD 壓縮至 ~96kbps（節省 16 倍頻寬），
        // 總影像預算提升至 60 Mbps；1→2/4 中繼時每條上行皆可享 12~22 Mbps 完整 2K 畫質，
        // 50 台直連單播亦可維持 ≥ 1.2 Mbps 1080p 清晰度。
        let singleCap = min(Int(singlePeerBase), 22_000_000)
        let count = max(1, peerCount)
        if count == 1 {
            return max(floorBitrate, singleCap)
        }
        let totalUnicastBudget = 60_000_000
        let perPeerShare = totalUnicastBudget / count
        let dynamicFloor = min(floorBitrate, max(800_000, perPeerShare))
        return max(dynamicFloor, min(singleCap, perPeerShare))
    }

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        lifecycleLock.lock()
        let match = (sessionGeneration == gen)
        lifecycleLock.unlock()
        return match
    }

    private func isCurrentConfig(_ gen: UInt64, configGen: UInt64) -> Bool {
        lifecycleLock.lock()
        let match = (sessionGeneration == gen && configGeneration == configGen)
        lifecycleLock.unlock()
        return match
    }

    private func currentGeneration() -> UInt64 {
        lifecycleLock.lock()
        let gen = sessionGeneration
        lifecycleLock.unlock()
        return gen
    }

    private func currentIsMulticast() -> Bool {
        lifecycleLock.lock()
        let m = _activeIsMulticast
        lifecycleLock.unlock()
        return m
    }

    private func setStreamIfCurrent(_ newStream: SCStream?, audioEnabled: Bool, generation gen: UInt64) {
        lifecycleLock.lock()
        if sessionGeneration == gen {
            stream = newStream
            _hasAudioOutput = audioEnabled
        }
        lifecycleLock.unlock()
    }

    static func computeSecondaryDimensions(nativeWidth: Int, nativeHeight: Int) -> (width: Int, height: Int) {
        let safeW = max(640, nativeWidth)
        let safeH = max(360, nativeHeight)
        let scale = min(1.0, min(1280.0 / Double(safeW), 720.0 / Double(safeH)))
        let evenW = max(640, Int((Double(safeW) * scale).rounded()) & ~1)
        let evenH = max(360, Int((Double(safeH) * scale).rounded()) & ~1)
        return (evenW, evenH)
    }

    /// 供 TeacherViewModel 在啟用中繼或次級降規時動態切換雙串流同播（Primary >=1080p + Secondary 720p）。
    func setSimulcast(armed: Bool, secondaryActive: Bool) {
        let (wasSecondary, nativeW, nativeH, hasActiveStream, gen) = lifecycleLock.withLock { () -> (Bool, Int, Int, Bool, UInt64) in
            let prev = _secondaryStreamActive
            _simulcastArmed = armed
            _secondaryStreamActive = secondaryActive
            if !prev && secondaryActive {
                secondaryNeedsKeyframe = true
            }
            return (prev, _activeNativeWidth, _activeNativeHeight, stream != nil, sessionGeneration)
        }

        if secondaryActive && hasActiveStream {
            let sDims = Self.computeSecondaryDimensions(nativeWidth: nativeW, nativeHeight: nativeH)
            lifecycleLock.withLock {
                _activeSecondaryWidth = sDims.width
                _activeSecondaryHeight = sDims.height
                _activeSecondaryFPS = 15
            }
            secondaryQueue.async { [weak self] in
                guard let self, self.isCurrentGeneration(gen) else { return }
                self.ensureSecondaryEncoderStartedLocked(width: sDims.width, height: sDims.height, fps: 15, bitrate: 1_500_000)
                if !wasSecondary {
                    self.secondaryEncoder.requestKeyframe()
                }
            }
            if !wasSecondary {
                requestSecondaryKeyframe()
            }
        } else if !armed && !secondaryActive {
            stopSecondaryStream()
        }
    }

    func requestSecondaryKeyframe() {
        secondaryEncoder.requestKeyframe()
        lifecycleLock.withLock {
            secondaryNeedsKeyframe = true
        }
        captureQueue.async { [weak self] in
            guard let self, let buf = self.latestPixelBuffer else { return }
            self.dispatchSecondaryEncode(buf, pts: nil, now: CACurrentMediaTime(), force: true)
        }
    }

    private func stopSecondaryStream() {
        secondaryEncoder.stop()
        secondaryQueue.async { [weak self] in
            guard let self else { return }
            self.secondaryEncoderRunning = false
            if let ts = self.secondaryTransferSession {
                VTPixelTransferSessionInvalidate(ts)
                self.secondaryTransferSession = nil
            }
            self.secondaryPixelPool = nil
            self.secondaryPoolWidth = 0
            self.secondaryPoolHeight = 0
        }
    }

    private func ensureSecondaryEncoderStartedLocked(width: Int, height: Int, fps: Int, bitrate: Int) {
        let needsRestart = !secondaryEncoderRunning || secondaryPoolWidth != width || secondaryPoolHeight != height
        guard needsRestart else { return }

        secondaryEncoder.start(
            width: width,
            height: height,
            fps: fps,
            bitrate: bitrate,
            keyframeInterval: 1.0
        ) { [weak self] data, key, sps, pps in
            let fzhv = MulticastTransport.packH264Frame(data, key: key, sps: sps, pps: pps)
            self?.onSimulcastFrame?(.secondary, fzhv)
        }
        secondaryEncoderRunning = true

        if secondaryTransferSession == nil {
            var ts: VTPixelTransferSession?
            if VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &ts) == noErr, let ts {
                VTSessionSetProperty(ts, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Trim)
                secondaryTransferSession = ts
            }
        }
        if secondaryPoolWidth != width || secondaryPoolHeight != height || secondaryPixelPool == nil {
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            var pool: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pbAttrs as CFDictionary, &pool) == kCVReturnSuccess {
                secondaryPixelPool = pool
                secondaryPoolWidth = width
                secondaryPoolHeight = height
            }
        }
        DiagLog.log("同播 Secondary 720p 編碼器就緒（\(width)x\(height) @\(fps)fps, \(bitrate / 1000)kbps）")
    }

    private func dispatchSecondaryEncode(_ pixelBuffer: CVPixelBuffer, pts: CMTime?, now: CFTimeInterval, force: Bool) {
        let (active, forceKey, nativeW, nativeH, gen) = lifecycleLock.withLock { () -> (Bool, Bool, Int, Int, UInt64) in
            guard _secondaryStreamActive, stream != nil else {
                return (false, false, 0, 0, sessionGeneration)
            }
            let minInterval: CFTimeInterval = 1.0 / 15.0 - 0.005
            let needKey = secondaryNeedsKeyframe
            if !force && !needKey && (now - lastSecondaryDispatchTime < minInterval) {
                return (false, false, 0, 0, sessionGeneration)
            }
            lastSecondaryDispatchTime = now
            if needKey { secondaryNeedsKeyframe = false }
            return (true, needKey || force, _activeNativeWidth, _activeNativeHeight, sessionGeneration)
        }
        guard active else { return }

        let sDims = Self.computeSecondaryDimensions(nativeWidth: nativeW, nativeHeight: nativeH)
        secondaryQueue.async { [weak self] in
            guard let self, self.isCurrentGeneration(gen) else { return }
            self.ensureSecondaryEncoderStartedLocked(width: sDims.width, height: sDims.height, fps: 15, bitrate: 1_500_000)
            guard let pool = self.secondaryPixelPool, let ts = self.secondaryTransferSession else { return }
            var dstOpt: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt) == kCVReturnSuccess,
                  let dst = dstOpt else { return }
            guard VTPixelTransferSessionTransferImage(ts, from: pixelBuffer, to: dst) == noErr else { return }
            if forceKey {
                self.secondaryEncoder.requestKeyframe()
            }
            self.secondaryEncoder.encode(dst, pts: pts)
        }
    }

    /// 供 TeacherViewModel 在學生增減或切換單播/組播時即時通知更新解析度、幀率與碼率。
    func updatePeerLoad(peerCount: Int, isMulticast: Bool) {
        lifecycleLock.lock()
        _activePeerCount = max(1, peerCount)
        _activeIsMulticast = isMulticast
        let nativeW = _activeNativeWidth
        let nativeH = _activeNativeHeight
        let curW = _activeWidth
        let curH = _activeHeight
        let curFPS = _activeFPS
        let currentQuality = _quality
        let gen = sessionGeneration
        configGeneration &+= 1
        let myCfgGen = configGeneration
        let activeStream = stream
        let clampedPeers = _activePeerCount
        let enableAudio = _hasAudioOutput
        lifecycleLock.unlock()

        h264Encoder.keyframeInterval = isMulticast ? 1.0 : 2.0
        let dims = Self.computeCaptureDimensions(
            nativeWidth: nativeW,
            nativeHeight: nativeH,
            quality: currentQuality,
            peerCount: clampedPeers,
            isMulticast: isMulticast
        )
        let newBitrate = Self.computeTargetBitrate(
            width: dims.width,
            height: dims.height,
            fps: dims.fps,
            quality: currentQuality,
            peerCount: clampedPeers,
            isMulticast: isMulticast
        )
        if (dims.width != curW || dims.height != curH || dims.fps != curFPS),
           let activeStream {
            lifecycleLock.lock()
            if sessionGeneration == gen && configGeneration == myCfgGen {
                _activeWidth = dims.width
                _activeHeight = dims.height
                _activeFPS = dims.fps
            }
            lifecycleLock.unlock()
            Task { [weak self] in
                guard let self, self.isCurrentConfig(gen, configGen: myCfgGen) else { return }
                let config = SCStreamConfiguration()
                config.width = dims.width
                config.height = dims.height
                config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(dims.fps))
                config.queueDepth = 3
                config.showsCursor = true
                config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                config.colorSpaceName = CGColorSpace.itur_709
                if #available(macOS 14.0, *) {
                    config.captureResolution = .best
                }
                Self.applyAudioConfiguration(to: config, enableAudio: enableAudio)
                try? await activeStream.updateConfiguration(config)
                guard self.isCurrentConfig(gen, configGen: myCfgGen) else { return }
                self.h264Encoder.start(
                    width: dims.width,
                    height: dims.height,
                    fps: dims.fps,
                    bitrate: newBitrate,
                    keyframeInterval: isMulticast ? 1.0 : 2.0
                ) { [weak self] data, key, sps, pps in
                    let fzhv = MulticastTransport.packH264Frame(data, key: key, sps: sps, pps: pps)
                    self?.onFrame?(fzhv)
                    self?.onSimulcastFrame?(.primary, fzhv)
                }
                DiagLog.log("多機自適應切換: \(dims.width)x\(dims.height) @\(dims.fps)fps, \(newBitrate / 1000)kbps (peers=\(clampedPeers))")
            }
        } else {
            h264Encoder.updateBitrate(newBitrate)
        }
    }

    /// 供單一學生端擁塞丟棄 P 幀後請求關鍵幀恢復：全域節流（≥1.0~2.2s），避免單機慢速觸發全體 200ms IDR 風暴。
    func requestCongestionKeyframe() {
        let now = CACurrentMediaTime()
        lifecycleLock.lock()
        let cooldown: CFTimeInterval = _activeIsMulticast ? 1.0 : (_activePeerCount <= 2 ? 1.5 : 2.2)
        guard now - lastCongestionKeyframeTime >= cooldown else {
            lifecycleLock.unlock()
            return
        }
        lastCongestionKeyframeTime = now
        lifecycleLock.unlock()
        requestKeyframe()
    }

    /// 供新加入或擁塞恢復的學生端即時請求關鍵幀（即使教師桌面完全靜止也能在 100ms 內補送畫面）。
    func requestKeyframe() {
        h264Encoder.requestKeyframe()
        captureQueue.async { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if let buf = self.latestPixelBuffer, now - self.lastCaptureTime >= 0.05 {
                self.lastEncodeActivityTime = now
                self.h264Encoder.encode(buf)
            } else {
                self.pendingKeyframeOnIdle = true
            }
        }
    }

    /// 建立 SCContentFilter：
    /// - 真實課堂（本機未同時運行 StudentApp）：使用顯示器級 `excludingWindows` 搭配 `excludesCurrentProcessAudio = true`，
    ///   100% 完整擷取全系統所有音訊來源（Safari WebKit.GPU、Chrome Helper、Music、VLC、CLI 工具等），同時隱藏教師端自身視窗。
    /// - 單機雙開測試（本機同時運行 StudentApp）：自動排除 StudentApp 應用程式以杜絕喇叭音訊回授嘯叫。
    private static func makeCaptureFilter(display: SCDisplay, content: SCShareableContent?) -> SCContentFilter {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let captureAllLocalAudio = CommandLine.arguments.contains("--capture-all-local-audio")

        if !captureAllLocalAudio, let apps = content?.applications {
            let studentApps = apps.filter { $0.bundleIdentifier.hasPrefix("com.classroom.student") }
            if !studentApps.isEmpty {
                let excludedApps = apps.filter { app in
                    if app.processID == myPID { return true }
                    let bid = app.bundleIdentifier
                    return bid.hasPrefix("com.classroom.student") || bid.hasPrefix("com.classroom.teacher")
                }
                return SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            }
        }

        let excludedWindows = content?.windows.filter { win in
            guard let app = win.owningApplication else { return false }
            if app.processID == myPID { return true }
            let bid = app.bundleIdentifier
            return bid.hasPrefix("com.classroom.teacher") || bid.hasPrefix("com.classroom.student")
        } ?? []
        return SCContentFilter(display: display, excludingWindows: excludedWindows)
    }

    private static func applyAudioConfiguration(to config: SCStreamConfiguration, enableAudio: Bool) {
#if FOCUSIN_STABLE
        config.capturesAudio = false
#else
        config.capturesAudio = enableAudio
        if enableAudio {
            config.sampleRate = SoundCastPacket.sampleRate
            config.channelCount = SoundCastPacket.channels
            config.excludesCurrentProcessAudio = true
        }
#endif
    }

    /// 啟動廣播。
    func start(peerCount: Int = 1,
               isMulticast: Bool = false,
               completion: @escaping () -> Void,
               onError: ((String) -> Void)? = nil) {
        let startHandler = completion
        lifecycleLock.lock()
        sessionGeneration &+= 1
        configGeneration &+= 1
        let myGen = sessionGeneration
        let oldStream = stream
        stream = nil
        _hasAudioOutput = false
        _activePeerCount = max(1, peerCount)
        _activeIsMulticast = isMulticast
        let shouldStartMuted = !_withAudio
        let timerToCancel = keepaliveTimer
        keepaliveTimer = nil
        lifecycleLock.unlock()

        timerToCancel?.cancel()
        oldStream?.stopCapture { _ in }
        h264Encoder.stop()

#if !FOCUSIN_STABLE
        self.soundCast.startNewSession(muted: shouldStartMuted)
#endif

        Task { [self] in
            guard self.isCurrentGeneration(myGen) else { return }
            guard CGPreflightScreenCaptureAccess() else {
                guard self.isCurrentGeneration(myGen) else { return }
                await MainActor.run {
                    let appName = ProcessInfo.processInfo.processName
                    let errMsg = "廣播需要「屏幕與系統音頻錄製」權限（macOS 15+ 名稱；舊系統叫「屏幕錄製」）。\n請開啟：系統設定 → 私隱與安全性 → 屏幕與系統音頻錄製 → 點「+」加入本 App（\(appName)）並開啟開關；若已在列表，請取消勾選再重新勾選。完成後重新點擊「廣播教師屏幕」。"
                    onError?(errMsg)
                    self.onStartError?(errMsg)
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    CGRequestScreenCaptureAccess()
                }
                return
            }

            var startedStream: SCStream?
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                                  onScreenWindowsOnly: true)
                let (validGen, targetDisplayOpt) = self.lifecycleLock.withLock { () -> (Bool, SCDisplay?) in
                    guard self.sessionGeneration == myGen else { return (false, nil) }
                    self._availableDisplays = content.displays
                    if let selID = self._selectedDisplayID, let match = content.displays.first(where: { $0.displayID == selID }) {
                        return (true, match)
                    } else if let first = content.displays.first {
                        self._selectedDisplayID = first.displayID
                        return (true, first)
                    } else {
                        return (true, nil)
                    }
                }
                guard validGen else { return }

                guard let targetDisplay = targetDisplayOpt else {
                    guard self.isCurrentGeneration(myGen) else { return }
                    await MainActor.run {
                        let msg = "未找到可廣播的顯示器。"
                        onError?(msg)
                        self.onStartError?(msg)
                    }
                    return
                }

                let filter = Self.makeCaptureFilter(display: targetDisplay, content: content)
                let native = Self.nativePixelDimensions(for: targetDisplay)

                let captureSetup = self.lifecycleLock.withLock { () -> (dims: (width: Int, height: Int, fps: Int), quality: BroadcastQuality, peers: Int, multicast: Bool, cfgGen: UInt64)? in
                    guard self.sessionGeneration == myGen else { return nil }
                    self._activeFilter = filter
                    self._activeNativeWidth = native.width
                    self._activeNativeHeight = native.height
                    let currentQuality = self._quality
                    let peers = self._activePeerCount
                    let multicast = self._activeIsMulticast
                    let dims = Self.computeCaptureDimensions(
                        nativeWidth: native.width,
                        nativeHeight: native.height,
                        quality: currentQuality,
                        peerCount: peers,
                        isMulticast: multicast
                    )
                    self._activeWidth = dims.width
                    self._activeHeight = dims.height
                    self._activeFPS = dims.fps
                    return (dims, currentQuality, peers, multicast, self.configGeneration)
                }
                guard let captureSetup else { return }
                let dims = captureSetup.dims
                let currentQuality = captureSetup.quality
                let peers = captureSetup.peers
                let multicast = captureSetup.multicast
                let myCfgGen = captureSetup.cfgGen

                let config = SCStreamConfiguration()
                config.width = dims.width
                config.height = dims.height
                config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(dims.fps))
                config.queueDepth = 3
                config.showsCursor = true // 顯示教師滑鼠游標，方便課堂指引講解
                config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                config.colorSpaceName = CGColorSpace.itur_709
                if #available(macOS 14.0, *) {
                    config.captureResolution = .best
                }

                let bitrate = Self.computeTargetBitrate(
                    width: dims.width,
                    height: dims.height,
                    fps: dims.fps,
                    quality: currentQuality,
                    peerCount: peers,
                    isMulticast: multicast
                )
                let gopSeconds: CFTimeInterval = multicast ? 1.0 : 2.0
                self.h264Encoder.start(
                    width: dims.width,
                    height: dims.height,
                    fps: dims.fps,
                    bitrate: bitrate,
                    keyframeInterval: gopSeconds
                ) { [weak weakSelf = self] data, key, sps, pps in
                    let fzhv = MulticastTransport.packH264Frame(data, key: key, sps: sps, pps: pps)
                    weakSelf?.onFrame?(fzhv)
                    weakSelf?.onSimulcastFrame?(.primary, fzhv)
                }
                DiagLog.log("廣播啟動 H.264 硬編: \(dims.width)x\(dims.height) @\(dims.fps)fps, \(bitrate / 1000)kbps (peers=\(peers), multicast=\(multicast))")

                // 非穩定版一律掛載 SCStream 音訊管線（即使初始為靜音），確保課堂中途切換靜音/開聲 0ms 無縫切換不黑屏
                Self.applyAudioConfiguration(to: config, enableAudio: true)

                var activeStream = SCStream(filter: filter, configuration: config, delegate: nil)
                try activeStream.addStreamOutput(self,
                                                 type: .screen,
                                                 sampleHandlerQueue: self.captureQueue)
#if !FOCUSIN_STABLE
                try activeStream.addStreamOutput(self,
                                                 type: .audio,
                                                 sampleHandlerQueue: self.soundCast.captureQueue)
                var audioEnabledForStream = true
#else
                let audioEnabledForStream = false
#endif
                do {
                    try await activeStream.startCapture()
                    startedStream = activeStream
                } catch {
#if !FOCUSIN_STABLE
                    // 容錯降級：若個別第三方虛擬聲卡驅動導致音訊管線啟動異常，自動降級為純畫面擷取，確保畫面廣播永不中斷
                    guard self.isCurrentGeneration(myGen) else { return }
                    DiagLog.log("SCStream 含音訊啟動異常 (\(error.localizedDescription))，自動降級純畫面重試")
                    Self.applyAudioConfiguration(to: config, enableAudio: false)
                    let fallbackStream = SCStream(filter: filter, configuration: config, delegate: nil)
                    try fallbackStream.addStreamOutput(self,
                                                       type: .screen,
                                                       sampleHandlerQueue: self.captureQueue)
                    try await fallbackStream.startCapture()
                    activeStream = fallbackStream
                    startedStream = fallbackStream
                    audioEnabledForStream = false
#else
                    throw error
#endif
                }

                guard self.isCurrentGeneration(myGen) else {
                    try? await activeStream.stopCapture()
                    self.h264Encoder.stop()
#if !FOCUSIN_STABLE
                    self.soundCast.stopSession()
#endif
                    return
                }

                self.setStreamIfCurrent(activeStream, audioEnabled: audioEnabledForStream, generation: myGen)

                let (needsLoadSync, latestPeers, latestMulticast) = self.lifecycleLock.withLock {
                    (self.sessionGeneration == myGen && self.configGeneration != myCfgGen,
                     self._activePeerCount,
                     self._activeIsMulticast)
                }
                if needsLoadSync {
                    self.updatePeerLoad(peerCount: latestPeers, isMulticast: latestMulticast)
                }

                self.startKeepaliveTimer(generation: myGen)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrentGeneration(myGen) else { return }
                    startHandler()
                }
            } catch {
                DiagLog.log("屏幕捕獲失敗: \(error)")
                try? await startedStream?.stopCapture()
                if self.isCurrentGeneration(myGen) {
                    self.stopKeepaliveTimer(ifGeneration: myGen)
#if !FOCUSIN_STABLE
                    self.soundCast.stopSession()
#endif
                    self.h264Encoder.stop()
                    self.setStreamIfCurrent(nil, audioEnabled: false, generation: myGen)
                    await MainActor.run {
                        let msg = "屏幕捕獲失敗：\(error.localizedDescription)\n請確認已授權「屏幕錄製」後重試。"
                        onError?(msg)
                        self.onStartError?(msg)
                    }
                }
            }
        }
    }

    private func startKeepaliveTimer(generation gen: UInt64) {
        guard isCurrentGeneration(gen) else { return }
        let timer = DispatchSource.makeTimerSource(queue: captureQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            guard let self, self.isCurrentGeneration(gen), let buf = self.latestPixelBuffer else { return }
            let now = CACurrentMediaTime()

            // 1) 新學生加入或慢速端請求關鍵幀，但畫面處於靜止狀態時立即補發
            if self.pendingKeyframeOnIdle {
                self.pendingKeyframeOnIdle = false
                self.h264Encoder.requestKeyframe()
                self.lastEncodeActivityTime = now
                self.h264Encoder.encode(buf)
                return
            }

            // 2) 滑動/切換投影片停止 220ms 後自動補送一幀無動態精修幀，讓靜態細字瞬間達到最高銳利度
            if !self.didSendStaticRefinement && (now - self.lastCaptureTime >= 0.22) {
                self.didSendStaticRefinement = true
                self.lastEncodeActivityTime = now
                self.h264Encoder.encode(buf)
                return
            }

            // 3) 桌面完全靜止時的低頻保活（組播每秒帶 SPS/PPS 供中途加入學生同步；單播僅約 1~2KB 極低流量維持心跳）
            let idleThreshold: CFTimeInterval = self.currentIsMulticast() ? 1.0 : 1.5
            if now - self.lastEncodeActivityTime >= idleThreshold {
                self.lastEncodeActivityTime = now
                self.h264Encoder.encode(buf)
                self.dispatchSecondaryEncode(buf, pts: nil, now: now, force: false)
            }
        }

        lifecycleLock.lock()
        guard sessionGeneration == gen else {
            lifecycleLock.unlock()
            timer.cancel()
            timer.resume()
            return
        }
        let old = keepaliveTimer
        keepaliveTimer = timer
        timer.resume()
        lifecycleLock.unlock()

        old?.cancel()
    }

    private func stopKeepaliveTimer(ifGeneration gen: UInt64? = nil) {
        lifecycleLock.lock()
        if let gen, sessionGeneration != gen {
            lifecycleLock.unlock()
            return
        }
        let old = keepaliveTimer
        keepaliveTimer = nil
        lifecycleLock.unlock()

        old?.cancel()
    }

    func stop() {
        lifecycleLock.lock()
        sessionGeneration &+= 1
        configGeneration &+= 1
        let activeStream = stream
        stream = nil
        _hasAudioOutput = false
        let timerToCancel = keepaliveTimer
        keepaliveTimer = nil
        lifecycleLock.unlock()

        previewLock.lock()
        _previewInFlight = false
        previewLock.unlock()

        timerToCancel?.cancel()
#if !FOCUSIN_STABLE
        soundCast.stopSession()
#endif
        activeStream?.stopCapture { _ in }
        captureQueue.async { [weak self] in
            self?.latestPixelBuffer = nil
            self?.didSendStaticRefinement = false
            self?.pendingKeyframeOnIdle = false
        }
        DispatchQueue.main.async { [weak self] in
            self?.onPreviewImage?(nil)
        }
        h264Encoder.stop()
        stopSecondaryStream()
    }

    func refreshDisplays() async -> [DisplayDescriptor] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return []
        }
        lifecycleLock.withLock {
            self._availableDisplays = content.displays
        }
        return content.displays.enumerated().map { idx, d in
            let native = Self.nativePixelDimensions(for: d)
            return DisplayDescriptor(
                id: d.displayID,
                index: idx,
                name: "顯示器 \(idx + 1)",
                width: d.width,
                height: d.height,
                isPrimary: idx == 0,
                scaleFactor: native.backingScale
            )
        }
    }

    func switchDisplay(to displayID: CGDirectDisplayID) async throws {
        let (myGen, myCfgGen, activeStreamOpt, matchOpt) = lifecycleLock.withLock { () -> (UInt64, UInt64, SCStream?, SCDisplay?) in
            self._selectedDisplayID = displayID
            let gen = sessionGeneration
            configGeneration &+= 1
            let cfgGen = configGeneration
            let s = stream
            let m = _availableDisplays.first(where: { $0.displayID == displayID })
            return (gen, cfgGen, s, m)
        }

        guard let activeStream = activeStreamOpt, let match = matchOpt else { return }
        let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard isCurrentConfig(myGen, configGen: myCfgGen) else { return }
        let newFilter = Self.makeCaptureFilter(display: match, content: content)
        lifecycleLock.withLock {
            if sessionGeneration == myGen && configGeneration == myCfgGen {
                self._activeFilter = newFilter
            }
        }
        try await activeStream.updateContentFilter(newFilter)
        guard isCurrentConfig(myGen, configGen: myCfgGen) else { return }

        // 若新顯示器解析度不同，同步更新 SCStream 與 H.264 編碼尺寸
        let native = Self.nativePixelDimensions(for: match)
        let switchSetup = lifecycleLock.withLock { () -> (dims: (width: Int, height: Int, fps: Int), dimsChanged: Bool, quality: BroadcastQuality, peers: Int, multicast: Bool, enableAudio: Bool)? in
            guard sessionGeneration == myGen && configGeneration == myCfgGen else {
                return nil
            }
            self._activeNativeWidth = native.width
            self._activeNativeHeight = native.height
            let currentQuality = self._quality
            let peers = self._activePeerCount
            let multicast = self._activeIsMulticast
            let curW = self._activeWidth
            let curH = self._activeHeight
            let curFPS = self._activeFPS
            let enableAudio = self._hasAudioOutput
            let dims = Self.computeCaptureDimensions(
                nativeWidth: native.width,
                nativeHeight: native.height,
                quality: currentQuality,
                peerCount: peers,
                isMulticast: multicast
            )
            let dimsChanged = (dims.width != curW || dims.height != curH || dims.fps != curFPS)
            if dimsChanged {
                self._activeWidth = dims.width
                self._activeHeight = dims.height
                self._activeFPS = dims.fps
            }
            return (dims, dimsChanged, currentQuality, peers, multicast, enableAudio)
        }
        guard let switchSetup else { return }
        let dims = switchSetup.dims
        let dimsChanged = switchSetup.dimsChanged
        let currentQuality = switchSetup.quality
        let peers = switchSetup.peers
        let multicast = switchSetup.multicast
        let enableAudio = switchSetup.enableAudio

        if dimsChanged {
            let config = SCStreamConfiguration()
            config.width = dims.width
            config.height = dims.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(dims.fps))
            config.queueDepth = 3
            config.showsCursor = true
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.colorSpaceName = CGColorSpace.itur_709
            if #available(macOS 14.0, *) {
                config.captureResolution = .best
            }
            Self.applyAudioConfiguration(to: config, enableAudio: enableAudio)
            try? await activeStream.updateConfiguration(config)
            guard isCurrentConfig(myGen, configGen: myCfgGen) else { return }

            let bitrate = Self.computeTargetBitrate(
                width: dims.width,
                height: dims.height,
                fps: dims.fps,
                quality: currentQuality,
                peerCount: peers,
                isMulticast: multicast
            )
            h264Encoder.start(
                width: dims.width,
                height: dims.height,
                fps: dims.fps,
                bitrate: bitrate,
                keyframeInterval: multicast ? 1.0 : 2.0
            ) { [weak self] data, key, sps, pps in
                let fzhv = MulticastTransport.packH264Frame(data, key: key, sps: sps, pps: pps)
                self?.onFrame?(fzhv)
                self?.onSimulcastFrame?(.primary, fzhv)
            }
        } else {
            h264Encoder.requestKeyframe()
        }
    }
}

// MARK: - SCStreamOutput

extension ScreenBroadcaster: SCStreamOutput {
    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .audio {
#if !FOCUSIN_STABLE
            soundCast.processSampleBuffer(sampleBuffer)
#endif
            return
        }

        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = CACurrentMediaTime()
        latestPixelBuffer = pixelBuffer
        lastCaptureTime = now
        lastEncodeActivityTime = now
        didSendStaticRefinement = false
        if pendingKeyframeOnIdle {
            pendingKeyframeOnIdle = false
            h264Encoder.requestKeyframe()
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        h264Encoder.encode(pixelBuffer, pts: pts.isValid ? pts : nil)
        dispatchSecondaryEncode(pixelBuffer, pts: pts.isValid ? pts : nil, now: now, force: false)

        // 本地 Studio 預覽：走 0.02ms IOSurface 直轉 CGImage 並在低優先級佇列回呼（4fps，零阻塞採集）
        if let onPreview = onPreviewImage, now - lastPreviewTimestamp >= 0.25 {
            previewLock.lock()
            let canDispatch = !_previewInFlight
            if canDispatch {
                _previewInFlight = true
            }
            previewLock.unlock()
            if canDispatch {
                lastPreviewTimestamp = now
                previewQueue.async { [weak self] in
                    var cgImg: CGImage?
                    VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImg)
                    let nsImg = cgImg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.previewLock.lock()
                        self._previewInFlight = false
                        self.previewLock.unlock()
                        if let nsImg {
                            onPreview(nsImg)
                        }
                    }
                }
            }
        }
    }
}
