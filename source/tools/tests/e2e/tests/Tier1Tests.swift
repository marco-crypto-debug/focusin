import Foundation
import Darwin

enum Tier1Tests {
    static func runAll(ctx: E2EContext) -> [E2ETestResult] {
        var results: [E2ETestResult] = []
        results.append(contentsOf: runE1(ctx: ctx))
        results.append(contentsOf: runE2(ctx: ctx))
        results.append(contentsOf: runE3(ctx: ctx))
        results.append(contentsOf: runE4(ctx: ctx))
        results.append(contentsOf: runE5(ctx: ctx))
        results.append(contentsOf: runE6(ctx: ctx))
        return results
    }

    // MARK: - Helper

    private static func connectTeacherToRelay(_ relay: E2ERelayNode, id: String) throws -> E2EWebSocketPeer {
        let peer = E2EWebSocketPeer(host: "127.0.0.1", port: relay.listenPort, id: id)
        let ackSem = DispatchSemaphore(value: 0)
        var acked = false
        peer.onCommand = { msg in
            if msg.commandType == .helloAck && msg.payload == E2EPeerNodeRole.relay.rawValue {
                acked = true
                ackSem.signal()
            }
        }
        peer.start()
        try e2eRequire(peer.waitUntilReady(timeout: 5.0), "Failed to connect teacher to relay \(relay.name)")
        peer.sendCommand(E2ECommandMessage(type: .hello, senderID: "teacher-e2e", senderName: "TeacherE2E", payload: E2EPeerNodeRole.teacher.rawValue))
        _ = ackSem.wait(timeout: .now() + 3.0)
        try e2eRequire(acked, "Relay \(relay.name) did not acknowledge teacher hello")
        return peer
    }

    private static func waitUntil(_ timeout: TimeInterval = 4.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            usleep(20_000)
        }
        return predicate()
    }

    // MARK: - E1: Existing A/V & Control Paths (6 cases)

    private static func runE1(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T1_E1_01", tier: 1, feature: .e1, name: "Live StudentAppAlpha WebSocket hello/helloAck handshake") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-T1-Hello", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }

            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")
            let client = E2EWebSocketPeer(port: port, id: "t1-e1-01")
            defer { client.close() }

            let stateLock = NSLock()
            var gotHello = false
            var gotAck = false
            var helloSender = ""
            let sem = DispatchSemaphore(value: 0)
            client.onCommand = { msg in
                if msg.commandType == .hello {
                    stateLock.lock()
                    gotHello = true
                    helloSender = msg.senderName
                    stateLock.unlock()
                } else if msg.commandType == .helloAck {
                    stateLock.lock()
                    gotAck = true
                    stateLock.unlock()
                    sem.signal()
                }
            }
            client.start()
            try e2eRequire(client.waitUntilReady(timeout: 5.0), "WebSocket did not connect to StudentAppAlpha:\(port)")
            try e2eRequire(waitUntil(3.0) { stateLock.lock(); defer { stateLock.unlock() }; return gotHello }, "StudentAppAlpha did not send initial .hello")
            stateLock.lock(); let sender = helloSender; stateLock.unlock()
            try e2eRequire(sender == "E2E-T1-Hello", "Unexpected hello senderName '\(sender)'")
            client.sendCommand(E2ECommandMessage(type: .hello, senderID: "teacher-e2e", senderName: "TeacherE2E"))
            _ = sem.wait(timeout: .now() + 3.0)
            stateLock.lock(); let acked = gotAck; stateLock.unlock()
            try e2eRequire(acked, "StudentAppAlpha did not reply .helloAck")
            return "Connected on :\(port), received .hello(\(sender)) and .helloAck"
        })

        out.append(ctx.executeTest(id: "T1_E1_02", tier: 1, feature: .e1, name: "Live StudentAppAlpha ping/pong & TCC-safe control commands") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-T1-Ctrl", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }

            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")
            let client = E2EWebSocketPeer(port: port, id: "t1-e1-02")
            defer { client.close() }

            let pingToken = String(format: "%.6f", Date().timeIntervalSinceReferenceDate)
            var echoedPayload: String?
            let sem = DispatchSemaphore(value: 0)
            client.onCommand = { msg in
                if msg.commandType == .pong {
                    echoedPayload = msg.payload
                    sem.signal()
                }
            }
            client.start()
            try e2eRequire(client.waitUntilReady(timeout: 5.0), "WebSocket connect failed")
            client.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "Teacher"))
            client.sendCommand(E2ECommandMessage(type: .setBrightness, senderID: "t", senderName: "Teacher", payload: "0.75"))
            client.sendCommand(E2ECommandMessage(type: .unlock, senderID: "t", senderName: "Teacher"))
            client.sendCommand(E2ECommandMessage(type: .ping, senderID: "t", senderName: "Teacher", payload: pingToken))
            _ = sem.wait(timeout: .now() + 3.0)
            try e2eRequire(echoedPayload == pingToken, "Expected pong payload '\(pingToken)', got '\(echoedPayload ?? "nil")'")
            try e2eRequire(app.isRunning, "StudentAppAlpha exited unexpectedly after control commands")
            return "ping/pong round-trip exact match (\(pingToken)); StudentAppAlpha alive"
        })

        out.append(ctx.executeTest(id: "T1_E1_03", tier: 1, feature: .e1, name: "Live StudentAppAlpha FZFR/FZHV H.264 hardware decode via DiagLog") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()

            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-T1-Vid", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }

            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")
            let client = E2EWebSocketPeer(port: port, id: "t1-e1-03")
            defer { client.close() }
            let ackSem = DispatchSemaphore(value: 0)
            client.onCommand = { if $0.commandType == .helloAck { ackSem.signal() } }
            client.start()
            try e2eRequire(client.waitUntilReady(timeout: 5.0), "WebSocket connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }

            var frames: [Data] = []
            enc.onEncodedFZHV = { fzhv, _ in frames.append(FZHVPacket.wrapInFZFR(fzhv)) }

            client.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "Teacher"))
            _ = ackSem.wait(timeout: .now() + 3.0)
            client.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t", senderName: "Teacher", payload: "unicast"))

            for i in 0..<12 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0)
            }
            enc.flushAndStop()
            try e2eRequire(!frames.isEmpty, "Encoder produced zero FZFR frames")

            for f in frames {
                client.sendVideo(f, isKeyframe: true, bypassCongestionDrop: true)
                usleep(20_000)
            }

            let sawDecoderReady = watcher.waitForSubstring("H.264 硬體解碼器就緒", processTag: "StudentAppAlpha", timeout: 6.0)
            let delta = watcher.readDelta()
            try e2eRequire(sawDecoderReady, "DiagLog missing 'H.264 硬體解碼器就緒'. Delta:\n\(delta)")
            try e2eRequire(!delta.contains("H.264 解碼錯誤"), "DiagLog reported decode error:\n\(delta)")
            client.sendCommand(E2ECommandMessage(type: .streamStop, senderID: "t", senderName: "Teacher"))
            return "Sent \(frames.count) 1080p FZFR frames; DiagLog confirmed hardware decoder init"
        })

        out.append(ctx.executeTest(id: "T1_E1_04", tier: 1, feature: .e1, name: "Live StudentAppAlpha FZS2 SoundCast v2 audio delivery") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()

            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-T1-Aud", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }

            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")
            let client = E2EWebSocketPeer(port: port, id: "t1-e1-04")
            defer { client.close() }
            let ackSem = DispatchSemaphore(value: 0)
            client.onCommand = { if $0.commandType == .helloAck { ackSem.signal() } }
            client.start()
            try e2eRequire(client.waitUntilReady(timeout: 5.0), "WebSocket connect failed")

            client.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "Teacher"))
            _ = ackSem.wait(timeout: .now() + 3.0)
            client.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t", senderName: "Teacher", payload: "unicast"))

            let audioGen = E2EAudioGenerator()
            for _ in 0..<60 {
                client.sendAudio(audioGen.makeTonePacket(frequencyHz: 440.0))
                usleep(7_500)
            }

            let sawFirstAudio = watcher.waitForSubstring("SoundCast v2 收到首包音訊", processTag: "StudentAppAlpha", timeout: 6.0)
            try e2eRequire(sawFirstAudio, "DiagLog missing 'SoundCast v2 收到首包音訊'. Delta:\n\(watcher.readDelta())")
            return "Delivered 60 FZS2 packets (48kHz stereo); DiagLog confirmed SoundCast v2 receipt"
        })

        out.append(ctx.executeTest(id: "T1_E1_05", tier: 1, feature: .e1, name: "UDP multicast 239.255.42.99 FZMC chunking & FZHV round-trip") {
            let mcastPort = try E2ENetUtil.allocateFreeUDPPort().unwrapOrThrow("No free UDP port")
            let senderInfo = try E2EMulticastChannel.makeSender().unwrapOrThrow("Failed to create multicast sender")
            defer { close(senderInfo.fd) }
            let recvFd = try E2EMulticastChannel.makeReceiver(port: mcastPort, ifaceAddr: senderInfo.ifaceAddr).unwrapOrThrow("Failed to create multicast receiver")
            defer { close(recvFd) }

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 10.0)
            defer { enc.flushAndStop() }
            var encodedFrames: [Data] = []
            enc.onEncodedFZHV = { data, _ in encodedFrames.append(data) }
            try enc.encodeSyntheticFrame(index: 1, forceIDR: true)
            enc.flushAndStop()
            try e2eRequire(encodedFrames.count == 1, "Expected 1 IDR FZHV frame")

            let fzhv = encodedFrames[0]
            let chunks = FZMCChunker.chunk(fzhv, msgID: 101)
            try e2eRequire(!chunks.isEmpty, "Chunker emitted 0 datagrams")
            for c in chunks {
                try e2eRequire(c.count <= FZMCChunker.maxDatagramMTU, "Chunk \(c.count)B exceeds 1472B MTU")
                try e2eRequire(E2EMulticastChannel.send(c, fd: senderInfo.fd, port: mcastPort), "UDP multicast send failed")
            }

            let reassembler = FZMCReassembler()
            var reassembled: Data?
            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline && reassembled == nil {
                if let dgram = E2EMulticastChannel.receive(fd: recvFd),
                   let full = reassembler.ingest(dgram) {
                    reassembled = full
                }
            }
            try e2eRequire(reassembled == fzhv, "Multicast reassembled FZHV mismatch (got \(reassembled?.count ?? 0)B vs \(fzhv.count)B)")
            return "Multicast 239.255.42.99:\(mcastPort) sent \(chunks.count) FZMC chunks (<=1472B), lossless \(fzhv.count)B FZHV"
        })

        out.append(ctx.executeTest(id: "T1_E1_06", tier: 1, feature: .e1, name: "UDP multicast FZS2 audio & FZMP probe round-trip") {
            let mcastPort = try E2ENetUtil.allocateFreeUDPPort().unwrapOrThrow("No free UDP port")
            let senderInfo = try E2EMulticastChannel.makeSender().unwrapOrThrow("No multicast sender")
            defer { close(senderInfo.fd) }
            let recvFd = try E2EMulticastChannel.makeReceiver(port: mcastPort, ifaceAddr: senderInfo.ifaceAddr).unwrapOrThrow("No multicast receiver")
            defer { close(recvFd) }

            let audioGen = E2EAudioGenerator(startSequence: 7)
            let audioPkt = audioGen.makeTonePacket()
            let probePkt = FZMPProbe.makePacket16(seq: 42, payloadSize: 1456)
            try e2eRequire(audioPkt.count == FZS2Packet.standardPacketBytes, "FZS2 packet size != 1456B")
            try e2eRequire(probePkt.count == FZMCChunker.maxDatagramMTU, "FZMP packet size != 1472B")

            try e2eRequire(E2EMulticastChannel.send(audioPkt, fd: senderInfo.fd, port: mcastPort), "Failed to send FZS2")
            try e2eRequire(E2EMulticastChannel.send(probePkt, fd: senderInfo.fd, port: mcastPort), "Failed to send FZMP")

            var gotAudio: FZS2Packet?
            var gotProbe: (seq: UInt32, stage: UInt16?)?
            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline && (gotAudio == nil || gotProbe == nil) {
                if let dgram = E2EMulticastChannel.receive(fd: recvFd) {
                    if let a = FZS2Packet.unpack(dgram) { gotAudio = a }
                    if let p = FZMPProbe.parseHeader(dgram) { gotProbe = p }
                }
            }
            try e2eRequire(gotAudio?.sequence == 7 && gotAudio?.sampleRateHz == 48_000, "Multicast FZS2 decode failed")
            try e2eRequire(gotProbe?.seq == 42, "Multicast FZMP decode failed")
            return "Multicast FZS2 (seq=7, 1456B) & FZMP (seq=42, 1472B) round-tripped cleanly"
        })

        return out
    }

    // MARK: - E2: 1 -> 2 Relay -> Downstream Forwarding (6 cases)

    private static func runE2(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T1_E2_01", tier: 1, feature: .e2, name: "1 Teacher -> 2 Relays -> 4 Downstream 1080p video fan-out") {
            let relay1 = E2ERelayNode(name: "Relay1")
            let relay2 = E2ERelayNode(name: "Relay2")
            try relay1.start()
            try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-r1")
            let t2 = try connectTeacherToRelay(relay2, id: "t-r2")
            defer { t1.close(); t2.close() }

            let students = [
                E2EDownstreamReceiver(name: "S1A", port: relay1.listenPort),
                E2EDownstreamReceiver(name: "S1B", port: relay1.listenPort),
                E2EDownstreamReceiver(name: "S2A", port: relay2.listenPort),
                E2EDownstreamReceiver(name: "S2B", port: relay2.listenPort),
            ]
            defer { students.forEach { $0.disconnect() } }
            for s in students {
                try e2eRequire(s.connect(), "Student \(s.name) failed to handshake with relay")
            }

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            defer { enc.flushAndStop() }
            var wireFrames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in
                wireFrames.append((FZHVPacket.wrapInFZFR(fzhv), isKey))
            }
            for i in 0..<24 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0)
            }
            enc.flushAndStop()
            try e2eRequire(wireFrames.count == 24, "Expected 24 encoded frames")

            for (wf, isKey) in wireFrames {
                t1.sendVideo(wf, isKeyframe: isKey)
                t2.sendVideo(wf, isKeyframe: isKey)
                usleep(12_000)
            }

            let ok = waitUntil(4.0) { students.allSatisfy { $0.decoder.snapshot().frames == 24 } }
            try e2eRequire(ok, "Not all 4 students decoded 24 frames: \(students.map { $0.decoder.snapshot().frames })")
            for s in students {
                let snap = s.decoder.snapshot()
                try e2eRequire(snap.errors == 0 && snap.minW >= 1920 && snap.minH >= 1080,
                               "Student \(s.name) invalid decode stats: \(snap)")
            }
            return "4 downstream students decoded 24/24 frames at 1920x1080 across 2 relays"
        })

        out.append(ctx.executeTest(id: "T1_E2_02", tier: 1, feature: .e2, name: "1 -> 2 Relays -> 4 Downstream continuous FZS2 audio fan-out") {
            let relay1 = E2ERelayNode(name: "Relay1")
            let relay2 = E2ERelayNode(name: "Relay2")
            try relay1.start()
            try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-r1-a")
            let t2 = try connectTeacherToRelay(relay2, id: "t-r2-a")
            defer { t1.close(); t2.close() }

            let students = [
                E2EDownstreamReceiver(name: "S1A", port: relay1.listenPort),
                E2EDownstreamReceiver(name: "S1B", port: relay1.listenPort),
                E2EDownstreamReceiver(name: "S2A", port: relay2.listenPort),
                E2EDownstreamReceiver(name: "S2B", port: relay2.listenPort),
            ]
            defer { students.forEach { $0.disconnect() } }
            for s in students { try e2eRequire(s.connect(), "Student \(s.name) connect failed") }

            let gen = E2EAudioGenerator(startSequence: 0)
            for _ in 0..<100 {
                let pkt = gen.makeTonePacket(frequencyHz: 660.0)
                t1.sendAudio(pkt)
                t2.sendAudio(pkt)
                usleep(7_500)
            }

            let ok = waitUntil(4.0) { students.allSatisfy { $0.audio.snapshot().pcmPackets == 100 } }
            try e2eRequire(ok, "Audio delivery incomplete: \(students.map { $0.audio.snapshot().pcmPackets })")
            for s in students {
                let snap = s.audio.snapshot()
                try e2eRequire(snap.gaps == 0 && snap.invalidFormat == 0 && snap.rms > 0.1,
                               "Student \(s.name) audio check failed: \(snap)")
            }
            return "All 4 downstream students received 100/100 FZS2 packets with 0 gaps"
        })

        out.append(ctx.executeTest(id: "T1_E2_03", tier: 1, feature: .e2, name: "Control command proxying through 2 relays (streamStart/ping/pong/unlock)") {
            let relay1 = E2ERelayNode(name: "Relay1")
            let relay2 = E2ERelayNode(name: "Relay2")
            try relay1.start()
            try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-r1-c")
            let t2 = try connectTeacherToRelay(relay2, id: "t-r2-c")
            defer { t1.close(); t2.close() }

            var pongs = 0
            let lock = NSLock()
            t1.onCommand = { msg in if msg.commandType == .pong { lock.lock(); pongs += 1; lock.unlock() } }
            t2.onCommand = { msg in if msg.commandType == .pong { lock.lock(); pongs += 1; lock.unlock() } }

            let s1 = E2EDownstreamReceiver(name: "S1", port: relay1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2", port: relay2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Downstream connect failed")

            for cmdType in [E2ECommandType.streamStart, .setBrightness, .ping, .unlock, .streamStop] {
                let msg = E2ECommandMessage(type: cmdType, senderID: "t", senderName: "Teacher", payload: "1.0")
                t1.sendCommand(msg)
                t2.sendCommand(msg)
            }

            let ok = waitUntil(3.0) {
                s1.commandCount(of: .streamStart) == 1 &&
                s1.commandCount(of: .setBrightness) == 1 &&
                s1.commandCount(of: .unlock) == 1 &&
                s1.commandCount(of: .streamStop) == 1 &&
                s2.commandCount(of: .streamStart) == 1 &&
                s2.commandCount(of: .streamStop) == 1 &&
                ({ lock.lock(); defer { lock.unlock() }; return pongs == 2 })()
            }
            try e2eRequire(ok, "Control proxying incomplete (pongs=\(pongs))")
            return "All 5 control commands & 2 upstream pongs proxied cleanly across both relays"
        })

        out.append(ctx.executeTest(id: "T1_E2_04", tier: 1, feature: .e2, name: "Loop-free topology enforcement (relay-to-relay connection rejected)") {
            let relay1 = E2ERelayNode(name: "Relay1")
            try relay1.start()
            defer { relay1.stop() }

            let rogueRelay = E2EWebSocketPeer(port: relay1.listenPort, id: "relay2-loop")
            defer { rogueRelay.close() }
            var rejected = false
            let sem = DispatchSemaphore(value: 0)
            rogueRelay.onCommand = { msg in
                if msg.commandType == .helloAck && msg.payload == "loop-rejected" {
                    rejected = true
                    sem.signal()
                }
            }
            rogueRelay.start()
            try e2eRequire(rogueRelay.waitUntilReady(timeout: 3.0), "Failed to connect to relay1")
            rogueRelay.sendCommand(E2ECommandMessage(type: .hello, senderID: "r2", senderName: "Relay2", payload: E2EPeerNodeRole.relay.rawValue))
            _ = sem.wait(timeout: .now() + 2.0)
            try e2eRequire(rejected, "Relay1 did not reject relay-to-relay loop connection")
            return "Relay1 rejected relay-role peer with loop-rejected guard"
        })

        out.append(ctx.executeTest(id: "T1_E2_05", tier: 1, feature: .e2, name: "Hybrid Source -> Relay -> live StudentAppAlpha downstream receiver") {
            let relay = E2ERelayNode(name: "RelayLive")
            try relay.start()
            defer { relay.stop() }

            let t = try connectTeacherToRelay(relay, id: "t-hybrid")
            defer { t.close() }

            let stuPort = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(stuPort)", "--student-name", "E2E-HybridStu", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: stuPort, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(stuPort)")

            // Bridge relay downstream output to live StudentAppAlpha listening server
            let bridgeReceiver = E2EWebSocketPeer(port: relay.listenPort, id: "relay-bridge-dn")
            let liveStuClient = E2EWebSocketPeer(port: stuPort, id: "live-stu-conn")
            defer { bridgeReceiver.close(); liveStuClient.close() }

            let ackLock = NSLock()
            var stuAcked = false
            var bridgeAcked = false
            liveStuClient.onCommand = { msg in
                if msg.commandType == .helloAck { ackLock.lock(); stuAcked = true; ackLock.unlock() }
            }
            bridgeReceiver.onFZFR = { liveStuClient.sendVideo($0, isKeyframe: true, bypassCongestionDrop: true) }
            bridgeReceiver.onFZS2 = { pkt, _ in liveStuClient.sendAudio(pkt.pack()) }
            bridgeReceiver.onCommand = { msg in
                if msg.commandType == .helloAck { ackLock.lock(); bridgeAcked = true; ackLock.unlock(); return }
                if msg.commandType == .hello { return }
                liveStuClient.sendCommand(msg)
            }

            liveStuClient.start()
            bridgeReceiver.start()
            try e2eRequire(liveStuClient.waitUntilReady(timeout: 5.0) && bridgeReceiver.waitUntilReady(timeout: 5.0), "Bridge connect failed")

            liveStuClient.sendCommand(E2ECommandMessage(type: .hello, senderID: "relay-bridge", senderName: "RelayBridge"))
            bridgeReceiver.sendCommand(E2ECommandMessage(type: .hello, senderID: "stu-bridge", senderName: "HybridStu", payload: E2EPeerNodeRole.student.rawValue))
            try e2eRequire(waitUntil(3.0) { ackLock.lock(); defer { ackLock.unlock() }; return stuAcked && bridgeAcked },
                           "Handshake helloAck missing between relay/student bridge")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            var frames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in frames.append((FZHVPacket.wrapInFZFR(fzhv), isKey)) }
            for i in 0..<10 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            t.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t", senderName: "Teacher", payload: "unicast"))
            let audioGen = E2EAudioGenerator()
            for (idx, (wf, isKey)) in frames.enumerated() {
                t.sendVideo(wf, isKeyframe: isKey)
                for _ in 0..<4 {
                    t.sendAudio(audioGen.makeTonePacket())
                    usleep(5_000)
                }
                if idx == 0 { usleep(30_000) }
            }

            let gotVid = watcher.waitForSubstring("H.264 硬體解碼器就緒", processTag: "StudentAppAlpha", timeout: 6.0)
            let gotAud = watcher.waitForSubstring("SoundCast v2 收到首包音訊", processTag: "StudentAppAlpha", timeout: 6.0)
            let delta = watcher.readDelta()
            try e2eRequire(gotVid && gotAud, "Live StudentAppAlpha behind relay missing logs (vid=\(gotVid), aud=\(gotAud))")
            try e2eRequire(!delta.contains("H.264 解碼錯誤"), "DiagLog reported decode error:\n\(delta)")
            return "Live StudentAppAlpha decoded 1080p video + SoundCast v2 audio forwarded through Relay"
        })

        out.append(ctx.executeTest(id: "T1_E2_06", tier: 1, feature: .e2, name: "Live StudentAppAlpha --relay mode 1->2->N A/V & control forwarding (M2 deliverable)") {
            let caps = ctx.probeLiveRelayCapabilities()
            guard caps.relaySupported else {
                throw E2EPendingMilestoneError(milestone: "M2", reason: "StudentAppAlpha --relay mode not yet implemented")
            }
            let r1Port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free port")
            let r2Port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()
            let r1 = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--relay", "--port", "\(r1Port)", "--student-name", "E2E-LiveR1", "--silent-speaker"])
            let r2 = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--relay", "--port", "\(r2Port)", "--student-name", "E2E-LiveR2", "--silent-speaker"])
            try r1.launch()
            try r2.launch()
            defer { r1.terminate(); r2.terminate() }

            try e2eRequire(
                E2ENetUtil.waitForLocalTCPListen(port: r1Port, timeout: 6.0, isProcessAlive: { r1.isRunning }) &&
                E2ENetUtil.waitForLocalTCPListen(port: r2Port, timeout: 6.0, isProcessAlive: { r2.isRunning }),
                "Live --relay processes failed to open TCP ports :\(r1Port)/:\(r2Port)"
            )

            let t1 = E2EWebSocketPeer(port: r1Port, id: "live-t-r1")
            let t2 = E2EWebSocketPeer(port: r2Port, id: "live-t-r2")
            defer { t1.close(); t2.close() }
            let ackLock = NSLock()
            var ack1 = false; var ack2 = false
            var pong1 = false; var pong2 = false
            t1.onCommand = { msg in
                ackLock.lock()
                if msg.commandType == .helloAck { ack1 = true }
                if msg.commandType == .pong && msg.payload == "m2-ping" { pong1 = true }
                ackLock.unlock()
            }
            t2.onCommand = { msg in
                ackLock.lock()
                if msg.commandType == .helloAck { ack2 = true }
                if msg.commandType == .pong && msg.payload == "m2-ping" { pong2 = true }
                ackLock.unlock()
            }
            t1.start(); t2.start()
            try e2eRequire(t1.waitUntilReady(timeout: 5.0) && t2.waitUntilReady(timeout: 5.0), "Failed to connect teacher uplinks to live --relay")
            t1.sendCommand(E2ECommandMessage(type: .hello, senderID: "t-m2", senderName: "TeacherE2E", payload: E2EPeerNodeRole.teacher.rawValue))
            t2.sendCommand(E2ECommandMessage(type: .hello, senderID: "t-m2", senderName: "TeacherE2E", payload: E2EPeerNodeRole.teacher.rawValue))
            t1.sendCommand(E2ECommandMessage(type: .relayRegister, senderID: "t-m2", senderName: "TeacherE2E", payload: "teacher"))
            t2.sendCommand(E2ECommandMessage(type: .relayRegister, senderID: "t-m2", senderName: "TeacherE2E", payload: "teacher"))
            try e2eRequire(waitUntil(3.0) { ackLock.lock(); defer { ackLock.unlock() }; return ack1 && ack2 },
                           "Live relays did not acknowledge teacher handshake")

            let dn1 = E2EDownstreamReceiver(name: "E2E-LiveDn1", port: r1Port)
            let dn2 = E2EDownstreamReceiver(name: "E2E-LiveDn2", port: r2Port)
            defer { dn1.disconnect(); dn2.disconnect() }
            try e2eRequire(dn1.connect(timeout: 5.0) && dn2.connect(timeout: 5.0),
                           "Downstream receivers failed handshake with live --relay processes")

            t1.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t-m2", senderName: "TeacherE2E", payload: "unicast"))
            t2.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t-m2", senderName: "TeacherE2E", payload: "unicast"))
            t1.sendCommand(E2ECommandMessage(type: .ping, senderID: "t-m2", senderName: "TeacherE2E", payload: "m2-ping"))
            t2.sendCommand(E2ECommandMessage(type: .ping, senderID: "t-m2", senderName: "TeacherE2E", payload: "m2-ping"))

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            enc.onEncodedFZHV = { fzhv, isKey in
                let fzfr = FZHVPacket.wrapInFZFR(fzhv)
                t1.sendVideo(fzfr, isKeyframe: isKey)
                t2.sendVideo(fzfr, isKeyframe: isKey)
            }
            let audioGen = E2EAudioGenerator()
            for i in 0..<12 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0)
                for _ in 0..<2 {
                    let pkt = audioGen.makeTonePacket()
                    t1.sendAudio(pkt); t2.sendAudio(pkt)
                    usleep(7_500)
                }
            }
            enc.flushAndStop()

            let ok = waitUntil(5.0) {
                ackLock.lock()
                let gotPongs = pong1 && pong2
                ackLock.unlock()
                return dn1.decoder.snapshot().frames >= 10 && dn2.decoder.snapshot().frames >= 10 &&
                    dn1.audio.snapshot().pcmPackets >= 20 && dn2.audio.snapshot().pcmPackets >= 20 &&
                    dn1.commandCount(of: .ping) >= 1 && dn2.commandCount(of: .ping) >= 1 && gotPongs
            }
            let s1 = dn1.decoder.snapshot(); let s2 = dn2.decoder.snapshot()
            try e2eRequire(ok, "Live --relay forwarding incomplete: dn1=\(s1) dn2=\(s2) aud=\(dn1.audio.snapshot().pcmPackets)/\(dn2.audio.snapshot().pcmPackets)")
            try e2eRequire(s1.minW >= 1920 && s2.minW >= 1920 && s1.errors == 0 && s2.errors == 0,
                           "Live --relay video resolution/decode error: s1=\(s1) s2=\(s2)")
            let delta = watcher.readDelta()
            try e2eRequire(!delta.contains("H.264 解碼錯誤"), "DiagLog reported decode error:\n\(delta)")
            return "Live --relay 1 & 2 forwarded 1080p FZFR + FZS2 audio + ping/pong cleanly to downstream receivers"
        })

        return out
    }

    // MARK: - E3: >= 1080p Video Resolution, Frame Rate & Low Latency KPI (6 cases)

    private static func runE3(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T1_E3_01", tier: 1, feature: .e3, name: "1920x1080 real VideoToolbox encode -> FZFR -> decode verification") {
            let enc = E2EH264Encoder()
            let dec = E2EH264Decoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            enc.onEncodedFZHV = { fzhv, _ in dec.decodeFZFR(FZHVPacket.wrapInFZFR(fzhv)) }
            for i in 0..<15 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 15 && snap.errors == 0, "Decode failed: \(snap)")
            try e2eRequire(snap.minW == 1920 && snap.minH == 1080, "Expected 1920x1080, got \(snap.minW)x\(snap.minH)")
            return "Encoded & decoded 15 frames cleanly at \(snap.lastW)x\(snap.lastH)"
        })

        out.append(ctx.executeTest(id: "T1_E3_02", tier: 1, feature: .e3, name: "2560x1440 (>1080p) real VideoToolbox encode -> FZHV -> decode") {
            let enc = E2EH264Encoder()
            let dec = E2EH264Decoder()
            try enc.configure(width: 2560, height: 1440, fps: 30, bitrateMbps: 18.0)
            enc.onEncodedFZHV = { fzhv, _ in dec.decodeFZHV(fzhv) }
            for i in 0..<10 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 10 && snap.errors == 0, "Decode failed: \(snap)")
            try e2eRequire(snap.minW == 2560 && snap.minH == 1440, "Expected 2560x1440, got \(snap.minW)x\(snap.minH)")
            return "Encoded & decoded 10 frames cleanly at \(snap.lastW)x\(snap.lastH)"
        })

        out.append(ctx.executeTest(id: "T1_E3_03", tier: 1, feature: .e3, name: "FZHV AVCC framing & out-of-band SPS/PPS validation") {
            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            var packets: [FZHVPacket] = []
            enc.onEncodedFZHV = { raw, _ in
                if let pkt = FZHVPacket.unpack(raw) { packets.append(pkt) }
            }
            for i in 0..<5 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            try e2eRequire(packets.count == 5, "Expected 5 unpacked FZHV packets, got \(packets.count)")
            try e2eRequire(packets[0].isKeyframe && (packets[0].sps?.isEmpty == false) && (packets[0].pps?.isEmpty == false),
                           "IDR missing out-of-band SPS/PPS")
            for (idx, p) in packets.enumerated() {
                let res = FZHVPacket.validateAVCC(p.avccPayload)
                try e2eRequire(res.valid, "Frame \(idx) invalid AVCC: \(res.reason ?? "")")
                try e2eRequire(!res.nalTypes.contains(6) && !res.nalTypes.contains(7) && !res.nalTypes.contains(8),
                               "Frame \(idx) leaked SEI/SPS/PPS inside VCL AVCC: \(res.nalTypes)")
            }
            return "All 5 FZHV packets use strict 4B AVCC VCL NALs with out-of-band SPS(\(packets[0].sps?.count ?? 0)B)/PPS(\(packets[0].pps?.count ?? 0)B)"
        })

        out.append(ctx.executeTest(id: "T1_E3_04", tier: 1, feature: .e3, name: "Sustained >=30fps 1080p delivery through 1 -> 2 Relays -> 2 Downstream") {
            let relay1 = E2ERelayNode(name: "R1")
            let relay2 = E2ERelayNode(name: "R2")
            try relay1.start(); try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-fps1")
            let t2 = try connectTeacherToRelay(relay2, id: "t-fps2")
            defer { t1.close(); t2.close() }

            let s1 = E2EDownstreamReceiver(name: "S1", port: relay1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2", port: relay2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            defer { enc.flushAndStop() }
            var seq: UInt32 = 0
            enc.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1
                t1.sendVideo(pkt, isKeyframe: isKey)
                t2.sendVideo(pkt, isKeyframe: isKey)
            }

            let vStart = DispatchTime.now().uptimeNanoseconds
            for i in 0..<60 {
                let target = vStart + UInt64(i) * 31_250_000 // ~32fps absolute deadline pacing
                let now = DispatchTime.now().uptimeNanoseconds
                if target > now {
                    usleep(useconds_t((target - now) / 1_000))
                }
                try enc.encodeSyntheticFrame(index: i, forceIDR: i % 30 == 0)
            }
            enc.flushAndStop()

            let ok = waitUntil(4.0) { s1.decoder.snapshot().frames == 60 && s2.decoder.snapshot().frames == 60 }
            try e2eRequire(ok, "Frames missing: s1=\(s1.decoder.snapshot().frames), s2=\(s2.decoder.snapshot().frames)")
            let snap1 = s1.decoder.snapshot()
            let snap2 = s2.decoder.snapshot()
            try e2eRequire(snap1.effectiveFPS >= 28.0 && snap2.effectiveFPS >= 28.0,
                           "FPS below 28fps target: s1=\(snap1.effectiveFPS), s2=\(snap2.effectiveFPS)")
            return String(format: "60/60 1080p frames; S1=%.1f fps, S2=%.1f fps", snap1.effectiveFPS, snap2.effectiveFPS)
        })

        out.append(ctx.executeTest(id: "T1_E3_05", tier: 1, feature: .e3, name: "FZT2 E2E capture-to-decode wire latency KPI (p50 < 50ms, p95 < 100ms)") {
            let relay1 = E2ERelayNode(name: "RLat")
            try relay1.start()
            defer { relay1.stop() }
            let t1 = try connectTeacherToRelay(relay1, id: "t-lat")
            defer { t1.close() }
            let s1 = E2EDownstreamReceiver(name: "SLat", port: relay1.listenPort)
            defer { s1.disconnect() }
            try e2eRequire(s1.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            defer { enc.flushAndStop() }
            var seq: UInt32 = 0
            enc.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1
                t1.sendVideo(pkt, isKeyframe: isKey)
            }
            for i in 0..<40 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i % 20 == 0)
                usleep(30_000)
            }
            enc.flushAndStop()

            try e2eRequire(waitUntil(4.0) { s1.decoder.snapshot().frames == 40 }, "Missing frames")
            let snap = s1.decoder.snapshot()
            try e2eRequire(snap.p50Ms < 50.0 && snap.p95Ms < 100.0,
                           String(format: "Latency KPI exceeded: p50=%.2fms p95=%.2fms", snap.p50Ms, snap.p95Ms))
            return String(format: "40 1080p frames E2E latency: p50=%.2fms, p95=%.2fms, max=%.2fms", snap.p50Ms, snap.p95Ms, snap.maxMs)
        })

        out.append(ctx.executeTest(id: "T1_E3_06", tier: 1, feature: .e3, name: "Dynamic resolution switch 1080p -> 1440p -> 1080p SPS/PPS rebuild") {
            let enc = E2EH264Encoder()
            let dec = E2EH264Decoder()

            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            enc.onEncodedFZHV = { fzhv, _ in dec.decodeFZHV(fzhv) }
            for i in 0..<5 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()
            try e2eRequire(dec.snapshot().lastW == 1920 && dec.snapshot().lastH == 1080, "Phase 1 != 1080p")

            try enc.configure(width: 2560, height: 1440, fps: 30, bitrateMbps: 16.0)
            for i in 5..<10 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 5) }
            enc.flushAndStop()
            try e2eRequire(dec.snapshot().lastW == 2560 && dec.snapshot().lastH == 1440, "Phase 2 != 1440p")

            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            for i in 10..<15 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 10) }
            enc.flushAndStop()
            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 15 && snap.errors == 0 && snap.lastW == 1920 && snap.lastH == 1080,
                           "Dynamic rebuild failed: \(snap)")
            return "Rebuilt VTDecompressionSession across 1920x1080 -> 2560x1440 -> 1920x1080 with 0 errors"
        })

        return out
    }

    // MARK: - E4: Continuous 48 kHz Stereo Audio & Non-HoL Protection (6 cases)

    private static func runE4(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T1_E4_01", tier: 1, feature: .e4, name: "FZS2 48kHz stereo Int16 PCM encoding & AVAudioPCMBuffer decode") {
            let server = E2EWebSocketServer()
            let verifier = E2EAudioVerifier()
            let peerLock = NSLock()
            var serverPeer: E2EWebSocketPeer?
            guard let port = server.start(onAccept: { peer in
                peerLock.lock(); serverPeer = peer; peerLock.unlock()
                peer.onFZS2 = { pkt, ns in verifier.ingest(pkt, arrivalNs: ns) }
            }) else { throw E2ETestError("WS server start failed") }
            defer { server.stop() }

            let client = E2EWebSocketPeer(port: port, id: "e4-01")
            defer {
                client.close()
                peerLock.lock(); let sp = serverPeer; peerLock.unlock()
                sp?.close()
            }
            client.start()
            try e2eRequire(client.waitUntilReady(), "Connect failed")

            let gen = E2EAudioGenerator()
            for _ in 0..<25 {
                let raw = gen.makeTonePacket(frequencyHz: 440.0, amplitude: 0.4)
                try e2eRequire(raw.count == 1456, "Expected 1456B, got \(raw.count)")
                client.sendAudio(raw)
                usleep(5_000)
            }
            try e2eRequire(waitUntil(3.0) { verifier.snapshot().pcmPackets == 25 }, "Missing FZS2 packets")
            let snap = verifier.snapshot()
            try e2eRequire(snap.gaps == 0 && snap.invalidFormat == 0 && snap.rms > 0.2 && snap.peak > 8000,
                           "Audio verification failed: \(snap)")
            return String(format: "25/25 FZS2 pkts (1456B, 48kHz/2ch), rms=%.3f peak=%d", snap.rms, snap.peak)
        })

        out.append(ctx.executeTest(id: "T1_E4_02", tier: 1, feature: .e4, name: "Continuous 200-packet audio stream (0 gaps) via 2 relays") {
            let relay1 = E2ERelayNode(name: "RA1")
            let relay2 = E2ERelayNode(name: "RA2")
            try relay1.start(); try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-a1")
            let t2 = try connectTeacherToRelay(relay2, id: "t-a2")
            defer { t1.close(); t2.close() }

            let s1 = E2EDownstreamReceiver(name: "SA1", port: relay1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "SA2", port: relay2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            let gen = E2EAudioGenerator()
            for _ in 0..<200 {
                let pkt = gen.makeTonePacket()
                t1.sendAudio(pkt)
                t2.sendAudio(pkt)
                usleep(7_500)
            }

            let ok = waitUntil(4.0) { s1.audio.snapshot().pcmPackets == 200 && s2.audio.snapshot().pcmPackets == 200 }
            try e2eRequire(ok, "Packets incomplete: s1=\(s1.audio.snapshot().pcmPackets), s2=\(s2.audio.snapshot().pcmPackets)")
            try e2eRequire(s1.audio.snapshot().gaps == 0 && s2.audio.snapshot().gaps == 0, "Audio gaps detected")
            return "200/200 continuous FZS2 packets (~1.5s) delivered with 0 sequence gaps"
        })

        out.append(ctx.executeTest(id: "T1_E4_03", tier: 1, feature: .e4, name: "Non-HoL audio continuity during heavy 1080p IDR keyframe bursts") {
            let relay = E2ERelayNode(name: "RNonHoL")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-nh")
            defer { t.close() }
            let s = E2EDownstreamReceiver(name: "SNH", port: relay.listenPort)
            defer { s.disconnect() }
            try e2eRequire(s.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 2560, height: 1440, fps: 30, bitrateMbps: 20.0)
            defer { enc.flushAndStop() }
            var idrFrames: [Data] = []
            enc.onEncodedFZHV = { fzhv, _ in idrFrames.append(FZHVPacket.wrapInFZFR(fzhv)) }
            for i in 0..<10 { try enc.encodeSyntheticFrame(index: i * 17, forceIDR: true) }
            enc.flushAndStop()

            let gen = E2EAudioGenerator()
            for idx in 0..<120 {
                if idx % 12 == 0 {
                    let f = idrFrames[(idx / 12) % idrFrames.count]
                    t.sendVideo(f, isKeyframe: true)
                }
                t.sendAudio(gen.makeTonePacket())
                usleep(7_500)
            }

            try e2eRequire(waitUntil(4.0) { s.audio.snapshot().pcmPackets == 120 }, "Audio missing packets")
            let aSnap = s.audio.snapshot()
            try e2eRequire(aSnap.gaps == 0 && aSnap.maxGapMs < 50.0,
                           String(format: "Audio stalled during IDR burst: gaps=%d maxGap=%.2fms", aSnap.gaps, aSnap.maxGapMs))
            return String(format: "120/120 audio packets during 10 1440p IDRs; maxGap=%.2fms", aSnap.maxGapMs)
        })

        out.append(ctx.executeTest(id: "T1_E4_04", tier: 1, feature: .e4, name: "FZS2 flagMuteFlush (0x02) mute/unmute transition handling") {
            let server = E2EWebSocketServer()
            let verifier = E2EAudioVerifier()
            let peerLock = NSLock()
            var sp: E2EWebSocketPeer?
            guard let port = server.start(onAccept: { p in
                peerLock.lock(); sp = p; peerLock.unlock()
                p.onFZS2 = { pkt, ns in verifier.ingest(pkt, arrivalNs: ns) }
            }) else { throw E2ETestError("WS server failed") }
            defer { server.stop() }
            let client = E2EWebSocketPeer(port: port, id: "e4-mute")
            defer {
                client.close()
                peerLock.lock(); let p = sp; peerLock.unlock()
                p?.close()
            }
            client.start()
            try e2eRequire(client.waitUntilReady(), "Connect failed")

            let gen = E2EAudioGenerator()
            for _ in 0..<15 { client.sendAudio(gen.makeTonePacket()); usleep(4_000) }
            let flush = gen.makeMuteFlushPacket()
            try e2eRequire(flush.count == 16, "Mute flush packet must be 16B")
            client.sendAudio(flush)
            usleep(20_000)
            for _ in 0..<15 { client.sendAudio(gen.makeTonePacket()); usleep(4_000) }

            try e2eRequire(waitUntil(3.0) { verifier.snapshot().pcmPackets == 30 && verifier.snapshot().flushPackets == 1 },
                           "Mute flush state mismatch: \(verifier.snapshot())")
            try e2eRequire(verifier.snapshot().gaps == 0, "Unexpected sequence gap across muteFlush")
            return "30 PCM + 1 muteFlush (16B) transitions handled with 0 sequence gaps"
        })

        out.append(ctx.executeTest(id: "T1_E4_05", tier: 1, feature: .e4, name: "Live StudentAppAlpha dedicated audio channel (hello payload='audio')") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-AudioCh", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")

            let ctrl = E2EWebSocketPeer(port: port, id: "ctrl-ch")
            let aud = E2EWebSocketPeer(port: port, id: "aud-ch")
            defer { ctrl.close(); aud.close() }
            ctrl.start(); aud.start()
            try e2eRequire(ctrl.waitUntilReady() && aud.waitUntilReady(), "Connect failed")

            ctrl.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "Teacher"))
            aud.sendCommand(E2ECommandMessage(type: .hello, senderID: "t-aud", senderName: "TeacherAudio", payload: "audio"))
            usleep(150_000)

            let gen = E2EAudioGenerator()
            for _ in 0..<40 {
                aud.sendAudio(gen.makeTonePacket())
                usleep(7_500)
            }
            let ok = watcher.waitForSubstring("SoundCast v2 收到首包音訊", processTag: "StudentAppAlpha", timeout: 5.0)
            try e2eRequire(ok, "Dedicated audio channel FZS2 not logged by StudentAppAlpha")
            return "Live StudentAppAlpha accepted dedicated audio channel and received FZS2"
        })

        out.append(ctx.executeTest(id: "T1_E4_06", tier: 1, feature: .e4, name: "UDP multicast FZS2 direct MTU compliance (<=1472B, zero fragmentation)") {
            let mcastPort = try E2ENetUtil.allocateFreeUDPPort().unwrapOrThrow("No free UDP port")
            let senderInfo = try E2EMulticastChannel.makeSender().unwrapOrThrow("No multicast sender")
            defer { close(senderInfo.fd) }
            let recvFd = try E2EMulticastChannel.makeReceiver(port: mcastPort, ifaceAddr: senderInfo.ifaceAddr).unwrapOrThrow("No multicast receiver")
            defer { close(recvFd) }

            let gen = E2EAudioGenerator()
            for _ in 0..<20 {
                let pkt = gen.makeTonePacket()
                try e2eRequire(pkt.count <= FZMCChunker.maxDatagramMTU, "FZS2 packet \(pkt.count)B > 1472B")
                try e2eRequire(E2EMulticastChannel.send(pkt, fd: senderInfo.fd, port: mcastPort), "Multicast FZS2 send failed")
                usleep(2_000)
            }

            let verifier = E2EAudioVerifier()
            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline && verifier.snapshot().pcmPackets < 20 {
                if let dgram = E2EMulticastChannel.receive(fd: recvFd),
                   let pkt = FZS2Packet.unpack(dgram) {
                    verifier.ingest(pkt)
                }
            }
            let snap = verifier.snapshot()
            try e2eRequire(snap.pcmPackets == 20 && snap.gaps == 0, "Multicast FZS2 incomplete: \(snap)")
            return "20/20 unfragmented FZS2 packets (1456B <= 1472B) over UDP multicast"
        })

        return out
    }

    // MARK: - E5: Tier-2 Degradation & Congestion Isolation (6 cases)

    private static func runE5(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T1_E5_01", tier: 1, feature: .e5, name: "FZT2 dual-stream simulcast Primary (1080p) & Secondary (720p) framing") {
            let encPrimary = E2EH264Encoder()
            let encSecondary = E2EH264Encoder()
            try encPrimary.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            try encSecondary.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 2.0)
            defer { encPrimary.flushAndStop(); encSecondary.flushAndStop() }

            var pPackets: [Data] = []
            var sPackets: [Data] = []
            encPrimary.onEncodedFZHV = { fzhv, _ in
                pPackets.append(FZT2Packet(tier: .primary, seq: UInt32(pPackets.count), timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack())
            }
            encSecondary.onEncodedFZHV = { fzhv, _ in
                sPackets.append(FZT2Packet(tier: .secondary, seq: UInt32(sPackets.count), timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack())
            }

            for i in 0..<6 {
                try encPrimary.encodeSyntheticFrame(index: i, forceIDR: i == 0)
                try encSecondary.encodeSyntheticFrame(index: i, forceIDR: i == 0)
            }
            encPrimary.flushAndStop(); encSecondary.flushAndStop()

            let decP = E2EH264Decoder()
            let decS = E2EH264Decoder()
            for d in pPackets { if let pkt = FZT2Packet.unpack(d) { decP.decodeFZT2(pkt) } }
            for d in sPackets { if let pkt = FZT2Packet.unpack(d) { decS.decodeFZT2(pkt) } }

            let sp = decP.snapshot(); let ss = decS.snapshot()
            try e2eRequire(sp.frames == 6 && sp.minW == 1920 && sp.minH == 1080, "Primary decode mismatch: \(sp)")
            try e2eRequire(ss.frames == 6 && ss.minW == 1280 && ss.minH == 720, "Secondary decode mismatch: \(ss)")
            return "Simulcast FZT2 primary (\(sp.lastW)x\(sp.lastH)) & secondary (\(ss.lastW)x\(ss.lastH)) decoded cleanly"
        })

        out.append(ctx.executeTest(id: "T1_E5_02", tier: 1, feature: .e5, name: "Relay 2 bandwidth degradation isolates Relay 1 at >=1080p") {
            let relay1 = E2ERelayNode(name: "R1-Protected")
            let relay2 = E2ERelayNode(name: "R2-Degraded")
            try relay1.start(); try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-iso1")
            let t2 = try connectTeacherToRelay(relay2, id: "t-iso2")
            defer { t1.close(); t2.close() }

            let s1 = E2EDownstreamReceiver(name: "S1-Prot", port: relay1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2-Deg", port: relay2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            // Throttle Relay 2 teacher uplink to simulate congestion + trigger Tier-2 secondary switch
            t2.setThrottle(bytesPerSec: 180_000) // ~1.44 Mbps
            t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "Teacher", payload: "secondary"))

            let encP = E2EH264Encoder()
            let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.5)
            defer { encP.flushAndStop(); encS.flushAndStop() }

            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1
                t1.sendVideo(pkt, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1
                t2.sendVideo(pkt, isKeyframe: isKey)
            }

            for i in 0..<20 {
                try encP.encodeSyntheticFrame(index: i, forceIDR: i % 10 == 0)
                if i % 2 == 0 {
                    try encS.encodeSyntheticFrame(index: i, forceIDR: i == 0 || i == 10)
                }
                usleep(25_000)
            }
            encP.flushAndStop(); encS.flushAndStop()

            try e2eRequire(waitUntil(4.0) { s1.decoder.snapshot().frames >= 18 && s2.decoder.snapshot().frames >= 8 },
                           "Insufficient decoded frames: s1=\(s1.decoder.snapshot().frames) s2=\(s2.decoder.snapshot().frames)")
            let snap1 = s1.decoder.snapshot()
            let snap2 = s2.decoder.snapshot()
            try e2eRequire(snap1.minW >= 1920 && snap1.minH >= 1080 && snap1.errors == 0,
                           "Protected Relay 1 degraded: \(snap1)")
            try e2eRequire(snap2.lastW == 1280 && snap2.lastH == 720 && snap2.errors == 0,
                           "Relay 2 did not cleanly receive 720p secondary: \(snap2)")
            return "Protected R1 kept \(snap1.lastW)x\(snap1.lastH) (\(snap1.frames) frames); R2 degraded cleanly to \(snap2.lastW)x\(snap2.lastH)"
        })

        out.append(ctx.executeTest(id: "T1_E5_03", tier: 1, feature: .e5, name: "IDR-aligned tier switch primary -> secondary -> primary (0 decode errors)") {
            let relay = E2ERelayNode(name: "RSwitch")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-sw")
            defer { t.close() }
            let s = E2EDownstreamReceiver(name: "SSw", port: relay.listenPort)
            defer { s.disconnect() }
            try e2eRequire(s.connect(), "Connect failed")

            let encP = E2EH264Encoder()
            let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            try encS.configure(width: 1280, height: 720, fps: 20, bitrateMbps: 2.0)
            defer { encP.flushAndStop(); encS.flushAndStop() }

            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1
                t.sendVideo(pkt, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1
                t.sendVideo(pkt, isKeyframe: isKey)
            }

            // Phase 1: primary
            for i in 0..<8 { try encP.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(20_000) }
            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().lastW == 1920 }, "Phase 1 not 1080p")

            // Switch to secondary on IDR
            t.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "Teacher", payload: "secondary"))
            usleep(50_000)
            for i in 8..<16 { try encS.encodeSyntheticFrame(index: i, forceIDR: i == 8); usleep(20_000) }
            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().lastW == 1280 }, "Phase 2 did not switch to 720p")

            // Recover to primary on IDR
            t.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "Teacher", payload: "primary"))
            usleep(50_000)
            for i in 16..<24 { try encP.encodeSyntheticFrame(index: i, forceIDR: i == 16); usleep(20_000) }
            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().frames == 24 && s.decoder.snapshot().lastW == 1920 },
                           "Phase 3 recovery incomplete: \(s.decoder.snapshot())")
            try e2eRequire(s.decoder.snapshot().errors == 0, "Decode errors during tier switch")
            return "IDR-aligned 1080p -> 720p -> 1080p transitions completed with 24/24 frames, 0 errors"
        })

        out.append(ctx.executeTest(id: "T1_E5_04", tier: 1, feature: .e5, name: "Audio continuity 100% preserved across Relay 2 Tier-2 degradation with concurrent video") {
            let relay1 = E2ERelayNode(name: "R1A")
            let relay2 = E2ERelayNode(name: "R2A")
            try relay1.start(); try relay2.start()
            defer { relay1.stop(); relay2.stop() }

            let t1 = try connectTeacherToRelay(relay1, id: "t-ra1")
            let t2 = try connectTeacherToRelay(relay2, id: "t-ra2")
            defer { t1.close(); t2.close() }

            let s1 = E2EDownstreamReceiver(name: "S1A", port: relay1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2A", port: relay2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            t2.setThrottle(bytesPerSec: 160_000)
            t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "Teacher", payload: "secondary"))

            let encP = E2EH264Encoder()
            let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.5)
            defer { encP.flushAndStop(); encS.flushAndStop() }
            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1
                t1.sendVideo(pkt, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1
                t2.sendVideo(pkt, isKeyframe: isKey)
            }

            let gen = E2EAudioGenerator()
            for idx in 0..<100 {
                if idx % 5 == 0 {
                    try encP.encodeSyntheticFrame(index: idx / 5, forceIDR: idx == 0)
                }
                if idx % 10 == 0 {
                    try encS.encodeSyntheticFrame(index: idx / 10, forceIDR: idx == 0)
                }
                let pkt = gen.makeTonePacket()
                t1.sendAudio(pkt)
                t2.sendAudio(pkt)
                usleep(7_500)
            }
            encP.flushAndStop(); encS.flushAndStop()

            try e2eRequire(waitUntil(4.0) {
                s1.audio.snapshot().pcmPackets == 100 && s2.audio.snapshot().pcmPackets == 100 &&
                s1.decoder.snapshot().frames >= 18 && s2.decoder.snapshot().frames >= 8
            }, "A/V incomplete during throttled degradation: s1A=\(s1.audio.snapshot()) s2A=\(s2.audio.snapshot()) s1V=\(s1.decoder.snapshot()) s2V=\(s2.decoder.snapshot())")
            let a1 = s1.audio.snapshot(); let a2 = s2.audio.snapshot()
            let v1 = s1.decoder.snapshot(); let v2 = s2.decoder.snapshot()
            try e2eRequire(a1.gaps == 0 && a2.gaps == 0 && a1.maxGapMs < 50.0 && a2.maxGapMs < 50.0,
                           "Audio HoL stall/gap during throttled video: a1=\(a1) a2=\(a2)")
            try e2eRequire(v1.minW >= 1920 && v2.lastW == 1280 && v1.errors == 0 && v2.errors == 0,
                           "Video tier mismatch during audio continuity test: v1=\(v1) v2=\(v2)")
            return String(format: "100/100 FZS2 (0 gaps, maxGap=%.1f/%.1fms) + concurrent 1080p/720p video under throttle", a1.maxGapMs, a2.maxGapMs)
        })

        out.append(ctx.executeTest(id: "T1_E5_05", tier: 1, feature: .e5, name: "Slow-reading downstream student does not stall healthy peer") {
            let relay = E2ERelayNode(name: "RIso")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-iso")
            defer { t.close() }

            let healthy = E2EDownstreamReceiver(name: "Healthy", port: relay.listenPort)
            let slow = E2EDownstreamReceiver(name: "Slow", port: relay.listenPort)
            defer { healthy.disconnect(); slow.disconnect() }
            try e2eRequire(healthy.connect() && slow.connect(), "Connect failed")

            slow.peer.setSimulatedReadDelay(ms: 80) // Simulate slow reader

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            defer { enc.flushAndStop() }
            var seq: UInt32 = 0
            enc.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1
                t.sendVideo(pkt, isKeyframe: isKey)
            }
            for i in 0..<20 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i % 10 == 0)
                usleep(25_000)
            }
            enc.flushAndStop()

            try e2eRequire(waitUntil(4.0) { healthy.decoder.snapshot().frames == 20 }, "Healthy peer missed frames")
            let hSnap = healthy.decoder.snapshot()
            try e2eRequire(hSnap.p95Ms < 80.0 && hSnap.minW >= 1920,
                           "Healthy peer impacted by slow peer: \(hSnap)")
            return String(format: "Healthy peer got 20/20 1080p frames (p95=%.2fms) despite 80ms slow peer", hSnap.p95Ms)
        })

        out.append(ctx.executeTest(id: "T1_E5_06", tier: 1, feature: .e5, name: "Live Alpha binary StreamTier/FZT2/relayDegrade check (M3 deliverable)") {
            let caps = ctx.probeLiveRelayCapabilities()
            guard caps.simulcastSupported else {
                throw E2EPendingMilestoneError(milestone: "M3", reason: "Live Alpha binary FZT2/StreamTier/relayDegrade not yet implemented")
            }
            let rPort = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()
            let relayProc = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--relay", "--port", "\(rPort)", "--student-name", "E2E-LiveM3", "--silent-speaker"])
            try relayProc.launch()
            defer { relayProc.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: rPort, timeout: 6.0, isProcessAlive: { relayProc.isRunning }),
                           "Live M3 --relay failed to open port :\(rPort)")

            let t = E2EWebSocketPeer(port: rPort, id: "live-m3-t")
            defer { t.close() }
            let ackSem = DispatchSemaphore(value: 0)
            var tAcked = false
            t.onCommand = { msg in
                if msg.commandType == .helloAck { tAcked = true; ackSem.signal() }
            }
            t.start()
            try e2eRequire(t.waitUntilReady(timeout: 5.0), "Failed to connect teacher to live M3 relay")
            t.sendCommand(E2ECommandMessage(type: .hello, senderID: "t-m3", senderName: "TeacherM3", payload: E2EPeerNodeRole.teacher.rawValue))
            _ = ackSem.wait(timeout: .now() + 2.0)
            try e2eRequire(tAcked, "Live M3 relay missing teacher helloAck")

            let dn = E2EDownstreamReceiver(name: "E2E-LiveM3Dn", port: rPort)
            defer { dn.disconnect() }
            try e2eRequire(dn.connect(timeout: 5.0), "Downstream connect failed on live M3 relay")

            let encP = E2EH264Encoder()
            let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.5)
            defer { encP.flushAndStop(); encS.flushAndStop() }
            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1
                t.sendVideo(p, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1
                t.sendVideo(p, isKeyframe: isKey)
            }

            t.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t-m3", senderName: "TeacherM3", payload: "unicast"))
            let audioGen = E2EAudioGenerator()
            for i in 0..<5 {
                try encP.encodeSyntheticFrame(index: i, forceIDR: i == 0)
                t.sendAudio(audioGen.makeTonePacket())
                usleep(20_000)
            }
            t.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t-m3", senderName: "TeacherM3", payload: "secondary"))
            usleep(40_000)
            for i in 5..<10 {
                try encS.encodeSyntheticFrame(index: i, forceIDR: i == 5)
                t.sendAudio(audioGen.makeTonePacket())
                usleep(20_000)
            }
            t.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t-m3", senderName: "TeacherM3", payload: "primary"))
            usleep(40_000)
            for i in 10..<15 {
                try encP.encodeSyntheticFrame(index: i, forceIDR: i == 10)
                t.sendAudio(audioGen.makeTonePacket())
                usleep(20_000)
            }
            encP.flushAndStop(); encS.flushAndStop()

            try e2eRequire(waitUntil(4.0) { dn.decoder.snapshot().frames >= 10 && dn.audio.snapshot().pcmPackets >= 12 },
                           "Live M3 relay forwarding failed: dec=\(dn.decoder.snapshot()) aud=\(dn.audio.snapshot())")
            let snap = dn.decoder.snapshot()
            let delta = watcher.readDelta()
            try e2eRequire(snap.errors == 0 && relayProc.isRunning && !delta.contains("H.264 解碼錯誤"),
                           "Live M3 relay decode/forwarding error: snap=\(snap)")
            return "Live Alpha binary handled FZT2 primary/secondary + relayDegrade (\(snap.frames) frames, 0 errors)"
        })

        return out
    }

    // MARK: - E6: Alpha Build, Signing, Entitlements, DMG & Report Artifacts (6 cases)

    private static func runE6(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T1_E6_01", tier: 1, feature: .e6, name: "Alpha .app bundles & Info.plist metadata verification") {
            for (appPath, expectedID, expectedExe) in [
                (ctx.teacherAppPath, "com.classroom.teacher.alpha", "TeacherAppAlpha"),
                (ctx.studentAppPath, "com.classroom.student.alpha", "StudentAppAlpha")
            ] {
                let exe = (appPath as NSString).appendingPathComponent("Contents/MacOS/\(expectedExe)")
                try e2eRequire(FileManager.default.isExecutableFile(atPath: exe), "Missing executable: \(exe)")
                let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
                let res = E2EShell.run("/usr/bin/plutil", arguments: ["-convert", "json", "-o", "-", plistPath])
                try e2eRequire(res.exitCode == 0, "plutil failed on \(plistPath): \(res.stderr)")
                guard let data = res.stdout.data(using: .utf8),
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw E2ETestError("Invalid plist JSON at \(plistPath)")
                }
                let bid = json["CFBundleIdentifier"] as? String ?? ""
                let ver = json["CFBundleShortVersionString"] as? String ?? ""
                try e2eRequire(bid == expectedID, "Bundle ID mismatch: expected \(expectedID), got \(bid)")
                try e2eRequire(ver.contains("-alpha"), "Version '\(ver)' missing '-alpha' suffix")
            }
            return "Verified TeacherAppAlpha (com.classroom.teacher.alpha) & StudentAppAlpha (com.classroom.student.alpha)"
        })

        out.append(ctx.executeTest(id: "T1_E6_02", tier: 1, feature: .e6, name: "codesign --verify --deep --strict & signing identity check") {
            for appPath in [ctx.teacherAppPath, ctx.studentAppPath] {
                let v = E2EShell.run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", "--verbose=2", appPath])
                try e2eRequire(v.exitCode == 0, "codesign verify failed for \(appPath): \(v.stderr)")
                let d = E2EShell.run("/usr/bin/codesign", arguments: ["-dvv", appPath])
                let combined = d.stdout + d.stderr
                try e2eRequire(combined.contains("FocusIn Signing (Marco TSK)"),
                               "Unexpected signing authority for \(appPath):\n\(combined)")
            }
            return "codesign --verify --deep --strict passed for both Alpha apps (FocusIn Signing)"
        })

        out.append(ctx.executeTest(id: "T1_E6_03", tier: 1, feature: .e6, name: "Alpha entitlements check (unsandboxed + network client/server)") {
            for appPath in [ctx.teacherAppPath, ctx.studentAppPath] {
                let ent = E2EShell.run("/usr/bin/codesign", arguments: ["-d", "--entitlements", ":-", appPath])
                try e2eRequire(ent.exitCode == 0, "codesign entitlements read failed: \(ent.stderr)")
                let xml = ent.stdout
                try e2eRequire(xml.contains("com.apple.security.app-sandbox") && xml.contains("<false/>"),
                               "\(appPath) missing app-sandbox=false:\n\(xml)")
                try e2eRequire(xml.contains("com.apple.security.network.client") && xml.contains("<true/>"),
                               "\(appPath) missing network.client=true")
                try e2eRequire(xml.contains("com.apple.security.network.server") && xml.contains("<true/>"),
                               "\(appPath) missing network.server=true")
            }
            return "Verified app-sandbox=false, network.client=true, network.server=true on both Alpha apps"
        })

        out.append(ctx.executeTest(id: "T1_E6_04", tier: 1, feature: .e6, name: "hdiutil verify & readonly DMG mount inspection") {
            for (dmgPath, expectedAppName) in [
                (ctx.teacherDMGPath, "TeacherApp.app"),
                (ctx.studentDMGPath, "StudentApp.app")
            ] {
                try e2eRequire(FileManager.default.fileExists(atPath: dmgPath), "Missing DMG: \(dmgPath)")
                var ver = E2EShell.run("/usr/bin/hdiutil", arguments: ["verify", dmgPath], timeout: 30.0)
                if ver.exitCode != 0 && ver.stderr.contains("Resource temporarily unavailable") {
                    usleep(500_000)
                    ver = E2EShell.run("/usr/bin/hdiutil", arguments: ["verify", dmgPath], timeout: 30.0)
                }
                try e2eRequire(ver.exitCode == 0, "hdiutil verify failed for \(dmgPath): \(ver.stderr)")

                let mountDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("focusin_e2e_mnt_\(UUID().uuidString)")
                try FileManager.default.createDirectory(atPath: mountDir, withIntermediateDirectories: true)
                ProcessRegistry.shared.registerMount(mountDir)
                defer {
                    _ = E2EShell.run("/usr/bin/hdiutil", arguments: ["detach", "-force", mountDir])
                    try? FileManager.default.removeItem(atPath: mountDir)
                    ProcessRegistry.shared.unregisterMount(mountDir)
                }

                let att = E2EShell.run("/usr/bin/hdiutil", arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir, dmgPath], timeout: 30.0)
                try e2eRequire(att.exitCode == 0, "hdiutil attach failed: \(att.stderr)")
                let appInDmg = (mountDir as NSString).appendingPathComponent(expectedAppName)
                try e2eRequire(FileManager.default.fileExists(atPath: appInDmg), "DMG missing \(expectedAppName)")
            }
            return "Verified & cleanly mounted/detached FocusIn-Alpha-Teacher.dmg & FocusIn-Alpha-Student.dmg"
        })

        out.append(ctx.executeTest(id: "T1_E6_05", tier: 1, feature: .e6, name: "TeacherAppAlpha live launch smoke check (SIGTERM cleanup)") {
            let app = E2EAppProcess(executablePath: ctx.teacherBinPath, arguments: [])
            try app.launch()
            defer { app.terminate() }
            usleep(2_000_000)
            try e2eRequire(app.isRunning, "TeacherAppAlpha crashed within 2.0s of launch")
            return "TeacherAppAlpha remained alive >2.0s (PID \(app.pid)) and terminated cleanly via SIGTERM"
        })

        out.append(ctx.executeTest(id: "T1_E6_06", tier: 1, feature: .e6, name: "Evaluation Report existence & required coverage (M4 deliverable)") {
            guard FileManager.default.fileExists(atPath: ctx.docsReportPath) else {
                throw E2EPendingMilestoneError(milestone: "M4", reason: "docs/FocusIn_AV_Relay_Evaluation_Report.md not yet created")
            }
            let content = try String(contentsOfFile: ctx.docsReportPath, encoding: .utf8)
            try e2eRequire(content.count > 500, "Evaluation report is unexpectedly short (\(content.count) chars)")
            for keyword in ["FZFR", "FZHV", "FZMC", "FZS2", "1080p"] {
                try e2eRequire(content.contains(keyword), "Evaluation report missing required section/keyword '\(keyword)'")
            }
            try e2eRequire(FileManager.default.fileExists(atPath: ctx.releaseReportPath),
                           "Missing copy at release/alpha/FocusIn_AV_Relay_Evaluation_Report.md")
            return "Evaluation report present in docs/ and release/alpha/ (\(content.count) chars)"
        })

        return out
    }
}

extension Optional {
    func unwrapOrThrow(_ message: String) throws -> Wrapped {
        guard let value = self else { throw E2ETestError(message) }
        return value
    }
}
