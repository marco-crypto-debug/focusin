import Foundation
import Darwin
import SystemConfiguration

/// UDP 組播傳輸層
/// - 教師端：以單一組播流發送畫面與音訊（AP 複製給所有訂閱的學生機，頻寬與學生數無關）
/// - 內建透明 MTU 分片與重組（`FZMC`，每片 ≤ 1372B），徹底解決 macOS `maxdgram=9216`（`EMSGSIZE`）
///   與 Wi-Fi IP 分片丟包導致關鍵幀無法送達的問題
/// - 學生端：加入組播組接收並自動重組完整幀
final class MulticastTransport: @unchecked Sendable {
    /// 組播組位址（預設 `239.255.42.99`，支援透過 UserDefaults `focusin.multicast.group` 自訂以避免相鄰教室碰撞）
    static var group: String {
        if let custom = UserDefaults.standard.string(forKey: "focusin.multicast.group")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty, inet_addr(custom) != INADDR_NONE {
            return custom
        }
        return "239.255.42.99"
    }
    /// 畫面組播埠（H.264 幀）
    static let videoPort: UInt16 = 7100
    /// 測試組播埠（AP 吞吐探測）
    static let probePort: UInt16 = 7000
    /// 探測包魔數：FZMP（FocusIn Multicast Probe）
    static let probeMagic: [UInt8] = [0x46, 0x5A, 0x4D, 0x50]
    /// 畫面幀魔數：FZHV（FocusIn H.264 Video）
    static let videoMagic: [UInt8] = [0x46, 0x5A, 0x48, 0x56]
    /// MTU 分片魔數：FZMC（FocusIn Multicast Chunk）
    static let chunkMagic: [UInt8] = [0x46, 0x5A, 0x4D, 0x43]
    /// XOR 前向糾錯（FEC）同位檢查魔數：FZFE（每 8 片資料產生 1 片 XOR 冗餘，單片丟包零重傳瞬時自愈）
    static let fecMagic: [UInt8] = [0x46, 0x5A, 0x46, 0x45]
    /// 分片標頭長度：magic(4) + msgID(4) + chunkIdx(2) + chunkCount(2) = 12B
    static let chunkHeaderSize = 12
    /// FEC 同位封包標頭長度：magic(4) + msgID(4) + groupStart(2) + groupLen(2) + chunkCount(2) + xorPayloadLen(2) = 16B
    static let fecHeaderSize = 16
    /// 每組 FEC 涵蓋的資料分片數（8 片配 1 片 XOR 冗餘 = 12.5% 開銷，抗高達 12.5% 隨機掉包）
    static let fecGroupSize = 8
    /// 單片淨荷上限（1360 + 16 = 1376B，嚴格低於 1472B Ethernet IPv4 UDP MTU 杜絕 IP 分片）
    static let maxChunkPayload = 1360
    /// 免分片直通門檻（嚴格 ≤ 1472B Ethernet IPv4 UDP MTU，杜絕 IP 分片）
    static let directSendLimit = 1472

    // MARK: - Socket 工具

    private static func configureSocketBuffer(_ fd: Int32, option: Int32, preferredSizes: [Int]) {
        for size in preferredSizes {
            // 以 Int 接收候選大小、在此轉為 Int32，避免不同 Swift 版本對
            // `[Int32]` 陣列字面值中 `2 * 1024 * 1024` 的型別推斷差異（CI 曾因此編譯失敗）。
            var val = Int32(clamping: size)
            if setsockopt(fd, SOL_SOCKET, option, &val, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                return
            }
        }
    }

    struct LANInterfaceCandidate {
        let name: String
        let addr: in_addr_t
        let isWiredEthernet: Bool
        let isPrimary: Bool
        let linkActive: Bool
    }

    static func selectBestLANInterfaceAddr(from candidates: [LANInterfaceCandidate]) -> in_addr_t {
        let validCandidates = candidates.filter {
            $0.addr != INADDR_ANY &&
            $0.addr != INADDR_NONE &&
            (UInt32(bigEndian: $0.addr) & 0xFFFF_0000) != 0xA9FE_0000
        }
        // Active (linkActive == true) tiers strictly outrank all inactive fallback tiers
        if let wiredPrimary = validCandidates.first(where: { $0.isWiredEthernet && $0.linkActive && $0.isPrimary && $0.name.hasPrefix("en") }) {
            return wiredPrimary.addr
        }
        if let wiredActive = validCandidates.first(where: { $0.isWiredEthernet && $0.linkActive && $0.name.hasPrefix("en") }) {
            return wiredActive.addr
        }
        if let primaryActive = validCandidates.first(where: { $0.linkActive && $0.isPrimary && $0.name.hasPrefix("en") }) {
            return primaryActive.addr
        }
        if let en0Active = validCandidates.first(where: { $0.linkActive && $0.name == "en0" }) {
            return en0Active.addr
        }
        if let anyActiveEn = validCandidates.first(where: { $0.linkActive && $0.name.hasPrefix("en") }) {
            return anyActiveEn.addr
        }
        // Inactive fallback tiers (only if NO active en* candidate exists)
        if let wiredFallback = validCandidates.first(where: { $0.isWiredEthernet && $0.name.hasPrefix("en") }) {
            return wiredFallback.addr
        }
        if let primaryFallback = validCandidates.first(where: { $0.isPrimary && $0.name.hasPrefix("en") }) {
            return primaryFallback.addr
        }
        if let en0Fallback = validCandidates.first(where: { $0.name == "en0" }) {
            return en0Fallback.addr
        }
        if let anyEnFallback = validCandidates.first(where: { $0.name.hasPrefix("en") }) {
            return anyEnFallback.addr
        }
        return INADDR_ANY
    }

    /// 自動偵測目前在線的實體區網介面 IPv4（優先在線有線乙太網路 `en*`，其次預設路由介面 / `en0`，避開 VPN `utun*` 搶佔組播路由）。
    static func resolveLANInterfaceAddr(explicitIP: String?) -> in_addr_t {
        if let explicitIP, !explicitIP.isEmpty {
            let parsed = inet_addr(explicitIP)
            if parsed != INADDR_NONE {
                return parsed
            }
        }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return INADDR_ANY }
        defer { freeifaddrs(ifaddr) }

        var interfaceTypes: [String: String] = [:]
        if let scInterfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for iface in scInterfaces {
                if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
                   let type = SCNetworkInterfaceGetInterfaceType(iface) as String? {
                    interfaceTypes[bsd] = type
                }
            }
        }

        let store = SCDynamicStoreCreate(nil, "focusin.multicast.iface" as CFString, nil, nil)
        let globalIPv4 = store.flatMap {
            SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        }
        let primaryInterface = globalIPv4?["PrimaryInterface"] as? String

        var candidates: [LANInterfaceCandidate] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING | IFF_MULTICAST)) == (IFF_UP | IFF_RUNNING | IFF_MULTICAST),
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = ptr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let sinAddr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if sinAddr == INADDR_ANY || sinAddr == INADDR_NONE { continue }
            // 過濾 169.254.x.x APIPA 鏈路本地位址，避免無效介面搶佔組播路由
            let hostOrder = UInt32(bigEndian: sinAddr)
            if (hostOrder & 0xFFFF_0000) == 0xA9FE_0000 { continue }

            let ifaceType = interfaceTypes[name]
            let isWiredEthernet = (ifaceType == (kSCNetworkInterfaceTypeEthernet as String))
            var linkActive = true
            if let store,
               let linkDict = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/Link" as CFString) as? [String: Any],
               let active = linkDict["Active"] as? Bool {
                linkActive = active
            }
            candidates.append(LANInterfaceCandidate(
                name: name,
                addr: sinAddr,
                isWiredEthernet: isWiredEthernet,
                isPrimary: name == primaryInterface,
                linkActive: linkActive
            ))
        }
        return selectBestLANInterfaceAddr(from: candidates)
    }

    /// 建立組播發送 socket。
    static func makeSender(ifaceIP: String?, ttl: UInt8 = 1) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var ttlVal = ttl
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttlVal, socklen_t(MemoryLayout<UInt8>.size))
        var loop: UInt8 = 1
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
        configureSocketBuffer(fd, option: SO_SNDBUF, preferredSizes: [2 * 1024 * 1024, 1024 * 1024, 512 * 1024])

        var ifaceAddr = resolveLANInterfaceAddr(explicitIP: ifaceIP)
        if ifaceAddr != INADDR_ANY {
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ifaceAddr, socklen_t(MemoryLayout<UInt32>.size))
            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = 0
            bindAddr.sin_addr.s_addr = ifaceAddr
            _ = withUnsafePointer(to: &bindAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return fd
    }

    /// 建立組播接收 socket（加入組播組）。
    static func makeReceiver(group: String = MulticastTransport.group,
                             port: UInt16,
                             ifaceIP: String?) -> Int32? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        configureSocketBuffer(fd, option: SO_RCVBUF, preferredSizes: [4 * 1024 * 1024, 2 * 1024 * 1024, 768 * 1024])

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            return nil
        }

        var mreq = ip_mreq()
        mreq.imr_multiaddr.s_addr = inet_addr(group)
        mreq.imr_interface.s_addr = resolveLANInterfaceAddr(explicitIP: ifaceIP)
        let joinResult = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq,
                                    socklen_t(MemoryLayout<ip_mreq>.size))
        guard joinResult == 0 else {
            DiagLog.log("組播加入群組失敗 (\(group):\(port)): errno=\(errno)")
            close(fd)
            return nil
        }
        return fd
    }

    // MARK: - 發送端

    private var sendFD: Int32 = -1
    private var sendAddr = sockaddr_in()
    private var nextMessageID: UInt32 = 1
    private var sendGeneration: UInt64 = 0
    private var pendingSendCount = 0
    private let maxPendingVideoSends = 4
    private let maxPendingTotalSends = 16
    private let sendLock = NSLock()
    private let sendQueue = DispatchQueue(label: "focusin.multicast.send", qos: .userInteractive)

    /// 建立發送端（教師端畫面 / 音訊 / 探測）。
    func startSender(port: UInt16, group: String = MulticastTransport.group, ifaceIP: String?) {
        stop()
        sendLock.lock()
        // 每次新廣播隨機化起始 messageID，避免與學生端殘留分片桶發生跨場次 ID 碰撞
        sendGeneration &+= 1
        pendingSendCount = 0
        nextMessageID = UInt32.random(in: 1...UInt32.max)
        sendFD = MulticastTransport.makeSender(ifaceIP: ifaceIP) ?? -1
        if sendFD < 0 {
            DiagLog.log("組播發送端建立失敗（埠 \(port)）")
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(group)
        sendAddr = addr
        sendLock.unlock()
    }

    /// 發送一筆數據到組播組：非阻塞卸載至專屬 `sendQueue` 執行分片與微節流，絕不阻塞 VideoToolbox 編碼回呼執行緒。
    /// 所有 `FZHV` 視訊幀統一封裝 `FZMC` 序號（≤1360B 為 `chunkCount == 1`），杜絕小 P 幀與分片 P 幀亂序反轉；
    /// `FZS2` 音訊與 `FZMP` 探測封包（≤1472B）維持直發零額外標頭。
    func send(_ data: Data) {
        guard !data.isEmpty else { return }
        let isFZHV = data.count >= 5 && data.prefix(4).elementsEqual(Self.videoMagic)
        let isFZT2 = data.count >= PeerConnection.tier2HeaderSize + 5 && data.prefix(4).elementsEqual(PeerConnection.tier2Magic)
        let isVideo = isFZHV || isFZT2
        let isKeyframe: Bool
        if isFZHV {
            isKeyframe = (data[data.startIndex + 4] == 1)
        } else if isFZT2 {
            isKeyframe = (data[data.startIndex + PeerConnection.tier2HeaderSize + 4] == 1)
        } else {
            isKeyframe = false
        }

        sendLock.lock()
        guard sendFD >= 0 else {
            sendLock.unlock()
            return
        }
        if isVideo && !isKeyframe && pendingSendCount >= maxPendingVideoSends {
            sendLock.unlock()
            return
        }
        if pendingSendCount >= maxPendingTotalSends {
            sendLock.unlock()
            return
        }
        pendingSendCount += 1
        let gen = sendGeneration
        sendLock.unlock()

        sendQueue.async { [weak self] in
            self?.performSend(data, generation: gen)
        }
    }

    private func performSend(_ data: Data, generation gen: UInt64) {
        sendLock.lock()
        pendingSendCount = max(0, pendingSendCount - 1)
        guard gen == sendGeneration, sendFD >= 0 else {
            sendLock.unlock()
            return
        }
        let sock = sendFD
        var addr = sendAddr
        let isVideo = data.prefix(4).elementsEqual(Self.videoMagic) ||
            data.prefix(4).elementsEqual(PeerConnection.tier2Magic)
        let isAlreadyChunked = data.prefix(4).elementsEqual(Self.chunkMagic) ||
            data.prefix(4).elementsEqual(Self.fecMagic)
        let needsChunkWrap = !isAlreadyChunked && (isVideo || data.count > Self.directSendLimit)
        let msgID: UInt32
        if needsChunkWrap {
            msgID = nextMessageID
            nextMessageID &+= 1
        } else {
            msgID = 0
        }
        sendLock.unlock()

        if !needsChunkWrap {
            sendRawDatagram(sock: sock, addr: &addr, data: data)
            return
        }

        let totalBytes = data.count
        let chunkCount = (totalBytes + Self.maxChunkPayload - 1) / Self.maxChunkPayload
        guard chunkCount > 0, chunkCount <= Int(UInt16.max) else { return }

        let countBE = UInt16(chunkCount).bigEndian
        let msgIDBE = msgID.bigEndian
        let shouldPace = chunkCount > 16
        let enableFEC = chunkCount >= 2

        data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var packetBuf = [UInt8](repeating: 0, count: Self.chunkHeaderSize + Self.maxChunkPayload)
            packetBuf[0] = Self.chunkMagic[0]
            packetBuf[1] = Self.chunkMagic[1]
            packetBuf[2] = Self.chunkMagic[2]
            packetBuf[3] = Self.chunkMagic[3]
            withUnsafeBytes(of: msgIDBE) {
                packetBuf[4] = $0[0]; packetBuf[5] = $0[1]; packetBuf[6] = $0[2]; packetBuf[7] = $0[3]
            }
            withUnsafeBytes(of: countBE) {
                packetBuf[10] = $0[0]; packetBuf[11] = $0[1]
            }

            var fecBuf = [UInt8](repeating: 0, count: Self.fecHeaderSize + Self.maxChunkPayload)
            fecBuf[0] = Self.fecMagic[0]
            fecBuf[1] = Self.fecMagic[1]
            fecBuf[2] = Self.fecMagic[2]
            fecBuf[3] = Self.fecMagic[3]
            withUnsafeBytes(of: msgIDBE) {
                fecBuf[4] = $0[0]; fecBuf[5] = $0[1]; fecBuf[6] = $0[2]; fecBuf[7] = $0[3]
            }
            withUnsafeBytes(of: countBE) {
                fecBuf[12] = $0[0]; fecBuf[13] = $0[1]
            }

            var groupStart = 0
            var groupCount = 0
            var xorPayloadLen: UInt16 = 0
            var maxGroupLen = 0

            for idx in 0..<chunkCount {
                if groupCount == 0 {
                    groupStart = idx
                    xorPayloadLen = 0
                    maxGroupLen = 0
                    if enableFEC {
                        fecBuf.withUnsafeMutableBufferPointer { dst in
                            if let base = dst.baseAddress {
                                memset(base + Self.fecHeaderSize, 0, Self.maxChunkPayload)
                            }
                        }
                    }
                }

                let idxBE = UInt16(idx).bigEndian
                withUnsafeBytes(of: idxBE) {
                    packetBuf[8] = $0[0]; packetBuf[9] = $0[1]
                }
                let start = idx * Self.maxChunkPayload
                let len = min(Self.maxChunkPayload, totalBytes - start)
                packetBuf.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    memcpy(dstBase + Self.chunkHeaderSize, basePtr + start, len)
                    withUnsafePointer(to: &addr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                            _ = sendto(sock, dstBase, Self.chunkHeaderSize + len, 0,
                                       sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }

                if enableFEC {
                    xorPayloadLen ^= UInt16(len)
                    if len > maxGroupLen { maxGroupLen = len }
                    for b in 0..<len {
                        fecBuf[Self.fecHeaderSize + b] ^= basePtr[start + b]
                    }
                    groupCount += 1

                    let isGroupComplete = (groupCount == Self.fecGroupSize) || (idx == chunkCount - 1)
                    if isGroupComplete && groupCount >= 2 {
                        let gsBE = UInt16(groupStart).bigEndian
                        let glBE = UInt16(groupCount).bigEndian
                        let xlBE = xorPayloadLen.bigEndian
                        withUnsafeBytes(of: gsBE) { fecBuf[8] = $0[0]; fecBuf[9] = $0[1] }
                        withUnsafeBytes(of: glBE) { fecBuf[10] = $0[0]; fecBuf[11] = $0[1] }
                        withUnsafeBytes(of: xlBE) { fecBuf[14] = $0[0]; fecBuf[15] = $0[1] }
                        fecBuf.withUnsafeMutableBufferPointer { dst in
                            guard let dstBase = dst.baseAddress else { return }
                            withUnsafePointer(to: &addr) { ptr in
                                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                                    _ = sendto(sock, dstBase, Self.fecHeaderSize + maxGroupLen, 0,
                                               sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                                }
                            }
                        }
                        groupCount = 0
                    }
                }

                // 大型關鍵幀微節流（僅在 sendQueue 執行，不阻塞 VideoToolbox 編碼回呼）：每 8 片讓出 40µs
                if shouldPace && idx > 0 && (idx % 8 == 0) {
                    usleep(40)
                }
            }
        }
    }

    private func sendRawDatagram(sock: Int32, addr: inout sockaddr_in, data: Data) {
        data.withUnsafeBytes { raw in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    let sent = sendto(sock, raw.baseAddress, raw.count, 0,
                                      sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    if sent < 0 {
                        DiagLog.log("組播發送失敗: errno=\(errno) size=\(raw.count)")
                    }
                }
            }
        }
    }

    // MARK: - 接收端與分片重組器

    private final class ChunkReassembler {
        private struct FECParityBlock {
            let groupStart: Int
            let groupLen: Int
            let xorPayloadLen: UInt16
            let parityPayload: Data
        }

        private struct AssemblyBucket {
            let messageID: UInt32
            let chunkCount: Int
            var chunks: [Data?]
            var parityBlocks: [FECParityBlock]
            var receivedChunks: Int
            var totalBytes: Int
        }

        private var buckets: [AssemblyBucket] = []
        private var lastDeliveredMessageID: UInt32?
        private let maxBuckets = 10

        func reset() {
            buckets.removeAll()
            lastDeliveredMessageID = nil
        }

        private func isOlder(_ candidate: UInt32, than reference: UInt32) -> Bool {
            let delta = reference &- candidate
            return delta > 0 && delta < 4096
        }

        private func getOrCreateBucket(msgID: UInt32, chunkCount: Int) -> Int? {
            if let existing = buckets.firstIndex(where: { $0.messageID == msgID }) {
                return buckets[existing].chunkCount == chunkCount ? existing : nil
            }
            if buckets.count >= maxBuckets {
                buckets.removeFirst()
            }
            buckets.append(AssemblyBucket(
                messageID: msgID,
                chunkCount: chunkCount,
                chunks: [Data?](repeating: nil, count: chunkCount),
                parityBlocks: [],
                receivedChunks: 0,
                totalBytes: 0
            ))
            return buckets.count - 1
        }

        private func attemptFECRecovery(bucketIdx: Int) {
            var recoveredAny = true
            while recoveredAny {
                recoveredAny = false
                let count = buckets[bucketIdx].chunkCount
                for p in buckets[bucketIdx].parityBlocks {
                    let endIdx = min(p.groupStart + p.groupLen, count)
                    guard p.groupStart >= 0, endIdx > p.groupStart else { continue }
                    var missingIdx: Int? = nil
                    var missingCount = 0
                    var presentXorLen: UInt16 = 0
                    for i in p.groupStart..<endIdx {
                        if let part = buckets[bucketIdx].chunks[i] {
                            presentXorLen ^= UInt16(part.count)
                        } else {
                            missingIdx = i
                            missingCount += 1
                        }
                    }
                    guard missingCount == 1, let targetIdx = missingIdx else { continue }
                    let recoveredLen = Int(p.xorPayloadLen ^ presentXorLen)
                    guard recoveredLen > 0, recoveredLen <= p.parityPayload.count else { continue }

                    var recovered = [UInt8](repeating: 0, count: recoveredLen)
                    p.parityPayload.withUnsafeBytes { pRaw in
                        guard let pBase = pRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for b in 0..<recoveredLen {
                            recovered[b] = pBase[b]
                        }
                    }
                    for i in p.groupStart..<endIdx where i != targetIdx {
                        guard let part = buckets[bucketIdx].chunks[i] else { continue }
                        let copyLen = min(part.count, recoveredLen)
                        part.withUnsafeBytes { cRaw in
                            guard let cBase = cRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                            for b in 0..<copyLen {
                                recovered[b] ^= cBase[b]
                            }
                        }
                    }
                    buckets[bucketIdx].chunks[targetIdx] = Data(recovered)
                    buckets[bucketIdx].receivedChunks += 1
                    buckets[bucketIdx].totalBytes += recoveredLen
                    recoveredAny = true
                }
            }
        }

        private func finalizeIfComplete(bucketIdx: Int) -> Data? {
            guard buckets[bucketIdx].receivedChunks == buckets[bucketIdx].chunkCount else {
                return nil
            }
            let completed = buckets.remove(at: bucketIdx)
            var assembled = Data(capacity: completed.totalBytes)
            for part in completed.chunks {
                if let part { assembled.append(part) }
            }
            lastDeliveredMessageID = completed.messageID
            buckets.removeAll { isOlder($0.messageID, than: completed.messageID) }
            return assembled
        }

        func ingest(_ datagram: Data) -> Data? {
            if datagram.count > MulticastTransport.fecHeaderSize,
               datagram.prefix(4).elementsEqual(MulticastTransport.fecMagic) {
                let msgID: UInt32 = datagram.withUnsafeBytes { raw in
                    UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                }
                let groupStart: Int = datagram.withUnsafeBytes { raw in
                    Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self)))
                }
                let groupLen: Int = datagram.withUnsafeBytes { raw in
                    Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 10, as: UInt16.self)))
                }
                let chunkCount: Int = datagram.withUnsafeBytes { raw in
                    Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 12, as: UInt16.self)))
                }
                let xorPayloadLen: UInt16 = datagram.withUnsafeBytes { raw in
                    UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
                }
                guard chunkCount > 1, chunkCount <= 4096, groupLen >= 2,
                      groupStart >= 0, groupStart + groupLen <= chunkCount else {
                    return nil
                }
                if let last = lastDeliveredMessageID, msgID == last || isOlder(msgID, than: last) {
                    return nil
                }
                guard let bucketIdx = getOrCreateBucket(msgID: msgID, chunkCount: chunkCount) else {
                    return nil
                }
                let parityPayload = datagram.subdata(in: (datagram.startIndex + MulticastTransport.fecHeaderSize)..<datagram.endIndex)
                if !buckets[bucketIdx].parityBlocks.contains(where: { $0.groupStart == groupStart && $0.groupLen == groupLen }) {
                    buckets[bucketIdx].parityBlocks.append(FECParityBlock(
                        groupStart: groupStart,
                        groupLen: groupLen,
                        xorPayloadLen: xorPayloadLen,
                        parityPayload: parityPayload
                    ))
                }
                attemptFECRecovery(bucketIdx: bucketIdx)
                return finalizeIfComplete(bucketIdx: bucketIdx)
            }

            guard datagram.count > MulticastTransport.chunkHeaderSize,
                  datagram.prefix(4).elementsEqual(MulticastTransport.chunkMagic) else {
                return datagram
            }

            let msgID: UInt32 = datagram.withUnsafeBytes { raw in
                UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            }
            let chunkIdx: Int = datagram.withUnsafeBytes { raw in
                Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self)))
            }
            let chunkCount: Int = datagram.withUnsafeBytes { raw in
                Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 10, as: UInt16.self)))
            }

            guard chunkCount > 0, chunkCount <= 4096, chunkIdx >= 0, chunkIdx < chunkCount else {
                return nil
            }

            if let last = lastDeliveredMessageID, msgID == last || isOlder(msgID, than: last) {
                return nil
            }

            let payload = datagram.subdata(in: (datagram.startIndex + MulticastTransport.chunkHeaderSize)..<datagram.endIndex)
            if chunkCount == 1 {
                lastDeliveredMessageID = msgID
                buckets.removeAll { $0.messageID == msgID || isOlder($0.messageID, than: msgID) }
                return payload
            }

            guard let bucketIdx = getOrCreateBucket(msgID: msgID, chunkCount: chunkCount) else {
                return nil
            }

            if buckets[bucketIdx].chunks[chunkIdx] == nil {
                buckets[bucketIdx].chunks[chunkIdx] = payload
                buckets[bucketIdx].receivedChunks += 1
                buckets[bucketIdx].totalBytes += payload.count
            }

            if !buckets[bucketIdx].parityBlocks.isEmpty {
                attemptFECRecovery(bucketIdx: bucketIdx)
            }
            return finalizeIfComplete(bucketIdx: bucketIdx)
        }
    }

    private final class WeakTransportBox {
        weak var value: MulticastTransport?
        init(_ value: MulticastTransport) {
            self.value = value
        }
    }

    private final class ReceiverContext: @unchecked Sendable {
        let generation: UInt64
        let fd: Int32
        let wakeReadFD: Int32
        let doneGroup = DispatchGroup()
        private let fdLock = NSLock()
        private var fdClosed = false
        var thread: Thread?

        init(generation: UInt64, fd: Int32, wakeReadFD: Int32) {
            self.generation = generation
            self.fd = fd
            self.wakeReadFD = wakeReadFD
            self.doneGroup.enter()
        }

        func shutdownIfOpen() {
            fdLock.lock()
            if !fdClosed {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
            }
            fdLock.unlock()
        }

        func closeAndLeave() {
            fdLock.lock()
            if !fdClosed {
                Darwin.close(fd)
                Darwin.close(wakeReadFD)
                fdClosed = true
            }
            fdLock.unlock()
            doneGroup.leave()
        }
    }

    private let lifecycleLock = NSLock()
    private let recvLock = NSLock()
    private var recvGeneration: UInt64 = 0
    private var recvContext: ReceiverContext?
    private var recvWakeWriteFD: Int32 = -1
    private var recvRunning = false
    private var onData: ((Data) -> Void)?

    /// 啟動接收迴圈（學生端接收畫面 / 音訊 / 探測統計）。
    func startReceiver(port: UInt16, ifaceIP: String?, onData: @escaping (Data) -> Void) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        stop()
        guard let fd = MulticastTransport.makeReceiver(port: port, ifaceIP: ifaceIP) else {
            DiagLog.log("組播接收啟動失敗（埠 \(port)）")
            return
        }
        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            Darwin.close(fd)
            return
        }
        _ = fcntl(pipeFDs[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(pipeFDs[1], F_SETFL, O_NONBLOCK)
        _ = fcntl(pipeFDs[1], F_SETNOSIGPIPE, 1)

        let box = WeakTransportBox(self)

        recvLock.lock()
        recvGeneration &+= 1
        let ctx = ReceiverContext(generation: recvGeneration, fd: fd, wakeReadFD: pipeFDs[0])
        recvContext = ctx
        recvWakeWriteFD = pipeFDs[1]
        self.onData = onData
        recvRunning = true
        let thread = Thread {
            Self.receiveLoop(box: box, ctx: ctx)
        }
        thread.name = "FocusIn.Multicast.\(port)"
        thread.qualityOfService = .userInteractive
        ctx.thread = thread
        recvLock.unlock()
        thread.start()
    }

    private static func receiveLoop(box: WeakTransportBox, ctx: ReceiverContext) {
        defer {
            ctx.closeAndLeave()
        }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let reassembler = ChunkReassembler()
        var pfds = [
            pollfd(fd: ctx.fd, events: Int16(POLLIN), revents: 0),
            pollfd(fd: ctx.wakeReadFD, events: Int16(POLLIN), revents: 0)
        ]
        while true {
            guard let owner = box.value else { break }
            owner.recvLock.lock()
            let stillActive = owner.recvRunning && owner.recvGeneration == ctx.generation
            owner.recvLock.unlock()
            guard stillActive else { break }

            pfds[0].revents = 0
            pfds[1].revents = 0
            let pr = Darwin.poll(&pfds, 2, -1)
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }
            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recv(ctx.fd, &buffer, buffer.count, 0)
                if n > 0 {
                    let datagram = Data(bytes: buffer, count: n)
                    if let completePayload = reassembler.ingest(datagram),
                       let owner = box.value {
                        owner.recvLock.lock()
                        let cb = (owner.recvRunning && owner.recvGeneration == ctx.generation) ? owner.onData : nil
                        owner.recvLock.unlock()
                        cb?(completePayload)
                    }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    /// 停止所有收發。
    func stop() {
        recvLock.lock()
        recvRunning = false
        onData = nil
        let ctx = recvContext
        recvContext = nil
        let wakeWrite = recvWakeWriteFD
        recvWakeWriteFD = -1
        recvLock.unlock()

        ctx?.shutdownIfOpen()
        if wakeWrite >= 0 {
            Darwin.close(wakeWrite)
        }
        if let ctx, Thread.current !== ctx.thread {
            _ = ctx.doneGroup.wait(timeout: .now() + .milliseconds(300))
        }

        sendLock.lock()
        sendGeneration &+= 1
        pendingSendCount = 0
        let sendFDToClose = sendFD
        sendFD = -1
        sendLock.unlock()
        if sendFDToClose >= 0 {
            sendQueue.async {
                Darwin.close(sendFDToClose)
            }
        }
    }

    deinit { stop() }
}

// MARK: - H.264 幀封裝（組播與單播共用畫面封包）

extension MulticastTransport {
    /// 封裝 H.264 幀：magic FZHV(4) + key(1) + spsLen(2) + ppsLen(2) + sps + pps + avcc
    static func packH264Frame(_ annexB: Data, key: Bool, sps: Data?, pps: Data?) -> Data {
        let spsLen = UInt16(sps?.count ?? 0)
        let ppsLen = UInt16(pps?.count ?? 0)
        var out = Data(capacity: 9 + Int(spsLen) + Int(ppsLen) + annexB.count)
        out.append(contentsOf: MulticastTransport.videoMagic)
        out.append(key ? 1 : 0)
        withUnsafeBytes(of: spsLen.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: ppsLen.bigEndian) { out.append(contentsOf: $0) }
        if let sps { out.append(sps) }
        if let pps { out.append(pps) }
        out.append(annexB)
        return out
    }

    /// 從 Annex-B 數據中掃描提取 SPS(type 7)/PPS(type 8) NAL。
    static func extractParameterSets(fromAnnexB data: Data) -> (sps: Data?, pps: Data?) {
        var sps: Data?
        var pps: Data?
        data.withUnsafeBytes { raw in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var i = 0
            while i + 4 <= count {
                let is4 = bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1
                let is3 = !is4 && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1
                if is4 || is3 {
                    let headerIdx = i + (is4 ? 4 : 3)
                    guard headerIdx < count else { break }
                    let nalType = bytes[headerIdx] & 0x1F
                    var end = headerIdx
                    while end < count {
                        if end + 3 < count &&
                            bytes[end] == 0 && bytes[end + 1] == 0 && bytes[end + 2] == 0 && bytes[end + 3] == 1 {
                            break
                        }
                        if end + 2 < count &&
                            bytes[end] == 0 && bytes[end + 1] == 0 && bytes[end + 2] == 1 {
                            break
                        }
                        end += 1
                    }
                    let nal = Data(bytes: bytes + headerIdx, count: end - headerIdx)
                    if nalType == 7 && sps == nil { sps = nal }
                    else if nalType == 8 && pps == nil { pps = nal }
                    if sps != nil && pps != nil { break }
                    i = (end > i) ? end : i + 1
                } else {
                    i += 1
                }
            }
        }
        return (sps, pps)
    }

    /// 從 AVCC（4 位元組大端長度前綴）數據中掃描提取 SPS(type 7)/PPS(type 8) NAL。
    static func extractParameterSetsFromAVCC(_ data: Data) -> (sps: Data?, pps: Data?) {
        var sps: Data?
        var pps: Data?
        data.withUnsafeBytes { raw in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var offset = 0
            while offset + 4 < count {
                let nalLen = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard nalLen > 0, offset + 4 + nalLen <= count else { break }
                let nalType = bytes[offset + 4] & 0x1F
                if nalType == 7 && sps == nil {
                    sps = Data(bytes: bytes + offset + 4, count: nalLen)
                } else if nalType == 8 && pps == nil {
                    pps = Data(bytes: bytes + offset + 4, count: nalLen)
                }
                if sps != nil && pps != nil { break }
                offset += 4 + nalLen
            }
        }
        return (sps, pps)
    }

    /// 判斷某 NAL 是否為 SPS(type 7) / PPS(type 8)。
    static func isParameterSetNAL(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let t = data[data.startIndex] & 0x1F
        return t == 7 || t == 8
    }

    /// 解析 H.264 幀（學生端）。
    static func unpackH264Frame(_ data: Data) -> (annexB: Data, key: Bool, sps: Data?, pps: Data?)? {
        guard data.count > 9, data.prefix(4).elementsEqual(MulticastTransport.videoMagic) else { return nil }
        let key = data[data.startIndex + 4] == 1
        let (spsLen, ppsLen): (Int, Int) = data.withUnsafeBytes { raw in
            let s = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 5, as: UInt16.self))
            let p = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 7, as: UInt16.self))
            return (Int(s), Int(p))
        }
        var offset = data.startIndex + 9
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
        guard offset < data.endIndex else { return nil }
        return (data.subdata(in: offset..<data.endIndex), key, sps, pps)
    }
}

// MARK: - 組播探測（AP 吞吐測試）

final class MulticastProbeStats {
    static let headerSize = 18
    static let maxUDPPayload = 1472
    static let defaultPayloadSize = maxUDPPayload - headerSize

    private let lock = NSLock()
    private(set) var totalPackets = 0
    private(set) var totalBytes = 0
    private var lastSeq: UInt32?
    private var gaps: UInt32 = 0
    private var windowStart = Date()
    private var windowPackets = 0
    private var windowBytes = 0

    func resetForProbe() {
        lock.lock()
        defer { lock.unlock() }
        totalPackets = 0
        totalBytes = 0
        lastSeq = nil
        gaps = 0
        windowStart = Date()
        windowPackets = 0
        windowBytes = 0
    }

    static func makeProbePacket(seq: UInt32, stage: UInt16, payloadSize: Int) -> Data {
        var data = Data(capacity: headerSize + payloadSize)
        data.append(contentsOf: MulticastTransport.probeMagic)
        withUnsafeBytes(of: seq.bigEndian) { data.append(contentsOf: $0) }
        var ts = Date().timeIntervalSince1970
        withUnsafeBytes(of: &ts) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: stage.bigEndian) { data.append(contentsOf: $0) }
        data.append(Data(count: max(0, payloadSize)))
        return data
    }

    static func parseProbePacket(_ data: Data) -> (seq: UInt32, stage: UInt16)? {
        guard data.count >= headerSize,
              data.prefix(4).elementsEqual(MulticastTransport.probeMagic) else { return nil }
        return data.withUnsafeBytes { raw in
            let seq = UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let stage = UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt16.self))
            return (seq, stage)
        }
    }

    func record(packet: Data) {
        guard let (seq, _) = MulticastProbeStats.parseProbePacket(packet) else { return }
        lock.lock()
        defer { lock.unlock() }
        if let last = lastSeq, seq > last {
            gaps &+= seq - last - 1
        }
        lastSeq = seq
        totalPackets += 1
        totalBytes += packet.count
        windowPackets += 1
        windowBytes += packet.count
    }

    func windowStats() -> (mbps: Double, lossPercent: Double, packets: Int) {
        lock.lock()
        defer { lock.unlock() }
        let elapsed = max(Date().timeIntervalSince(windowStart), 0.001)
        let mbps = Double(windowBytes) * 8 / 1_000_000 / elapsed
        let loss = gaps > 0 ? Double(gaps) / Double(totalPackets + Int(gaps)) * 100 : 0
        let packets = windowPackets
        windowPackets = 0
        windowBytes = 0
        windowStart = Date()
        return (mbps, loss, packets)
    }
}

// MARK: - 音訊組播

extension MulticastTransport {
    static let audioPort: UInt16 = 7200

    static func packAudio(_ pcm: Data, format: PeerConnection.AudioFormatInfo) -> Data {
        var payload = Data(capacity: 14 + pcm.count)
        payload.append(contentsOf: PeerConnection.audioMagic)
        var sr = UInt32(clamping: Int(format.sampleRate.rounded())).littleEndian
        withUnsafeBytes(of: &sr) { payload.append(contentsOf: $0) }
        payload.append(UInt8(clamping: format.channels))
        payload.append(format.bits)
        payload.append(format.isFloat ? 1 : 0)
        payload.append(format.interleaved ? 1 : 0)
        payload.append(0)
        payload.append(0)
        payload.append(pcm)
        return payload
    }

    static func unpackAudio(_ data: Data) -> (pcm: Data, format: PeerConnection.AudioFormatInfo)? {
        guard data.count > 14, data.prefix(4).elementsEqual(PeerConnection.audioMagic) else { return nil }
        let base = data.startIndex
        let sr: UInt32 = data.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        }
        let channels = UInt32(data[base + 8])
        let bits = data[base + 9]
        guard sr > 0, channels > 0, bits > 0 else { return nil }
        let info = PeerConnection.AudioFormatInfo(sampleRate: Double(sr),
                                                  channels: channels,
                                                  bits: bits,
                                                  isFloat: data[base + 10] == 1,
                                                  interleaved: data[base + 11] == 1)
        return (data.subdata(in: (base + 14)..<data.endIndex), info)
    }

    static func packAirPlayAudio(_ packet: AirPlayAudioPacket) -> Data {
        packet.pack()
    }

    static func unpackAirPlayAudio(_ data: Data) -> AirPlayAudioPacket? {
        AirPlayAudioPacket.unpack(data)
    }
}
