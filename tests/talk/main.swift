import Foundation
// Speech file -> text -> Claude -> spoken by George. Usage: talk <audio file>
let v = Voice()
Task {
    let t0 = Date()
    let text = try await Ears.transcribe(URL(fileURLWithPath: CommandLine.arguments[1]))
    print("heard (\(Int(Date().timeIntervalSince(t0) * 1000)) ms): \(text)")
    DispatchQueue.main.async {
        v.wakeEarly()
        let b = Brain()
        b.wake()
        func ask(_ q: String, _ then: @escaping () -> Void) {
            let t1 = Date()
            var first = true
            b.ask(q, part: { s in
                if first { first = false; print("first words after \(Int(Date().timeIntervalSince(t1) * 1000)) ms") }
                v.add(s, sid: "t")
            }, done: { r in
                print("\(Int(Date().timeIntervalSince(t1) * 1000)) ms: \(r)")
                v.finish()
                DispatchQueue.main.asyncAfter(deadline: .now() + 9, execute: then)
            })
        }
        ask(text) { ask("And what would Tony Stark say about it?") { _ = b; exit(0) } }
    }
}
dispatchMain()
