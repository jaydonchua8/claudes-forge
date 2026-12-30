import AppKit
import Combine
import SwiftUI

// NotchForge: a little smith bot that lives in the MacBook notch.
// It tails ~/.notchforge/events.jsonl, which Claude Code hooks append to.

let forgeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchforge")
let eventsURL = forgeDir.appendingPathComponent("events.jsonl")

// MARK: - Helpers

func oneLine(_ s: String, max: Int = 90) -> String {
    let parts = s.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\t" || $0 == " " })
    return String(parts.joined(separator: " ").prefix(max))
}

func baseName(_ path: String) -> String {
    let n = (path as NSString).lastPathComponent
    return n.isEmpty ? "claude" : n
}

func clock(_ t: TimeInterval) -> String {
    let s = Swift.max(0, Int(t))
    return String(format: "%d:%02d", s / 60, s % 60)
}

func spoken(_ t: TimeInterval) -> String {
    let s = Swift.max(0, Int(t))
    return s >= 60 ? "\(s / 60)m \(s % 60)s" : "\(s)s"
}

// MARK: - Model

enum Mode: Equatable { case idle, working, done, needsInput }

struct Session {
    var cwd: String
    var working: Bool
    var lastEvent: Date
    var started: Date
    var title = ""          // chats outside Claude Code: what the chat is called
    var app = ""            // bundle id of the app it runs in
}

final class Forge: ObservableObject {
    @Published var mode: Mode = .idle {
        didSet { retarget() }
    }
    @Published var walking = false
    @Published var expanded = false   // opened by an event, for a while
    @Published var hovering = false   // opened by the pointer
    @Published var studio = false     // opened by a click: the whole office
    @Published var studioSize = CGSize(width: 900, height: 536)   // height includes the camera strip
    var frozen: Date?                 // snapshots only: draw this instant

    // Walking between the bed and the anvil (x position in scene cells).
    static let bedX = 37.0
    static let anvilX = 60.0
    static let walkSpeed = 9.0
    var posFrom = Forge.bedX
    var posTo = Forge.bedX
    var walkStart = Date.distantPast
    private var walkGen = 0

    static func spot(_ m: Mode) -> Double {
        (m == .working || m == .needsInput) ? anvilX : bedX
    }

    func pos(_ d: Date) -> Double {
        let dist = posTo - posFrom
        let dur = abs(dist) / Forge.walkSpeed
        guard dur > 0 else { return posTo }
        let k = Swift.min(1, Swift.max(0, d.timeIntervalSince(walkStart) / dur))
        return posFrom + dist * k
    }

    private func retarget() {
        let to = Forge.spot(mode)
        guard to != posTo else { return }
        let now = Date()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            posFrom = to
            posTo = to
            walkGen += 1
            walking = false
            return
        }
        posFrom = pos(now)
        posTo = to
        walkStart = now
        walking = true
        walkGen += 1
        let g = walkGen
        let dur = abs(posTo - posFrom) / Forge.walkSpeed
        DispatchQueue.main.asyncAfter(deadline: .now() + dur + 0.05) { [weak self] in
            if self?.walkGen == g { self?.walking = false }
        }
    }
    @Published var line = ""
    @Published var lineID = 0
    @Published var lastHit = Date.distantPast
    @Published var workStart = Date()
    @Published var notchW: CGFloat = 185
    @Published var notchH: CGFloat = 32
    @Published var muted = UserDefaults.standard.bool(forKey: "muted") {
        didSet {
            UserDefaults.standard.set(muted, forKey: "muted")
            if muted { voice.hush() }
        }
    }

    let voice = Voice()
    let office = Office()
    @Published var note: String?       // shown instead of the caption while you hold F5
    private var sessions: [String: Session] = [:]
    private var queue: [String] = []
    private var strikeTimer: Timer?
    private var staleTimer: Timer?
    private var collapse: DispatchWorkItem?

    init() {
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.sweep() }
        RunLoop.main.add(t, forMode: .common)
        staleTimer = t
        office.close = { [weak self] in self?.closeStudio() }
        office.ideas.emit = { [weak self] o in self?.handle(o) }
    }

    // MARK: the office

    func openStudio() {
        guard !studio else { return }
        close()
        hovering = false
        office.open(size: studioSize, top: notchH, gap: notchW)
        studio = true
    }

    func closeStudio() {
        guard studio else { return }
        close()
        hovering = false
        studio = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            if self?.studio == false { self?.office.unload() }
        }
    }

    private var anyWorking: Bool { sessions.values.contains { $0.working } }

    // MARK: events

    func handle(_ o: [String: Any]) {
        let ev = o["hook_event_name"] as? String ?? ""
        let sid = o["session_id"] as? String ?? "?"
        let cwd = o["cwd"] as? String ?? ""
        var news = ""
        switch ev {
        case "UserPromptSubmit": if !outside(sid) { news = oneLine(o["prompt"] as? String ?? "") }
        case "PreToolUse": news = oneLine(snippets(o["tool_name"] as? String ?? "", o["tool_input"] as? [String: Any] ?? [:]).first ?? "")
        case "Stop": news = Speech.gist(o["last_assistant_message"] as? String ?? "")
        default: break
        }
        office.handle(o, line: news)
        let mine = cwd == Brain.dir.path   // your own F5 conversation: Talk says the answer itself
        switch ev {
        case "UserPromptSubmit":
            begin(sid, cwd)
            if !mine { voice.hush(sid) }   // you have moved on
            if let p = o["prompt"] as? String, !p.isEmpty {
                push("› " + p)
                if outside(sid) { sessions[sid]?.title = p == "claude is replying" ? "" : p }
            }
        case "PreToolUse":
            begin(sid, cwd)
            let tool = o["tool_name"] as? String ?? ""
            let ti = o["tool_input"] as? [String: Any] ?? [:]
            snippets(tool, ti).forEach(push)
        case "PostToolUse":
            begin(sid, cwd)
        case "Stop" where mine:
            quiet(sid)
        case "Stop":
            finish(sid, cwd, o["last_assistant_message"] as? String ?? "")
        case "Notification":
            let type = o["notification_type"] as? String ?? ""
            let msg = (o["message"] as? String ?? "")
            let low = msg.lowercased()
            if type == "idle_prompt" || low.contains("waiting for your input") {
                quiet(sid)
            } else if type == "permission_prompt" || low.contains("permission") || low.contains("approval") {
                needs(sid, cwd, msg)
            }
        case "SessionEnd":
            quiet(sid)
            sessions[sid] = nil
        default:
            break
        }
        if let a = o["app"] as? String, !a.isEmpty { sessions[sid]?.app = a }
    }

    /// The Claude app and claude.ai, as reported by ClaudeWatch.
    private func outside(_ sid: String) -> Bool { sid.hasPrefix("app:") || sid.hasPrefix("web:") }

    /// How to say who is talking.
    private func who(_ sid: String, _ cwd: String) -> String {
        if outside(sid) {
            let t = sessions[sid]?.title ?? ""
            return t.isEmpty ? "Your Claude chat" : "Your chat, \(oneLine(t, max: 60)),"
        }
        let path = cwd.isEmpty ? (sessions[sid]?.cwd ?? "") : cwd
        if path.isEmpty || path == "/" || path == NSHomeDirectory() { return "Claude Code" }
        return Speech.name(baseName(path))
    }

    private func begin(_ sid: String, _ cwd: String) {
        let now = Date()
        var s = sessions[sid] ?? Session(cwd: cwd, working: false, lastEvent: now, started: now)
        if !s.working { s.started = now }
        s.working = true
        s.lastEvent = now
        if !cwd.isEmpty { s.cwd = cwd }
        sessions[sid] = s
        if mode != .working {
            if mode == .needsInput {
                close()
            } else {
                workStart = now
                queue.removeAll()
                line = ""
                lineID += 1
                open(for: 6)
            }
            mode = .working
        }
        startStrikes()
    }

    private func finish(_ sid: String, _ cwd: String, _ message: String) {
        guard let s = sessions[sid], s.working else { return }
        sessions[sid]?.working = false
        let name = baseName(cwd.isEmpty ? s.cwd : cwd)
        let took = spoken(Date().timeIntervalSince(s.started))
        play("Glass")
        if !muted { voice.say(Speech.done(who(sid, cwd), message: message), sid: sid) }
        if anyWorking {
            push("✓ \(name) finished")
            return
        }
        stopStrikes()
        mode = .done
        line = "Done · \(name) · \(took)"
        lineID += 1
        open(for: 10)
    }

    // Opens the cave, then folds it back into the notch.
    private func open(for seconds: TimeInterval) {
        collapse?.cancel()
        expanded = true
        let w = DispatchWorkItem { [weak self] in self?.expanded = false }
        collapse = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func show(note n: String?) {
        guard n != note else { return }
        note = n
        office.note = n
        if n != nil { open(for: 60) } else if mode != .needsInput { close() }
    }

    private func close() {
        collapse?.cancel()
        expanded = false
    }

    private func needs(_ sid: String, _ cwd: String, _ message: String) {
        let name = baseName(cwd.isEmpty ? (sessions[sid]?.cwd ?? "") : cwd)
        stopStrikes()
        mode = .needsInput
        line = "Needs you · \(name)"
        lineID += 1
        open(for: 15)
        play("Ping")
        if !muted { voice.say(Speech.needs(who(sid, cwd), message: message), sid: sid) }
    }

    private func quiet(_ sid: String) {
        sessions[sid]?.working = false
        if mode == .working && !anyWorking {
            stopStrikes()
            mode = .idle
            close()
        }
    }

    private func sweep() {
        let cutoff = Date().addingTimeInterval(-20 * 60)
        for (k, s) in sessions where s.working && s.lastEvent < cutoff { quiet(k) }
    }

    func tap() {
        guard !studio else { return }
        voice.hush()
        if mode == .done || mode == .needsInput {
            mode = anyWorking ? .working : .idle
            if mode == .working { startStrikes() }
        }
        openStudio()
    }

    // Snapshots only: jump straight to a state, no timers or sounds.
    func pose(_ m: Mode, open: Bool, at now: Date, hit: TimeInterval = 9, walked: TimeInterval? = nil, line text: String = "") {
        mode = m
        posTo = Forge.spot(m)
        posFrom = walked == nil ? posTo : (posTo == Forge.bedX ? Forge.anvilX : Forge.bedX)
        walkStart = now.addingTimeInterval(-(walked ?? 0))
        lastHit = now.addingTimeInterval(-hit)
        workStart = now.addingTimeInterval(-134)
        line = text
        expanded = open
    }

    func reset() {
        close()
        voice.hush()
        sessions.removeAll()
        queue.removeAll()
        stopStrikes()
        mode = .idle
    }

    // MARK: anvil

    private func push(_ s: String) {
        let c = oneLine(s)
        guard !c.isEmpty else { return }
        queue.append(c)
        if queue.count > 10 { queue.removeFirst(queue.count - 10) }
    }

    private func startStrikes() {
        guard strikeTimer == nil else { return }
        let t = Timer(timeInterval: 0.85, repeats: true) { [weak self] _ in self?.strike() }
        RunLoop.main.add(t, forMode: .common)
        strikeTimer = t
        strike()
    }

    private func stopStrikes() {
        strikeTimer?.invalidate()
        strikeTimer = nil
    }

    private func strike() {
        lastHit = Date()
        if !queue.isEmpty {
            line = queue.removeFirst()
            lineID += 1
        }
    }

    func snippets(_ tool: String, _ ti: [String: Any]) -> [String] {
        let path = (ti["file_path"] ?? ti["path"] ?? ti["notebook_path"]) as? String
        let file = path.map(baseName) ?? "file"
        switch tool {
        case "Bash":
            return ["$ " + (ti["command"] as? String ?? "")]
        case "Edit", "Write", "MultiEdit", "NotebookEdit":
            var body = (ti["new_string"] ?? ti["content"] ?? ti["new_source"]) as? String ?? ""
            if body.isEmpty, let edits = ti["edits"] as? [[String: Any]] {
                body = edits.compactMap { $0["new_string"] as? String }.joined(separator: "\n")
            }
            let lines = body.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.count > 3 }
                .prefix(3)
            return ["✎ " + file] + lines
        case "Read":
            return ["read " + file]
        case "Grep", "Glob":
            return ["find " + (ti["pattern"] as? String ?? "")]
        case "WebSearch":
            return ["search " + (ti["query"] as? String ?? "")]
        case "WebFetch":
            let u = ti["url"] as? String ?? ""
            return ["fetch " + (URL(string: u)?.host ?? u)]
        case "Task", "Agent":
            return ["agent: " + (ti["description"] as? String ?? "subtask")]
        case "TodoWrite":
            let todos = ti["todos"] as? [[String: Any]] ?? []
            let cur = todos.first { ($0["status"] as? String) == "in_progress" }
            let text = (cur?["activeForm"] ?? cur?["content"]) as? String
            return [text.map { "☐ " + $0 } ?? "updating todos"]
        default:
            if tool.hasPrefix("mcp__") {
                let p = tool.dropFirst(5).components(separatedBy: "__")
                return [p.joined(separator: " · ")]
            }
            return [tool]
        }
    }

    private func play(_ name: String) {
        guard !muted else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    // MARK: demo

    func demo() {
        reset()
        let sid = "demo"
        let cwd = "/demo/notch-forge"
        let steps: [(Double, [String: Any])] = [
            (0.0, ["hook_event_name": "UserPromptSubmit", "prompt": "add a dark mode toggle to settings"]),
            (1.2, ["hook_event_name": "PreToolUse", "tool_name": "Grep", "tool_input": ["pattern": "ThemeProvider"]]),
            (2.4, ["hook_event_name": "PreToolUse", "tool_name": "Read", "tool_input": ["file_path": "/x/Settings.tsx"]]),
            (3.6, ["hook_event_name": "PreToolUse", "tool_name": "Edit", "tool_input": [
                "file_path": "/x/Settings.tsx",
                "new_string": "const [dark, setDark] = useState(false)\n<Toggle checked={dark} onChange={setDark} />\ndocument.body.classList.toggle('dark', dark)",
            ]]),
            (7.5, ["hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": ["command": "npm test -- settings"]]),
            (9.5, ["hook_event_name": "Stop",
                   "last_assistant_message": "Added a **dark mode** toggle to settings, and all the tests pass. Want me to push it?"]),
        ]
        for (delay, ev) in steps {
            var e = ev
            e["session_id"] = sid
            e["cwd"] = cwd
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.handle(e) }
        }
    }
}

// MARK: - Event file tail

final class Tail {
    private let url: URL
    private let onObject: ([String: Any]) -> Void
    private var fh: FileHandle?
    private var inode: Int = -1
    private var buf = Data()
    private var timer: Timer?

    init(url: URL, onObject: @escaping ([String: Any]) -> Void) {
        self.url = url
        self.onObject = onObject
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = attrs()?.size, size > 2_000_000 { try? Data().write(to: url) }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        open(atEnd: true)
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func attrs() -> (size: UInt64, inode: Int)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (a[.size] as? NSNumber)?.uint64Value ?? 0
        let ino = (a[.systemFileNumber] as? NSNumber)?.intValue ?? -1
        return (size, ino)
    }

    private func open(atEnd: Bool) {
        try? fh?.close()
        fh = try? FileHandle(forReadingFrom: url)
        inode = attrs()?.inode ?? -1
        buf.removeAll()
        if atEnd { _ = try? fh?.seekToEnd() }
    }

    private func poll() {
        guard let a = attrs() else { fh = nil; return }
        if fh == nil || a.inode != inode { open(atEnd: false) }
        guard let fh else { return }
        let pos = (try? fh.offset()) ?? 0
        if a.size < pos { try? fh.seek(toOffset: 0) } else if a.size == pos { return }
        guard let d = try? fh.readToEnd(), !d.isEmpty else { return }
        buf.append(d)
        while let nl = buf.firstIndex(of: 0x0A) {
            let lineData = buf.subdata(in: buf.startIndex..<nl)
            buf.removeSubrange(buf.startIndex...nl)
            if let o = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] {
                onObject(o)
            }
        }
    }
}

// MARK: - Views

let clay = Color(red: 0.85, green: 0.47, blue: 0.34)
let clayDark = Color(red: 0.62, green: 0.32, blue: 0.22)
let steel = Color(red: 0.66, green: 0.69, blue: 0.74)
let steelDark = Color(red: 0.40, green: 0.42, blue: 0.48)
let hot = Color(red: 1.0, green: 0.72, blue: 0.22)
let wood = Color(red: 0.60, green: 0.44, blue: 0.28)
let okGreen = Color(red: 0.30, green: 0.85, blue: 0.48)
let amber = Color(red: 1.0, green: 0.70, blue: 0.20)

// Cave palette
let caveBack = Color(red: 0.10, green: 0.08, blue: 0.14)
let rockLight = Color(red: 0.15, green: 0.12, blue: 0.20)
let stalCol = Color(red: 0.20, green: 0.16, blue: 0.26)
let floorTop = Color(red: 0.25, green: 0.20, blue: 0.31)
let floorDark = Color(red: 0.15, green: 0.12, blue: 0.19)
let pebble = Color(red: 0.30, green: 0.24, blue: 0.36)
let crystalA = Color(red: 0.45, green: 0.85, blue: 1.0)
let crystalB = Color(red: 0.78, green: 0.56, blue: 1.0)
let moonCol = Color(red: 1.0, green: 0.88, blue: 0.52)
let bedFrame = Color(red: 0.22, green: 0.27, blue: 0.58)
let bedFrameHi = Color(red: 0.33, green: 0.39, blue: 0.74)
let sheetCol = Color(red: 0.88, green: 0.87, blue: 0.95)
let pillowCol = Color(red: 0.98, green: 0.97, blue: 1.0)
let blanket = Color(red: 0.25, green: 0.33, blue: 0.80)
let blanketHi = Color(red: 0.36, green: 0.46, blue: 0.92)
let starCol = Color(red: 1.0, green: 0.90, blue: 0.55)
let visor = Color(red: 0.13, green: 0.10, blue: 0.10)


func hash(_ a: Int, _ b: Int) -> Int {
    var h = UInt64(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663)
    h ^= h >> 13; h = h &* 0x5bd1e995; h ^= h >> 15
    return Int(h % 1_000_003)
}

// MARK: - Island geometry

// Everything is measured from the camera: how far the black reaches past the
// notch on each side, and how far down it goes.
struct IslandLayout: Equatable {
    var left: CGFloat
    var right: CGFloat
    var height: CGFloat
    var flare: CGFloat   // concave corners where it meets the top of the screen
    var radius: CGFloat  // rounded bottom corners
}

struct IslandShape: Shape {
    var notchW: CGFloat
    var l: IslandLayout

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>> {
        get { .init(.init(l.left, l.right), .init(l.height, .init(l.flare, l.radius))) }
        set {
            l.left = newValue.first.first
            l.right = newValue.first.second
            l.height = newValue.second.first
            l.flare = newValue.second.second.first
            l.radius = newValue.second.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let x0 = rect.midX - notchW / 2 - l.left
        let x1 = rect.midX + notchW / 2 + l.right
        let y0 = rect.minY, y1 = rect.minY + l.height
        let f = l.flare, r = l.radius
        let k: CGFloat = 0.6   // a touch softer than a circle
        var p = Path()
        p.move(to: CGPoint(x: x0 - f, y: y0))
        p.addCurve(to: CGPoint(x: x0, y: y0 + f),
                   control1: CGPoint(x: x0 - f * (1 - k), y: y0), control2: CGPoint(x: x0, y: y0 + f * (1 - k)))
        p.addLine(to: CGPoint(x: x0, y: y1 - r))
        p.addCurve(to: CGPoint(x: x0 + r, y: y1),
                   control1: CGPoint(x: x0, y: y1 - r * (1 - k)), control2: CGPoint(x: x0 + r * (1 - k), y: y1))
        p.addLine(to: CGPoint(x: x1 - r, y: y1))
        p.addCurve(to: CGPoint(x: x1, y: y1 - r),
                   control1: CGPoint(x: x1 - r * (1 - k), y: y1), control2: CGPoint(x: x1, y: y1 - r * (1 - k)))
        p.addLine(to: CGPoint(x: x1, y: y0 + f))
        p.addCurve(to: CGPoint(x: x1 + f, y: y0),
                   control1: CGPoint(x: x1, y: y0 + f * (1 - k)), control2: CGPoint(x: x1 + f * (1 - k), y: y0))
        p.closeSubpath()
        return p
    }
}

extension Forge {
    static let sceneH: CGFloat = 66
    static let textH: CGFloat = 30

    var open: Bool { expanded || hovering || studio }
    var openW: CGFloat { max(notchW + 120, 304) }

    var layout: IslandLayout {
        if studio {
            let side = (studioSize.width - notchW) / 2
            return IslandLayout(left: side, right: side, height: studioSize.height, flare: 12, radius: 30)
        }
        if open {
            let side = (openW - notchW) / 2
            return IslandLayout(left: side, right: side, height: notchH + Forge.sceneH + Forge.textH, flare: 10, radius: 22)
        }
        let ears: (CGFloat, CGFloat)
        switch mode {
        case .idle: ears = (28, 0)
        case .working: ears = (42, 46)
        case .needsInput: ears = (42, 30)
        case .done: ears = (28, 28)
        }
        return IslandLayout(left: ears.0, right: ears.1, height: notchH, flare: 6, radius: 10)
    }
}

// MARK: - Bot

typealias Px = (_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ col: Color) -> Void

func eyeColor(_ m: Mode) -> Color {
    m == .done ? okGreen : (m == .needsInput ? amber : Color(red: 1, green: 0.95, blue: 0.82))
}

// The bot, 13 pixels tall with its feet on row 12. `still` holds one calm pose.
func paintBot(_ s: Px, mode: Mode, sinceHit t: TimeInterval, secs: Double, moving: Bool, still: Bool) {
    let eye = eyeColor(mode)
    let tip: Color = mode == .working ? hot : eye
    let tipOn = mode == .working || still || Int(secs * 2.5) % 2 == 0

    if moving {
        let ph = Int(secs * 8) % 2
        let bob = ph
        s(5, 1 + bob, 1, 1, tipOn ? tip : steelDark)
        s(5, 2 + bob, 1, 1, steelDark)
        s(3, 3 + bob, 6, 4, clay)
        s(5, 4 + bob, 4, 2, visor)
        s(6, 4 + bob, 1, 2, eye)
        s(8, 4 + bob, 1, 2, eye)
        s(4, 7 + bob, 4, 4 - bob, clayDark)
        s(5, 8 + bob, 2, 1, clay)
        s(ph == 0 ? 8 : 3, 8 + bob, 1, 2, clay)
        if ph == 0 {
            s(4, 11, 1, 2, steelDark); s(7, 11, 1, 2, steelDark)
        } else {
            s(5, 11, 1, 2, steelDark); s(6, 11, 1, 2, steelDark)
        }
        return
    }

    // at the anvil: 0 = hammer down, 1 = mid, 2 = up
    let fr: Int = mode == .working && !still ? (t < 0.14 ? 0 : (t < 0.28 ? 1 : (t < 0.68 ? 2 : 1))) : 0
    let bob = (mode == .working && fr == 0 && !still) ? 1 : 0
    let blink = mode == .working && !still && Int(secs * 2) % 9 == 0
    s(5, 1 + bob, 1, 1, tipOn ? tip : steelDark)
    s(5, 2 + bob, 1, 1, steelDark)
    s(3, 3 + bob, 6, 4, clay)
    s(5, 4 + bob, 4, 2, visor)
    if blink {
        s(6, 5 + bob, 1, 1, eye.opacity(0.45)); s(8, 5 + bob, 1, 1, eye.opacity(0.45))
    } else {
        s(6, 4 + bob, 1, 2, eye); s(8, 4 + bob, 1, 2, eye)
    }
    s(4, 7 + bob, 4, 4 - bob, clayDark)
    s(5, 8 + bob, 2, 1, clay)
    s(4, 11, 1, 2, steelDark)
    s(7, 11, 1, 2, steelDark)
    switch fr {
    case 0:
        s(8, 8, 3, 1, clay); s(11, 8, 2, 1, wood); s(13, 7, 2, 2, steel)
    case 1:
        s(8, 8, 1, 1, clay); s(9, 7, 1, 1, clay)
        s(10, 6, 1, 1, wood); s(11, 5, 1, 1, wood)
        s(12, 3, 2, 2, steel)
    default:
        s(8, 8, 1, 1, clay); s(9, 7, 1, 1, clay); s(10, 6, 1, 1, clay)
        s(10, 4, 1, 2, wood)
        s(9, 1, 3, 2, steel)
    }
}

// MARK: - Collapsed: a tiny bot beside the camera, on plain black

struct MiniBot: View {
    @ObservedObject var forge: Forge
    @Environment(\.accessibilityReduceMotion) private var reduce
    static let cell: CGFloat = 1.5

    var body: some View {
        let awake = forge.mode == .working || forge.mode == .needsInput
        TimelineView(.animation(minimumInterval: awake ? 1.0 / 15 : 1.0, paused: reduce)) { tl in
            Canvas { ctx, _ in
                let now = forge.frozen ?? tl.date
                if awake { hammering(ctx, now) } else { sleeping(ctx, now) }
            }
        }
        .frame(width: awake ? 21 : 19.5, height: 21)
    }

    private func px(_ g: GraphicsContext, _ dx: Int, _ dy: Int) -> Px {
        let c = Self.cell
        return { x, y, w, h, col in
            g.fill(Path(CGRect(x: CGFloat(x + dx) * c, y: CGFloat(y + dy) * c, width: CGFloat(w) * c, height: CGFloat(h) * c)), with: .color(col))
        }
    }

    private func hammering(_ g: GraphicsContext, _ now: Date) {
        let r = px(g, -3, 0)
        let t = now.timeIntervalSince(forge.lastHit)
        let working = forge.mode == .working
        r(11, 10, 6, 1, steel)
        r(12, 11, 4, 1, steelDark)
        r(11, 12, 6, 1, steel)
        if working { r(12, 9, 4, 1, t < 0.2 && !reduce ? Color(red: 1, green: 0.93, blue: 0.6) : hot) }
        paintBot(r, mode: forge.mode, sinceHit: t, secs: now.timeIntervalSinceReferenceDate, moving: false, still: reduce)
        if working && !reduce && t >= 0 && t < 0.3 {
            let k = t / 0.3
            for d in [(-1.0, -3.0), (1.4, -3.6), (2.4, -1.8)] {
                let c = Self.cell
                g.fill(Path(CGRect(x: (10.5 + d.0 * k * 1.4) * c, y: (8 + d.1 * k * 1.4) * c, width: c, height: c)),
                       with: .color(hot.opacity(1 - k)))
            }
        }
    }

    // Tucked in and facing you.
    private func sleeping(_ g: GraphicsContext, _ now: Date) {
        let secs = now.timeIntervalSinceReferenceDate
        let r = px(g, 0, 3)
        let breath = reduce || sin(secs * 1.9) > -0.35 ? 0 : 1
        r(3, 0 + breath, 1, 1, steelDark)
        r(1, 1 + breath, 6, 5, clay)
        r(2, 2 + breath, 4, 2, visor)
        let lid = eyeColor(forge.mode).opacity(0.55)
        r(2, 3 + breath, 1, 1, lid)
        r(5, 3 + breath, 1, 1, lid)
        r(0, 5 + breath, 8, 1, sheetCol)
        r(0, 6 + breath, 8, 4 - breath, blanket)
        r(2, 8, 1, 1, starCol)
        r(5, 7 + breath, 1, 1, starCol)
        let ph = reduce ? 0.5 : (secs * 0.3).truncatingRemainder(dividingBy: 1)
        g.draw(Text("z").font(.system(size: 5 + ph * 2, weight: .heavy, design: .rounded))
            .foregroundColor(zCol.opacity(sin(ph * .pi) * 0.8)),
               at: CGPoint(x: 13.5 + ph * 2.5, y: 8 - ph * 4))
    }
}

let zCol = Color(red: 0.78, green: 0.84, blue: 1)

struct RightEar: View {
    @ObservedObject var forge: Forge

    var body: some View {
        switch forge.mode {
        case .working:
            WorkClock(forge: forge)
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(okGreen)
        case .needsInput:
            Image(systemName: "exclamationmark")
                .font(.system(size: 12, weight: .heavy))
                .foregroundStyle(amber)
        case .idle:
            EmptyView()
        }
    }
}

struct WorkClock: View {
    @ObservedObject var forge: Forge

    var body: some View {
        TimelineView(.periodic(from: forge.workStart, by: 1)) { tl in
            Text(clock((forge.frozen ?? tl.date).timeIntervalSince(forge.workStart)))
                .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(hot)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// MARK: - Open: the cave, entirely below the camera

struct CaveScene: View {
    @ObservedObject var forge: Forge
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce

    static let cell: CGFloat = 3
    static let cols = 100      // the furniture is laid out on this many columns
    static let headroom = 4    // dark rows above the furniture
    static let bedOff = 23
    static let anvilOff = 39

    var body: some View {
        let fast = forge.mode == .working || forge.walking
        TimelineView(.animation(minimumInterval: fast ? 1.0 / 30 : 1.0 / 12, paused: reduce)) { tl in
            Canvas { ctx, _ in draw(ctx, forge.frozen ?? tl.date) }
        }
        .frame(width: width, height: Forge.sceneH)
        // the walls dissolve into the black around them
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0.02), .init(color: .black, location: 0.2),
                                     .init(color: .black, location: 0.8), .init(color: .clear, location: 0.98)],
                             startPoint: .leading, endPoint: .trailing))
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.36),
                                     .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
    }

    private func draw(_ g: GraphicsContext, _ now: Date) {
        let c = Self.cell
        let gx = ((width - CGFloat(Self.cols) * c) / 2).rounded()
        let gy = CGFloat(Self.headroom) * c
        func r(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ col: Color) {
            g.fill(Path(CGRect(x: gx + CGFloat(x) * c, y: gy + CGFloat(y) * c, width: CGFloat(w) * c, height: CGFloat(h) * c)), with: .color(col))
        }
        func glow(_ cx: Double, _ cy: Double, _ cells: CGFloat, _ col: Color, _ a: Double) {
            let p = CGPoint(x: gx + cx * c, y: gy + cy * c)
            let rad = cells * c
            g.fill(Path(ellipseIn: CGRect(x: p.x - rad, y: p.y - rad, width: rad * 2, height: rad * 2)),
                   with: .radialGradient(Gradient(colors: [col.opacity(a), col.opacity(0)]), center: p, startRadius: 0, endRadius: rad))
        }
        func bed(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ col: Color) { r(x + Self.bedOff, y, w, h, col) }
        func anvil(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ col: Color) { r(x + Self.anvilOff, y, w, h, col) }

        let mode = forge.mode
        let t = now.timeIntervalSince(forge.lastHit)
        let secs = reduce ? 0 : now.timeIntervalSinceReferenceDate
        let p = forge.pos(now)
        let moving = abs(p - forge.posTo) > 0.01
        let asleep = !moving && (mode == .idle || mode == .done)
        let atAnvil = !moving && !asleep
        let bx = Double(Self.bedOff), ax = Double(Self.anvilOff)

        // ---- cave ----
        let x0 = -Int(gx / c) - 2, x1 = Self.cols + Int(gx / c) + 2
        r(x0, -Self.headroom, x1 - x0, Self.headroom + 15, caveBack)
        for i in x0..<x1 where hash(i, 1) % 6 == 0 {
            r(i, 1 + hash(i, 2) % 11, 2 + hash(i, 3) % 3, 1 + hash(i, 4) % 2, rockLight)
        }
        var last = -100
        for i in x0..<x1 where hash(i, 5) % 5 == 0 && i - last > 6 {
            last = i
            let len = 1 + hash(i, 6) % 3
            r(i, -Self.headroom, 3, Self.headroom, stalCol)
            r(i + 1, 0, 1, len, stalCol)
        }
        for i in x0..<x1 where hash(i, 7) % 13 == 0 {
            // not behind the bed or the anvil
            let nearBed = i > Self.bedOff - 2 && i < Self.bedOff + 17
            let nearAnvil = i > Self.anvilOff + 28 && i < Self.anvilOff + 41
            if nearBed || nearAnvil { continue }
            let y = 4 + hash(i, 8) % 7
            let col = hash(i, 9) % 2 == 0 ? crystalA : crystalB
            let tw = 0.55 + 0.45 * sin(secs * 1.3 + Double(hash(i, 10) % 60) / 10)
            glow(Double(i) + 0.5, Double(y) + 1, 3, col, 0.25 * tw)
            r(i, y, 1, 2, col.opacity(0.35 + 0.4 * tw))
            r(i + 1, y + 1, 1, 1, col.opacity(0.25 + 0.35 * tw))
        }
        r(x0, 15, x1 - x0, 1, floorTop)
        r(x0, 16, x1 - x0, 2, floorDark)
        for i in x0..<x1 where hash(i, 11) % 5 == 0 {
            r(i, 16 + hash(i, 12) % 2, 1 + hash(i, 13) % 2, 1, pebble)
        }

        // moon nightlight + stars over the bed
        glow(bx + 8, 2.5, asleep ? 9 : 7, moonCol, asleep ? 0.22 : 0.12)
        bed(8, 1, 2, 1, moonCol)
        bed(7, 2, 1, 2, moonCol)
        bed(8, 4, 2, 1, moonCol)
        let tw = 0.5 + 0.5 * sin(secs * 2.2)
        bed(13, 2, 1, 1, starCol.opacity(0.4 + 0.6 * tw))
        bed(3, 4, 1, 1, starCol.opacity(1 - 0.6 * tw))

        // forge glow
        if mode == .working && atAnvil {
            glow(ax + 33.5, 11, 16, hot, 0.16 + (reduce ? 0 : 0.24 * Swift.max(0, 1 - t / 0.35)))
        }

        // ---- bed ----
        bed(1, 8, 2, 1, bedFrameHi)
        bed(1, 9, 2, 5, bedFrame)
        bed(13, 10, 1, 4, bedFrame)
        bed(13, 10, 1, 1, bedFrameHi)
        bed(1, 13, 13, 1, bedFrame)
        bed(1, 14, 1, 1, bedFrame)
        bed(13, 14, 1, 1, bedFrame)
        bed(3, 12, 10, 1, sheetCol)
        bed(3, 10, 3, 2, pillowCol)

        if asleep {
            bed(3, 7, 1, 1, steelDark)
            bed(3, 8, 4, 3, clay)
            bed(4, 9, 3, 1, visor)
            let lid = eyeColor(mode).opacity(0.5)
            bed(4, 9, 1, 1, lid)
            bed(6, 9, 1, 1, lid)
            let breath = sin(secs * 1.9) > -0.35
            bed(6, 11, 7, 2, blanket)
            if breath { bed(7, 10, 5, 1, blanket) }
            bed(6, 11, 1, 1, sheetCol)
            bed(8, breath ? 10 : 11, 1, 1, blanketHi)
            bed(10, 12, 1, 1, starCol)
            bed(12, 11, 1, 1, starCol)
            for k in 0..<3 {
                let ph = (secs * 0.3 + Double(k) / 3 + 0.12).truncatingRemainder(dividingBy: 1)
                g.draw(Text("z").font(.system(size: 7 + ph * 5, weight: .heavy, design: .rounded))
                    .foregroundColor(zCol.opacity(sin(ph * .pi) * 0.9)),
                       at: CGPoint(x: gx + (bx + 8 + ph * 8) * c, y: gy + (8 - ph * 7) * c))
            }
        } else {
            // empty bed, blanket folded at the foot
            bed(8, 11, 5, 2, blanket)
            bed(8, 11, 5, 1, blanketHi)
            bed(10, 12, 1, 1, starCol)
        }

        // ---- anvil ----
        anvil(30, 12, 9, 1, steel)
        anvil(32, 13, 4, 1, steelDark)
        anvil(31, 14, 6, 1, steel)
        if mode == .working && atAnvil {
            anvil(31, 11, 5, 1, t < 0.2 && !reduce ? Color(red: 1, green: 0.93, blue: 0.6) : hot)
        }
        if !atAnvil {
            anvil(31, 11, 3, 1, wood)
            anvil(34, 10, 2, 2, steel)
        }
        guard !asleep else { return }

        // ---- bot ----
        let ox = Int(p.rounded())
        let flip = moving && forge.posTo < forge.posFrom
        paintBot({ x, y, w, h, col in r((flip ? 12 - x - w : x) + ox - 3, y + 2, w, h, col) },
                 mode: mode, sinceHit: t, secs: secs, moving: moving, still: reduce)
        if mode == .needsInput && atAnvil {
            // a little "!" by its head
            let up = !reduce && Int(secs * 2.5) % 2 == 0 ? 1 : 0
            r(ox + 9, 1 + up, 2, 4, amber)
            r(ox + 9, 6 + up, 2, 1, amber)
        }

        // sparks
        if mode == .working && atAnvil && !reduce && t >= 0 && t < 0.38 {
            let k = t / 0.38
            let dirs: [(Double, Double)] = [(-1.6, -2.2), (0.8, -3.4), (2.6, -2.4), (3.8, -1.2), (-0.6, -3.6), (1.8, -1.0)]
            for (i, d) in dirs.enumerated() {
                let x = ax + 33.0 + d.0 * k * 1.7
                let y = 10.5 + d.1 * k * 1.7 + 3.0 * k * k
                let col = i % 2 == 0 ? hot : Color(red: 1, green: 0.9, blue: 0.55)
                g.fill(Path(CGRect(x: gx + x * c, y: gy + y * c, width: c, height: c)), with: .color(col.opacity(1 - k)))
            }
        }
    }
}

struct SparkLine: View {
    let text: String
    let rest: Color
    @State var isHot: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(isHot ? hot : rest)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear { withAnimation(.easeOut(duration: 0.55)) { isHot = false } }
    }
}

struct Caption: View {
    @ObservedObject var forge: Forge
    @Environment(\.accessibilityReduceMotion) private var reduce

    private var plain: String {
        switch forge.mode {
        case .idle: return "Asleep"
        default: return "Heating the forge…"
        }
    }

    var body: some View {
        let accent: Color? = forge.mode == .done ? okGreen : (forge.mode == .needsInput ? amber : nil)
        HStack(spacing: 10) {
            ZStack(alignment: .leading) {
                if let note = forge.note {
                    Text(note)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(crystalA)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if forge.mode == .idle || forge.line.isEmpty {
                    Text(plain)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    SparkLine(text: forge.line, rest: accent ?? Color.white.opacity(0.9), isHot: forge.frozen == nil && !reduce && accent == nil)
                        .id(forge.lineID)
                        .transition(reduce ? .opacity : .asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)))
                }
            }
            .frame(height: 18)
            .clipped()
            .animation(reduce ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.9), value: forge.lineID)
            if forge.mode != .needsInput { RightEar(forge: forge) }
        }
        .padding(.horizontal, 22)
    }
}

/// Holds the office page.
struct OfficeView: NSViewRepresentable {
    let web: NSView?

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        if let web {
            web.frame = v.bounds
            web.autoresizingMask = [.width, .height]
            v.addSubview(web)
        }
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {}
}

struct IslandView: View {
    @ObservedObject var forge: Forge
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let open = forge.open
        let l = forge.layout
        let shape = IslandShape(notchW: forge.notchW, l: l)
        let resize: Animation = reduce ? .easeOut(duration: 0.15)
            : (open ? .spring(response: 0.42, dampingFraction: 0.8) : .spring(response: 0.34, dampingFraction: 1))

        ZStack(alignment: .top) {
            shape.fill(Color(.sRGB, red: 0, green: 0, blue: 0))
            ZStack(alignment: .top) {
                Color.clear
                if forge.studio {
                    OfficeView(web: forge.office.web)
                        .frame(width: forge.studioSize.width, height: forge.studioSize.height)
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.16)),
                                                removal: .opacity.animation(.easeIn(duration: 0.1))))
                } else if open {
                    VStack(spacing: 0) {
                        CaveScene(forge: forge, width: forge.openW)
                        Caption(forge: forge)
                            .frame(width: forge.openW, height: Forge.textH, alignment: .top)
                    }
                    .padding(.top, forge.notchH)
                    .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.08)),
                                            removal: .opacity.animation(.easeIn(duration: 0.12))))
                } else {
                    ZStack {
                        MiniBot(forge: forge)
                            .frame(width: l.left, height: forge.notchH)
                            .offset(x: -(forge.notchW + l.left) / 2 + 2)
                        RightEar(forge: forge)
                            .frame(width: l.right, height: forge.notchH)
                            .offset(x: (forge.notchW + l.right) / 2 - 2)
                    }
                    .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.15)),
                                            removal: .opacity.animation(.easeIn(duration: 0.08))))
                }
            }
            .clipShape(shape)
        }
        .contentShape(shape)
        .onTapGesture { forge.tap() }
        .animation(resize, value: l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .accessibilityElement(children: forge.studio ? .contain : .ignore)
        .accessibilityLabel(forge.mode == .idle ? "Claude is asleep" : (forge.mode == .working ? "Claude is working" : forge.line))
    }
}

// MARK: - Snapshots (NotchForge --snapshot <folder>): draws every state to PNG and quits

private struct SnapshotStage: View {
    @ObservedObject var forge: Forge
    let dark: Bool

    var body: some View {
        let ink = dark ? Color.white.opacity(0.9) : Color.black.opacity(0.85)
        ZStack(alignment: .top) {
            LinearGradient(colors: dark ? [Color(red: 0.13, green: 0.2, blue: 0.32), Color(red: 0.24, green: 0.2, blue: 0.36)]
                                        : [Color(red: 0.62, green: 0.78, blue: 0.93), Color(red: 0.93, green: 0.85, blue: 0.8)],
                           startPoint: .top, endPoint: .bottom)
            Rectangle().fill(dark ? Color(white: 0.16) : Color(white: 0.95)).frame(height: forge.notchH + 1)
            HStack {
                Text("Safari   File   Edit   View")
                Spacer()
                Text("Tue 9:41")
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(ink)
            .padding(.horizontal, 12).frame(height: forge.notchH)
            IslandView(forge: forge)
            // the real camera housing, on top of everything
            if forge.notchW > 100 {
              IslandShape(notchW: forge.notchW, l: IslandLayout(left: 0, right: 0, height: forge.notchH, flare: 4, radius: 9))
                .fill(Color(.sRGB, red: 0, green: 0, blue: 0))
            Circle().fill(Color(red: 0.07, green: 0.08, blue: 0.12)).frame(width: 7, height: 7)
                .padding(.top, forge.notchH / 2 - 5)
            }
        }
        .frame(width: 560, height: 170)
    }
}

@MainActor
func writeSnapshots(to folder: String) {
    let dir = URL(fileURLWithPath: folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let now = Date(timeIntervalSinceReferenceDate: 800_000_001.4)
    let states: [(String, (Forge) -> Void)] = [
        ("1-idle", { _ in }),
        ("2-working-collapsed", { $0.pose(.working, open: false, at: now, hit: 0.1) }),
        ("3-working-expanded", { $0.pose(.working, open: true, at: now, hit: 0.12, line: "<Toggle checked={dark} onChange={setDark} />") }),
        ("4-needs-you", { $0.pose(.needsInput, open: true, at: now, line: "Needs you · notch-forge") }),
        ("5-needs-you-collapsed", { $0.pose(.needsInput, open: false, at: now) }),
        ("6-done-walking", { $0.pose(.done, open: true, at: now, walked: 1.3, line: "Done · notch-forge · 2m 14s") }),
        ("7-asleep", { $0.pose(.done, open: true, at: now, line: "Done · notch-forge · 2m 14s") }),
        ("8-done-collapsed", { $0.pose(.done, open: false, at: now) }),
        ("9-idle-hover", { $0.pose(.idle, open: true, at: now) }),
        ("10-no-notch", { $0.notchW = 8; $0.notchH = 24; $0.pose(.working, open: false, at: now, hit: 0.4) }),
    ]
    for (name, set) in states {
        for dark in [false, true] {
            let f = Forge()
            f.frozen = now
            set(f)
            let r = ImageRenderer(content: SnapshotStage(forge: f, dark: dark))
            r.scale = 2
            guard let cg = r.cgImage,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                print("failed \(name)"); continue
            }
            try? png.write(to: dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }
    print("wrote snapshots to \(dir.path)")
}

// MARK: - Window

final class IslandPanel: NSPanel {
    var typing = false   // while the office is open: so it gets hovers and the Escape key
    override var canBecomeKey: Bool { typing }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class Host: NSHostingView<IslandView> {
    var menuProvider: (() -> NSMenu)?
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        if let m = menuProvider?() { NSMenu.popUpContextMenu(m, with: event, for: self) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let forge = Forge()
    let talk = Talk()
    var panel: IslandPanel!
    var tail: Tail?
    private var watchers: [Any] = []
    private var bag = Set<AnyCancellable>()
    private var pointerOn = false
    private var lastPointer = NSEvent.mouseLocation
    private var pointerWork: DispatchWorkItem?
    private var dismissed = false

    func applicationDidFinishLaunching(_ note: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            exit(0)
        }
        panel = IslandPanel(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.ignoresMouseEvents = true   // until the pointer is on the black shape
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let host = Host(rootView: IslandView(forge: forge))
        host.menuProvider = { [weak self] in self?.menu() ?? NSMenu() }
        panel.contentView = host
        place()
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(self, selector: #selector(place),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // The window is bigger than the shape, so it only takes the mouse while the
        // pointer is really on the black. Everything else goes to the menu bar.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in self?.trackPointer() }) {
            watchers.append(m)
        }
        let t = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in self?.trackPointer() }
        RunLoop.main.add(t, forMode: .common)
        watchers.append(t)
        host.onClick = { [weak self] in self?.dismissed = true }
        forge.$studio.dropFirst().removeDuplicates().sink { [weak self] on in self?.studioChanged(on) }.store(in: &bag)
        // Clicking anywhere else makes the office small again.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in self?.forge.closeStudio() }) {
            watchers.append(m)
        }
        // Lets a script or shortcut open the office.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.jaydon.notchforge.office"),
                                                            object: nil, queue: .main) { [weak self] _ in self?.forge.openStudio() }
        ClaudeWatch.shared.start { [weak self] o in self?.forge.handle(o) }
        tail = Tail(url: eventsURL) { [weak self] o in ClaudeWatch.shared.sawHook(o); self?.forge.handle(o) }
        talk.note = { [weak self] n in self?.forge.show(note: n) }
        talk.hush = { [weak self] in self?.forge.voice.hush() }
        talk.say = { [weak self] s in self?.forge.voice.say(Speech.full(s), sid: "talk", answer: true) }
        talk.add = { [weak self] s in self?.forge.voice.add(s, sid: "talk") }
        talk.finish = { [weak self] in self?.forge.voice.finish() }
        talk.ready = { [weak self] in self?.forge.voice.wakeEarly() }
        talk.work = { [weak self] q in   // the bot hammers while Claude thinks
            var e: [String: Any] = ["hook_event_name": q == nil ? "SessionEnd" : "UserPromptSubmit", "session_id": "talk", "cwd": Brain.dir.path]
            e["prompt"] = q
            self?.forge.handle(e)
        }
        talk.start()
        if CommandLine.arguments.contains("--demo") { forge.demo() }
    }

    private func studioChanged(_ on: Bool) {
        dismissed = true
        panel.typing = on
        if on {
            panel.makeKey()
        } else {
            // Hand the keyboard back to the app you were in, once it has shrunk.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, !self.forge.studio, self.panel.isKeyWindow else { return }
                self.panel.orderOut(nil)
                self.panel.orderFrontRegardless()
            }
        }
    }

    private func trackPointer() {
        let f = panel.frame
        let m = NSEvent.mouseLocation
        var inside = false
        if f.insetBy(dx: 0, dy: -1).contains(m) {
            let p = CGPoint(x: m.x - f.minX, y: max(0.5, f.maxY - m.y))
            inside = IslandShape(notchW: forge.notchW, l: forge.layout)
                .path(in: CGRect(origin: .zero, size: f.size)).contains(p)
        }
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        // Opening underneath a resting pointer isn't a hover: it has to move first.
        let moved = m != lastPointer
        lastPointer = m
        if !inside { dismissed = false }
        let on = inside && (pointerOn || moved)
        guard on != pointerOn else { return }
        pointerOn = on
        pointerWork?.cancel()
        // a short dwell, so passing by on the way to a menu doesn't open it
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let want = self.pointerOn && !self.dismissed && !self.forge.studio
            if self.forge.hovering != want { self.forge.hovering = want }
        }
        pointerWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (on ? 0.15 : 0.3), execute: w)
    }

    @objc func place() {
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? screens.first else { return }
        let f = screen.frame
        if screen.safeAreaInsets.top > 0 {
            forge.notchH = screen.safeAreaInsets.top
            if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
                forge.notchW = max(120, f.width - l.width - r.width)
            } else {
                forge.notchW = 185
            }
        } else {
            forge.notchH = max(24, f.maxY - screen.visibleFrame.maxY)
            forge.notchW = 8   // no camera to wrap around: just a small black tab
        }
        forge.studioSize = CGSize(width: min(900, f.width - 60), height: min(504 + forge.notchH, f.height - 80))
        let size = panel.frame.size
        panel.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    func menu() -> NSMenu {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector, on: Bool = false) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            m.addItem(i)
        }
        add("Open the office", #selector(openOffice))
        m.addItem(.separator())
        add("Run demo", #selector(runDemo))
        add("Mute sounds", #selector(toggleMute), on: forge.muted)
        add("Speak updates", #selector(toggleSpeak), on: forge.voice.on && !forge.muted)
        if forge.voice.on && !forge.muted && Voice.micInUse {
            let i = NSMenuItem(title: "   quiet while your mic is in use", action: nil, keyEquivalent: "")
            m.addItem(i)
        }
        if !forge.voice.last.isEmpty { add("Say last update again", #selector(sayAgain)) }
        m.addItem(.separator())
        add("Hold F5 to talk to Claude", #selector(toggleTalk), on: talk.on)
        if talk.on { add("New conversation", #selector(newTalk)) }
        m.addItem(.separator())
        add("Reset", #selector(resetForge))
        m.addItem(.separator())
        add("Quit NotchForge", #selector(quit))
        return m
    }

    @objc func openOffice() { forge.openStudio() }
    @objc func runDemo() { forge.demo() }
    @objc func toggleMute() { forge.muted.toggle() }
    @objc func toggleSpeak() {
        if forge.muted { forge.muted = false; forge.voice.on = true } else { forge.voice.on.toggle() }
    }
    @objc func toggleTalk() { talk.on.toggle() }
    @objc func newTalk() { talk.newConversation() }
    @objc func sayAgain() { forge.voice.again() }
    @objc func resetForge() { forge.reset() }
    @objc func quit() { talk.stop(); forge.office.ideas.stopAll(); exit(0) }
}

if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated { writeSnapshots(to: CommandLine.arguments[i + 1]) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
