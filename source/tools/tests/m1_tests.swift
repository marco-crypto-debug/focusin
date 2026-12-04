import AppKit
import AVFAudio
import CoreAudio
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Network
import VideoToolbox

@main
struct M1TestRunner {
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
        print("=== FocusIn Milestone M1 Automated Test Suite ===")
        runTest("F1: H264Encoder/Decoder roundtrip & concurrent encode/stop race") {
            try testH264EncoderDecoderRoundtripAndStopRace()
        }
        runTest("F1/F2: StudentVideoPipeline early-frame auto-start, no generation drop & keyframe request") {
            try testStudentVideoPipelineEarlyFrameAndRecovery()
        }
        runTest("F1: H264Decoder error emission on missing session / failures") {
            testH264DecoderErrorCallbacks()
        }
        runTest("F1: CommandListener acceptPeerConnection registration vs audio/disconnect") {
            try testCommandListenerPeerRegistration()
        }
        runTest("F1: PeerDiscovery occupied-port fallback & concurrent lifecycle") {
            try testPeerDiscoveryOccupiedPortFallbackAndConcurrency()
        }
        runTest("F1: SoundCastRingBuffer.reset() & SoundCastPlayer thread-safety") {
            testSoundCastRingBufferResetAndPlayerConcurrency()
        }
        runTest("F2: SoundCastCapturer.emitTestChime live audio isolation") {
            try testSoundCastCapturerChimeIsolation()
        }
        runTest("F2: ScreenBroadcaster >=1080p resolution floor & .low preservation") {
            testScreenBroadcaster1080pFloor()
        }
        runTest("F1/F2: ScreenBroadcaster concurrent stop(), deinit & bitrate invariants") {
            testScreenBroadcasterConcurrentStopDeinitAndBitrate()
        }
        runTest("F2: PeerConnection onSoundCast off ioQueue & audio non-HoL priority") {
            try testPeerConnectionAudioNonHoL()
        }
        runTest("F2: PeerConnection deferred-IDR P-frame continuity, GOP break & keyframe replacement") {
            try testPeerConnectionDeferredIDRAndGOPContinuity()
        }
        runTest("F2: CommandType.requestKeyframe Codable roundtrip") {
            testRequestKeyframeCodable()
        }
        runTest("F3: Multicast LAN interface ranking & MTU / probe limits <=1472") {
            testMulticastInterfaceRankingAndMTULimits()
        }
        runTest("F3: Multicast non-blocking send, clean stop & small-vs-chunked P-frame ordering") {
            try testMulticastNonBlockingSendCleanStopAndOrdering()
        }
        runTest("F3: Multicast tight-loop stop & deinit (no SIGPIPE, no self-wait)") {
            testMulticastTightLoopStopAndDeinitNoSigpipe()
        }

        print("=== Summary: \(failures.isEmpty ? "ALL PASSED" : "\(failures.count) FAILURE(S)") ===")
        if !failures.isEmpty {
            exit(1)
        }
        exit(0)
    }

    // MARK: - Helpers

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

    static func makeFloatStereoCMSampleBuffer(frameCount: Int, phaseOffset: Int) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else { return nil }

        let byteCount = frameCount * 8
        var pcm = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let s = Float(sin(2.0 * .pi * 220.0 * Double(phaseOffset + i) / 48_000.0) * 0.25)
            pcm[i * 2] = s
            pcm[i * 2 + 1] = s
        }
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let fillStatus = pcm.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard fillStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTime(value: Int64(phaseOffset), timescale: 48_000),
            decodeTimeStamp: .invalid
        )
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    // MARK: - Tests

    static func testH264EncoderDecoderRoundtripAndStopRace() throws {
        let encoder = H264Encoder()
        let decoder = H264Decoder()
        let lock = NSLock()
        var encodedPackets: [Data] = []
        var decodedSizes: [(Int, Int)] = []

        decoder.onDecodeError = {
            assertTrue(false, "H264Decoder should not emit decode error on valid encoded frames")
        }
        decoder.start { pb in
            lock.lock()
            decodedSizes.append((CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)))
            lock.unlock()
        }

        encoder.start(width: 1920, height: 1080, fps: 30, bitrate: 8_000_000, keyframeInterval: 1.0) { avcc, key, sps, pps in
            let fzhv = MulticastTransport.packH264Frame(avcc, key: key, sps: sps, pps: pps)
            lock.lock()
            encodedPackets.append(fzhv)
            lock.unlock()
            if let unpacked = MulticastTransport.unpackH264Frame(fzhv) {
                decoder.decode(unpacked.annexB, isKeyframe: unpacked.key, sps: unpacked.sps, pps: unpacked.pps)
            }
        }

        for i in 0..<6 {
            guard let pb = makeNV12PixelBuffer(width: 1920, height: 1080, seed: UInt8(i * 17)) else {
                assertTrue(false, "Failed to create 1920x1080 NV12 pixel buffer")
                return
            }
            let pts = CMTime(value: Int64(i), timescale: 30)
            encoder.encode(pb, pts: pts)
            Thread.sleep(forTimeInterval: 0.015)
        }

        let gotDecoded = waitUntil(timeout: 2.0) {
            lock.lock()
            defer { lock.unlock() }
            return decodedSizes.count >= 5
        }
        assertTrue(gotDecoded, "Expected at least 5 decoded 1920x1080 frames")
        lock.lock()
        let sizesCopy = decodedSizes
        lock.unlock()
        for (w, h) in sizesCopy {
            assertEqual(w, 1920, "Decoded width should be 1920")
            assertEqual(h, 1080, "Decoded height should be 1080")
        }

        encoder.stop()
        decoder.stop()

        // Concurrency stress: tight parallel encode() / updateBitrate() / requestKeyframe() / start() / stop()
        guard let stressPB = makeNV12PixelBuffer(width: 1920, height: 1080, seed: 42) else {
            assertTrue(false, "Failed to allocate stress pixel buffer")
            return
        }
        let stressEncoder = H264Encoder()
        let encodeQueue = DispatchQueue(label: "test.h264.encode", attributes: .concurrent)
        let lifecycleQueue = DispatchQueue(label: "test.h264.lifecycle", attributes: .concurrent)
        let group = DispatchGroup()
        let activeFlagLock = NSLock()
        var stopAll = false
        var callbacksAfterFinalStop = 0
        var finalStopped = false

        group.enter()
        encodeQueue.async {
            var ptsIdx: Int64 = 0
            while true {
                activeFlagLock.lock()
                let done = stopAll
                activeFlagLock.unlock()
                if done { break }
                stressEncoder.encode(stressPB, pts: CMTime(value: ptsIdx, timescale: 60))
                ptsIdx += 1
                usleep(200)
            }
            group.leave()
        }

        group.enter()
        lifecycleQueue.async {
            for iter in 0..<25 {
                stressEncoder.keyframeInterval = (iter % 2 == 0) ? 1.0 : 2.0
                stressEncoder.start(width: 1920, height: 1080, fps: 30, bitrate: 6_000_000 + (iter % 3) * 500_000) { _, _, _, _ in
                    activeFlagLock.lock()
                    if finalStopped {
                        callbacksAfterFinalStop += 1
                    }
                    activeFlagLock.unlock()
                }
                stressEncoder.updateBitrate(7_500_000)
                stressEncoder.requestKeyframe()
                usleep(3000)
                stressEncoder.stop()
            }
            activeFlagLock.lock()
            stopAll = true
            activeFlagLock.unlock()
            group.leave()
        }

        let stressDone = group.wait(timeout: .now() + 15.0)
        assertTrue(stressDone == .success, "H264Encoder concurrent encode/stop stress must not deadlock")
        stressEncoder.stop()
        activeFlagLock.lock()
        finalStopped = true
        activeFlagLock.unlock()
        Thread.sleep(forTimeInterval: 0.05)
        assertEqual(callbacksAfterFinalStop, 0, "Zero encoded callbacks should fire after final stop()")
    }

    static func testStudentVideoPipelineEarlyFrameAndRecovery() throws {
        // Pre-encode 1 IDR + 5 P-frames
        let encoder = H264Encoder()
        let encLock = NSLock()
        var frames: [Data] = []
        encoder.start(width: 1920, height: 1080, fps: 30, bitrate: 8_000_000, keyframeInterval: 10.0) { avcc, key, sps, pps in
            let fzhv = MulticastTransport.packH264Frame(avcc, key: key, sps: sps, pps: pps)
            encLock.lock()
            frames.append(fzhv)
            encLock.unlock()
        }
        for i in 0..<6 {
            guard let pb = makeNV12PixelBuffer(width: 1920, height: 1080, seed: UInt8(10 + i * 20)) else { return }
            encoder.encode(pb, pts: CMTime(value: Int64(i), timescale: 30))
            Thread.sleep(forTimeInterval: 0.02)
        }
        _ = waitUntil(timeout: 2.0) {
            encLock.lock(); defer { encLock.unlock() }
            return frames.count >= 6
        }
        encoder.stop()
        encLock.lock()
        let capturedFrames = frames
        encLock.unlock()
        assertTrue(capturedFrames.count >= 5, "Expected >=5 encoded H.264 frames for pipeline test")
        guard capturedFrames.count >= 5 else { return }

        // Test A: early IDR + P1 arrive BEFORE startUnicast(), then startUnicast(), then P2
        let resLock = NSLock()
        var decodedImages = 0
        var firstFrameCalls = 0
        var keyframeRequests = 0
        let pipeline = StudentVideoPipeline(
            deliveryGenerationProvider: { 1 },
            onDecodedImage: { img, gen in
                assertEqual(gen, 1, "Delivery generation mismatch")
                assertEqual(img.width, 1920, "Decoded CGImage width must be 1920")
                assertEqual(img.height, 1080, "Decoded CGImage height must be 1080")
                resLock.lock()
                decodedImages += 1
                resLock.unlock()
            }
        )
        pipeline.onFirstFrameArrived = {
            resLock.lock()
            firstFrameCalls += 1
            resLock.unlock()
        }
        pipeline.onKeyframeNeeded = {
            resLock.lock()
            keyframeRequests += 1
            resLock.unlock()
        }

        // Send IDR + P1 before startUnicast()
        pipeline.ingestFrame(capturedFrames[0])
        pipeline.ingestFrame(capturedFrames[1])
        pipeline.startUnicast()
        pipeline.ingestFrame(capturedFrames[2])
        pipeline.ingestFrame(capturedFrames[3])

        let gotAllEarly = waitUntil(timeout: 2.0) {
            resLock.lock(); defer { resLock.unlock() }
            return decodedImages >= 4
        }
        assertTrue(gotAllEarly, "Early IDR + queued P-frames + post-startUnicast P-frames must all decode without reset")
        resLock.lock()
        let firstCalls = firstFrameCalls
        resLock.unlock()
        assertEqual(firstCalls, 1, "onFirstFrameArrived should trigger once on early-frame auto-start")

        // Test B: after stop() + startUnicast(), dropping >=3 P-frames without reference triggers throttled keyframe request
        pipeline.stop()
        pipeline.startUnicast()
        // Wait briefly for decodeQueue to process startUnicast
        Thread.sleep(forTimeInterval: 0.05)
        for _ in 0..<5 {
            pipeline.ingestFrame(capturedFrames[1]) // P-frame without IDR reference
        }
        let requestedOnce = waitUntil(timeout: 1.0) {
            resLock.lock(); defer { resLock.unlock() }
            return keyframeRequests >= 1
        }
        assertTrue(requestedOnce, "Dropping >=3 P-frames without reference must trigger onKeyframeNeeded")
        Thread.sleep(forTimeInterval: 0.1)
        resLock.lock()
        let countWithinCooldown = keyframeRequests
        resLock.unlock()
        assertEqual(countWithinCooldown, 1, "Keyframe requests must be throttled within 1.5s cooldown")
        pipeline.stop()
    }

    static func testH264DecoderErrorCallbacks() {
        let decoder = H264Decoder()
        var errorCount = 0
        decoder.onDecodeError = {
            errorCount += 1
        }
        decoder.start { _ in }
        // Decode P-frame when session == nil -> must trigger onDecodeError
        decoder.decode(Data([0x00, 0x00, 0x00, 0x01, 0x41]), isKeyframe: false, sps: nil, pps: nil)
        assertEqual(errorCount, 1, "H264Decoder must emit onDecodeError when session is nil")
        decoder.stop()
    }

    static func testCommandListenerPeerRegistration() throws {
        var listenerPort: UInt16 = 0
        let readySem = DispatchSemaphore(value: 0)
        let connLock = NSLock()
        var acceptedQueue: [NWConnection] = []

        let l = try NWListener(using: PeerTransport.webSocketParameters(), on: .any)
        l.newConnectionHandler = { conn in
            connLock.lock()
            acceptedQueue.append(conn)
            connLock.unlock()
        }
        l.stateUpdateHandler = { state in
            if case .ready = state, let p = l.port?.rawValue {
                listenerPort = p
                readySem.signal()
            }
        }
        l.start(queue: DispatchQueue(label: "test.cmdlistener.accept"))
        assertTrue(readySem.wait(timeout: .now() + 3.0) == .success, "Loopback listener failed to start")
        guard listenerPort > 0 else { return }

        let ep = PeerTransport.endpoint(host: "127.0.0.1", port: listenerPort)
        var cmdListener: CommandListener?
        var baselineCount = 0
        Task { @MainActor in
            let cl = CommandListener()
            cmdListener = cl
            baselineCount = cl.connectionCount
        }
        assertTrue(waitUntil(timeout: 2.0) { cmdListener != nil }, "CommandListener init timed out")

        let client1 = PeerConnection(connectTo: ep)
        client1.start()
        let gotConn1 = waitUntil(timeout: 3.0) {
            connLock.lock(); defer { connLock.unlock() }
            return !acceptedQueue.isEmpty
        }
        assertTrue(gotConn1, "Listener did not accept client1")
        connLock.lock()
        let raw1 = acceptedQueue.removeFirst()
        connLock.unlock()

        var countAfterAccept1 = -1
        Task { @MainActor in
            cmdListener?.acceptPeerConnection(raw1)
            countAfterAccept1 = cmdListener?.connectionCount ?? -1
        }
        assertTrue(waitUntil(timeout: 2.0) { countAfterAccept1 >= 0 }, "acceptPeerConnection(raw1) timed out")
        assertEqual(countAfterAccept1, baselineCount + 1, "Peer should be registered synchronously before callbacks")

        // Send .hello("audio") -> must move out of connections into audioPeers cleanly
        client1.send(CommandMessage(type: .hello, senderID: "t1", senderName: "Teacher", payload: "audio"))
        var currentCount = -1
        let movedToAudio = waitUntil(timeout: 3.0) {
            Task { @MainActor in currentCount = cmdListener?.connectionCount ?? -1 }
            return currentCount == baselineCount
        }
        assertTrue(movedToAudio, "Audio-only peer must be removed from connections count (got \(currentCount))")

        // Second client connects and disconnects immediately -> must not leak in connections
        let client2 = PeerConnection(connectTo: ep)
        client2.start()
        let gotConn2 = waitUntil(timeout: 3.0) {
            connLock.lock(); defer { connLock.unlock() }
            return !acceptedQueue.isEmpty
        }
        assertTrue(gotConn2, "Listener did not accept client2")
        connLock.lock()
        let raw2 = acceptedQueue.removeFirst()
        connLock.unlock()

        var accepted2 = false
        Task { @MainActor in
            cmdListener?.acceptPeerConnection(raw2)
            accepted2 = true
        }
        assertTrue(waitUntil(timeout: 2.0) { accepted2 }, "acceptPeerConnection(raw2) timed out")
        client2.close()
        let removedLost = waitUntil(timeout: 3.0) {
            Task { @MainActor in currentCount = cmdListener?.connectionCount ?? -1 }
            return currentCount == baselineCount
        }
        assertTrue(removedLost, "Disconnected peer must be removed from connections count (got \(currentCount))")

        client1.close()
        l.cancel()
    }

    static func testSoundCastRingBufferResetAndPlayerConcurrency() {
        let player = SoundCastPlayer()
        let streamID: UInt16 = 0x1234
        for seq in UInt32(0)..<10 {
            player.receive(packetData: makeSoundCastPacket(streamID: streamID, seq: seq))
        }
        let (l, _) = player.debugPullRenderedFrames(count: 1440)
        assertTrue(l.contains(where: { abs($0) > 0.001 }), "SoundCastPlayer should render non-zero audio before stopSession")

        let beforeStats = player.snapshotTelemetry()
        assertEqual(beforeStats.packets, 10, "Should record 10 packets before reset")
        assertTrue(beforeStats.renderedFrames > 0, "renderedFrames should be > 0 before reset")
        assertTrue(beforeStats.maxRenderedPeak > 0, "maxRenderedPeak should be > 0 before reset")

        var telemetryAfterStop: (Bool, Float, UInt64)?
        player.onTelemetry = { active, peak, pkts in
            telemetryAfterStop = (active, peak, pkts)
        }
        player.stopSession()

        let afterStats = player.snapshotTelemetry()
        assertEqual(afterStats.packets, 0, "receivedPacketCount must reset to 0")
        assertEqual(afterStats.renderedFrames, 0, "renderedFrameCount must reset to 0")
        assertEqual(afterStats.maxRenderedPeak, 0.0, "maxRenderedPeak must reset to 0")
        assertEqual(afterStats.bufferedMs, 0, "bufferedMs must reset to 0")
        assertEqual(afterStats.active, false, "playoutActive must reset to false")
        assertEqual(telemetryAfterStop?.2, 0, "stopSession telemetry should emit 0 packets")
        player.onTelemetry = nil

        // Reuse SAME streamID and sequence == 0 after reset (must NOT be ignored as duplicate)
        player.receive(packetData: makeSoundCastPacket(streamID: streamID, seq: 0))
        assertEqual(player.snapshotTelemetry().packets, 1, "Reusing same streamID with seq=0 after reset must succeed")

        // Concurrency stress across queues (receive, ensureStarted, stopSession, isEngineRunning, outputVolume)
        let q1 = DispatchQueue(label: "test.sc.recv", attributes: .concurrent)
        let q2 = DispatchQueue(label: "test.sc.ctrl", attributes: .concurrent)
        let group = DispatchGroup()
        for i in 0..<40 {
            group.enter()
            q1.async {
                player.receive(packetData: makeSoundCastPacket(streamID: 0x2000, seq: UInt32(i)))
                _ = player.isEngineRunning
                group.leave()
            }
            group.enter()
            q2.async {
                player.outputVolume = (i % 2 == 0) ? 1.0 : 0.75
                if i % 10 == 0 {
                    player.stopSession()
                } else {
                    player.ensureStarted()
                }
                group.leave()
            }
        }
        assertTrue(group.wait(timeout: .now() + 10.0) == .success, "SoundCastPlayer concurrent operations must not deadlock")
        player.stopSession()
        Thread.sleep(forTimeInterval: 0.05)
    }

    static func testSoundCastCapturerChimeIsolation() throws {
        let capturer = SoundCastCapturer()
        let lock = NSLock()
        var packets: [SoundCastPacket] = []

        capturer.onPacket = { data in
            if let unpacked = SoundCastPacket.unpack(data) {
                lock.lock()
                packets.append(unpacked)
                lock.unlock()
            }
        }
        capturer.startNewSession(muted: false)

        // Feed continuous 48kHz live audio every 20ms for 600ms while triggering emitTestChime at 60ms
        var phase = 0
        for step in 0..<30 {
            if step == 3 {
                capturer.emitTestChime()
            }
            if let sb = makeFloatStereoCMSampleBuffer(frameCount: 960, phaseOffset: phase) {
                capturer.captureQueue.async {
                    capturer.processSampleBuffer(sb)
                }
            }
            phase += 960
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.15)
        capturer.stopSession()
        Thread.sleep(forTimeInterval: 0.05)

        lock.lock()
        let captured = packets
        lock.unlock()

        // Expected total over 600ms @ 7.5ms/pkt = ~80 PCM packets (if doubled during 420ms chime, would be ~136!)
        let pcmPackets = captured.filter { ($0.flags & SoundCastPacket.flagMuteFlush) == 0 }
        assertTrue(pcmPackets.count >= 65 && pcmPackets.count <= 105,
                   "Expected ~80 packets over 600ms without 2x chime/live doubling (got \(pcmPackets.count))")

        // Verify strictly monotonic sequence across all emitted packets
        for idx in 1..<captured.count {
            let prev = captured[idx - 1].sequence
            let curr = captured[idx].sequence
            assertEqual(curr, prev &+ 1, "SoundCast sequence must remain strictly monotonic across chime boundaries")
        }
    }

    static func testScreenBroadcaster1080pFloor() {
        let highResDisplays = [(3840, 2160), (2880, 1800), (2560, 1440), (1920, 1080), (3440, 1440), (2560, 1080)]
        let peerCounts = [1, 2, 3, 4, 8, 12, 13, 16, 17, 30]
        let protectedQualities: [BroadcastQuality] = [.high, .auto, .mid]

        for (nw, nh) in highResDisplays {
            for q in protectedQualities {
                for peers in peerCounts {
                    for mcast in [false, true] {
                        let d = ScreenBroadcaster.computeCaptureDimensions(
                            nativeWidth: nw, nativeHeight: nh, quality: q, peerCount: peers, isMulticast: mcast
                        )
                        assertTrue(d.width >= 1920 && d.height >= 1080,
                                   "Floor violated for native=\(nw)x\(nh) q=\(q) peers=\(peers) mcast=\(mcast): got \(d.width)x\(d.height)")
                        assertTrue(d.width % 2 == 0 && d.height % 2 == 0, "Dimensions must be even")
                        assertTrue(d.width <= nw && d.height <= nh, "Must not upscale beyond native")
                    }
                }
            }
            // .low must preserve degraded 720p semantics
            let lowDims = ScreenBroadcaster.computeCaptureDimensions(
                nativeWidth: nw, nativeHeight: nh, quality: .low, peerCount: 1, isMulticast: false
            )
            assertTrue(lowDims.width <= 1280, ".low width should remain <=1280 (got \(lowDims.width) for \(nw)x\(nh))")
        }

        // Sub-1080p displays must NEVER upscale
        for (nw, nh) in [(1280, 720), (1440, 900), (1080, 1920)] {
            for q in BroadcastQuality.allCases {
                let d = ScreenBroadcaster.computeCaptureDimensions(
                    nativeWidth: nw, nativeHeight: nh, quality: q, peerCount: 1, isMulticast: false
                )
                assertTrue(d.width <= nw && d.height <= nh, "Sub-1080p display upscaled: \(nw)x\(nh) -> \(d.width)x\(d.height)")
            }
        }
    }

    static func testScreenBroadcasterConcurrentStopDeinitAndBitrate() {
        // 1. >=1080p bitrate invariants across tiers, peer counts, and unicast vs multicast
        for peers in [1, 2, 4, 16] {
            let dHigh = ScreenBroadcaster.computeCaptureDimensions(nativeWidth: 2560, nativeHeight: 1440, quality: .high, peerCount: peers, isMulticast: false)
            assertTrue(dHigh.width >= 1920 && dHigh.height >= 1080, "High quality must remain >=1080p for peers=\(peers)")
            let bHigh = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 30, quality: .high, peerCount: peers, isMulticast: false)
            let bAuto = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 30, quality: .auto, peerCount: peers, isMulticast: false)
            let bMid = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 30, quality: .mid, peerCount: peers, isMulticast: false)
            let bLow = ScreenBroadcaster.computeTargetBitrate(width: 1280, height: 720, fps: 24, quality: .low, peerCount: peers, isMulticast: false)
            assertTrue(bHigh >= bAuto && bAuto >= bMid && bMid >= bLow,
                       "Unicast bitrate ordering violated for peers=\(peers): \(bHigh)/\(bAuto)/\(bMid)/\(bLow)")
            assertTrue(bHigh <= 22_000_000 && bLow >= 350_000, "Unicast bitrate bounds violated for peers=\(peers)")
        }
        let bHighSingle = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 60, quality: .high, peerCount: 1, isMulticast: false)
        assertTrue(bHighSingle >= 14_000_000 && bHighSingle <= 22_000_000, "Single-peer 1080p60 .high bitrate out of expected range: \(bHighSingle)")

        let mHigh = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 30, quality: .high, peerCount: 20, isMulticast: true)
        let mAuto = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 30, quality: .auto, peerCount: 20, isMulticast: true)
        let mMid = ScreenBroadcaster.computeTargetBitrate(width: 1920, height: 1080, fps: 30, quality: .mid, peerCount: 20, isMulticast: true)
        let mLow = ScreenBroadcaster.computeTargetBitrate(width: 1280, height: 720, fps: 24, quality: .low, peerCount: 20, isMulticast: true)
        assertTrue(mHigh <= 8_000_000 && mAuto <= 6_000_000 && mMid <= 4_500_000 && mLow <= 2_500_000,
                   "Multicast caps violated: \(mHigh)/\(mAuto)/\(mMid)/\(mLow)")
        assertTrue(mHigh >= mAuto && mAuto >= mMid && mMid >= mLow, "Multicast tier ordering violated")

        // 2. Concurrent multi-thread ScreenBroadcaster.stop() + state mutations (reproduces keepaliveTimer TSan race if unsynchronized)
        let shared = ScreenBroadcaster()
        let sharedGroup = DispatchGroup()
        let qualities = BroadcastQuality.allCases
        for t in 0..<6 {
            sharedGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for i in 0..<100 {
                    switch (t + i) % 5 {
                    case 0:
                        shared.stop()
                    case 1:
                        shared.updatePeerLoad(peerCount: (i % 10) + 1, isMulticast: (i % 2 == 0))
                    case 2:
                        shared.requestCongestionKeyframe()
                    case 3:
                        shared.requestKeyframe()
                    default:
                        shared.quality = qualities[i % qualities.count]
                        shared.withAudio = (i % 2 == 0)
                        _ = shared.activeWidth
                        _ = shared.activeHeight
                        _ = shared.activeFPS
                        _ = shared.activeBitrateMbps
                    }
                }
                sharedGroup.leave()
            }
        }
        assertTrue(sharedGroup.wait(timeout: .now() + 10.0) == .success,
                   "Concurrent ScreenBroadcaster.stop() stress must not deadlock")
        shared.stop()

        // 3. Rapid multi-thread stop() + deinit lifecycle churn
        for _ in 0..<40 {
            autoreleasepool {
                let sb = ScreenBroadcaster()
                let g = DispatchGroup()
                for t in 0..<4 {
                    g.enter()
                    DispatchQueue.global().async {
                        sb.stop()
                        if t % 2 == 0 {
                            sb.updatePeerLoad(peerCount: t + 1, isMulticast: false)
                        } else {
                            sb.requestCongestionKeyframe()
                        }
                        sb.stop()
                        g.leave()
                    }
                }
                assertTrue(g.wait(timeout: .now() + 5.0) == .success,
                           "ScreenBroadcaster concurrent stop() + deinit cycle timed out")
            }
        }
        Thread.sleep(forTimeInterval: 0.05)
    }

    static func testPeerConnectionAudioNonHoL() throws {
        // Test 1: onSoundCast runs off ioQueue (blocking onSoundCast does NOT block subsequent .ping onCommand)
        let listener = try NWListener(using: PeerTransport.webSocketParameters(), on: .any)
        var serverPeer: PeerConnection?
        let listenerReady = DispatchSemaphore(value: 0)
        var port: UInt16 = 0

        listener.newConnectionHandler = { raw in
            let p = PeerConnection(accepted: raw)
            serverPeer = p
            p.start()
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state, let p = listener.port?.rawValue {
                port = p
                listenerReady.signal()
            }
        }
        listener.start(queue: DispatchQueue(label: "test.peer.listener"))
        assertTrue(listenerReady.wait(timeout: .now() + 3.0) == .success, "Peer listener failed to become ready")

        let ep = PeerTransport.endpoint(host: "127.0.0.1", port: port)
        let client = PeerConnection(connectTo: ep)
        var clientReady = false
        client.onStateChange = { state in
            if case .ready = state { clientReady = true }
        }
        client.start()

        assertTrue(waitUntil(timeout: 3.0) { clientReady && serverPeer?.isReady == true }, "Loopback PeerConnection failed to connect")
        guard let server = serverPeer else { return }

        let pingArrived = DispatchSemaphore(value: 0)
        let cbLock = NSLock()
        var soundCastUnblocked = false
        var burstPhase = false
        var receivedSeqs: [UInt32] = []
        var receivedVideoCount = 0

        server.onCommand = { msg in
            if msg.type == .ping {
                pingArrived.signal()
            }
        }
        server.onSoundCast = { data in
            cbLock.lock()
            let isBurst = burstPhase
            cbLock.unlock()
            if !isBurst {
                // If onSoundCast ran on ioQueue, waiting here for .ping would deadlock!
                if pingArrived.wait(timeout: .now() + 2.0) == .success {
                    cbLock.lock()
                    soundCastUnblocked = true
                    cbLock.unlock()
                }
            } else if let pkt = SoundCastPacket.unpack(data) {
                cbLock.lock()
                receivedSeqs.append(pkt.sequence)
                cbLock.unlock()
            }
        }
        server.onFrame = { _ in
            cbLock.lock()
            receivedVideoCount += 1
            cbLock.unlock()
        }

        client.sendSoundCast(makeSoundCastPacket(streamID: 1, seq: 0))
        Thread.sleep(forTimeInterval: 0.02)
        client.send(CommandMessage(type: .ping, payload: "non-hol"))

        let unblocked = waitUntil(timeout: 3.0) {
            cbLock.lock(); defer { cbLock.unlock() }
            return soundCastUnblocked
        }
        assertTrue(unblocked, "onSoundCast must execute off ioQueue so control/video reads never stall")

        // Test 2: Audio priority over video burst (6 x 200KB video frames interleaved with 30 FZS2 packets)
        cbLock.lock()
        burstPhase = true
        cbLock.unlock()

        var dummyIDRPayload = Data(repeating: 0xAB, count: 200_000)
        dummyIDRPayload[0] = 0x00; dummyIDRPayload[1] = 0x00; dummyIDRPayload[2] = 0x00; dummyIDRPayload[3] = 0x01; dummyIDRPayload[4] = 0x65
        let packedIDR = PeerConnection.packWireFrame(
            MulticastTransport.packH264Frame(dummyIDRPayload, key: true, sps: Data([0x67, 0x42, 0x00, 0x1E]), pps: Data([0x68, 0xCE, 0x3C, 0x80]))
        )

        for i in 0..<30 {
            if i % 5 == 0 {
                client.sendPrepackedFrame(packedIDR.wireData, isKeyframe: packedIDR.isKeyframe, isH264: packedIDR.isH264)
            }
            client.sendSoundCast(makeSoundCastPacket(streamID: 2, seq: UInt32(i)))
        }

        let gotAllAudio = waitUntil(timeout: 4.0) {
            cbLock.lock(); defer { cbLock.unlock() }
            return receivedSeqs.count == 30
        }
        assertTrue(gotAllAudio, "All 30 FZS2 audio packets must be delivered despite 200KB video burst")
        cbLock.lock()
        let seqsCopy = receivedSeqs
        let vCount = receivedVideoCount
        cbLock.unlock()
        assertEqual(seqsCopy, Array(UInt32(0)..<30), "All 30 FZS2 packets must arrive in exact FIFO order")
        assertTrue(vCount >= 1, "Video frames should also deliver cleanly after audio drains")

        client.close()
        server.close()
        listener.cancel()
    }

    static func testRequestKeyframeCodable() {
        let msg = CommandMessage(type: .requestKeyframe, senderID: "student-1", senderName: "Student 1", payload: "decodeError")
        guard let encoded = msg.encoded(), let decoded = CommandMessage.decode(encoded) else {
            assertTrue(false, "CommandMessage(.requestKeyframe) failed JSON roundtrip")
            return
        }
        assertEqual(decoded.type, .requestKeyframe, "Decoded CommandType must be .requestKeyframe")
        assertEqual(decoded.senderID, "student-1", "senderID mismatch")
        assertEqual(decoded.payload, "decodeError", "payload mismatch")
    }

    static func testMulticastInterfaceRankingAndMTULimits() {
        let wifiAddr = inet_addr("192.168.1.50")
        let wiredAddr = inet_addr("10.0.1.25")
        let otherEnAddr = inet_addr("172.16.0.12")
        let apipaAddr = inet_addr("169.254.42.7")

        let candidates = [
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: true, linkActive: true),
            MulticastTransport.LANInterfaceCandidate(name: "en4", addr: wiredAddr, isWiredEthernet: true, isPrimary: false, linkActive: true)
        ]
        let chosen = MulticastTransport.selectBestLANInterfaceAddr(from: candidates)
        assertEqual(chosen, wiredAddr, "Active wired Ethernet (en4) must be preferred over Wi-Fi (en0) even when en0 is PrimaryInterface")

        let wifiOnly = [
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: true, linkActive: true)
        ]
        assertEqual(MulticastTransport.selectBestLANInterfaceAddr(from: wifiOnly), wifiAddr, "Wi-Fi en0 should be selected when no wired Ethernet is active")

        // Regression: inactive wired en4 (linkActive: false) must NEVER beat active primary en0 (linkActive: true)
        let inactiveWiredVsActiveWifi = [
            MulticastTransport.LANInterfaceCandidate(name: "en4", addr: wiredAddr, isWiredEthernet: true, isPrimary: false, linkActive: false),
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: true, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: inactiveWiredVsActiveWifi),
            wifiAddr,
            "Active en0 Wi-Fi (linkActive: true) must beat inactive wired en4 (linkActive: false)"
        )

        // Regression: inactive primary en5 (isPrimary: true, linkActive: false) must NEVER beat active en0 (isPrimary: false, linkActive: true)
        let inactivePrimaryVsActiveWifi = [
            MulticastTransport.LANInterfaceCandidate(name: "en5", addr: otherEnAddr, isWiredEthernet: false, isPrimary: true, linkActive: false),
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: false, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: inactivePrimaryVsActiveWifi),
            wifiAddr,
            "Active en0 (linkActive: true) must beat inactive primary en5 (linkActive: false)"
        )

        // Regression: any active en* (e.g. en1) must beat all inactive fallback tiers
        let inactiveWiredVsActiveEn1 = [
            MulticastTransport.LANInterfaceCandidate(name: "en4", addr: wiredAddr, isWiredEthernet: true, isPrimary: true, linkActive: false),
            MulticastTransport.LANInterfaceCandidate(name: "en1", addr: otherEnAddr, isWiredEthernet: false, isPrimary: false, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: inactiveWiredVsActiveEn1),
            otherEnAddr,
            "Any active en* (en1) must beat inactive wired/primary fallback (en4)"
        )

        // Regression: APIPA 169.254.x.x and INADDR_ANY candidates must be ignored even if flagged wired/primary/active
        let apipaPlusWifi = [
            MulticastTransport.LANInterfaceCandidate(name: "en4", addr: apipaAddr, isWiredEthernet: true, isPrimary: true, linkActive: true),
            MulticastTransport.LANInterfaceCandidate(name: "en5", addr: INADDR_ANY, isWiredEthernet: true, isPrimary: true, linkActive: true),
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: false, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: apipaPlusWifi),
            wifiAddr,
            "APIPA 169.254.x.x and INADDR_ANY candidates must be filtered out in favor of valid en0"
        )

        let onlyApipaAndAny = [
            MulticastTransport.LANInterfaceCandidate(name: "en4", addr: apipaAddr, isWiredEthernet: true, isPrimary: true, linkActive: true),
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: INADDR_ANY, isWiredEthernet: false, isPrimary: true, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: onlyApipaAndAny),
            INADDR_ANY,
            "Only APIPA / INADDR_ANY candidates must fall back to INADDR_ANY"
        )

        // Inactive fallback ranking when NO active en* exists
        let onlyInactive = [
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: false, linkActive: false),
            MulticastTransport.LANInterfaceCandidate(name: "en4", addr: wiredAddr, isWiredEthernet: true, isPrimary: false, linkActive: false)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: onlyInactive),
            wiredAddr,
            "When no active en* exists, inactive wired en4 should outrank inactive en0"
        )

        // Regression: non-en* interface (e.g. utun3 VPN) must NEVER be selected even if flagged wired/primary/active
        let nonEnVsWifi = [
            MulticastTransport.LANInterfaceCandidate(name: "utun3", addr: otherEnAddr, isWiredEthernet: true, isPrimary: true, linkActive: true),
            MulticastTransport.LANInterfaceCandidate(name: "en0", addr: wifiAddr, isWiredEthernet: false, isPrimary: false, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: nonEnVsWifi),
            wifiAddr,
            "Non-en interface (utun3) must never outrank valid en0"
        )
        let onlyNonEn = [
            MulticastTransport.LANInterfaceCandidate(name: "utun3", addr: otherEnAddr, isWiredEthernet: true, isPrimary: true, linkActive: true)
        ]
        assertEqual(
            MulticastTransport.selectBestLANInterfaceAddr(from: onlyNonEn),
            INADDR_ANY,
            "Only non-en interfaces must fall back to INADDR_ANY"
        )

        assertTrue(MulticastTransport.directSendLimit <= 1472, "directSendLimit must be <= 1472")
        assertTrue(MulticastTransport.chunkHeaderSize + MulticastTransport.maxChunkPayload <= 1472, "FZMC chunk datagram must be <= 1472")
        assertTrue(MulticastProbeStats.maxUDPPayload <= 1472, "MulticastProbeStats.maxUDPPayload must be <= 1472")
        let probePkt = MulticastProbeStats.makeProbePacket(seq: 1, stage: 2, payloadSize: MulticastProbeStats.defaultPayloadSize)
        assertTrue(probePkt.count <= 1472, "FZMP probe packet must be <= 1472 bytes (got \(probePkt.count))")
    }

    static func testMulticastNonBlockingSendCleanStopAndOrdering() throws {
        // Test 1: Non-blocking send of 260KB IDR + clean rapid startReceiver/stop cycles
        let receiver = MulticastTransport()
        let sender = MulticastTransport()
        let rxLock = NSLock()
        var receivedPayloads: [Data] = []
        let testPort1: UInt16 = 17101

        receiver.startReceiver(port: testPort1, ifaceIP: "127.0.0.1") { data in
            rxLock.lock()
            receivedPayloads.append(data)
            rxLock.unlock()
        }
        sender.startSender(port: testPort1, ifaceIP: "127.0.0.1")
        Thread.sleep(forTimeInterval: 0.05)

        let dummyAnnexB = Data(repeating: 0x5A, count: 260_000)
        let bigIDR = MulticastTransport.packH264Frame(dummyAnnexB, key: true, sps: Data([0x67, 0x42]), pps: Data([0x68, 0xCE]))
        let t0 = CFAbsoluteTimeGetCurrent()
        sender.send(bigIDR)
        let sendReturnElapsed = CFAbsoluteTimeGetCurrent() - t0
        assertTrue(sendReturnElapsed < 0.02, "MulticastTransport.send() must return immediately off caller thread (took \(sendReturnElapsed)s)")

        let gotBigIDR = waitUntil(timeout: 2.0) {
            rxLock.lock(); defer { rxLock.unlock() }
            return receivedPayloads.contains(where: { $0 == bigIDR })
        }
        assertTrue(gotBigIDR, "Receiver must reassemble and deliver full 260KB FZHV IDR")

        let stopT0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            receiver.stop()
            receiver.startReceiver(port: testPort1, ifaceIP: "127.0.0.1") { _ in }
        }
        receiver.stop()
        sender.stop()
        let stopElapsed = CFAbsoluteTimeGetCurrent() - stopT0
        assertTrue(stopElapsed < 1.0, "5 rapid multicast receiver stop/start cycles must complete promptly (took \(stopElapsed)s)")

        // Test 2: Prevent small unchunked vs chunked P-frame reordering via FZMC wrapping & ChunkReassembler
        let orderRx = MulticastTransport()
        let orderLock = NSLock()
        var orderedFrames: [Data] = []
        let testPort2: UInt16 = 17102

        orderRx.startReceiver(port: testPort2, ifaceIP: "127.0.0.1") { data in
            orderLock.lock()
            orderedFrames.append(data)
            orderLock.unlock()
        }
        Thread.sleep(forTimeInterval: 0.05)

        guard let rawSock = MulticastTransport.makeSender(ifaceIP: "127.0.0.1") else {
            assertTrue(false, "Failed to create loopback multicast raw sender")
            return
        }
        defer { Darwin.close(rawSock) }

        var dstAddr = sockaddr_in()
        dstAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dstAddr.sin_family = sa_family_t(AF_INET)
        dstAddr.sin_port = testPort2.bigEndian
        dstAddr.sin_addr.s_addr = inet_addr(MulticastTransport.group)

        func makeFZMC(msgID: UInt32, chunkIdx: UInt16, chunkCount: UInt16, payload: Data) -> Data {
            var pkt = Data(capacity: 12 + payload.count)
            pkt.append(contentsOf: MulticastTransport.chunkMagic)
            withUnsafeBytes(of: msgID.bigEndian) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: chunkIdx.bigEndian) { pkt.append(contentsOf: $0) }
            withUnsafeBytes(of: chunkCount.bigEndian) { pkt.append(contentsOf: $0) }
            pkt.append(payload)
            return pkt
        }
        func sendRaw(_ pkt: Data) {
            pkt.withUnsafeBytes { raw in
                withUnsafePointer(to: &dstAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = Darwin.sendto(rawSock, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        let frame100 = MulticastTransport.packH264Frame(Data(repeating: 0xAA, count: 6000), key: false, sps: nil, pps: nil)
        let frame101 = MulticastTransport.packH264Frame(Data(repeating: 0xBB, count: 200), key: false, sps: nil, pps: nil)

        // Send chunks 0..3 of msgID 100 (chunk 4 delayed)
        for idx in 0..<4 {
            let start = idx * 1360
            let end = min(start + 1360, frame100.count)
            sendRaw(makeFZMC(msgID: 100, chunkIdx: UInt16(idx), chunkCount: 5, payload: frame100.subdata(in: start..<end)))
        }
        // Send newer small frame msgID 101 (chunkCount == 1)
        sendRaw(makeFZMC(msgID: 101, chunkIdx: 0, chunkCount: 1, payload: frame101))
        Thread.sleep(forTimeInterval: 0.03)
        // Now delayed chunk 4 of older msgID 100 arrives — MUST be evicted/dropped, never delivered after 101!
        sendRaw(makeFZMC(msgID: 100, chunkIdx: 4, chunkCount: 5, payload: frame100.subdata(in: (4 * 1360)..<frame100.count)))

        let got101 = waitUntil(timeout: 1.0) {
            orderLock.lock(); defer { orderLock.unlock() }
            return orderedFrames.count >= 1
        }
        assertTrue(got101, "Newer small P-frame (msgID 101) should be delivered")
        Thread.sleep(forTimeInterval: 0.1)

        orderLock.lock()
        let firstBatch = orderedFrames
        orderedFrames.removeAll()
        orderLock.unlock()
        assertEqual(firstBatch, [frame101], "Older incomplete chunked frame (100) must NOT arrive out of order after newer small frame (101)")

        // Now send msgID 200 (3 chunks) + msgID 201 (1 chunk) in order
        let frame200 = MulticastTransport.packH264Frame(Data(repeating: 0xCC, count: 3000), key: false, sps: nil, pps: nil)
        let frame201 = MulticastTransport.packH264Frame(Data(repeating: 0xDD, count: 150), key: false, sps: nil, pps: nil)
        for idx in 0..<3 {
            let start = idx * 1360
            let end = min(start + 1360, frame200.count)
            sendRaw(makeFZMC(msgID: 200, chunkIdx: UInt16(idx), chunkCount: 3, payload: frame200.subdata(in: start..<end)))
        }
        sendRaw(makeFZMC(msgID: 201, chunkIdx: 0, chunkCount: 1, payload: frame201))

        let gotOrderedPair = waitUntil(timeout: 1.0) {
            orderLock.lock(); defer { orderLock.unlock() }
            return orderedFrames.count >= 2
        }
        assertTrue(gotOrderedPair, "In-order [200, 201] must both be delivered")
        orderLock.lock()
        let secondBatch = orderedFrames
        orderLock.unlock()
        assertEqual(secondBatch, [frame200, frame201], "Frames [200, 201] must arrive in exact order")
        orderRx.stop()
    }

    static func testPeerDiscoveryOccupiedPortFallbackAndConcurrency() throws {
        // 1. Holder binds an ephemeral port cleanly; second advertiser collides on that occupied port and falls back to .any
        let holder = PeerAdvertiser(serviceName: "FocusIn-Hold-\(UUID().uuidString.prefix(6))", preferredPort: nil)
        try holder.start { conn in conn.cancel() }
        defer { holder.stop() }

        let holderReady = waitUntil(timeout: 3.0) { holder.actualPort != nil }
        assertTrue(holderReady, "Holder PeerAdvertiser must bind ephemeral port")
        guard let occupiedPort = holder.actualPort else { return }

        let fallback = PeerAdvertiser(serviceName: "FocusIn-Fallback-\(UUID().uuidString.prefix(6))", preferredPort: occupiedPort)
        let acceptedLock = NSLock()
        var acceptedPeer: PeerConnection?
        var pingReceived = false
        try fallback.start { raw in
            let p = PeerConnection(accepted: raw)
            p.onCommand = { msg in
                if msg.type == .ping {
                    acceptedLock.lock()
                    pingReceived = true
                    acceptedLock.unlock()
                }
            }
            acceptedLock.lock()
            acceptedPeer = p
            acceptedLock.unlock()
            p.start()
        }
        defer {
            acceptedLock.lock()
            let p = acceptedPeer
            acceptedLock.unlock()
            p?.close()
            fallback.stop()
        }

        let fallbackReady = waitUntil(timeout: 3.0) {
            guard let p = fallback.actualPort else { return false }
            return p != occupiedPort
        }
        assertTrue(fallbackReady, "Fallback PeerAdvertiser must switch to a distinct ephemeral port (occupied=\(occupiedPort))")
        assertEqual(holder.actualPort, occupiedPort, "Holder PeerAdvertiser must retain occupiedPort")

        guard let fallbackPort = fallback.actualPort else { return }
        let client = PeerConnection(connectTo: PeerTransport.endpoint(host: "127.0.0.1", port: fallbackPort))
        client.start()
        client.send(CommandMessage(type: .ping, payload: "fallback-ok"))
        let gotPing = waitUntil(timeout: 3.0) {
            acceptedLock.lock(); defer { acceptedLock.unlock() }
            return pingReceived
        }
        assertTrue(gotPing, "Fallback PeerAdvertiser listener must accept live WebSocket connections (no stale-listener overwrite)")
        client.close()

        // 2. Concurrent start/actualPort/stop race stress on occupied port + post-stop non-resurrection check
        let stressAdv = PeerAdvertiser(serviceName: "FocusIn-Stress-\(UUID().uuidString.prefix(6))", preferredPort: occupiedPort)
        let pollQueue = DispatchQueue(label: "test.advertiser.poll", attributes: .concurrent)
        for _ in 0..<15 {
            try stressAdv.start { conn in conn.cancel() }
            let grp = DispatchGroup()
            for _ in 0..<4 {
                grp.enter()
                pollQueue.async {
                    _ = stressAdv.actualPort
                    grp.leave()
                }
            }
            usleep(2000)
            stressAdv.stop()
            _ = grp.wait(timeout: .now() + 2.0)
            Thread.sleep(forTimeInterval: 0.02)
            assertTrue(stressAdv.actualPort == nil, "Stopped PeerAdvertiser must not resurrect fallback listener")
        }

        // 3. PeerBrowser concurrent handler update & start/stop TSan check
        let browser = PeerBrowser()
        let bQueue = DispatchQueue(label: "test.browser.ctrl", attributes: .concurrent)
        let bGroup = DispatchGroup()
        for i in 0..<20 {
            bGroup.enter()
            bQueue.async {
                browser.onPeerFound = (i % 2 == 0) ? { _, _ in } : nil
                browser.onPeerLost = (i % 2 == 0) ? { _ in } : nil
                if i % 3 == 0 {
                    browser.stop()
                } else {
                    browser.start()
                }
                bGroup.leave()
            }
        }
        assertTrue(bGroup.wait(timeout: .now() + 5.0) == .success, "PeerBrowser concurrent lifecycle must not deadlock")
        browser.stop()
    }

    static func testMulticastTightLoopStopAndDeinitNoSigpipe() {
        let testPort3: UInt16 = 17103
        let tx = MulticastTransport()
        tx.startSender(port: testPort3, ifaceIP: "127.0.0.1")
        let pkt = MulticastTransport.packH264Frame(Data(repeating: 0x5A, count: 4000), key: true, sps: nil, pps: nil)

        // 1. 500 tight startReceiver/stop cycles under active multicast traffic (catches SIGPIPE & shutdown-after-close)
        let rx = MulticastTransport()
        var totalStopSeconds = 0.0
        var maxStopMs = 0.0
        for i in 0..<500 {
            rx.startReceiver(port: testPort3, ifaceIP: "127.0.0.1") { _ in }
            tx.send(pkt)
            if i % 4 == 0 { usleep(50) }
            let t0 = CFAbsoluteTimeGetCurrent()
            rx.stop()
            let dt = CFAbsoluteTimeGetCurrent() - t0
            totalStopSeconds += dt
            maxStopMs = max(maxStopMs, dt * 1000.0)
        }
        let avgStopMs = (totalStopSeconds / 500.0) * 1000.0
        assertTrue(avgStopMs < 1.0, "Average MulticastTransport.stop() must stay < 1ms (got \(avgStopMs)ms)")
        assertTrue(maxStopMs < 50.0, "No 300ms doneGroup timeout should occur during rapid stop() (max \(maxStopMs)ms)")

        // 2. 200 deinit-triggered stop() cycles (box.value becomes nil before deinit -> stop())
        for i in 0..<200 {
            autoreleasepool {
                let tempRx = MulticastTransport()
                tempRx.startReceiver(port: testPort3, ifaceIP: "127.0.0.1") { _ in }
                tx.send(pkt)
                if i % 3 == 0 { usleep(30) }
            }
        }

        // 3. 4-thread concurrent startReceiver/stop + send stress
        let concRx = MulticastTransport()
        let group = DispatchGroup()
        for t in 0..<4 {
            group.enter()
            DispatchQueue.global().async {
                for j in 0..<50 {
                    if (t + j) % 2 == 0 {
                        concRx.startReceiver(port: testPort3, ifaceIP: "127.0.0.1") { _ in }
                    } else {
                        concRx.stop()
                    }
                    tx.send(pkt)
                }
                group.leave()
            }
        }
        assertTrue(group.wait(timeout: .now() + 10.0) == .success, "Concurrent MulticastTransport startReceiver/stop stress must not deadlock")
        concRx.stop()
        tx.stop()
    }

    static func testPeerConnectionDeferredIDRAndGOPContinuity() throws {
        func makeTaggedH264Wire(size: Int, isKeyframe: Bool, tag: UInt8) -> (wireData: Data, isKeyframe: Bool, isH264: Bool) {
            var annexB = Data(repeating: 0x22, count: max(6, size))
            annexB[0] = 0x00; annexB[1] = 0x00; annexB[2] = 0x00; annexB[3] = 0x01
            annexB[4] = isKeyframe ? 0x65 : 0x41
            annexB[5] = tag
            let sps: Data? = isKeyframe ? Data([0x67, 0x42, 0x00, 0x1E]) : nil
            let pps: Data? = isKeyframe ? Data([0x68, 0xCE, 0x3C, 0x80]) : nil
            return PeerConnection.packWireFrame(
                MulticastTransport.packH264Frame(annexB, key: isKeyframe, sps: sps, pps: pps)
            )
        }

        func makeConnectedPair() throws -> (listener: NWListener, client: PeerConnection, server: PeerConnection) {
            let listener = try NWListener(using: PeerTransport.webSocketParameters(), on: .any)
            let pairLock = NSLock()
            var acceptedServer: PeerConnection?
            let readySem = DispatchSemaphore(value: 0)
            var port: UInt16 = 0

            listener.newConnectionHandler = { raw in
                let p = PeerConnection(accepted: raw)
                pairLock.lock()
                acceptedServer = p
                pairLock.unlock()
                p.start()
            }
            listener.stateUpdateHandler = { state in
                if case .ready = state, let p = listener.port?.rawValue {
                    port = p
                    readySem.signal()
                }
            }
            listener.start(queue: DispatchQueue(label: "test.peer.gop.listener.\(UUID().uuidString.prefix(6))"))
            assertTrue(readySem.wait(timeout: .now() + 3.0) == .success, "GOP test listener failed to become ready")

            let client = PeerConnection(connectTo: PeerTransport.endpoint(host: "127.0.0.1", port: port))
            var clientReady = false
            client.onStateChange = { state in
                if case .ready = state {
                    pairLock.lock()
                    clientReady = true
                    pairLock.unlock()
                }
            }
            client.start()

            let connected = waitUntil(timeout: 3.0) {
                pairLock.lock()
                let cReady = clientReady
                let srv = acceptedServer
                pairLock.unlock()
                return cReady && (srv?.isReady == true)
            }
            assertTrue(connected, "GOP loopback PeerConnection failed to connect")
            pairLock.lock()
            let server = acceptedServer!
            pairLock.unlock()
            return (listener, client, server)
        }

        // Pair 1: Case A1 & Case A2
        let pair1 = try makeConnectedPair()
        defer {
            pair1.client.close()
            pair1.server.close()
            pair1.listener.cancel()
        }

        let obsLock1 = NSLock()
        var tags1: [UInt8] = []
        var kfNeeded1 = 0
        pair1.client.onKeyframeNeeded = {
            obsLock1.lock()
            kfNeeded1 += 1
            obsLock1.unlock()
        }
        pair1.server.onFrame = { payload in
            if let unpacked = MulticastTransport.unpackH264Frame(payload), unpacked.annexB.count >= 6 {
                let tag = unpacked.annexB[unpacked.annexB.startIndex + 5]
                obsLock1.lock()
                tags1.append(tag)
                obsLock1.unlock()
            }
        }

        // Case A1: Audio-deferred IDR_0 + P_1 + drain + P_2 -> [0x10, 0x11, 0x12], keyframeNeeded == 0
        let a1Audio = (0..<120).map { makeSoundCastPacket(streamID: 10, seq: UInt32($0)) }
        let idr0 = makeTaggedH264Wire(size: 400_000, isKeyframe: true, tag: 0x10)
        let p1 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x11)
        let p2 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x12)
        for pkt in a1Audio {
            pair1.client.sendSoundCast(pkt)
        }
        pair1.client.sendPrepackedFrame(idr0.wireData, isKeyframe: idr0.isKeyframe, isH264: idr0.isH264)
        pair1.client.sendPrepackedFrame(p1.wireData, isKeyframe: p1.isKeyframe, isH264: p1.isH264)
        Thread.sleep(forTimeInterval: 0.25)
        pair1.client.sendPrepackedFrame(p2.wireData, isKeyframe: p2.isKeyframe, isH264: p2.isH264)

        let gotA1 = waitUntil(timeout: 3.0) {
            obsLock1.lock(); defer { obsLock1.unlock() }
            return tags1.count >= 3
        }
        assertTrue(gotA1, "Case A1: expected [IDR_0, P_1, P_2] to arrive")
        obsLock1.lock()
        let a1Tags = tags1
        let a1KF = kfNeeded1
        tags1.removeAll()
        obsLock1.unlock()
        assertEqual(a1Tags, [0x10, 0x11, 0x12], "Case A1: deferred IDR_0 must preserve P_1 and P_2 in exact order")
        assertEqual(a1KF, 0, "Case A1: must not trigger onKeyframeNeeded")

        // Case A2: In-flight-deferred large IDR_large (300KB) + P_after (10KB) behind P_pre (200KB) -> [0x20, 0x21, 0x22]
        let pPre = makeTaggedH264Wire(size: 200_000, isKeyframe: false, tag: 0x20)
        let idrLarge = makeTaggedH264Wire(size: 300_000, isKeyframe: true, tag: 0x21)
        let pAfter = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x22)
        pair1.client.sendPrepackedFrame(pPre.wireData, isKeyframe: pPre.isKeyframe, isH264: pPre.isH264)
        pair1.client.sendPrepackedFrame(idrLarge.wireData, isKeyframe: idrLarge.isKeyframe, isH264: idrLarge.isH264)
        pair1.client.sendPrepackedFrame(pAfter.wireData, isKeyframe: pAfter.isKeyframe, isH264: pAfter.isH264)

        let gotA2 = waitUntil(timeout: 3.0) {
            obsLock1.lock(); defer { obsLock1.unlock() }
            return tags1.count >= 3
        }
        assertTrue(gotA2, "Case A2: expected [P_pre, IDR_large, P_after] to arrive")
        obsLock1.lock()
        let a2Tags = tags1
        let a2KF = kfNeeded1
        obsLock1.unlock()
        assertEqual(a2Tags, [0x20, 0x21, 0x22], "Case A2: P_after must never overtake deferred pendingKeyframe IDR_large")
        assertEqual(a2KF, 0, "Case A2: must not trigger onKeyframeNeeded")

        // Pair 2 (fresh PeerConnection so lastKeyframeRequestTime == 0): Case B & Case C
        let pair2 = try makeConnectedPair()
        defer {
            pair2.client.close()
            pair2.server.close()
            pair2.listener.cancel()
        }

        let obsLock2 = NSLock()
        var tags2: [UInt8] = []
        var kfNeeded2 = 0
        pair2.client.onKeyframeNeeded = {
            obsLock2.lock()
            kfNeeded2 += 1
            obsLock2.unlock()
        }
        pair2.server.onFrame = { payload in
            if let unpacked = MulticastTransport.unpackH264Frame(payload), unpacked.annexB.count >= 6 {
                let tag = unpacked.annexB[unpacked.annexB.startIndex + 5]
                obsLock2.lock()
                tags2.append(tag)
                obsLock2.unlock()
            }
        }

        // Case B: P_3 overflow while IDR_0 deferred -> awaitingKeyframe stays true after IDR_0 drains, drops P_4, heals on IDR_1
        let bAudio = (0..<120).map { makeSoundCastPacket(streamID: 11, seq: UInt32($0)) }
        let bIDR0 = makeTaggedH264Wire(size: 400_000, isKeyframe: true, tag: 0x30)
        let bP1 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x31)
        let bP2 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x32)
        let bP3 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x33)
        let bP4 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x34)
        let bIDR1 = makeTaggedH264Wire(size: 350_000, isKeyframe: true, tag: 0x35)
        let bP5 = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x36)

        for pkt in bAudio {
            pair2.client.sendSoundCast(pkt)
        }
        pair2.client.sendPrepackedFrame(bIDR0.wireData, isKeyframe: bIDR0.isKeyframe, isH264: bIDR0.isH264)
        pair2.client.sendPrepackedFrame(bP1.wireData, isKeyframe: bP1.isKeyframe, isH264: bP1.isH264)
        pair2.client.sendPrepackedFrame(bP2.wireData, isKeyframe: bP2.isKeyframe, isH264: bP2.isH264)
        pair2.client.sendPrepackedFrame(bP3.wireData, isKeyframe: bP3.isKeyframe, isH264: bP3.isH264)
        Thread.sleep(forTimeInterval: 0.25)
        pair2.client.sendPrepackedFrame(bP4.wireData, isKeyframe: bP4.isKeyframe, isH264: bP4.isH264)
        Thread.sleep(forTimeInterval: 0.05)
        pair2.client.sendPrepackedFrame(bIDR1.wireData, isKeyframe: bIDR1.isKeyframe, isH264: bIDR1.isH264)
        pair2.client.sendPrepackedFrame(bP5.wireData, isKeyframe: bP5.isKeyframe, isH264: bP5.isH264)

        let gotB = waitUntil(timeout: 3.0) {
            obsLock2.lock(); defer { obsLock2.unlock() }
            return tags2.count >= 5 && kfNeeded2 >= 1
        }
        assertTrue(gotB, "Case B: expected [IDR_0, P_1, P_2, IDR_1, P_5] and keyframe request")
        Thread.sleep(forTimeInterval: 0.1)
        obsLock2.lock()
        let bTags = tags2
        let bKF = kfNeeded2
        tags2.removeAll()
        kfNeeded2 = 0
        obsLock2.unlock()
        assertEqual(bTags, [0x30, 0x31, 0x32, 0x35, 0x36], "Case B: P_3 overflow must drop P_3 & P_4 until IDR_1 heals GOP")
        assertTrue(bKF >= 1, "Case B: P_3 overflow while IDR_0 is in pendingKeyframe must still trigger onKeyframeNeeded")

        // Case C: Multiple IDRs while pendingKeyframe deferred -> stale IDR_0 + P_1 discarded, [IDR_fresh, P_fresh] delivered
        let cAudio = (0..<120).map { makeSoundCastPacket(streamID: 12, seq: UInt32($0)) }
        let cIDRStale = makeTaggedH264Wire(size: 350_000, isKeyframe: true, tag: 0x40)
        let cPStale = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x41)
        let cIDRFresh = makeTaggedH264Wire(size: 350_000, isKeyframe: true, tag: 0x42)
        let cPFresh = makeTaggedH264Wire(size: 10_000, isKeyframe: false, tag: 0x43)

        for pkt in cAudio {
            pair2.client.sendSoundCast(pkt)
        }
        pair2.client.sendPrepackedFrame(cIDRStale.wireData, isKeyframe: cIDRStale.isKeyframe, isH264: cIDRStale.isH264)
        pair2.client.sendPrepackedFrame(cPStale.wireData, isKeyframe: cPStale.isKeyframe, isH264: cPStale.isH264)
        pair2.client.sendPrepackedFrame(cIDRFresh.wireData, isKeyframe: cIDRFresh.isKeyframe, isH264: cIDRFresh.isH264)
        pair2.client.sendPrepackedFrame(cPFresh.wireData, isKeyframe: cPFresh.isKeyframe, isH264: cPFresh.isH264)

        let gotC = waitUntil(timeout: 3.0) {
            obsLock2.lock(); defer { obsLock2.unlock() }
            return tags2.count >= 2
        }
        assertTrue(gotC, "Case C: expected [IDR_fresh, P_fresh] to arrive")
        Thread.sleep(forTimeInterval: 0.15)
        obsLock2.lock()
        let cTags = tags2
        let cKF = kfNeeded2
        obsLock2.unlock()
        assertEqual(cTags, [0x42, 0x43], "Case C: newer deferred IDR must discard older deferred IDR + queued P-frame")
        assertEqual(cKF, 0, "Case C: must not trigger onKeyframeNeeded")
    }
}
