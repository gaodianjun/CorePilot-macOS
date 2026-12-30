#!/bin/zsh
set -euo pipefail

# 生成可拖拽安装的 DMG：
#   - 镜像内只有「芯控.app」+「Applications」符号链接
#   - Finder 图标视图，两个图标位置固定，窗口大小固定
#   - 最终产物为只读压缩镜像（UDZO）；app 只存在于镜像内，dist 下不再留散落的 .app
#   - 卸载/清理临时挂载点与读写中间镜像，失败时不残留挂载

script_dir="${0:A:h}"
project_dir="${script_dir:h}"
dist_dir="$project_dir/dist"
app_name="芯控"
vol_name="芯控安装"
app_path="$dist_dir/$app_name.app"
background_src="$project_dir/Resources/dmg-background.png"
staging_dir="$dist_dir/.dmg-staging"
temp_dmg="$dist_dir/temp.dmg"
mount_point="/Volumes/$vol_name"
verify_mount="$dist_dir/.dmg-verify"

# 没有现成 app 时先走 build-app.sh，避免两套构建逻辑
if [[ ! -d "$app_path" ]]; then
    zsh "$script_dir/build-app.sh"
fi

if [[ ! -f "$background_src" ]]; then
    echo "缺少窗口背景图：$background_src"
    exit 1
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_path/Contents/Info.plist")"
dmg_path="$dist_dir/${app_name}-${version}-Apple-Silicon.dmg"

detach_volume() {
    local target="$1"
    if mount | grep -q "on ${target} "; then
        hdiutil detach "$target" -force >/dev/null 2>&1 || true
    fi
}

cleanup() {
    detach_volume "$mount_point"
    detach_volume "$verify_mount"
    rm -rf "$staging_dir" "$temp_dmg"
    rmdir "$verify_mount" 2>/dev/null || true
}
trap cleanup EXIT

# 清掉上一次的残留（含未卸载的临时卷），保证本次可重复执行
detach_volume "$mount_point"
detach_volume "$verify_mount"
rm -rf "$staging_dir" "$temp_dmg" "$dmg_path"
# 旧版本的 DMG 一并清掉，dist 下只保留本次产物
rm -f "$dist_dir/${app_name}"-*.dmg(N)
mkdir -p "$staging_dir"

# ditto 保留签名与扩展属性，避免破坏 app 的 ad-hoc 签名
ditto "$app_path" "$staging_dir/$app_name.app"
ln -s /Applications "$staging_dir/Applications"
# 窗口背景图放进卷内隐藏目录，随镜像一起分发
mkdir -p "$staging_dir/.background"
cp "$background_src" "$staging_dir/.background/background.png"

# 预留布局空间：Finder 写 .DS_Store 时需要可写余量
size_mb=$(( $(du -sm "$staging_dir" | awk '{print $1}') + 40 ))

hdiutil create \
    -volname "$vol_name" \
    -srcfolder "$staging_dir" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${size_mb}m" \
    -ov \
    "$temp_dmg" >/dev/null

hdiutil attach "$temp_dmg" -readwrite -noverify -noautoopen >/dev/null
for _ in {1..30}; do
    [[ -d "$mount_point" ]] && break
    sleep 0.5
done
if [[ ! -d "$mount_point" ]]; then
    echo "挂载失败：$mount_point 未出现"
    exit 1
fi

# 写入 Finder 窗口布局；打开-关闭-再打开，确保 .DS_Store 落盘
osascript <<'APPLESCRIPT'
tell application "Finder"
    tell disk "芯控安装"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        # 窗口 600x428：去掉标题栏后内容区 600x400，与背景图尺寸一致，不裁切
        set the bounds of container window to {240, 160, 840, 588}
        set view_options to the icon view options of container window
        set arrangement of view_options to not arranged
        set icon size of view_options to 128
        set text size of view_options to 14
        set background picture of view_options to file ".background:background.png"
        set position of item "芯控.app" of container window to {160, 190}
        set position of item "Applications" of container window to {440, 190}
        close
        open
        update without registering applications
        delay 2
    end tell
end tell
APPLESCRIPT

# 去掉读写挂载期由系统生成的 fseventsd 记录，镜像里只留 app、Applications 链接、背景图与布局文件
sync
rm -rf "$mount_point/.fseventsd" 2>/dev/null || true
hdiutil detach "$mount_point" >/dev/null

hdiutil convert "$temp_dmg" -format UDZO -imagekey zlib-level=9 -o "$dmg_path" >/dev/null
hdiutil verify "$dmg_path" >/dev/null

# 只读挂载验收：必须是「app + Applications 链接」
mkdir -p "$verify_mount"
hdiutil attach "$dmg_path" -readonly -noverify -nobrowse -mountpoint "$verify_mount" >/dev/null
[[ -d "$verify_mount/$app_name.app" ]] || { echo "校验失败：镜像内缺少 $app_name.app"; exit 1; }
[[ -L "$verify_mount/Applications" ]] || { echo "校验失败：镜像内缺少 Applications 链接"; exit 1; }
[[ "$(readlink "$verify_mount/Applications")" == "/Applications" ]] || { echo "校验失败：Applications 链接指向不正确"; exit 1; }
[[ -f "$verify_mount/.background/background.png" ]] || { echo "校验失败：镜像内缺少窗口背景图"; exit 1; }
codesign --verify --deep --strict "$verify_mount/$app_name.app" >/dev/null 2>&1 || { echo "校验失败：镜像内 app 签名不完整"; exit 1; }
echo "镜像内容："
ls -1 "$verify_mount"
hdiutil detach "$verify_mount" >/dev/null
rmdir "$verify_mount"

# app 只保留在镜像里，清掉 dist 下的散落副本与中间产物
rm -rf "$app_path" "$staging_dir" "$temp_dmg"
rm -f "$dist_dir/.DS_Store"

echo "已生成：$dmg_path"
