import AVFoundation
import AVKit
import Observation
import SwiftUI
import UIKit
import XiaoLinkCore

/// iOS 音频输出路由管理（绕开 O95 RTMP 期间静音眼镜 A2DP，且绝不触发 HFP SCO 踢断 RTMP）
public enum IOSAudioRoute {
    public enum Mode: String, CaseIterable, Identifiable {
        case speaker
        case bluetoothOrDefault

        public var id: String { rawValue }

        public var localizedTitle: String {
            switch self {
            case .speaker: return L("iPhone 扬声器", "iPhone Speaker")
            case .bluetoothOrDefault: return L("蓝牙耳机 / 默认", "Headphones / Default")
            }
        }
    }

    /// 配置 AVAudioSession；返回可选的提示/错误信息供界面展示。仅预览模式（路线 B）不应调用此方法。
    @discardableResult
    public static func configure(mode: Mode) -> String? {
        let session = AVAudioSession.sharedInstance()
        do {
            switch mode {
            case .speaker:
                // 眼镜麦克风音频走 RTMP 而非本机麦克风，但仅 playAndRecord 支持 defaultToSpeaker 强制走手机扬声器；
                // 使用 .default 而非 .voiceChat 以避免系统自动切 HFP 踢断眼镜 RTMP。
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
                try session.setActive(true)
                try session.overrideOutputAudioPort(.speaker)
            case .bluetoothOrDefault:
                try session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
                try session.setActive(true)
            }

            // 检查当前输出是否落到了小米眼镜自身（推 RTMP 期间眼镜扬声器被固件硬件静音）
            let outputs = session.currentRoute.outputs
            if let glassesOut = outputs.first(where: { isLikelyGlassesPort($0.portName) }) {
                if mode == .speaker {
                    try? session.overrideOutputAudioPort(.speaker)
                }
                return L(
                    "检测到音频输出指向「\(glassesOut.portName)」，O95 推流期间眼镜扬声器静音，请点音频按钮切至 AirPods 或扬声器。",
                    "Audio output is routed to \"\(glassesOut.portName)\", which is muted by O95 firmware during RTMP. Tap the route button to pick AirPods or Speaker."
                )
            }
            return nil
        } catch {
            return L("音频路由配置失败：\(error.localizedDescription)", "Audio route setup failed: \(error.localizedDescription)")
        }
    }

    public static func deactivate() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    public static func isLikelyGlassesPort(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("glass") || lower.contains("眼镜") || lower.contains("o95") || lower.contains("662d")
    }
}

/// 实时监听 iOS 系统当前音频输出路由，用于检测 BLE 已连上但经典蓝牙 A2DP 音频尚未连回眼镜的场景
@MainActor
@Observable
final class IOSAudioRouteMonitor {
    private(set) var currentOutputName: String = ""
    private(set) var isOutputOnGlasses: Bool = false

    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        refresh()
        let nc = NotificationCenter.default
        let routeObs = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        let activeObs = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        observers = [routeObs, activeObs]
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func refresh() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if let glasses = outputs.first(where: { IOSAudioRoute.isLikelyGlassesPort($0.portName) }) {
            currentOutputName = glasses.portName
            isOutputOnGlasses = true
        } else {
            currentOutputName = outputs.first?.portName ?? L("iPhone 扬声器", "iPhone Speaker")
            isOutputOnGlasses = false
        }
    }
}

/// 系统原生音频输出切换按钮（用于快速选择 AirPods / 扬声器）
public struct AudioRoutePickerButton: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        return picker
    }

    public func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
