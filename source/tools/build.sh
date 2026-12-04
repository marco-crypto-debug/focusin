#!/bin/bash
# ============================================================
# FocusIn 一鍵構建：stable（Delta UI 旗艦穩定版）/ alpha（含聲音廣播版）
#
# 用法：
#   bash tools/build.sh            # 預設構建 stable
#   bash tools/build.sh stable     # 構建 stable 版
#   bash tools/build.sh alpha      # 構建 alpha 版（含聲音廣播）
#   bash tools/build.sh all        # stable + alpha 兩版全建
#
# 產物：
#   release/staging-rel/*.app      （已簽名）
#   release/stable/FocusIn-*.dmg   （可分發）
#   release/alpha/FocusIn-Alpha-*.dmg
# ============================================================
set -euo pipefail

# 可移植：以腳本位置推算專案根目錄（不再寫死 /Users/marco/...）
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
# 架構可透過 FOCUSIN_ARCH 覆寫（arm64 / x86_64）；預設 Apple Silicon。
ARCH="${FOCUSIN_ARCH:-arm64}"
TARGET="${ARCH}-apple-macos14.0"
BUILD_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
# 版本來源優先序：FOCUSIN_VERSION 環境變數 > 專案根目錄 VERSION 檔 > 1.5.12
if [ -n "${FOCUSIN_VERSION:-}" ]; then
  VERSION_BASE="$FOCUSIN_VERSION"
elif [ -f "$ROOT/VERSION" ]; then
  VERSION_BASE="$(tr -d '[:space:]' < "$ROOT/VERSION")"
else
  VERSION_BASE="1.5.12"
fi

SHARED_SRC=(
  "$ROOT/source/app/Shared/Audio/SoundCastEngine.swift"
  "$ROOT/source/app/Shared/Networking/PeerConnection.swift"
  "$ROOT/source/app/Shared/Networking/PeerDiscovery.swift"
  "$ROOT/source/app/Shared/Networking/PeerTransport.swift"
  "$ROOT/source/app/Shared/Networking/MulticastTransport.swift"
  "$ROOT/source/app/Shared/Networking/AirPlayAudioStream.swift"
  "$ROOT/source/app/Shared/Networking/RelayEngine.swift"
  "$ROOT/source/app/Shared/Protocol/CommandMessage.swift"
  "$ROOT/source/app/Shared/Protocol/CommandType.swift"
  "$ROOT/source/app/Shared/Protocol/MultiDisplayDescriptor.swift"
  "$ROOT/source/app/Shared/Protocol/RelayProtocol.swift"
  "$ROOT/source/app/Shared/Utility/DiagLog.swift"
  "$ROOT/source/app/Shared/Utility/PasswordHasher.swift"
  "$ROOT/source/app/Shared/Utility/LicenseManager.swift"
  "$ROOT/source/app/Shared/Utility/DeviceLimit.swift"
  "$ROOT/source/app/Shared/Utility/LoginStartManager.swift"
  "$ROOT/source/app/Shared/Utility/MenuBarManager.swift"
  "$ROOT/source/app/Shared/Utility/FocusInAppState.swift"
  "$ROOT/source/app/Shared/Utility/FocusInTheme.swift"
  "$ROOT/source/app/Shared/Utility/QuitGuard.swift"
  "$ROOT/source/app/Shared/Utility/UpdateChecker.swift"
  "$ROOT/source/app/Shared/Utility/DisplayKeepAlive.swift"
  "$ROOT/source/app/Shared/Utility/WiFiMonitor.swift"
)
TEACHER_SRC=(
  "$ROOT/source/app/TeacherApp/TeacherApp.swift"
  "$ROOT/source/app/TeacherApp/TeacherViewModel.swift"
  "$ROOT/source/app/TeacherApp/ScreenBroadcaster.swift"
  "$ROOT/source/app/TeacherApp/H264Encoder.swift"
  "$ROOT/source/app/TeacherApp/StressTestManager.swift"
  "$ROOT/source/app/TeacherApp/Views/DeviceListView.swift"
  "$ROOT/source/app/TeacherApp/Views/DeltaStudioView.swift"
)
STUDENT_SRC=(
  "$ROOT/source/app/StudentApp/StudentApp.swift"
  "$ROOT/source/app/StudentApp/CommandListener.swift"
  "$ROOT/source/app/StudentApp/BrightnessManager.swift"
  "$ROOT/source/app/StudentApp/H264Decoder.swift"
  "$ROOT/source/app/StudentApp/AudioPlayer.swift"
  "$ROOT/source/app/StudentApp/FileWipeManager.swift"
  "$ROOT/source/app/StudentApp/Kiosk/InputInterceptor.swift"
  "$ROOT/source/app/StudentApp/Kiosk/KioskConfig.swift"
  "$ROOT/source/app/StudentApp/Kiosk/KioskLockView.swift"
  "$ROOT/source/app/StudentApp/Kiosk/KioskModeController.swift"
  "$ROOT/source/app/StudentApp/Views/StatusView.swift"
  "$ROOT/source/app/StudentApp/Views/DeltaStudentStudioView.swift"
)

build_variant() {
  local VARIANT="$1"       # stable | alpha | beta
  local MACRO=""           # -D 參數
  local SUFFIX=""          # 顯示名與 bundle id 後綴
  local STAGE="$ROOT/release/staging-rel"
  local OUTDIR="$ROOT/release/stable"
  local DMG_TAG=""
  local CAP="Stable"       # 顯示用大寫首字母

  case "$VARIANT" in
    stable) MACRO="-D FOCUSIN_STABLE";  SUFFIX="";       CAP="Stable"; STAGE="$ROOT/release/staging-rel";   OUTDIR="$ROOT/release/stable"; DMG_TAG="";;
    alpha)  MACRO="-D FOCUSIN_ALPHA";   SUFFIX=".alpha"; CAP="Alpha";  STAGE="$ROOT/release/staging-alpha"; OUTDIR="$ROOT/release/alpha";  DMG_TAG="Alpha-";;
    *) echo "✗ 未知版本：${VARIANT}（stable/alpha/all）"; exit 1;;
  esac

  local VERSION="$VERSION_BASE"
  local TAG_SUFFIX=""
  case "$VARIANT" in
    alpha) TAG_SUFFIX="-alpha";;
  esac
  [ -n "$TAG_SUFFIX" ] && VERSION="$VERSION_BASE$TAG_SUFFIX"

  echo ""
  echo "=============================================="
  echo "構建 $VARIANT 版（v$VERSION / ${BUILD_SHA}）"
  echo "=============================================="

  mkdir -p "$STAGE" "$OUTDIR"

  build_app() {
    local APP="$1"          # TeacherApp | StudentApp
    local EXE="$2"          # exe 名稱
    local BUNDLE_ID="$3"    # 完整 bundle id
    local DISPLAY="$4"      # 顯示名
    local SRC=("${SHARED_SRC[@]}")

    if [ "$APP" = "TeacherApp" ]; then
      SRC+=("${TEACHER_SRC[@]}")
    else
      SRC+=("${STUDENT_SRC[@]}")
    fi

    local APPDIR="$STAGE/$APP.app"
    rm -rf "$APPDIR"
    mkdir -p "$APPDIR/Contents/MacOS"

    echo "→ ${APP}（$DISPLAY / ${BUNDLE_ID}）"
    swiftc -sdk "$SDK" -parse-as-library -O -target "$TARGET" \
      $MACRO \
      -o "$APPDIR/Contents/MacOS/$EXE" \
      "${SRC[@]}"

    # Info.plist
    local PLIST_SRC="$ROOT/source/app/$APP/Info.plist"
    local PLIST="$APPDIR/Contents/Info.plist"
    cp "$PLIST_SRC" "$PLIST"
    plutil -replace CFBundleExecutable -string "$EXE" "$PLIST"
    plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$PLIST"
    plutil -replace CFBundleName -string "$DISPLAY" "$PLIST"
    plutil -replace CFBundleDisplayName -string "$DISPLAY" "$PLIST"
    plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
    plutil -replace CFBundleVersion -string "$BUILD_SHA" "$PLIST"
    plutil -replace CFBundlePackageType -string "APPL" "$PLIST"
  }

  # 教師端
  build_app "TeacherApp" \
    "TeacherApp$CAP" \
    "com.classroom.teacher$SUFFIX" \
    "FocusIn $CAP 教師端"

  # 學生端
  build_app "StudentApp" \
    "StudentApp$CAP" \
    "com.classroom.student$SUFFIX" \
    "FocusIn $CAP 學生端"

  # 簽名
  echo "→ 簽名..."
  bash "$ROOT/source/tools/sign-focusin.sh" "$STAGE"/*.app

  # DMG
  make_dmg() {
    local APP="$1" NAME="$2"
    local DMG="$OUTDIR/$NAME.dmg"
    local TMP="$STAGE/$NAME"
    rm -rf "$TMP"; mkdir -p "$TMP"
    cp -R "$STAGE/$APP.app" "$TMP/"
    # 附帶信任工具
    cp "$ROOT/source/tools/install-cert.sh" "$TMP/" 2>/dev/null || true
    cp "$ROOT/source/tools/focusin-signing.cer" "$TMP/" 2>/dev/null || true
    hdiutil create -volname "$NAME" -srcfolder "$TMP" -ov -format UDZO "$DMG" >/dev/null
    echo "→ DMG：$DMG"
  }

  make_dmg "TeacherApp" "FocusIn-$DMG_TAG""Teacher"
  make_dmg "StudentApp" "FocusIn-$DMG_TAG""Student"

  rm -rf "$OUTDIR/TeacherApp.app" "$OUTDIR/StudentApp.app"
  cp -R "$STAGE/TeacherApp.app" "$OUTDIR/"
  cp -R "$STAGE/StudentApp.app" "$OUTDIR/"
  if [ "$VARIANT" = "alpha" ] && [ -f "$ROOT/docs/FocusIn_AV_Relay_Evaluation_Report.md" ]; then
    cp "$ROOT/docs/FocusIn_AV_Relay_Evaluation_Report.md" "$OUTDIR/FocusIn_AV_Relay_Evaluation_Report.md"
  fi

  echo "✓ $VARIANT 版完成"
}

case "${1:-stable}" in
  all)
    build_variant stable
    build_variant alpha
    ;;
  *) build_variant "${1:-stable}" ;;
esac

echo ""
echo "全部完成 ✅"
