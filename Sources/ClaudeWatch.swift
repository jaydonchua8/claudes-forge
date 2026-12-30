import AppKit
import ApplicationServices
import Network

// Notices when Claude is busy outside Claude Code and feeds the bot the same events the hooks do.
//  - Claude desktop app: macOS Accessibility, looking for the "Stop response" button and "Running" chats.
//  - claude.ai in Chrome: the companion extension in chrome/ posts to a listener on 127.0.0.1.
// It only learns that a chat is busy, plus the chat's id and title. Message text is never read.

/// What one place (a tab, or the desktop app) says about one chat.
struct ChatState: Equatable {
    var id: String          // chat uuid, or the page path when there is none
    var title: String
    var busy: Bool
    var open: Bool          // on screen there (its stop button is visible), not just listed in the sidebar
    var code: Bool = false  // a Claude Code style session, which may also fire hooks
}

// MARK: - State

/// Turns reports into begin/finish events. No I/O and no clock of its own, so it can be tested.
final class WatchCore {
    static let startDelay = 0.7        // ignore blips
    static let startDelayApp = 2.5     // gives a Claude Code hook time to claim the same work
    static let endGrace = 1.5          // the button can flicker between steps
    static let keepAlive = 600.0       // Forge drops sessions that are silent for 20 minutes

    private struct Source { var app: Bool; var chats: [String: ChatState]; var expires: Date }
    private struct Run {
        var firstBusy: Date
        var lastBusy: Date
        var lastPing: Date
        var app: Bool
        var title: String
        var sawOpen: Bool
        var sid: String?    // set once the bot has been told
        var hooked = false  // Claude Code's own hooks are already reporting this
    }

    private var sources: [String: Source] = [:]
    private var runs: [String: Run] = [:]
    private var staleSidebar = Set<String>()
    private var hooks: [String: (working: Bool, started: Date, last: Date)] = [:]
    private let emit: ([String: Any]) -> Void

    init(emit: @escaping ([String: Any]) -> Void) { self.emit = emit }

    func report(_ source: String, app: Bool, chats: [ChatState], ttl: TimeInterval, now: Date) {
        var d: [String: ChatState] = [:]
        for c in chats {
            guard var old = d[c.id] else { d[c.id] = c; continue }
            // The same chat open and in the sidebar: the open view wins, unless only the sidebar has news.
            if c.open && !old.open { old = c } else if c.open == old.open { old.busy = old.busy || c.busy }
            d[c.id] = old
        }
        sources[source] = Source(app: app, chats: d, expires: now.addingTimeInterval(ttl))
        tick(now)
    }

    func drop(_ source: String, now: Date) {
        if sources.removeValue(forKey: source) != nil { tick(now) }
    }

    func dropWeb(now: Date) {
        sources = sources.filter { $0.value.app }
        tick(now)
    }

    func hook(_ o: [String: Any], now: Date) {
        guard let sid = o["session_id"] as? String else { return }
        switch o["hook_event_name"] as? String ?? "" {
        case "UserPromptSubmit", "PreToolUse", "PostToolUse":
            let old = hooks[sid]
            hooks[sid] = (true, old?.working == true ? old!.started : now, now)
        case "Stop":
            if let h = hooks[sid] { hooks[sid] = (false, h.started, now) }
        case "SessionEnd":
            hooks[sid] = nil
        default: break
        }
    }

    private func hooked(_ r: Run, code: Bool, inApp: Bool, _ now: Date) -> Bool {
        for h in hooks.values {
            if code && (h.working || now.timeIntervalSince(h.last) < 10) { return true }
            if inApp && abs(h.started.timeIntervalSince(r.firstBusy)) < 4 { return true }
        }
        return false
    }

    func tick(_ now: Date) {
        sources = sources.filter { $0.value.expires > now }
        hooks = hooks.filter { now.timeIntervalSince($0.value.last) < 1200 }

        var ids = Set(runs.keys)
        for s in sources.values { ids.formUnion(s.chats.keys) }
        staleSidebar.formIntersection(ids)

        for id in ids.sorted() {
            let seen = sources.values.compactMap { s in s.chats[id].map { (app: s.app, c: $0) } }
            let open = seen.filter { $0.c.open }
            let openBusy = open.contains { $0.c.busy }
            let sideBusy = seen.contains { !$0.c.open && $0.c.busy }
            if openBusy || !sideBusy { staleSidebar.remove(id) }
            // Once a chat's own page has shown it working, that page decides when it is over.
            let openDecides = !open.isEmpty && (runs[id]?.sawOpen ?? false)
            let busy = openBusy || (sideBusy && !openDecides && !staleSidebar.contains(id))

            if busy {
                let busyOnes = seen.filter { $0.c.busy }
                let best = busyOnes.first { $0.c.open } ?? busyOnes[0]
                let inApp = busyOnes.contains { $0.app }
                var r = runs[id] ?? Run(firstBusy: now, lastBusy: now, lastPing: now,
                                        app: best.app, title: best.c.title, sawOpen: false)
                r.lastBusy = now
                if openBusy { r.sawOpen = true }
                if !best.c.title.isEmpty { r.title = best.c.title }
                if !r.hooked && hooked(r, code: busyOnes.contains { $0.c.code }, inApp: inApp, now) {
                    r.hooked = true
                    if let sid = r.sid { send("SessionEnd", sid, r) }
                    r.sid = nil
                }
                if !r.hooked {
                    if let sid = r.sid {
                        if now.timeIntervalSince(r.lastPing) >= Self.keepAlive {
                            r.lastPing = now
                            send("PostToolUse", sid, r)
                        }
                    } else if now.timeIntervalSince(r.firstBusy) >= (inApp ? Self.startDelayApp : Self.startDelay) {
                        r.app = best.app
                        r.lastPing = now
                        let sid = (r.app ? "app:" : "web:") + id
                        r.sid = sid
                        send("UserPromptSubmit", sid, r)
                    }
                }
                runs[id] = r
            } else if let r = runs[id], now.timeIntervalSince(r.lastBusy) >= Self.endGrace {
                runs[id] = nil
                if sideBusy { staleSidebar.insert(id) }
                // Still visible and no longer busy: finished. Not visible any more: end without an alert.
                if let sid = r.sid { send(seen.isEmpty ? "SessionEnd" : "Stop", sid, r) }
            }
        }
    }

    private func send(_ ev: String, _ sid: String, _ r: Run) {
        var o: [String: Any] = ["hook_event_name": ev, "session_id": sid, "cwd": r.app ? "claude app" : "claude.ai"]
        if ev == "UserPromptSubmit" { o["prompt"] = r.title.isEmpty ? "claude is replying" : r.title }
        emit(o)
    }
}

// MARK: - Labels shared by both readers

enum ClaudeLabels {
    static func isStop(_ s: String) -> Bool {
        s.range(of: "^\\s*(stop|interrupt)( (response|generating|claude|responding))?\\s*$",
                options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isRunning(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("running") == .orderedSame
    }

    /// "Trip plan - Claude" -> "Trip plan"
    static func title(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "\\s*[-|–—\\\\]\\s*Claude\\s*$", with: "", options: .regularExpression)
        return (t == "Claude" || t == "New chat" || t == "New session") ? "" : String(t.prefix(120))
    }

    /// "/chat/<uuid>" -> its id. Other pages are known by their path.
    static func chat(path: String) -> (id: String, code: Bool) {
        let p = path.split(separator: "/").map(String.init)
        if p.count >= 2, p[0] == "chat" { return (p[1], false) }
        let chatPages: Set<String> = ["", "new", "chat", "chats", "project", "projects", "cowork", "recents"]
        let code = !chatPages.contains(p.first ?? "")
        if code, p.count >= 2 { return (p[p.count - 1], true) }
        return ("/" + p.joined(separator: "/"), code)
    }
}

// MARK: - Claude desktop app

/// Reads control labels from the Claude app's windows. Call it from one background queue only.
final class DesktopReader {
    static let bundleID = "com.anthropic.claudefordesktop"
    private var pid: pid_t = 0
    private var windows: [AXUIElement] = []   // kept, because AXWindows leaves out other Spaces
    private var chats: [ChatState] = []
    private var visited = 0
    private var failed = false

    /// nil means "could not tell this time".
    func read(pid p: pid_t) -> [ChatState]? {
        let app = AXUIElementCreateApplication(p)
        if p != pid {
            pid = p
            windows = []
            // Electron only builds its accessibility tree when asked. This lasts until the app quits.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        AXUIElementSetMessagingTimeout(app, 0.5)
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        guard err == .success || err == .noValue else { return nil }
        for w in v as? [AXUIElement] ?? [] where !windows.contains(where: { CFEqual($0, w) }) { windows.append(w) }
        chats = []
        visited = 0
        failed = false
        windows = windows.filter { w in
            var r: CFTypeRef?
            let e = AXUIElementCopyAttributeValue(w, kAXRoleAttribute as CFString, &r)
            if e == .cannotComplete { failed = true; return true }
            return e == .success
        }
        for w in windows { walk(w, 0, nil) }
        return failed ? nil : chats
    }

    private func str(_ e: AXUIElement, _ a: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, a as CFString, &v)
        return v as? String ?? ""
    }

    private func url(_ e: AXUIElement) -> URL? {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXURLAttribute as CFString, &v)
        return v as? URL ?? (v as? String).flatMap(URL.init(string:))
    }

    private func shape(_ e: AXUIElement) -> (role: String, sub: String, kids: [AXUIElement]) {
        var v: CFArray?
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute] as CFArray
        let err = AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(rawValue: 0), &v)
        if err == .cannotComplete { failed = true }
        guard err == .success, let a = v as? [AnyObject], a.count == 3 else { return ("", "", []) }
        return (a[0] as? String ?? "", a[1] as? String ?? "", a[2] as? [AXUIElement] ?? [])
    }

    /// `page` is the index in `chats` of the claude.ai page being walked.
    private func walk(_ e: AXUIElement, _ depth: Int, _ page: Int?) {
        visited += 1
        guard visited < 15000, depth < 100, !failed else { return }
        let s = shape(e)
        var page = page
        switch s.role {
        case "AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXImage", "AXMenuBar":
            return                                          // text is never read
        case "AXWebArea":
            guard let u = url(e) else { break }
            // The app can show other websites in a side pane. Those are none of our business.
            if u.scheme?.hasPrefix("http") == true {
                guard u.host == "claude.ai" else { return }
                let c = ClaudeLabels.chat(path: u.path)
                let name = [kAXTitleAttribute, kAXDescriptionAttribute].map { str(e, $0) }.first { !$0.isEmpty } ?? ""
                chats.append(ChatState(id: c.id, title: ClaudeLabels.title(name),
                                       busy: false, open: true, code: c.code))
                page = chats.count - 1
            }
        case "AXButton":
            if let p = page, ClaudeLabels.isStop(str(e, kAXDescriptionAttribute)) || ClaudeLabels.isStop(str(e, kAXTitleAttribute)) {
                chats[p].busy = true
            }
            return
        case "AXLink":
            if page != nil { link(e, s.kids) }
            return
        default:
            if s.sub == "AXDocumentArticle" { return }      // a message
        }
        for k in s.kids { walk(k, depth + 1, page) }
    }

    /// A chat in the sidebar. A running one contains an image labelled "Running".
    private func link(_ e: AXUIElement, _ kids: [AXUIElement]) {
        guard let u = url(e), u.host == "claude.ai", u.path.hasPrefix("/chat/") || u.path.hasPrefix("/code/") else { return }
        func running(_ k: AXUIElement, _ d: Int) -> Bool {
            let s = shape(k)
            if s.role == "AXImage" {
                return ClaudeLabels.isRunning(str(k, kAXDescriptionAttribute)) || ClaudeLabels.isRunning(str(k, kAXTitleAttribute))
            }
            return d < 5 && s.kids.contains { running($0, d + 1) }
        }
        let busy = kids.contains { running($0, 0) }
        var name = ""
        if busy {
            name = str(e, kAXTitleAttribute)
            if name.isEmpty { name = str(e, kAXDescriptionAttribute) }
            name = name.replacingOccurrences(of: "\\s+Running\\s*$", with: "", options: .regularExpression)
        }
        let c = ClaudeLabels.chat(path: u.path)
        chats.append(ChatState(id: c.id, title: String(name.prefix(120)), busy: busy, open: false, code: c.code))
    }
}

// MARK: - Chrome extension listener

/// One request, one answer, on 127.0.0.1 only. Anything not sent by our extension is refused.
enum WebReport {
    static let port: UInt16 = 47615
    static let origin = "chrome-extension://bjlfkanbafibanihdiamjndfehjhcfdm"
    static let maxBytes = 65536

    enum Parsed: Equatable {
        case more
        case refused(Int)
        case gone(tab: Int)
        case state(tab: Int, chats: [ChatState])
    }

    static func parse(_ d: Data) -> Parsed {
        if d.count > maxBytes { return .refused(413) }
        guard let split = d.range(of: Data("\r\n\r\n".utf8)) else { return .more }
        guard let head = String(data: d.subdata(in: d.startIndex..<split.lowerBound), encoding: .utf8) else { return .refused(400) }
        let lines = head.components(separatedBy: "\r\n")
        var h: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let c = l.firstIndex(of: ":") else { return .refused(400) }
            let k = l[..<c].lowercased()
            if h[k] != nil { return .refused(400) }
            h[k] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        guard h["origin"] == origin, h["host"] == "127.0.0.1:\(port)" else { return .refused(403) }
        guard lines[0] == "POST /claude HTTP/1.1" else { return .refused(404) }
        guard let n = h["content-length"].flatMap(Int.init), n >= 0, n <= maxBytes else { return .refused(411) }
        let body = d.subdata(in: split.upperBound..<d.endIndex)
        if body.count < n { return .more }
        guard let o = (try? JSONSerialization.jsonObject(with: body.prefix(n))) as? [String: Any],
              let tab = o["tab"] as? Int else { return .refused(400) }
        if o["gone"] as? Bool == true { return .gone(tab: tab) }
        guard let list = o["chats"] as? [[String: Any]] else { return .refused(400) }
        return .state(tab: tab, chats: list.prefix(50).compactMap { c in
            guard let path = c["path"] as? String, path.hasPrefix("/"), path.count < 200 else { return nil }
            let k = ClaudeLabels.chat(path: path)
            return ChatState(id: k.id, title: ClaudeLabels.title(c["title"] as? String ?? ""),
                             busy: c["busy"] as? Bool ?? false, open: c["open"] as? Bool ?? false, code: k.code)
        })
    }
}

final class WebListener {
    private var listener: NWListener?
    private var live = 0
    private let onReport: (WebReport.Parsed) -> Void

    /// `onReport` runs on the main queue, as does everything here.
    init(onReport: @escaping (WebReport.Parsed) -> Void) { self.onReport = onReport }

    func start() {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: WebReport.port)!)
        guard let l = try? NWListener(using: p) else { return retry() }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] s in
            if case .failed = s { l.cancel(); self?.retry() }
        }
        listener = l
        l.start(queue: .main)
    }

    private func retry() {
        listener = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.start() }
    }

    private func accept(_ c: NWConnection) {
        guard live < 16 else { return c.cancel() }
        live += 1
        var over = false
        c.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed: c.cancel()
            case .cancelled:
                if !over { over = true; self?.live -= 1 }
                c.stateUpdateHandler = nil
            default: break
            }
        }
        c.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { c.cancel() }
        receive(c, Data())
    }

    private func receive(_ c: NWConnection, _ had: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] d, _, done, err in
            guard let self else { return c.cancel() }
            let buf = had + (d ?? Data())
            let r = WebReport.parse(buf)
            var status = "204 No Content"
            switch r {
            case .more:
                if done || err != nil { c.cancel() } else { self.receive(c, buf) }
                return
            case .refused(let code): status = "\(code) Refused"
            default: self.onReport(r)
            }
            let head = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
}

// MARK: - Glue

final class ClaudeWatch {
    static let shared = ClaudeWatch()
    private var core: WatchCore?
    private var web: WebListener?
    private var timer: Timer?
    private let reader = DesktopReader()
    private let queue = DispatchQueue(label: "dev.jaydon.notchforge.watch", qos: .utility)
    private var reading = false
    private var nextRead = Date.distantPast
    private static let webTTL = 150.0   // Chrome slows timers in hidden tabs to one a minute

    /// Call once on the main thread. `handle` gets hook-shaped events on the main thread.
    func start(_ handle: @escaping ([String: Any]) -> Void) {
        guard core == nil else { return }
        let core = WatchCore(emit: handle)
        self.core = core
        web = WebListener { r in
            switch r {
            case .gone(let tab): core.drop("tab\(tab)", now: Date())
            case .state(let tab, let chats): core.report("tab\(tab)", app: false, chats: chats, ttl: Self.webTTL, now: Date())
            default: break
            }
        }
        web?.start()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { n in
            let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if a?.bundleIdentifier == "com.google.Chrome" { core.dropWeb(now: Date()) }
        }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Pass every real Claude Code hook event here, so the same work is not counted twice.
    func sawHook(_ o: [String: Any]) { core?.hook(o, now: Date()) }

    private func tick() {
        let now = Date()
        core?.tick(now)
        guard !reading, now >= nextRead else { return }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: DesktopReader.bundleID).first else {
            core?.drop("app", now: now)
            return
        }
        guard AXIsProcessTrusted() else {
            core?.drop("app", now: now)
            nextRead = now.addingTimeInterval(5)
            askOnce()
            return
        }
        reading = true
        let pid = app.processIdentifier
        queue.async { [weak self] in
            guard let self else { return }
            let t0 = Date()
            let chats = self.reader.read(pid: pid)
            let took = Date().timeIntervalSince(t0)
            DispatchQueue.main.async {
                let now = Date()
                self.reading = false
                // A big window takes longer to read, so read it less often: at most 5% of the time.
                self.nextRead = now.addingTimeInterval(min(10, max(0.8, took * 20)))
                if let chats { self.core?.report("app", app: true, chats: chats, ttl: 20, now: now) }
            }
        }
    }

    /// Shows the system Accessibility prompt once per build. macOS forgets the permission when an
    /// app that is not signed with a developer certificate is rebuilt.
    private func askOnce() {
        let exe = Bundle.main.executablePath ?? ""
        let built = (try? FileManager.default.attributesOfItem(atPath: exe))?[.modificationDate] as? Date
        let stamp = built?.timeIntervalSince1970 ?? 1
        guard UserDefaults.standard.double(forKey: "axAskedForBuild") != stamp else { return }
        UserDefaults.standard.set(stamp, forKey: "axAskedForBuild")
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
}
