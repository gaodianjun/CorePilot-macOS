#!/bin/zsh
set -euo pipefail

script_dir="${0:A:h}"
project_dir="${script_dir:h}"
version="$(tr -d '[:space:]' < "$project_dir/VERSION")"
if [[ ! "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
    echo "VERSION 格式无效：$version"
    exit 1
fi

cd "$project_dir"
sdk_args=()
# 仅安装 CLT 时，27.2 SDK 不带 SwiftUIMacros 插件；完整 SwiftUI App 优先用 26.5 SDK。
# Helper 另在验证流程中使用 27.2 SDK 编译，确保 macOS 27.2.1 兼容。
for candidate in MacOSX26.5.sdk MacOSX27.2.sdk; do
    if [[ -d /Library/Developer/CommandLineTools/SDKs/$candidate ]]; then
        sdk_args=(--sdk /Library/Developer/CommandLineTools/SDKs/$candidate)
        break
    fi
done
export CLANG_MODULE_CACHE_PATH=/private/tmp/corepilot-clang-cache
export SWIFT_MODULECACHE_PATH=/private/tmp/corepilot-swift-cache
swift build --disable-sandbox "${sdk_args[@]}" -debug-info-format none -c release --product CorePilot
swift build --disable-sandbox "${sdk_args[@]}" -debug-info-format none -c release --product CorePilotHelper
binary_dir="$(swift build --disable-sandbox "${sdk_args[@]}" -debug-info-format none -c release --show-bin-path)"

app_dir="$project_dir/dist/芯控.app"
contents_dir="$app_dir/Contents"
icon_path="$project_dir/Resources/AppIcon.icns"
if [[ ! -f "$icon_path" ]]; then
    icon_path="/Applications/芯控.app/Contents/Resources/AppIcon.icns"
fi
if [[ ! -f "$icon_path" ]]; then
    echo "缺少 AppIcon.icns，请恢复 Resources 中的图标后再打包。"
    exit 1
fi
rm -rf "$app_dir"
mkdir -p "$contents_dir/MacOS" "$contents_dir/Resources"
cp "$binary_dir/CorePilot" "$contents_dir/MacOS/CorePilot"
cp "$binary_dir/CorePilotHelper" "$contents_dir/MacOS/CorePilotHelper"
cp "$project_dir/Packaging/Info.plist" "$contents_dir/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$contents_dir/Info.plist"
cp "$icon_path" "$contents_dir/Resources/AppIcon.icns"
cp "$project_dir/Packaging/com.tansuo.CorePilot.helper.plist" "$contents_dir/Resources/com.tansuo.CorePilot.helper.plist"
chmod +x "$contents_dir/MacOS/CorePilot" "$contents_dir/MacOS/CorePilotHelper"

plutil -lint "$contents_dir/Info.plist" "$contents_dir/Resources/com.tansuo.CorePilot.helper.plist"
codesign --force --sign - --identifier com.tansuo.CorePilot.helper "$contents_dir/MacOS/CorePilotHelper"
codesign --force --sign - --identifier com.tansuo.CorePilot "$app_dir"
codesign --verify --deep --strict --verbose=2 "$app_dir"
[[ "$(codesign -d --verbose=2 "$contents_dir/MacOS/CorePilotHelper" 2>&1)" == *"Identifier=com.tansuo.CorePilot.helper"* ]]
[[ "$(codesign -d --verbose=2 "$app_dir" 2>&1)" == *"Identifier=com.tansuo.CorePilot"* ]]
echo "已生成：$app_dir"
