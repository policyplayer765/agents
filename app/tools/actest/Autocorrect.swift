import Foundation

/// Context-aware autocorrect for voice transcripts (on device, no network).
/// Vocabulary = bundled glossary.json (AGENTS.md + repo identifiers/module names + recent agent chat, built by
/// tools/build_glossary.py) + live recent agent messages (setRecent). Rules, most to least specific:
///  1. "x underscore y" -> x_y
///  2. phrase: one word of a known pair sounds like the glossary word ("series sell" -> "series cell"); the only rule
///     allowed to change a normal English word, because the neighbouring word is the strong context
///  3. single word: a rare/unknown word that sounds like a distinctive glossary term ("Parry" -> "parity");
///     common English words, words agents use themselves and glossary words are never touched
///  4. join: 3-5 spoken words that spell an identifier ("asset life cycle proof" -> asset_lifecycle_proof), or two
///     that spell a distinctive glossary word ("back test" -> simulation)
/// Every change is logged (original -> fixed) to Application Support/autocorrect.log for tuning.
final class Autocorrect: @unchecked Sendable {   // built off the main actor at warm-up, then used on the main actor only
    struct Fix: CustomStringConvertible { let from: String; let to: String; let rule: String
        var description: String { "\(from) -> \(to) [\(rule)]" } }
    struct Term { let display: String; let low: String; let key: String; var weight: Double }

    private var terms: [String: Term] = [:]               // lowercase -> term (single words)
    private var buckets: [Character: [String]] = [:]      // phonetic first char -> lowercase terms
    private var idents: [String: String] = [:]            // letters+digits only -> identifier
    private var identWeight: [String: Double] = [:]
    private var leftOf: [String: Set<String>] = [:]       // b -> {a} for phrase "a b"
    private var rightOf: [String: Set<String>] = [:]      // a -> {b}
    private var phraseSet: Set<String> = []
    private var common: Set<String> = []
    private var known: Set<String> = []                   // words agents use themselves (never "corrected")
    private var recent: [String: Double] = [:]            // lowercase -> count in recent agent messages
    private var recentDisplay: [String: String] = [:]
    private(set) var version = ""
    var logURL: URL?

    /// glossaries: the shared base (agent/tool words + common English) and, if the project has one, its own file.
    /// Terms come only from these, plus setRecent (that project's own recent chat).
    init(glossaries: [Data], vocab: Data?) {
        for d in glossaries {
            guard let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            version += (version.isEmpty ? "" : " + ") + "\(r["project"] ?? "?")@\(r["built_at"] ?? "")"
            for c in r["common"] as? [String] ?? [] { common.insert(c) }
            for p in r["words"] as? [[Any]] ?? [] { if let w = p.first as? String { addTerm(w, (p.last as? NSNumber)?.doubleValue ?? 1) } }
            for p in r["identifiers"] as? [[Any]] ?? [] {
                guard let w = p.first as? String else { continue }
                let k = Self.alnum(w); guard k.count >= 6 else { continue }
                idents[k] = w; identWeight[w] = (p.last as? NSNumber)?.doubleValue ?? 1
            }
            for p in r["phrases"] as? [[Any]] ?? [] {
                guard let s = p.first as? String else { continue }
                let ws = s.lowercased().split(separator: " ").map(String.init); guard ws.count == 2 else { continue }
                phraseSet.insert(s.lowercased()); leftOf[ws[1], default: []].insert(ws[0]); rightOf[ws[0], default: []].insert(ws[1])
            }
        }
        if let d = vocab, let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for w in r["words"] as? [[String: Any]] ?? [] {
                if let s = w["w"] as? String, ((w["n"] as? NSNumber)?.intValue ?? 0) >= 3 { known.insert(s.lowercased()) }
            }
        }
    }

    private func addTerm(_ w: String, _ n: Double) {
        let low = w.lowercased()
        guard low.count >= 2, terms[low] == nil else { terms[low]?.weight += n; return }
        let key = Self.phon(low)
        terms[low] = Term(display: w, low: low, key: key, weight: n)
        if let c = key.first { buckets[c, default: []].append(low) }
    }

    /// Recent agent-authored messages (newest last). Distinctive words in them weigh more and become terms.
    func setRecent(_ texts: [String]) {
        var r: [String: Double] = [:], disp: [String: String] = [:]
        for (i, t) in texts.enumerated() {
            let wt = 1 + Double(i) / Double(max(1, texts.count))       // newer counts up to 2x
            for m in Self.wordRegex.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                guard let rg = Range(m.range, in: t) else { continue }
                let w = String(t[rg]); let low = w.lowercased()
                r[low, default: 0] += wt
                if disp[low] == nil || w.contains("_") { disp[low] = w }
                if w.contains("_"), w.split(separator: "_").count >= 2 { let k = Self.alnum(w); if k.count >= 6, idents[k] == nil { idents[k] = w } }
            }
        }
        recent = r; recentDisplay = disp
        for (low, n) in r where n >= 2 && low.count >= 4 && !common.contains(low) && terms[low] == nil && low.allSatisfy(\.isLetter) {
            addTerm(disp[low] ?? low, n)
        }
    }

    /// Prompt terms, most relevant first: agent names, then distinctive words/identifiers from recent agent chat
    /// (by recency-weighted count), then top glossary terms. The caller trims to a token budget.
    func promptTerms(limit: Int = 40) -> [String] {
        var out = ["Claude", "Codex", "Grok"], seen = Set(out.map { $0.lowercased() })
        let rec = recent.filter { !common.contains($0.key) && $0.key.count >= 4 && !Self.codeWords.contains($0.key) && (terms[$0.key] != nil || $0.key.contains("_")) }
            .sorted { $0.value > $1.value }.map { recentDisplay[$0.key] ?? $0.key }
        let glo = terms.values.filter { !common.contains($0.low) && !Self.codeWords.contains($0.low) }.sorted { $0.weight > $1.weight }.prefix(limit).map(\.display)
        for w in rec.prefix(limit) + glo where !seen.contains(w.lowercased()) && out.count < limit { out.append(w); seen.insert(w.lowercased()) }
        return out
    }

    /// Whisper conditioning prompt: agent names + most relevant glossary/recent terms, kept short (prefill cost).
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
    func correct(_ text: String) -> (String, [Fix]) {
        let ns = text as NSString
        let toks: [(String, NSRange)] = Self.wordRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range), $0.range) }
        guard !toks.isEmpty else { return (text, []) }
        var out: [String?] = toks.map { $0.0 }                // nil = merged into the previous word
        var fixes: [Fix] = []
        let low = { (i: Int) -> String in (out[i] ?? "").lowercased() }

        // 1. spoken "underscore"
        var i = 1
        while i < out.count - 1 {
            if low(i) == "underscore", let p = (0..<i).last(where: { out[$0] != nil }), let a = out[p], let b = out[i + 1] {
                let j = a + "_" + b.lowercased(); fixes.append(Fix(from: "\(a) underscore \(b)", to: j, rule: "underscore"))
                out[p] = j; out[i] = nil; out[i + 1] = nil; i += 2; continue
            }
            i += 1
        }
        let live = { () -> [Int] in out.indices.filter { out[$0] != nil } }

        // 1b. agent addressed by a misheard name: at the start followed by a comma/colon, or right after "hey/hi/ok"
        for (k, i) in live().enumerated() {
            guard let to = Self.agentNames[low(i)] else { continue }
            let prev = k > 0 ? low(live()[k - 1]) : ""
            let next = i + 1 < toks.count ? ns.substring(with: NSRange(location: toks[i].1.location + toks[i].1.length, length: min(2, ns.length - toks[i].1.location - toks[i].1.length))) : ""
            let atStart = k == 0 && (next.hasPrefix(",") || next.hasPrefix(":"))
            guard atStart || (k <= 2 && ["hey", "hi", "hay", "ok", "okay"].contains(prev)) else { continue }
            fixes.append(Fix(from: out[i]!, to: to, rule: "agent-name")); out[i] = to
        }

        // 1c. homophones the speller can't see: colonel (said "kernel") unless it's a title before a name; kernal
        let lv = live()
        for (k, i) in lv.enumerated() where terms["kernel"] != nil && (low(i) == "kernal" || low(i) == "colonel") && (low(i) == "kernal" || (low(i) == "colonel" && (out[i]!.first?.isLowercase == true ||
                                            (k == 0 && k + 1 < lv.count && out[lv[k + 1]]!.first?.isLowercase == true)))) {   // only where kernel is a project term; "Colonel Sanders" stays
            let to = cased("kernel", like: out[i]!, at: k == 0); fixes.append(Fix(from: out[i]!, to: to, rule: "homophone")); out[i] = to
        }

        // 2. phrase context
        var idx = live()
        for k in 0..<max(0, idx.count - 1) {
            let i = idx[k], j = idx[k + 1]; let a = low(i), b = low(j)
            if phraseSet.contains(a + " " + b) { continue }
            if let to = bestPartner(a, among: leftOf[b]), terms[a] == nil || common.contains(a) {
                fixes.append(Fix(from: "\(out[i]!) \(out[j]!)", to: "\(cased(to, like: out[i]!, at: i == 0)) \(out[j]!)", rule: "phrase"))
                out[i] = cased(to, like: out[i]!, at: i == 0)
            } else if let to = bestPartner(b, among: rightOf[a]), terms[b] == nil || common.contains(b) {
                fixes.append(Fix(from: "\(out[i]!) \(out[j]!)", to: "\(out[i]!) \(cased(to, like: out[j]!, at: false))", rule: "phrase"))
                out[j] = cased(to, like: out[j]!, at: false)
            }
        }

        // 3. single rare word that sounds like a distinctive term
        for i in live() {
            let w = out[i]!; let l = w.lowercased()
            guard l.count >= 4, l.allSatisfy(\.isLetter), !common.contains(l), !known.contains(l), terms[l] == nil, recent[l] == nil,
                  let t = bestTerm(l) else { continue }
            let to = cased(t.display, like: w, at: i == 0)
            fixes.append(Fix(from: w, to: to, rule: "sounds-like")); out[i] = to
        }

        // 4. joins: 3-5 words spelling an identifier, 2 words spelling a distinctive single term
        idx = live(); var k = 0
        while k < idx.count {
            var done = false
            for n in stride(from: min(5, idx.count - k), through: 2, by: -1) {
                let span = Array(idx[k..<(k + n)]); let words = span.map { out[$0]! }
                let key = Self.alnum(words.joined())
                var to: String?
                let edgeFiller = Self.fillers.contains(words[0].lowercased()) || Self.fillers.contains(words[n - 1].lowercased())
                if n >= 3, !edgeFiller { to = idents[key] ?? fuzzyIdent(key) }   // "a variant cache" never swallows the "a"
                let shortPart = n == 2 && (words.contains { $0.count < 3 } || Self.inflection(words[0].lowercased(), key))
                if to == nil, n == 2, !shortPart, let t = terms[key], !common.contains(key), !key.contains("_"), t.weight >= 20,
                   !words.contains(where: { terms[$0.lowercased()].map { !common.contains($0.low) } ?? false }) { to = cased(t.display, like: words[0], at: span[0] == 0) }
                if to == nil, n == 2, !shortPart, key.count >= 6, !words.contains(where: { terms[$0.lowercased()].map { !common.contains($0.low) } ?? false }),
                   let t = fuzzyTerm(key) { to = cased(t.display, like: words[0], at: span[0] == 0) }
                guard let to, to.lowercased() != words.joined(separator: " ").lowercased() else { continue }
                fixes.append(Fix(from: words.joined(separator: " "), to: to, rule: n >= 3 ? "identifier" : "compound"))
                out[span[0]] = to; for s in span.dropFirst() { out[s] = nil }
                k += n; done = true; break
            }
            if !done { k += 1 }
        }

        guard !fixes.isEmpty else { return (text, []) }
        // rebuild: keep the original separators; drop the separator before a merged-away word
        var s = "", cursor = 0
        for (t, o) in zip(toks, out) {
            let sep = ns.substring(with: NSRange(location: cursor, length: t.1.location - cursor))
            if let o { s += sep + o }
            cursor = t.1.location + t.1.length
        }
        s += ns.substring(from: cursor)
        log(text, s, fixes)
        return (s, fixes)
    }

    private func bestPartner(_ w: String, among set: Set<String>?) -> String? {
        guard let set, w.count >= 3, !set.contains(w) else { return nil }
        let kw = Self.phon(w)
        let c = set.filter { p in
            Self.homophones[w] == p || (p.count >= 3 && abs(p.count - w.count) <= 2 && Self.lev(p, w) <= 2 && !Self.inflection(p, w) &&
            (Self.phon(p) == kw || Self.jw(p, w) >= 0.92))
        }
        return c.count == 1 ? c.first : c.min { Self.lev($0, w) < Self.lev($1, w) }.flatMap { b in c.filter { Self.lev($0, w) == Self.lev(b, w) }.count == 1 ? b : nil }
    }

    private func bestTerm(_ w: String) -> Term? {
        let kw = Self.phon(w); guard let f = kw.first else { return nil }
        var best: (Term, Double)?, second = 0.0
        for l in buckets[f] ?? [] {
            guard let t = terms[l], !common.contains(l), l.count >= 4, abs(l.count - w.count) <= 2 else { continue }
            let d = Self.lev(l, w); guard d <= 2, d < l.count / 2 else { continue }
            guard !Self.inflection(l, w) else { continue }
            let jw = Self.jw(l, w); let kd = Self.lev(t.key, kw); let same = kd == 0
            guard same || (kd == 1 && jw >= 0.85) else { continue }
            let support = t.weight + 50 * (recent[l] ?? 0)
            guard support >= 20 else { continue }
            let score = jw + (same ? 0.08 : 0.03) - 0.03 * Double(d) + min(0.05, log10(support) / 100)
            if score > (best?.1 ?? 0) { second = best?.1 ?? 0; best = (t, score) } else if score > second { second = score }
        }
        guard let b = best, b.1 >= 0.84, b.1 - second >= 0.03 else { return nil }   // confident and unambiguous
        return b.0
    }

    /// Two spoken words that together sound like one distinctive term ("very ant" -> variant).
    private func fuzzyTerm(_ key: String) -> Term? {
        let kk = Self.phon(key); guard let f = kk.first else { return nil }
        let c = (buckets[f] ?? []).compactMap { terms[$0] }.filter {
            $0.key == kk && !common.contains($0.low) && $0.weight >= 50 && $0.low.allSatisfy(\.isLetter) &&
            abs($0.low.count - key.count) <= 2 && Self.lev($0.low, key) <= 2 && Self.jw($0.low, key) >= 0.8 }
        return c.count == 1 ? c[0] : nil
    }

    /// parity/parities, change/changed: same word, different ending. Never "corrected" into each other.
    static func inflection(_ a: String, _ b: String) -> Bool {
        let p = zip(a, b).prefix { $0 == $1 }.count
        return p >= min(a.count, b.count) - 1 && p >= 3 && [a, b].allSatisfy { ["", "s", "es", "ed", "d", "ing", "e", "er", "y", "ies"].contains(String($0.dropFirst(p))) || $0.count - p <= 1 }
    }

    private func fuzzyIdent(_ key: String) -> String? {
        guard key.count >= 12 else { return nil }
        let c = idents.filter { $0.key.first == key.first && $0.key.last == key.last && abs($0.key.count - key.count) <= 1 && Self.lev($0.key, key) <= 1 }
        return c.count == 1 ? c.first!.value : nil
    }

    private func cased(_ term: String, like orig: String, at start: Bool) -> String {
        if term.contains(where: \.isUppercase) || term.contains("_") { return term }
        if start, orig.first?.isUppercase == true { return term.prefix(1).uppercased() + term.dropFirst() }
        return term
    }

    private func log(_ from: String, _ to: String, _ fixes: [Fix]) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(fixes.map(\.description).joined(separator: "; "))\t\"\(from)\" -> \"\(to)\"\n"
        NSLog("[Autocorrect] %@", line.trimmingCharacters(in: .newlines))
        guard let url = logURL, let d = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: url) }
    }

    static let fillers: Set<String> = ["a", "an", "the", "to", "of", "in", "on", "and", "or", "is", "it", "at", "for", "my", "our"]
    /// Code tokens that show up in agent chat but are never worth a Whisper prompt slot.
    static let codeWords: Set<String> = ["json", "dict", "true", "false", "none", "null", "self", "args", "kwargs", "utf8", "str", "int", "len", "txt", "jsonl"]
    /// Misheard agent names (only used when the word addresses someone, see rule 1b).
    static let agentNames: [String: String] = ["rock": "Grok", "grock": "Grok", "groc": "Grok", "grog": "Grok", "groq": "Grok", "brock": "Grok",
                                               "claud": "Claude", "clawed": "Claude", "clod": "Claude", "codecs": "Codex", "kodex": "Codex"]
    /// Sound-alikes spelling can't catch. Phrase-gated (rule 2): "variant cash" -> variant cache, but "cash out" stays.
    static let homophones: [String: String] = ["cash": "cache", "cashe": "cache", "colonel": "kernel", "kernal": "kernel", "carnal": "kernel"]

    // MARK: string metrics
    static let wordRegex = try! NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9_']*")
    static func alnum(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// Rough phonetic key: c/k/q/ck -> k, soft c -> s, ph -> f, z -> s, x -> ks, vowels (and y/h/w) after the first letter dropped, doubles collapsed.
    static func phon(_ s: String) -> String {
        var t = s.lowercased().filter(\.isLetter)
        for (a, b) in [("ph", "f"), ("ck", "k"), ("ce", "se"), ("ci", "si"), ("cy", "sy"), ("c", "k"), ("q", "k"), ("x", "ks"), ("z", "s"), ("wh", "w"), ("gh", "g")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        if t.hasPrefix("kn") { t.removeFirst() }
        var out = ""
        for (i, ch) in t.enumerated() {
            if i > 0 && "aeiouyhw".contains(ch) { continue }
            if i == 0 && "aeiou".contains(ch) { out.append("a"); continue }
            if out.last != ch { out.append(ch) }
        }
        return out
    }

    static func lev(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b); if a.isEmpty { return b.count }; if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)) }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    static func jw(_ s1: String, _ s2: String) -> Double {
        let a = Array(s1), b = Array(s2); if a.isEmpty || b.isEmpty { return 0 }
        let win = max(0, max(a.count, b.count) / 2 - 1)
        var am = [Bool](repeating: false, count: a.count), bm = [Bool](repeating: false, count: b.count), m = 0
        for i in 0..<a.count {
            for j in max(0, i - win)..<min(b.count, i + win + 1) where !bm[j] && a[i] == b[j] { am[i] = true; bm[j] = true; m += 1; break }
        }
        if m == 0 { return 0 }
        var t = 0, k = 0
        for i in 0..<a.count where am[i] { while !bm[k] { k += 1 }; if a[i] != b[k] { t += 1 }; k += 1 }
        let md = Double(m), j = (md / Double(a.count) + md / Double(b.count) + (md - Double(t) / 2) / md) / 3
        var p = 0; while p < min(4, a.count, b.count) && a[p] == b[p] { p += 1 }
        return j + Double(p) * 0.1 * (1 - j)
    }
}
