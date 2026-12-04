import AVFAudio
import Foundation
import QuartzCore

final class BroadcastAudioPlayer {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var activeSampleRate: Double = 48000
    private var activeFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var configObserver: NSObjectProtocol?

    private var isRunning = false
    private var isPrimed = false
    private var queuedBuffers = 0
    private var lastExplicitStopTime: CFTimeInterval = -10.0

    private var pending: [AVAudioPCMBuffer] = []
    private let preRollChunks = 2
    private let maxPendingChunks = 8
    private var inFlight: [AVAudioPCMBuffer] = []

    private let lock = NSRecursiveLock()
    private var lastSequenceNumber: UInt16?

    private var receivedCount = 0
    private var droppedCount = 0
    private var lastStatLogAt: TimeInterval = 0

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: activeFormat)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        player.stop()
        engine.stop()
    }

    private func handleConfigurationChange() {
        lock.lock()
        defer { lock.unlock() }
        let shouldRestart = isRunning
        isPrimed = false
        queuedBuffers = 0
        pending.removeAll()
        inFlight.removeAll()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: activeFormat)
        guard shouldRestart else { return }
        do {
            try engine.start()
            player.play()
            DiagLog.log("音訊輸出路由變更，已自動重連音訊引擎（\(Int(activeSampleRate))Hz Stereo）")
        } catch {
            isRunning = false
            DiagLog.log("音訊路由變更後重啟失敗: \(error.localizedDescription)")
        }
    }

    private func updateInputSampleRateLocked(_ sampleRate: Double) {
        let clampedRate = min(max(sampleRate.isFinite ? sampleRate : 48000, 8000), 192000)
        guard abs(clampedRate - activeSampleRate) > 1.0,
              let newFormat = AVAudioFormat(standardFormatWithSampleRate: clampedRate, channels: 2) else {
            return
        }
        let wasRunning = isRunning
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: newFormat)
        activeSampleRate = clampedRate
        activeFormat = newFormat
        isPrimed = false
        queuedBuffers = 0
        pending.removeAll()
        inFlight.removeAll()
        if wasRunning {
            if !engine.isRunning {
                try? engine.start()
            }
            player.play()
        }
        DiagLog.log("音訊引擎動態切換輸入取樣率為 \(Int(clampedRate))Hz")
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        lastExplicitStopTime = -10.0
        guard !isRunning || !engine.isRunning else { return }
        do {
            if !engine.isRunning {
                engine.disconnectNodeOutput(player)
                engine.connect(player, to: engine.mainMixerNode, format: activeFormat)
                try engine.start()
            }
            player.play()
            isRunning = true
            isPrimed = false
            queuedBuffers = 0
            pending.removeAll()
            inFlight.removeAll()
            DiagLog.log("音訊引擎啟動成功（\(Int(activeSampleRate))Hz Stereo）")
        } catch {
            isRunning = false
            DiagLog.log("音訊引擎啟動失敗: \(error.localizedDescription)")
        }
    }

    func stop() {
        lock.lock()
        lastExplicitStopTime = CACurrentMediaTime()
        guard isRunning || engine.isRunning else {
            lock.unlock()
            return
        }
        isRunning = false
        isPrimed = false
        queuedBuffers = 0
        pending.removeAll()
        lastSequenceNumber = nil
        lock.unlock()

        player.stop()
        engine.stop()

        lock.lock()
        inFlight.removeAll()
        lock.unlock()

        DiagLog.log("音訊引擎已停止")
    }

    private func ensureAutoStartedIfAllowed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isRunning && engine.isRunning { return true }
        // 避免 stop() 後殘留的在途 UDP/WebSocket 尾包在 350ms 內誤觸發重啟
        if CACurrentMediaTime() - lastExplicitStopTime < 0.35 {
            return false
        }
        start()
        return isRunning
    }

    func playAirPlay(packet: AirPlayAudioPacket) {
        guard !packet.pcm.isEmpty, ensureAutoStartedIfAllowed() else { return }

        lock.lock()
        if let last = lastSequenceNumber {
            let diff = packet.sequenceNumber &- last
            if diff > 1 && diff < 30000 {
                droppedCount += Int(diff - 1)
            }
        }
        lastSequenceNumber = packet.sequenceNumber
        lock.unlock()

        enqueue(pcm: packet.pcm,
                sampleRate: packet.sampleRate,
                channels: packet.channels,
                bits: packet.bits,
                isFloat: packet.isFloat,
                interleaved: packet.isInterleaved)
    }

    func play(pcm: Data, format: PeerConnection.AudioFormatInfo) {
        guard !pcm.isEmpty, ensureAutoStartedIfAllowed() else { return }

        enqueue(pcm: pcm,
                sampleRate: format.sampleRate,
                channels: format.channels,
                bits: format.bits,
                isFloat: format.isFloat,
                interleaved: format.interleaved)
    }

    private func enqueue(pcm: Data, sampleRate: Double, channels: UInt32, bits: UInt8, isFloat: Bool, interleaved: Bool) {
        let chCount = Int(max(channels, 1))
        let bytesPerSample = max(Int(bits) / 8, 1)
        let frameSize = chCount * bytesPerSample
        guard frameSize > 0 else { return }
        let frames = pcm.count / frameSize
        guard frames > 0 else { return }

        lock.lock()
        updateInputSampleRateLocked(sampleRate)
        let formatForBuffer = activeFormat
        lock.unlock()

        guard let buffer = AVAudioPCMBuffer(pcmFormat: formatForBuffer, frameCapacity: AVAudioFrameCount(frames)) else {
            lock.lock()
            droppedCount += 1
            lock.unlock()
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)

        guard let left = buffer.floatChannelData?[0], let right = buffer.floatChannelData?[1] else {
            lock.lock()
            droppedCount += 1
            lock.unlock()
            return
        }

        pcm.withUnsafeBytes { raw in
            guard raw.baseAddress != nil else { return }
            if isFloat && bits == 32 {
                if interleaved && chCount >= 2 {
                    for f in 0..<frames {
                        let baseByte = (f * chCount) * 4
                        let l = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: baseByte, as: UInt32.self)))
                        let r = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: baseByte + 4, as: UInt32.self)))
                        left[f] = l.isFinite ? l : 0
                        right[f] = r.isFinite ? r : 0
                    }
                } else if !interleaved && chCount >= 2 {
                    let planeBytes = frames * 4
                    for f in 0..<frames {
                        let l = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: f * 4, as: UInt32.self)))
                        let r = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: planeBytes + f * 4, as: UInt32.self)))
                        left[f] = l.isFinite ? l : 0
                        right[f] = r.isFinite ? r : 0
                    }
                } else {
                    for f in 0..<frames {
                        let s = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: f * 4, as: UInt32.self)))
                        let safe = s.isFinite ? s : 0
                        left[f] = safe
                        right[f] = safe
                    }
                }
            } else if bits == 16 {
                let scale: Float = 1.0 / 32768.0
                if interleaved && chCount >= 2 {
                    for f in 0..<frames {
                        let baseByte = (f * chCount) * 2
                        let l = Int16(bitPattern: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: baseByte, as: UInt16.self)))
                        let r = Int16(bitPattern: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: baseByte + 2, as: UInt16.self)))
                        left[f] = Float(l) * scale
                        right[f] = Float(r) * scale
                    }
                } else if !interleaved && chCount >= 2 {
                    let planeBytes = frames * 2
                    for f in 0..<frames {
                        let l = Int16(bitPattern: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: f * 2, as: UInt16.self)))
                        let r = Int16(bitPattern: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: planeBytes + f * 2, as: UInt16.self)))
                        left[f] = Float(l) * scale
                        right[f] = Float(r) * scale
                    }
                } else {
                    for f in 0..<frames {
                        let s = Float(Int16(bitPattern: UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: f * 2, as: UInt16.self)))) * scale
                        left[f] = s
                        right[f] = s
                    }
                }
            }
        }

        lock.lock()
        defer { lock.unlock() }

        if pending.count >= maxPendingChunks {
            droppedCount += 1
            return
        }
        pending.append(buffer)
        receivedCount += 1

        let now = Date().timeIntervalSinceReferenceDate
        if now - lastStatLogAt > 3 {
            lastStatLogAt = now
            DiagLog.log("音訊播放狀態: 收到=\(receivedCount) 遺漏=\(droppedCount) 待播=\(pending.count) 在飛=\(inFlight.count)")
        }

        if !isPrimed {
            guard pending.count >= preRollChunks else { return }
            isPrimed = true
            while !pending.isEmpty {
                scheduleLocked(pending.removeFirst())
            }
        } else if !pending.isEmpty {
            scheduleLocked(pending.removeFirst())
        }
    }

    private func scheduleLocked(_ buffer: AVAudioPCMBuffer) {
        inFlight.append(buffer)
        queuedBuffers += 1
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedBuffers = max(self.queuedBuffers - 1, 0)
            self.inFlight.removeAll { $0 === buffer }
            if self.queuedBuffers == 0 {
                self.isPrimed = false
            }
            self.lock.unlock()
        }
        if !player.isPlaying {
            player.play()
        }
    }
}
