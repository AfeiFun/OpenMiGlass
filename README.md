# OpenMiGlass

**English** | [简体中文](./README_CN.md)

An unofficial, open-source native **macOS** and **iOS** client for **Xiaomi AI Glasses (O95 / 662D)** — written in pure Swift & SwiftUI with **Gemini Live** voice/vision assistant, live first-person video chat, real-time interpretation, offline Bluetooth quick snap, and local media sync.

> **Disclaimer**: OpenMiGlass is an independent community project and is not affiliated with, endorsed by, or associated with Xiaomi Inc. No firmware flashing or glasses-side modification is involved — everything runs strictly on your Mac or iPhone over the standard Bluetooth & local Wi-Fi protocol.

---

## Screenshots

### macOS
<table>
  <tr>
    <td width="50%" align="center">
      <img src="./docs/screenshots/mac-device.png" alt="macOS Device & Cloud Sync" /><br />
      <sub><b>Device Connection & Cloud Key Sync</b></sub>
    </td>
    <td width="50%" align="center">
      <img src="./docs/screenshots/mac-video-chat.png" alt="macOS Live Video Chat" /><br />
      <sub><b>Live First-Person Video Chat & RTMP</b></sub>
    </td>
  </tr>
</table>

### iOS (iPhone)
<table>
  <tr>
    <td width="33%" align="center">
      <img src="./docs/screenshots/ios-device.png" width="250" alt="iOS Device View" /><br />
      <sub><b>Device & BLE Quick Pair</b></sub>
    </td>
    <td width="33%" align="center">
      <img src="./docs/screenshots/ios-video-chat.png" width="250" alt="iOS Live Video Chat" /><br />
      <sub><b>Live Video Chat (Route A / B)</b></sub>
    </td>
    <td width="33%" align="center">
      <img src="./docs/screenshots/ios-assistant.png" width="250" alt="iOS Gemini Assistant" /><br />
      <sub><b>Gemini Voice, Vision & Translation</b></sub>
    </td>
  </tr>
</table>

---

## Features

| Feature | macOS | iOS | Notes |
|---|:---:|:---:|---|
| **Native BLE GATT + WearAuthV2** | ✅ | ✅ | Direct `CoreBluetooth` (`FE95` `005F`/`005E`), L1/L2 framing, HKDF + AES-CTR session encryption |
| **Xiaomi Cloud `encrypt_key` Fetch** | ✅ | ✅ | Sign in (with 2FA support) to fetch your bound glasses key directly into Apple Keychain |
| **Hands-Free Gemini Voice + Vision** | ✅ | ✅ | Wake via glasses voice/temple gesture or in-app button; visual questions auto-snap a 576×432 Bluetooth preview |
| **Bluetooth Quick Snap (Stay Online)** | ✅ | ✅ | Instant 576×432 → 960×720 HD capture over Bluetooth without switching Wi-Fi |
| **Full-Res Media Sync & Cropping** | ✅ | ✅ | Pulls original HEIC/JPG/MP4/audio via glasses hotspot (`:8080`), never deletes originals; center-crop export |
| **Live First-Person Video Chat** | ✅ | ✅ | Built-in local RTMP server (`:1935`) + VideoToolbox/AudioToolbox decode → **Route A** (Gemini Live) & **Route B** (preview-only for screen sharing) |
| **Custom RTMP Streaming** | ✅ | ✅ | Push 480p–1080p stream directly from glasses to OBS / YouTube / Bilibili / custom RTMP URLs |
| **Live Speech Interpretation** | ✅ | ✅ | Streams glasses interpreter mic (`mSBC`) to Gemini Live with live bilingual captions & audio playback |
| **Background Persistence** | — | ✅ | `CoreBluetooth` State Restoration + system-managed `CBConnectPeripheralOptionStartDelayKey` reconnect + `.duckOthers` background audio |
| **Mac ↔ iPhone Device Handoff** | ✅ | ✅ | Local Bonjour (`_openmiglass._tcp`) discovery with `encrypt_key` HMAC-SHA256 auth — one-tap takeover & release across Mac and iPhone |
| **Bilingual UI (EN / 简体中文)** | ✅ | ✅ | Follows system language by default; instant in-app switching |

---

## Architecture

```text
OpenMiGlass/
├── Packages/XiaoLinkCore/     # Shared Swift Package (macOS 14+ / iOS 17+, 57 unit tests)
│   ├── Transport/             # BluetoothLink, BleGattLink, WearTransport (0xA5A5 / CRC16 / ACK), WearSession
│   ├── Crypto/                # HMAC-SHA256, HKDF-SHA256, AES-CTR, 4-byte tag AES-CCM, WearAuthV2
│   ├── Protocol/              # Zero-dependency Protobuf, GlassesCommands, GlassesEvents, GlassesSettings, MassFileReceiver
│   ├── Cloud/                 # Xiaomi Cloud login + 2FA + RC4-drop1024 key retrieval
│   ├── Media/                 # Glasses hotspot AP manager (System 88/89), HTTP :8080 MediaSyncClient, MediaCropper
│   ├── Stream/                # NWListener RTMP server (:1935), AMF0, FLV, VideoToolbox & AudioToolbox decoders
│   ├── AI/                    # Pure-Swift mSBC decoder, AVAudioEngine player, Gemini Live/Vision, LiveTranslator, LiveVideoChat
│   ├── KeychainStore.swift    # Apple Keychain storage (encrypt_key, Wi-Fi password, Gemini API key, cloud session)
│   └── L10n.swift             # Lightweight bilingual localization helper
├── Apps/
│   ├── MiGlassMac/            # Native macOS SwiftUI client
│   └── MiGlassIOS/            # Native iOS SwiftUI client + UI test target
└── scripts/
    ├── build-mac.sh           # Generate Xcode project, build & verify signature for macOS
    └── build-ios.sh           # Generate Xcode project & build for iOS Simulator or physical iPhone
```

---

## Build from Source

> OpenMiGlass is distributed as **source code only** — no pre-built binaries or installers are published.

### Prerequisites
- **macOS 14+** with **Xcode 16+**
- **Homebrew** & **[XcodeGen](https://github.com/yonaskolb/XcodeGen)**:
  ```bash
  brew install xcodegen
  ```
- A **Gemini API Key** (for AI voice assistant, vision Q&A, live translation, and Route A video chat). Keys are stored locally in Apple Keychain — never hardcoded.

### 1. Run Core Unit Tests
```bash
cd Packages/XiaoLinkCore
swift test
```

### 2. Build & Run on macOS
```bash
./scripts/build-mac.sh
open build/mac/DerivedData/Build/Products/Debug/MiGlassMac.app
```
- By default, `build-mac.sh` signs with your local `Apple Development` certificate if installed (avoiding repeated Keychain/Bluetooth permission prompts across rebuilds), or falls back to Ad-Hoc signing (`MIGLASS_FORCE_ADHOC=1`).
- **Important for macOS**: Pair **Xiaomi AI Glasses** in **System Settings → Bluetooth** first (macOS BLE requires an active classic Bluetooth link, and voice responses play through the glasses' A2DP speaker when selected as system output).

### 3. Build & Run on iPhone (iOS 17+)
Build for Simulator:
```bash
./scripts/build-ios.sh
```
Build for your physical iPhone (works with either a paid Apple Developer account or a free personal Apple ID):
```bash
# Option A: Build via script (replace with your 10-character Team ID and unique Bundle ID)
DEVELOPMENT_TEAM=YOUR_TEAM_ID BUNDLE_ID=com.yourname.openmiglass ./scripts/build-ios.sh --device

# Option B: Open in Xcode, pick your Team & Bundle Identifier, then click Run
cd Apps/MiGlassIOS && xcodegen generate && open MiGlassIOS.xcodeproj
```
- **Important for iOS**: Uninstall or force-quit the official Xiaomi Glasses app before connecting, otherwise iOS will let the official app contend for the single BLE GATT session.

---

## Known Hardware & Platform Constraints (O95)

1. **Audio muted during RTMP streaming**: O95 firmware mutes the glasses' A2DP speakers while pushing RTMP, and switching to HFP SCO drops the RTMP stream. During live video chat, replies are routed to the iPhone/Mac speaker or separate headphones (e.g., AirPods).
2. **Media sync uses the glasses' built-in hotspot**: Apple platforms do not expose Wi-Fi Direct Group Owner APIs (`System 99`), and glasses LAN mode (`System 56`) does not expose HTTP `:8080`. Full-resolution sync therefore asks the glasses to open their temporary AP (`System 88`), downloads from `192.168.43.1:8080`, then closes the AP (`System 89`) and restores your Wi-Fi. For quick photos without switching Wi-Fi, use **BT Snap** (960×720 over Bluetooth).
3. **No firmware modification**: All capabilities run purely on the Apple host side via the glasses' stock Bluetooth & Wi-Fi protocols.

---

## Acknowledgements

- Protocol documentation and reference Android implementation by **[mahdi-malv/xiaolink](https://github.com/mahdi-malv/xiaolink)** (GPL-3.0). OpenMiGlass would not exist without that reverse-engineering groundwork.

## License

Licensed under the **GNU General Public License v3.0** — see [LICENSE](./LICENSE) for details.
