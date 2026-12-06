import Foundation

/// Wake-word parsing (pure, unit-tested in tools/wakewords_test). "Grok Bot" is NOT the Grok coding agent: an utterance
/// addressed to Grok Bot ("hey Grok Bot", "Grok bot", "grokbot", mishears "grok but" / "grok bought") is ignored by
/// the Agents app entirely. Root case 2026-10-22 18:15:23 (UTC+2): "Hey Grok Bot, what is this bridge test…" was sent
/// to the Grok agent because "hey grok\b" matched before "bot".
enum WakeWords {
    static let aliases: [(Agent, String)] = [(.grok, "grok|grock|groc|grog|croc|brock|grogg|groq|rock"), (.claude, "claude|claud|cloud|clod|clode|claudia"), (.codex, "codex|codecs|code x|codec|kodex")]
    private static let grokNames = "grok|grock|groc|grog|croc|brock|grogg|groq|rock|grow|growk"
    private static let botWords = "bot|bots|but|bought|butt|boat|bod|bart|bott"
    /// Addressed to Grok Bot: "<greeting>? grok bot" within the first ~20 characters (a stray word before it is fine).
    static func isGrokBot(_ t: String) -> Bool {
        let re = "\\b(?:(?:hey|hi|hay|okay|ok)[\\s,.!]+)?(?:(?:\(grokNames))[\\s,-]*(?:\(botWords))|grokbots?|grockbot|groqbot)\\b"
        guard let r = t.range(of: re, options: [.regularExpression, .caseInsensitive]) else { return false }
        guard t.distance(from: t.startIndex, to: r.lowerBound) <= 20 else { return false }
        // "Hey Claude, ask Grok Bot…" is addressed to Claude: no other agent named before it.
        let before = String(t[..<r.lowerBound])
        return !aliases.contains { $0.0 != .grok && before.range(of: "\\b(\($0.1))\\b", options: [.regularExpression, .caseInsensitive]) != nil }
    }
    /// Group view / dictation: a leading "Hey Codex/Claude/Grok" picks the target and is stripped (never for Grok Bot).
    static func heyPrefix(_ t: String) -> (Agent, String)? {
        if isGrokBot(t) { return nil }
        for (a, names) in aliases {
            let re = "^\\s*(hey|hi|hay)[\\s,]+(\(names))\\b[\\s,.:!?-]*"
            if let r = t.range(of: re, options: [.regularExpression, .caseInsensitive]) {
                return (a, String(t[r.upperBound...]).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }
    /// The utterance opens with a greeting and has at most 3 words ("Hey Cortex", "Hey, Kodak!"): a wake attempt whose name was misheard.
    static func startsWithGreeting(_ t: String) -> Bool {
        let w = t.split(whereSeparator: { !$0.isLetter && $0 != "'" })
        guard let f = w.first?.lowercased(), w.count <= 3 else { return false }
        return ["hey", "hi", "hay", "okay", "ok", "yo", "hello", "eh", "ay"].contains(f)
    }
    /// Wake word in a Whisper transcript: "Hey <agent>" near the start (a stray word before it is tolerated).
    static func wakeMatch(_ t: String) -> (Agent, String)? {
        if isGrokBot(t) { return nil }
        var best: (Agent, Range<String.Index>)?
        for (a, names) in aliases {
            let re = "\\b(hey|hi|hay|okay|ok|yo|hello|eh|ay)[\\s,.!]+(\(names))\\b[\\s,.:!?-]*"
            if let r = t.range(of: re, options: [.regularExpression, .caseInsensitive]),
               t.distance(from: t.startIndex, to: r.lowerBound) <= 16, best == nil || r.lowerBound < best!.1.lowerBound { best = (a, r) }
        }
        guard let (a, r) = best else { return nil }
        let rest = String(t[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (a, rest.prefix(1).uppercased() + rest.dropFirst())
    }
}
