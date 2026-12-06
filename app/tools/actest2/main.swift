import Foundation
// Offline harness for Autocorrect v2 (AutocorrectV2.swift), reproducing the Python lab's fair (leave-one-message-out) run.
//   swiftc -O ../../Shared/Autocorrect.swift ../../Shared/AutocorrectV2.swift main.swift -o actest2
//   ./actest2 <labDir> <out.json>                 LOO: typo table + corpus rebuilt without the held-out message
//   ./actest2 <labDir> <out.json> --insample      everything learned from all messages (not a fair score)
//   ./actest2 <labDir> - --export <personal.json> write the shipped table (Resources/autocorrect_personal.json)
// Score: python3 <labDir>/score_swift.py <out.json>   (the lab's eval.py; prints voice/typing fixed + wrong changes)
let args = CommandLine.arguments
let lab = args[1], outPath = args[2]
let insample = args.contains("--insample")
let exportPath: String? = args.firstIndex(of: "--export").map { args[$0 + 1] }
func d(_ p: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: lab + "/" + p)) }
func cur(_ n: String) -> Data? { d("current/" + n + ".json") }
func arr(_ p: String) -> [[String: Any]] { try! JSONSerialization.jsonObject(with: d(p)!) as! [[String: Any]] }
let M: [(Int, String)] = arr("messages_218.json").map { ($0["i"] as! Int, $0["text"] as! String) }
let labels = arr("gold_labels_220.json").map { ACLabel(i: $0["i"] as! Int, from: "\($0["from"]!)", to: "\($0["to"]!)", sure: ($0["conf"] as? String) == "sure") }
let B = arr("baseline_current_outputs_218.json")
func merge(_ parts: [Data]) -> Data? {
    var out: [String: Any] = ["words": [Any](), "identifiers": [Any](), "phrases": [Any](), "common": [Any]()]
    for d in parts { guard let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
        for k in ["words", "identifiers", "phrases", "common"] { out[k] = (out[k] as? [Any] ?? []) + (r[k] as? [Any] ?? []) } }
    return try? JSONSerialization.data(withJSONObject: out)
}
let base = Autocorrect(glossary: merge([cur("glossary_base"), cur("glossary_Project Session")].compactMap { $0 }), vocab: cur("vocab"),
                       blocklist: cur("english_blocklist"), domainRules: cur("domain_rules"))
let t0 = Date()
let wiki = try? String(contentsOfFile: lab + "/v2/data/english_wikipedia.txt", encoding: .utf8)
let tv = try? String(contentsOfFile: lab + "/v2/data/us_tv_and_film.txt", encoding: .utf8)
let lex0 = ACLexicon(base: cur("glossary_base"), proj: cur("glossary_Project Session"), vocab: cur("vocab"), blocklist: cur("english_blocklist"), wiki: wiki, tv: tv)
let t1 = Date()
let shared = ACIndex(Array(lex0.logp.keys) + Array(acContractions.keys))
let t2 = Date()
print(String(format: "lexicon %.0f ms (%d words), index %.0f ms (%d words)", t1.timeIntervalSince(t0) * 1000, lex0.logp.count, t2.timeIntervalSince(t1) * 1000, shared.words.count))

func corpus(_ train: Set<Int>) -> (uni: [String: Int], bg: [String: Int], exclude: Set<String>) {
    let exclude = Set(labels.filter { train.contains($0.i) && !$0.from.contains(" ") }.map { $0.from.lowercased() })
    let c = ACLexicon.corpusCounts(M.filter { train.contains($0.0) }.map(\.1))
    return (c.uni, c.bigrams, exclude)
}
func build(_ train: Set<Int>) -> AutocorrectV2 {
    var lex = lex0
    let c = corpus(train)
    lex.addCorpus(uni: c.uni, bigrams: c.bg, exclude: c.exclude)
    let extra = ACIndex(Array(lex.logp.keys), excluding: shared.wordSet)
    let pers = ACPersonal.build(labels: labels, messages: M, lex: lex, train: train)
    return AutocorrectV2(lex: lex, index: ACCandidates(parts: [shared, extra]), personal: pers)
}

if let ep = exportPath {
    let all = Set(M.map(\.0))
    var lex = lex0
    let c = corpus(all)
    lex.addCorpus(uni: c.uni, bigrams: c.bg, exclude: c.exclude)
    let pers = ACPersonal.build(labels: labels, messages: M, lex: lex, train: all)
    // never ship the unmasked slur variants that occur in a few messages (any "igg" token that is not ranked English)
    func shippable(_ w: String) -> Bool {
        let l = w.lowercased()
        if l.contains("slurword") || l.contains("insultword") { return false }
        return !(["igg", "gger", "ngg"].contains { l.contains($0) } && lex0.rank[l] == nil)
    }
    let uni = c.uni.filter { $0.value >= 3 && PyS.len($0.key) >= 3 && !c.exclude.contains($0.key) && shippable($0.key) }
    let bgs: [[Any]] = c.bg.compactMap { k, n in
        let p = k.components(separatedBy: "\u{1F}"); return p.count == 2 && shippable(p[0]) && shippable(p[1]) ? [p[0], p[1], n] : nil
    }.sorted { "\($0[0]) \($0[1])" < "\($1[0]) \($1[1])" }
    // masked lab tokens (slurword/insultword) and the unmasked variants they stand for are never shipped
    func clean(_ s: String) -> Bool { let l = s.lowercased(); return !l.contains("slurword") && !l.contains("insultword") && PyS.split(l).allSatisfy(shippable) }
    // a real word (ranked English, blocklist or agent vocabulary) remapped on the strength of ONE label is too risky to ship
    var nLab: [String: Int] = [:]
    for g in labels where g.sure { nLab[PyS.strip(g.from).lowercased(), default: 0] += 1 }
    func realWord(_ k: String) -> Bool { (lex0.rank[k] ?? 1_000_000) < 30000 || lex0.blocklist.contains(k) || (lex0.vocabN[k] ?? 0) >= 3 }
    let dropped = pers.single.filter { !clean($0.key) || !clean($0.value) || (realWord($0.key) && (nLab[$0.key] ?? 0) <= 1) }
    print("single-token entries not shipped:", dropped.count)
    let single = pers.single.filter { dropped[$0.key] == nil }
    let phr = pers.phrases.filter { clean($0.0) && clean($0.1) }.map { [$0.0, $0.1] }
    let o: [String: Any] = ["about": "Autocorrect v2 personal table, learned from 218 labelled messages (actest2 --export)",
                            "single": single, "phrases": phr, "uni": uni, "bigrams": bgs, "exclude": [String]()]
    try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]).write(to: URL(fileURLWithPath: ep))
    print("exported", ep, "single", single.count, "phrases", phr.count, "uni", uni.count, "bigrams", bgs.count)
    exit(0)
}

var out: [[String: Any]] = []
var ms: [Double] = []
let tb = Date()
let full = insample ? build(Set(M.map(\.0))) : nil
for (idx, _) in M.enumerated() {
    let i = M[idx].0
    let c = full ?? build(Set(M.map(\.0)).subtracting([i]))
    let inp = B[idx]["in"] as! String
    let s0 = Date()
    let (o, f) = c.correct(inp) { base.baseCorrect($0, logging: false) }
    ms.append(Date().timeIntervalSince(s0) * 1000)
    out.append(["i": i, "in": inp, "out": o, "fixes": f.map(\.description)])
}
let sorted = ms.sorted()
print(String(format: "%@: %d messages, build+run %.1f s | correct(): median %.3f ms, mean %.3f ms, p90 %.3f ms, max %.3f ms",
             insample ? "IN-SAMPLE" : "LOO", out.count, Date().timeIntervalSince(tb), sorted[sorted.count / 2], ms.reduce(0, +) / Double(ms.count),
             sorted[Int(Double(sorted.count) * 0.9)], sorted.last!))
try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted]).write(to: URL(fileURLWithPath: outPath))
