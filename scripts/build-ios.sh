#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/Apps/MiGlassIOS"
OUT_DIR="$ROOT/build/ios"
MODE="${1:-simulator}"

cd "$APP_DIR"
xcodegen generate

if [[ "$MODE" == "--device" || "$MODE" == "device" ]]; then
  TEAM="${DEVELOPMENT_TEAM:-}"
  if [[ -z "$TEAM" ]]; then
    # 尝试从本机 Apple Development 证书的 OU 字段自动解析 10 位 Team ID
    TEAM="$(security find-certificate -a -c "Apple Development:" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU=\([A-Z0-9]\{10\}\).*/\1/p' | head -n1 || true)"
  fi
  if [[ -z "$TEAM" ]]; then
    echo "❌ 请指定 Apple 开发者 Team ID，例如：DEVELOPMENT_TEAM=YOUR_TEAM_ID ./scripts/build-ios.sh --device" >&2
    exit 1
  fi
  EXTRA_ARGS=()
  if [[ -n "${BUNDLE_ID:-}" ]]; then
    EXTRA_ARGS+=("PRODUCT_BUNDLE_IDENTIFIER=$BUNDLE_ID")
  fi
  echo "📱 正在编译 iOS 真机签名包 (DEVELOPMENT_TEAM=$TEAM)…"
  xcodebuild \
    -project "$APP_DIR/MiGlassIOS.xcodeproj" \
    -scheme MiGlassIOS \
    -configuration Debug \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$OUT_DIR/DerivedData" \
    DEVELOPMENT_TEAM="$TEAM" \
    CODE_SIGN_STYLE=Automatic \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} \
    -allowProvisioningUpdates \
    build
  echo "✅ iOS 真机包编译完成：$OUT_DIR/DerivedData/Build/Products/Debug-iphoneos/MiGlassIOS.app"
else
  xcodebuild \
    -project "$APP_DIR/MiGlassIOS.xcodeproj" \
    -scheme MiGlassIOS \
    -configuration Debug \
    -destination "generic/platform=iOS Simulator" \
    -derivedDataPath "$OUT_DIR/DerivedData" \
    CODE_SIGNING_ALLOWED=NO \
    build
  echo "✅ iOS 模拟器包编译完成：$OUT_DIR/DerivedData/Build/Products/Debug-iphonesimulator/MiGlassIOS.app"
fi
