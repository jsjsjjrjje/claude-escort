#!/usr/bin/env python3
"""
Claude 保护 · 设置向导（不需要密码，不改任何东西）

检查 Clash Verge 有没有设对，让 Claude 的所有流量都从“付款卡所在国家”的节点出去：
  1. Clash Verge Rev 已安装，服务模式已装
  2. TUN 模式已开（只开“系统代理”不够：Claude Code 等命令行程序不走系统代理）
  3. 规则模式（或全局模式且全局节点在你选的国家）
  4. Claude 的域名、Anthropic 的 IP 段、Claude 的程序，第一条生效的规则都指向同一个你选的国家的节点
  5. 实测出口国家 = 你选的国家（按域名访问、按 IP 访问各测一次）
有问题时逐条给出“手动怎么改”，并生成一份可以直接发给 AI（Claude Code 等）照着做的设置指令。

用法：
  python3 setup-check.py                 用 config.json 里的国家；没有就问你
  python3 setup-check.py --country KR    指定你选的国家（两位代码）
  python3 setup-check.py --purity IP [节点名]   只查出口 IP 的纯净度（「2 检查当前连接纯净度.command」用；给了节点名就核对“家宽”）
  python3 setup-check.py --audit [--country KR] [--limit N]   检查订阅靠不靠谱：每个节点的名字和实际出口对不对（「3 检查订阅靠不靠谱.command」用）
"""
import json, os, re, subprocess, sys, time, pwd, urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE); sys.dont_write_bytecode = True   # 不在程序文件夹里留 __pycache__
import audit        # 检查订阅 + “名字写家宽”的判断；导入时不执行任何东西
UID = os.getuid()
HOME = pwd.getpwuid(UID).pw_dir
VERGE = os.environ.get("CG_VERGE") or f"{HOME}/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
SIM_SOCK = os.environ.get("CG_SOCK")
SIM = os.environ.get("CG_SIM")          # 模拟测试用：设了就不碰真实网络和真实软件
AI_OUT = os.environ.get("CG_AI_OUT") or os.path.join(os.path.dirname(HERE) if os.path.basename(HERE) == "程序文件" else HERE, "给AI的设置指令（已填好）.md")

# 全部国家/地区（系统自带的中英文名），外加节点名里常见的别称
_ALL = {
    "AC":["阿森松岛","Ascension Island"],"AD":["安道尔","Andorra"],"AE":["阿拉伯联合酋长国","United Arab Emirates"],"AF":["阿富汗","Afghanistan"],"AG":["安提瓜和巴布达","Antigua & Barbuda"],"AI":["安圭拉","Anguilla"],
    "AL":["阿尔巴尼亚","Albania"],"AM":["亚美尼亚","Armenia"],"AO":["安哥拉","Angola"],"AQ":["南极洲","Antarctica"],"AR":["阿根廷","Argentina"],"AS":["美属萨摩亚","American Samoa"],
    "AT":["奥地利","Austria"],"AU":["澳大利亚","Australia"],"AW":["阿鲁巴","Aruba"],"AX":["奥兰群岛","Åland Islands"],"AZ":["阿塞拜疆","Azerbaijan"],"BA":["波斯尼亚和黑塞哥维那","Bosnia & Herzegovina"],
    "BB":["巴巴多斯","Barbados"],"BD":["孟加拉国","Bangladesh"],"BE":["比利时","Belgium"],"BF":["布基纳法索","Burkina Faso"],"BG":["保加利亚","Bulgaria"],"BH":["巴林","Bahrain"],
    "BI":["布隆迪","Burundi"],"BJ":["贝宁","Benin"],"BL":["圣巴泰勒米","St. Barthélemy"],"BM":["百慕大","Bermuda"],"BN":["文莱","Brunei"],"BO":["玻利维亚","Bolivia"],
    "BQ":["荷属加勒比区","Caribbean Netherlands"],"BR":["巴西","Brazil"],"BS":["巴哈马","Bahamas"],"BT":["不丹","Bhutan"],"BV":["布韦岛","Bouvet Island"],"BW":["博茨瓦纳","Botswana"],
    "BY":["白俄罗斯","Belarus"],"BZ":["伯利兹","Belize"],"CA":["加拿大","Canada"],"CC":["科科斯（基林）群岛","Cocos (Keeling) Islands"],"CD":["刚果（金）","Congo - Kinshasa"],"CF":["中非共和国","Central African Republic"],
    "CG":["刚果（布）","Congo - Brazzaville"],"CH":["瑞士","Switzerland"],"CI":["科特迪瓦","Côte d’Ivoire"],"CK":["库克群岛","Cook Islands"],"CL":["智利","Chile"],"CM":["喀麦隆","Cameroon"],
    "CN":["中国大陆","China mainland"],"CO":["哥伦比亚","Colombia"],"CP":["克利珀顿岛","Clipperton Island"],"CQ":["萨克岛","Sark"],"CR":["哥斯达黎加","Costa Rica"],"CU":["古巴","Cuba"],
    "CV":["佛得角","Cape Verde"],"CW":["库拉索","Curaçao"],"CX":["圣诞岛","Christmas Island"],"CY":["塞浦路斯","Cyprus"],"CZ":["捷克","Czechia"],"DE":["德国","Germany"],
    "DG":["迪戈加西亚岛","Diego Garcia"],"DJ":["吉布提","Djibouti"],"DK":["丹麦","Denmark"],"DM":["多米尼克","Dominica"],"DO":["多米尼加共和国","Dominican Republic"],"DZ":["阿尔及利亚","Algeria"],
    "EA":["休达及梅利利亚","Ceuta & Melilla"],"EC":["厄瓜多尔","Ecuador"],"EE":["爱沙尼亚","Estonia"],"EG":["埃及","Egypt"],"EH":["西撒哈拉","Western Sahara"],"ER":["厄立特里亚","Eritrea"],
    "ES":["西班牙","Spain"],"ET":["埃塞俄比亚","Ethiopia"],"EU":["欧盟","European Union"],"EZ":["欧元区","Eurozone"],"FI":["芬兰","Finland"],"FJ":["斐济","Fiji"],
    "FK":["福克兰群岛","Falkland Islands"],"FM":["密克罗尼西亚","Micronesia"],"FO":["法罗群岛","Faroe Islands"],"FR":["法国","France"],"GA":["加蓬","Gabon"],"GB":["英国","United Kingdom"],
    "GD":["格林纳达","Grenada"],"GE":["格鲁吉亚","Georgia"],"GF":["法属圭亚那","French Guiana"],"GG":["根西岛","Guernsey"],"GH":["加纳","Ghana"],"GI":["直布罗陀","Gibraltar"],
    "GL":["格陵兰","Greenland"],"GM":["冈比亚","Gambia"],"GN":["几内亚","Guinea"],"GP":["瓜德罗普","Guadeloupe"],"GQ":["赤道几内亚","Equatorial Guinea"],"GR":["希腊","Greece"],
    "GS":["南乔治亚和南桑威奇群岛","So. Georgia & So. Sandwich Isl."],"GT":["危地马拉","Guatemala"],"GU":["关岛","Guam"],"GW":["几内亚比绍","Guinea-Bissau"],"GY":["圭亚那","Guyana"],"HK":["香港","Hong Kong"],
    "HM":["赫德岛和麦克唐纳群岛","Heard & McDonald Islands"],"HN":["洪都拉斯","Honduras"],"HR":["克罗地亚","Croatia"],"HT":["海地","Haiti"],"HU":["匈牙利","Hungary"],"IC":["加纳利群岛","Canary Islands"],
    "ID":["印度尼西亚","Indonesia"],"IE":["爱尔兰","Ireland"],"IL":["以色列","Israel"],"IM":["马恩岛","Isle of Man"],"IN":["印度","India"],"IO":["查戈斯群岛","Chagos Archipelago"],
    "IQ":["伊拉克","Iraq"],"IR":["伊朗","Iran"],"IS":["冰岛","Iceland"],"IT":["意大利","Italy"],"JE":["泽西岛","Jersey"],"JM":["牙买加","Jamaica"],
    "JO":["约旦","Jordan"],"JP":["日本","Japan"],"KE":["肯尼亚","Kenya"],"KG":["吉尔吉斯斯坦","Kyrgyzstan"],"KH":["柬埔寨","Cambodia"],"KI":["基里巴斯","Kiribati"],
    "KM":["科摩罗","Comoros"],"KN":["圣基茨和尼维斯","St. Kitts & Nevis"],"KP":["朝鲜","North Korea"],"KR":["韩国","South Korea"],"KW":["科威特","Kuwait"],"KY":["开曼群岛","Cayman Islands"],
    "KZ":["哈萨克斯坦","Kazakhstan"],"LA":["老挝","Laos"],"LB":["黎巴嫩","Lebanon"],"LC":["圣卢西亚","St. Lucia"],"LI":["列支敦士登","Liechtenstein"],"LK":["斯里兰卡","Sri Lanka"],
    "LR":["利比里亚","Liberia"],"LS":["莱索托","Lesotho"],"LT":["立陶宛","Lithuania"],"LU":["卢森堡","Luxembourg"],"LV":["拉脱维亚","Latvia"],"LY":["利比亚","Libya"],
    "MA":["摩洛哥","Morocco"],"MC":["摩纳哥","Monaco"],"MD":["摩尔多瓦","Moldova"],"ME":["黑山","Montenegro"],"MF":["法属圣马丁","St. Martin"],"MG":["马达加斯加","Madagascar"],
    "MH":["马绍尔群岛","Marshall Islands"],"MK":["北马其顿","North Macedonia"],"ML":["马里","Mali"],"MM":["缅甸","Myanmar (Burma)"],"MN":["蒙古","Mongolia"],"MO":["澳门","Macao"],
    "MP":["北马里亚纳群岛","Northern Mariana Islands"],"MQ":["马提尼克","Martinique"],"MR":["毛里塔尼亚","Mauritania"],"MS":["蒙特塞拉特","Montserrat"],"MT":["马耳他","Malta"],"MU":["毛里求斯","Mauritius"],
    "MV":["马尔代夫","Maldives"],"MW":["马拉维","Malawi"],"MX":["墨西哥","Mexico"],"MY":["马来西亚","Malaysia"],"MZ":["莫桑比克","Mozambique"],"NA":["纳米比亚","Namibia"],
    "NC":["新喀里多尼亚","New Caledonia"],"NE":["尼日尔","Niger"],"NF":["诺福克岛","Norfolk Island"],"NG":["尼日利亚","Nigeria"],"NI":["尼加拉瓜","Nicaragua"],"NL":["荷兰","Netherlands"],
    "NO":["挪威","Norway"],"NP":["尼泊尔","Nepal"],"NR":["瑙鲁","Nauru"],"NU":["纽埃","Niue"],"NZ":["新西兰","New Zealand"],"OM":["阿曼","Oman"],
    "PA":["巴拿马","Panama"],"PE":["秘鲁","Peru"],"PF":["法属波利尼西亚","French Polynesia"],"PG":["巴布亚新几内亚","Papua New Guinea"],"PH":["菲律宾","Philippines"],"PK":["巴基斯坦","Pakistan"],
    "PL":["波兰","Poland"],"PM":["圣皮埃尔和密克隆群岛","St. Pierre & Miquelon"],"PN":["皮特凯恩群岛","Pitcairn Islands"],"PR":["波多黎各","Puerto Rico"],"PS":["巴勒斯坦领土","Palestinian Territories"],"PT":["葡萄牙","Portugal"],
    "PW":["帕劳","Palau"],"PY":["巴拉圭","Paraguay"],"QA":["卡塔尔","Qatar"],"QO":["大洋洲边远群岛","Outlying Oceania"],"RE":["留尼汪","Réunion"],"RO":["罗马尼亚","Romania"],
    "RS":["塞尔维亚","Serbia"],"RU":["俄罗斯","Russia"],"RW":["卢旺达","Rwanda"],"SA":["沙特阿拉伯","Saudi Arabia"],"SB":["所罗门群岛","Solomon Islands"],"SC":["塞舌尔","Seychelles"],
    "SD":["苏丹","Sudan"],"SE":["瑞典","Sweden"],"SG":["新加坡","Singapore"],"SH":["圣赫勒拿","St. Helena"],"SI":["斯洛文尼亚","Slovenia"],"SJ":["斯瓦尔巴和扬马延","Svalbard & Jan Mayen"],
    "SK":["斯洛伐克","Slovakia"],"SL":["塞拉利昂","Sierra Leone"],"SM":["圣马力诺","San Marino"],"SN":["塞内加尔","Senegal"],"SO":["索马里","Somalia"],"SR":["苏里南","Suriname"],
    "SS":["南苏丹","South Sudan"],"ST":["圣多美和普林西比","São Tomé & Príncipe"],"SV":["萨尔瓦多","El Salvador"],"SX":["荷属圣马丁","Sint Maarten"],"SY":["叙利亚","Syria"],"SZ":["斯威士兰","Eswatini"],
    "TA":["特里斯坦-达库尼亚群岛","Tristan da Cunha"],"TC":["特克斯和凯科斯群岛","Turks & Caicos Islands"],"TD":["乍得","Chad"],"TF":["法属南部领地","French Southern Territories"],"TG":["多哥","Togo"],"TH":["泰国","Thailand"],
    "TJ":["塔吉克斯坦","Tajikistan"],"TK":["托克劳","Tokelau"],"TL":["东帝汶","Timor-Leste"],"TM":["土库曼斯坦","Turkmenistan"],"TN":["突尼斯","Tunisia"],"TO":["汤加","Tonga"],
    "TR":["土耳其","Türkiye"],"TT":["特立尼达和多巴哥","Trinidad & Tobago"],"TV":["图瓦卢","Tuvalu"],"TW":["台湾","Taiwan"],"TZ":["坦桑尼亚","Tanzania"],"UA":["乌克兰","Ukraine"],
    "UG":["乌干达","Uganda"],"UM":["美国本土外小岛屿","U.S. Outlying Islands"],"UN":["联合国","United Nations"],"US":["美国","United States"],"UY":["乌拉圭","Uruguay"],"UZ":["乌兹别克斯坦","Uzbekistan"],
    "VA":["梵蒂冈","Vatican City"],"VC":["圣文森特和格林纳丁斯","St. Vincent & Grenadines"],"VE":["委内瑞拉","Venezuela"],"VG":["英属维尔京群岛","British Virgin Islands"],"VI":["美属维尔京群岛","U.S. Virgin Islands"],"VN":["越南","Vietnam"],
    "VU":["瓦努阿图","Vanuatu"],"WF":["瓦利斯和富图纳","Wallis & Futuna"],"WS":["萨摩亚","Samoa"],"XK":["科索沃","Kosovo"],"YE":["也门","Yemen"],"YT":["马约特","Mayotte"],
    "ZA":["南非","South Africa"],"ZM":["赞比亚","Zambia"],"ZW":["津巴布韦","Zimbabwe"],
}
_ALIAS = {"HK": ["中国香港", "HKG"], "TW": ["中国台湾", "TWN"], "MO": ["中国澳门"], "US": ["USA", "United States"],
          "GB": ["UK", "United Kingdom", "Britain"], "AU": ["澳洲"], "KR": ["Korea"], "AE": ["阿联酋", "UAE", "Dubai", "迪拜"],
          "RU": ["Russia"], "VN": ["Viet Nam"], "TR": ["Türkiye"], "NL": ["Holland"], "CZ": ["捷克"], "SA": ["沙特"]}
COUNTRY = {c: (_ALIAS.get(c, [n[0]])[0] if c in ("HK", "TW", "MO") else n[0],
               [x for x in [n[0], n[1]] + _ALIAS.get(c, []) if x]) for c, n in _ALL.items()}
# Claude 会连的全部地址、Claude 的程序位置：统一放在 claude-list.json（只改那一个文件）
_L = json.load(open(os.path.join(HERE, "claude-list.json"), encoding="utf-8"))
ANTHROPIC_DOMAINS = _L["anthropicDomains"]
CLAUDE_THIRD = [(x["type"], x["domain"], x["what"]) for x in _L["claudeThirdParty"]]
SHARED_THIRD = [(x["type"], x["domain"], x["what"]) for x in _L["sharedThirdParty"]]
TEST_HOSTS = [tuple(x) for x in _L["testHosts"]]
ANTHROPIC_CIDRS = [(x["type"], x["cidr"]) for x in _L["cidrs"]]
CLAUDE_PATHS = ["^" + re.sub(r"\.", "[.]", x["prefix"].replace("{{HOME}}", HOME)) for x in _L["claudePaths"]]

problems, ai_tasks = [], []
def ok(t): print(f"  ✅ {t}")
def bad(t, fix, ai=None):
    print(f"  ❌ {t}")
    for line in fix.strip().split("\n"):
        print(f"     → {line}")
    problems.append(t)
    if ai: ai_tasks.append(ai)
def info(t): print(f"  ·  {t}")
warns = []
def warn(t, fix):
    print(f"  ⚠️  {t}")
    for line in fix.strip().split("\n"):
        print(f"     → {line}")
    warns.append(t)
def flag(cc): return "".join(chr(0x1F1E6 + ord(c) - 65) for c in cc.upper())

# ---------- 自动找到这台电脑上 Clash 内核的控制接口（不写死任何路径和密钥）----------
CLASH_APPS = ["Clash Verge", "Mihomo Party", "ClashX Meta", "ClashX Pro", "ClashX", "FlClash", "Clash Nyanpasu"]
def _yaml_top(text, key):
    m = re.search(rf"^{re.escape(key)}:[ \t]*(.*)$", text, re.M)
    if not m: return None
    return re.sub(r"\s+#.*$", "", m.group(1)).strip().strip("'\"")

def clash_candidates():
    """每个 Clash 客户端：它的配置文件、常见接口位置。某个软件的密钥只发给它自己的接口，不拿去别的接口挨个试"""
    if SIM: return [{"sock": SIM_SOCK or "", "secret": "", "from": "模拟"}]
    clients = [
        ([f"{VERGE}/clash-verge.yaml", f"{VERGE}/config.yaml"],
         [f"/var/run/clash-verge-service/users/{UID}/verge-mihomo.sock", "/tmp/verge/verge-mihomo.sock", "/tmp/verge-mihomo.sock", "/var/tmp/verge/verge-mihomo.sock"]),
        ([f"{HOME}/Library/Application Support/mihomo-party/work/config.yaml"], [f"{HOME}/Library/Application Support/mihomo-party/mihomo-party.sock"]),
        ([f"{HOME}/Library/Application Support/io.github.clash-nyanpasu/clash-config.yaml"], []),
        ([f"{HOME}/Library/Application Support/com.follow.clash/config.yaml"], []),
        ([f"{HOME}/.config/clash.meta/config.yaml", f"{HOME}/.config/mihomo/config.yaml", f"{HOME}/.config/clash/config.yaml"], []),
    ]
    defaults = ["set-your-secret", ""]   # 客户端公开的默认密钥，不算机密
    full = []
    for files, socks in clients:
        secrets, mine = [], []
        for fp in files:
            try: text = open(fp, encoding="utf-8").read()
            except Exception: continue
            sec = _yaml_top(text, "secret") or ""
            if sec not in secrets: secrets.append(sec)
            u = _yaml_top(text, "external-controller-unix")
            if u: mine.append({"sock": u if u.startswith("/") else os.path.join(os.path.dirname(fp), u), "secret": sec, "from": fp})
            t = _yaml_top(text, "external-controller")
            if t and ":" in t and t.rsplit(":", 1)[1].isdigit():
                h, p = t.rsplit(":", 1); h = h.strip("[]")
                if h in ("", "0.0.0.0", "localhost", "::"): h = "127.0.0.1"
                if ":" not in h: mine.append({"host": h, "port": int(p), "secret": sec, "from": fp})
        secrets += [d for d in defaults if d not in secrets]
        mine += [{"sock": p, "secret": secrets[0], "from": "常见位置"} for p in socks]
        for c in mine:                     # 它自己配置里的密钥优先，再试它的其他密钥和默认密钥
            for sec in [c["secret"]] + [x for x in secrets if x != c["secret"]]:
                full.append(dict(c, secret=sec))
    for port in (9090, 9097, 9091):        # 常见端口：不知道是哪个软件的，只试默认密钥
        for sec in defaults: full.append({"host": "127.0.0.1", "port": port, "secret": sec, "from": "常见端口"})
    return full

def _curl(ep, path, timeout):
    target = ["--unix-socket", ep["sock"], f"http://localhost{path}"] if ep.get("sock") else [f"http://{ep['host']}:{ep['port']}{path}"]
    return subprocess.run(["curl", "-s", "-m", str(timeout), "--noproxy", "*", "-H", f"Authorization: Bearer {ep['secret']}"] + target,
                          capture_output=True, text=True).stdout

EP = None
def find_clash():
    """找到就返回接口信息，找不到返回 None（结果缓存）"""
    global EP
    if EP: return EP
    seen = set()
    for ep in clash_candidates():
        key = (ep.get("sock") or f"{ep.get('host')}:{ep.get('port')}", ep["secret"])
        if key in seen: continue
        seen.add(key)
        if ep.get("sock") and not os.path.exists(ep["sock"]): continue
        try:
            v = json.loads(_curl(ep, "/version", 2) or "null")
        except Exception:
            continue
        if isinstance(v, dict) and v.get("version"):
            EP = dict(ep, version=v.get("version"))
            return EP
    return None

def ep_desc(ep): return ep.get("sock") or f"{ep['host']}:{ep['port']}"

def api(path, timeout=4):
    ep = find_clash()
    if not ep: return None
    try:
        out = _curl(ep, path, timeout)
        return json.loads(out) if out else None
    except Exception:
        return None


def live_rules():
    """Clash 当前生效的规则（去掉在 Clash 里被临时停用的）"""
    return [r for r in (api("/rules", 8) or {}).get("rules") or [] if not (r.get("extra") or {}).get("disabled")]

def trace(resolve_ip=None, retry=False):
    if SIM:
        env = "CG_FAKE_TRACE_IP" if resolve_ip else "CG_FAKE_TRACE"
        if retry and os.environ.get(env + "_RETRY"): env += "_RETRY"      # 模拟“第二次测对了”
        ip, loc = (os.environ.get(env, "") + ",").split(",")[:2]
        return ip or None, loc or None
    cmd = ["curl", "-s", "-m", "10"]
    if resolve_ip: cmd += ["--resolve", f"claude.ai:443:{resolve_ip}"]
    out = subprocess.run(cmd + ["https://claude.ai/cdn-cgi/trace"], capture_output=True, text=True).stdout
    d = dict(l.split("=", 1) for l in out.splitlines() if "=" in l)
    return d.get("ip"), d.get("loc")

def _get_json(env, cmd):
    raw = os.environ.get(env, "") if SIM else subprocess.run(cmd, capture_output=True, text=True).stdout
    try: return json.loads(raw)
    except Exception: return None

def ipapi_raw(ip):
    """ip-api.com 的结果（没查到返回 None）。请求里只有这个 IP；模拟模式读 CG_FAKE_IPINFO"""
    a = _get_json("CG_FAKE_IPINFO", ["curl", "-s", "-m", "10", f"http://ip-api.com/json/{ip}?fields=status,country,countryCode,city,isp,org,as,mobile,proxy,hosting"])
    return a if isinstance(a, dict) and a.get("status") == "success" else None

def proxycheck_raw(ip):
    """proxycheck.io 对这个 IP 的结果（没查到返回 None）。模拟模式读 CG_FAKE_PROXYCHECK"""
    p = _get_json("CG_FAKE_PROXYCHECK", ["curl", "-s", "-m", "10", f"https://proxycheck.io/v2/{ip}?vpn=1&asn=1&risk=1"])
    return p.get(ip) if isinstance(p, dict) and p.get("status") in ("ok", "warning") and isinstance(p.get(ip), dict) else None

def lookup_ip(ip):
    """(ip-api 结果, proxycheck 结果)，查不到的是 None。purity、安装向导的节点体检共用"""
    return ipapi_raw(ip), proxycheck_raw(ip)

def purity(ip, node=None):
    """「2 检查当前连接纯净度.command」用：查出口 IP 的类型、代理标记、风险分，以及 Anthropic 会不会拒绝它。
    IP 信息查 ip-api.com 和 proxycheck.io（请求里只有节点的出口 IP）；Anthropic 那一项经 Clash 发出，
    调用方必须先确认保护程序判断为“已就绪”（Claude 的规则全部指向正确节点）"""
    a, p = lookup_ip(ip)
    if SIM: code = os.environ.get("CG_FAKE_API", "401")
    else:
        code = subprocess.run(["curl", "-s", "-o", "/dev/null", "-m", "15", "-w", "%{http_code}", "-H", "content-type: application/json",
                               "-d", "{}", "https://api.anthropic.com/v1/messages"], capture_output=True, text=True).stdout.strip()
    tty = sys.stdout.isatty()
    red = (lambda t: f"\033[1;31m{t}\033[0m") if tty else (lambda t: t)
    grn = (lambda t: f"\033[1;32m{t}\033[0m") if tty else (lambda t: t)
    TYPES = {"Residential": "家庭宽带", "Business": "企业宽带", "Wireless": "手机网络", "Hosting": "机房（数据中心）",
             "VPN": "VPN", "Education": "学校网络", "TOR": "Tor 出口"}
    severe, mild = [], []

    print(f"  出口 IP：{ip}")
    if a: print("  位置：" + " ".join(x for x in (COUNTRY.get(a.get("countryCode"), (a.get("country"),))[0], a.get("city")) if x))
    elif p and (p.get("isocode") or p.get("country")):   # ip-api 没查到时用 proxycheck 的
        print("  位置：" + " ".join(x for x in (COUNTRY.get(p.get("isocode"), (p.get("country"),))[0], p.get("city")) if x))
    who = (a or {}).get("isp") or (p or {}).get("provider")
    asn = (a or {}).get("as") or (p or {}).get("asn")
    if who: print("  运营商：" + who + (f"（{asn.split()[0]}）" if asn else ""))
    kind = TYPES.get((p or {}).get("type"), (p or {}).get("type"))
    hosting = bool((a or {}).get("hosting")) or (p or {}).get("type") == "Hosting"
    if hosting: kind = "机房（数据中心）"
    elif not kind and a: kind = "手机网络" if a.get("mobile") else "宽带"
    if kind: print(f"  IP 类型：{kind}")
    flagged = [n for n, v in (("ip-api", (a or {}).get("proxy")), ("proxycheck", (p or {}).get("proxy") == "yes")) if v]
    if a or p: print("  代理标记：" + ("被 " + "、".join(flagged) + " 标成代理/VPN" if flagged else "没有"))
    risk = (p or {}).get("risk")
    if risk is not None: print(f"  风险分：{risk}（0～100，越低越好；来自 proxycheck）")
    api_known = code in ("400", "401", "403")
    api = {"400": "没有拒绝", "401": "没有拒绝", "403": "拒绝了（地区不支持或被拉黑）"}.get(code, f"没测成（{'返回 ' + code if code and code != '000' else '没有响应'}）")
    print(f"  Anthropic：{api}")

    if code == "403": severe.append("Anthropic 拒绝了这个 IP，Claude 用不了")
    if hosting: severe.append("是机房 IP，很多人共用，最容易被风控")
    if hosting and node and audit.resident_kind(node) == "res":
        severe.append(f"节点「{node}」名字写着家宽/住宅，实测却是机房：名字和实际不符")
    if flagged: severe.append("被公开 IP 库标成了代理/VPN")
    if isinstance(risk, int) and risk >= 67: severe.append(f"风险分 {risk}，很高")
    elif isinstance(risk, int) and risk >= 34: mild.append(f"风险分 {risk}，中等")

    print()
    if severe:
        bar = red("!" * 60)
        print(bar)
        print(red("  ❌ 这个节点不干净："))
        for x in severe: print(red(f"     · {x}"))
        print(red("  强烈建议换掉：双击「切换节点.command」，换一个家宽节点后再检查一次。"))
        print(bar)
    elif not a and not p:
        print("  ⚠️  无法判断：IP 信息没查到（可能是网络问题），过一会儿再试。")
    elif mild:
        print("  ⚠️  一般：" + "；".join(mild) + "。能用，但有更干净的节点的话可以换。")
    elif not api_known:
        print("  ⚠️  无法完全判断：IP 信息看着没问题，但 Anthropic 那一项没测成，不知道它会不会拒绝。过一会儿再试。")
    else:
        only = "" if (a and p) else f"（{'proxycheck' if a else 'ip-api'} 这次没查到，只依据另一家）"
        print(grn(f"  ✅ 比较干净：不是机房 IP，没被标成代理，Anthropic 也没拒绝{only}。"))
    print("  查不到的：这个 IP 有多少人在共用、Anthropic 内部有没有标记过它。结果仅供参考。")

if "--purity" in sys.argv:
    _pa = sys.argv[sys.argv.index("--purity") + 1:]
    purity(_pa[0], _pa[1] if len(_pa) > 1 and not _pa[1].startswith("--") else None); sys.exit(0)

def yaml_get(text, key):
    m = re.search(rf"^{re.escape(key)}:\s*(.+)$", text, re.M)
    return m.group(1).strip().strip("'\"") if m else None

def resolve_node(name):
    seen = 0
    while seen < 6:
        p = api("/proxies/" + urllib.parse.quote(name, safe=""))
        if not p or not p.get("now"): return name
        name = p["now"]; seen += 1
    return name

# 节点名里常见的城市名
CITIES = {"KR": ["首尔", "Seoul", "春川", "Chuncheon", "釜山", "Busan"], "JP": ["东京", "Tokyo", "大阪", "Osaka", "埼玉"],
          "US": ["洛杉矶", "Los Angeles", "圣何塞", "San Jose", "硅谷", "Silicon Valley", "纽约", "New York", "西雅图", "Seattle",
                 "芝加哥", "Chicago", "达拉斯", "Dallas", "凤凰城", "Phoenix", "阿什本", "Ashburn", "弗吉尼亚", "Virginia"],
          "SG": ["狮城"], "GB": ["伦敦", "London"], "DE": ["法兰克福", "Frankfurt"], "NL": ["阿姆斯特丹", "Amsterdam"],
          "FR": ["巴黎", "Paris"], "AU": ["悉尼", "Sydney", "墨尔本", "Melbourne"], "CA": ["多伦多", "Toronto", "温哥华", "Vancouver"],
          "TW": ["台北", "Taipei", "新北", "彰化"], "HK": ["九龙", "新界"], "IN": ["孟买", "Mumbai"], "TR": ["伊斯坦布尔", "Istanbul"]}

# ---------- 选国家 ----------
# Claude 官方不提供服务的地区（以 Anthropic 官网“支持的国家和地区”为准）
UNSUPPORTED = {"CN", "HK", "MO", "RU", "BY", "IR", "KP", "SY", "CU"}
# 节点名里常见、但不是国家代码的两位字母（协议名、城市缩写等）
_CODE_SKIP = {"SS", "WS", "AI", "IP", "VM", "TG", "GO", "OK", "VL", "HY", "TV", "LA"}
_AIRPORTS = {"US": ["LA", "LAX", "SJC", "SFO", "SEA", "NYC", "JFK", "ORD", "DFW", "IAD", "PHX", "LAS"],
             "JP": ["NRT", "HND", "KIX", "TYO", "OSA"], "KR": ["ICN", "SEL"], "HK": ["HKG"], "TW": ["TPE"], "SG": ["SIN"],
             "GB": ["LHR", "LON"], "DE": ["FRA"], "NL": ["AMS"], "FR": ["CDG", "PAR"], "AU": ["SYD", "MEL"], "CA": ["YVR", "YYZ"]}

def claude_node_now():
    """Clash 里 Claude 当前走的节点（规则模式看 claude.ai 的规则，全局模式看 GLOBAL；规则指向策略组就顺着找到具体节点）。
    返回 (节点名, None)；读不到返回 (None, 原因)。--detect-node 和检查订阅共用"""
    if not find_clash(): return None, "没连上 Clash（没开，或找不到它的控制接口）"
    c = api("/configs") or {}
    if (c.get("mode") or "").lower() == "global":
        node = resolve_node("GLOBAL")
    else:
        node = None
        for r in live_rules():
            if "claude.ai" in (r.get("payload") or ""): node = resolve_node(r.get("proxy", "")); break
        if node is None: return None, "Clash 里没有 claude.ai 的规则"
    if not node: return None, "没读到节点名"
    return node, None

def claude_real_node():
    """同上，但 DIRECT/REJECT 不算节点（检查订阅用）"""
    n, why = claude_node_now()
    if n and n.upper() in ("DIRECT", "REJECT"): return None, f"Claude 现在走的是 {n.upper()}（不是节点）"
    return n, why

if "--detect-node" in sys.argv:
    # 给安装脚本用：Clash 里 Claude 当前走的策略
    _n, _ = claude_node_now()
    if _n: print(_n)
    sys.exit(0)

def _has_cjk(t): return re.search(r"[一-鿿]", t) is not None
def _word_in(word, text):
    """中文按子串；英文不分大小写、按整词（避免 Niger 命中 Nigeria、Sudan 命中 South Sudan）"""
    if _has_cjk(word): return word in text
    return re.search(rf"(?<![A-Za-z]){re.escape(word)}(?![A-Za-z])", text, re.I) is not None
# 名字从长到短匹配：“南苏丹”先于“苏丹”，“South Korea”先于“Korea”
_NAME_INDEX = sorted({(k, c) for c, (_, keys) in COUNTRY.items() for k in keys if len(k) > 2 or (_has_cjk(k) and len(k) >= 2)} |
                     {(k, c) for c, ks in CITIES.items() for k in ks}, key=lambda x: -len(x[0]))
def node_country(name):
    """从节点名猜国家：国旗 → 国家/城市名（中英文） → 机场代码 → 两位国家代码"""
    m = re.search(r"[\U0001F1E6-\U0001F1FF]{2}", name)
    if m: return "".join(chr(ord(ch) - 0x1F1E6 + 65) for ch in m.group(0))
    for k, c in _NAME_INDEX:
        if _word_in(k, name): return c
    for c, codes in _AIRPORTS.items():
        if any(re.search(rf"(?<![A-Za-z]){x}(?![A-Za-z])", name) for x in codes): return c
    # 英文代码写法：US-LA-01、[JP] Tokyo、HK_02 —— 取第一个独立的、不在排除表里的两位大写代码
    for tok in re.findall(r"(?<![A-Za-z])([A-Z]{2})(?![A-Za-z.])", name):
        if tok in COUNTRY and tok not in _CODE_SKIP: return tok
    return None

def sub_countries():
    """订阅里每个国家有几个节点"""
    px = (api("/proxies", 8) or {}).get("proxies", {})
    skip = {"Selector", "URLTest", "Fallback", "LoadBalance", "Relay", "Direct", "Reject", "Compatible", "Pass", "RejectDrop"}
    cnt = {}
    for n, v in px.items():
        if v.get("type") in skip: continue
        c = node_country(n)
        if c and c != "CN": cnt[c] = cnt.get(c, 0) + 1
    return dict(sorted(cnt.items(), key=lambda x: -x[1]))

def show_countries():
    cnt = sub_countries() if find_clash() else {}
    if cnt:
        main = {c: k for c, k in cnt.items() if k >= 2 and c not in UNSUPPORTED}
        rest = [c for c, k in cnt.items() if c not in main and c not in UNSUPPORTED]
        print(f"  你的订阅里的国家（括号里是节点数）：")
        items = [f"{c}={COUNTRY.get(c, (c,))[0]}({k})" for c, k in main.items()]
        for i in range(0, len(items), 6): print("    " + "  ".join(items[i:i + 6]))
        if rest: print(f"  另有 {len(rest)} 个国家只有 1 个节点（坏了没得换），没列出的也能输入")
        else: print("  没列出的国家也能输入")
    else:
        print("  （读不到订阅节点）例如：KR=韩国 JP=日本 US=美国 SG=新加坡 HK=中国香港 TW=中国台湾 GB=英国 DE=德国")

def verge_rules_file():
    """Clash Verge Rev 当前订阅的“规则增强”文件（prepend 规则写在这里）；找不到返回 None"""
    try:
        prof = open(f"{VERGE}/profiles.yaml", encoding="utf-8").read()
        cur = yaml_get(prof, "current")
        blk = prof[prof.index(f"uid: {cur}"):]
        blk = blk[:blk.find("\n- uid:")] if "\n- uid:" in blk else blk
        m = re.search(r"^\s+rules:\s*(\S+)", blk, re.M)
        p = f"{VERGE}/profiles/{m.group(1)}.yaml" if m else None
        return p if p and os.path.exists(p) else None
    except Exception:
        return None

if "--list-nodes" in sys.argv:
    # 给「切换节点.command」用：列出某国家的具体节点（每行：序号<TAB>节点名<TAB>备注）
    cc0 = sys.argv[sys.argv.index("--list-nodes") + 1].upper()
    find_clash()
    px = (api("/proxies", 8) or {}).get("proxies", {})
    skip = {"Selector", "URLTest", "Fallback", "LoadBalance", "Relay", "Direct", "Reject", "Compatible", "Pass", "RejectDrop"}
    nodes = [n for n, v in px.items() if v.get("type") not in skip and node_country(n) == cc0]
    for i, n in enumerate(nodes, 1):
        note = {"res": "名字写着家宽/住宅", "native": "名字写着原生"}.get(audit.resident_kind(n), "")
        print(f"{i}\t{n}\t{note}")
    sys.exit(0)

if "--switch-rules" in sys.argv:
    # 给「切换节点.command」用：把 Clash Verge 规则增强文件 prepend 里指向旧节点的规则改成新节点（先备份）
    i = sys.argv.index("--switch-rules"); old, new = sys.argv[i + 1], sys.argv[i + 2]
    rf = verge_rules_file()
    if not rf: print("NOFILE"); sys.exit(1)
    text = open(rf, encoding="utf-8").read()
    # 只改 Claude 的规则：Anthropic/Claude 的域名、网段、程序，以及登录验证码、付款这些和 Claude 一起生成的规则。
    # 别的规则哪怕也指向这个节点，也不动（那是你自己的安排）
    claude_keys = ["claude", "anthropic"] + [d.lower() for d in ANTHROPIC_DOMAINS] + \
                  [d.lower() for _, d, _ in CLAUDE_THIRD + SHARED_THIRD] + [c.split("/")[0].lower().rstrip(":0.") for _, c in ANTHROPIC_CIDRS]
    def is_claude_rule(ln):
        body = ln.lower().rsplit(",", 2)[0] if ln.rstrip().endswith((",no-resolve", ",no-resolve'", ',no-resolve"')) else ln.lower().rsplit(",", 1)[0]
        return any(k in body for k in claude_keys)
    lines, out, inpre, n = text.split("\n"), [], False, 0
    for ln in lines:
        if re.match(r"^prepend\s*:", ln): inpre = True
        elif re.match(r"^[^\s#-]", ln): inpre = False     # 顶格写的“- 规则”也算 prepend 里的
        if inpre and not ln.lstrip().startswith("#") and is_claude_rule(ln):
            for tail in ("'", '"', ""):
                q = (lambda x: x.replace("'", "''")) if tail == "'" else (lambda x: x)   # 单引号里的 ' 写成 ''
                for suf in (",no-resolve", ""):
                    o = f",{q(old)}{suf}{tail}"
                    if ln.rstrip().endswith(o):
                        ln = ln.rstrip()[: -len(o)] + f",{q(new)}{suf}{tail}"; n += 1; break
                else: continue
                break
        out.append(ln)
    if n == 0: print("NOMATCH\t" + rf); sys.exit(1)
    import shutil, time
    shutil.copy2(rf, rf + time.strftime(".bak.%Y%m%d-%H%M%S"))
    open(rf, "w", encoding="utf-8").write("\n".join(out))
    print(f"OK\t{rf}\t{n}")
    sys.exit(0)

if "--list-countries" in sys.argv:
    show_countries(); sys.exit(0)

def parse_country(text):
    """两位代码、中文名、英文名都可以；返回 (代码, 提示)"""
    t = text.strip().replace("　", "")
    if not t: return None, "没有输入"
    if re.fullmatch(r"[A-Za-z]{2}", t) and t.upper() in COUNTRY: return t.upper(), ""
    low = t.lower()
    exact = [c for c, (n, keys) in COUNTRY.items() if low in [k.lower() for k in keys + [n]]]
    if len(exact) == 1: return exact[0], ""
    part = [c for c, (n, keys) in COUNTRY.items() if any(low in k.lower() for k in keys + [n])]
    if len(part) == 1: return part[0], ""
    if part: return None, "有多个匹配：" + "、".join(f"{c}={COUNTRY[c][0]}" for c in part[:8]) + "，请输入更完整的名字或两位代码"
    return None, f"找不到“{t}”，请换个说法（如 韩国 / Korea / KR）"

if "--audit" in sys.argv:
    _cfg_cc = None
    try: _cfg_cc = json.load(open(os.path.join(HERE, "config.json"), encoding="utf-8")).get("expectedLoc")
    except Exception: pass
    sys.exit(audit.run(sys.argv, dict(
        current=claude_real_node(), proxycheck=proxycheck_raw,
        node_country=node_country, COUNTRY=COUNTRY, parse_country=parse_country, config_cc=_cfg_cc, apps=CLASH_APPS,
        sources=[f"{VERGE}/clash-verge.yaml", f"{VERGE}/config.yaml",
                 f"{HOME}/Library/Application Support/mihomo-party/work/config.yaml",
                 f"{HOME}/Library/Application Support/io.github.clash-nyanpasu/clash-config.yaml",
                 f"{HOME}/Library/Application Support/com.follow.clash/config.yaml"])))

cc = None
if "--country" in sys.argv:
    cc, why = parse_country(sys.argv[sys.argv.index("--country") + 1])
    if not cc: print(why, file=sys.stderr); sys.exit(1)
elif os.path.exists(os.path.join(HERE, "config.json")):
    try: cc = json.load(open(os.path.join(HERE, "config.json"), encoding="utf-8")).get("expectedLoc")
    except Exception: pass
if not cc or len(cc) != 2:
    print("让 Claude 固定从哪个国家/地区出去？推荐选你付款卡所在的国家。")
    show_countries()
    while True:
        cc, why = parse_country(input("  输入国家/地区（中文、英文或两位代码都行）："))
        if cc: break
        print("  " + why)
if cc in UNSUPPORTED:
    print(f"⚠️  {COUNTRY[cc][0]} 不在 Claude 官方支持的地区里，从这里出去照样会被拒绝或风控。请换一个（以 Anthropic 官网的支持地区列表为准）。", file=sys.stderr)
    sys.exit(1)
if "--validate" in sys.argv:
    print(cc); print(f"   → {flag(cc)} {COUNTRY[cc][0]}（{cc}）", file=sys.stderr); sys.exit(0)
cname, ckeys = COUNTRY.get(cc, (cc, [cc]))
print(f"\n目标：Claude 的全部流量都从 {flag(cc)} {cname}（{cc}）出去\n")


def finish_ai_only():
    """还没到规则那一步就停下时，也生成给 AI 的指令（只含前面这些步骤）"""
    tasks = [t for t in ai_tasks if t != "rules"]
    if not tasks: return
    doc = "# 给 AI 的设置指令（由 setup-check.py 生成，可直接发给 Claude Code 等 AI）\n\n" \
          "要求：不要替我输入密码；需要密码或在软件界面上点的步骤，告诉我点哪里，我自己操作。每步做完都验证，最后汇报改了什么、哪些没做成。\n\n" \
          "## 要做的事\n" + "\n".join(f"{i+1}. {t}" for i, t in enumerate(tasks)) + \
          f"\n{len(tasks)+1}. 做完后让我重新运行安装向导，它会继续检查并生成 Claude 的分流规则。\n"
    open(AI_OUT, "w", encoding="utf-8").write(doc)
    print(f"  已生成：{AI_OUT}（可以发给你的 AI）")

# ---------- 0. 代理软件 ----------
OTHER_PROXIES = ["Shadowrocket", "ClashX", "ClashX Pro", "ClashX Meta", "Surge", "Surge 5", "Stash", "Quantumult X",
                 "V2rayU", "V2RayX", "Mihomo Party", "FlClash", "Clash Nyanpasu", "Hiddify", "SFM", "Karing", "Loon", "Clash for Windows"]
def app_state(name):
    """返回 'running' / 'installed' / None"""
    if SIM:
        fake = os.environ.get("CG_FAKE_APPS", "")
        for item in fake.split(","):
            n, _, st = item.partition(":")
            if n == name: return st or "running"
        return None
    # 只算主程序（小组件、插件进程常驻但不代表软件开着）
    if subprocess.run(["pgrep", "-qf", f"/Applications/{name}.app/Contents/MacOS/"]).returncode == 0: return "running"
    return "installed" if os.path.isdir(f"/Applications/{name}.app") else None

print("1. 代理软件")
ep = find_clash()
clash_apps = {n: st for n in CLASH_APPS if (st := app_state(n))}
others = {n: st for n in OTHER_PROXIES if n not in CLASH_APPS and (st := app_state(n))}
for n, st in list(clash_apps.items()) + list(others.items()):
    print(f"  ·  发现 {n}（{'正在运行' if st == 'running' else '已安装，没在运行'}）")
if ep:
    ok(f"已连上 Clash 内核（版本 {ep.get('version')}，接口 {ep_desc(ep)}）")
elif others and not clash_apps:
    names = "、".join(others)
    bad(f"你用的是 {names}，本程序只支持 Clash 系的代理软件（推荐 Clash Verge Rev）",
        f"原因：保护程序要随时读取代理软件的“模式、规则、当前节点”，才能确认 Claude 走的是哪个节点。{names} 没有提供这种接口，\n"
        "程序没法确认，只能一律当作“不安全”把 Claude 关掉，所以装了也没法用\n"
        "办法：从官方地址下载 Clash Verge Rev：https://github.com/clash-verge-rev/clash-verge-rev/releases/latest ；再导入同一个机场订阅（机场后台一般都有“Clash 订阅链接”）\n"
        f"用 Clash Verge Rev 时把 {names} 退出，两个同时接管网络会冲突",
        f"我现在用 {names}，请帮我改用 Clash Verge Rev：怎么导入我机场的 Clash 订阅链接；需要输密码和在界面上点的步骤让我自己来。")
    print("\n换好之后再运行本向导。"); finish_ai_only(); sys.exit(1)
elif clash_apps:
    names = "、".join(clash_apps)
    bad(f"找到了 {names}，但连不上它的内核（没在运行，或者服务模式没装）",
        "先打开 Clash Verge（或你用的 Clash 客户端），确认能正常上网\n"
        "Clash Verge Rev：设置 → “服务模式”旁的安装按钮，输入密码。保护程序和 TUN 模式都依赖服务模式\n"
        "其他 Clash 客户端：在设置里打开“外部控制/External Controller”",
        "我的 Clash 客户端连不上内核控制接口，告诉我怎么安装 Clash Verge Rev 的服务模式（需要我输密码，你不要替我输），以及怎么确认它在运行。")
    print("\n处理好之后再运行本向导。"); finish_ai_only(); sys.exit(1)
else:
    bad("这台电脑上没有找到 Clash 代理软件",
        "从官方地址下载 Clash Verge Rev：https://github.com/clash-verge-rev/clash-verge-rev/releases/latest （别用网盘或别人转发的安装包）\n"
        "装好后：打开它 → 订阅 → 粘贴你机场的 Clash 订阅链接导入 → 设置里安装“服务模式”、打开“TUN 模式”",
        "帮我在 Clash Verge Rev 里导入机场订阅、安装服务模式、打开 TUN 模式（需要输密码和点界面的步骤告诉我，我自己来）。")
    print("\n装好之后再运行本向导。"); finish_ai_only(); sys.exit(1)
def connected_vpns():
    """系统里正处于“已连接”的 VPN（Shadowrocket、Surge、公司 VPN 等都会出现在这里；Clash 的 TUN 不在其中）"""
    if SIM: return [n for n, st in others.items() if st == "running"]
    out = subprocess.run(["scutil", "--nc", "list"], capture_output=True, text=True).stdout
    return [m.group(1) for line in out.splitlines() if "(Connected)" in line and (m := re.search(r'"([^"]+)"', line))]
vpns = connected_vpns()
idle_others = [n for n, st in others.items() if st == "running" and n not in vpns]
if idle_others:
    info(f"{'、'.join(idle_others)} 开着但没连 VPN，暂时不冲突；用 Clash 时最好把它们退出")
running_others = vpns
if running_others:
    ro = "、".join(running_others)
    bad(f"{ro} 的 VPN 正连着",
        f"两个代理会互相抢网络，Claude 可能被 {ro} 送走\n"
        f"完全退出 {ro}，并在 系统设置 → 通用 → 登录项 里关掉它的开机自启",
        f"我同时开着 Clash 和 {ro}，请告诉我怎么完全退出 {ro} 并取消它的开机自启（只告诉我点哪里，我自己操作）。")
verge = open(f"{VERGE}/verge.yaml", encoding="utf-8").read() if os.path.exists(f"{VERGE}/verge.yaml") else ""

# ---------- 2/3. TUN 与模式 ----------
print("2. TUN 与代理模式")
cfgs = api("/configs") or {}
tun_on = bool((cfgs.get("tun") or {}).get("enable"))
sysproxy = yaml_get(verge, "enable_system_proxy") == "true"
mode = (cfgs.get("mode") or "").lower()
if tun_on: ok("TUN 模式已开")
else:
    bad("TUN 模式没开" + ("（你只开了系统代理）" if sysproxy else ""),
        "Clash Verge → 设置 → 打开“TUN 模式”（会要密码）\n"
        "只开系统代理不够：Claude Code 不走系统代理，会直连",
        "在 Clash Verge Rev 里打开 TUN 模式（设置 → TUN 模式），需要密码时让我自己输。打开后用 Clash 的接口确认 tun.enable 为 true。")
if tun_on and sysproxy:
    info("系统代理也开着。开了 TUN 后系统代理可以关掉（设置 → 系统代理），避免重复处理；不关也不影响保护")
global_node = None
if mode == "rule": ok("规则模式")
elif mode == "global":
    global_node = resolve_node("GLOBAL")
    if node_country(global_node) == cc:
        ok(f"全局模式：所有流量都走「{global_node}」（{cname}）")
        warn("全局模式能用，但国内网站也全部绕到国外，慢；不小心切换全局节点，Claude 就跟着换国家",
             f"更推荐：切回“规则”模式，再按下面的规则让 Claude 固定走{cname}节点")
        ai_tasks.append("把 Clash Verge Rev 的代理模式从“全局”切回“规则”（首页或托盘菜单），然后再加下面的规则。")
    else:
        gc = COUNTRY.get(node_country(global_node) or "", ("未知国家",))[0]
        bad(f"全局模式：所有流量都走「{global_node}」（{gc}），不是{cname}",
            f"推荐：切回“规则”模式（首页或托盘菜单），再按下面的规则让 Claude 固定走{cname}节点\n"
            f"或者：继续用全局模式，但在“GLOBAL”里选一个{cname}节点（国内网站也会绕到国外，慢）",
            "把 Clash Verge Rev 的代理模式从“全局”切回“规则”（首页或托盘菜单），然后再加下面的规则。")
elif mode == "direct":
    bad("直连模式：所有流量都不走代理，Claude 会直接暴露真实 IP",
        "Clash Verge 首页（或托盘菜单）把模式切成“规则”",
        "把 Clash Verge Rev 的代理模式切到“规则”（rule）。")
else:
    bad(f"读不到代理模式（{mode or '空'}）", "确认 Clash 在运行")

# 没用「TUN + 规则」时醒目提示：新手最常见的是只开系统代理，或者开着全局模式
_red = (lambda t: f"\033[1;31m{t}\033[0m") if sys.stdout.isatty() else (lambda t: t)
if not tun_on or mode != "rule":
    _bar = _red("!" * 60)
    print(); print(_bar)
    print(_red("  ❌ 必须用「TUN 模式」+「规则模式」") if (not tun_on or mode not in ("rule", "global")) else _red("  ⚠️  强烈建议改用「TUN 模式」+「规则模式」"))
    if not tun_on:
        print(_red("     · TUN 没开：只开系统代理时，Claude Code 等程序不走代理，会直接用真实 IP 连 Anthropic"))
        print(_red("       → Clash Verge → 设置 → 打开「TUN 模式」（会要密码；先装好「服务模式」）"))
    if mode == "global":
        print(_red("     · 现在是全局模式：国内网站和 App 也全部绕到国外，慢、费流量；切一下全局节点 Claude 就跟着换国家"))
        print(_red("       → Clash Verge 首页（或菜单栏图标）把代理模式切到「规则」"))
    elif mode != "rule":
        print(_red("     · 现在不是规则模式：Claude 不会走代理"))
        print(_red("       → Clash Verge 首页（或菜单栏图标）把代理模式切到「规则」"))
    print(_red("     TUN + 规则：代理可以 24 小时开着，国内照常直连，只有 Claude 走你选的节点。"))
    print(_bar); print()

# ---------- 4. Claude 规则 ----------
print("3. Claude 分流规则")
rules = live_rules()
proxies = (api("/proxies", 8) or {}).get("proxies", {})
GROUP_TYPES = {"Selector", "URLTest", "Fallback", "LoadBalance", "Relay"}
AUTO_TYPES = {"URLTest", "Fallback", "LoadBalance"}

def norm(t): return t.replace("-", "").replace("_", "").lower()
def dom_match(host, typ, val):
    typ, val = norm(typ), val.strip().lower()
    if typ == "domain": return host == val
    if typ == "domainsuffix": return host == val or host.endswith("." + val)
    if typ == "domainkeyword": return val in host
    if typ == "domainregex":
        try: return re.search(val, host) is not None
        except re.error: return False
    return False
def maybe_has_claude(name):
    """规则集/GeoSite 名字看起来可能包含 Claude（AI 分流、“国外网站”“代理”之类）。和 main.swift 的 maybeHasClaude 保持一致"""
    n = name.lower()
    keys = ("claude", "anthropic", "openai", "chatgpt", "gemini", "!cn", "non-cn", "noncn", "not-cn", "proxy", "gfw",
            "global", "foreign", "overseas", "海外", "国外", "代理", "漏网", "智能", "人工")
    return any(k in n for k in keys) or re.search(r"(^|[^a-z])ai([^a-z]|$)", n) is not None

def or_parts(pl): return [(a, b.strip()) for a, b in re.findall(r"\(\s*([A-Za-z0-9-]+)\s*,\s*([^,()]+)\)", pl)]
def port_has(spec, port):
    for part in re.split(r"[/,]", spec):
        r = [int(x) for x in part.split("-") if x.strip().isdigit()]
        if (len(r) == 1 and r[0] == port) or (len(r) == 2 and r[0] <= port <= r[1]): return True
    return False
def catch_all(t, pl):
    """不看具体目标、会接住 Claude 几乎所有连接的规则：MATCH、整个 TCP、443 端口、0.0.0.0/0。和 main.swift 的 catchAllRule 一致"""
    p = pl.strip().lower()
    return t == "match" or (t == "network" and p == "tcp") or (t == "dstport" and port_has(p, 443)) or (t in ("ipcidr", "ipcidr6") and p.endswith("/0"))

def route(host):
    """模拟 mihomo 首条命中：返回 (规则描述, 目标策略, 是否确定)"""
    for r in rules:
        typ, pl, px = r.get("type", ""), r.get("payload", ""), r.get("proxy", "")
        t = norm(typ)
        if t in ("domain", "domainsuffix", "domainkeyword", "domainregex"):
            if dom_match(host, typ, pl): return f"{typ},{pl}", px, True
        elif t == "or":
            for st, sv in or_parts(pl):
                if dom_match(host, st, sv): return f"OR 组合规则（{st},{sv}）", px, True
        elif t in ("ruleset", "geosite"):
            if maybe_has_claude(pl):
                return f"{typ},{pl}（规则集，名字像 AI 分流，看不到内容，无法确认）", px, False
        elif catch_all(t, pl):
            return "MATCH 兜底（没有专门规则）" if t == "match" else f"MATCH 兜底（{typ},{pl} 接住了全部连接）", px, True
    return "没有规则", "DIRECT", True

import ipaddress
def route_cidr(cidr, good):
    """直接按 IP 连 Anthropic 某个网段时首条命中的规则：(描述, 策略, 种类) 种类 rule=专门规则 fallback=兜底 unsure=无法确认"""
    tg = ipaddress.ip_network(cidr, strict=False)
    for r in rules:
        typ, pl, px = r.get("type", ""), r.get("payload", ""), r.get("proxy", "")
        t = norm(typ)
        nets = [pl] if t in ("ipcidr", "ipcidr6") else [v for st, v in or_parts(pl) if norm(st) in ("ipcidr", "ipcidr6")] if t == "or" else []
        for n in nets:
            try: rn = ipaddress.ip_network(n.strip(), strict=False)
            except ValueError: continue
            if rn.version != tg.version or not rn.overlaps(tg): continue
            if rn.prefixlen <= tg.prefixlen: return f"{typ},{n.strip()}", px, "rule"
            if not good(px): return f"{typ},{n.strip()}（只盖住一部分）", px, "rule"
        if nets: continue
        if catch_all(t, pl): return ("MATCH 兜底" if t == "match" else f"{typ},{pl}（接住全部连接）"), px, "fallback"
        if t == "geoip" and pl.lower() not in ("cn", "lan", "private"): return f"{typ},{pl}（按国家分流，无法确认）", px, "unsure"
        if t == "ruleset" and maybe_has_claude(pl): return f"{typ},{pl}（规则集，看不到内容）", px, "unsure"
    return "没有规则", "DIRECT", "fallback"

def proc_match(t, pl, path):
    name = os.path.basename(path)
    try:
        if t in ("process", "processname"): return pl.lower() == name.lower()
        if t == "processpath": return pl.lower() == path.lower()
        if t == "processnameregex": return re.search(pl, name, re.I) is not None
        if t == "processpathregex": return re.search(pl, path, re.I) is not None
    except re.error: return False
    return False
def sample_path(prefix):
    """每个 Claude 程序位置造一个示例程序路径。和 main.swift 的 sampleClaudePath 一致"""
    if prefix.endswith(".app/"): return prefix + "Contents/MacOS/" + os.path.basename(prefix[:-1])[:-4]
    if prefix.endswith("/versions/"): return prefix + "2.1.0"
    if prefix.endswith(("/", "-")): return prefix + "2.1.0/claude"
    return prefix + "/2.1.0/claude"
def prefix_installed(prefix):
    """这台 Mac 上有没有装在这个位置的 Claude。和 main.swift 的 claudePrefixInstalled 一致"""
    if SIM: return prefix.startswith("/Applications/Claude.app/")
    if prefix.endswith("/"): return os.path.exists(prefix)
    d, head = os.path.split(prefix)
    try: return any(n.startswith(head) for n in os.listdir(d))
    except OSError: return False
def route_proc(path):
    """Claude 程序连一个没有专门规则的地址时首条命中的规则"""
    for r in rules:
        typ, pl, px = r.get("type", ""), r.get("payload", ""), r.get("proxy", "")
        t = norm(typ)
        if proc_match(t, pl, path) or (t == "or" and any(proc_match(norm(a), b, path) for a, b in or_parts(pl))):
            return f"{typ},{pl}", px, "rule"
        if catch_all(t, pl): return ("MATCH 兜底" if t == "match" else f"{typ},{pl}（接住全部连接）"), px, "fallback"
    return "没有规则", "DIRECT", "fallback"

def final_of(px): return px if px in ("DIRECT", "REJECT") else resolve_node(px)
def country_of(node): return node_country(node) == cc

hosts_result = []
for h, what, must in TEST_HOSTS:
    desc, px, sure = route(h)
    hosts_result.append((h, what, must, desc, px, final_of(px), sure))

# Anthropic 网段、Claude 程序：同样按首条命中模拟（MATCH 之后的不算、只盖住一部分的不算、排在前面送去别处的算冲突）
CORE_CIDRS = {"160.79.104.0/21", "2607:6bc0::/32"}   # 旧版本就要求的两个；之后新增的网段没规则时只提醒
def good_px(px): f = final_of(px); return f not in ("DIRECT", "REJECT") and country_of(f)
ip_checks = []    # (标签, 描述, 策略, 种类, 是否核心网段)
for t_, c in ANTHROPIC_CIDRS:
    d, px, k = route_cidr(c, good_px); ip_checks.append((f"IP 段 {c}", d, px, k, c in CORE_CIDRS))
proc_checks = []  # (程序名, 描述, 策略, 种类)
for x in _L["claudePaths"]:
    pre = x["prefix"].replace("{{HOME}}", HOME)
    d, px, k = route_proc(sample_path(pre))
    if k == "rule" and not good_px(px) and not prefix_installed(pre): k = "fallback"   # 没装的位置命中别的规则不要紧
    proc_checks.append((x["what"], d, px, k))

nodes_for = {}
for h, what, must, desc, px, fin, sure in hosts_result:
    if must: nodes_for.setdefault(fin, []).append(h)
for lab, d, px, k, core in ip_checks:
    if k == "rule": nodes_for.setdefault(final_of(px), []).append(lab)
for lab, d, px, k in proc_checks:
    if k == "rule": nodes_for.setdefault(final_of(px), []).append("程序 " + lab)

leaf = [n for n, v in proxies.items() if v.get("type") not in GROUP_TYPES | {"Direct", "Reject", "Compatible", "Pass", "RejectDrop"}]
in_country = [n for n in leaf if node_country(n) == cc]
resid = [n for n in in_country if audit.resident_kind(n)]   # 名字写着家宽/住宅/原生（名字不一定准，选好后会实测）
in_use = [n for n in nodes_for if n in in_country]
suggest = (in_use or resid or in_country or [None])[0]

if mode == "global":
    info("全局模式下规则不生效，跳过规则检查")
else:
    print("  每个地址实际会走哪里：")
    for h, what, must, desc, px, fin, sure in hosts_result:
        good = fin not in ("DIRECT", "REJECT") and country_of(fin) and sure and not desc.startswith("MATCH")
        mark = "✅" if good else ("❌" if must else "⚠️ ")
        via = f"「{px}」→「{fin}」" if px != fin else f"「{fin}」"
        print(f"   {mark} {h:<36} {what:<12} {via}   ← {desc}")
    def ip_bad_(x):    # 这个网段算不算问题：专门规则指向别处；核心网段没专门规则；新网段落到了别国节点
        lab, d, px, k, core = x; f = final_of(px)
        if k == "rule": return not good_px(px)
        return core or (f not in ("DIRECT", "REJECT") and not country_of(f))
    for x in ip_checks:
        lab, d, px, k, core = x; fin = final_of(px)
        mark = "✅" if k == "rule" and good_px(px) else ("❌" if ip_bad_(x) else "⚠️ ")
        print(f"   {mark} {lab:<36} {'':<12} 「{fin}」   ← {d}")
    for lab, d, px, k in proc_checks:
        if k != "rule": continue
        fin = final_of(px); mark = "✅" if good_px(px) else "❌"
        print(f"   {mark} 程序 {lab:<33} {'':<12} 「{fin}」   ← {d}")
    uncovered = [lab for lab, d, px, k in proc_checks if k != "rule"]
    if uncovered: info(f"这些程序位置没有专门规则（没装就不要紧）：{'、'.join(uncovered)}")

    must_bad = [x for x in hosts_result if x[2] and not (x[5] not in ("DIRECT", "REJECT") and country_of(x[5]) and x[6] and not x[3].startswith("MATCH"))]
    opt_bad = [x for x in hosts_result if not x[2] and not (country_of(x[5]) and x[6] and not x[3].startswith("MATCH"))]
    via_match = [x[0] for x in hosts_result if x[3].startswith("MATCH")]
    unsure = [x[0] for x in hosts_result if not x[6]]
    groups_used = sorted({x[4] for x in hosts_result if x[2] and not x[3].startswith("MATCH") and x[4] in proxies and proxies[x[4]].get("type") in GROUP_TYPES})
    match_group = next((x[4] for x in hosts_result if x[3].startswith("MATCH")), None)
    missing_ip = [x[0] for x in ip_checks if x[3] != "rule" and ip_bad_(x)]
    new_ip_missing = [x[0] for x in ip_checks if x[3] != "rule" and not ip_bad_(x)]
    missing_proc = not any(k == "rule" and good_px(px) for lab, d, px, k in proc_checks)
    ip_bad = [x[0] for x in ip_checks if x[3] == "rule" and ip_bad_(x)]
    proc_bad = [f"{lab}（{d} → {px}）" for lab, d, px, k in proc_checks if k == "rule" and not good_px(px)]

    if groups_used:
        auto = [g for g in groups_used if proxies[g].get("type") in AUTO_TYPES]
        print()
        print(f"  你用的是机场自带的分组 {'、'.join('「'+g+'」' for g in groups_used)}，问题是：")
        print("   · 域名通常不全，漏掉的会掉进兜底规则，可能直连")
        print("   · 和其他 AI 共用，节点会跟着别人换；订阅更新后规则也可能变")
        if auto: print(f"   · {'、'.join(auto)} 会自动换节点，出口国家随时会变（最危险）")
        print("  建议：开 TUN，在订阅最前面加自己的规则，直接指向一个具体节点。")
    why = []
    if must_bad: why.append(f"{len(must_bad)} 个 Claude 必需的地址没走{cname}节点或只靠兜底规则")
    if unsure: why.append("有的地址命中的是看不到内容的规则集，无法确认")
    if missing_ip: why.append("缺少 " + "、".join(missing_ip) + " 的规则")
    if ip_bad: why.append("Anthropic IP 段指向了别的国家")
    if missing_proc: why.append("缺少 Claude 程序规则")
    if proc_bad: why.append("排在前面的程序规则把 Claude 送去了别处：" + "、".join(proc_bad[:2]))
    if groups_used and any(proxies[g].get("type") in AUTO_TYPES for g in groups_used): why.append("用了会自动切换节点的策略组")
    real_nodes = {n for n in nodes_for if n not in ("DIRECT", "REJECT")}
    if len(real_nodes) > 1: why.append("Claude 的流量被分到了不同节点，出口不一致")
    if via_match and match_group:
        print(f"  另外 {len(via_match)} 个地址没有专门规则，掉进兜底「{match_group}」→「{final_of(match_group)}」"
              + ("，也就是直连" if final_of(match_group) == "DIRECT" else ""))
    if why:
        bad("Claude 规则不完整或不一致：" + "；".join(why),
            "把「给AI的设置指令（已填好）.md」里的规则加到 Clash Verge → 订阅 → 右键「编辑规则」的最前面，或者把这个文件发给 AI 让它改", "rules")
    elif groups_used:
        warn("现在出口是对的，但靠的是机场的分组，以后可能悄悄变",
             "建议按「给AI的设置指令（已填好）.md」改成自己的规则")
        ai_tasks.append("rules")
    else:
        ok(f"Claude 的全部必需地址、IP 段、程序都走同一个{cname}节点")
    if new_ip_missing and not why:
        warn("还没有 " + "、".join(x.replace("IP 段 ", "") for x in new_ip_missing) + " 的规则（清单新加的 Anthropic 网段）",
             "现在直连这些地址会被防火墙挡住，不会泄露；加上规则后，按 IP 连这些地址的请求才能正常走节点")
        if "rules" not in ai_tasks: ai_tasks.append("rules")
    if opt_bad and not why:
        warn("登录验证码、付款页面的地址没走" + cname + "（" + "、".join(x[0] for x in opt_bad) + "）",
             "登录、付款时它们也会看到你的 IP，建议加上（别的网站的验证码和付款也会走这个节点）")
        if "rules" not in ai_tasks: ai_tasks.append("rules")

# ---------- Claude Code 是怎么装的 ----------
def claude_code_installs():
    """找出命令行里所有的 claude，判断是哪种安装方式"""
    fake = os.environ.get("CG_FAKE_CLAUDE")
    if SIM: paths = [p for p in (fake or "").split(",") if p]
    else:
        try: paths = subprocess.run(["/bin/zsh", "-lc", "which -a claude"], capture_output=True, text=True, timeout=15).stdout.split()
        except Exception: paths = []
    prefixes = [x["prefix"].replace("{{HOME}}", HOME) for x in _L["claudePaths"]]
    res = []
    for p in dict.fromkeys(paths):
        rp = p if SIM else os.path.realpath(p)
        if "node_modules/@anthropic-ai/claude-code" in rp: kind = "npm"
        elif any(rp.startswith(x) for x in prefixes): kind = "ok"
        else: kind = "unknown"
        res.append((p, rp, kind))
    return res

cc_list = claude_code_installs()
if cc_list:
    print("   Claude Code（命令行）：")
    for p, rp, kind in cc_list:
        if kind == "ok":
            print(f"   ✅ {p} → {rp}（官方安装或 Homebrew，程序规则和保护程序都管得到）")
        elif kind == "npm":
            print(f"   ⚠️  {p} → {rp}（npm 安装）")
        else:
            print(f"   ⚠️  {p} → {rp}（不认识的安装位置）")
    if any(k == "npm" for _, _, k in cc_list):
        warn("你的 Claude Code 是用 npm 装的",
             "npm 版是由 node 运行的，Clash 的程序规则认不出它（按 node 匹配会把你所有 node 程序都送去国外）；保护程序能认出它，断连时会关掉\n"
             "它仍然受“域名规则 + 防火墙”保护：走 Clash 时按域名去对的节点，Clash 出问题时直连会被防火墙挡住\n"
             "更稳妥：在终端运行  claude install  换成官方安装版，确认能用后再运行  npm uninstall -g @anthropic-ai/claude-code")
        ai_tasks.append("我的 Claude Code 是 npm 装的，请帮我在终端运行 `claude install` 换成官方安装版，确认新版能用后再 `npm uninstall -g @anthropic-ai/claude-code` 删掉旧版。")
    if any(k == "unknown" for _, _, k in cc_list):
        unk = [rp for _, rp, k in cc_list if k == "unknown"]
        warn("有 claude 命令装在不认识的位置：" + "、".join(unk),
             "程序规则和保护程序都认不出它，只能靠域名规则和防火墙保护\n"
             "把它所在的文件夹加进「程序文件/claude-list.json」的 claudePaths，再重新运行安装向导")

# ---------- 5. 实测出口 ----------
print("4. 实测出口（经 Clash，不直连）")
bad_exit_nodes = set()      # 名字写对、实测国家不对的节点
ip1 = loc1 = None
# 只有确定这次测试请求会走目标国家的节点才测：规则没配好时去测，请求会用真实 IP 或别国 IP 连到 Anthropic
def _to_country(fin, sure=True): return sure and fin not in ("DIRECT", "REJECT") and country_of(fin)
if mode == "global":
    safe_dom = safe_ip = bool(global_node) and node_country(global_node) == cc
elif mode == "rule":
    _ca = next((x for x in hosts_result if x[0] == "claude.ai"), None)
    safe_dom = bool(_ca) and _to_country(_ca[5], _ca[6])
    _ipr = next((x for x in ip_checks if x[0] == "IP 段 160.79.104.0/21"), None)
    safe_ip = _ipr is not None and _ipr[3] == "rule" and good_px(_ipr[2])
else:
    safe_dom = safe_ip = False
if not tun_on:
    info("TUN 没开，跳过实测（避免直连暴露 IP）")
elif not (safe_dom or safe_ip):
    info(f"Claude 的规则还没确定指向{cname}节点，跳过实测（测试请求也会被 Anthropic 看到 IP）。按上面改好后重新检测")
else:
    tests = []      # (标签, 测试函数, 这次请求实际走的节点)
    if safe_dom:
        tests.append(("按域名访问（Claude 正常使用）", lambda retry=False: trace(retry=retry), global_node if mode == "global" else _ca[5]))
    else: info(f"按域名访问：claude.ai 的规则还没确定指向{cname}节点，跳过")
    if safe_ip:
        tests.append(("按 IP 访问（DNS 有缓存的程序）", lambda retry=False: trace("160.79.104.10", retry=retry), global_node if mode == "global" else final_of(_ipr[2])))
    else: info(f"按 IP 访问：Anthropic IP 段的规则还没指向{cname}节点，跳过")
    good_exits = []     # (节点, 出口 IP)
    for label, fn, via in tests:
        ip, loc = fn()
        retried = False
        if ip and loc != cc:       # 第一次不对：隔几秒再测一次，节点偶尔会临时跳一下
            if not SIM: time.sleep(5)
            ip, loc = fn(retry=True); retried = True
        if not ip: bad(f"{label}：请求失败", "检查节点是否可用")
        elif loc == cc:
            ok(f"{label}：{ip}（{cname}）")
            if retried: info("节点刚才跳过一次（第一次测的不是" + cname + "），第二次是对的。保护程序会自动复测；老是这样就换个节点")
            good_exits.append((via, ip))
        else:
            cn = COUNTRY.get(loc, (loc,))[0]
            if via in bad_exit_nodes: info(f"{label}：同一个节点，同样不对（{cn}）"); continue
            bad_exit_nodes.add(via)
            vn = node_country(via)
            written = COUNTRY.get(vn, (vn or cname,))[0] if vn else cname
            if mode == "global":
                bad(f"全局模式下所有流量都走全局节点「{via}」，名字写的是{written}，实测出口在{cn}。是节点名和实际不符。",
                    f"在 Clash 的“GLOBAL”里换一个{cname}节点再试。这个订阅的其他节点也要留意，可以双击「3 检查订阅靠不靠谱.command」全部查一遍。",
                    f"Clash 的全局节点「{via}」名字写{written}、实际出口在{cn}。请帮我在 GLOBAL 里换一个{cname}节点，换完重新运行安装向导（需要在界面上点的步骤告诉我，我自己来）。")
            else:
                bad(f"节点「{via}」名字写的是{written}，实测出口在{cn}。你的规则没有错，是节点名和实际不符。",
                    "换一个节点再试。这个订阅的其他节点也要留意，可以双击「3 检查订阅靠不靠谱.command」全部查一遍。",
                    f"节点「{via}」名字写{written}、实际出口在{cn}（规则没错）。请帮我把 Claude 规则里的这个节点换成订阅里另一个{cname}节点（先备份规则文件），换完重新运行安装向导。")
    # 出口国家对了：每个实际用到的节点都体检一次（IP 类型、代理标记、风险分）。不拦安装，只提醒
    seen_nodes = set()
    for via, ip in good_exits:
        if via in seen_nodes: continue
        seen_nodes.add(via)
        a, p = lookup_ip(ip)
        zh = lambda c: COUNTRY.get(c, (c or "未知",))[0]
        level, why = audit.check_node(via, node_country(via), cc, a, p)
        if level == "ok":
            audit.render_node(via, node_country(via), cc, a, p, ip, zh, out=print)
        elif level == "unknown":
            info(f"节点「{via}」这次没查到这个 IP 的类型和风险，没法体检（不影响安装，过一会儿再试）")
        else:
            audit.render_node(via, node_country(via), cc, a, p, ip, zh, out=print, verdict_line=False)
            warn(f"节点「{via}」{'名不副实' if level == 'bad' else '风险偏高'}，建议换（上面是原因）",
                 "不影响安装；机房 IP 和被标成代理的 IP 更容易被风控。可以换一个节点，或双击「3 检查订阅靠不靠谱.command」看看这个订阅整体怎么样")

# ---------- 候选节点 ----------
print(f"5. 你的订阅里{cname}的节点")
if bad_exit_nodes:          # 刚实测出名不副实的节点，不再推荐它
    suggest = next((n for n in in_use + resid + in_country if n not in bad_exit_nodes), None)
if in_country:
    for n in in_country[:12]:
        print(f"     {'⭐' if n == suggest else '  '} {n}{'（刚才实测国家不对，别选）' if n in bad_exit_nodes else '（名字写着家宽，选好后会实测）' if n in resid else ''}")
    if suggest: info(f"⭐ = 推荐：{'你现在 Claude 用的就是它，保持不变（换节点会换出口 IP）' if suggest in nodes_for else ('名字写着家宽的更可能是家庭 IP，但名字不一定准，选好后会实测' if suggest in resid else '订阅里没有写“家宽/住宅”的节点，任选一个，选定后别再换')}")
else:
    bad(f"订阅里找不到{cname}的节点", f"换一个有{cname}节点的订阅，或者改用和节点国家一致的付款卡")

# ---------- 结论与 AI 指令 ----------
node_for_ai = None
if mode != "global":
    good = sorted([n for n in nodes_for if country_of(n) and n not in bad_exit_nodes], key=lambda n: -len(nodes_for[n]))
    node_for_ai = good[0] if good else (suggest if suggest not in bad_exit_nodes else next((n for n in in_country if n not in bad_exit_nodes), None))   # 已经在用的正确节点优先，保持出口 IP 不变
else:
    node_for_ai = suggest
rules_file = None
try:
    prof = open(f"{VERGE}/profiles.yaml", encoding="utf-8").read()
    cur = yaml_get(prof, "current")
    blk = prof[prof.index(f"uid: {cur}"):]
    blk = blk[:blk.find("\n- uid:")] if "\n- uid:" in blk else blk
    m = re.search(r"^\s+rules:\s*(\S+)", blk, re.M)
    rules_file = f"{VERGE}/profiles/{m.group(1)}.yaml" if m else None
except Exception:
    pass

print()
if not problems and not ai_tasks:
    if warns: print(f"✅ 可以安装：Claude 的流量都从{cname}出去。但有 {len(warns)} 条提醒，先看看上面的 ⚠️ 再决定要不要换节点。")
    else: print(f"🎉 全部通过：Claude 的流量都从{cname}出去。")
    if os.environ.get("CG_WIZARD"):
        pass
    elif not os.path.exists("/usr/local/libexec/claude-guard"):
        print(f"   下一步安装保护程序：sudo bash \"{HERE}/install.sh\"")
    else:
        print(f"   保护程序已安装，自检：bash \"{HERE}/verify.sh\"")
    sys.exit(0)

if problems: print(f"共 {len(problems)} 项要处理：照上面的 → 改，或者把下面这个文件发给 AI 让它改。")
else: print(f"✅ 可以安装（出口是{cname}），另有 {len(warns)} 条建议，想改可以把下面这个文件发给 AI。")
n = node_for_ai or "（填你选的节点名）"
nq = n.replace("'", "''")   # 规则用单引号括起来，节点名里的 ' 要写成 ''
prepend = ["# Anthropic 自己的全部域名 + Claude 的遥测、官网 CDN",
           f"'OR,({','.join([f'(DOMAIN-SUFFIX,{d})' for d in ANTHROPIC_DOMAINS] + [f'({t},{d})' for t, d, _ in CLAUDE_THIRD])}),{nq}'",
           "# 登录验证码（hCaptcha、Cloudflare）和付款（Stripe）：登录、付款时也会看到 IP（别的网站的验证码/付款也会走这个节点）",
           f"'OR,({','.join(f'({t},{d})' for t, d, _ in SHARED_THIRD)}),{nq}'",
           "# Anthropic 的 IP 段：DNS 缓存了真实 IP、直接按 IP 连接的程序"]
prepend += [f"'{t},{c},{nq},no-resolve'" for t, c in ANTHROPIC_CIDRS]
prepend += ["# Claude 的程序：Claude Code 命令行等不一定带域名"]
prepend += [f"'PROCESS-PATH-REGEX,{p},{nq}'" for p in CLAUDE_PATHS]
other = [t for t in ai_tasks if t != "rules"]
if os.path.basename(HERE) == "程序文件":
    last_step = "让我回到「1 开始安装.command」窗口按回车重新检测，通过后它会继续安装拦截程序。"
else:
    last_step = "让我运行 sudo bash \"" + os.path.join(HERE, "install.sh") + "\" 安装保护程序。"
steps = list(other)
if "rules" in ai_tasks:
    steps.append(f"""把下面这些规则加到当前订阅的规则增强文件 `{rules_file or '（Clash Verge 数据目录下 profiles.yaml 里 current 订阅的 option.rules 对应的 profiles/<uid>.yaml；其他 Clash 客户端写进它的“覆写/规则”里最前面）'}` 的 `prepend:` 最前面（已有同样的就不重复加；prepend 里如果已有 Claude 相关、但指向别的节点的规则，改成这个节点，不要留两套）：
```yaml
prepend:
{chr(10).join(('  ' + x) if x.startswith('#') else ('  - ' + x) for x in prepend)}
```
   说明：直接写具体节点名，不要写“海外AI”之类的策略组（组里的节点会被换、会自动切换）。域名一个都不要删。
   如果订阅里已有指向别的组/节点的 Claude 规则，不用删：写在 prepend 最前面的规则优先生效。""")
    steps.append("改完让我让规则生效：Clash Verge → 订阅 → 右键当前订阅 →「编辑规则」→ 什么都不改直接点「保存」。注意不是点订阅卡片上的刷新/更新按钮（那只会重新下载订阅，不会应用规则）。")
steps.append(f"""验证：
   - `python3 "{os.path.join(HERE, 'setup-check.py')}" --country {cc}` 没有 ❌
   - 规则：Clash 内核的 /rules 接口（{ep_desc(EP) if EP else "Clash 的控制接口"}）里，Claude 相关的第一条规则都指向「{n}」""")
steps.append(f"全部通过后，{last_step}" if problems else "改完后可以随时重新双击「1 开始安装.command」检查一遍（已装好的保护程序不受影响）。")
doc = f"""# 给 AI 的设置指令（由 setup-check.py 生成，可直接发给 Claude Code 等 AI）

请帮我设置这台 Mac 上的 Clash，让 Claude 的全部流量都从 {cname}（{cc}）的节点「{n}」出去。出口国家要固定在{cname}，不要变。

要求：
- 先备份再改，改动只加在规则文件的最前面（prepend），不要删我原有的规则。
- 不要替我输入密码；需要密码或需要在软件界面上点的步骤，告诉我点哪里，我自己操作。
- 每一步做完都验证，最后汇报改了什么、哪些没做成。

## 要做的事
{chr(10).join(f"{i+1}. {t}" for i, t in enumerate(steps))}
"""
open(AI_OUT, "w", encoding="utf-8").write(doc)
print(f"  已生成：{AI_OUT}")
sys.exit(2 if problems else 0)   # 只有建议、没有 ❌ 时可以继续安装
