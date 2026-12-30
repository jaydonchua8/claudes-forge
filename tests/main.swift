// Checks for ClaudeWatch.swift. Run on a Mac: ./tests/run.sh
import AppKit
import WebKit

// Accessibility reader, against an offscreen page in a second process. Nothing is loaded from the network.
let html = { (busy: Bool) in """
<title>Trip plan - Claude</title><nav>
<a href="/chat/s1"><span>Side one</span><span role="img" aria-label="Running">.</span></a>
<a href="/chat/s2"><span>Running</span></a></nav>
<div role="article"><button aria-label="Stop">x</button><a href="/chat/zz"><span role="img" aria-label="Running">.</span></a></div>
\(busy ? #"<button aria-label="Stop response">x</button>"# : "")
""" }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

// Child mode: just show the page, so the reader looks at another process as it does in real life.
if let i = CommandLine.arguments.firstIndex(of: "--page") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let w = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    let v = WKWebView(frame: w.contentLayoutRect)
    w.contentView = v
    w.orderBack(nil)
    v.loadHTMLString(html(CommandLine.arguments[i + 1] == "busy"), baseURL: URL(string: CommandLine.arguments[i + 2])!)
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
    app.run()
}

var fails = 0
func check(_ ok: Bool, _ what: String) { if !ok { fails += 1 }; print(ok ? "ok   " : "FAIL ", what) }

final class Rig {
    var log: [String] = []
    var t = Date(timeIntervalSince1970: 1_000_000)
    lazy var core = WatchCore { [unowned self] o in
        self.log.append("\(o["hook_event_name"]!) \(o["session_id"]!) \(o["cwd"]!)" + ((o["prompt"] as? String).map { " " + $0 } ?? ""))
    }
    func wait(_ s: Double) { var left = s; while left > 0 { t += 0.5; left -= 0.5; core.tick(t) } }
    func tab(_ n: Int, _ c: [ChatState]) { core.report("tab\(n)", app: false, chats: c, ttl: 150, now: t) }
    func app(_ c: [ChatState]) { core.report("app", app: true, chats: c, ttl: 20, now: t) }
}
func chat(_ id: String, _ busy: Bool, open: Bool = true, code: Bool = false) -> ChatState {
    ChatState(id: id, title: busy ? "T" + id : "", busy: busy, open: open, code: code)
}
let A = "UserPromptSubmit web:a claude.ai Ta", AStop = "Stop web:a claude.ai", AEnd = "SessionEnd web:a claude.ai"

do { let r = Rig(); r.tab(1, [chat("a", true)]); r.wait(5); check(r.log == [A], "begins once")
     r.tab(1, [chat("a", false)]); r.wait(5); check(r.log == [A, AStop], "finishes with an alert") }
do { let r = Rig(); r.tab(1, [chat("a", true)]); r.wait(3); r.core.drop("tab1", now: r.t); r.wait(3)
     check(r.log == [A, AEnd], "closed tab ends quietly") }
do { let r = Rig(); r.tab(1, [chat("a", true)]); r.wait(200); check(r.log == [A, AEnd], "silent tab ends quietly") }
do { let r = Rig(); r.tab(1, [chat("a", true)]); r.wait(3); r.tab(1, [chat("a", false)]); r.wait(1)
     r.tab(1, [chat("a", true)]); r.wait(3); check(r.log == [A], "flicker is ignored") }
do { let r = Rig(); r.tab(1, [chat("a", true)]); r.tab(2, [chat("b", true)]); r.wait(2); r.tab(1, [chat("a", false)]); r.wait(3)
     check(r.log.count == 3 && r.log.last == AStop, "two chats are separate") }
do { let r = Rig(); r.tab(1, [chat("a", true)]); r.tab(2, [chat("z", false), chat("a", true, open: false)]); r.wait(3)
     r.tab(1, [chat("a", false)]); r.wait(5); check(r.log == [A, AStop], "same chat in two tabs is one; stale sidebar does not restart it")
     r.tab(2, [chat("z", false), chat("a", false, open: false)]); r.wait(1)
     r.tab(2, [chat("z", false), chat("a", true, open: false)]); r.wait(3); check(r.log.count == 3, "sidebar can start it again later") }
do { let r = Rig(); r.tab(1, [chat("z", false), chat("a", true, open: false)]); r.wait(3)
     r.tab(1, [chat("z", false), chat("a", false, open: false)]); r.wait(3); check(r.log == [A, AStop], "sidebar-only chat") }
do { let r = Rig(); r.tab(1, [chat("a", true)]); r.wait(3); r.tab(1, [chat("b", false), chat("a", true, open: false)]); r.wait(5)
     check(r.log == [A], "switching to another chat keeps it working") }
do { let r = Rig(); r.app([chat("a", true)]); r.tab(1, [chat("z", false), chat("a", true, open: false)]); r.wait(4)
     check(r.log == ["UserPromptSubmit app:a claude app Ta"], "app and web count once") }
let hook: [String: Any] = ["hook_event_name": "UserPromptSubmit", "session_id": "h", "cwd": "/x"]
do { let r = Rig(); r.app([chat("a", true)]); r.t += 1; r.core.hook(hook, now: r.t); r.wait(6)
     r.core.hook(["hook_event_name": "Stop", "session_id": "h"], now: r.t); r.wait(1); r.app([chat("a", false)]); r.wait(4)
     check(r.log.isEmpty, "Claude Code session in the app is left to its hooks") }
do { let r = Rig(); r.core.hook(hook, now: r.t); r.wait(60); r.app([chat("a", true)]); r.wait(5)
     check(r.log.count == 1, "a chat still counts while Claude Code runs elsewhere") }
do { let r = Rig(); for _ in 0..<70 { r.tab(1, [chat("a", true)]); r.wait(20) }
     check(r.log.filter { $0.hasPrefix("PostToolUse") }.count == 2 && r.log.count == 3, "long run is kept alive") }

// Parsing
func req(_ body: String, origin: String = WebReport.origin, host: String = "127.0.0.1:47615", line: String = "POST /claude HTTP/1.1") -> Data {
    Data("\(line)\r\nHost: \(host)\r\nOrigin: \(origin)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
}
let good = #"{"tab":7,"chats":[{"path":"/chat/abc","title":"Trip \/ plan - Claude","busy":true,"open":true}]}"#
check(WebReport.parse(req(good)) == .state(tab: 7, chats: [ChatState(id: "abc", title: "Trip / plan", busy: true, open: true)]), "parses a report")
check(WebReport.parse(req(good).dropLast(3)) == .more, "waits for the whole body")
check(WebReport.parse(Data("POST /cl".utf8)) == .more, "waits for the headers")
check(WebReport.parse(req(good, origin: "https://claude.ai")) == .refused(403), "refuses a website")
check(WebReport.parse(req(good, origin: "chrome-extension://aaaa")) == .refused(403), "refuses another extension")
check(WebReport.parse(req(good, host: "evil.test:47615")) == .refused(403), "refuses a rebound host")
check(WebReport.parse(req("[]")) == .refused(400) && WebReport.parse(req("{")) == .refused(400), "refuses junk")
check(WebReport.parse(Data(count: 70000)) == .refused(413), "refuses too much")
check(WebReport.parse(req(#"{"tab":7,"gone":true}"#)) == .gone(tab: 7), "parses a closed tab")
check(ClaudeLabels.title("Trip plan - Claude") == "Trip plan" && ClaudeLabels.title("Claude") == "", "page titles")
check(ClaudeLabels.isStop("Stop response") && !ClaudeLabels.isStop("Stop recording") && !ClaudeLabels.isStop("Stop response to landlord"), "stop labels")

func readPage(_ state: String, _ url: String) -> [ChatState]? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    p.arguments = ["--page", state, url]
    try? p.run()
    defer { p.terminate() }
    let r = DesktopReader()
    pump(2); _ = r.read(pid: p.processIdentifier); pump(1.5)
    let c = r.read(pid: p.processIdentifier)
    print("      read:", c.map { $0.map { "\($0.id) '\($0.title)' busy=\($0.busy) open=\($0.open)" } } ?? ["unreadable"])
    return c
}
if AXIsProcessTrusted() {
    let on = readPage("busy", "https://claude.ai/chat/open1") ?? []
    check(on.contains { $0.id == "open1" && $0.busy && $0.open }, "AX finds the stop button")
    check(on.contains { $0.id == "s1" && $0.busy && !$0.open } && !on.contains { $0.id == "s2" && $0.busy }, "AX finds running sidebar chats")
    check(!on.isEmpty && !on.contains { $0.id == "zz" }, "AX skips messages")
    check((readPage("idle", "https://claude.ai/chat/open1") ?? []).contains { $0.id == "open1" && !$0.busy }, "AX sees an idle chat")
    check(readPage("busy", "https://example.com/chat/open1") == [], "AX ignores other sites")
} else { print("skip  AX reader: this process has no Accessibility permission") }

// Listener
var got: [WebReport.Parsed] = []
let web = WebListener { got.append($0) }
web.start(); pump(0.5)
func curl(_ args: [String]) -> String {
    let p = Process(); let out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    p.arguments = ["-s", "-m", "3", "-o", "/dev/null", "-w", "%{http_code}"] + args
    p.standardOutput = out
    try? p.run()
    while p.isRunning { pump(0.05) }
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}
let u = "http://127.0.0.1:47615/claude"
check(curl(["-H", "Origin: " + WebReport.origin, "-d", good, u]) == "204" && got.count == 1, "listener takes our extension")
check(curl(["-H", "Origin: https://claude.ai", "-d", good, u]) == "403" && curl([u]) == "403" && got.count == 1, "listener refuses others")
let ls = Process(); let lp = Pipe()
ls.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
ls.arguments = ["-nP", "-a", "-p", "\(getpid())", "-iTCP", "-sTCP:LISTEN", "-Fn"]; ls.standardOutput = lp
try? ls.run(); ls.waitUntilExit()
let names = String(data: lp.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!.split(separator: "\n").filter { $0.hasPrefix("n") }
check(names == ["n127.0.0.1:47615"], "listens on 127.0.0.1 only \(names)")
if CommandLine.arguments.contains("--claude"), AXIsProcessTrusted(),
   let a = NSRunningApplication.runningApplications(withBundleIdentifier: DesktopReader.bundleID).first {
    let r = DesktopReader()
    for _ in 0..<3 { let t0 = Date(); let c = r.read(pid: a.processIdentifier); print("claude app:", c.map { "\($0.count) chats, busy \($0.filter(\.busy).count), open \($0.filter(\.open).count)" } ?? "unreadable", Int(Date().timeIntervalSince(t0) * 1000), "ms"); pump(1) }
}
print(fails == 0 ? "all passed" : "\(fails) failed")
exit(fails == 0 ? 0 : 1)
