#!/usr/bin/env python3
"""
检查订阅靠不靠谱（由 setup-check.py --audit 调用，不单独运行）

机场的节点名可能和实际出口对不上：名字写日本、实际在阿根廷；名字写“家宽”、实际是机房。
这里临时另开一个自己的 Clash 内核（只监听本机、不开 TUN、不碰你正在用的 Clash），
让每个节点各访问一次 Cloudflare 和 ip-api，对比“名字”和“实测”。

安全：
  · 测试请求绝不直连：规则只有 MATCH,REJECT；订阅里没有节点就直接退出；切换节点没确认成功就不发请求
  · 不访问 claude.ai、anthropic.com 或任何 Claude/Anthropic 的地址（否则 Anthropic 会看到你同时从几十个国家出现）
  · 无论正常结束、出错、Ctrl-C 还是窗口被关，都会停掉自己启动的内核、删掉临时目录（里面有节点密码）

判断规则 judge() 不碰网络，可以离线测试；阈值都在下面的常量里。
"""
import atexit, collections, glob, json, os, re, secrets, shutil, signal, socket, subprocess, sys, tempfile, threading, time
import urllib.parse, urllib.request

# ---------- 名字里的“家宽”写法（setup-check.py 的实测提示、切换节点也用这个）----------
RESIDENT_WORDS = ["家宽", "住宅", "Residential", "ISP", "Home"]   # 名字这样写，就是在说“家庭 IP”
NATIVE_WORDS = ["原生"]                                          # “原生”严格说不等于家宽：只算机房，不算假家宽

def resident_kind(name):
    """'res' = 名字写着家宽/住宅；'native' = 只写了“原生”；None = 都没写"""
    if any(w in name for w in RESIDENT_WORDS): return "res"
    if any(w in name for w in NATIVE_WORDS): return "native"
    return None

# ---------- 判断阈值 ----------
MIN_OK = 5                    # 测通的节点少于这个数，不下结论
MIN_OK_RATIO = 0.5            # 测通的不到一半，不下结论
BAD_MISMATCH_N = 3            # 国家不符 ≥ 3 个……
BAD_MISMATCH_RATIO = 0.10     # ……且占可比对节点的 ≥ 10%：不建议用
BAD_FAKE_RES_N = 2            # 标家宽的节点里机房 ≥ 2 个……
BAD_FAKE_RES_RATIO = 0.5      # ……且占标家宽节点的一半以上：不建议用
WARN_HOSTING_RATIO = 0.8      # 机房 IP 占 ≥ 80%：要留意（不等于造假）
NODE_RISK_WARN = 34           # 单个节点：proxycheck 风险分 ≥ 这个数，提醒

# ---------- 打分阈值（满分 100）----------
SCORE_MAX = {"country": 40, "fake": 25, "alive": 20, "hosting": 15}
SCORE_MISMATCH_FULL = 0.10    # 国家不符占可比对节点的这个比例，这一项就是 0 分
SCORE_FAKE_FACTOR = 2         # 假家宽比例 × 这个数 = 扣分比例（占一半就是 0 分）
SCORE_ALIVE_FULL = 0.95       # 测通比例 ≥ 这个数，这一项满分
SCORE_ALIVE_ZERO = 0.50       # 测通比例 ≤ 这个数，这一项 0 分
SCORE_CAP_BAD = 59            # 结论是 bad 时的最高分
SCORE_CAP_HOSTING = 74        # 机房比例达到 WARN_HOSTING_RATIO 时的最高分
SCORE_GRADES = [(90, "靠谱"), (75, "基本靠谱"), (60, "一般"), (0, "不建议用")]

# ---------- 测试参数 ----------
LANES = 8                     # 并行路数
TIMEOUT = 10                  # 每个请求的超时（秒）
CF_URL = "https://www.cloudflare.com/cdn-cgi/trace"
IPAPI_URL = "http://ip-api.com/json/?fields=status,countryCode,isp,as,mobile,proxy,hosting,query"
BLOCKED_HOSTS = ("claude", "anthropic")   # 绝不访问
# 不是真节点的提示项（剩余流量、到期、官网、套餐、群、重置……）
INFO_NODE = re.compile(r"剩余|流量|到期|过期|有效期|官网|网址|套餐|重置|距离|群|客服|公告|订阅|联系|更新|"
                       r"Traffic|Expire|Reset|Website|Subscri|Telegram", re.I)
NOT_NODE_TYPES = {"direct", "reject", "rejectdrop", "dns", "pass", "compatible"}


# ======================= 判断（纯函数，不碰网络）=======================
def _cc(x):
    x = (x or "").strip().upper()
    return x if re.fullmatch(r"[A-Z]{2}", x) and x not in ("XX", "T1") else None

def exit_ip(r):
    return r.get("cf_ip") or (r.get("api") or {}).get("query")

def locs(r):
    """(Cloudflare 说的国家, ip-api 说的国家)，没查到的是 None"""
    return _cc(r.get("cf_loc")), _cc((r.get("api") or {}).get("countryCode"))

def is_measured(r):
    return bool(r.get("cf_ip") or r.get("api"))

def mismatch_kind(r):
    """名字能认出国家且两个来源都查到了：'both' 两个都说是别的国家，'one' 只有一个不同，'same' 都相符；比对不了返回 None"""
    claim = _cc(r.get("claim"))
    cf, ap = locs(r)
    if not (claim and cf and ap): return None
    diff = (cf != claim) + (ap != claim)
    return {0: "same", 1: "one", 2: "both"}[diff]

def judge(results):
    """results：每个节点一条
         {name, claim(名字里认出的国家或 None), cf_ip, cf_loc, api(ip-api 的结果 dict 或 None), confirmed(国家不符是否重测后仍如此)}
       返回结论和各类节点，输出由 render() 负责"""
    measured = [r for r in results if is_measured(r)]
    with_api = [r for r in measured if r.get("api")]
    comparable = [r for r in measured if mismatch_kind(r) is not None]
    mismatch = [r for r in comparable if mismatch_kind(r) == "both" and r.get("confirmed")]
    disputed = [r for r in comparable if mismatch_kind(r) == "one" or (mismatch_kind(r) == "both" and not r.get("confirmed"))]
    res_tagged = [r for r in with_api if resident_kind(r["name"]) == "res"]
    fake_res = [r for r in res_tagged if r["api"].get("hosting")]
    hosting = [r for r in with_api if r["api"].get("hosting")]
    hosting_ratio = len(hosting) / len(with_api) if with_api else 0.0
    by_ip = collections.OrderedDict()
    for r in measured:
        ip = exit_ip(r)
        if ip: by_ip.setdefault(ip, []).append(r["name"])
    shared = [(ip, names) for ip, names in by_ip.items() if len(names) > 1]

    bad, warn = [], []
    mm_ratio = len(mismatch) / len(comparable) if comparable else 0.0
    if len(mismatch) >= BAD_MISMATCH_N and mm_ratio >= BAD_MISMATCH_RATIO:
        bad.append(("mismatch", len(mismatch), mm_ratio))
    if len(fake_res) >= BAD_FAKE_RES_N and len(fake_res) >= len(res_tagged) * BAD_FAKE_RES_RATIO:
        bad.append(("fake", len(fake_res), len(res_tagged)))
    if mismatch and not any(b[0] == "mismatch" for b in bad): warn.append(("mismatch", len(mismatch), mm_ratio))
    if fake_res and not any(b[0] == "fake" for b in bad): warn.append(("fake", len(fake_res), len(res_tagged)))
    if len(with_api) >= MIN_OK and hosting_ratio >= WARN_HOSTING_RATIO: warn.append(("hosting", len(hosting), hosting_ratio))
    few = len(measured) < MIN_OK or len(measured) < len(results) * MIN_OK_RATIO
    verdict = "bad" if bad else "warn" if warn else "few" if few else "good"
    return dict(verdict=verdict, too_few=few, bad=bad, warn=warn, tested=len(results), measured=measured, with_api=with_api,
                comparable=comparable, mismatch=mismatch, disputed=disputed, res_tagged=res_tagged, fake_res=fake_res,
                hosting=hosting, hosting_ratio=hosting_ratio, shared=shared)

def good_in_country(results, cc):
    """参考：名字写这个国家、两个来源都说是这个国家、不是机房、没被标成代理的节点"""
    out = []
    for r in results:
        a = r.get("api")
        if a and mismatch_kind(r) == "same" and _cc(r.get("claim")) == cc and not a.get("hosting") and not a.get("proxy"):
            out.append(r)
    return out

def mask_ip(ip):
    """屏幕上只显示前两段（用户常截图）"""
    if not ip: return "?"
    if ":" in ip:
        g = [x for x in ip.split(":") if x][:2]
        return ":".join(g) + ":x"
    p = ip.split(".")
    return ".".join(p[:2]) + ".x.x" if len(p) == 4 else "?"

# ======================= 单个节点体检（纯函数，不碰网络）=======================
def _risk(p):
    try: return int((p or {}).get("risk"))
    except (TypeError, ValueError): return None

def check_node(name, claim, cc, a, p):
    """name 节点名；claim 名字里认出的国家（或 None）；cc 实测国家（或 None）；
       a ip-api 的结果（或 None）；p proxycheck 的结果（或 None）。返回 (等级, 理由列表)
       等级：bad 名不副实 / warn 风险偏高 / ok 没发现问题 / unknown 没查到"""
    claim, cc = _cc(claim), _cc(cc)
    hosting = bool((a or {}).get("hosting")) or (p or {}).get("type") == "Hosting"
    flagged = [n for n, v in (("ip-api", (a or {}).get("proxy")), ("proxycheck", (p or {}).get("proxy") == "yes")) if v]
    risk = _risk(p)
    bad, warn = [], []
    if claim and cc and claim != cc: bad.append(("country", claim, cc))
    if hosting and resident_kind(name) == "res": bad.append(("fake",))
    if hosting: warn.append(("hosting",))
    if flagged: warn.append(("proxy", flagged))
    if risk is not None and risk >= NODE_RISK_WARN: warn.append(("risk", risk))
    if bad: return "bad", bad + warn
    if warn: return "warn", warn
    if not a and not p: return "unknown", []
    return "ok", []

def render_node(name, claim, cc, a, p, ip, zh, out=print, verdict_line=True, title=None):
    """把 check_node 的结果写成几行人话；返回等级。IP 只显示前两段"""
    level, why = check_node(name, claim, cc, a, p)
    claim, cc = _cc(claim), _cc(cc)
    out(f"  {title or '节点'}：「{name}」" + (f"  出口 {mask_ip(ip)}" if ip else ""))
    if claim and cc: out("  名字和实际：" + (f"相符（{zh(cc)}）" if claim == cc else f"不符（名字写{zh(claim)}，实测在{zh(cc)}）"))
    elif cc: out(f"  名字和实际：名字没写国家，实测在{zh(cc)}")
    else: out("  名字和实际：没测到实际国家")
    hosting = bool((a or {}).get("hosting")) or (p or {}).get("type") == "Hosting"
    isp = (a or {}).get("isp") or (p or {}).get("provider")
    if not a and not p: out("  IP 类型：没查到")
    elif hosting: out("  IP 类型：机房（数据中心）" + (f"，运营商 {isp}" if isp else ""))
    else: out("  IP 类型：不是机房" + (f"（运营商 {isp}）" if isp else ""))
    flagged = [n for n, v in (("ip-api", (a or {}).get("proxy")), ("proxycheck", (p or {}).get("proxy") == "yes")) if v]
    risk = _risk(p)
    mark = ("被 " + "、".join(flagged) + " 标成代理/VPN") if flagged else ("没有" if (a or p) else "没查到")
    out(f"  代理标记：{mark}    风险分：{risk if risk is not None else '没查到'}")
    if a and not p: out("  （只有 ip-api 查到了，proxycheck 这次没查到）")
    elif p and not a: out("  （只有 proxycheck 查到了，ip-api 这次没查到）")
    for w in why:
        if w[0] == "country": out(f"     · 名字写{zh(w[1])}，实测在{zh(w[2])}")
        elif w[0] == "fake": out("     · 名字写着家宽/住宅，实测是机房")
        elif w[0] == "hosting": out("     · 是机房 IP，很多人共用，更容易被风控")
        elif w[0] == "proxy": out("     · 被公开 IP 库标成了代理/VPN")
        elif w[0] == "risk": out(f"     · 风险分 {w[1]}")
    if verdict_line:
        out({"bad": "  → ❌ 名不副实，建议换", "warn": "  → ⚠️ 风险偏高，建议换",
             "ok": "  → ✅ 没发现问题", "unknown": "  → ⚠️ 这个 IP 没查到信息，没法判断"}[level])
    return level


# ======================= 打分（纯函数）=======================
def grade_of(total):
    return next(g for lo, g in SCORE_GRADES if total >= lo)

def score(J):
    """订阅总分。测通太少（J["too_few"]）返回 None。
       返回 dict：total、grade、items（[(名称, 得分, 满分, 理由) 或 不计的 (名称, None, 满分, 理由)]）、cap（被封顶时的说明或 None）"""
    if J.get("too_few"): return None
    M = SCORE_MAX
    items = []
    cmp_n = len(J["comparable"])
    if cmp_n:
        mm = len(J["mismatch"]) / cmp_n
        items.append(("国家相符", M["country"] * (1 - min(1, mm / SCORE_MISMATCH_FULL)), M["country"],
                      "名字和实际国家都对得上" if not J["mismatch"] else f"{len(J['mismatch'])}/{cmp_n} 个名字和实际国家不符"))
    else:
        items.append(("国家相符", None, M["country"], "没有能比对国家的节点，这项不计"))
    if J["res_tagged"]:
        fk = len(J["fake_res"]) / len(J["res_tagged"])
        items.append(("家宽属实", M["fake"] * (1 - min(1, fk * SCORE_FAKE_FACTOR)), M["fake"],
                      "标家宽的节点都不是机房" if not J["fake_res"] else f"标家宽的 {len(J['res_tagged'])} 个里 {len(J['fake_res'])} 个实测是机房"))
    else:
        items.append(("家宽属实", None, M["fake"], "没有标家宽的节点，这项不计"))
    alive = len(J["measured"]) / J["tested"] if J["tested"] else 0.0
    if alive >= SCORE_ALIVE_FULL: got = M["alive"]
    elif alive <= SCORE_ALIVE_ZERO: got = 0.0
    else: got = M["alive"] * (alive - SCORE_ALIVE_ZERO) / (SCORE_ALIVE_FULL - SCORE_ALIVE_ZERO)
    items.append(("能连通", got, M["alive"], f"测了 {J['tested']} 个，通 {len(J['measured'])} 个"))
    if J["with_api"]:
        items.append(("机房少", M["hosting"] * (1 - J["hosting_ratio"]), M["hosting"],
                      f"机房 IP 占 {round(J['hosting_ratio'] * 100)}%（{len(J['hosting'])}/{len(J['with_api'])}）"))
    else:
        items.append(("机房少", None, M["hosting"], "没有查到 IP 类型，这项不计"))
    counted = [(g, m) for _, g, m, _ in items if g is not None]
    total = sum(g for g, _ in counted) * 100 / sum(m for _, m in counted)
    total = int(total + 0.5)
    cap = None
    if J["verdict"] == "bad" and total > SCORE_CAP_BAD:
        total, cap = SCORE_CAP_BAD, f"有明显的问题（结论是不建议用），分数最高只给 {SCORE_CAP_BAD}"
    if J["hosting_ratio"] >= WARN_HOSTING_RATIO and J["with_api"] and total > SCORE_CAP_HOSTING:
        total, cap = SCORE_CAP_HOSTING, f"机房 IP 占比太高，分数最高只给 {SCORE_CAP_HOSTING}"
    return dict(total=total, grade=grade_of(total), items=items, cap=cap)

def render(results, J, expected, zh, total_nodes=None, out=print):
    """把判断结果写成人话。zh(代码)→国家中文名"""
    pct = lambda x: f"{round(x * 100)}%"
    tested, ok = J["tested"], len(J["measured"])
    out()
    sc = score(J)
    if sc is None:
        out(f"⚠️  测通的太少，没法打分（测了 {tested} 个，通 {ok} 个）")
        out("   → 检查网络和节点是否能用，过一会儿再试一次。")
    else:
        t = sc["total"]
        out(f"{'✅' if t >= 75 else '⚠️ ' if t >= 60 else '❌'} 订阅总分：{t} 分（{sc['grade']}）")
        if J["mismatch"] and t >= 75:
            out(f"   ⚠️  但有 {len(J['mismatch'])} 个节点名字和实际国家不符，别选它们（见下面）")
        for nm, got, mx, why in sc["items"]:
            out(f"   {nm} {round(got)}/{mx} 分：{why}" if got is not None else f"   {nm}：{why}")
        if any(g is None for _, g, _, _ in sc["items"]): out("   （不计的项目已按比例折算成 100 分）")
        if sc["cap"]: out(f"   {sc['cap']}")
        if total_nodes and tested < total_nodes: out(f"   只抽测了 {tested} 个，分数仅供参考")
    for kind, a, b in J["bad"] + J["warn"]:
        if kind == "mismatch":
            out(f"   · {a} 个节点名字和实际出口国家不符（占可比对节点的 {pct(b)}）")
        elif kind == "fake":
            out(f"   · 名字写着家宽/住宅的 {b} 个节点里，{a} 个实测是机房 IP")
        elif kind == "hosting":
            out(f"   · 机房 IP 占 {pct(b)}。多数机场本来就是机房出口，这不等于造假，但机房 IP 更容易被风控")

    if J["mismatch"]:
        out(); out(f"名字和实际不符（{len(J['mismatch'])} 个，已重测确认）：")
        for r in J["mismatch"]:
            cf, ap = locs(r)
            real = f"实测在{zh(cf)}" if cf == ap else f"Cloudflare 说{zh(cf)}、ip-api 说{zh(ap)}"
            out(f"   「{r['name']}」名字写{zh(_cc(r['claim']))}，{real}（出口 {mask_ip(exit_ip(r))}）")
    if J["fake_res"]:
        out(); out(f"名字写家宽/住宅，实测是机房（{len(J['fake_res'])} 个）：")
        for r in J["fake_res"]:
            out(f"   「{r['name']}」出口 {mask_ip(exit_ip(r))}，运营商 {r['api'].get('isp') or '?'}")
    if J["disputed"]:
        out(); out(f"IP 数据库说法不一（{len(J['disputed'])} 个，不算名不副实）：")
        for r in J["disputed"][:10]:
            cf, ap = locs(r)
            out(f"   「{r['name']}」名字写{zh(_cc(r['claim']))}；Cloudflare 说{zh(cf)}，ip-api 说{zh(ap)}")
        if len(J["disputed"]) > 10: out(f"   …另有 {len(J['disputed']) - 10} 个")

    out(); out("统计：")
    out(f"   测了 {tested} 个节点" + (f"（订阅共 {total_nodes} 个）" if total_nodes and total_nodes != tested else "") + f"，测通 {ok} 个，没通 {tested - ok} 个")
    if J["with_api"]:
        out(f"   机房 IP：{len(J['hosting'])}/{len(J['with_api'])}（{pct(J['hosting_ratio'])}）")
    if J["res_tagged"]:
        out(f"   名字写家宽/住宅的：{len(J['res_tagged'])} 个，其中机房 {len(J['fake_res'])} 个")
    nat = [r for r in J["with_api"] if resident_kind(r["name"]) == "native" and r["api"].get("hosting")]
    if nat: out(f"   名字只写“原生”、实测是机房的：{len(nat)} 个（“原生”不等于家宽，只算机房）")
    if J["shared"]:
        out(f"   共用出口 IP：{len(J['shared'])} 组（几个节点名其实是同一个出口）")
        for ip, names in J["shared"][:6]:
            out(f"     {mask_ip(ip)}：" + "、".join(f"「{n}」" for n in names[:4]) + (f" 等 {len(names)} 个" if len(names) > 4 else ""))
        if len(J["shared"]) > 6: out(f"     …另有 {len(J['shared']) - 6} 组")

    if expected:
        good = good_in_country(results, expected)
        out(); out(f"参考：{zh(expected)}里名字和实际相符、不是机房、没被标成代理的节点（{len(good)} 个）：")
        if good:
            for r in good[:15]:
                out(f"   「{r['name']}」出口 {mask_ip(exit_ip(r))}，{r['api'].get('isp') or '?'}")
            if len(good) > 15: out(f"   …另有 {len(good) - 15} 个")
        else:
            out("   没有。")
    out()
    out("说明：分数看的是名字真不真实、机房多不多、能不能连，不代表用了不会被封。")
    out("IP 数据库也会出错；登记成家宽的机房 IP 查不出来。以上只是参考，不能证明谁一定有问题。")


# ======================= 临时内核 =======================
def _kernel_ok(path):
    try:
        out = subprocess.run([path, "-v"], capture_output=True, text=True, timeout=5).stdout
        return "mihomo" in out.lower() or "clash" in out.lower()
    except Exception:
        return False

def find_kernel(apps):
    """Clash Verge 自带的内核优先；再看别的客户端自带的"""
    cands = []
    for base in ("/Applications", os.path.expanduser("~/Applications")):
        cands.append(f"{base}/Clash Verge.app/Contents/MacOS/verge-mihomo")
        for name in apps:
            for pat in ("Contents/MacOS/*mihomo*", "Contents/Resources/sidecar/*mihomo*", "Contents/Resources/*mihomo*"):
                cands += sorted(glob.glob(f"{base}/{name}.app/{pat}"))
    seen = set()
    for p in cands:
        if p in seen or p.endswith((".dat", ".mmdb", ".yaml", ".json")) or not (os.path.isfile(p) and os.access(p, os.X_OK)): continue
        seen.add(p)
        if _kernel_ok(p): return p
    return None

def _run(cmd):
    try: return subprocess.run(cmd, capture_output=True, text=True, timeout=5).stdout
    except Exception: return ""

def find_iface():
    """物理网卡（en*）。Clash 开着 TUN 时默认路由可能是 utun，要从别处找"""
    def usable(i): return bool(i) and re.fullmatch(r"en\d+", i) is not None and bool(_run(["ipconfig", "getifaddr", i]).strip())
    m = re.search(r"interface:\s*(\S+)", _run(["route", "-n", "get", "default"]))
    if m and usable(m.group(1)): return m.group(1)
    for line in _run(["netstat", "-rn", "-f", "inet"]).splitlines():
        p = line.split()
        if len(p) >= 4 and p[0] == "default" and usable(p[3]): return p[3]
    for i in _run(["ifconfig", "-l"]).split():
        if usable(i): return i
    return None

def free_ports(n):
    socks, ports = [], []
    for _ in range(n):
        s = socket.socket(); s.bind(("127.0.0.1", 0)); ports.append(s.getsockname()[1]); socks.append(s)
    for s in socks: s.close()
    return ports

def user_proxy_ns(text):
    """用户配置里 dns.proxy-server-nameserver 的写法（解析节点服务器域名用）。
    机场常指定专用 DNS，用公共 DNS 会解析到别的入口，节点就连不上"""
    m = re.search(r"^dns:[ \t]*\n((?:[ \t]+.*\n|[ \t]*\n)*)", text, re.M)
    if not m: return []
    blk = re.search(r"^[ \t]+proxy-server-nameserver:[ \t]*\n((?:[ \t]+-[ \t]*.*\n)*)", m.group(1), re.M)
    out = []
    items = [line.strip()[1:] for line in blk.group(1).splitlines()] if blk else []
    one = re.search(r"^[ \t]+proxy-server-nameserver:[ \t]*\[(.*?)\]", m.group(1), re.M | re.S)   # 写成一行的 [a, b]
    if one: items = one.group(1).split(",")
    for item in items:
        v = re.sub(r"\s+#.*$", "", item.strip()).strip("'\"")
        if re.fullmatch(r"(\d{1,3}(\.\d{1,3}){3}(:\d+)?|(https|tls|udp|tcp|quic)://[^\s'\",]+)", v) and v not in out: out.append(v)
    return out[:4]


class Sandbox:
    """临时内核：用户身份、不开 TUN、只听 127.0.0.1、控制接口带随机密钥。stop() 只按 pid 停自己启动的那个"""
    def __init__(self, kernel, iface, src, lanes):
        self.kernel, self.iface, self.src, self.lanes = kernel, iface, src, lanes
        self.dir = None; self.proc = None; self.guard = None; self.stopped = False
        self.secret = secrets.token_hex(16)
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def _write(self, name, text, copy_from=None):
        p = os.path.join(self.dir, name)
        fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(open(copy_from, encoding="utf-8").read() if copy_from else text)
        os.chmod(p, 0o600)
        return p

    def start(self):
        self.dir = tempfile.mkdtemp(prefix="cg-audit-")      # 0700
        os.chmod(self.dir, 0o700)
        atexit.register(self.stop)
        srctext = open(self.src, encoding="utf-8").read()
        self._write("src.yaml", None, copy_from=self.src)    # 订阅配置当作 provider 文件（只看顶层 proxies:）
        # 配置里指定了就只用它，不掺公共 DNS（谁先答就用谁，掺了会连到别的入口）
        ns = user_proxy_ns(srctext) or ["223.5.5.5", "119.29.29.29"]
        for attempt in range(2):
            ports = free_ports(self.lanes + 1)
            self.cport, self.ports = ports[0], ports[1:]
            lines = ["allow-lan: false", "bind-address: 127.0.0.1", "mode: rule", "log-level: error", "ipv6: false",
                     "find-process-mode: 'off'", "geo-auto-update: false",
                     f"external-controller: 127.0.0.1:{self.cport}", f"secret: '{self.secret}'",
                     f"interface-name: {self.iface}",
                     "profile: {store-selected: false, store-fake-ip: false}",
                     # 自己的 DNS：节点服务器的域名不能解析成主 Clash 的 198.18.x 假地址
                     "dns:", "  enable: true", "  ipv6: false", "  enhanced-mode: normal",
                     "  default-nameserver: [223.5.5.5, 119.29.29.29]",
                     "  nameserver: [223.5.5.5, 119.29.29.29]",
                     "  proxy-server-nameserver: [" + ", ".join(f"'{x}'" for x in ns) + "]",
                     "proxy-providers:", "  src: {type: file, path: ./src.yaml}",
                     "proxy-groups:"]
            lines += [f"  - {{name: g{i}, type: select, use: [src]}}" for i in range(self.lanes)]
            lines += ["listeners:"]
            lines += [f"  - {{name: in{i}, type: mixed, listen: 127.0.0.1, port: {self.ports[i]}, proxy: g{i}}}" for i in range(self.lanes)]
            lines += ["rules:", "  - MATCH,REJECT"]   # 兜底：没有指定出路的连接一律拒绝，绝不直连
            cfg = self._write("config.yaml", "\n".join(lines) + "\n")
            log = open(os.path.join(self.dir, "kernel.log"), "ab")
            self.proc = subprocess.Popen([self.kernel, "-d", self.dir, "-f", cfg], stdin=subprocess.DEVNULL,
                                         stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            log.close()
            self._watchdog()
            for _ in range(60):
                if self.proc.poll() is not None: break
                try:
                    if (self.api("GET", "/version", timeout=1) or {}).get("version"): return
                except Exception: pass
                time.sleep(0.2)
            self._kill_proc()
        raise RuntimeError("临时内核没能启动")

    def _watchdog(self):
        """万一本程序被 kill -9，没机会清理：另起一个小看守，等本程序没了就按 pid 停内核、删临时目录"""
        script = ('while kill -0 "$1" 2>/dev/null; do sleep 1; done; '
                  'if ps -p "$2" -o command= | grep -qF "$3"; then kill "$2" 2>/dev/null; sleep 1; kill -9 "$2" 2>/dev/null; fi; '
                  'case "$3" in */cg-audit-*) rm -rf "$3";; esac')
        try:
            self.guard = subprocess.Popen(["/bin/sh", "-c", script, "sh", str(os.getpid()), str(self.proc.pid), self.dir],
                                          stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        except Exception:
            self.guard = None

    def api(self, method, path, body=None, timeout=5):
        req = urllib.request.Request(f"http://127.0.0.1:{self.cport}{path}", method=method,
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"Authorization": f"Bearer {self.secret}", "Content-Type": "application/json"})
        with self.opener.open(req, timeout=timeout) as r:
            raw = r.read()
        return json.loads(raw) if raw else None

    def provider_nodes(self):
        d = self.api("GET", "/providers/proxies/src", timeout=10) or {}
        return [p["name"] for p in d.get("proxies") or [] if str(p.get("type", "")).lower() not in NOT_NODE_TYPES]

    def group_safe(self, g):
        """组里只能有订阅的节点：出现 DIRECT / COMPATIBLE 就是直连的口子，不能用"""
        d = self.api("GET", "/proxies/" + urllib.parse.quote(g, safe="")) or {}
        allp = d.get("all") or []
        return bool(allp) and not any(x.upper() in ("DIRECT", "COMPATIBLE", "PASS", "REJECT") for x in allp)

    def select(self, g, node):
        """切到 node，读回确认 now 就是它；没确认成功返回 False（调用方不能发请求）"""
        q = "/proxies/" + urllib.parse.quote(g, safe="")
        try:
            self.api("PUT", q, {"name": node})
            return (self.api("GET", q) or {}).get("now") == node
        except Exception:
            return False

    def _kill_proc(self):
        p = self.proc
        if p and p.poll() is None:
            try: p.terminate()
            except Exception: pass
            try: p.wait(3)
            except Exception:
                try: p.kill(); p.wait(3)
                except Exception: pass

    def stop(self):
        if self.stopped: return
        self.stopped = True
        old = {}
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):    # 清理的时候不被第二次信号打断
            try: old[s] = signal.signal(s, signal.SIG_IGN)
            except Exception: pass
        try:
            self._kill_proc()
            g = self.guard
            if g and g.poll() is None:
                try: g.kill(); g.wait(2)
                except Exception: pass
            if self.dir and os.path.basename(self.dir).startswith("cg-audit-"):
                shutil.rmtree(self.dir, ignore_errors=True)
        finally:
            for s, h in old.items():
                try: signal.signal(s, h)
                except Exception: pass


# ======================= 测试 =======================
def fetch(port, url):
    host = urllib.parse.urlparse(url).hostname or ""
    if any(b in host.lower() for b in BLOCKED_HOSTS):
        raise ValueError("不允许访问 Claude/Anthropic 的地址")
    try:
        return subprocess.run(["/usr/bin/curl", "-s", "-m", str(TIMEOUT), "-x", f"socks5h://127.0.0.1:{port}", url],
                              capture_output=True, text=True, timeout=TIMEOUT + 5).stdout
    except Exception:
        return ""

def test_node(sb, lane, node, claim):
    r = {"name": node, "claim": claim, "cf_ip": None, "cf_loc": None, "api": None, "confirmed": False, "switched": False}
    if not sb.select(f"g{lane}", node): return r      # 没确认切到这个节点，不发请求
    r["switched"] = True
    d = dict(l.split("=", 1) for l in fetch(sb.ports[lane], CF_URL).splitlines() if "=" in l)
    r["cf_ip"], r["cf_loc"] = d.get("ip"), d.get("loc")
    try:
        a = json.loads(fetch(sb.ports[lane], IPAPI_URL))
        if isinstance(a, dict) and a.get("status") == "success": r["api"] = a
    except Exception:
        pass
    return r

def run_batch(sb, jobs, claim_of, stop, label, tty, out):
    """jobs 里每个节点交给 8 路并行测；主线程负责显示进度"""
    todo = collections.deque(jobs); lock = threading.Lock(); done = {}; box = {"n": 0, "ok": 0}
    total = len(jobs)
    def worker(lane):
        while not stop.is_set():
            with lock:
                if not todo: return
                node = todo.popleft()
            r = test_node(sb, lane, node, claim_of(node))
            with lock:
                done[node] = r; box["n"] += 1; box["ok"] += is_measured(r)
    ths = [threading.Thread(target=worker, args=(i,), daemon=True) for i in range(min(sb.lanes, max(1, total)))]
    for t in ths: t.start()
    marks = {max(1, total * k // 4) for k in (1, 2, 3)}; shown = set()
    while any(t.is_alive() for t in ths):
        time.sleep(0.25)
        n, ok = box["n"], box["ok"]
        if tty: out(f"\r  {label} {n}/{total}，通 {ok}   ", end="", flush=True)
        else:
            for m in marks:
                if n >= m and m not in shown: shown.add(m); out(f"  {label} {n}/{total}，通 {ok}", flush=True)
    if tty: out("\r" + " " * 40 + "\r", end="", flush=True)
    return done

def _merge(old, new):
    """失败的节点重试：只补上缺的那一项"""
    for k in ("cf_ip", "cf_loc"):
        if not old.get(k) and new.get(k): old[k] = new[k]
    if not old.get("api") and new.get("api"): old["api"] = new["api"]
    return old

def collect(sb, names, claim_of, stop, tty, out):
    first = run_batch(sb, names, claim_of, stop, "测试", tty, out)
    results = {n: first[n] for n in names if n in first}
    # 国家不符的候选 + 有一项没查到的：最后再测一次
    redo = [n for n, r in results.items() if not (r.get("cf_ip") and r.get("api")) or mismatch_kind(r) == "both"]
    if redo and not stop.is_set():
        second = run_batch(sb, redo, claim_of, stop, "重测", tty, out)
        for n in redo:
            r2, r1 = second.get(n), results[n]
            if not r2: continue
            if mismatch_kind(r1) == "both":
                if mismatch_kind(r2) == "both": results[n] = dict(r2, confirmed=True)    # 重测仍然如此
                elif is_measured(r2) and mismatch_kind(r2) is not None: results[n] = r2   # 重测对上了
                # 重测没测通：保留第一次的数据，但不算“已确认”
            else:
                results[n] = _merge(r1, r2)
    return [results[n] for n in names if n in results]


def show_current(results, cur, why, real, ctx, zh, out):
    """放在结论最前面：你现在 Claude 用的那个节点。读不到、不在订阅里、没测通都写明原因，不当成有问题"""
    out(); out("你现在 Claude 用的节点：")
    if not cur:
        out(f"  没法单列：{why}"); return
    if cur not in real:
        out(f"  当前节点「{cur}」不在这个订阅的节点列表里，这次没法测它。"); return
    r = next((x for x in results if x["name"] == cur), None)
    if not r or not is_measured(r):
        out(f"  当前节点「{cur}」这次没测通（不代表它有问题，过一会儿再试一次）。"); return
    ip = exit_ip(r); cf, ap = locs(r)
    p = None
    if ip and ctx.get("proxycheck"):
        try: p = ctx["proxycheck"](ip)
        except Exception: p = None
    render_node(cur, r.get("claim"), ap or cf, r.get("api"), p, ip, zh, out=out)

def run(argv, ctx):
    """setup-check.py --audit 的入口。ctx：node_country, COUNTRY, parse_country, config_cc, sources, apps, current（(节点名, 读不到的原因)）, proxycheck（查一个 IP）"""
    out = print
    tty = sys.stdout.isatty()
    COUNTRY = ctx["COUNTRY"]
    zh = lambda c: COUNTRY.get(c, (c or "未知",))[0]
    expected = None
    if "--country" in argv:
        expected, why = ctx["parse_country"](argv[argv.index("--country") + 1])
        if not expected: print(why, file=sys.stderr); return 1
    else:
        expected = ctx.get("config_cc")
        if expected and not re.fullmatch(r"[A-Za-z]{2}", expected): expected = None
        expected = expected.upper() if expected else None
    limit = None
    if "--limit" in argv:
        try: limit = int(argv[argv.index("--limit") + 1])
        except (ValueError, IndexError): print("--limit 后面要写数字", file=sys.stderr); return 1
        if limit < 1: print("--limit 要大于 0", file=sys.stderr); return 1

    print("检查订阅靠不靠谱：临时另开一个自己的 Clash 内核，让每个节点各访问一次 Cloudflare 和 ip-api，对比名字和实际出口。")
    print("不影响你正在用的 Clash；不访问 Claude / Anthropic 的任何地址。\n")
    kernel = find_kernel(ctx["apps"])
    if not kernel:
        print("没找到可用的 Clash 内核（Clash Verge、Mihomo Party 等自带的 mihomo），暂不支持检查订阅。"); return 1
    src = next((p for p in ctx["sources"] if os.path.isfile(p) and re.search(r"^proxies:", open(p, encoding="utf-8", errors="ignore").read(), re.M)), None)
    if not src:
        print("没找到 Clash 当前的运行配置（里面要有节点列表），没法检查。请先打开 Clash 并选好订阅。"); return 1
    iface = find_iface()
    if not iface:
        print("没找到能上网的物理网卡（en 开头），没法让临时内核绕开 Clash 的 TUN。"); return 1

    stop = threading.Event()
    def on_signal(sig, frm):
        stop.set(); raise SystemExit(128 + sig)
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP): signal.signal(s, on_signal)
    sb = Sandbox(kernel, iface, src, LANES)
    code = 0
    try:
        try: sb.start()
        except Exception as e:
            print(f"临时内核没能启动（{type(e).__name__}）。"); return 1
        names_all = sb.provider_nodes()
        real = [n for n in names_all if not INFO_NODE.search(n)]
        if not real:      # 空组会变成直连：一个节点都没有就不测
            print("订阅里没读到节点，不测。"); return 1
        if not all(sb.group_safe(f"g{i}") for i in range(sb.lanes)):
            print("临时分组里混进了直连出口，为安全起见不测。"); return 1
        total = len(real)
        names = real
        cur, cur_why = ctx.get("current") or (None, "没读取")
        if limit and limit < total:
            names = [real[i * total // limit] for i in range(limit)]
            if cur in real and cur not in names: names[-1] = cur     # 抽样也要包含你现在用的节点
        print(f"订阅里共 {total} 个节点（另有 {len(names_all) - total} 条流量/到期之类的提示项，已跳过）"
              + (f"，这次只抽测 {len(names)} 个。" if len(names) < total else f"，全部测一遍，{LANES} 路并行，约几分钟。"))
        claim_of = ctx["node_country"]
        results = collect(sb, names, claim_of, stop, tty, out)
        J = judge(results)
        show_current(results, cur, cur_why, real, ctx, zh, out)
        render(results, J, expected, zh, total_nodes=total, out=out)
        return 0
    except SystemExit:
        print("\n已中断，正在清理临时内核和临时文件……")
        raise
    finally:
        stop.set()
        sb.stop()
