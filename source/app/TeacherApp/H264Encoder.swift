import AppKit
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// H.264 硬體編碼器（VideoToolbox 高畫質低延遲路徑）
/// - 支援 CABAC 熵編碼、High Profile AutoLevel、BT.709 色彩標記與峰值碼率平滑控制，大幅提升桌面文字與細線清晰度
/// - 支援執行期動態調整目標碼率（多裝置自適應）與按需即時請求 IDR 關鍵幀（新學生加入或慢速端恢復）
/// - 輸出：`onEncoded(avccData, isKeyframe, sps, pps)`
final class H264Encoder {
    private let lifecycleLock = NSLock()
    private let stateCondition = NSCondition()
    private var session: VTCompressionSession?
    private var sessionGeneration: UInt64 = 1
    private var isStopping = false
    private var activeEncodeCalls = 0
    private var lastKeyframeTime: CFTimeInterval = 0
    private var _keyframeInterval: CFTimeInterval = 1.5
    var keyframeInterval: CFTimeInterval {
        get {
            stateCondition.lock()
            defer { stateCondition.unlock() }
            return _keyframeInterval
        }
        set {
            stateCondition.lock()
            _keyframeInterval = newValue
            stateCondition.unlock()
        }
    }
    private var forceNextKeyframe = true
    private var lastForcedRequestTime: CFTimeInterval = 0
    private var inFlightCount = 0
    private let maxInFlight = 2
    private var _currentBitrate: Int = 0
    private var _encodedWidth: Int = 0
    private var _encodedHeight: Int = 0
    var currentBitrate: Int {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _currentBitrate
    }
    var encodedWidth: Int {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _encodedWidth
    }
    var encodedHeight: Int {
        stateCondition.lock()
        defer { stateCondition.unlock() }
        return _encodedHeight
    }
    private var onEncoded: ((Data, Bool, Data?, Data?) -> Void)?

    /// 開始編碼。
    func start(width: Int, height: Int, fps: Int, bitrate: Int,
               keyframeInterval: CFTimeInterval = 1.5,
               callback: @escaping (Data, Bool, Data?, Data?) -> Void) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        stopLocked()
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)

        var sessionOut: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(evenW),
            height: Int32(evenH),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: kCFAllocatorDefault,
            outputCallback: Self.outputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sessionOut)
        guard status == noErr, let sessionOut else {
            DiagLog.log("H.264 編碼器建立失敗: \(status)")
            return
        }

        // 高清桌面文字 + 低延遲硬編配置
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_H264EntropyMode,
                             value: kVTH264EntropyMode_CABAC)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: fps as CFNumber)
        let gopFrames = max(fps, Int(Double(fps) * keyframeInterval))
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: gopFrames as CFNumber)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: keyframeInterval as CFNumber)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_Quality,
                             value: 0.88 as CFNumber)

        // 標準色彩空間標記，避免 Retina Display P3 轉碼後偏灰偏淡
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_ColorPrimaries,
                             value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_TransferFunction,
                             value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(sessionOut, key: kVTCompressionPropertyKey_YCbCrMatrix,
                             value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        applyBitrateProperties(sessionOut, bitrate: bitrate)
        VTCompressionSessionPrepareToEncodeFrames(sessionOut)

        stateCondition.lock()
        self.onEncoded = callback
        self._keyframeInterval = keyframeInterval
        self.forceNextKeyframe = true
        self.lastKeyframeTime = 0
        self.lastForcedRequestTime = 0
        self.inFlightCount = 0
        self._currentBitrate = bitrate
        self._encodedWidth = evenW
        self._encodedHeight = evenH
        self.isStopping = false
        self.session = sessionOut
        stateCondition.unlock()

        DiagLog.log("H.264 編碼器啟動（\(evenW)x\(evenH) @\(fps)fps, \(bitrate / 1000)kbps, CABAC High）")
    }

    private func applyBitrateProperties(_ session: VTCompressionSession, bitrate: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: bitrate as CFNumber)
        // 限制單秒峰值不超過平均碼率 1.6 倍，避免複雜桌面切換時產生超大突發包阻塞多機 Wi-Fi
        let peakBytesPerSec = max(64_000, Int(Double(bitrate) / 8.0 * 1.6))
        let limits: [NSNumber] = [NSNumber(value: peakBytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: limits as CFArray)
    }

    /// 執行期平滑更新目標碼率（多裝置數量變化時無縫調整，不中斷串流）。
    func updateBitrate(_ newBitrate: Int) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        stateCondition.lock()
        guard !isStopping, let activeSession = session, abs(newBitrate - _currentBitrate) >= 250_000 else {
            stateCondition.unlock()
            return
        }
        _currentBitrate = newBitrate
        stateCondition.unlock()

        applyBitrateProperties(activeSession, bitrate: newBitrate)
        DiagLog.log("H.264 動態碼率調整為 \(newBitrate / 1000)kbps")
    }

    /// 請求立即產生一個 IDR 關鍵幀（內建 200ms 防抖合併，避免多台學生機同時請求造成關鍵幀風暴）。
    func requestKeyframe() {
        let now = CACurrentMediaTime()
        stateCondition.lock()
        if now - lastForcedRequestTime >= 0.20 {
            forceNextKeyframe = true
            lastForcedRequestTime = now
        }
        stateCondition.unlock()
    }

    /// C 函式：編碼輸出回呼。
    private static let outputCallback: VTCompressionOutputCallback = { refcon, sourceFrameRefcon, status, flags, sampleBuffer in
        guard let refcon else { return }
        let encoder = Unmanaged<H264Encoder>.fromOpaque(refcon).takeUnretainedValue()
        encoder.handleOutput(frameRefcon: sourceFrameRefcon, status: status, flags: flags, sampleBuffer: sampleBuffer)
    }

    /// 壓縮一幀（背景佇列呼叫）。
    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime? = nil) {
        let now = CACurrentMediaTime()
        stateCondition.lock()
        guard !isStopping, let activeSession = session, inFlightCount < maxInFlight else {
            stateCondition.unlock()
            return
        }
        let myGen = sessionGeneration
        inFlightCount += 1
        activeEncodeCalls += 1
        let forceKey = forceNextKeyframe || (now - lastKeyframeTime >= _keyframeInterval)
        if forceKey {
            forceNextKeyframe = false
            lastKeyframeTime = now
        }
        stateCondition.unlock()

        let timestamp = pts ?? CMClockGetTime(CMClockGetHostTimeClock())
        let frameProps: CFDictionary? = forceKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil
        let frameRefcon = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: myGen))

        let encodeStatus = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: timestamp,
            duration: .invalid,
            frameProperties: frameProps,
            sourceFrameRefcon: frameRefcon,
            infoFlagsOut: nil)

        stateCondition.lock()
        activeEncodeCalls = max(0, activeEncodeCalls - 1)
        if encodeStatus != noErr && sessionGeneration == myGen {
            inFlightCount = max(0, inFlightCount - 1)
        }
        if activeEncodeCalls == 0 {
            stateCondition.broadcast()
        }
        stateCondition.unlock()
    }

    private func handleOutput(frameRefcon: UnsafeMutableRawPointer?,
                              status: OSStatus,
                              flags: VTEncodeInfoFlags,
                              sampleBuffer: CMSampleBuffer?) {
        let frameGen = UInt64(UInt(bitPattern: frameRefcon))
        stateCondition.lock()
        let callback: ((Data, Bool, Data?, Data?) -> Void)?
        if frameGen == sessionGeneration && !isStopping {
            inFlightCount = max(0, inFlightCount - 1)
            callback = onEncoded
        } else {
            callback = nil
        }
        stateCondition.unlock()

        guard status == noErr, !flags.contains(.frameDropped),
              let sampleBuffer, let callback,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

        let isKeyframe = sampleBuffer.isKeyFrame
        var sps: Data?
        var pps: Data?
        if isKeyframe {
            (sps, pps) = Self.extractParameterSets(from: formatDesc)
        }
        if let avcc = Self.readAVCC(sampleBuffer) {
            callback(avcc, isKeyframe, sps, pps)
        }
    }

    /// 從格式描述提取 SPS/PPS。
    private static func extractParameterSets(from formatDesc: CMFormatDescription) -> (Data?, Data?) {
        var spsOut: UnsafePointer<UInt8>?
        var spsSize = 0
        var ppsOut: UnsafePointer<UInt8>?
        var ppsSize = 0
        var parameterSetCount = 0
        var nalUnitHeaderLength: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: &spsOut,
            parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &parameterSetCount,
            nalUnitHeaderLengthOut: &nalUnitHeaderLength) == noErr,
            spsSize > 0, let spsOut else { return (nil, nil) }
        let spsData = Data(bytes: spsOut, count: spsSize)
        var ppsData: Data?
        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 1,
            parameterSetPointerOut: &ppsOut,
            parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: &parameterSetCount,
            nalUnitHeaderLengthOut: &nalUnitHeaderLength) == noErr,
            ppsSize > 0, let ppsOut {
            ppsData = Data(bytes: ppsOut, count: ppsSize)
        }
        return (spsData, ppsData)
    }

    /// 單次零中介陣列拷貝讀取 VideoToolbox 輸出的 AVCC（4 位元組長度前綴）VCL NAL 資料，
    /// 同時過濾 SEI (type 6) 與重複的 SPS/PPS (type 7/8)，避免學生端解碼器相容性問題。
    private static func readAVCC(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 4 else { return nil }

        let parseNALUs = { (rawPtr: UnsafePointer<UInt8>, length: Int) -> Data? in
            let rawBuf = UnsafeRawBufferPointer(start: rawPtr, count: length)
            var out = Data(capacity: length)
            var offset = 0
            while offset + 4 <= length {
                let nalLength = Int(UInt32(bigEndian: rawBuf.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard nalLength > 0, offset + 4 + nalLength <= length else { break }
                let nalType = rawPtr[offset + 4] & 0x1F
                // 保留 VCL 影像切片（過濾 SEI=6 / SPS=7 / PPS=8）
                if nalType != 6 && nalType != 7 && nalType != 8 {
                    out.append(rawPtr + offset, count: 4 + nalLength)
                }
                offset += 4 + nalLength
            }
            return out.isEmpty ? nil : out
        }

        var lengthAtOffset = 0
        var reportedTotal = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        if CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0,
                                       lengthAtOffsetOut: &lengthAtOffset,
                                       totalLengthOut: &reportedTotal,
                                       dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
           let dataPointer,
           lengthAtOffset == totalLength,
           reportedTotal == totalLength {
            let rawPtr = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self)
            return parseNALUs(rawPtr, totalLength)
        }

        // 多段非連續 CMBlockBuffer（常見於 4K/5K 大型關鍵幀）：安全拷貝至連續緩衝區避免記憶體越界
        var contiguous = [UInt8](repeating: 0, count: totalLength)
        let copyStatus = contiguous.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }
        return contiguous.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return parseNALUs(base, totalLength)
        }
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        stateCondition.lock()
        isStopping = true
        sessionGeneration &+= 1
        let activeSession = session
        session = nil
        onEncoded = nil
        while activeEncodeCalls > 0 {
            stateCondition.wait()
        }
        inFlightCount = 0
        stateCondition.unlock()

        if let activeSession {
            VTCompressionSessionCompleteFrames(activeSession, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(activeSession)
        }

        stateCondition.lock()
        isStopping = false
        stateCondition.broadcast()
        stateCondition.unlock()
    }

    deinit {
        stop()
    }
}

extension CMSampleBuffer {
    /// 判斷是否為關鍵幀。
    var isKeyFrame: Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }
}
