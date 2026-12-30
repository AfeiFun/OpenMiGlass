import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// 基于 VideoToolbox 的跨平台（macOS + iOS）H.264/HEVC 硬解与 1 FPS JPEG 抽帧器
public final class VideoFrameSampler: @unchecked Sendable {
    private let decodeQueue = DispatchQueue(label: "com.miglassmod.vt-decode")
    private let previewQueue = DispatchQueue(label: "com.miglassmod.vt-preview")
    private let encodeQueue = DispatchQueue(label: "com.miglassmod.jpeg-encode")
    private let gpuContext = CIContext(options: [.useSoftwareRenderer: false])
    private let cpuContext = CIContext(options: [.useSoftwareRenderer: true])

    private let sampleIntervalSeconds: TimeInterval
    private let maxWidth: CGFloat
    private let jpegQuality: CGFloat
    private let onLog: (String) -> Void
    private let onPreviewFrame: (CGImage, Int, Int) -> Void
    private let onSampledJpeg: (Data) -> Void

    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var currentConfig: Flv.VideoConfig?
    private var consecutiveAsyncErrors = 0

    private let timingLock = NSLock()
    private var lastSampledTime: Date = .distantPast
    private var lastPreviewTime: Date = .distantPast
    private var isRenderingPreview = false
    private var isEncodingJpeg = false

    public init(
        sampleIntervalSeconds: TimeInterval = 1.0,
        maxWidth: CGFloat = 768,
        jpegQuality: CGFloat = 0.7,
        onLog: @escaping (String) -> Void = { _ in },
        onPreviewFrame: @escaping (CGImage, Int, Int) -> Void = { _, _, _ in },
        onSampledJpeg: @escaping (Data) -> Void = { _ in }
    ) {
        self.sampleIntervalSeconds = sampleIntervalSeconds
        self.maxWidth = maxWidth
        self.jpegQuality = jpegQuality
        self.onLog = onLog
        self.onPreviewFrame = onPreviewFrame
        self.onSampledJpeg = onSampledJpeg
    }

    public func onConfig(_ config: Flv.VideoConfig) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            if self.currentConfig == config { return }
            self.currentConfig = config
            self.consecutiveAsyncErrors = 0
            self.teardownSession()
            self.setupSession(config: config)
        }
    }

    public func onFrame(_ frame: Flv.VideoFrame, timestampMs: UInt32) {
        decodeQueue.async { [weak self] in
            guard let self, let config = self.currentConfig else { return }
            if self.session == nil {
                guard frame.key else { return }
                self.setupSession(config: config)
            }
            guard let session = self.session, let formatDesc = self.formatDesc else { return }
            self.decode(frame: frame, timestampMs: timestampMs, config: config, session: session, formatDesc: formatDesc)
        }
    }

    public func reset() {
        timingLock.withLock {
            lastSampledTime = .distantPast
            lastPreviewTime = .distantPast
        }
        decodeQueue.async { [weak self] in
            self?.teardownSession()
            self?.currentConfig = nil
            self?.consecutiveAsyncErrors = 0
        }
    }

    deinit {
        teardownSession()
    }

    private func setupSession(config: Flv.VideoConfig) {
        guard !config.nalus.isEmpty else { return }
        var rawBuffers: [UnsafeMutablePointer<UInt8>] = []
        var sizes: [Int] = []
        defer { rawBuffers.forEach { $0.deallocate() } }

        for nalu in config.nalus where !nalu.isEmpty {
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: nalu.count)
            nalu.copyBytes(to: ptr, count: nalu.count)
            rawBuffers.append(ptr)
            sizes.append(nalu.count)
        }
        guard !rawBuffers.isEmpty else { return }
        let constPointers = rawBuffers.map { UnsafePointer($0) }

        var desc: CMVideoFormatDescription?
        let status: OSStatus
        if config.codec == .avc {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: constPointers.count,
                parameterSetPointers: constPointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &desc
            )
        } else {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: constPointers.count,
                parameterSetPointers: constPointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &desc
            )
        }
        if status == noErr { self.formatDesc = desc }

        guard status == noErr, let desc = formatDesc else {
            onLog("VideoToolbox: FormatDescription failed (\(status))")
            return
        }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        var vtSession: VTDecompressionSession?
        let createSt = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &vtSession
        )
        guard createSt == noErr, let vtSession else {
            onLog("VideoToolbox: session create failed (\(createSt))")
            return
        }
        VTSessionSetProperty(vtSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.session = vtSession
        self.consecutiveAsyncErrors = 0
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        onLog("VideoToolbox: \(config.codec.rawValue) ready (\(dims.width)×\(dims.height))")
    }

    private func decode(
        frame: Flv.VideoFrame,
        timestampMs: UInt32,
        config: Flv.VideoConfig,
        session: VTDecompressionSession,
        formatDesc: CMVideoFormatDescription
    ) {
        let normalized = Flv.toFourByteLengthPrefixed(frame.data, lengthSize: config.lengthSize)
        guard !normalized.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let len = normalized.count
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = normalized.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: len)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(timestampMs), timescale: 1000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = len
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        var infoFlags = VTDecodeInfoFlags()
        let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: decodeFlags, infoFlagsOut: &infoFlags) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status != noErr {
                self.decodeQueue.async {
                    self.consecutiveAsyncErrors += 1
                    if self.consecutiveAsyncErrors >= 5 {
                        self.onLog("VideoToolbox: async decode errors (\(status)) ×\(self.consecutiveAsyncErrors), resetting decoder")
                        self.consecutiveAsyncErrors = 0
                        self.teardownSession()
                    }
                }
                return
            }
            guard let pixelBuffer = imageBuffer else { return }
            self.decodeQueue.async { self.consecutiveAsyncErrors = 0 }
            self.handleDecodedBuffer(pixelBuffer)
        }
        if st != noErr {
            onLog("VideoToolbox: decode failed (\(st)), resetting decoder")
            teardownSession()
        }
    }

    private func handleDecodedBuffer(_ pixelBuffer: CVPixelBuffer) {
        let now = Date()
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)

        // 1. 实时预览渲染移出 VT 回调线程，最高 20 fps，忙时丢帧
        let shouldPreview = timingLock.withLock { () -> Bool in
            guard !isRenderingPreview, now.timeIntervalSince(lastPreviewTime) >= 0.05 else { return false }
            isRenderingPreview = true
            lastPreviewTime = now
            return true
        }
        if shouldPreview {
            previewQueue.async { [weak self] in
                defer { self?.timingLock.withLock { self?.isRenderingPreview = false } }
                guard let self else { return }
                if let cg = self.renderCGImage(ciImage) {
                    self.onPreviewFrame(cg, width, height)
                }
            }
        }

        // 2. 周期性 1 FPS 抽帧 JPEG 发送给 Gemini Live
        let shouldSample = timingLock.withLock { () -> Bool in
            guard !isEncodingJpeg, now.timeIntervalSince(lastSampledTime) >= sampleIntervalSeconds else { return false }
            isEncodingJpeg = true
            lastSampledTime = now
            return true
        }
        guard shouldSample else { return }

        encodeQueue.async { [weak self] in
            defer { self?.timingLock.withLock { self?.isEncodingJpeg = false } }
            guard let self else { return }
            let scale = min(1.0, self.maxWidth / max(1.0, CGFloat(width)))
            let targetImage = scale < 0.99 ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ciImage
            guard let cg = self.renderCGImage(targetImage) else { return }
            guard let jpeg = Self.encodeJpeg(cg, quality: self.jpegQuality) else { return }
            self.onSampledJpeg(jpeg)
        }
    }

    /// 优先 GPU 渲染；若后台/无 GPU 上下文返回 nil，则回退到 CPU 软件渲染
    private func renderCGImage(_ image: CIImage) -> CGImage? {
        if let cg = gpuContext.createCGImage(image, from: image.extent) {
            return cg
        }
        return cpuContext.createCGImage(image, from: image.extent)
    }

    private func teardownSession() {
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        formatDesc = nil
    }

    public static func encodeJpeg(_ cgImage: CGImage, quality: CGFloat = 0.7) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
