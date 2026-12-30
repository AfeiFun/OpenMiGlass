# OpenMiGlass

[English](./README.md) | **简体中文**

**小米 AI 眼镜（O95 / 662D）** 非官方开源 **macOS + iOS** 原生客户端。纯 Swift / SwiftUI 构建，支持 **BLE 原生加密直连**、**Gemini Live 实时语音与拍照识图**、**第一视角实时视频对话**、**实时同声传译**、**不断网蓝牙高清快拍** 以及 **本地相册同步与裁剪**。

> **免责声明**：本项目为独立社区开源项目，与小米公司无任何隶属或授权关系。全程不刷写固件、不在眼镜端安装任何程序，所有能力均在你的 Mac / iPhone 端通过标准蓝牙与本地 Wi-Fi 协议完成。

---

## 界面预览

### macOS 端
<table>
  <tr>
    <td width="50%" align="center">
      <img src="./docs/screenshots/mac-device.png" alt="macOS 设备连接与小米云密钥同步" /><br />
      <sub><b>设备连接与小米云自动拉取密钥</b></sub>
    </td>
    <td width="50%" align="center">
      <img src="./docs/screenshots/mac-video-chat.png" alt="macOS 实时视频对话与 RTMP 推流" /><br />
      <sub><b>第一视角实时视频对话与自定义 RTMP</b></sub>
    </td>
  </tr>
</table>

### iOS 端（iPhone）
<table>
  <tr>
    <td width="33%" align="center">
      <img src="./docs/screenshots/ios-device.png" width="250" alt="iOS 设备连接页" /><br />
      <sub><b>BLE 原生直连与密钥管理</b></sub>
    </td>
    <td width="33%" align="center">
      <img src="./docs/screenshots/ios-video-chat.png" width="250" alt="iOS 实时视频对话页" /><br />
      <sub><b>实时视频对话（路线 A / B）</b></sub>
    </td>
    <td width="33%" align="center">
      <img src="./docs/screenshots/ios-assistant.png" width="250" alt="iOS Gemini 语音助手与同传" /><br />
      <sub><b>Gemini 语音助手、识图与同传</b></sub>
    </td>
  </tr>
</table>

---

## 核心功能

| 功能 | macOS | iOS | 说明 |
|---|:---:|:---:|---|
| **BLE GATT 原生直连 + WearAuthV2** | ✅ | ✅ | 基于 `CoreBluetooth`（`FE95` `005F`/`005E`），支持 L1/L2 分帧、HKDF 与 AES-CTR 加密会话 |
| **小米云自动拉取 `encrypt_key`** | ✅ | ✅ | 内置小米账号登录（含 2FA），自动获取已绑定眼镜密钥并安全存入 Apple 钥匙串 |
| **Gemini 语音助手 + 自动识图** | ✅ | ✅ | 支持眼镜语音/镜腿手势及 App 内唤醒；询问眼前物体时自动蓝牙抓拍 576×432 小图调用 Gemini Vision |
| **蓝牙快拍（全程不断网）** | ✅ | ✅ | 走蓝牙通道 2–4 秒直出 960×720 高清图并保存相册，无需切换 Wi-Fi |
| **原画质媒体同步与居中裁剪** | ✅ | ✅ | 通过眼镜临时热点（`:8080`）同步 HEIC/JPG/MP4/录音到本地，绝不删除眼镜原件，支持原生照片/视频裁剪 |
| **第一视角实时视频对话** | ✅ | ✅ | 内置本地 RTMP 服务端（`:1935`）+ VideoToolbox/AudioToolbox 硬解；支持 **路线 A（Gemini Live）** 与 **路线 B（纯预览配合屏幕共享）** |
| **自定义 RTMP 直播推流** | ✅ | ✅ | 支持眼镜直接推 480p–1080p 流至 OBS / B 站 / YouTube / 任意 RTMP 地址 |
| **实时同声传译** | ✅ | ✅ | 接收眼镜同传麦克风（`mSBC`）流直连 Gemini Live，实时双语字幕与语音播报 |
| **iOS 后台状态恢复与保活** | — | ✅ | CoreBluetooth State Restoration + 系统延迟退避（`CBConnectPeripheralOptionStartDelayKey`）+ 后台压低混音播报 |
| **Mac ↔ iPhone 跨端接力切换** | ✅ | ✅ | 局域网 Bonjour（`_openmiglass._tcp`）自动发现 + `encrypt_key` HMAC-SHA256 双向验签，一键接管/让出眼镜，自动释放对端蓝牙与后台抢连 |
| **中英双语界面** | ✅ | ✅ | 默认跟随系统语言，支持应用内实时切换 简体中文 / English |

---

## 工程结构

```text
OpenMiGlass/
├── Packages/XiaoLinkCore/     # macOS 14+ / iOS 17+ 共享 Swift Package（57 项单元测试）
│   ├── Transport/             # BluetoothLink、BleGattLink、WearTransport (0xA5A5 / CRC16 / ACK)、WearSession
│   ├── Crypto/                # HMAC-SHA256、HKDF-SHA256、AES-CTR、4 字节 tag AES-CCM、WearAuthV2
│   ├── Protocol/              # 零依赖 Protobuf、指令集、事件解析、设置读写、MassFileReceiver
│   ├── Cloud/                 # 小米云登录 + 2FA + RC4-drop1024 拉取 encrypt_key
│   ├── Media/                 # 眼镜热点调度 (System 88/89)、HTTP :8080 媒体同步客户端、原生裁剪器
│   ├── Stream/                # NWListener RTMP 服务端 (:1935)、AMF0、FLV、VideoToolbox & AudioToolbox 解码
│   ├── AI/                    # 纯 Swift mSBC 解码、AVAudioEngine 播放器、Gemini Live / Vision、实时同传、视频对话
│   ├── KeychainStore.swift    # Apple 钥匙串凭据存储（encrypt_key / Wi-Fi 密码 / Gemini API Key / 云会话）
│   └── L10n.swift             # 轻量中英双语引擎
├── Apps/
│   ├── MiGlassMac/            # macOS 原生 SwiftUI 客户端
│   └── MiGlassIOS/            # iOS 原生 SwiftUI 客户端与真机 UI 测试
└── scripts/
    ├── build-mac.sh           # 一键生成工程、编译并校验 macOS 签名
    └── build-ios.sh           # 一键生成工程并编译 iOS 模拟器或真机包
```

---

## 从源码编译

> 本仓库仅提供**开源源码**，不分发预编译安装包。

### 环境要求
- **macOS 14+** 与 **Xcode 16+**
- 安装 **[XcodeGen](https://github.com/yonaskolb/XcodeGen)**：
  ```bash
  brew install xcodegen
  ```
- 自行准备一个 **Gemini API Key**（在应用内输入后会安全存入本机钥匙串，或通过启动环境变量临时注入）。

### 1. 运行核心库单元测试
```bash
cd Packages/XiaoLinkCore
swift test
```

### 2. 编译与运行 macOS 版
```bash
./scripts/build-mac.sh
open build/mac/DerivedData/Build/Products/Debug/MiGlassMac.app
```
- 脚本默认优先自动选用本机已安装的 `Apple Development` 证书签名（避免每次重编译反复弹钥匙串和蓝牙权限框）；没有开发证书时自动回退 Ad-Hoc 本地签名（也可传 `MIGLASS_FORCE_ADHOC=1` 强制使用）。
- **Mac 使用前提**：请先在 macOS **「系统设置 → 蓝牙」** 中配对并连接 **Xiaomi AI Glasses**（Mac 端 BLE 依赖系统经典蓝牙链路；如需让语音回复从眼镜扬声器出声，请在系统控制中心将声音输出切至眼镜）。

### 3. 编译与运行 iPhone 版（iOS 17+）
编译模拟器包：
```bash
./scripts/build-ios.sh
```
编译并安装到真机（支持付费开发者账号或免费个人 Apple ID 自签）：
```bash
# 方式一：命令行编译（将 TEAM_ID 与 BUNDLE_ID 替换为你的签名团队和唯一包名）
DEVELOPMENT_TEAM=YOUR_TEAM_ID BUNDLE_ID=com.yourname.openmiglass ./scripts/build-ios.sh --device

# 方式二：用 Xcode 打开工程，在 Signing & Capabilities 选择你的 Team 与 Bundle Identifier 后直接 Run
cd Apps/MiGlassIOS && xcodegen generate && open MiGlassIOS.xcodeproj
```
- **iPhone 使用前提**：连接前请先卸载或彻底退出官方「小米眼镜」App，避免与 OpenMiGlass 抢占同一个 BLE GATT 连接。

---

## 已知硬件与平台限制（O95 真机实测）

1. **RTMP 推流期间眼镜扬声器硬件静音**：O95 固件在 RTMP 推流时会静音眼镜 A2DP 扬声器，切 HFP SCO 会踢断推流。因此实时视频对话时，回复音频自动走 iPhone/Mac 扬声器或另连耳机（如 AirPods）。
2. **全量媒体同步需走眼镜临时热点**：Apple 平台不提供 Wi-Fi Direct 群主 API（`System 99`），且眼镜连入家用路由器的局域网模式（`System 56`）不开 `:8080` 服务。因此一键同步会让眼镜开启自建热点（`System 88`），本机短暂切过去从 `192.168.43.1:8080` 拉取原图/视频，结束后自动关闭热点（`System 89`）并恢复原 Wi-Fi。如果只想快速拍几张照片且不想断网，请直接使用 **蓝牙快拍**（960×720）。
3. **无固件修改**：所有功能完全运行在手机与电脑客户端侧，安全可逆。

---

## 致谢

- 协议分析与 Android 参考实现来自 **[mahdi-malv/xiaolink](https://github.com/mahdi-malv/xiaolink)**（GPL-3.0）。非常感谢原作者在小米 O95 协议逆向上的开源贡献。

## 开源协议

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 开源，详见 [LICENSE](./LICENSE)。
