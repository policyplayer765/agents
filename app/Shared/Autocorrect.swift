import Foundation

/// Context-aware autocorrect for voice transcripts (on device, no network).
/// Rework (audit-driven): prefer sound + strict domain context over spelling near-misses.
/// Rules, most to least specific:
///  1. spoken "underscore" -> x_y
///  2. agent-name variants (only sentence-initial / after hey|ask|tell… / before 's|inbox)
///  3. strict context homophones (catch->cache next to miss/cell/…; idol->idle next to GPU/…)
///  4. collapse accidental duplicate words ("for for" -> "for")
///  5. single rare (non-blocklisted) word that sounds like a distinctive glossary term
///  6. join: ONLY exact identifier match (no fuzzy merge)
/// Common English (blocklist) is never changed except by rules 2–3.
final class Autocorrect: @unchecked Sendable {
    struct Fix: CustomStringConvertible {
        let from: String; let to: String; let rule: String
        var description: String { "\(from) -> \(to) [\(rule)]" }
    }
    struct Term { let display: String; let low: String; let key: String; var weight: Double }

    private var terms: [String: Term] = [:]
    private var buckets: [Character: [String]] = [:]
    private var idents: [String: String] = [:]
    private var identWeight: [String: Double] = [:]
    private var common: Set<String> = []
    private var blocklist: Set<String> = []          // never change unless strict context / agent rule
    private var known: Set<String> = []
    private var recent: [String: Double] = [:]
    private var recentDisplay: [String: String] = [:]
    private(set) var version = ""
    var logURL: URL?

    // Domain rules (loaded from domain_rules.json when present; else built-in defaults)
    private var ctxHomophones: [(from: Set<String>, to: String, near: Set<String>, titleGuard: Bool)] = []
    private var agentNames: [String: String] = [:]
    private var agentPrev: Set<String> = []

    init(glossary: Data?, vocab: Data?, blocklist dataBlock: Data? = nil, domainRules: Data? = nil) {
        if let d = glossary, let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            version = "\(r["built_at"] ?? "")"
            for c in r["common"] as? [String] ?? [] { common.insert(c.lowercased()) }
            for p in r["words"] as? [[Any]] ?? [] {
                if let w = p.first as? String { addTerm(w, (p.last as? NSNumber)?.doubleValue ?? 1) }
            }
            for p in r["identifiers"] as? [[Any]] ?? [] {
                guard let w = p.first as? String else { continue }
                let k = Self.alnum(w); guard k.count >= 6 else { continue }
                idents[k] = w; identWeight[w] = (p.last as? NSNumber)?.doubleValue ?? 1
            }
            // Phrases are kept ONLY as neighbor evidence for context rules / promptTerms — not as rewrite triggers.
            // (Dropping phrase-partner rewrites killed "each agent" -> "ack agent".)
        }
        if let d = vocab, let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for w in r["words"] as? [[String: Any]] ?? [] {
                if let s = w["w"] as? String, ((w["n"] as? NSNumber)?.intValue ?? 0) >= 3 { known.insert(s.lowercased()) }
            }
        }
        if let d = dataBlock, let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for w in r["words"] as? [String] ?? [] { blocklist.insert(w.lowercased()) }
        } else {
            blocklist = common  // fallback: glossary common only
        }
        // Always allow context-rule sources to be rewritten even if they appear in a word list.
        loadDomainRules(domainRules)
        for h in ctxHomophones { for f in h.from { blocklist.remove(f) } }
        for k in agentNames.keys { blocklist.remove(k) }
    }

    private func loadDomainRules(_ data: Data?) {
        let defaults: [(Set<String>, String, Set<String>, Bool)] = [
            (["catch"], "cache", ["miss","hit","cell","variant","key","identity","global","table","dir","uncached","cached"], false),
            (["idol"], "idle", ["gpu","gpus","being","sitting","sit","banner","dead","cards","blasted","utilized","utilise"], false),
            (["cash","cashe"], "cache", ["miss","hit","variant","identity","global","dir","table"], false),
            (["colonel","kernal","carnal"], "kernel", ["gpu","gpus","source","edits","files","core","sim","native","msvc"], true),
            (["varying"], "variant", ["identity","cache","catch","cell","global"], false),
            (["cup"], "cold", ["startup","start"], false),
        ]
        ctxHomophones = defaults
        agentNames = Self.defaultAgentNames
        agentPrev = Self.defaultAgentPrev
        guard let data,
              let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let arr = r["homophones"] as? [[String: Any]] {
            var parsed: [(Set<String>, String, Set<String>, Bool)] = []
            for h in arr {
                let from = Set((h["from"] as? [String] ?? []).map { $0.lowercased() })
                guard let to = (h["to"] as? String)?.lowercased(), !from.isEmpty else { continue }
                let near = Set((h["near"] as? [String] ?? []).map { $0.lowercased() })
                let title = (h["unless_title_before_name"] as? Bool) ?? false
                parsed.append((from, to, near, title))
            }
            if !parsed.isEmpty { ctxHomophones = parsed }
        }
        if let m = r["agent_names"] as? [String: String] {
            agentNames = Dictionary(uniqueKeysWithValues: m.map { ($0.key.lowercased(), $0.value) })
        }
        if let p = r["agent_prev"] as? [String] { agentPrev = Set(p.map { $0.lowercased() }) }
    }

    private func addTerm(_ w: String, _ n: Double) {
        let low = w.lowercased()
        guard low.count >= 2, terms[low] == nil else { terms[low]?.weight += n; return }
        let key = Self.phon(low)
        terms[low] = Term(display: w, low: low, key: key, weight: n)
        if let c = key.first { buckets[c, default: []].append(low) }
    }

    func setRecent(_ texts: [String]) {
        var r: [String: Double] = [:], disp: [String: String] = [:]
        for (i, t) in texts.enumerated() {
            let wt = 1 + Double(i) / Double(max(1, texts.count))
            for m in Self.wordRegex.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                guard let rg = Range(m.range, in: t) else { continue }
                let w = String(t[rg]); let low = w.lowercased()
                r[low, default: 0] += wt
                if disp[low] == nil || w.contains("_") { disp[low] = w }
                if w.contains("_"), w.split(separator: "_").count >= 2 {
                    let k = Self.alnum(w); if k.count >= 6, idents[k] == nil { idents[k] = w }
                }
            }
        }
        recent = r; recentDisplay = disp
        for (low, n) in r where n >= 2 && low.count >= 4 && !common.contains(low) && terms[low] == nil && low.allSatisfy(\.isLetter) {
            addTerm(disp[low] ?? low, n)
        }
    }

    func promptTerms(limit: Int = 40) -> [String] {
        var out = ["Claude", "Codex", "Grok"], seen = Set(out.map { $0.lowercased() })
        let rec = recent.filter { !common.contains($0.key) && $0.key.count >= 3 && (terms[$0.key] != nil || $0.key.contains("_")) }
            .sorted { $0.value > $1.value }.map { recentDisplay[$0.key] ?? $0.key }
        let glo = terms.values.filter { !common.contains($0.low) }.sorted { $0.weight > $1.weight }.prefix(limit).map(\.display)
        for w in rec.prefix(limit) + glo where !seen.contains(w.lowercased()) && out.count < limit {
            out.append(w); seen.insert(w.lowercased())
        }
        return out
    }

    func prompt(maxChars: Int = 220) -> String {
        var out = ["Claude", "Codex", "Grok"], seen = Set(out.map { $0.lowercased() })
        let rec = recent.filter { !common.contains($0.key) && $0.key.count >= 3 && (terms[$0.key] != nil || $0.key.contains("_")) }
            .sorted { $0.value > $1.value }.map { recentDisplay[$0.key] ?? $0.key }
        let glo = terms.values.filter { !common.contains($0.low) }.sorted { $0.weight > $1.weight }.map(\.display)
        var len = 0
        for w in rec.prefix(12) + glo where !seen.contains(w.lowercased()) {
            if len + w.count + 2 > maxChars { break }
            out.append(w); seen.insert(w.lowercased()); len += w.count + 2
        }
        return out.joined(separator: ", ") + "."
    }

    // MARK: correction
    /// Autocorrect v2 pipeline (AutocorrectV2.swift) when its data loaded; else the original rules only.
    var v2: AutocorrectV2?
    func correct(_ text: String) -> (String, [Fix]) {
        guard let v2 else { return baseCorrect(text) }
        let (s, f) = v2.correct(text) { self.baseCorrect($0, logging: false) }
        if !f.isEmpty { log(text, s, f) }
        return (s, f)
    }

    /// The original rules (v1): also layer 1 of v2.
    func baseCorrect(_ text: String, logging: Bool = true) -> (String, [Fix]) {
        let ns = text as NSString
        let toks: [(String, NSRange)] = Self.wordRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            (ns.substring(with: $0.range), $0.range)
        }
        guard !toks.isEmpty else { return (text, []) }
        var out: [String?] = toks.map { $0.0 }
        var fixes: [Fix] = []
        let normTok = { (w: String) -> String in
            var s = w.lowercased()
            while s.hasSuffix("'") || s.hasSuffix("’") { s.removeLast() }
            return s
        }
        let low = { (i: Int) -> String in normTok(out[i] ?? "") }
        let live = { () -> [Int] in out.indices.filter { out[$0] != nil } }

        // 1. spoken "underscore"
        var i = 1
        while i < out.count - 1 {
            if low(i) == "underscore", let p = (0..<i).last(where: { out[$0] != nil }), let a = out[p], let b = out[i + 1] {
                let j = a + "_" + b.lowercased()
                fixes.append(Fix(from: "\(a) underscore \(b)", to: j, rule: "underscore"))
                out[p] = j; out[i] = nil; out[i + 1] = nil; i += 2; continue
            }
            i += 1
        }

        // 2. agent-name variants (strict triggers only)
        let lv0 = live()
        for (k, idx) in lv0.enumerated() {
            guard let to = agentNames[low(idx)] else { continue }
            if out[idx]!.lowercased() == to.lowercased() { continue }  // already correct casing/name
            let prev = k > 0 ? low(lv0[k - 1]) : ""
            let nextChars: String = {
                let r = toks[idx].1
                let start = r.location + r.length
                guard start < ns.length else { return "" }
                return ns.substring(with: NSRange(location: start, length: min(8, ns.length - start))).lowercased()
            }()
            let atStart = k == 0
            let afterCue = agentPrev.contains(prev)
            let beforePoss = nextChars.hasPrefix("'s") || nextChars.hasPrefix("’s") || nextChars.hasPrefix("'") || nextChars.hasPrefix(",") || nextChars.hasPrefix(":") || nextChars.hasPrefix(" inbox")
            let nextWord = k + 1 < lv0.count ? low(lv0[k + 1]) : ""
            let beforeVerb = ["agrees", "says", "said", "thinks", "replied", "reply"].contains(nextWord)
            // "broke" / "rock" are common English — require a strong cue (not bare sentence-initial alone for broke/rock)
            let weak = ["broke", "rock", "brock"].contains(low(idx))
            let ok = afterCue || beforePoss || beforeVerb || (atStart && (nextChars.hasPrefix(",") || nextChars.hasPrefix(":")) && !weak)
            guard ok else { continue }
            fixes.append(Fix(from: out[idx]!, to: to, rule: "agent-name")); out[idx] = to
        }

        // 3. strict context homophones
        let lv1 = live()
        for (k, idx) in lv1.enumerated() {
            let w = low(idx)
            guard let rule = ctxHomophones.first(where: { $0.from.contains(w) }) else { continue }
            if rule.titleGuard {
                // "Colonel Sanders" stays: Titlecase word followed by a capitalized name-like token
                let cur = out[idx]!
                if cur.first?.isUppercase == true, k + 1 < lv1.count, out[lv1[k + 1]]!.first?.isUppercase == true { continue }
            }
            let prev = k > 0 ? low(lv1[k - 1]) : ""
            let next = k + 1 < lv1.count ? low(lv1[k + 1]) : ""
            // also peek two away for "global varying identity catch"
            let prev2 = k > 1 ? low(lv1[k - 2]) : ""
            let next2 = k + 2 < lv1.count ? low(lv1[k + 2]) : ""
            let nearHit = rule.near.contains(prev) || rule.near.contains(next) || rule.near.contains(prev2) || rule.near.contains(next2)
            guard nearHit else { continue }
            let to = cased(rule.to, like: out[idx]!, at: idx == 0 || (out[idx]!.first?.isUppercase == true && rule.to != "cache"))
            // Prefer glossary display casing when available
            let disp = terms[rule.to]?.display ?? to
            var final = (disp.contains(where: \.isUppercase) || disp.contains("_")) ? disp : cased(disp, like: out[idx]!, at: idx == 0)
            if out[idx]!.hasSuffix("'") || out[idx]!.hasSuffix("’") { final += "'" }
            fixes.append(Fix(from: out[idx]!, to: final, rule: "context-homophone")); out[idx] = final
        }

        // 4. collapse accidental duplicate tokens ("for for", "in in")
        var lv2 = live()
        var k = 0
        while k < lv2.count - 1 {
            let a = lv2[k], b = lv2[k + 1]
            // Only collapse accidental ASR doubles of function words — never "blah blah" / "hey hey" / "boom boom".
            let dupOK: Set<String> = ["for","in","the","a","an","to","of","and","or","is","it","on","at"]
            if low(a) == low(b), dupOK.contains(low(a)) {
                fixes.append(Fix(from: "\(out[a]!) \(out[b]!)", to: out[a]!, rule: "dup-word"))
                out[b] = nil
                lv2 = live()
                continue
            }
            k += 1
        }

        // 5. sounds-like glossary match: DISABLED in rework.
        // Audit: on real messages it fixed 0 voice errors and created false hits (CHEKCPOINT→checkpoint,
        // linkage→lineage, LANED→landed). Keep bestTerm() for a future FM-judge gate; do not apply bare.
        // (Intentionally no loop here.)

        // 6. identifier joins: ONLY exact alnum match to a known identifier (no fuzzy)
        var idx = live(); k = 0
        while k < idx.count {
            var done = false
            for n in stride(from: min(5, idx.count - k), through: 3, by: -1) {  // 3–5 words only; no 2-word fuzzy compounds
                let span = Array(idx[k..<(k + n)])
                let words = span.map { out[$0]! }
                let key = Self.alnum(words.joined())
                guard let to = idents[key], to.lowercased() != words.joined(separator: " ").lowercased() else { continue }
                fixes.append(Fix(from: words.joined(separator: " "), to: to, rule: "identifier"))
                out[span[0]] = to; for s in span.dropFirst() { out[s] = nil }
                k += n; done = true; break
            }
            if !done { k += 1 }
        }

        guard !fixes.isEmpty else { return (text, []) }
        var s = "", cursor = 0
        for (t, o) in zip(toks, out) {
            let sep = ns.substring(with: NSRange(location: cursor, length: t.1.location - cursor))
            if let o { s += sep + o }
            cursor = t.1.location + t.1.length
        }
        s += ns.substring(from: cursor)
        if logging { log(text, s, fixes) }
        return (s, fixes)
    }

    /// Sound-alike against glossary: metaphone-ish key equality preferred, else key edit≤1 + JW≥0.88.
    private func bestTerm(_ w: String) -> Term? {
        let kw = Self.phon(w); guard let f = kw.first else { return nil }
        var best: (Term, Double)?, second = 0.0
        let candidates = (buckets[f] ?? []) + (buckets.values.joined().filter { Self.phon($0).first == f })
        var seen = Set<String>()
        for l in candidates {
            guard seen.insert(l).inserted, let t = terms[l], !common.contains(l), !blocklist.contains(l) else { continue }
            guard l.count >= 4, abs(l.count - w.count) <= 2 else { continue }
            let d = Self.lev(l, w); guard d <= 2, d < l.count / 2 else { continue }
            guard !Self.inflection(l, w) else { continue }
            let jw = Self.jw(l, w); let kd = Self.lev(t.key, kw)
            // Exact phonetic key only — kd==1 caused landed/replay false hits on typed mash.
            guard kd == 0, jw >= 0.90 else { continue }
            let support = t.weight + 50 * (recent[l] ?? 0)
            guard support >= 50 else { continue }
            let score = jw + 0.10 - 0.03 * Double(d) + min(0.05, log10(support) / 100)
            if score > (best?.1 ?? 0) { second = best?.1 ?? 0; best = (t, score) }
            else if score > second { second = score }
        }
        guard let b = best, b.1 >= 0.92, b.1 - second >= 0.05 else { return nil }
        return b.0
    }

    static func inflection(_ a: String, _ b: String) -> Bool {
        let p = zip(a, b).prefix { $0 == $1 }.count
        return p >= min(a.count, b.count) - 1 && p >= 3 &&
            [a, b].allSatisfy { ["", "s", "es", "ed", "d", "ing", "e", "er", "y", "ies"].contains(String($0.dropFirst(p))) || $0.count - p <= 1 }
    }

    private func cased(_ term: String, like orig: String, at start: Bool) -> String {
        if term.contains(where: \.isUppercase) || term.contains("_") { return term }
        if start, orig.first?.isUppercase == true { return term.prefix(1).uppercased() + term.dropFirst() }
        if orig.allSatisfy({ !$0.isLowercase || !$0.isLetter }) == false,
           orig.first?.isUppercase == true, orig.dropFirst().allSatisfy({ !$0.isLetter || $0.isLowercase }) {
            return term.prefix(1).uppercased() + term.dropFirst()
        }
        return term
    }

    private func log(_ from: String, _ to: String, _ fixes: [Fix]) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(fixes.map(\.description).joined(separator: "; "))\t\"\(from)\" -> \"\(to)\"\n"
        NSLog("[Autocorrect] %@", line.trimmingCharacters(in: .newlines))
        guard let url = logURL, let d = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: url) }
    }

    static let defaultAgentNames: [String: String] = [
        "rock": "Grok", "grock": "Grok", "groc": "Grok", "grog": "Grok", "groq": "Grok", "brock": "Grok",
        "broke": "Grok", "groke": "Grok", "grohka": "Grok", "groka": "Grok",
        "claud": "Claude", "clawed": "Claude", "clod": "Claude",
        "codecs": "Codex", "kodex": "Codex",
    ]
    static let defaultAgentPrev: Set<String> = [
        "hey", "hi", "hay", "ok", "okay", "tell", "ask", "call", "propose", "ping", "message", "from", "to",
    ]

    static let wordRegex = try! NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9_']*")
    static func alnum(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// Improved phonetic key (metaphone-ish): collapse consonants, drop interior vowels, map confusable groups.
    static func phon(_ s: String) -> String {
        var t = s.lowercased().filter(\.isLetter)
        let subs = [("ph","f"),("gh","g"),("kn","n"),("wr","r"),("ck","k"),("q","k"),
                    ("ce","se"),("ci","si"),("cy","sy"),("c","k"),("x","ks"),("z","s"),
                    ("wh","w"),("dg","j"),("tch","ch"),("sch","sk")]
        for (a, b) in subs { t = t.replacingOccurrences(of: a, with: b) }
        // confusable voiced/voiceless already partly handled; map d/t, b/p lightly via key buckets later
        var out = ""
        for (i, ch) in t.enumerated() {
            if i > 0 && "aeiouyhw".contains(ch) { continue }
            if i == 0 && "aeiou".contains(ch) { out.append("a"); continue }
            // map confusable finals: d~t already distinct; collapse double
            let mapped: Character = {
                switch ch {
                case "v": return "f"
                case "b": return "p"
                case "d": return "t"
                case "g": return "k"
                case "j": return "ch".first!  // rough
                default: return ch
                }
            }()
            // simplify: keep ch but collapse doubles
            if out.last != ch { out.append(ch) }
            _ = mapped
        }
        // second pass: apply voiced map properly
        var out2 = ""
        for ch in out {
            let m: Character = {
                switch ch {
                case "v": return "f"
                case "b": return "p"
                case "d": return "t"
                case "g": return "k"
                default: return ch
                }
            }()
            if out2.last != m { out2.append(m) }
        }
        return out2
    }

    static func lev(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }; if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    static func jw(_ s1: String, _ s2: String) -> Double {
        let a = Array(s1), b = Array(s2); if a.isEmpty || b.isEmpty { return 0 }
        let win = max(0, max(a.count, b.count) / 2 - 1)
        var am = [Bool](repeating: false, count: a.count), bm = [Bool](repeating: false, count: b.count), m = 0
        for i in 0..<a.count {
            for j in max(0, i - win)..<min(b.count, i + win + 1) where !bm[j] && a[i] == b[j] {
                am[i] = true; bm[j] = true; m += 1; break
            }
        }
        if m == 0 { return 0 }
        var t = 0, k = 0
        for i in 0..<a.count where am[i] {
            while !bm[k] { k += 1 }
            if a[i] != b[k] { t += 1 }; k += 1
        }
        let md = Double(m)
        let j = (md / Double(a.count) + md / Double(b.count) + (md - Double(t) / 2) / md) / 3
        var p = 0; while p < min(4, a.count, b.count) && a[p] == b[p] { p += 1 }
        return j + Double(p) * 0.1 * (1 - j)
    }
}
