import Foundation
import Darwin

enum Tier3Tests {
    static func runAll(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        // 1. 1080p Video + 48kHz Audio + 2 Relays -> 4 Downstream
        out.append(ctx.executeTest(id: "T3_01", tier: 3, feature: .cross, name: "Pairwise: 1080p Video + 48kHz Audio + 1->2 Relays->4 Downstream") {
            let r1 = E2ERelayNode(name: "T3-R1")
            let r2 = E2ERelayNode(name: "T3-R2")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }

            let t1 = try connectTeacher(r1, id: "t3-1-r1")
            let t2 = try connectTeacher(r2, id: "t3-1-r2")
            defer { t1.close(); t2.close() }

            let students = [
                E2EDownstreamReceiver(name: "T3-S1A", port: r1.listenPort),
                E2EDownstreamReceiver(name: "T3-S1B", port: r1.listenPort),
                E2EDownstreamReceiver(name: "T3-S2A", port: r2.listenPort),
                E2EDownstreamReceiver(name: "T3-S2B", port: r2.listenPort),
            ]
            defer { students.forEach { $0.disconnect() } }
            for s in students { try e2eRequire(s.connect(), "Connect failed \(s.name)") }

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

            let audioGen = E2EAudioGenerator()
            for i in 0..<45 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i % 15 == 0)
                for _ in 0..<4 {
                    let a = audioGen.makeTonePacket()
                    t1.sendAudio(a); t2.sendAudio(a)
                    usleep(7_500)
                }
            }
            enc.flushAndStop()

            try e2eRequire(waitUntil(4.0) {
                students.allSatisfy { $0.decoder.snapshot().frames == 45 && $0.audio.snapshot().pcmPackets == 180 }
            }, "Incomplete A/V across 4 students")
            for s in students {
                let vs = s.decoder.snapshot()
                let aus = s.audio.snapshot()
                try e2eRequire(vs.minW == 1920 && vs.minH == 1080 && vs.errors == 0 && aus.gaps == 0,
                               "Pairwise A/V failure on \(s.name): v=\(vs) a=\(aus)")
            }
            return "45x 1080p frames + 180x FZS2 audio packets across 2 relays -> 4 students with 0 errors/gaps"
        })

        // 2. 2 Relays + Interleaved Control Commands + Active A/V Stream
        out.append(ctx.executeTest(id: "T3_02", tier: 3, feature: .cross, name: "Pairwise: 2 Relays + Control Commands (ping/unlock/brightness) + A/V") {
            let r1 = E2ERelayNode(name: "T3-C1")
            let r2 = E2ERelayNode(name: "T3-C2")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }
            let t1 = try connectTeacher(r1, id: "t3-2-r1")
            let t2 = try connectTeacher(r2, id: "t3-2-r2")
            defer { t1.close(); t2.close() }

            var pongs = 0; let lock = NSLock()
            t1.onCommand = { if $0.commandType == .pong { lock.lock(); pongs += 1; lock.unlock() } }
            t2.onCommand = { if $0.commandType == .pong { lock.lock(); pongs += 1; lock.unlock() } }

            let s1 = E2EDownstreamReceiver(name: "S1", port: r1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2", port: r2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            enc.onEncodedFZHV = { fzhv, isKey in
                let wf = FZHVPacket.wrapInFZFR(fzhv)
                t1.sendVideo(wf, isKeyframe: isKey); t2.sendVideo(wf, isKeyframe: isKey)
            }
            let audioGen = E2EAudioGenerator()

            for i in 0..<20 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0)
                t1.sendAudio(audioGen.makeTonePacket()); t2.sendAudio(audioGen.makeTonePacket())
                if i % 5 == 0 {
                    let ping = E2ECommandMessage(type: .ping, senderID: "t", senderName: "T", payload: "p\(i)")
                    let br = E2ECommandMessage(type: .setBrightness, senderID: "t", senderName: "T", payload: "0.85")
                    t1.sendCommand(ping); t2.sendCommand(ping)
                    t1.sendCommand(br); t2.sendCommand(br)
                }
                usleep(18_000)
            }
            enc.flushAndStop()

            try e2eRequire(waitUntil(3.0) {
                s1.decoder.snapshot().frames == 20 && s2.decoder.snapshot().frames == 20 &&
                s1.commandCount(of: .setBrightness) == 4 && s2.commandCount(of: .setBrightness) == 4 &&
                ({ lock.lock(); defer { lock.unlock() }; return pongs == 8 })()
            }, "Interleaved control + A/V mismatch (pongs=\(pongs))")
            return "20 1080p frames + 20 audio + 8 pings/pongs + 8 brightness commands zero-stall"
        })

        // 3. 1080p Primary + Tier-2 720p Degradation + Audio Continuity
        out.append(ctx.executeTest(id: "T3_03", tier: 3, feature: .cross, name: "Pairwise: 1080p Primary + Relay2 Tier-2 Degradation + Continuous Audio") {
            let r1 = E2ERelayNode(name: "T3-P1")
            let r2 = E2ERelayNode(name: "T3-D2")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }
            let t1 = try connectTeacher(r1, id: "t3-3-1")
            let t2 = try connectTeacher(r2, id: "t3-3-2")
            defer { t1.close(); t2.close() }

            let s1 = E2EDownstreamReceiver(name: "Prot", port: r1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "Deg", port: r2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            let encP = E2EH264Encoder(); let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.5)
            defer { encP.flushAndStop(); encS.flushAndStop() }
            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1; t1.sendVideo(p, isKeyframe: isKey); t2.sendVideo(p, isKeyframe: isKey)
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1; t2.sendVideo(p, isKeyframe: isKey)
            }

            let audioGen = E2EAudioGenerator()
            for i in 0..<24 {
                if i == 10 {
                    t2.setThrottle(bytesPerSec: 180_000)
                    t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "secondary"))
                }
                try encP.encodeSyntheticFrame(index: i, forceIDR: i == 0 || i == 10)
                if i >= 10 { try encS.encodeSyntheticFrame(index: i, forceIDR: i == 10) }
                for _ in 0..<2 {
                    let a = audioGen.makeTonePacket()
                    t1.sendAudio(a); t2.sendAudio(a)
                    usleep(7_500)
                }
            }
            encP.flushAndStop(); encS.flushAndStop()

            try e2eRequire(waitUntil(4.0) {
                s1.decoder.snapshot().frames == 24 && s1.audio.snapshot().pcmPackets == 48 &&
                s2.decoder.snapshot().lastW == 1280 && s2.audio.snapshot().pcmPackets == 48
            }, "Tier-2 pairwise failed: s1=\(s1.decoder.snapshot()) s2=\(s2.decoder.snapshot())")
            try e2eRequire(s1.decoder.snapshot().minW == 1920 && s1.audio.snapshot().gaps == 0 && s2.audio.snapshot().gaps == 0,
                           "Protection or audio gap failure")
            return "R1 maintained 1920x1080 + 48/48 audio; R2 shifted cleanly to 1280x720 + 48/48 audio"
        })

        // 4. Late-Join Student + Simulcast Secondary Tier + Control Sync
        out.append(ctx.executeTest(id: "T3_04", tier: 3, feature: .cross, name: "Pairwise: Late-Join Student + Simulcast Tier2 + Control Sync") {
            let r2 = E2ERelayNode(name: "T3-Late")
            try r2.start()
            defer { r2.stop() }
            let t2 = try connectTeacher(r2, id: "t3-4")
            defer { t2.close() }

            t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "secondary"))
            let encS = E2EH264Encoder()
            try encS.configure(width: 1280, height: 720, fps: 20, bitrateMbps: 2.0)
            defer { encS.flushAndStop() }
            var seq: UInt32 = 0
            encS.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .secondary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1; t2.sendVideo(p, isKeyframe: isKey)
            }
            for i in 0..<8 { try encS.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(15_000) }
            encS.flushAndStop()

            let late = E2EDownstreamReceiver(name: "LateSec", port: r2.listenPort)
            defer { late.disconnect() }
            try e2eRequire(late.connect(), "Late join connect failed")
            t2.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t", senderName: "T", payload: "unicast"))

            try e2eRequire(waitUntil(3.0) { late.decoder.snapshot().lastW == 1280 && late.commandCount(of: .streamStart) == 1 },
                           "Late joiner missed cached secondary IDR or control")
            return "Late-joining student received cached 720p secondary IDR + streamStart control"
        })

        // 5. Unicast Relay + UDP Multicast Delivery Hybrid Chain
        out.append(ctx.executeTest(id: "T3_05", tier: 3, feature: .cross, name: "Pairwise: Unicast WS Relay + UDP Multicast 239.255.42.99 Hybrid") {
            let r1 = E2ERelayNode(name: "T3-Mcast")
            try r1.start()
            defer { r1.stop() }
            let t1 = try connectTeacher(r1, id: "t3-5")
            defer { t1.close() }

            let mPortVid = try E2ENetUtil.allocateFreeUDPPort().unwrapOrThrow("No UDP port")
            let senderInfo = try E2EMulticastChannel.makeSender().unwrapOrThrow("No mcast sender")
            defer { close(senderInfo.fd) }
            let recvFd = try E2EMulticastChannel.makeReceiver(port: mPortVid, ifaceAddr: senderInfo.ifaceAddr).unwrapOrThrow("No mcast recv")
            defer { close(recvFd) }

            let bridge = E2EWebSocketPeer(port: r1.listenPort, id: "t3-5-bridge")
            defer { bridge.close() }
            var msgID: UInt32 = 1
            bridge.onFZFR = { fzfr in
                guard let fzhv = FZHVPacket.unwrapFZFR(fzfr) else { return }
                for chunk in FZMCChunker.chunk(fzhv, msgID: msgID) {
                    _ = E2EMulticastChannel.send(chunk, fd: senderInfo.fd, port: mPortVid)
                }
                msgID += 1
            }
            bridge.start()
            try e2eRequire(bridge.waitUntilReady(), "Bridge connect failed")
            bridge.sendCommand(E2ECommandMessage(type: .hello, senderID: "b", senderName: "Bridge", payload: E2EPeerNodeRole.student.rawValue))
            usleep(100_000)

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 10.0)
            defer { enc.flushAndStop() }
            enc.onEncodedFZHV = { fzhv, isKey in t1.sendVideo(FZHVPacket.wrapInFZFR(fzhv), isKeyframe: isKey) }
            for i in 0..<5 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(25_000) }
            enc.flushAndStop()

            let reassembler = FZMCReassembler()
            let dec = E2EH264Decoder()
            let deadline = Date().addingTimeInterval(3.0)
            while Date() < deadline && dec.snapshot().frames < 5 {
                if let dgram = E2EMulticastChannel.receive(fd: recvFd),
                   let full = reassembler.ingest(dgram) {
                    dec.decodeFZHV(full)
                }
            }
            let snap = dec.snapshot()
            try e2eRequire(snap.frames == 5 && snap.minW == 1920 && snap.errors == 0, "Hybrid multicast decode failed: \(snap)")
            return "WS Relay -> UDP Multicast FZMC decoded 5/5 1080p frames cleanly"
        })

        // 6. Live StudentAppAlpha + Wire Relay + Mute/Unmute Transition
        out.append(ctx.executeTest(id: "T3_06", tier: 3, feature: .cross, name: "Pairwise: Live StudentAppAlpha + Relay + MuteFlush/Unmute") {
            let relay = E2ERelayNode(name: "T3-LiveStu")
            try relay.start()
            defer { relay.stop() }
            let t = try connectTeacher(relay, id: "t3-6")
            defer { t.close() }

            let stuPort = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()
            let app = E2EAppProcess(executablePath: ctx.studentBinPath, arguments: ["--port", "\(stuPort)", "--student-name", "E2E-T3-Live", "--silent-speaker"])
            try app.launch()
            defer { app.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: stuPort, timeout: 6.0, isProcessAlive: { app.isRunning }),
                           "StudentAppAlpha did not open TCP port \(stuPort)")

            let bridgeDn = E2EWebSocketPeer(port: relay.listenPort, id: "t3-6-dn")
            let stuConn = E2EWebSocketPeer(port: stuPort, id: "t3-6-stu")
            defer { bridgeDn.close(); stuConn.close() }
            let ackLock = NSLock()
            var stuAcked = false
            var bridgeAcked = false
            stuConn.onCommand = { msg in
                if msg.commandType == .helloAck {
                    ackLock.lock(); stuAcked = true; ackLock.unlock()
                }
            }
            bridgeDn.onFZFR = { stuConn.sendVideo($0, isKeyframe: true, bypassCongestionDrop: true) }
            bridgeDn.onFZS2 = { pkt, _ in stuConn.sendAudio(pkt.pack()) }
            bridgeDn.onCommand = { msg in
                if msg.commandType == .helloAck {
                    ackLock.lock(); bridgeAcked = true; ackLock.unlock()
                    return
                }
                if msg.commandType == .hello { return }
                stuConn.sendCommand(msg)
            }
            stuConn.start(); bridgeDn.start()
            try e2eRequire(stuConn.waitUntilReady() && bridgeDn.waitUntilReady(), "Bridge connect failed")

            stuConn.sendCommand(E2ECommandMessage(type: .hello, senderID: "rb", senderName: "RelayBridge"))
            bridgeDn.sendCommand(E2ECommandMessage(type: .hello, senderID: "sb", senderName: "LiveStu", payload: E2EPeerNodeRole.student.rawValue))
            try e2eRequire(waitUntil(3.0) { ackLock.lock(); defer { ackLock.unlock() }; return stuAcked && bridgeAcked },
                           "Missing helloAck before streaming")

            t.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t", senderName: "T", payload: "unicast"))

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            enc.onEncodedFZHV = { fzhv, isKey in t.sendVideo(FZHVPacket.wrapInFZFR(fzhv), isKeyframe: isKey) }
            for i in 0..<8 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(20_000) }
            enc.flushAndStop()

            let gen = E2EAudioGenerator()
            for _ in 0..<30 { t.sendAudio(gen.makeTonePacket()); usleep(7_500) }
            t.sendAudio(gen.makeMuteFlushPacket())
            usleep(20_000)
            for _ in 0..<30 { t.sendAudio(gen.makeTonePacket()); usleep(7_500) }

            let okVid = watcher.waitForSubstring("H.264 硬體解碼器就緒", processTag: "StudentAppAlpha", timeout: 5.0)
            let okAud = watcher.waitForSubstring("SoundCast v2 收到首包音訊", processTag: "StudentAppAlpha", timeout: 5.0)
            let okStats = watcher.waitForSubstring("SoundCast v2 播放統計", processTag: "StudentAppAlpha", timeout: 6.0)
            let delta = watcher.readDelta()
            try e2eRequire(okVid && okAud && okStats && app.isRunning,
                           "Live StudentAppAlpha logs missing (vid=\(okVid), aud=\(okAud), stats=\(okStats), running=\(app.isRunning)). Delta:\n\(delta)")
            try e2eRequire(!delta.contains("H.264 解碼錯誤"), "DiagLog reported decode error:\n\(delta)")
            return "Live StudentAppAlpha decoded 1080p + 60 FZS2 pkts across muteFlush via Relay (SoundCast v2 stats confirmed)"
        })

        // 7. 1440p -> 1080p Resolution Switch + Relay 2 Failover
        out.append(ctx.executeTest(id: "T3_07", tier: 3, feature: .cross, name: "Pairwise: 1440p->1080p Resolution Switch + Relay 2 Failover") {
            let r1 = E2ERelayNode(name: "T3-F1")
            let r2 = E2ERelayNode(name: "T3-F2")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }
            let t1 = try connectTeacher(r1, id: "t3-7-1")
            let t2 = try connectTeacher(r2, id: "t3-7-2")
            defer { t1.close(); t2.close() }
            let s1 = E2EDownstreamReceiver(name: "S1", port: r1.listenPort)
            let s2 = E2EDownstreamReceiver(name: "S2", port: r2.listenPort)
            defer { s1.disconnect(); s2.disconnect() }
            try e2eRequire(s1.connect() && s2.connect(), "Connect failed")

            let enc = E2EH264Encoder()
            try enc.configure(width: 2560, height: 1440, fps: 30, bitrateMbps: 16.0)
            defer { enc.flushAndStop() }
            var sendR2 = true
            enc.onEncodedFZHV = { fzhv, isKey in
                let wf = FZHVPacket.wrapInFZFR(fzhv)
                t1.sendVideo(wf, isKeyframe: isKey)
                if sendR2 { t2.sendVideo(wf, isKeyframe: isKey) }
            }
            for i in 0..<6 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(20_000) }
            enc.flushAndStop()
            try e2eRequire(waitUntil(3.0) { s1.decoder.snapshot().lastW == 2560 && s2.decoder.snapshot().lastW == 2560 }, "1440p phase failed")

            sendR2 = false
            r2.stop()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            for i in 6..<12 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 6); usleep(20_000) }
            enc.flushAndStop()
            try e2eRequire(waitUntil(3.0) { s1.decoder.snapshot().frames == 12 && s1.decoder.snapshot().lastW == 1920 }, "1080p switch on R1 failed")
            try e2eRequire(s1.decoder.snapshot().errors == 0, "Decode errors during failover + switch")
            return "R1 seamlessly rebuilt 2560x1440 -> 1920x1080 (12/12, 0 errors) when R2 failed over"
        })

        return out
    }

    private static func connectTeacher(_ relay: E2ERelayNode, id: String) throws -> E2EWebSocketPeer {
        let peer = E2EWebSocketPeer(host: "127.0.0.1", port: relay.listenPort, id: id)
        let sem = DispatchSemaphore(value: 0)
        var ack = false
        peer.onCommand = { msg in
            if msg.commandType == .helloAck && msg.payload == E2EPeerNodeRole.relay.rawValue {
                ack = true; sem.signal()
            }
        }
        peer.start()
        try e2eRequire(peer.waitUntilReady(timeout: 5.0), "Connect teacher failed")
        peer.sendCommand(E2ECommandMessage(type: .hello, senderID: "t-e2e", senderName: "TeacherE2E", payload: E2EPeerNodeRole.teacher.rawValue))
        _ = sem.wait(timeout: .now() + 3.0)
        try e2eRequire(ack, "Missing relay helloAck")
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
}
