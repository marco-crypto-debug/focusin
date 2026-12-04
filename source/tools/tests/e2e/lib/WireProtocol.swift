import Foundation
import Network
import Darwin

// MARK: - Public Wire Protocol Definitions (Opaque-Box, Zero source/app/ Imports)

enum E2ECommandType: String, Codable, CaseIterable {
    case hello
    case helloAck
    case lock
    case unlock
    case shutdown
    case restart
    case launchApp
    case deleteAllFiles
    case wipeResult
    case setAdminPassword
    case setBrightness
    case streamStart
    case streamFrame
    case streamStop
    case switchDisplay
    case multicastProbeStart
    case multicastProbeReport
    case multicastProbeStop
    case ping
    case pong

    // Planned M1/M2/M3 protocol extensions
    case requestKeyframe
    case relayRegister
    case relayAssign
    case relayTelemetry
    case relayDegrade
}

enum E2EStreamTier: UInt8, Codable {
    case primary = 0
    case secondary = 1
}

enum E2EPeerNodeRole: String, Codable {
    case teacher
    case relay
    case student
}

struct E2ECommandMessage: Codable, Equatable {
    let type: String
    let senderID: String
    let senderName: String
    let payload: String?
    let timestamp: Date

    init(type: E2ECommandType,
         senderID: String = "",
         senderName: String = "",
         payload: String? = nil,
         timestamp: Date = Date()) {
        self.type = type.rawValue
        self.senderID = senderID
        self.senderName = senderName
        self.payload = payload
        self.timestamp = timestamp
    }

    init(rawType: String,
         senderID: String = "",
         senderName: String = "",
         payload: String? = nil,
         timestamp: Date = Date()) {
        self.type = rawType
        self.senderID = senderID
        self.senderName = senderName
        self.payload = payload
        self.timestamp = timestamp
    }

    var commandType: E2ECommandType? {
        E2ECommandType(rawValue: type)
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    static func decode(_ data: Data) -> E2ECommandMessage? {
        try? JSONDecoder().decode(E2ECommandMessage.self, from: data)
    }
}

// MARK: - Binary Wire Magic & Packet Codecs

enum WireMagic {
    static let fzfr: [UInt8] = [0x46, 0x5A, 0x46, 0x52] // "FZFR"
    static let fzhv: [UInt8] = [0x46, 0x5A, 0x48, 0x56] // "FZHV"
    static let fzt2: [UInt8] = [0x46, 0x5A, 0x54, 0x32] // "FZT2"
    static let fzs2: [UInt8] = [0x46, 0x5A, 0x53, 0x32] // "FZS2"
    static let fzmc: [UInt8] = [0x46, 0x5A, 0x4D, 0x43] // "FZMC"
    static let fzmp: [UInt8] = [0x46, 0x5A, 0x4D, 0x50] // "FZMP"
    static let fzau: [UInt8] = [0x46, 0x5A, 0x41, 0x55] // "FZAU"
}

struct FZHVPacket {
    let isKeyframe: Bool
    let sps: Data?
    let pps: Data?
    let avccPayload: Data

    static func pack(isKeyframe: Bool, sps: Data?, pps: Data?, avccPayload: Data) -> Data {
        let spsData = sps ?? Data()
        let ppsData = pps ?? Data()
        let spsLen = UInt16(min(spsData.count, Int(UInt16.max)))
        let ppsLen = UInt16(min(ppsData.count, Int(UInt16.max)))

        var out = Data(capacity: 9 + Int(spsLen) + Int(ppsLen) + avccPayload.count)
        out.append(contentsOf: WireMagic.fzhv)
        out.append(isKeyframe ? 1 : 0)
        withUnsafeBytes(of: spsLen.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: ppsLen.bigEndian) { out.append(contentsOf: $0) }
        if spsLen > 0 { out.append(spsData.prefix(Int(spsLen))) }
        if ppsLen > 0 { out.append(ppsData.prefix(Int(ppsLen))) }
        out.append(avccPayload)
        return out
    }

    static func unpack(_ data: Data) -> FZHVPacket? {
        guard data.count >= 10,
              data.prefix(4).elementsEqual(WireMagic.fzhv) else { return nil }
        let base = data.startIndex
        let isKey = data[base + 4] == 1
        let spsLen = Int(UInt16(data[base + 5]) << 8 | UInt16(data[base + 6]))
        let ppsLen = Int(UInt16(data[base + 7]) << 8 | UInt16(data[base + 8]))

        var offset = base + 9
        guard offset + spsLen + ppsLen < data.endIndex else { return nil }

        var sps: Data?
        if spsLen > 0 {
            sps = data.subdata(in: offset..<(offset + spsLen))
            offset += spsLen
        }
        var pps: Data?
        if ppsLen > 0 {
            pps = data.subdata(in: offset..<(offset + ppsLen))
            offset += ppsLen
        }
        guard offset < data.endIndex else { return nil }
        let avcc = data.subdata(in: offset..<data.endIndex)
        return FZHVPacket(isKeyframe: isKey, sps: sps, pps: pps, avccPayload: avcc)
    }

    static func wrapInFZFR(_ fzhvData: Data) -> Data {
        var out = Data(capacity: 4 + fzhvData.count)
        out.append(contentsOf: WireMagic.fzfr)
        out.append(fzhvData)
        return out
    }

    static func unwrapFZFR(_ data: Data) -> Data? {
        guard data.count > 4, data.prefix(4).elementsEqual(WireMagic.fzfr) else { return nil }
        return data.subdata(in: (data.startIndex + 4)..<data.endIndex)
    }

    /// Validates strict 4-byte BE AVCC NALU framing and ensures no Annex-B start codes or SEI/SPS/PPS leakage.
    static func validateAVCC(_ avcc: Data) -> (valid: Bool, nalTypes: [UInt8], reason: String?) {
        var offset = avcc.startIndex
        var nalTypes: [UInt8] = []
        if avcc.count < 5 {
            return (false, [], "AVCC payload too short (\(avcc.count)B)")
        }
        // Check for accidental Annex-B start code prefix at byte 0
        if avcc[offset] == 0 && avcc[offset + 1] == 0 &&
            (avcc[offset + 2] == 1 || (avcc[offset + 2] == 0 && avcc[offset + 3] == 1)) {
            return (false, [], "Detected Annex-B start code instead of AVCC length prefix")
        }
        while offset < avcc.endIndex {
            guard offset + 4 <= avcc.endIndex else {
                return (false, nalTypes, "Truncated 4-byte AVCC NAL length at offset \(offset - avcc.startIndex)")
            }
            let nalLen = Int(UInt32(avcc[offset]) << 24 |
                             UInt32(avcc[offset + 1]) << 16 |
                             UInt32(avcc[offset + 2]) << 8 |
                             UInt32(avcc[offset + 3]))
            offset += 4
            guard nalLen > 0, offset + nalLen <= avcc.endIndex else {
                return (false, nalTypes, "Invalid AVCC NAL length \(nalLen) at offset \(offset - avcc.startIndex)")
            }
            let nalType = avcc[offset] & 0x1F
            nalTypes.append(nalType)
            offset += nalLen
        }
        return (nalTypes.isEmpty ? false : true, nalTypes, nalTypes.isEmpty ? "No NAL units" : nil)
    }
}

struct FZT2Packet {
    static let headerSize = 17 // magic(4) + tier(1) + seq(4) + timestampUs(8)

    let tier: E2EStreamTier
    let seq: UInt32
    let timestampUs: UInt64
    let innerFZHV: Data

    static func nowMicros() -> UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1_000)
    }

    func pack() -> Data {
        var out = Data(capacity: Self.headerSize + innerFZHV.count)
        out.append(contentsOf: WireMagic.fzt2)
        out.append(tier.rawValue)
        withUnsafeBytes(of: seq.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: timestampUs.bigEndian) { out.append(contentsOf: $0) }
        out.append(innerFZHV)
        return out
    }

    static func unpack(_ data: Data) -> FZT2Packet? {
        guard data.count > headerSize,
              data.prefix(4).elementsEqual(WireMagic.fzt2) else { return nil }
        let base = data.startIndex
        guard let tier = E2EStreamTier(rawValue: data[base + 4]) else { return nil }
        let seq = data.withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
        }
        let tsUs = data.withUnsafeBytes { raw in
            UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 9, as: UInt64.self))
        }
        let inner = data.subdata(in: (base + headerSize)..<data.endIndex)
        guard inner.prefix(4).elementsEqual(WireMagic.fzhv) else { return nil }
        return FZT2Packet(tier: tier, seq: seq, timestampUs: tsUs, innerFZHV: inner)
    }
}

struct FZS2Packet {
    static let headerSize = 16
    static let standardSampleRateCode: UInt16 = 480 // 48,000 Hz
    static let standardFrameCount: UInt16 = 360
    static let standardChannels: UInt8 = 2
    static let standardPacketBytes: Int = 16 + 360 * 2 * 2 // 1,456 bytes
    static let flagPCM: UInt8 = 0x01
    static let flagMuteFlush: UInt8 = 0x02

    let streamID: UInt16
    let sequence: UInt32
    let sampleRateCode: UInt16
    let frameCount: UInt16
    let channelCount: UInt8
    let flags: UInt8
    let pcmPayload: Data

    var sampleRateHz: Int { Int(sampleRateCode) * 100 }
    var isMuteFlush: Bool { (flags & Self.flagMuteFlush) != 0 }

    func pack() -> Data {
        var out = Data(capacity: Self.headerSize + pcmPayload.count)
        out.append(contentsOf: WireMagic.fzs2)
        withUnsafeBytes(of: streamID.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: sequence.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRateCode.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: frameCount.bigEndian) { out.append(contentsOf: $0) }
        out.append(channelCount)
        out.append(flags)
        out.append(pcmPayload)
        return out
    }

    static func unpack(_ data: Data) -> FZS2Packet? {
        guard data.count >= headerSize,
              data.prefix(4).elementsEqual(WireMagic.fzs2) else { return nil }
        let streamID = data.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self)) }
        let seq = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 6, as: UInt32.self)) }
        let srCode = data.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 10, as: UInt16.self)) }
        let frameCount = data.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt16.self)) }
        let channels = data[data.startIndex + 14]
        let flags = data[data.startIndex + 15]

        guard srCode > 0, channels > 0 else { return nil }
        let expectedPayload = Int(frameCount) * Int(channels) * 2
        if (flags & flagMuteFlush) != 0 {
            guard frameCount == 0, data.count == headerSize else { return nil }
        } else {
            guard (flags & flagPCM) != 0, frameCount > 0, data.count == headerSize + expectedPayload else {
                return nil
            }
        }
        let pcm = data.subdata(in: (data.startIndex + headerSize)..<data.endIndex)
        return FZS2Packet(streamID: streamID,
                          sequence: seq,
                          sampleRateCode: srCode,
                          frameCount: frameCount,
                          channelCount: channels,
                          flags: flags,
                          pcmPayload: pcm)
    }
}

struct FZMCChunker {
    static let headerSize = 12
    static let maxChunkPayload = 1360
    static let maxDatagramMTU = 1472 // 1500 Ethernet MTU - 20 IP - 8 UDP

    static func chunk(_ payload: Data, msgID: UInt32, directSendLimit: Int = maxDatagramMTU) -> [Data] {
        let startsWithChunkMagic = payload.count >= 4 && payload.prefix(4).elementsEqual(WireMagic.fzmc)
        if payload.count <= directSendLimit && !startsWithChunkMagic {
            return [payload]
        }
        let totalChunks = max(1, (payload.count + maxChunkPayload - 1) / maxChunkPayload)
        guard totalChunks <= 4096 else { return [] }
        var datagrams: [Data] = []
        datagrams.reserveCapacity(totalChunks)
        for idx in 0..<totalChunks {
            let start = payload.startIndex + idx * maxChunkPayload
            let end = min(payload.endIndex, start + maxChunkPayload)
            var dgram = Data(capacity: headerSize + (end - start))
            dgram.append(contentsOf: WireMagic.fzmc)
            withUnsafeBytes(of: msgID.bigEndian) { dgram.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(idx).bigEndian) { dgram.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(totalChunks).bigEndian) { dgram.append(contentsOf: $0) }
            dgram.append(payload[start..<end])
            datagrams.append(dgram)
        }
        return datagrams
    }
}

final class FZMCReassembler {
    private struct Bucket {
        let chunkCount: Int
        var parts: [Data?]
        var received: Int = 0
        let createdAt: UInt64
    }

    private var buckets: [UInt32: Bucket] = [:]
    private let maxBuckets = 8

    func ingest(_ datagram: Data) -> Data? {
        if datagram.count < 4 || !datagram.prefix(4).elementsEqual(WireMagic.fzmc) {
            return datagram
        }
        guard datagram.count > FZMCChunker.headerSize else { return nil }
        let msgID = datagram.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        let idx = Int(datagram.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self)) })
        let count = Int(datagram.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 10, as: UInt16.self)) })
        guard count >= 1, count <= 4096, idx < count else { return nil }

        let now = DispatchTime.now().uptimeNanoseconds
        if buckets[msgID] == nil {
            if buckets.count >= maxBuckets {
                if let oldestKey = buckets.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                    buckets.removeValue(forKey: oldestKey)
                }
            }
            buckets[msgID] = Bucket(chunkCount: count, parts: Array(repeating: nil, count: count), received: 0, createdAt: now)
        }
        guard var bucket = buckets[msgID], bucket.chunkCount == count else { return nil }
        if bucket.parts[idx] == nil {
            bucket.parts[idx] = datagram.subdata(in: (datagram.startIndex + FZMCChunker.headerSize)..<datagram.endIndex)
            bucket.received += 1
            buckets[msgID] = bucket
        }
        guard bucket.received == count else { return nil }
        buckets.removeValue(forKey: msgID)

        let totalSize = bucket.parts.reduce(0) { $0 + ($1?.count ?? 0) }
        var full = Data(capacity: totalSize)
        for part in bucket.parts {
            guard let part else { return nil }
            full.append(part)
        }
        return full
    }
}

struct FZMPProbe {
    static let standardHeaderSize16 = 16
    static let swiftHeaderSize18 = 18

    static func makePacket16(seq: UInt32, timestamp: Double = Date().timeIntervalSince1970, payloadSize: Int = 1456) -> Data {
        var out = Data(capacity: standardHeaderSize16 + payloadSize)
        out.append(contentsOf: WireMagic.fzmp)
        withUnsafeBytes(of: seq.bigEndian) { out.append(contentsOf: $0) }
        let tsBits = timestamp.bitPattern.bigEndian
        withUnsafeBytes(of: tsBits) { out.append(contentsOf: $0) }
        out.append(Data(count: max(0, payloadSize)))
        return out
    }

    static func makePacket18(seq: UInt32, stage: UInt16, timestamp: Double = Date().timeIntervalSince1970, payloadSize: Int = 1454) -> Data {
        var out = Data(capacity: swiftHeaderSize18 + payloadSize)
        out.append(contentsOf: WireMagic.fzmp)
        withUnsafeBytes(of: seq.bigEndian) { out.append(contentsOf: $0) }
        var ts = timestamp
        withUnsafeBytes(of: &ts) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: stage.bigEndian) { out.append(contentsOf: $0) }
        out.append(Data(count: max(0, payloadSize)))
        return out
    }

    static func parseHeader(_ data: Data) -> (seq: UInt32, stage: UInt16?)? {
        guard data.count >= standardHeaderSize16,
              data.prefix(4).elementsEqual(WireMagic.fzmp) else { return nil }
        let seq = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        let stage: UInt16? = data.count >= swiftHeaderSize18
            ? data.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 16, as: UInt16.self)) }
            : nil
        return (seq, stage)
    }
}

// MARK: - Ephemeral Port & Transport Helpers

enum E2ENetUtil {
    static func allocateFreeTCPPort() -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return nil }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let getRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard getRes == 0 else { return nil }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    static func waitForLocalTCPListen(port: UInt16, timeout: TimeInterval = 5.0, isProcessAlive: (() -> Bool)? = nil) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let alive = isProcessAlive, !alive() {
                return false
            }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd >= 0 {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                let res = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                close(fd)
                if res == 0 { return true }
            }
            usleep(50_000)
        }
        return false
    }

    static func allocateFreeUDPPort() -> UInt16? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = INADDR_ANY
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return nil }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let getRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard getRes == 0 else { return nil }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    static func webSocketParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3

        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 16 * 1024 * 1024

        let params = NWParameters(tls: nil, tcp: tcp)
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVideo
        return params
    }
}

// MARK: - Opaque-Box WebSocket Peer (with Non-HoL Audio Lane & Optional Bandwidth Throttle)

final class E2EWebSocketPeer: @unchecked Sendable {
    let connection: NWConnection
    let id: String

    private struct ReadyWaiter {
        let id: UUID
        let sem: DispatchSemaphore
    }

    private let ioQueue: DispatchQueue
    private let videoQueue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let stateLock = NSLock()
    private var _isReady = false
    private var _isClosed = false
    private var pendingCommands: [Data] = []
    private var readyWaiters: [ReadyWaiter] = []

    // Simulated throttle (bytes/sec, 0 = unlimited) for Tier-2 degradation tests
    private var _throttleBytesPerSec: Double = 0
    private var _simulatedReadDelayMs: UInt32 = 0
    private var throttleNextSendNs: UInt64 = 0

    // Congestion tracking for video backpressure (audio bypasses video window!)
    private let maxInFlightVideoFrames = 4
    private let maxInFlightVideoBytes = 786_432
    private var inFlightVideoFrames = 0
    private var inFlightVideoBytes = 0
    private var awaitingKeyframe = false

    // Telemetry counters
    private(set) var sentVideoCount = 0
    private(set) var droppedVideoCount = 0
    private(set) var sentAudioCount = 0
    private(set) var droppedAudioCount = 0
    private(set) var sentBytesTotal: Int64 = 0

    var onReady: (() -> Void)?
    var onClosed: (() -> Void)?
    var onCommand: ((E2ECommandMessage) -> Void)?
    var onRawBinary: ((Data) -> Void)?
    var onFZFR: ((Data) -> Void)?
    var onFZT2: ((FZT2Packet) -> Void)?
    var onFZS2: ((FZS2Packet, UInt64) -> Void)?
    var onCongestion: (() -> Void)?

    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isReady
    }

    init(host: String = "127.0.0.1", port: UInt16, id: String = UUID().uuidString) {
        self.id = id
        self.ioQueue = DispatchQueue(label: "e2e.ws.io.\(id)", qos: .userInteractive)
        self.videoQueue = DispatchQueue(label: "e2e.ws.vid.\(id)", qos: .userInteractive)
        self.callbackQueue = DispatchQueue(label: "e2e.ws.cb.\(id)", qos: .userInteractive)
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let formattedHost = (trimmed.contains(":") && !trimmed.hasPrefix("[")) ? "[\(trimmed)]" : trimmed
        let endpoint: NWEndpoint
        if let wsURL = URL(string: "ws://\(formattedHost):\(port)/") {
            endpoint = .url(wsURL)
        } else {
            endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: NWEndpoint.Port(rawValue: port)!)
        }
        self.connection = NWConnection(to: endpoint, using: E2ENetUtil.webSocketParameters())
    }

    init(accepted connection: NWConnection, id: String = UUID().uuidString) {
        self.id = id
        self.ioQueue = DispatchQueue(label: "e2e.ws.io.\(id)", qos: .userInteractive)
        self.videoQueue = DispatchQueue(label: "e2e.ws.vid.\(id)", qos: .userInteractive)
        self.callbackQueue = DispatchQueue(label: "e2e.ws.cb.\(id)", qos: .userInteractive)
        self.connection = connection
    }

    func setThrottle(bytesPerSec: Double) {
        stateLock.lock()
        _throttleBytesPerSec = max(0, bytesPerSec)
        throttleNextSendNs = DispatchTime.now().uptimeNanoseconds
        stateLock.unlock()
    }

    func setSimulatedReadDelay(ms: UInt32) {
        stateLock.lock()
        _simulatedReadDelayMs = ms
        stateLock.unlock()
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.stateLock.lock()
                self._isReady = true
                let queued = self.pendingCommands
                self.pendingCommands.removeAll()
                let waiters = self.readyWaiters
                self.readyWaiters.removeAll()
                self.stateLock.unlock()
                for w in waiters { w.sem.signal() }
                for cmd in queued {
                    self.sendBinaryNow(cmd, identifier: "cmd")
                }
                self.callbackQueue.async { self.onReady?() }
            case .failed, .cancelled:
                self.stateLock.lock()
                let wasClosed = self._isClosed
                self._isReady = false
                self._isClosed = true
                self.pendingCommands.removeAll()
                let waiters = self.readyWaiters
                self.readyWaiters.removeAll()
                self.stateLock.unlock()
                for w in waiters { w.sem.signal() }
                if !wasClosed {
                    self.callbackQueue.async { self.onClosed?() }
                }
            default:
                break
            }
        }
        connection.start(queue: ioQueue)
        receiveNext()
    }

    func waitUntilReady(timeout: TimeInterval = 5.0) -> Bool {
        let waiterID = UUID()
        let sem = DispatchSemaphore(value: 0)
        stateLock.lock()
        if _isReady {
            stateLock.unlock()
            return true
        }
        if _isClosed {
            stateLock.unlock()
            return false
        }
        readyWaiters.append(ReadyWaiter(id: waiterID, sem: sem))
        stateLock.unlock()

        _ = sem.wait(timeout: .now() + timeout)
        stateLock.lock()
        readyWaiters.removeAll { $0.id == waiterID }
        let readyNow = _isReady
        stateLock.unlock()
        return readyNow
    }

    func close() {
        stateLock.lock()
        _isReady = false
        _isClosed = true
        pendingCommands.removeAll()
        let waiters = readyWaiters
        readyWaiters.removeAll()
        stateLock.unlock()
        for w in waiters { w.sem.signal() }
        connection.cancel()
    }

    func sendCommand(_ msg: E2ECommandMessage) {
        guard let data = msg.encoded() else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let ready = self._isReady
            let closed = self._isClosed
            if !ready && !closed && self.pendingCommands.count < 64 {
                self.pendingCommands.append(data)
                self.stateLock.unlock()
                return
            }
            self.stateLock.unlock()
            guard ready && !closed else { return }
            self.sendBinaryNow(data, identifier: "cmd")
        }
    }

    func sendCommandAndClose(_ msg: E2ECommandMessage) {
        guard let data = msg.encoded() else {
            close()
            return
        }
        ioQueue.async {
            let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
            let ctx = NWConnection.ContentContext(identifier: "cmd-close", metadata: [meta])
            self.connection.send(content: data, contentContext: ctx, isComplete: true,
                                 completion: .contentProcessed { _ in
                self.ioQueue.asyncAfter(deadline: .now() + 0.05) {
                    self.close()
                }
            })
        }
    }

    func sendRawBinary(_ data: Data) {
        ioQueue.async { [weak self] in
            guard let self, self.isReady else { return }
            self.sendBinaryNow(data, identifier: "raw")
        }
    }

    /// Sends video (`FZFR` or `FZT2`) with H.264 reference-safe congestion isolation and off-ioQueue throttling.
    func sendVideo(_ data: Data, isKeyframe: Bool, bypassCongestionDrop: Bool = false) {
        videoQueue.async { [weak self] in
            guard let self else { return }
            self.applyThrottleIfNeeded(byteCount: data.count)

            self.ioQueue.async { [weak self] in
                guard let self, self.isReady else { return }
                if !bypassCongestionDrop {
                    if self.inFlightVideoFrames >= self.maxInFlightVideoFrames ||
                        self.inFlightVideoBytes >= self.maxInFlightVideoBytes {
                        self.droppedVideoCount += 1
                        if !isKeyframe {
                            self.awaitingKeyframe = true
                            self.callbackQueue.async { self.onCongestion?() }
                            return
                        }
                        // For keyframe under saturation, trigger congestion callback and drop/wait cleanly
                        self.callbackQueue.async { self.onCongestion?() }
                        return
                    }
                    if self.awaitingKeyframe && !isKeyframe {
                        self.droppedVideoCount += 1
                        return
                    }
                    if isKeyframe {
                        self.awaitingKeyframe = false
                    }
                }

                self.inFlightVideoFrames += 1
                self.inFlightVideoBytes += data.count
                self.sentVideoCount += 1
                self.sentBytesTotal += Int64(data.count)

                let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
                let ctx = NWConnection.ContentContext(identifier: "video", metadata: [meta])
                let byteLen = data.count
                self.connection.send(content: data, contentContext: ctx, isComplete: true,
                                     completion: .contentProcessed { [weak self] _ in
                    self?.ioQueue.async {
                        guard let self else { return }
                        self.inFlightVideoFrames = max(0, self.inFlightVideoFrames - 1)
                        self.inFlightVideoBytes = max(0, self.inFlightVideoBytes - byteLen)
                    }
                })
            }
        }
    }

    /// Sends `FZS2` audio on a non-HoL lane (bypasses video pacing queue, congestion window, and rate cap).
    func sendAudio(_ fzs2Data: Data) {
        ioQueue.async { [weak self] in
            guard let self, self.isReady else {
                self?.droppedAudioCount += 1
                return
            }
            self.sentAudioCount += 1
            self.sentBytesTotal += Int64(fzs2Data.count)
            self.sendBinaryNow(fzs2Data, identifier: "audio")
        }
    }

    private func applyThrottleIfNeeded(byteCount: Int) {
        stateLock.lock()
        let rate = _throttleBytesPerSec
        let closed = _isClosed
        let now = DispatchTime.now().uptimeNanoseconds
        guard rate > 0, !closed else {
            stateLock.unlock()
            return
        }
        let durationNs = UInt64((Double(byteCount) / rate) * 1_000_000_000.0)
        let scheduledStart = max(now, throttleNextSendNs)
        let waitNs = scheduledStart > now ? min(scheduledStart - now, 120_000_000) : 0
        throttleNextSendNs = scheduledStart + durationNs
        stateLock.unlock()

        if waitNs > 0 {
            usleep(useconds_t(waitNs / 1_000))
        }
    }

    private func sendBinaryNow(_ data: Data, identifier: String) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: identifier, metadata: [meta])
        connection.send(content: data, contentContext: ctx, isComplete: true,
                        completion: .contentProcessed { _ in })
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            let delayMs: UInt32 = {
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                return self._simulatedReadDelayMs
            }()
            if delayMs > 0 {
                usleep(delayMs * 1000)
            }

            if let data = content, !data.isEmpty {
                let arrivalNs = DispatchTime.now().uptimeNanoseconds
                if data.count >= 4 {
                    let prefix = Array(data.prefix(4))
                    if prefix == WireMagic.fzs2, let pkt = FZS2Packet.unpack(data) {
                        self.callbackQueue.async { self.onFZS2?(pkt, arrivalNs) }
                    } else if prefix == WireMagic.fzt2, let pkt = FZT2Packet.unpack(data) {
                        self.callbackQueue.async { self.onFZT2?(pkt) }
                    } else if prefix == WireMagic.fzfr {
                        self.callbackQueue.async { self.onFZFR?(data) }
                    } else if let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
                              (wsMeta.opcode == .binary || wsMeta.opcode == .text),
                              let cmd = E2ECommandMessage.decode(data) {
                        self.callbackQueue.async { self.onCommand?(cmd) }
                    } else {
                        self.callbackQueue.async { self.onRawBinary?(data) }
                    }
                } else {
                    self.callbackQueue.async { self.onRawBinary?(data) }
                }
            }
            if error == nil {
                self.receiveNext()
            } else {
                self.stateLock.lock()
                let wasClosed = self._isClosed
                self._isReady = false
                self._isClosed = true
                let waiters = self.readyWaiters
                self.readyWaiters.removeAll()
                self.stateLock.unlock()
                for w in waiters { w.sem.signal() }
                if !wasClosed {
                    self.callbackQueue.async { self.onClosed?() }
                }
            }
        }
    }
}

final class E2EWebSocketServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "e2e.ws.server", qos: .userInteractive)
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var onAcceptHandler: ((E2EWebSocketPeer) -> Void)?

    func start(preferredPort: UInt16? = nil, timeout: TimeInterval = 5.0, onAccept: @escaping (E2EWebSocketPeer) -> Void) -> UInt16? {
        self.onAcceptHandler = onAccept
        let nwPort: NWEndpoint.Port = preferredPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        guard let listener = try? NWListener(using: E2ENetUtil.webSocketParameters(), on: nwPort) else {
            return nil
        }
        self.listener = listener
        let sem = DispatchSemaphore(value: 0)
        var readyPort: UInt16?
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                readyPort = listener.port?.rawValue
                sem.signal()
            } else if case .failed = state {
                sem.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            let peer = E2EWebSocketPeer(accepted: conn)
            self?.onAcceptHandler?(peer)
            peer.start()
        }
        listener.start(queue: queue)
        _ = sem.wait(timeout: .now() + timeout)
        if let p = readyPort {
            self.port = p
        }
        return readyPort
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

// MARK: - UDP Multicast Socket Pair (Opaque-Box Darwin BSD Sockets)

final class E2EMulticastChannel: @unchecked Sendable {
    static let defaultGroup = "239.255.42.99"

    private static func resolveInterfaceAddr() -> in_addr_t {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return inet_addr("127.0.0.1") }
        defer { freeifaddrs(ifaddr) }
        var fallbackEn: in_addr_t = INADDR_ANY
        var loopbackAddr: in_addr_t = inet_addr("127.0.0.1")
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING | IFF_MULTICAST)) == (IFF_UP | IFF_RUNNING | IFF_MULTICAST),
                  let sa = ptr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            let sinAddr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if sinAddr == INADDR_ANY || sinAddr == INADDR_NONE { continue }
            if (flags & IFF_LOOPBACK) != 0 {
                loopbackAddr = sinAddr
                continue
            }
            let hostOrder = UInt32(bigEndian: sinAddr)
            if (hostOrder & 0xFFFF_0000) == 0xA9FE_0000 { continue } // skip APIPA
            if name == "en0" { return sinAddr }
            if name.hasPrefix("en") && fallbackEn == INADDR_ANY { fallbackEn = sinAddr }
        }
        return fallbackEn != INADDR_ANY ? fallbackEn : loopbackAddr
    }

    static func makeSender(ttl: UInt8 = 1, useLoopback: Bool = true) -> (fd: Int32, ifaceAddr: in_addr_t)? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var ttlVal = ttl
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttlVal, socklen_t(MemoryLayout<UInt8>.size))
        var loop: UInt8 = 1
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
        var buf: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        var iface = useLoopback ? inet_addr("127.0.0.1") : resolveInterfaceAddr()
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &iface, socklen_t(MemoryLayout<UInt32>.size))
        return (fd, iface)
    }

    static func makeReceiver(group: String = defaultGroup, port: UInt16, ifaceAddr: in_addr_t) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var buf: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            return nil
        }

        var mreq = ip_mreq()
        mreq.imr_multiaddr.s_addr = inet_addr(group)
        mreq.imr_interface.s_addr = ifaceAddr
        if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) != 0 {
            mreq.imr_interface.s_addr = INADDR_ANY
            if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) != 0 {
                close(fd)
                return nil
            }
        }
        return fd
    }

    static func send(_ data: Data, fd: Int32, group: String = defaultGroup, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(group)
        let sent = data.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, raw.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == data.count
    }

    static func receive(fd: Int32, maxBytes: Int = 65536) -> Data? {
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        let n = Darwin.recv(fd, &buffer, buffer.count, 0)
        guard n > 0 else { return nil }
        return Data(buffer[0..<n])
    }
}
