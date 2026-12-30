import Foundation

/// 眼镜上报事件解析（对齐 Android xiaolink GlassesEvents.kt）
public enum GlassesEvents {
    public struct MediaFile: Equatable, Sendable {
        public let id: String
        public let type: Int
        public let size: Int64
        public let timestamp: Int64
        public let duration: Int64?
    }

    public struct MisProperty: Equatable, Sendable {
        public let miid: Int64
        public let siid: Int64
        public let piid: Int64
        public let value: String
    }

    public enum Event: Sendable {
        case mediaReport([MediaFile])
        case recordStatus(status: Int64?, file: MediaFile?, duration: Int64?, maxDuration: Int64?)
        case recordResponse(code: Int64, id: String?, duration: Int64?)
        case mediaSyncRequest(channel: Int64?)
        case alertStatus(battery: Int?, cameraStatus: Int64?, recorderStatus: Int64?, storageFree: Int64?, wearMode: Int64?, miscEvent: Int64?)
        case aivsError(code: Int?, message: String?)
        case aivsWakeUp(cmd: Int, requestId: String?, transactionId: String?, payload: String?)
        case aivsInstructions(resultTypes: [Int])
        case misProperties(did: String?, properties: [MisProperty])
        case misActionResponse(did: String?, siid: Int64, aiid: Int64, code: Int64)
        case misOther(did: String?, type: Int64?)
        /// 眼镜热点开启结果（System 88 应答）；hotspot 含明文密码，不得写入日志
        case wifiApResult(code: Int64, hotspot: GlassesHotspot?)
        case wifiResult(ssid: String, code: Int64, ip: String)
        case liveModes(supported: Int64, current: Int64)
        case liveStatus(code: Int64, rtspUrl: String?)
        case glassEvent(code: Int64?)
        case vlog(enable: Bool)

        public var summary: String {
            switch self {
            case .mediaReport(let files):
                return L("新媒体：\(files.map { $0.id }.joined(separator: ", "))", "New media: \(files.map { $0.id }.joined(separator: ", "))")
            case .recordStatus(let status, _, let duration, _):
                return L("录音状态=\(status.map(String.init) ?? "nil") 时长=\(duration ?? 0)s", "Record status=\(status.map(String.init) ?? "nil") dur=\(duration ?? 0)s")
            case .recordResponse(let code, _, _):
                return L("录音响应 code=\(code)", "Record response code=\(code)")
            case .mediaSyncRequest(let ch):
                return L("眼镜请求同步媒体 ch=\(ch ?? 0)", "Media sync request ch=\(ch ?? 0)")
            case .alertStatus(let bat, let cam, _, _, let wear, _):
                var parts: [String] = []
                if let bat { parts.append(L("电量 \(bat)%", "Battery \(bat)%")) }
                if let cam { parts.append(L("相机 \(GlassesEvents.cameraLabel(cam))", "Camera \(GlassesEvents.cameraLabel(cam))")) }
                if let wear { parts.append(L("佩戴=\(wear)", "Wear=\(wear)")) }
                return L("状态提醒：\(parts.isEmpty ? "(空)" : parts.joined(separator: ", "))", "Status: \(parts.isEmpty ? "(empty)" : parts.joined(separator: ", "))")
            case .aivsError(let code, let msg):
                let hint = code.flatMap { GlassesEvents.aivsErrors[$0] }
                let detail = [hint, msg?.isEmpty == false ? msg : nil].compactMap { $0 }.joined(separator: " ")
                return L("AI 错误 code=\(code ?? -1)\(detail.isEmpty ? "" : "（\(detail)）")", "AI error code=\(code ?? -1)\(detail.isEmpty ? "" : " (\(detail))")")
            case .aivsWakeUp(let cmd, _, _, _):
                return L("AI 唤醒 cmd=\(cmd)（\(GlassesEvents.wakeCmds[cmd] ?? "未知")）", "AI wake cmd=\(cmd) (\(GlassesEvents.wakeCmds[cmd] ?? "Unknown"))")
            case .aivsInstructions(let types):
                return L("AI 指令：\(types.map { $0 == 3 ? "STOP_CAPTURE" : "\($0)" }.joined(separator: ", "))", "AI instructions: \(types.map { $0 == 3 ? "STOP_CAPTURE" : "\($0)" }.joined(separator: ", "))")
            case .misProperties(let did, let props):
                return "MIS(\(did ?? "")) " + props.map { "\($0.miid).\($0.siid).\($0.piid)=\($0.value)" }.joined(separator: ", ")
            case .misActionResponse(_, let siid, let aiid, let code):
                return L("MIS 动作 \(siid).\(aiid) 响应 code=\(code)", "MIS action \(siid).\(aiid) code=\(code)")
            case .misOther(_, let type):
                return "MIS type=\(type ?? -1)"
            case .wifiApResult(let code, let hotspot):
                let status = GlassesEvents.wifiApCodes[code] ?? "code=\(code)"
                return L("眼镜热点 \(hotspot?.ssid ?? "")：\(status)", "Glasses hotspot \(hotspot?.ssid ?? ""): \(status)")
            case .wifiResult(let ssid, let code, let ip):
                return "Wi-Fi \(ssid): \(GlassesEvents.wifiCodes[code] ?? "code=\(code)")\(ip.isEmpty ? "" : " (\(ip))")"
            case .liveModes(let sup, let cur):
                return L("推流模式 supported=\(sup) current=\(cur)", "Live modes supported=\(sup) current=\(cur)")
            case .liveStatus(let code, _):
                return L("推流状态：\(GlassesEvents.liveCodes[code] ?? "code=\(code)")", "Live status: \(GlassesEvents.liveCodes[code] ?? "code=\(code)")")
            case .glassEvent(let code):
                return L("眼镜事件 code=\(code ?? -1)", "Glasses event code=\(code ?? -1)")
            case .vlog(let en):
                return en ? L("Vlog 开启", "Vlog On") : L("Vlog 关闭", "Vlog Off")
            }
        }
    }

    public static func cameraLabel(_ status: Int64) -> String {
        switch status {
        case 0: return L("就绪", "Ready")
        case 1: return L("拍摄中", "Capturing")
        case 5: return L("录像中", "Recording")
        case 2, 3: return L("忙碌", "Busy")
        default: return L("未知(\(status))", "Unknown(\(status))")
        }
    }

    public static var wakeCmds: [Int: String] {
        [
            1: L("语音唤醒", "Voice Wake"),
            2: L("镜腿触控", "Temple Touch"),
            3: L("疑似唤醒", "Possible Wake"),
            4: L("抑制", "Suppressed"),
            5: L("本机触发", "Local Trigger"),
        ]
    }

    public static var aivsErrors: [Int: String] {
        [
            -1: L("未知错误", "Unknown"),
            2: L("连接不稳定", "Poor connection"),
            3: L("媒体音量为零", "Media volume zero"),
            4: L("未佩戴眼镜", "Glasses taken off"),
            5: L("蓝牙音频未连接", "BT profiles disconnected"),
            6: L("语音被打断", "Voice interrupted"),
            7: L("手机网络异常", "Phone network error"),
        ]
    }

    public static var wifiCodes: [Int64: String] {
        [
            0: L("已连接", "Connected"),
            2: L("连接失败", "Failed"),
            3: L("电量过低", "Low Battery"),
            4: L("温度过高", "Overheated"),
        ]
    }

    public static var wifiApCodes: [Int64: String] {
        [
            0: L("已开启", "On"),
            1: L("开启失败", "Failed to start"),
            2: L("电量过低", "Low Battery"),
            3: L("温度过高", "Overheated"),
            4: L("正在录像", "Recording Active"),
            5: L("温度过低", "Too Cold"),
        ]
    }

    public static var liveCodes: [Int64: String] {
        [
            1: L("推流中", "Streaming"),
            2: L("已停止", "Stopped"),
            3: L("设备被占用", "Device Occupied"),
            4: L("Wi-Fi 失败", "Wi-Fi Failed"),
            5: L("RTMP 连接失败", "RTMP Connect Failed"),
            6: L("温度过高", "Overheated"),
            7: L("电量过低", "Low Battery"),
            8: L("未佩戴眼镜", "Glasses Not Worn"),
            9: L("镜头被遮挡", "Camera Obstructed"),
            10: L("设备忙碌", "Device Busy"),
            11: L("正在录像", "Recording Active"),
            12: L("正在通话", "In a Call"),
            13: L("设备忙碌", "Device Busy"),
            14: L("正在升级", "Updating Firmware"),
            15: L("RTMP 重连中", "RTMP Reconnecting"),
        ]
    }

    public static func parse(_ packet: Data) -> Event? {
        guard let envelope = try? Proto.decode(packet),
              let type = Proto.scalar(envelope, 1),
              let id = Proto.scalar(envelope, 2) else { return nil }

        switch type {
        case 2: // System
            guard let sysBytes = Proto.bytes(envelope, 4),
                  let sys = try? Proto.decode(sysBytes) else { return nil }
            if id == 88, let b = Proto.bytes(sys, 56), let r = try? Proto.decode(b) {
                let hotspot = Proto.bytes(r, 2).flatMap { try? Proto.decode($0) }.map { ap in
                    GlassesHotspot(
                        ssid: Proto.string(ap, 1) ?? "",
                        password: Proto.string(ap, 2) ?? "",
                        gateway: Proto.string(ap, 3) ?? ""
                    )
                }
                return .wifiApResult(code: Proto.scalar(r, 1) ?? 0, hotspot: hotspot)
            }
            if id == 98, let b = Proto.bytes(sys, 64), let r = try? Proto.decode(b) {
                return .wifiResult(ssid: Proto.string(r, 1) ?? "", code: Proto.scalar(r, 2) ?? 0, ip: Proto.string(r, 3) ?? "")
            }
            if id == 91, let b = Proto.bytes(sys, 58), let alert = try? Proto.decode(b) {
                func sub(_ f: Int, _ inner: Int) -> Int64? {
                    guard let sb = Proto.bytes(alert, f), let sf = try? Proto.decode(sb) else { return nil }
                    return Proto.scalar(sf, inner) ?? 0
                }
                let bat = sub(1, 2).flatMap { (0...100).contains($0) ? Int($0) : nil }
                return .alertStatus(
                    battery: bat,
                    cameraStatus: sub(6, 1),
                    recorderStatus: sub(8, 1),
                    storageFree: sub(3, 1),
                    wearMode: sub(7, 1),
                    miscEvent: sub(9, 1)
                )
            }
            return nil

        case 14: // AIVS
            guard let aivsBytes = Proto.bytes(envelope, 16),
                  let aivs = try? Proto.decode(aivsBytes) else { return nil }
            if id == 10, let wb = Proto.bytes(aivs, 11), let w = try? Proto.decode(wb) {
                let info = Proto.bytes(w, 1).flatMap { try? Proto.decode($0) } ?? []
                return .aivsWakeUp(
                    cmd: Int(Proto.scalar(w, 2) ?? 0),
                    requestId: Proto.string(info, 1),
                    transactionId: Proto.string(info, 2),
                    payload: Proto.string(info, 3)
                )
            }
            if id == 0, let lb = Proto.bytes(aivs, 1), let list = try? Proto.decode(lb) {
                let types = list.filter { $0.number == 1 && $0.wireType == 2 }.compactMap { f -> Int? in
                    guard let inner = try? Proto.decode(f.data) else { return nil }
                    return Int(Proto.scalar(inner, 1) ?? 0)
                }
                return .aivsInstructions(resultTypes: types)
            }
            if id == 6, let eb = Proto.bytes(aivs, 6), let err = try? Proto.decode(eb) {
                return .aivsError(code: Proto.scalar(err, 1).map(Int.init), message: Proto.string(err, 2))
            }
            return nil

        case 18: // Media
            guard let mediaBytes = Proto.bytes(envelope, 20),
                  let media = try? Proto.decode(mediaBytes) else { return nil }
            switch id {
            case 16:
                return .mediaReport(parseMediaFiles(Proto.bytes(media, 14)))
            case 20:
                guard let rb = Proto.bytes(media, 18), let r = try? Proto.decode(rb) else { return nil }
                let ident = Proto.bytes(r, 2).flatMap { try? Proto.decode($0) }
                return .recordResponse(code: Proto.scalar(r, 1) ?? 0, id: ident.flatMap { Proto.string($0, 1) }, duration: Proto.scalar(r, 3))
            case 21, 22:
                guard let sb = Proto.bytes(media, 19), let s = try? Proto.decode(sb) else { return nil }
                let limit = Proto.bytes(s, 1).flatMap { try? Proto.decode($0) }
                let extra = Proto.bytes(s, 3).flatMap { try? Proto.decode($0) }
                return .recordStatus(
                    status: extra.map { Proto.scalar($0, 2) ?? 0 },
                    file: extra.flatMap { Proto.bytes($0, 1) }.flatMap(parseMediaFile),
                    duration: limit.map { Proto.scalar($0, 1) ?? 0 },
                    maxDuration: limit.flatMap { Proto.scalar($0, 2) }
                )
            case 23:
                let ch = Proto.bytes(media, 20).flatMap { try? Proto.decode($0) }.flatMap { Proto.scalar($0, 1) }
                return .mediaSyncRequest(channel: ch)
            default:
                return nil
            }

        case 23: // Interconnection
            guard let icBytes = Proto.bytes(envelope, 25),
                  let ic = try? Proto.decode(icBytes) else { return nil }
            switch id {
            case 30, 33:
                guard let pb = Proto.bytes(ic, 22),
                      let p = try? Proto.decode(pb),
                      let mipBytes = Proto.bytes(p, 2) else { return nil }
                return parseMisPacket(mipBytes)
            case 45:
                guard let mb = Proto.bytes(ic, 33), let m = try? Proto.decode(mb) else { return nil }
                return .liveModes(supported: Proto.scalar(m, 1) ?? 0, current: Proto.scalar(m, 2) ?? 0)
            case 47:
                guard let sb = Proto.bytes(ic, 35), let s = try? Proto.decode(sb) else { return nil }
                return .liveStatus(code: Proto.scalar(s, 1) ?? 0, rtspUrl: Proto.string(s, 2))
            case 59:
                let en = Proto.bytes(ic, 47).flatMap { try? Proto.decode($0) }.flatMap { Proto.scalar($0, 1) } == 1
                return .vlog(enable: en)
            case 60:
                let code = Proto.bytes(ic, 48).flatMap { try? Proto.decode($0) }.flatMap { Proto.scalar($0, 1) }
                return .glassEvent(code: code)
            default:
                return nil
            }

        default:
            return nil
        }
    }

    private static func parseMisPacket(_ packet: Data) -> Event? {
        guard let mip = try? Proto.decode(packet),
              let specBytes = Proto.bytes(mip, 6),
              let spec = try? Proto.decode(specBytes) else { return nil }
        var did = Proto.string(mip, 14)
        let type = Proto.scalar(spec, 1)
        if type == 11 {
            guard let rb = Proto.bytes(spec, 12), let r = try? Proto.decode(rb) else {
                return .misOther(did: did, type: type)
            }
            return .misActionResponse(
                did: Proto.string(r, 1) ?? did,
                siid: Proto.scalar(r, 3) ?? 0,
                aiid: Proto.scalar(r, 4) ?? 0,
                code: Proto.scalar(r, 5) ?? 0
            )
        }
        let listBytes: Data? = (type == 6) ? Proto.bytes(spec, 7) : ((type == 7) ? Proto.bytes(spec, 8) : nil)
        guard let listBytes, let list = try? Proto.decode(listBytes) else {
            return .misOther(did: did, type: type)
        }
        var props: [MisProperty] = []
        for item in list where item.number == 1 && item.wireType == 2 {
            guard let f = try? Proto.decode(item.data) else { continue }
            if did == nil { did = Proto.string(f, 1) }
            let valField = f.first(where: { (8...17).contains($0.number) })
            let valueStr: String
            if let v = valField {
                if v.number == 12 {
                    valueStr = (v.value != 0) ? "true" : "false"
                } else if v.wireType == 0 {
                    valueStr = v.number == 8 ? String(Int32(truncatingIfNeeded: v.value)) : String(Int64(bitPattern: v.value))
                } else if v.number == 13 || v.number == 15 {
                    valueStr = "\"\(String(data: v.data, encoding: .utf8) ?? "")\""
                } else {
                    valueStr = Proto.hex(v.data)
                }
            } else {
                valueStr = "0"
            }
            props.append(MisProperty(
                miid: Proto.scalar(f, 2) ?? 0,
                siid: Proto.scalar(f, 3) ?? 0,
                piid: Proto.scalar(f, 4) ?? 0,
                value: valueStr
            ))
        }
        return .misProperties(did: did, properties: props)
    }

    public static func parseMediaFiles(_ data: Data?) -> [MediaFile] {
        guard let data, let fields = try? Proto.decode(data) else { return [] }
        return fields.filter { $0.number == 1 && $0.wireType == 2 }.compactMap { parseMediaFile($0.data) }
    }

    private static func parseMediaFile(_ data: Data) -> MediaFile? {
        guard let f = try? Proto.decode(data) else { return nil }
        let ident = Proto.bytes(f, 1).flatMap { try? Proto.decode($0) }
        return MediaFile(
            id: ident.flatMap { Proto.string($0, 1) } ?? "",
            type: Int(Proto.scalar(f, 2) ?? 0),
            size: Proto.scalar(f, 3) ?? 0,
            timestamp: Proto.scalar(f, 4) ?? 0,
            duration: Proto.scalar(f, 5)
        )
    }
}
