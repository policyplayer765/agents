import Foundation

/// "Hold" for voice messages (2026-10-22). Runs on the RAW Whisper text, before autocorrect.
///  - last word "hold" (also "hold on", "hold please", "okay hold", "Hold.", "hold,") -> don't send; keep the text in a
///    per-agent buffer and keep listening. Whisper mishears "old" / "holed" / "hole" count only as a standalone final
///    token: the whole utterance, after a comma/period/etc., after "okay"/"oh", or followed by "on".
///  - last words "shut up" / "send it" -> send the buffer plus this text now, those words stripped.
///  - anything else -> send the buffer (if any) plus this text as ONE message.
/// "hold" anywhere but at the end ("hold the position") is never a trigger.
enum VoiceHold {
    enum Action: Equatable { case hold, send, normal }

    private static let tail = #"(?:[\s,.!]+(?:on|please)){0,2}[\s\p{P}]*$"#
    private static let lead = #"(?:(?:okay|ok|oh|um|uh|and)[\s,.!]+)?"#
    private static let holdRe = try! NSRegularExpression(pattern: #"(?:^|[\s\p{P}]+)"# + lead + "hold" + tail, options: [.caseInsensitive])
    // Mishears: standalone only (start, punctuation before it, or okay/oh before it) ...
    private static let mishearRe = try! NSRegularExpression(pattern: #"(?:^\s*|[,.;:!?…—–-]\s*|(?:^|\s)(?:okay|ok|oh)[\s,.!]+)(?:old|holed|hole)"# + tail, options: [.caseInsensitive])
    // ... or "old on" / "hole on" anywhere at the end.
    private static let mishearOnRe = try! NSRegularExpression(pattern: #"(?:^|[\s\p{P}]+)"# + lead + #"(?:old|holed|hole)[\s,.!]+on(?:[\s,.!]+please)?[\s\p{P}]*$"#, options: [.caseInsensitive])
    private static let sendRe = try! NSRegularExpression(pattern: #"(?:^|[\s\p{P}]+)"# + lead + #"(?:shut[\s-]+up|send\s+it)(?:[\s,.!]+(?:please|now)){0,2}[\s\p{P}]*$"#, options: [.caseInsensitive])

    static func classify(_ raw: String) -> (Action, String) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = NSRange(t.startIndex..., in: t)
        for (re, act) in [(sendRe, Action.send), (holdRe, .hold), (mishearOnRe, .hold), (mishearRe, .hold)] {
            if let m = re.firstMatch(in: t, range: r), let rr = Range(m.range, in: t) {
                return (act, clean(String(t[..<rr.lowerBound])))
            }
        }
        return (.normal, t)
    }
    /// Trailing separators left after stripping ("busy, hold." -> "busy").
    static func clean(_ s: String) -> String {
        var s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let c = s.last, ",;:—–-".contains(c) { s.removeLast(); s = s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return s
    }
    static func append(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? b : b.isEmpty ? a : a + " " + b
    }
    /// One utterance against the agent's buffer: (buffer after, text to send now). nil buffer = not holding.
    static func step(buffer: String?, raw: String) -> (buffer: String?, send: String?) {
        let (act, piece) = classify(raw)
        let combined = append(buffer ?? "", piece)
        if act == .hold { return (combined, nil) }
        return (nil, combined.isEmpty ? nil : combined)
    }
    /// Silence while holding: after this the mic stops (the draft is kept, never auto-sent).
    static let idleStop: TimeInterval = 600
}
