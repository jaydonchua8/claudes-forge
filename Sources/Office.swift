import AppKit
import WebKit

// The office: every running chat is a worker at a desk. They type while Claude works, raise a hand
// when it needs you, and head for the break room when it is done. Click one to jump to that chat.
// When nothing is running, someone walks in with an idea (Ideas.swift). It all lives in the opened island.
// The picture is office/index.html. A copy at ~/.notchforge/office.html is used instead when there
// is one, so the look can change without rebuilding the app.

// MARK: - Who is in (no I/O, so it can be tested)

final class Staff {
    struct Worker {
        var id: String
        var name: String
        var place: String
        var state = "working"      // working, needs, done
        var line = ""
        var since: Date
        var last: Date
        var app = ""
        var boss: String?          // set for a subagent
    }

    private(set) var workers: [Worker] = []
    static let stay = 3 * 3600.0       // how long someone stays on break
    static let lost = 20 * 60.0        // silent for this long: no longer working
    static let helperLost = 90.0

    private func at(_ id: String) -> Int? { workers.firstIndex { $0.id == id } }

    private static func name(_ sid: String, _ cwd: String, _ prompt: String) -> (String, String) {
        if sid == "talk" { return ("You and Claude", "Hold F5") }
        if sid.hasPrefix("idea:") { return ((cwd as NSString).lastPathComponent, "Working on an idea") }
        if sid.hasPrefix("app:") { return (prompt, "Claude app") }
        if sid.hasPrefix("web:") { return (prompt, "claude.ai") }
        let home = cwd.isEmpty || cwd == "/" || cwd == NSHomeDirectory()
        return (home ? "Claude Code" : (cwd as NSString).lastPathComponent, "Claude Code")
    }

    func handle(_ o: [String: Any], line: String, now: Date) {
        let sid = o["session_id"] as? String ?? "?"
        let ev = o["hook_event_name"] as? String ?? ""
        let outside = sid.hasPrefix("app:") || sid.hasPrefix("web:")
        if let agent = o["agent_id"] as? String, !agent.isEmpty, ev == "PreToolUse" || ev == "PostToolUse" {
            helper(sid + "/" + agent, boss: sid, name: o["agent_type"] as? String ?? "helper", line, now)
            return
        }
        switch ev {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse":
            let prompt = ev == "UserPromptSubmit" ? (o["prompt"] as? String ?? "") : ""
            var (name, place) = Staff.name(sid, o["cwd"] as? String ?? "", prompt)
            if outside && (name.isEmpty || name == "claude is replying") { name = "New chat" }
            if let i = at(sid) {
                if workers[i].state != "working" { workers[i].state = "working"; workers[i].since = now }
                workers[i].last = now
                if !line.isEmpty { workers[i].line = line }
                if !(outside && name == "New chat") { workers[i].name = name }
            } else {
                workers.append(Worker(id: sid, name: name, place: place, line: line, since: now, last: now))
            }
            if let a = o["app"] as? String, !a.isEmpty, let i = at(sid) { workers[i].app = a }
        case "Stop":
            finish(sid, line, now)
        case "Notification":
            guard let i = at(sid) else { return }
            let low = (o["message"] as? String ?? "").lowercased()
            let type = o["notification_type"] as? String ?? ""
            if type == "idle_prompt" || low.contains("waiting for your input") { finish(sid, "", now); return }
            guard type == "permission_prompt" || low.contains("permission") || low.contains("approval") else { return }
            if workers[i].state != "needs" { workers[i].since = now }
            workers[i].state = "needs"
            workers[i].last = now
            workers[i].line = o["message"] as? String ?? ""
        case "SessionEnd":
            if sid == "talk" { finish(sid, "", now) } else { workers.removeAll { $0.id == sid || $0.boss == sid } }
        default: break
        }
    }

    private func helper(_ id: String, boss: String, name: String, _ line: String, _ now: Date) {
        if let b = at(boss) { workers[b].last = now }
        if let i = at(id) {
            workers[i].last = now
            if !line.isEmpty { workers[i].line = line }
        } else {
            let of = at(boss).map { workers[$0].name } ?? "Claude Code"
            workers.append(Worker(id: id, name: name, place: "Helping " + of, line: line, since: now, last: now, boss: boss))
        }
    }

    private func finish(_ sid: String, _ line: String, _ now: Date) {
        workers.removeAll { $0.boss == sid }
        guard let i = at(sid) else { return }
        if workers[i].state != "done" { workers[i].since = now }
        workers[i].state = "done"
        workers[i].line = line
        workers[i].last = now
    }

    /// Sends people home. True when anyone moved.
    func sweep(_ now: Date) -> Bool {
        let before = workers.count
        var moved = false
        workers.removeAll {
            let quiet = now.timeIntervalSince($0.last)
            return $0.boss != nil ? quiet > Staff.helperLost : $0.state == "done" && quiet > Staff.stay
        }
        for i in workers.indices where workers[i].state == "working" && now.timeIntervalSince(workers[i].last) > Staff.lost {
            workers[i].state = "done"
            moved = true
        }
        return moved || workers.count != before
    }

    var json: [[String: Any]] {
        workers.map { ["id": $0.id, "name": $0.name, "place": $0.place, "state": $0.state, "line": String($0.line.prefix(200)),
                       "since": $0.since.timeIntervalSince1970, "helper": $0.boss != nil] }
    }

    /// Where a worker's chat lives: the app to bring forward and, when known, the chat itself.
    static func home(_ id: String, app: String) -> (bundle: String, url: URL?) {
        let chat = id.dropFirst(4)
        let plain = chat.range(of: "^[A-Za-z0-9_-]{8,80}$", options: .regularExpression) != nil
        let path = chat.hasPrefix("session_") ? "code/\(chat)" : "chat/\(chat)"
        if id.hasPrefix("app:") { return ("com.anthropic.claudefordesktop", nil) }
        if id.hasPrefix("web:") { return ("com.google.Chrome", plain ? URL(string: "https://claude.ai/\(path)") : nil) }
        return (app, nil)
    }
}

// MARK: - The page

/// Takes the first click even though the app is never the active one.
final class OfficePage: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class Office: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private let staff = Staff()
    let ideas = Ideas()
    private(set) var web: OfficePage?
    var close: () -> Void = {}         // the minus button, or you went somewhere else
    var note: String? { didSet { if note != oldValue { push() } } }
    private var ready = false
    private var first = true
    private var pending = false
    private var knock = Date.distantPast   // nobody walks in before this
    private var timer: Timer?

    override init() {
        super.init()
        ideas.changed = { [weak self] in self?.push() }
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.staff.sweep(Date()) || self.web != nil { self.push() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func handle(_ o: [String: Any], line: String) {
        staff.handle(o, line: line, now: Date())
        push()
    }

    private static var page: URL? {
        let mine = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchforge/office.html")
        return FileManager.default.fileExists(atPath: mine.path) ? mine : Bundle.main.url(forResource: "office", withExtension: "html")
    }

    /// `top` is the height of the strip beside the camera, `gap` the width of the camera itself.
    func open(size: CGSize, top: CGFloat, gap: CGFloat) {
        guard web == nil else { return }
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.userContentController.add(self, name: "forge")
        c.userContentController.addUserScript(WKUserScript(source: """
            document.documentElement.style.setProperty("--top", "\(top)px");
            document.documentElement.style.setProperty("--gap", "\(gap)px");
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let v = OfficePage(frame: NSRect(origin: .zero, size: size), configuration: c)
        v.navigationDelegate = self
        v.setValue(false, forKey: "drawsBackground")   // the island is the background
        v.underPageBackgroundColor = .clear
        v.appearance = NSAppearance(named: .darkAqua)
        web = v
        knock = Date().addingTimeInterval(1.5)
        if let u = Office.page { v.loadFileURL(u, allowingReadAccessTo: u) }
    }

    /// Frees the page's memory.
    func unload() {
        web?.configuration.userContentController.removeAllScriptMessageHandlers()
        web = nil
        ready = false
        first = true
    }

    // Several events often arrive together, so send at most three updates a second.
    private func push() {
        guard ready, !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pending = false
            self?.send()
        }
    }

    private func send() {
        guard ready, let web else { return }
        var d: [String: Any] = ["workers": staff.json, "first": first]
        first = false
        if let note { d["note"] = note }
        // Visitors only come when Claude has nothing to do.
        let busy = staff.workers.contains { $0.state != "done" }
        let wait = knock.timeIntervalSinceNow
        if !busy && wait <= 0 {
            if let p = ideas.next { d["pitch"] = p.json } else { ideas.refill(); d["thinking"] = ideas.thinking }
        } else if !busy {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.05) { [weak self] in self?.push() }
        }
        web.callAsyncJavaScript("office.update(d)", arguments: ["d": d], in: nil, in: .page, completionHandler: nil)
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let o = m.body as? [String: Any] else { return }
        if o["ready"] != nil { ready = true; send() }
        if let id = o["jump"] as? String { jump(id) }
        if let id = o["take"] as? String { ideas.take(id) }
        if let id = o["pass"] as? String { ideas.pass(id); knock = Date().addingTimeInterval(4); push() }
        if let id = o["file"] as? String, let p = ideas.papers[id] { NSWorkspace.shared.open(p.file); close() }
        if let s = o["open"] as? String, let u = URL(string: s), u.scheme == "https" || u.scheme == "http" { NSWorkspace.shared.open(u); close() }
        if o["close"] != nil { close() }
    }

    // The page is a local file and has no business going anywhere else.
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(a.request.url?.isFileURL == true ? .allow : .cancel)
    }

    private func jump(_ id: String) {
        guard let w = staff.workers.first(where: { $0.id == id }) else { return }
        if id.hasPrefix("idea:") {
            let p = ideas.papers[id]
            let d: [String: Any] = ["id": id, "title": p?.title ?? w.name, "text": p?.text ?? "Still on it. " + w.line]
            web?.callAsyncJavaScript("office.paper(d)", arguments: ["d": d], in: nil, in: .page, completionHandler: nil)
            return
        }
        let boss = w.boss.flatMap { b in staff.workers.first { $0.id == b } } ?? w
        let (bundle, chat) = Staff.home(boss.id, app: boss.app)
        guard !bundle.isEmpty,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.bundleURL else { return }
        let c = NSWorkspace.OpenConfiguration()
        c.activates = true
        if let chat { NSWorkspace.shared.open([chat], withApplicationAt: app, configuration: c) } else {
            NSWorkspace.shared.openApplication(at: app, configuration: c)
        }
        close()
    }
}
