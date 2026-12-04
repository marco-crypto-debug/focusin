import AppKit
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Network
import VideoToolbox

@main
struct M2TestRunner {
    static var failures: [String] = []

    static func assertTrue(_ cond: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if !cond() {
            let msg = "FAIL [\(file):\(line)] \(message)"
            print("  ✗ \(msg)")
            failures.append(msg)
        }
    }

    static func assertEqual<T: Equatable>(_ a: T, _ b: T, _ message: String, file: StaticString = #file, line: UInt = #line) {
        if a != b {
            let msg = "FAIL [\(file):\(line)] \(message): got \(a), expected \(b)"
            print("  ✗ \(msg)")
            failures.append(msg)
        }
    }

    @discardableResult
    static func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        return condition()
    }

    @discardableResult
    static func waitUntilBackground(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        return condition()
    }

    static func runTest(_ name: String, _ body: () throws -> Void) {
        print("▶ Running \(name)...")
        let before = failures.count
        do {
            try body()
        } catch {
            let msg = "FAIL [\(name)] threw error: \(error)"
            print("  ✗ \(msg)")
            failures.append(msg)
        }
        if failures.count == before {
            print("  ✓ PASS \(name)")
        }
    }

    static func main() {
        print("=== FocusIn Milestone M2 Automated Test Suite ===")

        runTest("1. RelayProtocol Codable, FZT2 & M3 Probe-Safe Telemetry") {
            testRelayProtocolCodableRoundtrip()
        }
        runTest("2. Outbound PeerConnection(connectTo:host:port:commandQueue:), sendAndClose & idempotent onConnectionLost") {
            try testOutboundPeerConnectionHostPortAndCommandQueue()
        }
        runTest("3. PeerDiscovery NWTXTRecord Role Filtering & Metadata Updates") {
            try testPeerDiscoveryTXTRoleFiltering()
        }
        runTest("4. RelayEngine 1->2->4 Fan-Out (1080p FZFR + 48kHz FZS2 Inbound & Outbound)") {
            try testTwoRelayFanOut1To2To4VideoAndAudio()
        }
        runTest("5. RelayEngine Audio Non-HoL Priority under Video IDR Burst & Slow Downstream") {
            try testRelayAudioNonHoLUnderVideoBurst()
        }
        runTest("6. RelayEngine Control Proxying & Ping/Pong Semantics") {
            try testRelayControlProxyingAndPingPong()
        }
        runTest("7. RelayEngine 3-Layer Loop Prevention (Inbound, Outbound & Self-Port)") {
            try testLoopPreventionInboundAndOutbound()
        }
        runTest("8. RelayEngine Local Per-Tier IDR Cache, Late Join & Storm Prevention") {
            try testLocalIDRCacheLateJoinAndStormPrevention()
        }
        runTest("9. RelayEngine FZT2 Tier Routing, RelayDegrade & Plain PeerConnection Unwrap") {
            try testFZT2CompatibilityAndRelayDegradePrep()
        }
        runTest("10. RelayEngine Concurrent Lifecycle & Deinit TSan Churn") {
            try testRelayEngineConcurrentLifecycleAndDeinitTSan()
        }
        runTest("11. TeacherViewModel 1->2 Relay Election, Command Deduplication & 0/1-Relay Fallback") {
            try testTeacherViewModel1To2RelayOrchestrationAndFallback()
        }
        runTest("12. Live StudentAppAlpha --relay 1->2->4 A/V & Ping/Pong Integration") {
            try testLiveStudentAppAlphaRelay1To2ToN()
        }
        runTest("13. Live StudentAppAlpha --relay Loop Rejection (loop-rejected)") {
            try testLiveStudentAppAlphaRelayLoopRejection()
        }
        runTest("14. Live StudentAppAlpha --relay --relay-downstream Outbound Fan-Out") {
            try testLiveStudentAppAlphaRelayOutboundAssign()
        }

        print("=== Summary: \(failures.isEmpty ? "ALL PASSED" : "\(failures.count) FAILURE(S)") ===")
        if !failures.isEmpty {
            exit(1)
        }
        exit(0)
    }

    // MARK: - Helpers

    static func allocateFreeTCPPort() -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return 0 }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindRes != 0 { return 0 }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        if nameRes != 0 { return 0 }
        return UInt16(bigEndian: addr.sin_port)
    }

    static func waitForLocalTCPListen(port: UInt16, timeout: TimeInterval = 6.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if fd >= 0 {
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                addr.sin_port = port.bigEndian
                let res = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                Darwin.close(fd)
                if res == 0 {
                    return true
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    static func makeNV12PixelBuffer(width: Int, height: Int, seed: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            for row in 0..<height {
                let val = UInt8((Int(seed) + row) & 0xFF)
                memset(yBase.advanced(by: row * bpr), Int32(val), width)
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let uvHeight = height / 2
            for row in 0..<uvHeight {
                memset(uvBase.advanced(by: row * bpr), 128, width)
            }
        }
        return pixelBuffer
    }

    static func makeSoundCastPacket(streamID: UInt16, seq: UInt32, freq: Double = 440.0) -> Data {
        let frames = SoundCastPacket.chunkFrames
        var samples = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let s = Int16((sin(2.0 * .pi * freq * Double(i) / Double(SoundCastPacket.sampleRate)) * 8000.0).rounded()).littleEndian
            samples[i * 2] = s
            samples[i * 2 + 1] = s
        }
        return samples.withUnsafeBufferPointer { buf in
            SoundCastPacket.pack(
                streamID: streamID,
                sequence: seq,
                frameCount: frames,
                flags: SoundCastPacket.flagPCM,
                pcmSamplesLE: buf
            )
        }
    }

    static func makeTaggedH264FZHV(size: Int, isKeyframe: Bool, tag: UInt8) -> Data {
        let sps = Data([0x67, 0x64, 0x00, 0x28, 0xAC, 0xD9, 0x40, 0x78, 0x02, 0x27, 0xE5, 0xC0, 0x44, 0x00, 0x00, 0x03, 0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xF0, 0x3C, 0x60, 0xC6, 0x58])
        let pps = Data([0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0])
        var fzhv = Data()
        fzhv.append(contentsOf: MulticastTransport.videoMagic)
        fzhv.append(isKeyframe ? 1 : 0)
        withUnsafeBytes(of: UInt16(sps.count).bigEndian) { fzhv.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(pps.count).bigEndian) { fzhv.append(contentsOf: $0) }
        fzhv.append(sps)
        fzhv.append(pps)
        let naluBodyLen = max(16, size)
        var nalu = Data(repeating: 0xAA, count: naluBodyLen)
        nalu[0] = isKeyframe ? 0x65 : 0x41
        nalu[1] = tag
        withUnsafeBytes(of: UInt32(naluBodyLen).bigEndian) { fzhv.append(contentsOf: $0) }
        fzhv.append(nalu)
        return fzhv
    }

    static func encodeSynthetic1080pFrames(count: Int) throws -> [(fzhv: Data, isKey: Bool)] {
        let encoder = H264Encoder()
        let lock = NSLock()
        var out: [(Data, Bool)] = []
        encoder.start(width: 1920, height: 1080, fps: 30, bitrate: 8_000_000, keyframeInterval: 1.5) { avcc, isKey, sps, pps in
            let fzhv = MulticastTransport.packH264Frame(avcc, key: isKey, sps: sps, pps: pps)
            lock.lock()
            out.append((fzhv, isKey))
            lock.unlock()
        }
        for i in 0..<count {
            if let pb = makeNV12PixelBuffer(width: 1920, height: 1080, seed: UInt8(truncatingIfNeeded: i * 17)) {
                if i == 0 {
                    encoder.requestKeyframe()
                }
                encoder.encode(pb, pts: CMTime(value: CMTimeValue(i), timescale: 30))
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        let gotAll = waitUntilBackground(timeout: 4.0) {
            lock.lock(); defer { lock.unlock() }
            return out.count >= count
        }
        encoder.stop()
        assertTrue(gotAll, "Synthetic H264Encoder produced only \(out.count)/\(count) frames")
        lock.lock()
        let result = out
        lock.unlock()
        return result
    }

    static func makeConnectedListener() throws -> (listener: NWListener, port: UInt16, acceptQueue: () -> [NWConnection], popNext: () -> NWConnection?) {
        let readySem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0
        let lock = NSLock()
        var queue: [NWConnection] = []
        let listener = try NWListener(using: PeerTransport.webSocketParameters(), on: .any)
        listener.newConnectionHandler = { conn in
            lock.lock()
            queue.append(conn)
            lock.unlock()
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state, let p = listener.port?.rawValue {
                boundPort = p
                readySem.signal()
            }
        }
        listener.start(queue: DispatchQueue(label: "m2.test.listener"))
        _ = readySem.wait(timeout: .now() + 3.0)
        assertTrue(boundPort > 0, "Failed to bind NWListener")
        return (
            listener,
            boundPort,
            { lock.lock(); defer { lock.unlock() }; return queue },
            { lock.lock(); defer { lock.unlock() }; return queue.isEmpty ? nil : queue.removeFirst() }
        )
    }

    static func studentAppAlphaPath() -> String {
        "/Users/marco/Documents/FocusIn/release/alpha/StudentApp.app/Contents/MacOS/StudentAppAlpha"
    }

    static func launchStudentAlpha(args: [String]) throws -> Process {
        let path = studentAppAlphaPath()
        assertTrue(FileManager.default.isExecutableFile(atPath: path), "StudentAppAlpha missing at \(path)")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        return proc
    }

    static func terminateProcess(_ proc: Process) {
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(2.0)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        proc.waitUntilExit()
    }

    // MARK: - Test 1: Protocol

    static func testRelayProtocolCodableRoundtrip() {
        let regJSON = RelayRegisterPayload(role: .relay, nodeID: "r1", nodeName: "Relay1", listenPort: 4478, relaySlot: 1, supportsDualDisplay: false)
        let regMsg = CommandMessage.relayRegister(regJSON, senderID: "r1", senderName: "Relay1")
        let decodedReg = RelayRegisterPayload.decode(from: regMsg.payload)
        assertEqual(decodedReg, regJSON, "RelayRegisterPayload JSON roundtrip failed")

        let plainTeacher = RelayRegisterPayload.decode(from: "teacher", fallbackSenderID: "t1", fallbackSenderName: "T")
        assertEqual(plainTeacher?.role, .teacher, "Plain string 'teacher' should decode")
        let plainStudent = RelayRegisterPayload.decode(from: "student", fallbackSenderID: "s1", fallbackSenderName: "S")
        assertEqual(plainStudent?.role, .student, "Plain string 'student' should decode")

        let assign = RelayAssignPayload(
            relayID: "r1",
            relaySlot: 1,
            targets: [RelayDownstreamTarget(peerID: "s1", peerName: "Mac1", host: "127.0.0.1", port: 4480)],
            replaceExisting: true
        )
        let assignMsg = CommandMessage.relayAssign(assign, senderID: "t", senderName: "Teacher")
        let decodedAssign = CommandMessage.decodeJSONPayload(RelayAssignPayload.self, from: assignMsg.payload)
        assertEqual(decodedAssign, assign, "RelayAssignPayload roundtrip failed")

        let tel = RelayTelemetryPayload(
            relayID: "r1",
            relaySlot: 1,
            upstreamConnected: true,
            downstreamCount: 3,
            forwardedVideoFrames: 120,
            forwardedAudioPackets: 450,
            controlMessagesForwarded: 8,
            droppedVideoFrames: 0,
            cachedIDRsServed: 2,
            congestedEvents: 0
        )
        let telMsg = CommandMessage.relayTelemetry(tel, senderID: "r1", senderName: "Relay1")
        let decodedTel = CommandMessage.decodeJSONPayload(RelayTelemetryPayload.self, from: telMsg.payload)
        assertEqual(decodedTel, tel, "RelayTelemetryPayload roundtrip failed")
        // Verify M3 probe guard substrings absent in M2 telemetry payload
        let telStr = telMsg.payload ?? ""
        assertTrue(!telStr.contains("tier") && !telStr.contains("primary") && !telStr.contains("secondary") && !telStr.contains("FZT2"),
                   "M2 telemetry payload must not leak M3 simulcast probe keywords: \(telStr)")

        let degJSON = RelayDegradePayload(targetTier: .secondary, targetPeerID: "s2", reason: "congestion")
        let degMsg = CommandMessage.relayDegrade(degJSON)
        assertEqual(RelayDegradePayload.decode(from: degMsg.payload), degJSON, "RelayDegradePayload JSON roundtrip failed")
        assertEqual(RelayDegradePayload.decode(from: "secondary")?.targetTier, .secondary, "Plain string 'secondary' should decode")
        assertEqual(RelayDegradePayload.decode(from: "primary")?.targetTier, .primary, "Plain string 'primary' should decode")

        let inner = makeTaggedH264FZHV(size: 64, isKeyframe: true, tag: 0x77)
        let pkt = RelayFramePacket(tier: .secondary, seq: 42, timestampUs: 123_456_789, innerFZHV: inner)
        let packed = pkt.pack()
        let unpacked = RelayFramePacket.unpack(packed)
        assertEqual(unpacked, pkt, "FZT2 pack/unpack roundtrip failed")
        assertTrue(unpacked?.isKeyframe == true, "FZT2 keyframe flag mismatch")
        let asFZFR = pkt.asFZFRWireData()
        assertTrue(asFZFR.prefix(4).elementsEqual(PeerConnection.frameMagic), "asFZFRWireData must carry FZFR header")

        let helloMsg = CommandMessage.hello(role: .relay, senderID: "r1", senderName: "Relay1")
        assertEqual(helloMsg.declaredRole, .relay, "hello(role:) declaredRole mismatch")
        let rejMsg = CommandMessage.loopRejectedAck(senderID: "r1", senderName: "Relay1")
        assertTrue(rejMsg.isLoopRejected, "loopRejectedAck flag mismatch")

        // Verify CommandMessage timestamp still uses Apple Reference Date
        if let encoded = helloMsg.encoded(),
           let obj = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
           let ts = obj["timestamp"] as? Double {
            assertTrue(abs(ts - Date().timeIntervalSinceReferenceDate) < 30.0, "Timestamp must remain Apple Reference Date")
        } else {
            assertTrue(false, "Failed to inspect CommandMessage timestamp")
        }
    }

    // MARK: - Test 2: Outbound PeerConnection & commandQueue

    static func testOutboundPeerConnectionHostPortAndCommandQueue() throws {
        let srv = try makeConnectedListener()
        defer { srv.listener.cancel() }

        let customQueue = DispatchQueue(label: "m2.test.commandQueue")
        let client = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: customQueue)

        let lock = NSLock()
        var pongPayload: String?
        var lostCount = 0
        var serverReceivedFinal: String?

        client.onCommand = { msg in
            if msg.type == .pong {
                lock.lock()
                pongPayload = msg.payload
                lock.unlock()
            }
        }
        client.onConnectionLost = {
            lock.lock()
            lostCount += 1
            lock.unlock()
        }
        client.start()

        assertTrue(waitUntilBackground(timeout: 3.0) { !srv.acceptQueue().isEmpty }, "Server did not accept outbound client")
        guard let rawServer = srv.popNext() else { return }
        let serverPeer = PeerConnection(accepted: rawServer, commandQueue: customQueue)
        serverPeer.onCommand = { msg in
            if msg.type == .ping {
                serverPeer.send(CommandMessage(type: .pong, payload: msg.payload))
            } else if msg.type == .helloAck {
                lock.lock()
                serverReceivedFinal = msg.payload
                lock.unlock()
            }
        }
        serverPeer.start()
        defer { serverPeer.close() }

        // Block main thread deliberately while verifying commandQueue delivers pong off-main!
        let mainThreadGate = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            client.send(CommandMessage(type: .ping, payload: "off-main-ping"))
            _ = waitUntilBackground(timeout: 3.0) {
                lock.lock(); defer { lock.unlock() }
                return pongPayload == "off-main-ping"
            }
            mainThreadGate.signal()
        }
        assertTrue(mainThreadGate.wait(timeout: .now() + 3.5) == .success, "commandQueue must work while main thread is blocked")
        lock.lock()
        let gotPong = pongPayload
        lock.unlock()
        assertEqual(gotPong, "off-main-ping", "Pong payload mismatch on off-main commandQueue")

        // Verify sendAndClose delivers final message before closing
        client.sendAndClose(CommandMessage.loopRejectedAck(senderID: "c", senderName: "C"), drainDelay: 0.05)
        assertTrue(waitUntilBackground(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }
            return serverReceivedFinal == CommandMessage.loopRejectedPayload
        }, "sendAndClose must flush final command before closing")
        assertTrue(waitUntilBackground(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }
            return lostCount >= 1
        }, "onConnectionLost should fire after sendAndClose")
        Thread.sleep(forTimeInterval: 0.1)
        lock.lock()
        let finalLostCount = lostCount
        lock.unlock()
        assertEqual(finalLostCount, 1, "onConnectionLost must fire exactly once")
    }

    // MARK: - Test 3: PeerDiscovery TXT Role Filtering

    static func testPeerDiscoveryTXTRoleFiltering() throws {
        let suffix = UUID().uuidString.prefix(6)
        let relayName = "M2Relay-\(suffix)"
        let studentName = "M2Student-\(suffix)"

        let advRelay = PeerAdvertiser(serviceName: relayName, preferredPort: nil, role: .relay, nodeID: "node-r1")
        let advStudent = PeerAdvertiser(serviceName: studentName, preferredPort: nil, role: .student, nodeID: "node-s1")
        let browser = PeerBrowser()

        let lock = NSLock()
        var discovered: [String: PeerBrowser.DiscoveredPeer] = [:]
        browser.onPeerDiscovered = { peer in
            lock.lock()
            discovered[peer.name] = peer
            lock.unlock()
        }

        try advRelay.start { $0.cancel() }
        try advStudent.start { $0.cancel() }
        browser.start()
        defer {
            browser.stop()
            advRelay.stop()
            advStudent.stop()
        }

        let foundBoth = waitUntilBackground(timeout: 6.0) {
            lock.lock(); defer { lock.unlock() }
            return discovered[relayName]?.role == .relay && discovered[studentName]?.role == .student
        }
        assertTrue(foundBoth, "PeerBrowser should discover relay and student TXT roles")
        lock.lock()
        assertEqual(discovered[relayName]?.nodeID, "node-r1", "Relay nodeID TXT mismatch")
        assertEqual(discovered[studentName]?.nodeID, "node-s1", "Student nodeID TXT mismatch")
        lock.unlock()

        // Toggle role via updateRole
        advStudent.updateRole(.relay, nodeID: "node-s1-upgraded")
        let updated = waitUntilBackground(timeout: 6.0) {
            lock.lock(); defer { lock.unlock() }
            return discovered[studentName]?.role == .relay && discovered[studentName]?.nodeID == "node-s1-upgraded"
        }
        assertTrue(updated, "PeerBrowser should observe TXT metadata role change via updateRole")
    }

    // MARK: - Test 4: 1 -> 2 -> 4 Fan-Out

    static func testTwoRelayFanOut1To2To4VideoAndAudio() throws {
        let frames = try encodeSynthetic1080pFrames(count: 20)
        let audioPackets = (0..<60).map { makeSoundCastPacket(streamID: 77, seq: UInt32($0)) }

        let r1Srv = try makeConnectedListener()
        let r2Srv = try makeConnectedListener()
        let stu3Srv = try makeConnectedListener()
        let stu4Srv = try makeConnectedListener()
        defer {
            r1Srv.listener.cancel(); r2Srv.listener.cancel()
            stu3Srv.listener.cancel(); stu4Srv.listener.cancel()
        }

        let relay1 = RelayEngine(nodeID: "r1", nodeName: "Relay1", telemetryInterval: 1.0)
        let relay2 = RelayEngine(nodeID: "r2", nodeName: "Relay2", telemetryInterval: 1.0)
        relay1.setListenPort(r1Srv.port)
        relay2.setListenPort(r2Srv.port)
        relay1.start()
        relay2.start()
        defer { relay1.stop(); relay2.stop() }

        let dispatchQueue = DispatchQueue(label: "m2.test.accept")
        r1Srv.listener.newConnectionHandler = { conn in dispatchQueue.async { relay1.acceptConnection(conn) } }
        r2Srv.listener.newConnectionHandler = { conn in dispatchQueue.async { relay2.acceptConnection(conn) } }

        // Teacher uplinks -> R1, R2
        let t1 = PeerConnection(connectTo: "127.0.0.1", port: r1Srv.port, commandQueue: dispatchQueue)
        let t2 = PeerConnection(connectTo: "127.0.0.1", port: r2Srv.port, commandQueue: dispatchQueue)
        let lock = NSLock()
        var tAck1 = false; var tAck2 = false
        t1.onCommand = { if $0.type == .helloAck { lock.lock(); tAck1 = true; lock.unlock() } }
        t2.onCommand = { if $0.type == .helloAck { lock.lock(); tAck2 = true; lock.unlock() } }
        t1.start(); t2.start()
        defer { t1.close(); t2.close() }
        t1.send(CommandMessage.hello(role: .teacher, senderID: "teacher-1", senderName: "Teacher"))
        t2.send(CommandMessage.hello(role: .teacher, senderID: "teacher-1", senderName: "Teacher"))

        assertTrue(waitUntilBackground(timeout: 3.0) { lock.lock(); defer { lock.unlock() }; return tAck1 && tAck2 },
                   "Teacher uplinks did not receive relay helloAck")

        // 2 inbound downstream students (dn1 -> R1, dn2 -> R2)
        final class Receiver {
            let lock = NSLock()
            let decoder = H264Decoder()
            var decodedSizes: [(Int, Int)] = []
            var decodeErrors = 0
            var audioSeqs: [UInt32] = []
            var acked = false
            let peer: PeerConnection

            init(peer: PeerConnection) {
                self.peer = peer
                decoder.onDecodeError = { [weak self] in
                    self?.lock.lock(); self?.decodeErrors += 1; self?.lock.unlock()
                }
                decoder.start { [weak self] pb in
                    let w = CVPixelBufferGetWidth(pb)
                    let h = CVPixelBufferGetHeight(pb)
                    self?.lock.lock(); self?.decodedSizes.append((w, h)); self?.lock.unlock()
                }
                peer.onCommand = { [weak self] msg in
                    if msg.type == .helloAck {
                        self?.lock.lock(); self?.acked = true; self?.lock.unlock()
                    } else if msg.type == .hello {
                        self?.peer.send(CommandMessage.helloAck(role: .student))
                    }
                }
                peer.onFrame = { [weak self] fzhv in
                    if let u = MulticastTransport.unpackH264Frame(fzhv) {
                        self?.decoder.decode(u.annexB, isKeyframe: u.key, sps: u.sps, pps: u.pps)
                    }
                }
                peer.onSoundCast = { [weak self] pkt in
                    if let h = SoundCastPacket.unpack(pkt) {
                        self?.lock.lock(); self?.audioSeqs.append(h.sequence); self?.lock.unlock()
                    }
                }
            }

            func stop() {
                peer.close()
                decoder.stop()
            }
        }

        let dn1 = Receiver(peer: PeerConnection(connectTo: "127.0.0.1", port: r1Srv.port, commandQueue: dispatchQueue))
        let dn2 = Receiver(peer: PeerConnection(connectTo: "127.0.0.1", port: r2Srv.port, commandQueue: dispatchQueue))
        dn1.peer.start(); dn2.peer.start()
        dn1.peer.send(CommandMessage.hello(role: .student, senderID: "s1", senderName: "Stu1"))
        dn2.peer.send(CommandMessage.hello(role: .student, senderID: "s2", senderName: "Stu2"))

        // 2 outbound downstream students (R1 -> stu3, R2 -> stu4)
        relay1.connectDownstream(host: "127.0.0.1", port: stu3Srv.port, peerID: "s3", name: "Stu3")
        relay2.connectDownstream(host: "127.0.0.1", port: stu4Srv.port, peerID: "s4", name: "Stu4")

        assertTrue(waitUntilBackground(timeout: 3.0) { !stu3Srv.acceptQueue().isEmpty && !stu4Srv.acceptQueue().isEmpty },
                   "Outbound connectDownstream did not reach student listeners")
        guard let raw3 = stu3Srv.popNext(), let raw4 = stu4Srv.popNext() else { return }
        let dn3 = Receiver(peer: PeerConnection(accepted: raw3, commandQueue: dispatchQueue))
        let dn4 = Receiver(peer: PeerConnection(accepted: raw4, commandQueue: dispatchQueue))
        dn3.peer.start(); dn4.peer.start()
        dn3.peer.send(CommandMessage.hello(role: .student, senderID: "s3", senderName: "Stu3"))
        dn4.peer.send(CommandMessage.hello(role: .student, senderID: "s4", senderName: "Stu4"))

        defer { dn1.stop(); dn2.stop(); dn3.stop(); dn4.stop() }

        let allReady = waitUntilBackground(timeout: 4.0) {
            relay1.downstreamSnapshot().count == 2 && relay2.downstreamSnapshot().count == 2
        }
        assertTrue(allReady, "Both relays should register 2 downstream peers each")

        t1.send(CommandMessage(type: .streamStart, payload: "unicast"))
        t2.send(CommandMessage(type: .streamStart, payload: "unicast"))
        Thread.sleep(forTimeInterval: 0.05)

        for f in frames {
            let packed = PeerConnection.packWireFrame(f.fzhv)
            t1.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
            t2.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
            Thread.sleep(forTimeInterval: 0.015)
        }
        for pkt in audioPackets {
            t1.sendSoundCast(pkt)
            t2.sendSoundCast(pkt)
            Thread.sleep(forTimeInterval: 0.004)
        }

        let receivers = [dn1, dn2, dn3, dn4]
        let allComplete = waitUntilBackground(timeout: 5.0) {
            receivers.allSatisfy { r in
                r.lock.lock(); defer { r.lock.unlock() }
                return r.decodedSizes.count >= 20 && r.audioSeqs.count >= 60
            }
        }
        assertTrue(allComplete, "All 4 downstream students must receive 20/20 video + 60/60 audio")
        for (idx, r) in receivers.enumerated() {
            r.lock.lock()
            let sizes = r.decodedSizes
            let errs = r.decodeErrors
            let seqs = r.audioSeqs
            r.lock.unlock()
            assertEqual(errs, 0, "Receiver \(idx + 1) had decode errors")
            assertTrue(sizes.allSatisfy { $0.0 == 1920 && $0.1 == 1080 }, "Receiver \(idx + 1) decoded resolution mismatch")
            assertEqual(seqs, Array(0..<UInt32(60)), "Receiver \(idx + 1) audio sequence out of order or missing")
        }
    }

    // MARK: - Test 5: Audio Non-HoL under Video Burst

    static func testRelayAudioNonHoLUnderVideoBurst() throws {
        let srv = try makeConnectedListener()
        defer { srv.listener.cancel() }

        let relay = RelayEngine(nodeID: "r-hol", nodeName: "RelayHoL")
        relay.start()
        defer { relay.stop() }
        let q = DispatchQueue(label: "m2.test.hol")
        srv.listener.newConnectionHandler = { conn in q.async { relay.acceptConnection(conn) } }

        let teacher = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        let dnNormal = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        let dnSlow = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        let lock = NSLock()
        var acks = 0
        var normalAudio: [UInt32] = []
        var slowAudio: [UInt32] = []

        teacher.onCommand = { if $0.type == .helloAck { lock.lock(); acks += 1; lock.unlock() } }
        dnNormal.onCommand = { if $0.type == .helloAck { lock.lock(); acks += 1; lock.unlock() } }
        dnSlow.onCommand = { if $0.type == .helloAck { lock.lock(); acks += 1; lock.unlock() } }
        dnNormal.onSoundCast = { pkt in
            if let h = SoundCastPacket.unpack(pkt) { lock.lock(); normalAudio.append(h.sequence); lock.unlock() }
        }
        dnSlow.onSoundCast = { pkt in
            if let h = SoundCastPacket.unpack(pkt) { lock.lock(); slowAudio.append(h.sequence); lock.unlock() }
        }
        // Simulate slow video decoder pressure on dnSlow's callbackQueue
        dnSlow.onFrame = { _ in
            Thread.sleep(forTimeInterval: 0.015)
        }

        teacher.start(); dnNormal.start(); dnSlow.start()
        defer { teacher.close(); dnNormal.close(); dnSlow.close() }
        teacher.send(CommandMessage.hello(role: .teacher, senderID: "t", senderName: "T"))
        dnNormal.send(CommandMessage.hello(role: .student, senderID: "s-norm", senderName: "Norm"))
        dnSlow.send(CommandMessage.hello(role: .student, senderID: "s-slow", senderName: "Slow"))

        assertTrue(waitUntilBackground(timeout: 3.0) { lock.lock(); defer { lock.unlock() }; return acks >= 3 && relay.downstreamSnapshot().count == 2 },
                   "HoL test handshake failed")

        let bigIDR = PeerConnection.packWireFrame(makeTaggedH264FZHV(size: 250_000, isKeyframe: true, tag: 0x55))
        var seq: UInt32 = 0
        for _ in 0..<8 {
            teacher.sendPrepackedFrame(bigIDR.wireData, isKeyframe: true, isH264: true)
            for _ in 0..<5 {
                teacher.sendSoundCast(makeSoundCastPacket(streamID: 55, seq: seq))
                seq += 1
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        let gotAll = waitUntilBackground(timeout: 5.0) {
            lock.lock(); defer { lock.unlock() }
            return normalAudio.count == 40 && slowAudio.count == 40
        }
        assertTrue(gotAll, "Both normal and video-slow downstream peers must receive 40/40 FZS2 audio packets")
        lock.lock()
        assertEqual(normalAudio, Array(0..<UInt32(40)), "Normal downstream audio order mismatch")
        assertEqual(slowAudio, Array(0..<UInt32(40)), "Slow-video downstream audio order mismatch")
        lock.unlock()
    }

    // MARK: - Test 6: Control Proxying & Ping/Pong

    static func testRelayControlProxyingAndPingPong() throws {
        let r1Srv = try makeConnectedListener()
        let rIdleSrv = try makeConnectedListener()
        defer { r1Srv.listener.cancel(); rIdleSrv.listener.cancel() }

        let r1 = RelayEngine(nodeID: "r-ctrl-1", nodeName: "RelayCtrl1")
        let rIdle = RelayEngine(nodeID: "r-ctrl-idle", nodeName: "RelayIdle")
        r1.start(); rIdle.start()
        defer { r1.stop(); rIdle.stop() }

        let q = DispatchQueue(label: "m2.test.ctrl")
        r1Srv.listener.newConnectionHandler = { conn in q.async { r1.acceptConnection(conn) } }
        rIdleSrv.listener.newConnectionHandler = { conn in q.async { rIdle.acceptConnection(conn) } }

        let t1 = PeerConnection(connectTo: "127.0.0.1", port: r1Srv.port, commandQueue: q)
        let tIdle = PeerConnection(connectTo: "127.0.0.1", port: rIdleSrv.port, commandQueue: q)
        let lock = NSLock()
        var t1Pongs: [String] = []
        var idlePongs: [String] = []
        var t1Ack = false; var idleAck = false

        t1.onCommand = { msg in
            lock.lock()
            if msg.type == .helloAck { t1Ack = true }
            if msg.type == .pong, let p = msg.payload { t1Pongs.append(p) }
            lock.unlock()
        }
        tIdle.onCommand = { msg in
            lock.lock()
            if msg.type == .helloAck { idleAck = true }
            if msg.type == .pong, let p = msg.payload { idlePongs.append(p) }
            lock.unlock()
        }
        t1.start(); tIdle.start()
        defer { t1.close(); tIdle.close() }
        t1.send(CommandMessage.hello(role: .teacher, senderID: "t", senderName: "T"))
        tIdle.send(CommandMessage.hello(role: .teacher, senderID: "t", senderName: "T"))

        var downstreamPeers: [PeerConnection] = []
        var receivedCmds: [[CommandType]] = [[], [], []]
        for i in 0..<3 {
            let p = PeerConnection(connectTo: "127.0.0.1", port: r1Srv.port, commandQueue: q)
            p.onCommand = { msg in
                if msg.type == .ping {
                    p.send(CommandMessage(type: .pong, senderID: "s\(i)", senderName: "S\(i)", payload: msg.payload))
                }
                if msg.type != .hello && msg.type != .helloAck {
                    lock.lock(); receivedCmds[i].append(msg.type); lock.unlock()
                }
            }
            p.start()
            p.send(CommandMessage.hello(role: .student, senderID: "s\(i)", senderName: "S\(i)"))
            downstreamPeers.append(p)
        }
        defer { downstreamPeers.forEach { $0.close() } }

        assertTrue(waitUntilBackground(timeout: 3.0) {
            lock.lock(); let a = t1Ack && idleAck; lock.unlock()
            return a && r1.downstreamSnapshot().count == 3
        }, "Control proxy handshake failed")

        let expected: [CommandMessage] = [
            CommandMessage(type: .streamStart, payload: "unicast"),
            CommandMessage(type: .lock),
            CommandMessage(type: .setBrightness, payload: "0.50"),
            CommandMessage(type: .setAdminPassword, payload: "pass1234"),
            CommandMessage(type: .ping, payload: "ctrl-ping"),
            CommandMessage(type: .unlock),
            CommandMessage(type: .streamStop)
        ]
        for cmd in expected {
            t1.send(cmd)
        }
        tIdle.send(CommandMessage(type: .ping, payload: "idle-ping"))

        let ok = waitUntilBackground(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }
            return receivedCmds.allSatisfy { $0.count == expected.count } &&
                t1Pongs.contains("ctrl-ping") &&
                idlePongs.contains("idle-ping")
        }
        assertTrue(ok, "Control commands and ping/pong proxying failed")
    }

    // MARK: - Test 7: Loop Prevention

    static func testLoopPreventionInboundAndOutbound() throws {
        let r1Srv = try makeConnectedListener()
        let r2Srv = try makeConnectedListener()
        defer { r1Srv.listener.cancel(); r2Srv.listener.cancel() }

        let r1 = RelayEngine(nodeID: "r1-loop", nodeName: "R1Loop")
        let r2 = RelayEngine(nodeID: "r2-loop", nodeName: "R2Loop")
        r1.setListenPort(r1Srv.port)
        r2.setListenPort(r2Srv.port)
        r1.start(); r2.start()
        defer { r1.stop(); r2.stop() }

        let q = DispatchQueue(label: "m2.test.loop")
        r1Srv.listener.newConnectionHandler = { conn in q.async { r1.acceptConnection(conn) } }
        r2Srv.listener.newConnectionHandler = { conn in q.async { r2.acceptConnection(conn) } }

        // (a) Inbound rogue relay -> receives loop-rejected and closes
        let rogue = PeerConnection(connectTo: "127.0.0.1", port: r1Srv.port, commandQueue: q)
        let lock = NSLock()
        var gotLoopRejected = false
        var rogueClosed = false
        rogue.onCommand = { msg in
            if msg.isLoopRejected {
                lock.lock(); gotLoopRejected = true; lock.unlock()
            }
        }
        rogue.onConnectionLost = {
            lock.lock(); rogueClosed = true; lock.unlock()
        }
        rogue.start()
        defer { rogue.close() }
        rogue.send(CommandMessage.hello(role: .relay, senderID: "rogue-r", senderName: "RogueRelay"))

        let rejectedInbound = waitUntilBackground(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }
            return gotLoopRejected && rogueClosed
        }
        assertTrue(rejectedInbound, "Inbound rogue relay must receive loop-rejected and close")
        assertEqual(r1.downstreamSnapshot().count, 0, "Rogue relay must never be added to downstreamPeers")

        // (b) Outbound relay -> relay must reject cleanly without adding downstream
        r1.connectDownstream(host: "127.0.0.1", port: r2Srv.port, peerID: "r2-loop", name: "R2Loop")
        // (c) Self-port loopback must be rejected immediately
        r1.connectDownstream(host: "127.0.0.1", port: r1Srv.port, peerID: "other-id", name: "SelfPort")
        Thread.sleep(forTimeInterval: 0.4)
        assertEqual(r1.downstreamSnapshot().count, 0, "Outbound relay-to-relay or self-port must not become downstream")
        assertEqual(r2.downstreamSnapshot().count, 0, "Target relay must not register initiating relay as downstream")
    }

    // MARK: - Test 8: Local IDR Cache & Storm Prevention

    static func testLocalIDRCacheLateJoinAndStormPrevention() throws {
        let srv = try makeConnectedListener()
        defer { srv.listener.cancel() }

        let relay = RelayEngine(nodeID: "r-cache", nodeName: "RelayCache")
        relay.start()
        defer { relay.stop() }
        let q = DispatchQueue(label: "m2.test.cache")
        srv.listener.newConnectionHandler = { conn in q.async { relay.acceptConnection(conn) } }

        let lock = NSLock()
        var upstreamKFRequests = 0
        relay.onUpstreamKeyframeRequest = {
            lock.lock(); upstreamKFRequests += 1; lock.unlock()
        }

        let teacher = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        var tAck = false
        teacher.onCommand = { msg in
            if msg.type == .helloAck { lock.lock(); tAck = true; lock.unlock() }
            if msg.type == .requestKeyframe { lock.lock(); upstreamKFRequests += 1; lock.unlock() }
        }
        teacher.start()
        defer { teacher.close() }
        teacher.send(CommandMessage.hello(role: .teacher, senderID: "t-cache", senderName: "Teacher"))
        assertTrue(waitUntilBackground(timeout: 3.0) { lock.lock(); defer { lock.unlock() }; return tAck }, "Teacher ack failed")

        // Send streamStart + 1080p IDR + 5 P-frames while 0 downstream peers
        let frames = try encodeSynthetic1080pFrames(count: 6)
        teacher.send(CommandMessage(type: .streamStart, payload: "unicast"))
        for f in frames {
            let p = PeerConnection.packWireFrame(f.fzhv)
            teacher.sendPrepackedFrame(p.wireData, isKeyframe: p.isKeyframe, isH264: p.isH264)
            Thread.sleep(forTimeInterval: 0.01)
        }
        assertTrue(waitUntilBackground(timeout: 3.0) { relay.cachedIDRCount() >= 1 }, "Relay should cache primary IDR")

        // Late-joining student
        let lateStu = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        var gotStreamStart = false
        var decodedWidths: [Int] = []
        let dec = H264Decoder()
        dec.start { pb in
            lock.lock(); decodedWidths.append(CVPixelBufferGetWidth(pb)); lock.unlock()
        }
        defer { lateStu.close(); dec.stop() }
        lateStu.onCommand = { msg in
            if msg.type == .streamStart { lock.lock(); gotStreamStart = true; lock.unlock() }
        }
        lateStu.onFrame = { fzhv in
            if let u = MulticastTransport.unpackH264Frame(fzhv) {
                dec.decode(u.annexB, isKeyframe: u.key, sps: u.sps, pps: u.pps)
            }
        }
        lateStu.start()
        lateStu.send(CommandMessage.hello(role: .student, senderID: "s-late", senderName: "LateStu"))

        assertTrue(waitUntilBackground(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }
            return gotStreamStart && decodedWidths.contains(1920)
        }, "Late joiner must receive streamStart + cached IDR immediately")

        // Request keyframe from late student -> must be served from local cache without hitting upstream
        Thread.sleep(forTimeInterval: 1.6)
        let beforeServed = relay.snapshotTelemetry().cachedIDRsServed
        lateStu.send(CommandMessage(type: .requestKeyframe, senderID: "s-late", senderName: "LateStu"))
        assertTrue(waitUntilBackground(timeout: 3.0) {
            relay.snapshotTelemetry().cachedIDRsServed > beforeServed
        }, "requestKeyframe should be served from local IDR cache")
        lock.lock()
        let upReq = upstreamKFRequests
        lock.unlock()
        assertEqual(upReq, 0, "Local IDR cache must prevent upstream IDR storm")

        // streamStop clears cache
        teacher.send(CommandMessage(type: .streamStop))
        assertTrue(waitUntilBackground(timeout: 3.0) { relay.cachedIDRCount() == 0 }, "streamStop must clear cached IDRs")
    }

    // MARK: - Test 9: FZT2 & RelayDegrade Prep

    static func testFZT2CompatibilityAndRelayDegradePrep() throws {
        let srv = try makeConnectedListener()
        defer { srv.listener.cancel() }

        let relay = RelayEngine(nodeID: "r-fzt2", nodeName: "RelayFZT2")
        relay.start()
        defer { relay.stop() }
        let q = DispatchQueue(label: "m2.test.fzt2")
        srv.listener.newConnectionHandler = { conn in q.async { relay.acceptConnection(conn) } }

        let teacher = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        let stuPrimary = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)
        let stuSecondary = PeerConnection(connectTo: "127.0.0.1", port: srv.port, commandQueue: q)

        let lock = NSLock()
        var pFrames: [Data] = []
        var sFrames: [Data] = []
        var tAck = false

        teacher.onCommand = { if $0.type == .helloAck { lock.lock(); tAck = true; lock.unlock() } }
        stuPrimary.onFZT2 = { data in lock.lock(); pFrames.append(data); lock.unlock() }
        // Intentionally leave stuSecondary.onFZT2 == nil to test fallback onFrame unwrap!
        stuSecondary.onFrame = { fzhv in lock.lock(); sFrames.append(fzhv); lock.unlock() }

        teacher.start(); stuPrimary.start(); stuSecondary.start()
        defer { teacher.close(); stuPrimary.close(); stuSecondary.close() }
        teacher.send(CommandMessage.hello(role: .teacher, senderID: "t", senderName: "T"))
        stuPrimary.send(CommandMessage.hello(role: .student, senderID: "s-pri", senderName: "Pri"))
        stuSecondary.send(CommandMessage.hello(role: .student, senderID: "s-sec", senderName: "Sec"))

        assertTrue(waitUntilBackground(timeout: 3.0) {
            lock.lock(); let ok = tAck; lock.unlock()
            return ok && relay.downstreamSnapshot().count == 2
        }, "FZT2 handshake failed")

        // Degrade only s-sec to secondary tier
        teacher.send(CommandMessage.relayDegrade(RelayDegradePayload(targetTier: .secondary, targetPeerID: "s-sec")))
        Thread.sleep(forTimeInterval: 0.1)

        let fzhvPri = makeTaggedH264FZHV(size: 64, isKeyframe: true, tag: 0x11)
        let fzhvSec = makeTaggedH264FZHV(size: 64, isKeyframe: true, tag: 0x22)
        let pktPri = RelayFramePacket(tier: .primary, seq: 1, timestampUs: 1000, innerFZHV: fzhvPri).pack()
        let pktSec = RelayFramePacket(tier: .secondary, seq: 2, timestampUs: 2000, innerFZHV: fzhvSec).pack()

        teacher.sendPrepackedFrame(pktPri, isKeyframe: true, isH264: true)
        teacher.sendPrepackedFrame(pktSec, isKeyframe: true, isH264: true)

        let routed = waitUntilBackground(timeout: 3.0) {
            lock.lock(); defer { lock.unlock() }
            return pFrames.count == 1 && sFrames.count == 1
        }
        assertTrue(routed, "Primary and secondary FZT2 frames must route exclusively to matching tier peers")
        lock.lock()
        assertEqual(RelayFramePacket.unpack(pFrames[0])?.tier, .primary, "stuPrimary must receive primary FZT2")
        assertEqual(sFrames[0], fzhvSec, "stuSecondary without onFZT2 must unwrap innerFZHV cleanly")
        lock.unlock()
    }

    // MARK: - Test 10: Concurrent Lifecycle & Deinit TSan

    static func testRelayEngineConcurrentLifecycleAndDeinitTSan() throws {
        let sampleFZHV = makeTaggedH264FZHV(size: 4096, isKeyframe: true, tag: 0x99)
        let sampleP = makeTaggedH264FZHV(size: 512, isKeyframe: false, tag: 0x9A)
        let sampleAudio = makeSoundCastPacket(streamID: 9, seq: 1)

        for cycle in 0..<40 {
            autoreleasepool {
                let engine = RelayEngine(nodeID: "churn-\(cycle)", nodeName: "Churn\(cycle)", telemetryInterval: 0.25)
                engine.start()
                let group = DispatchGroup()
                for t in 0..<6 {
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { group.leave() }
                        switch t {
                        case 0:
                            for i in 0..<20 {
                                engine.ingestUpstreamVideo(i % 5 == 0 ? sampleFZHV : sampleP)
                            }
                        case 1:
                            for _ in 0..<20 {
                                engine.ingestUpstreamAudio(sampleAudio)
                            }
                        case 2:
                            engine.connectDownstream(host: "127.0.0.1", port: UInt16(50000 + (cycle % 500)), peerID: "d-\(cycle)", name: "D")
                            engine.removeDownstream(id: "d-\(cycle)")
                        case 3:
                            for _ in 0..<15 {
                                _ = engine.snapshotTelemetry()
                            }
                        case 4:
                            engine.setDownstreamTier(cycle % 2 == 0 ? .secondary : .primary)
                        default:
                            Thread.sleep(forTimeInterval: 0.002)
                            engine.stop()
                        }
                    }
                }
                _ = group.wait(timeout: .now() + 5.0)
                engine.stop()
            }
        }
    }

    // MARK: - Test 11: TeacherViewModel 1->2->N Orchestration & Fallback

    static func testTeacherViewModel1To2RelayOrchestrationAndFallback() throws {
        let r1Srv = try makeConnectedListener()
        let r2Srv = try makeConnectedListener()
        let sSrv1 = try makeConnectedListener()
        let sSrv2 = try makeConnectedListener()
        let sSrv3 = try makeConnectedListener()
        let sSrv4 = try makeConnectedListener()
        defer {
            r1Srv.listener.cancel(); r2Srv.listener.cancel()
            sSrv1.listener.cancel(); sSrv2.listener.cancel()
            sSrv3.listener.cancel(); sSrv4.listener.cancel()
        }

        let lock = NSLock()
        var r1Assigns: [RelayAssignPayload] = []
        var r2Assigns: [RelayAssignPayload] = []
        var r1Locks = 0; var r2Locks = 0
        var stuLocks = [0, 0, 0, 0]
        let q = DispatchQueue(label: "m2.test.tvm")

        var r1Peer: PeerConnection?
        var r2Peer: PeerConnection?
        var stuPeers: [PeerConnection] = []

        func wireRelayStub(srv: NWListener, slot: Int) {
            srv.newConnectionHandler = { conn in
                let p = PeerConnection(accepted: conn, commandQueue: q)
                p.onCommand = { msg in
                    if msg.type == .hello {
                        p.send(CommandMessage.helloAck(role: .relay, senderID: "r\(slot)", senderName: "Relay\(slot)"))
                    } else if msg.type == .relayAssign, let assign = CommandMessage.decodeJSONPayload(RelayAssignPayload.self, from: msg.payload) {
                        lock.lock()
                        if slot == 1 { r1Assigns.append(assign) } else { r2Assigns.append(assign) }
                        lock.unlock()
                    } else if msg.type == .lock {
                        lock.lock()
                        if slot == 1 { r1Locks += 1 } else { r2Locks += 1 }
                        lock.unlock()
                    }
                }
                p.start()
                p.send(CommandMessage.hello(role: .relay, senderID: "r\(slot)", senderName: "Relay\(slot)"))
                lock.lock()
                if slot == 1 { r1Peer = p } else { r2Peer = p }
                lock.unlock()
            }
        }

        func wireStudentStub(srv: NWListener, idx: Int) {
            srv.newConnectionHandler = { conn in
                let p = PeerConnection(accepted: conn, commandQueue: q)
                p.onCommand = { msg in
                    if msg.type == .hello {
                        p.send(CommandMessage.helloAck(role: .student, senderID: "stu-\(idx)", senderName: "Student-\(idx)"))
                    } else if msg.type == .lock {
                        lock.lock(); stuLocks[idx] += 1; lock.unlock()
                    }
                }
                p.start()
                p.send(CommandMessage.hello(role: .student, senderID: "stu-\(idx)", senderName: "Student-\(idx)"))
                lock.lock(); stuPeers.append(p); lock.unlock()
            }
        }

        wireRelayStub(srv: r1Srv.listener, slot: 1)
        wireRelayStub(srv: r2Srv.listener, slot: 2)
        wireStudentStub(srv: sSrv1.listener, idx: 0)
        wireStudentStub(srv: sSrv2.listener, idx: 1)
        wireStudentStub(srv: sSrv3.listener, idx: 2)
        wireStudentStub(srv: sSrv4.listener, idx: 3)

        var vm: TeacherViewModel?
        Task { @MainActor in
            let v = TeacherViewModel()
            v.connectDirect(host: "127.0.0.1", port: r1Srv.port, name: "Relay1", role: .relay, selected: true)
            v.connectDirect(host: "127.0.0.1", port: r2Srv.port, name: "Relay2", role: .relay, selected: true)
            v.connectDirect(host: "127.0.0.1", port: sSrv1.port, name: "Student-0", role: .student, selected: true)
            v.connectDirect(host: "127.0.0.1", port: sSrv2.port, name: "Student-1", role: .student, selected: true)
            v.connectDirect(host: "127.0.0.1", port: sSrv3.port, name: "Student-2", role: .student, selected: true)
            v.connectDirect(host: "127.0.0.1", port: sSrv4.port, name: "Student-3", role: .student, selected: true)
            vm = v
        }

        let gotAssigns = waitUntil(timeout: 4.0) {
            lock.lock(); defer { lock.unlock() }
            return (r1Assigns.last?.targets.count == 2) && (r2Assigns.last?.targets.count == 2)
        }
        assertTrue(gotAssigns, "TeacherViewModel should split 4 students evenly (2 each) across Relay 1 & Relay 2")

        var activeTargetsCount = 0
        var useMcast = true
        var activeRelaysCount = 0
        var lockTaskDone = false
        Task { @MainActor in
            guard let vm else { return }
            activeRelaysCount = vm.activeRelayIDs.count
            activeTargetsCount = vm.effectiveBroadcastTargetIDs().count
            useMcast = vm.effectiveUseMulticast
            vm.sendLock()
            lockTaskDone = true
        }
        let gotLocks = waitUntil(timeout: 4.0) {
            guard lockTaskDone else { return false }
            lock.lock(); defer { lock.unlock() }
            return r1Locks == 1 && r2Locks == 1
        }
        assertTrue(gotLocks, "sendLock must reach Relay 1 and Relay 2 (done=\(lockTaskDone), activeRelays=\(activeRelaysCount), r1=\(r1Locks), r2=\(r2Locks))")
        Thread.sleep(forTimeInterval: 0.15)
        assertEqual(activeRelaysCount, 2, "Expected 2 active relays")
        assertEqual(activeTargetsCount, 2, "Teacher broadcast target count must remain <= 2 when relays active")
        assertEqual(useMcast, false, "effectiveUseMulticast must be false when relays active")
        lock.lock()
        assertEqual(stuLocks, [0, 0, 0, 0], "Assigned students must NOT receive duplicate direct .lock from Teacher")
        lock.unlock()

        // Verify ScreenBroadcaster dimension lock at peerCount == 2
        let dims = ScreenBroadcaster.computeCaptureDimensions(nativeWidth: 2880, nativeHeight: 1800, quality: .high, peerCount: activeTargetsCount, isMulticast: useMcast)
        assertTrue(dims.width >= 1920 && dims.height >= 1080 && dims.fps == 60, "peerCount=2 high unicast must lock >=1080p @ 60fps (got \(dims))")

        // Drop Relay 2 -> failover all 4 students to Relay 1
        lock.lock(); let r2Conn = r2Peer; lock.unlock()
        r2Conn?.close()
        let failover1 = waitUntil(timeout: 4.0) {
            lock.lock(); defer { lock.unlock() }
            return r1Assigns.last?.targets.count == 4
        }
        assertTrue(failover1, "Dropping Relay 2 must fail over all 4 students to Relay 1")

        // Drop Relay 1 -> fallback to direct (0 relays)
        lock.lock(); let r1Conn = r1Peer; lock.unlock()
        r1Conn?.close()
        var directFallbackOK = false
        _ = waitUntil(timeout: 4.0) {
            var isRelaying = true
            var directCount = 0
            Task { @MainActor in
                guard let vm else { return }
                isRelaying = vm.isRelayTopologyActive
                directCount = vm.effectiveBroadcastTargetIDs().count
                if !isRelaying && directCount == 4 { directFallbackOK = true }
            }
            return directFallbackOK
        }
        assertTrue(directFallbackOK, "Dropping both relays must fall back to direct 4-student broadcast")

        lock.lock()
        let toClose = stuPeers
        lock.unlock()
        toClose.forEach { $0.close() }
    }

    // MARK: - Test 12: Live StudentAppAlpha --relay 1 -> 2 -> 4

    static func testLiveStudentAppAlphaRelay1To2ToN() throws {
        let r1Port = allocateFreeTCPPort()
        let r2Port = allocateFreeTCPPort()
        assertTrue(r1Port > 0 && r2Port > 0, "Failed to allocate ports for live relays")

        let r1Proc = try launchStudentAlpha(args: ["--relay", "--port", "\(r1Port)", "--student-name", "M2-LiveR1", "--silent-speaker"])
        let r2Proc = try launchStudentAlpha(args: ["--relay", "--port", "\(r2Port)", "--student-name", "M2-LiveR2", "--silent-speaker"])
        defer { terminateProcess(r1Proc); terminateProcess(r2Proc) }

        assertTrue(waitForLocalTCPListen(port: r1Port, timeout: 6.0) && waitForLocalTCPListen(port: r2Port, timeout: 6.0),
                   "Live StudentAppAlpha --relay failed to listen")

        let q = DispatchQueue(label: "m2.test.live124")
        let t1 = PeerConnection(connectTo: "127.0.0.1", port: r1Port, commandQueue: q)
        let t2 = PeerConnection(connectTo: "127.0.0.1", port: r2Port, commandQueue: q)
        let lock = NSLock()
        var t1Ack = false; var t2Ack = false
        var t1Pong = false; var t2Pong = false
        var gotTelemetry = false

        t1.onCommand = { msg in
            lock.lock()
            if msg.type == .helloAck && msg.declaredRole == .relay { t1Ack = true }
            if msg.type == .pong && msg.payload == "live-ping" { t1Pong = true }
            if msg.type == .relayTelemetry { gotTelemetry = true }
            lock.unlock()
        }
        t2.onCommand = { msg in
            lock.lock()
            if msg.type == .helloAck && msg.declaredRole == .relay { t2Ack = true }
            if msg.type == .pong && msg.payload == "live-ping" { t2Pong = true }
            if msg.type == .relayTelemetry { gotTelemetry = true }
            lock.unlock()
        }
        t1.start(); t2.start()
        defer { t1.close(); t2.close() }
        t1.send(CommandMessage.hello(role: .teacher, senderID: "live-t", senderName: "LiveTeacher"))
        t2.send(CommandMessage.hello(role: .teacher, senderID: "live-t", senderName: "LiveTeacher"))

        assertTrue(waitUntilBackground(timeout: 4.0) { lock.lock(); defer { lock.unlock() }; return t1Ack && t2Ack },
                   "Live relays did not send helloAck(role: .relay)")

        final class LiveDn {
            let lock = NSLock()
            let peer: PeerConnection
            let decoder = H264Decoder()
            var frames = 0
            var minW = Int.max
            var errors = 0
            var audio = 0
            var locks = 0
            var acked = false

            init(port: UInt16, id: String, q: DispatchQueue) {
                peer = PeerConnection(connectTo: "127.0.0.1", port: port, commandQueue: q)
                decoder.onDecodeError = { [weak self] in self?.lock.lock(); self?.errors += 1; self?.lock.unlock() }
                decoder.start { [weak self] pb in
                    let w = CVPixelBufferGetWidth(pb)
                    self?.lock.lock()
                    self?.frames += 1
                    self?.minW = min(self?.minW ?? w, w)
                    self?.lock.unlock()
                }
                peer.onCommand = { [weak self] msg in
                    if msg.type == .helloAck { self?.lock.lock(); self?.acked = true; self?.lock.unlock() }
                    if msg.type == .lock { self?.lock.lock(); self?.locks += 1; self?.lock.unlock() }
                    if msg.type == .ping { self?.peer.send(CommandMessage(type: .pong, senderID: id, senderName: id, payload: msg.payload)) }
                }
                peer.onFrame = { [weak self] fzhv in
                    if let u = MulticastTransport.unpackH264Frame(fzhv) {
                        self?.decoder.decode(u.annexB, isKeyframe: u.key, sps: u.sps, pps: u.pps)
                    }
                }
                peer.onSoundCast = { [weak self] _ in
                    self?.lock.lock(); self?.audio += 1; self?.lock.unlock()
                }
                peer.start()
                peer.send(CommandMessage.hello(role: .student, senderID: id, senderName: id))
            }

            func stop() { peer.close(); decoder.stop() }
        }

        let dns = [
            LiveDn(port: r1Port, id: "ld1", q: q),
            LiveDn(port: r1Port, id: "ld2", q: q),
            LiveDn(port: r2Port, id: "ld3", q: q),
            LiveDn(port: r2Port, id: "ld4", q: q)
        ]
        defer { dns.forEach { $0.stop() } }

        assertTrue(waitUntilBackground(timeout: 4.0) {
            dns.allSatisfy { d in d.lock.lock(); defer { d.lock.unlock() }; return d.acked }
        }, "Live downstream peers failed handshake")

        t1.send(CommandMessage(type: .streamStart, payload: "unicast"))
        t2.send(CommandMessage(type: .streamStart, payload: "unicast"))
        t1.send(CommandMessage(type: .lock))
        t2.send(CommandMessage(type: .lock))
        t1.send(CommandMessage(type: .ping, payload: "live-ping"))
        t2.send(CommandMessage(type: .ping, payload: "live-ping"))

        let frames = try encodeSynthetic1080pFrames(count: 14)
        for f in frames {
            let packed = PeerConnection.packWireFrame(f.fzhv)
            t1.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
            t2.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
            Thread.sleep(forTimeInterval: 0.015)
        }
        for seq in UInt32(0)..<24 {
            let pkt = makeSoundCastPacket(streamID: 88, seq: seq)
            t1.sendSoundCast(pkt); t2.sendSoundCast(pkt)
            Thread.sleep(forTimeInterval: 0.005)
        }

        let ok = waitUntilBackground(timeout: 6.0) {
            lock.lock(); let pongs = t1Pong && t2Pong; let tel = gotTelemetry; lock.unlock()
            let dnOK = dns.allSatisfy { d in
                d.lock.lock(); defer { d.lock.unlock() }
                return d.frames >= 10 && d.minW >= 1920 && d.errors == 0 && d.audio >= 20 && d.locks >= 1
            }
            return pongs && tel && dnOK
        }
        assertTrue(ok, "Live StudentAppAlpha --relay 1->2->4 A/V, control, or telemetry check failed")
        t1.send(CommandMessage(type: .unlock))
        t2.send(CommandMessage(type: .unlock))
    }

    // MARK: - Test 13: Live StudentAppAlpha --relay Loop Rejection

    static func testLiveStudentAppAlphaRelayLoopRejection() throws {
        let port = allocateFreeTCPPort()
        assertTrue(port > 0, "Failed to allocate port")
        let proc = try launchStudentAlpha(args: ["--relay", "--port", "\(port)", "--student-name", "M2-LoopTarget", "--silent-speaker"])
        defer { terminateProcess(proc) }
        assertTrue(waitForLocalTCPListen(port: port, timeout: 6.0), "Live relay failed to listen")

        let q = DispatchQueue(label: "m2.test.live.loop")
        let rogue = PeerConnection(connectTo: "127.0.0.1", port: port, commandQueue: q)
        let lock = NSLock()
        var rejected = false
        var closed = false
        rogue.onCommand = { msg in
            if msg.isLoopRejected { lock.lock(); rejected = true; lock.unlock() }
        }
        rogue.onConnectionLost = {
            lock.lock(); closed = true; lock.unlock()
        }
        rogue.start()
        defer { rogue.close() }
        rogue.send(CommandMessage.hello(role: .relay, senderID: "rogue-2", senderName: "Rogue2"))

        assertTrue(waitUntilBackground(timeout: 4.0) {
            lock.lock(); defer { lock.unlock() }
            return rejected && closed
        }, "Live StudentAppAlpha --relay must send loop-rejected and close rogue relay")
    }

    // MARK: - Test 14: Live StudentAppAlpha --relay-downstream Outbound

    static func testLiveStudentAppAlphaRelayOutboundAssign() throws {
        let sPort = allocateFreeTCPPort()
        let rPort = allocateFreeTCPPort()
        assertTrue(sPort > 0 && rPort > 0, "Failed to allocate ports")

        let stuProc = try launchStudentAlpha(args: ["--port", "\(sPort)", "--student-name", "M2-OutStu", "--silent-speaker"])
        defer { terminateProcess(stuProc) }
        assertTrue(waitForLocalTCPListen(port: sPort, timeout: 6.0), "Live StudentAppAlpha downstream failed to listen")

        let relayProc = try launchStudentAlpha(args: [
            "--relay",
            "--port", "\(rPort)",
            "--relay-downstream", "127.0.0.1:\(sPort)",
            "--student-name", "M2-OutRelay",
            "--silent-speaker"
        ])
        defer { terminateProcess(relayProc) }
        assertTrue(waitForLocalTCPListen(port: rPort, timeout: 6.0), "Live relay failed to listen")

        // Give relay outbound dial a moment to complete handshake with M2-OutStu
        Thread.sleep(forTimeInterval: 0.6)

        let q = DispatchQueue(label: "m2.test.live.outbound")
        let teacher = PeerConnection(connectTo: "127.0.0.1", port: rPort, commandQueue: q)
        let lock = NSLock()
        var acked = false
        var gotPong = false
        var downCount = 0

        teacher.onCommand = { msg in
            lock.lock()
            if msg.type == .helloAck { acked = true }
            if msg.type == .pong && msg.payload == "out-ping" { gotPong = true }
            if msg.type == .relayTelemetry,
               let tel = CommandMessage.decodeJSONPayload(RelayTelemetryPayload.self, from: msg.payload) {
                downCount = max(downCount, tel.downstreamCount)
            }
            lock.unlock()
        }
        teacher.start()
        defer { teacher.close() }
        teacher.send(CommandMessage.hello(role: .teacher, senderID: "t-out", senderName: "TeacherOut"))
        assertTrue(waitUntilBackground(timeout: 3.0) { lock.lock(); defer { lock.unlock() }; return acked }, "Teacher ack failed")

        teacher.send(CommandMessage(type: .streamStart, payload: "unicast"))
        let frames = try encodeSynthetic1080pFrames(count: 6)
        for f in frames {
            let packed = PeerConnection.packWireFrame(f.fzhv)
            teacher.sendPrepackedFrame(packed.wireData, isKeyframe: packed.isKeyframe, isH264: packed.isH264)
            Thread.sleep(forTimeInterval: 0.015)
        }
        for seq in UInt32(0)..<10 {
            teacher.sendSoundCast(makeSoundCastPacket(streamID: 99, seq: seq))
            Thread.sleep(forTimeInterval: 0.005)
        }
        teacher.send(CommandMessage(type: .ping, payload: "out-ping"))

        let ok = waitUntilBackground(timeout: 5.0) {
            lock.lock(); defer { lock.unlock() }
            return gotPong && downCount >= 1
        }
        assertTrue(ok, "Outbound --relay-downstream student should proxy pong back and register downstreamCount >= 1")
    }
}
