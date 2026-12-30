import Foundation
var bad = 0
func eq(_ a: String, _ b: String, _ what: String) {
    if a == b { print("ok   \(what)") } else { bad += 1; print("FAIL \(what)\n  got  \(a)\n  want \(b)") }
}
eq(Speech.done("leetstrat", message: "", pick: 0), "leetstrat is finished, sir.", "no message")
eq(Speech.done("leetstrat", message: "## Summary\n\nFixed the **auth bug** in `Sources/app/login.swift`. All 12 tests pass.\n\n```sh\nnpm test\n```\n\n- one\n- two\n\nWant me to push it?", pick: 0),
   "leetstrat is finished, sir. Fixed the auth bug in login.swift. All 12 tests pass. It asks: Want me to push it?", "markdown, path, question")
eq(Speech.gist("Should I push?"), "Should I push?", "only a question")
eq(Speech.gist("I made two changes:\n1. Renamed the file\n2. Deleted the old one"), "I made two changes. Renamed the file.", "list")
eq(Speech.gist("See [the PR](https://github.com/a/b/pull/1) at https://x.com/y"), "See the PR at a link.", "links")
eq(Speech.gist("Edited /Users/me/dev/app/main.swift and snake_case_name — done"), "Edited main.swift and snake_case_name, done.", "absolute path")
eq(Speech.gist("Use and/or 3/4 of TCP/IP."), "Use and/or 3/4 of TCP/IP.", "slashes that aren't paths")
eq(Speech.gist("```\ncode only\n```"), "", "code only")
eq(Speech.needs("leetstrat", message: "Claude needs your permission to use Bash"), "Sir, leetstrat needs your permission to use Bash.", "permission")
eq(Speech.name("cme-orderbook"), "cme orderbook", "project name")
let long = Speech.gist(String(repeating: "word ", count: 200))
eq(String(long.count <= 242 && long.hasSuffix("word.")), "true", "long sentence is cut")
print("voice: \(Voice.pick()?.name ?? "none") quality \(Voice.pick()?.quality.rawValue ?? 0), mic in use: \(Voice.micInUse)")
exit(bad == 0 ? 0 : 1)
