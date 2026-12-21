// claude-guard：Clash（TUN + 规则 + 指定节点）没就绪时，阻止 Claude 联网——直接结束 Claude 进程。
// 以系统级 LaunchDaemon 运行，开机即启动，早于任何登录项和被恢复的 App。
//
// 用法：
//   claude-guard <config.json>            常驻运行
//   claude-guard <config.json> --once     跑一轮全部检查，打印结果后退出（测试用）
import Foundation
import Darwin
import Network

// MARK: - 配置

let appVersion = "1.2.8"   // 和「程序文件/VERSION」保持一致

struct Config: Codable {
    var dryRun: Bool                 // true = 只记录和提醒，不结束进程
    var expectedNode: String         // Claude 规则必须指向的节点
    var expectedLoc: String          // 出口地区，如 "KR"
    var allowedIPs: [String]         // 为空 = 只看地区；非空 = IP 也必须在列表里
    var tunAddress: String           // TUN 网卡地址
    var mihomoSocket: String
    var mihomoSecret: String
    var userUID: Int                 // 发通知用的用户
    var claudePathPrefixes: [String] // 属于 Claude 的可执行文件路径前缀
    var excludeSubstrings: [String]  // 不结束的进程（如更新程序 ShipIt）
    var procIntervalMs: Int
    var clashIntervalSec: Int
    var rulesIntervalSec: Int
    var exitIntervalSec: Int
    var logPath: String
    // ---- 以下为可选项（旧配置没有也能运行）----
    var paused: Bool?                  // true = 暂停全部保护（出国直连时用）
    var firewall: Bool?                // 是否启用 pf 防火墙拦截（默认 true）
    var blockCIDRs: [String]?          // 固定拦截的网段（Anthropic 自有）
    var blockDomains: [String]?        // 定期解析、把 IP 补进拦截表的域名
    var notReadyProcIntervalMs: Int?   // 未就绪时的检查间隔（默认 100）
    var statePath: String?             // 保存 pf 令牌和解析缓存的目录
    var blockLogPath: String?          // 拦截记录文件（放在 Claude 的日志文件夹里）
    var requiredHosts: [String]?       // 必须由 Claude 规则送到指定节点的域名（来自 claude-list.json）
    var claudeArgSubstrings: [String]? // node/bun 运行的 Claude Code（npm 版）：命令行参数里含这些字样就算 Claude
}

let args = CommandLine.arguments
if args.contains("--version") { print(appVersion); exit(0) }
guard args.count >= 2 else {
    FileHandle.standardError.write("用法: claude-guard <config.json> [--once|--cleanup]\n".data(using: .utf8)!)
    exit(2)
}
let configPath = args[1]
let onceMode = args.contains("--once")
let cleanupMode = args.contains("--cleanup")

func loadConfig() -> Config? {
    guard let d = FileManager.default.contents(atPath: configPath) else { return nil }
    return try? JSONDecoder().decode(Config.self, from: d)
}
guard var cfg = loadConfig() else {
    FileHandle.standardError.write("读取配置失败: \(configPath)\n".data(using: .utf8)!)
    exit(2)
}
if args.contains("--check-config") { print("配置可以读取"); exit(0) }   // 安装/更新时先用新程序检查新配置，再替换
var configMTime = (try? FileManager.default.attributesOfItem(atPath: configPath)[.modificationDate] as? Date) ?? nil

let queue = DispatchQueue(label: "claude-guard")

// MARK: - 日志

let tsFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

var logPermsFixed = false
func log(_ msg: String) {
    let line = "\(tsFormatter.string(from: Date())) \(cfg.dryRun ? "[演练] " : "")\(msg)\n"
    if onceMode { print(line, terminator: ""); return }
    let path = cfg.logPath
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if let attr = try? FileManager.default.attributesOfItem(atPath: path),
       let size = attr[.size] as? Int, size > 5_000_000 {
        try? FileManager.default.removeItem(atPath: path + ".1")
        try? FileManager.default.moveItem(atPath: path, toPath: path + ".1")
    }
    if !FileManager.default.fileExists(atPath: path) {
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o640])
        logPermsFixed = false
    }
    // 运行日志里有出口 IP：只给 root 和管理员组读（「检查状态」以管理员身份读得到），其他账户读不到
    if !logPermsFixed && getuid() == 0 { for f in [path, path + ".1"] { chown(f, 0, 80); chmod(f, 0o640) }; logPermsFixed = true }
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    }
}

// MARK: - 通知（限频）

var lastNotify: [String: Date] = [:]

func notify(_ title: String, _ body: String, key: String, minInterval: TimeInterval = 60) {
    if onceMode { return }
    if let t = lastNotify[key], Date().timeIntervalSince(t) < minInterval { return }
    lastNotify[key] = Date()
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    let script = "display notification \"\(esc(body))\" with title \"\(esc(title))\""
    let p = Process()
    if getuid() == 0 {
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["asuser", String(cfg.userUID), "/usr/bin/osascript", "-e", script]
    } else {
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
    }
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

// MARK: - 检查 1：TUN 网卡

/// 返回持有该 IPv4 地址的网卡名（如 utun1024），没有则 nil
func tunInterface(_ target: String) -> String? {
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
    defer { freeifaddrs(ifap) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
               String(cString: host) == target {
                return String(cString: cur.pointee.ifa_name)
            }
        }
        p = cur.pointee.ifa_next
    }
    return nil
}
func hasIPv4(_ target: String) -> Bool { tunInterface(target) != nil }

// MARK: - 检查 2/3：通过本机 Unix socket 读 mihomo

// MARK: - 连接 Clash（mihomo）内核：自动发现用户电脑上的接口和密钥

/// 一个 Clash 控制接口：unix socket 或 本机 TCP 端口
struct MihomoEP: Equatable {
    var sock = ""          // unix socket 路径（非空则用它）
    var host = ""          // TCP 地址
    var port: UInt16 = 0
    var secret = ""
    var from = ""          // 从哪里发现的（写日志用）
    var desc: String { sock.isEmpty ? "\(host):\(port)" : sock }
}
var mihomo = MihomoEP()
var lastDiscover = Date.distantPast

func userHome() -> String {
    if let pw = getpwuid(uid_t(cfg.userUID)), let d = pw.pointee.pw_dir { return String(cString: d) }
    return "/Users/\(cfg.userUID)"
}

/// 发一个 GET，返回 (状态码, 正文)
func mihomoRaw(_ ep: MihomoEP, _ path: String, timeoutSec: Int = 3) -> (Int, Data)? {
    let fd: Int32
    if !ep.sock.isEmpty {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
    } else {
        fd = socket(AF_INET, SOCK_STREAM, 0)
    }
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var nosig: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
    var ok = false
    if !ep.sock.isEmpty {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(ep.sock.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in pathBytes.enumerated() { buf[i] = b }
            buf[pathBytes.count] = 0
        }
        ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
    } else {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = ep.port.bigEndian
        guard inet_pton(AF_INET, ep.host, &addr.sin_addr) == 1 else { return nil }
        ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
    guard ok else { return nil }
    // HTTP/1.0：服务端不会用 chunked 编码，读到连接关闭即为完整响应
    let req = "GET \(path) HTTP/1.0\r\nHost: localhost\r\nAuthorization: Bearer \(ep.secret)\r\n\r\n"
    let reqBytes = Array(req.utf8)
    var sent = 0
    while sent < reqBytes.count {
        let n = reqBytes[sent...].withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
        if n <= 0 { return nil }
        sent += n
    }
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buf, buf.count)
        if n > 0 { data.append(buf, count: n) } else { break }
        if data.count > 50_000_000 { return nil }
    }
    guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(decoding: data[..<sep.lowerBound], as: UTF8.self)
    guard head.hasPrefix("HTTP/1."), let code = Int(head.split(separator: " ").dropFirst().first ?? "") else { return nil }
    return (code, Data(data[sep.upperBound...]))
}

func mihomoGet(_ path: String, timeoutSec: Int = 3) -> Any? {
    if mihomo.sock.isEmpty && mihomo.port == 0 { return nil }
    guard let (code, body) = mihomoRaw(mihomo, path, timeoutSec: timeoutSec), code == 200 else { return nil }
    return try? JSONSerialization.jsonObject(with: body)
}

/// 读 mihomo 配置文件里的顶层键（够用的简易 YAML 读取）
func yamlTop(_ text: String, _ key: String) -> String? {
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) where line.hasPrefix(key + ":") {
        var v = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
        if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]) }
        v = v.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
        return v
    }
    return nil
}

/// 候选接口：各种 Clash 客户端（Clash Verge Rev、Mihomo Party、ClashX Meta、FlClash……）的配置文件 + 常见固定位置
func mihomoCandidates() -> [MihomoEP] {
    let home = userHome(), uid = cfg.userUID
    let verge = "\(home)/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
    // 每个客户端：它的配置文件、它的常见接口位置。某个软件的密钥只发给这个软件自己的接口，不拿去别的接口挨个试
    let clients: [(files: [String], socks: [String])] = [
        (["\(verge)/clash-verge.yaml", "\(verge)/config.yaml"],
         ["/var/run/clash-verge-service/users/\(uid)/verge-mihomo.sock", "/tmp/verge/verge-mihomo.sock", "/tmp/verge-mihomo.sock", "/var/tmp/verge/verge-mihomo.sock"]),
        (["\(home)/Library/Application Support/mihomo-party/work/config.yaml"], ["\(home)/Library/Application Support/mihomo-party/mihomo-party.sock"]),
        (["\(home)/Library/Application Support/io.github.clash-nyanpasu/clash-config.yaml"], []),
        (["\(home)/Library/Application Support/com.follow.clash/config.yaml"], []),
        (["\(home)/.config/clash.meta/config.yaml", "\(home)/.config/mihomo/config.yaml", "\(home)/.config/clash/config.yaml"], []),
    ]
    let defaults = ["set-your-secret", ""]   // 客户端公开的默认密钥，不算机密
    var out: [MihomoEP] = []
    if cfg.mihomoSocket != "auto" && !cfg.mihomoSocket.isEmpty {
        out.append(MihomoEP(sock: cfg.mihomoSocket, secret: cfg.mihomoSecret == "auto" ? "" : cfg.mihomoSecret, from: "配置文件指定"))
    }
    for c in clients {
        var secrets: [String] = [], mine: [MihomoEP] = []
        for f in c.files {
            guard let text = try? String(contentsOfFile: f, encoding: .utf8) else { continue }
            let dir = (f as NSString).deletingLastPathComponent
            let sec = yamlTop(text, "secret") ?? ""
            if !secrets.contains(sec) { secrets.append(sec) }
            if var u = yamlTop(text, "external-controller-unix"), !u.isEmpty {
                if !u.hasPrefix("/") { u = dir + "/" + u }
                mine.append(MihomoEP(sock: u, secret: sec, from: f))
            }
            if let t = yamlTop(text, "external-controller"), !t.isEmpty, let i = t.lastIndex(of: ":"), let port = UInt16(t[t.index(after: i)...]) {
                var h = String(t[..<i]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                if h.isEmpty || h == "0.0.0.0" || h == "localhost" || h == "::" { h = "127.0.0.1" }
                if h.contains(":") == false { mine.append(MihomoEP(host: h, port: port, secret: sec, from: f)) }
            }
        }
        for d in defaults where !secrets.contains(d) { secrets.append(d) }
        for p in c.socks { mine.append(MihomoEP(sock: p, secret: secrets[0], from: "常见位置")) }
        // 同一个软件的接口：它自己配置里的密钥优先，再试它的其他密钥和默认密钥
        for e in mine {
            out.append(e)
            for sec in secrets where sec != e.secret { var x = e; x.secret = sec; out.append(x) }
        }
    }
    // 常见端口：不知道是哪个软件的，只试默认密钥
    for port: UInt16 in [9090, 9097, 9091] {
        for sec in defaults { out.append(MihomoEP(host: "127.0.0.1", port: port, secret: sec, from: "常见端口")) }
    }
    return out
}

/// 依次试候选接口，用 /version 确认是 mihomo（Clash Meta）内核。成功返回 true
@discardableResult
func discoverMihomo(reason: String) -> Bool {
    lastDiscover = Date()
    groupCache.removeAll()
    var tried = Set<String>()
    for ep in mihomoCandidates() {
        let key = ep.desc + "|" + ep.secret
        if tried.contains(key) { continue }
        tried.insert(key)
        if !ep.sock.isEmpty && !FileManager.default.fileExists(atPath: ep.sock) { continue }
        guard let (code, body) = mihomoRaw(ep, "/version", timeoutSec: 1), code == 200,
              let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any], o["version"] != nil else { continue }
        if ep != mihomo {
            mihomo = ep
            log("已连接 Clash 内核：\(ep.desc)（\(reason)，版本 \(o["version"] ?? "?")）")
        }
        return true
    }
    return false
}

// MARK: - 检查 4：实测出口（只在本地检查全部通过时才做，避免自己直连泄露）

func exitTrace(_ done: @escaping (_ ip: String?, _ loc: String?) -> Void) {
    let conf = URLSessionConfiguration.ephemeral
    conf.timeoutIntervalForRequest = 10
    conf.timeoutIntervalForResource = 15
    conf.connectionProxyDictionary = [:]
    let s = URLSession(configuration: conf)
    let t = s.dataTask(with: URL(string: "https://claude.ai/cdn-cgi/trace")!) { data, resp, _ in
        defer { s.finishTasksAndInvalidate() }
        guard let data = data, (resp as? HTTPURLResponse)?.statusCode == 200 else { done(nil, nil); return }
        var ip: String?, loc: String?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("ip=") { ip = String(line.dropFirst(3)) }
            if line.hasPrefix("loc=") { loc = String(line.dropFirst(4)) }
        }
        done(ip, loc)
    }
    t.resume()
}

// MARK: - Claude 进程扫描（缓存 pid→路径，只对新 pid 调 proc_pidpath，开销极小）

// pid → (路径, 首次看到的时间)。新进程可能还处在 xpcproxy 等启动器阶段、随后才 exec 成真正的程序，
// 所以 3 秒内的新进程每轮都重新读路径，启动器路径永不缓存。
var pathCache: [pid_t: (String, Date)] = [:]
let launcherPaths: Set<String> = ["/usr/libexec/xpcproxy", "/usr/libexec/runningboardd"]

func claudePids() -> [(pid_t, String)] {
    let n = proc_listallpids(nil, 0)
    guard n > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(n) + 128)
    let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard got > 0 else { return [] }
    var alive = Set<pid_t>()
    var result: [(pid_t, String)] = []
    var buf = [CChar](repeating: 0, count: 4096)
    for i in 0..<Int(got) {
        let pid = pids[i]
        if pid <= 0 { continue }
        alive.insert(pid)
        let path: String
        let now = Date()
        if let c = pathCache[pid], !c.0.isEmpty, !launcherPaths.contains(c.0), now.timeIntervalSince(c.1) > 3 {
            path = c.0
        } else {
            let r = proc_pidpath(pid, &buf, UInt32(buf.count))
            path = r > 0 ? String(cString: buf) : ""
            pathCache[pid] = (path, pathCache[pid]?.1 ?? now)
        }
        if path.isEmpty { continue }
        if cfg.claudePathPrefixes.contains(where: { path.hasPrefix($0) }) &&
           !cfg.excludeSubstrings.contains(where: { path.contains($0) }) {
            result.append((pid, path))
        } else if isScriptRunner(path), isClaudeByArgs(pid, path) {
            result.append((pid, path))
        }
    }
    if pathCache.count > alive.count + 64 {
        pathCache = pathCache.filter { alive.contains($0.key) }
        argsCache = argsCache.filter { alive.contains($0.key) }
    }
    return result
}

// npm / pnpm / bun 装的 Claude Code：进程是 node（或 bun），要看命令行参数才知道是不是 Claude
let scriptRunners: Set<String> = ["node", "bun", "deno"]
func isScriptRunner(_ path: String) -> Bool { scriptRunners.contains((path as NSString).lastPathComponent) }
var argsCache: [pid_t: (String, Bool)] = [:]   // pid → (程序路径, 是否 Claude)
func isClaudeByArgs(_ pid: pid_t, _ path: String) -> Bool {
    if let c = argsCache[pid], c.0 == path { return c.1 }
    let subs = cfg.claudeArgSubstrings ?? ["@anthropic-ai/claude-code"]
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return false }   // 读不到：不缓存，下次再试
    size += 4096
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return false }
    // 布局：argc（4 字节）、程序路径、补齐的 0、argv[0..argc-1]、环境变量……  只取 argv，不看环境变量（避免误杀别的 node 程序）
    let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
    var i = 4
    while i < size && buf[i] != 0 { i += 1 }
    while i < size && buf[i] == 0 { i += 1 }
    var argv: [String] = []
    while argv.count < argc && i < size {
        var j = i
        while j < size && buf[j] != 0 { j += 1 }
        argv.append(String(decoding: buf[i..<j], as: UTF8.self))
        i = j + 1
    }
    let prefixes = cfg.claudePathPrefixes
    func isClaude(_ a: String) -> Bool { subs.contains(where: { a.contains($0) }) || prefixes.contains(where: { a.hasPrefix($0) }) }
    func isClaudePath(_ a: String) -> Bool { isClaude(a) || (a.contains("/") && isClaude((a as NSString).resolvingSymlinksInPath)) }
    // 终端里敲 claude 时，参数里是快捷方式（如 /opt/homebrew/bin/claude），要解开才看得到 @anthropic-ai/claude-code
    var hit = argv.dropFirst().contains { isClaudePath($0) }
    if !hit && argv.dropFirst().allSatisfy({ $0.isEmpty }) {   // 只有 argv 确实被改名清空时才看 _=
        // Claude Code 启动后会把进程名改成版本号，这时 argv 被清空，只剩 shell 留下的环境变量 _=（敲的命令路径）。
        // 只看这一个变量，不扫其他环境变量（避免误认别的 node 程序）
        while i < size && buf[i] == 0 { i += 1 }
        while i < size && buf[i] != 0 {
            var j = i
            while j < size && buf[j] != 0 { j += 1 }
            if j - i > 2 && buf[i] == 95 && buf[i + 1] == 61 {   // "_="
                hit = isClaudePath(String(decoding: buf[(i + 2)..<j], as: UTF8.self)); break
            }
            i = j + 1
        }
    }
    argsCache[pid] = (path, hit)
    return hit
}

// MARK: - 状态

// 启动时一律先当“未就绪”，每一项都实际查过、通过了才放行（不会因为第一次没连上就默认放行）
var tunOK = false
var clashOK = false           // mode == rule 且 TUN 已开
var clashFailCount = 0
// 下面两个时间用开机时长（不含睡眠），免得睡一觉醒来就被当成“断了很久”
var firstClashFail = 0.0    // 这一轮连不上是从什么时候开始的：满 5 秒还连不上才算断（Clash 重启几秒不误关 Claude）
var lastClashFail = 0.0
var clashHung = false       // 上次失败是接口卡住（不是马上被拒绝）：隔 5 秒再试，免得一直占着主队列
var clashDown = false       // 已判定连不上
func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
var clashTunOn = false     // Clash 连得上且 TUN 开着（不管模式、节点对不对）：这时系统 DNS 由 Clash 接管，解析不会直连出去
/// TUN 网卡地址："auto" = 用 Clash 报告的地址（记在状态目录，Clash 没启动时也知道），默认 198.18.0.1
var learnedTun = (try? String(contentsOfFile: stateDir() + "/tun-address.txt", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
func tunAddr() -> String {
    if cfg.tunAddress != "auto" && !cfg.tunAddress.isEmpty { return cfg.tunAddress }
    return learnedTun.isEmpty ? "198.18.0.1" : learnedTun
}
var clashReason = "刚启动，正在连接 Clash 内核"
var rulesOK = false
var rulesReason = "刚启动，正在读取 Clash 规则"
var exitOK = false
var exitReason = "刚启动，正在实测出口"
var exitPending = true   // 出口还没测出结果、也没发现任何问题（刚启动、Clash 刚恢复、节点刚更换）：这时被挡算“保护性暂挡”
var exitStaleSince: Double? = nil   // 睡眠唤醒/换网络后、复测通过前（开机时长，不含睡眠）：先用防火墙断开 Claude 的网络，不关 Claude；1 分钟还没测通才算未就绪
var exitStaleWhy = ""
var exitFailCount = 0             // 连续测不到出口的次数
var lastExitAttempt = Date.distantPast
var lastExitIP = ""
var clashMode = ""
var goodExitIP = ""          // 最近一次“通过”的出口 IP
var wrongRuleProxy = ""
var badExitIP = ""
var badExitLoc = ""
var lastKillRecordReason = ""
let startupReason = "刚启动，正在检查（全部查过才放行）"
// 状态历史：时间、原因文字、是否只是“保护性暂挡”（还没发现真问题，只是先挡住等出口测完）
var stateHistory: [(time: Date, text: String, transient: Bool)] = [(Date(), startupReason, true)]   // 开机到第一次判断之间也有记录，拦截记录才不会写成“已就绪”
var stateBackdate: Date? = nil   // 下一条状态记录的时间往前推到这里（睡眠唤醒：从睡前最后一次检查算起）
/// 某个时刻保护程序的判断。不留余量：变严的记录按切换前的时间记、变松的按切换后的时间记，
/// 切换前一瞬间被挡的包算旧状态（以前留 0.05 秒余量，恢复放行前被挡的包会被误记成“已就绪”）
func reasonAt(_ t: Date) -> (text: String, transient: Bool) {
    let e = stateHistory.last(where: { $0.time <= t })
    let r = e?.text ?? (currentReason() ?? "已就绪")
    return (r == "已就绪" ? "检查显示已就绪，但这条流量没走 Clash" : r, e?.transient ?? false)
}
var lastReadyState: Bool? = nil
var lastReasonLogged = ""
var exitInFlight = false

func currentReason() -> String? {
    if !tunOK { return "TUN 网卡不在（Clash 没运行、正在重启或 TUN 已关）" }
    if !clashOK { return clashReason }
    if !rulesOK { return rulesReason }
    if !exitOK { return exitReason }
    if let t = exitStaleSince {
        // “复测中先断网、不关 Claude”的前提是防火墙真把网络封死了；没封死（防火墙没启用、地址表空着、演练模式）就不给宽限
        if !(fwActive && fwStrictActive && !tunIPs.isEmpty) { return "\(exitStaleWhy)后正在复测出口（防火墙没封住网络，先关掉 Claude）" }
        if uptime() - t > 60 { return "\(exitStaleWhy)后 1 分钟还没测通出口（节点不通或没网），测对了才放行" }
    }
    return nil
}

func checkClash() {
    let t0 = uptime()
    guard let obj = mihomoGet("/configs", timeoutSec: 1) as? [String: Any] else {
        if clashFailCount == 0 { firstClashFail = t0 }
        clashFailCount += 1
        if Date().timeIntervalSince(lastDiscover) > 5, discoverMihomo(reason: "原接口连不上，重新查找"),
           mihomoGet("/configs", timeoutSec: 1) is [String: Any] { checkClash(); return }
        lastClashFail = uptime(); clashHung = lastClashFail - t0 >= 0.8
        if onceMode || (clashFailCount >= 2 && lastClashFail - firstClashFail >= 5) {
            clashDown = true; clashOK = false; clashTunOn = false; clashReason = "连不上 Clash 内核（没在运行，或找不到它的控制接口）"
        }
        return
    }
    let mode = (obj["mode"] as? String ?? "").lowercased()
    // 刚恢复（哪怕只失败过一次）或刚切换模式：规则可能变了，下面马上复查，不等 rulesTimer
    let recheck = !clashOK || clashFailCount > 0 || mode != clashMode
    if clashFailCount > 0 { groupCache.removeAll() }
    clashFailCount = 0; clashDown = false
    clashMode = mode
    let tunEnabled = ((obj["tun"] as? [String: Any])?["enable"] as? Bool) ?? false
    if tunEnabled && !clashTunOn { clashTunOn = true; refreshTunIPs() }
    clashTunOn = tunEnabled
    if let a = ((obj["tun"] as? [String: Any])?["inet4-address"] as? [String])?.first {
        let ip = String(a.split(separator: "/").first ?? "")
        if !ip.isEmpty && ip != learnedTun { learnedTun = ip; try? ip.write(toFile: stateDir() + "/tun-address.txt", atomically: true, encoding: .utf8) }
    }
    if !tunEnabled { clashOK = false; clashReason = "Clash 的 TUN 没开" }
    else if !nodeExists(cfg.expectedNode) {
        clashOK = false
        clashReason = "Clash 里找不到节点「\(cfg.expectedNode)」（订阅更新后机场改了节点名？），请双击「切换节点.command」或重新运行「1 开始安装.command」"
    }
    else if isGroup(cfg.expectedNode) {
        // 配置里记的是策略组：组里的节点随时会变，拿它比对永远“相等”，等于没检查
        clashOK = false
        clashReason = "配置里记的「\(cfg.expectedNode)」是策略组，不是具体节点（组里的节点会变），请重新双击「1 开始安装.command」"
    }
    else if mode == "global" {
        // 全局模式：只要全局节点最终就是指定节点，也算就绪（出口仍会实测）
        let g = resolveNode("GLOBAL")
        if g == cfg.expectedNode { clashOK = true; clashReason = "" }
        else { clashOK = false; clashReason = "Clash 是全局模式，但全局节点是「\(g)」，不是「\(cfg.expectedNode)」" }
    }
    else if mode != "rule" { clashOK = false; clashReason = "Clash 不是规则模式（现在是 \(mode)）" }
    else { clashOK = true; clashReason = "" }
    if recheck && clashOK { checkRules() }
}

/// 一条域名规则是否命中 host（mihomo 的规则类型名）
func domainRuleMatches(_ host: String, _ type: String, _ value: String) -> Bool {
    let t = type.lowercased().replacingOccurrences(of: "-", with: "")
    let v = value.trimmingCharacters(in: .whitespaces).lowercased()
    switch t {
    case "domain": return host == v
    case "domainsuffix": return host == v || host.hasSuffix("." + v)
    case "domainkeyword": return host.contains(v)
    case "domainregex": return host.range(of: value.trimmingCharacters(in: .whitespaces), options: .regularExpression) != nil
    default: return false
    }
}

/// 规则集/GeoSite 的名字看起来可能包含 Claude（AI 分流、“国外网站”“代理”之类）。和 setup-check.py 的同名函数保持一致
func maybeHasClaude(_ name: String) -> Bool {
    let n = name.lowercased()
    let keys = ["claude", "anthropic", "openai", "chatgpt", "gemini", "!cn", "non-cn", "noncn", "not-cn", "proxy", "gfw",
                "global", "foreign", "overseas", "海外", "国外", "代理", "漏网", "智能", "人工"]
    if keys.contains(where: { n.contains($0) }) { return true }
    return n.range(of: #"(^|[^a-z])ai([^a-z]|$)"#, options: .regularExpression) != nil
}

let orRuleRegex = try! NSRegularExpression(pattern: #"\(\s*([A-Za-z0-9-]+)\s*,\s*([^,()]+)\)"#)
func normType(_ t: String) -> String { t.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") }
/// OR 组合规则里的各个条件（类型、值）
func orParts(_ payload: String) -> [(String, String)] {
    let ns = payload as NSString
    return orRuleRegex.matches(in: payload, range: NSRange(location: 0, length: ns.length)).map {
        (ns.substring(with: $0.range(at: 1)), ns.substring(with: $0.range(at: 2)).trimmingCharacters(in: .whitespaces))
    }
}
/// 端口写法（443、80/443、400-500）里有没有这个端口
func portSpecHas(_ spec: String, _ port: Int) -> Bool {
    for part in spec.split(whereSeparator: { $0 == "/" || $0 == "," }) {
        let r = part.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        if r.count == 1 && r[0] == port { return true }
        if r.count == 2 && r[0] <= port && port <= r[1] { return true }
    }
    return false
}
/// 不看具体目标、会接住 Claude 几乎所有连接的规则：MATCH、整个 TCP、443 端口、0.0.0.0/0
func catchAllRule(_ t: String, _ payload: String) -> Bool {
    let p = payload.trimmingCharacters(in: .whitespaces).lowercased()
    switch t {
    case "match": return true
    case "network": return p == "tcp"
    case "dstport": return portSpecHas(p, 443)
    case "ipcidr", "ipcidr6": return p.hasSuffix("/0")
    default: return false
    }
}
/// 解析网段（IPv4 / IPv6）：地址字节 + 前缀长度
func parseCIDR(_ s: String) -> (bytes: [UInt8], bits: Int)? {
    let parts = s.trimmingCharacters(in: .whitespaces).split(separator: "/", maxSplits: 1).map(String.init)
    guard let addr = parts.first else { return nil }
    var b = [UInt8](repeating: 0, count: 16)
    let n: Int
    if inet_pton(AF_INET, addr, &b) == 1 { n = 4 } else if inet_pton(AF_INET6, addr, &b) == 1 { n = 16 } else { return nil }
    let bits = parts.count > 1 ? (Int(parts[1]) ?? -1) : n * 8
    guard bits >= 0 && bits <= n * 8 else { return nil }
    return (Array(b.prefix(n)), bits)
}
func samePrefix(_ a: [UInt8], _ b: [UInt8], _ bits: Int) -> Bool {
    guard a.count == b.count else { return false }
    for i in 0..<bits where a[i / 8] & UInt8(0x80 >> (i % 8)) != b[i / 8] & UInt8(0x80 >> (i % 8)) { return false }
    return true
}
/// 程序规则是否命中这个程序（不分大小写：宁可多报冲突，不漏报）
func processRuleMatches(_ t: String, _ payload: String, path: String) -> Bool {
    let name = (path as NSString).lastPathComponent
    switch t {
    case "process", "processname": return payload.caseInsensitiveCompare(name) == .orderedSame
    case "processpath": return payload.caseInsensitiveCompare(path) == .orderedSame
    case "processnameregex": return name.range(of: payload, options: [.regularExpression, .caseInsensitive]) != nil
    case "processpathregex": return path.range(of: payload, options: [.regularExpression, .caseInsensitive]) != nil
    default: return false
    }
}
/// 这台 Mac 上有没有装在这个位置的 Claude（前缀以 / 结尾看文件夹在不在；否则看同一文件夹里有没有这样开头的）
func claudePrefixInstalled(_ prefix: String) -> Bool {
    let fm = FileManager.default
    if prefix.hasSuffix("/") { return fm.fileExists(atPath: prefix) }
    let dir = (prefix as NSString).deletingLastPathComponent, head = (prefix as NSString).lastPathComponent
    return ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).contains { $0.hasPrefix(head) }
}
/// 每个 Claude 程序位置造一个示例程序路径，用来模拟“这个程序的连接会命中哪条规则”
func sampleClaudePath(_ prefix: String) -> String {
    if prefix.hasSuffix(".app/") {
        let app = ((prefix as NSString).lastPathComponent as NSString).deletingPathExtension
        return prefix + "Contents/MacOS/" + app
    }
    if prefix.hasSuffix("/versions/") { return prefix + "2.1.0" }   // 官方安装的 Claude Code，程序名就是版本号
    if prefix.hasSuffix("/") || prefix.hasSuffix("-") { return prefix + "2.1.0/claude" }
    return prefix + "/2.1.0/claude"
}

/// 模拟 mihomo“从上往下、第一条命中生效”：host 会走哪条规则。sure=false 表示落到看不到内容的规则集，无法确认
func routeHost(_ host: String, _ rules: [[String: Any]]) -> (rule: String, proxy: String, sure: Bool) {
    for r in rules {
        let type = r["type"] as? String ?? "", payload = r["payload"] as? String ?? "", proxy = r["proxy"] as? String ?? ""
        let t = normType(type)
        switch t {
        case "domain", "domainsuffix", "domainkeyword", "domainregex":
            if domainRuleMatches(host, type, payload) { return ("\(type),\(payload)", proxy, true) }
        case "or":
            if orParts(payload).contains(where: { domainRuleMatches(host, $0.0, $0.1) }) { return ("OR 组合规则", proxy, true) }
        case "ruleset", "geosite":
            if maybeHasClaude(payload) { return ("\(type),\(payload)（规则集，看不到内容）", proxy, false) }
        default:
            if catchAllRule(t, payload) { return (t == "match" ? "MATCH 兜底" : "MATCH 兜底（\(type),\(payload) 接住了全部连接）", proxy, true) }
        }
    }
    return ("没有规则", "DIRECT", true)
}

/// 直接按 IP 连 Claude 某个网段时会命中哪条规则。whole=false：先命中的规则只盖住了这个网段的一部分，且指向别处
func routeCIDR(_ target: (bytes: [UInt8], bits: Int), _ rules: [[String: Any]], ok: (String) -> Bool) -> (rule: String, proxy: String, kind: RouteKind) {
    for r in rules {
        let type = r["type"] as? String ?? "", payload = r["payload"] as? String ?? "", proxy = r["proxy"] as? String ?? ""
        let t = normType(type)
        var nets: [String] = []
        if t == "ipcidr" || t == "ipcidr6" { nets = [payload] }
        else if t == "or" { nets = orParts(payload).filter { ["ipcidr", "ipcidr6"].contains(normType($0.0)) }.map { $0.1 } }
        for n in nets {
            guard let rn = parseCIDR(n), rn.bytes.count == target.bytes.count,
                  samePrefix(rn.bytes, target.bytes, min(rn.bits, target.bits)) else { continue }
            if rn.bits <= target.bits { return ("\(type),\(n)", proxy, ok(proxy) ? .ok : .wrong) }   // 整个网段都命中这条
            if !ok(proxy) { return ("\(type),\(n)（只盖住一部分）", proxy, .wrong) }               // 一部分被送去别处
            // 一部分指向正确节点：继续往下找剩下的部分
        }
        if !nets.isEmpty { continue }
        if catchAllRule(t, payload) { return (t == "match" ? "MATCH 兜底" : "\(type),\(payload)（接住全部连接）", proxy, .fallback) }
        if t == "geoip" && !["cn", "lan", "private"].contains(payload.lowercased()) { return ("\(type),\(payload)（按国家分流，无法确认）", proxy, .fallback) }
        if t == "ruleset" && maybeHasClaude(payload) { return ("\(type),\(payload)（规则集，看不到内容）", proxy, .fallback) }
    }
    return ("没有规则", "DIRECT", .fallback)
}

/// Claude 程序连一个没有专门规则的地址时，会命中哪条规则（域名规则、具体 IP 规则不算）
func routeProcess(_ path: String, _ rules: [[String: Any]], ok: (String) -> Bool) -> (rule: String, proxy: String, kind: RouteKind) {
    for r in rules {
        let type = r["type"] as? String ?? "", payload = r["payload"] as? String ?? "", proxy = r["proxy"] as? String ?? ""
        let t = normType(type)
        if processRuleMatches(t, payload, path: path) { return ("\(type),\(payload)", proxy, ok(proxy) ? .ok : .wrong) }
        if t == "or", orParts(payload).contains(where: { processRuleMatches(normType($0.0), $0.1, path: path) }) {
            return ("OR 组合规则（程序）", proxy, ok(proxy) ? .ok : .wrong)
        }
        if catchAllRule(t, payload) { return (t == "match" ? "MATCH 兜底" : "\(type),\(payload)（接住全部连接）", proxy, .fallback) }
    }
    return ("没有规则", "DIRECT", .fallback)
}
enum RouteKind { case ok, wrong, fallback }
/// 旧版本就要求必须有规则的两个网段；之后清单新增的网段，没规则时只要不被送去别的节点就不算未就绪（直连会被防火墙挡住）
let coreCIDRs: Set<String> = ["160.79.104.0/21", "2607:6bc0::/32"]

/// 去掉每条规则里的命中统计（一上网就变），只留规则本身和“是否停用”，用来判断规则有没有变
func stripRuleStats(_ d: Data) -> Data {
    let key = Array("\"extra\":{".utf8), off = Array("\"disabled\":true".utf8)
    var out = Data(capacity: d.count)
    d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
        guard var cur = b.baseAddress else { return }
        let end = cur + b.count
        while let p = memmem(cur, end - cur, key, key.count), let q = memchr(p + key.count, 0x7D, end - (UnsafeRawPointer(p) + key.count)) {
            out.append(cur.assumingMemoryBound(to: UInt8.self), count: UnsafeRawPointer(p) - cur)
            if memmem(p, UnsafeRawPointer(q) - UnsafeRawPointer(p), off, off.count) != nil { out.append(0x21) }
            cur = UnsafeRawPointer(q) + 1
        }
        out.append(cur.assumingMemoryBound(to: UInt8.self), count: end - cur)
    }
    return out
}
/// 上次完整检查通过时的规则内容、检查条件，以及 Claude 规则用到的策略组。规则没变就不用再逐条解析（几千条，费 CPU）
var rulesPassed: (body: Data, want: String, hosts: [String]?, groups: [String])? = nil
var rulesLastRead = 0.0   // 最近一次读到规则的时间（开机时长）

func checkRules() {
    let body = mihomo.sock.isEmpty && mihomo.port == 0 ? nil : mihomoRaw(mihomo, "/rules", timeoutSec: 2).flatMap { $0.0 == 200 ? $0.1 : nil }
    let stripped = body.map(stripRuleStats)
    if clashMode != "global", let s = stripped, let c = rulesPassed, c.want == cfg.expectedNode, c.hosts == cfg.requiredHosts, c.body == s,
       c.groups.allSatisfy({ resolveNode($0) == c.want }) {   // 规则没变，但策略组里可能换了节点，每次都要查
        rulesLastRead = uptime(); rulesOK = true; rulesReason = ""; wrongRuleProxy = ""; return
    }
    rulesPassed = nil
    guard let b = body, let obj = (try? JSONSerialization.jsonObject(with: b)) as? [String: Any],
          let all = obj["rules"] as? [[String: Any]] else {
        if rulesReason.hasPrefix("刚启动") { rulesReason = "读不到 Clash 的规则（正在重试）" }
        // 偶尔读一次失败维持原判断；连续 10 秒以上读不到，就不能再当规则还是好的
        if rulesOK && uptime() - rulesLastRead > 10 {
            rulesOK = false
            rulesReason = "超过 10 秒读不到 Clash 的规则，没法确认 Claude 的规则还在（正在重试）"
            log("规则：\(rulesReason)")
        }
        return
    }
    rulesLastRead = uptime()
    if clashMode == "global" { rulesOK = true; rulesReason = ""; wrongRuleProxy = ""; return }   // 全局模式不看规则
    let rules = all.filter { (($0["extra"] as? [String: Any])?["disabled"] as? Bool) != true }   // 在 Clash 里被临时停用的规则不生效
    let want = cfg.expectedNode
    var resolved: [String: String] = [:]
    func final(_ p: String) -> String {
        if p == want || p == "DIRECT" || p == "REJECT" { return p }
        if let f = resolved[p] { return f }
        let f = resolveNode(p); resolved[p] = f; return f
    }
    var missing: [String] = []   // 没有专门规则（落到兜底/直连/规则集）
    var wrong: [String] = []     // 有规则，但指向别的节点
    wrongRuleProxy = ""
    // 1) 每个必需的域名：按首条命中模拟
    for h in cfg.requiredHosts ?? ["claude.ai", "api.anthropic.com"] {
        let r = routeHost(h.lowercased(), rules)
        if !r.sure { missing.append("\(h)（落到 \(r.rule)）"); if wrongRuleProxy.isEmpty { wrongRuleProxy = r.proxy }; continue }
        let f = final(r.proxy)
        if f == want { continue }
        if r.rule.hasPrefix("MATCH") || r.rule == "没有规则" { missing.append("\(h)（掉进 \(r.rule) → \(r.proxy)）") }
        else { wrong.append("\(h) → \(r.proxy)") }
        if wrongRuleProxy.isEmpty { wrongRuleProxy = r.proxy }
    }
    // 2) Anthropic 的网段：同样按首条命中模拟（MATCH 之后的规则不算；只盖住一部分的不算；先命中别的节点算冲突）
    let isWant = { (p: String) in final(p) == want }
    for c in cfg.blockCIDRs ?? Array(coreCIDRs) {
        guard let tg = parseCIDR(c) else { continue }
        let r = routeCIDR(tg, rules, ok: isWant)
        switch r.kind {
        case .ok: continue
        case .wrong: wrong.append("IP 段 \(c) → \(r.proxy)（\(r.rule)）")
        case .fallback:
            let f = final(r.proxy)
            // 新加的网段没有规则、落到直连：防火墙会挡住，不算未就绪；落到别的节点就是出口不对
            if !coreCIDRs.contains(c) && (f == want || f == "DIRECT" || f == "REJECT") { continue }
            missing.append("IP 段 \(c)（落到 \(r.rule) → \(r.proxy)）")
        }
        if wrongRuleProxy.isEmpty { wrongRuleProxy = r.proxy }
    }
    // 3) Claude 的程序：每个程序位置模拟一次。排在前面、把 Claude 送去别处的程序规则（PROCESS-NAME 等）算冲突；
    //    至少要有一个程序位置被专门规则送到指定节点（没装的位置落到兜底不要紧；没装的位置命中别的规则也不管）
    var procCovered = false
    for prefix in cfg.claudePathPrefixes {
        let path = sampleClaudePath(prefix)
        let r = routeProcess(path, rules, ok: isWant)
        if r.kind == .ok { procCovered = true }
        else if r.kind == .wrong && claudePrefixInstalled(prefix) {
            wrong.append("Claude 程序 \((path as NSString).lastPathComponent) → \(r.proxy)（\(r.rule)）")
            if wrongRuleProxy.isEmpty { wrongRuleProxy = r.proxy }
        }
    }
    if !procCovered { missing.append("Claude 程序规则（PROCESS-PATH）") }
    let shadowed = missing.contains { $0.contains("规则集") }
    let fix = shadowed ? "（Claude 的规则要放在 prepend 最前面，排在其他规则集之前；重新双击「1 开始安装.command」检查）"
                       : "（换了订阅、订阅链接变了、规则被删或改过？重新双击「1 开始安装.command」检查）"
    if !wrong.isEmpty { rulesOK = false; rulesReason = "Claude 规则没全部指向「\(want)」：\(wrong.first!)\(missing.isEmpty ? "" : "；另缺 \(missing.count) 项")\(fix)" }
    else if !missing.isEmpty { rulesOK = false; rulesReason = "Claude 的规则不全：\(missing.prefix(3).joined(separator: "；"))\(missing.count > 3 ? " 等 \(missing.count) 项" : "")\(fix)" }
    else {
        rulesOK = true; rulesReason = ""; wrongRuleProxy = ""
        if let s = stripped { rulesPassed = (s, want, cfg.requiredHosts, Array(resolved.keys)) }
    }
}

var exitSeq = 0
func checkExit(force: Bool = false) {
    // force（唤醒/换网络）：哪怕上一个请求还卡在旧网络上，也马上发新的，旧请求的结果作废
    guard tunOK && clashOK && rulesOK, force || !exitInFlight else { return }
    exitSeq += 1
    let mySeq = exitSeq
    exitInFlight = true
    lastExitAttempt = Date()
    exitTrace { ip, loc in
        queue.async {
            guard mySeq == exitSeq else { return }
            exitInFlight = false
            guard let ip = ip, let loc = loc else {
                exitFailCount += 1
                // 偶尔一次失败（网络抖动）不动；连续 3 次（约 1 分钟）都测不到，就当节点断了：恢复后必须先测对出口才放行
                if exitStaleSince == nil && exitFailCount >= 3 && exitOK {
                    exitOK = false; exitReason = "连续 \(exitFailCount) 次测不到出口（节点可能断了），恢复后先测对再放行"
                    exitPending = false
                    log("出口检测：连续 \(exitFailCount) 次失败，转为未就绪")
                    evaluate()
                } else {
                    log("出口检测：请求失败（第 \(exitFailCount) 次，可能没网）\(exitStaleSince != nil ? "，复测中" : exitOK ? "，暂时维持原判断" : "")")
                }
                return
            }
            exitFailCount = 0; exitStaleSince = nil; exitPending = false
            let ipOK = cfg.allowedIPs.isEmpty || cfg.allowedIPs.contains(ip)
            if loc == cfg.expectedLoc && ipOK {
                exitOK = true; exitReason = ""; badExitIP = ""; badExitLoc = ""; goodExitIP = ip
                if ip != lastExitIP && !lastExitIP.isEmpty { log("出口 IP 变化：\(lastExitIP) → \(ip)") }
            } else {
                exitOK = false; badExitIP = ip; badExitLoc = loc
                exitReason = "出口不对：\(ip)（\(loc)），应为 \(cfg.expectedLoc)" + (ipOK ? "" : "，且 IP 不在允许列表")
            }
            lastExitIP = ip
            log("出口检测：ip=\(ip) loc=\(loc) → \(exitOK ? "通过" : "不通过")")
            evaluate()
        }
    }
}

// MARK: - 防火墙（pf）：Clash 没接管时，任何程序都不能直连 Anthropic

let pfctl = "/sbin/pfctl"
let pfAnchor = "com.apple/100.claude-guard"
let canaryIP = "192.0.2.123"          // 保留测试地址：用来验证拦截是否生效，不会连到任何真实服务器
func stateDir() -> String { cfg.statePath ?? "/Library/Application Support/ClaudeGuard" }
/// 有人在跑 --test-strict（30 秒内建的标记）：拦截不写记录、不弹通知，也不去“修正”防火墙规则
func testingStrict() -> Bool {
    guard let d = (try? FileManager.default.attributesOfItem(atPath: stateDir() + "/testing-strict"))?[.modificationDate] as? Date else { return false }
    return Date().timeIntervalSince(d) < 30
}
var fwBase = 0                         // 0 未检查 / 1 正常 / -1 与其他软件冲突，不启用
var fwActive = false
var fwTunIface: String? = nil
var fwStrictActive = false             // 当前加载的规则是否“未就绪：经 TUN 也只放行 root”
var extraIPs: [String] = []
var extraSeen: [String: Date] = [:]    // 解析到的 IP → 最近一次看到的时间（保留 7 天，CDN 轮换 IP 时旧的不会马上被删）
var tunIPs: [String] = []              // 本机系统 DNS 给 Claude 域名的地址（Clash fake-ip 模式下是 198.18.x.x 这类假地址）

func runCmd(_ path: String, _ a: [String], stdin: String? = nil) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = a
    let out = Pipe()
    p.standardOutput = out; p.standardError = out
    let inPipe = Pipe()
    if stdin != nil { p.standardInput = inPipe }
    do { try p.run() } catch { return (-1, "\(error)") }
    if let s = stdin {
        inPipe.fileHandleForWriting.write(s.data(using: .utf8)!)
        try? inPipe.fileHandleForWriting.close()
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func quietLines(_ s: String) -> [String] {
    s.split(separator: "\n").map(String.init).filter {
        !$0.contains("ALTQ") && !$0.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

func firewallWanted() -> Bool { (cfg.firewall ?? true) && !(cfg.paused ?? false) && getuid() == 0 }

func fwEntries() -> [String] {
    var seen = Set<String>(); var r: [String] = []
    for e in (cfg.blockCIDRs ?? []) + [canaryIP] + extraIPs where !seen.contains(e) { seen.insert(e); r.append(e) }
    return r
}

/// 未就绪（规则指错、出口国家不对等）但 TUN 还在时：经 TUN 访问 Claude 也只放行 root（保护程序自己测出口用），
/// 浏览器等普通程序一律挡住——它们不归“关闭 Claude”管
func fwStrictWanted() -> Bool { !cfg.dryRun && !(cfg.paused ?? false) && (currentReason() != nil || exitStaleSince != nil) }

func fwRules(tun: String?, strict: Bool) -> String {
    var r = "table <claude_block> persist { \(fwEntries().joined(separator: " ")) }\n"
    r += tunIPs.isEmpty ? "table <claude_tun> persist\n" : "table <claude_tun> persist { \(tunIPs.joined(separator: " ")) }\n"
    if let t = tun {
        if strict {
            r += "pass out quick on \(t) proto { tcp udp } to <claude_block> user 0 no state\n"
            r += "pass out quick on \(t) proto { tcp udp } to <claude_tun> user 0 no state\n"
            r += "block return out log quick on \(t) proto { tcp udp } to <claude_block>\n"
            r += "block return out log quick on \(t) proto { tcp udp } to <claude_tun>\n"
        }
        // 经 TUN 走代理的放行。no state：每个包都按当前规则判断，切到“未就绪”时已经连着的连接也会立刻被挡
        r += "pass out quick on \(t) to <claude_block> no state\n"
    }
    // 其余一律拒绝（立即返回错误）并记录；带 user 的那条用来让系统查出是哪个进程发的，查不到由最后一条兜底
    r += "block return out log quick proto { tcp udp } to <claude_block> user >= 0\n"
    r += "block return out log quick to <claude_block>\n"
    return r
}

/// 确保 pf 已启用，且主规则包含苹果的 com.apple 锚点（我们的规则挂在它下面）
func ensurePfBase() -> Bool {
    let (_, rules) = runCmd(pfctl, ["-s", "rules"])
    if !rules.contains("com.apple/*") {
        if quietLines(rules).isEmpty {
            let (st, out) = runCmd(pfctl, ["-f", "/etc/pf.conf"])
            if st != 0 { log("防火墙：加载系统默认 pf 配置失败：\(quietLines(out).joined(separator: " "))"); return false }
            log("防火墙：pf 主规则为空，已加载系统默认配置 /etc/pf.conf")
        } else {
            log("防火墙：检测到其他软件设置的 pf 主规则，为避免冲突，不启用防火墙拦截（关闭 Claude 的保护照常工作）")
            return false
        }
    }
    if runCmd("/sbin/ifconfig", ["pflog0"]).0 != 0 { _ = runCmd("/sbin/ifconfig", ["pflog0", "create"]) }
    // 用引用令牌启用 pf：先拿新令牌，再释放上次的，中间不会出现关闭的空档
    let tokenFile = stateDir() + "/pf.token"
    let old = (try? String(contentsOfFile: tokenFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let (_, eout) = runCmd(pfctl, ["-E"])
    if let r = eout.range(of: #"Token : [0-9]+"#, options: .regularExpression) {
        let tok = String(eout[r].split(separator: " ").last ?? "")
        try? tok.write(toFile: tokenFile, atomically: true, encoding: .utf8)
        if !old.isEmpty && old != tok { _ = runCmd(pfctl, ["-X", old]) }
    }
    return true
}

func applyFirewall(force: Bool = false) {
    guard getuid() == 0 else { return }
    if !firewallWanted() {
        if fwActive || force {
            _ = runCmd(pfctl, ["-a", pfAnchor, "-F", "all"])
            stopPflogReader()
            if fwActive { log("防火墙：已移除拦截规则（\((cfg.paused ?? false) ? "保护已暂停" : "防火墙已关闭")）") }
            fwActive = false
        }
        return
    }
    let tun = tunInterface(tunAddr())
    let strict = tun != nil && fwStrictWanted()
    if fwActive && !force && tun == fwTunIface && strict == fwStrictActive { return }
    if fwBase == -1 { return }
    if fwBase == 0 {
        fwBase = ensurePfBase() ? 1 : -1
        if fwBase != 1 {
            notify("Claude 保护：防火墙没有启用", "这台 Mac 上有别的软件在用系统防火墙（pf），为避免冲突没有启用拦截。Clash 出问题时只能靠关闭 Claude 保护，直连不会被挡住。", key: "fwoff", minInterval: 6 * 3600)
            return
        }
    }
    let (st, out) = runCmd(pfctl, ["-a", pfAnchor, "-f", "-"], stdin: fwRules(tun: tun, strict: strict))
    if st != 0 {
        log("防火墙：加载拦截规则失败：\(quietLines(out).joined(separator: " "))")
        fwActive = false
        return
    }
    let first = !fwActive
    let strictChanged = strict != fwStrictActive
    fwActive = true; fwTunIface = tun; fwStrictActive = strict
    startPflogReader()
    if strict && strictChanged {
        // 清掉去 Claude 地址的已有连接状态（旧版本规则建立的），让已经打开的网页连接也马上断开
        for ip in tunIPs + extraIPs { _ = runCmd(pfctl, ["-k", ip.contains(":") ? "::/0" : "0.0.0.0/0", "-k", ip]) }
    }
    if strictChanged && !first {
        log(strict ? (currentReason() == nil ? "防火墙：复测出口期间，先断开 Claude 的网络（不关 Claude）" : "防火墙：未就绪，经 Clash 访问 Claude 也只放行保护程序自己（浏览器等一律挡住）") : "防火墙：已就绪，恢复经 Clash 访问 Claude")
    } else if first || force {
        log("防火墙：拦截生效（\(fwEntries().count) 个网段/地址，\(tun.map { "经 TUN 网卡 \($0) 的放行" } ?? "当前没有 TUN，全部拦截")）")
    } else {
        log("防火墙：TUN 网卡变化，已更新放行规则（\(tun ?? "无 TUN，全部拦截")）")
    }
}

/// 定期确认：pf 仍启用、我们的规则仍在（防止被其他程序重置）
func verifyFirewall() {
    guard firewallWanted(), fwBase == 1, !testingStrict() else { return }
    let (_, info) = runCmd(pfctl, ["-s", "info"])
    let (_, rules) = runCmd(pfctl, ["-a", pfAnchor, "-s", "rules"])
    // 规则还在，但“是否只放行 root”和保护程序自己的判断不一致（比如被别的程序或自测改过）也重载
    let strictLoaded = rules.contains("user = 0")
    if !info.contains("Status: Enabled") || !rules.contains("block return out log quick") || (fwActive && strictLoaded != fwStrictActive) {
        log("防火墙：发现规则或 pf 状态被改动，重新加载")
        fwBase = 0; fwActive = false
        applyFirewall(force: true)
    }
    startPflogReader()   // tcpdump 意外退出时补启动
}

// MARK: - 拦截记录：读 pflog0，写成人能看懂的记录

func blockLogPath() -> String { cfg.blockLogPath ?? "/Users/Shared/Claude拦截记录.log" }
var pflogProc: Process? = nil
var pflogBuf = Data()
var pflogHeaderDone = false
var pflogSwap = false
let pflogQueue = DispatchQueue(label: "claude-guard.pflog")
var lastBlockKey = ""
var lastBlockTime = Date.distantPast
var repeatBlocks = 0
let blockFmt: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()

var ipDomain: [String: String] = [:]   // 解析时记下：哪个 IP 属于哪个域名

/// 目标地址 → 中文描述（不显示 IP）
func blockTargetName(_ ip: String) -> String {
    let l = ip.lowercased()
    if ip == canaryIP { return "测试地址，不是真实流量" }
    let dom = ipDomain[ip]
    if ip.hasPrefix("160.79.10") || ip.hasPrefix("153.61.") || l.hasPrefix("2607:6bc0") {
        return "Anthropic 自己的服务器，美国"
    }
    if dom?.contains("datadoghq") == true || ip.hasPrefix("34.149.") || l.hasPrefix("2600:1901") {
        return "Claude Code 遥测，Datadog 美国"
    }
    if dom == "s-cdn.anthropic.com" || ip.hasPrefix("34.54.") { return "Anthropic 静态资源，Google 云" }
    if let d = dom { return "Claude 相关：\(d)" }
    return "Claude 相关服务器"
}

/// 网卡 → 中文名（en0 → Wi-Fi）
var ifaceNames: [String: String] = [:]
func ifaceDisplay(_ i: String) -> String {
    if ifaceNames.isEmpty {
        let (_, out) = runCmd("/usr/sbin/networksetup", ["-listallhardwareports"])
        var port = ""
        for line in out.split(separator: "\n") {
            if line.hasPrefix("Hardware Port: ") { port = String(line.dropFirst(15)) }
            else if line.hasPrefix("Device: ") { ifaceNames[String(line.dropFirst(8))] = port }
        }
    }
    let n = ifaceNames[i] ?? i
    let zh: String
    switch n {
    case "Wi-Fi": zh = " Wi-Fi "
    case let x where x.hasPrefix("Ethernet") || x.hasPrefix("USB 10/100") || x.contains("LAN"): zh = "有线网"
    case let x where x.contains("iPhone"): zh = " iPhone USB 热点 "
    case let x where x.hasPrefix("Thunderbolt"): zh = "雷雳网络"
    default: zh = n
    }
    return zh
}

/// 以用户身份运行命令（不经 shell 拼接参数）。拦截记录在用户自己的文件夹里：root 一律不直接读写那里，
/// 免得被换成符号链接/硬链接后，骗 root 去改或读系统文件
func asUser(_ args: [String], stdin: String? = nil) -> (Int32, String) {
    let p = Process()
    if getuid() == 0 {
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "-u", "#\(cfg.userUID)", "--"] + args
    } else {
        p.executableURL = URL(fileURLWithPath: args[0]); p.arguments = Array(args.dropFirst())
    }
    let out = Pipe(), inPipe = Pipe()
    p.standardOutput = out; p.standardError = FileHandle.nullDevice
    p.standardInput = stdin != nil ? inPipe : FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "") }
    if let s = stdin {
        DispatchQueue.global().async { inPipe.fileHandleForWriting.write(s.data(using: .utf8)!); try? inPipe.fileHandleForWriting.close() }
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func writeBlockLine(_ line: String) {
    let path = blockLogPath()
    let dir = (path as NSString).deletingLastPathComponent
    _ = asUser(["/bin/mkdir", "-p", dir])
    // 超过 2MB 换新文件（旧的留一份 .old）
    if let sz = Int(asUser(["/usr/bin/stat", "-f", "%z", path]).1.trimmingCharacters(in: .whitespacesAndNewlines)), sz > 2_000_000 {
        _ = asUser(["/bin/mv", "-f", path, path + ".old"])
    }
    let exists = asUser(["/bin/test", "-e", path]).0 == 0
    let (st, cur) = exists ? asUser(["/bin/cat", path]) : (1, "")
    if exists && st != 0 { log("拦截记录：读不到原文件，这条没写进去（\(path)）：\(line.components(separatedBy: "\n").first ?? "")"); return }
    var old = cur
    if !exists {
        old = """
        # Claude 拦截记录（由 claude-guard 写入）
        # 两种记录：
        #   已拦下（防火墙）        —— 有程序想绕开 Clash 直连 Anthropic，被防火墙拦下，没有发出去
        #   已拦下（防火墙，Clash 未就绪时经 Clash 访问）—— Clash 走错节点等情况下，浏览器等经 Clash 访问 Claude 被挡住
        #   已关闭 Claude（保护程序）—— Clash 没就绪或 Claude 走错了节点，Claude 被关掉
        # “实际”= Claude 当时真正会走的出口：走了别的节点就写那个节点/IP，只有直连时才是你的真实 IP。
        # 平时这里应该是空的。
        # 保护程序本身的运行日志在 /Library/Logs/ClaudeGuard/guard.log
        # 最新的记录在最上面。
        # ⚠️ 这个文件里有你的真实 IP 和所在城市。求助时不要原样公开贴出来，先把 IP 删掉。

        """
    }
    // 新记录插在说明文字下面、旧记录上面（最新的在最上面）
    var lines = old.components(separatedBy: "\n")
    var headEnd = 0
    while headEnd < lines.count, lines[headEnd].hasPrefix("#") || (lines[headEnd].isEmpty && headEnd + 1 < lines.count && lines[headEnd + 1].hasPrefix("#")) { headEnd += 1 }
    let head = lines[..<headEnd].joined(separator: "\n")
    lines.removeFirst(headEnd)
    while let f = lines.first, f.isEmpty { lines.removeFirst() }
    // 拆成一条条记录（以日期开头的行开始），按时间插入
    var entries: [[String]] = []
    for l in lines {
        if l.hasPrefix("20") { entries.append([l]) }
        else if !l.isEmpty, !entries.isEmpty { entries[entries.count - 1].append(l) }
    }
    let newKey = String(line.prefix(19))
    let idx = entries.firstIndex(where: { String($0[0].prefix(19)) <= newKey }) ?? entries.count
    entries.insert(line.components(separatedBy: "\n"), at: idx)
    let out = head + "\n\n" + entries.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") + "\n"
    // 先写到同目录下的随机临时文件（mktemp，不会撞上已有文件），写完再改名替换，中途出错不会留下半个文件
    let (ws, _) = asUser(["/bin/sh", "-c", "t=$(/usr/bin/mktemp \"$1.XXXXXX\") && /bin/cat > \"$t\" && /bin/mv -f \"$t\" \"$1\" || { /bin/rm -f \"$t\"; exit 1; }", "sh", path], stdin: out)
    if ws != 0 { log("拦截记录：写入失败（\(path)）") }
}

let countryNames: [String: String] = ["CN": "中国", "HK": "中国香港", "TW": "中国台湾", "MO": "中国澳门", "KR": "韩国", "JP": "日本",
    "US": "美国", "SG": "新加坡", "AU": "澳大利亚", "GB": "英国", "DE": "德国", "FR": "法国", "NL": "荷兰", "CA": "加拿大",
    "RU": "俄罗斯", "IN": "印度", "TH": "泰国", "MY": "马来西亚", "VN": "越南", "PH": "菲律宾", "ID": "印度尼西亚", "TR": "土耳其",
    "AE": "阿联酋", "BR": "巴西", "AR": "阿根廷", "IT": "意大利", "ES": "西班牙", "SE": "瑞典", "CH": "瑞士", "NZ": "新西兰"]
func countryZh(_ c: String) -> String {
    let u = c.uppercased()
    return countryNames[u] ?? Locale(identifier: "zh_CN").localizedString(forRegionCode: u) ?? u   // 表里没有的用系统自带的中文名
}

/// Clash 里有没有这个节点（机场改了节点名后，旧名字就没了）。读不到接口时当作“有”，交给别的检查
func nodeExists(_ name: String) -> Bool {
    let enc = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
    // 只有明确返回 404 才算“没有”；连不上、超时等交给别的检查
    guard let (code, _) = mihomoRaw(mihomo, "/proxies/\(enc)") else { return true }
    return code != 404
}

/// 这个名字在 Clash 里是不是策略组（组里有多个可选节点）
var groupCache: [String: Bool] = [:]
func isGroup(_ name: String) -> Bool {
    if let c = groupCache[name] { return c }
    let enc = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
    guard let o = mihomoGet("/proxies/\(enc)") as? [String: Any] else { return false }
    let g = o["all"] != nil
    groupCache[name] = g
    return g
}

/// 顺着 Clash 的策略组找到最终节点名（如 策略组 → 具体节点）
func resolveNode(_ name: String) -> String {
    var cur = name
    for _ in 0..<6 {
        let enc = cur.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? cur
        guard let o = mihomoGet("/proxies/\(enc)") as? [String: Any], let now = o["now"] as? String, !now.isEmpty else { break }
        cur = now
    }
    return cur
}

func defaultIface() -> String {
    let (_, out) = runCmd("/sbin/route", ["-n", "get", "default"])
    for l in out.split(separator: "\n") where l.contains("interface:") {
        return l.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "en0"
    }
    return "en0"
}

enum ActualExit { case text(String); case direct(String) }   // direct(网卡) = 需要现场查公网 IP

/// Claude 此刻实际会从哪里出去（在主队列调用）
func currentActualExit() -> ActualExit {
    if !tunOK || clashDown { return .direct(defaultIface()) }
    if clashMode == "direct" { return .direct(defaultIface()) }
    if clashMode == "global" {
        let n = resolveNode("GLOBAL")
        return n == "DIRECT" ? .direct(defaultIface()) : .text("经「\(n)」节点（Clash 处于全局模式）")
    }
    if !clashOK { return .direct(defaultIface()) }   // 规则模式但 TUN 关了
    if !rulesOK {
        let n = wrongRuleProxy.isEmpty ? "?" : resolveNode(wrongRuleProxy)
        return n == "DIRECT" ? .direct(defaultIface()) : .text("经「\(n)」节点（Claude 规则指向错了）")
    }
    if !exitOK && !badExitIP.isEmpty {
        return .text("\(badExitIP)（\(countryZh(badExitLoc))，经「\(cfg.expectedNode)」节点，出口地区不对）")
    }
    if exitStaleSince != nil || !exitOK { return .text("经「\(cfg.expectedNode)」节点（正在确认出口国家）") }
    return .text("未知")
}

func expectedExitText() -> String {
    goodExitIP.isEmpty ? "\(cfg.expectedNode)（\(countryZh(cfg.expectedLoc))）" : "\(goodExitIP)（\(countryZh(cfg.expectedLoc))，\(cfg.expectedNode) 出口）"
}

/// 写一条记录；实际出口如需现场查询则在后台查完再写
func writeRecord(time tsText: String, title: String, target: String, actual: ActualExit, why: String, prog: String, then: ((String) -> Void)? = nil) {
    let should = expectedExitText()
    let ep = mihomo
    blockWriteQueue.async {
        let actualText: String
        switch actual {
        case .text(let t): actualText = t
        case .direct(let ifc):
            let net = ifaceDisplay(ifc)
            if let (pip, where_) = publicIP(iface: ifc, ep: ep) {
                actualText = "\(pip)（\(where_)，本机\(net)直连，也就是你的真实 IP）"
            } else {
                actualText = "本机\(net)直连（你的真实 IP，当时没查到具体地址）"
            }
        }
        writeBlockLine("""
        \(tsText)  \(title)
            想去：\(target)
            本应走：\(should)
            实际：\(actualText)
            当时：\(why)
            程序：\(prog)
        """)
        then?(actualText)
    }
}

/// ip 是否落在拦截表（网段或单个地址）里
func inBlockList(_ ip: String) -> Bool {
    func bytes(_ s: String) -> [UInt8]? {
        var a4 = in_addr(); var a6 = in6_addr()
        if inet_pton(AF_INET, s, &a4) == 1 { return withUnsafeBytes(of: &a4) { Array($0) } }
        if inet_pton(AF_INET6, s, &a6) == 1 { return withUnsafeBytes(of: &a6) { Array($0) } }
        return nil
    }
    guard let x = bytes(ip) else { return false }
    for e in fwEntries() {
        let parts = e.split(separator: "/")
        guard let net = bytes(String(parts[0])), net.count == x.count else { continue }
        let bits = parts.count > 1 ? Int(parts[1]) ?? net.count * 8 : net.count * 8
        var ok = true
        for i in 0..<net.count {
            let m = bits >= (i + 1) * 8 ? 0xff : (bits <= i * 8 ? 0 : UInt8(0xff << (8 - (bits - i * 8)) & 0xff))
            if (x[i] & UInt8(m)) != (net[i] & UInt8(m)) { ok = false; break }
        }
        if ok { return true }
    }
    return false
}

func handleBlocked(ts: Date, iface: String, src: String, ip: String, port: Int, pid: Int32, uid: UInt32) {
    guard inBlockList(ip) || tunIPs.contains(ip) else { return }   // 不是我们拦的（如系统自带规则记录的组播包），忽略
    if testingStrict() { return }   // 自测故意造成的拦截，不记
    // macOS 的防火墙日志不提供进程号（固定填 100000），只提供发出连接的用户
    var prog: String
    if uid == 0 { prog = "系统程序（root，macOS 不提供具体进程名）" }
    else if uid < 0xFFFF_FFFE, let pw = getpwuid(uid_t(uid)) { prog = "用户「\(String(cString: pw.pointee.pw_name))」的程序（如浏览器、Claude；macOS 不提供具体进程名）" }
    else { prog = "未知（macOS 不提供）" }
    if pid > 0 && pid < 99999 {
        var b = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &b, UInt32(b.count)) > 0 { prog = (String(cString: b) as NSString).lastPathComponent }
    }
    let note = blockTargetName(ip)
    let target = "\(ip.contains(":") && port > 0 ? "[\(ip)]" : ip)\(port > 0 ? ":\(port)" : "")（\(note)）"
    let (why, transient) = reasonAt(ts)
    if var bu = burst, bu.iface == iface, bu.why == why, ts.timeIntervalSince(bu.last) < 10 {
        bu.last = max(bu.last, ts); bu.arrived = Date(); bu.count += 1
        if bu.notes[target] == nil { bu.targets.append(target); bu.notes[target] = note }
        if ip != canaryIP { bu.real = true }
        burst = bu
    } else {
        flushBurst()
        burst = BlockBurst(start: ts, last: ts, arrived: Date(), count: 1, iface: iface, why: why, prog: prog,
                           targets: [target], notes: [target: note], real: ip != canaryIP,
                           actual: !iface.hasPrefix("utun") ? .direct(iface)
                                 : why == startupReason ? .text("经 Clash 的「\(cfg.expectedNode)」节点（刚启动，出口还没测完，先挡住）")
                                 : currentActualExit(),
                           transient: transient)
    }
}

struct BlockBurst {
    var start: Date; var last: Date; var arrived: Date; var count: Int
    var iface: String; var why: String; var prog: String
    var targets: [String]; var notes: [String: String]; var real: Bool
    var actual: ActualExit           // 拦下当时的实际出口（等 10 秒合并完再查，状态可能已经恢复，会变成“未知”）
    var transient = false            // 保护性暂挡：只写运行日志，不写拦截记录、不弹通知
}
var burst: BlockBurst? = nil
let hmsFmt: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss"; return f }()

/// 把一阵连续的拦截（IPv4/IPv6 同时尝试、反复重试）写成一条
func flushBurst() {
    guard let b = burst else { return }
    burst = nil
    var order: [String] = []; var byNote: [String: [String]] = [:]
    for t in b.targets {
        let n = b.notes[t] ?? ""
        let addr = t.components(separatedBy: "（").first ?? t
        if byNote[n] == nil { order.append(n) }
        byNote[n, default: []].append(addr)
    }
    let targetText = order.map { "\(byNote[$0]!.joined(separator: "、"))（\($0)）" }.joined(separator: "；")
    let same = hmsFmt.string(from: b.start) == hmsFmt.string(from: b.last)
    let timeText = blockFmt.string(from: b.start) + (same ? "" : " → \(hmsFmt.string(from: b.last))")
    // 测试地址（检查状态时故意连的）只写运行日志，不进拦截记录、不查真实 IP
    if !b.real { log("自检：测试地址 \(canaryIP) 经 \(b.iface) 被防火墙拦下（拦截正常）"); return }
    let viaTun = b.iface.hasPrefix("utun")
    // 保护性暂挡：刚启动、睡眠唤醒/换网络后、Clash 刚恢复，还没发现任何真问题，只是先挡住等出口测完（通常 1～2 秒）。
    // 只写运行日志，不写拦截记录、不弹通知，免得每次开盖都报警
    if viaTun && b.transient {
        log("防火墙：\(b.why)，先挡住经 Clash 访问 Claude 的 \(b.count) 次请求（保护性暂挡，不写拦截记录）")
        return
    }
    let title = (viaTun ? "已拦下（防火墙，Clash 未就绪时经 Clash 访问）" : "已拦下（防火墙）") + (b.count > 1 ? "，共 \(b.count) 次" : "")
    writeRecord(time: timeText, title: title, target: targetText, actual: b.actual, why: b.why, prog: b.prog) { actualText in
        queue.async {
            log("防火墙拦截 \(b.count) 次：想去 \(targetText)，实际 \(actualText)（当时：\(b.why)）")
            notify("Claude 保护：已拦截", viaTun ? "Clash 没就绪，浏览器等程序经 Clash 访问 Claude 被挡住 \(b.count) 次。" : "有程序想直连 Anthropic，已拦下 \(b.count) 次。详情见 ~/Library/Logs/Claude/Claude 拦截记录/拦截记录.log", key: "blocked", minInterval: 60)
        }
    }
}

let blockWriteQueue = DispatchQueue(label: "claude-guard.blocklog")
var publicIPCache: [String: (String, String, Date)] = [:]

/// 查这块网卡直连时的公网 IP 和位置（myip.ipip.net，返回中文位置）。60 秒内复用结果。
func publicIP(iface: String, ep: MihomoEP) -> (String, String)? {
    if let c = publicIPCache[iface], Date().timeIntervalSince(c.2) < 60 { return (c.0, c.1) }
    let host = "myip.ipip.net"
    var args = ["-s", "-m", "4", "--interface", iface]
    // Clash 还在时系统 DNS 给的是假地址，先问 Clash 要真实地址；Clash 不在就用系统 DNS
    do {
        let target = ep.sock.isEmpty ? ["http://\(ep.host):\(ep.port)/dns/query?name=\(host)&type=A"] : ["--unix-socket", ep.sock, "http://localhost/dns/query?name=\(host)&type=A"]
        let (_, out) = runCmd("/usr/bin/curl", ["-s", "-m", "2", "--noproxy", "*", "-H", "Authorization: Bearer \(ep.secret)"] + target)
        if let d = out.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let ans = o["Answer"] as? [[String: Any]],
           let real = ans.first(where: { ($0["type"] as? Int) == 1 })?["data"] as? String, !isPrivateOrFake(real) {
            args += ["--resolve", "\(host):443:\(real)"]
        }
    }
    let (st, out) = runCmd("/usr/bin/curl", args + ["https://\(host)"])
    guard st == 0, let r1 = out.range(of: "当前 IP："), let r2 = out.range(of: "来自于：") else { return nil }
    let pip = out[r1.upperBound..<r2.lowerBound].trimmingCharacters(in: .whitespaces)
    let where_ = out[r2.upperBound...].split(whereSeparator: { $0 == " " || $0 == "\n" }).joined(separator: " ")
    guard !pip.isEmpty else { return nil }
    publicIPCache[iface] = (pip, where_, Date())
    return (pip, where_)
}

func u32(_ d: Data, _ o: Int, swap: Bool) -> UInt32 {
    let v = d.subdata(in: o..<(o+4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    return swap ? v.byteSwapped : v
}

/// 解析 tcpdump -w - 输出的 pcap 流（链路类型 PFLOG）
func parsePflog() {
    if !pflogHeaderDone {
        guard pflogBuf.count >= 24 else { return }
        let magic = u32(pflogBuf, 0, swap: false)
        pflogSwap = (magic == 0xd4c3b2a1 || magic == 0x4d3cb2a1)
        pflogBuf.removeFirst(24); pflogBuf = Data(pflogBuf)
        pflogHeaderDone = true
    }
    while pflogBuf.count >= 16 {
        let sec = u32(pflogBuf, 0, swap: pflogSwap), usec = u32(pflogBuf, 4, swap: pflogSwap)
        let incl = Int(u32(pflogBuf, 8, swap: pflogSwap))
        guard incl < 262144 else { pflogBuf.removeAll(); return }
        guard pflogBuf.count >= 16 + incl else { return }
        let pkt = pflogBuf.subdata(in: 16..<(16+incl))
        pflogBuf.removeFirst(16 + incl); pflogBuf = Data(pflogBuf)
        guard pkt.count >= 64 else { continue }
        let hlen = Int(pkt[0]), af = Int(pkt[1])
        let ifname = String(decoding: pkt.subdata(in: 4..<20).prefix(while: { $0 != 0 }), as: UTF8.self)
        var pid = Int32(bitPattern: u32(pkt, 48, swap: false))
        if pid > 999_999 || pid < -1 { pid = Int32(bitPattern: u32(pkt, 48, swap: true)) }
        let uid = u32(pkt, 44, swap: false)
        let off = (hlen + 3) & ~3
        guard pkt.count > off else { continue }
        let ip = pkt.subdata(in: off..<pkt.count)
        var dst = "", port = 0, srcIP = ""
        if af == Int(AF_INET), ip.count >= 20 {
            dst = ip[16..<20].map { String($0) }.joined(separator: ".")
            srcIP = ip[12..<16].map { String($0) }.joined(separator: ".")
            let ihl = Int(ip[0] & 0x0f) * 4, proto = ip[9]
            if (proto == 6 || proto == 17), ip.count >= ihl + 4 { port = Int(ip[ihl+2]) << 8 | Int(ip[ihl+3]) }
        } else if af == Int(AF_INET6), ip.count >= 40 {
            var a = [CChar](repeating: 0, count: 64)
            var raw = [UInt8](ip[24..<40])
            inet_ntop(AF_INET6, &raw, &a, 64)
            dst = String(cString: a)
            var sraw = [UInt8](ip[8..<24]); var sa = [CChar](repeating: 0, count: 64)
            inet_ntop(AF_INET6, &sraw, &sa, 64); srcIP = String(cString: sa)
            let nh = ip[6]
            if (nh == 6 || nh == 17), ip.count >= 44 { port = Int(ip[42]) << 8 | Int(ip[43]) }
        } else { continue }
        let ts = Date(timeIntervalSince1970: Double(sec) + Double(usec) / 1e6)
        queue.async { handleBlocked(ts: ts, iface: ifname, src: srcIP, ip: dst, port: port, pid: pid, uid: uid) }
    }
}

func startPflogReader() {
    guard getuid() == 0, firewallWanted(), fwBase == 1 else { return }
    if let p = pflogProc, p.isRunning { return }
    _ = runCmd("/usr/bin/pkill", ["-f", "^/usr/sbin/tcpdump -n -U -i pflog0 -w -"])   // 清理上次残留
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/tcpdump")
    p.arguments = ["-n", "-U", "-i", "pflog0", "-w", "-"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    pflogQueue.sync { pflogBuf = Data(); pflogHeaderDone = false }
    out.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { h.readabilityHandler = nil; return }
        pflogQueue.async { pflogBuf.append(d); parsePflog() }
    }
    do { try p.run(); pflogProc = p; log("拦截记录：已开始，记录写在 \(blockLogPath())") }
    catch { log("拦截记录：启动 tcpdump 失败：\(error)") }
}

func stopPflogReader() {
    if let p = pflogProc, p.isRunning { p.terminate() }
    pflogProc = nil
}

func isPrivateOrFake(_ ip: String) -> Bool {
    let p = ["198.18.", "198.19.", "10.", "192.168.", "127.", "0.", "169.254.", "fd", "fe80", "::1", "fc"]
    if p.contains(where: { ip.lowercased().hasPrefix($0) }) { return true }
    if ip.hasPrefix("172.") , let b = Int(ip.split(separator: ".")[1]), (16...31).contains(b) { return true }
    return false
}

/// 解析域名，把落在固定网段之外的新 IP 补进拦截表（只在 Clash 正常时做，避免直连解析）。
/// 新旧结果取并集，7 天没再出现的才删（CDN 轮换 IP 时，程序可能还在用旧 IP）
func refreshExtras() {
    refreshTunIPs()
    guard tunOK && clashOK, let domains = cfg.blockDomains, !domains.isEmpty else { return }
    let now = Date()
    for d in domains {
        for t in ["A", "AAAA"] {
            guard let obj = mihomoGet("/dns/query?name=\(d)&type=\(t)") as? [String: Any],
                  let ans = obj["Answer"] as? [[String: Any]] else { continue }
            for a in ans {
                if let ty = a["type"] as? Int, ty == 1 || ty == 28,
                   let ip = a["data"] as? String, !isPrivateOrFake(ip) { extraSeen[ip] = now; ipDomain[ip] = d }
            }
        }
    }
    extraSeen = extraSeen.filter { now.timeIntervalSince($0.value) < 7 * 86400 }
    let ips = extraSeen.keys.sorted()
    guard !ips.isEmpty, Set(ips) != Set(extraIPs) else { return }
    let added = Set(ips).subtracting(extraIPs), removed = Set(extraIPs).subtracting(ips)
    extraIPs = ips
    try? ips.map { "\($0) \(ipDomain[$0] ?? "-") \(Int(extraSeen[$0]?.timeIntervalSince1970 ?? 0))" }.joined(separator: "\n").write(toFile: stateDir() + "/extra-ips.txt", atomically: true, encoding: .utf8)
    log("防火墙：解析结果更新，拦截表额外地址共 \(ips.count) 个（新增 \(added.count)，过期删除 \(removed.count)）")
    if fwActive { _ = runCmd(pfctl, ["-a", pfAnchor, "-t", "claude_block", "-T", "replace"] + fwEntries()) }
}

/// 用系统 DNS 解析 Claude 的域名。Clash 是 fake-ip 模式时，浏览器拿到的是 198.18.x.x 这类假地址、按它连 TUN，
/// 所以“未就绪时挡住经 TUN 访问 Claude”必须按这些地址挡。在后台解析，完成后回主队列更新拦截表
var tunRefreshInFlight = false
func systemResolve(_ hosts: [String]) -> [String] {
        var got: [String] = []
        for h in hosts {
            var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var res: UnsafeMutablePointer<addrinfo>? = nil
            guard getaddrinfo(h, nil, &hints, &res) == 0 else { continue }
            var p = res
            while let ai = p {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf).components(separatedBy: "%").first ?? ""
                    if !ip.isEmpty, !ip.hasPrefix("127."), ip != "::1", ip != "0.0.0.0", ip != "::" { got.append(ip + " " + h) }
                }
                p = ai.pointee.ai_next
            }
            freeaddrinfo(res)
        }
        return got
}
var lastTunRefresh = Date.distantPast
func refreshTunIPs() {
    guard tunOK && clashTunOn, !tunRefreshInFlight else { return }
    lastTunRefresh = Date()
    let hosts = Array(Set((cfg.blockDomains ?? []) + (cfg.requiredHosts ?? [])))
    tunRefreshInFlight = true
    DispatchQueue.global().async {
        let got = systemResolve(hosts)
        queue.async {
            tunRefreshInFlight = false
            var ips: [String] = []
            for g in got { let parts = g.split(separator: " ").map(String.init); if !ips.contains(parts[0]) { ips.append(parts[0]); ipDomain[parts[0]] = parts[1] } }
            guard !ips.isEmpty, Set(ips) != Set(tunIPs) else { return }
            tunIPs = ips
            if fwActive { _ = runCmd(pfctl, ["-a", pfAnchor, "-t", "claude_tun", "-T", "replace"] + tunIPs) }
        }
    }
}

func loadExtrasCache() {
    if let s = try? String(contentsOfFile: stateDir() + "/extra-ips.txt", encoding: .utf8) {
        for line in s.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init)
            guard let ip = parts.first, !isPrivateOrFake(ip) else { continue }
            if parts.count > 1, parts[1] != "-" { ipDomain[ip] = parts[1] }
            let ts = parts.count > 2 ? Double(parts[2]) ?? 0 : 0
            extraSeen[ip] = ts > 0 ? Date(timeIntervalSince1970: ts) : Date()
        }
        extraIPs = extraSeen.keys.sorted()
    }
}

// MARK: - 判定与执行

var procTimer: DispatchSourceTimer?
var procFast = false

/// 未就绪时把进程检查加快到 0.1 秒，就绪后恢复 0.5 秒
func setProcFast(_ fast: Bool) {
    guard fast != procFast, let t = procTimer else { return }
    procFast = fast
    let ms = fast ? (cfg.notReadyProcIntervalMs ?? 100) : cfg.procIntervalMs
    t.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms), leeway: .milliseconds(fast ? 20 : 100))
}

var lastLocalOK = true
var lastDryRunSig = ""
var lastKillNames = ""
var lastKillLog = Date.distantPast
var suppressedKills = 0
var killedAt: [pid_t: Date] = [:]
var lastStatus = ""
/// 当前状态写进 status.txt（所有人可读），给「检查状态」用：它据此决定要不要测出口，避免用真实 IP 直连
/// 防火墙当前状态（单独报告：防火墙没启用时 Claude 照样可以“就绪”，但只剩“关闭 Claude”这一层保护）
func firewallState() -> String {
    if cfg.paused ?? false { return "paused" }
    if !(cfg.firewall ?? true) { return "disabled" }   // 配置里关掉了
    if fwBase == -1 { return "conflict" }               // 别的软件在用 pf，为避免冲突没启用
    if !fwActive { return "off" }                       // 还没加载上或加载失败
    return fwStrictActive ? "strict" : "on"
}
func writeStatus(_ state: String, _ text: String) {
    let line = "\(state)\t\(text)\t\(cfg.expectedNode)\t\(cfg.expectedLoc)\t\(firewallState())"
    guard line != lastStatus, getuid() == 0 else { return }
    lastStatus = line
    let p = stateDir() + "/status.txt"
    try? (blockFmt.string(from: Date()) + "\t" + line + "\n").write(toFile: p, atomically: true, encoding: .utf8)
    chmod(p, 0o644)
}

func evaluate() {
    // 本地检查从“不通过”恢复为“通过”时（如 Clash 重启完成），马上补测一次出口
    let localOK = tunOK && clashOK && rulesOK
    if localOK && !lastLocalOK {
        // Clash 刚恢复：上一次的出口结果不能再用（重启后节点可能暂时走错），复测通过前不放行 Claude
        exitOK = false; exitPending = true; exitReason = "Clash 刚恢复，正在复测出口"; badExitIP = ""; badExitLoc = ""
        checkExit()
    }
    if localOK && !lastLocalOK { refreshTunIPs() }   // Clash 重启后 fake-ip 地址可能变了
    if fwStrictActive && tunIPs.isEmpty && Date().timeIntervalSince(lastTunRefresh) > 5 { refreshTunIPs() }   // 未就绪却还没有地址：补解析
    lastLocalOK = localOK
    if cfg.paused ?? false { setProcFast(false); writeStatus("paused", "保护已暂停"); return }   // 暂停：不关 Claude
    // 先把防火墙切到该有的状态，再判断要不要关 Claude（“复测中”能不能不关，要看防火墙是否已经封住）
    // 状态历史的时间：防火墙变严时按“切换前”记（切换后马上被挡的请求算新状态），
    // 变松时按“切换后”记（切换完成前还在被挡的请求算旧状态）
    let switchAt = Date()
    if fwActive && (tunInterface(tunAddr()) != nil && fwStrictWanted()) != fwStrictActive { applyFirewall() }
    let reason = currentReason()
    let ready = (reason == nil)
    setProcFast(!ready)
    let stateText = reason ?? (exitStaleSince != nil ? "\(exitStaleWhy)后正在复测出口" : "已就绪")
    // 复测出口期间（睡眠唤醒/换网络后）：不关 Claude，但对「检查状态」等来说算未就绪，它们不会去测
    writeStatus(ready && exitStaleSince == nil ? "ready" : "notready", stateText)
    // 保护性暂挡：复测中（唤醒/换网络），或者本地检查都对、出口只是还没测出结果
    let transient = (reason == nil && exitStaleSince != nil) || (reason != nil && tunOK && clashOK && rulesOK && !exitOK && exitPending)
    if stateHistory.last?.text != stateText || stateHistory.last?.transient != transient {
        stateHistory.append((stateBackdate ?? (fwStrictActive ? switchAt : Date()), stateText, transient))
        if stateHistory.count > 100 { stateHistory.removeFirst(stateHistory.count - 100) }
    }
    if ready { lastKillRecordReason = "" }
    if lastReadyState != ready || (reason ?? "") != lastReasonLogged {
        if ready {
            log("状态：就绪（TUN 在、规则模式、Claude → \(cfg.expectedNode)\(lastExitIP.isEmpty ? "" : "、出口 \(lastExitIP)")）")
            if lastReadyState == false {
                notify("Claude 保护", "Clash 已就绪，可以打开 Claude 了", key: "ready", minInterval: 30)
            }
        } else {
            log("状态：未就绪 —— \(reason!)")
        }
        lastReadyState = ready
        lastReasonLogged = reason ?? ""
    }
    guard !ready else { killedAt.removeAll(); return }
    let now0 = Date()
    killedAt = killedAt.filter { now0.timeIntervalSince($0.value) < 10 }
    // 已经发过结束信号的进程不再重复处理（避免刷屏、避免重复记录）
    let procs = claudePids().filter { killedAt[$0.0] == nil }
    guard !procs.isEmpty else { return }
    let names = Set(procs.map { ($0.1 as NSString).lastPathComponent }).sorted().joined(separator: ", ")
    if cfg.dryRun {
        let sig = procs.map { String($0.0) }.sorted().joined(separator: ",")
        if sig == lastDryRunSig { return }   // 同一批进程只记一次
        lastDryRunSig = sig
        log("应结束 \(procs.count) 个 Claude 进程（演练，未执行）：\(names)")
        notify("Claude 保护（演练）", "\(reason!)。正式模式下会结束 Claude。", key: "kill")
        return
    }
    if fwActive && fwStrictActive && !tunIPs.isEmpty {
        // 防火墙已经把 Claude 的网络（直连和经 Clash）都封死了：先让它正常退出（存好草稿、命令行版恢复终端），
        // 0.25 秒后还没退的再强制结束。这时它想上报什么也发不出去
        for (pid, _) in procs { kill(pid, SIGTERM); killedAt[pid] = now0 }
        let pids = procs.map { $0.0 }
        queue.asyncAfter(deadline: .now() + 0.25) { for p in pids where kill(p, 0) == 0 { kill(p, SIGKILL) } }
    } else {
        // 防火墙没封死（没装上、没有 TUN、地址表还空着）：先全部冻结（SIGSTOP：立刻停住，不能再发任何数据），再强制结束（SIGKILL）。
        // 不用“礼貌退出”：Claude 收到后会先上报遥测、同步会话，这些数据可能从错的 IP 发出去
        for (pid, _) in procs { kill(pid, SIGSTOP) }
        for (pid, _) in procs { kill(pid, SIGKILL); killedAt[pid] = now0 }
    }
    if reason! != lastKillRecordReason {
        lastKillRecordReason = reason!
        writeRecord(time: blockFmt.string(from: Date()), title: "已关闭 Claude（保护程序）",
                    target: "Anthropic（Claude 桌面版 / Claude Code）", actual: currentActualExit(),
                    why: reason!, prog: "关闭了 \(procs.count) 个进程：\(names)")
    }
    let nowK = Date()
    if names == lastKillNames && nowK.timeIntervalSince(lastKillLog) < 5 {
        suppressedKills += procs.count
    } else {
        log("已结束 \(procs.count) 个 Claude 进程：\(names)" + (suppressedKills > 0 ? "（此前另有 \(suppressedKills) 个同类进程被结束，日志已合并）" : ""))
        lastKillNames = names; lastKillLog = nowK; suppressedKills = 0
    }
    // 出口国家不对时，把话说清楚：节点名对不上实际出口，多半是节点临时跳了（只改通知文字，不影响判断）
    var killBody = "已关闭 Claude：\(reason!)。设置有问题可重新运行安装向导检查"
    if reason!.hasPrefix("出口不对："), !badExitLoc.isEmpty {
        killBody = "已关闭 Claude：节点「\(cfg.expectedNode)」实际出口在 \(badExitLoc)，不是 \(cfg.expectedLoc)。可能是节点临时跳了，会自动复测；一直这样就换节点"
    }
    notify("Claude 保护", killBody, key: "kill")
}

func reloadConfigIfChanged() {
    let m = (try? FileManager.default.attributesOfItem(atPath: configPath)[.modificationDate] as? Date) ?? nil
    guard m != configMTime, let c = loadConfig() else { return }
    configMTime = m
    let modeChanged = c.dryRun != cfg.dryRun
    let nodeChanged = c.expectedNode != cfg.expectedNode || c.expectedLoc != cfg.expectedLoc
    if nodeChanged { goodExitIP = "" }
    cfg = c
    groupCache.removeAll()
    if nodeChanged { exitOK = false; exitPending = true; exitReason = "节点/地区设置刚更换，正在复测出口"; badExitIP = ""; badExitLoc = ""; checkClash() }
    log("配置已重新加载（\(cfg.dryRun ? "演练" : "正式")模式，节点 \(cfg.expectedNode)）")
    if modeChanged { lastReasonLogged = "\u{0}" }
    if cfg.paused ?? false { log("保护已暂停：不关闭 Claude，防火墙拦截已移除") }
    checkRules()
    fwBase = 0
    applyFirewall(force: true)
    checkExit()        // 节点/地区要求可能变了，马上复测出口
}

// MARK: - 主程序

if let i = args.firstIndex(of: "--test-pflog"), i + 1 < args.count {   // 测试：解析一个 pcap 文件
    let d = FileManager.default.contents(atPath: args[i+1]) ?? Data()
    loadExtrasCache()
    pflogQueue.sync { pflogBuf = d; parsePflog() }
    queue.sync { flushBurst() }
    blockWriteQueue.sync {}
    exit(0)
}

if cleanupMode {
    _ = runCmd(pfctl, ["-a", pfAnchor, "-F", "all"])
    let tokenFile = stateDir() + "/pf.token"
    if let t = try? String(contentsOfFile: tokenFile, encoding: .utf8) {
        _ = runCmd(pfctl, ["-X", t.trimmingCharacters(in: .whitespacesAndNewlines)])
        try? FileManager.default.removeItem(atPath: tokenFile)
    }
    _ = runCmd("/usr/bin/pkill", ["-f", "^/usr/sbin/tcpdump -n -U -i pflog0 -w -"])
    print("已移除防火墙拦截规则并释放 pf 令牌")
    exit(0)
}

if let i = args.firstIndex(of: "--probe"), i + 2 < args.count {   // 自测用：--probe 127.0.0.1:9090 密钥
    let hp = args[i + 1].split(separator: ":")
    let ep = MihomoEP(host: String(hp[0]), port: UInt16(hp[1]) ?? 0, secret: args[i + 2])
    if let (code, body) = mihomoRaw(ep, "/version") { print(code, String(decoding: body, as: UTF8.self)) } else { print("连不上") }
    exit(0)
}
if args.contains("--test-strict") {   // 自测（需要 sudo）：临时切到“未就绪”防火墙规则，确认普通用户经 Clash 连 Claude 被挡、root 不受影响，然后恢复
    guard getuid() == 0 else { print("请用 sudo 运行"); exit(1) }
    let sf = (try? String(contentsOfFile: stateDir() + "/status.txt", encoding: .utf8)) ?? ""
    let st = sf.split(separator: "\t").dropFirst().first.map(String.init) ?? ""
    if st == "paused" { print("保护已暂停，防火墙规则已移除，没法自测。恢复保护后再试。"); exit(1) }
    // 自测要以管理员身份连 claude.ai（管理员不受防火墙限制），只在已就绪（规则、节点、出口都对）时做，免得测试请求走错节点或直连
    if st != "ready" { print("保护现在不是“已就绪”，为了不让测试请求用真实 IP 或别国 IP 连 Claude，先不自测。双击「检查状态.command」看原因，改好后再试。"); exit(1) }
    // 告诉正在运行的保护程序：接下来 30 秒是自测，拦截不写记录、不弹通知，也别去“修正”防火墙规则
    let marker = stateDir() + "/testing-strict"
    FileManager.default.createFile(atPath: marker, contents: Data())
    defer { try? FileManager.default.removeItem(atPath: marker) }
    _ = discoverMihomo(reason: "自测")
    guard let tun = tunInterface(tunAddr()) else { print("没有 TUN 网卡，无法自测"); exit(1) }
    loadExtrasCache()
    for g in systemResolve(Array(Set((cfg.blockDomains ?? []) + (cfg.requiredHosts ?? [])))) {
        let p = g.split(separator: " ").map(String.init); if !tunIPs.contains(p[0]) { tunIPs.append(p[0]) }
    }
    print("TUN 网卡 \(tun)；Claude 域名在本机解析到 \(tunIPs.count) 个地址（fake-ip 模式下是 198.18.x.x）")
    let normal = fwRules(tun: tun, strict: false), strict = fwRules(tun: tun, strict: true)
    func trace(_ asUser: Bool) -> String {
        let a = asUser ? ["-u", "#\(cfg.userUID)", "/usr/bin/curl"] : ["/usr/bin/curl"]
        let (_, o) = runCmd(asUser ? "/usr/bin/sudo" : "/usr/bin/curl", (asUser ? a : []) + ["-s", "-m", "6", "https://claude.ai/cdn-cgi/trace"])
        return o.split(separator: "\n").filter { $0.hasPrefix("ip=") || $0.hasPrefix("loc=") }.joined(separator: " ")
    }
    let before = trace(true)
    print("1. 正常规则下，普通用户经 Clash 连 claude.ai：\(before.isEmpty ? "❌ 连不上（先确认 Clash 正常）" : "✅ \(before)")")
    _ = runCmd(pfctl, ["-a", pfAnchor, "-f", "-"], stdin: strict)
    let u = trace(true), r = trace(false)
    // 恢复成保护程序“此刻”该有的规则（重新读它的状态，不用开始时读的）：测试这几秒里它若转成未就绪，
    // 就恢复成未就绪的规则，别把它的拦截悄悄解除
    let nowSF = ((try? String(contentsOfFile: stateDir() + "/status.txt", encoding: .utf8)) ?? "")
        .trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    let stillReady = nowSF.count > 1 && nowSF[1] == "ready" && (nowSF.count < 6 || nowSF[5] == "on")
    _ = runCmd(pfctl, ["-a", pfAnchor, "-f", "-"], stdin: stillReady ? normal : strict)
    print("2. 切到“未就绪”规则后，普通用户（如浏览器）：\(u.isEmpty ? "✅ 被挡住" : "❌ 没挡住：\(u)")")
    print("3. 同时，保护程序自己（root）测出口：\(r.isEmpty ? "❌ 也被挡了（保护程序将无法自己恢复）" : "✅ 正常：\(r)")")
    if !stillReady { print("4. 已恢复（测试期间保护程序转成了“未就绪”，所以恢复成未就绪的规则，普通用户本来就连不上）") }
    else { print("4. 已恢复正常规则：\(trace(true).isEmpty ? "❌ 普通用户仍连不上" : "✅ 普通用户又能连上")") }
    Thread.sleep(forTimeInterval: 1)   // 等保护程序把最后几个被拦的包处理完（它看到标记就不记），再删标记
    try? FileManager.default.removeItem(atPath: marker)
    exit(0)
}

if onceMode {
    print("Clash 接口: \(discoverMihomo(reason: "单次检查") ? "\(mihomo.desc)（来自 \(mihomo.from)）" : "没找到")")
    tunOK = hasIPv4(tunAddr())
    checkClash(); checkClash()
    checkRules()
    print("TUN(\(tunAddr())): \(tunOK ? "在" : "不在")")
    print("Clash: \(clashOK ? "规则模式 + TUN 已开" : clashReason)")
    print("规则: \(rulesOK ? "Claude → \(cfg.expectedNode)" : rulesReason)")
    let procs = claudePids()
    print("Claude 进程: \(procs.count) 个")
    for (pid, path) in procs.prefix(20) { print("  \(pid) \(path)") }
    let sem = DispatchSemaphore(value: 0)
    if tunOK && clashOK && rulesOK {
        exitTrace { ip, loc in
            print("出口: ip=\(ip ?? "?") loc=\(loc ?? "?")")
            if let ip = ip, let loc = loc {
                exitOK = loc == cfg.expectedLoc && (cfg.allowedIPs.isEmpty || cfg.allowedIPs.contains(ip))
                if !exitOK { exitReason = "出口不对：\(ip)（\(loc)）" }
            } else { exitReason = "测不到出口（节点不通或没网）" }
            sem.signal()
        }
        sem.wait()
    } else {
        print("出口: 本地检查未通过，跳过实测（避免直连）")
    }
    let r = currentReason()
    print("结论: \(r == nil ? "就绪，放行 Claude" : "未就绪 —— \(r!) → \(cfg.dryRun ? "演练：只提醒" : "会结束 Claude")")")
    exit(0)
}

if !discoverMihomo(reason: "启动") { log("暂时找不到 Clash 内核的控制接口，之后每 5 秒重试") }
log("claude-guard v\(appVersion) 启动（\(cfg.dryRun ? "演练" : "正式")模式，节点 \(cfg.expectedNode)，地区 \(cfg.expectedLoc)）")
queue.sync {
    loadExtrasCache()
    applyFirewall(force: true)      // 开机第一时间：没有 TUN 时直接全部拦截
    tunOK = hasIPv4(tunAddr())
    checkClash()
    if tunOK && clashTunOn {
        // 开机先同步解析一次 Claude 域名（fake-ip 下只在本机分配假地址，几毫秒），未就绪规则一上来就能挡住浏览器
        final class IPBox { let lock = NSLock(); var v: [String] = [] }
        let box = IPBox(), sem = DispatchSemaphore(value: 0)
        let hosts = Array(Set((cfg.blockDomains ?? []) + (cfg.requiredHosts ?? [])))
        DispatchQueue.global().async { let g = systemResolve(hosts); box.lock.lock(); box.v = g; box.lock.unlock(); sem.signal() }
        _ = sem.wait(timeout: .now() + 3)
        box.lock.lock(); let got = box.v; box.lock.unlock()
        for g in got { let p = g.split(separator: " ").map(String.init); if !tunIPs.contains(p[0]) { tunIPs.append(p[0]); ipDomain[p[0]] = p[1] } }
        lastTunRefresh = Date()
        if !tunIPs.isEmpty { applyFirewall(force: true) }
    }
    checkRules()
    if tunOK && clashOK && rulesOK {          // 先实测一次出口再放行（最多等 10 秒；测不到就保持“未就绪”，之后每 5 秒重试）
        // 回调在网络线程里执行：只把结果放进加锁的盒子，等完以后在主队列里处理。超时后才回来的结果直接丢弃，不碰全局状态
        final class Box { let lock = NSLock(); var r: (String?, String?)? = nil }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        exitInFlight = true
        exitTrace { ip, loc in box.lock.lock(); box.r = (ip, loc); box.lock.unlock(); sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        box.lock.lock(); let r = box.r; box.lock.unlock()
        exitInFlight = false
        lastExitAttempt = Date()
        if let r = r, let ip = r.0, let loc = r.1 {
            let ok = loc == cfg.expectedLoc && (cfg.allowedIPs.isEmpty || cfg.allowedIPs.contains(ip))
            exitOK = ok; lastExitIP = ip; exitPending = false
            if ok { goodExitIP = ip; exitReason = "" } else { badExitIP = ip; badExitLoc = loc; exitReason = "出口不对：\(ip)（\(loc)），应为 \(cfg.expectedLoc)" }
            log("出口检测：ip=\(ip) loc=\(loc) → \(ok ? "通过" : "不通过")")
        } else {
            exitReason = "刚启动，还没测到出口（节点不通或没网），正在重试"; exitPending = false
            log("出口检测：启动时没测到出口，保持未就绪，稍后重试")
        }
    }
    evaluate()
    refreshExtras()
}

func makeTimer(_ interval: DispatchTimeInterval, leeway: DispatchTimeInterval, _ block: @escaping () -> Void) -> DispatchSourceTimer {
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
    t.setEventHandler(handler: block)
    t.resume()
    return t
}

procTimer = makeTimer(.milliseconds(cfg.procIntervalMs), leeway: .milliseconds(100)) {
    let wasTun = tunOK
    let iface = tunInterface(tunAddr())
    tunOK = iface != nil
    if fwActive && iface != fwTunIface { applyFirewall() }
    if tunOK && !wasTun {        // TUN 刚恢复（Clash 重启/重载完成）：立即复查模式和规则
        clashFailCount = 0
        checkClash()
        checkRules()
    }
    evaluate()
}
var lastClashTick = Date()
var lastClashTickUp = uptime()
var lastNetSig = ""
var lastPathUp: Bool? = nil
/// 睡眠唤醒或换网络后：出口可能变了。先进入“复测中”（防火墙断开 Claude 的网络，但不关 Claude），测对了马上恢复
/// restart：睡眠唤醒时重新计 1 分钟（睡前那次复测的计时作废）；网络反复闪断时不重新计，免得上限一直往后推。
/// since：这次变化其实从更早开始（唤醒：睡前最后一次检查之后），这段时间被挡的请求算到“复测中”
func markExitStale(_ why: String, restart: Bool = false, since: Date? = nil) {
    log("检测到\(why)，马上复测出口（复测通过前先断开 Claude 的网络）")
    if exitStaleSince == nil || restart { exitStaleSince = uptime(); exitStaleWhy = why }
    if let t = since { stateBackdate = t }
    exitFailCount = 0
    evaluate()
    stateBackdate = nil
    checkExit(force: true)
}
/// 系统网络变化通知：换了 Wi-Fi/有线/热点（网关或网卡变了），或断网后重新连上（哪怕还是同一个路由器）
let pathMonitor = NWPathMonitor()
pathMonitor.pathUpdateHandler = { path in
    // TUN 开着时 path.status 一直是“通”，断 Wi-Fi 也看不出来；所以看物理网卡（Wi-Fi/有线/蜂窝）在不在，以及默认路由是不是物理网卡
    let hasPhys = path.availableInterfaces.contains { $0.type == .wifi || $0.type == .wiredEthernet || $0.type == .cellular }
    queue.async {
        let (_, rt) = runCmd("/sbin/route", ["-n", "get", "default"])
        let sig = rt.components(separatedBy: "\n").filter { $0.contains("gateway:") || $0.contains("interface:") }
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        let up = hasPhys && !sig.isEmpty && !sig.contains("interface: utun")
        defer { lastPathUp = up; if up { lastNetSig = sig } }
        guard up, lastPathUp != nil else { return }   // 第一次通知只是当前状态；断网时等重新连上再测
        if lastPathUp == false { markExitStale("网络重新连上"); return }
        if !sig.isEmpty && !lastNetSig.isEmpty && sig != lastNetSig { markExitStale("网络变化（\(sig.replacingOccurrences(of: "  ", with: ""))）") }
    }
}
pathMonitor.start(queue: DispatchQueue(label: "claude-guard.path"))
let clashTimer = makeTimer(.seconds(cfg.clashIntervalSec), leeway: .milliseconds(200)) {
    reloadConfigIfChanged()
    // 每秒查一次（换订阅后节点没了，能尽快发现）；接口卡住时隔 5 秒再试
    if tunOK && !(clashFailCount > 0 && clashHung && uptime() - lastClashFail < 5) { checkClash() }
    // 睡眠唤醒（定时器停了很久）：马上复测出口。换网络由下面的系统网络通知触发
    // 判断依据：墙上时间走了很久、开机时长（不含睡眠）却没怎么走。只是程序卡了一阵两者都会走，不算唤醒
    let now = Date(), nowUp = uptime()
    let slept = now.timeIntervalSince(lastClashTick) - (nowUp - lastClashTickUp)
    let beforeSleep = lastClashTick
    lastClashTick = now; lastClashTickUp = nowUp
    if slept > 20 { markExitStale("睡眠唤醒", restart: true, since: beforeSleep.addingTimeInterval(Double(cfg.clashIntervalSec) + 0.5)) }
    // 复测：复测中或没测到（没网）每 5 秒；测到了但国家不对每 30 秒（少用错的 IP 去连 Claude）；偶尔失败过一次的每 20 秒
    let gap = (exitStaleSince != nil || (!exitOK && badExitIP.isEmpty)) ? 5.0 : !exitOK ? 30.0 : exitFailCount > 0 ? 20.0 : .infinity
    if now.timeIntervalSince(lastExitAttempt) >= gap { checkExit() }
    evaluate()
}
let rulesTimer = makeTimer(.seconds(cfg.rulesIntervalSec), leeway: .milliseconds(500)) {
    if tunOK && clashOK && clashFailCount == 0 { checkRules(); evaluate() }   // 规则没通过时也靠它复查，改好后几秒内放行
}
let tunIPsTimer = makeTimer(.seconds(600), leeway: .seconds(30)) { refreshTunIPs() }
let exitTimer = makeTimer(.seconds(cfg.exitIntervalSec), leeway: .seconds(10)) {
    checkExit()
}
queue.asyncAfter(deadline: .now() + 3) { checkExit() }
let fwVerifyTimer = makeTimer(.seconds(30), leeway: .seconds(5)) { verifyFirewall() }
let extrasTimer = makeTimer(.seconds(3600), leeway: .seconds(60)) { refreshExtras() }
let burstTimer = makeTimer(.seconds(1), leeway: .milliseconds(300)) {
    if let b = burst, Date().timeIntervalSince(b.arrived) > 10 || Date().timeIntervalSince(b.start) > 60 { flushBurst() }
}

dispatchMain()
