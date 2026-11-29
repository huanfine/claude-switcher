# SECURITY.md —— 安全策略

## 支持版本

仅支持 `main` 分支最新代码。核心更新通道会把已安装核心对齐到 `main`，用户态 LaunchAgent 每 12 小时检查并安装可用的核心与 App 更新；App 启动提示和手动「立即更新」不随后台开关关闭。请保持后台更新启用。

## 漏洞通报

- **首选**：GitHub Private Vulnerability Reporting（仓库 → Security 页 → "Report a vulnerability"），非公开渠道，我们会在修复发布前保密处理
- 不便使用上述渠道时：开 Discussion 或 Issue（**请不要在公开内容里附带可利用细节、你的出口 IP 或任何凭据**）

## 安全边界（诚实声明）

本项目把"防到什么程度"写在明处，不夸大：

- **Kill-Switch 是进程级急停，不是防火墙级 fail-closed**。保镖以 10 秒周期巡检"内核进程 × TUN 网卡"双因子，从隧道断开到进程被杀存在已知时间窗口（TOCTOU）；窗口内恰好发出的数据包不在防护范围内。未来版本评估引入 pf 防火墙锚点做网络级 fail-closed
- **两条更新链的信任根都是 GitHub，但校验对象不同**。核心通道从仓库 `main` 取脚本，对照仓库根 `SHA256SUMS`，替换前做语法检查，替换后做环境回归自检；App 通道只接受 GitHub `latest` Release 的 app-only 包，对照随 Release 发布的 `SHA256SUMS-release.txt`，再校验 bundle 版本、可执行文件和签名，并用同卷原子替换换装。两条链均可防传输层篡改/中间人换包，但都无法抵御仓库或 Release 账号同时被攻陷——这是当前信任边界。维护侧必须让清单与对应工件同批发布；`core/`、`daemons/`、`installer/` 改动提交前运行 `scripts/gen-sums.sh`，不得为更新放宽哈希校验
- **守护进程脚本 root 所有、用户态不可写**。保镖与时区巡检安装在 `/Library/Application Support/claude-switcher/`（root:wheel, 755），launchd 以 root 执行这些脚本，普通用户进程无法篡改其内容——本地权限提升面已收敛
- **自动更新运行在用户态**（LaunchAgent），不再持有 root；需要 root 的守护脚本变更只提示用户运行安装器，绝不自动写系统目录

## 安全变更记录

### 2026-10-21（三项外部审查发现修复）

1. **本地权限提升修复**：launchd 系统服务原来以 root 执行 `~/.local/bin/` 下用户可写的脚本，任何能写该目录的进程都可提权。现守护脚本移入 root 所有的 `/Library/Application Support/claude-switcher/`，用户目录只保留 plist 副本
2. **供应链加固**：自动更新从 root 级 LaunchDaemon 改为用户态 LaunchAgent；新增 zip 工件逐项 SHA256 校验（对照仓库 `SHA256SUMS`），任一文件不匹配即中止
3. **Merge.yaml 覆盖修复**：安装器/一键修复原来 `cat >` 整文件覆盖 Clash Verge 全局扩展配置，会丢失用户已有配置。现改为带标记块的智能合并（幂等替换、保留用户规则、改前自动备份）；代理组探测到多个 select 组时改为让用户选择，不再静默取第一个
