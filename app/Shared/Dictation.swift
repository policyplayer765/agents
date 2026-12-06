import Foundation
#if os(macOS)
import AppKit

/// Mac: Superwhisper dictation (hold Right Option, speak, release) auto-sends like iPhone dictation.
/// Superwhisper is set to "simulate keypresses": it types the transcript into the focused field as a fast burst of
/// synthetic keystrokes after the Option release, and never presses Return, so nothing was sent.
/// Rule: Option pressed and released ON ITS OWN (no other key or modifier while held), then within 15 s the draft
/// grows by >= 2 characters either in one insertion (paste path) or as a burst faster than any human (< 40 ms per
/// change), and stays unchanged for 400 ms -> send. Normal typing, Cmd+V without an Option tap, and Option+Return don't trigger.
final class OptionTap {
    static let shared = OptionTap()
    private(set) var lastRelease: Date?
    private var down = false, clean = false
    private var installed = false
    func install() {
        guard !installed else { return }
        installed = true
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] e in self?.handle(e); return e }
        _ = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] e in self?.handle(e) }
    }
    func handle(_ e: NSEvent, now: Date = Date()) {
        if e.type == .keyDown { if down { clean = false }; return }           // e.g. Option+Return: not a lone tap
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if f == .option { if !down { down = true; clean = true } }
        else if f.isEmpty { if down && clean { lastRelease = now }; down = false; clean = false }
        else { clean = false; if !f.contains(.option) { down = false } }
    }
    func consume() { lastRelease = nil }
}

/// Tracks the draft changes after a lone Option tap and decides when a dictation insertion is complete.
struct DictationBurst {
    var start: Date?, last: Date?
    var base = "", changes = 0
    static let window: TimeInterval = 15, settle: TimeInterval = 0.4, maxHumanInterval: TimeInterval = 0.04
    /// Call on every draft change. Returns true when this change belongs to a dictation burst (a settle check should follow).
    mutating func changed(old: String, new: String, optionRelease: Date?, now: Date = Date()) -> Bool {
        guard let r = optionRelease, now.timeIntervalSince(r) <= Self.window, now >= r, new.count > old.count || start != nil else { reset(); return false }
        if start == nil { start = now; base = old; changes = 0 }
        changes += 1; last = now
        return true
    }
    /// After `settle` with no further change: is it a dictation insertion?
    func isDictation(current: String, now: Date = Date()) -> Bool {
        guard let s = start, let l = last, now.timeIntervalSince(l) >= Self.settle - 0.01, current.hasPrefix(base) || base.isEmpty else { return false }
        let added = current.count - base.count
        guard added >= 2 else { return false }
        if changes == 1 { return true }                                      // one insertion (pasteboard path)
        return l.timeIntervalSince(s) / Double(changes - 1) < Self.maxHumanInterval   // synthetic keystroke burst
    }
    mutating func reset() { start = nil; last = nil; base = ""; changes = 0 }

    /// --dictation-bench: synthetic Option events + draft changes through the real OptionTap/DictationBurst. Nothing is sent.
    @MainActor static func bench() -> String {
        func flags(_ f: NSEvent.ModifierFlags, _ code: UInt16 = 61) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: f, timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
        }
        func key(_ c: String, _ f: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: f, timestamp: 0, windowNumber: 0, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 36)!
        }
        struct Case { let name: String; let optionTap: Bool; let optionReturn: Bool; let delay: Double; let text: String; let interval: Double; let chunked: Bool }
        let cases = [
            Case(name: "Superwhisper typed burst (simulated keypresses, 8 ms/char)", optionTap: true, optionReturn: false, delay: 1.2, text: "Hey Grok, check the build status", interval: 0.008, chunked: false),
            Case(name: "Superwhisper paste (one insertion)", optionTap: true, optionReturn: false, delay: 0.9, text: "Testing one two three", interval: 0, chunked: true),
            Case(name: "Cmd+V paste, no Option tap", optionTap: false, optionReturn: false, delay: 0.5, text: "pasted text here", interval: 0, chunked: true),
            Case(name: "normal typing after an Option tap (150 ms/char)", optionTap: true, optionReturn: false, delay: 1.0, text: "hello there", interval: 0.15, chunked: false),
            Case(name: "Option+Return newline, then a paste", optionTap: false, optionReturn: true, delay: 0.5, text: "second line", interval: 0, chunked: true),
            Case(name: "insertion 20 s after the Option tap", optionTap: true, optionReturn: false, delay: 20, text: "late text", interval: 0, chunked: true),
        ]
        var out: [String] = []
        for c in cases {
            let tap = OptionTap()
            let t0 = Date(timeIntervalSince1970: 1_000_000)
            if c.optionTap { tap.handle(flags(.option), now: t0); tap.handle(flags([]), now: t0.addingTimeInterval(0.8)) }
            if c.optionReturn { tap.handle(flags(.option), now: t0); tap.handle(key("\r", .option), now: t0.addingTimeInterval(0.2)); tap.handle(flags([]), now: t0.addingTimeInterval(0.3)) }
            var b = DictationBurst()
            var draft = "", now = t0.addingTimeInterval(0.8 + c.delay)
            let pieces: [String] = c.chunked ? [c.text] : c.text.map { String($0) }
            for p in pieces { let old = draft; draft += p; _ = b.changed(old: old, new: draft, optionRelease: tap.lastRelease, now: now); now = now.addingTimeInterval(c.interval) }
            let fire = b.isDictation(current: draft, now: now.addingTimeInterval(0.4))
            var route = ""
            if fire { if let (a, rest) = Voice.heyPrefix(draft) { route = " -> to \(a.name): \"\(rest)\"" } else { route = " -> to the chat's agent: \"\(draft)\"" } }
            out.append("\(c.name): \(fire ? "AUTO-SEND" : "no send")\(route)")
        }
        return out.joined(separator: "\n")
    }
}
#endif
