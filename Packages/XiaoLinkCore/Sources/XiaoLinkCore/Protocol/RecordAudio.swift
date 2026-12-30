import Foundation

/// L2 ch3 录音 / 同传流包解析（对齐 Android xiaolink RecordAudio.kt）
public enum RecordAudio {
    public static let cmdTranslation: UInt8 = 0x43
    public static let cmdSpeechHub: UInt8 = 0x44

    public static let formatPcm: UInt8 = 1
    public static let formatOpus: UInt8 = 2
    public static let formatMbc: UInt8 = 3
    public static let formatMsbc: UInt8 = 4

    private static let headerLen = 5

    public struct Chunk: Sendable {
        public let format: UInt8
        public let audio: Data
    }

    public static func isRecordAudio(_ data: Data) -> Bool {
        guard data.count > 1 else { return false }
        let cmd = data[data.index(data.startIndex, offsetBy: 1)]
        return cmd == cmdTranslation || cmd == cmdSpeechHub
    }

    public static func parse(_ data: Data) -> Chunk? {
        guard isRecordAudio(data), data.count > headerLen else { return nil }
        let b = [UInt8](data)
        let length = (Int(b[3]) << 8) | Int(b[4])
        let end = min(b.count, headerLen + length)
        guard end > headerLen else { return nil }
        return Chunk(format: b[2], audio: Data(b[headerLen..<end]))
    }
}
