"""IP 纯净度评级的口径回归。

口径是「类型基线 − 扣分」,不是「100 减若干项」。基线取 ip.net.coffee 实测区间的
中位数(住宅 100 / 机房 55 / VPN 65 / Tor 46),这样两边的数字可以直接比;
判定阈值则比分数严 —— 分数是 IP 信誉的宽口径,判定回答的是「能不能拿它开 Claude」。

2026-11-06 修订两处口径(起因:用户拿同一个 IP 和 ip.net.coffee 对,数字与结论都对不上):
  1. **类型只能由正面证据决定。** 旧口径是「运营商名不在住宅白名单 = 机房」,
     白名单又只收了 11 个国家几十家运营商,于是 GTT(AS3257)这种三家源都说
     is_datacenter:false / hosting:false / risk_score:0 的干净出口,被我们报成
     「疑似机房 · 建议换住宅节点」,而网站判它住宅 98。现在:命中住宅名单 → 住宅;
     名字里有明确的机房/云/托管词 → 机房;两家源都否认证机房且低风险 → 住宅;
     其余 → 类型不明。**「没收录」不再等于「是机房」。**
  2. **地理维度只标记、不扣分。** 它和「时区」检查项说的是同一件事,扣分等于
     重复计费,而网站那边不含这一维,多扣的几分让两边永远对不上。

2026-11-21 口径重做(起因:用户指出「评分不对」,GitHub 业界口径调研后定案):
  1. **住宅类型需要正面证据。** widget 的 asn.type/company.type=isp、住宅白名单、
     PTR 家宽特征三者皆无 → 「类型不明」(70/warn),不再靠「没查到异常」冒充住宅。
     有正面证据的干净出口就是 100 —— 「无正面住宅证据封顶 70」删除。
  2. **六源取证。** 新增 ipinfo widget demo(正面类型证据 + privacy 五布尔)与
     scamalytics 免费页(欺诈分做展示口径,不参与扣分)。widget 的 privacy 块
     答上来了就和一个风险源等价(计入 src_n)。

这一项的价值全在三件事上:
1. **结论能解释** —— 分数低必须能指出是哪一项扣的(机房/代理/Tor/滥用),否则
   用户拿到一个 46 分不知道该改什么。
2. **取不到数据敢说不知道** —— 数据源挂了必须报「未评级」,不能借 ok 混过去。
   一个安全工具最大的风险不是报错,是让用户以为「没告警 = 没问题」。
3. **不重复计费** —— 同一事实罚两次会让分数量纲失准,用户没法拿它跟别处对比。

夹具只 stub 外部命令,不碰真实网络与真实配置。
"""
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "core/claude-switch.sh"


def _cache_name():
    """从核心源码里推导当前缓存文件名(purity-cache.vN)。

    缓存换版本是口径变更的例行动作(见核心 v9 沿革注释),测试里硬编码 v8 在
    v9 落地那天会让 5 个用例一起假红 —— 「没写缓存」,其实写的是新名字。
    从源码里读,版本号只维护一处。
    """
    m = re.search(r'purity-cache\.(v\d+)', SOURCE.read_text(encoding="utf-8"))
    if not m:
        raise AssertionError("核心源码里找不到 purity-cache.vN,缓存读写路径被改坏了?")
    return "purity-cache." + m.group(1)


CACHE_NAME = _cache_name()


def _risk(**flags):
    d = {"is_mobile": False, "is_vpn": False, "is_tor": False,
         "is_proxy": False, "is_datacenter": False}
    d.update(flags)
    return d


def _ipquery(org, isp, city="", timezone="America/Denver", risk_score=0, **flags):
    """ipquery 的响应形状(2026-11-03 实测字段名与嵌套结构照原样)。"""
    return json.dumps({
        "ip": "203.0.113.10",
        "isp": {"asn": "AS7922", "org": org, "isp": isp},
        "location": {"country": "United States", "country_code": "US",
                     "city": city, "timezone": timezone},
        "risk": _risk(risk_score=risk_score, **flags),
    })


def _ipapi(city="", status="success", **flags):
    d = {"status": status, "city": city,
         "proxy": False, "hosting": False, "mobile": False}
    d.update(flags)
    return json.dumps(d)


def _ipinfo(org, city=""):
    d = {"ip": "203.0.113.10", "org": org}
    if city:
        d["city"] = city
    return json.dumps(d)


def _sfs(frequency):
    return json.dumps({"success": 1, "ip": {"frequency": frequency}})


def _widget(asn_type="isp", company_type="isp", org="AS7922 Comcast Cable Communications, LLC",
            **privacy):
    """ipinfo widget demo 的响应形状(2026-11-21 实测字段与嵌套照原样,多行缩进)。

    privacy 五布尔默认全否;asn.type / company.type 是正面类型证据的主来源。
    """
    p = {"vpn": False, "proxy": False, "tor": False, "relay": False, "hosting": False}
    p.update(privacy)
    d = {
        "data": {
            "ip": "203.0.113.10",
            "org": org,
            "asn": {"asn": "AS7922", "name": "Comcast", "type": asn_type},
            "company": {"name": "Comcast", "type": company_type},
            "privacy": p,
            "is_hosting": p["hosting"],
            "is_mobile": False,
            "is_anonymous": any([p["vpn"], p["proxy"], p["tor"], p["relay"]]),
        }
    }
    # 故意用多行缩进:核心要先压平再解析,夹具必须还原真实排版才能钉住那条路径。
    return json.dumps(d, indent=2)


def _scam(score=0, risk="low", asn_basis=False):
    """scamalytics 免费页:HTML 夹一份 JSON 块(只提取 score/risk,其余是表格)。

    asn_basis=True 复刻「没有本 IP 采样」的真实页面文案(2026-12-06 实测原样):
    分数来自运营商地址池的整体先验,而不是这个地址自己的流量。同 /24 的
    66.17.65.38 / .39 / .1 三个地址都是 17 分,页面都是这句话。
    """
    basis = ""
    if asn_basis:
        basis = ('<div class="panel_body">We have no visibility into the web traffic '
                 'directly from <b>203.0.113.10</b>, and therefore apply a risk score '
                 'of %d/100 based on the overall risk from AS7922.</div>' % score)
    return ('<html><head><title>IP Fraud Risk</title></head><body>'
            '<script>{"ip":"203.0.113.10","score":"%d","risk":"%s",'
            '"is_blacklisted_external": false}</script>'
            '<table><tr><td>Server</td><td>Yes</td></tr></table>%s</body></html>'
            % (score, risk, basis))


# ---- 四个典型出口 ----
RESIDENTIAL = _ipquery("Comcast", "Comcast Cable Communications, LLC", city="Denver")
HOSTING = _ipquery("RouterHosting LLC", "RouterHosting LLC", city="Ogden", risk_score=20,
                   is_datacenter=True)
HOSTING_DIRTY = _ipquery("RouterHosting LLC", "RouterHosting LLC", city="Ogden", risk_score=55,
                         is_datacenter=True)
PROXY = _ipquery("Cloudflare", "Cloudflare, Inc.", city="Denver", risk_score=20,
                 is_proxy=True, is_datacenter=True)
TOR = _ipquery("Tor", "Tor Exit", city="Denver", is_tor=True)
# 风险标志全干净、且没有可供归类的运营商名 —— 用来证明「PTR 才是判型的决定性证据」。
# org/isp 留空是刻意的:只要 ipquery 报了运营商名,ip_class 就会先把它归成机房,
# PTR 那三条断言就测不到自己了。
NEUTRAL = _ipquery("", "", timezone="America/Denver")
# 真实故障样本:66.17.65.38 / AS3257 GTT。三家源一致说不是机房、没有代理特征、
# risk_score=0,只因运营商名不在住宅白名单里就被 ip_class 默认判成机房。
CARRIER_CLEAN = _ipquery("GTT Communications Inc.", "GTT Communications Inc.",
                         city="Ashburn", timezone="America/New_York")
IPINFO_CARRIER = _ipinfo("AS3257 GTT Communications Inc.", "Ashburn")

IPINFO_RESID = _ipinfo("AS7922 Comcast Cable Communications, LLC", "Denver")
IPINFO_HOSTING = _ipinfo("AS14956 RouterHosting LLC", "Ogden")
IPINFO_PROXY = _ipinfo("AS13335 Cloudflare, Inc.", "Denver")
SFS_CLEAN = _sfs(0)
# ipinfo 免注册额度打满时的真实响应体(2026-11-21 实测原样)。
RATE_LIMITED = json.dumps({"status": 429,
                           "error": {"title": "Rate limit hit",
                                     "message": "Sign up at ipinfo.io"}}, indent=2)


class IpPurityTests(unittest.TestCase):
    def setUp(self):
        (ROOT / "_trash").mkdir(exist_ok=True)
        self.tmp = tempfile.TemporaryDirectory(prefix="ip-purity-", dir=ROOT / "_trash")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        (self.home / ".claude-switcher").mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        # env.json 里把目标时区写成与样本 IP 一致,让默认断言只反映「类型/代理」这一维。
        # 地理那一维单独用 test_*geo*/test_*timezone* 改 env.json 来测。
        self.write_env("America/Denver")
        env = dict(os.environ, HOME=str(self.home),
                   PATH=str(self.bin) + ":/usr/bin:/bin:/usr/sbin:/sbin",
                   CLAUDE_SWITCHER_PYTHON=sys.executable, PYTHONUTF8="1",
                   TZ_WATCHDOG_FILE=str(self.root / "none.sh"))
        # 会话里注入的 BASH_ENV 会给 bash 挂上命令代理,把 stub 的 curl 顶掉。
        env.pop("BASH_ENV", None)
        self.env = env
        self.stub("ifconfig", "echo 'inet 198.18.0.1'")
        self.stub("pgrep", "exit 0")
        # 一个 dig 要同时伺候两件事:PTR(-x)决定出口类型,正向解析决定 DNS 那一项。
        # 默认 PTR 为空,免得每个样本都莫名被判成住宅。
        self.ptr = ""
        self.stub("dig", '''case "$*" in
  *" -x "*) [[ -n "%s" ]] && echo "%s" ;;
  *) echo 198.18.0.2 ;;
esac''' % (self.ptr, self.ptr))
        self.stub("defaults", '''if [[ "$*" == *AppleLocale* ]]; then echo en_US; else printf '(\\n    en-US,\\n)'; fi''')
        self.stub("networksetup", '''case "$1" in
  -listallnetworkservices) printf 'header\\nWi-Fi\\n' ;;
  *) echo "IPv6: Off" ;;
esac''')
        self.stub("launchctl", "exit 1")
        self.stub("readlink", "echo /var/db/timezone/zoneinfo/America/Denver")

    def write_env(self, timezone):
        (self.home / ".claude-switcher" / "env.json").write_text(json.dumps({
            "schema": 1, "proxy_mode": "clash-verge", "proxy_group": "节点选择",
            "country": "US", "timezone": timezone, "locale": "en_US",
        }), encoding="utf-8")

    def stub(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body + "\n", encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def set_ptr(self, rdns):
        """改反向解析结果。PTR 是出口自己写下的身份,也是这里最硬的一条证据。"""
        self.ptr = rdns
        self.stub("dig", '''case "$*" in
  *" -x "*) [[ -n "%s" ]] && echo "%s" ;;
  *) echo 198.18.0.2 ;;
esac''' % (rdns, rdns))

    def stub_net(self, ipquery="", ipapi="", ipinfo="", sfs=SFS_CLEAN, calls=None,
                 widget=None, scam=None, ipapi_flaky_once=False):
        """六个源各喂一份响应;calls 传文件名则记录每次调用。

        widget / scam 缺省给「正常答话」的响应(ipinfo 说 isp、欺诈分 0)——
        这两个源是类型证据与展示口径的一部分,大多数用例的期望值建立在
        「它们正常答话」之上。要测「源挂了」的场景,显式传空字符串。

        ipapi_flaky_once=True 模拟「第一次连接挂住、超时后重试才成功」:
        实测 ip-api 经隧道偶发 4 秒无响应(curl (28)),而重试一次 0.1 秒就回来了。
        """
        if widget is None:
            widget = _widget()
        if scam is None:
            scam = _scam()
        files = {}
        for key, body in (("q1", ipquery), ("q2", ipapi), ("q3", ipinfo),
                          ("q4", sfs), ("q5", widget), ("q6", scam)):
            files[key] = self.root / (key + ".json")
            files[key].write_text(body, encoding="utf-8")
        log = ""
        if calls is not None:
            log = 'echo "$*" >> "%s"\n' % (self.root / calls)
        ipapi_cmd = 'cat "%s"' % files["q2"]
        if ipapi_flaky_once:
            # 第一次:超时,什么都不吐;第二次(重试):正常答话。
            mark = self.root / "ipapi-first-call"
            ipapi_cmd = 'if [ -e "%s" ]; then cat "%s"; else : > "%s"; fi' % (
                mark, files["q2"], mark)
        self.stub("curl", f'''{log}case "$*" in
  *cdn-cgi/trace*) printf 'ip=203.0.113.10\\nloc=US\\n' ;;
  *api.ipquery.io*) cat "{files['q1']}" ;;
  *ip-api.com*) {ipapi_cmd} ;;
  *widget/demo*) cat "{files['q5']}" ;;
  *ipinfo.io*) cat "{files['q3']}" ;;
  *stopforumspam*) cat "{files['q4']}" ;;
  *scamalytics.com*) cat "{files['q6']}" ;;
  *claude.ai*|*api.anthropic.com*) printf '200' ;;
esac''')

    def drop_cache(self):
        """删掉纯度缓存。

        缓存按 IP 存 24 小时,而夹具每次都用同一个 IP —— 同一用例里换 risk_score 再跑,
        第二次会直接命中上一次的结果,断言就永远拿第一次的数。这一条踩过:
        「连续扣分」用例五个 risk 全报 70,看起来像扣分没生效,其实是缓存。
        """
        (self.home / ".claude-switcher" / CACHE_NAME).unlink(missing_ok=True)

    def run_detail(self, cmd="checkdetail"):
        run = subprocess.run(["/bin/bash", str(SOURCE), cmd], text=True,
                             capture_output=True, env=self.env, timeout=180)
        value = None
        for line in run.stdout.splitlines():
            if line.startswith("IP纯净度="):
                value = line.split("=", 1)[1]
        self.assertIsNotNone(value, run.stdout + run.stderr)
        state, _, detail = value.partition(":")
        return state, detail, run

    def score(self, detail):
        m = re.search(r"评分 (\d+)/100", detail)
        self.assertIsNotNone(m, detail)
        return int(m.group(1))

    # ---- 基线:类型决定上限 ----

    def test_residential_scores_full_marks(self):
        """住宅宽带是这类账号最干净的出口,应当满分且明确报 ok。"""
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        self.assertIn("Comcast", detail)

    def test_datacenter_is_warn_not_fail(self):
        """机房要提示但不拦启动:大量用户就用机房节点,一票否决等于把门焊死。

        基线 55 取自 net.coffee 实测的机房带(51~58)中位;这个样本 risk_score=20
        按连续口径扣 4 分((20×12+30)/60),所以落在 51 —— 分数低是风险分扣的,
        不是类型基线拍脑袋。
        """
        self.stub_net(HOSTING, _ipapi("Ogden", hosting=True), IPINFO_HOSTING)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("机房", detail)
        self.assertEqual(self.score(detail), 51, detail)

    def test_clean_datacenter_lands_in_the_published_band(self):
        """没有任何风险记录的机房,分数要落回网站实测的 51~58 —— 两边才能对比。"""
        clean = _ipquery("RouterHosting LLC", "RouterHosting LLC", city="Ogden",
                         risk_score=0, is_datacenter=True)
        self.stub_net(clean, _ipapi("Ogden", hosting=True), IPINFO_HOSTING)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn(self.score(detail), range(51, 59), detail)

    def test_proxy_feature_is_fail(self):
        """代理由 ipquery 单独识别时也要拦 —— 这正是 net.coffee 判高危的主因之一。"""
        self.stub_net(PROXY, _ipapi("Denver", hosting=True), IPINFO_PROXY)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertIn("代理/VPN", detail)

    def test_single_source_proxy_against_multi_source_hosting_is_flagged(self):
        """单源代理特征 vs 多源机房证据 = 证据冲突,标出来但不拦启动。

        实测 AS14956 的三个出口,ipquery 三份响应的每个字段都一样
        (is_datacenter:true、risk_score:85、is_proxy:false、is_vpn:false),
        只有 144.172.65.26 被 ip-api 单独标了 proxy:true —— 于是同一台机器换个 IP
        就从「warn 可启动」变成「fail 拦启动」,分数还从 43 跳到 53。
        一个来源的一个布尔不该有这种决定权,但也不能当没看见。
        """
        self.stub_net(HOSTING, _ipapi("Ogden", proxy=True, hosting=True), IPINFO_HOSTING)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("代理特征(单源)", detail)
        # 类型必须落在机房上,不能被单源代理特征洗成「代理/VPN」。
        self.assertIn("机房", detail)
        self.assertNotIn("代理/VPN", detail)

    def test_two_sources_reporting_proxy_still_blocks(self):
        """两家都说有代理特征时没有讨论余地 —— 尤其 WARP 那种:ipquery 只报
        datacenter、ip-api 报 proxy:true,一旦放过去就会被当成普通机房放行。
        相互印证过的证据仍然直接拦。
        """
        both = _ipquery("Cloudflare", "Cloudflare, Inc.", city="Denver", risk_score=20,
                        is_proxy=True, is_datacenter=True)
        self.stub_net(both, _ipapi("Denver", proxy=True, hosting=True), IPINFO_PROXY)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertIn("代理/VPN", detail)
        self.assertNotIn("代理特征(单源)", detail)

    def test_ipquery_proxy_alone_is_enough(self):
        """ipquery 自己报代理特征就算硬证据:它是我们对齐的那家源,
        同一份响应里的 is_proxy/is_vpn 不该被别家的沉默抵消。
        """
        flagged = _ipquery("Cloudflare", "Cloudflare, Inc.", city="Denver",
                           risk_score=20, is_vpn=True)
        self.stub_net(flagged, _ipapi("Denver", hosting=True), IPINFO_PROXY)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertIn("代理/VPN", detail)

    def test_tor_is_always_fail_whatever_the_score(self):
        """Tor 出口没有讨论余地:分数落在 43~50(对齐 net.coffee),判定必须直接 fail。

        这里刻意不把分数压成个位数 —— 压到 0 会让「35 分的 Tor」和「35 分的转租机房」
        看起来同样糟糕,而前者是不可用、后者只是不推荐。
        """
        self.stub_net(TOR, _ipapi("Denver"), _ipinfo("AS0 Tor Exit"))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertIn("Tor", detail)
        self.assertIn(self.score(detail), range(43, 51), detail)

    def test_tor_is_not_noised_with_geo_ambiguity(self):
        """Tor 出口的「城市」是数据中心位置,三源必然不一致 —— 不许给它挂地理标记。

        实测两个随机 Tor 出口(204.8.96.141 / 178.218.144.18)都命中了「地理模糊」,
        但那个标记对用户毫无可操作性:Tor 出口本来就不在「他家附近」。给一个已经
        fail 的结论再叠一条无法处理的提示,只会让人以为要改的东西比实际更多。
        """
        self.stub_net(TOR, _ipapi("New York"), _ipinfo("AS0 Tor Exit", "Amsterdam"))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertNotIn("地理模糊", detail)
        self.assertNotIn("时区不符", detail)

    # ---- 扣分项:每条都要能被单独指认 ----

    def test_risk_and_abuse_are_not_double_counted(self):
        """risk_score 与滥用记录高度相关,取较大者,不能相加。

        实测 Tor 出口这两项天然同时高;相加等于同一个事实罚两次,分数线会被拉低一档,
        于是「51 分的机房」和「49 分的机房」得到相反结论。
        """
        self.stub_net(HOSTING_DIRTY, _ipapi("Ogden", hosting=True), IPINFO_HOSTING,
                      _sfs(60))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("滥用记录", detail)
        # 基线 55 − max(风险 12, 滥用 14) = 41;若相加会是 29。
        self.assertEqual(self.score(detail), 41, detail)

    def test_timezone_mismatch_is_flagged_but_not_charged(self):
        """三源城市一致、只有时区对不上:标出来,但不再二次扣分。

        「系统时区与出口不一致」由「时区」那一项独立判定,这里再扣 6 分是重复计费;
        而且 ip.net.coffee 的 Trust Score 不含地理维度,我们多扣的分数会让两边对不上。
        """
        self.write_env("Asia/Tokyo")
        self.stub_net(HOSTING, _ipapi("Ogden", hosting=True), IPINFO_HOSTING)
        state, detail, _ = self.run_detail()
        self.assertIn("时区不符", detail)
        # 基线 55 − 风险扣分 4 = 51(地理维度只标记,不进分数)
        self.assertEqual(self.score(detail), 51, detail)
        self.assertEqual(state, "warn", detail)

    def test_geo_ambiguity_is_not_blamed_on_the_user(self):
        """两个源报了不同城市时,不许拿其中一个的时区去要求用户对齐。

        实测 RouterHosting 144.172.103.106:ipquery/ipinfo 报犹他、ip-api 报内华达,
        跨了州。旧口径挑一个源算时区差,直接给用户扣了 8 分「时区不符」——
        用户什么都没做错,是数据源自己不一致。
        """
        self.write_env("Asia/Tokyo")
        self.stub_net(_ipquery("RouterHosting LLC", "RouterHosting LLC", city="Ogden"),
                      _ipapi("Reno", hosting=True),
                      _ipinfo("AS14956 RouterHosting LLC", "Ogden"))
        state, detail, _ = self.run_detail()
        self.assertIn("地理模糊", detail)
        self.assertNotIn("时区不符", detail)
        self.assertEqual(self.score(detail), 55, detail)  # 基线 55,地理维度不扣分

    def test_residential_is_never_geo_penalised(self):
        """家宽的注册地与接入地本来就会不同,那不是风险,也不该扣分。

        实测 net.coffee 对住宅一律 100;我们若在这条上扣分,数字就没法跟它比,
        而且会把「出差住酒店用家宽」这种正常状态报成问题。
        """
        self.write_env("Asia/Tokyo")
        self.stub_net(_ipquery("Comcast", "Comcast Cable Communications, LLC", city="Denver"),
                      _ipapi("Denver"), IPINFO_RESID)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        self.assertNotIn("时区不符", detail)

    # ---- PTR:出口自曝的身份,比任何第三方评分都硬 ----

    def test_rdns_tor_exit_overrides_clean_flags(self):
        """所有标志都干净、但 PTR 写着 tor-exit:以 PTR 为准。

        实测 DFRI 的出口就是这样 —— 第三方源把它标成住宅,反向解析却老实写着
        tor-exit-read-me。只看标志会把一个 Tor 出口洗成满分住宅。
        """
        self.set_ptr("tor-exit-read-me.dfri.se")
        self.stub_net(NEUTRAL, _ipapi(), _ipinfo("AS64500 Example Networks"))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertIn("Tor", detail)

    def test_rdns_hosting_hostname_reveals_hosting(self):
        """ASN 认不出来时,PTR 里的 static/cloud 仍能把它定成机房。"""
        self.set_ptr("vm-01.static.cloudzy.com")
        self.stub_net(NEUTRAL, _ipapi(), "")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("机房", detail)

    def test_rdns_residential_hint_rescues_unknown_asn(self):
        """反向解析里的 hsd/dsl/dynamic 是运营商家宽的典型命名,能补上被漏掉的类型。

        类型救回来了,但这一份样本的 ipquery 没报运营商名(等于少一家风险源),
        风险维度只验了一半 —— 所以分数封顶 85、判定只到 warn。类型对不等于验过了。
        """
        self.set_ptr("c-73-158-10-5.hsd1.ca.comcast.net")
        self.stub_net(NEUTRAL, _ipapi(), "", widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("住宅宽带", detail)
        self.assertEqual(self.score(detail), 85, detail)

    # ---- 「不知道」必须说不知道 ----

    def test_no_data_is_not_a_pass(self):
        """六个源全挂时必须说「未评级」并给 warn。

        这里是最容易退化成假绿的地方:取不到数据 -> 变量为空 -> 不扣分 -> 100 分 ok。
        那等于把「不知道」伪装成「很干净」。widget 现在也计一个源(privacy 块),
        所以「全挂」要连它一起 stub 掉。
        """
        self.stub_net("", "", "", "", widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级", detail)

    def test_unrecognised_address_is_not_full_marks(self):
        """数据源不认识这个地址时回的是空壳,不是「很干净」。

        ipquery 对 192.0.2.55 返回结构完整、所有标志 false、risk_score 为 0 的响应,
        和「住宅且毫无风险」长得一模一样;ip-api 则老实回 status:fail「reserved range」。
        只看 risk_score 会给这种地址 100 分 —— 这是比「取不到数据」更隐蔽的假绿。
        """
        shell = json.dumps({
            "ip": "192.0.2.55",
            "isp": {"asn": "AS0", "org": "", "isp": ""},
            "location": {"country": "", "country_code": "", "city": "", "timezone": ""},
            "risk": _risk(risk_score=0),
        })
        self.stub_net(shell, _ipapi(status="fail"), "", widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级", detail)
        self.assertNotIn("100/100", detail)

    def test_unknown_result_is_not_cached(self):
        """查不到就不写缓存 —— 否则一次网络抖动会把「未知」钉住一整天。

        widget 计源后,「全挂」要连它一起 stub 掉,否则它会把这次查询救活。
        """
        self.stub_net("", "", "", "", widget="")
        self.run_detail()
        cache = self.home / ".claude-switcher" / CACHE_NAME
        if cache.exists():
            self.assertNotIn("203.0.113.10", cache.read_text(encoding="utf-8"))

    def test_ipinfo_outage_falls_back_to_ipquery_org(self):
        """ipinfo 免费额度打满(429)时,不能把一个真实家宽报成「类型不明」。

        实测连续查询就会触发 429,共享出口更容易。那时 ipinfo 与 ip_org 同时为空,
        asn_org 只剩 ipquery 响应里那份运营商名可用。不接这层兜底,一个干净的
        Comcast 出口会拿到 70 分 warn 和「建议换住宅或原生 IP」—— 对用户是彻底的误导。
        """
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), "")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertIn("住宅宽带", detail)
        self.assertEqual(self.score(detail), 100, detail)

    # ---- 风险源全挂:降级判型,而不是一句「未评级」 ----

    def test_dig_timeout_banner_is_not_a_ptr_or_evidence(self):
        """dig 超时把「;; connection timed out;」写进 stdout,不能当 PTR 或存在证据。

        本机实测:出口刚切换时四源全部超时、dig 也超时,结果这一行诊断文本被
        head -1 取成 rdns,既让 known=1(零个有效数据源照样出分),又被当成运营商
        名拼进检查项 —— 用户界面上出现「评分 60/100 · 机房 · ;; connection timed
        out;」。诊断行必须以 ;; 开头丢掉:这时正确结论是「未评级」。
        """
        self.stub_net("", "", "", "", widget="")
        self.set_ptr(";; connection timed out; no servers could be reached")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级", detail)
        self.assertNotIn("connection timed out", detail)
        self.assertNotIn(";;", detail)
        self.assertNotIn("评分", detail)

    def test_degraded_score_is_labelled_as_an_estimate(self):
        """降级判型给出的分数只是类型基线,不能让人读成实测信誉分。"""
        self.stub_net("", "", IPINFO_RESID, widget="")
        _, detail, _ = self.run_detail()
        self.assertIn("风险源不可达", detail)
        self.assertIn("类型预估", detail)
        self.assertIn("未实测信誉", detail)
        self.assertEqual(self.score(detail), 70, detail)

    def test_risk_sources_down_still_types_from_operator(self):
        """ipquery、ip-api 与 widget 同时连不上时,靠 ipinfo 的运营商名照样把类型判出来。

        实测这几个源会同时回 000(ipinfo 却是通的)。这时直接报「未评级」等于把手里的
        信息扔掉 —— 我们明明知道出口属于 Comcast。但也不能报满分:代理与滥用两个维度
        一个都没验过,所以分数封顶 70、判定封顶 warn,并在同一行里说清原因。
        """
        self.stub_net("", "", IPINFO_RESID, widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("住宅宽带", detail)
        self.assertIn("风险源不可达", detail)
        self.assertIn("Comcast", detail)
        self.assertEqual(self.score(detail), 70, detail)
        self.assertNotIn("100/100", detail)
        self.assertNotIn("未评级", detail)

    def test_risk_sources_down_is_not_a_failure(self):
        """降级判型不能升级成 fail:那是拿我们自己的网络抖动去堵用户。

        IP 纯净度是可关闭的软信号,不是 Kill-Switch。数据源不可达属于「我们没查到」,
        不是「用户配置有问题」,把两者混成 fail 就是拿误报换安全感。

        这里只看 `check` 的输出里有没有纯净度的失败项 —— 退出码在这个夹具里被 WebRTC /
        保镖 / 规则置顶这些没 stub 的检查污染了,拿它做断言等于在测别的东西。
        「warn 不拦启动」由 test_risk_sources_down_still_types_from_operator 的 state 保证。
        """
        self.stub_net("", "", IPINFO_RESID, widget="")
        run = subprocess.run(["/bin/bash", str(SOURCE), "check"], text=True,
                             capture_output=True, env=self.env, timeout=180)
        self.assertNotIn("出口未过使用门槛", run.stdout, run.stdout + run.stderr)

    def test_risk_sources_down_falls_back_to_ptr(self):
        """连 ipinfo 也挂了时,PTR 是最后一根线索 —— 而且它常常直接写着出口类型。

        三家 HTTP 源全空、只剩 `c-...hsd1.ca.comcast.net` 这种反向解析:能解出来就证明
        地址存在,`hsd1` 又足以判成住宅宽带。这时仍然只给 warn,并把主机名当运营商名显示,
        让用户看得见我们到底依据了什么。
        """
        self.set_ptr("c-73-158-10-5.hsd1.ca.comcast.net")
        self.stub_net("", "", "", widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("住宅宽带", detail)
        self.assertIn("风险源不可达", detail)
        self.assertIn("hsd1", detail)
        self.assertEqual(self.score(detail), 70, detail)

    def test_single_risk_source_is_flagged(self):
        """只剩一家风险源时:类型照判,但分数封顶 85、判定最多 warn。

        实测 WARP 只有 ip-api 报 proxy:true,ipquery 只报 datacenter —— 缺了任何一家,
        代理特征就可能漏判。以前这里「只加说明、不改判定」,结果是 ipquery 一超时,
        一个没验过风险的出口照样报 100/ok —— 和两家源都验过的 100 长得一模一样。
        现在分数表达「现有证据支持到这里」:封顶 85,并且不给绿勾。
        widget 也计一个源,所以「只剩一家」要连它一起 stub 掉。
        """
        self.stub_net(RESIDENTIAL, _ipapi(status="fail"), "", widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertEqual(self.score(detail), 85, detail)
        self.assertIn("仅一家风险源可达", detail)

    def test_degraded_probe_keeps_last_verified_conclusion(self):
        """取证不全不覆盖已验证结论 —— 分数该反映出口,不反映我们这一分钟能不能上网。

        2026-12-07 现场:固定出口 66.17.65.38 的分数从 100 掉到 85
        「风险未验证·封顶」,三分钟后源恢复又跳回 100,用户什么都没改。
        现在同一出口只要**曾经**验出过 ok,本次取证不全就只用一句话标注,
        分数、类型、判定沿用上次实测;封顶 85 留给从来没验证过的出口。
        沿用时缓存行不许被改写 —— 已验证结论得保住自己的时间戳。
        """
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)

        cache = self.home / ".claude-switcher" / CACHE_NAME
        before = cache.read_text(encoding="utf-8")

        # ipquery 掉线、ip-api 失败,只剩 widget 一家 —— 类型还能判成住宅,
        # 但风险维度没验过,这正是「取证不全」的形态。
        self.stub_net("", _ipapi(status="fail"), "", widget=_widget())
        state2, detail2, _ = self.run_detail()
        self.assertEqual(state2, "ok", detail2)
        self.assertEqual(self.score(detail2), 100, detail2)
        self.assertIn("本次取证不全", detail2)
        self.assertIn("仅一家风险源可达", detail2)
        self.assertNotIn("封顶", detail2)
        self.assertEqual(cache.read_text(encoding="utf-8"), before,
                         "取证不全的结果不该覆盖已验证的缓存行")

    def test_degraded_probe_without_prior_evidence_still_caps(self):
        """没有任何已验证结论时,取证不全照旧封顶 85 —— 别把「没查过」当成「查过」。

        这条守的是上一条的边界:保留机制只认「同一出口、类型一致、上一条是 ok」,
        新出口或类型不明的出口仍然拿 85 与「仅提示」。
        """
        self.stub_net("", _ipapi(status="fail"), "", widget=_widget())
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertEqual(self.score(detail), 85, detail)
        self.assertNotIn("本次取证不全", detail)


    def test_full_outage_keeps_last_verified_conclusion(self):
        """四家源全挂、连 PTR 都解不出时,不能把已验证的 100 变成「未评级」。

        2026-12-07 现场:09:04 还是「100 · 本次取证不全(仅一家风险源可达)」,
        连着重问两轮之后 ipinfo 429 / ipapi 429 / ip-api 超时 / ipquery 超时 /
        PTR 空,09:06 变成「未取到该出口的信誉数据,本次未评级」—— 出口一个字没变,
        变的只是我们这一分钟能不能上网。

        根因是一条**早退**:`if [ -z "$known" ]` 在沿用逻辑之前就 return 了,
        上一次的修复只覆盖了「类型判得出、风险证据不足」那一支,漏了这一支。
        """
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        cache = self.home / ".claude-switcher" / CACHE_NAME
        before = cache.read_text(encoding="utf-8")

        # 六家全空 = 连「认识这个地址」的证据都没有,type 也判不出来。
        self.stub_net("", "", "", sfs="", widget="", scam="")
        state2, detail2, _ = self.run_detail()
        self.assertEqual(state2, "ok", detail2)
        self.assertEqual(self.score(detail2), 100, detail2)
        self.assertIn("本次取证不全", detail2)
        self.assertIn("风险源全部不可达", detail2)
        self.assertNotIn("未评级", detail2)
        self.assertEqual(cache.read_text(encoding="utf-8"), before,
                         "全挂的结果不该覆盖已验证的缓存行")

    def test_full_outage_without_prior_evidence_stays_unrated(self):
        """没有任何已验证结论时,全挂就老实说「未评级」—— 别拿别处的分数顶上。

        这条守上一条的边界:沿用必须有「同一出口、上一条是 ok」这两个前提。
        """
        self.stub_net("", "", "", sfs="", widget="", scam="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级", detail)
        self.assertNotIn("评分", detail)

    def test_repeated_recheck_backs_off_instead_of_hammering_sources(self):
        """上一轮已判定取不全时,60 秒内的再次强制重问不再发请求。

        固定出口只有一个 IP,ipinfo / ipapi / ip-api 的免费额度都按 IP 计:
        2026-12-07 09:04→09:09 连点几次「重新检查」,把「只有一家可达」打成
        「四家全挂」,分数从 100 掉到未评级 —— 我们拿自己的额度打了自己。
        退避只在上轮 src_n<2 时生效;上轮成功说明额度还够,不拦。
        """
        # 直接构造「上一轮只问到一家源」的现场,而不是真的连跑两轮:
        # 两轮之间 watch 可能插进来再跑一次检查,把记账改写成 src_n≥2,
        # 那样测的就不是退避了(第一版就这么假绿/假红过一次)。
        base = self.home / ".claude-switcher"
        probe_state = base / "purity-probe.state"
        probe_state.write_text("%d 1\n" % int(time.time()), encoding="utf-8")
        cache = base / CACHE_NAME
        cache.write_text(
            "203.0.113.10|%d|ok|100|residential|"
            "评分 100/100 · 住宅宽带 · Comcast Cable Communicat ·欺诈分0|US\n"
            % int(time.time()), encoding="utf-8")
        self.stub_net("", _ipapi("Denver"), "", widget="", scam="",
                      calls="calls.log")

        state, detail, _ = self.run_detail()
        self.assertIn("秒内重复检查", detail)
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        log = (self.root / "calls.log").read_text(encoding="utf-8") \
            if (self.root / "calls.log").exists() else ""
        # 只断言「纯净度那四个源」没被打:同一次 checkdetail 里 ASN 属性检查也会问
        # ipinfo / ip-api(字段串不同),那是另一件事,不该算在退避头上。
        self.assertNotIn("proxy,hosting,mobile", log,
                         "退避期内不该再跑纯净度的四源探测")

    def test_missing_risk_score_is_capped_not_skipped(self):
        """两源都在,但 ipquery 没给 risk_score:封顶 85,不能当「0 风险」白拿满分。

        缺数据的形态是最阴的一种:字段为空 → 罚分算 0 → 100 分 ok,
        和「验过且干净」的 100 完全一样。现在 85 + 「风险未验证」,封顶和文案都诚实,
        缓存时长则和完整结论一致(都是 24h,不单独开短过期)。
        """
        no_risk = ('{"ip":"203.0.113.10","isp":{"asn":"AS7922",'
                   '"org":"Comcast Cable Communications, LLC",'
                   '"isp":"Comcast Cable Communications, LLC"},'
                   '"location":{"country_code":"US","city":"Denver",'
                   '"timezone":"America/Denver"},"risk":{"is_vpn":false}}')
        self.stub_net(no_risk, _ipapi("Denver"), IPINFO_RESID)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertEqual(self.score(detail), 85, detail)
        self.assertIn("风险未验证", detail)

    def test_risk_threshold_does_not_flip_the_type(self):
        """risk_score 从 10 变 11,不许把「住宅宽带」变成「类型不明」。

        信誉维度曾经写在类型判定的条件里(risk≤10 且无滥用),于是 1 分的抖动
        同时改了类型标签、分数(67→63)和动作建议(多一句「建议换住宅」)。
        类型回答「这是什么线路」,不该被「这条线脏不脏」改口。
        """
        for risk in (10, 11):
            with self.subTest(risk=risk):
                self.drop_cache()
                self.stub_net(_ipquery("Example ISP LLC", "Example ISP LLC",
                                       city="Ashburn", risk_score=risk),
                              _ipapi("Ashburn"), "")
                state, detail, _ = self.run_detail()
                # 正面证据的住宅基线 100,risk 10/11 各只扣 2 分 → 98,过 ok 线。
                # 旧口径 68 分 warn 是「隐式住宅」时代的数字;类型不该翻的断言不变。
                self.assertEqual(state, "ok", detail)
                self.assertIn("住宅宽带", detail)
                self.assertNotIn("类型不明", detail)
                self.assertNotIn("建议换住宅", detail)
                self.assertEqual(self.score(detail), 98, detail)

    def test_risk_penalty_is_continuous(self):
        """风险扣分是连续函数:每 +5 分风险正好 -1 分信誉,没有档口跳变。"""
        scores = {}
        for risk in (0, 5, 10, 25, 50):
            self.drop_cache()
            self.stub_net(_ipquery("Example ISP LLC", "Example ISP LLC",
                                   city="Ashburn", risk_score=risk),
                          _ipapi("Ashburn"), "")
            _, detail, _ = self.run_detail()
            scores[risk] = self.score(detail)
        # 基线 100:widget 的 asn.type=isp 是正面住宅证据,干净出口不再封顶 70;
        # 扣分 (risk*12+30)/60,50 分风险扣 10。
        self.assertEqual(scores, {0: 100, 5: 99, 10: 98, 25: 95, 50: 90}, scores)

    # ---- 与门禁、缓存的一致性 ----

    def test_checkdetail_always_reasks_even_with_a_fresh_cache(self):
        """给人看的检查必须是新结论:缓存再新鲜也要重问。

        这条是「结果只讲现在对不对」的硬约束。反过来也成立 —— 一旦允许
        checkdetail 吃缓存,用户点「重新检查」拿到的就可能是几小时前的数字,
        而他没有任何办法知道。省下的那 4 个请求,不值得换这个不确定性。
        """
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID, calls="calls.log")
        self.run_detail()
        log = self.root / "calls.log"
        first = log.read_text(encoding="utf-8").count("api.ipquery.io")
        self.assertGreaterEqual(first, 1)
        # 缓存此刻是刚写好的、24h 有效 —— 但 checkdetail 仍然必须重问。
        self.run_detail()
        total = log.read_text(encoding="utf-8").count("api.ipquery.io")
        self.assertEqual(total, first * 2,
                         "checkdetail 命中了缓存,返回的是旧结论")

    def test_background_check_reads_cache_instead_of_reasking(self):
        """后台 check 读缓存 —— 它每 60 秒跑一次,重问源就是污染的唯一来源。

        巡检要回答的是「出口此刻还过不过门槛」,不是「这条出口的信誉有没有变」。
        同一 IP 的信誉一天内不会剧变,为它每分钟敲四家源,既是浪费,也是把
        我们自己的 IP 反复送给第三方。

        这个用例自带证伪:如果 check 根本没走到纯净度那一项,「0 次请求」只是
        假阴性 —— 所以清掉缓存再跑一次,必须真的发出请求,否则视为用例不成立。
        """
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID, calls="calls.log")
        log = self.root / "calls.log"
        self.run_detail()
        log.write_text("", encoding="utf-8")

        subprocess.run(["/bin/bash", str(SOURCE), "check"], text=True,
                       capture_output=True, env=self.env, timeout=180)
        self.assertEqual(log.read_text(encoding="utf-8").count("api.ipquery.io"), 0,
                         "后台 check 又去打了一次纯净度源")

        # 证伪对照:没有缓存时 check 必须问源,否则上一条的 0 是假阴性。
        self.drop_cache()
        log.write_text("", encoding="utf-8")
        subprocess.run(["/bin/bash", str(SOURCE), "check"], text=True,
                       capture_output=True, env=self.env, timeout=180)
        self.assertGreater(log.read_text(encoding="utf-8").count("api.ipquery.io"), 0,
                           "对照失败:check 没走到纯净度项,本用例不成立")

    def test_cache_keeps_country_code_for_node_hard_gate(self):
        """国家代码要落进缓存,离线给候选节点排名时才有硬门槛可依。

        它不能靠额外一次网络请求换来 —— ip-api 本来就在查,只是多要一个字段。
        """
        self.stub_net(RESIDENTIAL, _ipapi("Denver", countryCode="US"), IPINFO_RESID)
        self.run_detail()
        cache = self.home / ".claude-switcher" / CACHE_NAME
        self.assertTrue(cache.exists(), "没写 v4 缓存")
        fields = cache.read_text(encoding="utf-8").strip().split("|")
        self.assertEqual(len(fields), 7, "v4 应是 7 列,实际 %d: %s" % (len(fields), fields))
        self.assertEqual(fields[6], "US")

    def test_unknown_result_writes_empty_score_row(self):
        """类型不明的结论落缓存时分数列为空,detail 带「未评级」前缀。

        结论一律 24h 缓存的口径对「未评级」同样适用 —— 它是正常结论,不是错误。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER, widget="")
        self.run_detail()
        cache = self.home / ".claude-switcher" / CACHE_NAME
        self.assertTrue(cache.exists(), "未评级结论也要落缓存(结论一律 24h)")
        fields = cache.read_text(encoding="utf-8").strip().split("|")
        self.assertEqual(len(fields), 7, fields)
        self.assertEqual(fields[3], "", "类型不明的分数列应为空: %s" % fields[3])
        self.assertIn("未评级(类型证据缺失)", fields[5])

    def test_unknown_cached_result_is_read_back_not_reasked(self):
        """空分数的缓存行(类型不明·未评级)必须被读回,不能当脏数据重新打源。

        分数列出现合法空值是 v10 的新形态:读缓存的校验只应拒绝「非空且非数字」
        的损坏行,空分数本身就是结论。校验若写错,巡检会对同一个出口每分钟重问
        一遍源 —— 这正是 v8 之前那个 1152 请求/天事故的形态。
        """
        import time
        epoch = int(time.time())
        row = ("203.0.113.10|%d|warn||unknown|"
               "未评级(类型证据缺失) · 类型不明 · GTT Communications Inc. ·欺诈分0|US" % epoch)
        (self.home / ".claude-switcher" / CACHE_NAME).write_text(row + "\n", encoding="utf-8")
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID, calls="calls.log")
        log = self.root / "calls.log"
        log.write_text("", encoding="utf-8")
        subprocess.run(["/bin/bash", str(SOURCE), "check"], text=True,
                       capture_output=True, env=self.env, timeout=180)
        self.assertEqual(log.read_text(encoding="utf-8").count("api.ipquery.io"), 0,
                         "空分数缓存行被当成脏数据丢弃,巡检又去打源了")

    def test_provisional_result_is_cached_like_any_other(self):
        """证据不全的结果也按 24h 缓存 —— 它不该有自己的过期时间。

        这里原来断言「只留几分钟」,理由是「一次网络抖动不能把不确定钉一整天」。
        那个担心本身没错,但解法错了:给这类结果单独设一个短过期,等于把
        「这次没查全」变成「每 N 分钟必须再问一次」的定时任务,而问的那一方
        是每分钟都在跑 check 的巡检 —— 实测那条路径一天能打出 1152 个请求。

        现在的分工是:证据不齐只影响**文案与封顶**,不影响缓存时长;要新结论,
        由 checkdetail 显式传 force 去要。所以这里断言的就是 24h。
        """
        self.stub_net("", "", IPINFO_RESID, widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("风险源不可达", detail)
        cache = self.home / ".claude-switcher" / CACHE_NAME
        line = cache.read_text(encoding="utf-8").strip()
        fields = line.split("|")
        self.assertEqual(len(fields), 7, fields)
        import time
        remaining = 86400 - (int(time.time()) - int(fields[1]))
        self.assertGreater(remaining, 80000,
                           "降级结果被提前作废了,实际只剩 %d 秒" % remaining)

        # 负例:证据齐全的结果同样是 24h —— 两类结果在缓存时长上没有区别,
        # 区别只在文案与封顶。谁要是又给降级结果开了个短过期,上面那条会红。
        cache.unlink()
        # 这里测的是缓存时长,不是退避。上一轮留下的探测记账必须清掉 ——
        # 否则 60 秒内的第二次强制重问会按设计直接沿用、连缓存都不落,
        # 断言就看着像「缓存坏了」。
        (self.home / ".claude-switcher" / "purity-probe.state").unlink(missing_ok=True)
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        self.run_detail()
        fresh = (self.home / ".claude-switcher" / CACHE_NAME).read_text(encoding="utf-8")
        rows = [r for r in fresh.strip().splitlines() if r.startswith("203.0.113.10|")]
        self.assertEqual(len(rows), 1, "同一个 IP 不该留下两条缓存")
        remaining = 86400 - (int(time.time()) - int(rows[0].split("|")[1]))
        self.assertGreater(remaining, 80000, "证据齐全时仍应缓存接近 24h,实际 %d" % remaining)

    def test_check_and_checkdetail_agree(self):
        """门禁与明细不能各说各话:代理出口在 check 里也必须判不通过。"""
        self.stub_net(PROXY, _ipapi("Denver", proxy=True, hosting=True), IPINFO_PROXY)
        run = subprocess.run(["/bin/bash", str(SOURCE), "check"], text=True,
                             capture_output=True, env=self.env, timeout=180)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("出口未过使用门槛", run.stdout)

    def test_high_score_fail_explains_the_hard_gate(self):
        """68 分却红叉不是算错:分数是信誉分,判定是能否开 Claude 的硬门槛。

        用户原话:「我们这个纯净度为什么我看你68分会提示风险过高」。
        代理/VPN 基线 75 分,扣完风险分仍有 60~70 分,但代理特征直接判 fail。
        以前一律写「风险过高(Tor/代理特征)」,分数与结论并排看着自相矛盾;
        现在必须写清命中的门槛,并说明分数与判定是两把尺子。
        """
        self.stub_net(PROXY, _ipapi("Denver", proxy=True, hosting=True), IPINFO_PROXY)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertGreaterEqual(self.score(detail), 50, detail)
        self.assertIn("硬门槛:代理/VPN 特征", detail)
        self.assertIn("分数与判定分开", detail)
        self.assertNotIn("风险过高", detail)
        self.assertNotIn("纯净度低", detail)

    def test_tor_and_low_score_fail_name_their_own_gate(self):
        """非代理的 fail 不能被错标成「Tor/代理特征」。"""
        self.stub_net(TOR, _ipapi("Denver"), _ipinfo("AS0 Tor Exit"))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "fail", detail)
        self.assertIn("硬门槛:Tor 出口", detail)
        self.assertNotIn("代理/VPN 特征(信誉", detail)

    def test_warn_and_ok_never_gain_a_hard_gate_note(self):
        """只给 fail 加解释;warn / ok 不能凭空多出「硬门槛」。"""
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertNotIn("硬门槛:", detail)
        # 两次跑的是同一个夹具 IP,不删缓存第二次会直接读到住宅那条结果。
        (self.home / ".claude-switcher/purity-cache.v8").unlink(missing_ok=True)
        self.stub_net(HOSTING, _ipapi("Ogden", hosting=True), IPINFO_HOSTING)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertNotIn("硬门槛:", detail)


    def test_clean_carrier_with_widget_isp_evidence_is_full_marks(self):
        """widget 说 asn.type=isp 的干净骨干出口就是 100 分,不再封顶 70。

        用户 11-06 说「其他地方检查都是住宅 ip,我们却提示是机房」、11-19 说
        「骨干网地址拿 100 分不对」—— 两句都对,但解法不是扣帽子:旧口径先用
        「名字没收录」把 GTT 判成住宅/机房摇摆,再用「无正面住宅证据」封顶 70,
        同一个出口被一套猜测摆布两次。2026-11-21 实测 ipinfo widget 对
        66.17.65.38(AS3257 GTT)明确给 asn.type=isp、Scamalytics 欺诈分 0、
        ip.net.coffee 给 98 —— 正面证据成立,就该与业界同口径给满分。
        「100 分不对」的担忧由「正面证据」这一关把守,不再由封顶把守。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        self.assertIn("住宅宽带", detail)
        self.assertNotIn("机房", detail)
        self.assertNotIn("无正面住宅证据", detail)
        # 判成住宅却劝人「换住宅」是自相矛盾的。
        self.assertNotIn("建议换住宅", detail)

    def test_no_positive_evidence_is_unknown_not_residential(self):
        """widget 挂、白名单不中、PTR 也没有:老实报「类型不明」,且不给数字分数。

        正面证据三选一(asn.type=isp / company.type=isp / 白名单 / PTR 家宽特征)
        一个都没有时,旧口径靠「两家源没查到异常」默认给住宅 —— GTT 就是这么
        先拿到「住宅宽带」再被「无正面住宅证据」打回 70 的。中间一版改报
        「类型不明 70/warn」,但那个 70 是自造基线,不是量出来的分 —— 用户拿它
        对比 ip.net.coffee 只会更糊涂。用户 2026-11-21 定案:「放一个猜的分数
        不如不放」。现在报「未评级(类型证据缺失)」+warn,判定行为不变
        (unknown 基线 70 减最大惩罚本来就永远过不了 50 分硬门槛)。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER, widget="")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级(类型证据缺失)", detail)
        self.assertNotIn("评分 ", detail)
        self.assertIn("类型不明", detail)
        self.assertNotIn("住宅宽带", detail)
        self.assertNotIn("机房", detail)

    # ---- 住宅拨号线路:类型库与机房标志打架时怎么判 ----

    def test_relay_line_when_company_says_hosting_asn_says_isp(self):
        """ipinfo 自己在两个维度上打架:asn.type=isp 而 company.type=hosting。

        sinspired/checkip(`pkg/ipinfo/isp.go:134`)把这个组合单独判成「住宅拨号」,
        注释写明 hosting 只是笼统兜底信号、不该抢在类型库之前命中。机场的住宅 IP 池
        基本都长这个形状;我们原来把 dc 排在住宅之前,一律报「机房 · 建议换住宅」。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER,
                      widget=_widget(asn_type="isp", company_type="hosting"))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("住宅拨号线路", detail)
        self.assertEqual(self.score(detail), 75, detail)
        self.assertNotIn("机房", detail)
        # 它本来就是运营商线路,劝人「换住宅」是废话。
        self.assertNotIn("建议换住宅", detail)

    def test_relay_line_when_datacenter_flag_conflicts_with_type_db(self):
        """类型库说 isp、ipquery 却标 datacenter:判住宅拨号,并把冲突写在脸上。

        单独一个「通用 datacenter 布尔」不足以把运营商线路钉成机房 —— 它比 PTR 自曝
        和 ipinfo 隐私库都笼统。但改判必须留痕,不能悄悄翻面,否则用户只看到同一个
        出口昨天说机房今天说住宅。
        """
        self.write_env("America/New_York")
        conflicting = _ipquery("GTT Communications Inc.", "GTT Communications Inc.",
                               city="Ashburn", timezone="America/New_York",
                               is_datacenter=True)
        self.stub_net(conflicting, _ipapi("Ashburn", countryCode="US",
                                          timezone="America/New_York"),
                      IPINFO_CARRIER)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("住宅拨号线路", detail)
        self.assertIn("与类型库冲突", detail)
        self.assertEqual(self.score(detail), 75, detail)

    def test_ptr_self_report_beats_type_db(self):
        """PTR 自曝 cloud/vps 时,即使类型库说 isp,仍然判机房。

        「机房降到最后兜底」不等于「机房不判」:PTR 是出口自己写下的身份,是逐 IP 的
        实测,比通用布尔和类型库都硬。这一条是防止上面那条放宽过头的负例。
        """
        self.write_env("America/New_York")
        self.set_ptr("vps123.cloud.example.net")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("机房", detail)
        self.assertNotIn("住宅拨号", detail)

    def test_privacy_library_hosting_beats_type_db(self):
        """widget 隐私库直接说 hosting 时仍判机房 —— 它是逐 IP 判断,不是通用布尔。"""
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER,
                      widget=_widget(asn_type="isp", company_type="isp", hosting=True))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("机房", detail)
        self.assertNotIn("住宅拨号", detail)

    def test_type_evidence_survives_ipinfo_rate_limit(self):
        """ipinfo 限流时,刚刚查到过的类型证据不能跟着一起丢。

        2026-11-21 实测事故:org-cache 里 GTT 的记录刚过 24h 不到 10 分钟,回源吃
        429,运营商名与类型证据同时消失,界面从 16 项通过掉到 13 项 —— 而 ipquery
        与 ip-api 明明都通着。asn.type=isp 是 ASN 的固有分类,不该因为下一次没问到
        就作废,所以按 IP 落盘 24h(与 org-cache 同构)。
        """
        self.write_env("America/New_York")
        # 第一轮:widget 正常答话,ipinfo 说 GTT 是 isp → 住宅 100,证据落盘。
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        tcache = self.home / ".claude-switcher" / "type-cache"
        self.assertTrue(tcache.exists(), "类型证据没有落盘")
        self.assertIn("isp", tcache.read_text(encoding="utf-8"))

        # 第二轮:两个 ipinfo 端点一起 429。类型证据应当从盘里读回来,
        # 结论不该翻面(这正是「越改越坏」手感的来源:同一个出口一天里忽好忽坏)。
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      RATE_LIMITED, widget="Too Many Requests")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", "限流把已查到的类型证据一起丢了: %s" % detail)
        self.assertEqual(self.score(detail), 100, detail)
        self.assertIn("住宅宽带", detail)

    def test_rate_limited_type_source_is_named_not_blamed(self):
        """限流时只能说「我们没问到」,不能说「这个 IP 不行」。

        旧文案在同样是空分数的情况下写「建议换住宅或原生 IP」—— 对一个三家源都说
        干净的 GTT 出口,这是拿自己的取数失败去指控用户的节点。用户在 2026-11-21
        看到的正是这一句,而它没有任何证据支撑。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      RATE_LIMITED, widget="Too Many Requests")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级(ipinfo 限流)", detail)
        self.assertIn("类型源限流", detail)
        self.assertNotIn("类型证据缺失", detail)
        self.assertNotIn("建议换住宅", detail)
        self.assertIn("点重新检查可重算", detail)
        self.assertNotIn("评分 ", detail)

    def test_widget_alone_rate_limited_is_named_not_blamed(self):
        """只有 widget 429、/json 正常时,也必须如实说「限流」,不能怪用户的出口。

        2026-12-06 本机现场:ipinfo /json 正常答话、widget 回纯文本
        "Too Many Requests",界面却是「未评级(类型证据缺失) · … · 建议换住宅或
        原生 IP」。根因是 widget 响应在识别 429 之前已被 `tr -d '\\n \\t'` 压平成
        "TooManyRequests",v11 写死的 'too many requests' 永远匹配不到 —— 只有
        /json 的 429 会置 type_src_down(上面那条用例同时让 /json 429,正好把
        这个分支盖住了)。这条专钉「widget 单点限流」这一条路径。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER, widget="Too Many Requests")
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("未评级(ipinfo 限流)", detail)
        self.assertIn("类型源限流", detail)
        self.assertNotIn("类型证据缺失", detail)
        self.assertNotIn("建议换住宅", detail)
        self.assertIn("点重新检查可重算", detail)

    def test_scam_score_carries_asn_basis_when_page_says_so(self):
        """scamalytics 拿不到本 IP 流量时给的是运营商整体分,展示必须带口径。

        2026-12-06 实测:66.17.65.38 与同 /24 的 .39 / .1 三个地址同为 17 分,
        页面原话是 "We have no visibility into the web traffic directly from …,
        therefore apply a risk score of 17/100 based on the overall risk from GTT"。
        固定出口的用户什么都没改,却看到分数从 0 变 17 —— 不标「运营商整体」,
        用户只会以为我们的程序坏了,而不是上游对 GTT 的整体评分漂移了。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER, scam=_scam(17, "low", asn_basis=True))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertIn("欺诈分17(运营商整体·低风险)", detail)

    def test_scam_score_without_asn_basis_stays_per_ip(self):
        """页面没说「对本 IP 无可见流量」时,分数就是逐 IP 口径,不能乱加标注。

        标注只在页面自己声明「没有本 IP 采样」时出现;有逐 IP 流量时把 ASN 口径
        硬贴上去,同样是不诚实的。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      IPINFO_CARRIER, scam=_scam(17, "low"))
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertIn("欺诈分17", detail)
        self.assertNotIn("运营商整体", detail)

    def test_rate_limit_flag_only_when_it_changed_the_verdict(self):
        """ipinfo 的 /json 挂了但 widget 通:/json 的 429 与结论无关,不该挂「类型源限流」。

        实测现场(2026-11-21 06:56 缓存原样):`评分 100/100 · 住宅宽带 · GTT …·类型源限流`
        —— 一条满分结论后面缀着「限流」,用户只会问「到底限没限」。标记的用途是解释
        「为什么未评级」,不是记录每一次 429。两个端点各自独立限流,证据拿到了就说明
        这次限流没有影响判型。
        """
        self.write_env("America/New_York")
        # widget 缺省 = 正常答话;只有 /json 回 429。
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      RATE_LIMITED)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        self.assertIn("住宅宽带", detail)
        self.assertNotIn("类型源限流", detail)
        self.assertNotIn("限流", detail)

    def test_operator_name_falls_back_when_ipinfo_is_rate_limited(self):
        """ipinfo 429 时运营商名仍然取得到:ipquery / ip-api 的响应里本来就带着它。

        ASN 属性那一项直接调 ip_org,而 ip_org 以前只问 ipinfo —— 429 就报「未获取」,
        一整轮检查平白少一项通过(2026-11-21 实测 13/16 里少的那一项)。这里从
        checkdetail 的整段输出看 ASN 属性,确保兜底真的接进了那条路径。
        """
        self.write_env("America/New_York")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      RATE_LIMITED, widget="Too Many Requests")
        _, _, run = self.run_detail()
        asn = [l for l in run.stdout.splitlines() if l.startswith("ASN属性=")]
        self.assertEqual(len(asn), 1, run.stdout)
        self.assertIn("ASN属性=ok:", asn[0])
        self.assertIn("GTT", asn[0])

    def test_type_cache_writes_placeholder_for_empty_company_type(self):
        """type-cache 里空字段必须落成占位符,否则这一行读回来就是坏的。

        实测:widget 只给了 asn.type=isp、没有 company 块时,写盘是
        `ip<TAB>isp<TAB><TAB>ts`。tab 属于 IFS 空白,`read` 会把连续的 IFS 空白
        当成**一个**分隔符 —— 读回来是 ip / isp / ts 三段,时间戳落进 company 位、
        tts 为空,整行按无效记录跳过。也就是说 asn.type=isp 这条最硬的正面证据
        写了等于没写(限流期间正好靠它兜底)。
        """
        self.write_env("America/New_York")
        # widget 正常答话但只有 asn.type,没有 company.type。
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                           timezone="America/New_York"),
                      RATE_LIMITED, widget=_widget(asn_type="isp", company_type=None))
        self.run_detail()
        cache = self.home / ".claude-switcher" / "type-cache"
        self.assertTrue(cache.exists(), "没写 type-cache")
        row = cache.read_text(encoding="utf-8").strip()
        self.assertEqual(row.split("\t")[1:3], ["isp", "-"], row)

    def test_ipapi_timeout_is_retried_once(self):
        """ip-api 一次超时不该被记成「仅一家风险源可达」。

        实测现场(2026-11-21):同一个 `checkdetail` 连跑三次,两次纯净度只有 85 分
        并标「仅一家风险源可达」;插桩抓到 ip-api 回 `curl: (28) Operation timed out
        after 4004 milliseconds`,而同一时刻单发只要 0.12 秒。ipinfo 两个端点在这条
        出口上长期 429(见 RATE_LIMITED),所以 src_n 的理论上限就是 2 —— ipquery
        + ip-api,一家抖一下就掉到 1。那是我们的取数失败被写成了对用户线路的怀疑。
        夹具按现场搭:ipinfo 两个端点都 429、把类型证据放进缓存、ip-api 首次超时。
        """
        self.write_env("America/New_York")
        (self.home / ".claude-switcher" / "type-cache").write_text(
            "203.0.113.10\tisp\t-\t%d\n" % int(time.time()), encoding="utf-8")
        self.stub_net(CARRIER_CLEAN, _ipapi("Ashburn", countryCode="US",
                                            timezone="America/New_York"),
                      RATE_LIMITED, widget="Too Many Requests",
                      ipapi_flaky_once=True)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "ok", detail)
        self.assertEqual(self.score(detail), 100, detail)
        self.assertNotIn("仅一家风险源可达", detail)

    def test_persistent_single_source_still_says_only_one(self):
        """重试后仍然只有一家,必须照旧挂标记 —— 别让重试把真实缺口盖掉。

        上一条的护栏:如果重试写成「不管成不成都当两源答话」,这条会红。
        """
        self.write_env("America/New_York")
        (self.home / ".claude-switcher" / "type-cache").write_text(
            "203.0.113.10\tisp\t-\t%d\n" % int(time.time()), encoding="utf-8")
        self.stub_net(CARRIER_CLEAN, "", RATE_LIMITED, widget="Too Many Requests")
        state, detail, _ = self.run_detail()
        self.assertIn("仅一家风险源可达", detail)
        self.assertNotEqual(state, "ok", detail)

    def test_single_risk_source_never_labels_hosting(self):
        """只剩一家风险源时,未收录的运营商名不能变成「机房」。

        ipquery 6 秒超时很常见(免费接口)。那时 src_n=1,旧逻辑会跳过「名字与
        证据相反」的豁免,把任何不在白名单里的运营商直接判成机房 —— 白名单只覆盖
        11 个国家的几十家运营商,等于让大部分地区的家宽用户都看到「疑似机房」。
        """
        self.write_env("America/New_York")
        self.stub_net("", _ipapi("Ashburn", countryCode="US",
                                 timezone="America/New_York"),
                      IPINFO_CARRIER)
        state, detail, _ = self.run_detail()
        self.assertNotIn("机房", detail)
        self.assertEqual(state, "warn", detail)

    def test_static_ptr_alone_is_not_hosting(self):
        """PTR 里只有 static 不算机房:家宽开静态 IP 的写法就是这样。

        真正的机房主机名几乎都同时带 cloud/vps/server/dedicated(见
        test_rdns_hosting_hostname_reveals_hosting 的 cloudzy 样本)。
        """
        self.set_ptr("static-1-2-3-4.example.net")
        self.stub_net(NEUTRAL, _ipapi(), "")
        _, detail, _ = self.run_detail()
        self.assertNotIn("机房", detail)

    def test_explicit_datacenter_flag_still_wins_over_clean_org(self):
        """有明确的 is_datacenter:true 时仍要判机房 —— 别把门禁一起放松。"""
        flagged = _ipquery("GTT Communications Inc.", "GTT Communications Inc.",
                           city="Ashburn", timezone="America/New_York",
                           is_datacenter=True)
        self.write_env("America/New_York")
        self.stub_net(flagged, _ipapi("Ashburn", countryCode="US",
                                     timezone="America/New_York"),
                      IPINFO_CARRIER)
        state, detail, _ = self.run_detail()
        self.assertEqual(state, "warn", detail)
        self.assertIn("机房", detail)

    def test_stale_cache_lock_is_reclaimed(self):
        """断电/被 kill 留下的空锁目录不能让此后所有评分都写不进缓存。

        本机 11-04 06:34 留下 .purity-cache.lock 后,连续 23 小时缓存零写入,
        每次检查都重新打四个网络请求,分数随网络抖动飘 —— 这是「评分不对」的
        第二个独立来源。
        """
        base = self.home / ".claude-switcher"
        lock = base / ".purity-cache.lock"
        lock.mkdir()
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        self.run_detail()
        cache = base / CACHE_NAME
        self.assertTrue(cache.exists(), "陈旧锁之后仍应写入缓存")
        self.assertIn("203.0.113.10|", cache.read_text(encoding="utf-8"))
        self.assertFalse(lock.exists(), "陈旧锁应被回收")

    def test_live_cache_lock_never_drops_the_result(self):
        """别人正持锁时也不能静默丢掉本次评分:缓存可以少一行,不能一行不写。"""
        import time
        base = self.home / ".claude-switcher"
        lock = base / ".purity-cache.lock"
        lock.mkdir()
        (lock / "owner").write_text(str(int(time.time())), encoding="utf-8")
        self.stub_net(RESIDENTIAL, _ipapi("Denver"), IPINFO_RESID)
        self.run_detail()
        cache = base / CACHE_NAME
        self.assertTrue(cache.exists(), "抢不到锁也要落盘,不能丢掉结果")
        self.assertIn("203.0.113.10|", cache.read_text(encoding="utf-8"))
        self.assertTrue(lock.exists(), "活锁不该被别人抢走")


if __name__ == "__main__":
    unittest.main()
