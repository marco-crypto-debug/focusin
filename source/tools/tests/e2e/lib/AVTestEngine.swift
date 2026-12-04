import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import AVFAudio
import CoreGraphics
import Darwin

// MARK: - Test Runner Core Types

enum E2ETestFeature: String, Codable, CaseIterable {
    case e1 = "E1"
    case e2 = "E2"
    case e3 = "E3"
    case e4 = "E4"
    case e5 = "E5"
    case e6 = "E6"
    case cross = "CROSS"
    case scenario = "SCENARIO"
}

enum E2ETestStatus: Equatable {
    case pass
    case fail(String)
    case skipPending(milestone: String, reason: String)

    var label: String {
        switch self {
        case .pass: return "PASS"
        case .fail: return "FAIL"
        case .skipPending(let m, _): return "SKIP (pending \(m))"
        }
    }
}

struct E2ETestResult {
    let id: String
    let tier: Int
    let feature: E2ETestFeature
    let name: String
    let status: E2ETestStatus
    let durationMs: Double
    let details: String
}

struct E2ETestError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

struct E2EPendingMilestoneError: Error {
    let milestone: String
    let reason: String
}

func e2eRequire(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) throws {
    if !condition() {
        throw E2ETestError(message())
    }
}

// MARK: - Process & Mount Safety Registry

final class ProcessRegistry: @unchecked Sendable {
    static let shared = ProcessRegistry()

    private let lock = NSLock()
    private var pids: Set<pid_t> = []
    private var mountPoints: Set<String> = []
    private let pidFilePath: String? = ProcessInfo.processInfo.environment["FOCUSIN_E2E_PID_FILE"]

    private init() {}

    private func syncPidFileLocked() {
        guard let pidFilePath, !pidFilePath.isEmpty else { return }
        let content = pids.sorted().map { String($0) }.joined(separator: "\n") + (pids.isEmpty ? "" : "\n")
        try? content.write(toFile: pidFilePath, atomically: true, encoding: .utf8)
    }

    func register(pid: pid_t) {
        lock.lock()
        pids.insert(pid)
        syncPidFileLocked()
        lock.unlock()
    }

    func unregister(pid: pid_t) {
        lock.lock()
        pids.remove(pid)
        syncPidFileLocked()
        lock.unlock()
    }

    func registerMount(_ path: String) {
        lock.lock()
        mountPoints.insert(path)
        lock.unlock()
    }

    func unregisterMount(_ path: String) {
        lock.lock()
        mountPoints.remove(path)
        lock.unlock()
    }

    func cleanupAll() {
        lock.lock()
        let activePids = Array(pids)
        let activeMounts = Array(mountPoints)
        pids.removeAll()
        mountPoints.removeAll()
        lock.unlock()

        for pid in activePids where pid > 1 {
            kill(pid, SIGTERM)
        }
        if !activePids.isEmpty {
            usleep(200_000)
            for pid in activePids where pid > 1 {
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
        for mount in activeMounts {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            task.arguments = ["detach", "-force", mount]
            task.standardOutput = Pipe()
            task.standardError = Pipe()
            try? task.run()
            task.waitUntilExit()
            try? FileManager.default.removeItem(atPath: mount)
        }
    }
}

// MARK: - Shell & Subprocess Utilities

struct ShellOutput {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum E2EShell {
    static func run(_ executable: String, arguments: [String], timeout: TimeInterval = 30.0) -> ShellOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return ShellOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            usleep(25_000)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGTERM)
            usleep(150_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return ShellOutput(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

// MARK: - DiagLog Offset Watcher

final class DiagLogWatcher {
    static let logPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/FocusIn-diag.log")
    private var startOffset: UInt64 = 0

    func markBaseline() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: Self.logPath),
              let size = attrs[.size] as? UInt64 else {
            startOffset = 0
            return
        }
        startOffset = size
    }

    func readDelta() -> String {
        guard let fh = FileHandle(forReadingAtPath: Self.logPath) else { return "" }
        defer { try? fh.close() }
        let fileSize = fh.seekToEndOfFile()
        let offset = fileSize >= startOffset ? startOffset : 0
        fh.seek(toFileOffset: offset)
        let data = fh.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    func waitForSubstring(_ substring: String, processTag: String? = nil, timeout: TimeInterval = 6.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let delta = readDelta()
            let lines = delta.split(separator: "\n")
            for line in lines {
                if let tag = processTag, !line.contains("[\(tag)]") {
                    continue
                }
                if line.contains(substring) {
                    return true
                }
            }
            usleep(50_000)
        }
        return false
    }
}

// MARK: - Live App Subprocess Wrapper

final class E2EAppProcess {
    let executablePath: String
    let arguments: [String]
    private var process: Process?
    private(set) var pid: pid_t = 0

    init(executablePath: String, arguments: [String] = []) {
        self.executablePath = executablePath
        self.arguments = arguments
    }

    deinit {
        terminate()
    }

    @discardableResult
    func launch() throws -> pid_t {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw E2ETestError("Executable not found or not executable: \(executablePath)")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        self.process = proc
        self.pid = proc.processIdentifier
        ProcessRegistry.shared.register(pid: self.pid)
        return self.pid
    }

    var isRunning: Bool {
        guard let process else { return false }
        return process.isRunning
    }

    func terminate() {
        guard let process else { return }
        let targetPid = process.processIdentifier
        if process.isRunning && targetPid > 1 {
            // Never use AppleEvents because QuitGuard cancels NSApp.terminate
            kill(targetPid, SIGTERM)
            let deadline = Date().addingTimeInterval(1.0)
            while process.isRunning && Date() < deadline {
                usleep(25_000)
            }
            if process.isRunning {
                kill(targetPid, SIGKILL)
            }
            process.waitUntilExit()
        }
        if targetPid > 1 {
            ProcessRegistry.shared.unregister(pid: targetPid)
        }
        self.process = nil
        self.pid = 0
    }
}

// MARK: - Real Hardware VideoToolbox H.264 Encoder & Decoder

final class E2EH264Encoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "e2e.h264.enc", qos: .userInteractive)
    private var session: VTCompressionSession?
    private(set) var width: Int32 = 0
    private(set) var height: Int32 = 0
    private var frameCounter: Int64 = 0
    private var forceNextKeyframe = true

    var onEncodedFZHV: ((Data, Bool) -> Void)?

    func configure(width: Int32, height: Int32, fps: Int32 = 30, bitrateMbps: Double = 14.0) throws {
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)
        var resultError: Error?
        queue.sync {
            if let old = self.session {
                VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(old)
                self.session = nil
            }

            let spec: [String: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
            ]
            var newSession: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: evenW,
                height: evenH,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: Self.compressionCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &newSession
            )
            guard status == noErr, let s = newSession else {
                resultError = E2ETestError("VTCompressionSessionCreate failed (\(status)) for \(evenW)x\(evenH)")
                return
            }

            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(1, fps)))
            let bps = Int(bitrateMbps * 1_000_000.0)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: 0.85))
            VTCompressionSessionPrepareToEncodeFrames(s)

            self.session = s
            self.width = evenW
            self.height = evenH
            self.forceNextKeyframe = true
        }
        if let err = resultError { throw err }
    }

    func requestKeyframe() {
        queue.async { [weak self] in
            self?.forceNextKeyframe = true
        }
    }

    func encodeSyntheticFrame(index: Int, forceIDR: Bool = false) throws {
        var encodeErr: Error?
        queue.sync {
            guard let s = self.session else {
                encodeErr = E2ETestError("Encoder session not configured")
                return
            }
            guard let pixelBuffer = Self.makeNV12TestFrame(width: Int(self.width), height: Int(self.height), frameIndex: index) else {
                encodeErr = E2ETestError("Failed to allocate CVPixelBuffer \(self.width)x\(self.height)")
                return
            }
            let pts = CMTime(value: self.frameCounter, timescale: 30)
            let duration = CMTime(value: 1, timescale: 30)
            self.frameCounter += 1

            var frameProps: [String: Any]? = nil
            if forceIDR || self.forceNextKeyframe {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: kCFBooleanTrue!]
                self.forceNextKeyframe = false
            }

            let status = VTCompressionSessionEncodeFrame(
                s,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: frameProps as CFDictionary?,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )
            if status != noErr {
                encodeErr = E2ETestError("VTCompressionSessionEncodeFrame failed (\(status))")
            }
        }
        if let err = encodeErr { throw err }
    }

    func flushAndStop() {
        queue.sync {
            if let s = self.session {
                VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(s)
                self.session = nil
            }
        }
    }

    deinit {
        flushAndStop()
    }

    static func makeNV12TestFrame(width: Int, height: Int, frameIndex: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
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
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let baseLuma = UInt8(32 + (frameIndex * 19) % 180)
            for row in 0..<height {
                let rowOffset = row * yStride
                let band: UInt8 = ((row / 32) + frameIndex) % 2 == 0 ? baseLuma : UInt8(min(235, Int(baseLuma) + 40))
                memset(yPtr + rowOffset, Int32(band), width)
                // Add moving horizontal stripe for non-trivial P-frame deltas
                let stripeX = (frameIndex * 37 + row) % max(1, width - 32)
                for dx in 0..<min(32, width - stripeX) {
                    yPtr[rowOffset + stripeX + dx] = 220
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let chroma = UInt8(96 + (frameIndex * 11) % 64)
            for row in 0..<uvHeight {
                memset(uvPtr + row * uvStride, Int32(chroma), width)
            }
        }
        return pixelBuffer
    }

    private static let compressionCallback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
        guard status == noErr, let refcon, let sampleBuffer else { return }
        let encoder = Unmanaged<E2EH264Encoder>.fromOpaque(refcon).takeUnretainedValue()
        encoder.handleCompressed(sampleBuffer)
    }

    private func handleCompressed(_ sampleBuffer: CMSampleBuffer) {
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        var spsData: Data?
        var ppsData: Data?
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsSize = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
               let spsPtr, spsSize > 0 {
                spsData = Data(bytes: spsPtr, count: spsSize)
            }
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsSize = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
               let ppsPtr, ppsSize > 0 {
                ppsData = Data(bytes: ppsPtr, count: ppsSize)
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let dataPtr, totalLen > 0 else { return }

        let raw = Data(bytes: dataPtr, count: totalLen)
        // Strip SEI (6), SPS (7), PPS (8) from AVCC VCL NALUs to match FocusIn FZHV wire spec
        var vclAVCC = Data(capacity: raw.count)
        var offset = 0
        while offset + 4 <= raw.count {
            let nalLen = Int(UInt32(raw[offset]) << 24 |
                             UInt32(raw[offset + 1]) << 16 |
                             UInt32(raw[offset + 2]) << 8 |
                             UInt32(raw[offset + 3]))
            guard nalLen > 0, offset + 4 + nalLen <= raw.count else { break }
            let nalType = raw[offset + 4] & 0x1F
            if nalType != 6 && nalType != 7 && nalType != 8 {
                vclAVCC.append(raw[offset..<(offset + 4 + nalLen)])
            }
            offset += 4 + nalLen
        }
        guard !vclAVCC.isEmpty else { return }

        let fzhv = FZHVPacket.pack(isKeyframe: isKeyframe, sps: spsData, pps: ppsData, avccPayload: vclAVCC)
        onEncodedFZHV?(fzhv, isKeyframe)
    }
}

final class E2EH264Decoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "e2e.h264.dec", qos: .userInteractive)
    private let statsLock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var currentSPS: Data?
    private var currentPPS: Data?
    private var hasValidReference = false

    private(set) var decodedFrames: Int = 0
    private(set) var droppedOrphanPFrames: Int = 0
    private(set) var decodeErrors: Int = 0
    private(set) var decodedResolutions: [(width: Int, height: Int)] = []
    private(set) var frameTimestampsNs: [UInt64] = []
    private(set) var e2eLatenciesMs: [Double] = []
    private(set) var receivedTiers: [E2EStreamTier] = []

    func reset() {
        queue.sync {
            self.teardownSession()
            self.hasValidReference = false
        }
        statsLock.lock()
        decodedFrames = 0
        droppedOrphanPFrames = 0
        decodeErrors = 0
        decodedResolutions.removeAll()
        frameTimestampsNs.removeAll()
        e2eLatenciesMs.removeAll()
        receivedTiers.removeAll()
        statsLock.unlock()
    }

    func decodeFZFR(_ fzfrData: Data, captureTimestampUs: UInt64? = nil, tier: E2EStreamTier = .primary) {
        guard let fzhvData = FZHVPacket.unwrapFZFR(fzfrData) else {
            statsLock.lock()
            decodeErrors += 1
            statsLock.unlock()
            return
        }
        decodeFZHV(fzhvData, captureTimestampUs: captureTimestampUs, tier: tier)
    }

    func decodeFZT2(_ pkt: FZT2Packet) {
        decodeFZHV(pkt.innerFZHV, captureTimestampUs: pkt.timestampUs, tier: pkt.tier)
    }

    func decodeFZHV(_ fzhvData: Data, captureTimestampUs: UInt64? = nil, tier: E2EStreamTier = .primary) {
        guard let pkt = FZHVPacket.unpack(fzhvData) else {
            statsLock.lock()
            decodeErrors += 1
            statsLock.unlock()
            return
        }
        let avccCheck = FZHVPacket.validateAVCC(pkt.avccPayload)
        guard avccCheck.valid else {
            statsLock.lock()
            decodeErrors += 1
            statsLock.unlock()
            return
        }

        queue.sync {
            if !pkt.isKeyframe && !self.hasValidReference {
                self.statsLock.lock()
                self.droppedOrphanPFrames += 1
                self.statsLock.unlock()
                return
            }

            if pkt.isKeyframe, let sps = pkt.sps, let pps = pkt.pps {
                if sps != self.currentSPS || pps != self.currentPPS || self.session == nil {
                    guard self.rebuildSession(sps: sps, pps: pps) else {
                        self.hasValidReference = false
                        self.statsLock.lock()
                        self.decodeErrors += 1
                        self.statsLock.unlock()
                        return
                    }
                }
                self.hasValidReference = true
            }

            guard let s = self.session, let fmt = self.formatDesc else {
                self.statsLock.lock()
                self.droppedOrphanPFrames += 1
                self.statsLock.unlock()
                return
            }

            let count = pkt.avccPayload.count
            var blockOut: CMBlockBuffer?
            let memStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: count,
                flags: 0,
                blockBufferOut: &blockOut
            )
            guard memStatus == kCMBlockBufferNoErr, let block = blockOut else {
                self.statsLock.lock()
                self.decodeErrors += 1
                self.statsLock.unlock()
                return
            }
            let replaceStatus = pkt.avccPayload.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
            }
            guard replaceStatus == kCMBlockBufferNoErr else {
                self.statsLock.lock()
                self.decodeErrors += 1
                self.statsLock.unlock()
                return
            }

            var sampleBuffer: CMSampleBuffer?
            var sampleSize = count
            let sbStatus = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                formatDescription: fmt,
                sampleCount: 1,
                sampleTimingEntryCount: 0,
                sampleTimingArray: nil,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            )
            guard sbStatus == noErr, let sb = sampleBuffer else {
                self.statsLock.lock()
                self.decodeErrors += 1
                self.statsLock.unlock()
                return
            }

            var outFlags: VTDecodeInfoFlags = []
            let decStatus = VTDecompressionSessionDecodeFrame(
                s,
                sampleBuffer: sb,
                flags: [],
                infoFlagsOut: &outFlags
            ) { [weak self] status, _, imageBuffer, _, _ in
                guard let self else { return }
                guard status == noErr, let pb = imageBuffer else {
                    self.statsLock.lock()
                    self.decodeErrors += 1
                    self.statsLock.unlock()
                    return
                }
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                let nowUs = FZT2Packet.nowMicros()
                let nowNs = DispatchTime.now().uptimeNanoseconds

                self.statsLock.lock()
                self.decodedFrames += 1
                self.decodedResolutions.append((w, h))
                self.frameTimestampsNs.append(nowNs)
                self.receivedTiers.append(tier)
                if let capUs = captureTimestampUs, nowUs >= capUs {
                    self.e2eLatenciesMs.append(Double(nowUs - capUs) / 1000.0)
                }
                self.statsLock.unlock()
            }
            if decStatus != noErr {
                self.hasValidReference = false
                self.statsLock.lock()
                self.decodeErrors += 1
                self.statsLock.unlock()
            } else {
                VTDecompressionSessionWaitForAsynchronousFrames(s)
            }
        }
    }

    func markReferenceBroken() {
        queue.sync {
            self.hasValidReference = false
        }
    }

    private func rebuildSession(sps: Data, pps: Data) -> Bool {
        teardownSession()
        var fmt: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &fmt
                        )
                    }
                }
            }
        }
        guard status == noErr, let format = fmt else { return false }

        let spec: [String: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true
        ]
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var newSession: VTDecompressionSession?
        let decStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard decStatus == noErr, let s = newSession else { return false }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        self.session = s
        self.formatDesc = format
        self.currentSPS = sps
        self.currentPPS = pps
        return true
    }

    private func teardownSession() {
        if let s = session {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        formatDesc = nil
        currentSPS = nil
        currentPPS = nil
    }

    deinit {
        queue.sync { teardownSession() }
    }

    func snapshot() -> (frames: Int, orphanDropped: Int, errors: Int, minW: Int, minH: Int, lastW: Int, lastH: Int, effectiveFPS: Double, p50Ms: Double, p95Ms: Double, maxMs: Double) {
        statsLock.lock()
        defer { statsLock.unlock() }
        let minW = decodedResolutions.map(\.width).min() ?? 0
        let minH = decodedResolutions.map(\.height).min() ?? 0
        let lastW = decodedResolutions.last?.width ?? 0
        let lastH = decodedResolutions.last?.height ?? 0
        var fps = 0.0
        if frameTimestampsNs.count >= 2,
           let first = frameTimestampsNs.first,
           let last = frameTimestampsNs.last,
           last > first {
            let elapsed = Double(last - first) / 1_000_000_000.0
            fps = Double(frameTimestampsNs.count - 1) / elapsed
        }
        let sorted = e2eLatenciesMs.sorted()
        let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let maxL = sorted.last ?? 0
        return (decodedFrames, droppedOrphanPFrames, decodeErrors, minW, minH, lastW, lastH, fps, p50, p95, maxL)
    }
}

// MARK: - 48 kHz Stereo FZS2 Generator & Verifier

final class E2EAudioGenerator {
    let streamID: UInt16
    private var nextSeq: UInt32
    private var phase: Double = 0

    init(streamID: UInt16 = UInt16.random(in: 1...65535), startSequence: UInt32 = 0) {
        self.streamID = streamID
        self.nextSeq = startSequence
    }

    func makeTonePacket(frequencyHz: Double = 440.0, amplitude: Double = 0.35) -> Data {
        let frames = Int(FZS2Packet.standardFrameCount) // 360
        let channels = Int(FZS2Packet.standardChannels)  // 2
        var pcm = Data(capacity: frames * channels * 2)
        let sampleRate = 48_000.0
        let dPhase = 2.0 * Double.pi * frequencyHz / sampleRate
        for _ in 0..<frames {
            let sampleF = sin(phase) * amplitude * Double(Int16.max)
            let sample = Int16(max(-32767.0, min(32767.0, sampleF)))
            let le = sample.littleEndian
            withUnsafeBytes(of: le) { pcm.append(contentsOf: $0) } // L
            withUnsafeBytes(of: le) { pcm.append(contentsOf: $0) } // R
            phase += dPhase
            if phase >= 2.0 * Double.pi { phase -= 2.0 * Double.pi }
        }
        let pkt = FZS2Packet(
            streamID: streamID,
            sequence: nextSeq,
            sampleRateCode: FZS2Packet.standardSampleRateCode,
            frameCount: FZS2Packet.standardFrameCount,
            channelCount: FZS2Packet.standardChannels,
            flags: FZS2Packet.flagPCM,
            pcmPayload: pcm
        )
        nextSeq &+= 1
        return pkt.pack()
    }

    func makeMuteFlushPacket() -> Data {
        let pkt = FZS2Packet(
            streamID: streamID,
            sequence: nextSeq,
            sampleRateCode: FZS2Packet.standardSampleRateCode,
            frameCount: 0,
            channelCount: FZS2Packet.standardChannels,
            flags: FZS2Packet.flagMuteFlush,
            pcmPayload: Data()
        )
        nextSeq &+= 1
        return pkt.pack()
    }
}

final class E2EAudioVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSeq: UInt32?
    private var lastArrivalNs: UInt64?

    private(set) var pcmPackets = 0
    private(set) var flushPackets = 0
    private(set) var gaps = 0
    private(set) var duplicates = 0
    private(set) var invalidFormatCount = 0
    private(set) var maxInterArrivalMs: Double = 0
    private(set) var peakPCM: Int16 = 0
    private(set) var rmsSumSquares: Double = 0
    private(set) var totalSamples: Int = 0

    func ingest(_ pkt: FZS2Packet, arrivalNs: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        defer { lock.unlock() }

        if pkt.sampleRateHz != 48_000 || pkt.channelCount != 2 {
            invalidFormatCount += 1
        }

        if let prev = lastSeq {
            let expectedNext = prev &+ 1
            if pkt.sequence == prev {
                duplicates += 1
            } else if pkt.sequence != expectedNext {
                let delta = pkt.sequence &- prev
                if delta > 1 && delta < 10_000 {
                    gaps += Int(delta - 1)
                } else if delta >= 10_000 {
                    gaps += 1
                }
            }
        }
        lastSeq = pkt.sequence

        if let prevNs = lastArrivalNs, arrivalNs > prevNs {
            let deltaMs = Double(arrivalNs - prevNs) / 1_000_000.0
            if deltaMs > maxInterArrivalMs { maxInterArrivalMs = deltaMs }
        }
        lastArrivalNs = arrivalNs

        if pkt.isMuteFlush {
            flushPackets += 1
        } else {
            pcmPackets += 1
            if pkt.frameCount != FZS2Packet.standardFrameCount {
                invalidFormatCount += 1
            }
            let expectedPayloadBytes = Int(pkt.frameCount) * 4
            if pkt.channelCount == 2 && pkt.pcmPayload.count < expectedPayloadBytes {
                invalidFormatCount += 1
            }
            // Validate via AVAudioPCMBuffer + compute PCM energy
            if pkt.channelCount == 2,
               pkt.frameCount > 0,
               pkt.pcmPayload.count >= expectedPayloadBytes,
               let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true),
               let avBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pkt.frameCount)) {
                avBuf.frameLength = AVAudioFrameCount(pkt.frameCount)
                if let dst = avBuf.int16ChannelData?[0] {
                    let sampleCount = Int(pkt.frameCount) * Int(pkt.channelCount)
                    pkt.pcmPayload.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            memcpy(dst, base, sampleCount * MemoryLayout<Int16>.size)
                            for i in 0..<sampleCount {
                                let s = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                                let absS = s == Int16.min ? Int16.max : abs(s)
                                if absS > peakPCM { peakPCM = absS }
                                let norm = Double(s) / Double(Int16.max)
                                rmsSumSquares += norm * norm
                                totalSamples += 1
                            }
                        }
                    }
                }
            }
        }
    }

    func snapshot() -> (pcmPackets: Int, flushPackets: Int, gaps: Int, duplicates: Int, invalidFormat: Int, maxGapMs: Double, rms: Double, peak: Int16) {
        lock.lock()
        defer { lock.unlock() }
        let rms = totalSamples > 0 ? sqrt(rmsSumSquares / Double(totalSamples)) : 0
        return (pcmPackets, flushPackets, gaps, duplicates, invalidFormatCount, maxInterArrivalMs, rms, peakPCM)
    }
}

// MARK: - Opaque-Box Two-Tier Relay Node & Downstream Receiver

final class E2ERelayNode: @unchecked Sendable {
    let name: String
    private let server = E2EWebSocketServer()
    private(set) var listenPort: UInt16 = 0

    private let lock = NSLock()
    private var upstreamPeer: E2EWebSocketPeer?
    private var pendingPeers: [String: E2EWebSocketPeer] = [:]
    private var downstreamPeers: [String: DownstreamState] = [:]

    // Per-tier IDR+SPS/PPS cache for late-joining downstream clients
    private var cachedPrimaryIDR: Data?
    private var cachedSecondaryIDR: Data?
    private var activeTierForDownstream: E2EStreamTier = .primary
    private var seenMessageIDs: Set<String> = []

    private struct DownstreamState {
        let peer: E2EWebSocketPeer
        var tier: E2EStreamTier = .primary
        var needsIDR: Bool = true
        var congestionCount: Int = 0
        var lastCongestionAt: Date?
    }

    var onUpstreamCommand: ((E2ECommandMessage) -> Void)?
    private var forwardedVideoCount = 0
    private var forwardedAudioCount = 0
    private var forwardedControlCount = 0
    private var servedCachedIDRCount = 0
    private var tierSwitchCount = 0

    init(name: String) {
        self.name = name
    }

    func getServedCachedIDRCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return servedCachedIDRCount
    }

    func getTierSwitchCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return tierSwitchCount
    }

    @discardableResult
    func start() throws -> UInt16 {
        guard let port = server.start(preferredPort: nil, onAccept: { [weak self] peer in
            self?.handleNewConnection(peer)
        }) else {
            throw E2ETestError("Relay \(name) failed to bind WebSocket server")
        }
        self.listenPort = port
        return port
    }

    func stop() {
        lock.lock()
        let downstreams = Array(downstreamPeers.values.map(\.peer))
        let pendings = Array(pendingPeers.values)
        downstreamPeers.removeAll()
        pendingPeers.removeAll()
        upstreamPeer = nil
        lock.unlock()
        for p in downstreams { p.close() }
        for p in pendings { p.close() }
        server.stop()
    }

    func forceTier(_ tier: E2EStreamTier) {
        lock.lock()
        if activeTierForDownstream != tier {
            activeTierForDownstream = tier
            tierSwitchCount += 1
            for key in downstreamPeers.keys {
                downstreamPeers[key]?.tier = tier
                downstreamPeers[key]?.needsIDR = true
            }
        }
        lock.unlock()
    }

    func currentTier() -> E2EStreamTier {
        lock.lock()
        defer { lock.unlock() }
        return activeTierForDownstream
    }

    private func handleNewConnection(_ peer: E2EWebSocketPeer) {
        lock.lock()
        pendingPeers[peer.id] = peer
        lock.unlock()

        peer.onCommand = { [weak self, weak peer] msg in
            guard let self, let peer else { return }
            self.handleCommand(msg, from: peer)
        }

        peer.onFZFR = { [weak self] data in
            self?.ingestUpstreamFZFR(data)
        }

        peer.onFZT2 = { [weak self] pkt in
            self?.ingestUpstreamFZT2(pkt)
        }

        peer.onFZS2 = { [weak self] pkt, _ in
            self?.ingestUpstreamFZS2(pkt.pack())
        }

        peer.onClosed = { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.lock.lock()
            self.pendingPeers.removeValue(forKey: peer.id)
            self.downstreamPeers.removeValue(forKey: peer.id)
            if self.upstreamPeer === peer { self.upstreamPeer = nil }
            self.lock.unlock()
        }

        peer.sendCommand(E2ECommandMessage(type: .hello, senderID: "relay-\(name)", senderName: name, payload: E2EPeerNodeRole.relay.rawValue))
    }

    private func handleCommand(_ msg: E2ECommandMessage, from peer: E2EWebSocketPeer) {
        let cmdType = msg.commandType
        if cmdType == .hello {
            if msg.payload == E2EPeerNodeRole.teacher.rawValue {
                lock.lock()
                pendingPeers.removeValue(forKey: peer.id)
                upstreamPeer = peer
                lock.unlock()
                peer.sendCommand(E2ECommandMessage(type: .helloAck, senderID: "relay-\(name)", senderName: name, payload: E2EPeerNodeRole.relay.rawValue))
            } else if msg.payload == E2EPeerNodeRole.relay.rawValue {
                // Loop-free enforcement: reject relay-to-relay forwarding loops
                lock.lock()
                pendingPeers.removeValue(forKey: peer.id)
                lock.unlock()
                peer.sendCommandAndClose(E2ECommandMessage(type: .helloAck, senderID: "relay-\(name)", senderName: name, payload: "loop-rejected"))
            } else {
                // Register downstream student
                let peerID = peer.id
                peer.onCongestion = { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    if var st = self.downstreamPeers[peerID] {
                        st.congestionCount += 1
                        if st.congestionCount >= 2 && st.tier == .primary {
                            st.tier = .secondary
                            st.needsIDR = true
                            self.tierSwitchCount += 1
                        }
                        self.downstreamPeers[peerID] = st
                    }
                    self.lock.unlock()
                }
                var cachedToSend: Data?
                lock.lock()
                pendingPeers.removeValue(forKey: peer.id)
                let tier = activeTierForDownstream
                downstreamPeers[peer.id] = DownstreamState(peer: peer, tier: tier, needsIDR: true)
                cachedToSend = (tier == .primary) ? cachedPrimaryIDR : (cachedSecondaryIDR ?? cachedPrimaryIDR)
                lock.unlock()
                peer.sendCommand(E2ECommandMessage(type: .helloAck, senderID: "relay-\(name)", senderName: name))
                if let cached = cachedToSend {
                    peer.sendVideo(cached, isKeyframe: true, bypassCongestionDrop: true)
                    lock.lock()
                    downstreamPeers[peer.id]?.needsIDR = false
                    servedCachedIDRCount += 1
                    lock.unlock()
                }
            }
            return
        }

        if cmdType == .relayDegrade {
            let targetTier: E2EStreamTier = (msg.payload == "secondary") ? .secondary : .primary
            forceTier(targetTier)
            return
        }

        // Loop-free control proxying
        let isFromUpstream: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return upstreamPeer === peer
        }()

        if isFromUpstream {
            lock.lock()
            let targets = Array(downstreamPeers.values.map(\.peer))
            forwardedControlCount += targets.count
            lock.unlock()
            for t in targets { t.sendCommand(msg) }
        } else {
            // Downstream -> Upstream (e.g. pong, requestKeyframe)
            lock.lock()
            let up = upstreamPeer
            lock.unlock()
            if cmdType == .requestKeyframe {
                // Serve from local IDR cache if available; do NOT escalate to upstream primary!
                lock.lock()
                let tier = downstreamPeers[peer.id]?.tier ?? .primary
                let cached = (tier == .primary) ? cachedPrimaryIDR : (cachedSecondaryIDR ?? cachedPrimaryIDR)
                lock.unlock()
                if let cached {
                    peer.sendVideo(cached, isKeyframe: true, bypassCongestionDrop: true)
                    lock.lock()
                    servedCachedIDRCount += 1
                    lock.unlock()
                    return
                }
            }
            up?.sendCommand(msg)
            onUpstreamCommand?(msg)
        }
    }

    private func ingestUpstreamFZFR(_ fzfrData: Data) {
        guard let inner = FZHVPacket.unwrapFZFR(fzfrData),
              let fzhv = FZHVPacket.unpack(inner) else { return }

        lock.lock()
        if fzhv.isKeyframe {
            cachedPrimaryIDR = fzfrData
        }
        let targets = Array(downstreamPeers)
        forwardedVideoCount += targets.count
        lock.unlock()

        for (id, state) in targets {
            if state.needsIDR && !fzhv.isKeyframe { continue }
            if fzhv.isKeyframe && state.needsIDR {
                lock.lock()
                downstreamPeers[id]?.needsIDR = false
                lock.unlock()
            }
            state.peer.sendVideo(fzfrData, isKeyframe: fzhv.isKeyframe)
        }
    }

    private func ingestUpstreamFZT2(_ pkt: FZT2Packet) {
        guard let fzhv = FZHVPacket.unpack(pkt.innerFZHV) else { return }
        let packed = pkt.pack()

        lock.lock()
        if fzhv.isKeyframe {
            if pkt.tier == .primary { cachedPrimaryIDR = packed }
            else { cachedSecondaryIDR = packed }
        }
        let entries = Array(downstreamPeers)
        lock.unlock()

        for (id, state) in entries {
            guard state.tier == pkt.tier else { continue }
            if state.needsIDR && !fzhv.isKeyframe {
                // Serve cached IDR for this tier if present
                let cached: Data? = {
                    lock.lock()
                    defer { lock.unlock() }
                    return pkt.tier == .primary ? cachedPrimaryIDR : cachedSecondaryIDR
                }()
                if let cached {
                    state.peer.sendVideo(cached, isKeyframe: true, bypassCongestionDrop: true)
                    lock.lock()
                    downstreamPeers[id]?.needsIDR = false
                    servedCachedIDRCount += 1
                    lock.unlock()
                }
                continue
            }
            if fzhv.isKeyframe && state.needsIDR {
                lock.lock()
                downstreamPeers[id]?.needsIDR = false
                lock.unlock()
            }
            state.peer.sendVideo(packed, isKeyframe: fzhv.isKeyframe)
            lock.lock()
            forwardedVideoCount += 1
            lock.unlock()
        }
    }

    private func ingestUpstreamFZS2(_ fzs2Bytes: Data) {
        lock.lock()
        let peers = Array(downstreamPeers.values.map(\.peer))
        forwardedAudioCount += peers.count
        lock.unlock()
        for peer in peers {
            peer.sendAudio(fzs2Bytes)
        }
    }
}

final class E2EDownstreamReceiver: @unchecked Sendable {
    let name: String
    let peer: E2EWebSocketPeer
    let decoder = E2EH264Decoder()
    let audio = E2EAudioVerifier()

    private let lock = NSLock()
    private(set) var receivedCommands: [E2ECommandMessage] = []
    private(set) var helloAckReceived = false

    init(name: String, port: UInt16) {
        self.name = name
        self.peer = E2EWebSocketPeer(host: "127.0.0.1", port: port, id: name)

        peer.onCommand = { [weak self] msg in
            guard let self else { return }
            self.lock.lock()
            self.receivedCommands.append(msg)
            if msg.commandType == .helloAck {
                self.helloAckReceived = true
            }
            self.lock.unlock()
            if msg.commandType == .ping {
                self.peer.sendCommand(E2ECommandMessage(type: .pong, senderID: "stu-\(name)", senderName: name, payload: msg.payload))
            }
        }
        peer.onFZFR = { [weak self] data in
            self?.decoder.decodeFZFR(data)
        }
        peer.onFZT2 = { [weak self] pkt in
            self?.decoder.decodeFZT2(pkt)
        }
        peer.onFZS2 = { [weak self] pkt, arrivalNs in
            self?.audio.ingest(pkt, arrivalNs: arrivalNs)
        }
    }

    func connect(timeout: TimeInterval = 5.0) -> Bool {
        peer.start()
        guard peer.waitUntilReady(timeout: timeout) else { return false }
        peer.sendCommand(E2ECommandMessage(type: .hello, senderID: "stu-\(name)", senderName: name, payload: E2EPeerNodeRole.student.rawValue))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let acked = helloAckReceived
            lock.unlock()
            if acked { return true }
            usleep(20_000)
        }
        return false
    }

    func disconnect() {
        peer.close()
    }

    func commandCount(of type: E2ECommandType) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return receivedCommands.filter { $0.commandType == type }.count
    }
}

// MARK: - Environment & Milestone Capability Probe

final class E2EContext: @unchecked Sendable {
    let repoRoot: String
    let strict: Bool
    let skipBuild: Bool
    let withTCC: Bool

    var releaseAlphaDir: String { (repoRoot as NSString).appendingPathComponent("release/alpha") }
    var teacherAppPath: String { (releaseAlphaDir as NSString).appendingPathComponent("TeacherApp.app") }
    var studentAppPath: String { (releaseAlphaDir as NSString).appendingPathComponent("StudentApp.app") }
    var teacherBinPath: String { (teacherAppPath as NSString).appendingPathComponent("Contents/MacOS/TeacherAppAlpha") }
    var studentBinPath: String { (studentAppPath as NSString).appendingPathComponent("Contents/MacOS/StudentAppAlpha") }
    var teacherDMGPath: String { (releaseAlphaDir as NSString).appendingPathComponent("FocusIn-Alpha-Teacher.dmg") }
    var studentDMGPath: String { (releaseAlphaDir as NSString).appendingPathComponent("FocusIn-Alpha-Student.dmg") }
    var docsReportPath: String { (repoRoot as NSString).appendingPathComponent("docs/FocusIn_AV_Relay_Evaluation_Report.md") }
    var releaseReportPath: String { (releaseAlphaDir as NSString).appendingPathComponent("FocusIn_AV_Relay_Evaluation_Report.md") }

    private var probedRelay = false
    private var _liveRelaySupported = false
    private var _liveSimulcastSupported = false

    init(repoRoot: String, strict: Bool, skipBuild: Bool, withTCC: Bool) {
        self.repoRoot = repoRoot
        self.strict = strict
        self.skipBuild = skipBuild
        self.withTCC = withTCC
    }

    func probeLiveRelayCapabilities() -> (relaySupported: Bool, simulcastSupported: Bool) {
        if probedRelay {
            return (_liveRelaySupported, _liveSimulcastSupported)
        }
        probedRelay = true

        guard FileManager.default.isExecutableFile(atPath: studentBinPath),
              let port = E2ENetUtil.allocateFreeTCPPort() else {
            return (false, false)
        }

        let watcher = DiagLogWatcher()
        watcher.markBaseline()
        let proc = E2EAppProcess(
            executablePath: studentBinPath,
            arguments: ["--relay", "--port", "\(port)", "--student-name", "E2E-CapProbe", "--silent-speaker"]
        )
        do {
            try proc.launch()
        } catch {
            return (false, false)
        }
        defer { proc.terminate() }

        guard E2ENetUtil.waitForLocalTCPListen(port: port, timeout: 6.0, isProcessAlive: { proc.isRunning }) else {
            return (false, false)
        }

        let client = E2EWebSocketPeer(port: port, id: "cap-probe")
        let probeLock = NSLock()
        var gotRelaySignal = false
        var gotSimulcastSignal = false
        let relaySem = DispatchSemaphore(value: 0)

        client.onCommand = { msg in
            probeLock.lock()
            if msg.commandType == .relayAssign || msg.commandType == .relayTelemetry ||
               (msg.commandType == .hello && msg.payload == E2EPeerNodeRole.relay.rawValue) {
                gotRelaySignal = true
            }
            if msg.commandType == .relayDegrade {
                gotSimulcastSignal = true
            }
            if msg.commandType == .relayTelemetry,
               let payload = msg.payload,
               (payload.contains("tier") || payload.contains("primary") || payload.contains("secondary") || payload.contains("FZT2")) {
                gotSimulcastSignal = true
            }
            if msg.commandType == .helloAck && msg.payload == E2EPeerNodeRole.relay.rawValue {
                gotRelaySignal = true
                relaySem.signal()
            }
            probeLock.unlock()
        }
        client.start()
        if client.waitUntilReady(timeout: 3.0) {
            client.sendCommand(E2ECommandMessage(type: .hello, senderID: "e2e-cap", senderName: "TeacherProbe", payload: E2EPeerNodeRole.teacher.rawValue))
            client.sendCommand(E2ECommandMessage(type: .relayRegister, senderID: "e2e-cap", senderName: "TeacherProbe", payload: "teacher"))
            _ = relaySem.wait(timeout: .now() + 0.8)

            // Also probe M3 simulcast/FZT2 actively if M2 relay is active (or check early logs)
            probeLock.lock()
            let relayActive = gotRelaySignal || watcher.readDelta().contains("RelayEngine") || watcher.readDelta().contains("中繼模式")
            probeLock.unlock()
            if relayActive {
                client.sendCommand(E2ECommandMessage(type: .streamStart, senderID: "e2e-cap", senderName: "TeacherProbe", payload: "unicast"))
                let enc = E2EH264Encoder()
                if (try? enc.configure(width: 1920, height: 1080, fps: 30, bitrateMbps: 8.0)) != nil {
                    var idrFZHV: Data?
                    let encLock = NSLock()
                    enc.onEncodedFZHV = { fzhv, isKey in
                        if isKey { encLock.lock(); idrFZHV = fzhv; encLock.unlock() }
                    }
                    try? enc.encodeSyntheticFrame(index: 0, forceIDR: true)
                    enc.flushAndStop()
                    encLock.lock(); let fzhv = idrFZHV; encLock.unlock()
                    if let fzhv {
                        let fzt2 = FZT2Packet(tier: .primary, seq: 0, timestampUs: FZT2Packet.nowMicros(), innerFZHV: fzhv).pack()
                        client.sendVideo(fzt2, isKeyframe: true, bypassCongestionDrop: true)
                        client.sendCommand(E2ECommandMessage(type: .relayDegrade, senderID: "e2e-cap", senderName: "TeacherProbe", payload: "secondary"))
                        usleep(400_000)
                    }
                }
            }
        }
        client.close()

        let delta = watcher.readDelta()
        probeLock.lock()
        if delta.contains("RelayEngine") || delta.contains("中繼模式") {
            gotRelaySignal = true
        }
        if delta.contains("FZT2") || delta.contains("StreamTier") || delta.contains("relayDegrade") {
            gotSimulcastSignal = true
        }
        _liveRelaySupported = gotRelaySignal
        _liveSimulcastSupported = gotSimulcastSignal
        probeLock.unlock()
        return (_liveRelaySupported, _liveSimulcastSupported)
    }

    func executeTest(id: String, tier: Int, feature: E2ETestFeature, name: String, body: () throws -> String) -> E2ETestResult {
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let details = try body()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            return E2ETestResult(id: id, tier: tier, feature: feature, name: name, status: .pass, durationMs: ms, details: details)
        } catch let pending as E2EPendingMilestoneError {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            if strict {
                return E2ETestResult(
                    id: id, tier: tier, feature: feature, name: name,
                    status: .fail("STRICT FAIL (pending \(pending.milestone)): \(pending.reason)"),
                    durationMs: ms, details: pending.reason
                )
            }
            return E2ETestResult(
                id: id, tier: tier, feature: feature, name: name,
                status: .skipPending(milestone: pending.milestone, reason: pending.reason),
                durationMs: ms, details: pending.reason
            )
        } catch {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            return E2ETestResult(id: id, tier: tier, feature: feature, name: name, status: .fail("\(error)"), durationMs: ms, details: "\(error)")
        }
    }
}
