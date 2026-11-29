#!/bin/bash
set -euo pipefail

stage=$1
repo=$2
log_dir=$3
tz=$4
set_tz=$5
v6_file=$6
appdir="/Library/Application Support/claude-switcher"
daemondir="/Library/LaunchDaemons"

[ -d "$stage" ] && [ ! -L "$stage" ] || { echo "安装暂存目录无效" >&2; exit 1; }
[ -f "$v6_file" ] && [ ! -L "$v6_file" ] || { echo "IPv6 服务清单无效" >&2; exit 1; }
[[ "$tz" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)+$ ]] && \
    [ -f "/usr/share/zoneinfo/$tz" ] || { echo "目标时区无效" >&2; exit 1; }
[ ! -L "$appdir" ] && [ ! -L "$log_dir" ] || { echo "安装目录不得是符号链接" >&2; exit 1; }

install -d -o root -g wheel -m 755 "$appdir" "$log_dir"
touch "$log_dir/claude-bodyguard.log" "$log_dir/tz-watchdog.log"
chown root:wheel "$log_dir/claude-bodyguard.log" "$log_dir/tz-watchdog.log"
chmod 644 "$log_dir/claude-bodyguard.log" "$log_dir/tz-watchdog.log"
install -o root -g wheel -m 755 "$stage/claude-bodyguard.sh" "$stage/tz-watchdog.sh" "$appdir/"

target_tmp=$(mktemp "$appdir/.tz-target.XXXXXX")
trap 'rm -f "$target_tmp"' EXIT
printf '%s\n' "$tz" > "$target_tmp"
chown root:wheel "$target_tmp"
chmod 644 "$target_tmp"
mv -f "$target_tmp" "$appdir/tz-target"
trap - EXIT

install -o root -g wheel -m 644 \
    "$repo/daemons/local.claude-bodyguard.plist" \
    "$repo/daemons/local.tz-watchdog.plist" "$daemondir/"
launchctl bootout system/local.claude-bodyguard 2>/dev/null || true
launchctl bootstrap system "$daemondir/local.claude-bodyguard.plist"
launchctl bootout system/local.tz-watchdog 2>/dev/null || true
launchctl bootstrap system "$daemondir/local.tz-watchdog.plist"
launchctl bootout system/local.claude-update 2>/dev/null || true
rm -f "$daemondir/local.claude-update.plist"

if [ "$set_tz" = 1 ]; then
    /usr/sbin/systemsetup -settimezone "$tz"
fi
while IFS= read -r svc; do
    if [ -n "$svc" ]; then
        /usr/sbin/networksetup -setv6off "$svc"
    fi
done < "$v6_file"
dscacheutil -flushcache
killall -HUP mDNSResponder 2>/dev/null || true
