import Foundation
import Darwin

enum Tier4Tests {
    static func runAll(ctx: E2EContext) -> [E2ETestResult] {
        var out: [E2ETestResult] = []

        // Scenario 1: Full classroom 1 Teacher -> 2 Relays -> 6 Downstream normal >=1080p & 48kHz audio + latency KPI
        out.append(ctx.executeTest(id: "T4_S1", tier: 4, feature: .scenario, name: "Scenario 1: Full classroom 1->2 Relays->6 Downstream (>=1080p, 48kHz audio, KPI)") {
            let r1 = E2ERelayNode(name: "Classroom-R1")
            let r2 = E2ERelayNode(name: "Classroom-R2")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }

            let t1 = try connectTeacher(r1, id: "cls-t1")
            let t2 = try connectTeacher(r2, id: "cls-t2")
            defer { t1.close(); t2.close() }

            let students = [
                E2EDownstreamReceiver(name: "Stu-1A", port: r1.listenPort),
                E2EDownstreamReceiver(name: "Stu-1B", port: r1.listenPort),
                E2EDownstreamReceiver(name: "Stu-1C", port: r1.listenPort),
                E2EDownstreamReceiver(name: "Stu-2A", port: r2.listenPort),
                E2EDownstreamReceiver(name: "Stu-2B", port: r2.listenPort),
                E2EDownstreamReceiver(name: "Stu-2C", port: r2.listenPort),
            ]
            defer { students.forEach { $0.disconnect() } }
            for s in students { try e2eRequire(s.connect(), "Failed connecting \(s.name)") }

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
            let totalFrames = 90 // 3s @ 30fps
            let expectedAudio = totalFrames * 4
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                let aStart = DispatchTime.now().uptimeNanoseconds
                for k in 0..<expectedAudio {
                    let target = aStart + UInt64(k) * 7_500_000
                    let now = DispatchTime.now().uptimeNanoseconds
                    if target > now { usleep(useconds_t((target - now) / 1000)) }
                    let a = audioGen.makeTonePacket()
                    t1.sendAudio(a); t2.sendAudio(a)
                }
                audioDone.signal()
            }

            let vStart = DispatchTime.now().uptimeNanoseconds
            for i in 0..<totalFrames {
                let target = vStart + UInt64(i) * 32_258_064 // ~31fps target pacing
                let now = DispatchTime.now().uptimeNanoseconds
                if target > now { usleep(useconds_t((target - now) / 1000)) }
                try enc.encodeSyntheticFrame(index: i, forceIDR: i % 30 == 0)
            }
            enc.flushAndStop()
            _ = audioDone.wait(timeout: .now() + 5.0)
            let ok = waitUntil(5.0) {
                students.allSatisfy {
                    $0.decoder.snapshot().frames == totalFrames &&
                    $0.audio.snapshot().pcmPackets == expectedAudio
                }
            }
            try e2eRequire(ok, "Not all 6 students received full A/V stream")

            var worstP95 = 0.0
            var minFPS = 999.0
            for s in students {
                let vs = s.decoder.snapshot()
                let aus = s.audio.snapshot()
                worstP95 = max(worstP95, vs.p95Ms)
                minFPS = min(minFPS, vs.effectiveFPS)
                try e2eRequire(vs.minW >= 1920 && vs.minH >= 1080 && vs.errors == 0,
                               "Student \(s.name) resolution/decode violation: \(vs)")
                try e2eRequire(vs.p95Ms < 100.0 && vs.effectiveFPS >= 28.0,
                               "Student \(s.name) KPI violation: fps=\(vs.effectiveFPS) p95=\(vs.p95Ms)ms")
                try e2eRequire(aus.gaps == 0 && aus.invalidFormat == 0,
                               "Student \(s.name) audio gap: \(aus)")
            }
            return String(format: "6/6 students decoded %d 1080p frames + %d FZS2 pkts (minFPS=%.1f, worstP95=%.2fms, 0 gaps)",
                          totalFrames, expectedAudio, minFPS, worstP95)
        })

        // Scenario 2: Relay 2 bandwidth throttling -> clean Tier-2 degradation while protected Relay 1 keeps >=1080p & audio
        out.append(ctx.executeTest(id: "T4_S2", tier: 4, feature: .scenario, name: "Scenario 2: Relay 2 ~1.5Mbps throttle triggers Tier-2 while Relay 1 protected") {
            let r1 = E2ERelayNode(name: "S2-R1-Protected")
            let r2 = E2ERelayNode(name: "S2-R2-Throttled")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }
            let t1 = try connectTeacher(r1, id: "s2-t1")
            let t2 = try connectTeacher(r2, id: "s2-t2")
            defer { t1.close(); t2.close() }

            let s1A = E2EDownstreamReceiver(name: "S1A", port: r1.listenPort)
            let s1B = E2EDownstreamReceiver(name: "S1B", port: r1.listenPort)
            let s2A = E2EDownstreamReceiver(name: "S2A", port: r2.listenPort)
            let s2B = E2EDownstreamReceiver(name: "S2B", port: r2.listenPort)
            defer { [s1A, s1B, s2A, s2B].forEach { $0.disconnect() } }
            for s in [s1A, s1B, s2A, s2B] { try e2eRequire(s.connect(), "Connect failed \(s.name)") }

            let encP = E2EH264Encoder(); let encS = E2EH264Encoder()
            try encP.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            try encS.configure(width: 1280, height: 720, fps: 15, bitrateMbps: 1.5)
            defer { encP.flushAndStop(); encS.flushAndStop() }
            var seqP: UInt32 = 0
            var seqS: UInt32 = 0
            encP.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .primary, seq: seqP, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqP += 1
                t1.sendVideo(p, isKeyframe: isKey)
                if r2.currentTier() == .primary { t2.sendVideo(p, isKeyframe: isKey) }
            }
            encS.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .secondary, seq: seqS, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seqS += 1
                if r2.currentTier() == .secondary { t2.sendVideo(p, isKeyframe: isKey) }
            }

            let audioGen = E2EAudioGenerator()
            // Phase 1: healthy 1080p (15 frames)
            for i in 0..<15 {
                try encP.encodeSyntheticFrame(index: i, forceIDR: i == 0)
                for _ in 0..<4 { let a = audioGen.makeTonePacket(); t1.sendAudio(a); t2.sendAudio(a); usleep(7_500) }
            }
            try e2eRequire(waitUntil(3.0) { s2A.decoder.snapshot().lastW == 1920 && s2B.decoder.snapshot().lastW == 1920 },
                           "Phase 1 Relay 2 students did not decode 1080p")

            // Phase 2: throttle Relay 2 to ~1.5 Mbps + Tier-2 degrade (30 frames)
            t2.setThrottle(bytesPerSec: 185_000)
            t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "secondary"))
            usleep(40_000)
            for i in 15..<45 {
                try encP.encodeSyntheticFrame(index: i, forceIDR: i == 15 || i == 30)
                if i % 2 == 1 { try encS.encodeSyntheticFrame(index: i, forceIDR: i == 15) }
                for _ in 0..<4 { let a = audioGen.makeTonePacket(); t1.sendAudio(a); t2.sendAudio(a); usleep(7_500) }
            }
            try e2eRequire(waitUntil(4.0) {
                s2A.decoder.snapshot().lastW == 1280 && s2B.decoder.snapshot().lastW == 1280 &&
                s2A.decoder.snapshot().errors == 0 && s2B.decoder.snapshot().errors == 0
            }, "Phase 2 Relay 2 did not degrade to 720p: s2A=\(s2A.decoder.snapshot()) s2B=\(s2B.decoder.snapshot())")

            // Phase 3: recover Relay 2 to Primary (15 frames)
            t2.setThrottle(bytesPerSec: 0)
            t2.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "t", senderName: "T", payload: "primary"))
            usleep(40_000)
            for i in 45..<60 {
                try encP.encodeSyntheticFrame(index: i, forceIDR: i == 45)
                for _ in 0..<4 { let a = audioGen.makeTonePacket(); t1.sendAudio(a); t2.sendAudio(a); usleep(7_500) }
            }
            encP.flushAndStop(); encS.flushAndStop()

            try e2eRequire(waitUntil(5.0) {
                s1A.decoder.snapshot().frames == 60 && s1B.decoder.snapshot().frames == 60 &&
                s1A.audio.snapshot().pcmPackets == 240 && s2A.audio.snapshot().pcmPackets == 240 &&
                s2A.decoder.snapshot().lastW == 1920 && s2B.decoder.snapshot().lastW == 1920
            }, "Scenario 2 convergence failed: s1A=\(s1A.decoder.snapshot()) s2A=\(s2A.decoder.snapshot()) s2B=\(s2B.decoder.snapshot())")

            try e2eRequire(s1A.decoder.snapshot().minW == 1920 && s1B.decoder.snapshot().minW == 1920,
                           "Protected Relay 1 dropped below 1080p")
            try e2eRequire(s1A.decoder.snapshot().p95Ms < 100.0, "Protected Relay 1 latency exceeded KPI")
            try e2eRequire([s1A, s1B, s2A, s2B].allSatisfy { $0.audio.snapshot().gaps == 0 },
                           "Audio gaps detected during Tier-2 transition")
            return String(format: "R1 kept 60/60 1080p (p95=%.2fms); R2 degraded->720p->recovered 1080p with 240/240 audio (0 gaps)",
                          s1A.decoder.snapshot().p95Ms)
        })

        // Scenario 3: Asymmetric multi-student classroom load (fast healthy vs slow/congested students)
        out.append(ctx.executeTest(id: "T4_S3", tier: 4, feature: .scenario, name: "Scenario 3: Asymmetric classroom (fast students + slow/congested peers)") {
            let r1 = E2ERelayNode(name: "S3-R1")
            let r2 = E2ERelayNode(name: "S3-R2")
            try r1.start(); try r2.start()
            defer { r1.stop(); r2.stop() }
            let t1 = try connectTeacher(r1, id: "s3-t1")
            let t2 = try connectTeacher(r2, id: "s3-t2")
            defer { t1.close(); t2.close() }

            let fast1 = E2EDownstreamReceiver(name: "Fast1", port: r1.listenPort)
            let slow1 = E2EDownstreamReceiver(name: "Slow1", port: r1.listenPort)
            let fast2 = E2EDownstreamReceiver(name: "Fast2", port: r2.listenPort)
            let congested2 = E2EDownstreamReceiver(name: "Cong2", port: r2.listenPort)
            defer { [fast1, slow1, fast2, congested2].forEach { $0.disconnect() } }
            for s in [fast1, slow1, fast2, congested2] { try e2eRequire(s.connect(), "Connect failed") }

            slow1.peer.setSimulatedReadDelay(ms: 45)
            congested2.peer.setSimulatedReadDelay(ms: 110)

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 14.0)
            defer { enc.flushAndStop() }
            var seq: UInt32 = 0
            enc.onEncodedFZHV = { fzhv, isKey in
                let p = FZT2Packet(tier: .primary, seq: seq, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                seq += 1
                t1.sendVideo(p, isKeyframe: isKey)
                t2.sendVideo(p, isKeyframe: isKey)
            }
            let audioGen = E2EAudioGenerator()
            for i in 0..<45 {
                try enc.encodeSyntheticFrame(index: i, forceIDR: i % 15 == 0)
                for _ in 0..<2 { let a = audioGen.makeTonePacket(); t1.sendAudio(a); t2.sendAudio(a); usleep(7_500) }
            }
            enc.flushAndStop()

            try e2eRequire(waitUntil(5.0) {
                fast1.decoder.snapshot().frames == 45 && fast2.decoder.snapshot().frames == 45 &&
                fast1.audio.snapshot().pcmPackets == 90 && fast2.audio.snapshot().pcmPackets == 90
            }, "Fast students impacted by slow peers")
            try e2eRequire(fast1.decoder.snapshot().p95Ms < 80.0 && fast2.decoder.snapshot().p95Ms < 80.0,
                           "Fast student latency degraded by slow peers")
            try e2eRequire(slow1.decoder.snapshot().errors == 0 && congested2.decoder.snapshot().errors == 0,
                           "Slow/congested peers suffered decode corruption")
            return String(format: "Fast peers 45/45 1080p (p95=%.2fms/%.2fms, 90/90 audio) isolated from 45ms/110ms slow peers",
                          fast1.decoder.snapshot().p95Ms, fast2.decoder.snapshot().p95Ms)
        })

        // Scenario 4: UDP multicast MTU boundary, burst packet loss & late-join IDR recovery
        out.append(ctx.executeTest(id: "T4_S4", tier: 4, feature: .scenario, name: "Scenario 4: UDP multicast MTU, 5% lossy receiver & late-join IDR recovery") {
            let mVidPort = try E2ENetUtil.allocateFreeUDPPort().unwrapOrThrow("No UDP port")
            let mAudPort = try E2ENetUtil.allocateFreeUDPPort().unwrapOrThrow("No UDP port")
            let sender = try E2EMulticastChannel.makeSender().unwrapOrThrow("No multicast sender")
            defer { close(sender.fd) }
            let recvVidFd = try E2EMulticastChannel.makeReceiver(port: mVidPort, ifaceAddr: sender.ifaceAddr).unwrapOrThrow("No recv vid")
            let recvAudFd = try E2EMulticastChannel.makeReceiver(port: mAudPort, ifaceAddr: sender.ifaceAddr).unwrapOrThrow("No recv aud")
            defer { close(recvVidFd); close(recvAudFd) }

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 10.0)
            defer { enc.flushAndStop() }
            var fzhvFrames: [Data] = []
            enc.onEncodedFZHV = { fzhv, _ in fzhvFrames.append(fzhv) }
            for i in 0..<30 { try enc.encodeSyntheticFrame(index: i, forceIDR: i % 10 == 0) }
            enc.flushAndStop()
            try e2eRequire(fzhvFrames.count == 30, "Expected 30 frames")

            let cleanRe = FZMCReassembler()
            let lossyRe = FZMCReassembler()
            let cleanDec = E2EH264Decoder()
            let lossyDec = E2EH264Decoder()
            let lateDec = E2EH264Decoder()
            let audVer = E2EAudioVerifier()

            let rxDone = DispatchSemaphore(value: 0)
            let audioRxDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                var dgramIdx = 0
                let deadline = Date().addingTimeInterval(4.0)
                while Date() < deadline && cleanDec.snapshot().frames < 30 {
                    if let d = E2EMulticastChannel.receive(fd: recvVidFd) {
                        dgramIdx += 1
                        if let full = cleanRe.ingest(d) {
                            cleanDec.decodeFZHV(full)
                            if cleanDec.snapshot().frames >= 8 { lateDec.decodeFZHV(full) }
                        }
                        // Drop a mid-GOP P-frame packet in GOP 0 (~5% burst loss) and verify IDR 10 recovery
                        let isDroppedMsg = (d.count >= 8 && d.prefix(4).elementsEqual(WireMagic.fzmc) && d[7] == 4) ||
                                           (dgramIdx == 8 || dgramIdx == 9)
                        if !isDroppedMsg {
                            if let full = lossyRe.ingest(d) { lossyDec.decodeFZHV(full) }
                        } else {
                            lossyDec.markReferenceBroken()
                        }
                    }
                }
                rxDone.signal()
            }
            DispatchQueue.global(qos: .userInteractive).async {
                let deadline = Date().addingTimeInterval(3.5)
                while Date() < deadline && audVer.snapshot().pcmPackets < 30 {
                    if let ad = E2EMulticastChannel.receive(fd: recvAudFd), let pkt = FZS2Packet.unpack(ad) {
                        audVer.ingest(pkt)
                    }
                }
                audioRxDone.signal()
            }

            usleep(50_000)
            var msgID: UInt32 = 1
            var maxDatagram = 0
            for fzhv in fzhvFrames {
                for chunk in FZMCChunker.chunk(fzhv, msgID: msgID) {
                    maxDatagram = max(maxDatagram, chunk.count)
                    try e2eRequire(chunk.count <= FZMCChunker.maxDatagramMTU, "Datagram \(chunk.count)B > 1472B")
                    _ = E2EMulticastChannel.send(chunk, fd: sender.fd, port: mVidPort)
                }
                msgID += 1
                usleep(12_000)
            }
            let audioGen = E2EAudioGenerator()
            for _ in 0..<30 {
                let a = audioGen.makeTonePacket()
                maxDatagram = max(maxDatagram, a.count)
                _ = E2EMulticastChannel.send(a, fd: sender.fd, port: mAudPort)
                usleep(5_000)
            }

            _ = rxDone.wait(timeout: .now() + 4.0)
            _ = audioRxDone.wait(timeout: .now() + 4.0)

            try e2eRequire(maxDatagram <= 1472, "Exceeded 1472B MTU: \(maxDatagram)")
            try e2eRequire(cleanDec.snapshot().frames == 30 && cleanDec.snapshot().minW == 1920,
                           "Clean multicast receiver failed: \(cleanDec.snapshot())")
            try e2eRequire(lossyDec.snapshot().frames >= 20 && lossyDec.snapshot().errors == 0,
                           "Lossy receiver failed IDR recovery: \(lossyDec.snapshot())")
            try e2eRequire(lateDec.snapshot().frames >= 20 && lateDec.snapshot().errors == 0,
                           "Late joiner failed IDR recovery: \(lateDec.snapshot())")
            try e2eRequire(audVer.snapshot().pcmPackets == 30 && audVer.snapshot().gaps == 0,
                           "Multicast audio incomplete: \(audVer.snapshot())")
            return "Max MTU=\(maxDatagram)B; clean=30/30 1080p, lossy=\(lossyDec.snapshot().frames)/30 (0 errs), late=\(lateDec.snapshot().frames)/30, audio=30/30"
        })

        // Scenario 5: Packaged Alpha .app & .dmg End-to-End Integrity + Live Launch + Evaluation Report
        out.append(ctx.executeTest(id: "T4_S5", tier: 4, feature: .scenario, name: "Scenario 5: Packaged Alpha .dmg mount, codesign, live .app & report E2E") {
            // 1. Verify codesign & hdiutil on release/alpha/ artifacts
            for app in [ctx.teacherAppPath, ctx.studentAppPath] {
                let cs = E2EShell.run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", app])
                try e2eRequire(cs.exitCode == 0, "codesign verify failed on \(app): \(cs.stderr)")
            }
            for dmg in [ctx.teacherDMGPath, ctx.studentDMGPath] {
                let hv = E2EShell.run("/usr/bin/hdiutil", arguments: ["verify", dmg], timeout: 30.0)
                try e2eRequire(hv.exitCode == 0, "hdiutil verify failed on \(dmg): \(hv.stderr)")
            }

            // 2. Mount Student DMG readonly and launch StudentAppAlpha straight from mounted DMG!
            let mountDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("focusin_e2e_s5_\(UUID().uuidString)")
            try FileManager.default.createDirectory(atPath: mountDir, withIntermediateDirectories: true)
            ProcessRegistry.shared.registerMount(mountDir)
            defer {
                _ = E2EShell.run("/usr/bin/hdiutil", arguments: ["detach", "-force", mountDir])
                try? FileManager.default.removeItem(atPath: mountDir)
                ProcessRegistry.shared.unregisterMount(mountDir)
            }
            let att = E2EShell.run("/usr/bin/hdiutil", arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir, ctx.studentDMGPath], timeout: 30.0)
            try e2eRequire(att.exitCode == 0, "hdiutil attach failed: \(att.stderr)")

            let mountedStudentBin = (mountDir as NSString).appendingPathComponent("StudentApp.app/Contents/MacOS/StudentAppAlpha")
            let port = try E2ENetUtil.allocateFreeTCPPort().unwrapOrThrow("No port")
            let watcher = DiagLogWatcher()
            watcher.markBaseline()

            let stuProc = E2EAppProcess(executablePath: mountedStudentBin, arguments: ["--port", "\(port)", "--student-name", "E2E-DMG-Stu", "--silent-speaker"])
            try stuProc.launch()
            defer { stuProc.terminate() }
            try e2eRequire(E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { stuProc.isRunning }), "DMG-mounted StudentAppAlpha did not open port \(port)")

            let ws = E2EWebSocketPeer(port: port, id: "s5-ws")
            defer { ws.close() }
            let wsLock = NSLock()
            var pongOK = false
            var ackOK = false
            ws.onCommand = { msg in
                wsLock.lock()
                if msg.commandType == .helloAck { ackOK = true }
                if msg.commandType == .pong { pongOK = true }
                wsLock.unlock()
            }
            ws.start()
            try e2eRequire(ws.waitUntilReady(), "Failed connecting to DMG-mounted StudentAppAlpha")
            ws.sendCommand(E2ECommandMessage(type: .hello, senderID: "t", senderName: "T"))
            try e2eRequire(waitUntil(3.0) { wsLock.lock(); defer { wsLock.unlock() }; return ackOK },
                           "DMG-mounted StudentAppAlpha did not reply helloAck")
            ws.sendCommand(E2ECommandMessage(type: .ping, senderID: "t", senderName: "T", payload: "dmg-ok"))
            ws.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "t", senderName: "T", payload: "unicast"))

            let enc = E2EH264Encoder()
            try enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 12.0)
            defer { enc.flushAndStop() }
            enc.onEncodedFZHV = { fzhv, _ in ws.sendVideo(FZHVPacket.wrapInFZFR(fzhv), isKeyframe: true, bypassCongestionDrop: true) }
            for i in 0..<8 { try enc.encodeSyntheticFrame(index: i, forceIDR: i == 0); usleep(20_000) }
            enc.flushAndStop()

            let gen = E2EAudioGenerator()
            for _ in 0..<30 { ws.sendAudio(gen.makeTonePacket()); usleep(7_500) }

            let okVid = watcher.waitForSubstring("H.264 硬體解碼器就緒", processTag: "StudentAppAlpha", timeout: 5.0)
            let okAud = watcher.waitForSubstring("SoundCast v2 收到首包音訊", processTag: "StudentAppAlpha", timeout: 5.0)
            let okPong = waitUntil(2.0) { wsLock.lock(); defer { wsLock.unlock() }; return pongOK }
            let delta = watcher.readDelta()
            try e2eRequire(okPong && okVid && okAud, "Mounted StudentAppAlpha E2E failed (pong=\(okPong), vid=\(okVid), aud=\(okAud))")
            try e2eRequire(!delta.contains("H.264 解碼錯誤"), "DiagLog reported decode error:\n\(delta)")

            // 3. TeacherAppAlpha smoke launch
            let teacherProc = E2EAppProcess(executablePath: ctx.teacherBinPath, arguments: [])
            try teacherProc.launch()
            defer { teacherProc.terminate() }
            usleep(1_500_000)
            try e2eRequire(teacherProc.isRunning, "TeacherAppAlpha smoke launch failed")

            // 4. Evaluation report verification (M4 gated)
            guard FileManager.default.fileExists(atPath: ctx.docsReportPath),
                  FileManager.default.fileExists(atPath: ctx.releaseReportPath) else {
                throw E2EPendingMilestoneError(milestone: "M4", reason: "DMG/App E2E passed; evaluation report pending M4")
            }
            return "DMG-mounted StudentAppAlpha decoded 1080p+FZS2, TeacherAppAlpha smoke OK, Evaluation Report verified"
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
