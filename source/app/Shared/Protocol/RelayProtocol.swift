import Foundation

/// 教室網路節點角色（兩級中繼拓撲 `Teacher -> 2 Relays -> N Students`）。
enum PeerNodeRole: String, Codable, CaseIterable {
    case teacher
    case relay
    case student
}

/// 分級串流層級：`primary`（受保護 >= 1080p）與 `secondary`（降規層 720p）。
enum StreamTier: UInt8, Codable, CaseIterable {
    case primary = 0
    case secondary = 1

    var label: String {
        self == .primary ? "primary" : "secondary"
    }

    init?(flexibleString: String) {
        let normalized = flexibleString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "0", "primary":
            self = .primary
        case "1", "secondary":
            self = .secondary
        default:
            return nil
        }
    }
}

/// 兩級中繼時間戳封裝幀（`FZT2` 17-byte 標頭 + `FZHV` H.264 封包）。
struct RelayFramePacket: Equatable {
    static let magic: [UInt8] = [0x46, 0x5A, 0x54, 0x32] // "FZT2"
    static let headerSize: Int = 17

    let tier: StreamTier
    let seq: UInt32
    let timestampUs: UInt64
    let innerFZHV: Data

    var isKeyframe: Bool {
        guard innerFZHV.count >= 5,
              innerFZHV.prefix(4).elementsEqual(MulticastTransport.videoMagic) else {
            return false
        }
        return innerFZHV[innerFZHV.startIndex + 4] == 1
    }

    static func nowMicros() -> UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1_000)
    }

    func pack() -> Data {
        var data = Data(capacity: Self.headerSize + innerFZHV.count)
        data.append(contentsOf: Self.magic)
        data.append(tier.rawValue)
        withUnsafeBytes(of: seq.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: timestampUs.bigEndian) { data.append(contentsOf: $0) }
        data.append(innerFZHV)
        return data
    }

    static func unpack(_ data: Data) -> RelayFramePacket? {
        guard data.count > headerSize,
              data.prefix(4).elementsEqual(Self.magic) else {
            return nil
        }
        let base = data.startIndex
        guard let tier = StreamTier(rawValue: data[base + 4]) else {
            return nil
        }
        let seqBE: UInt32 = data.subdata(in: (base + 5)..<(base + 9)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self)
        }
        let tsBE: UInt64 = data.subdata(in: (base + 9)..<(base + 17)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt64.self)
        }
        let inner = data.subdata(in: (base + headerSize)..<data.endIndex)
        guard !inner.isEmpty else { return nil }
        return RelayFramePacket(
            tier: tier,
            seq: UInt32(bigEndian: seqBE),
            timestampUs: UInt64(bigEndian: tsBE),
            innerFZHV: inner
        )
    }

    /// 轉換為既有 `FZFR + FZHV` 封包格式，供無須 `FZT2` 解析之標準接收端直接解碼。
    func asFZFRWireData() -> Data {
        var wire = Data(capacity: PeerConnection.frameMagic.count + innerFZHV.count)
        wire.append(contentsOf: PeerConnection.frameMagic)
        wire.append(innerFZHV)
        return wire
    }
}

// MARK: - 中繼控制訊息 Payload 結構

struct RelayRegisterPayload: Codable, Equatable {
    let role: PeerNodeRole
    let nodeID: String
    let nodeName: String
    let listenPort: UInt16?
    let relaySlot: Int?
    let supportsDualDisplay: Bool?

    init(role: PeerNodeRole,
         nodeID: String = "",
         nodeName: String = "",
         listenPort: UInt16? = nil,
         relaySlot: Int? = nil,
         supportsDualDisplay: Bool? = nil) {
        self.role = role
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.listenPort = listenPort
        self.relaySlot = relaySlot
        self.supportsDualDisplay = supportsDualDisplay
    }

    /// 同時支援 JSON 物件與純字串縮寫（`"teacher"`, `"relay"`, `"student"`）。
    static func decode(from payload: String?,
                       fallbackSenderID: String = "",
                       fallbackSenderName: String = "") -> RelayRegisterPayload? {
        guard let raw = payload?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let decoded = CommandMessage.decodeJSONPayload(RelayRegisterPayload.self, from: raw) {
            return decoded
        }
        if let role = PeerNodeRole(rawValue: raw.lowercased()) {
            return RelayRegisterPayload(
                role: role,
                nodeID: fallbackSenderID,
                nodeName: fallbackSenderName
            )
        }
        return nil
    }
}

struct RelayDownstreamTarget: Codable, Equatable {
    let peerID: String
    let peerName: String
    let host: String?
    let port: UInt16?

    init(peerID: String, peerName: String, host: String? = nil, port: UInt16? = nil) {
        self.peerID = peerID
        self.peerName = peerName
        self.host = host
        self.port = port
    }
}

struct RelayAssignPayload: Codable, Equatable {
    let relayID: String
    let relaySlot: Int
    let targets: [RelayDownstreamTarget]
    let replaceExisting: Bool

    init(relayID: String,
         relaySlot: Int,
         targets: [RelayDownstreamTarget],
         replaceExisting: Bool = true) {
        self.relayID = relayID
        self.relaySlot = relaySlot
        self.targets = targets
        self.replaceExisting = replaceExisting
    }
}

/// 中繼端遙測回報（M2 保持不含 simulcast 探測觸發關鍵字）。
struct RelayTelemetryPayload: Codable, Equatable {
    let relayID: String
    let relaySlot: Int?
    let upstreamConnected: Bool
    let downstreamCount: Int
    let forwardedVideoFrames: UInt64
    let forwardedAudioPackets: UInt64
    let controlMessagesForwarded: UInt64
    let droppedVideoFrames: UInt64
    let cachedIDRsServed: UInt64
    let congestedEvents: UInt64
    let timestampMs: UInt64

    init(relayID: String,
         relaySlot: Int? = nil,
         upstreamConnected: Bool,
         downstreamCount: Int,
         forwardedVideoFrames: UInt64,
         forwardedAudioPackets: UInt64,
         controlMessagesForwarded: UInt64 = 0,
         droppedVideoFrames: UInt64 = 0,
         cachedIDRsServed: UInt64,
         congestedEvents: UInt64 = 0,
         timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) {
        self.relayID = relayID
        self.relaySlot = relaySlot
        self.upstreamConnected = upstreamConnected
        self.downstreamCount = downstreamCount
        self.forwardedVideoFrames = forwardedVideoFrames
        self.forwardedAudioPackets = forwardedAudioPackets
        self.controlMessagesForwarded = controlMessagesForwarded
        self.droppedVideoFrames = droppedVideoFrames
        self.cachedIDRsServed = cachedIDRsServed
        self.congestedEvents = congestedEvents
        self.timestampMs = timestampMs
    }
}

struct RelayDegradePayload: Codable, Equatable {
    let targetTier: StreamTier
    let targetPeerID: String?
    let reason: String?

    init(targetTier: StreamTier, targetPeerID: String? = nil, reason: String? = nil) {
        self.targetTier = targetTier
        self.targetPeerID = targetPeerID
        self.reason = reason
    }

    /// 同時支援 JSON 物件與純字串縮寫（`"primary"`, `"secondary"`, `"0"`, `"1"`）。
    static func decode(from payload: String?) -> RelayDegradePayload? {
        guard let raw = payload?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let decoded = CommandMessage.decodeJSONPayload(RelayDegradePayload.self, from: raw) {
            return decoded
        }
        if let tier = StreamTier(flexibleString: raw) {
            return RelayDegradePayload(targetTier: tier)
        }
        return nil
    }
}

// MARK: - CommandMessage 工廠與解析輔助

extension CommandMessage {
    static let loopRejectedPayload = "loop-rejected"

    static func encodeJSONPayload<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decodeJSONPayload<T: Decodable>(_ type: T.Type, from payload: String?) -> T? {
        guard let payload, let data = payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func hello(role: PeerNodeRole,
                      senderID: String = "",
                      senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .hello,
            senderID: senderID,
            senderName: senderName,
            payload: role.rawValue
        )
    }

    static func helloAck(role: PeerNodeRole? = nil,
                         senderID: String = "",
                         senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .helloAck,
            senderID: senderID,
            senderName: senderName,
            payload: role?.rawValue
        )
    }

    static func loopRejectedAck(senderID: String = "",
                                senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .helloAck,
            senderID: senderID,
            senderName: senderName,
            payload: loopRejectedPayload
        )
    }

    static func relayRegister(_ registerPayload: RelayRegisterPayload,
                              senderID: String = "",
                              senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .relayRegister,
            senderID: senderID,
            senderName: senderName,
            payload: encodeJSONPayload(registerPayload) ?? registerPayload.role.rawValue
        )
    }

    static func relayAssign(_ assignPayload: RelayAssignPayload,
                            senderID: String = "",
                            senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .relayAssign,
            senderID: senderID,
            senderName: senderName,
            payload: encodeJSONPayload(assignPayload)
        )
    }

    static func relayTelemetry(_ telemetryPayload: RelayTelemetryPayload,
                               senderID: String = "",
                               senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .relayTelemetry,
            senderID: senderID,
            senderName: senderName,
            payload: encodeJSONPayload(telemetryPayload)
        )
    }

    static func relayDegrade(_ degradePayload: RelayDegradePayload,
                             senderID: String = "",
                             senderName: String = "") -> CommandMessage {
        CommandMessage(
            type: .relayDegrade,
            senderID: senderID,
            senderName: senderName,
            payload: encodeJSONPayload(degradePayload) ?? degradePayload.targetTier.label
        )
    }

    var declaredRole: PeerNodeRole? {
        guard let raw = payload?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let direct = PeerNodeRole(rawValue: raw.lowercased()) {
            return direct
        }
        if let reg = RelayRegisterPayload.decode(from: raw, fallbackSenderID: senderID, fallbackSenderName: senderName) {
            return reg.role
        }
        return nil
    }

    var isLoopRejected: Bool {
        type == .helloAck && payload == Self.loopRejectedPayload
    }
}
