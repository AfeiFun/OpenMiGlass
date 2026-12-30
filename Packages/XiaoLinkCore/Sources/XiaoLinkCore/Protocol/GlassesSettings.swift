import Foundation

/// 眼镜系统设置读写（System id 14 读 / id 15 写），内置中英双语标签
public enum GlassesSettings {
    public struct ChoiceOption: Identifiable, Sendable {
        public let value: Int64
        private let zh: String
        private let en: String
        public var id: Int64 { value }
        public var label: String { L(zh, en) }

        public init(_ value: Int64, _ zh: String, _ en: String) {
            self.value = value
            self.zh = zh
            self.en = en
        }
    }

    public enum Kind: Sendable {
        case bool
        case number(min: Int64 = 0, max: Int64 = 255)
        case choice([ChoiceOption])
    }

    public struct Item: Identifiable, Sendable {
        public let path: [Int]
        private let zhLabel: String
        private let enLabel: String
        public let kind: Kind
        public let signed: Bool
        public var label: String { L(zhLabel, enLabel) }
        public var id: String { path.map(String.init).joined(separator: ".") + ":" + enLabel }

        public init(path: [Int], zh: String, en: String, kind: Kind, signed: Bool = false) {
            self.path = path
            self.zhLabel = zh
            self.enLabel = en
            self.kind = kind
            self.signed = signed
        }
    }

    public struct Group: Identifiable, Sendable {
        public let field: Int
        public let bit: Int
        private let zhTitle: String
        private let enTitle: String
        public let items: [Item]
        public var title: String { L(zhTitle, enTitle) }
        public var id: Int { field }

        public init(field: Int, bit: Int, zh: String, en: String, items: [Item]) {
            self.field = field
            self.bit = bit
            self.zhTitle = zh
            self.enTitle = en
            self.items = items
        }
    }

    public static let systemField = 35
    private static let onOff: Kind = .choice([
        ChoiceOption(1, "开", "On"),
        ChoiceOption(2, "关", "Off"),
    ])

    public static let groups: [Group] = [
        Group(field: 7, bit: 64, zh: "相机与拍摄", en: "Camera", items: [
            Item(path: [1], zh: "拍摄按键模式", en: "Shooting mode", kind: .choice([
                ChoiceOption(1, "短按拍照 / 长按录像", "Tap photo / hold video"),
                ChoiceOption(2, "短按录像 / 长按拍照", "Tap video / hold photo"),
            ])),
            Item(path: [2], zh: "单次录像时长", en: "Video duration", kind: .choice([
                ChoiceOption(15, "15 秒", "15 s"),
                ChoiceOption(60, "1 分钟", "1 min"),
                ChoiceOption(120, "2 分钟", "2 min"),
                ChoiceOption(180, "3 分钟", "3 min"),
                ChoiceOption(300, "5 分钟", "5 min"),
                ChoiceOption(600, "10 分钟", "10 min"),
                ChoiceOption(1200, "20 分钟（超限）", "20 min (override)"),
                ChoiceOption(1800, "30 分钟（超限）", "30 min (override)"),
            ])),
            Item(path: [4], zh: "麦克风拾音方向", en: "Mic pickup", kind: .choice([
                ChoiceOption(1, "全向拾音", "All directions"),
                ChoiceOption(2, "前方定向", "Forward"),
            ])),
            Item(path: [5], zh: "过热保护", en: "Overheat protection", kind: .choice([
                ChoiceOption(1, "开", "On"),
                ChoiceOption(2, "关（有风险）", "Off (risky)"),
            ])),
            Item(path: [6], zh: "遮挡提醒", en: "Shield reminder", kind: onOff),
            Item(path: [7], zh: "提示音量", en: "Hint volume", kind: .choice([
                ChoiceOption(1, "自动", "Auto"),
                ChoiceOption(2, "高", "High"),
                ChoiceOption(3, "中", "Medium"),
                ChoiceOption(4, "低", "Low"),
            ])),
            Item(path: [8], zh: "录音手势", en: "Record gesture", kind: .choice([
                ChoiceOption(1, "双指轻触", "Two-finger tap"),
                ChoiceOption(2, "双指长按", "Two-finger hold"),
                ChoiceOption(3, "关闭", "None"),
            ])),
        ]),
        Group(field: 6, bit: 32, zh: "AI 助手", en: "AI Assistant", items: [
            Item(path: [1], zh: "语音唤醒", en: "Voice wake-up", kind: .bool),
            Item(path: [2], zh: "允许 AI 调用相机", en: "Camera access", kind: .bool),
            Item(path: [3], zh: "协同唤醒", en: "Collaboration wake-up", kind: .bool),
            Item(path: [5], zh: "语音音色", en: "Voice tone", kind: .choice([
                ChoiceOption(1, "蜜糖", "Suger"),
                ChoiceOption(2, "西柚", "Pomelo"),
            ])),
        ]),
        Group(field: 8, bit: 128, zh: "音频与耳机", en: "Audio", items: [
            Item(path: [1], zh: "佩戴检测", en: "Wear detection", kind: .bool),
            Item(path: [2], zh: "自适应音量", en: "Adaptive volume", kind: .bool),
            Item(path: [3], zh: "防漏音", en: "Prevent sound leak", kind: .bool),
            Item(path: [4], zh: "音乐播放控制", en: "Music control", kind: .choice([
                ChoiceOption(1, "单击", "Single tap"),
                ChoiceOption(2, "双击", "Double tap"),
            ])),
        ]),
        Group(field: 5, bit: 16, zh: "指示灯", en: "Indicator Light", items: [
            Item(path: [1], zh: "指示灯亮度", en: "Brightness", kind: .choice([
                ChoiceOption(4, "极低", "Lower"),
                ChoiceOption(1, "低", "Low"),
                ChoiceOption(2, "中", "Medium"),
                ChoiceOption(3, "高", "High"),
            ])),
            Item(path: [3], zh: "充电指示灯", en: "Charging light", kind: onOff, signed: true),
        ]),
        Group(field: 9, bit: 256, zh: "固件更新（OTA）", en: "OTA Updates", items: [
            Item(path: [1], zh: "静默更新", en: "Silent update", kind: .bool),
            Item(path: [2, 1], zh: "自动下载更新", en: "Auto download", kind: .bool),
            Item(path: [2, 2], zh: "自动升级固件", en: "Auto upgrade", kind: .bool),
        ]),
        Group(field: 2, bit: 2, zh: "勿扰模式", en: "Do Not Disturb", items: [
            Item(path: [1], zh: "与手机同步", en: "Sync with phone", kind: .bool),
        ]),
        Group(field: 4, bit: 8, zh: "断连提醒", en: "Disconnect Reminder", items: [
            Item(path: [1], zh: "断连提示", en: "Alert", kind: .bool),
        ]),
    ]

    public static let allBits = 1 | 2 | 4 | 8 | 16 | 32 | 64 | 128 | 256 | 512

    public static func request(bits: Int = allBits) -> Data {
        GlassesCommands.system(14, payload: Proto.encode { w in
            w.message(34) { $0.uint(1, bits) }
        })
    }

    public static func write(group: Group, setting: Data) -> Data {
        let sub = (try? Proto.decode(setting)).flatMap { Proto.bytes($0, group.field) } ?? Data()
        return GlassesCommands.system(15, payload: Proto.encode { w in
            w.message(systemField) { $0.bytes(group.field, sub) }
        })
    }

    public static func parse(_ packet: Data) -> Data? {
        guard let envelope = try? Proto.decode(packet),
              Proto.scalar(envelope, 1) == 2,
              Proto.scalar(envelope, 2) == 14,
              let sysBytes = Proto.bytes(envelope, 4),
              let sys = try? Proto.decode(sysBytes) else { return nil }
        return Proto.bytes(sys, systemField)
    }

    public static func get(_ setting: Data, group: Group, item: Item) -> Int64? {
        guard var fields = try? Proto.decode(setting) else { return nil }
        let path = [group.field] + item.path
        for n in path.dropLast() {
            guard let next = Proto.bytes(fields, n), let decoded = try? Proto.decode(next) else { return nil }
            fields = decoded
        }
        guard let raw = Proto.scalar(fields, path.last!) else { return nil }
        return item.signed ? Int64(Int32(truncatingIfNeeded: raw)) : raw
    }

    public static func set(_ setting: Data, group: Group, item: Item, value: Int64) -> Data {
        guard let updated = setPath(setting, path: [group.field] + item.path, value: value) else {
            return setting
        }
        return updated
    }

    private static func setPath(_ message: Data, path: [Int], value: Int64) -> Data? {
        let fields: [Proto.Field]
        if message.isEmpty {
            fields = []
        } else {
            guard let decoded = try? Proto.decode(message) else { return nil }
            fields = decoded
        }
        let n = path[0]
        let replacement: Proto.Field
        if path.count == 1 {
            replacement = Proto.Field(number: n, wireType: 0, value: UInt64(bitPattern: value))
        } else {
            let child = Proto.bytes(fields, n) ?? Data()
            guard let updatedChild = setPath(child, path: Array(path.dropFirst()), value: value) else { return nil }
            replacement = Proto.Field(number: n, wireType: 2, data: updatedChild)
        }
        let lastIdx = fields.lastIndex(where: { $0.number == n })
        let updated: [Proto.Field]
        if let idx = lastIdx {
            updated = fields.enumerated().compactMap { i, f in
                if f.number != n { return f }
                return i == idx ? replacement : nil
            }
        } else {
            updated = fields + [replacement]
        }
        return Proto.encode { w in updated.forEach { w.field($0) } }
    }
}
