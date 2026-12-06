import Foundation
// Offline test: ./actest <projectId> cases.txt   (glossary_base + glossary_<projectId> if it exists; nothing else)
let R = NSHomeDirectory() + "/AgentsApp/Resources/"
func load(_ n: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: R + n + ".json")) }
let pid = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Project Session"
let own = load("glossary_" + pid)
let ac = Autocorrect(glossaries: [load("glossary_base"), own].compactMap { $0 }, vocab: load("vocab"))
let cases = CommandLine.arguments.count > 2 ? try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n").map(String.init) : []
print("== project \(pid): \(own == nil ? "no own glossary, base only" : "own glossary + base") | \(ac.version)")
print("prompt terms:", ac.promptTerms(limit: 12).joined(separator: ", "))
var worst = 0.0
for c in cases {
    let t0 = Date(); let (s, f) = ac.correct(c); let ms = Date().timeIntervalSince(t0) * 1000; worst = max(worst, ms)
    print(String(format: "%5.2f ms | %@\n         -> %@  %@", ms, c, s, f.isEmpty ? "(unchanged)" : f.map(\.description).joined(separator: "; ")))
}
print(String(format: "worst %.2f ms", worst))
