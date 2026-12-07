<div align="center">

# ClaudeSwitcher

**A fail-closed account environment manager — stop real-IP leaks before Claude ever launches**

[中文](README.md) · [GitHub](https://github.com/huanfine/claude-switcher) · [Troubleshooting (中文)](docs/troubleshooting.md)

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-macOS%2013%2B-blue.svg)]()
[![Windows](https://img.shields.io/badge/Windows-Beta-lightgrey.svg)](windows/)
[![Linux](https://img.shields.io/badge/Linux-Beta-lightgrey.svg)](linux/)

<img src="assets/icon-256.png" width="128" alt="ClaudeSwitcher">

</div>

---

## What it is

Sixteen environment checks run before Claude starts. If a blocking check fails, the app is never launched. Once you are cleared, a runtime watchdog watches the egress and stops Claude the moment it changes. Accounts switch by whole-directory snapshot (eight independent profiles, A–H) instead of repeated sign-ins.

The desktop window is titled **Claude 环境检查器**; `ClaudeSwitcher` stays the repository, CLI script, and build-artifact name. The CLI entry point is `~/.local/bin/claude-switch.sh`. The UI is a single-file SwiftUI app — no Xcode project, no third-party dependencies.

![Screenshot](docs/screenshot.png)

Light and dark variants: [docs/images/](docs/images/).

### What it guards, and what it does not

| | |
|---|---|
| **Blocks launch when** | the proxy is down, TUN is not capturing traffic, the egress country is wrong, the egress drifted, timezone or locale contradicts the IP, IPv6 bypasses the tunnel, DNS or WebRTC leaks, the bodyguard is offline, pinned rules are not loaded, or Claude is unreachable |
| **Keeps guarding after launch** | egress compared every 10s, full audit every 60s; Claude is stopped after two consecutive anomalies |
| **Does not judge** | the quality of your line, an account's history, or Anthropic's server-side decisions. Checks only change this machine's configuration |
| **Does not guarantee** | "16 green" proves traffic went through the proxy at that moment — **not** that a dead proxy will not fall back to a direct connection. Only a `drill` proves that, and the result is recorded in the report's `fail_closed` field |

### The 16 checks

The eight items marked `*` can be disabled in Settings (see [reduced protection](#reduced-protection-not-recommended)); the other eight cannot.

| # | Check | Passes when | If it fails |
|---|---|---|---|
| 01 | Proxy core | the proxy process is alive and its config parses | start the proxy client |
| 02 | TUN interface | a TUN device exists and the default route is captured | enable TUN / service mode in the client |
| 03 | Egress IP | egress country equals the target country | switch nodes, or run `set-region` after changing region |
| 04 | IP stability `*` | the current egress equals this instance's baseline | if the change is permanent, `ip-baseline accept` |
| 05 | Timezone | system timezone equals the target and the root watchdog target agrees | `fix` aligns both in one step |
| 06 | Locale | system language / region matches the target region | `fix` |
| 07 | IPv6 | every active network service has v6 off | `fix` (all services, not just Wi-Fi) |
| 08 | DNS tunnel | the client's Fake-IP range is hit and the upstream resolver sits in the target region | review the client's fake-ip / DNS config |
| 09 | WebRTC `*` | STUN cross-probing finds no real address | `fix` switches to `reject`, or use a UDP-capable node |
| 10 | Bodyguard daemon | the root LaunchDaemon is alive | `fix`; still red — rerun the installer |
| 11 | Pinned rules | the first entry in the running kernel's `/rules` is this project's rule | `fix` (restarts the client once if needed) |
| 12 | Client language `*` | the client UI language matches the target region | change the client language |
| 13 | ASN type `*` | the network type is residential or acceptable | change the line |
| 14 | IP purity `*` | an explainable score and verdict from six sources plus PTR | soft signal, never blocks launch; only a "datacenter" verdict advises switching |
| 15 | Ecosystem reachability `*` | claude.ai / api.anthropic.com are reachable | fix the network, or switch nodes |
| 16 | DNS leak `*` | upstream architecture is clean and encrypted resolution works | `fix` (rewrites the DNS block in Merge.yaml) |

### The five verdicts

| Verdict | Meaning | Blocks launch | Counts as a pass |
|---|---|---|---|
| `ok` | measured and compliant | no | yes |
| `warn` | advisory, does not block | no | **neither a pass nor a failure** |
| `skip` | the user disabled this check | no | **never** |
| `fail` | measured and failing | **yes** | no |
| `config` | the environment layer is not configured (no proxy group / target country / timezone target), so nothing can be judged | **yes** | no |

`config` counts toward blockers exactly like `fail`: "not configured" is not "fine". `verdict` reports `incomplete` rather than a pass when every item was disabled.

### Reduced protection (not recommended)

Eight checks can be disabled: **04 IP stability / 08 DNS tunnel / 09 WebRTC / 12 client language / 13 ASN type / 14 IP purity / 15 ecosystem reachability / 16 DNS leak**.

What changes when you disable any of them:

- an orange "protection reduced" banner stays pinned to the main window and cannot be dismissed;
- `check` appends `|防护降级:04,08,…` to its OK line, so a partial-protection machine is visible at a glance;
- disabled items report as `skip`, and `verdict` never counts them as passes.

### Stricter baseline

Promotes ecosystem reachability to a hard gate: with it on, an unreachable claude.ai / api.anthropic.com blocks launch **even if "downgrade failures to warnings" is checked**. Off by default — a network blip should not lock you out, at the cost of having to judge an edge case yourself.

### Egress baseline

**IP stability asks one question: is the egress in use the fixed egress of this instance?** It does not count how many IPs appeared in the window. Being cut off while travelling and later returning to the original fixed IP is normal usage and leaves no warning.

The first run records the current egress as the baseline; afterwards it is graded by egress type (an instance should not change egress within a week). When a change is permanent:

```bash
~/.local/bin/claude-switch.sh ip-baseline show     # current baseline and days pinned
~/.local/bin/claude-switch.sh ip-baseline accept   # adopt the current egress
```

> The kill-switch is a **process-level emergency stop**, not a firewall-level fail-closed guarantee: a known window exists between tunnel loss and process termination. Full boundary: [SECURITY.md](SECURITY.md).

## Disclaimer

This project manages local environments and login state for multiple Claude accounts in supported regions, for users who are there because of travel, relocation, or similar reasons. Follow Anthropic's Terms of Service. Reselling, sharing, or bulk-registering accounts, or circumventing regional restrictions, is prohibited. Local checks only change this machine's configuration; they do not alter server-side records and are not a guarantee that an account will not be restricted.

## Features

- **Four-dimension weighted score** — identity / isolation / consistency / guard, used for diagnosis and ranking. The home screen **does not show this score**: the ring reads "16/16" (passed / total), its thickness is only a border, and its color answers only "can I launch?". A low score does not mean you cannot start: low IP purity drags it down while remaining a soft signal.
- **One environment per slot** — switching A–H also swaps Claude Code's `~/.claude/` and `~/.claude.json`, so the desktop app and the CLI never share a session. Snapshots use APFS copy-on-write cloning, so unchanged data is not duplicated. A `CLI` badge on a slot card means that slot stores terminal state too; switching is refused while `claude` runs in a terminal.
- **Per-slot egress pinning** — declare one fixed exit for a slot; switching there applies the node before switching accounts. Unbound slots use the best node from the current scan, and the pin outranks the scan.
- **Runtime watchdogs** — the egress is sampled every 10s and the full audit runs every 60s; two consecutive anomalies stop Claude, write `incidents.log`, and surface via banner, menu bar, and notification. A separate drift watchdog records the timezone and proxy settings and rolls back silent changes made by other software.

### How the IP purity score is computed

The score and the verdict are two different rulers and must be read separately:

- **The starting score comes from the type.** A clean exit with positive residential evidence scores 100; residential dial-up is its own tier at 75; datacenter is lower. Type is judged **only on structural evidence** (datacenter flags / proxy signatures / Tor / PTR / carrier name) and **never by the reputation score** — otherwise a one-point `risk_score` wobble would flip the label, the number, and the advice together.
- **Risk and abuse deduct on a continuous scale**, with no tier jumps: one reputation point per five risk points (capped at 12 once risk passes 60), five points for one abuse record, fourteen above 45 records.
- **Residential needs positive evidence**: `asn.type=isp` from the ipinfo widget, a residential whitelist hit, or a broadband PTR hostname. With none of the three the result reads "unrated (type evidence missing)" and **carries no number at all** — a guessed score is worse than none — while the verdict stays advisory.
- **"Not checked" must not impersonate "checked and clean" — and must not overrule a verified pass either**: when `risk_score` is missing, only one risk source answers, or a round is degraded, **an exit that already has a complete verified conclusion keeps its score, type, carrier and verdict**, with a trailing note `本次取证不全 (only one risk source reachable)`; the verified cache row is left untouched. **Only an exit that has never been verified** is capped at **85** with at most an advisory verdict. If the type genuinely changed (residential → datacenter) nothing is carried over — the new conclusion stands. Degraded results never trigger background re-queries; **Recheck** re-fetches immediately.
- **A failed source never blames your line**: ipinfo's `/json` and `widget/demo` share one keyless quota, and a shared exit exhausts it fast (the limit is per caller — querying `8.8.8.8` and `1.1.1.1` from the same exit both 429). When the type evidence genuinely cannot be fetched, the label reads "unrated (ipinfo rate-limited)" with a "type source rate-limited" flag and will **not** advise switching nodes — at that point there is no evidence against your exit at all.
- **Scamalytics is display-only**: when the page declares it has no visibility into this IP's traffic, the number is the carrier pool's prior risk. It is shown with that qualifier and never affects the score or the verdict.

Score and "can this open Claude" diverge on purpose: a 65-point proxy/VPN node is excluded by the hard gate while a 49-point datacenter node may still work. `node-scan` writes the exclusion reason for every candidate.

### Node governance

A read-only scan ranks the candidates behind the current selector by purity. It never switches nodes, touches the daemons, or writes `iphistory`.

"Apply best node" appears only when the gate allows it; pressing it re-checks the gate in real time, verifies the egress country afterwards, and rolls back automatically if any step fails. When the controlling chain is auto-routed (`Fallback` / `URLTest`, e.g. a `Selector → Fallback` holding two fixed IPs), the scan neither errors nor skips — it reports "no manually comparable candidates, keep the current state", because switching there just swaps the exit IP.

### Update channels

Two independent channels; a failure on one is never masked by success on the other:

| Channel | Tracks | Verified against | On failure |
|---|---|---|---|
| Core script | repo `main` | root `SHA256SUMS` | old core is kept, the app is not replaced |
| App | the app-only package of the GitHub `latest` release | the release's `SHA256SUMS-release.txt` | app rolls back, the core does not |

**The post-update self-check is a regression comparison**: a baseline is captured with the old core first, and only items that used to be `ok` and now `fail` trigger a rollback. Problems the environment already had (or ones only the new core can detect) do not block the update but are reported honestly; the rollback reason is written to `~/.claude-switcher/update-rollback.txt`.

## Install

### Requirements

| Item | Requirement |
|---|---|
| System | macOS 13+, Apple Silicon or Intel (universal binary) |
| Proxy | Clash Verge / FlClash / Shadowrocket / sing-box / ClashX / Surge, with working TUN |
| Runtime | `python3` (via `xcode-select --install`) and the Claude desktop app |
| Egress | the current egress country must not be CN — the installer locks country / timezone / locale from the egress IP |

### Option 1: drag the app into Applications (recommended)

Download `*-macos-universal-full.dmg` from the [latest release](https://github.com/huanfine/claude-switcher/releases/latest), open the disk image, drag **Claude 环境检查器.app** into **Applications**, then open it once.

What happens, in order:

1. the app verifies the SHA256 of its embedded components (core script, STUN probe, daemons, installer);
2. it runs `installer/install.command --from-app`, which asks for administrator authorization once;
3. the environment audit resumes automatically — no terminal step.

If the DMG will not open, download the matching `*-macos-universal-full.zip` and drag the app out the same way. **No command to double-click, no hidden directory to unpack, no separate installer-kit, no Xcode.**

> The app is ad-hoc signed and not notarized. If Gatekeeper blocks the first launch, right-click → Open → confirm. If the installer cannot identify a Clash Verge `select` group, or finds several, it will not guess — it exits with a clear message; use `INSTALL.command` from the root of `*-installer-kit.zip` instead.

**Do not download from the old upstream `YOURSJEYO/claude-switcher` releases.** That core script does not know `node-scan` / `slot-node`; node scan fails with "script execution failed (exit code 2)".

### What the installer writes

| Location | Contents | Owner |
|---|---|---|
| `~/.local/bin/claude-switch.sh` | the core script — the source of every verdict | user |
| `~/.claude-switcher/` | STUN probe, `env.json`, `checks.json`, caches and logs | user |
| `/Library/Application Support/claude-switcher/` | bodyguard and timezone watchdog scripts, timezone target file | **root:wheel**, not writable by the user (anti-escalation) |
| `/Library/LaunchDaemons/local.claude-bodyguard.plist`<br>`/Library/LaunchDaemons/local.tz-watchdog.plist` | two root daemons | root |
| `~/Library/LaunchAgents/local.claude-update.plist` | user-level auto-update, every 12 hours | user |

Administrator authorization covers only the system directories. **A core-only sync** (when the app notices a different core version) needs no password and deletes no account slots, snapshots, `env.json`, or proxy configuration.

### Which package to use

| File | Use it when |
| --- | --- |
| `*-macos-universal-full.dmg` / `.zip` | Recommended. App plus every embedded component; drag to install |
| `*-app-only.dmg` / `.zip` | Self-contained app for updating the UI of an existing install; the core syncs from the bundle |
| `*-installer-kit.zip` | Building from source (needs Xcode), or picking one specific proxy group among several |
| `scripts/upgrade-core.sh` | Old machine, core-only upgrade, no account data touched |
| `*-windows.zip` / `*-linux.tar.gz` | Windows / Linux Beta |

> `*-installer-kit.zip` still contains Chinese-named files such as `installer/安装.command` that may appear garbled after extraction. The kit only uses `INSTALL.command` at its root — ignore the garbled ones.

### Upgrading an existing install

1. Download `*-macos-universal-full.dmg` from the [latest release](https://github.com/huanfine/claude-switcher/releases/latest);
2. drag the new app into Applications over the old one, **fully quit** the old menu-bar app, then reopen;
3. verify version and hashes:

```bash
plutil -extract CFBundleShortVersionString raw "/Applications/Claude 环境检查器.app/Contents/Info.plist"
shasum -a 256 "$HOME/.local/bin/claude-switch.sh"
curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/SHA256SUMS | grep 'core/claude-switch.sh'
```

**Never copy a hash out of the docs** — the core script changes with every fix. Run **Repair** once after upgrading so the pinned rules realign with the new core.

Releases that change only the core can use `scripts/upgrade-core.sh`; releases that change both the app and the core are best installed by dragging the new app in.

### Check and update inside the app

After startup the app checks both channels and opens the Version Update panel when either has a new version: one row per channel, each with an "update available / up to date / check failed" badge and version, with the raw output folded under "Technical details".

**Update now** updates the core first, then downloads, verifies, and atomically replaces the app; the primary button then becomes **Relaunch app**. Quitting is blocked during an update, and checks, repairs, and account switches are paused. The app is never force-killed — **the new UI appears only after a restart**.

**Background app updates** in Settings controls only the 12-hour install channel; with it off, the startup prompt and manual updates still work. `touch ~/.claude-switcher/update-hold` pauses only the background channel too.

To check without writing runtime artifacts:

```bash
~/.local/bin/claude-switch.sh update-check
```

| Field | Values |
|---|---|
| `CORE_UPDATE` / `APP_UPDATE` | `current` / `available` / `error` (`skipped` when an app does not support it) |
| `CORE_REMOTE_DATE` | remote core version date |
| `APP_LOCAL` / `APP_REMOTE` | local and remote app versions |
| `UPDATE_AVAILABLE` | `1` when at least one channel has a new version |

A failure on either channel makes the command exit non-zero while the other channel's result is preserved.

### From source

```bash
git clone https://github.com/huanfine/claude-switcher.git
cd claude-switcher
# Double-click installer/安装.command — it detects the proxy client, group, and region target
```

The installer compiles the UI app locally and installs the core script plus the bodyguard and timezone watchdogs. Builds are ad-hoc signed and not notarized: right-click to open, or allow them in System Settings → Privacy & Security. Manual packaging lives in `scripts/package-macos.sh`; pushing a `v*` tag triggers `.github/workflows/release.yml`, which builds and publishes every platform package.

Windows / Linux Beta: [windows/README.md](windows/README.md) · [linux/README.md](linux/README.md). The browser-side check page lives in `docs/` and is served at [huanfine.github.io/claude-switcher](https://huanfine.github.io/claude-switcher/); preview instructions are in [docs/WEB-README.md](docs/WEB-README.md).

### Supported proxy clients

| Client | Rule pinning | Notes |
|---|---|---|
| Clash Verge | written and verified, rolled back on failure | default choice; `fix` restarts the client once so rules take effect |
| FlClash | written and verified | same behaviour, different config path |
| Shadowrocket | you add DOMAIN-SUFFIX rules yourself | exists as a VPN configuration, visible in `scutil --nc list` |
| sing-box / ClashX / Surge | their own rules are left alone | the tool only checks, it does not rewrite them |

Switch clients from the dropdown, or with `set-client <mode>` (`clash-verge|flclash|shadowrocket|sing-box|clashx|surge|auto`); the environment is re-audited afterwards.

## Usage

### First run

1. Open the app and let the 16 checks finish;
2. use **Repair** on the red ones — it only fixes what a script can fix (timezone, locale, IPv6, DNS architecture, pinned rules, WebRTC policy);
3. egress IP, ASN type, IP purity, and ecosystem reachability depend on your line and subscription; the button will not turn them green — change nodes;
4. log into slots B/C/D once each; afterwards A–H switch freely.

### Daily use

- **Switch accounts**: click a slot card, or `switch A|B|C|D`. The desktop app and the `claude` CLI keep separate state and are swapped together.
- **Change region**: after changing country nodes, run `set-region` to re-lock country / timezone / locale.
- **Pin an egress**: run `node-scan` once, click the link icon on the slot card and pick a candidate, or use `slot-node`. Clear the pin to go back to "decide from each scan".
- **Inspect history**: `~/.claude-switcher/` holds `last-report.json` (latest structured report), `iphistory-*.log` (egress history), `incidents.log` (runtime interceptions), and `update.log` (auto-update).

### Common workflows

**First install on a new machine**

1. Confirm the proxy is connected to a node in the target country — `curl -s https://www.cloudflare.com/cdn-cgi/trace | grep loc=` must not return `CN`;
2. drag the DMG in, enter the administrator password once, and let the 16 checks finish;
3. use **Repair** on the red items; whatever stays red is usually your line (egress IP / ASN / purity / reachability can only be fixed by switching nodes);
4. open the app once more from Applications to confirm the menu-bar icon is there;
5. log into slots A / B; for slots that also need terminal isolation, sign in to `claude` once from that slot.

**Moving to another country**

1. switch to a node in the target country;
2. run `~/.local/bin/claude-switch.sh set-region` — it re-locks country / timezone / locale and moves the root watchdog's timezone target with them;
3. run `check` to confirm the egress country, timezone, and locale all followed;
4. only when the egress really is permanently the new fixed IP, run `ip-baseline accept`.

**Moving an account to another machine**

```bash
# old machine: export (password read from stdin, never in shell history)
~/.local/bin/claude-switch.sh snapshot-export B ~/Desktop/B.dmg
# new machine: import (the target slot must be empty, otherwise it refuses)
~/.local/bin/claude-switch.sh snapshot-import ~/Desktop/B.dmg B
```

The snapshot carries the whole login state, device fingerprint and credentials included. **The new machine still runs its own 16 checks** — the environment does not travel with the snapshot.

**Core-only upgrade, UI untouched**

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/scripts/upgrade-core.sh)
~/.local/bin/claude-switch.sh fix
shasum -a 256 ~/.local/bin/claude-switch.sh   # compare with the repo's SHA256SUMS
```

**Suspecting the line**

1. `node-scan` is read-only: it ranks candidates and states the exclusion reason for each (no switching, no touching the daemons);
2. to switch, click "Apply best node" or run `node-apply <node>` — the entry point is absent when the gate forbids it;
3. to pin one line: `slot-node set B <node>`, and switching to B applies the node before switching accounts.

### Command reference

All paths are relative to `~/.local/bin/claude-switch.sh`. Run `help` for full arguments and verdict meanings.

**Checks and reports**

| Command | What it does |
|---|---|
| `check` | silent full check, one line of output |
| `checkdetail` | per-item detail for all 16 |
| `checkdetail --json` | versioned report `claude-switcher-report/2`, also written to `last-report.json` |
| `report [report]` | converts an existing text report to the same shape, no re-probe |
| `verdict [report]` | read-only review: `established` / `violated` / `incomplete` |
| `evidence <file>` | writes the result as JSON (0600, never overwritten) |
| `drill [--auto\|--manual]` | fail-closed drill: proves a dead proxy does not fall back to direct |
| `lease` / `lease-check` | issue / validate the 120-second launch lease |

**Repair and switching**

| Command | What it does |
|---|---|
| `fix` | one-click repair; restarts the proxy client once after writing rules |
| `switch A\|B\|C\|D` | switch slot (refused while `claude` runs in a terminal) |
| `status` | current slot and environment state |
| `set-region` | re-lock country / timezone / locale after changing nodes |
| `set-client <mode>` / `get-client` | change / show the proxy client |
| `set-webrtc-policy <proxy\|reject>` | WebRTC UDP policy |

**Nodes and egress**

| Command | What it does |
|---|---|
| `node-scan` | read-only ranking of candidate nodes by purity |
| `node-apply [node]` | apply the best node when the gate allows, roll back if it fails |
| `slot-node list / get / set / clear` | manage slot-to-egress pins |
| `ip-baseline show / accept` | show / reset this instance's fixed egress |

**Maintenance**

| Command | What it does |
|---|---|
| `watch [interval] [full-cycle]` | runtime watchdog (default 10s / 60s) |
| `fingerprint` | device fingerprint report (font region, GPU, VM) |
| `cli-info` | read-only Claude Code CLI check (version / install method / conflicts) |
| `diagnose-proxy --proxy URL` | standalone proxy transport diagnosis |
| `open-safe <url>` | one-shot isolated browser; profile destroyed on close |
| `snapshot-export <slot> <file>` / `snapshot-import <file> <slot>` | account snapshot export / import |
| `export-diagnostics <file>` | redacted diagnostic bundle |
| `get-check-config` / `set-check-config <json>` | read / modify check toggles |
| `announcements check` / `announcements read` | announcements |
| `update-check` | read-only check of both update channels |
| `update [--check\|--auto]` / `update-app [--check]` | update the core / the app |

### Configuration files

| File | Purpose | Keys |
|---|---|---|
| `~/.claude-switcher/env.json` | environment layer; written by the installer via `env-set`, read-only at runtime | `proxy_mode` / `proxy_group` / `country` / `timezone` / `locale` / `clash_dir` / `fake_ip_range` |
| `~/.claude-switcher/checks.json` | check toggles | `disabled` / `strict` / `allowOptionalFailures` / `logging` / `app_auto_update` |
| `/Library/Application Support/claude-switcher/tz-target` | timezone target for the root watchdog | published atomically by `fix` / `set-region` (root:wheel 644) |

Two rules: **never bake environment values into code** (change `env.json` with `env-set`, do not `sed` the script); and a **corrupt `env.json` makes the core fail on purpose**, because a wrong environment value writes rules into the wrong proxy group — rebuild it with `env-set`.

### Reports, leases, and evidence

`checkdetail --json` emits `claude-switcher-report/2` after a full round and writes `~/.claude-switcher/last-report.json`; `report [report]` converts an existing text report to the same shape without re-probing. A report carries 16 stable IDs, criticality, per-item evidence and advice, the config fingerprint, and the core script hash, and is valid for 30 minutes.

- **Launch authorization uses a lease** — `lease` issues a 120-second lease bound to the report ID, config fingerprint, and core script. `switch` validates it before launching Claude and revokes it immediately after. Any change to the environment, check toggles, node, slot, or account revokes it.
- **`probes` is an optional extension** and does not participate in `config_fingerprint`; reports without it still parse. `probes.proxy` records proxy-path connectivity (`status` / `http_code` / `latency_ms`); `probes.direct` is always `unknown` while TUN is up (`reason=not_measured_while_tun_up`) rather than a misleading 0; `probes.drill` records the last drill's `tcp` / `dns` / `webrtc` counts, `null` when a probe is unavailable.
- **`fail_closed` is always present** and answers a different question: has it been *proven* that a dead proxy does not fall back to a direct connection? Values: `unverified` / `violated` / `established` (evidence within 7 days) / `stale`. It is advisory — it never blocks launch and never enters blockers — but it is appended to the `check` OK line and pinned to the main window. Reports missing the field are treated as `unverified`, never as a pass.

### Snapshots

Slot snapshots prefer an encrypted DMG (AES-256) with the password read from stdin, so it never lands in shell history; when the disk-image service is unavailable the export falls back to an equally password-protected archive, and `snapshot-import` reads both. **Import refuses a non-empty target slot**, so an existing login state is never overwritten by accident.

## Platform capability matrix

All three platforms share the report format and check IDs, but **protection depth differs**:

| Capability | macOS | Windows (Beta) | Linux (experimental) |
|---|---|---|---|
| Per-item checks | 16 | 14 (no IP purity / best-node) | 14 (same) |
| Report v2 / offline conversion | ✓ | ✓ | ✓ |
| One-click repair / A–H switching | ✓ | ✓ | ✓ |
| Bodyguard (stop Claude when the proxy dies) | ✓ root LaunchDaemon | ✓ scheduled task | ✓ |
| Launch lease (120s one-shot authorization) | ✓ | ✗ | ✗ |
| Runtime egress watchdog | ✓ | ✗ | ✗ |
| Drill `drill` (prove no direct fallback) | ✓ | ✗ | ✗ |
| Offline verdict / `evidence` | ✓ | ✗ | ✗ |
| Node scan / apply / slot pinning | ✓ | ✗ | ✗ |
| WebRTC policy switching | ✓ | ✗ | ✗ |
| Check toggles (reduced protection) | ✓ | ✓ | ✗ |
| Encrypted snapshot export / import | ✓ | ✓ (format not compatible with macOS) | ✗ |
| Auto-update (SHA256 verified) | ✓ | ✓ | ✗ |
| UI | SwiftUI menu-bar app | WPF | Terminal menu |

The missing rows are current boundaries, not a roadmap: **without `drill` there is no proof of fail-closed, and without `watch` coverage stops at "the proxy process died" — not "the egress quietly changed"**. "All green" means less on Windows and Linux; do not use them with the same expectations.

## Troubleshooting

The full handbook is **[docs/troubleshooting.md](docs/troubleshooting.md)** (currently Chinese only). It is organized by symptom:

| Symptom | Section |
|---|---|
| Node scan fails with "exit code 2" after install | [§1 Old core after install](docs/troubleshooting.md#1-装完却是旧核心) |
| Pinned-rules check stays red after a core upgrade | [§2 Rules never repinned](docs/troubleshooting.md#2-升级核心后规则置顶一直红) |
| No menu-bar icon, or a blank app icon | [§3 Menu-bar icon missing](docs/troubleshooting.md#3-菜单栏看不到图标) |
| WebRTC and pinned rules fail together | [§4 Node without UDP](docs/troubleshooting.md#4-节点不支持-udp) |
| The score changed, or the fraud score is no longer 0 | [§5 Egress IP score looks wrong](docs/troubleshooting.md#5-出口-ip-评分看起来不对) |
| Repair reports ✗ but a fresh check is green | [§6 Repair fails, check passes](docs/troubleshooting.md#6-一键修复报错但单独检查是绿的) |
| Repair appears to change nothing | [§7 Repair changed nothing](docs/troubleshooting.md#7-点了一键修复却看着什么都没修) |
| "Rules up to date" and "rule not pinned" together | [§8 Rules current but not pinned](docs/troubleshooting.md#8-规则已是最新但规则没置顶) |
| Update check fails, or the UI is still old after updating | [§9 Update failures](docs/troubleshooting.md#9-检查更新或更新失败) |

Architecture discipline and acceptance criteria: [AGENTS.md](AGENTS.md). Layering, contracts, and known gaps: [ARCHITECTURE.md](ARCHITECTURE.md). Behaviour changes, newest first: [CHANGELOG.md](CHANGELOG.md).

## Origin and license

Based on [YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher) (MIT License); the original copyright and license notice is preserved in [LICENSE](LICENSE). The UI rework, additional checks, node scan, and documentation have been maintained by huanfine since November 2026.

MIT © Claude Switcher Contributors
