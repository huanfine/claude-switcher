<div align="center">

# ClaudeSwitcher

**Claude 环境检查器 — a fail-closed local environment manager for multiple Claude accounts**

[中文](README.md) · [GitHub](https://github.com/huanfine/claude-switcher) · [Issues](https://github.com/huanfine/claude-switcher/issues)

> Based on [YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher) (MIT) — see [Origin and License](#origin-and-license).

<img src="assets/icon-256.png" width="120" alt="Claude 环境检查器">

</div>

---

## What it is

ClaudeSwitcher keeps several Claude accounts on one Mac without letting their
local state mix. Each account has its own device fingerprint, sign-in
credentials, and application data; switching swaps those directories atomically
instead of signing out and back in.

Before Claude starts, the app runs a **16-point audit** of the machine's network
and regional environment. If a blocking check fails, the app is not launched. A
resident bodyguard stops the protected application when the tunnel drops, and a
runtime watchdog compares the live egress against the baseline captured at
launch time.

The desktop window is titled **Claude 环境检查器**. `ClaudeSwitcher` remains the
repository, command-line script, and build artifact name.

## Features

- **16-point preflight audit** — proxy core, TUN interface, exit country, IP
  stability, time zone, locale, IPv6, DNS tunnel, WebRTC candidates, bodyguard
  status, pinned routing, client language, ASN type, IP purity score, Claude
  reachability, and DNS leak detection (upstream resolver architecture audit). Results are `ok` / `fail` /
  `config` / `warn` / `skip`; both `fail` and `config` block launch, and `skip`
  never counts as a pass.
- **Snapshot switching (A–H)** — archives and restores whole account
  directories; APFS copy-on-write cloning avoids duplicating unchanged data.
  A slot also carries the Claude Code CLI state (`~/.claude/` and
  `~/.claude.json`), so the terminal and the desktop app never share a session.
  Switching is refused while `claude` is running in a terminal.
- **Per-slot exit node binding** — declare one fixed exit for each slot; switching
  to that slot applies the bound node before switching accounts. Unbound slots
  use the best node from the current scan. Binding takes priority over the scan.
- **Fail-closed bodyguard** — checks the proxy kernel and virtual interface
  every ten seconds and terminates protected processes when the tunnel is lost.
- **Runtime egress watchdog** — samples the exit every 10s, runs a full audit
  every 60s, and stops Claude if the egress changes or the audit fails twice.
- **Drift watchdog** — records a baseline for time zone and proxy settings and
  rolls back silent changes made by other software.
- **Multiple proxy clients** — Clash Verge, FlClash, Shadowrocket, sing-box,
  ClashX, Surge, and an automatic mode. Clash Verge and FlClash repairs install
  and verify routing rules with rollback; other clients keep their own rules.
- **Region adaptation** — captures the exit country, time zone, and locale at
  install time and re-locks all three after moving to a different node.
- **Pinned routing** — places Claude domains and supporting services above
  third-party rule sets, with a CIDR fallback that does not depend on a client
  database.
- **WebRTC leak probe** — a standard-library STUN client that compares global
  and local vantage points to distinguish a proxied path from a direct one.
- **IP purity score** — an explainable 0–100 score from six parallel data
  sources plus local PTR, with degraded verdicts when sources are unreachable.
  Reputation penalties are continuous (about one point per five risk points,
  no tier jumps) and never influence the node *type* — type comes only from
  structural evidence, so a one-point reputation wobble cannot relabel a line.
  **Residential needs positive evidence** (ipinfo widget `asn.type=isp`, the
  residential whitelist, or a broadband PTR hostname): a clean exit with
  positive evidence scores 100; with none of the three it reports an
  **unrated** verdict instead of posing as residential — no invented 70-point
  baseline, because a guessed number is worse than no number. An unverified
  risk dimension caps at 85 with at most an advisory verdict — "not checked"
  never reports as "clean".
- **One rate-limited source never decides the verdict** — ipinfo's `/json` and
  `widget/demo` share a single keyless quota, and a shared proxy exit exhausts
  it fast (HTTP 429; the limit is per *caller*, so querying `8.8.8.8` from the
  same exit 429s too). The operator name is resolved ipinfo → ipquery → ip-api,
  `ip_org` follows that same chain on its own instead of trusting one source,
  and an expired cached name still backstops when all three fail; `asn.type` /
  `company.type` are cached per IP for 24 hours, so evidence already obtained is
  not thrown away by the next miss. When the type evidence genuinely cannot be
  fetched, the label reads "unrated (ipinfo rate-limited)" with a
  "type source rate-limited" flag, and it will **not** advise switching nodes —
  at that point we hold no evidence against your exit at all.
  A low score is a soft signal: it never decides whether Claude can start, so
  the home screen shows passed-check counts (16/16) instead of an overall
  score, and the ring's color only answers whether Claude can start.
- **One timeout is not a dead source** — ip-api is plain HTTP and intermittently
  hangs past four seconds through a tunnel (instrumented run caught
  `curl: (28) Operation timed out after 4004 ms` while a standalone request took
  0.12 s). It is one of the two sources that count toward "risk sources that
  answered", and ipinfo is permanently rate-limited on shared exits, so a single
  timeout collapses the verdict into "only one risk source reachable · capped at
  85". The wait is now six seconds, and ipquery / ip-api are each retried once
  after the parallel batch (only on an empty response); a still-silent source is
  treated as missing. The retry filters network jitter, it does not lower the bar.
- **A separate "residential dial-up" tier** — when the ASN type library says
  `asn.type=isp` but ipquery/ip-api report a generic datacenter flag, the exit is
  no longer reported as "datacenter · switch to residential". It is classified as
  residential dial-up (75/100, advisory only) and flagged "datacenter flag
  conflicts with type library" — which is exactly the shape of airport-style
  residential IP pools. A PTR that self-reports `cloud/vps`, or the ipinfo privacy
  library saying `hosting`, still wins over the type library: per-IP measurements
  beat generic flags.
- **Node scan and gated apply** — read-only ranking of the current Selector's
  candidate nodes; applying the best node requires a fresh real-time gate,
  re-checks the exit country, and rolls back on any failed step. When the
  controlling chain is auto-routed (`Fallback` / `URLTest`, e.g. a `Selector →
  Fallback` that only holds two fixed IPs), the scan reports a conclusion
  instead of an error: no manually comparable candidates, keep the current
  state — switching there just swaps the exit IP.
- **Proactive update prompt and one-click installation** — after startup finishes core preparation and the environment audit, the app checks for updates. If either the core or app has a new version, it opens an update sheet; **Update now** installs the core and then the app without a terminal command. SHA256 verification, core regression checks, backups, and rollback remain in place. Quit and reopen after the app bundle is replaced. A failed check keeps the concrete error, and success in one channel cannot hide failure in the other.
- **Background automatic updates** — a user-level LaunchAgent checks and installs every 12 hours, verifying the core against root `SHA256SUMS` and the app against the release's `SHA256SUMS-release.txt`. The post-update
  self-check is a **regression comparison**: a baseline is captured with the
  old core first, and an update only rolls back when an item that used to be
  `ok` fails under the new core. Problems the environment already had (or
  ones only the new core can detect) do not block the update — they are
  reported honestly instead, and a rollback reason is written to
  `~/.claude-switcher/update-rollback.txt` (the app shows an
  "update was rolled back" notice). `touch ~/.claude-switcher/update-hold`
  makes the background updater report without touching anything
  (a manual update still runs). Turning off **Background app updates**
  still keeps startup notifications and manual one-click updates.
- **Diagnostics and inspection** — standalone proxy transport diagnosis, device
  fingerprint report, Claude Code CLI inspection, one-shot isolated browser,
  encrypted snapshot export/import, and redacted diagnostic bundles.
- **Native menu bar UI** — a single-file SwiftUI app with no Xcode project and
  no third-party dependencies; the icon is generated from `assets/icon-gen.swift`.
- **Web check page** — a static browser-side check for exit IP, time zone,
  language, WebRTC, IPv6, DNS reachability, and common fingerprint signals.
- **Windows and Linux ports (beta)** — PowerShell and bash implementations with
  the same audit and switching model. Windows also includes A–H accounts,
  proxy-client switching, read-only inspection tools, isolated browsing,
  standalone proxy diagnostics, and encrypted `.csnap` snapshots (not
  compatible with macOS DMG). New Windows UI and runtime flows still require
  hardware verification; static checks are not a substitute.

## Install

### Another machine: drag the app into Applications (recommended)

Download `*-macos-universal-full.dmg` from the
[latest release](https://github.com/huanfine/claude-switcher/releases/latest),
open the disk image, and drag **Claude 环境检查器.app into Applications**. Open it
once. The app verifies its embedded core script, STUN probe, daemons, and installer,
installs the system components, asks for your administrator password once, and then
continues with the environment audit.

If you cannot open the DMG, use the same version's `*-macos-universal-full.zip`,
unzip it, and drag the app into Applications in the same way. **There is no command
to double-click, no hidden install directory, no separate installer-kit, and no Xcode
requirement.**

The target needs macOS 13+, Apple Silicon or Intel (universal binary), python3, a
running proxy client, and the Claude desktop app; the current egress must not be CN.
The app and core/daemons come from the same release. A missing core is installed
automatically; an existing core with different contents is synchronized from the
embedded payload; an identical core is left untouched. Core-only synchronization
replaces the core, STUN probe, and version marker without administrator privileges
and never deletes account slots, snapshots, environment settings, or proxy settings.

The app is ad-hoc signed and not notarized. If Gatekeeper blocks the first launch,
right-click the app → Open → confirm. If installation cannot identify a Clash Verge
`select` proxy group, or finds multiple groups, the app refuses to guess: use the
top-level `INSTALL.command` in `*-installer-kit.zip` to choose manually.

**Do not use the old upstream `YOURSJEYO/claude-switcher` release**: its core script
predates `node-scan` / `slot-node` and fails with `exit code 2` on node scan.

```bash
shasum -a 256 -c SHA256SUMS-release.txt
~/.local/bin/claude-switch.sh help | grep -E 'node-scan|slot-node'
```

Other packages are for special cases: `*-installer-kit.zip` (build from source or
choose a proxy group interactively), `*-app-only.dmg` / `.zip` (the same
self-contained app; it installs a missing core and synchronizes an older core,
while skipping an identical one), and
`scripts/upgrade-core.sh` (upgrade a stale core in place). Pushing a `v*` tag
triggers the release workflow to rebuild and publish every package.

> The kit still contains Chinese-named files such as `installer/安装.command`, which
> may look garbled after unzipping. There too, **use only the top-level
> `INSTALL.command`** and ignore anything garbled under `installer/`.

### Upgrading an existing install

1. Download `*-macos-universal-full.dmg` from the
   [latest release](https://github.com/huanfine/claude-switcher/releases/latest).
2. Drag the new app into Applications to replace the old one. Fully quit the old
   menu-bar app and reopen it. The app verifies its embedded payload, installs a
   missing core, and synchronizes an older core without administrator privileges.
   An identical core is skipped, and daemons are not reinstalled during core-only
   synchronization.
3. Verify the app version and core hash:

```bash
plutil -extract CFBundleShortVersionString raw "/Applications/Claude 环境检查器.app/Contents/Info.plist"
shasum -a 256 "$HOME/.local/bin/claude-switch.sh"
curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/SHA256SUMS | grep 'core/claude-switch.sh'
```

The app version should match the release page, and the core hash should match the
`SHA256SUMS` line. **Do not copy a hash hardcoded in docs.** Releases that change
only the core can still use `scripts/upgrade-core.sh`; when both app and core
change, replacing the self-contained app is the simplest path. Click Repair again
after upgrading.

### Check and update inside the app

Since `1.8.17-dev`, after startup preparation and the environment audit finish,
the app proactively checks two update channels:

- **Core script** — tracks the repository's `main` branch, verifies the root
  `SHA256SUMS`, and runs an environment regression check after replacement.
- **App UI** — tracks the app-only artifact in the GitHub `latest` release and
  verifies the release's `SHA256SUMS-release.txt`.

If either channel has a new version, the app opens the **Version update** sheet.
Choose **Update now** to update the core first, then download, verify, and atomically
replace the app. No terminal command is required. Updating locks quitting, checks,
repairs, and account switching. Replacing the bundle does not kill the running
process: **quit and reopen to load the new UI**.

**Background app updates** only controls the background installation channel that
runs every 12 hours. Turning it off keeps startup notifications and manual
**Update now** available. Likewise, `~/.claude-switcher/update-hold` pauses only
background updates; manual updates still run.

To check without replacing either runtime artifact:

```bash
~/.local/bin/claude-switch.sh update-check
```

This checks both channels. `CORE_UPDATE` / `APP_UPDATE` report `current`,
`available`, or `error` (the app channel may be `skipped` when unavailable), and
`UPDATE_AVAILABLE=1` means at least one channel has an update. If either check
fails, the command returns non-zero while preserving the other channel's result.

### From source

Requirements: macOS 13 or later, a proxy client with TUN support (Clash Verge,
FlClash, Shadowrocket, sing-box, ClashX, or Surge), the Claude desktop app, and
Python 3. The exit country must not be `CN` — the installer derives the target
country, time zone, and locale from the current egress.

```bash
git clone https://github.com/huanfine/claude-switcher.git
cd claude-switcher
# Then double-click installer/安装.command
```

The installer detects the proxy client, proxy group, and regional target, then
builds the desktop app locally and installs the core script, bodyguard, and
time-zone watchdog. The command-line entry point is
`~/.local/bin/claude-switch.sh`. To build and package manually:

```bash
bash scripts/package-macos.sh 1.0.0
```

Artifacts are written to `build/`. macOS builds are ad-hoc signed and not
notarized. If Gatekeeper blocks the first launch, open the app from the context
menu or allow it under **System Settings → Privacy & Security**.

For Windows, see [`windows/README.md`](windows/README.md); for Linux, see
[`linux/README.md`](linux/README.md).

## New UI + old core script

The `*-app-only.zip` / `*.dmg` artifacts are also self-contained: they install the
matching core when it is missing and synchronize an existing older core after
verifying the embedded payload. If synchronization fails, the app preserves the
old core and shows the reason. If the following message still appears after launch,
the running app has no embedded payload or core synchronization did not succeed:
`脚本执行失败（退出码 2）` followed by an old `用法: claude-switch.sh ...` usage
line. If that line has no `node-scan` / `slot-node`, the core script is stale.

Older cores (around v1.7.1) hard-coded the original upstream repository in
`update`, so running `update` there will never fetch this fork. The app shows a
copyable command instead; run it in a terminal:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/scripts/upgrade-core.sh)
```

It downloads the core script and `SHA256SUMS` from `main`, verifies the hash,
backs up the old script, migrates `env.json`, and self-checks via `help` /
`status`; any failure rolls back automatically. Alternatively, reinstall from
the latest `*-installer-kit.zip` (the same script ships inside the kit). Account
switching keeps working on a stale core — only node scanning is skipped.

## Node without UDP support

HTTP and other nodes without UDP report `udp:false` in the running kernel. The
`proxy` WebRTC policy requires a UDP-capable node (otherwise STUN traffic can
bypass the tunnel), so **WebRTC** and **Pinned routing** both fail with the same
message — the latter is not actually testing your rules. Click **One-click
repair**: it persists the `reject` policy (UDP is rejected outright, so there is
still no leak), then writes and verifies the pinned rules under that policy and
restarts the proxy client once. To switch manually:

```bash
~/.local/bin/claude-switch.sh set-webrtc-policy reject   # or proxy
```

Keep `proxy` only if you switch to a UDP-capable node. When `IP purity` reports
a "type estimate / reputation not measured" or "risk not verified / capped"
score, the risk dimension was not verified this round: either none of the risk
sources answered (the number is a type-based baseline) or the type evidence
arrived without a reputation score (capped at 85, never better than an
advisory). Neither is a measured reputation. The background guard does not re-ask
the sources for them; pressing "Check again" fetches a fresh answer immediately.

## Exit IP score looks wrong

Three known causes, all fixed: a `dig` timeout diagnostic line was once parsed
as a PTR record and printed as the ISP name; a leftover `.purity-cache.lock`
directory (from a killed process) silently blocked every cache write for hours,
so each check re-queried four sources and the score drifted with the network;
and operators outside the residential whitelist were always labelled
"datacenter" even when all three sources said `is_datacenter:false`. Stale
locks older than 60 seconds are now reclaimed. The type is now decided by
evidence, not by name: a whitelist hit is residential, an explicit
datacenter/cloud/backbone keyword in the operator name is datacenter, and
since 2026-11-21 residential additionally requires **positive evidence** —
the ipinfo widget's `asn.type`/`company.type` = `isp`, the whitelist, or a
broadband PTR hostname. With none of the three the exit honestly reports
"type unknown / not rated (type evidence missing)" at an advisory-only
verdict, with **no numeric score at all** — a guessed 70 tells the user less
than admitting nothing was measured. The geography dimension is flagged but
no longer deducted from the score.

If the app **still** says "datacenter / type unknown" after upgrading, check the
core script, not the app: every verdict in the UI comes from
`~/.local/bin/claude-switch.sh`, and the app implements none of the type logic
itself. An `*-app-only.*` package installs a missing core and synchronizes an
existing older core automatically. Compare
`shasum -a 256 ~/.local/bin/claude-switch.sh` against `SHA256SUMS` and, if they
differ, run
`bash <(curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/scripts/upgrade-core.sh)`.
Measured on one machine and one exit (`66.17.65.38`, AS3257), three versions
show why the model moved to positive evidence: the earliest core reported
"datacenter, 70/100, type unknown" (unclassified name = datacenter); a later
one reported "70/100, residential broadband, no positive residential evidence"
(residential by "nothing bad found", then capped for lacking positive
evidence — the same exit pushed around by one guess twice); the current core
reports "100/100, residential broadband, fraud score 0" — the ipinfo widget's
ASN database says `asn.type=isp` (positive evidence), Scamalytics scores
fraud 0, and ip.net.coffee gives 98. Only the script version differed.

The score is IP reputation; whether the exit is usable for Claude is decided
separately by hard gates, so the two can diverge. Under the `reject` policy UDP
is rejected at the rule level, so node UDP support is no longer a hard gate.

## Repair reports ✗ but a fresh check is green

`fix` restarts the proxy client after writing the global script. Older builds
probed the exit immediately — while TUN was up but the default route had not
converged — got an empty trace and ended with `WebRTC ✗` / `Exit IP ✗` and
`exit=1`, even though the rules were written and verified. The restart path now
waits for egress before re-testing; when nothing changed and no restart happens,
no extra request is made.

## Clicking "Repair" appears to do nothing

Starting with `1.8.7-dev`, the UI separates three cases instead of reporting one
generic "script failed":

- **The script never started** (preflight exits immediately, `duration_ms=0` in
  the log): the raw error plus an actionable hint are shown. The usual cause is
  that a Finder-launched menu bar app inherits a minimal PATH and cannot find
  `python3`, while the installer checked it from a full Terminal PATH. The core
  now resolves the interpreter by absolute path instead of relying on PATH. If
  Python really is missing, follow the hint and run `xcode-select --install`.
- **The flow finished but the final re-test failed**: previously any non-zero
  exit wiped every `FIX:` receipt and showed only "script failed (exit 1)", which
  looked like nothing had been repaired. Receipts are now kept, remaining items
  needing manual action are named, and a fresh check runs afterwards.
- **Items a script cannot fix**: exit IP, ASN, IP purity and ecosystem
  reachability depend on your line/subscription; the button will not turn them
  green. DNS leak (item 16) can be fixed by one-click repair (managed DNS block
  in Merge.yaml). Node scanning and slot pinning live in `node-scan` / `slot-node`.

For troubleshooting, use "Export diagnostics" in the app: `1.8.7-dev` adds a
`last-fix.log` with the step-by-step `FIX:` output of the last repair (IPs, local
paths and credentials redacted). For the full picture, run one line in Terminal
**on the affected Mac** and send back `claude-fix-diagnosis.txt` from the Desktop:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/scripts/diagnose-fix.sh)
```

It runs `fix` once for real (an admin password prompt may appear) and records
every step, the exit code and a follow-up check.

## "Rules already up to date" and "UDP 3478 rule not pinned" together

This contradiction in `last-fix.log` is easy to miss:

```text
FIX:置顶规则 ✓ 规则已是最新,未重启客户端
FIX:WebRTC ✗ UDP 3478 规则没置顶 · 点「一键修复」
```

`write_merge_rules` only compares `Script.js` / `Merge.yaml` on disk and reports
"no change"; `clash_rules verify` reads `/rules` from the **running kernel**. After
a cold client start, a TUN rebuild, or the global extension script being disabled,
the files are correct but the kernel never loaded them. The old logic saw "no
change", skipped the restart, and the final re-test failed every single time —
while telling you to "click Repair", i.e. the button you had just clicked.

The "no change" branch now asks the kernel first: only when both agree is the
restart skipped. A `rules not pinned` failure (which a restart can actually fix)
restarts the client and waits for `verify` to pass. Causes a restart cannot fix —
a node without UDP, non-rule mode, a wrong proxy group — are reported directly
instead of making you wait through a TUN rebuild. The final line no longer points
back at the same button.

> `1.8.8-dev` changed only the core script; the app binary is unchanged.
> **Only machines already on 1.8.7-dev** can skip the full bundle and upgrade the
> core in place. If the UI is older, re-run the full bundle as described above:
>
> ```bash
> bash <(curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/scripts/upgrade-core.sh)
> ```
>
> Verify afterwards with `shasum -a 256 ~/.local/bin/claude-switch.sh` against the
> repository `SHA256SUMS`.

## Update checks and failures

The update sheet keeps the concrete failing stage and original reason instead of
collapsing every problem into "script execution failed".

| Symptom | Meaning | What to do |
|---|---|---|
| "Update check failed" | At least one channel could not finish its version check; the other channel's result is preserved | Read the concrete reason, confirm GitHub, raw files, and Releases are reachable, then choose **Check again** |
| "Core update failed" | Download, SHA256, syntax validation, or the post-update regression check failed; the app replacement is not attempted | The old core is preserved. Retry later or install the latest `*-full.dmg`. If a rollback notice appears, inspect `~/.claude-switcher/update-rollback.txt` |
| "App update failed (core updated)" | The core succeeded, but the app download, verification, replacement, or self-check failed; the app rolls back while the core stays updated | Retry **Update now** after restoring network/disk access, or run `~/.local/bin/claude-switch.sh update-app` |
| Background app updates are circuit-broken | Two consecutive app replacement failures disabled the background channel | Manual `update-app` still works and clears the breaker on success. Check free disk space and Release availability first |
| Updated, but the UI is still old | The running process still has the previous bundle loaded | Quit from the shield menu and reopen; updating never force-terminates the app |
| No startup update sheet | There is no update, the first audit is still running, or the update check failed | Open **Version update** from the menu and choose **Check again**. `update --check` alone does not check the app channel |

App replacement is skipped when free disk space is below 500 MB or while a
check, repair, or account switch is running. Wait for the current operation to
finish, free some disk space, and retry. A successful update only means the
artifacts are new; it is not an environment approval, and the normal audit still
runs after reopening.

## Usage

1. Open the desktop app and wait for the 16 checks.
2. If everything is green, choose an account and launch Claude. If a blocking
   check is red, use the one-click repair action.
3. Sign in once for each additional account; later switches keep sessions
   independent — for both the desktop app and the `claude` CLI. Exit the CLI
   before switching (it writes to the directory being swapped).
4. To pin an exit to a slot, run `node-scan` first, then use the link icon in
   the top-right corner of a slot card and pick a candidate from the report
   (`slot-node set <A-H> <node>` on the command line).
5. After changing to a node in another country, run
   `~/.local/bin/claude-switch.sh set-region`.

The full command set, menu bar behavior, and troubleshooting notes are in the
[Chinese README](README.md) and [AGENTS.md](AGENTS.md).

## Disclaimer

This project is intended for managing the local environment and sign-in state of
multiple Claude accounts in supported regions, for people who are traveling,
living abroad, or otherwise legitimately located in a supported region. Please
follow Anthropic's Terms of Service. Do not use it for account resale, account
sharing, registering accounts on behalf of others, or circumventing regional
restrictions.

Local environment checks only inspect and configure this machine. They do not
change server-side records and do not guarantee that an account will not be
restricted. The software is provided as-is under the MIT license; you are
responsible for how you use it.

## Platform capability matrix

All three platforms share the same report format and check IDs, but **the depth of
protection differs**. Check what your platform actually has before installing:

| Capability | macOS | Windows (beta) | Linux (experimental) |
|---|---|---|---|
| Per-item checks | 16 | 14 (no IP purity / better node) | 14 (same) |
| Report v2 / offline conversion | ✓ | ✓ | ✓ |
| One-click repair / A–H switching | ✓ | ✓ | ✓ |
| Bodyguard (stops Claude when the proxy dies) | ✓ root LaunchDaemon | ✓ scheduled task | ✓ |
| Launch lease (120s one-shot authorization) | ✓ | ✗ | ✗ |
| Runtime egress watchdog (stops on egress drift) | ✓ | ✗ | ✗ |
| Failure drill (`drill`, proves no direct fallback) | ✓ | ✗ | ✗ |
| Offline review (`verdict` / `evidence`) | ✓ | ✗ | ✗ |
| Node scan / apply / slot binding | ✓ | ✗ | ✗ |
| WebRTC policy switch | ✓ | ✗ | ✗ |
| Check toggles (degraded protection) | ✓ | ✓ | ✗ |
| Encrypted snapshot export / import | ✓ | ✓ (format not interchangeable with macOS) | ✗ |
| Auto update (SHA256 verified) | ✓ | ✓ | ✗ |
| GUI | SwiftUI menu-bar app | WPF | terminal menu |

The gaps are the current boundary, not a roadmap promise: **without `drill` there is no
way to prove fail-closed, and without `watch` only "the proxy process died" is covered —
not "the exit quietly changed"**. A green board on Windows / Linux means less than it
does on macOS.

Reports always carry a `fail_closed` field answering a different question: *has "the
proxy dying will not leak" ever been proven?* Values are `unverified`, `violated`,
`established` (drill passed, evidence younger than 7 days) and `stale`. It is a soft
signal — it never blocks launch and never enters `config_fingerprint` — but it is
appended to the `check` OK line and stays visible in the main window. **16 green checks
only prove traffic is going through the proxy right now.** Older reports without the
field are treated as `unverified`, never as passed.

## Links

- [中文说明](README.md)
- [GitHub 仓库](https://github.com/huanfine/claude-switcher)
- [Issues](https://github.com/huanfine/claude-switcher/issues)
- [Security policy](SECURITY.md)
- [Agent handoff guide](AGENTS.md)
- [Architecture and known gaps](ARCHITECTURE.md)
- [Changelog](CHANGELOG.md) — behaviour changes, newest first
- [Web environment check](https://huanfine.github.io/claude-switcher/) — published
  from `docs/`; enable GitHub Pages (`Deploy from a branch` / `main` / `/docs`)
  before the link resolves.
- [Windows beta](windows/README.md) · [Linux beta](linux/README.md)

## Origin and License

This project is a fork of [YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher) (MIT License). The original copyright and permission notice are kept in [LICENSE](LICENSE). The UI redesign, additional checks, node scanning and documentation maintenance in this repository are maintained by huanfine.

MIT © Claude Switcher Contributors
