#!/usr/bin/env bash
#
# build-ios15.sh — 一次构建, 三种产物
#
#   dist/Reloc-TrollStore.ipa   巨魔 (TrollStore) 直接安装, 免证书
#   dist/Reloc-Signed.ipa       证书签名版 (AltStore / SideStore / Sideloadly / ESign)
#   dist/Reloc-Unsigned.ipa     未签名原包 (留给任何签名工具)
#
# 用法:
#   ./scripts/build-ios15.sh
#   SIGN_IDENTITY="Apple Development: xxx (TEAMID)" ./scripts/build-ios15.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIG="Release"
DERIVED="build/DerivedData"
APP="$DERIVED/Build/Products/$CONFIG-iphoneos/Reloc.app"
DIST="dist"
BIN="$APP/Reloc"

echo "==> 1/5 生成工程 (XcodeGen)"
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "缺少 xcodegen: brew install xcodegen" >&2
  exit 1
fi
xcodegen generate

build_app() {
  local extra_conditions="$1"
  local log="$2"
  set +e
  xcodebuild build \
    -project Reloc.xcodeproj \
    -scheme Reloc \
    -configuration "$CONFIG" \
    -sdk iphoneos \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS="$extra_conditions" \
    > "$log" 2>&1
  local status=$?
  set -e
  return $status
}

echo "==> 2/5 编译 (iOS 15.0 部署目标)"
rm -rf "$DIST" && mkdir -p "$DIST"
BUILD_LOG="$DIST/build.log"

if ! build_app "" "$BUILD_LOG"; then
  echo "编译失败, 完整日志: $BUILD_LOG" >&2
  grep -E "error:" "$BUILD_LOG" | head -60 >&2 || tail -60 "$BUILD_LOG" >&2
  exit 1
fi
if [ ! -f "$BIN" ]; then
  echo "编译产物不存在: $BIN" >&2
  exit 1
fi
echo "  编译通过"

# ---- 关键校验: AppIntents 必须是弱链接, 否则 iOS 15 一启动就 dyld 崩溃 ----
APPT_LINK="$(otool -l "$BIN" | awk '
  /cmd LC_LOAD_DYLIB/      { mode="strong" }
  /cmd LC_LOAD_WEAK_DYLIB/ { mode="weak" }
  /AppIntents\.framework/  { if (mode != "") { print mode; exit } }
')"

if [ "$APPT_LINK" = "strong" ]; then
  echo "  !! AppIntents 被强链接了 —— iOS 15 会启动闪退, 自动改用编译期关闭方案重编"
  if ! build_app "RELOC_DISABLE_APPINTENTS" "$BUILD_LOG.retry"; then
    echo "重编失败, 日志: $BUILD_LOG.retry" >&2
    exit 1
  fi
  APPT_LINK="$(otool -l "$BIN" | awk '
    /cmd LC_LOAD_DYLIB/      { mode="strong" }
    /cmd LC_LOAD_WEAK_DYLIB/ { mode="weak" }
    /AppIntents\.framework/  { if (mode != "") { print mode; exit } }
  ')"
  echo "  重编完成, AppIntents 链接状态: ${APPT_LINK:-absent}"
elif [ -n "$APPT_LINK" ]; then
  echo "  AppIntents 链接状态: $APPT_LINK (OK)"
else
  echo "  AppIntents 未链接 (OK)"
fi

echo "==> 3/5 打包未签名 IPA"
rm -rf build/Payload && mkdir -p build/Payload
cp -a "$APP" build/Payload/Reloc.app
(cd build && zip -qry "../$DIST/Reloc-Unsigned.ipa" Payload)

echo "==> 4/5 打包 TrollStore IPA (platform-application 授权)"
rm -rf build/TrollPayload && mkdir -p build/TrollPayload
cp -a "$APP" build/TrollPayload/Reloc.app
TROLL_APP="build/TrollPayload/Reloc.app"
if command -v ldid >/dev/null 2>&1; then
  ldid -SReloc/Support/Reloc-TrollStore.entitlements "$TROLL_APP/Reloc"
else
  echo "  未找到 ldid (brew install ldid), 退化为 ad-hoc 签名 —— 巨魔装完可能因缺少 platform-application 而无法定位" >&2
  codesign -f -s - "$TROLL_APP/Reloc" || true
fi
rm -rf "$TROLL_APP/_CodeSignature"
(cd build && zip -qry "../$DIST/Reloc-TrollStore.ipa" TrollPayload)
echo "  巨魔包: $DIST/Reloc-TrollStore.ipa"

echo "==> 5/5 证书签名 IPA"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  rm -rf build/SignedPayload && mkdir -p build/SignedPayload
  cp -a "$APP" build/SignedPayload/Reloc.app
  SIGNED_APP="build/SignedPayload/Reloc.app"
  codesign -f -s "$SIGN_IDENTITY" \
    --entitlements Reloc/Support/Reloc-Sideload.entitlements \
    --generate-entitlement-der \
    "$SIGNED_APP"
  (cd build && zip -qry "../$DIST/Reloc-Signed.ipa" SignedPayload)
  echo "  证书包: $DIST/Reloc-Signed.ipa"
else
  echo "  跳过 (设置 SIGN_IDENTITY 环境变量即可输出证书签名包)"
fi

echo
echo "完成. 产物在 $DIST/"
ls -lh "$DIST" 2>/dev/null || true
