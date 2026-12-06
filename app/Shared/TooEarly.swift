import SwiftUI
import Foundation

/// 20261102-tooearly: "Sent too early" / "Took too long to send" tags on your own voice-sent messages.
/// Every tag/untag is one JSON line appended to too_early.jsonl (append-only, fsync'd), with a copy of the take's wav in wavs/ so
/// the 60-file take-journal rotation can never delete a tagged take. Local only (no network); never touches sending.
///   Mac:    ~/GrokVoice/tmp/too_early/{too_early.jsonl,sends.json,wavs/}
///   iPhone: <app container>/Documents/wakelog/too_early/...  (devicectl copy, same domain as the take journal)
enum TooEarly {
    static let ruleName = "fixed-quiet-1.0s"
    static let ruleVersion = "v1 runWake: 1.0 s below wakeThr rms (50 ms poll, 100 ms frames)"
    static let endpointWaitS = 1.0
    #if os(iOS)
    static let device = "iphone"
    #else
    static let device = "mac"
    #endif
    static let dir: URL = {
        #if os(iOS)
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("wakelog", isDirectory: true)
        #else
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("GrokVoice/tmp", isDirectory: true)
        #endif
        let d = base.appendingPathComponent("too_early", isDirectory: true)
        try? FileManager.default.createDirectory(at: d.appendingPathComponent("wavs"), withIntermediateDirectories: true)
        return d
    }()
    static let q = DispatchQueue(label: "tooearly", qos: .utility)

    struct Endpoint: Codable {
        var rule = TooEarly.ruleName, version = TooEarly.ruleVersion
        var endpointWaitS = TooEarly.endpointWaitS
        var quietS = 0.0                 // quiet duration measured when the rule fired
        var lastPartial = ""             // the live transcript at the cutoff
        var takeAudioS = 0.0
        var endReason = ""
        var takeEndToTextS: Double?      // TAKE ended -> final text
        var takeEndToPostS: Double?      // TAKE ended -> POST ok
        var speechEndToPostS: Double?    // last speech (take end - quiet) -> POST ok
        // 20261102-wordaware (all optional: older records decode unchanged)
        var tailClass: String?           // fast | extend | neutral | none (no tail probe in time)
        var tailReason: String?
        var endWaitS: Double?            // the quiet the rule actually waited for
        var tailText: String?            // the words the class was decided on (tail of the probe transcript)
        var tailProbeMs: Double?
        var probeReady: Bool?
        var finalReused: Bool?           // the tail-probe transcript was used as the final text (no second Whisper pass)
    }
    struct SendRec: Codable {
        var takeId: String, textHash: String, text: String, agent: String, project: String
        var sentAt: Double, wav: String, ep: Endpoint
    }
    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.timeZone = .current; f.formatOptions = [.withInternetDateTime, .withFractionalSeconds, .withColonSeparatorInTimeZone]
        return f.string(from: d)
    }
    /// One line, appended and fsync'd on the serial queue. Failures only log; nothing here can throw into the caller.
    static func append(_ o: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(o), var d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        d.append(10)
        q.async {
            let f = dir.appendingPathComponent("too_early.jsonl")
            if !FileManager.default.fileExists(atPath: f.path) { FileManager.default.createFile(atPath: f.path, contents: nil) }
            guard let h = try? FileHandle(forWritingTo: f) else { WakeLog.line("TOOEARLY write failed (cannot open \(f.path))"); return }
            h.seekToEndOfFile(); h.write(d); try? h.synchronize(); try? h.close()
        }
    }
    /// Debug hook: --tooearly-selftest (launch arg) or defaults key tooEarlySelfTest=1: tags/untags a synthetic send through the SAME code path.
    static func maybeSelfTest() {
        let want = CommandLine.arguments.contains("--tooearly-selftest") || UserDefaults.standard.bool(forKey: "tooEarlySelfTest")
        guard want else { return }
        UserDefaults.standard.set(false, forKey: "tooEarlySelfTest")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            TooEarlyStore.shared.selfTest()
        }
    }
}

// WORDAWARE-BEGIN
/// 20261102-wordaware: rule "wordaware-v1". When the quiet after speech reaches 0.3 s the app transcribes the take so far (a "tail probe")
/// and looks at the LAST WORDS: finished sentence -> end after 0.7 s; unfinished / filler / odd tail -> wait up to 3.0 s; otherwise 1.5 s.
/// Offline benchmark (/workspace/eot/RESULTS_WORDAWARE.md): 31 clips / 60 mid-thought pauses -> 12 false cutoffs (fixed 1.0 s: 16), median 0.72 s.
/// Pure Foundation: no app types, so it can be unit-tested on its own (tools/wordaware_ut).
enum WordAware {
    static let version = "wordaware-v1"
    static let fastWait = 0.7, extendWait = 3.0, neutralWait = 1.5, probeQuiet = 0.3, maxWait = 3.0
    enum Cls: String {
        case fast, extend, neutral
        var wait: Double { switch self { case .fast: return WordAware.fastWait; case .extend: return min(WordAware.extendWait, WordAware.maxWait); case .neutral: return WordAware.neutralWait } }
    }
    /// ends with one of these = the sentence is unfinished (always)
    static let strict: Set<String> = Set("and but so or because cause cuz then if that the a an to of with like also plus as when while which who for in on at by from into about my our your his her their its this these those whatever".split(separator: " ").map(String.init))
    /// ends with one of these = unfinished unless the text already ends with . ? !
    static let soft: Set<String> = Set("is are was were am be been have has had do does did can could will would should might may not just really very gonna wanna going need needs want let's we i i'm i've we're we've they he she what where how why than kind sort mean know yeah well okay actually basically literally maybe probably you it there here".split(separator: " ").map(String.init))
    static let fillerWord = #"^(u+m+|u+h+|u+h+m+|e+h+|e+r+m*|h+m+|m+h*m+|a+h+|o+h+|mm+|hm+|uh+|ah+|eh+|erm+|huh|ugh+|blah+)$"#
    static let nonSpeech = #"[\[\(\*♪<].*[\]\)\*♪>]\s*$|^\W*$"#
    static let trailPunct = #"(,|…|\.\.\.|-|–|—|:|;)\W*$"#
    static let terminal = #"[.?!]\W*$"#
    static let afterTerminal = #"[.?!]["')\]]*\s+\S+\W*$"#
    static let lastToken = #"\s+\S+\W*$"#
    private static func m(_ pattern: String, _ s: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
    /// [a-z0-9']+ runs of the lowercased text
    static func tokens(_ t: String) -> [String] {
        var out: [String] = [], cur = ""
        for ch in t.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").unicodeScalars {
            if (ch.value >= 97 && ch.value <= 122) || (ch.value >= 48 && ch.value <= 57) || ch == "'" { cur.unicodeScalars.append(ch) }
            else if !cur.isEmpty { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
    /// extend = he is probably still thinking, fast = looks finished, neutral = no word evidence.
    /// isKnown: is this lowercase word a real word (platform spell checker + project terms)? An unknown LAST word is usually a
    /// hallucinated tail token; it extends the wait, except directly after terminal punctuation (gate: drop it, judge the sentence before it).
    static func classify(_ text: String, isKnown: (String) -> Bool, gate: Bool = true) -> (cls: Cls, reason: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return (.neutral, "empty") }
        if m(nonSpeech, t) { return (.extend, "whisper non-speech token") }
        if m(trailPunct, t) { return (.extend, "trailing comma/ellipsis/dash") }
        let toks = tokens(t)
        guard let last = toks.last else { return (.extend, "no words") }
        if m(fillerWord, last) { return (.extend, "filler word '\(last)'") }
        if toks.count >= 2, toks[toks.count - 1] == toks[toks.count - 2] { return (.extend, "repeated word") }
        if toks.count >= 2, ["you know", "i mean", "kind of", "sort of"].contains(toks.suffix(2).joined(separator: " ")) { return (.extend, "filler phrase") }
        let term = m(terminal, t)
        if strict.contains(last) || (soft.contains(last) && !term) { return (.extend, "unfinished: ends with '\(last)'") }
        if !isKnown(last) {
            if gate && m(afterTerminal, t) {
                let rest = t.replacingOccurrences(of: lastToken, with: "", options: .regularExpression)
                let r = classify(rest, isKnown: isKnown, gate: gate)
                return (r.cls, "gate: ignored unknown trailing '\(last)' after terminal punctuation; then \(r.reason)")
            }
            return (.extend, "unknown word '\(last)'")
        }
        if term { return (.fast, "terminal punctuation") }
        return (.neutral, "no terminal punctuation")
    }
}
// WORDAWARE-END

@MainActor final class TooEarlyStore: ObservableObject {
    static let shared = TooEarlyStore()
    @Published private(set) var tags: [String: String] = [:]      // key -> "too_early" | "too_late"
    private var tagIds: [String: String] = [:]
    private var sends: [TooEarly.SendRec] = []
    private static let dayFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyyMMdd"; return f }()

    init() {
        if let d = try? Data(contentsOf: TooEarly.dir.appendingPathComponent("sends.json")), let a = try? JSONDecoder().decode([TooEarly.SendRec].self, from: d) { sends = a }
        if let s = try? String(contentsOf: TooEarly.dir.appendingPathComponent("too_early.jsonl"), encoding: .utf8) {
            for line in s.split(separator: "\n") {
                guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let key = o["key"] as? String else { continue }
                if (o["test"] as? Bool) == true { continue }
                switch o["event"] as? String {
                case "tag": tags[key] = o["kind"] as? String; tagIds[key] = o["tag_id"] as? String
                case "untag": tags[key] = nil; tagIds[key] = nil
                default: break
                }
            }
        }
    }
    private func saveSends() {
        let snap = Array(sends.suffix(300))
        TooEarly.q.async { if let d = try? JSONEncoder().encode(snap) { try? d.write(to: TooEarly.dir.appendingPathComponent("sends.json"), options: .atomic) } }
    }

    // ---- recorded by Voice at the moment a take is sent ----
    func registerSend(takeId: String, text: String, agent: String, project: String, wav: String, ep: TooEarly.Endpoint) {
        sends.removeAll { $0.takeId == takeId }
        sends.append(TooEarly.SendRec(takeId: takeId, textHash: textHash(text), text: text, agent: agent, project: project, sentAt: Date().timeIntervalSince1970, wav: wav, ep: ep))
        saveSends()
    }
    func noteSendDone(takeId: String, takeEndToPostS: Double) {
        guard let i = sends.firstIndex(where: { $0.takeId == takeId }) else { return }
        sends[i].ep.takeEndToPostS = takeEndToPostS
        sends[i].ep.speechEndToPostS = takeEndToPostS + sends[i].ep.quietS
        saveSends()
    }

    // ---- message -> take ----
    func resolve(_ m: Msg) -> (key: String, rec: TooEarly.SendRec?) {
        let h = textHash(stripProject(m.text)), t = m.time.timeIntervalSince1970
        if let r = sends.filter({ $0.textHash == h && abs($0.sentAt - t) < 600 }).min(by: { abs($0.sentAt - t) < abs($1.sentAt - t) }) { return (r.takeId, r) }
        return ("msg-\(h)-\(Self.dayFmt.string(from: m.time))", nil)
    }
    func kind(_ m: Msg) -> String? { m.kind == .user && m.fromApp ? tags[resolve(m).key] : nil }
    func eligible(_ m: Msg) -> Bool { m.kind == .user && m.fromApp && !m.thumb && !m.isImageOnly }

    // ---- the menu actions (and the self-test) ----
    func tag(_ m: Msg, kind: String, agents: [String], test: Bool = false) {
        let (key, rec) = resolve(m)
        if let old = tags[key], old != kind { writeUntag(key: key, kind: old, test: test) }
        let id = UUID().uuidString
        tags[key] = kind; tagIds[key] = id
        var o: [String: Any] = ["event": "tag", "kind": kind, "tag_id": id, "key": key, "ts": TooEarly.iso(Date()), "ts_epoch": Date().timeIntervalSince1970,
                                "tagged_on_device": TooEarly.device, "voice_matched": rec != nil,
                                "origin": rec != nil ? "voice take sent from this device" : "not a take sent from this device (other device, tap, or typed): join by text_hash/sent_at with that device's takes.json",
                                "agent": rec?.agent ?? agents.joined(separator: ","), "project": rec?.project ?? m.project,
                                "transcript_sent": rec?.text ?? stripProject(m.text), "text_hash": textHash(stripProject(m.text)),
                                "msg_time": m.time.timeIntervalSince1970, "msg_time_iso": TooEarly.iso(m.time),
                                "app_build": UserDefaults.standard.string(forKey: "buildTag") ?? "?", "test": test]
        if let r = rec {
            o["take_id"] = r.takeId; o["sent_at"] = r.sentAt; o["sent_at_iso"] = TooEarly.iso(Date(timeIntervalSince1970: r.sentAt))
            let src = WakeLog.dir.appendingPathComponent("wavs/" + r.wav), dst = TooEarly.dir.appendingPathComponent("wavs/" + r.wav)
            o["audio_orig"] = src.path
            let have = FileManager.default.fileExists(atPath: dst.path)
            if have || FileManager.default.fileExists(atPath: src.path) {
                o["audio_copy"] = "wavs/" + r.wav
                if !have { TooEarly.q.sync { try? FileManager.default.copyItem(at: src, to: dst) } }     // on disk before the line says so
            } else { o["audio_copy"] = NSNull(); o["audio_missing"] = true }
            if let d = try? JSONEncoder().encode(r.ep), let e = try? JSONSerialization.jsonObject(with: d) { o["endpoint"] = e }
        }
        TooEarly.append(o)
        WakeLog.line("TOOEARLY tag \(kind)\(test ? " (selftest)" : "") key=\(key) matched=\(rec != nil) -> \(TooEarly.dir.path)/too_early.jsonl")
    }
    func untag(_ m: Msg) {
        let key = resolve(m).key
        guard let k = tags[key] else { return }
        writeUntag(key: key, kind: k, test: false)
    }
    private func writeUntag(key: String, kind: String, test: Bool) {
        let tid = tagIds[key]
        tags[key] = nil; tagIds[key] = nil
        TooEarly.append(["event": "untag", "kind": kind, "tag_id": tid ?? NSNull(), "key": key, "ts": TooEarly.iso(Date()), "ts_epoch": Date().timeIntervalSince1970,
                         "tagged_on_device": TooEarly.device, "take_id": key.hasPrefix("msg-") ? NSNull() : key, "test": test || key.hasPrefix("selftest")])
        WakeLog.line("TOOEARLY untag \(kind)\(test ? " (selftest)" : "") key=\(key)")
    }
    func selfTest() {
        let wd = WakeLog.dir.appendingPathComponent("wavs")
        let wavs = ((try? FileManager.default.contentsOfDirectory(atPath: wd.path)) ?? []).filter { $0.hasPrefix("take_") && $0.hasSuffix(".wav") }.sorted()
        let wav = wavs.last ?? "none.wav"
        let text = "SELFTEST too-early debug tag \(WakeLog.fileStamp())"
        var m = Msg(id: "selftest-" + UUID().uuidString, time: Date(), text: text, kind: .user); m.fromApp = true
        var ep = TooEarly.Endpoint(); ep.quietS = 1.0; ep.lastPartial = "this is the last partial words"; ep.takeAudioS = 1; ep.endReason = "wake: 1.0 s quiet (selftest)"
        ep.takeEndToTextS = 0.5; ep.takeEndToPostS = 0.9; ep.speechEndToPostS = 1.9
        registerSend(takeId: "selftest-" + WakeLog.fileStamp(), text: text, agent: "claude", project: defaultProjectId, wav: wav, ep: ep)
        WakeLog.line("TOOEARLY selftest start (wav \(wav))")
        tag(m, kind: "too_early", agents: ["claude"], test: true)
        untag(m)
        tag(m, kind: "too_late", agents: ["claude"], test: true)
        untag(m)
        WakeLog.line("TOOEARLY selftest done")
    }
}

/// Context-menu items for your own sent messages: identical on iOS and macOS.
struct TooEarlyMenuItems: View {
    let msg: Msg
    var agents: [String] = []
    @ObservedObject var te = TooEarlyStore.shared
    var body: some View {
        if te.eligible(msg) {
            let k = te.kind(msg)
            if k == "too_early" {
                Button { te.untag(msg) } label: { Label("Not too early", systemImage: "arrow.uturn.backward") }
            } else {
                Button { te.tag(msg, kind: "too_early", agents: agents) } label: { Label("Sent too early", systemImage: "hourglass") }
            }
            if k == "too_late" {
                Button { te.untag(msg) } label: { Label("Not too slow", systemImage: "arrow.uturn.backward") }
            } else {
                Button { te.tag(msg, kind: "too_late", agents: agents) } label: { Label("Took too long to send", systemImage: "tortoise") }
            }
        }
    }
}
/// Tiny marker beside a tagged message.
struct TooEarlyMark: View {
    let msg: Msg
    @ObservedObject var te = TooEarlyStore.shared
    var body: some View {
        if let k = te.kind(msg) {
            Image(systemName: k == "too_early" ? "hourglass" : "tortoise").font(.system(size: 9)).foregroundStyle(.secondary).opacity(0.7)
                .offset(x: -13, y: -2).accessibilityLabel(k == "too_early" ? "Tagged: sent too early" : "Tagged: took too long to send")
        }
    }
}
