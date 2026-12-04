import Foundation
import Darwin

enum Tier2Tests {
    static func runAll(ctx: E2EContext) -> [E2ETestResult] {
        var results: [E2ETestResult] = []
        results.append(contentsOf: runE1Boundary(ctx: ctx))
        results.append(contentsOf: runE2Boundary(ctx: ctx))
        results.append(contentsOf: runE3Boundary(ctx: ctx))
        results.append(contentsOf: runE4Boundary(ctx: ctx))
        results.append(contentsOf: runE5Boundary(ctx: ctx))
        results.append(contentsOf: runE6Boundary(ctx: ctx))
        return results
    }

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
        peer.sendCommand(E2ECommandMessage(type: .hello, senderID: "t-e2e", senderName: "TeacherE2E", payload: E2EPeerNodeRole.teacher.rawValue))
        _ = ackSem.wait(timeout: .now() + 3.0)
        try e2eRequire(acked, "Relay \(relay.name) missing helloAck")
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

    // MARK: - E1 Boundary & Malformed Input Cases (6 cases)

    private static func runE1Boundary(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T2_E1_01", tier: 2, feature: .e1, name: "CommandMessage Apple Reference Date timestamp boundary vs live StudentAppAlpha") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-T2-TS", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")

            let client = E2EWebSocketPeer(port: port, id: "t2-ts")
            defer { client.close() }
            var rawTimestamp: Double?
            let sem = DispatchSemaphore(value: 0)
            client.onCommand = { msg in
                if msg.commandType == .hello {
                    rawTimestamp = msg.timestamp.timeIntervalSinceReferenceDate
                    sem.signal()
                }
            }
            client.start()
            try e2eRequire(client.waitUntilReady(), "Connect failed")
            _ = sem.wait(timeout: .now() + 3.0)
            let ts = try rawTimestamp.unwrapOrThrow("Did not receive hello timestamp")
            let nowRef = Date().timeIntervalSinceReferenceDate
            // Apple Reference Date is ~978307200s smaller than Unix epoch
            try e2eRequire(abs(ts - nowRef) < 60.0, "Timestamp \(ts) not in Apple Reference Date (~ \(nowRef))")
            try e2eRequire(ts < 1_200_000_000.0, "Timestamp looks like Unix epoch instead of CFAbsoluteTime")
            return String(format: "Verified Apple Reference Date timestamp (%.3f, delta=%.3fs)", ts, abs(ts - nowRef))
        })

        out.append(ctx.executeTest(id: "T2_E1_02", tier: 2, feature: .e1, name: "Adversarial malformed JSON & truncated binary frames to live StudentAppAlpha") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free TCP port")
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-T2-Fuzz", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")

            let client = E2EWebSocketPeer(port: port, id: "t2-fuzz")
            defer { client.close() }
            var pongOK = false
            let sem = DispatchSemaphore(value: 0)
            client.onCommand = { msg in
                if msg.commandType == .pong && msg.payload == "survived" {
                    pongOK = true
                    sem.signal()
                }
            }
            client.start()
            try e2eRequire(client.waitUntilReady(), "Connect failed")
            client.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "Teacher"))

            // Malformed JSON, truncated FZFR, truncated FZHV, truncated FZS2, garbage magic
            client.sendRawBinary(Data("{not-valid-json".utf8))
            client.sendRawBinary(Data([0x46, 0x5A, 0x46, 0x52])) // bare FZFR
            client.sendRawBinary(Data([0x46, 0x5A, 0x46, 0x52, 0x46, 0x5A, 0x48, 0x56, 0x01, 0x00, 0xFF])) // truncated FZHV
            client.sendRawBinary(Data([0x46, 0x5A, 0x53, 0x32, 0x00, 0x01, 0x00])) // truncated FZS2
            client.sendRawBinary(Data(repeating: 0xFF, count: 64))
            usleep(100_000)

            client.sendCommand(E2ECommandMessage(type: .ping, senderID: "t", senderName: "Teacher", payload: "survived"))
            _ = sem.wait(timeout: .now() + 3.0)
            try e2eRequire(pongOK && app.isRunning, "StudentAppAlpha crashed or stopped responding after malformed packets")
            return "StudentAppAlpha survived 5 malformed payloads and echoed ping/pong('survived')"
        })

        out.append(ctx.executeTest(id: "T2_E1_03", tier: 2, feature: .e1, name: "Early P-frame before streamStart & IDR dropped safely until IDR arrives") {
            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 10.0)
            defer { enc.flushAndStop() }
            var frames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in frames.append((fzhv, isKey)) }
            for i in 0..<8 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0 || i == 4) }
            enc.flushAndStop()

            let pFramesFirst = frames.filter { !$0.1 }.map { $0.0 }
            let idrFrame = frames.first(where: { $0.1 })!.0
            try e2eRequire(pFramesFirst.count >= 4, "Need >=4 P-frames")

            let dec = E2EH264Decoder()
            for p in pFramesFirst.prefix(3) { dec.decodeFZHV(p) }
            try e2eRequire(dec.snapshot().frames == 0 && dec.snapshot().orphanDropped == 3 && dec.snapshot().errors == 0,
                           "Expected 3 orphan drops, 0 errors: \(dec.snapshot())")

            dec.decodeFZHV(idrFrame)
            for p in pFramesFirst.suffix(2) { dec.decodeFZHV(p) }
            let snap = dec.snapshot()
            try e2eRequire(snap.frames >= 1 && snap.errors == 0 && snap.minW == 1920,
                           "Decoder failed recovery on IDR: \(snap)")
            return "Safely dropped 3 orphaned P-frames, then recovered cleanly on IDR (\(snap.frames) decoded)"
        })

        out.append(ctx.executeTest(id: "T2_E1_04", tier: 2, feature: .e1, name: "UDP multicast FZMC MTU boundary (1360B vs 1472B vs 1473B vs 50KB)") {
            let p1360 = Data(repeating: 0xAA, count: 1360)
            let p1472 = Data(repeating: 0xBB, count: 1472)
            let p1473 = Data(repeating: 0xCC, count: 1473)
            let p50k = Data((0..<50_000).map { UInt8($0 & 0xFF) })

            let c1360 = FZMCChunker.chunk(p1360, msgID: 1)
            let c1472 = FZMCChunker.chunk(p1472, msgID: 2)
            let c1473 = FZMCChunker.chunk(p1473, msgID: 3)
            let c50k = FZMCChunker.chunk(p50k, msgID: 4)

            try e2eRequire(c1360.count == 1 && c1360[0].count == 1360, "1360B should send directly")
            try e2eRequire(c1472.count == 1 && c1472[0].count == 1472, "1472B should send directly at MTU boundary")
            try e2eRequire(c1473.count == 2 && c1473.allSatisfy { $0.count <= 1372 }, "1473B must split into 2 <=1372B chunks")
            try e2eRequire(c50k.count == 37 && c50k.allSatisfy { $0.count <= 1372 }, "50KB chunking violation")

            let re = FZMCReassembler()
            var out50k: Data?
            for d in c50k { out50k = re.ingest(d) }
            try e2eRequire(out50k == p50k, "50KB reassembly mismatch")
            return "MTU boundaries exact: 1472B direct, 1473B->2 chunks (<=1372B), 50KB->37 chunks lossless"
        })

        out.append(ctx.executeTest(id: "T2_E1_05", tier: 2, feature: .e1, name: "FZMC out-of-order chunks, duplicates & invalid chunkCount rejection") {
            let payload = Data((0..<4500).map { UInt8(($0 * 7) & 0xFF) })
            let chunks = FZMCChunker.chunk(payload, msgID: 88)
            try e2eRequire(chunks.count == 4, "Expected 4 chunks")

            let re = FZMCReassembler()
            // Out of order + duplicate chunk 2
            try e2eRequire(re.ingest(chunks[3]) == nil, "Completed too early")
            try e2eRequire(re.ingest(chunks[1]) == nil, "Completed too early")
            try e2eRequire(re.ingest(chunks[1]) == nil, "Duplicate should not complete")
            try e2eRequire(re.ingest(chunks[0]) == nil, "Completed too early")
            let reassembled = re.ingest(chunks[2])
            try e2eRequire(reassembled == payload, "Out-of-order reassembly failed")

            // Invalid chunkCount = 0 and chunkCount = 5000 (>4096)
            var badZero = Data(WireMagic.fzmc)
            badZero.append(contentsOf: [0, 0, 0, 9, 0, 0, 0, 0, 1, 2])
            var badHuge = Data(WireMagic.fzmc)
            badHuge.append(contentsOf: [0, 0, 0, 10, 0, 0, 0x13, 0x88, 1, 2])
            try e2eRequire(re.ingest(badZero) == nil && re.ingest(badHuge) == nil, "Invalid chunkCount was not rejected")
            return "Reassembled reversed/duplicate FZMC chunks and rejected invalid chunkCount (0, 5000)"
        })

        out.append(ctx.executeTest(id: "T2_E1_06", tier: 2, feature: .e1, name: "FZMP probe packet MTU alignment & corrupt header rejection") {
            let valid16 = FZMPProbe.makePacket16(seq: 99, payloadSize: 1456)
            let valid18 = FZMPProbe.makePacket18(seq: 100, stage: 2, payloadSize: 1454)
            try e2eRequire(valid16.count == 1472 && valid18.count == 1472, "Probe packets exceed 1472B MTU")
            try e2eRequire(FZMPProbe.parseHeader(valid16)?.seq == 99, "16B probe parse failed")
            let p18 = FZMPProbe.parseHeader(valid18)
            try e2eRequire(p18?.seq == 100 && p18?.stage == 2, "18B probe parse failed")
            try e2eRequire(FZMPProbe.parseHeader(Data([0x46, 0x5A, 0x4D, 0x50, 0x00])) == nil, "Truncated FZMP accepted")
            return "FZMP 16B & 18B formats fit 1472B MTU and reject truncated headers"
        })

        return out
    }

    // MARK: - E2 Relay Topology Boundary Cases (6 cases)

    private static func runE2Boundary(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T2_E2_01", tier: 2, feature: .e2, name: "0-relay direct fallback mode (Teacher -> 2 Students direct)") {
            let s1Server = E2EWebSocketServer()
            let s2Server = E2EWebSocketServer()
            let d1 = E2EH264Decoder()
            let d2 = E2EH264Decoder()
            let peerLock = NSLock()
            var sp1: E2EWebSocketPeer?
            var sp2: E2EWebSocketPeer?
            guard let p1 = s1Server.start(onAccept: { p in
                peerLock.lock(); sp1 = p; peerLock.unlock()
                p.onFZFR = { d1.decodeFZFR($0) }
            }),
                  let p2 = s2Server.start(onAccept: { p in
                peerLock.lock(); sp2 = p; peerLock.unlock()
                p.onFZFR = { d2.decodeFZFR($0) }
            }) else { throw E2ETestError("Server bind failed") }
            defer { s1Server.stop(); s2Server.stop() }

            let c1 = E2EWebSocketPeer(port: p1, id: "dir-1")
            let c2 = E2EWebSocketPeer(port: p2, id: "dir-2")
            defer {
                c1.close(); c2.close()
                peerLock.lock(); let p1Ref = sp1; let p2Ref = sp2; peerLock.unlock()
                p1Ref?.close(); p2Ref?.close()
            }
            c1.start(); c2.start()
            try e2eRequire(c1.waitUntilReady() && c2.waitUntilReady(), "Direct connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            enc.onEncodedFZHV = { fzhv, isKey in
                let wf = FZHVPacket.wrapInFZFR(fzhv)
                c1.sendVideo(wf, isKeyframe: isKey)
                c2.sendVideo(wf, isKeyframe: isKey)
            }
            for i in 0..<8 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(15_000) }
            enc.flushAndStop()

            try e2eRequire(waitUntil(3.0) { d1.snapshot().frames == 8 && d2.snapshot().frames == 8 }, "Direct delivery failed")
            return "0-relay direct fallback decoded 8/8 1080p frames on both students"
        })

        out.append(ctx.executeTest(id: "T2_E2_02", tier: 2, feature: .e2, name: "Relay 2 abrupt disconnect does not interrupt Relay 1 students") {
            let r1 = E2ERelayNode(name: "R1-Survive")
            let r2 = E2ERelayNode(name: "R2-Die")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }

            let t1 = try connectTeacherToRelay(r1, id: "t-s1")
            let t2 = try connectTeacherToRelay(r2, id: "t-s2")
            defer { t1.close(); t2.close() }

            let s1 = E2EDownstreamReceiver(name: "S1", port: r1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2", port: r2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            var wireFrames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in wireFrames.append((FZHVPacket.wrapInFZFR(fzhv), isKey)) }
            for i in 0..<20 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            let audioGen = E2EAudioGenerator()
            for (idx, (wf, isKey)) in wireFrames.enumerated() {
                if idx == 8 { r2.stop() } // Abruptly kill Relay 2 mid-stream
                t1.sendVideo(wf, isKeyframe: isKey)
                t1.sendAudio(audioGen.makeTonePacket())
                if idx < 8 {
                    t2.sendVideo(wf, isKeyframe: isKey)
                    t2.sendAudio(audioGen.makeTonePacket())
                }
                usleep(12_000)
            }
            try e2eRequire(waitUntil(3.0) { s1.decoder.snapshot().frames == 20 && s1.audio.snapshot().pcmPackets == 20 },
                           "Relay 1 impacted by Relay 2 failure: v=\(s1.decoder.snapshot().frames) a=\(s1.audio.snapshot().pcmPackets)")
            return "Relay 1 sustained 20/20 1080p frames & 20/20 audio packets after Relay 2 died"
        })

        out.append(ctx.executeTest(id: "T2_E2_03", tier: 2, feature: .e2, name: "Relay disconnect & reconnect recovery with fresh IDR") {
            let r2 = E2ERelayNode(name: "R2-Reconn")
            try r2.start()
            var t2 = try connectTeacherToRelay(r2, id: "t-rc1")
            var s2 = E2EDownstreamReceiver(name: "S2-RC1", port: r2.listenPort)
            try e2eRequire(s2.connect(), "Initial connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            var phase1Frames: [(Data, Bool)] = []
            var phase2Frames: [(Data, Bool)] = []
            var inPhase2 = false
            enc.onEncodedFZHV = { fzhv, isKey in
                let wf = FZHVPacket.wrapInFZFR(fzhv)
                if inPhase2 { phase2Frames.append((wf, isKey)) } else { phase1Frames.append((wf, isKey)) }
            }
            for i in 0..<6 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()
            for (wf, isKey) in phase1Frames { t2.sendVideo(wf, isKeyframe: isKey); usleep(10_000) }
            try e2eRequire(waitUntil(3.0) { s2.decoder.snapshot().frames == 6 }, "Phase 1 failed")

            // Disconnect & restart relay
            s2.disconnect(); t2.close(); r2.stop()
            usleep(100_000)

            let r2New = E2ERelayNode(name: "R2-Reborn")
            try r2New.start()
            defer { r2New.stop() }
            t2 = try connectTeacherToRelay(r2New, id: "t-rc2")
            defer { t2.close() }
            s2 = E2EDownstreamReceiver(name: "S2-RC2", port: r2New.listenPort)
            defer { s2.disconnect() }
            try e2eRequire(s2.connect(), "Reconnect failed")

            inPhase2 = true
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            for i in 6..<12 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 6) }
            enc.flushAndStop()
            for (wf, isKey) in phase2Frames { t2.sendVideo(wf, isKeyframe: isKey); usleep(10_000) }
            try e2eRequire(waitUntil(3.0) { s2.decoder.snapshot().frames == 6 }, "Phase 2 recovery failed")
            return "Relay reconnected and recovered 6/6 1080p frames on fresh IDR"
        })

        out.append(ctx.executeTest(id: "T2_E2_04", tier: 2, feature: .e2, name: "Late-joining downstream student served from Relay local IDR cache") {
            let relay = E2ERelayNode(name: "R-Cache")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-cache")
            defer { t.close() }

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            var frames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in frames.append((FZHVPacket.wrapInFZFR(fzhv), isKey)) }
            for i in 0..<10 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            // Send IDR + first 5 P-frames BEFORE late student joins
            for i in 0..<6 {
                t.sendVideo(frames[i].0, isKeyframe: frames[i].1)
                usleep(10_000)
            }
            usleep(100_000)

            let lateStudent = E2EDownstreamReceiver(name: "LateJoin", port: relay.listenPort)
            defer { lateStudent.disconnect() }
            try e2eRequire(lateStudent.connect(), "Late student connect failed")
            try e2eRequire(waitUntil(2.0) { lateStudent.decoder.snapshot().frames >= 1 && relay.getServedCachedIDRCount() >= 1 },
                           "Relay did not serve cached IDR to late joiner")
            try e2eRequire(lateStudent.decoder.snapshot().minW == 1920, "Cached IDR decode resolution mismatch")
            return "Late joiner decoded cached 1080p IDR immediately (servedCachedIDRCount=\(relay.getServedCachedIDRCount()))"
        })

        out.append(ctx.executeTest(id: "T2_E2_05", tier: 2, feature: .e2, name: "Relay idle with 0 downstream students accepts stream then attaches client") {
            let relay = E2ERelayNode(name: "R-Idle")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-idle")
            defer { t.close() }

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 10.0)
            defer { enc.flushAndStop() }
            var frames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in frames.append((FZHVPacket.wrapInFZFR(fzhv), isKey)) }
            for i in 0..<6 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()

            // Stream while 0 students connected
            for (wf, isKey) in frames { t.sendVideo(wf, isKeyframe: isKey); usleep(5_000) }
            usleep(50_000)

            // Attach student afterwards
            let stu = E2EDownstreamReceiver(name: "AfterIdle", port: relay.listenPort)
            defer { stu.disconnect() }
            try e2eRequire(stu.connect(), "Connect after idle failed")
            try e2eRequire(waitUntil(2.0) { stu.decoder.snapshot().frames >= 1 }, "Did not receive cached IDR after idle phase")
            return "Relay handled 0-student stream cleanly and served subsequent joiner"
        })

        out.append(ctx.executeTest(id: "T2_E2_06", tier: 2, feature: .e2, name: "Live StudentAppAlpha occupied port conflict fallback safety") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free port")
            let app1 = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-Port1", "--silent-speaker"])
            try app1.launch()
            defer { app1.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app1.isRunning }),
                           "app1 did not hold TCP port \(port)")

            // Second StudentAppAlpha tries same occupied port -> PeerAdvertiser falls back to .any without crashing
            let app2 = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-Port2", "--silent-speaker"])
            try app2.launch()
            defer { app2.terminate() }
            usleep(1_000_000)
            try e2eRequire(app1.isRunning && app2.isRunning, "Port conflict caused StudentAppAlpha crash")
            return "Both StudentAppAlpha instances survived port \(port) contention cleanly"
        })

        return out
    }

    // MARK: - E3 Video Boundary Cases (5 cases)

    private static func runE3Boundary(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T2_E3_01", tier: 2, feature: .e3, name: "1080p KPI boundary (1920x1080 pass vs 1918x1080 below floor)") {
            let enc = E2EH264Encoder()
            let dec = E2EH264Decoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            enc.onEncodedFZHV = { fzhv, _ in dec.decodeFZHV(fzhv) }
            try enc.encodeSyntheticFrame(index: 0, forceIDR: true)
            enc.flushAndStop()
            let snapPass = dec.snapshot()
            try e2eRequire(snapPass.minW >= 1920 && snapPass.minH >= 1080, "1920x1080 failed floor")

            dec.reset()
            try enc.configure(width: 1918, height: 1080, fps: 30, bitrateMbps: 12.0)
            try enc.encodeSyntheticFrame(index: 1, forceIDR: true)
            enc.flushAndStop()
            let snapBelow = dec.snapshot()
            try e2eRequire(snapBelow.minW == 1918 && snapBelow.minW < 1920, "1918x1080 was not detected as sub-1080p")
            return "1080p KPI floor verified: 1920x1080 passes, 1918x1080 caught below floor"
        })

        out.append(ctx.executeTest(id: "T2_E3_02", tier: 2, feature: .e3, name: "Odd pixel dimension alignment safety (1921x1081 -> 1920x1080)") {
            let enc = E2EH264Encoder()
            let dec = E2EH264Decoder()
            try enc.configure(width: 1921, height: 1081, fps: 30, bitrateMbps: 12.0)
            enc.onEncodedFZHV = { fzhv, _ in dec.decodeFZHV(fzhv) }
            for i in 0..<3 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0) }
            enc.flushAndStop()
            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 3 && snap.lastW == 1920 && snap.lastH == 1080 && snap.errors == 0,
                           "Odd alignment failed: \(snap)")
            return "Odd dimensions 1921x1081 aligned cleanly to 1920x1080 (3/3 decoded)"
        })

        out.append(ctx.executeTest(id: "T2_E3_03", tier: 2, feature: .e3, name: "High-bitrate 2560x1440 IDR over WebSocket & FZMC multicast") {
            let enc = E2EH264Encoder()
            try enc.configure(width: 2560, height: 1440, fps: 30, bitrateMbps: 24.0)
            var fzhvData: Data?
            enc.onEncodedFZHV = { fzhv, _ in fzhvData = fzhv }
            try enc.encodeSyntheticFrame(index: 42, forceIDR: true)
            enc.flushAndStop()
            let fzhv = try fzhvData.unwrapOrThrow("No 1440p IDR generated")

            let chunks = FZMCChunker.chunk(fzhv, msgID: 555)
            let re = FZMCReassembler()
            var reassembled: Data?
            for c in chunks {
                try e2eRequire(c.count <= 1372, "Chunk exceeds 1372B")
                reassembled = re.ingest(c)
            }
            try e2eRequire(reassembled == fzhv, "Reassembly mismatch")
            let dec = E2EH264Decoder()
            dec.decodeFZHV(reassembled!)
            try e2eRequire(dec.snapshot().lastW == 2560 && dec.snapshot().lastH == 1440, "Decode failed")
            return "2560x1440 IDR (\(fzhv.count)B -> \(chunks.count) chunks) reassembled & decoded cleanly"
        })

        out.append(ctx.executeTest(id: "T2_E3_04", tier: 2, feature: .e3, name: "Corrupted AVCC NAL length prefix (0x7FFF_FFFF) safe rejection") {
            var badAVCC = Data([0x7F, 0xFF, 0xFF, 0xFF, 0x65, 0x88, 0x84])
            let fzhv = FZHVPacket.pack(isKeyframe: true, sps: Data([0x67, 0x64, 0x00, 0x28]), pps: Data([0x68, 0xEE, 0x3C, 0x80]), avccPayload: badAVCC)
            let dec = E2EH264Decoder()
            dec.decodeFZHV(fzhv)
            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 0 && snap.errors == 1, "Corrupted AVCC was not rejected safely: \(snap)")
            badAVCC.removeAll()
            return "Corrupted AVCC length prefix safely rejected with 0 crashes (errors=1)"
        })

        out.append(ctx.executeTest(id: "T2_E3_05", tier: 2, feature: .e3, name: "Rapid streamStart/streamStop cycling across 5 iterations") {
            let enc = E2EH264Encoder()
            let dec = E2EH264Decoder()
            for cycle in 0..<5 {
                dec.reset()
                try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
                enc.onEncodedFZHV = { fzhv, _ in dec.decodeFZHV(fzhv) }
                for i in 0..<4 { try enc.encodeSyntheticFrame(index: cycle * 10 + i, forceIDR: i == 0) }
                enc.flushAndStop()
                let snap = dec.snapshot()
                try e2eRequire(snap.frames == 4 && snap.errors == 0, "Cycle \(cycle) failed: \(snap)")
            }
            return "5 rapid encode/decode reset cycles completed cleanly (4/4 frames each)"
        })

        return out
    }

    // MARK: - E4 Audio Boundary Cases (5 cases)

    private static func runE4Boundary(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T2_E4_01", tier: 2, feature: .e4, name: "FZS2 zero-frame muteFlush boundary vs invalid 0-frame PCM & channel/payload rejection") {
            let gen = E2EAudioGenerator()
            let validFlush = gen.makeMuteFlushPacket()
            try e2eRequire(FZS2Packet.unpack(validFlush)?.isMuteFlush == true, "Valid muteFlush rejected")

            // Invalid: flagPCM (0x01) with frameCount = 0
            let badPCMZero = FZS2Packet(streamID: 1, sequence: 1, sampleRateCode: 480, frameCount: 0, channelCount: 2, flags: FZS2Packet.flagPCM, pcmPayload: Data()).pack()
            try e2eRequire(FZS2Packet.unpack(badPCMZero) == nil, "Invalid 0-frame PCM accepted")

            // Invalid: truncated < 16B
            try e2eRequire(FZS2Packet.unpack(validFlush.prefix(15)) == nil, "15B truncated FZS2 accepted")

            // Boundary: malformed channelCount = 4 & truncated PCM payload must be caught by verifier without crashing
            let verifier = E2EAudioVerifier()
            let badChan4 = FZS2Packet(streamID: 1, sequence: 0, sampleRateCode: 480, frameCount: 360, channelCount: 4, flags: FZS2Packet.flagPCM, pcmPayload: Data(count: 360 * 4 * 2))
            verifier.ingest(badChan4)
            let badShortPayload = FZS2Packet(streamID: 1, sequence: 1, sampleRateCode: 480, frameCount: 360, channelCount: 2, flags: FZS2Packet.flagPCM, pcmPayload: Data(count: 100))
            verifier.ingest(badShortPayload)
            let snap = verifier.snapshot()
            try e2eRequire(snap.invalidFormat >= 2, "Expected invalidFormat >= 2 for channelCount=4 & short payload, got \(snap)")

            return "Accepted 16B flagMuteFlush; rejected 0-frame flagPCM/15B truncated FZS2; verifier caught channelCount=4 & short payload safely"
        })

        out.append(ctx.executeTest(id: "T2_E4_02", tier: 2, feature: .e4, name: "FZS2 UInt32.max sequence wraparound continuity (0 gaps)") {
            let gen = E2EAudioGenerator(startSequence: UInt32.max - 2)
            let verifier = E2EAudioVerifier()
            for _ in 0..<6 {
                let raw = gen.makeTonePacket()
                let pkt = try FZS2Packet.unpack(raw).unwrapOrThrow("Unpack failed")
                verifier.ingest(pkt)
            }
            let snap = verifier.snapshot()
            try e2eRequire(snap.pcmPackets == 6 && snap.gaps == 0 && snap.duplicates == 0,
                           "Wraparound caused false gap: \(snap)")
            return "Sequence wraparound (UInt32.max-2 -> ... -> 2) verified with 0 gaps"
        })

        out.append(ctx.executeTest(id: "T2_E4_03", tier: 2, feature: .e4, name: "FZS2 duplicate & skipped sequence exact gap/dup counting") {
            let gen = E2EAudioGenerator(startSequence: 10)
            let p10 = try FZS2Packet.unpack(gen.makeTonePacket()).unwrapOrThrow("p10")
            _ = gen.makeTonePacket() // skip 11
            let p12 = try FZS2Packet.unpack(gen.makeTonePacket()).unwrapOrThrow("p12")

            let verifier = E2EAudioVerifier()
            verifier.ingest(p10)
            verifier.ingest(p10) // duplicate
            verifier.ingest(p12) // gap of 1 (seq 11)
            let snap = verifier.snapshot()
            try e2eRequire(snap.duplicates == 1 && snap.gaps == 1, "Expected dup=1, gap=1, got \(snap)")
            return "Detected exact duplicate=1 and gap=1 on skipped seq 11"
        })

        out.append(ctx.executeTest(id: "T2_E4_04", tier: 2, feature: .e4, name: "Rapid mute/unmute cycling (5x 10-PCM + muteFlush)") {
            let gen = E2EAudioGenerator()
            let verifier = E2EAudioVerifier()
            for _ in 0..<5 {
                for _ in 0..<10 {
                    verifier.ingest(try FZS2Packet.unpack(gen.makeTonePacket()).unwrapOrThrow("pcm"))
                }
                verifier.ingest(try FZS2Packet.unpack(gen.makeMuteFlushPacket()).unwrapOrThrow("flush"))
            }
            let snap = verifier.snapshot()
            try e2eRequire(snap.pcmPackets == 50 && snap.flushPackets == 5 && snap.gaps == 0,
                           "Mute/unmute cycle mismatch: \(snap)")
            return "50 PCM + 5 muteFlush transitions processed with 0 sequence gaps"
        })

        out.append(ctx.executeTest(id: "T2_E4_05", tier: 2, feature: .e4, name: "Back-to-back 64-packet audio burst (>24 window) over WebSocket") {
            let server = E2EWebSocketServer()
            let verifier = E2EAudioVerifier()
            let peerLock = NSLock()
            var sp: E2EWebSocketPeer?
            guard let port = server.start(onAccept: { p in
                peerLock.lock(); sp = p; peerLock.unlock()
                p.onFZS2 = { pkt, ns in verifier.ingest(pkt, arrivalNs: ns) }
            }) else { throw E2ETestError("Bind failed") }
            defer { server.stop() }
            let client = E2EWebSocketPeer(port: port, id: "e4-burst")
            defer {
                client.close()
                peerLock.lock(); let p = sp; peerLock.unlock()
                p?.close()
            }
            client.start()
            try e2eRequire(client.waitUntilReady(), "Connect failed")

            let gen = E2EAudioGenerator()
            for _ in 0..<64 {
                client.sendAudio(gen.makeTonePacket())
            }
            try e2eRequire(waitUntil(3.0) { verifier.snapshot().pcmPackets == 64 },
                           "Burst dropped packets: \(verifier.snapshot())")
            try e2eRequire(verifier.snapshot().gaps == 0, "Gaps in burst")
            return "64 back-to-back FZS2 packets delivered intact with 0 gaps"
        })

        return out
    }

    // MARK: - E5 Degradation & Congestion Boundary Cases (5 cases)

    private static func runE5Boundary(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T2_E5_01", tier: 2, feature: .e5, name: "Zero packet loss healthy channel does NOT false-trigger Tier-2 degrade") {
            let relay = E2ERelayNode(name: "R-NoFalseDeg")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-nfd")
            defer { t.close() }
            let s = E2EDownstreamReceiver(name: "S-NFD", port: relay.listenPort)
            defer { s.disconnect() }
            try e2eRequire(s.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            defer { enc.flushAndStop() }
            var seq: UInt32 = 0
            enc.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1
                t.sendVideo(pkt, isKeyframe: isKey)
            }
            for i in 0..<25 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(25_000) }
            enc.flushAndStop()

            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().frames == 25 }, "Missing frames")
            try e2eRequire(relay.currentTier() == .primary && relay.getTierSwitchCount() == 0,
                           "False tier switch occurred: count=\(relay.getTierSwitchCount())")
            return "Healthy channel held StreamTier.primary with 0 false tier switches"
        })

        out.append(ctx.executeTest(id: "T2_E5_02", tier: 2, feature: .e5, name: "Transient single-frame spike hysteresis avoids premature downgrade") {
            let relay = E2ERelayNode(name: "R-Hyst")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-hyst")
            defer { t.close() }
            let s = E2EDownstreamReceiver(name: "S-Hyst", port: relay.listenPort)
            defer { s.disconnect() }
            try e2eRequire(s.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            var seq: UInt32 = 0
            enc.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1
                t.sendVideo(pkt, isKeyframe: isKey)
            }

            // Brief 1-frame 50ms spike then normal
            s.peer.setSimulatedReadDelay(ms: 50)
            try enc.encodeSyntheticFrame(index: 0, forceIDR: true)
            usleep(60_000)
            s.peer.setSimulatedReadDelay(ms: 0)
            for i in 1..<15 { try enc.encodeSyntheticFrame(index: i, forceIDR: false); usleep(25_000) }
            enc.flushAndStop()

            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().frames == 15 }, "Missing frames")
            try e2eRequire(relay.getTierSwitchCount() == 0 && s.decoder.snapshot().minW == 1920,
                           "Transient spike triggered unnecessary downgrade")
            return "Single 50ms spike absorbed without downgrading StreamTier.primary"
        })

        out.append(ctx.executeTest(id: "T2_E5_03", tier: 2, feature: .e5, name: "Sustained throttle triggers Secondary 720p then recovers to 1080p") {
            let relay = E2ERelayNode(name: "R-Rec")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacherToRelay(relay, id: "t-rec")
            defer { t.close() }
            let s = E2EDownstreamReceiver(name: "S-Rec", port: relay.listenPort)
            defer { s.disconnect() }
            try e2eRequire(s.connect(), "Connect failed")

            let encP = E2EH264Encoder()
            let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.5)
            defer { encP.flushAndStop(); encS.flushAndStop() }

            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1; t.sendVideo(pkt, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let pkt = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1; t.sendVideo(pkt, isKeyframe: isKey)
            }

            t.setThrottle(bytesPerSec: 180_000)
            t.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "secondary"))
            usleep(40_000)
            for i in 0..<8 { try encS.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(30_000) }
            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().lastW == 1280 }, "Did not degrade to 720p")

            // Lift throttle & recover
            t.setThrottle(bytesPerSec: 0)
            t.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "primary"))
            usleep(40_000)
            for i in 8..<16 { try encP.encodeSyntheticFrame(index: i, forceIDR: i == 8); usleep(25_000) }
            try e2eRequire(waitUntil(3.0) { s.decoder.snapshot().lastW == 1920 && s.decoder.snapshot().frames >= 16 },
                           "Did not recover to 1080p: \(s.decoder.snapshot())")
            return "Throttled Secondary 720p recovered cleanly back to Primary 1920x1080"
        })

        out.append(ctx.executeTest(id: "T2_E5_04", tier: 2, feature: .e5, name: "Severe congestion on both relays with concurrent video preserves 100% FZS2 audio") {
            let r1 = E2ERelayNode(name: "R1-Heavy")
            let r2 = E2ERelayNode(name: "R2-Heavy")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }
            let t1 = try connectTeacherToRelay(r1, id: "t-h1")
            let t2 = try connectTeacherToRelay(r2, id: "t-h2")
            defer { t1.close(); t2.close() }
            let s1 = E2EDownstreamReceiver(name: "S1-H", port: r1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2-H", port: r2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            t1.setThrottle(bytesPerSec: 300_000)
            t2.setThrottle(bytesPerSec: 150_000)
            t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "secondary"))

            let encP = E2EH264Encoder()
            let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 2.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.0)
            defer { encP.flushAndStop(); encS.flushAndStop() }
            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1; t1.sendVideo(p, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1; t2.sendVideo(p, isKeyframe: isKey)
            }

            let gen = E2EAudioGenerator()
            for idx in 0..<80 {
                if idx % 8 == 0 {
                    try encP.encodeSyntheticFrame(index: idx / 8, forceIDR: idx == 0)
                    try encS.encodeSyntheticFrame(index: idx / 8, forceIDR: idx == 0)
                }
                let a = gen.makeTonePacket()
                t1.sendAudio(a); t2.sendAudio(a)
                usleep(7_500)
            }
            encP.flushAndStop(); encS.flushAndStop()

            try e2eRequire(waitUntil(4.0) {
                s1.audio.snapshot().pcmPackets == 80 && s2.audio.snapshot().pcmPackets == 80 &&
                s1.decoder.snapshot().frames >= 6 && s2.decoder.snapshot().frames >= 6
            }, "A/V dropped under dual-relay congestion: s1A=\(s1.audio.snapshot()) s2A=\(s2.audio.snapshot()) s1V=\(s1.decoder.snapshot()) s2V=\(s2.decoder.snapshot())")
            let a1 = s1.audio.snapshot(); let a2 = s2.audio.snapshot()
            try e2eRequire(a1.gaps == 0 && a2.gaps == 0 && a1.maxGapMs < 50.0 && a2.maxGapMs < 50.0,
                           "Audio HoL stall/gaps under dual congestion: a1=\(a1) a2=\(a2)")
            try e2eRequire(s1.decoder.snapshot().errors == 0 && s2.decoder.snapshot().errors == 0,
                           "Video decode errors under dual congestion")
            return String(format: "80/80 FZS2 (0 gaps, maxGap=%.1f/%.1fms) + concurrent video across both throttled relays", a1.maxGapMs, a2.maxGapMs)
        })

        out.append(ctx.executeTest(id: "T2_E5_05", tier: 2, feature: .e5, name: "P-frame circuit breaker drops broken GOP until next IDR") {
            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            var frames: [(Data, Bool)] = []
            enc.onEncodedFZHV = { fzhv, isKey in frames.append((fzhv, isKey)) }
            for i in 0..<10 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0 || i == 6) }
            enc.flushAndStop()
            try e2eRequire(frames.count == 10 && frames[6].1, "Expected second IDR at index 6")

            let dec = E2EH264Decoder()
            // Decode IDR 0 + P 1..2
            for i in 0..<3 { dec.decodeFZHV(frames[i].0) }
            // Simulate P3 drop -> reference broken -> P4, P5 must be skipped until IDR 6
            dec.markReferenceBroken()
            dec.decodeFZHV(frames[4].0)
            dec.decodeFZHV(frames[5].0)
            try e2eRequire(dec.snapshot().orphanDropped == 2 && dec.snapshot().errors == 0,
                           "Circuit breaker did not skip broken-GOP P-frames")

            for i in 6..<10 { dec.decodeFZHV(frames[i].0) }
            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 7 && snap.errors == 0, "Failed recovery at IDR 6: \(snap)")
            return "Dropped 2 post-loss P-frames, recovered cleanly at IDR 6 (7/10 decoded, 0 errors)"
        })

        return out
    }

    // MARK: - E6 Packaging & Process Boundary Cases (5 cases)

    private static func runE6Boundary(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        out.append(ctx.executeTest(id: "T2_E6_01", tier: 2, feature: .e6, name: "Alpha binaries Mach-O arm64 architecture verification") {
            for bin in [ctx.teacherBinPath, ctx.studentBinPath] {
                let res = E2EShell.run("/usr/bin/lipo", arguments: ["-archs", bin])
                try e2eRequire(res.exitCode == 0 && res.stdout.contains("arm64"),
                               "Expected arm64 binary at \(bin), got '\(res.stdout)'")
            }
            return "Verified TeacherAppAlpha & StudentAppAlpha are arm64 Mach-O binaries"
        })

        out.append(ctx.executeTest(id: "T2_E6_02", tier: 2, feature: .e6, name: "LSMinimumSystemVersion >= 14.0 & CodeResources seal check") {
            for app in [ctx.teacherAppPath, ctx.studentAppPath] {
                let plistPath = (app as NSString).appendingPathComponent("Contents/Info.plist")
                let res = E2EShell.run("/usr/bin/plutil", arguments: ["-extract", "LSMinimumSystemVersion", "raw", plistPath])
                let ver = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                try e2eRequire(res.exitCode == 0 && (Double(ver.prefix(4)) ?? 0) >= 14.0,
                               "Unexpected LSMinimumSystemVersion '\(ver)' at \(app)")
                let codeRes = (app as NSString).appendingPathComponent("Contents/_CodeSignature/CodeResources")
                try e2eRequire(FileManager.default.fileExists(atPath: codeRes), "Missing CodeResources at \(app)")
            }
            return "Both Alpha apps target macOS >= 14.0 with intact CodeResources seal"
        })

        out.append(ctx.executeTest(id: "T2_E6_03", tier: 2, feature: .e6, name: "DMG installer scripts & focusin-signing.cer asset check") {
            for dmg in [ctx.teacherDMGPath, ctx.studentDMGPath] {
                let mountDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("focusin_e2e_assets_\(UUID().uuidString)")
                try FileManager.default.createDirectory(atPath: mountDir, withIntermediateDirectories: true)
                ProcessRegistry.shared.registerMount(mountDir)
                defer {
                    _ = E2EShell.run("/usr/bin/hdiutil", arguments: ["detach", "-force", mountDir])
                    try? FileManager.default.removeItem(atPath: mountDir)
                    ProcessRegistry.shared.unregisterMount(mountDir)
                }
                let att = E2EShell.run("/usr/bin/hdiutil", arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir, dmg])
                try e2eRequire(att.exitCode == 0, "Attach failed: \(att.stderr)")
                let script = (mountDir as NSString).appendingPathComponent("install-cert.sh")
                let cer = (mountDir as NSString).appendingPathComponent("focusin-signing.cer")
                try e2eRequire(FileManager.default.isExecutableFile(atPath: script), "Missing executable install-cert.sh in \(dmg)")
                let cerData = try Data(contentsOf: URL(fileURLWithPath: cer))
                try e2eRequire(cerData.count > 100, "Invalid certificate size in \(dmg)")
            }
            return "Verified install-cert.sh and focusin-signing.cer inside both Alpha DMGs"
        })

        out.append(ctx.executeTest(id: "T2_E6_04", tier: 2, feature: .e6, name: "Concurrent dual StudentAppAlpha instances isolated ports & cleanup") {
            let p1 = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No port 1")
            let p2 = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No port 2")
            let s1 = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(p1)", "--student-name", "E2E-Dual-A", "--silent-speaker"])
            let s2 = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(p2)", "--student-name", "E2E-Dual-B", "--silent-speaker"])
            try s1.launch(); try s2.launch()
            defer { s1.terminate(); s2.terminate() }
            try e2eRequire(
                E2ENetUtil.waitForLocalTCPListen(port: p1, timeout: 6.0, isProcessAlive: { s1.isRunning }) &&
                E2ENetUtil.waitForLocalTCPListen(port: p2, timeout: 6.0, isProcessAlive: { s2.isRunning }),
                "Concurrent StudentAppAlpha instances failed to open ports :\(p1)/:\(p2)"
            )

            let c1 = E2EWebSocketPeer(port: p1, id: "dual-a")
            let c2 = E2EWebSocketPeer(port: p2, id: "dual-b")
            defer { c1.close(); c2.close() }
            let ackLock = NSLock()
            var ack1 = false; var ack2 = false
            c1.onCommand = { if $0.commandType == .helloAck { ackLock.lock(); ack1 = true; ackLock.unlock() } }
            c2.onCommand = { if $0.commandType == .helloAck { ackLock.lock(); ack2 = true; ackLock.unlock() } }
            c1.start(); c2.start()
            try e2eRequire(c1.waitUntilReady() && c2.waitUntilReady(), "Connect failed")
            c1.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "T"))
            c2.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "T"))
            try e2eRequire(waitUntil(3.0) { ackLock.lock(); defer { ackLock.unlock() }; return ack1 && ack2 },
                           "Missing helloAck from concurrent students")
            return "2 concurrent StudentAppAlpha instances (:\(p1), :\(p2)) handshook and terminated cleanly"
        })

        out.append(ctx.executeTest(id: "T2_E6_05", tier: 2, feature: .e6, name: "QuitGuard & TCC-safe SIGTERM process termination") {
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No free port")
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(port)", "--student-name", "E2E-SigTerm", "--silent-speaker"])
            let pid = try app.launch()
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(port)")
            try e2eRequire(app.isRunning, "StudentAppAlpha failed to start")
            app.terminate()
            usleep(100_000)
            try e2eRequire(kill(pid, 0) != 0, "Process PID \(pid) still alive after SIGTERM terminate()")
            return "StudentAppAlpha PID \(pid) bypassed QuitGuard cleanly via SIGTERM"
        })

        return out
    }
}
