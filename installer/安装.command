#!/bin/bash
# Claude 切换器 - 通用安装程序 (macOS)
FROM_APP=0
CORE_ONLY=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --from-app) FROM_APP=1 ;;
        --core-only) CORE_ONLY=1 ;;
        *)
            echo "用法: $0 [--from-app [--core-only]]" >&2
            exit 2
            ;;
    esac
    shift
done
if [ "$CORE_ONLY" -eq 1 ] && [ "$FROM_APP" -ne 1 ]; then
    echo "--core-only 必须与 --from-app 一起使用" >&2
    exit 2
fi
[ "$FROM_APP" -eq 1 ] && FORCE=""
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"
# 版本号优先读包里的 VERSION 文件(打包脚本写入)。以前这里把 1.0 写死在
# Info.plist 里,于是「现场编译」那条路径装出来的界面全都显示 1.0 —— 排查时
# 分不清用户装的到底是哪一版,连自检输出都失去意义。
APP_VERSION="$(head -1 "$REPO/VERSION" 2>/dev/null | tr -d '[:space:]')"
# 源码安装(clone 仓库后直接双击本安装器)没有打包写入的 VERSION。退回 git 描述,
# 否则文档推荐的这条安装路径装出来的机器一律叫 0.0.0-dev,又回到分不清版本的老问题。
if [ -z "$APP_VERSION" ]; then
    APP_VERSION="$(git -C "$REPO" describe --tags --always --dirty 2>/dev/null | tr -d '[:space:]')"
    APP_VERSION="${APP_VERSION#v}"
fi
# 字符集与长度必须与核心 app_version() 的校验一致,不合格的值写进去等于让报告退回 unknown。
case "$APP_VERSION" in
    ''|*[!0-9A-Za-z._-]*) APP_VERSION="0.0.0-dev" ;;
esac
[ "${#APP_VERSION}" -le 40 ] || APP_VERSION="0.0.0-dev"
H="$HOME"
NEW_CORE_INSTALLED=0
if [ "$CORE_ONLY" -eq 1 ]; then
    CORE_TARGET="$H/.local/bin/claude-switch.sh"
    STUN_TARGET="$H/.claude-switcher/stun-probe.py"
    VERSION_TARGET="$H/.claude-switcher/version.txt"
    if [ ! -f "$REPO/core/claude-switch.sh" ] || [ ! -f "$REPO/core/stun-probe.py" ]; then
        echo "内嵌核心文件不完整，已停止同步。" >&2
        exit 1
    fi
    if [ ! -f "$CORE_TARGET" ]; then
        echo "现有核心脚本缺失，已停止仅同步模式。" >&2
        exit 1
    fi
    if ! /bin/bash -n "$REPO/core/claude-switch.sh"; then
        echo "内嵌核心脚本语法检查未通过，已保留现有核心。" >&2
        exit 1
    fi
    mkdir -p "$H/.local/bin" "$H/.claude-switcher" || exit 1
    chmod 700 "$H/.claude-switcher" || exit 1
    CORE_STAGE=$(mktemp -d "$H/.local/bin/.core-sync.XXXXXX") || exit 1
    STATE_STAGE=$(mktemp -d "$H/.claude-switcher/.core-sync.XXXXXX") || exit 1
    BACKUP_DIR=$(mktemp -d "$H/.claude-switcher/.core-backup.XXXXXX") || exit 1
    CORE_CHANGED=0 STUN_CHANGED=0 VERSION_CHANGED=0
    STUN_EXISTED=0 VERSION_EXISTED=0
    [ -e "$STUN_TARGET" ] && STUN_EXISTED=1
    [ -e "$VERSION_TARGET" ] && VERSION_EXISTED=1
    rollback_core_only() {
        status=$?
        trap - EXIT
        if [ "$status" -ne 0 ]; then
            if [ "$CORE_CHANGED" -eq 1 ]; then mv -f "$BACKUP_DIR/core" "$CORE_TARGET"; fi
            if [ "$STUN_CHANGED" -eq 1 ]; then
                if [ "$STUN_EXISTED" -eq 1 ]; then mv -f "$BACKUP_DIR/stun" "$STUN_TARGET"; else rm -f "$STUN_TARGET"; fi
            fi
            if [ "$VERSION_CHANGED" -eq 1 ]; then
                if [ "$VERSION_EXISTED" -eq 1 ]; then mv -f "$BACKUP_DIR/version" "$VERSION_TARGET"; else rm -f "$VERSION_TARGET"; fi
            fi
            echo "核心同步失败，已恢复同步前文件。" >&2
        fi
        rm -rf "$CORE_STAGE" "$STATE_STAGE" "$BACKUP_DIR"
        exit "$status"
    }
    trap rollback_core_only EXIT
    cp "$CORE_TARGET" "$BACKUP_DIR/core" || exit 1
    if [ "$STUN_EXISTED" -eq 1 ]; then cp -p "$STUN_TARGET" "$BACKUP_DIR/stun" || exit 1; fi
    if [ "$VERSION_EXISTED" -eq 1 ]; then cp -p "$VERSION_TARGET" "$BACKUP_DIR/version" || exit 1; fi
    cp "$REPO/core/claude-switch.sh" "$CORE_STAGE/claude-switch.sh" || exit 1
    cp "$REPO/core/stun-probe.py" "$STATE_STAGE/stun-probe.py" || exit 1
    printf '%s\n' "$APP_VERSION" > "$STATE_STAGE/version.txt" || exit 1
    chmod 755 "$CORE_STAGE/claude-switch.sh" || exit 1
    chmod 644 "$STATE_STAGE/stun-probe.py" || exit 1
    chmod 600 "$STATE_STAGE/version.txt" || exit 1
    mv -f "$STATE_STAGE/version.txt" "$VERSION_TARGET" || exit 1
    VERSION_CHANGED=1
    mv -f "$STATE_STAGE/stun-probe.py" "$STUN_TARGET" || exit 1
    STUN_CHANGED=1
    mv -f "$CORE_STAGE/claude-switch.sh" "$CORE_TARGET" || exit 1
    CORE_CHANGED=1
    echo "核心脚本已同步 ($APP_VERSION)"
    exit 0
fi
cleanup_app_install() {
    status=$?
    if [ "$FROM_APP" -eq 1 ] && [ "$NEW_CORE_INSTALLED" -eq 1 ] && [ "$status" -ne 0 ]; then
        rm -f "$H/.local/bin/claude-switch.sh" "$H/.claude-switcher/version.txt"
    fi
}
trap cleanup_app_install EXIT
# 一体化安装包(*-full.zip)把编译好的 App 一起带上了。检测到就直接复制，
# 不再要求目标机装 Xcode / swiftc——SwiftUI 宏在部分系统上是装不上的重灾区。
# 中文目录名可能被某些解压工具弄成乱码,所以依次试正式名 / ASCII 名 / 通配,
# 绝不能因为名字对不上就退回需要 Xcode 的编译路径。
PREBUILT_APP=""
for _candidate in "$REPO/Claude 环境检查器.app" "$REPO/ClaudeSwitcher.app" "$REPO"/*.app; do
    [ -x "$_candidate/Contents/MacOS/ClaudeSwitcher" ] || continue
    PREBUILT_APP="$_candidate"
    break
done
USE_PREBUILT=0
[ -n "$PREBUILT_APP" ] && USE_PREBUILT=1
[ "$FROM_APP" -eq 1 ] && USE_PREBUILT=1
if [ "$FROM_APP" -eq 0 ]; then clear; fi
echo "=================================="
echo "  Claude 账号切换器 · 安装程序"
echo "=================================="
echo ""

# 国家代码 → 默认 IANA 时区(cloudflare trace 等来源不带时区时使用)
default_tz_for() {
    case "$1" in
        US) echo America/New_York ;; JP) echo Asia/Tokyo ;; TW) echo Asia/Taipei ;;
        HK) echo Asia/Hong_Kong ;; SG) echo Asia/Singapore ;; GB) echo Europe/London ;;
        DE) echo Europe/Berlin ;; FR) echo Europe/Paris ;; KR) echo Asia/Seoul ;;
        AU) echo Australia/Sydney ;; CA) echo America/Toronto ;;
        *) echo America/New_York ;;
    esac
}

# 出口探测辅助:严格校验两位大写国家码与 IANA 时区格式
_geo_valid_country() {
    case "$1" in [A-Z][A-Z]) return 0 ;; *) return 1 ;; esac
}
_geo_valid_tz() {
    [[ "$1" =~ ^[A-Za-z_]+/[A-Za-z_]+(/[A-Za-z_]+)?$ ]]
}
_geo_json_field() {
    printf '%s\n' "$1" | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}
_geo_diag_add() {
    GEO_DIAG="${GEO_DIAG:+$GEO_DIAG; }$1"
    if [ -n "${GEO_DIAG_FILE:-}" ]; then
        printf '%s\n' "$1" >>"$GEO_DIAG_FILE"
    fi
}
# 取一个源;失败把简短原因(HTTP 码/超时)记进诊断,不打印
_geo_fetch() {
    local out rc code
    _GEO_BODY=""
    out=$(curl -s --max-time 8 -w '\n%{http_code}' "$1" 2>/dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then
        _geo_diag_add "$2 超时/连接失败"
        return 1
    fi
    if [ -z "$out" ]; then
        _geo_diag_add "$2 无响应"
        return 1
    fi
    code=$(printf '%s\n' "$out" | tail -n 1)
    case "$code" in
        200)
            _GEO_BODY=$(printf '%s\n' "$out" | sed '$d')
            return 0 ;;
        [0-9][0-9][0-9])
            _geo_diag_add "$2 HTTP $code"
            return 1 ;;
        *)
            # 没有 -w 状态行时按成功处理(兼容 curl 替身/中间层)
            _GEO_BODY="$out"
            return 0 ;;
    esac
}
# 记录一个成功源;首个成功源优先,后续来源国家不一致只告警
_geo_consider() {
    [ -z "$1" ] && return 0
    if [ -z "$_GEO_CC" ]; then
        _GEO_CC="$1"; _GEO_TZ="$2"; _GEO_SRC="$3"
    elif [ "$1" != "$_GEO_CC" ]; then
        printf 'WARN:出口国家不一致(%s=%s %s=%s),采用优先级更高的 %s\n' \
            "$_GEO_SRC" "$_GEO_CC" "$3" "$1" "$_GEO_SRC" >&2
    fi
}

# 多源出口探测:ipinfo → ipapi → ifconfig → cloudflare trace,成功源按此优先级取首个;
# 全部失败输出 "||",各源失败原因写入 GEO_DIAG_FILE(命令替换会丢子 shell 变量)。
detect_geo() {
    local cc tz loc
    local _GEO_BODY="" _GEO_CC="" _GEO_TZ="" _GEO_SRC=""
    GEO_DIAG=""

    if _geo_fetch "https://ipinfo.io/json" ipinfo; then
        cc=$(_geo_json_field "$_GEO_BODY" country)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ipinfo
        else
            _geo_diag_add "ipinfo 国家字段无效"
        fi
    fi

    if _geo_fetch "https://ipapi.co/json/" ipapi; then
        cc=$(_geo_json_field "$_GEO_BODY" country_code)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ipapi
        else
            _geo_diag_add "ipapi 国家字段无效"
        fi
    fi

    if _geo_fetch "https://ifconfig.co/json" ifconfig; then
        cc=$(_geo_json_field "$_GEO_BODY" country_iso)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ifconfig
        else
            _geo_diag_add "ifconfig 国家字段无效"
        fi
    fi

    if _geo_fetch "https://www.cloudflare.com/cdn-cgi/trace" cloudflare; then
        loc=$(printf '%s\n' "$_GEO_BODY" | tr -d '\r' | sed -n 's/^loc=\([A-Za-z][A-Za-z]\)$/\1/p' | head -n 1 | tr 'a-z' 'A-Z')
        if _geo_valid_country "$loc"; then
            _geo_consider "$loc" "$(default_tz_for "$loc")" cloudflare
        else
            _geo_diag_add "cloudflare loc 无效"
        fi
    fi

    if [ -z "$_GEO_CC" ]; then
        printf '||\n'
        return 1
    fi
    printf '%s|%s|%s\n' "$_GEO_CC" "$_GEO_TZ" "$_GEO_SRC"
    return 0
}

# 国家代码 → 地区格式映射(未收录的国家回退 en_US)
locale_for() {
    case "$1" in
        US) echo en_US ;; JP) echo ja_JP ;; TW) echo zh_TW ;; HK) echo zh_HK ;;
        SG) echo en_SG ;; GB) echo en_GB ;; DE) echo de_DE ;; FR) echo fr_FR ;;
        KR) echo ko_KR ;; AU) echo en_AU ;; CA) echo en_CA ;; *) echo en_US ;;
    esac
}

# ---- 0. 前置检查 ----
# Clash Verge 配置目录:安装方式与版本不同,路径也不同,按目录/特征文件探测,别写死
detect_clash_dir() {
    local c
    [ -n "${CLAUDE_SWITCHER_CLASH_DIR:-}" ] && { printf '%s\n' "$CLAUDE_SWITCHER_CLASH_DIR"; return 0; }
    for c in \
        "$H/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev" \
        "$H/Library/Application Support/clash-verge" \
        "$H/Library/Application Support/io.github.clash-verge-rev.clash-verge"; do
        [ -d "$c" ] && { printf '%s\n' "$c"; return 0; }
    done
    for c in "$H/Library/Application Support"/*/; do
        c="${c%/}"
        [ -f "$c/clash-verge.yaml" ] && [ -d "$c/profiles" ] && { printf '%s\n' "$c"; return 0; }
    done
    printf '%s\n' "$H/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
}
CLASH_DIR="$(detect_clash_dir)"
FLCLASH_DIR="$H/Library/Application Support/com.follow.clash"
if [ -d "$CLASH_DIR" ]; then
    MODE="clash-verge"
elif [ -d "$FLCLASH_DIR" ]; then
    MODE="flclash"
elif scutil --nc list 2>/dev/null | grep -q 'com.liguangming.Shadowrocket'; then
    MODE="shadowrocket"
else
    if [ "$FROM_APP" -eq 1 ]; then
        MODE="auto"
        echo "✓ 未自动识别代理客户端,使用 auto 模式(可在 App 设置中切换)"
    else
        echo "未自动识别到代理客户端,请手动选择:"
        echo "  1) clash-verge    2) flclash         3) shadowrocket"
        echo "  4) sing-box       5) clashx          6) surge"
        echo "  7) auto(任一命中即活)"
        read -r -p "请输入序号或名称: " pick
        case "$pick" in
            1|clash-verge)  MODE="clash-verge" ;;
            2|flclash)      MODE="flclash" ;;
            3|shadowrocket)  MODE="shadowrocket" ;;
            4|sing-box)      MODE="sing-box" ;;
            5|clashx)        MODE="clashx" ;;
            6|surge)         MODE="surge" ;;
            7|auto)          MODE="auto" ;;
            *) echo "未识别的选择,退出"; exit 1 ;;
        esac
    fi
fi
echo "✓ 代理客户端: $MODE"

# 哪些网络服务还开着 IPv6,一行一个。
# 不能只关 Wi-Fi:插网线走 Ethernet、或开着 iPhone USB 共享时,IPv6 会从别的
# 服务继续可用,安装完检查项立刻报「IPv6未关闭」。这里和核心脚本用同一口径。
ipv6_on_services() {
    local s
    while IFS= read -r s; do
        case "$s" in ''|'*'*) continue ;; esac
        /usr/sbin/networksetup -getinfo "$s" 2>/dev/null \
            | grep -i '^IPv6:' | grep -qiv 'Off' && printf '%s\n' "$s"
    done <<< "$(/usr/sbin/networksetup -listallnetworkservices 2>/dev/null | tail -n +2)"
}

# Claude 桌面版不一定在 /Applications:用户可以把 App 拖进 ~/Applications。
# 只认 /Applications 会让安装器在完全正常的机器上拒绝继续。
CLAUDE_APP=""
for _c in /Applications/Claude.app "$H/Applications/Claude.app"; do
    [ -d "$_c" ] && { CLAUDE_APP="$_c"; break; }
done
if [ -z "$CLAUDE_APP" ]; then
    echo "⚠️  未检测到 Claude 桌面版(/Applications 或 ~/Applications),请先安装。"
    if [ "$FROM_APP" -eq 0 ]; then read -n 1 -s -r -p "按任意键退出..."; fi
    exit 1
fi
if ! python3 --version >/dev/null 2>&1; then
    echo "⚠️  未检测到 python3(核心脚本解析代理配置要用)。"
    echo "   任意来源都行: python.org 安装包、brew install python,或 xcode-select --install"
    if [ "$FROM_APP" -eq 0 ]; then read -n 1 -s -r -p "按任意键退出..."; fi
    exit 1
fi
if [ "$USE_PREBUILT" -eq 0 ] && ! command -v swiftc >/dev/null 2>&1; then
    echo "⚠️  本包没有附带编译好的 App,需要现场编译,请先运行: xcode-select --install"
    echo "   注意:macOS 26/27 上仅装 Command Line Tools 可能因缺少 SwiftUIMacros 插件编译失败,"
    echo "   如遇失败请安装完整 Xcode 并执行: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    echo "   (改用 *-full.zip 一体化安装包可完全跳过编译)"
    if [ "$FROM_APP" -eq 0 ]; then read -n 1 -s -r -p "按任意键退出..."; fi
    exit 1
fi
if [ "$USE_PREBUILT" -eq 1 ]; then
    echo "✓ 前置检查通过($MODE / Claude / python3 / 随包 App,无需编译)"
else
    echo "✓ 前置检查通过($MODE / Claude / python3 / swiftc)"
fi

# ---- 1. 自动探测代理组名(仅 Clash Verge;多个 select 组时让用户选,避免静默选错专线) ----
GRP=""
if [ "$MODE" = "clash-verge" ]; then
    GRPS=()
    while IFS= read -r g; do GRPS+=("$g"); done < <(awk '
        /^proxy-groups:/ {f=1; next}
        f && /^[a-zA-Z]/ {f=0}
        f && /- name:/ { n=$0; sub(/.*- name: */, "", n); gsub(/"/, "", n) }
        f && /type: *select/ { print n }
    ' "$CLASH_DIR/clash-verge.yaml" 2>/dev/null)
    if [ "${#GRPS[@]}" -eq 0 ]; then
        if [ "$FROM_APP" -eq 1 ]; then
            echo "❌ 未能识别代理组。请下载同版本 installer-kit,运行 INSTALL.command 手动指定代理组。"
            exit 1
        fi
        echo ""
        echo "未能自动识别你的代理组名,请打开 Clash Verge 查看「代理」页面顶部的组名。"
        read -r -p "请输入代理组名: " GRP
        [ -z "$GRP" ] && { echo "未输入,退出"; exit 1; }
    elif [ "${#GRPS[@]}" -eq 1 ]; then
        GRP="${GRPS[0]}"
    else
        if [ "$FROM_APP" -eq 1 ]; then
            echo "❌ 检测到多个代理组,无法安全判断 Claude 应使用哪一个。请下载同版本 installer-kit,运行 INSTALL.command 手动指定代理组。"
            exit 1
        fi
        echo ""
        echo "检测到多个代理组,请选择用于 Claude 专线的那个:"
        i=1
        for g in "${GRPS[@]}"; do echo "  $i) $g"; i=$((i+1)); done
        read -r -p "请输入序号: " pick
        case "$pick" in ''|*[!0-9]*) echo "输入无效,退出"; exit 1 ;; esac
        if [ "$pick" -lt 1 ] || [ "$pick" -gt "${#GRPS[@]}" ]; then
            echo "序号超范围,退出"; exit 1
        fi
        GRP="${GRPS[$((pick-1))]}"
    fi
    echo "✓ 代理组: $GRP"
fi

# ---- 2. 地区自适应(多源探测出口国家;失败可手动选择;FORCE=1 强制 US) ----
GEO_DIAG_FILE=$(mktemp "${TMPDIR:-/tmp}/claude-geo.XXXXXX" 2>/dev/null) || GEO_DIAG_FILE=""
GEO=$(detect_geo)
CTRY=$(echo "$GEO" | cut -d'|' -f1)
TZV=$(echo "$GEO" | cut -d'|' -f2)
SOURCE=$(echo "$GEO" | cut -d'|' -f3)
GEO_DIAG=$(cat "$GEO_DIAG_FILE" 2>/dev/null)
[ -n "$GEO_DIAG_FILE" ] && rm -f "$GEO_DIAG_FILE"
unset GEO_DIAG_FILE
if [ -z "$CTRY" ]; then
    echo ""
    echo "⚠️  未能识别出口国家,各源探测结果:"
    printf '%s\n' "${GEO_DIAG:-无诊断信息}" | sed 's/^/   /'
    if [ -n "$FORCE" ]; then
        CTRY="US"; TZV="America/New_York"; SOURCE="force"
        echo "   FORCE=1,按 US / America/New_York 继续"
    else
        if [ "$FROM_APP" -eq 1 ]; then
            echo "❌ 未能识别出口国家。请确认代理与 TUN 已开启,然后点击重试安装。"
            exit 1
        fi
        echo ""
        echo "请手动选择当前出口所在地区:"
        echo "  1) US   2) JP   3) TW   4) HK   5) SG   6) GB"
        echo "  7) DE   8) FR   9) KR  10) AU  11) CA"
        while true; do
            read -r -p "请输入序号: " pick || { echo "未读取到输入,退出"; exit 1; }
            case "$pick" in
                1|US|us) CTRY="US" ;; 2|JP|jp) CTRY="JP" ;; 3|TW|tw) CTRY="TW" ;;
                4|HK|hk) CTRY="HK" ;; 5|SG|sg) CTRY="SG" ;; 6|GB|gb) CTRY="GB" ;;
                7|DE|de) CTRY="DE" ;; 8|FR|fr) CTRY="FR" ;; 9|KR|kr) CTRY="KR" ;;
                10|AU|au) CTRY="AU" ;; 11|CA|ca) CTRY="CA" ;;
                '') echo "未输入,请重试" >&2; continue ;;
                *) echo "未识别的选择,请重试" >&2; continue ;;
            esac
            break
        done
        TZV=$(default_tz_for "$CTRY"); SOURCE="manual"
    fi
fi
if [ "$CTRY" = "CN" ] && [ -z "$FORCE" ]; then
    echo ""
    echo "❌ 检测到当前出口在国内(国家: CN)。"
    echo "   请先在代理客户端里开启代理(TUN模式)并确认节点可用,再运行本安装程序。"
    echo "   (否则时区/地区会被错误锁定)"
    if [ "$FROM_APP" -eq 0 ]; then read -n 1 -s -r -p "按任意键退出..."; fi
    exit 1
fi
if [ "$CTRY" = "CN" ]; then
    CTRY="US"; TZV="America/New_York"; SOURCE="force"
fi
[ -n "$TZV" ] || TZV=$(default_tz_for "$CTRY")
[ "$SOURCE" = "cloudflare" ] && echo "ℹ️  时区使用国家默认(可手动改)"
LOCALE=$(locale_for "$CTRY")
echo "✓ 地区识别: 国家=$CTRY 时区=$TZV 来源=$SOURCE"
echo "✓ 地区格式: $LOCALE"

# ---- 3. 安装文件 ----
mkdir -p "$H/.local/bin" "$H/.claude-switcher" "$H/Library/Logs"
chmod 700 "$H/.claude-switcher"
[ ! -e "$H/.local/bin/claude-switch.sh" ] && NEW_CORE_INSTALLED=1
cp "$REPO/core/claude-switch.sh" "$H/.local/bin/"
cp "$REPO/core/stun-probe.py" "$H/.claude-switcher/"
chmod +x "$H/.local/bin/claude-switch.sh"
# 写入探测到的客户端/代理组名/地区目标。这些是环境值,写进 env.json 而不是
# 改写核心脚本——核心脚本必须与发布产物逐字节一致,否则 SHA256 校验和自动更新
# 都要为「安装时被改过」让步。
"$H/.local/bin/claude-switch.sh" _support env-set \
    "proxy_mode=$MODE" "proxy_group=$GRP" "country=$CTRY" \
    "timezone=$TZV" "locale=$LOCALE" >/dev/null 2>&1 || {
    echo "✗ 环境配置写入失败($H/.claude-switcher/env.json)"; exit 1; }

# 安装版本落盘。核心的报告/诊断靠 ~/.claude-switcher/version.txt 回答「装的是哪一版」,
# 以前只有 Windows 安装器写它,macOS 侧 app_version() 永远读不到,报告里 version 恒为 unknown。
# 这里记的是**安装包版本**;核心之后被 update 换过没有,看报告 config_fingerprint 里的核心 SHA-256。
printf '%s\n' "$APP_VERSION" > "$H/.claude-switcher/version.txt"
chmod 600 "$H/.claude-switcher/version.txt"

# 保镖必须认识用户实际的 fake-ip 网段(默认 198.18.0.0/16)。让核心按 env.json
# 与 Clash 订阅解析一次,写成 grep 用的前缀;解析失败退回默认,不能让保镖把
# 自定义网段的 TUN 判成离线。
FAKE_PREFIX=$("$H/.local/bin/claude-switch.sh" fake-prefix 2>/dev/null || true)
case "$FAKE_PREFIX" in
    *[!0-9.]*|'') FAKE_PREFIX="198.18." ;;
esac
case "$FAKE_PREFIX" in
    *.) ;;
    *) FAKE_PREFIX="198.18." ;;
esac
LOG_DIR="/var/log/claude-switcher"

# 保镖/时区看门狗脚本:物化到临时目录,由 sudo 段装入 root 所有的系统目录(用户态不可写,防提权)
STAGE=$(mktemp -d)
sed -e "s|__PROXY_MODE__|$MODE|g" -e "s|__FAKE_PREFIX__|$FAKE_PREFIX|g" \
    -e "s|__LOG_DIR__|$LOG_DIR|g" \
    "$REPO/daemons/claude-bodyguard.sh" > "$STAGE/claude-bodyguard.sh"
sed -e "s|__LOG_DIR__|$LOG_DIR|g" \
    "$REPO/daemons/tz-watchdog.sh" > "$STAGE/tz-watchdog.sh"
chmod +x "$STAGE/claude-bodyguard.sh" "$STAGE/tz-watchdog.sh"
# 清理旧版本装在用户目录下的守护脚本与 plist(用户可写=提权面)
rm -f "$H/.local/bin/claude-bodyguard.sh" "$H/.local/bin/tz-watchdog.sh" \
      "$H/.local/bin/claude-bodyguard.sh.bak" "$H/.local/bin/tz-watchdog.sh.bak" \
      "$H/.local/bin/local.claude-bodyguard.plist" "$H/.local/bin/local.tz-watchdog.plist"

# LaunchDaemon plist 由 sudo 段直接从安装包拷贝,不再落到用户可写目录;
# 自动更新仍是用户态 LaunchAgent。
sed "s|__HOME__|$H|g" "$REPO/daemons/local.claude-update.plist" > "$H/.local/bin/local.claude-update.plist"
echo "✓ 核心文件已安装"

# ---- 4. 安装 App 到桌面:一体化包复制随包成品,源码包才现场编译 ----
if [ "$FROM_APP" -eq 1 ]; then
    echo "✓ 正在使用已拖入 Applications 的 App,不再复制或编译界面"
else
APP_VERSION="${APP_VERSION:-0.0.0-dev}"
APP="$H/Desktop/Claude 环境检查器.app"
mkdir -p "$H/Desktop"
pkill -x ClaudeSwitcher 2>/dev/null
rm -rf "$APP"
if [ "$USE_PREBUILT" -eq 1 ]; then
    ditto "$PREBUILT_APP" "$APP" || {
        echo "✗ 随包 App 复制失败,请重新解压安装包"; read -n 1 -s -r -p "按任意键退出..."; exit 1; }
    codesign --force --deep -s - "$APP" >/dev/null 2>&1 || true
    APPVER=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist" 2>/dev/null || echo "未知版本")
    echo "✓ 已装入随包 App($APPVER),跳过编译"
else
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# 必须带 -target,否则新 SDK 编出的二进制在老系统被拒启动
if swiftc -O -parse-as-library -Xfrontend -disable-sandbox -target "$(uname -m)-apple-macos13.0" \
    "$REPO/app/main.swift" -o "$APP/Contents/MacOS/ClaudeSwitcher" \
    -framework SwiftUI -framework AppKit; then
    echo "✓ App 编译完成($APP_VERSION)"
else
    echo "✗ App 编译失败。若日志提示 SwiftUIMacros/插件缺失(macOS 26/27 常见),"
    echo "  请安装完整 Xcode 后执行: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    if [ "$FROM_APP" -eq 0 ]; then read -n 1 -s -r -p "按任意键退出..."; fi
    exit 1
fi
# 图标: assets/ 里有 PNG 源文件时现场生成 icns
PNG="$REPO/assets/icon-2048.png"
if [ -f "$PNG" ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for sz in 16 32 128 256 512; do
        sips -z "$sz" "$sz" "$PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null 2>&1
        sips -z $((sz*2)) $((sz*2)) "$PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null \
        && echo "✓ 图标已生成" || echo "⚠️  图标生成失败(不影响使用)"
fi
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
	<key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
	<key>CFBundleVersion</key><string>$APP_VERSION</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>LSUIElement</key><true/>
</dict>
</plist>
EOF
codesign --force --deep -s - "$APP" >/dev/null 2>&1 || true
fi
# Finder 的图标缓存按「路径 + inode」记。这里先 rm -rf 再重建同名 bundle,
# 缓存经常不失效 —— 用户看到的是空白图标,于是以为「图标没打进去」。
# touch 一下再向 LaunchServices 重新登记,让它丢掉旧记录。
touch "$APP" 2>/dev/null || true
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true
fi
echo "✓ App 已放到桌面"
fi

# ---- 5. 生成全局扩展脚本(仅 Clash Verge;保留已有 main 与无关配置) ----
if [ "$MODE" = "clash-verge" ]; then
    # 复用核心脚本里的 write_merge_rules(隐藏入口),保证与 fix() 行为一致
    if "$H/.local/bin/claude-switch.sh" write-merge-rules; then
        echo "✓ 全局 Script.js 已写入(含 UDP 端口策略;保留已有 main;待重启后验证内核加载)"
    else
        echo "⚠️  全局脚本未写入:请检查代理组、节点 UDP 支持和本机控制接口后运行 claude-switch.sh fix"
    fi
else
    echo "ℹ️  当前客户端为 $MODE,请自行在客户端中添加 DOMAIN-SUFFIX 置顶规则:"
    echo "    claude.ai / claude.com / anthropic.com / claudeusercontent.com"
    echo "    challenges.cloudflare.com / datadoghq.com / segment.io"
    echo "    stripe.com / stripe.network / stripecdn.com"
    echo "    intercom.io / intercomcdn.com / intercomassets.com"
fi

# ---- 6. 系统级配置(需要一次密码;时区/IPv6 已是目标值则跳过对应命令) ----
if [ -n "$DRYRUN" ]; then
    echo "[演练模式] 跳过系统级配置(守护进程/时区/IPv6)"
    rm -rf "$STAGE"
else
    # 动态值只走位置参数,不拼进 root shell 源码;时区在 root 侧再次校验。
    curt=$(readlink /etc/localtime 2>/dev/null)
    SET_TZ=0
    [ "$curt" != "/var/db/timezone/zoneinfo/$TZV" ] && SET_TZ=1
    # 逐条服务关 IPv6。只关 Wi-Fi 会漏掉 Ethernet / iPhone USB / 雷雳网桥,
    # 换一台以有线网络为主的机器,安装完检查项会直接红。
    V6_FILE=$(mktemp "${TMPDIR:-/tmp}/claude-v6-services.XXXXXX")
    ipv6_on_services > "$V6_FILE"
    echo ""
    echo "接下来需要输入一次开机密码,用于: 安装守护进程(系统目录) + 锁定时区($TZV) + 关闭IPv6"
    ROOT_OK=0
    if [ "$FROM_APP" -eq 1 ]; then
        printf -v ROOT_CMD '%q ' /bin/bash "$REPO/installer/bootstrap-root.sh" \
            "$STAGE" "$REPO" "$LOG_DIR" "$TZV" "$SET_TZ" "$V6_FILE"
        APPLE_CMD=${ROOT_CMD//\\/\\\\}
        APPLE_CMD=${APPLE_CMD//\"/\\\"}
        if /usr/bin/osascript -e "do shell script \"$APPLE_CMD\" with administrator privileges"; then
            ROOT_OK=1
        fi
    elif sudo /bin/bash "$REPO/installer/bootstrap-root.sh" \
        "$STAGE" "$REPO" "$LOG_DIR" "$TZV" "$SET_TZ" "$V6_FILE"; then
        ROOT_OK=1
    fi
    rm -rf "$STAGE"
    rm -f "$V6_FILE"
    if [ "$ROOT_OK" -eq 1 ]; then
        echo "✓ 系统级配置完成"
    else
        echo "✗ 系统级配置被取消或失败,守护进程尚未完整安装"
        [ "$FROM_APP" -eq 1 ] && exit 1
    fi

    # 自动更新:用户态 LaunchAgent(每12小时),不走 root,降低供应链风险
    mkdir -p "$H/Library/LaunchAgents"
    cp "$H/.local/bin/local.claude-update.plist" "$H/Library/LaunchAgents/local.claude-update.plist"
    launchctl bootout "gui/$(id -u)/local.claude-update" 2>/dev/null
    if launchctl bootstrap "gui/$(id -u)" "$H/Library/LaunchAgents/local.claude-update.plist" 2>/dev/null; then
        echo "✓ 自动更新服务已注册(每12小时检查一次)"
    else
        echo "⚠️  自动更新服务注册失败,可手动保底: claude-switch.sh update"
    fi
fi

# ---- 7. 重启 Clash 使规则生效(仅 Clash Verge) ----
# 不要再自己写 osascript quit + sleep 2:该 Tauri 应用对 AppleScript quit 不生效,
# 内核会继续用旧规则。restart-clash 会等进程真的退出、必要时 SIGTERM,并轮询
# 内核 /rules 确认置顶规则已加载。
if [ -z "$DRYRUN" ] && [ "$MODE" = "clash-verge" ]; then
    "$H/.local/bin/claude-switch.sh" restart-clash || \
        echo "⚠️  客户端重启后置顶规则未验证通过,请稍后运行 claude-switch.sh fix"
fi

# ---- 8. 自检 ----
echo ""
echo "=================================="
echo "  自检结果 (checkdetail)"
echo "=================================="
"$H/.local/bin/claude-switch.sh" checkdetail 2>&1 || true

echo ""
echo "=================================="
NEW_CORE_INSTALLED=0
if [ "$FROM_APP" -eq 1 ]; then
    echo "  ✅ 系统组件安装完成,返回 App 继续检查"
else
    echo "  ✅ 安装完成!"
    echo "  使用: 双击桌面「Claude 环境检查器」"
    echo "  首次使用: 打开后选账号A(自动收编当前登录)"
    echo "  换了其他国家节点后: 运行 claude-switch.sh set-region 一键重新适配"
    echo "  自动更新已启用(每12小时检查一次),也可手动: claude-switch.sh update"
fi
echo "=================================="
if [ "$FROM_APP" -eq 0 ]; then read -n 1 -s -r -p "按任意键关闭窗口..."; fi
