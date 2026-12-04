import Foundation
import Network

/// 兩級中繼核心路由器（Non-isolated, `@unchecked Sendable`）：
/// - 支援單埠雙向角色識別（Inbound Teacher / Student）與主動出站連線（`connectDownstream` / `connectUpstream`）
/// - 零拷貝 `FZFR` / `FZT2` 視訊與非隊頭阻塞 `FZS2` 音訊分發
/// - 本地分層 IDR + SPS/PPS 快取（晚加入與關鍵幀請求秒回，絕不向健康教師端製造 IDR 風暴）
/// - 嚴格三層環路防護與單向資料流（`upstreamPeer -> downstreamPeers`）
/// - 嚴格鎖階層：`RelayEngine.stateLock` -> `PeerConnection.ioQueue` -> `PeerConnection.stateLock`（Leaf）
final class RelayEngine: @unchecked Sendable {
    struct TelemetrySnapshot: Codable, Equatable {
        let relayID: String
        let relayName: String
        let upstreamConnected: Bool
        let downstreamCount: Int
        let videoFramesForwarded: UInt64
        let audioPacketsForwarded: UInt64
        let controlMessagesForwarded: UInt64
        let cachedIDRsServed: UInt64
        let congestedEvents: UInt64
    }

    struct DownstreamInfo: Equatable {
        let id: String
        let name: String
        let isConnected: Bool
        let congestionCount: UInt64
    }

    private struct CachedIDRFrame {
        let wireData: Data
        let sps: Data?
        let pps: Data?
    }

    private struct PendingPeerEntry {
        let peer: PeerConnection
        let isOutbound: Bool
        let expectedID: String?
        let expectedName: String?
        var tier: StreamTier
        let host: String?
        let port: UInt16?
    }

    private struct DownstreamPeerEntry {
        let peer: PeerConnection
        var id: String
        var name: String
        var tier: StreamTier
        var handshakeCompleted: Bool
        var needsIDR: Bool
        var lastCachedIDRServedAt: CFAbsoluteTime
        var congestionCount: UInt64
        let isOutbound: Bool
        let host: String?
        let port: UInt16?
    }

    let nodeID: String
    let nodeName: String
    private let telemetryInterval: TimeInterval

    private let stateLock = NSLock()
    private let controlQueue = DispatchQueue(label: "focusin.relay.control", qos: .userInteractive)

    private var isRunning = false
    private var generation: UInt64 = 0
    private var listenPort: UInt16 = 0
    private var relaySlot: Int?
    private var telemetryTimer: DispatchSourceTimer?

    private var upstreamPeer: PeerConnection?
    private var upstreamID: String?
    private var upstreamName: String?
    private var upstreamAudioPeer: PeerConnection?
    private var isUpstreamStreaming = false
    private var upstreamStreamMode = "unicast"
    private var lastUpstreamKeyframeRequestAt: CFAbsoluteTime = 0

    private var pendingPeers: [ObjectIdentifier: PendingPeerEntry] = [:]
    private var downstreamPeers: [ObjectIdentifier: DownstreamPeerEntry] = [:]

    private var cachedIDRs: [StreamTier: CachedIDRFrame] = [:]
    private var lastKnownSPS: [StreamTier: Data] = [:]
    private var lastKnownPPS: [StreamTier: Data] = [:]
    private var defaultDownstreamTier: StreamTier = .primary
    private var loggedFZT2Tiers: Set<StreamTier> = []

    private var videoFramesForwarded: UInt64 = 0
    private var audioPacketsForwarded: UInt64 = 0
    private var controlMessagesForwarded: UInt64 = 0
    private var cachedIDRsServed: UInt64 = 0
    private var congestedEvents: UInt64 = 0

    // MARK: - 執行緒安全回呼屬性

    private var _onUpstreamCommand: ((CommandMessage) -> Void)?
    private var _onLocalFrame: ((Data) -> Void)?
    private var _onLocalSoundCast: ((Data) -> Void)?
    private var _onTopologyChanged: ((Bool, Int) -> Void)?
    private var _onTelemetry: ((TelemetrySnapshot) -> Void)?
    private var _onUpstreamKeyframeRequest: (() -> Void)?
    private var _onLog: ((String) -> Void)?

    var onUpstreamCommand: ((CommandMessage) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onUpstreamCommand }
        set { stateLock.lock(); _onUpstreamCommand = newValue; stateLock.unlock() }
    }

    var onLocalFrame: ((Data) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onLocalFrame }
        set { stateLock.lock(); _onLocalFrame = newValue; stateLock.unlock() }
    }

    var onLocalSoundCast: ((Data) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onLocalSoundCast }
        set { stateLock.lock(); _onLocalSoundCast = newValue; stateLock.unlock() }
    }

    var onTopologyChanged: ((Bool, Int) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onTopologyChanged }
        set { stateLock.lock(); _onTopologyChanged = newValue; stateLock.unlock() }
    }

    var onTelemetry: ((TelemetrySnapshot) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onTelemetry }
        set { stateLock.lock(); _onTelemetry = newValue; stateLock.unlock() }
    }

    var onUpstreamKeyframeRequest: (() -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onUpstreamKeyframeRequest }
        set { stateLock.lock(); _onUpstreamKeyframeRequest = newValue; stateLock.unlock() }
    }

    var onLog: ((String) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onLog }
        set { stateLock.lock(); _onLog = newValue; stateLock.unlock() }
    }

    // MARK: - 初始化與生命週期

    init(nodeID: String, nodeName: String, telemetryInterval: TimeInterval = 2.0) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.telemetryInterval = max(0.2, telemetryInterval)
    }

    deinit {
        stop()
    }

    func setListenPort(_ port: UInt16) {
        stateLock.lock()
        listenPort = port
        stateLock.unlock()
    }

    func start() {
        stateLock.lock()
        generation &+= 1
        let myGen = generation
        isRunning = true
        let oldTimer = telemetryTimer
        telemetryTimer = nil
        let portCopy = listenPort
        stateLock.unlock()

        oldTimer?.cancel()

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + telemetryInterval, repeating: telemetryInterval)
        timer.setEventHandler { [weak self] in
            self?.emitTelemetryIfRunning(expectedGen: myGen)
        }

        stateLock.lock()
        guard isRunning && generation == myGen else {
            stateLock.unlock()
            timer.resume()
            timer.cancel()
            return
        }
        telemetryTimer = timer
        stateLock.unlock()

        timer.resume()
        emitLog("RelayEngine 已啟動（中繼模式，監聽埠=\(portCopy)）")
    }

    func stop() {
        stateLock.lock()
        let wasRunning = isRunning
        isRunning = false
        generation &+= 1
        isUpstreamStreaming = false
        upstreamStreamMode = "unicast"
        let oldTimer = telemetryTimer
        telemetryTimer = nil
        let up = upstreamPeer
        upstreamPeer = nil
        upstreamID = nil
        upstreamName = nil
        let upAudio = upstreamAudioPeer
        upstreamAudioPeer = nil
        let pendings = Array(pendingPeers.values.map(\.peer))
        pendingPeers.removeAll()
        let downs = Array(downstreamPeers.values.map(\.peer))
        downstreamPeers.removeAll()
        cachedIDRs.removeAll()
        lastKnownSPS.removeAll()
        lastKnownPPS.removeAll()
        loggedFZT2Tiers.removeAll()
        defaultDownstreamTier = .primary
        let topoHandler = _onTopologyChanged
        stateLock.unlock()

        oldTimer?.cancel()
        if let up {
            up.onConnectionLost = nil
            up.close()
        }
        if let upAudio {
            upAudio.onConnectionLost = nil
            upAudio.close()
        }
        for p in pendings {
            p.onConnectionLost = nil
            p.close()
        }
        for d in downs {
            d.onConnectionLost = nil
            d.close()
        }
        if wasRunning {
            topoHandler?(false, 0)
            emitLog("RelayEngine 已停止中繼模式")
        }
    }

    // MARK: - 連線建立與接管

    func acceptConnection(_ rawConnection: NWConnection) {
        let peer = PeerConnection(accepted: rawConnection, commandQueue: controlQueue)
        acceptPeer(peer)
    }

    func acceptPeer(_ peer: PeerConnection) {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            peer.close()
            return
        }
        let expectedGen = generation
        let key = ObjectIdentifier(peer)
        pendingPeers[key] = PendingPeerEntry(
            peer: peer,
            isOutbound: false,
            expectedID: nil,
            expectedName: nil,
            tier: defaultDownstreamTier,
            host: nil,
            port: nil
        )
        stateLock.unlock()

        wireCallbacks(for: peer, expectedGeneration: expectedGen)
        peer.start()
        peer.send(CommandMessage.hello(role: .relay, senderID: nodeID, senderName: nodeName))
    }

    func connectDownstream(to endpoint: NWEndpoint,
                           peerID: String? = nil,
                           name: String? = nil,
                           tier: StreamTier = .primary,
                           host: String? = nil,
                           port: UInt16? = nil) {
        if let peerID, !peerID.isEmpty, peerID == nodeID {
            emitLog("RelayEngine 拒絕環路自連（peerID=\(peerID)）")
            return
        }
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        if let port, port > 0, port == listenPort, Self.isLoopbackHost(host) {
            stateLock.unlock()
            emitLog("RelayEngine 拒絕環路自連（本機監聽埠=\(port)）")
            return
        }
        if let peerID, !peerID.isEmpty {
            let alreadyDownstream = downstreamPeers.values.contains { $0.id == peerID }
            let alreadyPending = pendingPeers.values.contains { $0.expectedID == peerID }
            if alreadyDownstream || alreadyPending {
                stateLock.unlock()
                return
            }
        }
        let expectedGen = generation
        let peer = PeerConnection(connectTo: endpoint, commandQueue: controlQueue)
        let key = ObjectIdentifier(peer)
        pendingPeers[key] = PendingPeerEntry(
            peer: peer,
            isOutbound: true,
            expectedID: peerID,
            expectedName: name,
            tier: tier,
            host: host,
            port: port
        )
        stateLock.unlock()

        wireCallbacks(for: peer, expectedGeneration: expectedGen)
        peer.start()
        peer.send(CommandMessage.hello(role: .relay, senderID: nodeID, senderName: nodeName))
    }

    func connectDownstream(host: String,
                           port: UInt16,
                           peerID: String? = nil,
                           name: String? = nil,
                           tier: StreamTier = .primary) {
        let ep = PeerTransport.endpoint(host: host, port: port)
        connectDownstream(to: ep, peerID: peerID, name: name, tier: tier, host: host, port: port)
    }

    func connectUpstream(to endpoint: NWEndpoint) {
        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        let expectedGen = generation
        let oldUpstream = upstreamPeer
        let peer = PeerConnection(connectTo: endpoint, commandQueue: controlQueue)
        upstreamPeer = peer
        upstreamID = nil
        upstreamName = nil
        stateLock.unlock()

        if let oldUpstream {
            oldUpstream.onConnectionLost = nil
            oldUpstream.close()
        }

        wireCallbacks(for: peer, expectedGeneration: expectedGen)
        peer.start()
        peer.send(CommandMessage.hello(role: .relay, senderID: nodeID, senderName: nodeName))
        let reg = RelayRegisterPayload(
            role: .relay,
            nodeID: nodeID,
            nodeName: nodeName,
            listenPort: listenPort > 0 ? listenPort : nil
        )
        peer.send(CommandMessage.relayRegister(reg, senderID: nodeID, senderName: nodeName))
        notifyTopologyChanged()
    }

    func connectUpstream(host: String, port: UInt16) {
        stateLock.lock()
        let selfPort = listenPort
        stateLock.unlock()
        if selfPort > 0 && port == selfPort && Self.isLoopbackHost(host) {
            emitLog("RelayEngine 拒絕上行環路自連（\(host):\(port)）")
            return
        }
        connectUpstream(to: PeerTransport.endpoint(host: host, port: port))
    }

    func removeDownstream(id: String) {
        stateLock.lock()
        var toClose: [PeerConnection] = []
        for (k, entry) in downstreamPeers where entry.id == id {
            downstreamPeers.removeValue(forKey: k)
            toClose.append(entry.peer)
        }
        for (k, entry) in pendingPeers where entry.expectedID == id {
            pendingPeers.removeValue(forKey: k)
            toClose.append(entry.peer)
        }
        stateLock.unlock()

        for peer in toClose {
            peer.onConnectionLost = nil
            peer.close()
        }
        if !toClose.isEmpty {
            notifyTopologyChanged()
        }
    }

    func setDownstreamTier(_ tier: StreamTier, for id: String? = nil) {
        var idrDeliveries: [(PeerConnection, Data)] = []

        stateLock.lock()
        guard isRunning else {
            stateLock.unlock()
            return
        }
        if id == nil {
            defaultDownstreamTier = tier
        }
        let cached = cachedIDRs[tier]
        for (k, var entry) in downstreamPeers {
            if let id, entry.id != id { continue }
            if entry.tier != tier {
                entry.tier = tier
                entry.needsIDR = true
                if entry.handshakeCompleted, let cached {
                    entry.needsIDR = false
                    cachedIDRsServed &+= 1
                    idrDeliveries.append((entry.peer, cached.wireData))
                }
                downstreamPeers[k] = entry
            }
        }
        stateLock.unlock()

        for (peer, wire) in idrDeliveries {
            peer.sendPrepackedFrame(wire, isKeyframe: true, isH264: true)
        }
        emitLog("RelayEngine 套用 relayDegrade 切換 StreamTier=\(tier.label)（target=\(id ?? "all")）")
    }

    func currentDefaultTier() -> StreamTier {
        stateLock.lock()
        defer { stateLock.unlock() }
        return defaultDownstreamTier
    }

    // MARK: - 查詢與遙測快照

    func isUpstreamPeer(_ peer: PeerConnection) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return upstreamPeer === peer
    }

    func downstreamSnapshot() -> [DownstreamInfo] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return downstreamPeers.values
            .filter(\.handshakeCompleted)
            .map { DownstreamInfo(id: $0.id, name: $0.name, isConnected: !$0.peer.isClosedState, congestionCount: $0.congestionCount) }
            .sorted { $0.name < $1.name }
    }

    func snapshotTelemetry() -> TelemetrySnapshot {
        stateLock.lock()
        let upConnected = (upstreamPeer != nil && !(upstreamPeer?.isClosedState ?? true))
        let downCount = downstreamPeers.values.filter(\.handshakeCompleted).count
        let snap = TelemetrySnapshot(
            relayID: nodeID,
            relayName: nodeName,
            upstreamConnected: upConnected,
            downstreamCount: downCount,
            videoFramesForwarded: videoFramesForwarded,
            audioPacketsForwarded: audioPacketsForwarded,
            controlMessagesForwarded: controlMessagesForwarded,
            cachedIDRsServed: cachedIDRsServed,
            congestedEvents: congestedEvents
        )
        stateLock.unlock()
        return snap
    }

    func buildTelemetryPayload() -> RelayTelemetryPayload {
        stateLock.lock()
        let upConnected = (upstreamPeer != nil && !(upstreamPeer?.isClosedState ?? true))
        let downCount = downstreamPeers.values.filter(\.handshakeCompleted).count
        let payload = RelayTelemetryPayload(
            relayID: nodeID,
            relaySlot: relaySlot,
            upstreamConnected: upConnected,
            downstreamCount: downCount,
            forwardedVideoFrames: videoFramesForwarded,
            forwardedAudioPackets: audioPacketsForwarded,
            controlMessagesForwarded: controlMessagesForwarded,
            droppedVideoFrames: 0,
            cachedIDRsServed: cachedIDRsServed,
            congestedEvents: congestedEvents
        )
        stateLock.unlock()
        return payload
    }

    func currentUpstreamName() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return upstreamName
    }

    func cachedIDRCount() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedIDRs.count
    }

    // MARK: - 回呼綁定與斷線清理

    private func wireCallbacks(for peer: PeerConnection, expectedGeneration: UInt64) {
        peer.onCommand = { [weak self, weak peer] message in
            guard let self, let peer else { return }
            self.handleCommand(message, from: peer, expectedGeneration: expectedGeneration)
        }
        peer.onFrame = { [weak self, weak peer] fzhvData in
            guard let self, let peer else { return }
            self.ingestUpstreamVideo(fzhvData, from: peer, expectedGeneration: expectedGeneration)
        }
        peer.onFZT2 = { [weak self, weak peer] fzt2Data in
            guard let self, let peer else { return }
            self.ingestUpstreamFZT2(fzt2Data, from: peer, expectedGeneration: expectedGeneration)
        }
        peer.onSoundCast = { [weak self, weak peer] packetData in
            guard let self, let peer else { return }
            self.ingestUpstreamAudio(packetData, from: peer, expectedGeneration: expectedGeneration)
        }
        peer.onKeyframeNeeded = { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.handleDownstreamCongestion(for: peer, expectedGeneration: expectedGeneration)
        }
        peer.onConnectionLost = { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.handleDisconnect(of: peer, expectedGeneration: expectedGeneration)
        }
    }

    private func handleDisconnect(of peer: PeerConnection, expectedGeneration: UInt64) {
        let key = ObjectIdentifier(peer)
        var changed = false
        var logMsg: String?

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            return
        }
        if upstreamPeer === peer {
            let oldName = upstreamName ?? "教師端"
            upstreamPeer = nil
            upstreamID = nil
            upstreamName = nil
            isUpstreamStreaming = false
            cachedIDRs.removeAll()
            lastKnownSPS.removeAll()
            lastKnownPPS.removeAll()
            loggedFZT2Tiers.removeAll()
            changed = true
            logMsg = "RelayEngine 上游連線中斷（\(oldName)）"
        } else if upstreamAudioPeer === peer {
            upstreamAudioPeer = nil
        } else if let pending = pendingPeers[key], pending.peer === peer {
            pendingPeers.removeValue(forKey: key)
        } else if let down = downstreamPeers[key], down.peer === peer {
            downstreamPeers.removeValue(forKey: key)
            changed = true
            logMsg = "RelayEngine 下游節點離線（\(down.name)）"
        }
        stateLock.unlock()

        if let logMsg {
            emitLog(logMsg)
        }
        if changed {
            notifyTopologyChanged()
        }
    }

    // MARK: - 握手與控制命令代理

    private func handleCommand(_ message: CommandMessage, from peer: PeerConnection, expectedGeneration: UInt64) {
        if message.isLoopRejected {
            rejectAndCloseLoopPeer(peer, reason: "收到對方 loop-rejected 回應", expectedGeneration: expectedGeneration)
            return
        }

        let key = ObjectIdentifier(peer)

        if message.type == .hello || message.type == .relayRegister {
            handleHandshakeCommand(message, from: peer, key: key, expectedGeneration: expectedGeneration)
            return
        }

        if message.type == .helloAck {
            handleHelloAck(from: peer, key: key, expectedGeneration: expectedGeneration)
            return
        }

        enum PeerRoleContext {
            case upstream
            case downstream(id: String, name: String)
            case unknown
        }

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            return
        }
        let context: PeerRoleContext
        if upstreamPeer === peer {
            context = .upstream
        } else if let down = downstreamPeers[key], down.peer === peer {
            context = .downstream(id: down.id, name: down.name)
        } else {
            context = .unknown
        }
        stateLock.unlock()

        switch context {
        case .upstream:
            handleUpstreamControl(message, from: peer, expectedGeneration: expectedGeneration)
        case .downstream(let downID, _):
            handleDownstreamControl(message, from: peer, key: key, downstreamID: downID, expectedGeneration: expectedGeneration)
        case .unknown:
            break
        }
    }

    private func handleHandshakeCommand(_ message: CommandMessage,
                                        from peer: PeerConnection,
                                        key: ObjectIdentifier,
                                        expectedGeneration: UInt64) {
        if message.type == .hello && message.payload?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "audio" {
            stateLock.lock()
            guard isRunning && generation == expectedGeneration else {
                stateLock.unlock()
                return
            }
            if let pending = pendingPeers[key], pending.peer === peer {
                pendingPeers.removeValue(forKey: key)
            }
            let oldAudio = upstreamAudioPeer
            upstreamAudioPeer = peer
            stateLock.unlock()
            if let oldAudio, oldAudio !== peer {
                oldAudio.onConnectionLost = nil
                oldAudio.close()
            }
            peer.send(CommandMessage.helloAck(role: .relay, senderID: nodeID, senderName: nodeName))
            return
        }

        let regPayload = RelayRegisterPayload.decode(
            from: message.payload,
            fallbackSenderID: message.senderID,
            fallbackSenderName: message.senderName
        )
        let role = regPayload?.role ?? message.declaredRole

        // 環路防護：禁止與任何中繼節點或自我節點建立雙向轉發
        if role == .relay || (!message.senderID.isEmpty && message.senderID == nodeID) {
            rejectAndCloseLoopPeer(peer, reason: "節點角色=\(role?.rawValue ?? "self") sender=\(message.senderName)", expectedGeneration: expectedGeneration)
            return
        }

        enum HandshakeAction {
            case promoteUpstream(oldUpstream: PeerConnection?)
            case refreshUpstream
            case promoteDownstream(id: String, name: String, tier: StreamTier, streamMode: String?, cachedIDR: Data?)
            case ignore
        }

        let action: HandshakeAction
        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            return
        }

        let pendingEntry = (pendingPeers[key]?.peer === peer) ? pendingPeers[key] : nil
        let existingDown = (downstreamPeers[key]?.peer === peer) ? downstreamPeers[key] : nil

        if role == .teacher {
            if upstreamPeer === peer {
                if !message.senderID.isEmpty { upstreamID = message.senderID }
                if !message.senderName.isEmpty { upstreamName = message.senderName }
                action = .refreshUpstream
            } else {
                pendingPeers.removeValue(forKey: key)
                downstreamPeers.removeValue(forKey: key)
                let oldUp = upstreamPeer
                upstreamPeer = peer
                upstreamID = message.senderID.isEmpty ? nil : message.senderID
                upstreamName = message.senderName.isEmpty ? "Teacher" : message.senderName
                action = .promoteUpstream(oldUpstream: oldUp)
            }
        } else if role == .student || (pendingEntry?.isOutbound == true && role == nil) || (pendingEntry != nil && role == nil && message.type == .hello) {
            // 若下游節點已在冊且重複送出 hello，僅補回 ack
            if let existingDown {
                let resolvedName = message.senderName.isEmpty ? existingDown.name : message.senderName
                var updated = existingDown
                updated.name = resolvedName
                downstreamPeers[key] = updated
                action = .refreshUpstream // 共用「僅回 helloAck」分支
            } else {
                pendingPeers.removeValue(forKey: key)
                let resolvedID = !message.senderID.isEmpty
                    ? message.senderID
                    : (pendingEntry?.expectedID ?? UUID().uuidString)
                let resolvedName = !message.senderName.isEmpty
                    ? message.senderName
                    : (pendingEntry?.expectedName ?? "Student")
                let tier = pendingEntry?.tier ?? defaultDownstreamTier
                let cached = cachedIDRs[tier] ?? (tier == .secondary ? cachedIDRs[.primary] : nil)
                let entry = DownstreamPeerEntry(
                    peer: peer,
                    id: resolvedID,
                    name: resolvedName,
                    tier: tier,
                    handshakeCompleted: true,
                    needsIDR: (cached == nil),
                    lastCachedIDRServedAt: cached != nil ? CFAbsoluteTimeGetCurrent() : 0,
                    congestionCount: 0,
                    isOutbound: pendingEntry?.isOutbound ?? false,
                    host: pendingEntry?.host,
                    port: pendingEntry?.port
                )
                downstreamPeers[key] = entry
                if cached != nil {
                    cachedIDRsServed &+= 1
                }
                action = .promoteDownstream(
                    id: resolvedID,
                    name: resolvedName,
                    tier: tier,
                    streamMode: isUpstreamStreaming ? upstreamStreamMode : nil,
                    cachedIDR: cached?.wireData
                )
            }
        } else {
            action = .ignore
        }
        stateLock.unlock()

        switch action {
        case .promoteUpstream(let oldUp):
            if let oldUp, oldUp !== peer {
                oldUp.onConnectionLost = nil
                oldUp.close()
            }
            peer.send(CommandMessage.helloAck(role: .relay, senderID: nodeID, senderName: nodeName))
            emitLog("RelayEngine 上游教師已註冊：\(message.senderName.isEmpty ? "Teacher" : message.senderName)")
            notifyTopologyChanged()

        case .refreshUpstream:
            peer.send(CommandMessage.helloAck(role: .relay, senderID: nodeID, senderName: nodeName))

        case .promoteDownstream(_, let name, _, let streamMode, let cachedIDR):
            peer.send(CommandMessage.helloAck(role: .relay, senderID: nodeID, senderName: nodeName))
            if let streamMode {
                peer.send(CommandMessage(type: .streamStart, senderID: nodeID, senderName: nodeName, payload: streamMode))
            }
            if let cachedIDR {
                peer.sendPrepackedFrame(cachedIDR, isKeyframe: true, isH264: true)
            }
            emitLog("RelayEngine 下游節點已註冊：\(name)")
            notifyTopologyChanged()

        case .ignore:
            break
        }
    }

    private func handleHelloAck(from peer: PeerConnection, key: ObjectIdentifier, expectedGeneration: UInt64) {
        var promoted = false
        var promotedName = ""
        var streamModeToSend: String?
        var cachedIDRToSend: Data?

        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            return
        }
        if let pending = pendingPeers[key], pending.peer === peer, pending.isOutbound {
            pendingPeers.removeValue(forKey: key)
            let resolvedID = pending.expectedID ?? UUID().uuidString
            let resolvedName = pending.expectedName ?? "Student"
            let tier = pending.tier
            let cached = cachedIDRs[tier] ?? (tier == .secondary ? cachedIDRs[.primary] : nil)
            downstreamPeers[key] = DownstreamPeerEntry(
                peer: peer,
                id: resolvedID,
                name: resolvedName,
                tier: tier,
                handshakeCompleted: true,
                needsIDR: (cached == nil),
                lastCachedIDRServedAt: cached != nil ? CFAbsoluteTimeGetCurrent() : 0,
                congestionCount: 0,
                isOutbound: true,
                host: pending.host,
                port: pending.port
            )
            if cached != nil {
                cachedIDRsServed &+= 1
            }
            promoted = true
            promotedName = resolvedName
            streamModeToSend = isUpstreamStreaming ? upstreamStreamMode : nil
            cachedIDRToSend = cached?.wireData
        }
        stateLock.unlock()

        if promoted {
            if let streamModeToSend {
                peer.send(CommandMessage(type: .streamStart, senderID: nodeID, senderName: nodeName, payload: streamModeToSend))
            }
            if let cachedIDRToSend {
                peer.sendPrepackedFrame(cachedIDRToSend, isKeyframe: true, isH264: true)
            }
            emitLog("RelayEngine 出站下游連線已就緒：\(promotedName)")
            notifyTopologyChanged()
        }
    }

    private func rejectAndCloseLoopPeer(_ peer: PeerConnection, reason: String, expectedGeneration: UInt64) {
        let key = ObjectIdentifier(peer)
        var topologyAffected = false

        stateLock.lock()
        guard generation == expectedGeneration else {
            stateLock.unlock()
            peer.close()
            return
        }
        if let pending = pendingPeers[key], pending.peer === peer {
            pendingPeers.removeValue(forKey: key)
        }
        if let down = downstreamPeers[key], down.peer === peer {
            downstreamPeers.removeValue(forKey: key)
            topologyAffected = true
        }
        if upstreamPeer === peer {
            upstreamPeer = nil
            upstreamID = nil
            upstreamName = nil
            topologyAffected = true
        }
        stateLock.unlock()

        peer.onConnectionLost = nil
        peer.sendAndClose(CommandMessage.loopRejectedAck(senderID: nodeID, senderName: nodeName))
        emitLog("RelayEngine 拒絕環路連線（\(reason)）")
        if topologyAffected {
            notifyTopologyChanged()
        }
    }

    private func handleUpstreamControl(_ message: CommandMessage, from peer: PeerConnection, expectedGeneration: UInt64) {
        switch message.type {
        case .relayAssign:
            handleAssignCommand(message, expectedGeneration: expectedGeneration)

        case .relayDegrade:
            handleDegradeCommand(message, expectedGeneration: expectedGeneration)

        case .streamStart:
            stateLock.lock()
            guard isRunning && generation == expectedGeneration else {
                stateLock.unlock()
                return
            }
            isUpstreamStreaming = true
            upstreamStreamMode = message.payload ?? "unicast"
            let targets = downstreamPeers.values.filter(\.handshakeCompleted).map(\.peer)
            controlMessagesForwarded &+= UInt64(targets.count)
            let upstreamHandler = _onUpstreamCommand
            stateLock.unlock()

            for target in targets {
                target.send(message)
            }
            upstreamHandler?(message)

        case .streamStop:
            stateLock.lock()
            guard isRunning && generation == expectedGeneration else {
                stateLock.unlock()
                return
            }
            isUpstreamStreaming = false
            cachedIDRs.removeAll()
            lastKnownSPS.removeAll()
            lastKnownPPS.removeAll()
            loggedFZT2Tiers.removeAll()
            let targets = downstreamPeers.values.filter(\.handshakeCompleted).map(\.peer)
            controlMessagesForwarded &+= UInt64(targets.count)
            let upstreamHandler = _onUpstreamCommand
            stateLock.unlock()

            for target in targets {
                target.send(message)
            }
            upstreamHandler?(message)

        case .ping:
            stateLock.lock()
            guard isRunning && generation == expectedGeneration else {
                stateLock.unlock()
                return
            }
            let targets = downstreamPeers.values.filter(\.handshakeCompleted).map(\.peer)
            if !targets.isEmpty {
                controlMessagesForwarded &+= UInt64(targets.count)
            }
            stateLock.unlock()

            if targets.isEmpty {
                peer.send(CommandMessage(type: .pong, senderID: nodeID, senderName: nodeName, payload: message.payload))
            } else {
                for target in targets {
                    target.send(message)
                }
            }

        case .lock, .unlock, .setBrightness, .setAdminPassword, .switchDisplay,
             .launchApp, .deleteAllFiles, .shutdown, .restart,
             .multicastProbeStart, .multicastProbeStop:
            stateLock.lock()
            guard isRunning && generation == expectedGeneration else {
                stateLock.unlock()
                return
            }
            let targets = downstreamPeers.values.filter(\.handshakeCompleted).map(\.peer)
            controlMessagesForwarded &+= UInt64(targets.count)
            let upstreamHandler = _onUpstreamCommand
            stateLock.unlock()

            for target in targets {
                target.send(message)
            }
            upstreamHandler?(message)

        default:
            break
        }
    }

    private func handleDownstreamControl(_ message: CommandMessage,
                                         from peer: PeerConnection,
                                         key: ObjectIdentifier,
                                         downstreamID: String,
                                         expectedGeneration: UInt64) {
        switch message.type {
        case .requestKeyframe:
            var cachedToServe: Data?
            var upstreamToAsk: PeerConnection?
            var keyframeHook: (() -> Void)?

            stateLock.lock()
            guard isRunning && generation == expectedGeneration,
                  var entry = downstreamPeers[key], entry.peer === peer else {
                stateLock.unlock()
                return
            }
            let now = CFAbsoluteTimeGetCurrent()
            let cached = cachedIDRs[entry.tier] ?? (entry.tier == .secondary ? cachedIDRs[.primary] : nil)
            if let cached {
                if (now - entry.lastCachedIDRServedAt) >= 1.5 {
                    entry.lastCachedIDRServedAt = now
                    entry.needsIDR = false
                    downstreamPeers[key] = entry
                    cachedIDRsServed &+= 1
                    cachedToServe = cached.wireData
                }
            } else if let up = upstreamPeer, (now - lastUpstreamKeyframeRequestAt) >= 2.0 {
                lastUpstreamKeyframeRequestAt = now
                upstreamToAsk = up
                keyframeHook = _onUpstreamKeyframeRequest
            }
            stateLock.unlock()

            if let cachedToServe {
                peer.sendPrepackedFrame(cachedToServe, isKeyframe: true, isH264: true)
            } else if let upstreamToAsk {
                upstreamToAsk.send(CommandMessage(type: .requestKeyframe, senderID: nodeID, senderName: nodeName))
                keyframeHook?()
            }

        case .pong, .wipeResult, .multicastProbeReport:
            stateLock.lock()
            guard isRunning && generation == expectedGeneration else {
                stateLock.unlock()
                return
            }
            let up = upstreamPeer
            if up != nil {
                controlMessagesForwarded &+= 1
            }
            stateLock.unlock()

            up?.send(message)

        default:
            _ = downstreamID
        }
    }

    func handleAssignCommand(_ message: CommandMessage, expectedGeneration: UInt64? = nil) {
        guard let assign = CommandMessage.decodeJSONPayload(RelayAssignPayload.self, from: message.payload) else {
            return
        }

        var targetsToConnect: [RelayDownstreamTarget] = []
        var staleOutboundToClose: [PeerConnection] = []

        stateLock.lock()
        if let expectedGeneration, generation != expectedGeneration {
            stateLock.unlock()
            return
        }
        guard isRunning else {
            stateLock.unlock()
            return
        }
        relaySlot = assign.relaySlot
        let desiredIDs = Set(assign.targets.map(\.peerID))

        if assign.replaceExisting {
            for (k, entry) in downstreamPeers where entry.isOutbound && !desiredIDs.contains(entry.id) {
                downstreamPeers.removeValue(forKey: k)
                staleOutboundToClose.append(entry.peer)
            }
            for (k, entry) in pendingPeers where entry.isOutbound {
                if let expID = entry.expectedID, !desiredIDs.contains(expID) {
                    pendingPeers.removeValue(forKey: k)
                    staleOutboundToClose.append(entry.peer)
                }
            }
        }

        let existingDownIDs = Set(downstreamPeers.values.map(\.id))
        let existingPendingIDs = Set(pendingPeers.values.compactMap(\.expectedID))
        for target in assign.targets {
            guard target.peerID != nodeID else { continue }
            guard !existingDownIDs.contains(target.peerID), !existingPendingIDs.contains(target.peerID) else {
                continue
            }
            if let host = target.host, !host.isEmpty, let port = target.port, port > 0 {
                targetsToConnect.append(target)
            }
        }
        stateLock.unlock()

        for peer in staleOutboundToClose {
            peer.onConnectionLost = nil
            peer.close()
        }
        for target in targetsToConnect {
            if let host = target.host, let port = target.port {
                connectDownstream(host: host, port: port, peerID: target.peerID, name: target.peerName)
            }
        }
        if !staleOutboundToClose.isEmpty {
            notifyTopologyChanged()
        }
    }

    func handleDegradeCommand(_ message: CommandMessage, expectedGeneration: UInt64? = nil) {
        guard let degrade = RelayDegradePayload.decode(from: message.payload) else { return }
        if let expectedGeneration {
            stateLock.lock()
            let matches = (generation == expectedGeneration)
            stateLock.unlock()
            if !matches { return }
        }
        setDownstreamTier(degrade.targetTier, for: degrade.targetPeerID)
    }

    // MARK: - 零拷貝影音轉發與本地 IDR 快取

    func ingestUpstreamVideo(_ fzhvData: Data) {
        ingestUpstreamVideoInternal(fzhvData, sourcePeer: nil, expectedGeneration: nil)
    }

    private func ingestUpstreamVideo(_ fzhvData: Data, from sourcePeer: PeerConnection, expectedGeneration: UInt64) {
        ingestUpstreamVideoInternal(fzhvData, sourcePeer: sourcePeer, expectedGeneration: expectedGeneration)
    }

    private func ingestUpstreamVideoInternal(_ fzhvData: Data, sourcePeer: PeerConnection?, expectedGeneration: UInt64?) {
        guard !fzhvData.isEmpty else { return }

        let parsed = Self.parseFZHVMetadata(fzhvData)
        var effectiveData = fzhvData
        var effectiveSPS = parsed.sps
        var effectivePPS = parsed.pps

        var targets: [PeerConnection] = []
        var localHandler: ((Data) -> Void)?

        stateLock.lock()
        if let expectedGeneration, generation != expectedGeneration {
            stateLock.unlock()
            return
        }
        guard isRunning else {
            stateLock.unlock()
            return
        }
        if let sourcePeer, upstreamPeer !== sourcePeer {
            stateLock.unlock()
            return
        }

        if parsed.isH264 && parsed.isKeyframe {
            if effectiveSPS == nil { effectiveSPS = lastKnownSPS[.primary] }
            if effectivePPS == nil { effectivePPS = lastKnownPPS[.primary] }
            if let s = effectiveSPS { lastKnownSPS[.primary] = s }
            if let p = effectivePPS { lastKnownPPS[.primary] = p }

            // 若 IDR 本身缺少 SPS/PPS 標頭，利用本機快取重建完整可解碼之自含 IDR 封包
            if parsed.needsParamInjection, let sps = effectiveSPS, let pps = effectivePPS, let avcc = parsed.avccPayload {
                effectiveData = Self.buildFZHVFrame(isKeyframe: true, sps: sps, pps: pps, avccPayload: avcc)
            }
        }
        stateLock.unlock()

        // 單次封裝 FZFR + FZHV（零額外 per-peer memcpy）
        let packed = PeerConnection.packWireFrame(effectiveData)

        stateLock.lock()
        if let expectedGeneration, generation != expectedGeneration {
            stateLock.unlock()
            return
        }
        guard isRunning else {
            stateLock.unlock()
            return
        }
        if let sourcePeer, upstreamPeer !== sourcePeer {
            stateLock.unlock()
            return
        }

        if packed.isH264 && packed.isKeyframe {
            cachedIDRs[.primary] = CachedIDRFrame(wireData: packed.wireData, sps: effectiveSPS, pps: effectivePPS)
        }

        for (k, var entry) in downstreamPeers where entry.handshakeCompleted {
            if packed.isH264 && packed.isKeyframe {
                if entry.needsIDR {
                    entry.needsIDR = false
                    downstreamPeers[k] = entry
                }
                targets.append(entry.peer)
            } else if !entry.needsIDR {
                targets.append(entry.peer)
            }
        }
        videoFramesForwarded &+= 1
        localHandler = _onLocalFrame
        stateLock.unlock()

        for target in targets {
            target.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
        }
        localHandler?(effectiveData)
    }

    private func ingestUpstreamFZT2(_ fzt2Data: Data, from sourcePeer: PeerConnection, expectedGeneration: UInt64) {
        guard fzt2Data.count > PeerConnection.tier2HeaderSize + 5 else { return }
        let base = fzt2Data.startIndex
        guard let tier = StreamTier(rawValue: fzt2Data[base + 4]) else { return }
        let innerStart = base + PeerConnection.tier2HeaderSize
        let innerSlice = fzt2Data.subdata(in: innerStart..<fzt2Data.endIndex)
        let isH264 = innerSlice.count >= 5 && innerSlice.prefix(4).elementsEqual(MulticastTransport.videoMagic)
        let isKeyframe = isH264 ? (innerSlice[innerSlice.startIndex + 4] == 1) : true

        var effectiveFZT2 = fzt2Data
        var effectiveInner = innerSlice
        var parsedSPS: Data?
        var parsedPPS: Data?
        if isH264 && isKeyframe {
            let parsed = Self.parseFZHVMetadata(innerSlice)
            parsedSPS = parsed.sps
            parsedPPS = parsed.pps
            if parsed.needsParamInjection, let avcc = parsed.avccPayload {
                stateLock.lock()
                if parsedSPS == nil { parsedSPS = lastKnownSPS[tier] }
                if parsedPPS == nil { parsedPPS = lastKnownPPS[tier] }
                stateLock.unlock()
                if let sps = parsedSPS, let pps = parsedPPS {
                    effectiveInner = Self.buildFZHVFrame(isKeyframe: true, sps: sps, pps: pps, avccPayload: avcc)
                    var rebuilt = Data(capacity: PeerConnection.tier2HeaderSize + effectiveInner.count)
                    rebuilt.append(fzt2Data.subdata(in: base..<innerStart))
                    rebuilt.append(effectiveInner)
                    effectiveFZT2 = rebuilt
                }
            }
        }

        var targets: [PeerConnection] = []
        var localHandler: ((Data) -> Void)?
        var shouldLogFZT2 = false

        stateLock.lock()
        guard isRunning && generation == expectedGeneration && upstreamPeer === sourcePeer else {
            stateLock.unlock()
            return
        }
        if !loggedFZT2Tiers.contains(tier) {
            loggedFZT2Tiers.insert(tier)
            shouldLogFZT2 = true
        }
        if isH264 && isKeyframe {
            if let s = parsedSPS { lastKnownSPS[tier] = s }
            if let p = parsedPPS { lastKnownPPS[tier] = p }
            cachedIDRs[tier] = CachedIDRFrame(wireData: effectiveFZT2, sps: parsedSPS, pps: parsedPPS)
        }
        for (k, var entry) in downstreamPeers where entry.handshakeCompleted && entry.tier == tier {
            if isKeyframe {
                if entry.needsIDR {
                    entry.needsIDR = false
                    downstreamPeers[k] = entry
                }
                targets.append(entry.peer)
            } else if !entry.needsIDR {
                targets.append(entry.peer)
            }
        }
        videoFramesForwarded &+= 1
        localHandler = _onLocalFrame
        stateLock.unlock()

        if shouldLogFZT2 {
            emitLog("RelayEngine 接收 FZT2 分層串流（StreamTier=\(tier.label)）")
        }
        for target in targets {
            target.sendPrepackedFrame(effectiveFZT2, isKeyframe: isKeyframe, isH264: isH264)
        }
        if let localHandler, tier == .primary {
            localHandler(effectiveInner)
        }
    }

    func ingestUpstreamAudio(_ packetData: Data) {
        ingestUpstreamAudioInternal(packetData, sourcePeer: nil, expectedGeneration: nil)
    }

    private func ingestUpstreamAudio(_ packetData: Data, from sourcePeer: PeerConnection, expectedGeneration: UInt64) {
        ingestUpstreamAudioInternal(packetData, sourcePeer: sourcePeer, expectedGeneration: expectedGeneration)
    }

    private func ingestUpstreamAudioInternal(_ packetData: Data, sourcePeer: PeerConnection?, expectedGeneration: UInt64?) {
        guard packetData.count >= PeerConnection.soundCastHeaderSize,
              packetData.prefix(4).elementsEqual(PeerConnection.soundCastMagic) else {
            return
        }

        var targets: [PeerConnection] = []
        var localAudioHandler: ((Data) -> Void)?

        stateLock.lock()
        if let expectedGeneration, generation != expectedGeneration {
            stateLock.unlock()
            return
        }
        guard isRunning else {
            stateLock.unlock()
            return
        }
        if let sourcePeer, upstreamPeer !== sourcePeer && upstreamAudioPeer !== sourcePeer {
            stateLock.unlock()
            return
        }
        for entry in downstreamPeers.values where entry.handshakeCompleted {
            targets.append(entry.peer)
        }
        audioPacketsForwarded &+= 1
        localAudioHandler = _onLocalSoundCast
        stateLock.unlock()

        for target in targets {
            target.sendSoundCast(packetData)
        }
        localAudioHandler?(packetData)
    }

    private func handleDownstreamCongestion(for peer: PeerConnection, expectedGeneration: UInt64) {
        let key = ObjectIdentifier(peer)
        var autoDegradedName: String?
        stateLock.lock()
        guard isRunning && generation == expectedGeneration else {
            stateLock.unlock()
            return
        }
        if var entry = downstreamPeers[key], entry.peer === peer {
            entry.congestionCount &+= 1
            entry.needsIDR = true
            if entry.tier == .primary && entry.congestionCount >= 3 && cachedIDRs[.secondary] != nil {
                entry.tier = .secondary
                autoDegradedName = entry.name
            }
            downstreamPeers[key] = entry
            congestedEvents &+= 1
        }
        stateLock.unlock()
        if let autoDegradedName {
            emitLog("RelayEngine 下游擁塞自動切換 StreamTier=secondary（peer=\(autoDegradedName)）")
        }
        // 不向擁塞 socket 重灌舊 IDR，亦不向上游製造 IDR 風暴；待下一個自然 1s IDR 自愈 GOP
    }

    // MARK: - 遙測與日誌輔助

    private func emitTelemetryIfRunning(expectedGen: UInt64) {
        var up: PeerConnection?
        var payload: RelayTelemetryPayload?
        var snapshot: TelemetrySnapshot?
        var telemetryHandler: ((TelemetrySnapshot) -> Void)?

        stateLock.lock()
        guard isRunning && generation == expectedGen else {
            stateLock.unlock()
            return
        }
        let upConnected = (upstreamPeer != nil && !(upstreamPeer?.isClosedState ?? true))
        let downCount = downstreamPeers.values.filter(\.handshakeCompleted).count
        let snap = TelemetrySnapshot(
            relayID: nodeID,
            relayName: nodeName,
            upstreamConnected: upConnected,
            downstreamCount: downCount,
            videoFramesForwarded: videoFramesForwarded,
            audioPacketsForwarded: audioPacketsForwarded,
            controlMessagesForwarded: controlMessagesForwarded,
            cachedIDRsServed: cachedIDRsServed,
            congestedEvents: congestedEvents
        )
        snapshot = snap
        telemetryHandler = _onTelemetry
        if let upstreamPeer, !upstreamPeer.isClosedState {
            up = upstreamPeer
            payload = RelayTelemetryPayload(
                relayID: nodeID,
                relaySlot: relaySlot,
                upstreamConnected: true,
                downstreamCount: downCount,
                forwardedVideoFrames: videoFramesForwarded,
                forwardedAudioPackets: audioPacketsForwarded,
                controlMessagesForwarded: controlMessagesForwarded,
                droppedVideoFrames: 0,
                cachedIDRsServed: cachedIDRsServed,
                congestedEvents: congestedEvents
            )
        }
        stateLock.unlock()

        if let snapshot {
            telemetryHandler?(snapshot)
        }
        if let up, let payload {
            up.send(CommandMessage.relayTelemetry(payload, senderID: nodeID, senderName: nodeName))
        }
    }

    private func notifyTopologyChanged() {
        stateLock.lock()
        let upConnected = (upstreamPeer != nil && !(upstreamPeer?.isClosedState ?? true))
        let downCount = downstreamPeers.values.filter(\.handshakeCompleted).count
        let handler = _onTopologyChanged
        stateLock.unlock()
        handler?(upConnected, downCount)
    }

    private func emitLog(_ text: String) {
        DiagLog.log(text)
        stateLock.lock()
        let handler = _onLog
        stateLock.unlock()
        handler?(text)
    }

    // MARK: - FZHV 輕量標頭解析輔助

    private struct ParsedFZHVMetadata {
        let isH264: Bool
        let isKeyframe: Bool
        let sps: Data?
        let pps: Data?
        let avccPayload: Data?
        let needsParamInjection: Bool
    }

    private static func parseFZHVMetadata(_ data: Data) -> ParsedFZHVMetadata {
        guard data.count > 9, data.prefix(4).elementsEqual(MulticastTransport.videoMagic) else {
            return ParsedFZHVMetadata(isH264: false, isKeyframe: true, sps: nil, pps: nil, avccPayload: nil, needsParamInjection: false)
        }
        let base = data.startIndex
        let isKeyframe = (data[base + 4] == 1)
        guard isKeyframe else {
            return ParsedFZHVMetadata(isH264: true, isKeyframe: false, sps: nil, pps: nil, avccPayload: nil, needsParamInjection: false)
        }

        let (spsLen, ppsLen): (Int, Int) = data.withUnsafeBytes { raw in
            let s = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 5, as: UInt16.self))
            let p = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 7, as: UInt16.self))
            return (Int(s), Int(p))
        }

        var offset = base + 9
        var sps: Data?
        if spsLen > 0, offset + spsLen <= data.endIndex {
            sps = data.subdata(in: offset..<(offset + spsLen))
            offset += spsLen
        }
        var pps: Data?
        if ppsLen > 0, offset + ppsLen <= data.endIndex {
            pps = data.subdata(in: offset..<(offset + ppsLen))
            offset += ppsLen
        }
        let avcc = (offset < data.endIndex) ? data.subdata(in: offset..<data.endIndex) : nil
        if (sps == nil || pps == nil), let avcc {
            let extracted = MulticastTransport.extractParameterSetsFromAVCC(avcc)
            if sps == nil { sps = extracted.sps }
            if pps == nil { pps = extracted.pps }
        }
        let needsInjection = (spsLen == 0 || ppsLen == 0)
        return ParsedFZHVMetadata(
            isH264: true,
            isKeyframe: true,
            sps: sps,
            pps: pps,
            avccPayload: avcc,
            needsParamInjection: needsInjection
        )
    }

    private static func buildFZHVFrame(isKeyframe: Bool, sps: Data, pps: Data, avccPayload: Data) -> Data {
        var out = Data(capacity: 9 + sps.count + pps.count + avccPayload.count)
        out.append(contentsOf: MulticastTransport.videoMagic)
        out.append(isKeyframe ? 1 : 0)
        withUnsafeBytes(of: UInt16(sps.count).bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(pps.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(sps)
        out.append(pps)
        out.append(avccPayload)
        return out
    }

    private static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !host.isEmpty else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }
}
