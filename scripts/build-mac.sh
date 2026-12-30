#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/Apps/MiGlassMac"
OUT_DIR="$ROOT/build/mac"

cd "$APP_DIR"
xcodegen generate

SIGN_ARGS=()
if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
  echo "🔐 使用 Apple Development 团队证书签名 (DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM)"
  SIGN_ARGS=(
    "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"
    "CODE_SIGN_STYLE=Automatic"
  )
else
  # 优先自动选用本机已安装的 Apple Development 证书（固定签名要求，避免每次重编译反复弹钥匙串/蓝牙授权框）
  AUTO_HASH="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}')"
  if [[ -n "$AUTO_HASH" && "${MIGLASS_FORCE_ADHOC:-0}" != "1" ]]; then
    echo "🔐 自动使用本机 Apple Development 证书签名 ($AUTO_HASH)，重编译不再反复弹钥匙串授权"
    SIGN_ARGS=(
      "CODE_SIGN_STYLE=Manual"
      "CODE_SIGN_IDENTITY=$AUTO_HASH"
      "CODE_SIGNING_REQUIRED=YES"
      "CODE_SIGNING_ALLOWED=YES"
    )
  else
    echo "🔏 未发现 Apple Development 证书，回退为本地 Ad-Hoc 签名"
    SIGN_ARGS=(
      "CODE_SIGN_STYLE=Manual"
      "CODE_SIGN_IDENTITY=-"
      "CODE_SIGNING_REQUIRED=YES"
      "CODE_SIGNING_ALLOWED=YES"
    )
  fi
fi

xcodebuild \
  -project "$APP_DIR/MiGlassMac.xcodeproj" \
  -scheme MiGlassMac \
  -configuration Debug \
  -destination "platform=macOS" \
  -derivedDataPath "$OUT_DIR/DerivedData" \
  "${SIGN_ARGS[@]}" \
  build

APP_PATH="$OUT_DIR/DerivedData/Build/Products/Debug/MiGlassMac.app"
codesign --verify --deep --strict "$APP_PATH"
touch "$APP_PATH"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_PATH" >/dev/null 2>&1 || true
echo "✅ Mac 应用编译与签名校验通过：$APP_PATH"
echo "直接启动（可在应用内「AI 语音与设置」将 Gemini API Key 安全存入钥匙串）："
echo "  open \"$APP_PATH\""
echo "如需临时通过环境变量注入 GEMINI_API_KEY（仅驻留内存，不落盘）："
echo "  open -n --env \"GEMINI_API_KEY=your_api_key\" \"$APP_PATH\""
