import AudioToolbox
import Foundation

/// 基于 AudioToolbox 的跨平台（macOS + iOS）FLV AAC 解码器，输出 16 kHz mono s16le PCM
public final class AacAudioDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.miglassmod.aac-decode")
    private let onLog: (String) -> Void
    private let onPcm: (Data) -> Void

    private var converter: AudioConverterRef?
    private var currentConfig: Flv.AudioConfig?
    private var unsupportedLogged = false
    private var converterSetupFailed = false

    public init(onLog: @escaping (String) -> Void = { _ in }, onPcm: @escaping (Data) -> Void) {
        self.onLog = onLog
        self.onPcm = onPcm
    }

    public func feed(tag: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            switch Flv.parseAudio(tag) {
            case .config(let cfg):
                if self.currentConfig != cfg {
                    self.currentConfig = cfg
                    self.converterSetupFailed = false
                    self.onLog("RTMP: AAC \(cfg.sampleRate) Hz \(cfg.channels) ch")
                    self.teardownConverter()
                    self.setupConverter(cfg)
                }
            case .frame(let rawAac):
                self.decodeFrame(rawAac)
            case .unsupported(let what):
                if !self.unsupportedLogged {
                    self.unsupportedLogged = true
                    self.onLog("RTMP: unsupported audio \(what)")
                }
            case nil:
                break
            }
        }
    }

    public func reset() {
        queue.async { [weak self] in
            self?.teardownConverter()
            self?.currentConfig = nil
            self?.unsupportedLogged = false
            self?.converterSetupFailed = false
        }
    }

    deinit {
        teardownConverter()
    }

    private func setupConverter(_ cfg: Flv.AudioConfig) {
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(cfg.sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(cfg.channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(cfg.sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(cfg.channels * 2),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(cfg.channels * 2),
            mChannelsPerFrame: UInt32(cfg.channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inDesc, &outDesc, &conv)
        guard st == noErr, let conv else {
            converterSetupFailed = true
            onLog("AAC: AudioConverterNew failed (\(st))")
            return
        }
        // 写入 AudioSpecificConfig magic cookie（支持 HE-AAC 等扩展配置）
        if !cfg.specConfig.isEmpty {
            cfg.specConfig.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    _ = AudioConverterSetProperty(
                        conv,
                        kAudioConverterDecompressionMagicCookie,
                        UInt32(cfg.specConfig.count),
                        base
                    )
                }
            }
        }
        self.converter = conv
    }

    /// 显式在堆上分配并固定输入字节与 AudioStreamPacketDescription，彻底消除小帧（≤14B 内联 Data）在回调返回后的悬空指针
    private final class InputContext {
        let buffer: UnsafeMutableRawPointer
        let byteCount: Int
        let packetDescPtr: UnsafeMutablePointer<AudioStreamPacketDescription>
        var consumed = false

        init(_ data: Data) {
            self.byteCount = data.count
            let allocSize = max(1, data.count)
            let mem = UnsafeMutableRawPointer.allocate(byteCount: allocSize, alignment: 1)
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress, data.count > 0 {
                    mem.copyMemory(from: base, byteCount: data.count)
                }
            }
            self.buffer = mem
            let descPtr = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
            descPtr.initialize(to: AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(data.count)
            ))
            self.packetDescPtr = descPtr
        }

        deinit {
            packetDescPtr.deinitialize(count: 1)
            packetDescPtr.deallocate()
            buffer.deallocate()
        }
    }

    private func decodeFrame(_ rawAac: Data) {
        guard !rawAac.isEmpty, let cfg = currentConfig else { return }
        if converter == nil {
            guard !converterSetupFailed else { return }
            setupConverter(cfg)
        }
        guard let converter else { return }

        let framesToDecode: UInt32 = 1024
        let outByteCount = Int(framesToDecode) * cfg.channels * 2
        var outBytes = [UInt8](repeating: 0, count: outByteCount)
        var ioOutputPackets = framesToDecode

        let ctx = InputContext(rawAac)
        let unmanaged = Unmanaged.passRetained(ctx)
        defer { unmanaged.release() }

        let status: OSStatus = outBytes.withUnsafeMutableBytes { outPtr in
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(cfg.channels),
                    mDataByteSize: UInt32(outByteCount),
                    mData: outPtr.baseAddress
                )
            )
            return AudioConverterFillComplexBuffer(
                converter,
                { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                    guard let inUserData else {
                        ioNumberDataPackets.pointee = 0
                        return -1
                    }
                    let c = Unmanaged<InputContext>.fromOpaque(inUserData).takeUnretainedValue()
                    if c.consumed {
                        ioNumberDataPackets.pointee = 0
                        return noErr
                    }
                    c.consumed = true
                    ioNumberDataPackets.pointee = 1
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mData = c.buffer
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(c.byteCount)
                    if let outDescPtr = outDataPacketDescription {
                        outDescPtr.pointee = c.packetDescPtr
                    }
                    return noErr
                },
                unmanaged.toOpaque(),
                &ioOutputPackets,
                &outBufferList,
                nil
            )
        }

        if status == noErr && ioOutputPackets > 0 {
            let validBytes = Int(ioOutputPackets) * cfg.channels * 2
            let pcm = Data(outBytes.prefix(validBytes))
            let pcm16k = PcmResampler.to16kMono(pcm: pcm, sampleRate: cfg.sampleRate, channels: cfg.channels)
            if !pcm16k.isEmpty {
                onPcm(pcm16k)
            }
        }
    }

    private func teardownConverter() {
        if let converter {
            AudioConverterDispose(converter)
            self.converter = nil
        }
    }
}
