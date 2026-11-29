#!/bin/bash
# Claude 环境检查器 - macOS 打包脚本（本地与 CI 共用）
# 用法: bash scripts/package-macos.sh [版本号]
# 产物: build/ClaudeSwitcher-<版本>-macos-universal-full.dmg / full.zip
#       build/ClaudeSwitcher-<版本>-macos-universal-app-only.zip / .dmg
#       build/ClaudeSwitcher-<版本>-installer-kit.zip
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-0.0.0-dev}"
case "$VERSION" in
    ''|*[!0-9A-Za-z._-]*)
        echo "✗ 版本号只能包含字母、数字、点、下划线和连字符: $VERSION" >&2
        exit 1
        ;;
esac

APP_NAME="Claude 环境检查器"
BUILD="$ROOT/build"
APP="$BUILD/$APP_NAME.app"
# 通用二进制:同一份包必须能在 Apple Silicon 与 Intel 上启动。
# 只按构建机 uname -m 出一个 slice 时,Intel 用户下载 arm64 包会直接
# 「bad CPU type in executable」——这正是换一台电脑就装不上的根因。
ARCH_LABEL="universal"
ZIP="$BUILD/ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-app-only.zip"
DMG="$BUILD/ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-app-only.dmg"
KIT_NAME="ClaudeSwitcher-$VERSION"
KIT_ZIP="$BUILD/ClaudeSwitcher-$VERSION-installer-kit.zip"
# 完整包:一个内嵌核心/守护/安装器的自包含 App,拖入 Applications 后首次启动安装。
FULL_NAME="ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-full"
FULL_ZIP="$BUILD/$FULL_NAME.zip"
FULL_DMG="$BUILD/$FULL_NAME.dmg"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/claude-switcher-package.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

mkdir -p "$BUILD"
rm -rf "$APP" "$ZIP" "$DMG" "$KIT_ZIP" "$FULL_ZIP" "$FULL_DMG"
# 发布 workflow / release-check 读这个文件决定资产名,避免两边各写一份架构值。
printf '%s\n' "$ARCH_LABEL" > "$BUILD/ARCH_LABEL"

echo "==> 编译 $APP_NAME $VERSION (universal: arm64 + x86_64)"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$WORK/bin"
# -Xfrontend -disable-sandbox:SwiftUI 的 @State 是宏,展开要跑 swift-plugin-server。
# 编译器把插件关进沙箱时,插件会返回 malformed response,报出来的却是一堆
# 「@State 不存在 / cannot assign to property」的假错误。安装器早就加了这个开关,
# 打包脚本没加 —— 同一份源码两套结果,构建机上会莫名其妙编不过。
for SLICE in arm64 x86_64; do
    swiftc -O -parse-as-library -warnings-as-errors -Xfrontend -disable-sandbox \
        -target "$SLICE-apple-macos13.0" \
        "$ROOT/app/main.swift" \
        -o "$WORK/bin/ClaudeSwitcher-$SLICE" \
        -framework SwiftUI -framework AppKit
    done
/usr/bin/lipo -create "$WORK/bin/ClaudeSwitcher-arm64" "$WORK/bin/ClaudeSwitcher-x86_64" \
    -output "$APP/Contents/MacOS/ClaudeSwitcher"
ARCHS="$(/usr/bin/lipo -archs "$APP/Contents/MacOS/ClaudeSwitcher")"
case "$ARCHS" in *arm64*) ;; *) echo "✗ 通用二进制缺少 arm64: $ARCHS" >&2; exit 1 ;; esac
case "$ARCHS" in *x86_64*) ;; *) echo "✗ 通用二进制缺少 x86_64: $ARCHS" >&2; exit 1 ;; esac

echo "==> 生成图标"
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for SZ in 16 32 128 256 512; do
    sips -z "$SZ" "$SZ" "$ROOT/assets/icon-2048.png" \
        --out "$ICONSET/icon_${SZ}x${SZ}.png" >/dev/null
    sips -z $((SZ * 2)) $((SZ * 2)) "$ROOT/assets/icon-2048.png" \
        --out "$ICONSET/icon_${SZ}x${SZ}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> 写入 Info.plist"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>ClaudeSwitcher</string>
	<key>CFBundleIdentifier</key><string>local.claude-switcher</string>
	<key>CFBundleName</key><string>Claude 环境检查器</string>
	<key>CFBundleDisplayName</key><string>Claude 环境检查器</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>LSUIElement</key><true/>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> 内嵌可校验的系统安装组件"
PAYLOAD="$APP/Contents/Resources/InstallerPayload"
mkdir -p "$PAYLOAD/core" "$PAYLOAD/daemons" "$PAYLOAD/installer"
ditto "$ROOT/core" "$PAYLOAD/core"
ditto "$ROOT/daemons" "$PAYLOAD/daemons"
ditto "$ROOT/installer" "$PAYLOAD/installer"
cp "$ROOT/installer/安装.command" "$PAYLOAD/installer/install.command"
rm -f "$PAYLOAD/installer/安装.command" "$PAYLOAD/installer/卸载.command" \
      "$PAYLOAD/installer/uninstall.command"
printf '%s\n' "$VERSION" > "$PAYLOAD/VERSION"
chmod +x "$PAYLOAD/installer/install.command" "$PAYLOAD/installer/bootstrap-root.sh"
(
    cd "$PAYLOAD"
    shasum -a 256 core/*.sh core/*.py daemons/* installer/install.command \
        installer/bootstrap-root.sh VERSION > SHA256SUMS
    shasum -a 256 -c SHA256SUMS >/dev/null
) || { echo "✗ App 内嵌安装组件校验失败" >&2; exit 1; }

codesign --force --deep -s - "$APP" >/dev/null 2>&1 \
    || { echo "✗ App ad-hoc 签名失败" >&2; exit 1; }
echo "✓ 内嵌组件校验通过,App 已签名"

NOTE="$WORK/安装说明.txt"
cat > "$NOTE" <<'NOTE_EOF'
这是可直接拖入「应用程序」的完整 macOS App，已内嵌核心脚本、STUN 探针和系统守护。

安装：将「Claude 环境检查器.app」拖入「应用程序」，首次打开时按提示输入一次管理员密码。
App 会校验内嵌组件，再自动安装核心与守护并继续环境检查；不需要 Xcode 或 installer-kit。
若已安装过旧版核心，App 不会重复安装；需要重装时可先移除旧核心后重新打开。
未签名公证，首次打开如被系统拦截，请右键点 App 并选择「打开」。
NOTE_EOF

echo "==> 生成 macOS zip(app-only)"
APP_STAGE="$WORK/appstage"
mkdir -p "$APP_STAGE"
ditto "$APP" "$APP_STAGE/$APP_NAME.app"
cp "$NOTE" "$APP_STAGE/安装说明.txt"
python3 "$ROOT/scripts/make-zip.py" "$APP_STAGE" "$ZIP"

echo "==> 生成 DMG(app-only)"
DMG_STAGE="$WORK/dmg"
mkdir -p "$DMG_STAGE"
ditto "$APP" "$DMG_STAGE/$APP_NAME.app"
cp "$NOTE" "$DMG_STAGE/安装说明.txt"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$DMG_STAGE" \
    -ov -format UDZO "$DMG" >/dev/null

echo "==> 生成 installer kit"
KIT_ROOT="$WORK/$KIT_NAME"
mkdir -p "$KIT_ROOT"
for FILE in README.md README.en.md AGENTS.md SECURITY.md LICENSE; do
    cp "$ROOT/$FILE" "$KIT_ROOT/"
done
for DIR in core daemons installer app; do
    ditto "$ROOT/$DIR" "$KIT_ROOT/$DIR"
done
mkdir -p "$KIT_ROOT/assets" "$KIT_ROOT/docs" "$KIT_ROOT/scripts"
cp "$ROOT/assets/icon-2048.png" "$KIT_ROOT/assets/"
cp "$ROOT/docs/screenshot.png" "$KIT_ROOT/docs/"
# 「新 App + 旧核心」时的急救脚本。只装了 app-only 包的人也需要能升级核心。
cp "$ROOT/scripts/upgrade-core.sh" "$KIT_ROOT/scripts/"
# 「点了修复没反应」的一键诊断。随包带上,目标机没网也能跑(另可从 main raw 获取)。
cp "$ROOT/scripts/diagnose-fix.sh" "$KIT_ROOT/scripts/"
# 只读自检:版本 / App bundle / 图标 / 脚本注册 / 内核首条规则。随包带一份,
# 用户不必联网也能拿到与包内代码同版本的诊断脚本。
cp "$ROOT/scripts/diagnose-install.sh" "$KIT_ROOT/scripts/"
# 安装器从这里读版本号写进 Info.plist。少了它,现场编译出来的界面只能标 0.0.0-dev。
printf '%s\n' "$VERSION" > "$KIT_ROOT/VERSION"
cp "$ROOT/SHA256SUMS" "$KIT_ROOT/SHA256SUMS"
# zip 里的中文名在 macOS「归档实用工具」下会变成乱码(连 zip 写了 UTF-8 标记
# 也一样)。所以安装入口用纯 ASCII,一体化包更是不留任何中文文件名。
cp "$KIT_ROOT/installer/安装.command" "$KIT_ROOT/installer/install.command"
cp "$KIT_ROOT/installer/卸载.command" "$KIT_ROOT/installer/uninstall.command"
cat > "$KIT_ROOT/INSTALL.command" <<'ASCII_EOF'
#!/bin/bash
# 唯一安装入口。文件名和它调用的路径全是 ASCII,任何解压工具都弄不乱。
HERE="$(cd "$(dirname "$0")" && pwd)"
xattr -dr com.apple.quarantine "$HERE" 2>/dev/null || true
cd "$HERE" || exit 1
exec bash "$HERE/installer/install.command"
ASCII_EOF
cat > "$KIT_ROOT/README-INSTALL.txt" <<'ASCII_EOF'
INSTALL - read this first / 先看这里

下载的是 *-full.dmg:双击打开磁盘映像,把「Claude 环境检查器.app」拖进「应用程序」。
下载的是 *-full.zip:解压后,把「Claude 环境检查器.app」拖进「应用程序」。

只有 installer-kit 才需要双击 INSTALL.command;完整安装包没有命令入口。
首次被系统拦下:右键 App -> 打开 -> 再点「打开」。
首次打开完整包时,App 会校验内嵌组件,安装核心与守护,并按提示请求一次管理员密码。
安装完成后自动继续环境检查,不需要 Xcode 或其他下载。

Only the installer-kit uses INSTALL.command. For *-full.dmg, drag the app to Applications.
For *-full.zip, unzip it and drag the app to Applications. The full package installs
its bundled core and daemons on first launch after one administrator authorization.

完整包(*-full.dmg / *-full.zip)直接拖 App 进「应用程序」,首次打开自动安装:
不需要 Xcode、不需要另下别的包、不需要再跑升级命令。
Needs macOS 13+, Apple Silicon or Intel, python3, a running proxy client, Claude desktop.

装好后若「一键修复」看起来没生效,进入本目录在终端跑一次:
  bash scripts/diagnose-fix.sh
它会原样执行一次修复并记录每一步,把桌面的 claude-fix-diagnosis.txt 发回即可。

只升级了核心脚本(upgrade-core.sh)的人注意:升级完必须再跑一次
  ~/.local/bin/claude-switch.sh fix
因为置顶规则写在 Clash Verge 的全局脚本里,升级本身不会重写它,也不会重启客户端。

只想看状态、不改任何东西,跑这个:
  bash scripts/diagnose-install.sh
它会打印核心脚本 sha256 与发布清单里的期望值、App 版本、图标资源、内核首条规则。
菜单栏看不到图标时也先跑它:App 是 LSUIElement(本来就没有程序坞图标),
唯一常驻入口是菜单栏;双击桌面 App 会重新打开窗口。
ASCII_EOF
chmod +x "$KIT_ROOT/INSTALL.command" "$KIT_ROOT/installer/install.command" \
         "$KIT_ROOT/installer/uninstall.command" \
         "$KIT_ROOT/installer/安装.command" "$KIT_ROOT/installer/卸载.command" \
         "$KIT_ROOT/scripts/upgrade-core.sh" "$KIT_ROOT/scripts/diagnose-fix.sh" \
         "$KIT_ROOT/scripts/diagnose-install.sh"
for ITEM in \
    README.md README.en.md AGENTS.md SECURITY.md LICENSE SHA256SUMS VERSION \
    INSTALL.command README-INSTALL.txt installer/install.command \
    core/claude-switch.sh core/stun-probe.py daemons/claude-bodyguard.sh installer/安装.command \
    installer/bootstrap-root.sh \
    app/main.swift assets/icon-2048.png docs/screenshot.png \
    scripts/upgrade-core.sh scripts/diagnose-fix.sh scripts/diagnose-install.sh; do
    if [ ! -e "$KIT_ROOT/$ITEM" ]; then
        echo "✗ installer kit 缺少 $ITEM" >&2
        exit 1
    fi
done
python3 "$ROOT/scripts/make-zip.py" "$KIT_ROOT" "$KIT_ZIP" "$KIT_NAME"

echo "==> 生成完整自包含 ZIP ($ARCH_LABEL, 拖放安装)"
FULL_ROOT="$WORK/$FULL_NAME"
mkdir -p "$FULL_ROOT"
ditto "$APP" "$FULL_ROOT/Claude 环境检查器.app"
cp "$NOTE" "$FULL_ROOT/安装说明.txt"
python3 "$ROOT/scripts/make-zip.py" "$FULL_ROOT" "$FULL_ZIP" "$FULL_NAME"

echo "==> 生成完整安装 DMG ($ARCH_LABEL, 拖入应用程序)"
FULL_DMG_STAGE="$WORK/full-dmg"
mkdir -p "$FULL_DMG_STAGE"
ditto "$APP" "$FULL_DMG_STAGE/Claude 环境检查器.app"
cp "$NOTE" "$FULL_DMG_STAGE/安装说明.txt"
ln -s /Applications "$FULL_DMG_STAGE/Applications"
[ -x "$FULL_DMG_STAGE/Claude 环境检查器.app/Contents/MacOS/ClaudeSwitcher" ] \
    || { echo "✗ 完整 DMG 缺少可执行 App" >&2; exit 1; }
[ -f "$FULL_DMG_STAGE/Claude 环境检查器.app/Contents/Resources/InstallerPayload/SHA256SUMS" ] \
    || { echo "✗ 完整 DMG 的 App 缺少内嵌安装组件" >&2; exit 1; }
hdiutil create -quiet -volname "$APP_NAME" \
    -srcfolder "$FULL_DMG_STAGE" -ov -format UDZO "$FULL_DMG" >/dev/null

echo ""
echo "✓ 打包完成:"
for FILE in "$FULL_ZIP" "$FULL_DMG" "$ZIP" "$DMG" "$KIT_ZIP"; do
    [ -f "$FILE" ] || { echo "✗ 缺少产物 $FILE" >&2; exit 1; }
    printf '  %-58s %8s\n' "$(basename "$FILE")" "$(du -h "$FILE" | cut -f1)"
done
