#!/bin/bash
# 从源码构建可供第三方签名工具重签名的未签名 IPA（arm64 真机包）。
# 用法：本地  bash scripts/build-ios-ipa.sh
#       CI    SOURCE_DIR=/path/to/upstream IPA_OUTPUT_DIR=$RUNNER_TEMP bash scripts/build-ios-ipa.sh
# 产物：默认桌面 MusicFree-<版本号>-unsigned.ipa；不签名、未加密，交给 Sideloadly/AltStore/爱思助手重签。
#
# SOURCE_DIR：官方源码根目录（含 ios/、package.json、node_modules/），默认脚本所在仓库的根。
#   壳仓库场景（本仓库只有脚本/工作流）下，工作流会把官方源码 clone 到 upstream/ 并传 SOURCE_DIR。
# IPA_OUTPUT_DIR：产物目录，默认桌面；CI 指向 $RUNNER_TEMP 供上传。
#
# 前置条件：源码目录下已 npm ci、ios/ 下已 pod install；Node >= 22.22.1、Xcode 26.x + iOS SDK。
# 脚本每次都会幂等重打四处定制补丁（npm ci 会冲掉它们）：Swift 6 兼容、三语文案、启动页文字、版本号。

set -euo pipefail

SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# SOURCE_DIR 指向官方源码根；本地默认就是脚本所在仓库，CI 由工作流指定 upstream/。
SOURCE_DIR="${SOURCE_DIR:-$SCRIPT_ROOT}"
[ -f "$SOURCE_DIR/package.json" ] || { echo "源码目录无效：$SOURCE_DIR/package.json 不存在"; exit 1; }
IOS_DIR="$SOURCE_DIR/ios"
GEMFILE="$SCRIPT_ROOT/Gemfile"
[ -f "$GEMFILE" ] || GEMFILE="$SOURCE_DIR/Gemfile"
ARCHIVE="/tmp/mf_archive.xcarchive"
DERIVED="/tmp/mf_derived"

# ---- 可移植：自动探测 Node（>=22.22.1）与 portable-ruby，不写死任何机器路径 ----
find_node_bin() {
  local check=''
  check() {
    local n="$1" major minor
    [ -x "$n" ] || return 1
    major="$("$n" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    minor="$("$n" -p 'process.versions.node.split(".")[1]' 2>/dev/null || echo 0)"
    if [ "$major" -gt 22 ] || { [ "$major" -eq 22 ] && [ "$minor" -ge 22 ]; }; then
      dirname "$n"; return 0
    fi
    return 1
  }
  # 1) nvm 下已装的最高 22.x（跨会话稳定，换机器最可靠）
  local nvm_node
  nvm_node="$(ls -1d "$HOME"/.nvm/versions/node/v22.*/bin/node 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$nvm_node" ] && check "$nvm_node" && return 0
  # 2) 当前 shell 在用的 node
  local cur; cur="$(command -v node 2>/dev/null || true)"
  [ -n "$cur" ] && check "$cur" && return 0
  # 3) WorkBuddy 内置 node（兜底）
  local wb_node
  wb_node="$(ls -1d "$HOME"/.workbuddy/binaries/node/versions/22.*/bin/node 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$wb_node" ] && check "$wb_node" && return 0
  return 1
}
find_ruby_bin() {
  local r
  r="$(ls -1d /usr/local/Homebrew/Library/Homebrew/vendor/portable-ruby/3.*/bin 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$r" ] && { echo "$r"; return 0; }
  r="$(ls -1d /opt/homebrew/Homebrew/Library/Homebrew/vendor/portable-ruby/3.*/bin 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$r" ] && { echo "$r"; return 0; }
  command -v ruby >/dev/null 2>&1 && dirname "$(command -v ruby)" && return 0
  return 1
}
NODE_BIN="$(find_node_bin || true)"
PORTABLE_RUBY="$(find_ruby_bin || true)"
[ -n "$NODE_BIN" ] || { echo "找不到 Node >= 22.22.1：请 nvm install 22 并 nvm use 22"; exit 1; }
export PATH="$NODE_BIN:$PATH"
VERSION="$(node -p "require('$SOURCE_DIR/package.json').version")"
IPA_NAME="MusicFree-${VERSION}-unsigned.ipa"
# 本地默认桌面；CI 可设 IPA_OUTPUT_DIR 指向 $RUNNER_TEMP 供上传。
IPA_OUT="${IPA_OUTPUT_DIR:-${HOME}/Desktop}/${IPA_NAME}"

# Xcode 26.2 + Swift 6.2 的两个临时沙箱豁免；退出时按原值精确恢复，不污染全局设置。
KEY1=IDEPackageSupportDisableManifestSandbox
KEY2=IDEPackageSupportDisablePluginExecutionSandbox
DOMAIN=com.apple.dt.Xcode
ORIG1="$(defaults read "$DOMAIN" "$KEY1" 2>/dev/null || echo '__ABSENT__')"
ORIG2="$(defaults read "$DOMAIN" "$KEY2" 2>/dev/null || echo '__ABSENT__')"
restore_defaults() {
  for pair in "$KEY1:$ORIG1" "$KEY2:$ORIG2"; do
    key="${pair%%:*}"; val="${pair#*:}"
    if [ "$val" = "__ABSENT__" ]; then
      defaults delete "$DOMAIN" "$key" 2>/dev/null || true
    else
      defaults write "$DOMAIN" "$key" -bool "$val" 2>/dev/null || true
    fi
  done
  echo "== 已恢复 Xcode 原始沙箱设置 =="
}
trap restore_defaults EXIT

step() { echo; echo "===== $* ====="; }

step "0/6 环境与前置检查"
command -v xcodebuild >/dev/null || { echo "缺少 xcodebuild，请先安装 Xcode 并执行 xcode-select -p"; exit 1; }
[ -d "$IOS_DIR/Pods" ] || { echo "缺少 ios/Pods，请先 cd ios && bundle exec pod install"; exit 1; }

# .xcode.env.local 被 .gitignore 排除，换电脑克隆后必然不存在：按本机 node 自动生成。
printf 'export NODE_BINARY=%s/node\nexport PATH=%s:$PATH\n' "$NODE_BIN" "$NODE_BIN" > "$IOS_DIR/.xcode.env.local"

# CocoaPods 由 Gemfile 管理；Ruby 与 pod 版本给出明确检查，避免编译到一半才发现。
if [ -n "$PORTABLE_RUBY" ]; then
  export PATH="$PORTABLE_RUBY:$PATH"
fi
command -v bundle >/dev/null 2>&1 || { echo "缺少 bundler：请先 gem install bundler 或按项目 Gemfile 配好 Ruby"; exit 1; }
BUNDLE_GEMFILE="$GEMFILE" BUNDLE_FORCE_RUBY_PLATFORM=false bundle exec pod --version >/dev/null 2>&1 \
  || { echo "CocoaPods 不可用：请在 ios/ 下按项目 Gemfile 执行 bundle install"; exit 1; }

echo "node=$(node -v) ($NODE_BIN)  version=$VERSION"
echo "ruby=$(ruby -v 2>/dev/null | head -1)  pod=$(BUNDLE_GEMFILE="$GEMFILE" bundle exec pod --version 2>/dev/null)"

step "1/6 打 expo-modules-jsi 的 Swift 6 兼容补丁（可重复运行）"
python3 - "$SOURCE_DIR" <<'PY'
import sys
from pathlib import Path
root = Path(sys.argv[1])
p = root / 'node_modules/expo-modules-jsi/apple/Sources/ExpoModulesJSI/Runtime/Values/JavaScriptObject.swift'
if not p.exists():
    sys.exit('找不到 JavaScriptObject.swift，请先 npm ci')
s = p.read_text()
old1 = "    // The isolated closure below runs synchronously on this thread.\n    nonisolated(unsafe) let slot = buffer.baseAddress!\n"
new1 = "    let slot = buffer.baseAddress!\n    // Pass the address as a plain integer so the isolated closure doesn't capture a non-Sendable pointer.\n    // The isolated closure below runs synchronously on this thread.\n    let slotAddress = UInt(bitPattern: slot)\n"
old2 = "      try JavaScriptActor.assumeIsolated {\n        try encode(JavaScriptValue.Slot(slot), runtime)\n      }\n"
new2 = "      try JavaScriptActor.assumeIsolated {\n        let slot = UnsafeMutablePointer<facebook.jsi.Value>(bitPattern: slotAddress)!\n        try encode(JavaScriptValue.Slot(slot), runtime)\n      }\n"
if old1 in s and old2 in s:
    p.write_text(s.replace(old1, new1, 1).replace(old2, new2, 1))
    print('  补丁已应用')
elif new1 in s and new2 in s:
    print('  补丁此前已应用，跳过')
else:
    sys.exit('  源码形状不匹配：依赖版本可能已变，请人工核对补丁')
PY

step "1b/6 恢复三语作者栏定制文案（可重复运行）"
python3 - "$SOURCE_DIR" <<'PY'
import sys, re
from pathlib import Path
locales = Path(sys.argv[1]) / 'src/i18n/locales'
targets = {
    'zh-CN.json': '猫头猫(道宏专用)',
    'zh-TW.json': '貓頭貓(道宏專用)',
    'en-US.json': "maotoumao (Daohong's build)",
}
pattern = re.compile(r'("author"\s*:\s*\{\s*\n\s*"name"\s*:\s*")([^"]*)(")')
for filename, value in targets.items():
    p = locales / filename
    if not p.exists():
        sys.exit(f'缺少 {p}')
    s = p.read_text()
    new, n = pattern.subn(lambda m: m.group(1) + value + m.group(3), s)
    if n != 1:
        sys.exit(f'{filename}: 期望匹配 1 处 about.author.name，实际 {n} 处，请人工核对')
    if new == s:
        print(f'  {filename}: 已是定制文案，跳过')
    else:
        p.write_text(new)
        print(f'  {filename}: 已恢复定制文案')
PY

step "1c/6 在启动页 logo 下加「道宏专用版」（幂等）"
LAUNCH_STORYBOARD="$IOS_DIR/MusicFree/LaunchScreen.storyboard"
python3 - "$LAUNCH_STORYBOARD" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text()
if 'MF-DAOHONG-LABEL' in s:
    print('  启动页定制已存在，跳过')
    sys.exit(0)
label = '''                            <label opaque="NO" userInteractionEnabled="NO" contentMode="left" horizontalHuggingPriority="251" verticalHuggingPriority="251" text="道宏专用版" textAlignment="center" lineBreakMode="tailTruncation" baselineAdjustment="alignBaselines" adjustsFontSizeToFit="NO" translatesAutoresizingMaskIntoConstraints="NO" id="MF-DAOHONG-LABEL" userLabel="DaohongEditionLabel">
                                <rect key="frame" x="121.5" y="542" width="150" height="23"/>
                                <fontDescription key="fontDescription" type="system" pointSize="18"/>
                                <color key="textColor" white="1" alpha="1" colorSpace="custom" customColorSpace="genericGamma22GrayColorSpace"/>
                                <nil key="highlightedColor"/>
                            </label>
'''
constraints = '''                            <constraint firstItem="MF-DAOHONG-LABEL" firstAttribute="centerX" secondItem="EXPO-ContainerView" secondAttribute="centerX" id="MF-DAOHONG-CENTER-X"/>
                            <constraint firstItem="MF-DAOHONG-LABEL" firstAttribute="top" secondItem="EXPO-SplashScreen" secondAttribute="bottom" constant="16" id="MF-DAOHONG-TOP"/>
'''
close_subviews = '                            </imageView>\n                        </subviews>'
if close_subviews not in s:
    sys.exit('  启动页结构不匹配（找不到 logo 后 subviews 结束），请人工核对')
s = s.replace(close_subviews, '                            </imageView>\n' + label + '                        </subviews>', 1)
close_constraints = '                            <constraint firstItem="EXPO-SplashScreen" firstAttribute="centerX" secondItem="EXPO-ContainerView" secondAttribute="centerX" id="EXPO-CENTER-X"/>\n                        </constraints>'
if close_constraints not in s:
    sys.exit('  启动页结构不匹配（找不到约束区结束），请人工核对')
s = s.replace(close_constraints, '                            <constraint firstItem="EXPO-SplashScreen" firstAttribute="centerX" secondItem="EXPO-ContainerView" secondAttribute="centerX" id="EXPO-CENTER-X"/>\n' + constraints + '                        </constraints>', 1)
p.write_text(s)
print('  已在启动页 logo 下方加入「道宏专用版」')
PY
env -u NODE_OPTIONS -u BASH_ENV ibtool --compile /tmp/mf_launch_check.storyboardc "$LAUNCH_STORYBOARD" >/dev/null 2>&1 || { echo '  启动页 storyboard 编译失败'; exit 1; }
echo "  启动页编译校验通过"

step "2/6 修正 iOS MarketingVersion（官方 v1.0.1 漏改，幂等）"
PBX="$IOS_DIR/MusicFree.xcodeproj/project.pbxproj"
python3 - "$PBX" "$VERSION" <<'PY'
import sys, re
from pathlib import Path
p = Path(sys.argv[1]); version = sys.argv[2]
s = p.read_text()
# 始终以 package.json 的版本为准：不管上游写的是 1.0、1.0.1 还是别的，一律对齐。
new, n = re.subn(r'(MARKETING_VERSION = )[^;]+(;)', lambda m: m.group(1) + version + m.group(2), s)
if n == 0:
    sys.exit('未找到 MARKETING_VERSION，工程结构可能变了，请人工检查')
p.write_text(new)
print(f'  已同步 {n} 处 MARKETING_VERSION -> {version}')
PY
grep -m2 'MARKETING_VERSION' "$PBX"

step "3/6 临时开启 Xcode SwiftPM 沙箱豁免（退出自动恢复）"
defaults write "$DOMAIN" "$KEY1" -bool YES
defaults write "$DOMAIN" "$KEY2" -bool YES
echo "已临时开启 $KEY1 / $KEY2"

step "4/6 Archive 构建 arm64 真机包（约 15 分钟，请耐心）"
rm -rf "$ARCHIVE"
cd "$SOURCE_DIR"
env -u NODE_OPTIONS -u BASH_ENV \
  PATH="$NODE_BIN:$PORTABLE_RUBY:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin" \
  xcodebuild archive \
    -workspace ios/MusicFree.xcworkspace \
    -scheme MusicFree \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED" \
    -archivePath "$ARCHIVE" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    "$KEY1=1" "$KEY2=1" \
    'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox' \
    -quiet
APP="$ARCHIVE/Products/Applications/MusicFree.app"
[ -d "$APP" ] || { echo 'Archive 未产出 .app'; exit 1; }
echo "Archive 完成：$APP"

step "5/6 手动打包 IPA（exportArchive 无签名会报 No Team Found，故直接 zip）"
STAGING="/tmp/mf_ipa_staging"
rm -rf "$STAGING" && mkdir -p "$STAGING/Payload"
cp -R "$APP" "$STAGING/Payload/"
cd "$STAGING"
zip -qr "$IPA_OUT" Payload

step "6/6 验证 IPA"
COPIED="$STAGING/Payload/MusicFree.app"
BIN="$COPIED/MusicFree"
unzip -t "$IPA_OUT" >/dev/null || { echo "IPA zip 损坏"; exit 1; }
ARCH="$(file "$BIN" | sed 's/.*: //')"
CRYPT="$(otool -l "$BIN" 2>/dev/null | grep -A4 LC_ENCRYPTION_INFO_64 | grep cryptid | awk '{print $2}')"
[ "$CRYPT" = "0" ] || { echo "错误：cryptid=$CRYPT 非 0，包被加密，无法重签"; exit 1; }
echo "  架构: $ARCH"
echo "  cryptid=$CRYPT （0=未加密，可重签）"
echo "  JS bundle: $(du -h "$COPIED/main.jsbundle" 2>/dev/null | awk '{print $1}')"
echo "  版本: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$COPIED/Info.plist")"
echo
echo "完成：$IPA_OUT"
echo "   SHA256: $(shasum -a 256 "$IPA_OUT" | awk '{print $1}')"
echo "   Bundle ID: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$COPIED/Info.plist")"
echo "   注意：未签名，需第三方签名工具（Sideloadly/AltStore/爱思助手）重签后安装。"
