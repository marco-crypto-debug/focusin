import Foundation
import Network

/// 一條高速低延遲 WebSocket 連線。
/// - 控制命令走 JSON `CommandMessage`
/// - 螢幕畫面走二進位 `FZFR`（內嵌 `FZHV` H.264 硬編碼幀，支援教師端單次封裝、多裝置零拷貝共享發送）
/// - 音訊支援 `APAU`（AirPlayClock 同步音訊）、`FZS2`（SoundCast v2）與向下相容 `FZAU`
/// - 內建 H.264 參考鏈安全擁塞控制：慢速學生機僅安全丟棄後續 P 幀並請求 IDR 自愈，絕不拖慢其他學生機或造成花屏
final class PeerConnection {
    enum Mode { case client, server }

    /// 廣播視訊幀外層魔數：`FZFR`
    static let frameMagic: [UInt8] = [0x46, 0x5A, 0x46, 0x52]
    /// 兩級中繼分級視訊幀魔數：`FZT2`（17-byte 標頭 + `FZHV`）
    static let tier2Magic: [UInt8] = [0x46, 0x5A, 0x54, 0x32]
    static let tier2HeaderSize: Int = 17
    /// 傳統 PCM 音訊魔數：`FZAU`
    static let audioMagic: [UInt8] = [0x46, 0x5A, 0x41, 0x55]
    /// SoundCast v2 音訊魔數：`FZS2`（16-byte 標頭）
    static let soundCastMagic: [UInt8] = [0x46, 0x5A, 0x53, 0x32]
    static let soundCastHeaderSize: Int = 16

    struct AudioFormatInfo {
        var sampleRate: Double
        var channels: UInt32
        var bits: UInt8
        var isFloat: Bool
        var interleaved: Bool
    }

    let connection: NWConnection
    let mode: Mode

    private var _onStateChange: ((NWConnection.State) -> Void)?
    private var _onCommand: ((CommandMessage) -> Void)?
    private var _onFrame: ((Data) -> Void)?
    private var _onFZT2: ((Data) -> Void)?
    private var _onMultiDisplayFrame: ((MultiDisplayStreamPacket) -> Void)?
    private var _onAudio: ((Data, AudioFormatInfo) -> Void)?
    private var _onAirPlayAudio: ((AirPlayAudioPacket) -> Void)?
    private var _onSoundCast: ((Data) -> Void)?
    private var _onKeyframeNeeded: (() -> Void)?
    private var _onConnectionLost: (() -> Void)?
    private var _onError: ((Error) -> Void)?

    var onStateChange: ((NWConnection.State) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onStateChange }
        set { stateLock.lock(); _onStateChange = newValue; stateLock.unlock() }
    }
    var onCommand: ((CommandMessage) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onCommand }
        set { stateLock.lock(); _onCommand = newValue; stateLock.unlock() }
    }
    /// 收到原始廣播畫面幀（嚴格依網路抵達順序在專屬串行佇列觸發，絕不亂序破壞 H.264 P 幀）
    var onFrame: ((Data) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onFrame }
        set { stateLock.lock(); _onFrame = newValue; stateLock.unlock() }
    }
    /// 收到 `FZT2` 兩級分層視訊封包（零拷貝保留 17-byte `FZT2` 標頭供中繼或 M3 解碼器使用）
    var onFZT2: ((Data) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onFZT2 }
        set { stateLock.lock(); _onFZT2 = newValue; stateLock.unlock() }
    }
    var onMultiDisplayFrame: ((MultiDisplayStreamPacket) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onMultiDisplayFrame }
        set { stateLock.lock(); _onMultiDisplayFrame = newValue; stateLock.unlock() }
    }
    var onAudio: ((Data, AudioFormatInfo) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onAudio }
        set { stateLock.lock(); _onAudio = newValue; stateLock.unlock() }
    }
    var onAirPlayAudio: ((AirPlayAudioPacket) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onAirPlayAudio }
        set { stateLock.lock(); _onAirPlayAudio = newValue; stateLock.unlock() }
    }
    /// 收到 SoundCast v2 (`FZS2`) 音訊封包（嚴格維持接收順序）
    var onSoundCast: ((Data) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onSoundCast }
        set { stateLock.lock(); _onSoundCast = newValue; stateLock.unlock() }
    }
    /// 當此連線發生網路擁塞丟棄 P 幀時，通知教師編碼器補發 IDR 關鍵幀快速恢復
    var onKeyframeNeeded: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onKeyframeNeeded }
        set { stateLock.lock(); _onKeyframeNeeded = newValue; stateLock.unlock() }
    }
    var onConnectionLost: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onConnectionLost }
        set { stateLock.lock(); _onConnectionLost = newValue; stateLock.unlock() }
    }
    var onError: ((Error) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onError }
        set { stateLock.lock(); _onError = newValue; stateLock.unlock() }
    }

    // MARK: - 執行緒安全狀態與佇列

    private let stateLock = NSLock()
    private var _isReady: Bool = false
    private var _isClosedState: Bool = false
    private var _didNotifyConnectionLost: Bool = false
    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isReady
    }
    var isClosedState: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isClosedState
    }

    /// 專屬串行 I/O 佇列：統一承載 NWConnection 狀態、接收與發送，杜絕併發 send 觸發 SIGBUS
    private let ioQueue = DispatchQueue(label: "focusin.peer.io", qos: .userInteractive)
    /// 專屬串行媒體回呼佇列：確保視訊封包 100% FIFO 順序送入解碼器，且不阻塞底層 socket 收包
    private let callbackQueue = DispatchQueue(label: "focusin.peer.callback", qos: .userInteractive)
    /// 專屬串行音訊回呼佇列：將 SoundCast v2 寫環/遙測從 ioQueue 與視訊 callbackQueue 完全解耦
    private let audioCallbackQueue = DispatchQueue(label: "focusin.peer.audiocallback", qos: .userInteractive)
    /// 控制命令與連線狀態回呼佇列（預設 `.main`，RelayEngine 可指定專屬非阻塞佇列）
    private let commandQueue: DispatchQueue

    // MARK: - H.264 參考鏈安全視窗與音訊優先非 HoL 排程（僅在 ioQueue 存取）

    /// 收緊網路層視訊在途上限（防止大幀佔據 TCP 緩衝導致 7.5ms 音訊出現隊頭阻塞）
    private let maxInFlightFrames = 2
    private let maxInFlightBytes = 262_144 // 256 KB
    private let maxAudioInFlight = 48
    private let maxPendingAudioPackets = 64
    private let maxPendingVideoFrames = 2
    private let maxPendingVideoBytes = 524_288 // 512 KB

    private struct QueuedVideoFrame {
        let data: Data
    }

    private var inFlightFrames = 0
    private var inFlightBytes = 0
    private var audioInFlight = 0
    private var pendingAudioQueue: [Data] = []
    private var pendingVideoQueue: [QueuedVideoFrame] = []
    private var pendingVideoBytes = 0
    private var lastKeyframeRequestTime: CFTimeInterval = 0
    /// 一旦因擁塞丟棄任何一個 P 幀，必須等待下一個關鍵幀才能恢復傳送，防止參考鏈斷裂花屏
    private var awaitingKeyframe = false
    /// 擁塞期間暫存的最新 IDR 關鍵幀（一旦音訊與在途視訊排空立即補發）
    private var pendingKeyframe: Data?
    /// WebSocket 握手完成前（`.preparing`）暫存的控制命令（如 `.hello`），握手就緒瞬間按 FIFO 順序立即發出
    private var pendingCommands: [Data] = []
    private var isClosed = false
    private var pendingCloseDrainDelay: TimeInterval?

    /// 用戶端側：主動連線被發現的教師/學生。
    init(connectTo endpoint: NWEndpoint, commandQueue: DispatchQueue = .main) {
        self.mode = .client
        self.commandQueue = commandQueue
        self.connection = NWConnection(to: endpoint, using: PeerTransport.webSocketParameters())
    }

    /// 用戶端側便捷建構子：以 IP / 主機名稱與埠號主動建立出站 WebSocket 連線。
    convenience init(connectTo host: String,
                     port: UInt16 = PeerTransport.defaultPort,
                     commandQueue: DispatchQueue = .main) {
        self.init(connectTo: PeerTransport.endpoint(host: host, port: port), commandQueue: commandQueue)
    }

    /// 服務端側：包裝監聽器接受的連線。
    init(accepted connection: NWConnection, commandQueue: DispatchQueue = .main) {
        self.mode = .server
        self.commandQueue = commandQueue
        self.connection = connection
    }

    deinit {
        connection.cancel()
    }

    private func notifyConnectionLostOnce() {
        stateLock.lock()
        if _didNotifyConnectionLost {
            stateLock.unlock()
            return
        }
        _didNotifyConnectionLost = true
        let handler = _onConnectionLost
        stateLock.unlock()
        if let handler {
            commandQueue.async {
                handler()
            }
        }
    }

    private func dispatchError(_ error: Error) {
        stateLock.lock()
        let handler = _onError
        stateLock.unlock()
        if let handler {
            commandQueue.async {
                handler(error)
            }
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            let ready: Bool
            if case .ready = state { ready = true } else { ready = false }
            self.stateLock.lock()
            let closedState = self._isClosedState
            self._isReady = ready && !closedState
            let stateHandler = self._onStateChange
            self.stateLock.unlock()

            if ready && !closedState {
                if !self.pendingCommands.isEmpty {
                    let queued = self.pendingCommands
                    self.pendingCommands.removeAll()
                    for cmdData in queued {
                        self.sendEncodedCommand(cmdData)
                    }
                }
                if let drainDelay = self.pendingCloseDrainDelay {
                    self.pendingCloseDrainDelay = nil
                    self.isClosed = true
                    self.ioQueue.asyncAfter(deadline: .now() + drainDelay) { [weak self] in
                        self?.close()
                    }
                } else {
                    self.drainSendQueues()
                }
            } else {
                self.resetSendQueues()
            }

            if let stateHandler {
                self.commandQueue.async {
                    stateHandler(state)
                }
            }
            switch state {
            case .failed, .cancelled:
                self.stateLock.lock()
                self._isReady = false
                self._isClosedState = true
                self.stateLock.unlock()
                self.isClosed = true
                self.pendingCommands.removeAll()
                self.pendingCloseDrainDelay = nil
                self.resetSendQueues()
                self.notifyConnectionLostOnce()
            default:
                break
            }
        }
        connection.start(queue: ioQueue)
        receiveNext()
    }

    func close() {
        stateLock.lock()
        _isReady = false
        _isClosedState = true
        stateLock.unlock()
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.isClosed = true
            self.pendingCloseDrainDelay = nil
            self.pendingCommands.removeAll()
            self.resetSendQueues()
        }
        connection.cancel()
    }

    // MARK: - 控制命令發送

    func send(_ message: CommandMessage) {
        guard let data = message.encoded() else { return }
        ioQueue.async { [weak self] in
            guard let self, !self.isClosed, !self.isClosedState else { return }
            if self.isReady {
                self.sendEncodedCommand(data)
            } else if self.pendingCommands.count < 64 {
                self.pendingCommands.append(data)
            }
        }
    }

    /// 送出最終控制命令並等待簡短 flush 視窗後自動關閉連線（確保如 `loop-rejected` 等握手拒絕訊號確實寫入 socket）。
    func sendAndClose(_ message: CommandMessage, drainDelay: TimeInterval = 0.05) {
        let encoded = message.encoded()
        let safeDelay = max(0.01, drainDelay)
        // 強持有 self 直至最終訊息寫入並完成 close()，避免無其他持有者時提前 dealloc 吞掉 loop-rejected 封包
        ioQueue.async {
            guard !self.isClosed, !self.isClosedState else { return }
            self.resetSendQueues()
            if let data = encoded {
                if self.isReady {
                    self.isClosed = true
                    let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
                    let context = NWConnection.ContentContext(identifier: "command-final", metadata: [metadata])
                    self.connection.send(content: data, contentContext: context, isComplete: true,
                                         completion: .contentProcessed { _ in
                        let closeMeta = NWProtocolWebSocket.Metadata(opcode: .close)
                        closeMeta.closeCode = .protocolCode(.normalClosure)
                        let closeCtx = NWConnection.ContentContext(identifier: "ws-close", metadata: [closeMeta])
                        self.connection.send(content: nil, contentContext: closeCtx, isComplete: true,
                                             completion: .contentProcessed { _ in
                            self.ioQueue.asyncAfter(deadline: .now() + safeDelay) {
                                self.close()
                            }
                        })
                    })
                    return
                } else if self.pendingCommands.count < 64 {
                    self.isClosed = true
                    self.pendingCommands.append(data)
                    self.pendingCloseDrainDelay = safeDelay
                    self.ioQueue.asyncAfter(deadline: .now() + max(0.4, safeDelay * 4)) {
                        guard !self.isClosedState else { return }
                        self.close()
                    }
                    return
                }
            }
            self.close()
        }
    }

    private func sendEncodedCommand(_ data: Data) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "command", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            if let error {
                self?.dispatchError(error)
            }
        })
    }

    // MARK: - 零拷貝多機視訊分發 API

    /// 單次封裝視訊幀（教師端對 N 台學生廣播時只執行一次，N 條連線零拷貝共用同一份 `wireData`）。
    static func packWireFrame(_ frameData: Data) -> (wireData: Data, isKeyframe: Bool, isH264: Bool) {
        let isH264 = frameData.count >= 5 && frameData.prefix(4).elementsEqual(MulticastTransport.videoMagic)
        let isKeyframe = isH264 ? (frameData[frameData.startIndex + 4] == 1) : true
        var wire = Data(capacity: 4 + frameData.count)
        wire.append(contentsOf: frameMagic)
        wire.append(frameData)
        return (wire, isKeyframe, isH264)
    }

    /// 解析已封裝的 `FZFR` 或 `FZT2` 緩衝之關鍵幀與 H.264 旗標（供零拷貝轉發直接呼叫 `sendPrepackedFrame`）。
    static func inspectWireFrame(_ wireData: Data) -> (isKeyframe: Bool, isH264: Bool) {
        if wireData.count >= tier2HeaderSize + 5,
           wireData.prefix(4).elementsEqual(tier2Magic),
           wireData[wireData.startIndex + tier2HeaderSize..<wireData.startIndex + tier2HeaderSize + 4].elementsEqual(MulticastTransport.videoMagic) {
            let isKey = wireData[wireData.startIndex + tier2HeaderSize + 4] == 1
            return (isKey, true)
        }
        if wireData.count >= 9,
           wireData.prefix(4).elementsEqual(frameMagic),
           wireData[wireData.startIndex + 4..<wireData.startIndex + 8].elementsEqual(MulticastTransport.videoMagic) {
            let isKey = wireData[wireData.startIndex + 8] == 1
            return (isKey, true)
        }
        return (true, false)
    }

    private func resetSendQueues() {
        inFlightFrames = 0
        inFlightBytes = 0
        audioInFlight = 0
        pendingAudioQueue.removeAll()
        pendingVideoQueue.removeAll()
        pendingVideoBytes = 0
        awaitingKeyframe = false
        pendingKeyframe = nil
    }

    private func drainSendQueues() {
        guard isReady, !isClosed else { return }

        // 1. 音訊絕對優先（FZS2 7.5ms 封包永不遭大視訊幀隊頭阻塞餓死）
        while !pendingAudioQueue.isEmpty && audioInFlight < maxAudioInFlight {
            let audioData = pendingAudioQueue.removeFirst()
            enqueueWireAudio(audioData)
        }

        // 若仍有待發音訊封包等待送出，延後視訊幀送入 TCP 緩衝
        guard pendingAudioQueue.isEmpty else { return }

        // 2. 若有暫存之最新 IDR 關鍵幀，必須先於 pendingVideoQueue 送出，杜絕後續 P 幀超車或參考鏈斷裂
        if let deferredKey = pendingKeyframe {
            let canSend = (inFlightFrames == 0) ||
                (inFlightFrames < maxInFlightFrames && (inFlightBytes + deferredKey.count) <= maxInFlightBytes)
            guard canSend else { return }
            pendingKeyframe = nil
            enqueueWireVideo(deferredKey)
        }

        // 3. 在收緊之視訊在途視窗內排程視訊幀（inFlightFrames == 0 時放行單一大型 IDR 避免死鎖）
        while let next = pendingVideoQueue.first {
            let canSend = (inFlightFrames == 0) ||
                (inFlightFrames < maxInFlightFrames && (inFlightBytes + next.data.count) <= maxInFlightBytes)
            guard canSend else { break }
            pendingVideoQueue.removeFirst()
            pendingVideoBytes = max(0, pendingVideoBytes - next.data.count)
            enqueueWireVideo(next.data)
        }
    }

    /// 發送已預先封裝 `FZFR` 標頭的視訊緩衝（零額外記憶體拷貝）。
    func sendPrepackedFrame(_ wireData: Data, isKeyframe: Bool, isH264: Bool) {
        ioQueue.async { [weak self] in
            guard let self, self.isReady, !self.isClosed else { return }

            if isH264 {
                if isKeyframe {
                    // 捨棄尚未送入 socket 的過期舊畫面，新 IDR 開啟完整 GOP，必須先於後續 P 幀排空
                    self.pendingVideoQueue.removeAll()
                    self.pendingVideoBytes = 0
                    self.pendingKeyframe = wireData
                    self.awaitingKeyframe = false
                    self.drainSendQueues()
                    return
                } else {
                    if self.awaitingKeyframe {
                        return
                    }
                    let queueFull = self.pendingVideoQueue.count >= self.maxPendingVideoFrames ||
                        (self.pendingVideoBytes + wireData.count) > self.maxPendingVideoBytes
                    if queueFull {
                        // 發生單機擁塞：切斷後續 P 幀避免花屏，並以 2.0s 冷卻通知編碼器補發 IDR 關鍵幀
                        self.awaitingKeyframe = true
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - self.lastKeyframeRequestTime >= 2.0 {
                            self.stateLock.lock()
                            let requestKF = self._onKeyframeNeeded
                            self.stateLock.unlock()
                            if let requestKF {
                                self.lastKeyframeRequestTime = now
                                DispatchQueue.global(qos: .userInitiated).async { requestKF() }
                            }
                        }
                        return
                    }
                    self.pendingVideoQueue.append(QueuedVideoFrame(data: wireData))
                    self.pendingVideoBytes += wireData.count
                    self.drainSendQueues()
                    return
                }
            } else {
                // 非 H.264（例如向下相容獨立幀）
                if self.pendingVideoQueue.count + self.inFlightFrames >= 2 { return }
                self.pendingVideoQueue.append(QueuedVideoFrame(data: wireData))
                self.pendingVideoBytes += wireData.count
                self.drainSendQueues()
            }
        }
    }

    /// 發送單機視訊幀（自動封裝並走相同的參考鏈安全佇列）。
    func sendFrame(_ frameData: Data) {
        let packed = Self.packWireFrame(frameData)
        sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
    }

    private func enqueueWireVideo(_ wireData: Data) {
        let byteCount = wireData.count
        inFlightFrames += 1
        inFlightBytes += byteCount

        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [metadata])
        connection.send(content: wireData, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.inFlightFrames = max(0, self.inFlightFrames - 1)
            self.inFlightBytes = max(0, self.inFlightBytes - byteCount)

            if let error {
                self.dispatchError(error)
                return
            }

            self.drainSendQueues()
        })
    }

    func sendMultiDisplayFrame(_ packet: MultiDisplayStreamPacket) {
        let payload = packet.pack()
        ioQueue.async { [weak self] in
            guard let self, self.isReady, !self.isClosed else { return }
            if self.pendingVideoQueue.count >= self.maxPendingVideoFrames ||
               (self.pendingVideoBytes + payload.count) > self.maxPendingVideoBytes {
                return
            }
            self.pendingVideoQueue.append(QueuedVideoFrame(data: payload))
            self.pendingVideoBytes += payload.count
            self.drainSendQueues()
        }
    }

    // MARK: - 音訊發送（APAU / FZAU / SoundCast v2 FZS2）

    /// 發送單次預打包好的音訊封包（供教師端多機零拷貝共用）。
    func sendPrepackedAudio(_ wireData: Data) {
        ioQueue.async { [weak self] in
            guard let self, self.isReady, !self.isClosed else { return }
            if self.pendingAudioQueue.count >= self.maxPendingAudioPackets {
                self.pendingAudioQueue.removeFirst()
            }
            self.pendingAudioQueue.append(wireData)
            self.drainSendQueues()
        }
    }

    private func enqueueWireAudio(_ wireData: Data) {
        audioInFlight += 1
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "audio", metadata: [metadata])
        connection.send(content: wireData, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.audioInFlight = max(0, self.audioInFlight - 1)
            if let error {
                self.dispatchError(error)
                return
            }
            self.drainSendQueues()
        })
    }

    func sendAirPlayAudio(_ packet: AirPlayAudioPacket) {
        sendPrepackedAudio(packet.pack())
    }

    func sendAudio(_ pcm: Data, format: AudioFormatInfo) {
        sendPrepackedAudio(MulticastTransport.packAudio(pcm, format: format))
    }

    /// 發送 SoundCast v2 (`FZS2`) 低延遲音訊封包。
    func sendSoundCast(_ packetData: Data) {
        sendPrepackedAudio(packetData)
    }

    // MARK: - 嚴格保序接收循環

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, context, isComplete, error in
            guard let self else { return }
            if error == nil {
                let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if wsMeta?.opcode == .close || (isComplete && (data == nil || data?.isEmpty == true) && wsMeta == nil) {
                    self.stateLock.lock()
                    self._isReady = false
                    self._isClosedState = true
                    self.stateLock.unlock()
                    self.notifyConnectionLostOnce()
                    return
                }
                if let data, !data.isEmpty {
                    let count = data.count
                    if count >= Self.soundCastHeaderSize && data.prefix(4).elementsEqual(Self.soundCastMagic) {
                        // SoundCast v2：卸載至專屬串行 audioCallbackQueue，絕不阻塞底層 ioQueue 收包
                        self.stateLock.lock()
                        let soundCastHandler = self._onSoundCast
                        self.stateLock.unlock()
                        self.audioCallbackQueue.async {
                            soundCastHandler?(data)
                        }
                    } else if count >= AirPlayAudioPacket.headerSize && data.prefix(4).elementsEqual(AirPlayAudioPacket.magic) {
                        if let packet = AirPlayAudioPacket.unpack(data) {
                            self.stateLock.lock()
                            let airPlayHandler = self._onAirPlayAudio
                            self.stateLock.unlock()
                            self.callbackQueue.async {
                                airPlayHandler?(packet)
                            }
                        }
                    } else if count > 14 && data.prefix(4).elementsEqual(Self.audioMagic) {
                        if let unpacked = MulticastTransport.unpackAudio(data) {
                            self.stateLock.lock()
                            let audioHandler = self._onAudio
                            self.stateLock.unlock()
                            self.callbackQueue.async {
                                audioHandler?(unpacked.pcm, unpacked.format)
                            }
                        }
                    } else if count >= MultiDisplayStreamPacket.headerSize && data.prefix(4).elementsEqual(MultiDisplayStreamPacket.magic) {
                        if let packet = MultiDisplayStreamPacket.unpack(data) {
                            self.stateLock.lock()
                            let multiHandler = self._onMultiDisplayFrame
                            let frameHandler = self._onFrame
                            self.stateLock.unlock()
                            self.callbackQueue.async {
                                if let multiHandler {
                                    multiHandler(packet)
                                } else {
                                    frameHandler?(packet.videoData)
                                }
                            }
                        }
                    } else if count > Self.tier2HeaderSize && data.prefix(4).elementsEqual(Self.tier2Magic) {
                        self.stateLock.lock()
                        let fzt2Handler = self._onFZT2
                        let frameHandler = self._onFrame
                        self.stateLock.unlock()
                        if let fzt2Handler {
                            self.callbackQueue.async {
                                fzt2Handler(data)
                            }
                        } else if let frameHandler {
                            let innerPayload = data.subdata(in: (data.startIndex + Self.tier2HeaderSize)..<data.endIndex)
                            if !innerPayload.isEmpty {
                                self.callbackQueue.async {
                                    frameHandler(innerPayload)
                                }
                            }
                        }
                    } else if count > 4 && data.prefix(4).elementsEqual(Self.frameMagic) {
                        let framePayload = data.subdata(in: (data.startIndex + 4)..<data.endIndex)
                        self.stateLock.lock()
                        let frameHandler = self._onFrame
                        self.stateLock.unlock()
                        self.callbackQueue.async {
                            frameHandler?(framePayload)
                        }
                    } else {
                        let isWebSocketFrame =
                            (context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                                as? NWProtocolWebSocket.Metadata) != nil
                        if isWebSocketFrame, let message = CommandMessage.decode(data) {
                            self.stateLock.lock()
                            let commandHandler = self._onCommand
                            self.stateLock.unlock()
                            if let commandHandler {
                                self.commandQueue.async {
                                    commandHandler(message)
                                }
                            }
                        }
                    }
                }
                self.receiveNext()
            } else {
                if let error {
                    DiagLog.log("PeerConnection 接收中斷: \(error.localizedDescription)")
                }
                self.stateLock.lock()
                self._isReady = false
                self._isClosedState = true
                self.stateLock.unlock()
                self.notifyConnectionLostOnce()
            }
        }
    }
}
