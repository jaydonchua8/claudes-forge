import AppKit
import AVFoundation
import Carbon.HIToolbox
import Speech
import os

// Hold F5, talk, let go. The Mac writes down what you said (on the device), Claude Code answers,
// and the answer is spoken. One ongoing conversation, in its own empty folder.
// Claude can search the web here, but it has no access to files or commands.

private let talkLog = Logger(subsystem: "dev.jaydon.notchforge", category: "talk")

// MARK: - Speech to text, on the device

enum Ears {
    struct Unavailable: Error {}

    /// Loads the speech model, so the first question isn't the slow one.
    static func warm() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("forge-warm.caf")
        let f = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        guard let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 8000) else { return }
        b.frameLength = 8000
        do { let out = try AVAudioFile(forWriting: url, settings: f.settings); try out.write(from: b) } catch { return }
        Task { _ = try? await transcribe(url); try? FileManager.default.removeItem(at: url) }
    }

    static func transcribe(_ url: URL) async throws -> String {
        guard #available(macOS 26.0, *) else { throw Unavailable() }
        let t = SpeechTranscriber(locale: Locale(identifier: "en-US"), preset: .transcription)
        // Apple's English speech model: fetched by macOS the first time, then kept.
        // Asking to install what is already there costs five seconds, so look first.
        if await AssetInventory.status(forModules: [t]) != .installed,
           let r = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await r.downloadAndInstall() }
        let a = SpeechAnalyzer(modules: [t], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        let c = AnalysisContext()
        c.contextualStrings[.general] = ["Claude", "Claude Code", "Claude's Forge", "GitHub", "LeetCode"]
        try? await a.setContext(c)
        async let words = t.results.reduce(into: "") { $0 += String($1.text.characters) }
        if let end = try await a.analyzeSequence(from: AVAudioFile(forReading: url)) {
            try await a.finalizeAndFinish(through: end)
        } else {
            await a.cancelAndFinishNow()
        }
        return try await words.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Claude

final class Brain {
    enum Reply { case answer(String), failed(String) }

    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".notchforge/talk")
    private static let key = "talkSession"
    private static let manner = """
        You are being talked to out loud, and your reply is read aloud by a text-to-speech voice. \
        Lead with the answer, in one or two short sentences unless asked for more. Plain words only: no markdown, lists, \
        code, links or emoji. You are the unflappable British AI butler of a brilliant, reckless inventor: precise, \
        brisk, loyal, with a dry understated wit. Tease gently when he invites it. Say sir once at most per reply. \
        No filler, no offers of further help. The request comes from speech recognition, so read past small mistakes. \
        You can search the web. You cannot open files, run commands or control this Mac from here: say so briefly if asked to.
        """
    private var proc: Process?
    private var input: FileHandle?
    private var buf = Data()
    private var text = ""
    private var resumed = false
    private var question = ""
    private var part: ((String) -> Void)?
    private var done: ((Reply) -> Void)?
    private var lastUse = Date()

    static func forget() { UserDefaults.standard.removeObject(forKey: key) }

    static var claude: String? {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Stops the answer being written. The conversation itself is kept.
    func cancel() {
        guard done != nil else { return }
        done = nil
        part = nil
        quit()
    }

    func quit() {
        let p = proc
        proc = nil
        try? input?.close()
        input = nil
        if p?.isRunning == true { p?.terminate() }
    }

    /// Starts Claude ahead of time and keeps it running, so an answer takes a second and not five.
    @discardableResult
    func wake() -> Bool {
        lastUse = Date()
        if proc?.isRunning == true { return true }
        guard let bin = Brain.claude else { return false }
        // Its own git folder. If your home folder is a git repo, Claude Code would otherwise look through
        // all of it, and macOS would ask you about Photos, Desktop, Documents and so on.
        if !FileManager.default.fileExists(atPath: Brain.dir.appendingPathComponent(".git").path) {
            try? FileManager.default.createDirectory(at: Brain.dir, withIntermediateDirectories: true)
            let g = Process()
            g.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            g.arguments = ["init", "-q", Brain.dir.path]
            if (try? g.run()) != nil { g.waitUntilExit() }
        }
        let old = UserDefaults.standard.string(forKey: Brain.key)
        resumed = old != nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.currentDirectoryURL = Brain.dir
        // Only project settings: your hooks and plugins would slow every answer down.
        p.arguments = ["-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
                       "--include-partial-messages", "--model", "sonnet", "--effort", "low",
                       "--strict-mcp-config", "--setting-sources", "project",
                       "--append-system-prompt", Brain.manner, "--tools", "WebSearch,WebFetch",
                       "--allowedTools", "WebSearch,WebFetch"] + (old.map { ["--resume", $0] } ?? [])
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        p.qualityOfService = .userInitiated
        let i = Pipe(), o = Pipe()
        p.standardInput = i
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        o.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async {
                guard let self, self.proc === p else { return }
                d.isEmpty ? self.died() : self.took(d)
            }
        }
        guard (try? p.run()) != nil else { return false }
        proc = p
        input = i.fileHandleForWriting
        buf.removeAll()
        restLater()
        return true
    }

    private func restLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            guard let self, self.proc != nil else { return }
            if self.done == nil && Date().timeIntervalSince(self.lastUse) > 590 { self.quit() } else { self.restLater() }
        }
    }

    /// `part` gets each sentence as it is written, `done` the outcome. Both on the main queue.
    func ask(_ q: String, part: @escaping (String) -> Void, done: @escaping (Reply) -> Void) {
        guard Brain.claude != nil else { done(.failed("I cannot find Claude Code on this Mac, sir.")); return }
        guard wake() else { done(.failed("I could not start Claude Code, sir.")); return }
        question = q
        text = ""
        self.part = part
        self.done = done
        let m: [String: Any] = ["type": "user", "message": ["role": "user", "content": q]]
        guard var d = try? JSONSerialization.data(withJSONObject: m) else { return }
        d.append(0x0A)
        do { try input?.write(contentsOf: d) } catch { died() }
    }

    private func took(_ d: Data) {
        buf.append(d)
        while let nl = buf.firstIndex(of: 0x0A) {
            let line = buf.subdata(in: buf.startIndex..<nl)
            buf.removeSubrange(buf.startIndex...nl)
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            switch o["type"] as? String {
            case "stream_event":
                let e = o["event"] as? [String: Any]
                if e?["type"] as? String == "content_block_stop" { flush(all: true) }
                if let t = (e?["delta"] as? [String: Any])?["text"] as? String { text += t; flush(all: false) }
            case "result": finished(o)
            default: break
            }
        }
    }

    /// Hands over whole sentences as soon as there are any.
    private func flush(all: Bool) {
        while let r = text.range(of: "^[\\s\\S]{12,}?[.!?][\"')”]?\\s+|^[^\\n]+\\n+", options: .regularExpression) {
            part?(String(text[r]))
            text.removeSubrange(r)
        }
        if all && !text.isEmpty { part?(text); text = "" }
    }

    private func finished(_ o: [String: Any]) {
        guard let done else { return }
        lastUse = Date()
        let said = o["result"] as? String ?? ""
        if o["is_error"] as? Bool != true {
            flush(all: true)
            if let s = o["session_id"] as? String { UserDefaults.standard.set(s, forKey: Brain.key) }
            self.done = nil
            part = nil
            done(.answer(said))
            return
        }
        text = ""
        func fail(_ why: String) { self.done = nil; part = nil; quit(); done(.failed(why)) }
        if said.range(of: "log ?in|authenticate|OAuth", options: [.regularExpression, .caseInsensitive]) != nil {
            fail("You are signed out of Claude Code, sir. Open Terminal, run claude, and log in.")
        } else if said.range(of: "limit", options: .caseInsensitive) != nil {
            fail("You have reached your Claude usage limit, sir.")
        } else { died() }
    }

    /// Claude quit before answering. An old conversation that is gone does that, so try once with a new one.
    private func died() {
        quit()
        guard let done, let part else { return }
        self.done = nil
        self.part = nil
        if resumed {
            Brain.forget()
            ask(question, part: part, done: done)
        } else {
            talkLog.error("claude quit without answering")
            done(.failed("Something went wrong reaching Claude, sir."))
        }
    }
}

// MARK: - The key

/// A system-wide F5 that reports both press and release. Needs no permission.
final class HoldKey {
    var down: () -> Void = {}
    var up: () -> Void = {}
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    // On MacBooks a bare F5 is the Dictation key. This makes it send F5.
    private static let map = #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0xC000000CF,"HIDKeyboardModifierMappingDst":0x70000003E}]}"#

    private static func hidutil(_ args: [String]) -> String {
        let p = Process()
        let o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
        p.arguments = args
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let d = (try? o.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self)
    }

    /// Leaves the key map alone when you have one of your own; fn+F5 still works then.
    private static func remap(_ on: Bool) {
        let now = hidutil(["property", "--get", "UserKeyMapping"])
        let count = now.components(separatedBy: "HIDKeyboardModifierMappingSrc").count - 1
        let ours = count == 1 && now.contains("\(0xC000000CF as Int)")
        guard count == 0 || ours else { return }
        if on != ours { _ = hidutil(["property", "--set", on ? map : #"{"UserKeyMapping":[]}"#]) }
    }

    func set(_ on: Bool) {
        HoldKey.remap(on)
        if !on {
            if let r = ref { UnregisterEventHotKey(r) }
            ref = nil
            return
        }
        guard ref == nil else { return }
        if handler == nil {
            var kinds = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                         EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, e, me in
                guard let e, let me else { return noErr }
                let k = Unmanaged<HoldKey>.fromOpaque(me).takeUnretainedValue()
                if GetEventKind(e) == UInt32(kEventHotKeyPressed) { k.down() } else { k.up() }
                return noErr
            }, 2, &kinds, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let r = RegisterEventHotKey(UInt32(kVK_F5), 0, EventHotKeyID(signature: 0x4E46_4735, id: 1),
                                    GetApplicationEventTarget(), 0, &ref)
        if r != noErr { talkLog.error("F5 is taken by another app: \(r)") }
    }
}

// MARK: - Putting it together

final class Talk {
    var on = UserDefaults.standard.object(forKey: "talk") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(on, forKey: "talk")
            on ? start() : stop()
        }
    }
    var note: (String?) -> Void = { _ in }    // what the island shows
    var say: (String) -> Void = { _ in }
    var add: (String) -> Void = { _ in }      // the next sentence of an answer
    var finish: () -> Void = {}
    var work: (String?) -> Void = { _ in }    // the question while Claude thinks, then nil
    var ready: () -> Void = {}                // wake the voice
    var hush: () -> Void = {}

    private let key = HoldKey()
    private let brain = Brain()
    private var engine: AVAudioEngine?
    private var file: AVAudioFile?
    private var began = Date()
    private var held = false
    private var turn = 0
    private let wav = FileManager.default.temporaryDirectory.appendingPathComponent("forge-talk.caf")

    func start() {
        guard on else { return }
        key.down = { [weak self] in self?.press() }
        key.up = { [weak self] in self?.release() }
        key.set(true)
        Ears.warm()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { ok in talkLog.notice("microphone allowed: \(ok)") }
        }
    }

    func stop() {
        key.set(false)
        held = false
        quietMic()
        brain.cancel()
        brain.quit()
        note(nil)
    }

    func newConversation() {
        brain.cancel()
        brain.quit()
        Brain.forget()
    }

    private func press() {
        guard !held else { return }
        held = true
        turn += 1
        hush()
        work(nil)
        brain.cancel()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                if !ok { DispatchQueue.main.async { self?.say("I cannot hear you, sir. Please allow NotchForge to use the microphone in System Settings, under Privacy and Security.") } }
            }
            return
        }
        do {
            let e = AVAudioEngine()
            let f = e.inputNode.outputFormat(forBus: 0)
            guard f.sampleRate > 0, f.channelCount > 0 else { throw Ears.Unavailable() }
            let out = try AVAudioFile(forWriting: wav, settings: f.settings)
            e.inputNode.installTap(onBus: 0, bufferSize: 2048, format: f) { b, _ in try? out.write(from: b) }
            e.prepare()
            try e.start()
            engine = e
            file = out
            began = Date()
            NSSound(named: "Tink")?.play()
            note("Listening…")
            talkLog.notice("listening")
            brain.wake()
            ready()
            watchKey()
        } catch {
            talkLog.error("microphone failed")
            say("The microphone is not working, sir.")
        }
    }

    /// The mic must never stay on by accident. If macOS loses the release, notice the key is up;
    /// and stop after a minute whatever happens.
    private func watchKey() {
        let t = turn
        var seenDown = false
        var ups = 0
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self, self.held, t == self.turn else { timer.invalidate(); return }
            let down = CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_F5))
            if down { seenDown = true; ups = 0 } else { ups += 1 }
            let long = Date().timeIntervalSince(self.began) > 60
            if long || (seenDown && ups >= 3) {
                timer.invalidate()
                talkLog.notice("stopped without a key release")
                self.release()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func quietMic() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        file = nil   // closes it
    }

    private func release() {
        guard held else { return }
        held = false
        guard engine != nil else { return }
        let t = turn
        let long = Date().timeIntervalSince(began) > 0.35
        // a moment more, so the last word isn't clipped
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, t == self.turn else { return }
            self.quietMic()
            guard long else {   // a tap: say how it works, briefly
                self.note("Hold F5 while you talk")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { if t == self.turn { self.note(nil) } }
                return
            }
            self.note("One moment…")
            self.hear(t)
        }
    }

    private func hear(_ t: Int) {
        let url = wav
        Task {
            var text = ""
            var broken = false
            do { text = try await Ears.transcribe(url) } catch { broken = true }
            try? FileManager.default.removeItem(at: url)
            await MainActor.run { [text, broken] in
                guard t == self.turn else { return }
                self.note(nil)
                talkLog.notice("heard \(text.count) characters")
                if broken { self.say("Speech recognition is not available, sir."); return }
                if text.isEmpty { self.say("I did not catch that, sir."); return }
                self.work(text)
                var first = true
                self.brain.ask(text, part: { s in
                    guard t == self.turn else { return }
                    if first { first = false; talkLog.notice("answering") }
                    self.add(s)
                }, done: { r in
                    guard t == self.turn else { return }
                    self.work(nil)
                    self.finish()
                    if case .failed(let why) = r { self.say(why) }
                })
            }
        }
    }
}
