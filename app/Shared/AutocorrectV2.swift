import Foundation

// Autocorrect v2 (Grok Bot, 2026-10-23): Swift port of the autocorrect lab's "c5" corrector.
//   lab: C:/Users/USER\autocorrect_lab  (v2/ by Claude + v3.py gates by Grok Bot)
//   0. learned whole-phrase rules (personal table, multi-token keys)
//   1. the existing Autocorrect rules (underscore, agent names, context homophones, dup words, identifiers)
//   2. per token: glued digit ("this1"), misplaced apostrophe ("i'ts"), personal single-token typo table
//   3. Whisper-formatted messages (capital start, closing punctuation, few unknown words) stop here
//   4. typed messages: re-segmentation of 1-3 token windows ("areyo u" -> "are you") competing with a SymSpell +
//      Damerau-Levenshtein typo fixer, both behind precision gates (wrong changes cost more than missed fixes).
// Every string helper mirrors Python semantics (code-point indexing, str.isalpha/isupper) so the offline
// harness (tools/actest2) reproduces the Python leave-one-out outputs exactly.

// MARK: - Python-compatible helpers
enum PyS {
    @inline(__always) static func alphaU(_ u: Unicode.Scalar) -> Bool {
        if u.isASCII { let v = u.value; return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) }
        switch u.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }
    static func alnumU(_ u: Unicode.Scalar) -> Bool {
        if alphaU(u) { return true }
        if u.isASCII { return u.value >= 48 && u.value <= 57 }
        switch u.properties.generalCategory { case .decimalNumber, .letterNumber, .otherNumber: return true; default: return false }
    }
    @inline(__always) static func upperU(_ u: Unicode.Scalar) -> Bool {
        if u.isASCII { return u.value >= 65 && u.value <= 90 }
        return u.properties.isUppercase
    }
    static func isAlpha(_ s: String) -> Bool {
        var any = false
        for u in s.unicodeScalars { if !alphaU(u) { return false }; any = true }
        return any
    }
    /// str.isupper(): at least one cased character and no lowercase ones.
    static func isUpper(_ s: String) -> Bool {
        var cased = false
        for u in s.unicodeScalars {
            if u.properties.isLowercase { return false }
            if u.properties.isUppercase { cased = true }
        }
        return cased
    }
    @inline(__always) static func len(_ s: String) -> Int { s.unicodeScalars.count }
    static func firstUpper(_ s: String) -> Bool { s.unicodeScalars.first.map(upperU) ?? false }
    static func str<S: Sequence>(_ s: S) -> String where S.Element == Unicode.Scalar {
        var v = String.UnicodeScalarView(); v.append(contentsOf: s); return String(v)
    }
    static func capFirst(_ s: String) -> String {
        guard let f = s.unicodeScalars.first else { return s }
        return String(f).uppercased() + str(s.unicodeScalars.dropFirst())
    }
    static func dropFirst(_ s: String) -> String { str(s.unicodeScalars.dropFirst()) }
    static func firstChar(_ s: String) -> String { s.unicodeScalars.first.map { String($0) } ?? "" }
    static func stripApos(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "") }
    static func split(_ s: String) -> [String] { s.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
    static func strip(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    static func matchCase(_ word: String, _ like: String) -> String {
        let letters = like.unicodeScalars.filter(alphaU)
        if letters.count > 1 && letters.allSatisfy(upperU) { return word.uppercased() }
        if firstUpper(like) { return capFirst(word) }
        return word
    }
    /// WORD_RE = [A-Za-z][A-Za-z0-9_']* over code points -> (token, start, end)
    static func tokens(_ sc: [Unicode.Scalar]) -> [(String, Int, Int)] {
        var out: [(String, Int, Int)] = []
        var i = 0; let n = sc.count
        @inline(__always) func letter(_ u: Unicode.Scalar) -> Bool { let v = u.value; return (v >= 65 && v <= 90) || (v >= 97 && v <= 122) }
        @inline(__always) func cont(_ u: Unicode.Scalar) -> Bool { let v = u.value; return letter(u) || (v >= 48 && v <= 57) || v == 95 || v == 39 }
        while i < n {
            if letter(sc[i]) {
                var j = i + 1
                while j < n && cont(sc[j]) { j += 1 }
                out.append((str(sc[i..<j]), i, j)); i = j
            } else { i += 1 }
        }
        return out
    }
    static func wordsLower(_ t: String) -> [String] { tokens(Array(t.unicodeScalars)).map { $0.0.lowercased() } }
}

let acContractions: [String: String] = [
    "dont": "don't", "doesnt": "doesn't", "didnt": "didn't", "cant": "can't", "wont": "won't", "isnt": "isn't",
    "arent": "aren't", "wasnt": "wasn't", "werent": "weren't", "hasnt": "hasn't", "havent": "haven't",
    "hadnt": "hadn't", "wouldnt": "wouldn't", "shouldnt": "shouldn't", "couldnt": "couldn't", "im": "I'm",
    "ive": "I've", "youre": "you're", "youve": "you've", "theyre": "they're", "thats": "that's",
    "whats": "what's", "its": "it's", "lets": "let's", "hes": "he's", "shes": "she's", "weve": "we've",
    "theres": "there's", "heres": "here's", "wheres": "where's", "whos": "who's", "ill": "I'll", "youll": "you'll",
    "itll": "it'll", "well": "we'll", "theyll": "they'll", "id": "I'd", "youd": "you'd", "wed": "we'd",
    "hows": "how's", "whens": "when's", "aint": "ain't",
]
private let acSuffixes = ["ing", "ed", "es", "s", "ly", "er", "ers", "d", "est"]

// MARK: - Lexicon
struct ACLexicon {
    var rank: [String: Int] = [:]
    var blocklist: Set<String> = []
    var display: [String: String] = [:]
    var gloss: [String: Double] = [:]
    var idents: [String: String] = [:]
    var vocabN: [String: Double] = [:]
    var logp: [String: Double] = [:]
    var known: Set<String> = []
    var bigram: [String: Double] = [:]

    @inline(__always) static func bkey(_ a: String, _ b: String) -> String { a + "\u{1F}" + b }
    private static func obj(_ d: Data?) -> [String: Any] { d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
    private static func num(_ x: Any?) -> Double { (x as? NSNumber)?.doubleValue ?? 0 }

    /// base = glossary_base.json, proj = glossary_<project>.json (nil: none), wiki/tv = ranked word lists (one per line).
    init(base: Data?, proj: Data?, vocab: Data?, blocklist block: Data?, wiki: String?, tv: String?) {
        let b = Self.obj(base), p = Self.obj(proj), v = Self.obj(vocab), bl = Self.obj(block)
        func lines(_ s: String?) -> [String] {
            (s ?? "").split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).map { PyS.strip(String($0)).lowercased() }.filter { !$0.isEmpty }
        }
        let lists: [([String], Double)] = [((b["common"] as? [String]) ?? [], 1.0), (lines(wiki), 1.5), (lines(tv), 1.2)]
        for (words, scale) in lists {
            for (i, w) in words.enumerated() {
                let r = Int(Double(i) * scale)
                if let o = rank[w], o <= r { continue }
                rank[w] = r
            }
        }
        for w in (bl["words"] as? [String]) ?? [] { blocklist.insert(w.lowercased()) }
        let words = ((b["words"] as? [[Any]]) ?? []) + ((p["words"] as? [[Any]]) ?? [])
        for e in words {
            guard e.count == 2, let w = e[0] as? String else { continue }
            let low = w.lowercased()
            gloss[low, default: 0] += Self.num(e[1])
            if display[low] == nil { display[low] = w }
        }
        for e in (p["identifiers"] as? [[Any]]) ?? [] { if let w = e.first as? String { idents[w.lowercased()] = w } }
        for e in (v["words"] as? [[String: Any]]) ?? [] { if let w = e["w"] as? String { vocabN[w.lowercased()] = Self.num(e["n"]) } }
        for (w, r) in rank where PyS.isAlpha(w) || w.contains("'") { logp[w] = Foundation.log(1.0 / Double(r + 10)) }
        for (w, n) in vocabN {
            let inRank = rank[w] != nil
            if n >= (inRank ? 3 : 8) {
                let cap = inRank ? -1.0 : -3.5
                logp[w] = max(logp[w] ?? -99, min(cap, Foundation.log(n / 30000.0)))
            }
        }
        for (w, n) in gloss { logp[w] = max(logp[w] ?? -99, Foundation.log(max(n, 1) / 30000.0)) }
        for (k, c) in acContractions { logp[k] = max(logp[k] ?? -99, logp[c.lowercased()] ?? Foundation.log(1.0 / 400)) }
        known = Set(logp.keys).union(blocklist).union(idents.keys)
        for w in Array(known) where w.contains("'") { known.insert(PyS.stripApos(w)) }
        for e in (p["phrases"] as? [[Any]]) ?? [] {
            guard e.count == 2, let ph = e[0] as? String else { continue }
            let ws = PyS.split(ph.lowercased())
            if ws.count > 1 { for k in 0..<(ws.count - 1) { bigram[Self.bkey(ws[k], ws[k + 1]), default: 0] += Self.num(e[1]) } }
        }
        for e in (v["phrases"] as? [[String: Any]]) ?? [] {
            guard let ph = e["p"] as? String else { continue }
            let ws = PyS.split(ph.lowercased())
            if ws.count > 1 { for k in 0..<(ws.count - 1) { bigram[Self.bkey(ws[k], ws[k + 1]), default: 0] += Self.num(e["n"]) } }
        }
    }

    /// add_corpus: unigram/bigram counts of the user's own messages; words seen >= 3 times (3+ letters, not a
    /// labelled typo) become known so habitual words are never "corrected".
    mutating func addCorpus(uni: [String: Int], bigrams: [String: Int], exclude: Set<String>) {
        for (k, n) in bigrams { bigram[k, default: 0] += Double(n) }
        for (w, n) in uni where n >= 3 && PyS.len(w) >= 3 && !exclude.contains(w) {
            known.insert(w)
            logp[w] = max(logp[w] ?? -99, Foundation.log(Double(n) / 30000.0))
        }
    }
    static func corpusCounts(_ texts: [String]) -> (uni: [String: Int], bigrams: [String: Int]) {
        var uni: [String: Int] = [:], bg: [String: Int] = [:]
        for t in texts {
            let ws = PyS.wordsLower(t)
            for w in ws { uni[w, default: 0] += 1 }
            if ws.count > 1 { for k in 0..<(ws.count - 1) { bg[bkey(ws[k], ws[k + 1]), default: 0] += 1 } }
        }
        return (uni, bg)
    }

    private func stemKnown(_ low: String) -> Bool {
        let n = PyS.len(low)
        for suf in acSuffixes where low.hasSuffix(suf) && n - suf.count >= 3 {
            let stem = PyS.str(low.unicodeScalars.dropLast(suf.count))
            if known.contains(stem) || known.contains(stem + "e") { return true }
            let s = Array(stem.unicodeScalars)
            if s.count >= 4 && s[s.count - 1] == s[s.count - 2] && known.contains(PyS.str(s.dropLast())) { return true }
            if s.last == "i" && known.contains(PyS.str(s.dropLast()) + "y") { return true }
        }
        return false
    }
    func isKnown(_ w: String) -> Bool {
        var low = w.lowercased()
        if known.contains(low) { return true }
        let bare = PyS.stripApos(low)
        if bare != low {
            if known.contains(bare) || acContractions[bare] != nil { return true }
            if low.hasSuffix("'s") || low.hasSuffix("’s") {
                let s = PyS.str(low.unicodeScalars.dropLast(2))
                if known.contains(s) || stemKnown(s) { return true }
            }
            low = bare
        }
        return stemKnown(low)
    }
    @inline(__always) func lp(_ w: String) -> Double { logp[w.lowercased()] ?? -14.0 }
    @inline(__always) func bg(_ a: String, _ b: String) -> Double { Foundation.log1p(bigram[Self.bkey(a.lowercased(), b.lowercased())] ?? 0) }
    @inline(__always) func englishRank(_ w: String) -> Int { rank[w.lowercased()] ?? 1_000_000 }
    func disp(_ low: String, _ like: String) -> String {
        if let c = acContractions[low], rank[low] == nil { return c.hasPrefix("I") ? c : PyS.matchCase(c, like) }
        var base = display[low] ?? ""
        if base.isEmpty { base = idents[low] ?? "" }
        if base.isEmpty { base = low }
        if base.lowercased() != base && englishRank(low) > 3000 { return base }
        return PyS.matchCase(low, like)
    }
}

// MARK: - Typo candidates (SymSpell delete index, hashed, + Damerau-Levenshtein verification)
private let acRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
private let acPos: [UInt32: (Int, Int)] = {
    var m: [UInt32: (Int, Int)] = [:]
    for (r, row) in acRows.enumerated() { for (c, ch) in row.unicodeScalars.enumerated() { m[ch.value] = (r, c) } }
    return m
}()
@inline(__always) func acAdjacent(_ a: UInt32, _ b: UInt32) -> Bool {
    guard let pa = acPos[a], let pb = acPos[b] else { return false }
    return abs(pa.0 - pb.0) <= 1 && abs(pa.1 - pb.1) <= 1
}
enum ACEdit { case transpose, missing, extra, substAdj, subst, other }
func acEditKind(_ t: [UInt32], _ c: [UInt32]) -> ACEdit {
    if t.count == c.count {
        var diff: [Int] = []
        for i in 0..<t.count where t[i] != c[i] { diff.append(i); if diff.count > 2 { break } }
        if diff.count == 2 && diff[1] == diff[0] + 1 && t[diff[0]] == c[diff[1]] && t[diff[1]] == c[diff[0]] { return .transpose }
        if diff.count == 1 { return acAdjacent(t[diff[0]], c[diff[0]]) ? .substAdj : .subst }
        return .other
    }
    if t.count + 1 == c.count { return .missing }
    if t.count == c.count + 1 { return .extra }
    return .other
}
private func acBonus(_ k: ACEdit) -> Double {
    switch k { case .transpose: return 1.5; case .missing: return 0.9; case .extra: return 0.7; case .substAdj: return 0.6; case .subst: return -0.3; case .other: return -0.5 }
}
/// Optimal-string-alignment distance with the same early exit as the Python (so results match exactly).
func acDL(_ a: [UInt32], _ b: [UInt32], cap: Int) -> Int {
    if abs(a.count - b.count) > cap { return cap + 1 }
    let m = b.count
    var prev2 = [Int](repeating: 0, count: m + 1)
    var prev = Array(0...m)
    var cur = [Int](repeating: 0, count: m + 1)
    if a.isEmpty { return prev[m] }
    for i in 1...a.count {
        cur[0] = i
        var rowMin = i
        if m > 0 {
            for j in 1...m {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var v = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] { v = min(v, prev2[j - 2] + 1) }
                cur[j] = v
                if v < rowMin { rowMin = v }
            }
        }
        if rowMin > cap { return cap + 1 }
        (prev2, prev, cur) = (prev, cur, prev2)
    }
    return prev[m]
}
@inline(__always) private func acHash(_ s: [UInt32], skip1: Int, skip2: Int) -> UInt64 {
    var h: UInt64 = 0xcbf29ce484222325
    for (i, v) in s.enumerated() where i != skip1 && i != skip2 { h = (h ^ UInt64(v)) &* 0x100000001b3; h = (h ^ (h >> 29)) }
    return h >> 24      // 40-bit key; the low 24 bits carry the word id
}
/// all deletes of s up to depth d (s itself included), as hashes. depth-2 deletes = pairs of removed positions.
private func acDeleteHashes(_ s: [UInt32], _ d: Int, _ f: (UInt64) -> Void) {
    f(acHash(s, skip1: -1, skip2: -1))
    if d >= 1 { for i in 0..<s.count { f(acHash(s, skip1: i, skip2: -1)) } }
    if d >= 2 && s.count >= 2 { for i in 0..<s.count { for j in (i + 1)..<s.count { f(acHash(s, skip1: i, skip2: j)) } } }
}

final class ACIndex: @unchecked Sendable {
    let words: [String]
    let scalars: [[UInt32]]
    let wordSet: Set<String>
    private var packed: [UInt64] = []
    /// words: lexicon words to index (only all-letter words are kept, like the Python add_word).
    init<S: Sequence>(_ ws: S, excluding: Set<String> = []) where S.Element == String {
        var w: [String] = [], seen = Set<String>()
        for x in ws where !seen.contains(x) && !excluding.contains(x) && PyS.isAlpha(x) { seen.insert(x); w.append(x) }
        words = w; wordSet = seen
        scalars = w.map { $0.unicodeScalars.map(\.value) }
        packed.reserveCapacity(w.count * 30)
        for (id, s) in scalars.enumerated() {
            acDeleteHashes(s, s.count >= 6 ? 2 : 1) { packed.append(($0 << 24) | UInt64(id)) }
        }
        packed.sort()
    }
    func lookup(_ key: UInt64, _ f: (Int) -> Void) {
        let lo = key << 24
        var a = 0, b = packed.count
        while a < b { let m = (a + b) / 2; if packed[m] < lo { a = m + 1 } else { b = m } }
        while a < packed.count && packed[a] >> 24 == key { f(Int(packed[a] & 0xFFFFFF)); a += 1 }
    }
}

struct ACCandidates {
    let parts: [ACIndex]
    func lookup(_ typo: String, _ maxD: Int) -> [(String, Int)] {
        let t = PyS.stripApos(typo.lowercased()).unicodeScalars.map(\.value)
        var out: [(String, Int)] = []
        for (pi, part) in parts.enumerated() {
            var seen = Set<Int>()
            acDeleteHashes(t, maxD) { h in
                part.lookup(h) { id in
                    guard seen.insert(id).inserted else { return }
                    let w = part.scalars[id]
                    let d = acDL(t, w, cap: maxD)
                    if d > 0 && d <= maxD && w.count >= 3 {
                        // a word indexed in an earlier part is never re-added (parts are disjoint by construction)
                        _ = pi; out.append((part.words[id], d))
                    }
                }
            }
        }
        return out
    }
    func score(_ typo: [UInt32], _ cand: String, _ c: [UInt32], _ d: Int, _ prev: String?, _ nxt: String?, _ lex: ACLexicon) -> Double {
        var s = lex.lp(cand)
        if d == 1 {
            let k = acEditKind(typo, c)
            let edge = typo.count == c.count + 1 && (Array(typo.dropFirst()) == c || Array(typo.dropLast()) == c)
            s += (k == .extra && edge) ? 0.2 : acBonus(k)
        } else {
            s -= 2.5 * Double(d - 1)
            if typo.sorted() == c.sorted() { s += 2.0 }
        }
        if let p = prev, !p.isEmpty { s += 0.8 * lex.bg(p, cand) }
        if let n = nxt, !n.isEmpty { s += 0.8 * lex.bg(cand, n) }
        return s
    }
    /// (cand, score, margin, distance) of the best candidate, or nil.
    func best(_ typo: String, _ prev: String?, _ nxt: String?, _ lex: ACLexicon) -> (String, Double, Double, Int)? {
        let low = PyS.stripApos(typo.lowercased())
        let t = low.unicodeScalars.map(\.value)
        let maxD = t.count >= 6 ? 2 : 1
        var cands = lookup(low, maxD)
        if cands.isEmpty { return nil }
        if cands.contains(where: { $0.1 == 1 && lex.lp($0.0) >= -9.0 }) { cands = cands.filter { $0.1 == 1 } }
        var scored = cands.map { (score(t, $0.0, $0.0.unicodeScalars.map(\.value), $0.1, prev, nxt, lex), $0.0, $0.1) }
        scored.sort { a, b in a.0 != b.0 ? a.0 > b.0 : (a.1 != b.1 ? a.1 > b.1 : a.2 > b.2) }
        let b = scored[0]
        let second = scored.count > 1 ? scored[1].0 : -99.0
        return (b.1, b.0, b.0 - second, b.2)
    }
}

// MARK: - Personal typo table (learned from the user's labelled typos)
struct ACLabel { let i: Int; let from: String; let to: String; let sure: Bool }
struct ACPersonal {
    var single: [String: String] = [:]
    var phrases: [(String, String)] = []          // (lowercased key, target) applied in order as whole-phrase rules

    static func phraseRx(_ frm: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: frm) + "(?![A-Za-z0-9])", options: [.caseInsensitive])
    }
    static func matches(_ rx: NSRegularExpression, _ t: String) -> Bool { rx.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil }
    private static let simpleRx = try! NSRegularExpression(pattern: "^[A-Za-z][A-Za-z0-9']*$")

    /// build_personal(): only `sure` labels; the wrong form must not be common English (rank < 2000) and, in the
    /// training texts, must be labelled at least as often as it appears unlabelled; multi-token keys only when never unlabelled.
    static func build(labels: [ACLabel], messages: [(Int, String)], lex: ACLexicon, train: Set<Int>) -> ACPersonal {
        var order: [String] = [], labelled: [String: Set<Int>] = [:], target: [String: [(String, Int)]] = [:]
        for g in labels where train.contains(g.i) && g.sure {
            let frm = PyS.strip(g.from), to = PyS.strip(g.to)
            if frm.isEmpty || frm.lowercased() == to.lowercased() { continue }
            let k = frm.lowercased()
            if labelled[k] == nil { order.append(k); labelled[k] = [] }
            labelled[k]!.insert(g.i)
            var t = target[k] ?? []
            if let j = t.firstIndex(where: { $0.0 == to }) { t[j].1 += 1 } else { t.append((to, 1)) }
            target[k] = t
        }
        var occ: [String: Set<Int>] = [:]
        for (i, text) in messages where train.contains(i) { for w in PyS.wordsLower(text) { occ[w, default: []].insert(i) } }
        var p = ACPersonal()
        for frm in order {
            let ids = labelled[frm]!
            var best = target[frm]![0]
            for e in target[frm]! where e.1 > best.1 { best = e }
            let to = best.0
            if frm.contains(" ") || simpleRx.firstMatch(in: frm, range: NSRange(frm.startIndex..., in: frm)) == nil {
                let rx = phraseRx(frm)
                let nUnl = messages.filter { train.contains($0.0) && !ids.contains($0.0) && matches(rx, $0.1) }.count
                if nUnl == 0 { p.phrases.append((frm, to)) }
                continue
            }
            if lex.englishRank(frm) < 2000 { continue }
            let unl = (occ[frm] ?? []).subtracting(ids)
            if unl.count > ids.count { continue }
            p.single[frm] = to
        }
        return p
    }
}

// MARK: - Re-segmentation
private let acShortOK: Set<String> = ["a", "i", "an", "as", "at", "be", "by", "do", "go", "he", "if", "in", "is", "it", "me", "my", "no",
    "of", "on", "or", "so", "to", "up", "us", "we", "am", "ok", "id", "po"]
private let acBadPieces: Set<String> = ["ing", "ers", "est", "ion", "tion", "ness", "ment", "ted", "ded", "ies", "ful", "ous", "ive", "ish",
    "ist", "ent", "ant", "ity", "ual", "ble", "ure", "age", "ism"]

// MARK: - Corrector
final class AutocorrectV2: @unchecked Sendable {
    let lex: ACLexicon
    let cands: ACCandidates
    let personal: [String: String]
    let phrases: [(NSRegularExpression, String)]
    private static let codeAdj: Set<UInt32> = Set("/\\._@`#:".unicodeScalars.map(\.value))
    private static let hardAdj: Set<UInt32> = Set("_`@#".unicodeScalars.map(\.value))
    private static let strayRx = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_./\\])[a-z][A-Z][a-z]{2,}(?![A-Za-z0-9_])"#)
    private static let digitRx = try! NSRegularExpression(pattern: #"^([A-Za-z]{3,})([0-9])$"#)
    private static let alphaDigitRx = try! NSRegularExpression(pattern: #"^[A-Za-z]+[0-9]$"#)
    private static let alphaAposRx = try! NSRegularExpression(pattern: #"^[A-Za-z]+'[A-Za-z]+$"#)
    private static let chainApos: Set<String> = ["dont", "doesnt", "didnt", "cant", "wont", "isnt", "wouldnt", "couldnt", "shouldnt", "arent", "wasnt", "havent"]

    init(lex: ACLexicon, index: ACCandidates, personal: ACPersonal) {
        self.lex = lex; self.cands = index; self.personal = personal.single
        self.phrases = personal.phrases.map { (ACPersonal.phraseRx($0.0), $0.1) }
    }

    private struct Ctx { var allcaps = false }

    private static func full(_ rx: NSRegularExpression, _ s: String) -> Bool { rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    // ---- per-token rules
    private func digitSuffixFix(_ tok: String) -> String? {
        guard let m = Self.digitRx.firstMatch(in: tok, range: NSRange(tok.startIndex..., in: tok)), let r = Range(m.range(at: 1), in: tok) else { return nil }
        let word = String(tok[r])
        if lex.isKnown(tok) || lex.idents[tok.lowercased()] != nil { return nil }
        if !lex.isKnown(word) { return nil }
        if (lex.vocabN[word.lowercased()] ?? 0) != 0 && ["gpu", "card", "step", "phase", "run", "test", "v", "w", "d", "j", "t"].contains(word.lowercased()) { return nil }
        return word
    }
    private func apostropheFix(_ tok: String) -> String? {
        guard tok.contains("'") || tok.contains("’") else { return nil }
        let letters = PyS.stripApos(tok).lowercased()
        guard PyS.isAlpha(letters), let target = acContractions[letters] else { return nil }
        if tok.lowercased() == target.lowercased() { return nil }
        return target.hasPrefix("I") ? target : PyS.matchCase(target, tok)
    }
    private func personalFix(_ tok: String) -> String? {
        guard let to = personal[tok.lowercased()] else { return nil }
        if to == "I" || to.hasPrefix("I'") { return to }
        if PyS.firstUpper(to) && PyS.len(to) > 1 && to != to.uppercased() { return to }
        return PyS.matchCase(to, tok)
    }

    private func touchable(_ text: [Unicode.Scalar], _ tok: String, _ s: Int, _ e: Int) -> Bool {
        if !PyS.isAlpha(tok) && !Self.full(Self.alphaDigitRx, tok) && !Self.full(Self.alphaAposRx, tok) { return false }
        let before = s > 0 ? text[s - 1].value : 32, after = e < text.count ? text[e].value : 32
        if Self.codeAdj.contains(before) && (s < 2 || PyS.alnumU(text[s - 2]) || Self.hardAdj.contains(before)) { return false }
        if Self.codeAdj.contains(after) && ((e + 1 < text.count && PyS.alnumU(text[e + 1])) || Self.hardAdj.contains(after)) { return false }
        if lex.idents[tok.lowercased()] != nil { return false }
        return true
    }
    private func junkShort(_ tok: String, _ cx: Ctx) -> Bool {
        let low = tok.lowercased()
        if tok != low && !cx.allcaps { return false }
        let n = PyS.len(low)
        if n == 1 { return low != "a" && low != "i" }
        if n == 2 { return !acShortOK.contains(low) && lex.englishRank(low) > 3000 }
        return false
    }
    private func unknown(_ tok: String, _ cx: Ctx) -> Bool {
        let low = tok.lowercased()
        if !PyS.isAlpha(low) { return false }
        if PyS.len(tok) <= 3 && tok == tok.uppercased() && !cx.allcaps { return false }
        return junkShort(tok, cx) || !lex.isKnown(low)
    }
    private func messageMode(_ text: String, _ toks: [(String, Int, Int)]) -> Bool {   // true = voice (Whisper-formatted)
        let t = PyS.strip(text)
        let last = t.unicodeScalars.last.map { String($0) } ?? ""
        let whisper = PyS.firstUpper(t) && (last.isEmpty || ".?!".contains(last)) && !t.contains("\n")
        let alpha = toks.map(\.0).filter { PyS.isAlpha($0) && PyS.len($0) >= 2 }
        let unk = alpha.filter { !lex.isKnown($0) }
        let ratio = Double(unk.count) / Double(max(1, alpha.count))
        return whisper && (ratio < 0.15 || unk.count < 3)
    }

    /// confident single-token typo fix (v2 thresholds + the c5 precision gates) -> (display, score)
    private func genericCandidate(_ tok: String, _ prev: String?, _ nxt: String?) -> (String, Double)? {
        let low = tok.lowercased()
        guard PyS.isAlpha(low), PyS.len(low) >= 3, !lex.isKnown(low) else { return nil }
        guard let best0 = cands.best(low, prev, nxt, lex) else { return nil }
        let (cand, score, margin, d) = best0
        let L = low.unicodeScalars.map(\.value), C = cand.unicodeScalars.map(\.value)
        let lp = lex.lp(cand)
        let k1 = d == 1 ? acEditKind(L, C) : .other
        if L.count <= 4 {
            if d > 1 || lp < -7.3 || margin < 1.0 || acEditKind(L, C) == .subst { return nil }
        } else if d == 1 {
            if lp < -9.0 || margin < 0.5 { return nil }
            if k1 == .subst && lp < -7.0 { return nil }
        } else {
            let anagram = L.sorted() == C.sorted()
            if !anagram && (L.count < 7 || lp < -7.5 || margin < 1.5) { return nil }
            if anagram && (L.count < 5 || lp < -9.0 || margin < 0.5) { return nil }
        }
        var disp = lex.disp(cand, tok)
        // ---- precision gates (v3.py, gate set c5)
        let anagram2 = d != 1 && L.sorted() == C.sorted()
        enum Edge { case extraStart, extraEnd, missingStart, missingEnd }
        var edge: Edge? = nil
        if L.count == C.count + 1 && Array(L.dropFirst()) == C { edge = .extraStart }
        else if L.count == C.count + 1 && Array(L.dropLast()) == C { edge = .extraEnd }
        else if C.count == L.count + 1 && Array(C.dropFirst()) == L { edge = .missingStart }
        else if C.count == L.count + 1 && Array(C.dropLast()) == L { edge = .missingEnd }
        let isTranspose = d == 1 && k1 == .transpose
        if d == 2 && !anagram2 { return nil }                                                         // d2anagram
        if lex.rank[cand] == nil && lex.gloss[cand] == nil && acContractions[cand] == nil { return nil } // tgt_eng
        if edge == .extraStart, let p = prev, !p.isEmpty {                                             // shift_guard
            let pl = (p + PyS.firstChar(low)).lowercased()
            if lex.known.contains(pl) && !lex.isKnown(p) { return nil }
            if PyS.len(p) <= 3 && lex.rank[pl] != nil { return nil }
        }
        if d == 1 && [ACEdit.extra, .missing, .substAdj, .subst].contains(k1) && lex.englishRank(cand) > 1500 && lex.gloss[cand] == nil { return nil } // rare_target
        if d == 1 && k1 == .extra && edge == nil {                                                     // extra_adj
            var k = 0
            while k < L.count && k < C.count && L[k] == C[k] { k += 1 }
            let x = L[k]
            let nb = [k - 1, k + 1].filter { $0 >= 0 && $0 < L.count }.map { L[$0] }
            if !nb.contains(where: { x == $0 || acAdjacent(x, $0) }) { return nil }
        }
        if L.count == C.count && L[0] != C[0] && !isTranspose { return nil }                            // first
        var double = false
        if d == 1 && k1 == .missing {
            for j in 1..<C.count where C[j] == C[j - 1] { var r = C; r.remove(at: j); if r == L { double = true; break } }
        }
        if C.count <= 4 && !isTranspose && !double { return nil }                                       // short (+double_ok)
        if edge == .missingEnd || edge == .missingStart || edge == .extraEnd { return nil }            // edge
        if PyS.isUpper(tok) && PyS.len(tok) >= 4 && d == 1 && [ACEdit.subst, .substAdj, .missing].contains(k1) && edge != nil { return nil } // caps
        if margin < 1.0 && !isTranspose { return nil }                                                  // margin
        if let c = acContractions[cand], lex.rank[cand] == nil || lex.englishRank(cand) > 20000 || Self.chainApos.contains(cand) { // chain_apos
            disp = c.hasPrefix("I") ? c : PyS.matchCase(c, tok)
        }
        return (disp, score)
    }

    // ---- re-segmentation (Segmenter + GatedSeg)
    private func pieceLp(_ p: String) -> Double? {
        let n = PyS.len(p)
        if n <= 2 { return acShortOK.contains(p) ? lex.lp(p) : nil }
        if let t = personal[p] { return lex.lp(PyS.split(t).first ?? "") - 1.0 }
        if acBadPieces.contains(p) { return nil }
        if lex.rank[p] == nil && lex.gloss[p] == nil { return nil }
        let lp = lex.lp(p)
        return lp < -8.5 ? nil : lp
    }
    private func bestSplit(_ s: [Unicode.Scalar], _ maxPieces: Int) -> (Double, [String])? {
        let n = s.count
        var best = [[(k: Int, sc: Double, pieces: [String])]](repeating: [], count: n + 1)
        best[0] = [(0, 0.0, [])]
        if n == 0 { return nil }
        for i in 1...n {
            for j in max(0, i - 20)..<i where !best[j].isEmpty {
                let p = PyS.str(s[j..<i])
                guard let lp = pieceLp(p) else { continue }
                for e in best[j] {
                    if e.k + 1 > maxPieces { continue }
                    let bonus = e.pieces.isEmpty ? 0.0 : 0.8 * lex.bg(e.pieces[e.pieces.count - 1], p)
                    let sc = e.sc + lp + bonus
                    if let x = best[i].firstIndex(where: { $0.k == e.k + 1 }) {
                        if sc > best[i][x].sc { best[i][x] = (e.k + 1, sc, e.pieces + [p]) }
                    } else { best[i].append((e.k + 1, sc, e.pieces + [p])) }
                }
            }
        }
        guard var b = best[n].first else { return nil }
        for e in best[n].dropFirst() where e.sc > b.sc { b = e }
        return (b.sc, b.pieces)
    }
    private func recase(_ piece: String, _ words: [String], _ k: Int) -> String {
        let letters = words.flatMap { $0.unicodeScalars.filter(PyS.alphaU) }
        if PyS.firstUpper(piece) && piece != piece.uppercased() { return piece }
        if letters.count > 1 && letters.allSatisfy(PyS.upperU) { return piece.uppercased() }
        if k == 0 && PyS.firstUpper(words[0]) { return PyS.capFirst(piece) }
        return piece
    }
    private func resegment(_ words: [String]) -> ([String], Double)? {
        let low = words.map { $0.lowercased() }
        let joined = low.joined()
        guard PyS.isAlpha(joined), PyS.len(joined) >= 3 else { return nil }
        let single = words.count == 1
        guard let bs = bestSplit(Array(joined.unicodeScalars), single ? 2 : words.count + 1) else { return nil }
        let (score, pieces) = bs
        if pieces == low { return nil }
        if pieces.contains(where: { PyS.len($0) == 1 && !low.contains($0) }) { return nil }
        if single {
            if PyS.len(joined) < 5 || pieces.count < 2 || (pieces.map(PyS.len).max() ?? 0) < 3 { return nil }
            if pieces.dropFirst().contains(where: { PyS.len($0) < 2 }) || (PyS.len(pieces[0]) < 2 && pieces[0] != "a" && pieces[0] != "i") { return nil }
        }
        let disp = pieces.enumerated().map { recase(lex.disp($0.element, "x"), words, $0.offset) }
        // ---- gates (GatedSeg, c5)
        let pl = disp.map { $0.lowercased() }
        func bounds(_ ps: [String]) -> [Int] { var o: [Int] = [], p = 0; for w in ps.dropLast() { p += PyS.len(w); o.append(p) }; return o }
        enum T { case shift, shiftFar, join, split }
        let typ: T
        if pl.count == low.count { typ = zip(bounds(low), bounds(pl)).allSatisfy { abs($0 - $1) <= 1 } ? .shift : .shiftFar }
        else if pl.count < low.count { typ = .join } else { typ = .split }
        let stray = low.contains { PyS.len($0) == 1 && $0 != "a" && $0 != "i" }
        func anyBg() -> Bool { pl.count > 1 && (0..<(pl.count - 1)).contains { lex.bg(pl[$0], pl[$0 + 1]) > 0 } }
        if typ == .shiftFar && !(stray && low.count == 2) { return nil }                                       // seg_shift (+stray_ok)
        if typ == .join && low.filter({ PyS.len($0) >= 2 }).allSatisfy({ lex.isKnown($0) }) { return nil }     // seg_known
        if typ == .split {                                                                                      // seg_split
            let allBg = pl.count < 2 || (0..<(pl.count - 1)).allSatisfy { lex.bg(pl[$0], pl[$0 + 1]) > 0 }
            let knownSrc = low.count == 1 && low.contains { PyS.len($0) >= 3 && lex.isKnown($0) }
            if !(allBg && !knownSrc) { return nil }
        }
        if typ != .split && !anyBg() && pl.count > 1 { return nil }                                            // seg_bg
        for p in pl where PyS.len(p) >= 3 && lex.englishRank(p) > 5000 && lex.gloss[p] == nil { return nil }  // seg_rank
        return (disp, score)
    }

    private func altScore(_ tok: String, _ prev: String?, _ nxt: String?, _ cx: Ctx) -> Double {
        let low = tok.lowercased()
        if let t = personal[low] { return lex.lp(PyS.split(t).first ?? "") - 0.5 }
        if !unknown(tok, cx) { return PyS.isAlpha(low) ? lex.lp(low) + 1.0 : 0.0 }
        if PyS.len(low) == 1 { return -8.0 }
        return genericCandidate(tok, prev, nxt)?.1 ?? -14.0
    }

    // ---- main
    func correct(_ input: String, base: (String) -> (String, [Autocorrect.Fix])) -> (String, [Autocorrect.Fix]) {
        var fixes: [Autocorrect.Fix] = []
        var text = input
        // stray lowercase letter glued to a capitalised word ("vLook" -> "Look"; Whisper/keyboard glitch)
        do {
            let ns = text as NSString
            var out = ""; var cur = 0
            for m in Self.strayRx.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let w = ns.substring(with: m.range)
                let rest = PyS.dropFirst(w)
                if lex.isKnown(rest.lowercased()) && !lex.isKnown(w.lowercased()) && lex.idents[w.lowercased()] == nil {
                    out += ns.substring(with: NSRange(location: cur, length: m.range.location - cur)) + rest
                    cur = m.range.location + m.range.length
                    fixes.append(.init(from: w, to: rest, rule: "stray-prefix"))
                }
            }
            if cur > 0 { text = out + ns.substring(from: cur) }
        }
        // 0. learned phrase rules
        for (rx, to) in phrases {
            let ns = text as NSString
            let ms = rx.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if ms.isEmpty { continue }
            var out = "", cur = 0
            for m in ms {
                let g = ns.substring(with: m.range)
                fixes.append(.init(from: g, to: to, rule: "phrase"))
                out += ns.substring(with: NSRange(location: cur, length: m.range.location - cur))
                out += to.unicodeScalars.contains(where: PyS.upperU) ? to : PyS.matchCase(to, g)
                cur = m.range.location + m.range.length
            }
            text = out + ns.substring(from: cur)
        }
        // 1. shipped rules
        let (t1, bf) = base(text)
        text = t1; fixes += bf
        let sc = Array(text.unicodeScalars)
        let toks = PyS.tokens(sc)
        var out = toks.map(\.0)
        let ok = toks.map { touchable(sc, $0.0, $0.1, $0.2) }
        var cx = Ctx()
        let letters = sc.filter(PyS.alphaU)
        cx.allcaps = letters.count >= 8 && Double(letters.filter(PyS.upperU).count) >= 0.8 * Double(letters.count)
        let voice = messageMode(text, toks)
        // 2. per-token safe rules
        for k in toks.indices where ok[k] {
            for (fn, rule) in [(digitSuffixFix, "digit-suffix"), (apostropheFix, "apostrophe"), (personalFix, "personal")] as [((String) -> String?, String)] {
                if let r = fn(out[k]), !r.isEmpty, r != out[k] { fixes.append(.init(from: out[k], to: r, rule: rule)); out[k] = r; break }
            }
        }
        if !voice { typedLayers(sc, toks, &out, ok, &fixes, cx) }
        var s = String.UnicodeScalarView(); var cursor = 0
        for (t, o) in zip(toks, out) {
            if !o.isEmpty { s.append(contentsOf: sc[cursor..<t.1]); s.append(contentsOf: o.unicodeScalars) }
            cursor = t.2
        }
        s.append(contentsOf: sc[cursor...])
        return (String(s), fixes)
    }

    private func typedLayers(_ text: [Unicode.Scalar], _ toks: [(String, Int, Int)], _ out: inout [String], _ ok: [Bool], _ fixes: inout [Autocorrect.Fix], _ cx: Ctx) {
        let n = toks.count
        func adjacentSpace(_ j: Int) -> Bool { j + 1 < n && toks[j + 1].1 - toks[j].2 == 1 && text[toks[j].2] == " " }
        func neighbours(_ j: Int, _ out: [String]) -> (String?, String?) {
            var prev: String? = nil, nxt: String? = nil
            var p = j - 1
            while p >= 0 { if !out[p].isEmpty { prev = PyS.split(out[p]).last; break }; p -= 1 }
            p = j + 1
            while p < n { if !out[p].isEmpty { nxt = PyS.split(out[p]).first; break }; p += 1 }
            return (prev, nxt)
        }
        var k = 0
        while k < n {
            if !ok[k] || out[k].isEmpty || out[k].contains(" ") || !unknown(out[k], cx) || personal[out[k].lowercased()] != nil { k += 1; continue }
            let (prev, nxt) = neighbours(k, out)
            var best: (gain: Double, start: Int, end: Int, pieces: [String])? = nil
            for size in 1...3 {
                for start in (k - size + 1)...k {
                    let end = start + size
                    if start < 0 || end > n { continue }
                    if !(start..<end).allSatisfy({ ok[$0] && !out[$0].isEmpty && !out[$0].contains(" ") && PyS.isAlpha(out[$0]) }) { continue }
                    if !(start..<(end - 1)).allSatisfy(adjacentSpace) { continue }
                    let words = Array(out[start..<end])
                    guard let rs = resegment(words) else { continue }
                    let (pieces, score) = rs
                    if pieces.count == 1 {
                        let knownLp = words.filter { !unknown($0, cx) }.map { lex.lp($0) }
                        if let mx = knownLp.max(), lex.lp(pieces[0]) < mx + 0.5 { continue }
                    }
                    var alt = 0.0
                    for j in start..<end { let (p2, n2) = neighbours(j, out); alt += altScore(out[j], p2, n2, cx) }
                    let gain = score - alt
                    if gain >= 1.5 && (best == nil || gain > best!.gain) { best = (gain, start, end, pieces) }
                }
            }
            if let b = best {
                let new = b.pieces.map { p -> String in if let f = personalFix(p), !f.isEmpty { return f }; return p }
                fixes.append(.init(from: out[b.start..<b.end].joined(separator: " "), to: new.joined(separator: " "), rule: "resegment"))
                out[b.start] = new.joined(separator: " ")
                for j in (b.start + 1)..<b.end { out[j] = "" }
                k = b.end
                continue
            }
            if let g = genericCandidate(out[k], prev, nxt), g.0 != out[k] {
                fixes.append(.init(from: out[k], to: g.0, rule: "typo")); out[k] = g.0
            }
            k += 1
        }
    }
}

// MARK: - App loading
extension AutocorrectV2 {
    /// Shared English part of the typo index (word lists + agent vocabulary), built once per process (~0.3-0.6 s).
    nonisolated(unsafe) private static var sharedIndex: (key: String, idx: ACIndex)?
    private static let lock = NSLock()
    static func load(bundle: Bundle = .main, project: String, glossary: (String) -> Data?) -> AutocorrectV2? {
        func res(_ n: String, _ e: String) -> URL? { bundle.url(forResource: n, withExtension: e) }
        guard let wikiU = res("english_wikipedia", "txt"), let tvU = res("us_tv_and_film", "txt") else { return nil }
        let wiki = try? String(contentsOf: wikiU, encoding: .utf8), tv = try? String(contentsOf: tvU, encoding: .utf8)
        let proj = glossary("glossary_" + project)
        var lex = ACLexicon(base: glossary("glossary_base"), proj: proj, vocab: glossary("vocab") ?? glossary("vocab_fallback"),
                            blocklist: glossary("english_blocklist"), wiki: wiki, tv: tv)
        // the user's own words + typo table, learned offline from his labelled messages (tools/actest2 --export)
        var pers = ACPersonal()
        if let u = res("autocorrect_personal", "json"), let d = try? Data(contentsOf: u),
           let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            let uni = (r["uni"] as? [String: Int]) ?? [:]
            var bg: [String: Int] = [:]
            for e in (r["bigrams"] as? [[Any]]) ?? [] where e.count == 3 {
                if let a = e[0] as? String, let b = e[1] as? String, let n = e[2] as? Int { bg[ACLexicon.bkey(a, b)] = n }
            }
            lex.addCorpus(uni: uni, bigrams: bg, exclude: Set((r["exclude"] as? [String]) ?? []))
            pers.single = (r["single"] as? [String: String]) ?? [:]
            pers.phrases = ((r["phrases"] as? [[String]]) ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        }
        // index = shared English part + this project's extra words (glossary / corpus)
        let baseWords = Set(lex.rank.keys).union(lex.vocabN.keys).union(acContractions.keys)
        lock.lock()
        let shared: ACIndex
        if let s = sharedIndex { shared = s.idx } else {
            let w = baseWords.filter { lex.logp[$0] != nil || acContractions[$0] != nil }
            shared = ACIndex(w); sharedIndex = ("en", shared)
        }
        lock.unlock()
        let extra = ACIndex(Array(lex.logp.keys) + Array(acContractions.keys), excluding: shared.wordSet)
        return AutocorrectV2(lex: lex, index: ACCandidates(parts: [shared, extra]), personal: pers)
    }
}
