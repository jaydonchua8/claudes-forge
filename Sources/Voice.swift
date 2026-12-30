import AppKit
import AVFoundation
import CoreAudio
import NaturalLanguage
import os

// Spoken updates, butler style: "Sir, leetstrat is complete. All 12 tests pass. It would like to know: should I push?"
// Uses the voices built into macOS. Nothing leaves the Mac.

// MARK: - What to say (no I/O, so it can be tested)

enum Speech {
    /// "cme-orderbook" -> "cme orderbook"
    static func name(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "[-_.]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Claude" : t
    }

    /// Markdown to something that sounds right: no code, tables, links or full paths.
    static func clean(_ md: String) -> [String] {
        func sub(_ s: String, _ p: String, _ r: String) -> String {
            s.replacingOccurrences(of: p, with: r, options: .regularExpression)
        }
        var out: [String] = []
        var fenced = false
        for raw in md.components(separatedBy: .newlines) {
            var l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("```") || l.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced || l.isEmpty || l.hasPrefix("|") || l.hasPrefix("#") || l.hasPrefix("<") { continue }
            if l.range(of: "^[-*_=]{3,}$", options: .regularExpression) != nil { continue }
            l = sub(l, "^(>\\s*)+", "")
            l = sub(l, "^([-*+•]|\\d+[.)])\\s+(\\[[ xX]\\]\\s+)?", "")
            l = sub(l, "!?\\[([^\\]]*)\\]\\([^)]*\\)", "$1")
            l = sub(l, "https?://\\S+", "a link")
            l = sub(l, "(?<![\\w])[~.]?(/[\\w.@+-]+)*/([\\w.@+-]+)(?=/[\\w.@+-]+)", "")
            l = sub(l, "[~\\w.@+-]*(?:/[\\w.@+-]+)*/([\\w@+-]+\\.[A-Za-z]\\w*)", "$1")
            l = sub(l, "[`*]", "")
            l = sub(l, "(?<!\\w)_+|_+(?!\\w)", "")
            l = sub(l, "\\s*(→|->|=>)\\s*", " to ")
            l = sub(l, "\\s*[—–]\\s*", ", ")
            l = sub(l, "\\s+", " ").trimmingCharacters(in: .whitespaces)
            if l.rangeOfCharacter(from: .alphanumerics) != nil { out.append(l) }
        }
        return out
    }

    static func sentences(_ md: String) -> [String] {
        var out: [String] = []
        for line in clean(md) {
            let tok = NLTokenizer(unit: .sentence)
            tok.string = line
            tok.enumerateTokens(in: line.startIndex..<line.endIndex) { r, _ in
                var s = line[r].trimmingCharacters(in: .whitespaces)
                if s.hasSuffix(":") { s.removeLast() }
                if let c = s.last, !".!?".contains(c) { s += "." }
                if s.count > 1 { out.append(s) }
                return true
            }
        }
        return out
    }

    private static func cut(_ s: String, _ max: Int) -> String {
        guard s.count > max else { return s }
        let head = s.prefix(max)
        let end = head.lastIndex(of: " ") ?? head.endIndex
        return head[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " ,;:")) + "."
    }

    /// The first sentence or two, plus the closing question if there is one.
    static func gist(_ md: String) -> String {
        let all = sentences(md)
        guard let first = all.first else { return "" }
        var said = [cut(first, 240)]
        if all.count > 1, first.count + all[1].count <= 220 { said.append(all[1]) }
        if let ask = all.suffix(3).last(where: { $0.hasSuffix("?") }), !said.contains(ask), ask != first {
            said.append("It asks: " + cut(ask, 200))
        }
        return said.joined(separator: " ")
    }

    private static func mid(_ who: String) -> String {
        who.hasPrefix("Your ") ? "your " + who.dropFirst(5) : who
    }

    /// A spoken answer, whole unless it goes on and on.
    static func full(_ md: String, max: Int = 900) -> String {
        var out: [String] = []
        var n = 0
        for s in sentences(md) {
            if n + s.count > max && !out.isEmpty { break }
            out.append(s)
            n += s.count
        }
        return out.joined(separator: " ")
    }

    static func done(_ who: String, message: String, pick: Int? = nil) -> String {
        let g = gist(message)
        let lines = ["\(who) is finished, sir.", "Sir, \(mid(who)) is complete.", "That is \(mid(who)) done, sir."]
        return lines[(pick ?? Int.random(in: 0..<lines.count)) % lines.count] + (g.isEmpty ? "" : " " + g)
    }

    /// "Claude needs your permission to use Bash" -> "Leetstrat needs your permission to use Bash."
    static func needs(_ who: String, message: String) -> String {
        if let r = message.range(of: "needs your permission", options: .caseInsensitive) {
            return "Sir, " + cut("\(mid(who)) \(message[r.lowerBound...])", 160).trimmingCharacters(in: CharacterSet(charactersIn: ".")) + "."
        }
        return "Sir, \(mid(who)) needs you."
    }
}

// MARK: - Saying it

private let forgeVoiceDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchforge/voice")

/// log show --last 5m --predicate 'subsystem == "dev.jaydon.notchforge"'   (never logs the words)
private let voiceLog = Logger(subsystem: "dev.jaydon.notchforge", category: "voice")

/// Kokoro's "George", an AI voice that runs on this Mac. Installed by voice/setup.sh.
final class George {
    private static let dir = forgeVoiceDir
    private var proc: Process?
    private var input: FileHandle?
    private var buf = Data()
    private var waiting: [Int: (URL?) -> Void] = [:]
    private var id = 0

    static var installed: Bool {
        ["env/bin/python", "george.py", "model.onnx", "bm_george.bin"]
            .allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// `done` is called on the main queue, with nil when it didn't work.
    func make(_ text: String, speed: Float, done: @escaping (URL?) -> Void) {
        guard wake() else { done(nil); return }
        id += 1
        let n = id
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("forge-say-\(n % 8).wav")
        waiting[n] = { ok in done(ok == nil ? nil : out) }
        let o: [String: Any] = ["id": n, "text": text, "out": out.path, "speed": speed]
        guard var d = try? JSONSerialization.data(withJSONObject: o) else { return }
        d.append(0x0A)
        do { try input?.write(contentsOf: d) } catch { drop() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            if self?.waiting[n] != nil { self?.drop() }
        }
    }

    func wakeEarly() { _ = wake() }

    private func wake() -> Bool {
        if proc?.isRunning == true { return true }
        guard George.installed else { return false }
        let p = Process()
        let i = Pipe(), o = Pipe()
        p.executableURL = George.dir.appendingPathComponent("env/bin/python")
        p.arguments = [George.dir.appendingPathComponent("george.py").path]
        p.standardInput = i
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        o.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { if self?.proc === p { self?.took(d) } }
        }
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { if self?.proc === p { self?.drop() } } }
        guard (try? p.run()) != nil else { return false }
        proc = p
        input = i.fileHandleForWriting
        buf.removeAll()
        return true
    }

    private func took(_ d: Data) {
        buf.append(d)
        while let nl = buf.firstIndex(of: 0x0A) {
            let line = buf.subdata(in: buf.startIndex..<nl)
            buf.removeSubrange(buf.startIndex...nl)
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let n = o["id"] as? Int else { continue }
            waiting.removeValue(forKey: n)?(o["ok"] as? Bool == true ? URL(fileURLWithPath: "/") : nil)
        }
    }

    private func drop() {
        let p = proc
        proc = nil
        input = nil
        if p?.isRunning == true { p?.terminate() }
        let w = waiting.values
        waiting.removeAll()
        w.forEach { $0(nil) }
    }
}

final class Voice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    @Published var on = UserDefaults.standard.object(forKey: "speak") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(on, forKey: "speak")
            if !on { hush() }
        }
    }
    private(set) var last = ""
    private let synth = AVSpeechSynthesizer()
    private let george = George()
    private var queue: [(sid: String, text: String)] = []
    private var current: String?
    private var player: AVAudioPlayer?
    private var parts: [String] = []       // sentences of what is being said now
    private var made: [Int: URL?] = [:]    // sentences George has ready (nil: failed)
    private var asked = Set<Int>()
    private var at = 0
    private var more = false               // an answer is still arriving, sentence by sentence
    private var run = 0                    // goes up whenever playback is cut off

    override init() {
        super.init()
        signal(SIGPIPE, SIG_IGN)   // George may quit while being written to
        synth.delegate = self
    }

    func wakeEarly() { george.wakeEarly() }

    /// A calm British man. Better downloads (Jamie Premium, Daniel Enhanced) win as soon as they are there.
    static func pick() -> AVSpeechSynthesisVoice? {
        let nice = ["Jamie", "Oliver", "Daniel"]
        func rank(_ v: AVSpeechSynthesisVoice) -> Int {
            v.quality.rawValue * 100 - (nice.firstIndex { v.name.hasPrefix($0) } ?? 99)
        }
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { v in v.language == "en-GB" && nice.contains { v.name.hasPrefix($0) } }
            .max { rank($0) < rank($1) } ?? AVSpeechSynthesisVoice(language: "en-GB")
    }

    /// Tune without rebuilding: defaults write dev.jaydon.notchforge voicePitch -float 0.9
    private static func dial(_ key: String, _ fallback: Float) -> Float {
        (UserDefaults.standard.object(forKey: key) as? NSNumber)?.floatValue ?? fallback
    }

    /// True while any app is recording: a call, a voice chat with Claude, dictation.
    static var micInUse: Bool {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &dev) == noErr,
              dev != 0 else { return false }
        a.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        var running = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &running) == noErr && running != 0
    }

    /// `answer`: you asked for this just now, so it is said even with updates off.
    func say(_ text: String, sid: String, answer: Bool = false) {
        last = text
        if !answer {
            guard on else { return }
            if Voice.micInUse { voiceLog.notice("quiet: mic in use"); return }
        }
        queue.removeAll { $0.sid == sid }   // only the newest news from each session
        if answer { queue.insert((sid, text), at: 0) } else { queue.append((sid, text)) }
        next()
    }

    /// An answer that is still being written: add each sentence as it comes, then finish().
    func add(_ text: String, sid: String) {
        let s = Speech.sentences(text)
        guard !s.isEmpty else { return }
        if current == sid && more {
            last += " " + s.joined(separator: " ")
            let waitingForMore = at >= parts.count
            parts += s
            if player == nil && waitingForMore { made[at] == nil ? make(at) : play() }
            return
        }
        hush()
        last = s.joined(separator: " ")
        more = true
        queue.insert((sid, last), at: 0)
        next()
    }

    func finish() {
        guard more else { return }
        more = false
        if current != nil && player == nil && at >= parts.count { ended(run) }
    }

    func again() {
        guard !last.isEmpty else { return }
        hush()
        queue = [("again", last)]
        next()
    }

    /// Stops talking: about one session, or altogether.
    func hush(_ sid: String? = nil) {
        if let sid { queue.removeAll { $0.sid == sid } } else { queue.removeAll() }
        guard current != nil, sid == nil || sid == current else { return }
        run += 1
        more = false
        player?.stop()
        player = nil
        synth.stopSpeaking(at: .immediate)
        current = nil
        voiceLog.notice("cut off")
        next()
    }

    private func next() {
        guard current == nil, !queue.isEmpty else { return }
        let n = queue.removeFirst()
        current = n.sid
        run += 1
        parts = Speech.sentences(n.text)
        made = [:]
        asked = []
        at = 0
        guard !parts.isEmpty else { ended(run); return }
        guard George.installed else { fallback(); return }
        make(0)
    }

    private func make(_ i: Int) {
        guard i < parts.count, made[i] == nil, !asked.contains(i) else { return }
        asked.insert(i)
        let r = run
        george.make(parts[i], speed: Voice.dial("voiceSpeed", 1.25)) { [weak self] url in
            guard let self, r == self.run else { return }
            self.made[i] = .some(url)
            if i == self.at && self.player == nil { self.play() }
        }
    }

    private func play() {
        guard let got = made[at] else { return }   // not ready yet: make() calls back
        guard let url = got, let p = try? AVAudioPlayer(contentsOf: url) else { fallback(); return }
        if at == 0 { voiceLog.notice("speaking as George") }
        p.delegate = self
        player = p
        p.play()
        make(at + 1)
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully ok: Bool) {
        let r = run
        DispatchQueue.main.async { [weak self] in
            guard let self, r == self.run, self.player === p else { return }
            self.player = nil
            self.at += 1
            if self.at < self.parts.count {
                self.made[self.at] == nil ? self.make(self.at) : self.play()
            } else if !self.more { self.ended(r) }
        }
    }

    /// The voice that comes with macOS says whatever George didn't.
    private func fallback() {
        voiceLog.notice("speaking as Daniel")
        more = false
        let u = AVSpeechUtterance(string: parts[at...].joined(separator: " "))
        u.voice = Voice.pick()
        u.pitchMultiplier = Voice.dial("voicePitch", 0.92)
        u.rate = Voice.dial("voiceRate", 0.49)
        synth.speak(u)
    }

    private func ended(_ r: Int) {
        guard r == run else { return }
        voiceLog.notice("finished")
        current = nil
        next()
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        let r = run
        DispatchQueue.main.async { [weak self] in self?.ended(r) }
    }
}
