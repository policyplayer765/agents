import Foundation
import AVFoundation

/// Read-aloud: the PC (tts_publish.py) renders each FINAL agent reply with the same Kokoro voices and speed as the PC
/// voice (Claude af_heart, Grok am_michael, Codex bm_george; 1.2x short -> 1.5x long) and publishes the audio as a
/// robot,tts attachment on example-group. Thinking, interim, activity, compact, usage, mail and user messages are
/// never rendered. This plays them in order, at the base speed x the user's speed setting.
/// Playback goes through the mic's own AVAudioEngine (voice processing on), so echo cancellation has the read-aloud
/// as its reference and the "stop" detector hears the user, not the reply.
/// One device: only an open (foreground) app reads, and if the Mac and iPhone are both open the first to claim it
/// (robot,claim, same arbiter as the wake word) reads it; the other stays quiet. Wake detection pauses while reading.
struct TTSMeta: Decodable {
    let type: String
    let agent: String
    let msg_id: String
    let hash: String
    let part: Int
    let parts: Int
    let voice: String?
    let speed: Double?
    let seconds: Double?
    let at: Double
    var text: String? = nil
}

@MainActor final class Speaker: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = Speaker()
    @Published var on: Bool = UserDefaults.standard.bool(forKey: "readAloud") {
        didSet { UserDefaults.standard.set(on, forKey: "readAloud"); if !on { stop() } }
    }
    @Published var speed: Double = (UserDefaults.standard.object(forKey: "readSpeed") as? Double) ?? 1.0 {
        didSet { UserDefaults.standard.set(speed, forKey: "readSpeed"); fallback?.rate = Float(speed); Voice.shared.audio.setPlaybackRate(Float(speed)) }
    }
    @Published var playing: Agent?
    private enum Own { case deciding, yes, no }
    private var own: [String: Own] = [:]
    private var parts: [String: [Int: Data]] = [:]
    private var nextPart: [String: Int] = [:]
    private struct Item { let id: String; let msg: String; let agent: Agent; let data: Data; let text: String }
    private var queue: [Item] = []
    private var fallback: AVAudioPlayer?
    private var fallbackSession = false
    private var gen = 0                              // bumps on stop: late completions of a stopped part are ignored
    private var metas: [String: TTSMeta] = [:]
    /// What is playing now (for the stop detector's independence check).
    private(set) var current: (msg: String, text: String, start: Date, wallDuration: Double, env: [Float], rate: Double)?
    var isPlaying: Bool { current != nil }
    /// Bench hooks: force on (not saved), volume, report each played part / stop.
    var benchForce = false
    var benchVolume: Float = 1
    var onPlay: ((TTSMeta?, String, Double) -> Void)?
    var onEnd: ((String, Bool) -> Void)?             // (part id, stopped by voice)

    func ingest(_ m: TTSMeta, url: String, live: Bool) {
        guard on || benchForce, live, m.type == "tts", Voice.shared.foreground || benchForce, Date().timeIntervalSince1970 - m.at < 120,
              let a = Agent(rawValue: m.agent) else { return }
        if own[m.msg_id] == .no { return }
        Task {
            guard let data = await Store.shared.fetchFile(url) else { NSLog("[Speak] download failed %@ part %d", m.msg_id, m.part); return }
            parts[m.msg_id, default: [:]][m.part] = data
            metas["\(m.msg_id)|\(m.part)"] = m
            if own[m.msg_id] == nil {
                own[m.msg_id] = .deciding
                nextPart[m.msg_id] = 1
                let c = Voice.shared.arbiter.claim(key: "tts-" + m.msg_id, wakeAt: Date().timeIntervalSince1970, text: m.hash)
                let (win, w) = await Voice.shared.arbiter.decide(c)
                if own[m.msg_id] == .no { return }   // stopped (here or on the other device) while deciding
                own[m.msg_id] = win ? .yes : .no
                NSLog("[Speak] %@ reply %@: %@", a.name, m.msg_id, win ? "this device reads it" : "read on \(w?.device ?? "the other device")")
                if !win { parts[m.msg_id] = nil; return }
            }
            guard own[m.msg_id] == .yes else { return }
            while let n = nextPart[m.msg_id], let d = parts[m.msg_id]?[n] {
                queue.append(Item(id: m.msg_id + "|\(n)", msg: m.msg_id, agent: a, data: d, text: metas["\(m.msg_id)|\(n)"]?.text ?? ""))
                parts[m.msg_id]?[n] = nil; nextPart[m.msg_id] = n + 1
            }
            playNext()
        }
    }

    /// Bench: play local audio as if it were a reply part.
    func playLocal(_ data: Data, text: String, msg: String = "bench") {
        own[msg] = .yes
        queue.append(Item(id: msg + "|1", msg: msg, agent: .claude, data: data, text: text))
        playNext()
    }

    private func playNext() {
        if current != nil { return }
        guard !queue.isEmpty, !Voice.shared.recording else { if queue.isEmpty { finished() }; return }
        let item = queue.removeFirst()
        guard own[item.msg] == .yes else { playNext(); return }
        // Hard silent-wake gate: while Hey Claude/Codex/Grok owns the floor, never play Grok audio
        // (blocks Grok-agent filler at the player; Claude/Codex replies still play).
        if item.agent == .grok, Voice.shared.grokAudioBlocked {
            NSLog("[Speak] drop Grok TTS %@ — silent-wake gate (no Grok audio)", item.id)
            own[item.msg] = .no
            playNext()
            return
        }
        // Gate FIRST: pause Agents wake and publish TTS-playing state before any audio can reach the mic path.
        Voice.shared.speaking = true                 // the wake word never hears our own reading
        Voice.shared.ensureEngine()                  // mic engine on (echo cancellation + stop detector)
        Voice.shared.reassertTTSSession()            // ensureEngine's standby is mixable; reclaim exclusive for TTS
        gen += 1
        let g = gen
        let rate = speed
        if let (dur, env) = Voice.shared.audio.play(item.data, rate: Float(rate), volume: benchVolume, done: { [weak self] in
            Task { @MainActor in self?.partDone(g, item.id) }
        }) {
            current = (item.msg, item.text, Date(), dur / rate, env, rate)
            playing = item.agent
            onPlay?(metas[item.id], item.id, dur)
            NSLog("%@", String(format: "[Speak] playing %@ (%.1f s at %.2fx, echo-cancelled engine)", item.id, dur, rate))
            return
        }
        // Fallback (no mic permission / engine unavailable): plain player, no stop word.
        // Do NOT mixWithOthers: a concurrent Grok Bot voice call must not keep capturing speaker TTS.
        guard let p = try? AVAudioPlayer(data: item.data) else { playNext(); return }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.defaultToSpeaker])
        try? AVAudioSession.sharedInstance().setActive(true)
        fallbackSession = true
        #endif
        p.enableRate = true; p.rate = Float(rate); p.delegate = self; p.volume = benchVolume
        p.prepareToPlay(); fallback = p
        current = (item.msg, item.text, Date(), p.duration / rate, [], rate)
        playing = item.agent
        p.play()
        onPlay?(metas[item.id], item.id, p.duration)
        NSLog("[Speak] playing %@ with the plain player (no echo-cancelled engine)", item.id)
    }

    private func partDone(_ g: Int, _ id: String) {
        guard g == gen else { return }
        current = nil; fallback = nil
        onEnd?(id, false)
        playNext()
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.partDone(self.gen, "fallback") }
    }

    private func releaseFallbackSession() {
        #if os(iOS)
        if fallbackSession {
            fallbackSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    private func finished() {
        playing = nil
        releaseFallbackSession()
        Task { @MainActor in
            // 400 ms tail: speaker echo / room reverb must die before wake or Grok Bot can hear again.
            try? await Task.sleep(for: .milliseconds(400))
            if self.current == nil && self.queue.isEmpty { Voice.shared.speaking = false }
        }
    }

    /// Stop now (toggle off, you start talking, or "stop").
    func stop() {
        gen += 1
        queue.removeAll()
        Voice.shared.audio.stopPlayback()
        fallback?.stop(); fallback = nil
        releaseFallbackSession()
        current = nil
        for (k, v) in own where v != .no { own[k] = .no }
        finished()
    }

    /// The user said "stop": stop here, drop the rest of this reply, and tell the other device.
    func stopByVoice() {
        guard let msg = current?.msg else { return }
        stop()
        onEnd?(msg, true)
        if !(benchForce) { Voice.shared.arbiter.announce(key: "tts-" + msg, phase: "stop") }
    }
    /// The other device heard "stop" for this reply.
    func remoteStop(_ key: String) {
        guard key.hasPrefix("tts-") else { return }
        let msg = String(key.dropFirst(4))
        own[msg] = .no; parts[msg] = nil
        if current?.msg == msg || queue.contains(where: { $0.msg == msg }) { stop() }
        NSLog("[Speak] reply %@ stopped on the other device", msg)
    }

    /// Independence check: does the reading contain "stop" within ±1.5 s of this wall-clock time?
    func textSaysStop(near t: Date) -> Bool {
        guard let c = current, !c.text.isEmpty else { return false }
        let lower = c.text.lowercased()
        let n = Double(max(1, lower.count))
        var r = lower.startIndex..<lower.startIndex
        while let f = lower.range(of: "stop", range: r.upperBound..<lower.endIndex) {
            let frac = Double(lower.distance(from: lower.startIndex, to: f.lowerBound)) / n
            if abs(c.start.addingTimeInterval(frac * c.wallDuration).timeIntervalSince(t)) <= 1.5 { return true }
            r = f
        }
        return false
    }
    /// Output envelope (100 ms bins at the played speed) between two wall times.
    func outputEnvelope(from a: Date, to b: Date) -> [Float] {
        guard let c = current, !c.env.isEmpty else { return [] }
        var out: [Float] = []
        var t = a
        while t < b {
            let i = Int(t.timeIntervalSince(c.start) * c.rate * 10)
            out.append(i >= 0 && i < c.env.count ? c.env[i] : 0)
            t = t.addingTimeInterval(0.1)
        }
        return out
    }
}
