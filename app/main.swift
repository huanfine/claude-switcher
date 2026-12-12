import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import CryptoKit

// MARK: - 模型

enum RowState { case pending, ok, warn, fail, skip, config }

/// 单项修复的回执。`fix` 是全局动作,但回执必须落到具体项上 ——
/// 用户点的是「修这一项」,就该在这一行看到「修复中 / 已修复 / 修不了」,
/// 而不是一句全局的「正在修复…」然后什么都没有。
///
/// 失败必须带原因。脚本本来就吐了人话(`✗(请打开 Clash Verge 检查节点/线路)`),
/// 之前被界面丢掉了,只剩一句「需手动处理」—— 用户既不知道去哪儿改,
/// 也不知道是点了没反应还是真的改不了。
enum FixState: Equatable {
    case running
    case done(String)
    case failed(String)
    /// 脚本跑完了,但这一项**没法验证** —— 不是没修成,也不是修好了。
    /// 实测来源:节点没有 IPv4 出口时,WebRTC 的 STUN 探针没有可比对象。
    /// 以前这一档被塞进 `.failed`,徽章打「需手动」并标红,可用户**没有任何
    /// 手动动作可做**;红色的「需手动」只会让他去翻设置找一个不存在的开关。
    case note(String)

    var isDone: Bool { if case .done = self { return true }; return false }
    var isFailed: Bool { if case .failed = self { return true }; return false }
    var isNote: Bool { if case .note = self { return true }; return false }

    /// 回执附注行前面的小符号与颜色。和 `fixChip` 共用同一套语义:
    /// 绿勾 = 修好了,红叹 = 要你动手,灰问号 = 没法验证。
    var noteMark: (symbol: String, color: Color, help: String) {
        switch self {
        case .running: return ("", ClaudeTheme.muted, "")
        case .done: return ("checkmark.circle.fill", ClaudeTheme.ok, "")
        case .failed:
            return ("exclamationmark.circle.fill", ClaudeTheme.bad, "脚本没能自动修好这一项：")
        case .note:
            return ("questionmark.circle.fill", ClaudeTheme.muted, "这一项没法验证：")
        }
    }

    /// 回执附注。修好了常带「重启 Claude 后生效」这类前提,别让它丢了。
    var note: String {
        switch self {
        case .running: return ""
        case .done(let n), .failed(let n), .note(let n): return n
        }
    }
}

struct CheckRow: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    /// 用户能不能在设置里关掉这一项。8 项硬性检查不可关闭;6 项可关闭的默认也拦启动,
    /// 只是允许显式关闭或降级为警告。分组就是按这个分的,别把「可关闭」当成「不拦」。
    let canDisable: Bool
    var state: RowState = .pending
    var detail: String = ""
}

enum Phase { case checking, ready, failed, switching, done, fixing }

/// 一眼结论:分数 + 能不能启动。
///
/// 这两件事必须由同一套规则算出来。分开写就会出现「85 分」和「无法启动」
/// 同时挂在屏幕上的局面 —— 用户不知道该信哪个,而正确答案只有一个。
/// 放在模型层是为了能被测试直接喂检查行验算,不用靠肉眼看截图。
struct HealthSummary {
    enum Level {
        case ok
        case notice
        case cannotStart
    }

    let score: Int
    let level: Level
    let badge: String
    let headline: String

    /// 结论色只回答「能不能启动」，不再按分数分档。
    ///
    /// 曾经有过一个 `scoreColor`（≥85 绿 / 60–84 琥珀 / <60 红），本意是让高分
    /// 不套警告色。但它把两件事绑死在了一起：IP 纯净度低一点，分数掉到 80，
    /// 环就变琥珀 —— 而徽章明明写着「可以启动」。用户读到的只有颜色，
    /// 于是「能启动」被显示成「快出事了」。
    /// 2026-11-06 用户原话：「不要用分数让别人误会，IP 非常不干净按道理还是能启动」。
    /// 分数仍在 `HealthSummary.score` 里保留（诊断和排序要用），但不再进主视觉。
    var color: Color {
        switch level {
        case .ok: return ClaudeTheme.success
        case .notice: return ClaudeTheme.warning
        case .cannotStart: return ClaudeTheme.error
        }
    }

    /// 提示项的轻重顺序。分数对每个警告一视同仁(各扣 6),但「一句话结论」不能一视同仁 ——
    /// 用户看到的第一个词,决定他会不会继续往下看。
    ///
    /// 顺序按「对 Claude 账号的实际影响」排,不是按检查项编号:
    /// 出口纯净度直接决定 Claude 怎么对待这个账号,而且是唯一带 0-100 量化分的项;
    /// ASN 属性常常和它是同一个事实(机房),但只报类型、不报程度;
    /// 其余几项要么是稳定性,要么是可达性 —— 真出问题时用户自己会立刻感觉到。
    private static let warningOrder = [
        "IP纯净度", "ASN属性", "WebRTC", "DNS", "IP一致", "客户端语言", "生态可达性",
        // 「上游架构可能泄露」是可修复项 —— 排最后,别抢纯净度那句话。
        "DNS泄露",
    ]

    /// 排序键统一去掉空格:界面显示「IP 纯净度」,检查协议里是「IP纯净度」。
    private static func severity(_ row: CheckRow) -> Int {
        let key = row.name.replacingOccurrences(of: " ", with: "")
        return warningOrder.firstIndex(of: key) ?? warningOrder.count
    }

    /// 从明细里抠出量化分。目前只有纯净度有(`评分 49/100 · 机房 · …`)。
    /// 抠不到就只报项名 —— 结论里宁可少一个数字,也不能自己编一个。
    private static func shortScore(_ detail: String) -> String? {
        guard let hit = detail.range(of: "评分 ") else { return nil }
        let digits = detail[hit.upperBound...].prefix { $0.isNumber }
        return digits.isEmpty ? nil : String(digits)
    }

    /// 同一段文字里的那个数字，返回 Int。
    private static func measuredScore(_ detail: String) -> Int? {
        shortScore(detail).flatMap(Int.init)
    }

    // 这里曾经有一条 cappedByMeasured（总分 = min(扣分结果, 各实测分)）。
    // 它解决了「88 分 vs IP 49 分」那一次，但代价是总分**等于**纯净度分 ——
    // 圈里那个数字成了 IP 分的复制品，不再是「整体」。用户第二次反馈的
    // 「不能只是拿 ip 纯净度做评分」说的就是这件事。现在换成四维加权:
    // 纯净度仍然是最重的一项（40 分里按实测折算），但不再是唯一决定项。

    /// 检查项名归一:界面用「IP 与上次一致」、检查协议用「IP一致」、测试夹具又用「IP纯净度」。
    /// 加权表按归一后的名字取项 —— 三种写法必须落到同一个 key,否则某一项在线上永远
    /// 匹配不到、静默不扣分,而测试却是绿的。
    static func key(_ name: String) -> String {
        switch name.replacingOccurrences(of: " ", with: "") {
        case "IP一致", "IP与上次一致": return "IP一致"
        case "TUN网卡": return "TUN网卡"
        case "IPv6关闭": return "IPv6"
        case "DNS走隧道": return "DNS"
        case "IP纯净度": return "IP纯净度"
        case "ASN属性": return "ASN属性"
        case "保镖在线": return "保镖"
        case "规则置顶": return "规则置顶"
        case "客户端语言": return "客户端语言"
        case "生态可达性": return "生态可达性"
        case "代理内核": return "代理内核"
        case "出口IP": return "出口IP"
        default: return name.replacingOccurrences(of: " ", with: "")
        }
    }

    /// 四个维度各自的**扣分上限**，加起来正好 100。
    ///
    /// 为什么分维度而不是「每个警告扣 6 分」:后者把「出口是转租机房、纯净度 49」
    /// 和「时区格式不对」当成同一件事,两项都只值 6 分。实测反馈就是这个 ——
    /// 「ip 评分这么低但是还有 88 分」。
    ///
    /// 权重的依据取自同类风控产品的公开口径（IPQS / Scamalytics / ip.net.coffee）:
    ///   · 归属属性是**最大的一项**。机房/托管段对消费级产品天然高风险,
    ///     实测即使是从未使用过的新机房 IP,初始风险也已到 50 上下;
    ///   · 匿名化要分类型。Tor > 住宅代理 > 商业 VPN > 机房;
    ///   · 地理位置完整性(时区/地区/语言和出口对不对得上)是独立一档,
    ///     因为它是「同一时刻自相矛盾」的证据,而不是「这个 IP 好不好」;
    ///   · 它们都不给单一因子一票否决 —— 所以这里也没有任何一项能独占 100 分。
    ///
    /// 我们的四维对应到 Claude 的场景:
    ///   身份 40  —— 出口本身:纯净度实测 + 是否机房 + 出不出海
    ///   隔离 30  —— 本机会不会把真实地址漏出去:IPv6 / DNS / WebRTC / TUN
    ///   一致 15  —— 自相矛盾:时区 / 地区 / 客户端语言 / 生态可达性
    ///   守护 15  —— 这套护栏本身还生效吗:保镖 / 规则置顶 / 内核
    enum Weight {
        static let identityCap = 40
        static let isolationCap = 30
        static let consistencyCap = 15
        static let guardCap = 15
    }

    /// 分维度扣分。返回 (总扣分, 各维度明细) —— 明细只用于注释与调试,
    /// 界面里不展示,免得又变成一屏数字。
    static func deductions(_ rows: [CheckRow]) -> (total: Int, breakdown: [String: Int]) {
        func row(_ key: String) -> CheckRow? { rows.first { self.key($0.name) == key } }
        func penalty(_ key: String, _ weight: Int) -> Int {
            guard let r = row(key) else { return 0 }
            // skip = 用户显式关掉 / 这项没验成(节点报告还没生成)。两种都不是
            // 「实测不合格」,不能算扣分 —— 否则关掉一个检查项总分反而会掉。
            return r.state == .ok || r.state == .pending || r.state == .skip ? 0 : weight
        }

        // 身份：纯净度按「离满分的距离」线性折算，这是唯一有实测分的项；
        // 其余是离散事实（机房、出口在漂）。
        var identity = 0
        if let purity = row("IP纯净度"), purity.state != .ok,
           let measured = measuredScore(purity.detail) {
            identity += Int((Double(100 - measured) * 0.4).rounded())
        } else {
            identity += penalty("IP纯净度", 6)   // 没拿到分，也说明这一项没验成
        }
        identity += penalty("ASN属性", 6)
        identity += penalty("IP一致", 4)
        // 「DNS 上游架构可能泄露」属于身份维度:它说的是查询路径被递归看到,
        // 不是环境漏了。4 分,不足以一票压过纯净度实测分。
        identity += penalty("DNS泄露", 4)
        identity = min(identity, Weight.identityCap)

        let isolation = min(
            penalty("IPv6", 10) + penalty("DNS", 8) + penalty("WebRTC", 12) + penalty("TUN网卡", 10),
            Weight.isolationCap)

        let consistency = min(
            penalty("时区", 6) + penalty("地区", 4) + penalty("客户端语言", 3) + penalty("生态可达性", 4),
            Weight.consistencyCap)

        let guardScore = min(
            penalty("保镖", 8) + penalty("规则置顶", 7) + penalty("代理内核", 8),
            Weight.guardCap)

        let breakdown = ["身份": identity, "隔离": isolation,
                         "一致": consistency, "守护": guardScore]
        return (breakdown.values.reduce(0, +), breakdown)
    }

    /// 纯函数:输入检查结果,输出分数和一句话结论。
    ///
    /// 任何失败项都是「Claude 能不能启动」的开关。可关闭项在默认配置下仍会阻断,
    /// 只有核心按用户设置把 fail 降成 warn 后才走四维加权。
    static func evaluate(_ rows: [CheckRow]) -> HealthSummary {
        let hard = rows.filter { !$0.canDisable }
        let soft = rows.filter { $0.canDisable }
        let bad = rows.filter { $0.state == .fail || $0.state == .config }
        let hardWarn = hard.filter { $0.state == .warn }.count
        let softWarn = soft.filter { $0.state == .warn }.count

        if let first = bad.first {
            let score = max(0, 28 - (bad.count - 1) * 9)
            let tail = bad.count > 1 ? "，另有 \(bad.count - 1) 项" : ""
            return HealthSummary(score: score, level: .cannotStart, badge: "无法启动",
                                 headline: "\(first.name)未通过\(tail) · Claude 不会启动")
        }

        // 四维加权（见 Weight）。之前是「每条警告扣 6 分」，一条提示最多 6 分，
        // 于是「出口是转租机房、纯净度 49」和「时区格式不对」等价 —— 88 分就是这么来的。
        let noticeScore = max(0, 100 - deductions(rows).total)

        let notices = hardWarn + softWarn
        if notices > 0 {
            // 结论要点名最重的那一项,而不是笼统地报「3 项建议处理」。
            // 实测:出口是转租机房、纯净度 49 分,而同一屏另外两个警告只是
            // 「IP 变了 4 次」和「疑似机房」;只报项数会把这些压成同一句话,
            // 用户读完「3 项建议处理,不影响使用」就不再往下看了。
            // 硬性项的警告优先:它们本来就是拦启动的项,松动了等于接近失守。
            let pool = hardWarn > 0
                ? hard.filter { $0.state == .warn }
                : soft.filter { $0.state == .warn }
            if let worst = pool.min(by: { severity($0) < severity($1) }) {
                var title = worst.name
                // 写成「49/100」而不是「49 分」：这是 IP 纯净度的百分制参照分
                // （对标 ip.net.coffee 的 Trust Score），不是整机健康分。
                // 裸写「49 分」会被读成「这台机器 49 分」，而同一屏的环里
                // 已经没有分数了，两个「分」不是一回事。
                if let score = shortScore(worst.detail) { title += " \(score)/100" }
                let tail = notices > 1 ? " · 另有 \(notices - 1) 项提示" : ""
                // 「不影响启动」而不是「不影响使用」:不拦启动是事实,
                // 但「机房出口对账号没影响」不是我们能替他打的包票。
                return HealthSummary(score: noticeScore, level: .notice, badge: "可以启动",
                                     headline: "\(title)\(tail)，不影响启动")
            }
            // 到不了这里:notices > 0 保证 pool 非空。留着只为不崩。
            return HealthSummary(score: noticeScore, level: .notice, badge: "可以启动",
                                 headline: "\(notices) 项提示，不影响启动")
        }

        return HealthSummary(score: 100, level: .ok, badge: "正常",
                             headline: "全部通过 · Claude 可以正常启动")
    }
}

struct CoreResult {
    let output: String
    let succeeded: Bool
}

/// 核心脚本的 `claude-switcher-report/2`。App 只认稳定 ID，不拿中文显示名做匹配。
/// 可选字段按旧核心/降级报告处理：缺 summary 时不能因此崩，也不能假装验证过。
struct CheckReport: Decodable {
    struct Item: Decodable {
        let id: String
        let name: String?
        let state: String
        let detail: String?
        let evidence: String?
        let known: Bool?
    }

    struct Summary: Decodable {
        let missing: [String]?
        let missingCritical: [String]?
        let duplicates: [String]?

        enum CodingKeys: String, CodingKey {
            case missing
            case missingCritical = "missing_critical"
            case duplicates
        }
    }

    /// fail-closed 证据。旧核心没有这个字段 —— 缺字段按「未验证」处理，
    /// 不能因为读不到就当成通过。
    struct FailClosed: Decodable {
        let status: String
        let checkedAt: String?

        enum CodingKeys: String, CodingKey {
            case status
            case checkedAt = "checked_at"
        }
    }

    let schema: String
    let protocolVersion: Int
    let verdict: String
    let checks: [Item]
    let summary: Summary?
    let failClosed: FailClosed?

    enum CodingKeys: String, CodingKey {
        case schema
        case protocolVersion = "protocol"
        case verdict
        case checks
        case summary
        case failClosed = "fail_closed"
    }
}

struct AccountStamp: Equatable {
    let size: String
    let date: String
}

/// 扫描报告里的一条候选出口。给「把这条线绑定到槽位」的菜单用。
/// 分数只用来在菜单里给人一个比较依据，不参与绑定判定。
struct NodeCandidate: Identifiable, Equatable {
    let leaf: String
    let score: String
    var id: String { leaf }
    /// 菜单一行要同时说清「是哪条」和「凭什么」。名字太长交给 SwiftUI 截断。
    var label: String {
        score.isEmpty ? leaf : "\(leaf) · \(score) 分"
    }
}

/// 一个槽位「还能不能直接用」。
///
/// 这个状态以前根本没有 —— 界面只有「已保存 / 未初始化」，而「已保存」说的是
/// **档案在不在**，不是**会话还有没有效**。实测两个槽位，快照都在、大小都正常，
/// 但其中一个的 Cookies 里压根没有 `sessionKey`（只剩设备类 cookie），
/// 点进去是登录页。用户看见「已保存」，以为能用，切换过去才发现要重新登录。
///
/// 判据取 Claude 桌面版自己那份 Chromium Cookies 库里的会话 cookie：
/// `sessionKey / sessionKeyLC / sessionKeyV3 / sessionKeyV3LC` 任意一条存在且
/// 未过期即为已登录。不解密内容 —— 只看名字和过期时间，这也足够回答「还能用吗」。
enum SlotLogin: Equatable {
    /// 档案不存在 / 读不出来（库被锁、格式变了）。这一档要老老实实显示未知，
    /// 不能猜成「已登录」，否则又把用户骗一次。
    case unknown
    case loggedIn
    /// 会话 cookie 还在，但已经过期。和「没有」分开显示：前者是「太久没开过」，
    /// 后者是「这个槽位从来没登过」。
    case expired
    case loggedOut
}

/// 一次「真的动过手」的拦截。来自 `~/.claude-switcher/incidents.log`,
/// 脚本写、界面读。watch.log 是流水账(启动/复检/接管都在里面),这份只留拦截,
/// 否则用户想回头看「上次为什么被停」得从几百行里捞。
struct Incident: Identifiable {
    let id = UUID()
    let time: String
    let kind: String
    let reason: String
}

/// 一次生态探测的采样。脚本每次 `check` 往 rtt.log 追加一行,
/// 界面只读不写 —— 延迟数据必须是脚本真实测出来的,界面不能自己造。
struct RTTSample: Identifiable {
    let id = UUID()
    let at: Date
    let ms: Int
    let claudeCode: String
    let apiCode: String
    /// 两个端点都通了才算这次探测可用。ms 为 0 说明 curl 根本没拿到首包。
    var ok: Bool { ms > 0 && claudeCode != "000" && apiCode != "000" }
}

// 超时回调与 waitUntilExit 在不同队列上执行。
private final class ProcessDeadline {
    private let lock = NSLock()
    private var expired = false

    func expire(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        guard process.isRunning else { return }
        expired = true
        process.terminate()
    }

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }
}

final class VM: ObservableObject {
    // 图标怎么挑的：一列图标排在一条竖轴上，人眼对的是**着墨包围盒**和**着墨量**，
    // 不是字号。SF Symbols 同名同号，实际着墨大小差得很远 —— 换之前量过：
    //   eye.slash 19×12、textformat 15×9、hand.raised 11×15、antenna… 14×12(5.8%)，
    //   而 cpu 只有 12×12。同一列里 19 宽和 11 宽并排，怎么调字号都"不齐"。
    //
    // 现在这一列的指标（13pt / medium，32×32 画布）：宽 12–14 / 高 12–14 / 着墨 6.1–10.1%。
    // 换图标前请先量：`.font(.system(size: 13, weight: .medium))` 下着墨包围盒落在
    // 12–14pt、着墨量 6–10%，且**不要再出现「圆环里包一个符号」**（圆环外径大、
    // 内部空，光学重量和实心小图不是一回事）。
    @Published var rows: [CheckRow] = [
        CheckRow(name: "代理内核", icon: "cpu", canDisable: false),
        CheckRow(name: "TUN 网卡", icon: "externaldrive.connected.to.line.below", canDisable: false),
        CheckRow(name: "出口 IP", icon: "globe", canDisable: false),
        CheckRow(name: "IP 与上次一致", icon: "equal.square", canDisable: true),
        CheckRow(name: "时区", icon: "clock", canDisable: false),
        CheckRow(name: "地区", icon: "flag", canDisable: false),
        CheckRow(name: "IPv6 关闭", icon: "6.circle", canDisable: false),
        CheckRow(name: "DNS 走隧道", icon: "arrow.triangle.swap", canDisable: true),
        CheckRow(name: "WebRTC", icon: "antenna.radiowaves.left.and.right.slash", canDisable: true),
        CheckRow(name: "保镖在线", icon: "checkmark.circle", canDisable: false),
        CheckRow(name: "规则置顶", icon: "checklist", canDisable: false),
        CheckRow(name: "客户端语言", icon: "character.bubble", canDisable: true),
        CheckRow(name: "ASN 属性", icon: "building.columns", canDisable: true),
        CheckRow(name: "IP 纯净度", icon: "gauge.medium", canDisable: true),
        CheckRow(name: "生态可达性", icon: "chart.line.uptrend.xyaxis", canDisable: true),
        // 13pt/medium 下着墨盒 13.0×13.0、着墨量 8.91%,和这一列同一档
        // (实测 arrow.up.right 只有 9.5×9.5 / 3.64%,会显得缺一块)。
        CheckRow(name: "DNS 泄露", icon: "lock.shield", canDisable: true),
    ]
    @Published var phase: Phase = .checking
    @Published var current = "?"
    @Published var archived: Set<String> = []
    @Published var stamps: [String: AccountStamp] = [:]
    /// 槽位里那份 Claude Code 状态（~/.claude/ + ~/.claude.json）的体积和日期。
    /// 槽位现在不止搬桌面版目录，卡上得看得出来「这个槽位是全套的」。
    @Published private(set) var cliStamps: [String: AccountStamp] = [:]
    /// 每个槽位「会话还有没有效」。由 Cookies 库直接读，和脚本的 status 并行取。
    @Published var slotLogin: [String: SlotLogin] = [:]
    @Published var banner = ""
    @Published var note = ""
    @Published var fingerprint = ""
    @Published private(set) var isBusy = false
    @Published private(set) var lastCheckSummary = "尚未检查"
    @Published var updateText = ""
    @Published var showUpdateSheet = false
    @Published private(set) var updateAvailable = false
    @Published private(set) var updating = false
    /// 更新面板的结构化状态（核心 / 界面两条通道）。`updateText` 继续承载
    /// 「现在发生了什么」，这里只放可排版的事实：版本、远端日期、通道状态。
    /// 旧核心不回这些字段 → 留空，面板显示「待检查」，绝不编造版本号。
    @Published private(set) var updateCoreState = ""
    @Published private(set) var updateCoreRemoteDate = ""
    @Published private(set) var updateAppState = ""
    @Published private(set) var updateAppLocal = ""
    @Published private(set) var updateAppRemote = ""
    /// 更新已成功、只差重启生效。主按钮据此从「立即更新」换成「重新启动 App」。
    @Published private(set) var updateNeedsRestart = false
    /// update-check / update / update-app 的原始输出，只放进「技术细节」。
    @Published private(set) var updateLog = ""
    /// 上次自动更新被回滚的痕迹(核心写 ~/.claude-switcher/update-rollback.txt,
    /// 更新成功即删除)。没有它,回滚只有 exit=1 一条日志,用户永远不知道
    /// 自己的机器为什么一直停在旧核心上——2026-11-27 他机实测:环境 fail
    /// 一票否决的自检让更新静默回滚了 7 天。
    @Published private(set) var updateRollbackNotice: String?
    /// 公告:critical 未读且过限频时由 store 回调置真,弹公告页(24h 至多一次)。
    @Published var showCriticalNotice = false
    /// 公告仓库:启动读缓存渲染,后台调核心 `announcements check` 刷新(TTL 内不打网络)。
    let announcements = AnnouncementStore()
    @Published private(set) var coreMissing = false
    @Published private(set) var installing = false
    @Published private(set) var installMessage = ""
    @Published private(set) var currentClient = ""
    /// Claude 桌面版此刻是否在运行。
    ///
    /// 槽位卡上原来写的是「当前账号 A」—— 那是**切换器的指针**，不是用户的
    /// 登录状态。Claude 没打开、甚至没登录的时候，界面照样宣称「当前账号」，
    /// 用户会以为自己在用某个账号。改成按运行态说事：没开就是「上次使用」。
    @Published private(set) var claudeRunning = false
    /// CLI 的启停没有系统通知可订阅，只能低频轮询（见 trackClaudeProcess）。
    private var cliPollTimer: Timer?
    @Published private(set) var isSwitchingClient = false
    @Published var disabledChecks: Set<String> = []
    /// 报告里的时间是 `2026-11-01T02:27:06-05:00` 这种带时区的 ISO8601。
    /// 解析不出来就返回 nil —— 界面宁可只说「时间未知」,也不猜一个日期。
    static func parseReportTime(_ raw: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: raw) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: raw) { return d }
        // 第二种形状:`2026-11-01 02:27:06`。这不是 ISO —— 它来自
        // `drill-record` 那一侧,是 `date '+%F %T'` 的本地时间、不带时区。
        // 只按 ISO 解的话,演练计数器在的时候日期就永远读不出来(表现为
        // 有时显示「11 月 1 日，18 天前」、有时只剩一句「没通过」)。
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = TimeZone.current
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return local.date(from: raw)
    }

    /// fail-closed 证据状态。空 = 还没检查过；旧核心不报这个字段，按「未验证」处理。
    /// 16 项全绿只说明流量此刻走了代理，证明不了代理挂了会不会直连 —— 那件事只有 drill 能验。
    @Published var failClosedStatus: String = ""
    /// 那条证据是什么时候留下的。没有它就分不清「刚刚演练失败」和
    /// 「半个月前失败过一次」—— 两者的紧迫程度差得远,而原来的横幅
    /// 对这两种情况说的是同一句话。
    @Published var failClosedAt: Date?
    @Published var allowOptionalFailures = false
    /// 被升成「安全基线」的可选项：失败时不再受 allowOptionalFailures 影响，一律拦截。
    /// 界面逐项开关，但保存时必须原样带回核心 —— 少了这一项，用户在别处设过的
    /// 安全基线会被这里的每次「保存设置」静默清空，而界面上完全看不出来。
    @Published var strictChecks: Set<String> = []
    @Published var loggingEnabled = true
    /// App 自动更新开关(checks.json 的 app_auto_update,默认开)。
    /// 老核心不回这个字段 → 读不到当 true(核心侧语义:损坏按开,方向安全)。
    @Published var appAutoUpdate = true
    @Published var settingsMessage = ""
    @Published private(set) var settingsBusy = false
    /// 只读节点扫描的结果。不放进 isBusy:扫描期间巡检照常驻守,界面也
    /// 不该把「重新检查 / 修复 / 切换」全锁住 —— 这一路本来就没有副作用。
    @Published private(set) var nodeScanBusy = false
    @Published var nodeScanReport = ""
    @Published var showNodeScan = false
    /// 本机核心脚本比界面旧（典型症状:调 node-scan 回退出码 2 + 一行老 usage）。
    /// 只装了 app-only DMG、没跑安装器时必然踩到;给明确的升级指引，
    /// 别让人对着「脚本执行失败」猜。
    @Published private(set) var coreOutdated = false
    /// 最近一次扫描/应用报告的键值,只用来决定「应用最优节点」按钮该不该出现。
    @Published private(set) var nodeScanInfo: [String: String] = [:]
    /// 换槽位顺带换节点时的一句话回执:换成了哪条、或者为什么没换。
    /// 空串 = 这次切换没碰节点（没什么可换，或者扫描没跑成）。
    @Published private(set) var nodeSwitchNote = ""
    /// 槽位 → 绑定的出口节点（叶子名）。空 = 没绑。
    ///
    /// 读盘而不走核心脚本，和 `probeSlotLogin` 同一个理由：这是**显示**需求，
    /// 塞进 `status` 的输出契约里要连带改 SHA256SUMS、旧版兼容和一堆断言。
    /// 写入仍然只走 `slot-node set`，路径与格式以核心脚本为准
    /// （见 core/claude-switch.sh 的 SLOT_NODE_DIR）。
    @Published private(set) var slotNodes: [String: String] = [:]
    /// 上次扫描报告里排在最前的几条候选，给「绑定到槽位」当选项用。
    /// 只从报告里取，不自己算分 —— 分数怎么来的归核心脚本解释。
    @Published private(set) var nodeCandidates: [NodeCandidate] = []
    /// 门禁是保守并集(App 运行时通常会有守护驻守),所以这个按钮很少出现 ——
    /// 那正是用户要的形状:宁可让人去客户端点一下,不能替在用的会话换线路。
    var canApplyBestNode: Bool {
        nodeScanInfo["GATE"] == "auto-ok" && !(nodeScanInfo["BEST"] ?? "").isEmpty
    }
    @Published var showSettingsSheet = false
    /// 运行期巡检已经动手停了 Claude。与「检查没过」不是一回事:
    /// 后者是拉起前的门禁,前者是已经放行之后又被抓回来,必须显眼到不可能忽略。
    @Published private(set) var intercepted = false
    /// 最近一次熔断的真实结果，由脚本的 KILLSTATE 行给出。
    /// nil = 还没熔断过，或者装的是不认这条的老脚本 —— 两种都要能降级。
    /// was：熔断那一刻 Claude 在不在跑；still：处理完还在不在跑。
    @Published private(set) var stopWasRunning: Bool?
    @Published private(set) var stopStillRunning: Bool?
    /// 最近一次熔断的原因原文，标题里只放结论，原因放在横幅里。
    @Published private(set) var stopReason = ""
    /// 拦截历史,最新的在前。脚本写 incidents.log,这里只读。
    @Published private(set) var incidents: [Incident] = []
    /// 单项修复回执:检查项名 → 修复中/已修复/修不了。修复结束后保留一小会儿,
    /// 让用户看清哪项修好了、哪项得自己动手。
    @Published private(set) var fixStates: [String: FixState] = [:]
    /// 修复结束的一句话小结,显示在顶栏下方,几秒后自动消失。
    @Published private(set) var fixNotice = ""
    /// 正在重查的项。重查时不清空上一轮结果,只给还没回来的行挂一个小转圈 ——
    /// 整屏先变灰再一格格填回来,看着像界面在抽搐,用户会以为卡住了。
    @Published private(set) var rechecking: Set<String> = []
    /// 已经有落定过的一轮。首轮没有任何旧值可显示,行是一条条落下来的;
    /// 之后每轮保留旧值就地更新 —— 让整列推倒重来会闪,那才是抽搐。
    @Published private(set) var hasSettledOnce = false
    // ---- 启动竞态重查 ----
    // 开机自启时 Clash Verge 的启动链路(应用→内核→TUN→节点握手)要 1~3 分钟,
    // App 首查可能撞上内核没就绪的窗口期:探测打到直连/异常出口,出口类项目 fail,
    // 而代理内核本身是 ok 的。2026-11-25 实测:11:02 出口IP=fail、11:05 全绿,
    // 期间用户什么都没动。这不是环境坏了,是查得太早 —— 满足「首查 + 内核 ok +
    // 出口类 fail」时提示一句,并自动延迟重查一次。只补一次:真故障不该靠
    // 反复重查续命,fail-closed 的结论不能被「多试几轮」稀释。
    @Published private(set) var startupRaceHint = ""
    private var startupRaceHandled = false
    private var startupRacePending: DispatchWorkItem?
    /// 重查延迟。测试调小;生产 75 秒落在「代理仍在启动」的典型窗口(30~90s)中段。
    static var startupRaceRetryDelay: TimeInterval = 75
    /// 出口身份类行(显示名)。竞态撞上的就是这几项:出口 IP 直接 fail,
    /// 一致性/ASN/纯净度跟着异常。DNS/WebRTC 是隐私面,不参与这个判定。
    static let startupRaceExitRows: Set<String> = ["出口 IP", "IP 与上次一致", "ASN 属性", "IP 纯净度"]
    /// 巡检是不是正守着。界面上的「驻守中」呼吸动画只看这一个开关。
    @Published private(set) var guarding = false
    /// 本次驻守从什么时候开始。用来显示「已驻守 2 小时 14 分」。
    @Published private(set) var guardSince: Date?
    /// 最近一次心跳。脚本每跑完一轮巡逻吐一行 `BEAT:<epoch>` ——
    /// 动画必须由它驱动:守护断了心跳就停,动画跟着停,用户才知道出事了。
    @Published private(set) var lastBeat: Date?
    /// 心跳停了多久算失联。巡检每 10s 一轮,连丢两轮就该报。
    let beatTimeout: TimeInterval = 26
    /// 记录文件位置。生产是固定路径,测试注入到夹具目录 —— 否则跑测试会读到
    /// 本机真实的拦截历史,断言全凭运气。
    var incidentsPath = NSHomeDirectory() + "/.claude-switcher/incidents.log"
    var updateRollbackPath = NSHomeDirectory() + "/.claude-switcher/update-rollback.txt"
    /// 生态探测的采样流水。脚本写,界面读;文件不存在就当作「还没有采样」。
    var rttPath = NSHomeDirectory() + "/.claude-switcher/rtt.log"
    /// 最近 7 天的探测采样,按时间升序。窗口只取自己需要的区间。
    @Published private(set) var rttSamples: [RTTSample] = []

    static let optionalChecks: [(key: String, label: String)] = [
        ("IP一致", "IP 与上次一致"),
        ("DNS", "DNS 走隧道"),
        ("WebRTC", "WebRTC"),
        ("客户端语言", "客户端语言"),
        ("ASN属性", "ASN 属性"),
        ("IP纯净度", "IP 纯净度"),
        ("生态可达性", "生态可达性"),
        ("DNS泄露", "DNS 泄露"),
    ]

    static let clientChoices: [(key: String, label: String)] = [
        ("clash-verge", "Clash Verge"),
        ("flclash", "FlClash"),
        ("shadowrocket", "Shadowrocket"),
        ("sing-box", "sing-box"),
        ("clashx", "ClashX"),
        ("surge", "Surge"),
    ]

    let core: String
    private let installer: URL?
    private let checkTimeout: TimeInterval
    private let operationTimeout: TimeInterval
    private let installTimeout: TimeInterval
    private let updateTimeout: TimeInterval
    private var bootstrapInFlight = false
    private var started = false
    private var switchRequested = false
    private var checkingUpdate = false
    private var startupUpdateCheckScheduled = false
    static var checksUpdatesOnStart = true
    private var hideAfterSwitch: DispatchWorkItem?
    var onSwitchCompleted: (() -> Void)?
    /// 拦截发生时的回调。通知点不点得开取决于系统给不给授权(ad-hoc 签名下
    /// 一律不给),所以还得有一条不依赖通知的「回来看一眼」通道。
    var onIntercepted: (() -> Void)?

    init(core: String = NSHomeDirectory() + "/.local/bin/claude-switch.sh",
         checkTimeout: TimeInterval = 45, operationTimeout: TimeInterval = 180,
         installTimeout: TimeInterval = 600, updateTimeout: TimeInterval = 900,
         installer: URL? = Bundle.main.resourceURL?.appendingPathComponent("InstallerPayload")) {
        self.core = core
        self.installer = installer
        self.checkTimeout = checkTimeout
        self.operationTimeout = operationTimeout
        self.installTimeout = installTimeout
        self.updateTimeout = updateTimeout
    }

    var canQuit: Bool { !switchRequested && !installing && !updating && phase != .fixing && phase != .switching }
    var bundledInstallerAvailable: Bool { installer != nil }

    /// 只因为「没配好」而不通过,没有真正的安全项失败。两者提示语必须分开:
    /// 混成一句「存在未通过项」,用户会去排查安全问题,而实际只要补齐配置。
    var configOnlyFailure: Bool {
        phase == .failed
            && rows.contains { $0.state == .config }
            && !rows.contains { $0.state == .fail }
    }

    func start() {
        guard !started else { return }
        started = true
        killOrphanWatch()
        startupUpdateCheckScheduled = true
        refresh()
        bootstrapAnnouncements()
    }

    /// 公告链路:先把缓存里的旧公告渲染出来(纯读盘,零网络),
    /// 再后台调核心脚本刷新(TTL 内脚本直接回缓存,不打网络)。
    /// 拉不到就用旧缓存;测试进程不碰真实 HOME 下的缓存文件。
    private func bootstrapAnnouncements() {
        #if CLAUDE_SWITCHER_TESTS
        #else
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        announcements.reload(appVersion: version)
        announcements.refreshAsync(core: core, appVersion: version) { [weak self] in
            self?.showCriticalNotice = true
        }
        #endif
    }

    /// App 被强杀或崩溃时,它起的巡检走不到 applicationWillTerminate,会留成孤儿。
    /// 这些孤儿拿着上一轮的基线继续判,既可能误伤也可能和新的守护打架。
    /// 启动时收掉;脚本那边还有 pidfile 单实例锁兜底,两层都留着。
    ///
    /// 不能用 pkill -f "claude-switch.sh watch":它匹配的是整条命令行,任何命令行里
    /// 含这串字的进程都会被误杀 —— 包括用户自己的 grep、tail,以及我们派生的诊断
    /// 命令。实测踩到过,表现为「正在跑的 shell 突然收到 SIGTERM」。pidfile 才精确。
    private func killOrphanWatch() {
        #if CLAUDE_SWITCHER_TESTS
        // 测试进程不该碰真实环境:pidfile 指向的是本机正在跑的守护,杀了就断守护。
        #else
        Self.killWatchByPidfile()
        #endif
    }

    func prepareToShow() {
        hideAfterSwitch?.cancel()
        if phase == .done { phase = .ready }
    }

    /// 给核心脚本的进程环境。保留 App 继承到的全部变量,只把系统/brew 的
    /// 标准工具目录补进 PATH —— 不覆盖用户已有的顺序,避免把系统 curl 换成
    /// 某个同名工具。python3 由核心脚本自己按绝对路径解析,不依赖这里。
    static func coreProcessEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var parts = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        for dir in ["/usr/local/bin", "/opt/homebrew/bin", "/usr/local/sbin",
                    "/opt/homebrew/sbin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
            if !parts.contains(dir) { parts.append(dir) }
        }
        env["PATH"] = parts.joined(separator: ":")
        return env
    }

    /// onLine:每产出一行就回调一次,用于「边查边显示」。它只影响观感,
    /// 判定仍然由 done 里的完整输出决定 —— 流式预览不参与任何通过/失败计算,
    /// 否则半行、重复行都会变成判定输入。
    /// timeout <= 0 表示不设超时(巡检是常驻进程,给它一个截止时间等于定时自杀)。
    /// onStart: 进程真正起来之后把 Process 交出去,好让调用方持有引用自己收尾 ——
    /// 用 pkill -f 全局匹配去杀,会连别的实例(比如 LaunchAgent 那份)一起带走。
    private func run(_ args: [String], timeout: TimeInterval = 45,
                     onLine: ((String) -> Void)? = nil,
                     onStart: ((Process) -> Void)? = nil,
                     done: @escaping (CoreResult) -> Void) {
        runCommand("/bin/bash", [core] + args, timeout: timeout,
                   onLine: onLine, onStart: onStart, done: done)
    }

    private func runCommand(_ executable: String, _ args: [String], timeout: TimeInterval = 45,
                            directory: URL? = nil,
                            onLine: ((String) -> Void)? = nil,
                            onStart: ((Process) -> Void)? = nil,
                            done: @escaping (CoreResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-out-\(UUID().uuidString).txt")
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let fh = try? FileHandle(forWritingTo: tmp) else {
                DispatchQueue.main.async { done(CoreResult(output: "无法创建检查输出文件", succeeded: false)) }
                return
            }
            defer {
                try? fh.close()
                try? FileManager.default.removeItem(at: tmp)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            p.currentDirectoryURL = directory
            // 从 Finder / LaunchAgent 启动的 App 继承的是 launchd 的极简 PATH
            // (/usr/bin:/bin:/usr/sbin:/sbin)。终端里能用的 brew、python.org
            // 解释器和代理 CLI 在 App 里全都不在 PATH 上,fix 会在前置校验里
            // 0 秒失败,而终端手动跑却是好的。在继承环境的基础上补齐常见目录。
            p.environment = Self.coreProcessEnvironment()
            p.standardOutput = fh
            p.standardError = fh
            do { try p.run() } catch {
                DispatchQueue.main.async { done(CoreResult(output: "无法启动脚本：\(error.localizedDescription)", succeeded: false)) }
                return
            }
            if let onStart { DispatchQueue.main.async { onStart(p) } }
            let deadline = ProcessDeadline()
            let watchdog = DispatchWorkItem { deadline.expire(p) }
            if timeout > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            }
            if let onLine {
                // 检查要跑十来秒(出口采样是三次真实往返),这段时间界面不能一片「待检查」。
                // 轮询输出文件比改 Pipe 读取风险小:输出仍然落盘,收尾仍读全量。
                var offset: UInt64 = 0
                var pending = Data()
                while p.isRunning {
                    Thread.sleep(forTimeInterval: 0.12)
                    Self.drain(tmp, offset: &offset, pending: &pending, emit: onLine)
                }
                p.waitUntilExit()
                Self.drain(tmp, offset: &offset, pending: &pending, emit: onLine)
            } else {
                p.waitUntilExit()
            }
            watchdog.cancel()
            let data = (try? Data(contentsOf: tmp)) ?? Data()
            let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let result: CoreResult
            if deadline.timedOut {
                result = CoreResult(output: "操作超时，请重试", succeeded: false)
            } else if p.terminationStatus != 0 {
                result = CoreResult(output: "脚本执行失败（退出码 \(p.terminationStatus)）\n\(out)", succeeded: false)
            } else {
                result = CoreResult(output: out, succeeded: true)
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    /// 检查项名 → 界面行名。流式预览和最终解析共用一份,避免两套映射慢慢走偏。
    static let rowNameMap: [String: String] = [
        "代理内核": "代理内核", "TUN网卡": "TUN 网卡", "出口IP": "出口 IP",
        "IP一致": "IP 与上次一致", "时区": "时区", "地区": "地区",
        "IPv6": "IPv6 关闭", "DNS": "DNS 走隧道", "WebRTC": "WebRTC",
        "保镖": "保镖在线", "规则置顶": "规则置顶",
        "客户端语言": "客户端语言", "ASN属性": "ASN 属性", "IP纯净度": "IP 纯净度",
        "生态可达性": "生态可达性", "DNS泄露": "DNS 泄露",
    ]

    /// 稳定 ID → 界面行。ID 是 JSON 契约，显示名只是文案；
    /// 以后改中文文案不该让 App 丢行。
    static let reportRowMap: [String: String] = [
        "proxy_core": "代理内核", "tun": "TUN 网卡", "egress_ip": "出口 IP",
        "ip_stability": "IP 与上次一致", "timezone": "时区", "locale": "地区",
        "ipv6": "IPv6 关闭", "dns": "DNS 走隧道", "webrtc": "WebRTC",
        "bodyguard": "保镖在线", "rules": "规则置顶",
        "client_language": "客户端语言", "asn": "ASN 属性",
        "ip_purity": "IP 纯净度", "ecosystem": "生态可达性", "dns_leak": "DNS 泄露",
    ]

    private static func state(from raw: String) -> RowState {
        switch raw {
        case "ok": return .ok
        case "warn": return .warn
        case "skip": return .skip
        case "config": return .config
        default: return .fail
        }
    }

    /// `checkdetail --json` 在 stderr 上可能先带一行环境警告；
    /// 只取最后一行以 `{` 开头的文本，避免把警告当成 JSON 整体解码失败。
    static func parseCheckReport(_ output: String) -> CheckReport? {
        guard let line = output.split(separator: "\n").last(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("{")
        }) else { return nil }
        guard let data = String(line).data(using: .utf8),
              let report = try? JSONDecoder().decode(CheckReport.self, from: data),
              report.schema == "claude-switcher-report/2",
              report.protocolVersion == 2 else { return nil }
        return report
    }

    /// 单行预览:只改观感,不参与判定。最终结果由 done 里的全量解析覆盖。
    private func preview(_ line: String) {
        let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let rowName = Self.rowNameMap[parts[0]],
              let idx = rows.firstIndex(where: { $0.name == rowName }) else { return }
        let status = parts[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        switch status.first ?? "" {
        case "ok": rows[idx].state = .ok
        case "warn": rows[idx].state = .warn
        case "skip": rows[idx].state = .skip
        case "config": rows[idx].state = .config
        default: rows[idx].state = .fail
        }
        rows[idx].detail = status.count > 1 ? status[1] : ""
        rechecking.remove(rowName)
    }

    /// 读探测采样。格式:`epoch<TAB>ms<TAB>claude 状态码<TAB>api 状态码`,
    /// 脚本每次检查追加一行。半行/坏行直接丢,不猜。
    func loadRTT() {
        guard let text = try? String(contentsOfFile: rttPath, encoding: .utf8) else {
            rttSamples = []
            return
        }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        let parsed: [RTTSample] = text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 2, let epoch = Double(f[0]), let ms = Int(f[1]) else { return nil }
            let at = Date(timeIntervalSince1970: epoch)
            guard at > cutoff else { return nil }
            return RTTSample(at: at, ms: ms,
                             claudeCode: f.count > 2 ? f[2] : "000",
                             apiCode: f.count > 3 ? f[3] : "000")
        }
        rttSamples = parsed.sorted { $0.at < $1.at }
    }

    /// 读拦截历史。TAB 分隔三列:时间 / 类型 / 原因 —— 和脚本那边一一对应,
    /// 少一列就整条丢掉,宁可少显示也不显示半条错的。
    func loadIncidents() {
        guard let text = try? String(contentsOfFile: incidentsPath, encoding: .utf8) else {
            incidents = []
            return
        }
        let parsed: [Incident] = text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3, !f[2].isEmpty else { return nil }
            return Incident(time: f[0], kind: f[1], reason: f[2])
        }
        incidents = parsed.reversed()
    }

    static func parseUpdateRollbackNotice(_ raw: String) -> String? {
        guard let line = raw.split(separator: "\n").last(where: {
            !String($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return nil }
        let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let fields = parts.count >= 3 && parts[1] == "core" ? parts.dropFirst(2) : parts.dropFirst()
        let reason = fields.joined(separator: "|").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return nil }
        let bounded = reason.count > 240 ? String(reason.prefix(240)) + "…" : reason
        return "上次核心更新被回滚：\(bounded)。点「检查更新」可手动重试；自动更新仍按既定策略检查"
    }

    /// 只读最后一条回滚记录;文件损坏、超限或缺失都清掉旧提示。
    func loadUpdateRollback() {
        updateRollbackNotice = nil
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: updateRollbackPath),
              attrs[.type] as? FileAttributeType == .typeRegular,
              ((attrs[.size] as? NSNumber)?.intValue ?? Int.max) <= 65_536,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: updateRollbackPath)) else { return }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 65_537)
        guard data.count <= 65_536,
              let raw = String(data: data, encoding: .utf8) else { return }
        updateRollbackNotice = Self.parseUpdateRollbackNotice(raw)
    }

    func refresh() {
        guard !isBusy else { return }
        // 用户自己点了重新检查,挂着的启动竞态重查就该撤:再触发就是重复检查。
        startupRacePending?.cancel()
        startupRacePending = nil
        startupRaceHint = ""
        hideAfterSwitch?.cancel()
        // 重新检查前先撤掉旧的守护:否则它会在检查过程中按旧结论把 Claude 关掉。
        stopWatch()
        intercepted = false
        // 熔断的三条事实跟着一起清。不清的话，重新检查通过之后
        // 标题还会挂着「已熔断并关闭 Claude」—— 说的是一件已经过去的事。
        stopWasRunning = nil
        stopStillRunning = nil
        stopReason = ""
        loadIncidents()
        loadRTT()
        loadUpdateRollback()
        isBusy = true
        checkEnvironment { _ in
            self.isBusy = false
            if self.startupUpdateCheckScheduled {
                self.startupUpdateCheckScheduled = false
                if Self.checksUpdatesOnStart { self.checkUpdate(showIfAvailable: true) }
            }
        }
    }

    /// 首查收尾时判定是否启动竞态,满足就提示并调度一次延迟重查。
    /// 条件刻意收窄:只认「首查落定 + 代理内核 ok + 出口身份类有 fail」。
    /// 内核自己都 fail 时重查毫无意义;非首轮的 fail 是真实环境变化,该让用户看。
    func scheduleStartupRaceRetryIfNeeded(firstSettled: Bool) {
        guard firstSettled, !startupRaceHandled else { return }
        let coreOK = rows.first(where: { $0.name == "代理内核" })?.state == .ok
        let failedExits = rows
            .filter { Self.startupRaceExitRows.contains($0.name) && $0.state == .fail }
            .map(\.name)
        guard coreOK, !failedExits.isEmpty else { return }
        startupRaceHandled = true
        let seconds = Int(Self.startupRaceRetryDelay)
        startupRaceHint = "代理可能仍在启动中（\(failedExits.joined(separator: "、"))未通过），\(seconds) 秒后自动重查一次"
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.startupRacePending = nil
            // 到点时用户正在忙(修复/切换/手动重查),这次补查作废,不往忙线上插队。
            guard !self.isBusy else { self.startupRaceHint = ""; return }
            self.startupRaceHint = ""
            self.refresh()
        }
        startupRacePending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startupRaceRetryDelay, execute: work)
    }

    // ---- 运行期巡检 ----
    // 启动门禁只覆盖「拉起那一刻」。用着用着出口被切、代理掉线,Claude 不会自己停,
    // 会拿着错误的出口继续发请求。watch 补的就是这一段:脚本负责判定和关进程,
    // 界面只负责把原因显示出来。
    private var watchActive = false
    private var watchGeneration: UInt64 = 0
    private var watchProcess: Process?

    private func startWatch() {
        guard !watchActive else { return }
        watchGeneration &+= 1
        let generation = watchGeneration
        watchActive = true
        guarding = true
        guardSince = Date()
        lastBeat = nil
        run(["watch", "10", "6"], timeout: 0,
            onLine: { [weak self] line in
                guard let self, self.watchGeneration == generation else { return }
                self.handleWatchLine(line)
            },
            onStart: { [weak self] p in
                guard let self, self.watchGeneration == generation else { return }
                self.watchProcess = p
            }) { [weak self] _ in
            guard let self, self.watchGeneration == generation else { return }
            self.watchActive = false
            self.watchProcess = nil
            self.guarding = false
            self.guardSince = nil
            self.lastBeat = nil
            // stopWatch 会先递增代际,所以能进这里的只可能是当代守护意外退出。
            self.phase = .failed
            if self.banner.isEmpty { self.banner = "巡检已停止，请重新检查" }
        }
    }

    private func handleWatchLine(_ line: String) {
        // 心跳:每跑完一轮巡逻来一次。界面靠它证明「它真的还在守着」,
        // 而不是靠一个自己转的动画假装在守。
        if line.hasPrefix("BEAT:") {
            lastBeat = Date()
            return
        }
        // 脚本在停 Claude 的那一步会报三条事实：熔断时在不在跑、处理完还在不在。
        // 没有这条的老脚本不会发，stopWasRunning 保持 nil，文案自动退回旧说法。
        if line.hasPrefix("KILLSTATE:") {
            let parts = line.dropFirst("KILLSTATE:".count).split(separator: ":")
            if parts.count == 2 {
                stopWasRunning = parts[0] == "1"
                stopStillRunning = parts[1] == "1"
            }
            return
        }
        guard line.hasPrefix("STOP:") else { return }
        let reason = String(line.dropFirst(5))
        stopReason = reason
        watchGeneration &+= 1
        watchActive = false
        guarding = false
        guardSince = nil
        lastBeat = nil
        // 不动 isBusy:巡检停 Claude 与界面上的修复/切换是两条线,
        // 清掉忙碌标记会让 refresh 的互斥失效,可能并发跑出两个检查。
        phase = .failed
        intercepted = true
        lastCheckSummary = "已拦截"
        // 以前这里无条件写「已自动停止 Claude」。脚本其实在停之前就 pgrep 过，
        // 只是没把结果传上来 —— 于是 Claude 没开、或者 pkill 之后还在跑，
        // 界面说的都是同一句。现在按真实结果分三种说法。
        banner = interceptionHeadline(reason: reason)
        // 脚本刚写完这条记录,立刻读回来 —— 界面上的「异常记录」要和日志同步,
        // 不能等下次重新检查才出现。
        loadIncidents()
        // 界面横幅只在窗口开着时有用,而这是「已经在用」的时候出的问题 ——
        // 用户多半没开窗口。必须推一条系统通知,否则等于没提醒。
        notify(title: interceptionShortTitle, body: reason)
    }

    /// 熔断的三种真实结局，一句话说清「Claude 到底关掉没有」。
    /// 旧脚本不发 KILLSTATE，这时退回原来那句中性说法，不假装知道。
    var interceptionShortTitle: String {
        guard let was = stopWasRunning else { return "已自动停止 Claude" }
        if stopStillRunning == true { return "已拦截，但 Claude 没关掉" }
        return was ? "已拦截并关闭 Claude" : "已拦截（Claude 当时没开）"
    }

    private func interceptionHeadline(reason: String) -> String {
        guard let was = stopWasRunning else { return "已自动停止 Claude：\(reason)" }
        if stopStillRunning == true {
            return "已拦截，但 Claude 仍在运行，没能关掉：\(reason)"
        }
        return was
            ? "已拦截并关闭 Claude：\(reason)"
            : "已拦截（拦截时 Claude 没有在运行）：\(reason)"
    }

    /// 拦截提醒。本进程自己发、自己接点击 —— 点它要能回到这个窗口。
    ///
    /// 以前用 `osascript -e 'display notification'`:好处是不受通知授权影响,
    /// 代价是那条通知**点不开** —— 它是 osascript 发的,和本 App 没有绑定关系,
    /// 点了只会消失。用户看到的正是这个:拦截发生了,提醒也弹了,点一下什么都没发生。
    /// 现在走 `Notifier`(本进程自绘的浮层,见那边的注释:系统通知在这台机器上
    /// 一律拒绝授权),点击回调里把主窗口叫回来。
    /// 测试构建不发真提醒 —— 否则每跑一次用例,屏幕上就多一条假拦截。
    private func notify(title: String, body: String) {
        #if CLAUDE_SWITCHER_TESTS
        // 跑一次菜单栏用例,通知中心就多一条「已自动停止 Claude /
        // 出口 IPv4 变了(1.2.3.4 → 5.6.7.8)」—— IP 是夹具里的占位值,
        // 长相却和真拦截一模一样,没人能分出哪条是真事。测试只打日志。
        FileHandle.standardError.write(Data("NOTIFY: \(title) | \(body)\n".utf8))
        #else
        Notifier.shared.post(title: title, body: body)
        #endif
        // 通知是「尽量」,这条路才是「一定」:通知可能被系统拒发(ad-hoc 签名
        // 下必然拒发),而 Dock 图标一跳,用户总有个能点的地方。
        onIntercepted?()
    }

    func stopWatch() {
        watchGeneration &+= 1
        guard watchActive else { return }
        watchActive = false
        guarding = false
        guardSince = nil
        lastBeat = nil
        if let p = watchProcess, p.isRunning {
            let pid = p.processIdentifier
            p.terminate()
            // terminate() 只发 SIGTERM,而 bash 正卡在 sleep 里时不会立刻响应 ——
            // 实测能拖到下一轮(10s)。这期间新起的守护会撞上旧的,两边各拿一份
            // 基线判出口。所以半秒还不停就直接 SIGKILL:旧守护多活一秒都是风险。
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                if p.isRunning { kill(pid, SIGKILL) }
            }
        } else {
            // onStart 是主队列异步回调,极端情况下 stopWatch 会先于它执行,那时
            // watchProcess 还是 nil。按 pidfile 兜底,别让旧守护借着这个空档活下来。
            #if !CLAUDE_SWITCHER_TESTS
            Self.killWatchByPidfile()
            #endif
        }
        watchProcess = nil
    }

    // ---- 代理断开演练 ----
    //
    // 这是**唯一**能证明「代理一断就真的上不了网」的动作。16 项全绿只说明此刻
    // 流量走了代理:代理一旦挂了,请求是走代理失败还是直接裸奔,只有断开才知道。
    // 所以它不能只是一句话 —— 顶上挂一条「没做过演练」的横幅,除了让人焦虑之外
    // 什么也没解决;入口就在这里。
    @Published private(set) var drilling = false
    /// 跑完之后的一句话结果。空串 = 这次会话还没跑过。
    @Published private(set) var drillNote = ""

    func runDrill() {
        guard !drilling else { return }
        drilling = true
        drillNote = ""
        // **必须先把巡检停掉**。演练就是主动让出口消失,TUN 一断,巡检那 10 秒
        // 一轮的探测会连丢三次,按它自己的规则就该「连续失败 = 直接停 Claude」——
        // 用户点一下「复验」,结果 Claude 被自己人杀掉,这是最坏的一种副作用。
        // 演练结束后的 refresh() 会按检查结果重新把守护拉起来。
        stopWatch()
        run(["drill", "--auto", "--yes"], timeout: 240) { [weak self] r in
            guard let self else { return }
            self.drilling = false
            self.drillNote = Self.drillSummary(r)
            self.refresh()
        }
    }

    /// 演练输出的第一句人话。脚本的结论行是 `OK:fail-closed 成立——…` /
    /// `FAIL:fail-closed 不成立——…`,前置条件不满足则是别的 `FAIL:`。
    private static func drillSummary(_ r: CoreResult) -> String {
        if r.output.contains("fail-closed 成立") { return "通过 · 断开后没有任何直连出口" }
        if r.output.contains("fail-closed 不成立") { return "没通过 · 断开后仍有直连出口" }
        for line in r.output.split(separator: "\n") {
            if line.hasPrefix("FAIL:") { return String(line.dropFirst(5)) }
        }
        if r.output.contains("已取消") { return "已取消" }
        return r.succeeded ? "已完成" : "没能完成"
    }

    /// 启动时清理上一个实例留下的巡检。
    ///
    /// 实测(2026-11-19):App 被 SIGTERM 杀掉(比如重新打包前的 pkill)时,
    /// 它起的 `claude-switch.sh watch` 子进程会被 init 收养继续跑 —— 每启动一次
    /// 就多一个守护,三份各自判出口,还会互相把对方当「出口变了」。
    /// 本进程刚起来,pidfile 里那个 pid 只可能来自上一个实例,直接收掉。
    static func killStaleWatcherAtLaunch() {
        #if !CLAUDE_SWITCHER_TESTS
        killWatchByPidfile()
        #endif
    }

    private static func killWatchByPidfile() {
        let path = NSHomeDirectory() + "/.claude-switcher/watch.pid"
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        // pidfile 格式是「pid<TAB>BASE」,取第一段。BASE 用来区分是不是本机的记录。
        let head = raw.split(whereSeparator: { $0 == "\t" || $0 == " " || $0 == "\n" })
            .first.map(String.init) ?? ""
        guard let pid = pid_t(head), pid > 1 else { return }
        // pid 会被复用。杀之前先确认它确实是巡检,而不是恰好拿到同一个号的进程。
        guard isWatchProcess(pid) else { return }
        kill(pid, SIGKILL)
    }

    private static func isWatchProcess(_ pid: pid_t) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", String(pid), "-o", "command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains("claude-switch.sh watch")
    }

    /// 把输出文件里新增的完整行吐出去。半行留在 pending 里等下一次,不猜。
    private static func drain(_ url: URL, offset: inout UInt64, pending: inout Data,
                              emit: @escaping (String) -> Void) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: offset)
        guard let chunk = try? fh.readToEnd(), !chunk.isEmpty else { return }
        offset += UInt64(chunk.count)
        pending.append(chunk)
        while let nl = pending.firstIndex(of: 0x0A) {
            let lineData = pending.subdata(in: pending.startIndex..<nl)
            pending.removeSubrange(pending.startIndex...nl)
            if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
                DispatchQueue.main.async { emit(line) }
            }
        }
    }

    private func coreAvailable() -> Bool {
        FileManager.default.isReadableFile(atPath: core)
    }

    private func coreNeedsSync() -> Bool {
        guard let installer,
              let bundled = try? Data(contentsOf: installer.appendingPathComponent("core/claude-switch.sh")),
              let installed = try? Data(contentsOf: URL(fileURLWithPath: core)) else { return false }
        return installed != bundled
    }

    private func prepareCore(done: @escaping (Bool) -> Void) {
        if !coreAvailable() {
            installBundledCore(done: done)
        } else if coreNeedsSync() {
            installBundledCore(coreOnly: true, done: done)
        } else {
            done(true)
        }
    }

    private func markCoreMissing() {
        coreMissing = true
        installing = false
        bootstrapInFlight = false
        installMessage = ""
        phase = .failed
        lastCheckSummary = "未安装核心脚本"
        banner = installer == nil
            ? "此 App 未内嵌系统组件，请从 Releases 下载完整安装包后重新拖入 Applications。"
            : "系统组件尚未安装，App 将自动安装核心脚本与系统守护。"
        for i in rows.indices {
            rows[i].state = .fail
            rows[i].detail = "未安装核心脚本"
        }
    }

    private func failBundledInstall(_ message: String, coreOnly: Bool = false,
                                    done: @escaping (Bool) -> Void) {
        if coreOnly && coreAvailable() {
            coreMissing = false
            installing = false
            bootstrapInFlight = false
            installMessage = ""
            phase = .failed
            lastCheckSummary = "核心同步失败"
            banner = message
            for i in rows.indices {
                rows[i].state = .fail
                rows[i].detail = "核心同步失败"
            }
        } else {
            markCoreMissing()
            banner = message
        }
        done(false)
    }

    func retryInstallation() {
        guard !isBusy else { return }
        refresh()
    }

    private func installBundledCore(coreOnly: Bool = false, done: @escaping (Bool) -> Void) {
        guard !bootstrapInFlight else { done(false); return }
        guard let installer else {
            markCoreMissing()
            done(false)
            return
        }
        let script = installer.appendingPathComponent("installer/install.command")
        let sums = installer.appendingPathComponent("SHA256SUMS")
        guard FileManager.default.isExecutableFile(atPath: script.path),
              FileManager.default.isReadableFile(atPath: sums.path) else {
            failBundledInstall("内嵌安装内容不完整，请重新下载完整安装包。", coreOnly: coreOnly, done: done)
            return
        }

        bootstrapInFlight = true
        installing = true
        coreMissing = !coreAvailable()
        phase = .checking
        lastCheckSummary = coreOnly ? "同步系统组件" : "安装系统组件"
        banner = ""
        installMessage = "正在校验内嵌安装内容…"
        runCommand("/usr/bin/shasum", ["-a", "256", "-c", "SHA256SUMS"],
                   timeout: 30, directory: installer) { result in
            guard result.succeeded else {
                self.failBundledInstall("内嵌安装内容校验失败，已停止安装；请重新下载完整安装包。",
                                        coreOnly: coreOnly, done: done)
                return
            }
            self.installMessage = coreOnly ? "正在同步核心脚本…" : "正在安装核心脚本与系统守护…"
            let arguments = coreOnly ? ["--from-app", "--core-only"] : ["--from-app"]
            self.runCommand("/bin/bash", [script.path] + arguments, timeout: self.installTimeout,
                            onLine: { line in
                let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                self.installMessage = String(text.prefix(240))
            }) { installed in
                guard installed.succeeded else {
                    let detail = installed.output.split(separator: "\n").last.map(String.init) ?? "未知错误"
                    let prefix = coreOnly ? "核心同步失败" : "系统组件安装失败"
                    self.failBundledInstall("\(prefix)：\(detail)", coreOnly: coreOnly, done: done)
                    return
                }
                guard self.coreAvailable() else {
                    let message = coreOnly
                        ? "核心同步失败：安装器已结束，但核心脚本仍不可用。"
                        : "系统组件安装失败：安装器已结束，但核心脚本仍不存在。"
                    self.failBundledInstall(message, coreOnly: coreOnly, done: done)
                    return
                }
                self.installing = false
                self.bootstrapInFlight = false
                self.coreMissing = false
                self.installMessage = ""
                self.checkEnvironment(done: done)
            }
        }
    }

    func refreshAccountStatus() {
        // 菜单展开时只读取本地账号状态，不触发网络审计；启动审计优先。
        guard started, !isBusy else { return }
        isBusy = true
        run(["status"], timeout: checkTimeout) { result in
            self.updateStatus(result)
            self.isBusy = false
        }
    }

    /// 跟踪 Claude 的运行态。桌面版靠 NSWorkspace 的启停通知，不轮询进程表 ——
    /// 界面每次刷新都 pgrep 一遍，代价比收益大。
    ///
    /// 终端里的 Claude Code 没有启停通知可订阅，只能低频轮询：5 秒一次，
    /// 命中缓存后只跑一条 sh（约 2ms）。代价换来的是「终端里开着 claude 时
    /// 槽位卡不再写未运行」—— 原来只查桌面版 bundle id，CLI 完全隐形。
    func trackClaudeProcess() {
        claudeRunning = Self.isClaudeRunning()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                let running = Self.isClaudeRunning()
                guard running != self.claudeRunning else { return }
                self.claudeRunning = running
            }
        }
        #if !CLAUDE_SWITCHER_TESTS
        cliPollTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let running = Self.isClaudeRunning()
            guard running != self.claudeRunning else { return }
            self.claudeRunning = running
        }
        #endif
    }

    static func isClaudeRunning() -> Bool {
        if NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == "com.anthropic.claudefordesktop"
        }) { return true }
        #if CLAUDE_SWITCHER_TESTS
        // 测试进程里不该去问真实进程表：开发机上开着 claude 就会让用例飘。
        return false
        #else
        return claudeCLIRunning()
        #endif
    }

    /// 三种装法都要认：原生二进制（brew / ~/.local/bin，argv[0] 就叫 claude）、
    /// 老 npm 包的 cli.js、以及 @anthropic-ai/claude-code。
    /// 结果缓存 2 秒 —— 这个函数会被视图求值调用，不能每次都 fork。
    private static var cliProbeAt = Date.distantPast
    private static var cliProbeValue = false

    static func claudeCLIRunning() -> Bool {
        let now = Date()
        if now.timeIntervalSince(cliProbeAt) < 2 { return cliProbeValue }
        cliProbeAt = now
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/bin/sh")
        // 桌面版内嵌的 Claude Code 进程名也叫 claude(命令行里带 App Support 下的
        // claude-code-fixed 路径)。它不是终端 CLI:混进判据会让槽位卡在退出桌面后
        // 仍显示「运行中」。口径与核心 claude_cli_pids 一致,两处必须一起改。
        probe.arguments = ["-c",
            "a=$( { pgrep -x claude; pgrep -f claude-code/cli.js;"
            + " pgrep -f @anthropic-ai/claude-code; } 2>/dev/null | sort -u | tr '\\n' ' ');"
            + " case \"$a\" in ''|' ') exit 1;; esac;"
            + " s=$(pgrep -f 'Library/Application Support/Claude/claude-code-fixed/'"
            + " 2>/dev/null | sort -u | tr '\\n' ' ');"
            + " for p in $a; do case \" $s \" in *\" $p \"*) continue;; esac; exit 0; done;"
            + " exit 1"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do { try probe.run() } catch {
            cliProbeValue = false
            return false
        }
        probe.waitUntilExit()
        cliProbeValue = probe.terminationStatus == 0
        return cliProbeValue
    }

    #if CLAUDE_SWITCHER_TESTS
    /// 测试用：直接设定运行态。测试进程里没有 Claude，靠监听永远拿不到 true。
    func setClaudeRunningForTest(_ value: Bool) { claudeRunning = value }
    /// 测试用：直接灌一份扫描报告键值，验证门禁按钮与固定节点分支，不必真跑内核。
    func setNodeScanInfoForTest(_ info: [String: String]) { nodeScanInfo = info }
    #endif

    private func checkEnvironment(done: @escaping (Bool) -> Void) {
        prepareCore { ready in
            guard ready else { done(false); return }
            self.coreMissing = false
            self.phase = .checking
            self.lastCheckSummary = "检查中"
            self.banner = ""
            self.note = ""
            // 新的一轮检查开始,上一轮修复回执就该退场了。
            self.fixStates = [:]
            // 保留上一轮结果,只标记「这一轮还没回来」。清空的话,16 行会先集体
            // 变灰、行高骤降、窗口跟着抽一下,再一行行长回来 —— 这就是「不直觉」。
            self.rechecking = Set(self.rows.map(\.name))
            // 新核心优先给 JSON;旧核心要么忽略参数继续吐文本,要么以退出码 2
            // 甩 usage。前者直接复用同一份输出，后者才补跑一次文本命令。
            self.run(["checkdetail", "--json"], timeout: self.checkTimeout, onLine: { line in
                self.preview(line)
            }) { result in
                if result.succeeded, let report = Self.parseCheckReport(result.output) {
                    self.apply(report: report, done: done)
                    return
                }
                if !result.succeeded, Self.isStaleCheckDetail(result.output) {
                    self.run(["checkdetail"], timeout: self.checkTimeout, onLine: { line in
                        self.preview(line)
                    }) { fallback in
                        self.finishTextCheck(fallback, done: done)
                    }
                    return
                }
                // 旧核心忽略 --json 时输出仍是文本；JSON 解析失败不等于检查失败，
                // 真正失败由 result.succeeded 和逐行状态决定。
                self.finishTextCheck(result, done: done)
            }
        }
    }

    private static func isStaleCheckDetail(_ output: String) -> Bool {
        output.contains("退出码 2")
            && (output.contains("用法:") || output.contains("未知命令"))
    }

    /// JSON 报告路径。只按稳定 ID 匹配；未知项忽略，缺项/重复/verdict 不成立
    /// 都拦启动。尤其是全部 skip 时，verdict 是 incomplete —— 「没有失败」
    /// 不等于「验过了」，不能因为 matched 16/16 就放行。
    private func apply(report: CheckReport, done: @escaping (Bool) -> Void) {
        var allOk = report.verdict == "established"
        // 缺字段 = 旧核心,按未验证处理;不能因为读不到就当成通过。
        failClosedStatus = report.failClosed?.status ?? "unverified"
        failClosedAt = report.failClosed?.checkedAt.flatMap(Self.parseReportTime)
        var matched = Set<Int>()
        var configRows: [String] = []
        var failedRows: [String] = []
        for item in report.checks where item.known != false {
            guard let rowName = Self.reportRowMap[item.id],
                  let idx = rows.firstIndex(where: { $0.name == rowName }) else { continue }
            guard matched.insert(idx).inserted else {
                allOk = false
                continue
            }
            let state = Self.state(from: item.state)
            rows[idx].state = state
            let detail = item.detail.flatMap { $0.isEmpty ? nil : $0 } ?? item.evidence ?? ""
            rows[idx].detail = detail
            switch state {
            case .config:
                allOk = false
                configRows.append(rows[idx].name)
            case .fail:
                allOk = false
                failedRows.append(rows[idx].name)
            default:
                break
            }
        }
        // 报告缺项时上一轮的绿勾不能继续挂着。这里直接标 fail，
        // 和文本路径“输出不完整”一样 fail-closed。
        for i in rows.indices where !matched.contains(i) {
            rows[i].state = .fail
            rows[i].detail = "检查报告缺少这一项"
            allOk = false
        }
        let summary = report.summary
        let duplicates = summary?.duplicates ?? []
        let missing = summary?.missing ?? []
        let missingCritical = summary?.missingCritical ?? []
        if !duplicates.isEmpty {
            banner = "检测报告存在重复项，请重新检查"
        } else if !missing.isEmpty || !missingCritical.isEmpty || matched.count != rows.count {
            banner = "检测报告不完整(\(matched.count)/\(rows.count))，请点重新检查"
        } else if !failedRows.isEmpty {
            banner = "未通过：\(failedRows.joined(separator: "、"))。按行内提示处理后重试"
        } else if !configRows.isEmpty {
            banner = "环境没配好：\(configRows.joined(separator: "、"))。点「一键修复」补齐后重新检查"
        } else if report.verdict != "established" {
            banner = "检查结论未建立：没有任何项目被真正验证。请重新检查"
        }
        let passed = allOk && matched.count == rows.count && report.verdict == "established"
        finishCheck(passed: passed, configRows: configRows, failedRows: failedRows,
                    reportBacked: true, done: done)
    }

    /// 文本兼容路径。旧核心忽略 --json 时也走这里，所以不能把文本解析删掉。
    private func finishTextCheck(_ result: CoreResult, done: @escaping (Bool) -> Void) {
        var allOk = result.succeeded
        // 文本回退路径拿不到 fail-closed 证据(旧核心不报)。按未验证处理,
        // 不能沉默 —— 「读不到」和「验过了」是两件事。
        failClosedStatus = "unverified"
        failClosedAt = nil
        var matched = Set<Int>()
        var duplicated = false
        // 「没配好」和「不安全」要分开说:两者都拦启动(没验证过不能当验证通过),
        // 但用户该做的事完全不同 —— 前者去补配置,后者去修环境。
        var configRows: [String] = []
        var failedRows: [String] = []
        let keyMap = Self.rowNameMap
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, let rowName = keyMap[parts[0]],
                  let idx = rows.firstIndex(where: { $0.name == rowName }) else { continue }
            // 重复行不能补齐缺失项，也不能用后来的 ok 覆盖先前的 fail。
            guard matched.insert(idx).inserted else { allOk = false; duplicated = true; continue }
            let status = parts[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            switch status.first ?? "" {
            case "ok": rows[idx].state = .ok
            case "warn": rows[idx].state = .warn
            case "skip": rows[idx].state = .skip
            case "config":
                // 环境层没配好。仍然算未通过,但归到「待配置」而不是「不安全」。
                rows[idx].state = .config
                allOk = false
                configRows.append(rows[idx].name)
            default:
                rows[idx].state = .fail
                allOk = false
                failedRows.append(rows[idx].name)
            }
            rows[idx].detail = status.count > 1 ? status[1] : ""
        }
        if !result.succeeded {
            banner = result.output.isEmpty ? "核心脚本执行失败" : result.output
            // 脚本整体失败时每一行都没有可信结论。这时候还留着上一轮的绿勾
            // 就是在骗人 —— 对一个门禁工具,「不知道」必须显示成「不知道」。
            for i in rows.indices {
                rows[i].state = .fail
                rows[i].detail = "核心脚本执行失败"
            }
        } else if duplicated {
            banner = "检测输出存在重复项，请重新检查"
        } else if matched.count != rows.count {
            banner = "检测输出不完整(\(matched.count)/\(rows.count))，请点重新检查"
        } else if !failedRows.isEmpty {
            // 真正的安全项不达标:说清是哪几项,再给唯一的下一步。
            banner = "未通过：\(failedRows.joined(separator: "、"))。按行内提示处理后重试"
        } else if !configRows.isEmpty {
            // 配置没就绪:不要说成「不安全」,否则用户会去修环境而不是补配置。
            banner = "环境没配好：\(configRows.joined(separator: "、"))。点「一键修复」补齐后重新检查"
        }
        let passed = allOk && matched.count == rows.count
        finishCheck(passed: passed, configRows: configRows, failedRows: failedRows,
                    reportBacked: false, done: done)
    }

    /// 两条解析路径汇合后的共用收尾:巡检、摘要、账号状态。
    private func finishCheck(passed: Bool, configRows: [String], failedRows: [String],
                             reportBacked: Bool, done: @escaping (Bool) -> Void) {
        // 先记下「这是不是首轮落定」:下一行就会把 hasSettledOnce 置真,
        // 启动竞态判定要的是查之前的状态,不是收尾之后的状态。
        let firstSettled = !hasSettledOnce
        // 通过之后才开守护;不通过时把旧的撤掉,免得它拿旧结论继续放行。
        if passed { startWatch() } else { stopWatch() }
        lastCheckSummary = passed
            ? (rows.contains { $0.state == .warn }
                ? "有警告"
                : (rows.contains { $0.state == .skip } ? "通过（含跳过）" : "通过"))
            : (failedRows.isEmpty && !configRows.isEmpty ? "待配置" : "失败")
        run(["get-client"], timeout: checkTimeout) { clientResult in
            self.updateClient(clientResult)
            self.run(["status"], timeout: self.checkTimeout) { status in
                let statusOK = self.updateStatus(status)
                if !statusOK {
                    // 只在还没有失败原因时才用「读不到账号状态」兜底。
                    // 检查超时/脚本失败已经把真正的原因写进 banner,
                    // 用这条盖掉会让用户看到与事实无关的提示。
                    if self.banner.isEmpty {
                        self.banner = "无法读取账号状态，请重新检查"
                    }
                    self.lastCheckSummary = "失败"
                }
                // 只有 JSON 报告能签发租约；旧核心的文本回退没有 last-report.json，
                // 不能强行卡住它。租约失败就是启动失败，不能把“检查通过”留在屏上。
                if passed && statusOK && reportBacked {
                    self.run(["lease"], timeout: 5) { lease in
                        if lease.succeeded {
                            self.phase = .ready
                            self.rechecking = []
                            self.hasSettledOnce = true
                            self.loadRTT()
                            done(true)
                        } else {
                            self.phase = .failed
                            self.lastCheckSummary = "失败"
                            self.banner = "启动租约签发失败：\(Self.failureLine(lease.output))"
                            self.rechecking = []
                            self.hasSettledOnce = true
                            done(false)
                        }
                    }
                    return
                }
                self.phase = passed && statusOK ? .ready : .failed
                // 收尾时兜底清空:输出缺行时那些项会一直挂着转圈,
                // 界面看起来像永远没查完。
                self.rechecking = []
                self.hasSettledOnce = true
                // 首查撞上代理启动窗口期(出口 fail、内核 ok):提示 + 延迟补查一次。
                self.scheduleStartupRaceRetryIfNeeded(firstSettled: firstSettled)
                // 这一轮刚往 rtt.log 追加了一条采样,顺手读回来 ——
                // 不读的话洞察窗要等下次刷新才看到新点。
                self.loadRTT()
                done(passed && statusOK)
            }
        }
    }

    @discardableResult
    private func updateStatus(_ result: CoreResult) -> Bool {
        let fields = result.output.split(whereSeparator: { $0.isWhitespace }).reduce(into: [String: String]()) { values, field in
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { values[pair[0]] = pair[1] }
        }
        func reset() -> Bool {
            current = "未知"; archived = []; stamps = [:]; cliStamps = [:]
            return false
        }
        guard result.succeeded, let account = fields["current"],
              account == "none" || Self.allSlots.contains(account) else {
            return reset()
        }
        var known = Set<String>()
        if let list = fields["accounts"] {
            if list != "none" {
                for piece in list.split(separator: ",", omittingEmptySubsequences: true) {
                    let letter = String(piece)
                    guard Self.allSlots.contains(letter) else { return reset() }
                    known.insert(letter)
                }
            }
        } else {
            // 旧版核心只输出 current/hasA/hasB,继续兼容已安装的旧脚本。
            for letter in ["A", "B"] {
                guard let flag = fields["has\(letter)"], ["0", "1"].contains(flag) else { return reset() }
                if flag == "1" { known.insert(letter) }
            }
        }
        var parsed: [String: AccountStamp] = [:]
        for letter in Self.allSlots {
            guard let raw = fields["acc\(letter)"] else { continue }
            let parts = raw.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return reset() }
            parsed[letter] = AccountStamp(size: String(parts[0]), date: String(parts[1]))
        }
        // CLI 存档是可选字段：老脚本不输出，缺了就当没有，不能因此判 status 失败。
        var cli: [String: AccountStamp] = [:]
        for letter in Self.allSlots {
            guard let raw = fields["cli\(letter)"] else { continue }
            let parts = raw.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
            cli[letter] = AccountStamp(size: String(parts[0]), date: String(parts[1]))
        }
        current = account == "none" ? "未初始化" : account
        stamps = parsed
        cliStamps = cli
        archived = known
        // 卡片列表跟着归档状态走:已有的每个槽位一张卡,再加一张空位卡。
        // 空位取「第一个没用过的字母」—— 用户按顺序建,不会出现 B 空着却先建 D。
        var visible = Self.allSlots.filter { known.contains($0) || $0 == account }
        if let free = Self.allSlots.first(where: { !visible.contains($0) }) {
            visible.append(free)
        }
        letters = visible.sorted()
        // 登录态要跟着切槽位/归档变化重算：切完之后实时档案换了一份，
        // 「当前槽位」的会话有效性也就换了。
        refreshSlotLogin()
        // 绑定是显示需求，跟着账号状态一起刷新：命令行里刚 `slot-node set`
        // 完，界面重开/重新检查一次就该看见，不必重启 App。
        loadSlotNodes()
        return true
    }

    /// 槽位上限由核心脚本决定:A–H 共 8 个(见 core/claude-switch.sh 的 SLOTS)。
    /// 原来这里和核心都写死四个 —— 槽位是一份几百兆的归档,想加第五个就得先删一个。
    static let allSlots = ["A", "B", "C", "D", "E", "F", "G", "H"]

    /// 界面上摆出来的卡 = 已归档的槽位 + 一个空位。
    ///
    /// 只列已归档的,看不到「还能再加一个」;把 A–H 八张全铺出来,又变成一屏空卡。
    /// 所以永远只多给一个空位:点它就在那个字母上开新槽,建完自然出现下一个空位。
    @Published private(set) var letters: [String] = ["A", "B", "C", "D"]

    // MARK: - 槽位登录态
    //
    // 只读 Claude 桌面版那份 Chromium Cookies 库里的**会话 cookie 名字与过期时间**，
    // 不解密内容、不碰 token。回答的是一个问题：「切过去还要不要重新登录」。
    //
    // 为什么不放进核心脚本：脚本的输出契约（current/accounts/accX）是给窗口、安装器、
    // 更新链路共用的，加字段要同步改 SHA256SUMS、旧版兼容分支和一堆测试。
    // 这件事纯粹是界面的显示需求，就在界面里做。

    /// 「当前槽位」要看实时档案，其余槽位看各自的存档副本。
    /// 切槽位的动作就是把存档整份拷到实时目录，所以两边结构一致。
    static func cookiesPath(for letter: String, current: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if letter == current {
            return home.appendingPathComponent("Library/Application Support/Claude/Cookies").path
        }
        return home.appendingPathComponent(".claude-switcher/accounts/\(letter)/Cookies").path
    }

    /// Chromium 把过期时间存成「1601-01-01 起算的微秒数」。
    private static let chromiumEpochOffset: Double = 11_644_473_600

    static func probeSlotLogin(_ letter: String, current: String) -> SlotLogin {
        let primary = cookiesPath(for: letter, current: current)
        let fallback: String? = letter == current
            ? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude-switcher/accounts/\(letter)/Cookies").path
            : nil
        if let state = readLogin(from: primary) { return state }
        // 实时档案读不出来（Claude 正在写、库被锁）时退回存档副本 ——
        // 比直接报「未知」有用，而且存档副本就是上次切换时的那份，
        // 对「要不要重新登录」这个问题通常仍然成立。
        if let fallback, let state = readLogin(from: fallback) { return state }
        return .unknown
    }

    /// 读不出来返回 nil（调用方据此降级），读得出来返回确定的状态。
    private static func readLogin(from path: String) -> SlotLogin? {
        guard FileManager.default.isReadableFile(atPath: path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [
            "-readonly", path,
            "select count(*), coalesce(max(expires_utc),0) from cookies where name like 'sessionKey%';",
        ]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "|")
        guard parts.count == 2, let count = Int(parts[0]), let raw = Double(parts[1]) else { return nil }
        guard count > 0 else { return .loggedOut }
        // 0 = 会话级 cookie（关掉 Claude 就没了，但此刻确实有效）。
        guard raw > 0 else { return .loggedIn }
        let expires = Date(timeIntervalSince1970: raw / 1_000_000 - chromiumEpochOffset)
        return expires > Date() ? .loggedIn : .expired
    }

    func refreshSlotLogin() {
        let current = self.current
        guard current != "?" else { return }
        DispatchQueue.global(qos: .utility).async {
            var map: [String: SlotLogin] = [:]
            for letter in Self.allSlots {
                map[letter] = Self.probeSlotLogin(letter, current: current)
            }
            DispatchQueue.main.async { self.slotLogin = map }
        }
    }

    /// 脚本真的能自动处理的检查项。不在这个集合里的(出口 IP、IP 一致性、
    /// ASN、生态可达性)只能靠人换节点/换线路,给按钮等于给假承诺。
    ///
    /// 「DNS 走隧道」曾经在这个集合里,但 fix() 那一段只刷了解析缓存、不改解析路径,
    /// 它自己打印的就是「一键修复改不了这项」。界面给按钮、hero 还写「点修复即可」,
    /// 用户点完只会拿到一句修不了 —— 承诺和能力对不上。现在移出可修清单,
    /// 改由检查项自己的 detail 写明「去客户端把 DNS 设为隧道/DoH」。
    /// DNS 泄露与 DNS 走隧道是两项:前者能写托管修复块,后者仍需用户改客户端。
    static let fixableNames: Set<String> = [
        "代理内核", "TUN 网卡", "时区", "地区", "IPv6 关闭",
        "WebRTC", "保镖在线", "规则置顶", "客户端语言", "DNS 泄露",
    ]

    /// 修不了、但换节点/换线路就能解决的项。剩下的那些(DNS 没走隧道)得去
    /// 客户端改设置,笼统写成「换节点」会把用户支到错的方向。
    static let nodeBoundNames: Set<String> = [
        "ASN 属性", "IP 纯净度", "IP 与上次一致", "生态可达性",
    ]


    private func updateClient(_ result: CoreResult) {
        guard result.succeeded else { return }
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 && parts[0] == "client" {
                currentClient = parts[1]
            }
        }
    }

    /// 从 node-scan 的输出里抠 `KEY=VALUE`。纯函数,便于模型测试直接喂文本。
    /// 扫描命令同时把这段写进报告文件,所以这里和 checkdetail 读的是同一套口径。
    static func parseNodeScan(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            if key.hasPrefix("EPOCH") || key.hasPrefix("GROUP") || key.hasPrefix("SELECTOR")
                || key.hasPrefix("CURRENT") || key.hasPrefix("BEST") || key.hasPrefix("DELTA")
                || key.hasPrefix("GATE") || key.hasPrefix("CANDIDATES")
                || key.hasPrefix("UNIQUE_IPS") || key.hasPrefix("UNKNOWN")
                || key.hasPrefix("ELIGIBLE") || key.hasPrefix("PREFERRED")
                || key.hasPrefix("SCAN_TIME")
                || key.hasPrefix("APPLY") || key.hasPrefix("APPLIED") {
                result[key] = String(parts[1])
            }
        }
        return result
    }

    /// 旧核心不认识 `node-scan` / `slot-node`:`run` 会把退出码 2 和脚本打印的
    /// 那行 usage 一起塞进 output。命中就别再当普通扫描失败处理。
    /// 注意 v1.7.1 的 `update` 指向旧上游仓库，升级必须走新仓库，见 upgrade-core.sh。
    static func isStaleCore(_ output: String) -> Bool {
        guard output.contains("退出码 2") else { return false }
        return output.contains("用法: claude-switch.sh")
            || output.contains("未知命令: node-scan")
            || output.contains("未知命令: slot-node")
    }

    /// 界面里所有「升级核心脚本」入口共用这一条，别在面板和文案里各写一份慢慢漂移。
    static let upgradeCoreCommand =
        "bash <(curl -fsSL https://raw.githubusercontent.com/huanfine/claude-switcher/main/scripts/upgrade-core.sh)"

    static let staleCoreHelp = """
    核心脚本版本过旧，不认识节点扫描命令。

    常见原因：只装了「仅 App」的 DMG/ZIP，没有同步更新核心脚本，或旧版脚本的
    自动更新仍指向原上游仓库（拉不到本仓库的新版）。

    修复：在终端执行下面这一行（会先校验 SHA256、备份旧脚本、再自检，失败自动回滚）：

    \(upgradeCoreCommand)

    完成后回到本界面点「重新检查」。
    """

    /// `TOPn=叶子|分数|出口IP|判据|说明` —— 报告里按分数排好的前三名。
    /// 只认 TOP 行，不把 BEST 混进来：BEST 是「值得换」的结论，未必是全部候选。
    static func parseNodeCandidates(_ output: String) -> [NodeCandidate] {
        var out: [NodeCandidate] = []
        var seen = Set<String>()
        for line in output.split(separator: "\n") {
            guard line.hasPrefix("TOP") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let fields = parts[1].split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2 else { continue }
            let leaf = String(fields[0])
            let score = String(fields[1])
            guard !leaf.isEmpty, seen.insert(leaf).inserted else { continue }
            out.append(NodeCandidate(leaf: leaf, score: score))
        }
        return out
    }

    // MARK: - 槽位 ↔ 节点绑定

    /// 与 core/claude-switch.sh 的 `SLOT_NODE_DIR="$BASE/slot-node"` 同一处。
    /// 这里读、脚本写；两边各自拼路径，改一边必须改另一边（tests/test_node_scan.py 盯着）。
    static var slotNodeDir: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude-switcher/slot-node").path
    }
    /// 生产走上面的固定路径；测试把它指到夹具目录，免得读到本机真实绑定。
    var slotNodeRoot: String = VM.slotNodeDir

    /// 把四个绑定文件读回来。文件格式 selector<TAB>leaf<TAB>epoch，
    /// 由核心脚本写；这里只取第二个字段，坏行/半行直接跳过。
    func loadSlotNodes() {
        var found: [String: String] = [:]
        for letter in Self.allSlots {
            let path = "\(slotNodeRoot)/\(letter)"
            guard let text = try? String(contentsOfFile: path, encoding: .utf8),
                  let line = text.split(separator: "\n").first else { continue }
            let leaf = Self.parseSlotNode(String(line))
            if !leaf.isEmpty { found[letter] = leaf }
        }
        slotNodes = found
    }

    /// 给槽位声明「就走这条线」。不改当前出口，也不切账号 ——
    /// 真正换线路发生在下次切到这个槽位时（optimizeNodeForSwitch）。
    func bindSlotNode(_ slot: String, leaf: String) {
        guard !isBusy, !leaf.isEmpty, Self.allSlots.contains(slot), coreAvailable() else { return }
        run(["slot-node", "set", slot, leaf], timeout: 15) { [weak self] result in
            guard let self else { return }
            guard result.succeeded, !result.output.contains("FAIL:") else {
                self.note = "绑定失败：\(Self.failureLine(result.output))"
                return
            }
            self.loadSlotNodes()
            self.note = "账号\(slot) 已绑定 \(leaf)，下次切到它会先换这条出口"
        }
    }

    func clearSlotNode(_ slot: String) {
        guard !isBusy, Self.allSlots.contains(slot), coreAvailable() else { return }
        run(["slot-node", "clear", slot], timeout: 15) { [weak self] result in
            guard let self else { return }
            guard result.succeeded, !result.output.contains("FAIL:") else {
                self.note = "解除绑定失败：\(Self.failureLine(result.output))"
                return
            }
            self.loadSlotNodes()
            self.note = "账号\(slot) 已解除节点绑定，切过去时改由本次扫描决定"
        }
    }

    /// 结论后面必须挂得上证据,不能只丢一句「没有更优节点」却看不到扫了什么。
    /// 旧格式报告缺字段时逐项省略 —— 拿 0 冒充实测值比没有数字更糟。
    /// 格式与 core/claude-switch.sh 的 checkdetail 第 16 项保持一致。
    static func nodeScanEvidence(_ info: [String: String]) -> String {
        var parts: [String] = []
        for (key, suffix) in [("CANDIDATES", " 候选"), ("UNIQUE_IPS", " 出口"), ("ELIGIBLE", " 合格")] {
            if let v = info[key], !v.isEmpty { parts.append(v + suffix) }
        }
        var out = ""
        if !parts.isEmpty { out += " · " + parts.joined(separator: "/") }
        if let v = info["CURRENT_SCORE"], !v.isEmpty { out += " · 当前 \(v) 分" }
        if let v = info["SCAN_TIME"], !v.isEmpty { out += " · \(v) 扫描" }
        return out
    }

    /// 脚本 stdout 末尾那段 KEY=VALUE 是给 App 解析的,不是给用户读的。
    /// 面板里混着十几行英文键,人话报告反而被挤到上面看不见。
    static func displayableNodeReport(_ output: String) -> String {
        let human: String
        if let marker = output.range(of: "--- 报告键值 ---") {
            human = String(output[..<marker.lowerBound])
        } else {
            human = output
        }
        return human.split(separator: "\n")
            .filter { !$0.hasPrefix("APPLY=") && !$0.hasPrefix("APPLIED=") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 「更优节点」检查行已撤下(2026-11-24 换成 DNS泄露),本函数不再有
    /// 落行目标 —— guard 空转,扫描结论由报告面板(NodeScanSheet)承载。
    /// 保留函数本身:switch 链路与菜单入口仍在调用,refresh() 的代价说明
    /// (撤巡检、整轮重查)仍然成立。
    func applyNodeScan(_ info: [String: String]) {
        guard let idx = rows.firstIndex(where: { $0.name == "更优节点" }) else { return }
        let best = info["BEST"] ?? ""
        let pref = info["PREFERRED"] ?? ""
        // 优先级和 checkdetail 完全一致,否则同一屏两处会给出不同结论。
        // 提示必须和 checkdetail 的同名分支说同一件事。auto-ok 时面板里
        // 真有「应用最优节点」按钮,再叫用户「到客户端自己切」等于把新能力
        // 藏起来;反过来 report-only 时不该许诺一个不会出现的按钮。
        let autoOK = info["GATE"] == "auto-ok"
        if info["PREFERRED_MATCH"] == "0" && !pref.isEmpty {
            rows[idx].state = .warn
            rows[idx].detail = "已偏离固定出口 \(pref) · 点「扫描候选出口」重新应用"
        } else if info["PREFERRED_MATCH"] == "1" && !pref.isEmpty {
            rows[idx].state = .ok
            rows[idx].detail = "已固定在 \(pref) · 后续检查都基于这条线路"
        } else if !best.isEmpty, let delta = Int(info["DELTA"] ?? "") {
            rows[idx].state = .warn
            let hint = autoOK ? "点「扫描候选出口」→「切换到该出口」自动切换" : "到客户端手动切换"
            rows[idx].detail = "有更干净的节点 \(best)(\(info["BEST_SCORE"] ?? "?") 分,比当前高 \(delta) 分) · \(hint)"
                + Self.nodeScanEvidence(info)
        } else if info["ELIGIBLE"] == "0" {
            rows[idx].state = .skip
            rows[idx].detail = "没有过硬门槛的候选节点 · 保持当前线路" + Self.nodeScanEvidence(info)
        } else {
            rows[idx].state = .ok
            rows[idx].detail = "过硬门槛内没有更优节点" + Self.nodeScanEvidence(info)
        }
    }

    func scanNodes() {
        guard !nodeScanBusy, coreAvailable() else { return }
        nodeScanBusy = true
        // 3 个并发的纯净度查询各要 ~6s,加上内核枚举与配置解析实测 13s;
        // 给 90s,比 check 的 45s 宽,但不允许无限等。
        run(["node-scan"], timeout: 90) { [weak self] result in
            guard let self else { return }
            self.nodeScanBusy = false
            if result.succeeded {
                // 先拿完整 stdout 解析,再把人话部分留给用户看。
                let info = Self.parseNodeScan(result.output)
                self.nodeScanInfo = info
                self.nodeCandidates = Self.parseNodeCandidates(result.output)
                self.applyNodeScan(info)
                self.nodeScanReport = Self.displayableNodeReport(result.output)
                self.coreOutdated = false
            } else if Self.isStaleCore(result.output) {
                self.coreOutdated = true
                self.nodeScanReport = Self.staleCoreHelp
                self.banner = "核心脚本版本过旧，需要先更新"
            } else {
                self.nodeScanReport = "扫描失败：\(result.output.isEmpty ? "脚本没有返回结果" : result.output)"
            }
            self.showNodeScan = true
        }
    }

    /// 应用最优节点。守护由 App 自己停/起:脚本去杀 App 持有的 watch 进程,
    /// 会被当成「守护意外退出」误报成假故障。
    func applyBestNode() {
        guard canApplyBestNode, !isBusy, !nodeScanBusy, coreAvailable() else { return }
        isBusy = true
        stopWatch()
        run(["node-apply"], timeout: 120) { [weak self] result in
            guard let self else { return }
            self.nodeScanReport = Self.displayableNodeReport(result.output)
            if result.succeeded {
                let info = Self.parseNodeScan(result.output)
                self.nodeScanInfo = info
                self.nodeCandidates = Self.parseNodeCandidates(result.output)
                self.applyNodeScan(info)
            }
            // 无论切换成功与否都重新完整检查:通过会自动 startWatch(),
            // 不通过就保持停守护。切完线路到底过没过,必须重新实测再说。
            self.checkEnvironment { _ in
                self.isBusy = false
                self.showNodeScan = true
            }
        }
    }

    func loadCheckConfig() {
        guard !settingsBusy, coreAvailable() else { return }
        settingsBusy = true
        settingsMessage = "正在读取设置…"
        run(["get-check-config"]) { result in
            self.settingsBusy = false
            guard result.succeeded,
                  let data = result.output.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let config = object as? [String: Any],
                  let disabled = config["disabled"] as? [String],
                  let allow = config["allowOptionalFailures"] as? Bool,
                  let logging = config["logging"] as? Bool,
                  Set(disabled).count == disabled.count,
                  disabled.allSatisfy({ name in Self.optionalChecks.contains { $0.key == name } }) else {
                self.settingsMessage = "读取检查设置失败，请恢复默认后重试"
                return
            }
            self.disabledChecks = Set(disabled)
            self.allowOptionalFailures = allow
            self.loggingEnabled = logging
            self.appAutoUpdate = (config["app_auto_update"] as? Bool) ?? true
            // strict 是可选项：老核心不回这个字段，读不到就当空，不能因此判整份配置无效。
            let strict = (config["strict"] as? [String]) ?? []
            self.strictChecks = Set(strict.filter { name in
                Self.optionalChecks.contains { $0.key == name }
            })
            self.settingsMessage = ""
        }
    }

    func saveCheckConfig() {
        guard !isBusy, !settingsBusy, coreAvailable() else { return }
        let allowed = Set(Self.optionalChecks.map { $0.key })
        guard disabledChecks.isSubset(of: allowed) else {
            settingsMessage = "包含不允许关闭的安全检查"
            return
        }
        let config: [String: Any] = [
            "disabled": Self.optionalChecks.map { $0.key }.filter { disabledChecks.contains($0) },
            "allowOptionalFailures": allowOptionalFailures,
            "logging": loggingEnabled,
            // 原样带回：关掉一项和把它设成硬门槛是两件事，不能互相吞掉；
            // 漏掉这一行等于每次保存都把安全基线清空一次。
            "strict": Self.optionalChecks.map { $0.key }.filter { strictChecks.contains($0) },
            // app_auto_update 缺省 true(核心 DEFAULTS 同值):保存不能丢这个键,
            // 否则用户关掉的 App 自动更新会在下次保存时被静默打开。
            "app_auto_update": appAutoUpdate,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        settingsBusy = true
        settingsMessage = "正在保存…"
        run(["set-check-config", json]) { result in
            self.settingsBusy = false
            self.settingsMessage = result.succeeded ? "设置已保存，正在重新检查" : result.output
            if result.succeeded { self.refresh() }
        }
    }

    func restoreCheckDefaults() {
        disabledChecks = []
        allowOptionalFailures = false
        strictChecks = []
        loggingEnabled = true
        appAutoUpdate = true
        settingsMessage = "已恢复默认选项，点击保存后生效"
    }

    func exportDiagnostics() {
        guard !settingsBusy, coreAvailable() else { return }
        let panel = NSSavePanel()
        panel.title = "导出脱敏诊断日志"
        panel.message = "仅包含检查状态、设置和脱敏操作日志，不含 IP、凭据、账号或代理配置。"
        panel.nameFieldStringValue = "claude-switcher-diagnostics.zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        settingsBusy = true
        settingsMessage = "正在导出诊断日志…"
        run(["export-diagnostics", destination.path], timeout: operationTimeout) { result in
            self.settingsBusy = false
            let message = result.succeeded ? result.output : "导出失败：\(result.output)"
            self.settingsMessage = message
            let alert = NSAlert()
            alert.messageText = result.succeeded ? "诊断日志已导出" : "诊断日志导出失败"
            alert.informativeText = message
            alert.alertStyle = result.succeeded ? .informational : .warning
            alert.runModal()
        }
    }

    func setClient(_ key: String) {
        guard !isBusy, !isSwitchingClient else { return }
        guard Self.clientChoices.contains(where: { $0.key == key }) else { return }
        guard key != currentClient else { return }
        guard coreAvailable() else { markCoreMissing(); return }
        isBusy = true
        isSwitchingClient = true
        banner = "正在切换代理客户端…"
        run(["set-client", key], timeout: operationTimeout) { result in
            self.isSwitchingClient = false
            guard result.succeeded else {
                self.banner = result.output
                self.isBusy = false
                return
            }
            // 切换后重新完成环境审计,刷新「代理内核」等检查项
            self.currentClient = key
            self.checkEnvironment { _ in self.isBusy = false }
        }
    }

    /// focus:用户点的是哪一项的「修复」。fix 本身是全局的(脚本没有单项修复),
    /// 但回执要重点落在这一项上 —— 别让人点了「修 WebRTC」却在别处找结果。
    func fixAll(focus: String? = nil) {
        guard !isBusy else { return }
        guard coreAvailable() else { markCoreMissing(); return }
        hideAfterSwitch?.cancel()
        isBusy = true
        phase = .fixing
        banner = "正在修复…（若弹出密码框请输入开机密码）"
        fixNotice = ""
        fixStates = [:]
        // 只给脚本真能修的项挂「修复中」。给修不了的项也挂上,用户会盯着
        // 「生态可达性 · 修复中…」等半天,最后等来一个「修不了」。
        for row in rows where row.state == .fail || row.state == .config || row.state == .warn {
            guard Self.fixableNames.contains(row.name) else { continue }
            fixStates[row.name] = .running
        }
        if let focus { fixStates[focus] = .running }
        run(["fix"], timeout: operationTimeout, onLine: { [weak self] line in
            // run() 的流式回调在后台队列,直接改 @Published 会让 SwiftUI 在
            // 非主线程刷新;统一丢回主线程,顺序由主队列串行保证。
            DispatchQueue.main.async { self?.applyFixLine(line) }
        }) { result in
            // 原始输出落盘,「导出诊断日志」会带上一份脱敏副本。以前诊断包里
            // 只有 client.log 的命令元数据,根本看不出 fix 卡在哪一行。
            Self.persistFixOutput(result.output)

            // 以完整输出为准重放一次:流式预览可能漏行/半行,而且它跑在
            // 另一条队列上。重放是幂等的(applyFixLine 只是覆盖同名状态牌)。
            for line in result.output.split(whereSeparator: \.isNewline) {
                self.applyFixLine(String(line))
            }

            // 关键区分:fix() 收尾那句 `FIX:修复流程结束` 只有真正走完整条
            // 流程才会打印。前置校验(WebRTC 策略/python3/旧核心)失败时它在
            // 0 秒就 return 1,永远到不了这一句。
            //   · 有它 + 退出码非 0 = 前面多半修好了,只是收尾复测(WebRTC/
            //     出口IP)判失败 —— 旧代码在这里把 fixStates 全清空、phase
            //     打成 .failed、banner 换成「脚本执行失败(退出码 1)」,用户
            //     看到的就是「点了一下修复,什么都没修」。
            //   · 没它 = 脚本根本没跑起来,这才该显示原始错误 + 可操作提示。
            let sawFinish = result.output.contains("FIX:修复流程结束")
            guard result.succeeded || sawFinish else {
                self.fixStates = [:]
                self.phase = .failed
                self.banner = Self.fixLaunchFailureHint(result.output)
                self.isBusy = false
                return
            }
            self.completeFix(succeeded: result.succeeded)
        }
    }

    /// 把 fix 的原始输出存到日志目录(0600)。导出诊断时会脱敏后才进 zip。
    private static func persistFixOutput(_ output: String) {
        guard let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/claude-switcher", isDirectory: true) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("last-fix.log")
        try? output.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// 修复「没跑起来」时,别只丢一句「脚本执行失败」让人自己猜。
    private static func fixLaunchFailureHint(_ raw: String) -> String {
        if raw.contains("退出码 2") {
            return raw + "\n提示：核心脚本版本过旧，请重新双击 INSTALL.command，或在终端运行升级命令。"
        }
        if raw.contains("python3") || raw.contains("command not found") {
            return raw + "\n提示：缺少可用的 python3。请安装 Xcode 命令行工具（xcode-select --install）后重试。"
        }
        return raw + "\n提示：修复在启动阶段就退出了。可点「导出诊断日志」，或用 diagnose-fix.sh 查看逐步输出。"
    }

    /// 收尾:脚本跑完了(退出码 0,或完整流程但收尾判失败)就按真实回执结算,
    /// 不把已修好的项一笔勾销,再复查一次让行状态回到现实。
    private func completeFix(succeeded: Bool) {
        phase = .ready
        // 还有行挂着「修复中」的转圈 —— 那说明脚本**从头到尾没提过这一项**
        // (它只对真动过手的组打勾)。转圈不会自己停,直接摘掉状态牌,
        // 让后面的复查给出真实结果 —— 不编「已修复」。
        for (name, state) in fixStates where state == .running { fixStates[name] = nil }
        let done = fixStates.filter { $0.value.isDone }.count
        let notes = fixStates.filter { $0.value.isNote }.count
        let failedRows = fixStates.filter { $0.value.isFailed }.map(\.key)
        // 「未能验证」单独数一句:它既不是修好了,也不是要用户动手。
        let noteTail = notes > 0 ? " · \(notes) 项未能验证" : ""
        if !failedRows.isEmpty {
            let names = failedRows.count <= 3
                ? failedRows.joined(separator: "、")
                : "\(failedRows.prefix(3).joined(separator: "、")) 等 \(failedRows.count) 项"
            fixNotice = done > 0
                ? "\(done) 项已修复 · \(names) 需要你手动处理\(noteTail)"
                : "\(names) 需要你手动处理\(noteTail)"
        } else if done > 0 {
            fixNotice = "\(done) 项已修复" + noteTail
        } else if notes > 0 {
            fixNotice = "\(notes) 项未能验证"
        } else if !succeeded {
            fixNotice = "修复已执行，但收尾复测未通过 · 详情见诊断日志"
        }
        // 留 1.6 秒让回执可见,再重新检查。立刻复查会把回执清掉,
        // 用户只看到「修复中」一闪而过,不知道到底修好了什么。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            self.checkEnvironment { _ in self.isBusy = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                if !self.isBusy { self.fixNotice = "" }
            }
        }
    }

    /// 把一行 `FIX:` 输出映射到具体检查项。脚本按组报结果(「时区/IPv6/保镖 ✓」),
    /// 所以一条输出可能同时点亮好几行。
    ///
    /// 判定顺序:先看 ✗(失败),再看 ✓(成功),最后看「无法/未能/请手动」这类
    /// 没有符号但明显是失败的人话 —— 脚本里确实有这种行(「FlClash 未能退出，
    /// 请手动退出后重试」),以前被整条丢掉,用户点了修复什么回执都没有。
    private func applyFixLine(_ line: String) {
        guard line.hasPrefix("FIX:") else { return }
        let text = String(line.dropFirst(4))
        // ⚠ 要**先判**,而且必须排在 failureWords 前面。
        // 它是「脚本跑完了,但这一项没法验证」—— 文案里天然会带「无法比对」
        // 这种字眼,先跑失败词表就会把它判成 ✗ 需手动,让用户去找一个
        // 根本不存在的手动动作。三种符号各管一档:
        //   ✓ 修好了 / ✗ 没修成、要你动手 / ⚠ 修没修不知道(非泄漏)
        if text.contains("⚠") {
            for name in Self.fixTargets(of: text) {
                fixStates[name] = .note(Self.fixNote(from: text))
            }
            return
        }
        let failed = text.contains("✗") || Self.failureWords.contains(where: { text.contains($0) })
        let ok = text.contains("✓") && !failed
        guard ok || failed else { return }
        let state: FixState = failed ? .failed(Self.fixNote(from: text)) : .done(Self.fixNote(from: text))
        for name in Self.fixTargets(of: text) {
            fixStates[name] = state
        }
    }

    /// 没有 ✗/✓ 但确实是失败的说法。宁少不多:把过程提示误判成失败,
    /// 比漏判更糟 —— 用户会去改一个其实没问题的项。
    private static let failureWords = ["无法", "未能", "请手动", "改不了", "已中止", "回滚"]

    /// 从脚本那一行里抠出给人看的原因。
    ///
    /// 规则:有 ✓/✗ 就取符号后面那段(脚本习惯把「该怎么办」写在括号里,剥掉括号
    /// 留内容);符号后面是空的就说明没什么可补充的,返回空;整行没有符号的
    /// (「FlClash 未能退出，请手动退出后重试」)就整句留着 —— 那句话本身就是原因。
    static func fixNote(from text: String) -> String {
        if let i = text.firstIndex(where: { $0 == "✗" || $0 == "✓" || $0 == "⚠" }) {
            var rest = String(text[text.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("("), rest.hasSuffix(")") {
                rest = String(rest.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
            return rest
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    static func fixTargets(of text: String) -> [String] {
        var names: [String] = []
        // 认「TUN 网卡」之前先把 **STUN** 这个词摘掉。
        //
        // 这是个子串事故:`STUN` 里含有 `TUN`,而 `text.contains("TUN")` 分不出来。
        // 实测看到的是——WebRTC 那行报「节点无 IPv4 出口，STUN 只回 IPv4，
        // 无法比对(非泄漏)」,于是**代理内核和 TUN 网卡两行同时被打上 ✗ 需手动**,
        // 并且把 WebRTC 的原因原样挂在它们名下。用户看到的是「内核和 TUN 都坏了,
        // 理由是 STUN 只回 IPv4」——三行说同一件事,而且其中两行是冤枉的。
        let probe = text.replacingOccurrences(of: "STUN", with: "")
        if probe.contains("代理内核") || probe.contains("TUN") {
            names += ["代理内核", "TUN 网卡"]
        }
        if text.contains("时区") { names.append("时区") }
        // 「地区」以前漏在这里:脚本会打 `FIX:地区格式 → en_US ✓`,但没有任何分支
        // 认领它,于是 fixStates 里那一行永远停在「修复中」,而 done 计数也把它漏掉 ——
        // 地区是唯一问题时,用户点完修复连一句回执都看不到。
        if text.contains("地区") { names.append("地区") }
        if text.contains("IPv6") { names.append("IPv6 关闭") }
        if text.contains("保镖") { names.append("保镖在线") }
        if text.contains("DNS") {
            if text.contains("泄露") || text.contains("上游") || text.contains("修复块") {
                names.append("DNS 泄露")
            } else {
                names.append("DNS 走隧道")
            }
        }
        if text.contains("WebRTC") { names.append("WebRTC") }
        if text.contains("语言") { names.append("客户端语言") }
        if text.contains("规则") { names.append("规则置顶") }
        return names
    }

    func inspectFingerprint() {
        guard !isBusy else { return }
        isBusy = true
        fingerprint = "正在体检…"
        run(["fingerprint"], timeout: 90) { result in
            self.fingerprint = result.output
            self.isBusy = false
        }
    }

    func checkUpdate(showIfAvailable: Bool = false) {
        guard !checkingUpdate, !updating else { return }
        checkingUpdate = true
        updateAvailable = false
        updateNeedsRestart = false
        updateText = "正在检查更新…"
        run(["update-check"], timeout: updateTimeout) { result in
            var fields: [String: String] = [:]
            for line in result.output.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            self.updateCoreState = fields["CORE_UPDATE"] ?? ""
            self.updateCoreRemoteDate = fields["CORE_REMOTE_DATE"] ?? ""
            self.updateAppState = fields["APP_UPDATE"] ?? ""
            self.updateAppLocal = fields["APP_LOCAL"] ?? ""
            self.updateAppRemote = fields["APP_REMOTE"] ?? ""
            self.updateLog = result.output
            self.updateAvailable = fields["UPDATE_AVAILABLE"] == "1"
                || self.updateCoreState == "available" || self.updateAppState == "available"
            let structured = !self.updateCoreState.isEmpty || !self.updateAppState.isEmpty
            if result.succeeded {
                if !structured {
                    // 旧核心不认 update-check：不谎报「已是最新」，把原因留在技术细节里。
                    self.updateText = "检查完成，但核心未提供版本字段；请先更新核心脚本"
                } else if self.updateAvailable {
                    self.updateText = "发现可用更新"
                } else {
                    self.updateText = "已是最新版本"
                }
            } else if self.updateAvailable {
                self.updateText = "发现可用更新；另有通道检查失败，详见技术细节"
            } else {
                self.updateText = self.updateFailureText("检查更新失败", result: result)
            }
            self.checkingUpdate = false
            if showIfAvailable && self.updateAvailable { self.showUpdateSheet = true }
        }
    }

    func performUpdate() {
        guard !updating, !checkingUpdate else { return }
        guard !isBusy, !installing, !switchRequested else {
            updateText = "请等待当前检查、修复或切换完成后再更新"
            showUpdateSheet = true
            return
        }
        updating = true
        isBusy = true
        showUpdateSheet = true
        updateNeedsRestart = false
        updateLog = ""
        updateText = "正在更新核心脚本…会先校验 SHA256 并做环境回归自检，失败自动回滚。"
        run(["update"], timeout: updateTimeout) { result in
            self.updateLog = result.output
            guard result.succeeded, result.output.contains("OK:更新完成") || result.output.contains("OK:已是最新版本") else {
                self.updating = false
                self.isBusy = false
                self.updateText = self.updateFailureText("核心更新失败", result: result)
                return
            }
            self.updateText = "核心已更新，正在换装界面 App…"
            self.run(["update-app"], timeout: self.updateTimeout) { appResult in
                self.updating = false
                self.isBusy = false
                self.updateLog += "\n" + appResult.output
                guard appResult.succeeded,
                      appResult.output.contains("OK:App 已更新") || appResult.output.contains("OK:App 已是最新") else {
                    self.updateText = self.updateFailureText("App 更新失败（核心已更新）", result: appResult)
                    return
                }
                self.updateAvailable = false
                self.updateNeedsRestart = true
                self.updateCoreState = "current"
                self.updateAppState = "current"
                if !self.updateAppRemote.isEmpty { self.updateAppLocal = self.updateAppRemote }
                self.updateText = "更新完成，重启后生效"
            }
        }
    }

    /// 更新换装完成后重开自己。新 App 已经落到磁盘上，当前进程仍是旧界面；
    /// 原来只留一句「退出并重新打开」，用户得自己找菜单栏退出。这里先让
    /// /bin/sh 延迟 1 秒拉起新实例，再终止当前进程 —— 先拉后杀，不留空窗。
    func relaunchApp() {
        let path = Bundle.main.bundleURL.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n \"\(path)\""]
        do {
            try p.run()
        } catch {
            updateText = "自动重启失败，请手动退出并重新打开 App"
            return
        }
        NSApp.terminate(nil)
    }

    private func updateFailureText(_ stage: String, result: CoreResult) -> String {
        let details = result.output.split(separator: "\n")
            .filter { !$0.hasPrefix("脚本执行失败") && !$0.isEmpty }
            .joined(separator: "\n")
        return stage + "\n" + (details.isEmpty ? "请检查网络连接后重试。" : details)
    }

    var aiPrompt: String {
        let home = NSHomeDirectory()
        let agents = home + "/.claude-switcher/AGENTS.md"
        let agentsLine = FileManager.default.fileExists(atPath: agents)
            ? "本机交接文档：\(agents)"
            : "本机交接文档：\(agents)（~/.claude-switcher 不存在或其中没有 AGENTS.md，请从仓库根目录读取 AGENTS.md）"
        return """
        这是「Claude 环境检查器」的 AI 交接提示词。请先完整阅读交接文档，再开始安装、配置或排障。

        仓库地址：https://github.com/huanfine/claude-switcher
        \(agentsLine)

        执行要求：
        1. 先读 AGENTS.md，按其中的安装步骤、验收标准与安全红线执行，不要只凭本段提示词猜测。
        2. 安装或排障时先跑环境审计：硬性安全项必须通过；只有显式配置的非关键项可跳过或降为警告，skip 不表示检查通过。
        3. 账号切换前先完全退出 Claude；账号快照按 AGENTS.md 的规则保留，不要改动 ~/.claude-switcher/accounts/ 的结构。
        4. 保镖等常驻脚本只放在 root 所有的系统目录，不要改回用户可写路径；需要变更时引导我重跑安装器。
        5. 不要未经我明确同意更新、覆盖或重装已安装版本（~/.local/bin、桌面 App、launchd 与系统目录），也不要执行 update 或安装器；先说明影响并征得同意。
        6. 检查新版本只运行 `~/.local/bin/claude-switch.sh update-check`，看到结果后先问我是否执行更新。
        7. 不要在日志、文档或回复里暴露我的出口 IP、代理地址或任何凭据。
        """
    }

    func switchTo(_ target: String) {
        guard !isBusy, Self.allSlots.contains(target) else { return }
        hideAfterSwitch?.cancel()
        isBusy = true
        switchRequested = true
        nodeSwitchNote = ""
        // 常驻后旧检查可能已经过期。每次切换都重新审计，不使用落盘的旧结果放行。
        checkEnvironment { passed in
            guard passed else {
                self.switchRequested = false; self.isBusy = false
                return
            }
            self.optimizeNodeForSwitch(for: target) { safeToSwitch in
                // 换完线路审计没过就不切账号：新账号第一次连上的就是这条出口，
                // 明知不干净还切过去，等于把风险转嫁给下一个身份。
                guard safeToSwitch else {
                    self.switchRequested = false; self.isBusy = false
                    return
                }
                self.performSwitch(target)
            }
        }
    }

    /// 换槽位前顺手把出口换成更干净的那条。
    ///
    /// 以前这条链上根本没有节点这一步：切账号只换磁盘目录，出口还是原来那条
    /// 49 分的线，用户得自己点工具栏的地球图标、再在面板里点一次「应用」。
    /// 现在扫描和应用接进切换流程，切完账号直接用上最干净的出口。
    ///
    /// 槽位如果绑了固定节点（`slot-node set B <节点名>`），那条优先 ——
    /// 绑定的意思是「这个槽位就走这条线」，不该被「本次分数最高的那条」盖掉。
    ///
    /// 三道闸一道都没放宽：
    ///   · 没绑定又没 BEST（比当前高 10 分以上）就直接过，不折腾；
    ///   · 动手前先 stopWatch()，`node-apply` 自己的执行门禁还会再判一次
    ///     「Claude 在不在跑」—— 开着 Claude 时它照样拒绝，这里只是失败退出；
    ///   · 换完线路必须重新跑完整审计，没过就不切账号（fail-closed）。
    ///
    /// 报告里的 GATE 是保守并集，有守护驻守时一定是 report-only；能不能真切
    /// 由执行门禁在停完守护之后判。所以这里不看 GATE。
    private func optimizeNodeForSwitch(for target: String,
                                       done: @escaping (Bool) -> Void) {
        guard coreAvailable() else { done(true); return }
        run(["slot-node", "get", target], timeout: 10) { [weak self] bound in
            guard let self else { done(true); return }
            let leaf = bound.succeeded ? Self.parseSlotNode(bound.output) : ""
            self.applyNodeForSwitch(bound: leaf, done: done)
        }
    }

    /// `slot-node get` 的格式是 selector<TAB>leaf<TAB>epoch，没绑定输出 NONE。
    static func parseSlotNode(_ output: String) -> String {
        guard let line = output.split(separator: "\n").first else { return "" }
        let parts = line.split(separator: "\t").map(String.init)
        guard parts.count >= 2, parts[1] != "NONE" else { return "" }
        return parts[1]
    }

    private func applyNodeForSwitch(bound: String, done: @escaping (Bool) -> Void) {
        // 扫一轮实测 13s 上下。不给话就是「点完槽位卡，界面僵在那儿」——
        // 切换本身只要一两秒，这段时间全花在扫描上，必须说清楚在等什么。
        banner = "正在扫描候选出口…"
        run(["node-scan"], timeout: 90) { [weak self] result in
            guard let self else { done(true); return }
            self.banner = ""
            // 扫描失败不该拦住切账号：这一步是顺手优化，不是前置条件。
            guard result.succeeded else {
                if Self.isStaleCore(result.output) {
                    self.coreOutdated = true
                    self.banner = "核心脚本版本过旧，节点扫描已跳过"
                    self.nodeSwitchNote = "核心脚本过旧，未扫描节点（请在节点面板查看升级方法）"
                } else {
                    self.nodeSwitchNote = "节点扫描失败，已跳过"
                }
                done(true)
                return
            }
            let info = Self.parseNodeScan(result.output)
            self.nodeScanInfo = info
            self.nodeCandidates = Self.parseNodeCandidates(result.output)
            self.applyNodeScan(info)
            self.nodeScanReport = Self.displayableNodeReport(result.output)
            // 绑定优先，其次才是「本次更优」。
            let leaf = bound.isEmpty ? (info["BEST"] ?? "") : bound
            guard !leaf.isEmpty else {
                done(true)
                return
            }
            let note = bound.isEmpty ? "已切到更干净节点 \(leaf)" : "已切到槽位绑定节点 \(leaf)"
            banner = "正在切到 \(leaf)…"
            self.stopWatch()
            // 显式把叶子交给 node-apply：绑定时它可能不是本次的 BEST。
            self.run(["node-apply", leaf], timeout: 120) { [weak self] applied in
                guard let self else { done(true); return }
                self.banner = ""
                let after = Self.parseNodeScan(applied.output)
                self.nodeScanInfo = after
                self.applyNodeScan(after)
                self.nodeScanReport = Self.displayableNodeReport(applied.output)
                guard applied.succeeded else {
                    // 切节点失败不拖死账号切换：出口没变，账号照切，只把原因
                    // 留在 note 里。守护刚被停过，必须重新审计把它拉回来。
                    self.nodeSwitchNote = "节点未切换（\(Self.failureLine(applied.output))）"
                    self.checkEnvironment { _ in done(true) }
                    return
                }
                self.nodeSwitchNote = note
                self.checkEnvironment { ok in done(ok) }
            }
        }
    }

    /// 从脚本输出里捞第一条 FAIL: 的原因，捞不到就给个兜底。
    static func failureLine(_ output: String) -> String {
        for line in output.split(separator: "\n") where line.hasPrefix("FAIL:") {
            return String(line.dropFirst(5))
        }
        return "未知原因"
    }

    private func performSwitch(_ target: String) {
        phase = .switching
        banner = "正在切换到账号 \(target)…"
        run(["switch", target], timeout: operationTimeout) { [self] result in
            let lines = result.output.split(separator: "\n").map(String.init)
            let failure = lines.first { $0.hasPrefix("FAIL:") }
            let success = lines.contains { $0.hasPrefix("OK:") || $0.hasPrefix("INFO:") }
            guard result.succeeded, failure == nil, success else {
                self.phase = .failed
                self.banner = failure.map { String($0.dropFirst(5)) } ?? (result.output.isEmpty ? "切换未返回成功结果，请重新检查" : result.output)
                self.switchRequested = false; self.isBusy = false
                return
            }
            var extra = ""
            if target != "A" && !self.archived.contains(target) {
                extra = "\(target) 号首次使用：请在打开的 Claude 里登录 \(target) 账号，登录一次即可。"
            }
            let unchanged = lines.contains { $0.hasPrefix("INFO:") }
            if unchanged { extra = "" }
            self.current = target
            self.phase = .done
            self.banner = unchanged ? "当前已是账号 \(target)" : "已切换到账号 \(target)"
            // 节点那句话拼在回执里,而不是塞进 banner:切换本身成功与否是主句,
            // 换没换线路是附带信息,不该抢掉「已切换到账号 X」。
            var note = extra
            if !self.nodeSwitchNote.isEmpty {
                note = note.isEmpty ? self.nodeSwitchNote : note + " · " + self.nodeSwitchNote
            }
            self.note = note
            self.switchRequested = false; self.isBusy = false
            let hide = DispatchWorkItem { [weak self] in
                guard let self = self, self.phase == .done, !self.isBusy else { return }
                self.onSwitchCompleted?()
                self.phase = .ready
            }
            self.hideAfterSwitch = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: hide)
        }
    }
}

// MARK: - Claude 风格外观

enum ClaudeTheme {
    /// 深浅色成对定义。用 NSColor 的 dynamicProvider 而不是 @Environment(\.colorScheme):
    /// 后者要在每个视图里传一遍,而且菜单栏弹窗、sheet 里容易漏。这里是「一次定义,
    /// 到处自适应」,系统切换外观时不用重启也不用刷新。
    private static func dual(_ light: (Double, Double, Double),
                             _ dark: (Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    // MARK: 表面
    //
    // 只有两种:平底色 + 白卡。没有渐变、没有光晕、没有第三种表面。
    // 工具界面是平的 —— 一层 linear 渐变加一层 radial 光晕,是「展示页」的手法,
    // 每天看一百遍的人只会觉得脏。
    //
    // 整屏是**中性灰**,不是暖米色。上一版底色 #F9F8F6 / 凹槽 #F6F4F1 是带黄调
    // 的暖灰(用户原话:「颜色不太好,想更干净」)—— 暖灰一旦铺满整屏,白卡看起来
    // 像浮在一块旧纸上;而且它和陶土色同属暖色系,语义色(橙、琥珀)压在里面
    // 分不出「是底色还是告警」。
    // 现在三个面(bg 239 / card 255 / inset 230)都是同一支中性的冷灰,
    // 只靠明度分层;暖色只剩品牌橙和语义色,一出现就明确是「有话说」。
    //
    // 底色从 246 压到 239:卡片不再描边、不投阴影,白卡要能从页面上「起来」,
    // 只能靠页面比它暗一档。246 那档差 9 级,不加线时白卡几乎是浮在雾里。
    static let bg = dual((0.937, 0.945, 0.953), (0.075, 0.082, 0.090))          // #EFF1F3 / #131517
    static let card = dual((1.000, 1.000, 1.000), (0.114, 0.125, 0.137))        // #FFFFFF / #1D2023
    /// 卡内凹槽:空槽位、图标块、输入框。比卡片低一档,不描边。
    static let inset = dual((0.937, 0.945, 0.953), (0.098, 0.106, 0.114))       // #EFF1F3 / #191C1E
    /// 唯一的分隔线颜色。用得越少越好 —— 分组靠间距,不靠线。
    static let hairline = dual((0.886, 0.898, 0.910), (0.169, 0.184, 0.200))    // #E2E5E8 / #2B2F33

    // MARK: 三级灰(每一档都过 WCAG AA 4.5:1)
    //
    // 只有三档。之前是「一个 muted 加十几种 opacity」,同一屏里出现五六种灰度,
    // 眼睛分不清哪一档代表什么,整屏就显脏。
    //
    // 三级之间要**等距**,不是「一级很深、后两级挤在一起」。原来 muted 是 6.8:1,
    // 换成亮度看:ink L*11 / muted L*39 / faint L*49 —— 第一跳到 28 级、第二跳只有
    // 10 级。屏幕上的结果就是「标题是黑,其余全是差不多的浅灰」,中间那一级立不住,
    // 读起来像只有两级。这正是「文字颜色的层级不够明显」的来源。
    //
    // 现在把 muted 往背景反方向推(A 候选),让三档在对比度上近似**每档减半**:
    //   浅色  16.8 : 8.8 : 4.6   亮度 L* 11 / 32 / 49  → 跳 21 / 17
    //   深色  12.3 : 7.5 : 4.7   亮度 L* 95 / 77 / 61  → 跳 18 / 15
    // 浅色往深推、深色往浅推 —— 同一句「次级色远离底色」,两种外观都是一条规则。
    //
    // faint 不能更浅:它是 12–13pt 的注脚,4.6:1 已经是 AA 小字的下限。
    // 所以能动的只有中间那一档,这也是它必须动的原因。
    static let ink = dual((0.090, 0.098, 0.106), (0.945, 0.953, 0.961))         // #17191B / #F1F3F5 17.8:1
    static let muted = dual((0.290, 0.314, 0.329), (0.714, 0.741, 0.765))       // #4A5054 / #B6BDC3  8.6:1
    static let faint = dual((0.431, 0.459, 0.478), (0.529, 0.561, 0.584))       // #6E757A / #878F95  4.7:1

    // MARK: 语义色
    //
    // 只落在小号文字和图标上,**不铺底、不做彩色 pill**。
    // 铺底的彩色块是最典型的「AI 感」:颜色被当成装饰,一屏五六个色块,
    // 真正异常的那条反而淹在里面。
    static let brand = dual((0.808, 0.416, 0.282), (0.886, 0.541, 0.416))       // #CE6A48 / #E28A6A 图标/圆环
    static let brandText = dual((0.690, 0.314, 0.173), (0.922, 0.659, 0.549))   // #B0502C / #EBA88C 5.4:1
    static let ok = dual((0.173, 0.478, 0.329), (0.435, 0.749, 0.557))          // #2C7A54 / #6FBF8E 5.2:1
    static let warn = dual((0.588, 0.376, 0.102), (0.878, 0.643, 0.361))        // #96601A / #E0A45C 5.3:1
    static let bad = dual((0.737, 0.267, 0.212), (0.878, 0.439, 0.361))         // #BC4436 / #E0705C 5.0:1

    // 旧名字保留,只为不惊动尚未迁到的角落;新代码不要再引用。
    static let bgTop = bg
    static let bgBottom = bg
    static let iconWell = inset
    static let slotWell = inset
    static let divider = hairline
    static let cardBorder = hairline
    static let terracotta = brand
    static let terracottaDeep = brandText
    static let terracottaTint = brand.opacity(0.10)
    static let success = ok
    static let warning = warn
    static let warningBorder = hairline
    static let error = bad
}

// MARK: - 字阶
//
// 一套字号，五个档位；一套字重，三档；行距按中文给。
// 下面是**唯一真源**，界面里不再出现裸的 size/weight 字面量。
//
// 【一】字体族
//   SF Pro（拉丁与数字）+ PingFang SC（中文），两者都是系统字体、系统自动按字符
//   切换，不打包任何字体文件 —— App 里嵌字库等于分发字体，中文字体动辄几 MB，
//   授权和体积两道坑，这里一道都不碰。
//   唯一的例外是**显示级数字**（圆环里的分数、槽位字母 A/B/C）用 SF Rounded：
//   大字号下圆角数字的轮廓更饱满，和圆环的圆是同一套形状语言。它不是第二套
//   字体，是同一家族的 rounded 变体，且只出现在这两处。
//
// 【二】字号：本机实测 NSFont.preferredFont(forTextStyle:) 的值
//   largeTitle 26 / title1 22 / title2 17 / title3 15
//   headline 13 bold / body 13 / callout 12 / subheadline 11 / caption 10
//
//   26  semibold  主数字（圆环分数，一屏只有一个）   = largeTitle
//   22  semibold  次级数字（弹窗里的单指标）         = title1
//   17  semibold  页面 / 卡片 / 分区标题             = title2
//   13  →        正文、行名、读数                   = body
//   12  →        元信息、时间戳、标签               = 系统 11 / 10，中文会糊，守 12
//
//   12 与 13 只差 1pt，它们**不算两个层级**：13 是「要读的内容」，12 是「注释」，
//   分开靠的是颜色和位置，不是字号。真按字阶算，一屏只有 26 / 22 / 17 / 13 四级。
//
// 【三】字重只有三档：semibold(600) 标题 / medium(500) 强调 / regular(400) 正文。
//   没有 bold、没有 light。小字上尤其不能用 semibold —— 12pt 的中文一加粗就糊成一团。
//
// 【四】行距按中文给：汉字是密实的方块，同样行高在中文里比英文挤。
//   13pt 正文行距 4（≈1.5 倍行高），12pt 注释行距 3。英文界面常用的 1.2 倍
//   放到中文这里会粘成一坨。
//
// 上一版是 32 / 24 / 17 / 14 / 12：正文比系统大 1pt、主数字大 6pt，
// 整屏比原生窗口「胖」一圈 —— 这就是「文字大小和系统不一致」的来源。
enum Type {
    // 字号（需要参与布局计算的地方用它，别的地方直接用下面的 Font）
    static let heroNumberSize: CGFloat = 26
    static let metricSize: CGFloat = 22
    static let titleSize: CGFloat = 17
    static let bodySize: CGFloat = 13
    static let microSize: CGFloat = 12

    // 行距
    static let lineGap: CGFloat = 4        // 13pt 正文
    static let microLineGap: CGFloat = 3   // 12pt 注释

    // 显示级（唯一用 SF Rounded 的两处）
    static let heroNumberFont = Font.system(size: heroNumberSize, weight: .semibold, design: .rounded)
    static let metricFont = Font.system(size: metricSize, weight: .semibold, design: .rounded)
    static let slotLetterFont = Font.system(size: titleSize, weight: .semibold, design: .rounded)

    // 标题 / 强调 / 正文 / 注释
    static let titleFont = Font.system(size: titleSize, weight: .semibold)
    static let bodyStrongFont = Font.system(size: bodySize, weight: .semibold)
    static let labelFont = Font.system(size: bodySize, weight: .medium)
    static let bodyFont = Font.system(size: bodySize)
    static let microFont = Font.system(size: microSize)
    static let microLabelFont = Font.system(size: microSize, weight: .medium)

    // 等宽：只给「逐字符对齐本身就是信息」的东西 —— 时间戳、HTTP 状态码、
    // 域名、日志块。**界面里的值、读数、计数一律用上面的比例字 + .monospacedDigit()**。
    //
    // 上一版是按内容判定的：字符串里有 . : / 就走等宽。结果同一列里
    // 「Clash Verge 运行中」是比例字、「144.172.103.106/US」是等宽 —— 一列两种字形，
    // 扫下来就是「不齐」。字形是**位置**的属性，不是内容的属性：
    // 同一列只用一种字形，数字宽窄由 tabular 数字解决，不需要换字体。
    static let bodyMono = Font.system(size: bodySize, design: .monospaced)
    static let microMono = Font.system(size: microSize, design: .monospaced)
    static let microMonoLabel = Font.system(size: microSize, weight: .medium, design: .monospaced)
}


// MARK: - 几何
//
// 三档圆角 + 一套间距节奏。之前是 13 档圆角和 23 种 padding ——
// 「处处 20px」本身就是 AI 感:每样东西看起来同等重要。
enum Geo {
    static let cardRadius: CGFloat = 22    // 大卡
    static let innerRadius: CGFloat = 14   // 卡内块 / 图标块 / 空槽位
    static let controlRadius: CGFloat = 10 // 按钮 / 控件 / 行底
    /// 组内
    static let tight: CGFloat = 6
    static let inline: CGFloat = 10
    /// 组间
    static let group: CGFloat = 32
    static let gutter: CGFloat = 28        // 主区左右留白
}

// MARK: - 节奏
//
// 清单类界面「齐不齐」几乎全看两件事:所有图标在不在同一条竖轴上,
// 所有二级文字有没有缩到同一个位置。所以这里不是一堆散落的 padding,
// 而是一组能相乘的关系:
//
//   卡片左右内边距(cardH) + 图标列(icon) + 图标与文字之间(gap) = 文字轴
//
// 标题、行名、第二行说明全部落在这一条轴上,读者眼睛只需要跟着一列往下走。
// 之前第二行说明缩进 26,标题缩进 16,行名缩进 27 —— 三条不同的轴,
// 每行都在向左轻微地漂,整体就「乱」,但说不出哪里乱。
enum Rhythm {
    static let icon: CGFloat = 28          // 图标列宽：卡头是 28×28 块（规范 §3），行内符号居中于同一列
    static let gap: CGFloat = 8            // 图标 ↔ 文字
    static let cardH: CGFloat = 14         // 卡头左右
    static let rowH: CGFloat = 8           // 行左右(悬停底色用)
    static let listInset: CGFloat = 6      // 行容器相对卡片的内缩
    static let rowV: CGFloat = 12          // 行上下 —— 呼吸感主要来源
    static let cardTop: CGFloat = 20
    static let cardBottom: CGFloat = 16
    // 文字轴 = cardH + icon + gap = 50。上面那行关系式就是它,不再单列常量 ——
    // 原来这里有个没人用的 `textAxis = 48`,和真值差 2:一个不参与布局的常量
    // 写着「文字轴 = 48」,是账本和真源不一致,已删。
    // 第二行说明的缩进。**必须是 icon + gap**,不能手写 34 ——
    // 34 比行名左 2pt(量过:行名墨迹 50.0pt、说明 49.0,同号中文比下来就是 2),
    // 一行说明整段向左错半步,十几行叠起来左边缘就发毛。
    static let rowIndent: CGFloat = icon + gap
    /// 行名列宽。值列从这一列之后起排 —— 名字长短不再影响第二列的位置。
    static let nameColumn: CGFloat = 96
    // 这里原来还有 actionColumn = 44（行尾固定槽宽）。删掉的原因是它把
    // 「值」和「对勾」拆成了两条竖线：值 427、勾 478.5，差 51pt。
    // 行尾现在按内容取宽，值和勾共用一条右导轨。
}

// MARK: - 动效
//
// 三种,不是十二种。工具界面的动效只用来「说明状态变了」,
// 不是用来表演的:0.12 是颜色/hover,0.2 是状态切换,0.35 是强调(圆环、进度)。
// 循环动画(扫描弧、心跳涟漪)单独放,它们表达「正在进行」,不属于过渡。
enum Motion {
    /// 规范 §4：过渡 ≤140ms，且只过渡颜色类属性。
    /// 圆环、进度条这类「数值在变」的动画也收进这个区间 ——
    /// 0.35s 会让分数看起来像在表演，而不是在更新。
    static let micro: Double = 0.10
    static let state: Double = 0.14
    static let emphasis: Double = 0.14
}

// MARK: - Claude 优雅背景

struct ClaudeBackground: View {
    // 一个平色,仅此而已。
    //
    // 原来这里是「垂直渐变 + 顶部陶土色径向光晕」—— 那是落地页的打光手法。
    // 工作台背景只需要一个值:它背后没有任何需要被照亮的东西,光晕只是
    // 让每张卡的边缘脏一点,并且逼着人眼去解析一团没有信息量的明暗。
    var body: some View {
        ClaudeTheme.bg
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - 辅助样式组件

struct ClaudeIconButton: View {
    let systemName: String
    let help: String
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            // 无边框,只在 hover 时浮出一块底。四个带框的小方块并排会像
            // 一排工具栏按钮,而它们只是三个次要入口 + 一个重查。
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(disabled ? ClaudeTheme.faint : (isHovered ? ClaudeTheme.ink : ClaudeTheme.faint))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous)
                        .fill(isHovered && !disabled ? ClaudeTheme.inset : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(help)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 主界面

private func openInBrowser(_ text: String) {
    if let url = URL(string: text) { NSWorkspace.shared.open(url) }
}

/// 行内「修复」。点下去到出结果之间有一两秒空档,这段时间按钮必须看起来
/// 「已经被按下去了」—— 没反应的话用户会连点,而 fix 是全局动作,连点会互相打断。
private struct FixActionButton: View {
    var label = "修复"
    var prominent = false
    /// 行内按钮用 quiet:默认只留文字,悬浮才铺底。
    /// 一行橙色实心胶囊会在清单里跳出来抢走全部注意力,而它只是一个可选项。
    var quiet = false
    let action: () -> Void
    @State private var hovered = false

    // 主按钮是墨底白字，不是橙底白字。
    // 规范只允许「主按钮」有实色填充，且明确是墨底 —— 橙色留给「需要你注意」
    // 的小字和图标。一个橙色大按钮会把整屏的语义色预算一次花光。
    private var textColor: Color {
        if prominent { return ClaudeTheme.bg }          // 墨底上的字用页面底色（反色）
        return ClaudeTheme.brandText
    }

    private var fillColor: Color {
        if prominent { return ClaudeTheme.ink }
        // 行内的 quiet 按钮平时只有文字；hover 时给一层极浅底，而不是黑块。
        if hovered { return ClaudeTheme.inset }
        return quiet ? Color.clear : ClaudeTheme.inset
    }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Type.labelFont)
                .foregroundColor(textColor)
                .padding(.horizontal, prominent ? 12 : 9)
                .padding(.vertical, prominent ? 6 : 4)
                // 方角 10,不做胶囊。整屏唯一一块实色填充就是主按钮 ——
                // 规范里只允许「主按钮」有底,其余一律文字。
                .background(RoundedRectangle(cornerRadius: Geo.controlRadius,
                                             style: .continuous).fill(fillColor))
                .contentShape(RoundedRectangle(cornerRadius: Geo.controlRadius,
                                               style: .continuous))
        }
        .buttonStyle(.plain)
        // 行内按钮的「字」要和一列结论共用同一条右导轨。
        //
        // 量过：右卡所有行尾的右边缘落在 953–954.5pt，只有「修复」停在 945.5pt ——
        // 差 8.5pt，正好是 label 的 9pt 横向内边距。也就是说标题都对齐了，
        // 唯独「可以被点的那一行」往里缩了一格；一列扫下来它就是那条歪的。
        //
        // 不能把内边距直接删掉：那 9pt 是悬浮高亮的呼吸位，也是点击区。
        // 负的尾部内边距 = 布局仍占原来的宽度，绘制往外顶 9pt ——
        // 9 < 行的右侧留白（rowH 8 + listInset 6 = 14），所以既不会碰到卡片边缘，
        // 也不会吃到隔壁内容。只在行内（quiet）生效，主按钮不动。
        .padding(.trailing, quiet ? -9 : 0)
        .onHover { inside in
            withAnimation(.easeOut(duration: Motion.micro)) { hovered = inside }
        }
        // 按下不再缩放。位移动效是演示稿的语言;一个按钮按下去,
        // 用户需要的是「它响应了」,而不是「它弹了一下」。
        .accessibilityLabel(label)
    }
}

/// 底栏的纯文字按钮。默认弱化,鼠标移上去才亮。
private struct GhostTextButton: View {
    let label: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Type.microFont)
                .foregroundColor(hovered ? ClaudeTheme.ink : ClaudeTheme.faint)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.easeOut(duration: Motion.micro)) { hovered = inside } }
        .accessibilityLabel(label)
    }
}

/// 统一的卡片壳:一个圆角面,靠「面」本身的明度差和一层极轻的投影浮起来。
/// 不用描边 —— 一圈 1pt 的线在 1000pt 宽的窗口里会把每张卡切成方盒子,
/// 整屏看着像表格;去掉之后卡片之间靠留白和层次说话,才是「面」而不是「框」。
/// 全 App 唯一的卡片外观：22pt 圆角 + 一层「大半径、下沉」的柔影，无描边。
///
/// 影子的三个参数不是拍脑袋来的。用设计参照图逐像素量了卡片下沿的衰减曲线：
/// 参照图阴影相对局部底色只有 Δ4–7，但**扩散到 38pt 才归零**；
/// 上一版是 Δ7、只扩散 16pt —— 深度一样、长度只有一半，所以每一圈都像
/// 一条贴边的深色线，这就是「生硬」的来源。
///
/// 解法是「加大半径 + 加大下移 + 压低透明度」：r20/y12/.05 实测下沿扩散 33pt
/// （原来 16pt），峰值仍是 Δ8 没有变重，上沿只剩 Δ3 的一点余量 —— 影子从
/// 「描了一圈边」变成「落在卡片下面的一团」。
///
/// 之前主界面和延迟面板各写各的 —— 主界面是「双层影 + 发丝线描边」，
/// 面板是「单层 r9 影、不描边」，两张卡片挨着看就是两种材质。
/// 收成一个 modifier 之后，改一次全局生效，也免得再各调各的又对不上。
private struct CardSurface: ViewModifier {
    var radius: CGFloat = Geo.cardRadius
    var fill: Color = ClaudeTheme.card

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill))
    }
}

// 卡片**不投影、不描边**。
//
// 这两样都是「把卡片框出来」的老办法,而它们在这套配色上都会发灰:
// 阴影是 #F6F7F8 上晕开的一圈过渡带,大卡像没对准焦,小卡各自的影子还会叠进
// 邻卡的边;1pt 描边则把整屏变成图纸 —— 每张卡、每个内凹面外圈一根线,
// 线比内容还密,眼睛先看到的是框。
//
// 分层改用**底色**:页面(bg) / 卡面(card) / 内凹面(inset) 三档,靠明度分开。
// 这也是为什么 bg 比原来沉了一档:卡面是纯白,页面要是也接近白,不加线就分不开。
extension View {
    func cardSurface(radius: CGFloat = Geo.cardRadius,
                     fill: Color = ClaudeTheme.card) -> some View {
        modifier(CardSurface(radius: radius, fill: fill))
    }
}

// MARK: - 品牌标记
//
// 盾牌 + 对号。和 App 图标（assets/icon-gen.swift）用的是同一组控制点，
// 只是那边按 1024 设计稿、这边按 0–1 归一化。改一处必须同步另一处。

private struct GuardShield: Shape {
    func path(in rect: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        var path = Path()
        path.move(to: p(0.500, 0.000))
        path.addCurve(to: p(1.000, 0.143), control1: p(0.708, 0.019), control2: p(0.943, 0.075))
        path.addLine(to: p(1.000, 0.513))
        path.addCurve(to: p(0.500, 1.000), control1: p(1.000, 0.702), control2: p(0.802, 0.887))
        path.addCurve(to: p(0.000, 0.513), control1: p(0.198, 0.887), control2: p(0.000, 0.702))
        path.addLine(to: p(0.000, 0.143))
        path.addCurve(to: p(0.500, 0.000), control1: p(0.057, 0.075), control2: p(0.292, 0.019))
        path.closeSubpath()
        return path
    }
}

// 原来这里还有一枚 GuardCheck（对号）。换成星标之后它没有任何引用点了 ——
// 留着就是一段「看着像在用」的死代码，删掉。对号的路径还在 assets/icon-gen.swift
// 的历史里（以及下面 GuardMark 的注释里），要回滚不用重画。

/// Claude 的星标。
///
/// **几何是从官方图标上量下来的,不是凭印象画的。** 取 Claude.app 里那份
/// electron.icns 的 1024 稿做极坐标扫描(每 0.25° 找白色最远半径 → 半径剖面,
/// 峰即射线;再在固定半径横向扫过每根射线,把角宽换成线性宽度),得到:
///   · **12 根**,角度不等分(8.5°…333°)。等分看着像太阳/齿轮,不均匀才是这枚标;
///   · 每根**等宽**(不是花瓣形),线性宽度 0.09R…0.21R;
///   · 端头是斜切的平口,最后约 1.5% 半径收口;
///   · 中心一块实体毂,半径约 0.30R。
/// 用像素重合度(IoU)把参数打到 0.86 —— 再往上就是在拟合抗锯齿噪点了。
///
/// 上一版是「6 根、圆头、靠描边」的近似,理由写在当时:6 根在 8pt 上比 9 根清楚。
/// 但用户一眼就看出「中间那不是 Claude 的标」—— 这枚标记的品牌位价值高于那点
/// 小尺寸清晰度,而且 12 根在 20pt 上并没有比官方更糊。
private struct ClaudeBurst: Shape {
    /// (角度°, 长度/最长, 线性宽度/最长, 端头斜切方向)
    private static let rays: [(deg: CGFloat, len: CGFloat, w: CGFloat, slant: CGFloat)] = [
        (8.50, 0.881, 0.141, 0.6), (40.25, 0.908, 0.205, -0.5),
        (79.75, 0.881, 0.131, 0.5), (103.00, 0.899, 0.131, -0.7),
        (133.25, 0.908, 0.099, 0.4), (149.25, 0.881, 0.146, -0.4),
        (184.75, 0.908, 0.115, 0.7), (214.00, 0.905, 0.115, -0.6),
        (237.25, 0.875, 0.131, 0.4), (271.75, 0.926, 0.099, -0.5),
        (303.25, 0.938, 0.162, 0.6), (333.00, 1.000, 0.183, -0.4),
    ]

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let R = min(rect.width, rect.height) / 2
        let widthScale: CGFloat = 1.03, hub: CGFloat = 0.30
        let bevel: CGFloat = 0.015, capRatio: CGFloat = 0.45
        var path = Path()
        // **这里不放中心毂。** 毂由调用方另画一个圆,原因写在 GuardMark 里:
        // SwiftUI 的 `addEllipse` 和下面这些手写多边形的绕向相反,非零绕数下
        // 重叠区会被**抵消**,中心于是出现一个深色小洞(实测就是这样)。
        for ray in Self.rays {
            let a = CGFloat.pi / 2 - ray.deg * .pi / 180   // 0° = 正上,顺时针
            let tip = ray.len * R
            let w = ray.w * widthScale * R
            func q(_ r: CGFloat, _ off: CGFloat) -> CGPoint {
                CGPoint(x: c.x + cos(a) * r + cos(a + .pi / 2) * off,
                        y: c.y + sin(a) * r + sin(a + .pi / 2) * off)
            }
            let shoulder = tip - bevel * R
            let inner = hub * R * 0.6
            path.move(to: q(inner, -w / 2))
            path.addLine(to: q(shoulder, -w / 2))
            path.addLine(to: q(shoulder + ray.slant * bevel * R * 0.5, -w / 2 * capRatio))
            path.addLine(to: q(shoulder - ray.slant * bevel * R * 0.5,  w / 2 * capRatio))
            path.addLine(to: q(shoulder, w / 2))
            path.addLine(to: q(inner, w / 2))
            path.closeSubpath()
        }
        return path
    }
}

/// 界面里的品牌标记。对号用底色描一遍，看上去就等于「挖空」——
/// 因为标记坐在底色上，用同一个色去描边和真打洞的效果一样，
/// 比在 SwiftUI 里做布尔运算简单，也不会碰上自交假岛那种坑。
///
/// 上一版是「墨色圆角方块 + 白盾 + 墨色对号」，缩到 20pt 出问题：
/// 盾牌只占方块 13.5pt，对号又吃掉盾牌内宽的 18%，中间那圈白只剩 2pt ——
/// 描边一糊，看着就是**一圈白线**，也就是「线框感」。三件套在 20pt 这个尺寸上
/// 根本装不下。
///
/// 现在只留两件：盾牌自己就是标记（撑满 20pt 高，墨色实心），**里面挖一枚 Claude 星标**。
/// 实心块 + 洞，没有第三个元素，也就没有可以糊成线的那一圈。
///
/// 为什么把对号换成星标:这一屏是「给 Claude 守门的工具」,标题栏那枚标记是用户
/// 唯一会正面看一眼的品牌位。对号只说明「检查过了」,换个工具也一样;星标是
/// Claude 的标,一眼能认出这是给谁用的。守护的意思由**盾牌**承担,不靠对号。
///
/// 星标画在盾牌内腔偏上:盾牌是上宽下尖的梨形,几何中点在视觉上偏低。
private struct GuardMark: View {
    var box: CGFloat
    /// 盾牌本体色。默认墨色（工具栏 / 菜单栏那两处），
    /// 守护条要跟着状态变色，所以留成参数。
    var color: Color = ClaudeTheme.ink
    /// 挖空用的底色。必须等于它**所在的那一层**底色，否则星芒周围会露出一圈异色。
    var knockout: Color = ClaudeTheme.bg
    /// 盾牌在图标里是 424×530（宽高比 0.8），拉成正方形会变胖，所以按比例给宽度。
    var body: some View {
        ZStack {
            GuardShield().fill(color)
            // 星芒改成实心形状之后不能再「描边挖空」——它本来就是一整块。
            // 用底色去填,坐在墨色盾牌上就等于挖出了一个洞:和图标那边
            // (拿渐变当裁切区重画一遍)是同一个做法,只是这里底色是纯色。
            //
            // 毂和射线分两次画。塞进同一个 Shape 试过:SwiftUI 的 addEllipse
            // 与手写多边形绕向相反,非零绕数下重叠区相互抵消,中心会留一个
            // 深色小洞(20pt 上就是一个黑点,像标中间被打了个洞)。
            // 同一个底色填两次,视觉上就是并集,不吃绕数规则的亏。
            Circle()
                .fill(knockout)
                .frame(width: box * 0.52 * 0.30, height: box * 0.52 * 0.30)
                .offset(y: -box * 0.04)
            ClaudeBurst()
                .fill(knockout)
                .frame(width: box * 0.52, height: box * 0.52)
                .offset(y: -box * 0.04)
        }
        .frame(width: box * 0.8, height: box)
    }
}

private struct Card<Content: View>: View {
    var padding: CGFloat = 0
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .cardSurface()
    }
}

/// 自绘的转圈,给「正在核对 / 正在修复 / 正在扫描」这类临时态用。
///
/// 不用系统 `ProgressView`:那个小菊花在浅色卡上是一团灰糊,粗细和整屏的
/// 细线圆角语言也不搭。这里只画一段弧,慢、细、和主题色一致。
///
/// 单独成一个视图,是因为动画必须在「它自己 appear」那一刻起。写在父视图的
/// onAppear 里改 @State,会和首帧的渲染挤进同一个事务,SwiftUI 直接把它当成
/// 初值 —— 弧线纹丝不动。
private struct SpinRing: View {
    var size: CGFloat = 12
    var lineWidth: CGFloat = 1.5
    var duration: Double = 0.9
    var trimEnd: CGFloat = 0.24
    var color: Color = ClaudeTheme.muted
    /// 弧长跟着呼吸(0.55↔1.0 倍)。行内那个 9~12pt 的小圈不开:尺寸太小,
    /// 弧长一变只像在抖;92pt 的主环才有地方让这段变化被看见。
    var rhythm: Bool = false
    @State private var angle: Double = 0
    @State private var swell = false

    var body: some View {
        Circle()
            .trim(from: 0, to: trimEnd * (rhythm ? (swell ? 1 : 0.55) : 1))
            .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(angle))
            .onAppear {
                angle = 0
                withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                    angle = 360
                }
                guard rhythm else { return }
                // 呼吸周期和转速同长(autoreverses 一进一出),于是「转两圈、
                // 弧长长一次再收一次」。匀速转是机器在空转,有收放才像在数东西。
                withAnimation(.easeInOut(duration: duration).repeatForever(autoreverses: true)) {
                    swell = true
                }
            }
    }
}

/// 巡检驻守条。
///
/// 「它还在盯着」这件事必须看得见 —— 一个静止的「保镖在线」和一张截图没区别。
/// 但凭据不是循环动画,是右侧那行**每秒自己走字**的「心跳 N 秒前」:
/// 脚本每巡逻一轮吐一行 `BEAT:<epoch>`,心跳一断,这个数字就停在那儿不动,
/// 同时标题转成警告色。数字走不动了,比任何转圈都更说明问题。
///
/// 所以这条带子上没有涟漪、没有呼吸底盘 —— 一个由心跳驱动的动画,
/// 一旦丢帧或卡住(而心跳其实还好),屏幕上就会谎报「它不动了」。
/// 用时间戳说话,不会骗人,也不用为它再画一个圆。
private struct GuardBand: View {
    @ObservedObject var vm: VM
    /// 每秒走一格。只用来把「最近心跳 3 秒前」和失联判定刷新出来。
    @State private var now = Date()

    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    /// 心跳是否新鲜。巡检 10s 一轮,连丢两轮(26s)才算失联 ——
    /// 一次 curl 抖动不该让界面闪红。
    private var fresh: Bool {
        guard vm.guarding else { return false }
        guard let beat = vm.lastBeat else { return true }   // 刚起,第一轮还没跑完
        return now.timeIntervalSince(beat) < vm.beatTimeout
    }

    private var tone: Color {
        if vm.drilling { return ClaudeTheme.muted }
        if !vm.guarding { return ClaudeTheme.muted }
        return fresh ? ClaudeTheme.success : ClaudeTheme.warning
    }

    private var title: String {
        // 演练期间巡检是**我们主动停的**,不是它自己掉了 —— 不区分的话,
        // 用户点完「复验」会看到带子翻成「巡检未启动」,以为演练把守护弄坏了。
        if vm.drilling { return "巡检已暂停" }
        if vm.intercepted { return vm.interceptionShortTitle }
        if !vm.guarding { return "巡检未启动" }
        return fresh ? "运行巡检中" : "巡检失联"
    }

    private var subtitle: String {
        if vm.drilling { return "正在做断开演练，跑完自动恢复守护" }
        if vm.intercepted { return "下一次重新检查通过后才会继续守护" }
        if !vm.guarding { return "检查通过后自动开始守护 · 点「重新检查」" }
        if !fresh { return "超过 \(Int(vm.beatTimeout)) 秒没收到心跳 · 守护可能已中断" }
        // 正常态**不写字**。原来这里常驻一句「随 App 常驻 · 每 10 秒巡逻一轮,
        // 出口变化立刻停掉 Claude」—— 它解释的是机制,不是状态:一个每屏都写着
        // 「我在正常工作」的注脚,读三次之后就只是背景噪点,还占掉一行呼吸。
        // 标题「驻守中」+ 右边自己走字的心跳已经说完了。机制留在 tooltip 里。
        return ""
    }

    var body: some View {
        HStack(spacing: Geo.inline) {
            glyph

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(Type.bodyStrongFont)
                    .foregroundColor(fresh ? ClaudeTheme.ink : tone)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Type.microFont)
                        .foregroundColor(ClaudeTheme.faint)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 10)

            // 右侧只放一句。原来是「已驻守 3 分 · 心跳 12 秒前」两段拼起来,
            // 没驻守时也照样拼,于是成了「未驻守 · —」—— 一个分隔符加一根横杠,
            // 像两件事都没成。现在没驻守就只说没驻守。
            Text(metaText)
                .font(Type.microFont)
                .monospacedDigit()
                .foregroundColor(fresh ? ClaudeTheme.muted : ClaudeTheme.faint)
                .lineLimit(1)
                .fixedSize()
        }
        // 它现在是一张独立的卡，内边距由调用点给（跟着「卡片左右 32」的规矩走，
        // 否则这枚图标会比上面那枚圆环左边缺 18pt，两张卡的左边缘对不上）。
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(tick) { now = $0 }
        // 正常态那句机制说明（「随 App 常驻 · 每 10 秒巡逻一轮」）不在版面上,
        // 但也不能丢 —— 想知道「它到底在盯什么」的人,悬停就能读到。
        .help("随 App 常驻 · 每 10 秒巡逻一轮，出口变化立刻停掉 Claude")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(subtitle)，\(metaText)")
    }

    // MARK: 图形

    private var glyph: some View {
        // 用**线框**盾牌,不用实心。
        //
        // 15pt 的 shield.fill 是一整块实色,在浅灰带子上就是一个墨点 ——
        // 上一版底下还垫着一个 30pt 同色圆盘,两团糊在一起,这就是那条带子
        // 看起来脏的全部原因。线框在同样尺寸下还是「一个图形」,
        // 不会变成一块污渍。
        // 用**自绘品牌标**（和窗口标题、菜单栏图标同一组控制点），不用系统盾牌符号:
        // 系统那枚是线性图标,整屏已经不画线了,只剩它是几根细线。
        // 挖空底色取 inset —— 它就坐在那块内凹面上。
        Group {
            if vm.intercepted {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(tone)
            } else {
                GuardMark(box: 15, color: tone, knockout: ClaudeTheme.inset)
            }
        }
        .frame(width: 22, height: 22)
    }

    // MARK: 文案

    /// 右侧那一句。没驻守就只说「未驻守」—— 不驻守的时候没有心跳可报。
    private var metaText: String {
        guard vm.guarding else { return "未驻守" }
        return "\(dutyText) · \(beatText)"
    }

    private var dutyText: String {
        guard vm.guarding, let since = vm.guardSince else { return "未驻守" }
        let s = max(0, Int(now.timeIntervalSince(since)))
        if s < 60 { return "已驻守 \(s) 秒" }
        if s < 3600 { return "已驻守 \(s / 60) 分" }
        let h = s / 3600, m = (s % 3600) / 60
        return m == 0 ? "已驻守 \(h) 小时" : "已驻守 \(h) 小时 \(m) 分"
    }

    private var beatText: String {
        guard let beat = vm.lastBeat else { return "等待首次心跳" }
        let s = max(0, Int(now.timeIntervalSince(beat)))
        if s < 2 { return "心跳 刚刚" }
        if s < 60 { return "心跳 \(s) 秒前" }
        return "心跳 \(s / 60) 分钟前"
    }
}

struct ContentView: View {
    @ObservedObject var vm: VM
    /// 只用于量高度:去掉 ScrollView,让内容摊成自然高度。
    /// AppDelegate 拿它算窗口该多高,算完就丢,不显示。
    var measureOnly = false
    /// 量高时必须把宽度钉死。不钉的话 NSHostingView 会按内容理想宽度去量,
    /// 和真实窗口差几十 pt,换行数就变了,量出来的高度对不上。
    var measureWidth: CGFloat? = nil

    @State private var showNotice = false
    @State private var showFingerprint = false
    @State private var showAIPrompt = false
    @State private var showHistory = false
    /// `--latency` 直接打开洞察窗,只为了截图/回归时不用手点。
    @State private var showLatency = CommandLine.arguments.contains("--latency")
    @State private var hoveredRow: String?
    @State private var hoveredAccount: String?

    static let width: CGFloat = 1000
    static let height: CGFloat = 660

    /// 脚本只会用这几个词表达「这一项没事」。它们不携带任何新信息,
    /// 界面不该把同义词再抄一遍 —— 空串也算,那是脚本没给 detail。
    private static let confirmationWords: Set<String> = ["", "通过", "已关闭", "走隧道"]

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(spacing: 0) {
                toolbar
                if let strip = noticeStrip {
                    strip.transition(.opacity.combined(with: .move(edge: .top)))
                }

                if measureOnly {
                    mainContent
                } else {
                    ScrollView(.vertical, showsIndicators: true) { mainContent }
                }

                footer
            }
        }
        // 窗口用 fullSizeContentView,SwiftUI 会替标题栏留一条安全区。
        // 量高的探针没有窗口,拿不到这条安全区,量出来就比真实内容矮一截。
        // 干脆两边都不要安全区,布局自己让开红绿灯(工具栏左侧 86pt 就是干这个的)。
        .ignoresSafeArea()
        .frame(minWidth: measureOnly ? 0 : 860, minHeight: measureOnly ? 0 : 560)
        .frame(width: measureWidth)
        .animation(.easeInOut(duration: Motion.state), value: vm.phase)
        .animation(.easeInOut(duration: Motion.state), value: vm.intercepted)
        .animation(.easeInOut(duration: Motion.micro), value: vm.fixNotice)
        .sheet(isPresented: $showAIPrompt) { AIPromptSheet(text: vm.aiPrompt) }
        .sheet(isPresented: $vm.showSettingsSheet) { CheckSettingsView(vm: vm) }
        .sheet(isPresented: $showNotice) { NoticeView(vm: vm) }
        .sheet(isPresented: $vm.showCriticalNotice) { NoticeView(vm: vm) }
        .sheet(isPresented: $showFingerprint) { FingerprintView(text: vm.fingerprint) }
        .sheet(isPresented: $showHistory) { IncidentHistorySheet(vm: vm) }
        .sheet(isPresented: $showLatency) { LatencyInsightSheet(vm: vm) }
        .sheet(isPresented: $vm.showNodeScan) { NodeScanSheet(vm: vm) }
    }

    /// 主区内容。窗口高度就是按它量出来的,所以量高模式下必须和滚动模式
    /// 用同一份布局,否则量到的和看到的差一截。
    private var mainContent: some View {
        // 组间 32、组内 10 —— 差 3.2 倍。之前是 22 和 11,所有间距都在 20 上下,
        // 每样东西看起来同等重要,眼睛找不到分组。
        VStack(alignment: .leading, spacing: Geo.group - 8) {
            heroCard
            accountSection
            // 两列而不是一列:16 行竖着堆,窗口要么高到离谱,要么矮到要滚动。
            // 等宽由 checkCard 末尾的 maxWidth: .infinity 保证（实测两卡均 464.5pt、间隙 10.5pt）,
            // 这里不要再包一层 frame —— 同一件事说两遍,量高时反而会改到提案高度。
            // 两张清单卡之间 14:它们各自带着 8 行字,hairline 已经没有了,
            // 只靠 10pt 的缝分家会糊成一张大卡。
            HStack(alignment: .top, spacing: 14) {
                checkCard("核心安全基线", note: "不可关闭 · 每次启动都校验", rows: hardRows)
                checkCard("加固与提示", note: "可关闭 · 关闭后不参与拦截", rows: softRows)
            }
        }
        .padding(.horizontal, Geo.gutter + 2)
        .padding(.top, 10)
        .padding(.bottom, Geo.group)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 工具栏

    private var toolbar: some View {
        HStack(spacing: 10) {
            // 品牌标记。原来是 SF Symbol 的盾牌 —— 那是系统图标，不是我们的图形，
            // 而且和 App 图标不是同一个东西（图标里是一枚带对号的盾，这里是一枚半填充盾），
            // 两处对不上。现在两处画的是同一个路径。
            //
            // 20pt 上不再套「墨色方块 + 白盾」两层：那个组合在 20pt 会糊成一圈白线，
            // 看着像线框图标。盾牌自己就是标记，实心墨色，对号是挖空的一笔。
            GuardMark(box: 20)
                .frame(width: 20, height: 20)

            Text("Claude 环境检查器")
                .font(Type.titleFont)
                .foregroundColor(ClaudeTheme.ink)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            ClaudeIconButton(systemName: "arrow.clockwise", help: "重新检查环境", disabled: vm.isBusy) {
                vm.refresh()
            }
            ClaudeIconButton(systemName: "waveform.path.ecg", help: "设备指纹体检(字体/GPU/虚拟机)", disabled: vm.isBusy) {
                showFingerprint = true
                vm.inspectFingerprint()
            }
            ClaudeIconButton(systemName: "gearshape", help: "检查设置与诊断日志") {
                vm.showSettingsSheet = true
            }
            ClaudeIconButton(systemName: "info.circle", help: "安全边界说明与公告") {
                showNotice = true
                vm.announcements.markAllRead()
            }
            .overlay(alignment: .topTrailing) {
                // 未读红点:缓存里有公告、seen 里没有。点开公告页即整批已读。
                if vm.announcements.hasUnread {
                    Circle()
                        .fill(Color(red: 0.85, green: 0.25, blue: 0.20))
                        .frame(width: 7, height: 7)
                        .offset(x: 3, y: -1)
                }
            }
        }
        .padding(.leading, 86)   // 让开红绿灯
        .padding(.trailing, 20)
        .padding(.top, 3)        // 与红绿灯同一行:标题栏就是工具栏
        .padding(.bottom, 12)
    }

    // MARK: 主视觉:一眼看到「现在到底什么状态」

    private var heroCard: some View {
        Card {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: Geo.group) {
                healthRing

                VStack(alignment: .leading, spacing: 7) {
                    // 17pt 的标题和 13pt 的徽章放一行时，默认的垂直居中会让徽章
                    // 浮在标题的视觉中线上 —— 两行字各有各的基线，看着像没对齐。
                    // 按首行基线对齐，两个不同字号才站在同一条线上。
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(heroTitle)
                            .font(Type.titleFont)
                            .foregroundColor(ClaudeTheme.ink)
                            .lineLimit(1)
                        heroBadge
                    }
                    // 结论行原来是 17pt medium —— 和标题同号，两行一样大挤在一起，
                    // 眼睛不知道先读哪行。现在降回正文 13pt：标题 17 回答「什么状态」，
                    // 结论 13 + 状态色回答「为什么」，元信息 12。
                    // 17 / 13 / 12 正好是系统的 title2 / body / caption 三档。
                    Text(heroVerdict.text)
                        .font(Type.labelFont)
                        .foregroundColor(heroVerdict.color)
                        .lineLimit(2)
                        // 结论会折成两行，中文必须给行距，否则第二行贴着第一行。
                        .lineSpacing(Type.lineGap)
                        .fixedSize(horizontal: false, vertical: true)
                    heroMetaRow
                }

                Spacer(minLength: 16)

                HStack(spacing: 10) {
                    // 检查是这个工具的主动作,给它一个正经按钮 —— 工具栏上那个
                    // 11pt 的刷新图标,用户根本不会去找。
                    Button { vm.refresh() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10, weight: .semibold))
                            Text(vm.phase == .checking ? "检查中…" : "重新检查")
                                .font(Type.labelFont)
                        }
                        .foregroundColor(ClaudeTheme.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        // 方角 10,不做胶囊。胶囊是消费级 App 的默认形状,
                        // 工具里的按钮应该是方角 —— 它要看起来能按,不是能捏。
                        .background(RoundedRectangle(cornerRadius: Geo.controlRadius,
                                                     style: .continuous)
                            .fill(ClaudeTheme.inset))
                        .contentShape(RoundedRectangle(cornerRadius: Geo.controlRadius,
                                                       style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isBusy)
                    .opacity(vm.isBusy ? 0.55 : 1)
                    .keyboardShortcut("r", modifiers: .command)
                    .help("重新逐项检查环境（⌘R）")

                    if fixableProblemCount > 0 && !vm.isBusy {
                        // 按钮带上数字:5 项问题里只有 2 项能自动修,写「一键修复」
                        // 会让人以为点完就全绿了。已守护时处理的是提示项,不是故障。
                        FixActionButton(label: vm.phase == .ready
                                            ? "处理 \(fixableProblemCount) 项提示"
                                            : "修复 \(fixableProblemCount) 项",
                                        prominent: true) { vm.fixAll() }
                    }
                }
                .fixedSize()
            }
            // 上松下紧：上面是结论区，下面是同一张卡里的守护面。
            // 32 / 20 的不对称不是随手给的 —— 守护面自己还有 12 的内边距，
            // 加起来下沿才和上沿的 32 差不多，视觉上不会「底边更挤」。
            .padding(EdgeInsets(top: Geo.group, leading: Geo.group,
                                bottom: 20, trailing: Geo.group))
            .frame(maxWidth: .infinity, alignment: .leading)

            // 「已守护」是结论,这一条是凭据 —— 结论和「凭什么」挨着放,
            // 用户才不用猜这个绿字是哪儿来的。
            //
            // 用**一块内凹面**而不是一条发丝线来分隔：线是「线框」那套语言，
            // 一屏里每多一条 1pt 的线，界面就多一分图纸感。内凹面本身就是一个
            // 已经存在的表面色（inset），不新增颜色，只是把「换了一件事」写成
            // 「换了一层」。
            // 这里**只有**巡检。演练曾经也挂在这块面里 —— 那条「断开演练没通过」
            // 会一直占着首屏第二行,而它能做的事只有一件:把网断掉一次。
            // 一个只在「主动断网」时才有意义的高危动作,不该靠首屏提示去催;
            // 现在它退到「检查设置 · 高级」里,首屏不再有第二行。
            GuardBand(vm: vm)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: Geo.innerRadius, style: .continuous)
                    .fill(ClaudeTheme.inset)
            )
            .padding(.horizontal, Geo.group)
            .padding(.bottom, Geo.group - 10)
            }
        }
    }

    /// 结论:一句话说清「现在能不能用」。
    /// 分数是给一眼扫的,结论是给做决定的 —— 85 分配一句「无法启动」比
    /// 只有分数有用得多,之前两样都没有。
    private struct Verdict {
        let short: String
        let text: String
        let color: Color
    }

    /// 唯一的结论来源。检查落定后一律走 `HealthSummary.evaluate`,
    /// 视图这边只负责把「进行中」的几种临时态翻译成人话。
    private var healthSummary: HealthSummary {
        if vm.intercepted { return HealthSummary(score: 0, level: .cannotStart, badge: "已拦截",
                                                 headline: "已自动停止 Claude") }
        switch vm.phase {
        case .checking:
            // 标题已经写了「正在检查」,徽章再写一遍就是重复;换成进度更有用。
            let done = vm.rows.filter { !vm.rechecking.contains($0.name) }.count
            return HealthSummary(score: 0, level: .notice,
                                 badge: "\(done)/\(vm.rows.count)",
                                 headline: "正在逐项核对 \(vm.rows.count) 项")
        case .fixing:
            return HealthSummary(score: 0, level: .notice, badge: "处理中",
                                 headline: "正在修复可自动处理的问题")
        case .switching:
            return HealthSummary(score: 0, level: .notice, badge: "切换中",
                                 headline: "正在切换账号，随后会重新检查")
        case .ready, .done, .failed:
            return HealthSummary.evaluate(vm.rows)
        }
    }

    private var heroVerdict: Verdict {
        let s = healthSummary
        if vm.intercepted {
            return Verdict(short: s.badge, text: "\(vm.interceptionShortTitle) · \(interceptedReason)", color: s.color)
        }
        switch vm.phase {
        case .checking, .fixing, .switching:
            return Verdict(short: s.badge, text: s.headline, color: ClaudeTheme.terracotta)
        case .ready, .done, .failed:
            return Verdict(short: s.badge, text: s.headline, color: s.color)
        }
    }

    private var passedCount: Int {
        vm.rows.filter { $0.state == .ok }.count
    }

    // 环色只有一处来源：`healthSummary.color`（ok / notice / cannotStart）。
    // 曾经有过 scoreColor（≥85 绿 / 60–84 琥珀 / <60 红），结果「分数 80、徽章写
    // 可以启动」这一屏里整圈是琥珀色 —— 见 HealthSummary.color 上的注释。

    /// 圆环 + 通过项数。这里**不显示分数**。
    ///
    /// 分数是一个「软信号加权」的合成分，而这一屏真正要回答的只有一件事：
    /// 现在能不能启动 Claude。把两者塞进同一个数字里必然误导 ——
    /// 实测场景：IP 纯净度 49 分（转租机房），徽章写「可以启动」，
    /// 环里却是「80 分」配一圈琥珀色，用户只会得出「不能用了」。
    ///
    /// 环本身的排布（2026-11-06 用户：「圆形没问题，是你之前排布太丑」）：
    ///   · 环径 92、描边 3 —— 原来是 80 / 5，粗环配大字像仪表盘；细环才像工具；
    ///   · 弧是**连续**的，不是分段。试过 16 段（一段一项）：段长只比缝宽一点，
    ///     整体读起来是「加载中的虚线 spinner」，比原来更廉价，已否决；
    ///   · 环内**一行**「16/16」+ 一行「项通过」。原来两行是「16」和「/16 项」，
    ///     两个 16 挨着、斜杠贴着分母往下沉，得先解析一次才知道哪个是通过数；
    ///     现在分母跟主数字同基线、斜杠两侧留 3pt，「16/16」是一个整体；
    ///   · 值与分母约 2:1，分母用中间那档灰（8.8:1）而不是最浅的 faint（4.6:1）——
    ///     12pt 下 faint 太浅，扫一眼会读成「16」而不是「16/16」。
    ///   · 单位（项通过）留在环内：挪到环外会把整个左块顶高，卡片看着左高右低。
    private var healthRing: some View {
        ZStack {
            Circle()
                .stroke(ClaudeTheme.hairline, lineWidth: Self.ringStroke)
            // 核对期间**不画**进度弧。两段弧同色同环叠在一起:进度弧填到哪儿,
            // 转着的那段就隐身到哪儿 —— 截图上看起来就是一圈断掉的橙环,
            // 既不是进度也不是转圈。核对时的进度由下面两张卡的进度条负责,
            // 这枚环只做一件事:证明它还在动。
            if !heroBusy {
                Circle()
                    .trim(from: 0, to: ringProgress)
                    .stroke(healthSummary.color,
                            style: StrokeStyle(lineWidth: Self.ringStroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: Motion.emphasis), value: ringProgress)
            }
            if heroBusy {
                // 转的就是**这圈环本身**,不是环里另放一个小圈。
                //
                // 试过两版都不对:先是系统 ProgressView(缩到 8pt 只剩一颗灰点),
                // 再是 22pt 的自绘小圈 —— 92pt 的空环里躺着一小段橙弧,
                // 截图上看就是一道随手的划痕,既不像「在转」,也不像「进度」。
                // 环本来就是这个位置唯一的主体,让它自己转才是这一屏该有的样子:
                // 描边 3、弧长 18%、1.1 秒一圈,和整屏「细线 + 主题色」同一套语言。
                SpinRing(size: Self.ringSize, lineWidth: Self.ringStroke,
                         duration: 1.1, trimEnd: 0.18, color: healthSummary.color,
                         rhythm: true)
            } else {
                VStack(spacing: 3) {
                    // 分子分母拼进**同一个 Text**，而不是 HStack 两段。
                    // HStack 靠 firstTextBaseline 对基线，斜杠那一段的字体度量
                    // 会让它看起来「浮」在数字上方；拼成一串就没有这个问题，
                    // 字距和基线都由排版引擎自己算，「16/16」是一个整体。
                    (
                        Text("\(passedCount)")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundColor(ClaudeTheme.ink)
                        + Text("/\(vm.rows.count)")
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundColor(ClaudeTheme.muted)
                    )
                    .monospacedDigit()
                    .tracking(-0.4)
                    .contentTransition(.numericText())
                    Text("项通过")
                        .font(.system(size: 10.5, weight: .regular))
                        .tracking(0.8)
                        .foregroundColor(ClaudeTheme.faint)
                }
            }
        }
        .frame(width: Self.ringSize, height: Self.ringSize)
        .accessibilityLabel("\(vm.rows.count) 项中 \(passedCount) 项通过，\(heroVerdict.text)")
    }

    /// 环径与描边。92 / 3 是「环是边框、数字是主体」的那一档；
    /// 再粗就会盖过环里的字，再细在小尺寸下会断续。
    private static let ringSize: CGFloat = 96
    // 4 → 5.5:圆环是这一屏唯一的图形结论,4pt 在 Retina 上细得像一根装饰线,
    // 和右边 17pt 的标题不成比例。描边加粗后「16/16」才像是被这一圈框住的。
    private static let ringStroke: CGFloat = 5.5

    /// 走多少圈。仍是「通过项数 / 总项数」，不是分数。
    private var ringProgress: CGFloat {
        guard !vm.rows.isEmpty else { return 0 }
        return CGFloat(passedCount) / CGFloat(vm.rows.count)
    }

    /// 状态徽章:标题右边的小标签。
    ///
    /// 原来是「彩色胶囊 + 彩色字」,属于规范点名要禁的彩色填充 ——
    /// 一屏里出现五六个彩色胶囊之后,颜色就不再指示异常,只是装饰。
    /// 现在是「一个小圆点 + 着色文字」,同样的信息量,没有色块。
    private var heroBadge: some View {
        let v = heroVerdict
        return HStack(spacing: 4) {
            if vm.phase != .checking {
                Circle().fill(v.color).frame(width: 5, height: 5)
            }
            Text(v.short)
                .font(Type.labelFont)
                .foregroundColor(v.color)
        }
        .fixedSize()
    }

    /// 出口 IP 单独拎出来做 chip:这是用户最常看的一行,埋在一句话里读不快。
    /// 脚本真实输出是 `144.172.103.106/US`,夹具和旧版是 `144.172.103.106 (US)` ——
    /// 两种都得拆开,否则整个「IP (US)」会挤进 chip,把后面的正文挤折行。
    private var exitParts: (ip: String, region: String) {
        let raw = vm.rows.first { $0.name == "出口 IP" }?.detail ?? ""
        if let slash = raw.firstIndex(of: "/") {
            let ip = String(raw[raw.startIndex..<slash])
            let rest = raw[raw.index(after: slash)...]
            let region = rest.split(separator: " ").first.map(String.init) ?? ""
            return (ip, region)
        }
        if let paren = raw.firstIndex(of: "(") {
            let ip = raw[raw.startIndex..<paren].trimmingCharacters(in: .whitespaces)
            let rest = raw[raw.index(after: paren)...]
            let region = rest.split(separator: ")").first.map(String.init) ?? ""
            return (ip, region)
        }
        return (raw, "")
    }

    private var exitIP: String { exitParts.ip }
    private var exitRegion: String { exitParts.region }

    private var heroMetaRow: some View {
        let showRegion = !exitIP.isEmpty && !heroBusy && !exitRegion.isEmpty
        return HStack(spacing: 10) {
            if !exitIP.isEmpty && !heroBusy {
                // IP 不再套一个浅灰底块。它本来就是这行里最该被读到的值,
                // 给它一块底色只是又多了一个色块;用主墨色 + tabular 数字已经够突出。
                // 字形跟着这一行走（比例字）,不单独用等宽 —— 否则「144…」是等宽、
                // 紧挨着的「US · 13/15」是比例,一行两种字形。
                HStack(spacing: 4) {
                    Image(systemName: "network")
                        .font(.system(size: 9))
                        .foregroundColor(ClaudeTheme.faint)
                    Text(exitIP)
                        .font(Type.microFont)
                        .monospacedDigit()
                        .foregroundColor(ClaudeTheme.ink)
                        .lineLimit(1)
                }
            }
            if showRegion {
                // 原来这里是 medium + ink,和 IP 抢注意力:一行里出现两个「最重」,
                // 就等于没有最重。地区是 IP 的附属(106.US 是一个整体),降成常规重。
                Text(exitRegion)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
            }
            if !heroDetail.isEmpty {
                // 只有前面接了内容时才要点。detail 为空时(已守护态)这个点
                // 会孤零零挂在行首,看着像渲染坏了。
                if showRegion || (!exitIP.isEmpty && !heroBusy) { separatorDot }
                Text(heroDetail)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
                    .lineLimit(2)
                    .lineSpacing(Type.microLineGap)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // 这里以前还有一句「13/15 项通过」。现在圆环里就是「13 / /15 项」，
            // 同一屏两个一模一样的数字，读者会以为它们不是一回事（一个讲分值、
            // 一个讲项数）。通过数只留圆环那一处。
            Spacer(minLength: 0)
        }
    }

    private var separatorDot: some View {
        Text("·").font(Type.microFont).foregroundColor(ClaudeTheme.faint)
    }

    private var problemCount: Int {
        vm.rows.filter { $0.state == .fail || $0.state == .config || $0.state == .warn }.count
    }

    /// 有多少项是脚本真能修的。全是手动项时不显示「一键修复」——
    /// 点了也修不了,不如不给这个按钮。
    private var fixableProblemCount: Int {
        vm.rows.filter {
            ($0.state == .fail || $0.state == .config || $0.state == .warn) && VM.fixableNames.contains($0.name)
        }.count
    }

    private var heroBusy: Bool {
        switch vm.phase {
        case .checking, .fixing, .switching: return true
        default: return false
        }
    }

    /// 标题只写「状态」,结论写「能不能用」。两者分工,不互相重复:
    /// 之前标题和徽章都写「已拦截」,同一句话说两遍。
    private var heroTitle: String {
        if vm.intercepted { return "已停止" }
        switch vm.phase {
        case .checking: return vm.installing ? "正在安装系统组件" : "正在检查"
        case .fixing: return "正在修复"
        case .switching: return "正在切换账号"
        case .done: return vm.banner.isEmpty ? "已切换" : vm.banner
        case .failed: return vm.coreMissing ? (vm.installing ? "正在安装系统组件" : "系统组件未就绪") : "检查未通过"
        case .ready: return "已守护"
        }
    }

    private var heroDetail: String {
        if vm.intercepted { return interceptedReason }
        switch vm.phase {
        case .checking:
            if vm.installing { return vm.installMessage }
            // 结论句已经写了「正在逐项核对 N 项」,这里再来一句「正在核对 N 项
            // 环境指标」就是同一句话说两遍。检查中时元信息行留空。
            return ""
        case .fixing:
            return vm.banner.isEmpty ? "正在自动修复，若弹出密码框请输入开机密码" : vm.banner
        case .switching:
            return vm.banner.isEmpty ? "切换前会重新检查一遍环境" : vm.banner
        case .done:
            return "账号 \(vm.current) 已就绪"
        case .failed:
            if vm.coreMissing {
                return vm.installing ? "安装期间请保持 App 打开" : "确认代理与 TUN 已开启，然后点击「重试安装」"
            }
            return pendingSummary()
        case .ready:
            // 出口 IP、通过数都已经拆成 chip 和右侧计数,这里再说一遍是重复。
            return ""
        }
    }

    /// 顶部只丢一个「N 项未通过」,用户还得自己数是哪几项、更不知道下一步做什么。
    /// 这里直接点名,并且把「能修几项、几项得自己动手」说清楚 —— 只说
    /// 「点一键修复」最坑:点了还剩三项红的,用户会以为按钮坏了。
    private func pendingSummary() -> String {
        let problems = vm.rows.filter { $0.state == .fail || $0.state == .config || $0.state == .warn }
        guard !problems.isEmpty else { return "Claude 不会启动" }
        let names = problems.map(\.name)
        let head = names.count <= 2
            ? names.joined(separator: "、")
            : "\(names.prefix(2).joined(separator: "、")) 共 \(names.count) 项"
        let fixable = problems.filter { VM.fixableNames.contains($0.name) }.count
        let manual = problems.count - fixable
        if manual == 0 { return "\(head) · 点「修复」即可" }
        // 「修不了的」不都是「换节点」。以前一律写成「换节点」,可 DNS 没走隧道
        // 要去客户端改设置,把它说成换节点就是把用户支到错的方向。
        let nodeBound = problems.filter { VM.nodeBoundNames.contains($0.name) }.count
        let byHand = manual - nodeBound
        if fixable == 0 {
            return byHand == 0 ? "\(head) · 需要换节点或线路" : "\(head) · 需要手动处理"
        }
        if byHand == 0 { return "\(head) · \(fixable) 项可修，\(nodeBound) 项换节点" }
        return "\(head) · \(fixable) 项可修，\(byHand) 项需手动"
    }

    // MARK: 提示条

    private var noticeStrip: AnyView? {
        if vm.isBusy && !vm.banner.isEmpty && (vm.phase == .fixing || vm.phase == .switching) {
            return nil   // hero 已经把这句说清楚了,不重复
        }
        if !vm.startupRaceHint.isEmpty {
            return AnyView(
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(Type.microLabelFont)
                        .foregroundColor(ClaudeTheme.brand)
                    Text(vm.startupRaceHint)
                        .font(Type.bodyFont)
                        .foregroundColor(ClaudeTheme.ink)
                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(ClaudeTheme.inset)
            )
        }
        if let rollback = vm.updateRollbackNotice {
            return AnyView(
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                        .font(Type.microLabelFont)
                        .foregroundColor(ClaudeTheme.brand)
                    Text(rollback)
                        .font(Type.bodyFont)
                        .foregroundColor(ClaudeTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button { vm.checkUpdate(); vm.showUpdateSheet = true } label: {
                        Text("检查更新")
                            .font(Type.labelFont)
                            .foregroundColor(ClaudeTheme.brandText)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(ClaudeTheme.inset)
            )
        }
        if !vm.fixNotice.isEmpty {
            return AnyView(
                HStack(spacing: 10) {
                    Image(systemName: "wand.and.stars")
                        .font(Type.microLabelFont)
                        .foregroundColor(ClaudeTheme.brand)
                    Text(vm.fixNotice)
                        .font(Type.bodyFont)
                        .foregroundColor(ClaudeTheme.ink)
                    Spacer(minLength: 8)
                    if fixableProblemCount > 0 {
                        Button { vm.fixAll() } label: {
                            Text("再修一次")
                                .font(Type.labelFont)
                                .foregroundColor(ClaudeTheme.brandText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                // 提示条也改成中性底 + 着色图标:彩色底条是又一种「第三种表面」,
                // 而它承载的信息(修了几项)并不需要一整块颜色来强调。
                .background(ClaudeTheme.inset)
            )
        }
        return nil
    }

    /// banner 里带「已自动停止 Claude：」前缀,hero 已经说了这件事,去掉免得念两遍。
    private var interceptedReason: String {
        let prefix = "已自动停止 Claude："
        return vm.banner.hasPrefix(prefix) ? String(vm.banner.dropFirst(prefix.count)) : vm.banner
    }

    // MARK: 账号

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                // 分区标题必须比内容更重。之前这里 11pt、行名 12.5pt ——
                // 标题比正文还小,读者找不到「这一块在讲什么」。
                // 前面那个橙色圆点去掉了:它不是信息,只是又一个色块,
                // 而这一屏的色块已经够多了。
                Text("隔离实例槽位")
                    .font(Type.titleFont)
                    .foregroundColor(ClaudeTheme.ink)
                    .help("每个账号一套独立的环境与凭据，切换时整包换掉")
                Spacer(minLength: 6)
                if !vm.incidents.isEmpty {
                    Button { showHistory = true } label: {
                        HStack(spacing: 4) {
                            Text("全部记录")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .font(Type.bodyFont)
                        // 纯导航入口，不带状态含义 —— 让出强调色额度给
                        // 「再修一次」和 24h 两个真正需要被看见的动作（§5 一屏 ≤3 处）
                        .foregroundColor(ClaudeTheme.muted)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            // 一行最多四张,超过就换行。
            //
            // 用 LazyVGrid 而不是 HStack:LazyVGrid 的列宽是**算出来的**,
            // 第五张卡落在下一行时仍是四分之一宽;HStack 会把它拉成整行,
            // 一张卡横在那儿像条广告。
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 236),
                                         spacing: 14, alignment: .leading)],
                      alignment: .leading, spacing: 14) {
                ForEach(vm.letters, id: \.self) { t in
                    accountCard(t)
                }
            }

            if let inc = vm.incidents.first {
                Button { showHistory = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 10))
                        // 不写「最近拦截」的话,这行紧挨着「已守护」,很容易被当成
                        // 当前状态 —— 明明守护正常,却读出一句「检查未通过」。
                        Text("最近拦截").font(Type.microLabelFont)
                        // 类型和原因往往重复(「检查未通过」+「运行中检查未通过:…」),
                        // 两句都留就是在同一行说两遍同一件事。原因更具体,留它。
                        Text(inc.reason.isEmpty ? inc.kind : shortReason(inc.reason))
                            .font(Type.microFont)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        Text(shortClock(inc.time))
                            .font(Type.microMono)
                            .monospacedDigit()
                            .fixedSize()
                    }
                    .foregroundColor(ClaudeTheme.faint)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(inc.reason.isEmpty ? "查看全部拦截记录" : "\(inc.reason)\n\n点击查看全部拦截记录")
            }
        }
    }

    /// 槽位卡:一张卡只回答两件事 —— 是哪个账号、现在能不能直接用。
    ///
    /// 之前这张卡是「六件小东西挤两行」:字母块 + 状态词 + 体积日期 + 独立指纹
    /// + CLI + 登录态。四张并排时每一张都在喊四句不同的话,整排看过去就是一片
    /// 碎屑。真正要回答的只有两件,其余降级或进 tooltip:
    ///
    ///   · 「独立指纹」四张全有 —— 同一个值写四遍不是信息,是装饰,已删;
    ///   · 「CLI 存档」缩成一枚 8pt 终端符号,知道的人认符号,不知道的人有 tooltip;
    ///   · 绑定出口的那个链子图标,原来**钉在卡片右上角**。它既不属于第一行也不
    ///     属于第二行,四张卡上各钉一枚,看起来就是四张贴纸;而且它紧贴着状态词,
    ///     读起来像「状态的一部分」。现在挪到第二行行尾:未绑定时只在悬停时淡入,
    ///     已绑定时常驻且把节点名一起写出来 —— 那才是有内容要说的状态。
    private func accountCard(_ t: String) -> some View {
        let isCurrent = vm.current == t
        let archived = vm.archived.contains(t)
        let subtitle = accountSubtitle(t)
        let node = vm.slotNodes[t] ?? ""
        let hovered = hoveredAccount == t

        return Button { vm.switchTo(t) } label: {
            HStack(alignment: .center, spacing: 11) {
                slotLetter(t, isCurrent: isCurrent, archived: archived)

                VStack(alignment: .leading, spacing: 3) {
                    // 第一行:状态 + 登录态。两者都是「现在能不能用」的一部分,
                    // 所以放在一行里;但字重不同 —— 状态是本卡的主语(13 semibold
                    // 仅当前槽位),登录态是补充(12 medium + 语义色)。
                    HStack(spacing: 6) {
                        Text(accountStateLabel(t))
                            .font(isCurrent ? Type.bodyStrongFont : Type.bodyFont)
                            .foregroundColor(isCurrent ? ClaudeTheme.ink : ClaudeTheme.muted)
                            .lineLimit(1)
                        // 登录态靠右。之前它紧跟状态词(「已保存 ✓已登录」),两个词
                        // 之间只有 6pt,读起来是一句话;而它带绿色、又比状态词响,
                        // 主次是反的。分开到行的两端,各占各的位。
                        Spacer(minLength: 6)
                        if archived {
                            loginChip(vm.slotLogin[t] ?? .unknown)
                        }
                    }

                    // 第二行:多大、哪天、绑了哪条线。全部是同一档的次要信息,
                    // 用等宽数字排,免得 473M / 8.0M 一列扫下来忽宽忽窄。
                    HStack(spacing: 4) {
                        if subtitle.isEmpty {
                            // 空槽位也要有第二行。只有一行字的卡在 58pt 高的框里
                            // 居中飘着,四张并排时它像一块没填满的占位框。
                            Text("首次切换时创建")
                                .font(Type.microFont)
                                .foregroundColor(ClaudeTheme.faint)
                                .lineLimit(1)
                        }
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(Type.microMono)
                                .monospacedDigit()
                                .foregroundColor(ClaudeTheme.faint)
                                .lineLimit(1)
                            if let stamp = vm.cliStamps[t] {
                                Image(systemName: "terminal")
                                    .font(.system(size: 8))
                                    .foregroundColor(ClaudeTheme.faint)
                                    .help("该槽位还存着 Claude Code 的 ~/.claude 与 ~/.claude.json"
                                          + "：\(stamp.size) · \(shortDate(stamp.date))")
                            }
                        }
                        // 绑定的出口写在体积日期后面:三者都是「这个槽位的档案
                        // 长什么样」的元数据,同一行、同一档字号。
                        if !node.isEmpty {
                            if !subtitle.isEmpty {
                                Text("·")
                                    .font(Type.microFont)
                                    .foregroundColor(ClaudeTheme.faint)
                            }
                            Text(node)
                                .font(Type.microFont)
                                .foregroundColor(ClaudeTheme.brandText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help("切到账号 \(t) 时固定走这条线")
                        }
                        Spacer(minLength: 0)
                    }
                    // 行尾给绑定菜单留出固定宽度,否则悬停时图标会压在这段文字上。
                    .frame(height: 15, alignment: .leading)
                }
                .padding(.trailing, 18)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            // 一排里的卡高度必须一样:空槽位只有一行字,不锁高度就会比邻卡矮一截,
            // 一排里凹下去一块。
            .frame(maxWidth: .infinity, minHeight: 58)
            // 当前槽位不铺陶土色底 —— 橙色是「需要你注意」的信号,选中不是异常;
            // 也不描边(整屏都不描边,这里描一条等于把它从版面上抠出来)。
            //
            // 「哪个在用」改成**一块实心竖条**:贴在卡内左侧 3pt,圆角跟卡走。
            // 它不是线,是一块颜色;四张卡并排时,扫一眼先看到的就是这条
            // —— 不用读状态词。
            // 四张卡统一白面。试过「在用的纯白、其余沉成 inset 灰」——
            // 灰的那三张读起来像「不可用」,而它们只是没在用。层级交给左边那条
            // 实心竖条:它是这一排唯一的深色块,眼睛先看到的就是它。
            .cardSurface(radius: Geo.cardRadius, fill: ClaudeTheme.card)
            .overlay(alignment: .leading) {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(ClaudeTheme.ink)
                        .frame(width: 3)
                        .padding(.vertical, 12)
                        .padding(.leading, 3)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Geo.cardRadius, style: .continuous))
            .animation(.easeOut(duration: Motion.micro), value: hovered)
            .animation(.easeOut(duration: Motion.micro), value: isCurrent)
        }
        .buttonStyle(.plain)
        .disabled(vm.isBusy)
        // 绑定入口挂在第二行行尾,不藏进右键菜单(之前扫描入口放在工具栏就被
        // 吐槽「找不到」)。overlay 而不是塞进 Button 的 label —— 嵌套的交互控件
        // 收不到点击。
        //
        // 常驻,但压到很淡,悬停才提亮。
        // 试过「未绑定时完全隐藏、悬停才淡入」—— 更干净,但入口等于藏起来了:
        // 用户不知道这排卡还能绑固定出口(工具栏上的扫描入口就吃过这个亏)。
        // 位置也有讲究:它现在坐在**第二行行尾**的空白里,和体积日期同一条基线;
        // 原来是钉在卡片右上角,既不属于第一行也不属于第二行,四张卡各钉一枚,
        // 看起来就是四张贴纸。
        .overlay(alignment: .bottomTrailing) {
            slotNodeMenu(t, bound: node)
                .padding(.trailing, 6)
                .padding(.bottom, 7)
                .opacity(hovered ? 1 : 0.45)
        }
        .onHover { inside in
            withAnimation(.easeOut(duration: Motion.micro)) {
                if inside { hoveredAccount = t }
                else if hoveredAccount == t { hoveredAccount = nil }
            }
        }
        .help(isCurrent
              ? "当前正在使用账号 \(t)。悬停卡片右下角可给它绑定固定出口"
              : "切换到账号 \(t)（会先重新检查一遍环境）。悬停卡片右下角可绑定固定出口")
    }

    /// 槽位字母块。三种身份三种底:当前=墨底白字、已建档=浅底墨字、空=白底描边浅字。
    /// 这是整排卡里唯一的深色块 —— 选中态就靠它,不再额外铺色。
    ///
    /// 「墨底白字」这条曾经被撤掉过一次,理由是「一屏里最深的一块比真正的异常还
    /// 抢眼」。那次撤掉之后,当前槽位只剩状态词的字重差(ink semibold vs muted
    /// regular)—— 而状态词说的是「未运行 / 已保存」,不是「这是你现在用的那个」,
    /// 于是四张卡里再也找不到当前账号。现在补回来,换成 28pt 的一小格:
    /// 一屏最响的仍然是 hero 的环,这一格只负责回答「我在哪个槽位」。
    private func slotLetter(_ t: String, isCurrent: Bool, archived: Bool) -> some View {
        // 空槽位不画方块,直接放一个「＋」——
        // 原来它是「白底 + 描边」的小方块,和旁边三个实心字母块并排时,
        // 整排第四格看着像个没填完的输入框。加号本身就是「这里能加」,
        // 不需要再给它一个框。
        Group {
            if archived || isCurrent {
                Text(t)
                    .font(Type.slotLetterFont)
                    .foregroundColor(isCurrent ? ClaudeTheme.card : ClaudeTheme.ink)
            } else {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(ClaudeTheme.faint)
            }
        }
        .frame(width: 28, height: 28)
        .background(isCurrent ? ClaudeTheme.ink
                              : (archived ? ClaudeTheme.inset : Color.clear),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .help(archived ? "账号 \(t) · 独立指纹（环境与凭据独立沙盒）"
                       : "账号 \(t) · 还没初始化,点一下就在这里新建")
    }

    /// 槽位 → 出口的绑定菜单。选项只来自最近一次扫描报告，
    /// 没扫过就先给一个「去扫描」，不让人手敲节点名（敲错就是切到不存在的线）。
    private func slotNodeMenu(_ t: String, bound: String) -> some View {
        let current = vm.nodeScanInfo["CURRENT"] ?? ""
        let candidates = vm.nodeCandidates
        return Menu {
            Section("账号 \(t) 切换时固定走") {
                if !current.isEmpty && !candidates.contains(where: { $0.leaf == current }) {
                    Button("当前出口 · \(current)") { vm.bindSlotNode(t, leaf: current) }
                }
                ForEach(candidates) { candidate in
                    Button(candidate.label) { vm.bindSlotNode(t, leaf: candidate.leaf) }
                }
                if candidates.isEmpty && current.isEmpty {
                    Button("先扫描候选出口…") { vm.scanNodes() }
                }
            }
            if !bound.isEmpty {
                Button("解除绑定（\(bound)）") { vm.clearSlotNode(t) }
            }
            Button("重新扫描候选出口…") { vm.scanNodes() }
        } label: {
            Image(systemName: bound.isEmpty ? "link.badge.plus" : "link")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(bound.isEmpty ? ClaudeTheme.faint : ClaudeTheme.brandText)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(vm.isBusy)
        .help(bound.isEmpty
              ? "给账号 \(t) 绑定一条固定出口"
              : "账号 \(t) 固定走 \(bound)。点这里改绑或解除")
    }

    /// 登录角标。三种确定状态各给一个图标 + 一句人话；
    /// 读不出来时**什么都不画** —— 猜一个「已登录」比不显示更糟。
    @ViewBuilder
    private func loginChip(_ state: SlotLogin) -> some View {
        switch state {
        case .loggedIn:
            loginBadge("checkmark.circle.fill", "已登录", ClaudeTheme.ok,
                       "会话有效，切过去可以直接用")
        case .expired:
            loginBadge("clock.badge.exclamationmark", "已过期", ClaudeTheme.warn,
                       "会话已过期，切过去要重新登录")
        case .loggedOut:
            loginBadge("exclamationmark.circle.fill", "未登录", ClaudeTheme.warn,
                       "这个槽位没有登录会话，切过去会停在登录页")
        case .unknown:
            EmptyView()
        }
    }

    private func loginBadge(_ symbol: String, _ text: String,
                            _ tint: Color, _ help: String) -> some View {
        HStack(spacing: 5) {
            // 图标 → 5pt 实心点。
            //
            // 原来这里是一枚带颜色的 SF 图标 + 同色文字,和左边 13pt 的状态词
            // 一样响 —— 于是「已登录」和「当前 · 运行中」读起来像同一类结论。
            // 现在点只负责给颜色(绿/橙),文字退回灰:一眼看到的是状态,
            // 需要细看时才读到登录态。两个轴靠**字号+颜色**分开,不靠位置。
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            // 12 号 + medium。它回答的是「切过去能不能直接用」，比体积日期重要,
            // 但不该和状态词(13 semibold)抢同一行的第一眼 —— 之前是 13 semibold,
            // 四张卡里那句绿色的「已登录」比「已保存」还响,主次是反的。
            Text(text)
                .font(Type.microFont)
                .foregroundColor(ClaudeTheme.muted)
        }
        .lineLimit(1)
        .fixedSize()
        .help(help)
    }

    func accountStateLabel(_ t: String) -> String {
        if vm.current == t {
            // 这一行说的是**这个槽位现在是什么**，不是「登录了没有」。
            // 原来写「使用中 / 未运行」：前者像在说登录态，后者像在说这个槽位坏了,
            // 而右边的「已登录」又是另一个轴 —— 两个词摆在一行里，谁也说不清
            // 哪个说的是「我在用它」。现在加「当前」前缀，把轴说清楚：
            //   当前 · 运行中 = 这个槽位在用，Claude 开着
            //   当前 · 未启动 = 这个槽位在用，但 Claude 没开
            // 登录态是右边那一条，和这个轴无关。
            return vm.claudeRunning ? "当前 · 运行中" : "当前 · 未启动"
        }
        return vm.archived.contains(t) ? "已保存" : "未初始化"
    }

    func accountSubtitle(_ t: String) -> String {
        // 空槽位返回空串,由调用方整行省略 —— 返回「空」的话,四张卡里
        // 两张会多出一行「空」,而上面已经写着「未初始化」了。
        guard vm.archived.contains(t) else { return "" }
        guard let stamp = vm.stamps[t] else { return "已建档" }
        return "\(stamp.size) · \(shortDate(stamp.date))"
    }

    private func shortDate(_ value: String) -> String {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4 else { return value }
        return "\(parts[1])-\(parts[2])"
    }

    // MARK: 检查清单

    private var hardRows: [CheckRow] { vm.rows.filter { !$0.canDisable } }
    private var softRows: [CheckRow] { vm.rows.filter { $0.canDisable } }

    private func checkCard(_ title: String, note: String,
                           rows: [CheckRow]) -> some View {
        let checking = rows.contains(where: { vm.rechecking.contains($0.name) })
        return Card {
            VStack(alignment: .leading, spacing: 0) {
                // 头:标题、计数。**副标题删掉了**。
                //
                // 「不可关闭 · 每次启动都校验」这句话是对的,但它不是这一屏该说的话 ——
                // 一张卡的表头只需要回答「这块是什么」,而这句话回答的是「这块的规则」。
                // 两张卡并排各挂一行 12pt 灰字,读者第一眼看到的是两行小字,
                // 不是两组结论。规则留在 tooltip 和设置里,表头只留标题。
                HStack(alignment: .center, spacing: Rhythm.gap) {
                    Text(title)
                        .font(Type.titleFont)
                        .foregroundColor(ClaudeTheme.ink)
                        .lineLimit(1)
                        .help(note)

                    Spacer(minLength: 8)

                    // 计数用「点 + 文字」而不是胶囊。胶囊是给需要被点、被注意的
                    // 东西用的,这里只是个数字。
                    HStack(spacing: 4) {
                        Circle()
                            .fill(countColor(rows))
                            .frame(width: 5, height: 5)
                        Text(countText(rows))
                            .font(Type.labelFont)
                            .monospacedDigit()
                            .foregroundColor(countColor(rows))
                    }
                    .fixedSize()
                }
                .padding(.horizontal, Rhythm.cardH)
                .padding(.top, Rhythm.cardTop)
                .padding(.bottom, checking ? 8 : Rhythm.cardBottom)

                // 检查进度。整轮要两三秒,没有进度感的话用户只看到一堆行在闪。
                // 只在核对时出现,平时不占位 —— 一条常驻的细线会被读成分隔线。
                if checking {
                    checkProgress(rows)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 9)
                        .transition(.opacity)
                }

                if vm.coreMissing {
                    setupPanel
                } else {
                    ZStack(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                                // 首轮逐条落定:没回来的项先不摆出来,查完一项现一行。
                                // 十六行一起挂转圈,读者看到的是「一整块在闪」;
                                // 一行行落下才有节奏,也才对得上「查到哪儿了」。
                                // 用透明度而不是位移/条件渲染:行高先占住,卡片不抽。
                                let shown = rowShown(row)
                                Group {
                                    // 16 行一律普通行:行级交互入口随「更优节点」项一起
                                    // 撤下(2026-11-24),节点扫描保留在菜单与报告面板。
                                    checkRow(row, index: idx)
                                }
                                .opacity(shown ? 1 : 0)
                                // 透明不等于不可点:按钮得跟着一起藏起来。
                                .allowsHitTesting(shown)
                                .animation(.easeOut(duration: Motion.state), value: shown)
                            }
                        }

                        // 一行都还没落定时这块是空的。留一句进度提示,
                        // 否则首屏的卡片看起来像坏掉了。
                        if checking && !rows.contains(where: { rowShown($0) }) {
                            Text("正在逐项核对 \(rows.count) 项…")
                                .font(Type.microFont)
                                .foregroundColor(ClaudeTheme.faint)
                                .padding(.top, 3)
                                .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, Rhythm.listInset)
                    .padding(.bottom, 12)
                }
            }
            // 两卡等高。这里撑的是**内容区**而不是外层 frame —— 只有内容先长满，
            // Card 的背景才会跟着长满；加在外面等于把卡片画小之后再套一个空框。
            //
            // 上一版为了躲「矮卡底部空 56pt 白」把等高撤了，改成各按内容收口。
            // 结果两卡高度差 26pt（448.5 / 474.5），下沿一高一低，并排摆着像做歪了。
            // 现在明确取舍：**下沿齐 > 底部可能留白**。清单卡片本来就不是等内容的容器，
            // 留白是容器属性，错边是排版事故。
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(.easeOut(duration: Motion.state), value: checking)
    }

    /// 这一行现在该不该露出来。首轮没有旧值可显示,行随检查逐条落下;
    /// 落定过一轮之后一律显示 —— 那之后是「旧值就地更新」,推倒重来会闪。
    private func rowShown(_ row: CheckRow) -> Bool {
        vm.hasSettledOnce || !vm.rechecking.contains(row.name)
    }

    /// 一条 3pt 的进度线。宽度跟着「已落定的行数」走,和逐行落定是同一个节拍 ——
    /// 两处对不上(条子走完了行还在转)会让人以为卡住了。
    private func checkProgress(_ rows: [CheckRow]) -> some View {
        let total = max(rows.count, 1)
        let done = rows.filter { !vm.rechecking.contains($0.name) }.count
        let ratio = Double(done) / Double(total)
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.inset)
                // 一行都还没落定时不画填充条。以前这里写的是 max(4, ...)，
                // 于是 0% 也留着一块 4×3 的圆角:细线只有 3pt 高，远看就是标题
                // 左边多了一颗圆点，像项目符号。空进度就该是一条空槽。
                if done > 0 {
                    RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous)
                        .fill(cardAccent(rows).opacity(0.8))
                        .frame(width: max(4, geo.size.width * min(1, ratio)))
                }
            }
        }
        .frame(height: 3)
        .animation(.easeOut(duration: Motion.emphasis), value: ratio)
        .accessibilityLabel("检查进度 \(done)/\(total)")
    }

    /// 卡片头的图标底色跟着这一组的状态走:全绿就是绿,有红就红。
    private func cardAccent(_ rows: [CheckRow]) -> Color {
        let bad = rows.filter { $0.state == .fail || $0.state == .config }.count
        if bad > 0 { return ClaudeTheme.error }
        let warn = rows.filter { $0.state == .warn }.count
        if warn > 0 { return ClaudeTheme.warning }
        return ClaudeTheme.success
    }

    private func countText(_ rows: [CheckRow]) -> String {
        // 重查期间这一列的数字是上一轮的,不能当成结论显示;但光写「核对中」
        // 又浪费了「到底核到第几项」这个信息,干脆显示已落定/总数。
        let pending = rows.filter { vm.rechecking.contains($0.name) }.count
        if pending > 0 { return "\(rows.count - pending)/\(rows.count)" }
        let bad = rows.filter { $0.state == .fail || $0.state == .config }.count
        let warn = rows.filter { $0.state == .warn }.count
        let ok = rows.filter { $0.state == .ok }.count
        let waiting = rows.filter { $0.state == .pending }.count
        if waiting > 0 { return "\(waiting) 项检查中" }
        if bad > 0 { return "\(bad) 项未通过" }
        if warn > 0 { return "\(warn) 项提示" }
        return "\(ok) 项通过"
    }

    private func countColor(_ rows: [CheckRow]) -> Color {
        if rows.contains(where: { vm.rechecking.contains($0.name) }) { return ClaudeTheme.muted }
        let bad = rows.filter { $0.state == .fail || $0.state == .config }.count
        if bad > 0 { return ClaudeTheme.error }
        let warn = rows.filter { $0.state == .warn }.count
        if warn > 0 { return ClaudeTheme.warning }
        return ClaudeTheme.muted
    }

    private func checkRow(_ row: CheckRow, index: Int = 0,
                          interactive: Bool = false) -> some View {
        // 提示项(warn)也算「要你动手」:时区不对、地区格式不对都能一键修。
        // 判定只剩这一条 —— 原来还有个 isProblem(fail/config),只用来决定行名加不加粗,
        // 结果是 warn 行和通过行字重一样;现在统一看 needsAttention。
        let needsAttention = row.state == .fail || row.state == .config || row.state == .warn
        let fix = vm.fixStates[row.name]
        // 修复回执里的附注:失败时是「为什么改不了」,成功时是「改完还要做什么」。
        // 用户点了修复之后,这一句是他唯一想看的第二句话。
        let fixNote = fix?.note ?? ""
        let fixFailed = fix?.isFailed ?? false
        // 元组标签在 `?? (…)` 这种默认值写法里会丢,所以下面按位置取(.0/.1/.2)。
        let fixMark = fix?.noteMark ?? ("", ClaudeTheme.muted, "")
        // 「保镖在线」的 detail 只有「待命」两个字时,单看像「还没上岗」。
        // 实际含义是「launchd 守护在线、还没拦过任何东西」—— 补上「在线」,
        // 免得和上面那条「运行巡检中」看起来互相矛盾。
        let value = (row.name == "保镖在线" && row.detail == "待命")
            ? "在线 · 待命"
            : (row.detail.isEmpty ? stateWord(row.state) : row.detail)
        let tint = iconTint(row.state)
        // 行尾一行放不下就截断,而截掉的往往正好是结论 —— 「api:401 · ap…」
        // 后面到底是哪个域挂了、首包多少毫秒,全没了。超过 24 字的详情改放
        // 第二行:宁可这一行高一点,也不能把检查结果吞掉。
        // 第二行**只给「要你动手」的行**。
        //
        // 原来还有一条 `detail.count > 24` 也走第二行:于是「IP 纯净度」「ASN 属性」
        // 「WebRTC」这些已经通过的行,各自在行下再挂一句 12pt 灰字解释。
        // 两张卡并排,读者看到的不是十六个结论,是十六行结论加七八行注脚 ——
        // 满屏小字,而真正该被读的只有失败那两行。
        // 现在:通过的项一行说完(行名 + 读数/通过),长说明进 tooltip。
        let detailNeedsOwnLine = needsAttention && !row.detail.isEmpty
        // 重查中的行不清空旧值,只在行尾挂个小转圈。用户能看到「这一项正在核对」,
        // 而不用面对一整屏突然变灰。
        let isRechecking = vm.rechecking.contains(row.name)
        // 脚本对「没事」有几种说法:没有 detail、`通过`、`已关闭`、`走隧道`。
        // 这些词和左边的行名说的是同一件事(「IPv6 关闭 — 已关闭」把行名复述了一遍),
        // 一列里连着出现四五次,读下来全是同义反复,真正有内容的行反而被淹掉。
        // 统一收成一个极淡的对勾:结论还在,视觉重量几乎归零。
        let confirmOnly = row.state == .ok && ContentView.confirmationWords.contains(row.detail)
        // 右列能不能放「读数」：短详情、且这一项不需要处理。
        // 需要处理的行右端留给动作（修复）或状态词，读数已经写在第二行原因里了。
        // 长详情（>24 字）右端不塞读数：塞进去只能截断成「api:401 · ap…」,
        // 一个带着省略号的结论比一个「通过」更让人不安。通过的项就写「通过」,
        // 完整读数留在 tooltip 里,想查的人悬停即可。
        let showsReading = !confirmOnly && !needsAttention
            && !detailNeedsOwnLine && row.detail.count <= 24

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Rhythm.gap) {
                Image(systemName: row.icon)
                    // 13 / medium —— 和行名同号同重。
                    // 12 / regular 的符号放在 13/medium 的中文旁边是「一根细线配一块实心字」，
                    // 一列十几个图标扫下来整片发虚。图标字重跟着文字走，不单独定。
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(tint)
                    // 定宽 26 且居中。之前是 18 宽靠左:时钟窄、盾牌宽,
                    // 每个图标的视觉重心都在横向漂,十几行叠起来就是一条歪的虚线。
                    // 定宽居中之后图标共用一条竖轴,行名起点自然成一条直线。
                    .frame(width: Rhythm.icon)

                // 行名定宽。名字长短不一是这一列「锯齿」的总根源:
                // 「时区」后面空一大片、「IP 与上次一致」后面紧贴着值,
                // 每行的值和对勾都停在不同位置,一列扫下去找不到规律。
                // 定宽 + 左对齐之后,第二列从同一条竖线起排,读起来才是一张表。
                //
                // 字重 = 层级。原来只有 fail/config 才加粗,**warn 不加** ——
                // 于是「IP 纯净度(提示)」和「时区(通过)」两个字重一模一样,
                // 一列读下来没有任何一处是先看的。现在凡是「要你动手」的行
                // (fail / config / warn)都加粗,通过的留在 medium:
                // 一张卡里 5 行 normal + 2 行 semibold,眼睛自然先落在后两行。
                Text(row.name)
                    .font(needsAttention ? Type.bodyStrongFont : Type.labelFont)
                    .foregroundColor(ClaudeTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: Rhythm.nameColumn, alignment: .leading)

                // 弹性空隙放在结论**之前**，结论一律贴右。
                // 注意不能把弹性 frame 加在结论本身（`maxWidth:.infinity, alignment:.trailing`）：
                // 没有结论的行里那个分支是 EmptyView，不参与布局 → 列塌成 0 宽，
                // 对勾会被拽到行名后面（实测 x=238，而值在 x=518）。
                Spacer(minLength: 8)

                // 行尾「结论」——一张清单一列扫过去，右端必须每行都有东西，
                // 而且只有三种形态：读数（14pt 灰）／对勾（符号）／动作（修复·24h）。
                //
                // 上一版的问题是「有的行右边是空气」：长说明的行（保卫在线、ASN 属性、
                // IP 纯净度）把详情挪到第二行之后，右端就什么都不显示了。8 行里 4 行
                // 右边空着，读者看到的是「有些对号、有些文字、有些什么都没有」——
                // 这不是对齐问题，是每行的结论没有定义。
                //
                // 规则，自上而下命中一条即止：
                //   1 正在核对 → 转圈
                //   2 刚修过   → 回执（已修复／需手动）
                //   3 能修     → 「修复」
                //   4 24h 入口
                //   5 有短读数且不需要处理 → 读数
                //   6 通过     → 对勾
                //   7 其余     → 状态词（提示／未通过／待配置／已跳过）
                if row.state == .pending || isRechecking {
                    // 自己画的弧，不用系统 ProgressView：那个小菊花在浅色卡上
                    // 是一团灰糊，和整屏的圆角/细线语言也不搭。
                    SpinRing(size: 12, lineWidth: 1.5, duration: 0.9)
                        .transition(.opacity)
                } else if let fix {
                    fixChip(fix)
                        .transition(.opacity)
                } else if needsAttention && VM.fixableNames.contains(row.name) && !vm.isBusy {
                    FixActionButton(label: "修复", quiet: true) { vm.fixAll(focus: row.name) }
                        .help("修复这一项（脚本会一并处理其他可自动修复的项）")
                } else if row.name == "生态可达性" && !vm.isBusy {
                    // 这一行是「24h 延迟洞察」的入口 —— 数据就是它测出来的，
                    // 放在行尾比塞进工具栏更好找。字号与「修复」同号（14），
                    // 右列不出现第二种正文尺寸。
                    Button { showLatency = true } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chart.xyaxis.line")
                                .font(.system(size: 11, weight: .medium))
                            Text("24h")
                                .font(Type.labelFont)
                        }
                        .foregroundColor(ClaudeTheme.brandText)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("查看 24 小时延迟历史")
                } else if showsReading {
                    Text(value)
                        .font(Type.bodyFont)
                        // 读数与行名同号（14），只靠颜色降一级。
                        // 层级不是「越浅越小越高级」——该读的留在第二级灰。
                        .foregroundColor(ClaudeTheme.muted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(row.detail)
                } else if row.state == .ok {
                    // 「通过」写成字，不用对勾。
                    //
                    // 对勾的问题是**它太像一个按钮/一个可点的东西**，一列排下来
                    // 八个小绿勾，右端变成一列图标，反而比文字更吵；而且勾的颜色
                    // （语义绿 5.2:1）和左边行名的墨色几乎一样重，一列扫过去
                    // 分不清「哪边是结论」。
                    //
                    // 现在：字 + 最淡的一档灰。通过本来就不需要被读第二眼 ——
                    // 它只需要「在场」，证明这一项确实被检查过。
                    // 需要处理的行仍然是彩色（提示=橙 / 未通过=红 / 待配置=棕），
                    // 于是这一列的颜色只有两种含义：淡灰 = 没事，彩色 = 有事。
                    Text(stateWord(row.state))
                        .font(Type.bodyFont)
                        .foregroundColor(ClaudeTheme.faint)
                        .lineLimit(1)
                        .help(row.detail.isEmpty ? "通过" : row.detail)
                } else {
                    // 不通过又不给修复按钮的（出口 IP 一致、ASN、纯净度、生态），
                    // 右端至少要说清「没过」。用状态词而不是再画一个红点。
                    Text(stateWord(row.state))
                        .font(Type.labelFont)
                        .foregroundColor(tint)
                        .lineLimit(1)
                }
            }

            // 修复回执优先。修失败了,这一行的第二句必须是「为什么没修好」,
            // 而不是原来那句检查详情 —— 用户刚点完修复,关心的是结果。
            if !fixNote.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: fixMark.0)
                        .font(.system(size: 10))
                        .foregroundColor(fixMark.1)
                        .padding(.top, 1.5)
                    // 颜色也跟档走:只有「没修成」才用红。没法验证用灰 ——
                    // 红色会把它读成失败,而这一条恰恰不是失败。
                    Text(fixNote)
                        .font(Type.bodyFont)
                        .foregroundColor(fixFailed ? ClaudeTheme.bad : ClaudeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(fixMark.2 + fixNote)
                }
                .padding(.leading, Rhythm.rowIndent)
                .transition(.opacity)
            } else if detailNeedsOwnLine {
                // 要动手的行把原因放到第二行整行铺开。一行放不下「当前 A,期望 B」,
                // 中间截断切掉的正好是最要紧的那半句。
                Text(row.detail)
                    // 第二行是「描述」，三级里最轻的一级：12pt + 最浅的灰。
                    //
                    // 三级各自只差一个维度，合起来一眼能分开：
                    //   名称 14 medium ink     —— 它是这一行的主语
                    //   状态 14 regular muted  —— 它是这一行的结论
                    //   描述 12 regular faint  —— 它是结论的注脚
                    // 上一版名称是 regular、描述和状态同色，只有字号差一档 ——
                    // 「一眼看不出哪句是名、哪句是状态、哪句是补充」。
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.faint)
                    .lineSpacing(Type.microLineGap)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    // 缩进 = 图标列 + 间距,正好落在行名的第一个字下面。
                    // 原来是 26 和 28 两个值,两种缩进同一张卡里并存,左边缘看着发抖。
                    .padding(.leading, Rhythm.rowIndent)
                    .transition(.opacity)
            }
        }
        // 钉在容器宽度上。不钉的话,「代理离线(内核或 TUN 丢失),已自动关闭」
        // 这种长备注会把行的理想宽度撑到卡片之外,然后被父级居中 —— 图标和行名
        // 一起右移几十点,而同一张卡里别的行纹丝不动。谁也不会想到那是「换行没触发」。
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Rhythm.rowH)
        .padding(.vertical, Rhythm.rowV)
        // 只有悬浮才铺底色。之前给「要处理」的行铺一层淡色,结果同一张卡里
        // 两行有色、四行没色,看着像两个被选中的行,清单反而不像清单。
        // 「要处理」已经有三个信号了:图标着色、第二行原因、行尾修复按钮。
        //
        // 而且只有**能点的行**才铺:十六行全都跟着鼠标亮,划一遍像在扫地 ——
        // 用户会顺手去点,点下去什么也不会发生。
        .background(
            RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous)
                .fill(interactive && hoveredRow == row.name ? ClaudeTheme.inset : Color.clear)
        )
        // 逐行落定,而不是整组一起跳。检查输出是一行行回来的,给每行按顺序
        // 错开十几毫秒,眼睛能跟上「现在核到哪一项」;错开量封顶 96ms,
        // 再多就变成拖沓。
        .animation(.easeOut(duration: Motion.state).delay(Double(min(index, 8)) * 0.012),
                   value: row.state)
        .animation(.easeOut(duration: Motion.micro), value: isRechecking)
        .animation(.easeOut(duration: Motion.micro), value: row.detail)
        .onHover { inside in
            // 鼠标划过去要有一点反应,但只给真能点的行 —— 一张不可点的清单
            // 整列跟着亮,读起来像「随便点哪儿都行」。
            guard interactive else { return }
            withAnimation(.easeOut(duration: Motion.micro)) {
                if inside { hoveredRow = row.name }
                else if hoveredRow == row.name { hoveredRow = nil }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.name)，\(stateWord(row.state))，\(row.detail)")
    }

    /// 通过项用中性灰,只有要处理的行才着色 —— 16 行全彩等于没有重点。
    ///
    /// 这是全文件**唯一**允许用 opacity 调灰度的地方:它调的是图标不是文字,
    /// 而且「已跳过」本来就该比「通过」再退后一点。文字一律只走 ink/muted/faint
    /// 三档 —— 文字上用 opacity 会凭空造出第四第五档灰,层级立刻糊掉。
    private func iconTint(_ s: RowState) -> Color {
        switch s {
        // 通过的行：图标用 muted 而不是 faint。13pt 的符号在 faint(4.6:1) 下
        // 只剩一层虚影，和旁边的实心中文并排就像没对齐；muted(8.8:1) 让它和
        // 右边那一列读数同色 —— 同一行里「附属信息」用同一个灰，比用两个灰干净。
        case .ok: return ClaudeTheme.muted
        case .warn: return ClaudeTheme.warn
        case .fail: return ClaudeTheme.bad
        case .config: return ClaudeTheme.brandText
        case .pending, .skip: return ClaudeTheme.faint.opacity(0.6)
        }
    }

    /// 状态必须有文字形态:只靠颜色区分,色弱用户和灰度截图都读不出来。
    private func stateWord(_ s: RowState) -> String {
        switch s {
        case .ok: return "通过"
        case .warn: return "提示"
        case .fail: return "未通过"
        case .config: return "待配置"
        case .skip: return "已跳过"
        case .pending: return "检查中"
        }
    }

    /// 修复回执的「徽章」。文字 + 一个小符号,不用底色胶囊 ——
    /// 一行里已经有值、按钮、详情,再加一个色块就太吵了。
    private func fixChip(_ state: FixState) -> some View {
        let (text, color, symbol): (String, Color, String) = {
            switch state {
            case .running: return ("修复中", ClaudeTheme.muted, "")
            case .done: return ("已修复", ClaudeTheme.success, "checkmark")
            case .failed: return ("需手动", ClaudeTheme.error, "exclamationmark")
            // 「未验证」而不是「失败」:这一项的判定依赖一个当前不存在的比对对象,
            // 用红色会让用户去找一个不存在的手动动作。
            case .note: return ("未验证", ClaudeTheme.muted, "questionmark")
            }
        }()
        return HStack(spacing: 4) {
            if case .running = state {
                SpinRing(size: 10, lineWidth: 1.4, duration: 0.9)
            } else {
                Image(systemName: symbol)
                    // 11pt 图标配 14pt 字：8pt 的勾在 14pt 汉字旁边像掉了一颗芝麻，
                    // 而这一枚回执是要被读到结论的，不是装饰。
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(text)
                // 与「读数」「修复」「24h」同号，右列不出现第二种正文尺寸。
                .font(Type.labelFont)
        }
        .foregroundColor(color)
        .fixedSize()
    }

    private var setupPanel: some View {
        VStack(spacing: 10) {
            Text(vm.installing ? "正在安装系统组件" : "系统组件未就绪")
                .font(Type.titleFont)
                .foregroundColor(ClaudeTheme.ink)
            Text(vm.installing ? vm.installMessage : vm.banner)
                .font(Type.microFont)
                .foregroundColor(ClaudeTheme.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if vm.installing {
                ProgressView().controlSize(.small)
            } else {
                HStack(spacing: 8) {
                    if vm.bundledInstallerAvailable {
                        Button {
                            vm.retryInstallation()
                        } label: {
                            Text("重试安装")
                                .font(Type.microLabelFont)
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.ink))
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        openInBrowser("https://github.com/huanfine/claude-switcher/releases/latest")
                    } label: {
                        Text("下载完整安装包")
                            .font(Type.microLabelFont)
                            .foregroundColor(ClaudeTheme.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.inset))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 24)
    }

    // MARK: 底栏

    private var footer: some View {
        HStack(spacing: 10) {
            // 代理客户端是全局设置,放底栏而不是主区 —— 主区留给「现在什么状态」。
            // 用 Menu 而不是 Picker:Picker 自带一圈系统边框,套不进自定义胶囊,
            // 会出现「框里套框」。
            Menu {
                ForEach(VM.clientChoices, id: \.key) { choice in
                    Button(choice.label) { vm.setClient(choice.key) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 10))
                        .foregroundColor(ClaudeTheme.faint)
                    Text(clientLabel)
                        .font(Type.microLabelFont)
                        .foregroundColor(ClaudeTheme.ink)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(ClaudeTheme.faint)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: Geo.controlRadius,
                                             style: .continuous).fill(ClaudeTheme.inset))
                .contentShape(RoundedRectangle(cornerRadius: Geo.controlRadius,
                                               style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(vm.isBusy || vm.isSwitchingClient)
            .help("选择代理客户端")

            if vm.isSwitchingClient {
                ProgressView().scaleEffect(0.45).frame(width: 12, height: 12)
            }

            HStack(spacing: 6) {
                Circle().fill(footerStatusColor).frame(width: 5, height: 5)
                Text(footerStatusText)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.faint)
                    .lineLimit(1)
            }

            // 检查中时状态点后面写「检查中」,这里再挂一个「· 检查中」就是
            // 一行里说两遍同一件事。内容一样就不画。
            // 「通过」同理:左边已经写着「已就绪」,后面再接一个「· 通过」
            // 是同一句话说两遍,而且都是小字。「通过(含跳过)」要留 ——
            // 它多带了「跳过」这个事实。
            if vm.lastCheckSummary != "尚未检查"
                && vm.lastCheckSummary != footerStatusText
                && vm.lastCheckSummary != "通过" {
                Text("· \(vm.lastCheckSummary)")
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.faint)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
            GhostTextButton(label: "检查更新") {
                vm.checkUpdate()
                vm.showUpdateSheet = true
            }
            GhostTextButton(label: "AI 配置") { showAIPrompt = true }
            GhostTextButton(label: "诊断") { vm.showSettingsSheet = true }
        }
        .padding(.horizontal, Geo.gutter)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .sheet(isPresented: $vm.showUpdateSheet) { UpdateSheet(vm: vm) }
    }

    private var clientLabel: String {
        if vm.currentClient.isEmpty { return "未识别" }
        return VM.clientChoices.first { $0.key == vm.currentClient }?.label ?? vm.currentClient
    }

    private var footerStatusColor: Color {
        if vm.isBusy { return ClaudeTheme.warning }
        if vm.intercepted { return ClaudeTheme.error }
        return vm.phase == .failed ? ClaudeTheme.error : ClaudeTheme.success
    }

    private var footerStatusText: String {
        if vm.isBusy { return "检查中" }
        if vm.intercepted { return "已拦截" }
        return vm.phase == .failed ? "未通过" : "已就绪"
    }

    /// 2026-11-02 12:20:43 → 11-02 12:20
    private func shortClock(_ value: String) -> String {
        let halves = value.split(separator: " ")
        guard halves.count == 2 else { return value }
        let date = halves[0].split(separator: "-")
        let time = halves[1].split(separator: ":")
        guard date.count == 3, time.count >= 2 else { return value }
        return "\(date[1])-\(date[2]) \(time[0]):\(time[1])"
    }

    /// 拦截原因掐到一行读得完的长度。原文是十几项检查拼起来的一句话,
    /// 动辄两三百字,原样铺开就成了满屏跑马灯。
    private func shortReason(_ value: String) -> String {
        let flat = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
        // 括号里基本是变量的具体值:「出口 IPv4 变了(123.90.7.74 → 144.1…）」。
        // 按固定字数硬切,切出来正好是「144.1…」这种半个 IP —— 读者看到的是一段
        // 乱码,而不是一句「出口变了」。括号前那半句已经把发生了什么说完,
        // 具体数值留给悬浮提示和拦截记录页。所以长句优先在括号处断开。
        let limit = 34
        if flat.count > limit, let paren = flat.firstIndex(of: "(") {
            let head = flat[..<paren].trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { return head }
        }
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit)) + "…"
    }
}

/// 拦截历史。只读 —— 写是脚本的事,界面不该有能力改审计记录。
struct IncidentHistorySheet: View {
    @ObservedObject var vm: VM
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: Geo.inline) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拦截记录")
                            .font(Type.titleFont)
                            .foregroundColor(ClaudeTheme.ink)
                        Text("巡检真的动手停过 Claude 的事件，最多保留 50 条")
                            .font(Type.microFont)
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                if vm.incidents.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 22))
                            .foregroundColor(ClaudeTheme.success.opacity(0.6))
                        Text("还没有拦截记录")
                            .font(Type.bodyFont)
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(vm.incidents) { item in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(item.kind)
                                        .font(Type.microLabelFont)
                                        .foregroundColor(ClaudeTheme.bad)
                                        .fixedSize()
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.reason)
                                            .font(Type.microFont)
                                            .foregroundColor(ClaudeTheme.ink)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                        Text(item.time)
                                            .font(Type.microFont)
                                            .foregroundColor(ClaudeTheme.muted)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(ClaudeTheme.iconWell)
                                )
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 460, height: 480)
    }
}

// MARK: - 检查设置与诊断

struct CheckSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM
    // `--drill-test` 直接把确认框打开,用来核对文案和按钮(和 --notify-test 同款):
    // 真点一次会断网 20–60 秒,不适合每次改文案都跑一遍。
    @State private var showDrillConfirm = CommandLine.arguments.contains("--drill-test")

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("检查设置").font(Type.titleFont).foregroundColor(ClaudeTheme.ink)
                        Text("安全项始终强制执行；跳过不等于通过").font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15, weight: .medium)).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        GroupBox("降级防护（不推荐）") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(VM.optionalChecks, id: \.key) { item in
                                    HStack(spacing: 8) {
                                        Toggle(item.label, isOn: Binding(
                                            get: { !vm.disabledChecks.contains(item.key) },
                                            set: { enabled in
                                                if enabled {
                                                    vm.disabledChecks.remove(item.key)
                                                } else {
                                                    vm.disabledChecks.insert(item.key)
                                                    // 关掉和设成基线是互斥的：核心会拒收同时存在的配置，
                                                    // 界面上先把它撤掉，别等保存时才报错。
                                                    vm.strictChecks.remove(item.key)
                                                }
                                            }
                                        ))
                                        if vm.disabledChecks.contains(item.key) {
                                            Text("已关闭 · 不再拦截启动")
                                                .font(Type.microFont)
                                                .foregroundColor(ClaudeTheme.warning)
                                        }
                                    }
                                }
                                Text("默认 16 项全部拦截启动。这里关掉的项会真正跳过探测，并以灰色「已跳过」显示 —— 那不叫通过，叫放弃验证。只在本机环境确实造成误报时才关。出口国家、代理/TUN、Kill-Switch、保镖、账号归档和更新校验不可关闭。")
                                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                            }
                            .padding(.vertical, 6)
                        }

                        GroupBox("安全基线（更严格）") {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("Anthropic 生态必须可达（生态可达性）", isOn: Binding(
                                    get: { vm.strictChecks.contains("生态可达性") },
                                    set: { on in
                                        if on {
                                            vm.strictChecks.insert("生态可达性")
                                            // 同上：设成基线就不能同时处于「已关闭」。
                                            vm.disabledChecks.remove("生态可达性")
                                        } else {
                                            vm.strictChecks.remove("生态可达性")
                                        }
                                    }
                                ))
                                Text("打开后这一项与代理/TUN 同级：claude.ai 或 api.anthropic.com 连不上就拦住启动 —— 即使上面勾了「降为警告」也一样。适合把账号安全看得更重、宁可这次打不开也不在可疑环境里用的情况。默认关闭。")
                                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                            }
                            .padding(.vertical, 6)
                        }

                        GroupBox("失败处理与日志") {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("把上述 6 项的失败降为警告", isOn: $vm.allowOptionalFailures)
                                Text("降级后这些项仍然会跑、仍然会报，只是不再拦住启动。只影响这 6 项；不会放宽任何硬性安全项，也不会自动关闭检测。")
                                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                                Toggle("记录脱敏客户端日志", isOn: $vm.loggingEnabled)
                                Text("仅记录版本、命令、退出码、耗时和检查状态，不记录 IP、凭据或账号内容。")
                                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                                Toggle("后台自动更新 App", isOn: $vm.appAutoUpdate)
                                Text("每 12 小时在后台检查并安装：发现新版发版包会下载校验后原子换装，失败自动回滚；连续两轮失败会停用后台通道。关闭后仍会在启动时提示新版，由你点击「立即更新」。更新不会打断当前窗口，下次启动即新版。")
                                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                            }
                            .padding(.vertical, 6)
                        }

                        GroupBox("问题排查") {
                            VStack(alignment: .leading, spacing: 10) {
                                Button("导出脱敏诊断日志…") { vm.exportDiagnostics() }
                                    .disabled(vm.settingsBusy)
                                Text("日志：~/Library/Logs/claude-switcher/client.log")
                                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted).textSelection(.enabled)
                            }
                            .padding(.vertical, 6)
                        }

                        drillSection
                    }
                }

                if !vm.settingsMessage.isEmpty {
                    Text(vm.settingsMessage).font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("恢复默认") { vm.restoreCheckDefaults() }.disabled(vm.settingsBusy)
                    Spacer()
                    if vm.settingsBusy { ProgressView().scaleEffect(0.65) }
                    Button("保存并重新检查") { vm.saveCheckConfig() }
                        .buttonStyle(.borderedProminent).tint(ClaudeTheme.terracottaDeep)
                        .disabled(vm.settingsBusy || vm.isBusy)
                }
            }
            .padding(20)
        }
        .frame(width: 520, height: 610)
        .onAppear { vm.loadCheckConfig() }
        // 确认框挂在面板根上,不挂在区块自己身上 —— 区块在 ScrollView 里,
        // 滚出去之后它就不在视图树的可呈现路径上了。挂根上才有稳定的落脚点。
        .alert("做一次代理断开演练？", isPresented: $showDrillConfirm) {
            Button("取消", role: .cancel) {}
            Button("开始演练") { vm.runDrill() }
        } message: {
            Text("""
            演练会关掉 TUN 大约 20–60 秒，这期间本机上不了网；结束后自动恢复，巡检也会重新驻守。
            如果断开后本机仍能连上外网，说明代理一挂就会漏 —— 那正是要查出来的事。
            """)
        }
    }

    // MARK: 代理断开演练

    /// 这块原来在首屏 hero 卡的「守护面」里,和巡检并排。
    ///
    /// 摆在那里的问题是它的**唯一动作是把本机的网断掉一次**:一条常驻在首屏
    /// 第二行的提示,会一直催人去点一个高危动作;而它真正需要的恰恰相反 ——
    /// 人自己挑一个「现在断网也无所谓」的时刻。所以它归「高级」,不归首屏。
    /// 结论仍然看得见(下面第一句就是结论),只是不再占最贵的那一行。
    private var drillSection: some View {
        GroupBox("代理断开演练（高级）") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "bolt.horizontal.circle")
                        .foregroundColor(drillTone)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(drillTitle)
                            .font(Type.bodyFont)
                            .foregroundColor(ClaudeTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(drillDetail)
                            .font(Type.microFont)
                            .foregroundColor(ClaudeTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(vm.drilling ? "演练中…" : "开始演练") { showDrillConfirm = true }
                        .disabled(vm.drilling || vm.isBusy)
                }
                Text("会主动关掉 TUN 约 20–60 秒:这段时间本机真的上不了网,正在跑的下载、通话、命令都会断。结束后自动恢复 TUN、重新检查并恢复巡检。只在这台机器当下可以断网时做。")
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)
        }
    }

    private var drillTitle: String {
        if vm.drilling { return "正在演练:代理已断开,正在测直连通路" }
        if !vm.drillNote.isEmpty { return "刚才的结果:\(vm.drillNote)" }
        switch vm.failClosedStatus {
        case "violated": return "上次演练没通过\(failClosedAgeSuffix)"
        case "stale": return "上次演练的证据已过期\(failClosedAgeSuffix)"
        default: return "还没做过断开演练"
        }
    }

    private var drillDetail: String {
        if vm.drilling { return "跑完自动恢复,并重新检查一遍环境" }
        switch vm.failClosedStatus {
        case "violated":
            return (failClosedAgeDays ?? 0) > 7
                ? "断掉代理后本机仍能直连外网 · 这条证据已过期"
                : "断掉代理后本机仍能直连外网"
        case "stale":
            return "超过 7 天的结论不算数,网络环境可能已经变了"
        default:
            return "16 项全绿只说明此刻走了代理,证不了代理一断会不会直连"
        }
    }

    private var drillTone: Color {
        if vm.drilling { return ClaudeTheme.brand }
        return vm.failClosedStatus == "established" || vm.failClosedStatus.isEmpty
            ? ClaudeTheme.muted
            : ClaudeTheme.warning
    }

    /// 那条证据离今天几天。报告里没带时间就是 nil —— 界面不猜日期。
    private var failClosedAgeDays: Int? {
        guard let at = vm.failClosedAt else { return nil }
        return Calendar.current.dateComponents([.day], from: at, to: Date()).day
    }

    private var failClosedAgeSuffix: String {
        guard let at = vm.failClosedAt, let days = failClosedAgeDays else { return "" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M 月 d 日"
        let day = days <= 0 ? f.string(from: at) : "\(f.string(from: at)),\(days) 天前"
        return "(\(day))"
    }
}

// MARK: - 设备指纹体检

/// 节点扫描报告。报告本身只读;「应用最优节点」只在报告门禁为 auto-ok 且
/// 确实存在更优节点时出现(见 VM.canApplyBestNode)。
///
/// 门禁原来还看「存过几个槽位」—— 那是死条件,槽位是常驻资产,存过一次就
/// 永远为真,于是这个按钮对任何用过本工具的人都不出现。现在只看「Claude 在
/// 不在跑」和「巡检在不在驻守」这两个瞬时事实。
///
/// 换槽位时这条链会自己走一遍(见 VM.optimizeNodeForSwitch),不必等用户点。
/// 切换动作归 VM.applyBestNode / 脚本 node-apply,面板不自己改线路。
struct NodeScanSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM
    @State private var copiedFix = false

    var body: some View {
        VStack(alignment: .leading, spacing: Geo.inline) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("可用节点扫描").font(Type.titleFont).foregroundColor(ClaudeTheme.ink)
                    Text(vm.coreOutdated ? "核心脚本版本过旧 · 只读 · 不切线路" :
                         "只读 · 不切线路 · 不写 48h IP 漂移记录")
                        .font(Type.microFont)
                        .foregroundColor(vm.coreOutdated ? ClaudeTheme.warning : ClaudeTheme.muted)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.borderedProminent).tint(ClaudeTheme.terracottaDeep)
            }
            ScrollView {
                Text(vm.nodeScanBusy ? "正在扫描…" :
                     (vm.nodeScanReport.isEmpty ? "尚未扫描" : vm.nodeScanReport))
                    .font(Type.microMono)
                    .foregroundColor(ClaudeTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if vm.coreOutdated {
                // 报错里那句「脚本执行失败（退出码 2）」没人看得懂，
                // 这里给一条可以直接贴进终端的命令，别让人去翻文档找升级办法。
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(ClaudeTheme.warning)
                    Text("旧版脚本的自动更新指向原上游仓库，需要手动升级一次")
                        .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                    Spacer()
                    Button(copiedFix ? "已复制" : "复制升级命令") {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        _ = pb.setString(VM.upgradeCoreCommand, forType: .string)
                        copiedFix = true
                    }
                    .buttonStyle(.bordered)
                }
            }
            HStack(spacing: 8) {
                if vm.canApplyBestNode {
                    Text("门禁允许自动切换 · 停守护、只切一次、复查出口")
                        .font(Type.microFont).foregroundColor(ClaudeTheme.faint)
                } else {
                    Text("Claude 在跑或巡检仍驻守时只生成报告,不会自动切换出口")
                        .font(Type.microFont).foregroundColor(ClaudeTheme.faint)
                }
                Spacer()
                if vm.canApplyBestNode {
                    Button { vm.applyBestNode() } label: {
                        Text(vm.isBusy ? "切换中…" : "切换到该出口")
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.isBusy || vm.nodeScanBusy)
                    .help("先停守护 → 只切一次 Selector → 复查出口国家 → 重新检查并恢复守护；不达标自动回滚")
                }
                Button { vm.scanNodes() } label: {
                    Text(vm.nodeScanBusy ? "扫描中…" : "重新扫描")
                }
                .disabled(vm.nodeScanBusy)
            }
        }
        .padding(20)
        .frame(width: 620, height: 430)
        .background(ClaudeTheme.bgTop)
    }
}

struct FingerprintView: View {
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: Geo.inline) {
            HStack {
                Text("设备指纹体检").font(Type.titleFont).foregroundColor(ClaudeTheme.ink)
                Spacer()
                Button("关闭") { dismiss() }.buttonStyle(.borderedProminent).tint(ClaudeTheme.terracottaDeep)
            }
            Text("字体地区特征 + GPU/虚拟机特征；Canvas/WebGL 请用 Web 检测页")
                .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
            ScrollView {
                Text(text.isEmpty ? "正在体检…" : text)
                    .font(Type.microMono)
                    .foregroundColor(ClaudeTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
        .background(ClaudeTheme.bgTop)
    }
}

// MARK: - 版本更新

struct UpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM

    private var headline: String {
        if vm.updating { return "正在安全更新，请勿关闭 App" }
        if vm.updateNeedsRestart { return "新版本已安装，重启后生效" }
        if vm.updateAvailable { return "发现可用更新" }
        if vm.updateCoreState.isEmpty && vm.updateAppState.isEmpty { return "检查核心脚本与界面 App 的版本" }
        return "已是最新版本"
    }

    private var coreDetail: String {
        switch vm.updateCoreState {
        case "available":
            return vm.updateCoreRemoteDate.isEmpty ? "远端有新内容" : "远端 \(vm.updateCoreRemoteDate)"
        case "current":
            return "与本机一致"
        case "error":
            return "无法获取远端版本"
        default:
            return "尚未检查"
        }
    }

    private var appDetail: String {
        switch vm.updateAppState {
        case "available":
            if !vm.updateAppLocal.isEmpty && !vm.updateAppRemote.isEmpty {
                return "\(vm.updateAppLocal) → \(vm.updateAppRemote)"
            }
            return "发现新版本"
        case "current":
            return vm.updateAppLocal.isEmpty ? "已是最新" : "已是最新（\(vm.updateAppLocal)）"
        case "skipped":
            return "未找到已安装 App 或自动更新已关闭"
        case "error":
            return "无法获取 Release 版本"
        default:
            return "尚未检查"
        }
    }

    private var statusColor: Color {
        if vm.updateNeedsRestart { return ClaudeTheme.ok }
        if vm.updating || vm.updateAvailable { return ClaudeTheme.brand }
        return ClaudeTheme.muted
    }

    private var statusIcon: String {
        if vm.updateNeedsRestart { return "checkmark.circle.fill" }
        if vm.updating { return "arrow.triangle.2.circlepath" }
        if vm.updateAvailable { return "arrow.down.circle" }
        return "info.circle"
    }

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("版本更新").font(Type.titleFont).foregroundColor(ClaudeTheme.ink)
                        Text(headline).font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15, weight: .medium)).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                    .disabled(vm.updating)
                }

                VStack(spacing: 8) {
                    UpdateChannelRow(icon: "terminal", title: "核心脚本", state: vm.updateCoreState, detail: coreDetail)
                    UpdateChannelRow(icon: "macwindow", title: "界面 App", state: vm.updateAppState, detail: appDetail)
                }

                if !vm.updateText.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: statusIcon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(statusColor)
                            .padding(.top, 1)
                        ScrollView {
                            Text(vm.updateText)
                                .font(Type.microFont)
                                .foregroundColor(ClaudeTheme.ink)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 54)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Geo.cardRadius, style: .continuous).fill(ClaudeTheme.iconWell))
                }

                HStack(spacing: 10) {
                    if vm.updateNeedsRestart {
                        Button { vm.relaunchApp() } label: {
                            Label("重新启动 App", systemImage: "arrow.clockwise")
                                .font(Type.bodyStrongFont)
                                .padding(.horizontal, 16).padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.ink))
                                .foregroundColor(ClaudeTheme.bg)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button { vm.performUpdate() } label: {
                            // 没有可用更新时按钮本就是 disabled,但一直写着「立即更新」,
                            // 用户点下去毫无反应,只能判定成「热更新坏了」。把文案跟着
                            // 状态走:已是最新就说已是最新,别留一个按不动的「立即更新」。
                            Label(vm.updating ? "正在更新…"
                                  : (vm.updateAvailable ? "立即更新" : "已是最新"),
                                  systemImage: vm.updating ? "arrow.triangle.2.circlepath"
                                  : (vm.updateAvailable ? "square.and.arrow.down.fill" : "checkmark.circle.fill"))
                                .font(Type.bodyStrongFont)
                                .padding(.horizontal, 16).padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.ink))
                                .foregroundColor(ClaudeTheme.bg)
                        }
                        .buttonStyle(.plain)
                        .disabled(!vm.updateAvailable || vm.updating || vm.isBusy)
                    }
                    Button { vm.checkUpdate() } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                            .font(Type.bodyStrongFont)
                            .padding(.horizontal, 16).padding(.vertical, 7)
                            .background(ClaudeTheme.iconWell)
                            .foregroundColor(ClaudeTheme.ink)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.updating || vm.isBusy)
                    if vm.updating { ProgressView().controlSize(.small) }
                    Spacer()
                }

                DisclosureGroup("技术细节") {
                    ScrollView {
                        Text(vm.updateLog.isEmpty ? "暂无输出" : vm.updateLog)
                            .font(Type.microMono)
                            .foregroundColor(ClaudeTheme.muted)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 84)
                    .padding(.top, 6)
                }
                .font(Type.microFont)
                .foregroundColor(ClaudeTheme.muted)

                Text("更新前会校验 SHA256；核心回归自检不过或 App 换装自检失败会自动回滚。")
                    .font(Type.microFont).foregroundColor(ClaudeTheme.muted)
            }
            .padding(20)
        }
        .frame(width: 560, height: 490)
        .interactiveDismissDisabled(vm.updating)
    }
}

private struct UpdateChannelRow: View {
    let icon: String
    let title: String
    let state: String
    let detail: String

    private var badge: (String, Color) {
        switch state {
        case "available": return ("可更新", ClaudeTheme.brand)
        case "current": return ("已是最新", ClaudeTheme.ok)
        case "skipped": return ("已跳过", ClaudeTheme.muted)
        case "error": return ("检查失败", ClaudeTheme.bad)
        default: return ("待检查", ClaudeTheme.faint)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(ClaudeTheme.muted)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Type.bodyStrongFont).foregroundColor(ClaudeTheme.ink)
                Text(detail).font(Type.microFont).foregroundColor(ClaudeTheme.muted)
            }
            Spacer()
            Text(badge.0)
                .font(Type.microFont)
                .foregroundColor(badge.1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(badge.1.opacity(0.12)))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Geo.cardRadius, style: .continuous).fill(ClaudeTheme.iconWell))
    }
}

// MARK: - AI 交接提示词

struct AIPromptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    @State private var copied = false

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: Geo.inline) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 交接提示词").font(Type.titleFont).foregroundColor(ClaudeTheme.ink)
                        Text("复制后粘贴给本地 AI，让它先读 AGENTS.md 再动手").font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15, weight: .medium)).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                ScrollView {
                    Text(text)
                        .font(Type.microMono)
                        .foregroundColor(ClaudeTheme.ink)
                        .textSelection(.enabled)
                        .lineSpacing(Type.microLineGap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: Geo.cardRadius, style: .continuous).fill(ClaudeTheme.iconWell))

                HStack {
                    Button { copyPrompt() } label: {
                        Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(Type.bodyStrongFont)
                            .padding(.horizontal, 18).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.ink))
                            .foregroundColor(ClaudeTheme.bg)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
            .padding(20)
        }
        .frame(width: 520, height: 480)
    }

    private func copyPrompt() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString(text, forType: .string)
        copied = true
    }
}

// MARK: - 公告(announcements)

/// 单条公告。数据源:核心脚本拉取并校验后的缓存
/// (~/.claude-switcher/announcements-cache.json),App 只读文件、不联网 ——
/// 「脚本写、界面读」分层。min/max_app_version 过滤是 App 的职责
/// (核心不知道 App 版本)。
struct Announcement: Equatable {
    let id: String
    let severity: String   // info | warn | critical(核心侧已白名单校验)
    let title: String
    let body: String
    let link: String
}

final class AnnouncementStore: ObservableObject {
    @Published private(set) var items: [Announcement] = []
    @Published private(set) var hasUnread = false

    static let cacheFile = NSHomeDirectory() + "/.claude-switcher/announcements-cache.json"
    static let seenFile = NSHomeDirectory() + "/.claude-switcher/announcements-seen"
    static let criticalLastFile = NSHomeDirectory() + "/.claude-switcher/announcements-critical-last"
    /// critical 未读自动弹窗的限频:同一批 critical 至多 24 小时打扰一次。
    static let criticalPopupInterval: TimeInterval = 24 * 3600

    // ---- 纯函数(测试钉契约的地方,不做任何 IO) ----

    static func severityRank(_ s: String) -> Int {
        switch s {
        case "critical": return 0
        case "warn": return 1
        default: return 2
        }
    }

    /// 点分隔数值比较("1.8.13" vs "1.8.2");非数字段按 0 处理,后缀(-dev 等)忽略。
    static func versionCompare(_ a: String, _ b: String) -> Int {
        func nums(_ v: String) -> [Int] {
            (v.split(separator: "-").first.map(String.init) ?? v)
                .split(separator: ".").map { Int($0) ?? 0 }
        }
        let x = nums(a), y = nums(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }

    static func versionOK(minV: String, maxV: String, current: String) -> Bool {
        let cur = current.trimmingCharacters(in: .whitespaces)
        guard !cur.isEmpty else { return true }   // 拿不到版本就不误杀公告
        let minClean = minV.trimmingCharacters(in: .whitespaces)
        let maxClean = maxV.trimmingCharacters(in: .whitespaces)
        if !minClean.isEmpty && versionCompare(cur, minClean) < 0 { return false }
        if !maxClean.isEmpty && versionCompare(cur, maxClean) > 0 { return false }
        return true
    }

    static func parseCache(_ data: Data, appVersion: String) -> [Announcement] {
        guard let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              doc["schema"] as? Int == 1,
              let raw = doc["items"] as? [[String: Any]] else { return [] }
        var out: [Announcement] = []
        for it in raw {
            guard let id = it["id"] as? String, !id.isEmpty,
                  let severity = it["severity"] as? String,
                  let title = it["title"] as? String else { continue }
            let minV = it["min_app_version"] as? String ?? ""
            let maxV = it["max_app_version"] as? String ?? ""
            guard versionOK(minV: minV, maxV: maxV, current: appVersion) else { continue }
            out.append(Announcement(id: id, severity: severity, title: title,
                                    body: it["body_md"] as? String ?? "",
                                    link: it["link"] as? String ?? ""))
        }
        return out.sorted {
            if severityRank($0.severity) != severityRank($1.severity) {
                return severityRank($0.severity) < severityRank($1.severity)
            }
            return $0.id > $1.id   // 同级按 id 降序(带日期前缀,新的在前)
        }
    }

    static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func unreadIDs(items: [Announcement], seen: Set<String>) -> [String] {
        items.filter { !seen.contains(sha256Hex($0.id)) }.map { $0.id }
    }

    static func loadSeen() -> Set<String> {
        guard let raw = try? String(contentsOfFile: seenFile, encoding: .utf8) else { return [] }
        return Set(raw.split(separator: "\n").map(String.init))
    }

    /// critical 未读 + 距上次自动弹窗超过限频 → 允许打扰。
    static func shouldAutoOpenCritical(now: TimeInterval, last: TimeInterval?, unread: [String],
                                       severities: [String: String]) -> Bool {
        guard unread.contains(where: { severities[$0] == "critical" }) else { return false }
        guard let last = last else { return true }
        return now - last >= criticalPopupInterval
    }

    // ---- 实例方法(IO) ----

    /// 从缓存重读并刷新未读状态。主线程调用(改 @Published)。
    func reload(appVersion: String) {
        guard let data = FileManager.default.contents(atPath: Self.cacheFile) else {
            items = []; hasUnread = false; return
        }
        items = Self.parseCache(data, appVersion: appVersion)
        let unread = Self.unreadIDs(items: items, seen: Self.loadSeen())
        hasUnread = !unread.isEmpty
        pendingCritical = unread.filter { severityOf($0) == "critical" }
    }

    private func severityOf(_ id: String) -> String {
        items.first { $0.id == id }?.severity ?? ""
    }
    private var pendingCritical: [String] = []

    /// 有未读 critical 且过限频 → 返回 true 并记录本次时间;否则 false。
    func takeCriticalAutoOpen(now: TimeInterval) -> Bool {
        let last = try? FileManager.default.attributesOfItem(atPath: Self.criticalLastFile)[.modificationDate] as? Date
        let lastTS = last.map { $0.timeIntervalSince1970 }
        let ok = Self.shouldAutoOpenCritical(now: now, last: lastTS, unread: pendingCritical,
                                             severities: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.severity) }))
        guard ok else { return false }
        FileManager.default.createFile(atPath: Self.criticalLastFile, contents: Data())
        return true
    }

    /// 打开公告页即整批标记已读。
    func markAllRead() {
        guard !items.isEmpty else { hasUnread = false; return }
        let seen = Self.loadSeen()
        var lines = seen
        for it in items { lines.insert(Self.sha256Hex(it.id)) }
        guard lines != seen else { hasUnread = false; return }
        let text = lines.sorted().joined(separator: "\n") + "\n"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (Self.seenFile as NSString).deletingLastPathComponent,
                                withIntermediateDirectories: true)
        fm.createFile(atPath: Self.seenFile, contents: Data(text.utf8),
                      attributes: [.posixPermissions: 0o600])
        hasUnread = false
    }

    /// 后台调核心脚本 `announcements check`(TTL 内脚本直接回缓存,不打网络),
    /// 完成后回主线程重读。失败静默 —— 公告是软功能,拉不到就继续用旧缓存。
    func refreshAsync(core: String, appVersion: String, onAutoOpen: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: core)
            p.arguments = ["announcements", "check"]
            p.environment = VM.coreProcessEnvironment()
            try? p.run()
            p.waitUntilExit()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.reload(appVersion: appVersion)
                if self.takeCriticalAutoOpen(now: Date().timeIntervalSince1970) {
                    onAutoOpen?()
                }
            }
        }
    }
}

struct NoticeView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM

    // 静态段是「产品边界说明」,不是营销位:每条都写清做到了什么、
    // 边界在哪(SECURITY.md / drill),措辞口径与 SECURITY.md 对齐。
    let sections: [(String, String)] = [
        ("Full-Tunnel 全流量接管", "基于 TUN 虚拟网卡接管全部出站流量（含 UDP），配合 Fake-IP DNS；strict-route 下旁路直连的路已封死，残余边界见 SECURITY.md。"),
        ("Environment Audit 环境一致性审计", "每次启动前执行 16 项环境指纹审计：Egress IP 归属地与 ASN 属性、时区与 Geo-location 一致性、Locale、IPv6 双栈旁路、DNS Leak（含上游架构审计）、WebRTC/STUN 多节点交叉探测等。硬性安全项失败即 Block-on-Fail；仅显式配置的非关键项可跳过或降级，skip 不表示通过。"),
        ("Kill-Switch 断网急停", "常驻守护进程每 10 秒复查一次隧道健康度，中断即刻终止受保护进程，把裸连窗口压到秒级。进程级急停，非防火墙级保证，边界详见 SECURITY.md。"),
        ("Pinned Routing 域名置顶路由", "Claude 全家族域名及其生态依赖（Turnstile 人机验证、遥测、支付、支持组件）置顶走固定代理路由，优先级高于订阅自带的任何分流规则集——规则库误判或订阅更新覆盖都改变不了它们的走向。"),
        ("Session Isolation 会话隔离快照", "各账号持有独立的设备指纹、登录凭据与本地数据；切换时整目录原子换位（APFS 写时复制，不重复拷贝未变更数据），账号间不共享任何本地状态。"),
        ("Drift Self-Healing 配置漂移自愈", "系统时区、地区格式、置顶规则被其他软件或订阅更新改掉时，巡检按基线周期校验并自动回滚；每次干预都落 watch.log / incidents.log，可回查。"),
        ("链接与追踪像素", "验证链接（Magic Link）只在一次性隔离浏览器内打开；邮件追踪像素经固定住宅出口加载，不产生 Geo 跳变。"),
    ]

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("安全边界说明").font(Type.titleFont).foregroundColor(ClaudeTheme.ink)
                        Text("Security Boundaries").font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15, weight: .medium)).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)

                ScrollView {
                    VStack(spacing: 10) {
                        Text("本产品按 Fail-Closed（故障即断）原则设计，用于对出口身份一致性有严格要求的场景。请注意：16 项检查全绿只证明流量此刻走了代理，证明不了代理断开时不会直连——后者只有故障演练（drill）能验证，演练结论会常驻显示在主界面。")
                            .font(Type.bodyFont)
                            .foregroundColor(ClaudeTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)

                        if !vm.announcements.items.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("公告").font(Type.bodyStrongFont).foregroundColor(ClaudeTheme.ink)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            ForEach(vm.announcements.items, id: \.id) { a in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Text(badgeText(a.severity))
                                            .font(Type.microFont)
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(RoundedRectangle(cornerRadius: 5).fill(badgeColor(a.severity)))
                                        Text(a.title).font(Type.bodyStrongFont).foregroundColor(ClaudeTheme.ink)
                                    }
                                    if !a.body.isEmpty {
                                        Text(a.body.replacingOccurrences(of: "**", with: ""))
                                            .font(Type.microFont)
                                            .foregroundColor(ClaudeTheme.muted)
                                            .lineSpacing(Type.microLineGap)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(ClaudeTheme.card)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }

                        ForEach(Array(sections.enumerated()), id: \.offset) { idx, s in
                            VStack(alignment: .leading, spacing: 6) {
                                Text("\(idx + 1). \(s.0)").font(Type.bodyStrongFont).foregroundColor(ClaudeTheme.terracottaDeep)
                                Text(s.1).font(Type.microFont).foregroundColor(ClaudeTheme.muted).lineSpacing(Type.microLineGap)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(ClaudeTheme.card)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
        }
        .frame(width: 460, height: 620)
    }

    private func badgeText(_ severity: String) -> String {
        switch severity {
        case "critical": return "紧急"
        case "warn": return "注意"
        default: return "通知"
        }
    }

    private func badgeColor(_ severity: String) -> Color {
        switch severity {
        case "critical": return Color(red: 0.75, green: 0.22, blue: 0.18)
        case "warn": return Color(red: 0.80, green: 0.48, blue: 0.15)
        default: return Color(red: 0.35, green: 0.40, blue: 0.46)
        }
    }
}

// MARK: - 24 小时延迟洞察

/// 数据全部来自脚本每次 `check` 落盘的一条采样(`~/.claude-switcher/rtt.log`)。
/// 界面不生成任何数字 —— 没有采样就显示「还没有采样」,绝不画一条假曲线。
/// 一个门禁工具里,编出来的「峰值 870ms」比空白危险得多。
struct LatencyInsightSheet: View {
    @ObservedObject var vm: VM
    @Environment(\.dismiss) private var dismiss

    @State private var hours: Double = 24
    @State private var exportNote = ""

    private var samples: [RTTSample] {
        let cutoff = Date().addingTimeInterval(-hours * 3600)
        return vm.rttSamples.filter { $0.at > cutoff }
    }
    private var okCount: Int { samples.filter { $0.ok }.count }
    private var avgMS: Int {
        let v = samples.map(\.ms).filter { $0 > 0 }
        guard !v.isEmpty else { return 0 }
        return v.reduce(0, +) / v.count
    }
    private var peak: RTTSample? {
        samples.filter { $0.ms > 0 }.max { $0.ms < $1.ms }
    }
    private var availability: Double {
        guard !samples.isEmpty else { return 0 }
        return Double(okCount) / Double(samples.count)
    }

    private let ranges: [(String, Double)] = [
        ("近 1 小时", 1), ("近 6 小时", 6), ("24 小时", 24), ("7 天", 168),
    ]

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        statRow
                        chartCard
                        endpointRow
                        incidentCard
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 20)
                }
                footer
            }
        }
        .frame(width: 880, height: 660)
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .top, spacing: Geo.inline) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(ClaudeTheme.terracotta)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous)
                    .fill(ClaudeTheme.terracotta.opacity(0.10)))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Anthropic 生态探测 · 延迟历史")
                        .font(Type.titleFont)
                        .foregroundColor(ClaudeTheme.ink)
                    HStack(spacing: 4) {
                        Circle().fill(samples.isEmpty ? ClaudeTheme.muted : ClaudeTheme.success)
                            .frame(width: 4.5, height: 4.5)
                        Text(samples.isEmpty ? "等待采样" : "监测中")
                            .font(Type.microLabelFont)
                            .foregroundColor(samples.isEmpty ? ClaudeTheme.muted : ClaudeTheme.success)
                    }
                }
                Text("每次环境检查都会记一条 api 首包耗时，按时间回放")
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
            }

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                ForEach(ranges, id: \.1) { label, h in
                    Button { hours = h } label: {
                        Text(label)
                            .font(hours == h ? Type.microLabelFont : Type.microFont)
                            .foregroundColor(hours == h ? ClaudeTheme.ink : ClaudeTheme.muted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous)
                                    .fill(hours == h ? ClaudeTheme.card : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.iconWell))

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ClaudeTheme.muted)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(ClaudeTheme.iconWell))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    // MARK: 四个指标

    private var statRow: some View {
        HStack(spacing: 10) {
            statTile("平均首包", avgMS > 0 ? "\(avgMS)" : "—", unit: "ms",
                     note: samples.isEmpty ? "暂无采样" : "\(samples.count) 个采样点",
                     tint: ClaudeTheme.terracotta, symbol: "bolt.fill")
            statTile("可用率", samples.isEmpty ? "—" : String(format: "%.1f", availability * 100), unit: "%",
                     note: samples.isEmpty ? "暂无采样" : "\(okCount)/\(samples.count) 次双端可达",
                     tint: ClaudeTheme.success, symbol: "checkmark.circle.fill")
            statTile("峰值延迟", peak.map { "\($0.ms)" } ?? "—", unit: "ms",
                     note: peak.map { clockText($0.at) } ?? "暂无采样",
                     tint: ClaudeTheme.warning, symbol: "exclamationmark.triangle.fill")
            statTile("累计拦截", "\(vm.incidents.count)", unit: "次",
                     note: vm.incidents.isEmpty ? "无记录" : "巡检实际动手过",
                     tint: ClaudeTheme.error, symbol: "shield.lefthalf.filled")
        }
    }

    private func statTile(_ title: String, _ value: String, unit: String,
                          note: String, tint: Color, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
                Spacer(minLength: 0)
                Image(systemName: symbol)
                    .font(.system(size: 9))
                    .foregroundColor(tint.opacity(0.85))
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(Type.metricFont)
                    .foregroundColor(ClaudeTheme.ink)
                Text(unit)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
            }
            Text(note)
                .font(Type.microFont)
                .foregroundColor(ClaudeTheme.faint)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    // MARK: 曲线

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(ClaudeTheme.terracotta).frame(width: 5, height: 5)
                Text("端到端首包耗时")
                    .font(Type.microLabelFont)
                    .foregroundColor(ClaudeTheme.ink)
                Text("· 采样 \(samples.count) 个")
                    .font(Type.microFont)
                    .monospacedDigit()
                    .foregroundColor(ClaudeTheme.faint)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    Rectangle().fill(ClaudeTheme.brand).frame(width: 12, height: 2)
                    Text("api 首包").font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                }
                HStack(spacing: 4) {
                    Rectangle().fill(ClaudeTheme.warn.opacity(0.5)).frame(width: 12, height: 1.5)
                    Text("500ms 警戒").font(Type.microFont).foregroundColor(ClaudeTheme.muted)
                }
            }

            RTTChart(samples: samples, hours: hours)
                .frame(height: 150)
        }
        .padding(16)
        .cardSurface()
    }

    // MARK: 端点

    private var endpointRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("端点可用性")
                    .font(Type.microLabelFont)
                    .foregroundColor(ClaudeTheme.ink)
                Spacer(minLength: 8)
                // 只有脚本真的探过这两个域,不凑数。cdn / statsig 没探就不显示。
                Text("仅统计脚本实际探测的端点")
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.faint)
            }
            HStack(spacing: 10) {
                endpointTile("claude.ai", code: samples.last?.claudeCode ?? "—",
                             latency: nil, symbol: "lock.fill")
                endpointTile("api.anthropic.com", code: samples.last?.apiCode ?? "—",
                             latency: avgMS > 0 ? avgMS : nil, symbol: "bolt.fill")
            }
        }
    }

    private func endpointTile(_ host: String, code: String, latency: Int?, symbol: String) -> some View {
        let good = code.hasPrefix("2") || code.hasPrefix("4")
        let tint: Color = good ? ClaudeTheme.success : ClaudeTheme.error
        return HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 9))
                .foregroundColor(ClaudeTheme.muted)
            Text(host)
                .font(Type.microMono)
                .foregroundColor(ClaudeTheme.ink)
            Spacer(minLength: 6)
            if let latency {
                Text("\(latency)ms")
                    .font(Type.microMono)
                    .foregroundColor(ClaudeTheme.muted)
            }
            Text(code)
                .font(Type.microMonoLabel)
                .foregroundColor(tint)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: Geo.innerRadius, style: .continuous).fill(ClaudeTheme.iconWell))
    }

    // MARK: 事件

    private var incidentCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 9))
                    .foregroundColor(ClaudeTheme.muted)
                Text("关键事件")
                    .font(Type.microLabelFont)
                    .foregroundColor(ClaudeTheme.ink)
                Spacer(minLength: 8)
                Text("共 \(vm.incidents.count) 条")
                    .font(Type.microFont)
                    .monospacedDigit()
                    .foregroundColor(ClaudeTheme.faint)
            }
            if vm.incidents.isEmpty {
                Text("还没有拦截记录。巡检没有动过手，就是最好的状态。")
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(vm.incidents.prefix(4)) { item in
                        HStack(alignment: .top, spacing: 8) {
                            // 中性小方块做列表标记：形状表「这是一条」，颜色不表态（§5 禁彩色糖豆）
                            Rectangle().fill(ClaudeTheme.faint)
                                .frame(width: 4, height: 4)
                                .padding(.top, 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.kind)
                                    .font(Type.microLabelFont)
                                    .foregroundColor(ClaudeTheme.ink)
                                Text(item.reason)
                                    .font(Type.microFont)
                                    .foregroundColor(ClaudeTheme.muted)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Text(clockText(item.time))
                                .font(Type.microMono)
                                .foregroundColor(ClaudeTheme.faint)
                                .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(ClaudeTheme.iconWell.opacity(0.6))
                        .clipShape(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous))
                    }
                }
            }
        }
    }

    // MARK: 底栏

    private var footer: some View {
        HStack(spacing: 10) {
            Button { exportJSON() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 9))
                    Text("导出 JSON").font(Type.microLabelFont)
                }
                .foregroundColor(ClaudeTheme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.iconWell))
            }
            .buttonStyle(.plain)
            .disabled(samples.isEmpty)

            if !exportNote.isEmpty {
                Text(exportNote)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.success)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
            Text("采样由 claude-switch.sh check 落盘，界面只读")
                .font(Type.microFont)
                .foregroundColor(ClaudeTheme.faint)
            Button { dismiss() } label: {
                Text("完成")
                    .font(Type.microLabelFont)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous).fill(ClaudeTheme.ink))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        // 底栏不用一条顶边线分区。改成一块更浅的实面,靠色差把「工具区」
        // 和上面的内容分开 —— 一条 1pt 的横线在这屏里像表格的分隔栏。
        .background(ClaudeTheme.iconWell.opacity(0.55))
    }

    private func exportJSON() {
        let rows = samples.map { s in
            "{\"t\":\"\(ISO8601DateFormatter().string(from: s.at))\",\"ms\":\(s.ms),\"claude\":\"\(s.claudeCode)\",\"api\":\"\(s.apiCode)\"}"
        }.joined(separator: ",\n  ")
        let json = "{\n  \"rangeHours\": \(Int(hours)),\n  \"samples\": [\n  \(rows)\n  ]\n}\n"
        let name = "claude-rtt-\(Int(Date().timeIntervalSince1970)).json"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop").appendingPathComponent(name)
        do {
            try json.write(to: url, atomically: true, encoding: .utf8)
            exportNote = "已导出到桌面"
        } catch {
            exportNote = "导出失败"
        }
    }

    private func clockText(_ date: Date) -> String {
        let f = DateFormatter()
        // 必须钉 locale:跟随系统时 HH 会被改写成 12 小时制,出现「1:06 PM」,
        // 和界面其它地方的 24 小时时间对不上。
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    /// incidents 里的时间是字符串,原样截断成「MM-dd HH:mm」。
    private func clockText(_ raw: String) -> String {
        let halves = raw.split(separator: " ")
        guard halves.count == 2 else { return raw }
        let d = halves[0].split(separator: "-")
        let t = halves[1].split(separator: ":")
        guard d.count == 3, t.count >= 2 else { return raw }
        return "\(d[1])-\(d[2]) \(t[0]):\(t[1])"
    }
}

/// 折线图。没有采样时不留白框,直接说「还没有采样」——
/// 一条平的假线比空状态更容易被误读成「网络很好」。
private struct RTTChart: View {
    let samples: [RTTSample]
    let hours: Double

    var body: some View {
        GeometryReader { geo in
            if samples.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.path")
                        .font(.system(size: 18))
                        .foregroundColor(ClaudeTheme.faint)
                    Text("还没有采样数据")
                        .font(Type.microFont)
                        .foregroundColor(ClaudeTheme.muted)
                    Text("每次「重新检查」会记一条，多跑几次就有曲线了")
                        .font(Type.microFont)
                        .foregroundColor(ClaudeTheme.faint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: Geo.controlRadius, style: .continuous)
                    .fill(ClaudeTheme.iconWell.opacity(0.45)))
            } else {
                chart(in: geo.size)
            }
        }
    }

    private func chart(in size: CGSize) -> some View {
        let w = size.width
        let h = size.height
        let now = Date()
        let span = hours * 3600
        let start = now.addingTimeInterval(-span)
        let peakMS = samples.map(\.ms).max() ?? 0
        let topMS = max(600, Int(Double(peakMS) * 1.15))

        func px(_ d: Date) -> CGFloat {
            let r = d.timeIntervalSince(start) / span
            return CGFloat(min(max(r, 0), 1)) * w
        }
        func py(_ ms: Int) -> CGFloat {
            h - CGFloat(Double(ms) / Double(topMS)) * h
        }

        let pts = samples.map { CGPoint(x: px($0.at), y: py($0.ms)) }
        var line = Path()
        if let first = pts.first {
            line.move(to: first)
            for p in pts.dropFirst() { line.addLine(to: p) }
        }
        var area = line
        if let first = pts.first, let last = pts.last {
            area.addLine(to: CGPoint(x: last.x, y: h))
            area.addLine(to: CGPoint(x: first.x, y: h))
            area.closeSubpath()
        }

        return ZStack(alignment: .topLeading) {
            // 网格
            ForEach([0.25, 0.5, 0.75], id: \.self) { f in
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * f))
                    p.addLine(to: CGPoint(x: w, y: h * f))
                }
                .stroke(ClaudeTheme.cardBorder.opacity(0.45), lineWidth: 0.6)
            }
            // 500ms 警戒线
            if topMS > 500 {
                let y = py(500)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: w, y: y))
                }
                .stroke(ClaudeTheme.warning.opacity(0.45), style: StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
            }

            area.fill(ClaudeTheme.brand.opacity(0.10))
            line.stroke(ClaudeTheme.terracotta, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))

            if let last = pts.last {
                Circle()
                    .fill(ClaudeTheme.terracotta)
                    .frame(width: 5, height: 5)
                    .position(last)
            }

            // 右侧刻度。用 verbatim:Text 的字符串插值会走本地化数字格式,
            // 四位数会被加上千分位,显示成「1,680ms」。
            VStack {
                Text(verbatim: "\(topMS)ms")
                    .font(Type.microMono)
                    .monospacedDigit()
                    .foregroundColor(ClaudeTheme.faint)
                Spacer()
                Text("0")
                    .font(Type.microMono)
                    .monospacedDigit()
                    .foregroundColor(ClaudeTheme.faint)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .background(RoundedRectangle(cornerRadius: Geo.innerRadius, style: .continuous)
            .fill(ClaudeTheme.iconWell.opacity(0.5)))
    }
}

// MARK: - App

// MARK: - 程序坞兜底

/// LSUIElement 的 App 不常驻程序坞,唯一常驻入口就是菜单栏那一项。菜单栏塞满时
/// macOS 会静默折叠多余的项(没有提示),用户看到的就是「双击了、进程在跑、
/// 哪里都没有图标」。这里给一个用户能自己扳回来的开关,并持久化到 UserDefaults,
/// 这样即使菜单栏项已经看不见,也能用一条 defaults write 救回来。
enum DockPreference {
    static let key = "showInDock"

    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    static func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        apply()
    }

    /// 启动时和切换开关时都要走这里,避免两处各写一遍激活策略。
    static func apply() {
        NSApplication.shared.setActivationPolicy(enabled ? .regular : .accessory)
    }
}

/// 拦截提醒:一块由**本进程自己画的浮层**,贴在屏幕右上角,点一下回到主窗口。
///
/// 为什么不用系统通知 —— 这是实测结论,不是偏好(2026-11-19 本机验证):
///
///   · `UNUserNotificationCenter.requestAuthorization` 对任何非 App Store 构建
///     一律返回 ok=false,错误是「Notifications are not allowed for this
///     application」,连授权弹窗都不弹。ad-hoc 签名、Developer ID 签名、
///     换新 bundle id、放进 ~/Applications 由 LaunchServices 启动,全试过,
///     `authorizationStatus` 一直停在 0(notDetermined)。没有授权 = 横幅不会出现,
///     更谈不上点它回窗口。
///   · 旧接口 `NSUserNotification` 还能投递,但它是 deprecated(macOS 11 起),
///     一引用就会把 `-warnings-as-errors` 的构建打红;而且它同样受「允许通知」
///     这个开关约束。
///   · `osascript -e 'display notification'` 那条路更不行:通知是脚本发的,
///     和本 App 没有绑定关系,点了只会消失 —— 用户看到的就是「弹了,点不开」。
///
/// 所以这里不再向系统要权限,而是自己开一块无边框浮层:`NSPanel` +
/// `.nonactivatingPanel`,不抢键、不抢焦点、不进 Dock,但一定画得出来。
/// 点它调 `onActivate`,那边接的是 `showMainWindow()` —— 点得开,是因为
/// 它本来就是这个 App 的窗口,不是别人的横幅。
final class Notifier {
    static let shared = Notifier()

    /// 点浮层之后要做什么。启动时由 AppDelegate 接到 `showMainWindow()`。
    var onActivate: (() -> Void)?

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private static let width: CGFloat = 352

    /// 第一次启动发一条「已就绪」。它的作用是让用户先见过这块浮层长什么样 ——
    /// 真拦截那一刻,他不该第一次知道「原来这里会冒出一块东西」。
    func prepare() {
        let key = "notifyOnboarded"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        post(title: "拦截提醒已就绪",
             body: "出口一变就会在这里弹出来，不会打断你手上的事")
    }

    func post(title: String, body: String) {
        let host = NSHostingView(rootView: ToastCard(title: title, detail: body))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]

        // 点击由一层**空白 AppKit 视图**接,不让 SwiftUI 去抢。
        // 试过两条更省事的路,都不成立:
        //   · 子类化 NSHostingView 覆盖 mouseDown —— SwiftUI 的命中测试会把
        //     事件交给它内部的子视图,覆写根本收不到(实测点了没反应);
        //   · NSClickGestureRecognizer —— 浮层是 .nonactivatingPanel,
        //     从来不是 key window,第一次点击有概率被系统当成「激活窗口」吃掉。
        // 一块普通 NSView 参与命中测试、acceptsFirstMouse 恒真,没有这些歧义。
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.addSubview(host)
        let catcher = ToastClickCatcher(frame: NSRect(origin: .zero, size: size))
        catcher.autoresizingMask = [.width, .height]
        catcher.onClick = { [weak self] in self?.handleClick() }
        container.addSubview(catcher)

        let p = panel ?? makePanel()
        panel = p
        p.contentView = container
        p.setContentSize(size)

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let target = NSRect(x: screen.maxX - size.width - 18,
                            y: screen.maxY - size.height - 14,
                            width: size.width, height: size.height)
        // 从目标位置上方 10pt 滑下来。位移只有 10 —— 再大就成了「抽屉」,
        // 一块提醒面不该表演进场。
        p.setFrame(target.offsetBy(dx: 0, dy: 10), display: true)
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 1
            p.animator().setFrame(target, display: true)
        }

        // 10 秒够读完两行字,又不至于一直赖在屏幕上。新提醒直接顶掉旧的。
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    /// 点一下 = 关掉浮层 + 把主窗口叫回来。顺序是先关后叫:
    /// 浮层还在屏幕右上角时主窗口已经前置,用户会以为「点了没反应」。
    private func handleClick() {
        dismiss()
        onActivate?()
    }

    private func dismiss() {
        hideWork?.cancel()
        hideWork = nil
        guard let p = panel, p.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            p.animator().alphaValue = 0
        }, completionHandler: { p.orderOut(nil) })
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 96),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .statusBar          // 盖住普通窗口,又不去抢系统弹窗的位置
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true            // 影子由系统给:自绘圆角窗口自己投不出连续的影
        p.hidesOnDeactivate = false   // 用户切到别的 App,提醒也不该跟着消失
        p.isMovable = false
        p.ignoresMouseEvents = false
        // canJoinAllSpaces:用户可能在别的桌面/全屏里干活,拦截提醒要跟过去。
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return p
    }
}

/// 浮层上的点击层。整个浮层就一个动作:回到主窗口。
///
/// 存在的唯一理由是「第一次点击也要算数」:浮层窗口不是 key window,
/// 系统默认会先用一次点击去激活窗口(inactive 外观),把它吞掉 ——
/// 用户看到的是「点了没反应」,而这正是这次要修的那个毛病。
/// `acceptsFirstMouse` 恒真,把这一次也接住。
private final class ToastClickCatcher: NSView {
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// 浮层的内容。形态刻意贴系统通知:左图标、右两行字、底部一句动作提示 ——
/// 用户见过这个形状,不用学。
private struct ToastCard: View {
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            GuardMark(box: 20)
                .frame(width: 22, height: 20, alignment: .center)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(Type.bodyStrongFont)
                    .foregroundColor(ClaudeTheme.ink)
                    .lineLimit(1)
                Text(detail)
                    .font(Type.microFont)
                    .foregroundColor(ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(Type.microLineGap)
                HStack(spacing: 3) {
                    Text("点这里回到主窗口")
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 8, weight: .semibold))
                }
                .font(Type.microFont)
                .foregroundColor(ClaudeTheme.brandText)
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(width: 352, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ClaudeTheme.card)
        )
        // 浮层不描边(整屏都不描边),改在左边压一条实心色条 ——
        // 它浮在任意背景上,需要一点「边缘」,而一块颜色比一根线干净得多。
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(ClaudeTheme.bad)
                .frame(width: 4)
                .padding(.vertical, 14)
                .padding(.leading, 1)
        }
    }
}

/// 把一屏界面离屏渲染成 PNG。
///
/// 存在的理由很具体:系统锁屏时 `screencapture -l <window>` 拿不到窗口
/// (报 could not create image from window),而改配色、调间距这类事情
/// 不看一眼是没法确认的。离屏渲染走的是本进程自己的绘制,不读屏幕,
/// 所以锁屏也照画 —— 需要的是「有人把屏幕解锁」之外的核对手段。
enum SnapshotWriter {
    static func write(_ content: some View, width: CGFloat, to path: String) {
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: CommandLine.arguments.contains("--dark")
                                       ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 1200)
        host.layoutSubtreeIfNeeded()
        let ideal = host.fittingSize.height
        host.frame = NSRect(x: 0, y: 0, width: width, height: max(ideal, 320))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let vm: VM
    private(set) var mainWindow: NSWindow?
    /// 用户亲手拖过窗口之后,就不再按内容自动调高度。
    private var userResizedWindow = false
    /// 区分「程序自己 setFrame」和「人手拖」。
    private var isFitting = false
    private var heightObserver: AnyCancellable?

    override init() {
        vm = VM()
        super.init()
    }

    // 隔离测试可注入假核心脚本，不需要修改 HOME 或接触真实账号。
    init(vm: VM) {
        self.vm = vm
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DockPreference.apply()
        // 先收掉上一个实例的巡检,再起自己的 —— 顺序反了就会留下孤儿。
        VM.killStaleWatcherAtLaunch()
        installSignalHandlers()
        // `--dark` 强制深色外观。主题是深浅两套成对的颜色值,不实际渲一遍就看不出
        // 深色那半套的对比度够不够;系统外观不适合为了看一眼去改全局设置。
        if CommandLine.arguments.contains("--dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        // 点拦截通知要能回到这个窗口 —— 这正是它存在的意义。
        Notifier.shared.onActivate = { [weak self] in self?.showMainWindow() }
        Notifier.shared.prepare()
        // `--notify-test` 发一条和真拦截同路径的测试通知,验「点通知能不能回来」。
        // 拦截本身要等出口真变了才触发,没法随时复现;而这条通知除了内容是假的,
        // 走的是同一个 Notifier、同一个点击回调。
        if CommandLine.arguments.contains("--notify-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Notifier.shared.post(title: "通知测试", body: "这是 App 自己画的提醒，不经过系统通知")
            }
        }
        vm.onSwitchCompleted = { [weak self] in self?.mainWindow?.orderOut(nil) }
        // 拦截时还有第二条「一定送达」的通道:Dock 图标跳。浮层可能被用户
        // 眼睛漏掉(他正盯着别的窗口),图标弹跳会一直跳到窗口被处理为止。
        vm.onIntercepted = { [weak self] in
            // 拦截必须「一定被看见」,但**不抢键盘焦点**。
            // 默认策略是 .accessory(不在 Dock 里)—— 那种状态下
            // requestUserAttention 没有图标可跳,等于没提醒,所以先让 App
            // 出现在 Dock;但走到这一步不去 activate:拦停本身已经发生了,
            // 把窗口盖到用户脸上,他只会先关窗再回头问「刚才怎么了」。
            // 要看详情,点右上角那块提醒面。
            self?.appearInDockWithoutStealingFocus()
            NSApp.requestUserAttention(.criticalRequest)
        }
        showMainWindow()
        // 演练现在归「检查设置 · 高级」,`--drill-test` 得先把那张设置打开,
        // 否则确认框没有落脚的父视图,等于什么都没发生。
        if CommandLine.arguments.contains("--drill-test") {
            vm.showSettingsSheet = true
        }
        // `--snapshot=<路径>` 把主界面离屏渲染成 PNG 再退出。锁屏时用不了
        // screencapture,这是唯一还能看到自己画了什么的办法。等 6 秒是为了
        // 让首轮检查跑完 —— 否则截到的是「正在检查」那半屏。
        if let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--snapshot=") }) {
            let path = String(arg.dropFirst("--snapshot=".count))
            // 加 `--snapshot-settings` 就改画「检查设置」那张表 —— 新加的区块
            // 在 sheet 里,不这么截一遍等于没看过。
            let settings = CommandLine.arguments.contains("--snapshot-settings")
            scheduleSnapshot(path: path, width: settings ? 520 : ContentView.width,
                             settings: settings)
        }
        vm.start()
        vm.trackClaudeProcess()
        // 检查结果一变,内容高度就变,窗口跟着收放。debounce 是因为一次检查
        // 会连发十几个 objectWillChange,每次都重量等于白烧 CPU。
        heightObserver = vm.objectWillChange
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                // 280ms 是为了等 phase 切换的 0.22s 动画走完再量。量早了拿到的是
                // 动画中间态,窗口会比内容矮一截,底部就被裁掉。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { self?.fitWindowToContent() }
            }
    }

    func showMainWindow() {
        vm.prepareToShow()
        if mainWindow == nil {
            // .resizable 是必须的:之前按内容算高度把缩放整个关掉了,窗口一旦
            // 被系统压小就再也拉不回来,用户只能看着检查清单被裁。
            let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0,
                                    width: ContentView.width,
                                    height: min(ContentView.height, visible.height - 80)),
                styleMask: style,
                backing: .buffered, defer: false
            )
            window.title = "Claude 环境检查器"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 860, height: 560)
            window.contentView = NSHostingView(rootView: ContentView(vm: vm))
            window.delegate = self
            window.center()
            mainWindow = window
            // 这里不量高。此刻还没开始检查,16 行全是空的,量出来只有 507pt,
            // 窗口一缩就再也长不回来 —— 整轮检查都裁在底边外面。
            // 交给检查落定后的观察者调。
        }
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        makePresenceObvious()
        mainWindow?.makeKeyAndOrderFront(nil)
        // orderFrontRegardless:窗口被别的 App 的全屏空间挡住时,
        // makeKeyAndOrderFront 可能只是「在它那一层前置」,用户看不到任何变化。
        mainWindow?.orderFrontRegardless()
    }

    /// 把这次「打开」做得够显眼。
    ///
    /// 默认激活策略是 .accessory(不在 Dock 里)—— 那种状态下窗口就算前置了,
    /// 屏幕上也没有任何「这个 App 现在在这儿」的凭据:没有 Dock 图标可看,
    /// 没有菜单栏,窗口一旦被别的窗口盖住就再也找不回来。
    /// 所以只要是我们主动把窗口推到用户面前(启动、点通知、拦截),就临时切成
    /// .regular:出现 Dock 图标、菜单栏跟着变成这个 App,用户一眼知道该看哪儿。
    /// 用户自己关掉窗口时再按设置切回去(见 windowWillClose)。
    private func makePresenceObvious() {
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 只要 Dock 里有图标,不要键盘焦点。
    /// 拦截那一刻用的就是这个:图标出现 + 弹跳 = 有地方可点,
    /// 但用户正在别的 App 里打字,不该被我们打断。
    /// 等首轮检查落定再截。定死一个秒数是不行的:16 项里有一半要跑网络探测,
    /// 机器慢的时候 6 秒还停在「正在逐项核对」—— 截出来是一屏空卡片。
    private func scheduleSnapshot(path: String, width: CGFloat, settings: Bool = false,
                                  waited: Int = 0) {
        let settled = vm.hasSettledOnce && !vm.isBusy
        guard settled || waited >= 80 else {            // 最多等 40 秒
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.scheduleSnapshot(path: path, width: width, settings: settings,
                                      waited: waited + 1)
            }
            return
        }
        // 落定后行是一条条淡入的,0.35s 后才全部到位。设置面板还要等它自己
        // 把 checks.json 读回来,否则截到的是「正在读取设置…」。
        DispatchQueue.main.asyncAfter(deadline: .now() + (settings ? 2.0 : 0.4)) {
            if settings {
                SnapshotWriter.write(CheckSettingsView(vm: self.vm), width: 520, to: path)
            } else {
                SnapshotWriter.write(ContentView(vm: self.vm, measureOnly: true,
                                                 measureWidth: width), width: width, to: path)
            }
            // 截完就走,但巡检是我们起的子进程 —— 直接 exit 会把它留成孤儿,
            // 之后它继续按自己的规则停 Claude。先收掉再退。
            self.vm.stopWatch()
            exit(0)
        }
    }

    private func appearInDockWithoutStealingFocus() {
        if NSApplication.shared.activationPolicy() != .regular {
            NSApplication.shared.setActivationPolicy(.regular)
        }
    }

    /// 用一个不显示的探针视图量内容的自然高度,再改窗口。
    /// 不走 SwiftUI 的 GeometryReader + PreferenceKey:那条路在 ScrollView
    /// 里量出来的永远是 0(背景层的几何信息不会回流成偏好值),试过,没用。
    func fitWindowToContent() {
        guard let window = mainWindow, !userResizedWindow else { return }
        let width = window.frame.width
        let probe = NSHostingView(rootView: ContentView(vm: vm, measureOnly: true, measureWidth: width))
        probe.frame = NSRect(x: 0, y: 0, width: width, height: 2000)
        probe.layoutSubtreeIfNeeded()
        let ideal = probe.fittingSize.height
        guard ideal > 200 else { return }

        let screen = window.screen ?? NSScreen.main
        let visibleHeight = screen?.visibleFrame.height ?? 900
        let target = min(max(ideal, window.minSize.height), visibleHeight - 40)
        let current = window.frame.height
        // 检查/修复/切换过程中只许往大调,不许缩。首轮检查的内容是一行行
        // 长出来的,这时按「眼下就这么点」把窗口缩了,整轮检查都会裁在底边
        // 外面(实测缩到 507pt,下面两行直接看不见)。等落定后再精确对齐一次。
        if vm.isBusy && target < current - 1 { return }
        guard abs(current - target) > 1 else { return }
        isFitting = true
        var frame = window.frame
        frame.origin.y -= (target - current)   // AppKit 原点在左下角,不然窗口从底部往上缩
        frame.size.height = target
        // 变高时窗口是「向上长」的,原来贴着屏幕顶就会长到屏幕外面去 ——
        // 表现是标题栏和红绿灯被切掉一半,而且怎么拖都回不来。长出界就整体下移。
        if let vf = screen?.visibleFrame {
            if frame.maxY > vf.maxY { frame.origin.y = vf.maxY - frame.height }
            if frame.minY < vf.minY { frame.origin.y = vf.minY }
        }
        // 动画而不是瞬移:首轮检查结束时窗口要从 660 收到实际高度,
        // 直接跳会像闪了一下,补间 0.2s 读起来是「收拢」而不是「跳变」。
        window.setFrame(frame, display: true, animate: true)
        isFitting = false
    }

    /// 只认「人手拖的」。程序自己 setFrame 也会走到这里,用 inLiveResize 区分。
    /// 用户亲手调过之后就不再自动改高度 —— 他刚拉大,内容一变又被弹回去,很烦。
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        if sender.inLiveResize && !isFitting { userResizedWindow = true }
        return frameSize
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        // 窗口收起来之后,把激活策略交还给用户设置:平时不想在 Dock 里看到它
        // 的人,不会因为弹过一次窗口就永久多出一个图标。
        DockPreference.apply()
        return false
    }

    /// 被信号杀掉时也要把巡检带走。
    ///
    /// `.accessory` 应用没有「退出前询问」的机会:重新打包、`pkill`、注销,
    /// 进程说没就没,而 watch 是这个进程的**子进程**,不会跟着消失 ——
    /// 孤儿守护之后会继续按自己的规则停 Claude,用户只看到「Claude 莫名其妙被停了」。
    /// 所以 SIGTERM / SIGINT 由自己接:先停守护,再退出。
    private var signalSources: [DispatchSourceSignal] = []

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.vm.stopWatch()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        vm.canQuit ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // App 关了但 watch 还在跑,是最坏的组合:它照样会杀 Claude,而用户
        // 看不到任何原因。退出时必须把守护一起收掉。
        vm.stopWatch()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }
}

struct MenuBarContent: View {
    @ObservedObject var vm: VM
    let showWindow: () -> Void

    var body: some View {
        Text("Claude 环境检查器")
        Text("当前槽位：\(vm.current)")
        if vm.intercepted {
            // 拦截后「最近检查：通过」是事实,但完全不是用户现在该看的东西。
            Text(vm.banner).foregroundStyle(.red)
        } else {
            Text("最近检查：\(vm.lastCheckSummary)")
        }
        // 菜单栏是窗口关着时唯一能瞄一眼的地方,给一行历史,别让人非得开窗口。
        if let latest = vm.incidents.first {
            Text("最近拦截：\(latest.time) · \(latest.kind)")
        }
        if vm.phase == .fixing { Text("正在修复…") }
        if vm.phase == .switching { Text("正在切换账号…") }
        Divider()
        Button("打开主窗口", action: showWindow)
            .keyboardShortcut("o")
        Button("重新检查") {
            showWindow()
            vm.refresh()
        }
        .disabled(vm.isBusy)
        Button("检查更新") {
            showWindow()
            vm.checkUpdate()
            vm.showUpdateSheet = true
        }
        Button("检查设置") {
            showWindow()
            vm.showSettingsSheet = true
        }
        // 菜单栏项被系统折叠后,这是唯一还能把入口找回来的办法 ——
        // 前提是用户还能看见这个菜单,所以同时提供 defaults write 的救急路径。
        Toggle("在程序坞显示图标", isOn: Binding(
            get: { DockPreference.enabled },
            set: { DockPreference.setEnabled($0) }
        ))
        .disabled(vm.isBusy)
        Button("导出诊断日志") { vm.exportDiagnostics() }
            .disabled(vm.settingsBusy)
        Divider()
        Button("退出 Claude 环境检查器") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
            .disabled(!vm.canQuit)
            .onAppear { vm.refreshAccountStatus() }
    }
}

// MARK: - 菜单栏品牌图标
//
// 之前这里直接拿系统符号 checkmark.shield.fill / exclamationmark.shield.fill。
// 窗口标记和 App 图标都换成 Claude 星芒之后，它是唯一还停在「盾牌 + 对号」的地方，
// 偏偏又一直挂在菜单栏上 —— 于是成了最显眼的那枚「不对」的图标。
//
// 现在自绘：复用 GuardShield / ClaudeBurst 两张几何表，把星芒用 destinationOut
// 挖成透明孔，交给 macOS 当模板图渲染（isTemplate）—— 浅色 / 深色菜单栏、点按高亮
// 都自动适配，不需要为两种外观各存一份颜色。
//
// 不用 NSImage.lockFocus()：它按当前屏幕的 backing scale 出图，非 Retina 机器上
// 会掉一半分辨率。这里显式建 2x 位图，几何全部按 pt 写。
enum MenuBarBrand {
    static let side: CGFloat = 18
    private static let scale: CGFloat = 2

    static func image(intercepted: Bool) -> NSImage {
        let px = Int(side * scale)
        // 不能用 NSGraphicsContext(bitmapImageRep:)：它会按 rep.size 自己装一层
        // 2x CTM，再叠一次缩放 + 翻转就会把图标放大到画布外（实测两态都只剩
        // 同一块黑角）。直接建 CGContext，坐标系完全由这里说了算。
        let cg = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                           bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // 原点在左下；翻成「pt、y 向下」，和 SwiftUI Shape 的坐标一致。
        cg.translateBy(x: 0, y: side * scale)
        cg.scaleBy(x: scale, y: -scale)
        let opaque = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        cg.setFillColor(opaque)
        cg.setAllowsAntialiasing(true)

        // 盾牌 16pt 高、宽高比 0.8，和窗口里 GuardMark 是同一套比例。
        let height = side - 2
        let shieldWidth = height * 0.8
        let shield = CGRect(x: (side - shieldWidth) / 2, y: 1,
                            width: shieldWidth, height: height)
        cg.addPath(GuardShield().path(in: shield).cgPath)
        cg.fillPath()

        // 中间那块孔：正常态是 Claude 星芒，拦截态换成一枚大感叹号。
        // 两态共用同一枚盾牌、同一种「实心块 + 挖空」画法，所以不会像两个应用
        // （11-03 两态字重不统一踩的就是这个坑）。
        //
        // 试过在星芒右下角叠一枚小徽章：18pt 里徽章会盖住星芒右侧的射线，
        // 而且黑徽章压在黑盾上根本看不出轮廓，只剩一根来路不明的感叹号。
        // 直接换孔比叠元素清楚得多。
        cg.setBlendMode(.destinationOut)
        if intercepted {
            let bar: CGFloat = 2.2
            cg.fill(CGRect(x: side / 2 - bar / 2, y: 4.2,
                           width: bar, height: 5.4))
            cg.fillEllipse(in: CGRect(x: side / 2 - bar / 2, y: 11.0,
                                      width: bar, height: bar))
        } else {
            // 毂单挖一次：塞进同一个 Shape 会碰上 addEllipse 与手写多边形
            // 绕向相反、重叠区被抵消的老问题。
            let burstSide = height * 0.52
            let centerY = 1 + height / 2 - height * 0.04
            let burst = CGRect(x: (side - burstSide) / 2, y: centerY - burstSide / 2,
                               width: burstSide, height: burstSide)
            cg.addPath(ClaudeBurst().path(in: burst).cgPath)
            cg.fillPath()
            let hub = height * 0.156
            cg.fillEllipse(in: CGRect(x: side / 2 - hub / 2, y: centerY - hub / 2,
                                      width: hub, height: hub))
        }
        cg.setBlendMode(.normal)

        let rep = NSBitmapImageRep(cgImage: cg.makeImage()!)
        rep.size = NSSize(width: side, height: side)
        let image = NSImage(size: NSSize(width: side, height: side))
        image.addRepresentation(rep)
        image.isTemplate = true
        return image
    }
}

// 生产应用与 UI 测试共用完全相同的菜单和窗口管理。
struct SwitcherMenu: Scene {
    @ObservedObject var vm: VM
    let controller: AppDelegate

    /// 菜单栏图标是窗口关着时唯一一直可见的品牌符号，所以必须和窗口 / App 图标
    /// 是同一枚标（盾牌 + Claude 星芒），不能再退回系统符号。
    private static let normalImage = MenuBarBrand.image(intercepted: false)

    /// 被拦截时加一枚感叹号徽章，星芒仍在。窗口关着的时候，这是用户唯一能察觉
    /// 「出事了」的入口。
    private static let blockedImage = MenuBarBrand.image(intercepted: true)

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(vm: vm, showWindow: controller.showMainWindow)
        } label: {
            Image(nsImage: vm.intercepted ? Self.blockedImage : Self.normalImage)
                .accessibilityLabel(vm.intercepted ? "Claude 环境检查器：已拦截" : "Claude 环境检查器")
        }
        .menuBarExtraStyle(.menu)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出 Claude 环境检查器") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                    .disabled(!vm.canQuit)
            }
        }
    }
}

#if !CLAUDE_SWITCHER_TESTS
@main
struct SwitcherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        SwitcherMenu(vm: appDelegate.vm, controller: appDelegate)
    }
}
#endif
