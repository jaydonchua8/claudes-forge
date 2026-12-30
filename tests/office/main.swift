import Foundation
var bad = 0
func ok(_ c: Bool, _ what: String) { print((c ? "ok   " : "FAIL ") + what); if !c { bad += 1 } }
let t = Date()
func ev(_ n: String, _ sid: String, _ more: [String: Any] = [:]) -> [String: Any] {
    more.merging(["hook_event_name": n, "session_id": sid, "cwd": "/x/leetstrat"]) { a, _ in a }
}
let s = Staff()
s.handle(ev("UserPromptSubmit", "a", ["prompt": "fix it", "app": "com.apple.Terminal"]), line: "› fix it", now: t)
ok(s.workers.count == 1 && s.workers[0].name == "leetstrat" && s.workers[0].state == "working", "a session sits down")
s.handle(ev("PreToolUse", "a", ["agent_id": "7", "agent_type": "Explore"]), line: "read x", now: t)
ok(s.workers.count == 2 && s.workers[1].boss == "a" && s.workers[1].name == "Explore", "a subagent is a helper")
s.handle(ev("Notification", "a", ["message": "Claude needs your permission to use Bash"]), line: "", now: t)
ok(s.workers[0].state == "needs", "raises a hand")
s.handle(ev("PostToolUse", "a"), line: "", now: t)
ok(s.workers[0].state == "working", "back to work once answered")
s.handle(ev("Stop", "a"), line: "All done.", now: t)
ok(s.workers.count == 1 && s.workers[0].state == "done" && s.workers[0].line == "All done.", "takes a break, helpers go home")
ok(!s.sweep(t.addingTimeInterval(3600)) && s.sweep(t.addingTimeInterval(4 * 3600)) && s.workers.isEmpty, "goes home after three hours")
s.handle(ev("UserPromptSubmit", "web:12345678-aaaa", ["prompt": "Trip plan"]), line: "", now: t)
s.handle(ev("UserPromptSubmit", "app:abc", ["prompt": "claude is replying"]), line: "", now: t)
ok(s.workers.map(\.name) == ["Trip plan", "New chat"], "chats are named by their title")
ok(s.sweep(t.addingTimeInterval(1300)) && s.workers.allSatisfy { $0.state == "done" }, "silent for 20 minutes is not working")
s.handle(ev("SessionEnd", "app:abc"), line: "", now: t)
ok(s.workers.count == 1, "a closed chat goes home")
ok(Staff.home("web:12345678-aaaa", app: "").url?.absoluteString == "https://claude.ai/chat/12345678-aaaa", "chat link")
ok(Staff.home("web:session_0123abcd", app: "").url?.absoluteString == "https://claude.ai/code/session_0123abcd", "code link")
ok(Staff.home("web:/new", app: "").url == nil && Staff.home("web:../../evil?x", app: "").url == nil, "odd ids open no link")
s.handle(ev("UserPromptSubmit", "idea:1", ["prompt": "Find newsletters", "cwd": "/office/Mika"]), line: "› Find newsletters", now: t)
ok(s.workers.last?.name == "Mika" && s.workers.last?.place == "Working on an idea", "a visitor sits down under their own name")
func said(_ p: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: ["structured_output": ["people": [p]]]) }
let one = ["name": "Mika", "line": "hey im mika", "title": "T", "task": "do it", "project": "/p", "reel": "https://www.instagram.com/reel/x/"]
let got = Ideas.read(said(one), folders: ["/p"])
ok(got.count == 1 && got[0].project == "/p" && got[0].id.hasPrefix("idea:"), "a pitch is read")
ok(Ideas.read(said(one.merging(["project": "/etc", "reel": "https://evil.example"]) { $1 }), folders: ["/p"]).allSatisfy { $0.project.isEmpty && $0.reel.isEmpty }, "unknown folders and links are dropped")
ok(Ideas.read(Data("nope".utf8), folders: []).isEmpty, "a broken reply is no pitches")
ok(Ideas.tools(got[0]) == "Read,Grep,Glob", "a reel and your files never come with the web")
exit(bad == 0 ? 0 : 1)
