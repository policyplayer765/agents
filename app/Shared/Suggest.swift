import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// On-device typing suggestions. Vocabulary = bundled vocab.json (from the PC, agent-authored text only; fallback
/// bundled) + words from AGENT messages/thinking currently loaded (recent weighs more). Never learns from what
/// Satoshi types, accepts or rejects. Prefix completion, typo correction (Damerau-Levenshtein <= 2, keyboard
/// adjacency weighted), next-word from phrases.
@MainActor final class Suggester {
    static let shared = Suggester()
    struct Entry { var display: String; var n: Double; var agents: [String: Double]; var recent: Double; var recentAgents: [String: Double] }
    private var base: [String: Entry] = [:]
    private var merged: [String: Entry] = [:]
    private var keys: [String] = []                       // sorted lowercase keys
    private var byLen: [Int: [String]] = [:]
    private var next: [String: [(String, Double)]] = [:]  // phrases: word -> following words
    private var builtFor = -1
    private(set) var version = ""

    init() {
        loadVocab()
        rebuild(conversation: [])
    }

    private func loadVocab() {
        let url = Bundle.main.url(forResource: "vocab", withExtension: "json") ?? Bundle.main.url(forResource: "vocab_fallback", withExtension: "json")
        guard let url, let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        version = "\(root["version"] ?? "?")/\(root["built_at"] ?? "")"
        for w in root["words"] as? [[String: Any]] ?? [] {
            guard let s = w["w"] as? String, s.count >= 2 else { continue }
            let n = (w["n"] as? NSNumber)?.doubleValue ?? 1
            var ag: [String: Double] = [:]
            for (k, v) in w["agents"] as? [String: Any] ?? [:] { ag[k] = (v as? NSNumber)?.doubleValue ?? 0 }
            let k = s.lowercased()
            if var e = base[k] { e.n += n; base[k] = e } else { base[k] = Entry(display: s, n: n, agents: ag, recent: 0, recentAgents: [:]) }
        }
        for p in root["phrases"] as? [Any] ?? [] {
            var text = "", n = 1.0
            if let s = p as? String { text = s }
            else if let d = p as? [String: Any] {
                text = (d["p"] ?? d["phrase"] ?? d["text"] ?? d["w"]) as? String ?? ""
                n = (d["n"] as? NSNumber)?.doubleValue ?? 1
            }
            let ws = text.lowercased().split(separator: " ").map(String.init)
            guard ws.count >= 2 else { continue }
            for i in 0..<(ws.count - 1) { next[ws[i], default: []].append((ws[i + 1], n)) }
        }
        for k in next.keys { next[k]!.sort { $0.1 > $1.1 }; if next[k]!.count > 12 { next[k] = Array(next[k]!.prefix(12)) } }
        learnSystemWords()
    }

    /// Agent-authored text only (callers pass .agent / .thinking messages). Recent messages weigh more.
    func update(conversation: [(agent: Agent, msg: Msg)]) {
        guard conversation.count != builtFor else { return }
        rebuild(conversation: conversation)
    }

    private static let tokenRE = try! NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9_'-]{1,29}")
    private func rebuild(conversation: [(agent: Agent, msg: Msg)]) {
        builtFor = conversation.count
        var m = base
        let now = Date()
        for (a, msg) in conversation.suffix(600) where msg.kind != .user {
            let w = exp(-now.timeIntervalSince(msg.time) / (6 * 3600))        // ~6h decay
            let t = msg.text
            for r in Self.tokenRE.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                guard let rr = Range(r.range, in: t) else { continue }
                let s = String(t[rr]), k = s.lowercased()
                if var e = m[k] { e.recent += w; e.recentAgents[a.rawValue, default: 0] += w; m[k] = e }
                else { m[k] = Entry(display: s, n: 0, agents: [:], recent: w, recentAgents: [a.rawValue: w]) }
            }
        }
        merged = m.filter { $0.value.n >= 2 || $0.value.recent >= 0.5 }
        keys = merged.keys.sorted()
        byLen = Dictionary(grouping: keys, by: { $0.count })
    }

    private func score(_ e: Entry, _ agent: Agent?) -> Double {
        let match = agent.map { (e.agents[$0.rawValue] ?? 0) + (e.recentAgents[$0.rawValue] ?? 0) > 0 } ?? false
        return log(1 + e.n + 20 * e.recent) * (1 + min(2, e.recent)) * (match ? 1.6 : 1)
    }

    func known(_ w: String) -> Bool { merged[w.lowercased()] != nil }

    /// Three suggestions for the word being typed (or the next word after a space).
    func suggest(_ text: String, agent: Agent?) -> [String] {
        if text.isEmpty { return [] }
        if text.last == " " || text.last == "\n" {
            guard let prev = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).last.map({ String($0).lowercased().trimmingCharacters(in: .punctuationCharacters) }),
                  let nx = next[prev] else { return [] }
            return nx.prefix(3).map { merged[$0.0]?.display ?? $0.0 }
        }
        let word = currentWord(text)
        guard word.count >= 1 else { return [] }
        let p = word.lowercased()
        var out: [(String, Double)] = []
        // prefix range in the sorted keys
        var lo = 0, hi = keys.count
        while lo < hi { let mid = (lo + hi) / 2; if keys[mid] < p { lo = mid + 1 } else { hi = mid } }
        var i = lo
        while i < keys.count, keys[i].hasPrefix(p), out.count < 400 {
            if keys[i] != p, let e = merged[keys[i]] { out.append((e.display, score(e, agent))) }
            i += 1
        }
        out.sort { $0.1 > $1.1 }
        var res = out.prefix(3).map { $0.0 }
        if res.count < 3 && p.count >= 3 && merged[p] == nil {
            for (w, _) in corrections(p, agent: agent) where !res.contains(w) { res.append(w); if res.count == 3 { break } }
        }
        return res.map { matchCase($0, word) }
    }

    /// High-confidence domain typo fix for a just-finished word, else nil.
    func autofix(_ word: String, agent: Agent?) -> String? {
        let w = word.lowercased()
        guard w.count >= 5, merged[w] == nil, !Self.systemKnows(word) else { return nil }
        let c = corrections(w, agent: agent)
        guard let best = c.first, best.1 <= 1.0, (merged[best.0.lowercased()]?.n ?? 0) + (merged[best.0.lowercased()]?.recent ?? 0) * 10 >= 5 else { return nil }
        if c.count > 1, c[1].1 <= best.1 { return nil }                              // ambiguous
        return matchCase(best.0, word)
    }

    private func corrections(_ w: String, agent: Agent?) -> [(String, Double)] {
        let n = w.count
        var out: [(String, Double, Double)] = []
        let a = Array(w)
        for len in max(2, n - 2)...(n + 2) {
            for k in byLen[len] ?? [] {
                guard let f = k.first, let wf = a.first, f == wf || Self.adjacent(f, wf) else { continue }
                let d = Self.dl(a, Array(k), cap: 2)
                if d <= 2, let e = merged[k] { out.append((e.display, d, score(e, agent))) }
            }
        }
        out.sort { $0.1 != $1.1 ? $0.1 < $1.1 : $0.2 > $1.2 }
        return out.prefix(5).map { ($0.0, $0.1) }
    }

    // Damerau-Levenshtein (optimal string alignment), substitution of adjacent keys costs 0.5.
    static func dl(_ a: [Character], _ b: [Character], cap: Double) -> Double {
        let n = a.count, m = b.count
        if abs(n - m) > Int(cap) { return cap + 1 }
        var d = [[Double]](repeating: [Double](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = Double(i) }
        for j in 0...m { d[0][j] = Double(j) }
        for i in 1...max(1, n) where n > 0 {
            var rowMin = Double.infinity
            for j in 1...max(1, m) where m > 0 {
                let sub: Double = a[i - 1] == b[j - 1] ? 0 : (adjacent(a[i - 1], b[j - 1]) ? 0.5 : 1)
                var v = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + sub)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { v = min(v, d[i - 2][j - 2] + 1) }
                d[i][j] = v; rowMin = min(rowMin, v)
            }
            if rowMin > cap { return cap + 1 }
        }
        return d[n][m]
    }

    private static let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map(Array.init)
    private static let pos: [Character: (Int, Int)] = {
        var p: [Character: (Int, Int)] = [:]
        for (r, row) in rows.enumerated() { for (c, ch) in row.enumerated() { p[ch] = (r, c) } }
        return p
    }()
    static func adjacent(_ x: Character, _ y: Character) -> Bool {
        guard let a = pos[Character(x.lowercased())], let b = pos[Character(y.lowercased())] else { return false }
        return abs(a.0 - b.0) <= 1 && abs(a.1 - b.1) <= 1 && !(a == b)
    }

    func currentWord(_ text: String) -> String {
        String(text.reversed().prefix { !$0.isWhitespace && !"([{\"'`".contains($0) }.reversed())
    }
    private func matchCase(_ s: String, _ typed: String) -> String {
        if let f = typed.first, f.isUppercase, s.first?.isLowercase == true { return s.prefix(1).uppercased() + s.dropFirst() }
        return s
    }

    static func systemKnows(_ w: String) -> Bool {
        #if os(iOS)
        let c = UITextChecker()
        return c.rangeOfMisspelledWord(in: w, range: NSRange(location: 0, length: (w as NSString).length), startingAt: 0, wrap: false, language: "en_US").location == NSNotFound
        #else
        return NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0).location == NSNotFound   // read-only check
        #endif
    }

    /// iOS only: teach this app's text checker the domain words so the red underline doesn't fight suggestions.
    /// (Mac: deliberately not done, NSSpellChecker.learnWord is system-wide.)
    private func learnSystemWords() {
        #if os(iOS)
        let key = "learnedVocab"
        guard UserDefaults.standard.string(forKey: key) != version else { return }
        for (_, e) in base.sorted(by: { $0.value.n > $1.value.n }).prefix(1500) where e.n >= 5 && e.display.count >= 3 {
            if !UITextChecker.hasLearnedWord(e.display) { UITextChecker.learnWord(e.display) }
        }
        UserDefaults.standard.set(version, forKey: key)
        #endif
    }
}
