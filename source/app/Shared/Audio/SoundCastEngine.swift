import AudioToolbox
import AVFAudio
import CoreAudio
import CoreMedia
import Darwin
import Foundation
import QuartzCore

// ============================================================
// FocusIn Sound Cast v2.5 Engine (50-Device AAC-ELD + A/V Lip-Sync)
//
// 1. 封包協議 FZS2：向下相容未壓縮 48kHz PCM (`flagPCM`)，並新增零依賴原生
//    AudioToolbox AAC-ELD (`flagAACELD`, ~96 kbps, 480 frames/10ms) 與
//    AAC-LC (`flagAACLC`, ~128 kbps, 1024 frames/21.3ms) 壓縮，將單機音訊
//    頻寬由 1.55 Mbps 壓縮至 ~96 kbps（節省 16 倍頻寬，支撐 50 台同時投放）。
// 2. 影音同步時間戳 (`flagTimestamped = 0x10`)：每包附帶教師端單調微秒級採集
//    時間戳（與 FZT2 視訊共用 `RelayFramePacket.nowMicros()`），學生端播放環形
//    緩衝即時計算「喇叭當前正播出的媒體時間戳」供視訊管線精準對齊唇音（±12ms）。
// 3. 學生播放 SoundCastPlayer：採用 AVAudioSourceNode 即時拉取式環形緩衝
//    (Pull-Model Ring Buffer)，45ms 低延遲預緩衝與 140ms 抗漂移收斂。
// ============================================================

struct SoundCastPacket {
    /// 4-byte ASCII magic: "FZS2"
    static let magic: [UInt8] = [0x46, 0x5A, 0x53, 0x32]
    static let headerSize: Int = 16
    static let timestampFieldSize: Int = 8
    static let sampleRate: Int = 48_000
    static let channels: Int = 2
    /// 7.5 ms @ 48 kHz = 360 stereo frames (raw PCM fallback)
    static let chunkFrames: Int = 360

    static let flagPCM: UInt8 = 0x01
    static let flagMuteFlush: UInt8 = 0x02
    /// 原生 AudioToolbox AAC-ELD 壓縮音訊（48kHz 立體聲 480 frames = 10ms，約 96 kbps）
    static let flagAACELD: UInt8 = 0x04
    /// 原生 AudioToolbox AAC-LC 壓縮音訊（48kHz 立體聲 1024 frames = 21.3ms，約 128 kbps）
    static let flagAACLC: UInt8 = 0x08
    /// 緊接 16-byte FZS2 標頭之後附帶 8-byte Big-Endian 教師端單調採集時間戳（微秒）
    static let flagTimestamped: UInt8 = 0x10

    let streamID: UInt16
    let sequence: UInt32
    let sampleRateHz: Int
    let frameCount: Int
    let channelCount: Int
    let flags: UInt8
    /// 教師端單調採集時間戳（微秒）；0 表示舊版無時間戳封包
    let captureTimestampUs: UInt64
    /// Raw Int16 LE PCM（當 flagPCM）或壓縮 AAC 存取單元（當 flagAACELD / flagAACLC）
    let pcmBytes: Data

    var isCompressedAAC: Bool {
        (flags & (Self.flagAACELD | Self.flagAACLC)) != 0
    }

    var isAACELD: Bool {
        (flags & Self.flagAACELD) != 0
    }

    static func pack(streamID: UInt16,
                     sequence: UInt32,
                     frameCount: Int,
                     flags: UInt8,
                     pcmSamplesLE: UnsafeBufferPointer<Int16>,
                     captureTimestampUs: UInt64 = 0) -> Data {
        let hasTS = captureTimestampUs > 0
        let effectiveFlags = hasTS ? (flags | flagTimestamped) : flags
        let byteLen = frameCount * 2 * MemoryLayout<Int16>.size
        var out = Data(capacity: headerSize + (hasTS ? timestampFieldSize : 0) + byteLen)
        appendHeader(to: &out, streamID: streamID, sequence: sequence, frameCount: frameCount, flags: effectiveFlags, captureTimestampUs: captureTimestampUs)
        if byteLen > 0, let base = pcmSamplesLE.baseAddress {
            out.append(UnsafeBufferPointer(start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self),
                                           count: byteLen))
        }
        return out
    }

    static func packEncoded(streamID: UInt16,
                            sequence: UInt32,
                            frameCount: Int,
                            flags: UInt8,
                            captureTimestampUs: UInt64,
                            payload: Data) -> Data {
        let hasTS = captureTimestampUs > 0
        let effectiveFlags = hasTS ? (flags | flagTimestamped) : flags
        var out = Data(capacity: headerSize + (hasTS ? timestampFieldSize : 0) + payload.count)
        appendHeader(to: &out, streamID: streamID, sequence: sequence, frameCount: frameCount, flags: effectiveFlags, captureTimestampUs: captureTimestampUs)
        if !payload.isEmpty {
            out.append(payload)
        }
        return out
    }

    private static func appendHeader(to out: inout Data,
                                     streamID: UInt16,
                                     sequence: UInt32,
                                     frameCount: Int,
                                     flags: UInt8,
                                     captureTimestampUs: UInt64) {
        out.append(contentsOf: magic)
        out.append(UInt8((streamID >> 8) & 0xFF))
        out.append(UInt8(streamID & 0xFF))
        out.append(UInt8((sequence >> 24) & 0xFF))
        out.append(UInt8((sequence >> 16) & 0xFF))
        out.append(UInt8((sequence >> 8) & 0xFF))
        out.append(UInt8(sequence & 0xFF))
        let srCode = UInt16(sampleRate / 100) // 480 -> 48,000 Hz
        out.append(UInt8((srCode >> 8) & 0xFF))
        out.append(UInt8(srCode & 0xFF))
        let fc = UInt16(clamping: frameCount)
        out.append(UInt8((fc >> 8) & 0xFF))
        out.append(UInt8(fc & 0xFF))
        out.append(UInt8(channels))
        out.append(flags)
        if (flags & flagTimestamped) != 0 {
            withUnsafeBytes(of: captureTimestampUs.bigEndian) { out.append(contentsOf: $0) }
        }
    }

    static func unpack(_ data: Data) -> SoundCastPacket? {
        guard data.count >= headerSize else { return nil }
        return data.withUnsafeBytes { raw -> SoundCastPacket? in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            guard bytes[0] == magic[0],
                  bytes[1] == magic[1],
                  bytes[2] == magic[2],
                  bytes[3] == magic[3] else { return nil }

            let streamID = (UInt16(bytes[4]) << 8) | UInt16(bytes[5])
            let seq = (UInt32(bytes[6]) << 24)
                | (UInt32(bytes[7]) << 16)
                | (UInt32(bytes[8]) << 8)
                | UInt32(bytes[9])
            let srCode = (UInt16(bytes[10]) << 8) | UInt16(bytes[11])
            let frameCount = Int((UInt16(bytes[12]) << 8) | UInt16(bytes[13]))
            let ch = Int(bytes[14])
            let flags = bytes[15]

            var payloadOffset = headerSize
            var captureTS: UInt64 = 0
            if (flags & flagTimestamped) != 0 {
                guard raw.count >= headerSize + timestampFieldSize else { return nil }
                captureTS = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: headerSize, as: UInt64.self))
                payloadOffset += timestampFieldSize
            }

            if (flags & flagMuteFlush) != 0 && frameCount == 0 {
                return SoundCastPacket(
                    streamID: streamID,
                    sequence: seq,
                    sampleRateHz: max(Int(srCode) * 100, sampleRate),
                    frameCount: 0,
                    channelCount: max(ch, 2),
                    flags: flags,
                    captureTimestampUs: captureTS,
                    pcmBytes: Data()
                )
            }

            guard ch >= 1, frameCount > 0 else { return nil }
            let isAAC = (flags & (flagAACELD | flagAACLC)) != 0
            if isAAC {
                guard raw.count > payloadOffset else { return nil }
                let sub = data.subdata(in: (data.startIndex + payloadOffset)..<data.endIndex)
                return SoundCastPacket(
                    streamID: streamID,
                    sequence: seq,
                    sampleRateHz: max(Int(srCode) * 100, sampleRate),
                    frameCount: frameCount,
                    channelCount: ch,
                    flags: flags,
                    captureTimestampUs: captureTS,
                    pcmBytes: sub
                )
            }

            let expectedBytes = frameCount * ch * 2
            guard raw.count >= payloadOffset + expectedBytes else { return nil }
            let start = data.startIndex + payloadOffset
            let sub = data.subdata(in: start..<(start + expectedBytes))
            return SoundCastPacket(
                streamID: streamID,
                sequence: seq,
                sampleRateHz: max(Int(srCode) * 100, sampleRate),
                frameCount: frameCount,
                channelCount: ch,
                flags: flags,
                captureTimestampUs: captureTS,
                pcmBytes: sub
            )
        }
    }
}

#if !FOCUSIN_STABLE

// MARK: - 零依賴原生 AudioToolbox AAC-ELD / AAC-LC 壓縮編解碼器（1.55 Mbps → ~96 kbps）

final class SoundCastAACEncoder {
    enum Mode {
        case aacELD   // 480 frames (10 ms) @ 96 kbps
        case aacLC    // 1024 frames (21.3 ms) @ 128 kbps

        var formatID: AudioFormatID {
            self == .aacELD ? kAudioFormatMPEG4AAC_ELD : kAudioFormatMPEG4AAC
        }
        var framesPerPacket: Int {
            self == .aacELD ? 480 : 1024
        }
        var targetBitrate: UInt32 {
            self == .aacELD ? 96_000 : 128_000
        }
        var packetFlag: UInt8 {
            self == .aacELD ? SoundCastPacket.flagAACELD : SoundCastPacket.flagAACLC
        }
    }

    let mode: Mode
    private var converter: AudioConverterRef?
    private var maxOutputPacketSize: UInt32 = 1024
    private var inputStaging: [Int16] = []

    init?() {
        if let (conv, maxSize) = Self.makeConverter(mode: .aacELD) {
            self.mode = .aacELD
            self.converter = conv
            self.maxOutputPacketSize = maxSize
            self.inputStaging.reserveCapacity(480 * 8)
            DiagLog.log("SoundCast v2.5 音訊壓縮啟動：AudioToolbox AAC-ELD 48kHz Stereo @ 96kbps（10ms/包）")
        } else if let (conv, maxSize) = Self.makeConverter(mode: .aacLC) {
            self.mode = .aacLC
            self.converter = conv
            self.maxOutputPacketSize = maxSize
            self.inputStaging.reserveCapacity(1024 * 4)
            DiagLog.log("SoundCast v2.5 音訊壓縮啟動：AudioToolbox AAC-LC 48kHz Stereo @ 128kbps（21.3ms/包）")
        } else {
            return nil
        }
    }

    deinit {
        if let conv = converter {
            AudioConverterDispose(conv)
        }
    }

    func reset() {
        inputStaging.removeAll(keepingCapacity: true)
        if let conv = converter {
            AudioConverterReset(conv)
        }
    }

    private static func makeConverter(mode: Mode) -> (AudioConverterRef, UInt32)? {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Double(SoundCastPacket.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Double(SoundCastPacket.sampleRate),
            mFormatID: mode.formatID,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(mode.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard status == noErr, let conv else { return nil }

        var bitrate = mode.targetBitrate
        _ = AudioConverterSetProperty(
            conv,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitrate
        )

        var maxPacketSize: UInt32 = 0
        var propSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioConverterGetProperty(conv, kAudioConverterPropertyMaximumOutputPacketSize, &propSize, &maxPacketSize) != noErr || maxPacketSize == 0 {
            maxPacketSize = 1024
        }
        return (conv, maxPacketSize)
    }

    private final class InputFeedContext {
        let ptr: UnsafeMutableRawPointer
        let byteCount: UInt32
        let frameCount: UInt32
        var consumed = false

        init(ptr: UnsafeMutableRawPointer, byteCount: UInt32, frameCount: UInt32) {
            self.ptr = ptr
            self.byteCount = byteCount
            self.frameCount = frameCount
        }
    }

    /// 編碼一組剛好 `mode.framesPerPacket` 幀之 16-bit 交錯立體聲 PCM 為單一 AAC 封包。
    func encodeFrame(interleavedPCM: UnsafeMutablePointer<Int16>, frameCount: Int) -> Data? {
        guard let conv = converter, frameCount == mode.framesPerPacket else { return nil }
        let inBytes = UInt32(frameCount * 4)
        let ctx = InputFeedContext(ptr: UnsafeMutableRawPointer(interleavedPCM), byteCount: inBytes, frameCount: UInt32(frameCount))
        let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()

        var outBuf = [UInt8](repeating: 0, count: Int(maxOutputPacketSize))
        var outPacketCount: UInt32 = 1
        var outPacketDesc = AudioStreamPacketDescription()

        let status: OSStatus = outBuf.withUnsafeMutableBytes { rawOut in
            var outABL = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: maxOutputPacketSize,
                    mData: rawOut.baseAddress
                )
            )
            return AudioConverterFillComplexBuffer(
                conv,
                { _, ioNumberDataPackets, ioData, _, inUserData -> OSStatus in
                    guard let inUserData else {
                        ioNumberDataPackets.pointee = 0
                        return -1
                    }
                    let c = Unmanaged<InputFeedContext>.fromOpaque(inUserData).takeUnretainedValue()
                    if c.consumed {
                        ioNumberDataPackets.pointee = 0
                        return 0
                    }
                    c.consumed = true
                    ioNumberDataPackets.pointee = c.frameCount
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    ioData.pointee.mBuffers.mDataByteSize = c.byteCount
                    ioData.pointee.mBuffers.mData = c.ptr
                    return noErr
                },
                ctxPtr,
                &outPacketCount,
                &outABL,
                &outPacketDesc
            )
        }

        guard status == noErr, outPacketCount > 0, outPacketDesc.mDataByteSize > 0 else {
            return nil
        }
        return Data(outBuf[0..<Int(outPacketDesc.mDataByteSize)])
    }
}

final class SoundCastAACDecoder {
    private var converter: AudioConverterRef?
    private var activeIsELD: Bool?

    deinit {
        if let conv = converter {
            AudioConverterDispose(conv)
        }
    }

    func reset() {
        if let conv = converter {
            AudioConverterReset(conv)
        }
    }

    private func ensureConverter(isELD: Bool) -> AudioConverterRef? {
        if let conv = converter, activeIsELD == isELD {
            return conv
        }
        if let old = converter {
            AudioConverterDispose(old)
            converter = nil
            activeIsELD = nil
        }

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Double(SoundCastPacket.sampleRate),
            mFormatID: isELD ? kAudioFormatMPEG4AAC_ELD : kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: isELD ? 480 : 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Double(SoundCastPacket.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard status == noErr, let conv else {
            DiagLog.log("SoundCast AAC 解碼器建立失敗 (isELD=\(isELD)): \(status)")
            return nil
        }
        converter = conv
        activeIsELD = isELD
        return conv
    }

    private final class DecodeInputContext {
        let dataPtr: UnsafeMutableRawPointer
        let byteSize: UInt32
        var packetDesc: AudioStreamPacketDescription
        var consumed = false

        init(dataPtr: UnsafeMutableRawPointer, byteSize: UInt32) {
            self.dataPtr = dataPtr
            self.byteSize = byteSize
            self.packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: byteSize
            )
        }
    }

    func decode(_ payload: Data, isELD: Bool, expectedFrames: Int) -> ([Float], [Float])? {
        guard !payload.isEmpty, let conv = ensureConverter(isELD: isELD) else { return nil }
        let framesToDecode = max(expectedFrames, isELD ? 480 : 1024)
        var interleavedOut = [Float](repeating: 0, count: framesToDecode * 2)
        var outPackets = UInt32(framesToDecode)

        var payloadCopy = [UInt8](payload)
        let status: OSStatus = payloadCopy.withUnsafeMutableBytes { inRaw in
            guard let inBase = inRaw.baseAddress else { return -1 }
            let ctx = DecodeInputContext(dataPtr: inBase, byteSize: UInt32(inRaw.count))
            let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()

            return interleavedOut.withUnsafeMutableBytes { outRaw in
                var outABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                )
                return AudioConverterFillComplexBuffer(
                    conv,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData -> OSStatus in
                        guard let inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return -1
                        }
                        let c = Unmanaged<DecodeInputContext>.fromOpaque(inUserData).takeUnretainedValue()
                        if c.consumed {
                            ioNumberDataPackets.pointee = 0
                            return 0
                        }
                        c.consumed = true
                        ioNumberDataPackets.pointee = 1
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = 2
                        ioData.pointee.mBuffers.mDataByteSize = c.byteSize
                        ioData.pointee.mBuffers.mData = c.dataPtr
                        if let outDescPtr = outDataPacketDescription {
                            withUnsafeMutablePointer(to: &c.packetDesc) { ptr in
                                outDescPtr.pointee = ptr
                            }
                        }
                        return noErr
                    },
                    ctxPtr,
                    &outPackets,
                    &outABL,
                    nil
                )
            }
        }

        guard status == noErr, outPackets > 0 else { return nil }
        let n = min(Int(outPackets), framesToDecode)
        var left = [Float](repeating: 0, count: n)
        var right = [Float](repeating: 0, count: n)
        for i in 0..<n {
            left[i] = interleavedOut[i * 2]
            right[i] = interleavedOut[i * 2 + 1]
        }
        return (left, right)
    }
}

// MARK: - 教師端系統聲音採集與封包器

final class SoundCastCapturer {
    /// 供 SCStream `.audio` 直接掛載之專屬高優先級串行佇列
    let captureQueue = DispatchQueue(label: "focusin.soundcast.capture", qos: .userInteractive)

    /// 封裝完成之 FZS2 二進位封包回呼（於 captureQueue 觸發）
    var onPacket: ((Data) -> Void)?
    /// 即時音量峰值回呼（0.0...1.0，約 15Hz 節流供 UI 音量表顯示）
    var onLevelUpdate: ((Float) -> Void)?

    private var streamID: UInt16 = UInt16.random(in: 1...UInt16.max)
    private var sequence: UInt32 = 0
    private var isMuted: Bool = false

    /// 預設啟用 AAC-ELD/AAC-LC 壓縮（可透過 `--raw-audio` 退回未壓縮 PCM 供除錯）
    private let aacEncoder: SoundCastAACEncoder? = CommandLine.arguments.contains("--raw-audio")
        ? nil
        : SoundCastAACEncoder()

    /// 48kHz 立體聲交錯 Int16 暫存區
    private var stagingInterleaved: [Int16] = []
    /// 測試和弦專用暫存區，避免與即時系統音訊交錯污染 `stagingInterleaved`
    private var chimeStagingInterleaved: [Int16] = []
    private var isChimeActive = false

    // AudioToolbox 高品質抗混疊重取樣器（優先使用 AudioConverter 高品質多相濾波，失敗退回線性插值）
    private var resamplerConverter: AudioConverterRef?
    private var resamplerConverterRate: Double = 0
    private var resampleSourceRate: Double = 0
    private var resamplePhase: Double = 0
    private var hasPrevSample = false
    private var prevLeft: Float = 0
    private var prevRight: Float = 0

    // 靜音幀節流 (DTX)：連續靜音超過 300ms 自動暫停發包，50 台簡報/寫程式場景極度省電省空口
    private let dtxEnabled = !CommandLine.arguments.contains("--no-dtx")
    private let dtxSilenceThreshold: Float = 0.0003   // ~ -70 dBFS
    private let dtxSilenceHoldFrames: Int = 14_400    // 300 ms @ 48 kHz
    private var consecutiveSilentFrames: Int = 0
    private var isInDTXSilence: Bool = false
    private var dtxSuppressedBlocksWindow: Int = 0

    // 診斷與 UI 節流狀態
    private var didLogFormat = false
    private var smoothedLevel: Float = 0
    private var lastLevelReportTime: TimeInterval = 0
    private var lastDiagTime: TimeInterval = 0
    private var sentPacketsWindow: Int = 0
    private var chimeTimer: DispatchSourceTimer?

    init() {
        stagingInterleaved.reserveCapacity(1024 * 8)
    }

    deinit {
        if let conv = resamplerConverter {
            AudioConverterDispose(conv)
        }
    }

    func startNewSession(muted: Bool) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.chimeTimer?.cancel()
            self.chimeTimer = nil
            self.isChimeActive = false
            self.chimeStagingInterleaved.removeAll(keepingCapacity: true)
            var nextID = UInt16.random(in: 1...UInt16.max)
            if nextID == self.streamID { nextID = nextID &+ 1 }
            if nextID == 0 { nextID = 1 }
            self.streamID = nextID
            self.sequence = 0
            self.isMuted = muted
            self.stagingInterleaved.removeAll(keepingCapacity: true)
            self.aacEncoder?.reset()
            if let conv = self.resamplerConverter {
                AudioConverterReset(conv)
            }
            self.resamplePhase = 0
            self.hasPrevSample = false
            self.prevLeft = 0
            self.prevRight = 0
            self.consecutiveSilentFrames = 0
            self.isInDTXSilence = false
            self.dtxSuppressedBlocksWindow = 0
            self.didLogFormat = false
            self.smoothedLevel = 0
            self.sentPacketsWindow = 0
            DiagLog.log("SoundCast v2.5 採集啟動: streamID=\(nextID) muted=\(muted) dtx=\(self.dtxEnabled) codec=\(self.aacEncoder?.mode == .aacELD ? "AAC-ELD" : (self.aacEncoder?.mode == .aacLC ? "AAC-LC" : "PCM"))")
        }
    }

    func setMuted(_ muted: Bool) {
        captureQueue.async { [weak self] in
            guard let self, self.isMuted != muted else { return }
            self.isMuted = muted
            self.stagingInterleaved.removeAll(keepingCapacity: true)
            self.aacEncoder?.reset()
            if muted {
                self.smoothedLevel = 0
                self.onLevelUpdate?(0)
                let empty = [Int16]()
                let flushPacket = empty.withUnsafeBufferPointer { buf in
                    SoundCastPacket.pack(
                        streamID: self.streamID,
                        sequence: self.nextSequence(),
                        frameCount: 0,
                        flags: SoundCastPacket.flagMuteFlush,
                        pcmSamplesLE: buf,
                        captureTimestampUs: RelayFramePacket.nowMicros()
                    )
                }
                self.onPacket?(flushPacket)
            }
            DiagLog.log("SoundCast v2.5 靜音切換: muted=\(muted)")
        }
    }

    func stopSession() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.chimeTimer?.cancel()
            self.chimeTimer = nil
            self.isChimeActive = false
            self.chimeStagingInterleaved.removeAll(keepingCapacity: true)
            self.stagingInterleaved.removeAll(keepingCapacity: true)
            self.aacEncoder?.reset()
            let empty = [Int16]()
            let flush = empty.withUnsafeBufferPointer { buf in
                SoundCastPacket.pack(
                    streamID: self.streamID,
                    sequence: self.nextSequence(),
                    frameCount: 0,
                    flags: SoundCastPacket.flagMuteFlush,
                    pcmSamplesLE: buf,
                    captureTimestampUs: RelayFramePacket.nowMicros()
                )
            }
            self.onPacket?(flush)
            self.smoothedLevel = 0
            self.onLevelUpdate?(0)
        }
    }

    /// 以真實時間節奏發送雙音和弦測試音（C5 → G5），供教師課前確認學生端喇叭正常發聲。
    func emitTestChime() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.chimeTimer?.cancel()
            self.chimeTimer = nil
            self.isChimeActive = true
            self.stagingInterleaved.removeAll(keepingCapacity: true)
            self.chimeStagingInterleaved.removeAll(keepingCapacity: true)
            self.resamplePhase = 0
            self.hasPrevSample = false
            self.prevLeft = 0
            self.prevRight = 0

            let sliceFrames = 960
            let totalSlices = 21
            let toneFrames = 18 * sliceFrames
            let half = toneFrames / 2
            let totalFrames = totalSlices * sliceFrames
            var left = [Float](repeating: 0, count: totalFrames)
            var right = [Float](repeating: 0, count: totalFrames)
            let sr = Double(SoundCastPacket.sampleRate)

            for i in 0..<toneFrames {
                let freq = i < half ? 523.25 : 783.99
                let localIdx = i < half ? i : (i - half)
                let localLen = Double(half)
                let t = Double(i) / sr
                let attack = min(Double(localIdx) / (sr * 0.008), 1.0)
                let decay = exp(-3.5 * Double(localIdx) / localLen)
                let env = Float(attack * decay * 0.28)
                let sample = Float(sin(2.0 * .pi * freq * t)) * env
                left[i] = sample
                right[i] = sample
            }

            var sliceIndex = 0
            let timer = DispatchSource.makeTimerSource(queue: self.captureQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard sliceIndex < totalSlices else {
                    self.chimeTimer?.cancel()
                    self.chimeTimer = nil
                    self.isChimeActive = false
                    self.chimeStagingInterleaved.removeAll(keepingCapacity: true)
                    self.stagingInterleaved.removeAll(keepingCapacity: true)
                    self.resamplePhase = 0
                    self.hasPrevSample = false
                    if self.isMuted {
                        self.smoothedLevel = 0
                        self.onLevelUpdate?(0)
                    }
                    return
                }
                let start = sliceIndex * sliceFrames
                let end = start + sliceFrames
                sliceIndex += 1
                self.ingestChime48k(
                    left: Array(left[start..<end]),
                    right: Array(right[start..<end])
                )
            }
            self.chimeTimer = timer
            timer.resume()
            DiagLog.log("SoundCast v2.5 開始發送即時節流測試和弦音訊 (\(totalFrames) frames)")
        }
    }

    /// 由 SCStreamOutput（已在 captureQueue 上）直接餵入系統音訊 CMSampleBuffer
    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard !isMuted, !isChimeActive else { return }
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }

        let asbd = asbdPtr.pointee
        let inRate = asbd.mSampleRate
        let channels = Int(asbd.mChannelsPerFrame)
        let bits = Int(asbd.mBitsPerChannel)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0

        guard inRate >= 8_000, inRate <= 192_000, channels >= 1, bits >= 16 else { return }

        if !didLogFormat {
            didLogFormat = true
            DiagLog.log("SoundCast v2.5 捕獲音訊格式: rate=\(inRate) ch=\(channels) bits=\(bits) float=\(isFloat) planar=\(isNonInterleaved) bigEndian=\(isBigEndian) frames=\(numFrames)")
        }

        guard let (inLeft, inRight) = Self.extractNormalizedStereo(
            from: sampleBuffer,
            frameCount: numFrames,
            channels: channels,
            bitsPerChannel: bits,
            isFloat: isFloat,
            isNonInterleaved: isNonInterleaved,
            isBigEndian: isBigEndian
        ) else {
            return
        }

        if abs(inRate - Double(SoundCastPacket.sampleRate)) <= 1.0 {
            ingestStereo48k(left: inLeft, right: inRight, forceSendWhenMuted: false)
        } else {
            let (outL, outR) = resampleTo48k(left: inLeft, right: inRight, sourceRate: inRate)
            if !outL.isEmpty {
                ingestStereo48k(left: outL, right: outR, forceSendWhenMuted: false)
            }
        }
    }

    // MARK: - 內部重取樣與切片封裝

    private func nextSequence() -> UInt32 {
        let current = sequence
        sequence &+= 1
        return current
    }

    private final class ResampleFeedContext {
        let ptr: UnsafeMutableRawPointer
        let byteCount: UInt32
        let frameCount: UInt32
        var consumed = false

        init(ptr: UnsafeMutableRawPointer, byteCount: UInt32, frameCount: UInt32) {
            self.ptr = ptr
            self.byteCount = byteCount
            self.frameCount = frameCount
        }
    }

    private func ensureAudioConverterResampler(sourceRate: Double) -> AudioConverterRef? {
        if let conv = resamplerConverter, abs(resamplerConverterRate - sourceRate) <= 1.0 {
            return conv
        }
        if let old = resamplerConverter {
            AudioConverterDispose(old)
            resamplerConverter = nil
            resamplerConverterRate = 0
        }
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sourceRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Double(SoundCastPacket.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        guard AudioConverterNew(&inDesc, &outDesc, &conv) == noErr, let conv else {
            return nil
        }
        var quality = UInt32(kAudioConverterQuality_High)
        _ = AudioConverterSetProperty(
            conv,
            kAudioConverterSampleRateConverterQuality,
            UInt32(MemoryLayout<UInt32>.size),
            &quality
        )
        resamplerConverter = conv
        resamplerConverterRate = sourceRate
        return conv
    }

    private func resampleTo48k(left: [Float], right: [Float], sourceRate: Double) -> ([Float], [Float]) {
        let n = min(left.count, right.count)
        guard n > 0 else { return ([], []) }

        // Path A：AudioToolbox AudioConverter 高品質抗混疊重取樣
        if let conv = ensureAudioConverterResampler(sourceRate: sourceRate) {
            var interleavedIn = [Float](repeating: 0, count: n * 2)
            for i in 0..<n {
                interleavedIn[i * 2] = left[i]
                interleavedIn[i * 2 + 1] = right[i]
            }
            let maxOutFrames = Int(ceil(Double(n) * Double(SoundCastPacket.sampleRate) / sourceRate)) + 16
            var interleavedOut = [Float](repeating: 0, count: maxOutFrames * 2)
            var outPackets = UInt32(maxOutFrames)

            let status: OSStatus = interleavedIn.withUnsafeMutableBytes { inRaw in
                guard let inBase = inRaw.baseAddress else { return -1 }
                let ctx = ResampleFeedContext(ptr: inBase, byteCount: UInt32(inRaw.count), frameCount: UInt32(n))
                let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()
                return interleavedOut.withUnsafeMutableBytes { outRaw in
                    var outABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 2,
                            mDataByteSize: UInt32(outRaw.count),
                            mData: outRaw.baseAddress
                        )
                    )
                    return AudioConverterFillComplexBuffer(
                        conv,
                        { _, ioNumberDataPackets, ioData, _, inUserData -> OSStatus in
                            guard let inUserData else {
                                ioNumberDataPackets.pointee = 0
                                return -1
                            }
                            let c = Unmanaged<ResampleFeedContext>.fromOpaque(inUserData).takeUnretainedValue()
                            if c.consumed {
                                ioNumberDataPackets.pointee = 0
                                return 0
                            }
                            c.consumed = true
                            ioNumberDataPackets.pointee = c.frameCount
                            ioData.pointee.mNumberBuffers = 1
                            ioData.pointee.mBuffers.mNumberChannels = 2
                            ioData.pointee.mBuffers.mDataByteSize = c.byteCount
                            ioData.pointee.mBuffers.mData = c.ptr
                            return noErr
                        },
                        ctxPtr,
                        &outPackets,
                        &outABL,
                        nil
                    )
                }
            }
            if status == noErr && outPackets > 0 {
                let outCount = min(Int(outPackets), maxOutFrames)
                var outL = [Float](repeating: 0, count: outCount)
                var outR = [Float](repeating: 0, count: outCount)
                for i in 0..<outCount {
                    outL[i] = interleavedOut[i * 2]
                    outR[i] = interleavedOut[i * 2 + 1]
                }
                return (outL, outR)
            }
        }

        // Path B：保底連續線性重取樣
        if abs(resampleSourceRate - sourceRate) > 1.0 {
            resampleSourceRate = sourceRate
            resamplePhase = 0
            hasPrevSample = false
        }

        let step = sourceRate / Double(SoundCastPacket.sampleRate)
        let estimatedOut = Int(Double(n) / step) + 4
        var outL = [Float]()
        var outR = [Float]()
        outL.reserveCapacity(estimatedOut)
        outR.reserveCapacity(estimatedOut)

        if !hasPrevSample {
            prevLeft = left[0]
            prevRight = right[0]
            hasPrevSample = true
        }

        var pos = resamplePhase
        while pos < Double(n - 1) {
            let idxFloor = Int(floor(pos))
            let frac = Float(pos - floor(pos))
            let l0 = idxFloor < 0 ? prevLeft : left[idxFloor]
            let r0 = idxFloor < 0 ? prevRight : right[idxFloor]
            let idxNext = min(max(idxFloor + 1, 0), n - 1)
            let l1 = left[idxNext]
            let r1 = right[idxNext]
            outL.append(l0 + (l1 - l0) * frac)
            outR.append(r0 + (r1 - r0) * frac)
            pos += step
        }

        resamplePhase = pos - Double(n)
        prevLeft = left[n - 1]
        prevRight = right[n - 1]
        return (outL, outR)
    }

    private func ingestChime48k(left: [Float], right: [Float]) {
        let count = min(left.count, right.count)
        guard count > 0 else { return }

        var blockPeak: Float = 0
        for i in 0..<count {
            let l = left[i].isFinite ? max(-1.0, min(1.0, left[i])) : 0
            let r = right[i].isFinite ? max(-1.0, min(1.0, right[i])) : 0
            let mag = max(abs(l), abs(r))
            if mag > blockPeak { blockPeak = mag }

            let l16 = Int16((l * 32767.0).rounded()).littleEndian
            let r16 = Int16((r * 32767.0).rounded()).littleEndian
            chimeStagingInterleaved.append(l16)
            chimeStagingInterleaved.append(r16)
        }

        smoothedLevel = max(blockPeak, smoothedLevel * 0.82)
        let now = CACurrentMediaTime()
        if now - lastLevelReportTime >= 0.065 {
            lastLevelReportTime = now
            onLevelUpdate?(min(max(smoothedLevel, 0), 1))
        }

        let samplesPerPacket = SoundCastPacket.chunkFrames * 2
        let captureTs = RelayFramePacket.nowMicros()
        while chimeStagingInterleaved.count >= samplesPerPacket {
            let pkt: Data = chimeStagingInterleaved.withUnsafeBufferPointer { fullBuf in
                let slice = UnsafeBufferPointer(start: fullBuf.baseAddress, count: samplesPerPacket)
                return SoundCastPacket.pack(
                    streamID: streamID,
                    sequence: nextSequence(),
                    frameCount: SoundCastPacket.chunkFrames,
                    flags: SoundCastPacket.flagPCM,
                    pcmSamplesLE: slice,
                    captureTimestampUs: captureTs
                )
            }
            chimeStagingInterleaved.removeFirst(samplesPerPacket)
            sentPacketsWindow += 1
            onPacket?(pkt)
        }
    }

    private func ingestStereo48k(left: [Float], right: [Float], forceSendWhenMuted: Bool) {
        guard !isMuted || forceSendWhenMuted else { return }
        let count = min(left.count, right.count)
        guard count > 0 else { return }

        var blockPeak: Float = 0
        for i in 0..<count {
            let l = left[i].isFinite ? max(-1.0, min(1.0, left[i])) : 0
            let r = right[i].isFinite ? max(-1.0, min(1.0, right[i])) : 0
            let mag = max(abs(l), abs(r))
            if mag > blockPeak { blockPeak = mag }
        }

        // DTX 靜音幀節流：連續靜音超過 300ms 自動送出 1 包 flush 並暫停編碼發包，極大降低 50 台空口負荷與耗電
        if dtxEnabled && !forceSendWhenMuted {
            if blockPeak < dtxSilenceThreshold {
                consecutiveSilentFrames += count
                if consecutiveSilentFrames >= dtxSilenceHoldFrames {
                    if !isInDTXSilence {
                        isInDTXSilence = true
                        stagingInterleaved.removeAll(keepingCapacity: true)
                        aacEncoder?.reset()
                        smoothedLevel = 0
                        onLevelUpdate?(0)
                        let empty = [Int16]()
                        let flush = empty.withUnsafeBufferPointer { buf in
                            SoundCastPacket.pack(
                                streamID: self.streamID,
                                sequence: self.nextSequence(),
                                frameCount: 0,
                                flags: SoundCastPacket.flagMuteFlush,
                                pcmSamplesLE: buf,
                                captureTimestampUs: RelayFramePacket.nowMicros()
                            )
                        }
                        onPacket?(flush)
                    }
                    dtxSuppressedBlocksWindow += 1
                    return
                }
            } else {
                consecutiveSilentFrames = 0
                if isInDTXSilence {
                    isInDTXSilence = false
                }
            }
        }

        for i in 0..<count {
            let l = left[i].isFinite ? max(-1.0, min(1.0, left[i])) : 0
            let r = right[i].isFinite ? max(-1.0, min(1.0, right[i])) : 0
            let l16 = Int16((l * 32767.0).rounded()).littleEndian
            let r16 = Int16((r * 32767.0).rounded()).littleEndian
            stagingInterleaved.append(l16)
            stagingInterleaved.append(r16)
        }

        smoothedLevel = max(blockPeak, smoothedLevel * 0.82)
        let now = CACurrentMediaTime()
        if now - lastLevelReportTime >= 0.065 {
            lastLevelReportTime = now
            onLevelUpdate?(min(max(smoothedLevel, 0), 1))
        }

        let nowUs = RelayFramePacket.nowMicros()
        if let encoder = aacEncoder {
            let framesPerPkt = encoder.mode.framesPerPacket
            let samplesPerPacket = framesPerPkt * 2
            while stagingInterleaved.count >= samplesPerPacket {
                let remainingFrames = stagingInterleaved.count / 2
                let offsetUs = UInt64(max(0, remainingFrames - framesPerPkt)) * 1_000_000 / UInt64(SoundCastPacket.sampleRate)
                let pktTimestampUs = nowUs > offsetUs ? (nowUs - offsetUs) : nowUs

                var frameSlice = Array(stagingInterleaved[0..<samplesPerPacket])
                stagingInterleaved.removeFirst(samplesPerPacket)

                let encoded: Data? = frameSlice.withUnsafeMutableBufferPointer { buf in
                    guard let base = buf.baseAddress else { return nil }
                    return encoder.encodeFrame(interleavedPCM: base, frameCount: framesPerPkt)
                }

                if let encoded, !encoded.isEmpty {
                    let pkt = SoundCastPacket.packEncoded(
                        streamID: streamID,
                        sequence: nextSequence(),
                        frameCount: framesPerPkt,
                        flags: encoder.mode.packetFlag,
                        captureTimestampUs: pktTimestampUs,
                        payload: encoded
                    )
                    sentPacketsWindow += 1
                    onPacket?(pkt)
                }
            }
        } else {
            let samplesPerPacket = SoundCastPacket.chunkFrames * 2
            while stagingInterleaved.count >= samplesPerPacket {
                let remainingFrames = stagingInterleaved.count / 2
                let offsetUs = UInt64(max(0, remainingFrames - SoundCastPacket.chunkFrames)) * 1_000_000 / UInt64(SoundCastPacket.sampleRate)
                let pktTimestampUs = nowUs > offsetUs ? (nowUs - offsetUs) : nowUs
                let pkt: Data = stagingInterleaved.withUnsafeBufferPointer { fullBuf in
                    let slice = UnsafeBufferPointer(start: fullBuf.baseAddress, count: samplesPerPacket)
                    return SoundCastPacket.pack(
                        streamID: streamID,
                        sequence: nextSequence(),
                        frameCount: SoundCastPacket.chunkFrames,
                        flags: SoundCastPacket.flagPCM,
                        pcmSamplesLE: slice,
                        captureTimestampUs: pktTimestampUs
                    )
                }
                stagingInterleaved.removeFirst(samplesPerPacket)
                sentPacketsWindow += 1
                onPacket?(pkt)
            }
        }

        if now - lastDiagTime >= 5.0 {
            lastDiagTime = now
            DiagLog.log("SoundCast v2.5 發送統計: 已送出 \(sentPacketsWindow) 包/5s, peak=\(String(format: "%.3f", smoothedLevel))")
            sentPacketsWindow = 0
        }
    }

    // MARK: - 安全無對齊假設之 CMSampleBuffer PCM 擷取

    static func extractNormalizedStereo(from sampleBuffer: CMSampleBuffer,
                                        frameCount: Int,
                                        channels: Int,
                                        bitsPerChannel: Int,
                                        isFloat: Bool,
                                        isNonInterleaved: Bool,
                                        isBigEndian: Bool) -> ([Float], [Float])? {
        let bytesPerSample = max(bitsPerChannel / 8, 1)
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)

        var neededSize: Int = 0
        _ = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: nil
        )

        let fallbackListSize = MemoryLayout<AudioBufferList>.size + max(channels - 1, 0) * MemoryLayout<AudioBuffer>.size
        let exactListSize = neededSize >= MemoryLayout<AudioBufferList>.size ? neededSize : fallbackListSize
        let allocSize = max(exactListSize, 64)
        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: allocSize, alignment: 16)
        defer { rawABL.deallocate() }
        memset(rawABL, 0, allocSize)
        let ablPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)

        var retainedBlock: CMBlockBuffer?
        let ablStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: exactListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &retainedBlock
        )

        if ablStatus == noErr {
            let succeeded = withExtendedLifetime(retainedBlock) { () -> Bool in
                let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
                guard !abl.isEmpty, let buf0 = abl[0].mData else { return false }

                if isNonInterleaved && abl.count >= 2, let buf1 = abl[1].mData {
                    let safeFrames = min(
                        frameCount,
                        Int(abl[0].mDataByteSize) / bytesPerSample,
                        Int(abl[1].mDataByteSize) / bytesPerSample
                    )
                    guard safeFrames > 0 else { return false }
                    for f in 0..<safeFrames {
                        left[f] = readSample(from: buf0, sampleIndex: f, bits: bitsPerChannel, isFloat: isFloat, isBigEndian: isBigEndian)
                        right[f] = readSample(from: buf1, sampleIndex: f, bits: bitsPerChannel, isFloat: isFloat, isBigEndian: isBigEndian)
                    }
                    return true
                } else {
                    let byteLen = Int(abl[0].mDataByteSize)
                    return decodeSingleBuffer(
                        rawBase: buf0,
                        byteLength: byteLen,
                        frameCount: frameCount,
                        channels: channels,
                        bits: bitsPerChannel,
                        isFloat: isFloat,
                        isNonInterleaved: isNonInterleaved,
                        isBigEndian: isBigEndian,
                        leftOut: &left,
                        rightOut: &right
                    )
                }
            }
            if succeeded { return (left, right) }
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let totalLen = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLen >= bytesPerSample else { return nil }
        var contiguous = [UInt8](repeating: 0, count: totalLen)
        let copyStatus = contiguous.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLen, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        let ok = contiguous.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            return decodeSingleBuffer(
                rawBase: base,
                byteLength: totalLen,
                frameCount: frameCount,
                channels: channels,
                bits: bitsPerChannel,
                isFloat: isFloat,
                isNonInterleaved: isNonInterleaved,
                isBigEndian: isBigEndian,
                leftOut: &left,
                rightOut: &right
            )
        }
        return ok ? (left, right) : nil
    }

    private static func decodeSingleBuffer(rawBase: UnsafeRawPointer,
                                           byteLength: Int,
                                           frameCount: Int,
                                           channels: Int,
                                           bits: Int,
                                           isFloat: Bool,
                                           isNonInterleaved: Bool,
                                           isBigEndian: Bool,
                                           leftOut: inout [Float],
                                           rightOut: inout [Float]) -> Bool {
        let bytesPerSample = max(bits / 8, 1)
        if channels == 1 {
            let safeFrames = min(frameCount, byteLength / bytesPerSample)
            guard safeFrames > 0 else { return false }
            for f in 0..<safeFrames {
                let s = readSample(from: rawBase, sampleIndex: f, bits: bits, isFloat: isFloat, isBigEndian: isBigEndian)
                leftOut[f] = s
                rightOut[f] = s
            }
            return true
        } else if isNonInterleaved {
            let planeSamples = byteLength / (channels * bytesPerSample)
            let safeFrames = min(frameCount, planeSamples)
            guard safeFrames > 0 else { return false }
            let rightPlaneOffset = planeSamples * bytesPerSample
            let rightBase = rawBase.advanced(by: rightPlaneOffset)
            for f in 0..<safeFrames {
                leftOut[f] = readSample(from: rawBase, sampleIndex: f, bits: bits, isFloat: isFloat, isBigEndian: isBigEndian)
                rightOut[f] = readSample(from: rightBase, sampleIndex: f, bits: bits, isFloat: isFloat, isBigEndian: isBigEndian)
            }
            return true
        } else {
            let safeFrames = min(frameCount, byteLength / (channels * bytesPerSample))
            guard safeFrames > 0 else { return false }
            for f in 0..<safeFrames {
                let baseIdx = f * channels
                leftOut[f] = readSample(from: rawBase, sampleIndex: baseIdx, bits: bits, isFloat: isFloat, isBigEndian: isBigEndian)
                rightOut[f] = readSample(from: rawBase, sampleIndex: baseIdx + 1, bits: bits, isFloat: isFloat, isBigEndian: isBigEndian)
            }
            return true
        }
    }

    @inline(__always)
    private static func readSample(from base: UnsafeRawPointer,
                                   sampleIndex: Int,
                                   bits: Int,
                                   isFloat: Bool,
                                   isBigEndian: Bool) -> Float {
        if isFloat && bits == 32 {
            let raw = base.loadUnaligned(fromByteOffset: sampleIndex * 4, as: UInt32.self)
            let host = isBigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
            let v = Float(bitPattern: host)
            return v.isFinite ? max(-1.0, min(1.0, v)) : 0.0
        } else if isFloat && bits == 64 {
            let raw = base.loadUnaligned(fromByteOffset: sampleIndex * 8, as: UInt64.self)
            let host = isBigEndian ? UInt64(bigEndian: raw) : UInt64(littleEndian: raw)
            let v = Double(bitPattern: host)
            return v.isFinite ? Float(max(-1.0, min(1.0, v))) : 0.0
        } else if !isFloat && bits == 16 {
            let raw = base.loadUnaligned(fromByteOffset: sampleIndex * 2, as: UInt16.self)
            let host = isBigEndian ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)
            return Float(Int16(bitPattern: host)) / 32768.0
        } else if !isFloat && bits == 32 {
            let raw = base.loadUnaligned(fromByteOffset: sampleIndex * 4, as: UInt32.self)
            let host = isBigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
            return Float(Double(Int32(bitPattern: host)) / 2147483648.0)
        } else if !isFloat && bits == 24 {
            let p = base.advanced(by: sampleIndex * 3).assumingMemoryBound(to: UInt8.self)
            let signed24: Int32
            if isBigEndian {
                let u = (Int32(p[0]) << 16) | (Int32(p[1]) << 8) | Int32(p[2])
                signed24 = (u & 0x800000) != 0 ? (u | ~0xFFFFFF) : u
            } else {
                let u = Int32(p[0]) | (Int32(p[1]) << 8) | (Int32(p[2]) << 16)
                signed24 = (u & 0x800000) != 0 ? (u | ~0xFFFFFF) : u
            }
            return Float(Double(signed24) / 8388608.0)
        }
        return 0.0
    }
}

// MARK: - 即時音訊環形緩衝區（Real-Time IOThread 安全，內建 A/V 同步時鐘追蹤）

final class SoundCastRingBuffer {
    private let capacity: Int
    private let leftRing: UnsafeMutablePointer<Float>
    private let rightRing: UnsafeMutablePointer<Float>
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock_s>

    /// 啟動播放前預先累積幀數：2,160 frames = 45 ms（抗 Wi-Fi 抖動 + 低延遲唇音同步）
    private let prebufferFrames: Int = 2_160
    /// 最高水位上限：6,720 frames = 140 ms；超過時平滑裁剪至 3,120 frames (65 ms)，徹底消除長期時鐘漂移
    private let highWaterFrames: Int = 6_720
    private let targetTrimFrames: Int = 3_120

    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var available: Int = 0
    private var playoutActive: Bool = false

    private var currentGain: Float = 0.0
    private var lastOutLeft: Float = 0.0
    private var lastOutRight: Float = 0.0

    private var activeStreamID: UInt16 = 0
    private var lastSequence: UInt32?

    // A/V 同步時鐘狀態：記錄最新寫入尾端對應之教師端單調微秒時間戳
    private var latestWriteEndTimestampUs: UInt64 = 0
    private var lastWriteWallTime: CFTimeInterval = 0

    private(set) var receivedPacketCount: UInt64 = 0
    private(set) var concealedGapCount: UInt64 = 0
    private(set) var latestPeak: Float = 0.0
    private(set) var renderedFrameCount: UInt64 = 0
    private(set) var maxRenderedPeak: Float = 0.0

    init(capacityFrames: Int = 48_000) {
        self.capacity = capacityFrames
        self.leftRing = .allocate(capacity: capacityFrames)
        self.rightRing = .allocate(capacity: capacityFrames)
        self.leftRing.initialize(repeating: 0, count: capacityFrames)
        self.rightRing.initialize(repeating: 0, count: capacityFrames)
        self.lockPtr = .allocate(capacity: 1)
        self.lockPtr.initialize(to: os_unfair_lock_s())
    }

    deinit {
        leftRing.deallocate()
        rightRing.deallocate()
        lockPtr.deinitOnRelease()
    }

    func reset() {
        os_unfair_lock_lock(lockPtr)
        readIndex = 0
        writeIndex = 0
        available = 0
        playoutActive = false
        currentGain = 0.0
        lastOutLeft = 0.0
        lastOutRight = 0.0
        activeStreamID = 0
        lastSequence = nil
        latestWriteEndTimestampUs = 0
        lastWriteWallTime = 0
        receivedPacketCount = 0
        concealedGapCount = 0
        latestPeak = 0.0
        renderedFrameCount = 0
        maxRenderedPeak = 0.0
        os_unfair_lock_unlock(lockPtr)
    }

    func pushPacket(_ packet: SoundCastPacket, decodedFloatStereo: ([Float], [Float])? = nil) {
        if (packet.flags & SoundCastPacket.flagMuteFlush) != 0 && packet.frameCount == 0 {
            os_unfair_lock_lock(lockPtr)
            readIndex = 0
            writeIndex = 0
            available = 0
            playoutActive = false
            lastSequence = packet.sequence
            activeStreamID = packet.streamID
            latestWriteEndTimestampUs = 0
            lastWriteWallTime = 0
            latestPeak = 0
            os_unfair_lock_unlock(lockPtr)
            return
        }

        let decodedL: [Float]
        let decodedR: [Float]
        var peak: Float = 0

        if let provided = decodedFloatStereo {
            let n = min(provided.0.count, provided.1.count)
            guard n > 0 else { return }
            decodedL = provided.0
            decodedR = provided.1
            for i in 0..<n {
                let m = max(abs(decodedL[i]), abs(decodedR[i]))
                if m > peak { peak = m }
            }
        } else {
            let frames = packet.frameCount
            let ch = max(packet.channelCount, 1)
            guard frames > 0, packet.pcmBytes.count >= frames * ch * 2 else { return }

            var tmpL = [Float](repeating: 0, count: frames)
            var tmpR = [Float](repeating: 0, count: frames)
            let scale: Float = 1.0 / 32768.0

            packet.pcmBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                for f in 0..<frames {
                    let rawL = base.loadUnaligned(fromByteOffset: (f * ch) * 2, as: UInt16.self)
                    let l = Float(Int16(bitPattern: UInt16(littleEndian: rawL))) * scale
                    let r: Float
                    if ch >= 2 {
                        let rawR = base.loadUnaligned(fromByteOffset: (f * ch + 1) * 2, as: UInt16.self)
                        r = Float(Int16(bitPattern: UInt16(littleEndian: rawR))) * scale
                    } else {
                        r = l
                    }
                    tmpL[f] = l
                    tmpR[f] = r
                    let m = max(abs(l), abs(r))
                    if m > peak { peak = m }
                }
            }
            decodedL = tmpL
            decodedR = tmpR
        }

        let frames = min(decodedL.count, decodedR.count)
        guard frames > 0, frames < capacity else { return }

        let nowWall = CACurrentMediaTime()
        os_unfair_lock_lock(lockPtr)
        defer { os_unfair_lock_unlock(lockPtr) }

        if packet.streamID != 0 && packet.streamID != activeStreamID {
            activeStreamID = packet.streamID
            readIndex = 0
            writeIndex = 0
            available = 0
            playoutActive = false
            lastSequence = nil
            latestWriteEndTimestampUs = 0
        }

        if let prevSeq = lastSequence {
            let diff = packet.sequence &- prevSeq
            if diff == 0 || diff > 0x8000_0000 {
                return
            }
            if diff > 1 && diff <= 4 && playoutActive {
                let missingPackets = Int(diff - 1)
                let plcFrames = min(missingPackets * frames, capacity - available)
                let prevL = writeIndex == 0 ? leftRing[capacity - 1] : leftRing[writeIndex - 1]
                let prevR = writeIndex == 0 ? rightRing[capacity - 1] : rightRing[writeIndex - 1]
                for i in 0..<plcFrames {
                    let decay = max(1.0 - Float(i + 1) / Float(max(plcFrames, 1)), 0.0)
                    leftRing[writeIndex] = prevL * decay
                    rightRing[writeIndex] = prevR * decay
                    writeIndex = (writeIndex + 1) % capacity
                }
                available += plcFrames
                concealedGapCount &+= UInt64(missingPackets)
            }
        }
        lastSequence = packet.sequence

        if available + frames > capacity {
            let overflow = (available + frames) - capacity
            readIndex = (readIndex + overflow) % capacity
            available -= overflow
        }

        for i in 0..<frames {
            leftRing[writeIndex] = decodedL[i]
            rightRing[writeIndex] = decodedR[i]
            writeIndex = (writeIndex + 1) % capacity
        }
        available += frames
        receivedPacketCount &+= 1
        latestPeak = max(peak, latestPeak * 0.85)

        if packet.captureTimestampUs > 0 {
            let frameDurationUs = UInt64(frames) * 1_000_000 / UInt64(SoundCastPacket.sampleRate)
            latestWriteEndTimestampUs = packet.captureTimestampUs &+ frameDurationUs
            lastWriteWallTime = nowWall
        }

        if available > highWaterFrames {
            let dropCount = available - targetTrimFrames
            let crossfadeLen = min(64, targetTrimFrames)
            let oldStart = readIndex
            let newStart = (readIndex + dropCount) % capacity
            for k in 0..<crossfadeLen {
                let alpha = Float(k) / Float(crossfadeLen)
                let idxOld = (oldStart + k) % capacity
                let idxNew = (newStart + k) % capacity
                leftRing[idxNew] = leftRing[idxOld] * (1.0 - alpha) + leftRing[idxNew] * alpha
                rightRing[idxNew] = rightRing[idxOld] * (1.0 - alpha) + rightRing[idxNew] * alpha
            }
            readIndex = newStart
            available = targetTrimFrames
        }
    }

    /// 計算「學生端喇叭此刻正在播出的教師端單調時間戳（微秒）」，供視訊管線進行 ±12ms 精準唇音同步。
    /// 若音訊靜音或已停播超過 350ms，回傳 nil（視訊改採零延遲即時渲染）。
    func currentPlayoutTimestampUs(outputLatencyUs: UInt64) -> UInt64? {
        let nowWall = CACurrentMediaTime()
        os_unfair_lock_lock(lockPtr)
        let active = playoutActive
        let endTS = latestWriteEndTimestampUs
        let lastWall = lastWriteWallTime
        let avail = available
        os_unfair_lock_unlock(lockPtr)

        guard active, endTS > 0, (nowWall - lastWall) <= 0.35 else {
            return nil
        }
        let bufferedUs = UInt64(avail) * 1_000_000 / UInt64(SoundCastPacket.sampleRate)
        let totalLagUs = bufferedUs &+ outputLatencyUs
        return endTS > totalLagUs ? (endTS - totalLagUs) : 0
    }

    /// 由 CoreAudio 即時渲染執行緒呼叫：嚴格無鎖外記憶體配置、無 I/O
    func pull(leftOut: UnsafeMutablePointer<Float>,
              rightOut: UnsafeMutablePointer<Float>,
              framesRequested: Int,
              volume: Float) {
        guard framesRequested > 0 else { return }

        os_unfair_lock_lock(lockPtr)
        defer { os_unfair_lock_unlock(lockPtr) }

        if !playoutActive {
            if available >= prebufferFrames {
                playoutActive = true
            } else {
                for i in 0..<framesRequested {
                    lastOutLeft *= 0.90
                    lastOutRight *= 0.90
                    if abs(lastOutLeft) < 1e-5 { lastOutLeft = 0 }
                    if abs(lastOutRight) < 1e-5 { lastOutRight = 0 }
                    leftOut[i] = lastOutLeft
                    rightOut[i] = lastOutRight
                }
                currentGain = 0.0
                latestPeak *= 0.92
                return
            }
        }

        let readable = min(framesRequested, available)
        let gainStep: Float = 1.0 / 96.0

        for i in 0..<readable {
            if currentGain < 1.0 {
                currentGain = min(currentGain + gainStep, 1.0)
            }
            let g = currentGain * volume
            let l = leftRing[readIndex] * g
            let r = rightRing[readIndex] * g
            readIndex = (readIndex + 1) % capacity
            leftOut[i] = l
            rightOut[i] = r
            lastOutLeft = l
            lastOutRight = r
            let mag = max(abs(l), abs(r))
            if mag > maxRenderedPeak { maxRenderedPeak = mag }
        }
        available -= readable
        renderedFrameCount &+= UInt64(readable)

        if readable < framesRequested {
            playoutActive = false
            currentGain = 0.0
            for i in readable..<framesRequested {
                lastOutLeft *= 0.90
                lastOutRight *= 0.90
                if abs(lastOutLeft) < 1e-5 { lastOutLeft = 0 }
                if abs(lastOutRight) < 1e-5 { lastOutRight = 0 }
                leftOut[i] = lastOutLeft
                rightOut[i] = lastOutRight
            }
        }
    }

    func snapshotStats() -> (packets: UInt64, bufferedMs: Int, peak: Float, active: Bool, renderedFrames: UInt64, maxRenderedPeak: Float) {
        os_unfair_lock_lock(lockPtr)
        let pkts = receivedPacketCount
        let ms = (available * 1000) / SoundCastPacket.sampleRate
        let pk = latestPeak
        let act = playoutActive
        let rf = renderedFrameCount
        let mrp = maxRenderedPeak
        os_unfair_lock_unlock(lockPtr)
        return (pkts, ms, pk, act, rf, mrp)
    }
}

private extension UnsafeMutablePointer where Pointee == os_unfair_lock_s {
    func deinitOnRelease() {
        deinitialize(count: 1)
        deallocate()
    }
}

// MARK: - 學生端即時音訊播放引擎（AVAudioSourceNode + AAC-ELD 解碼 + 唇音同步時鐘）

final class SoundCastPlayer {
    private let renderFormat = AVAudioFormat(standardFormatWithSampleRate: Double(SoundCastPacket.sampleRate), channels: 2)!
    private let ringBuffer = SoundCastRingBuffer(capacityFrames: SoundCastPacket.sampleRate)
    private let aacDecoder = SoundCastAACDecoder()
    private let decodeLock = NSLock()
    private let engineQueue = DispatchQueue(label: "focusin.soundcast.player", qos: .userInitiated)
    private let engineQueueKey = DispatchSpecificKey<Void>()

    private var engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?

    private let stateLock = NSLock()
    private var desiredRunning = false
    private var engineStarted = false
    private var startInProgress = false
    private var cachedOutputLatencyUs: UInt64 = 15_000

    private let volumeLockPtr: UnsafeMutablePointer<os_unfair_lock_s>
    private var _outputVolume: Float = 1.0
    var outputVolume: Float {
        get {
            os_unfair_lock_lock(volumeLockPtr)
            let v = _outputVolume
            os_unfair_lock_unlock(volumeLockPtr)
            return v
        }
        set {
            os_unfair_lock_lock(volumeLockPtr)
            _outputVolume = newValue
            os_unfair_lock_unlock(volumeLockPtr)
        }
    }

    var onTelemetry: ((Bool, Float, UInt64) -> Void)?
    private let telemetryLock = NSLock()
    private var lastTelemetryTime: TimeInterval = 0
    private var lastDiagLogTime: TimeInterval = 0

    init() {
        self.volumeLockPtr = .allocate(capacity: 1)
        self.volumeLockPtr.initialize(to: os_unfair_lock_s())
        engineQueue.setSpecific(key: engineQueueKey, value: ())
        engineQueue.sync {
            buildAudioGraph()
        }
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        engine.stop()
        volumeLockPtr.deinitOnRelease()
    }

    /// 供 `StudentVideoPipeline` 查詢目前喇叭端正輸出的媒體時間戳（微秒），實現真正跨串流影音同步。
    func currentAudioClockUs() -> UInt64? {
        stateLock.lock()
        let outLatUs = cachedOutputLatencyUs
        stateLock.unlock()
        return ringBuffer.currentPlayoutTimestampUs(outputLatencyUs: outLatUs)
    }

    private func buildAudioGraph() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }

        let newEngine = AVAudioEngine()
        let ring = self.ringBuffer
        let node = AVAudioSourceNode(format: renderFormat) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftOut = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightOut = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                for idx in 0..<abl.count {
                    if let ptr = abl[idx].mData {
                        memset(ptr, 0, Int(abl[idx].mDataByteSize))
                    }
                }
                return noErr
            }
            let vol = self?.outputVolume ?? 1.0
            ring.pull(leftOut: leftOut, rightOut: rightOut, framesRequested: Int(frameCount), volume: vol)
            return noErr
        }

        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: renderFormat)
        let silentSpeaker = CommandLine.arguments.contains("--silent-speaker")
        newEngine.mainMixerNode.outputVolume = silentSpeaker ? 0.0 : 1.0

        let presentationLatencySec = newEngine.outputNode.presentationLatency
        if presentationLatencySec.isFinite && presentationLatencySec > 0 && presentationLatencySec < 0.5 {
            stateLock.lock()
            cachedOutputLatencyUs = UInt64(presentationLatencySec * 1_000_000)
            stateLock.unlock()
        }

        self.engine = newEngine
        self.sourceNode = node

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleHardwareRouteChange()
        }
    }

    private func handleHardwareRouteChange() {
        engineQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldRestart = self.desiredRunning || self.engineStarted
            self.engineStarted = false
            self.stateLock.unlock()

            DiagLog.log("SoundCast v2.5 偵測到音訊輸出裝置切換，正在無縫重建音訊圖")
            self.engine.stop()
            self.buildAudioGraph()
            if shouldRestart {
                self.startEngineOnQueue()
            }
        }
    }

    func ensureStarted() {
        stateLock.lock()
        if desiredRunning && (engineStarted || startInProgress) {
            stateLock.unlock()
            return
        }
        desiredRunning = true
        if startInProgress {
            stateLock.unlock()
            return
        }
        startInProgress = true
        stateLock.unlock()

        engineQueue.async { [weak self] in
            self?.startEngineOnQueue()
        }
    }

    private func startEngineOnQueue() {
        stateLock.lock()
        let shouldRun = desiredRunning
        stateLock.unlock()
        guard shouldRun else {
            stateLock.lock()
            engineStarted = false
            startInProgress = false
            stateLock.unlock()
            return
        }

        defer {
            stateLock.lock()
            startInProgress = false
            stateLock.unlock()
        }
        do {
            if !engine.isRunning {
                let silentSpeaker = CommandLine.arguments.contains("--silent-speaker")
                engine.mainMixerNode.outputVolume = silentSpeaker ? 0.0 : 1.0
                engine.prepare()
                try engine.start()
                let latSec = engine.outputNode.presentationLatency
                if latSec.isFinite && latSec > 0 && latSec < 0.5 {
                    stateLock.lock()
                    cachedOutputLatencyUs = UInt64(latSec * 1_000_000)
                    stateLock.unlock()
                }
            }
            stateLock.lock()
            let stillDesired = desiredRunning
            engineStarted = stillDesired && engine.isRunning
            stateLock.unlock()
            if !stillDesired && engine.isRunning {
                engine.stop()
            } else {
                DiagLog.log("SoundCast v2.5 學生端音訊引擎已就緒（48kHz Stereo SourceNode + A/V Sync）")
            }
        } catch {
            DiagLog.log("SoundCast v2.5 音訊引擎首次啟動異常，嘗試重建圖形: \(error.localizedDescription)")
            buildAudioGraph()
            do {
                engine.prepare()
                try engine.start()
                stateLock.lock()
                let stillDesired = desiredRunning
                engineStarted = stillDesired && engine.isRunning
                stateLock.unlock()
                if !stillDesired && engine.isRunning {
                    engine.stop()
                } else {
                    DiagLog.log("SoundCast v2.5 音訊引擎重建啟動成功")
                }
            } catch {
                stateLock.lock()
                engineStarted = false
                stateLock.unlock()
                DiagLog.log("SoundCast v2.5 音訊引擎啟動失敗: \(error.localizedDescription)")
            }
        }
    }

    func stopSession() {
        ringBuffer.reset()
        decodeLock.lock()
        aacDecoder.reset()
        decodeLock.unlock()
        telemetryLock.lock()
        lastTelemetryTime = 0
        lastDiagLogTime = 0
        telemetryLock.unlock()

        stateLock.lock()
        desiredRunning = false
        let wasStarted = engineStarted
        engineStarted = false
        stateLock.unlock()

        let resetStats = ringBuffer.snapshotStats()
        onTelemetry?(false, 0, resetStats.packets)

        engineQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shouldStop = !self.desiredRunning
            self.stateLock.unlock()

            if shouldStop && (wasStarted || self.engine.isRunning) {
                self.engine.stop()
                DiagLog.log("SoundCast v2.5 學生端音訊引擎已停止")
            }
        }
    }

    func receive(packetData: Data) {
        guard let packet = SoundCastPacket.unpack(packetData) else { return }

        var decodedStereo: ([Float], [Float])? = nil
        if packet.isCompressedAAC && packet.frameCount > 0 {
            decodeLock.lock()
            decodedStereo = aacDecoder.decode(packet.pcmBytes, isELD: packet.isAACELD, expectedFrames: packet.frameCount)
            decodeLock.unlock()
            guard decodedStereo != nil else { return }
        }

        ringBuffer.pushPacket(packet, decodedFloatStereo: decodedStereo)
        ensureStarted()

        let now = CACurrentMediaTime()
        let stats = ringBuffer.snapshotStats()
        var shouldLogDiag = false
        var shouldEmitTelemetry = false

        telemetryLock.lock()
        if stats.packets == 50 || now - lastDiagLogTime >= 5.0 {
            lastDiagLogTime = now
            shouldLogDiag = true
        }
        if now - lastTelemetryTime >= 0.08 || stats.packets == 1 || (packet.flags & SoundCastPacket.flagMuteFlush) != 0 {
            lastTelemetryTime = now
            shouldEmitTelemetry = true
        }
        telemetryLock.unlock()

        if stats.packets == 1 {
            DiagLog.log("SoundCast v2.5 收到首包音訊: streamID=\(packet.streamID) seq=\(packet.sequence) frames=\(packet.frameCount) aac=\(packet.isCompressedAAC)")
        } else if shouldLogDiag {
            DiagLog.log("SoundCast v2.5 播放統計: 累計=\(stats.packets)包 已渲染=\(stats.renderedFrames)幀 緩衝=\(stats.bufferedMs)ms active=\(stats.active) maxPeak=\(String(format: "%.3f", stats.maxRenderedPeak))")
        }
        if shouldEmitTelemetry {
            onTelemetry?(stats.active, stats.peak, stats.packets)
        }
    }

    var isEngineRunning: Bool {
        if DispatchQueue.getSpecific(key: engineQueueKey) != nil {
            return engine.isRunning
        }
        return engineQueue.sync { engine.isRunning }
    }

    func snapshotTelemetry() -> (packets: UInt64, bufferedMs: Int, peak: Float, active: Bool, renderedFrames: UInt64, maxRenderedPeak: Float) {
        ringBuffer.snapshotStats()
    }

    func debugPullRenderedFrames(count: Int) -> ([Float], [Float]) {
        var l = [Float](repeating: 0, count: count)
        var r = [Float](repeating: 0, count: count)
        l.withUnsafeMutableBufferPointer { lBuf in
            r.withUnsafeMutableBufferPointer { rBuf in
                if let lp = lBuf.baseAddress, let rp = rBuf.baseAddress {
                    ringBuffer.pull(leftOut: lp, rightOut: rp, framesRequested: count, volume: outputVolume)
                }
            }
        }
        return (l, r)
    }
}

#endif
