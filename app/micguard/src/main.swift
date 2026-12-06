// micguard: hears "hey Codex / Claude / Grok" on the Mac mic and mutes the Mac's default input so Grok Bot's
// call on the Mac stops getting audio. Primary detection is low-latency openWakeWord (oww_watch.py on the
// already-converted 16 kHz tap) so mute fires mid-phrase — before the wake audio becomes text/tokens on the
// Grok Bot transcription path. SpeechAnalyzer/SpeechTranscriber remains as a backup/confirmation path.
// Also mutes while ~/AgentsApp/micguard/tts_speaking exists (Agents app read-aloud on Mac speakers) so Grok Bot
// never transcribes agent TTS. Unmutes when the iPhone Agents app reports the message as sent (robot,claim
// phase "sent" on example-group, or the user's message on the agent topic), when TTS ends (file cleared and
// mute was only for TTS). 20261026-replyunmute: a wake mute is no longer a fixed 45 s hold. It is held while the
// addressed agent's reply is in flight (iPhone claim -> send -> agent thinking/interim on ntfy -> final reply ->
// reply TTS playing) and released reply_idle_s (2.5 s) after it ends; early release if no claim/send/reply starts;
// long safety cap only for a stuck in-flight state. Timings: config.json (see ReplyCfg). Always restores the saved level.
import Foundation
import AVFoundation
import Speech
import CoreAudio
import AudioToolbox
import AppKit

let home = FileManager.default.homeDirectoryForCurrentUser.path
let dir = home + "/AgentsApp/micguard"
let stateFile = dir + "/state.json"
let ttsSpeakingFile = dir + "/tts_speaking"
let safetyTimeout: Double = 45   // only for non-wake mutes (TTS file / silent-wake); wake mutes are reply-tracked (ReplyCfg)
let q = DispatchQueue(label: "micguard")
var ttsHold = false   // true while Agents TTS file is present (may share mute with a wake hold)

// MARK: - Reply-tracked wake mute (20261026-replyunmute): no fixed hold
// Overrides: ~/AgentsApp/micguard/config.json (or $MG_CONFIG), keys in loadReplyCfg().
struct ReplyCfg {
    var idle = 2.5          // reply (and its TTS) finished: release after this much quiet
    var noClaim = 10.0      // wake heard but no iPhone claim / send within this: release (false wake or nobody took it)
    var dictation = 45.0    // iPhone claimed (user dictating) but nothing sent within this since the last claim: release
    var replyStart = 15.0   // message sent but no reply activity from the agent within this: release
    var safetyCap = 100.0   // in flight but no agent activity / TTS for this long: release (stuck)
    var maxHold = 600.0     // absolute cap per wake
    var ttsStartWait = 6.0  // PC published a reply TTS clip: hold this long for a device to start playing it
}
func loadReplyCfg() -> ReplyCfg {
    var c = ReplyCfg()
    let path = ProcessInfo.processInfo.environment["MG_CONFIG"] ?? (dir + "/config.json")
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return c }
    func v(_ k: String) -> Double? { (o[k] as? NSNumber)?.doubleValue }
    if let x = v("reply_idle_s") { c.idle = x }
    if let x = v("no_claim_s") { c.noClaim = x }
    if let x = v("dictation_s") { c.dictation = x }
    if let x = v("reply_start_s") { c.replyStart = x }
    if let x = v("safety_cap_s") { c.safetyCap = x }
    if let x = v("max_hold_s") { c.maxHold = x }
    if let x = v("tts_start_wait_s") { c.ttsStartWait = x }
    return c
}
var cfg = ReplyCfg()
enum RPhase: String { case none, awaiting, dictating, sent, streaming, done }
let replyAgents: Set<String> = ["claude", "codex", "grok"]
var rPhase = RPhase.none          // .none = not a wake mute (TTS / silent-wake mute uses muteDeadline)
var rAgent = ""
var rWakeAt = Date.distantPast
var rAwaitUntil = Date.distantPast
var rClaimAt = Date.distantPast
var rSentAt = Date.distantPast
var rLastActivity = Date.distantPast
var rDoneAt = Date.distantPast
var rFinalHash = 0
var rLastThinkingHash = 0
var ttsPendingUntil = Date.distantPast
var remoteTTSPlaying = false
var remoteTTSSince = Date.distantPast
var dryRun = false                // --sim: never touches CoreAudio or state.json
// 20261026-blackhole: Grok Bot now reads BlackHole 2ch (fed only by VoiceGate). MicGuard captures the
// built-in mic by UID and, with device_mute=false, never mutes/changes volume: a wake "mute" is a
// hold signalled via state.json, which VoiceGate obeys (no forwarding, pre-roll dropped).
let mgJSON: [String: Any] = {
    guard let d = FileManager.default.contents(atPath: dir + "/config.json"),
          let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return [:] }
    return o
}()
let deviceMute: Bool = (mgJSON["device_mute"] as? Bool) ?? true
let micUID: String? = mgJSON["mic_uid"] as? String
func micDevice() -> AudioDeviceID? { micUID.flatMap { device(forUID: $0) } ?? defaultInput() }
// 20261026-blackhole: raw built-in-mic tee for VoiceGate (launchd Python has no mic TCC grant and gets zeros).
// Non-blocking unix datagrams of <=480 float32 samples @ 48 kHz to dir/mic.sock; dropped if nobody listens.
let micTeeOn: Bool = (mgJSON["mic_tee"] as? Bool) ?? false
var micSockFD: Int32 = -1
var micSockAddr = sockaddr_un()
var micTeeSent = 0, micTeeFail = 0
func micTeeSetup() {
    guard micTeeOn else { return }
    micSockFD = socket(AF_UNIX, SOCK_DGRAM, 0)
    let fl = fcntl(micSockFD, F_GETFL); _ = fcntl(micSockFD, F_SETFL, fl | O_NONBLOCK)
    micSockAddr.sun_family = sa_family_t(AF_UNIX)
    let path = Array((dir + "/mic.sock").utf8)
    withUnsafeMutableBytes(of: &micSockAddr.sun_path) { p in
        let n = min(path.count, p.count - 1); for i in 0..<n { p[i] = path[i] }; p[n] = 0 }
    micSockAddr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    log("mic tee -> \(dir)/mic.sock (fd \(micSockFD))")
}
func micTee(_ b: AVAudioPCMBuffer) {
    guard micSockFD >= 0, let ch = b.floatChannelData, b.format.sampleRate == 48000 else { return }
    let n = Int(b.frameLength); var off = 0
    while off < n {
        let k = min(480, n - off)
        let r = withUnsafePointer(to: &micSockAddr) { ap in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sendto(micSockFD, ch[0] + off, k * 4, 0, sa, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r < 0 { micTeeFail += 1 } else { micTeeSent += 1 }
        off += k
    }
}
func f1(_ x: Double) -> String { String(format: "%.1f", x) }

let tsFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f }()
func log(_ s: String) {
    let line = "\(tsFmt.string(from: Date())) \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

// MARK: - CoreAudio input mute with saved level

struct Saved: Codable { var uid: String; var device: UInt32; var mute: UInt32?; var volumes: [UInt32: Float32] }

func defaultInput() -> AudioDeviceID? {
    var id = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr && id != 0 ? id : nil
}
func deviceUID(_ d: AudioDeviceID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &s) == noErr, let v = s?.takeRetainedValue() else { return "?" }
    return v as String
}
func deviceName(_ d: AudioDeviceID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &s) == noErr, let v = s?.takeRetainedValue() else { return "?" }
    return v as String
}
func device(forUID uid: String) -> AudioDeviceID? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return nil }
    return ids.first { deviceUID($0) == uid }
}
func addr(_ sel: AudioObjectPropertySelector, _ el: UInt32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioDevicePropertyScopeInput, mElement: el)
}
func settable(_ d: AudioDeviceID, _ a: inout AudioObjectPropertyAddress) -> Bool {
    guard AudioObjectHasProperty(d, &a) else { return false }
    var ok: DarwinBoolean = false
    return AudioObjectIsPropertySettable(d, &a, &ok) == noErr && ok.boolValue
}
func readState(_ d: AudioDeviceID) -> Saved {
    var s = Saved(uid: deviceUID(d), device: d, mute: nil, volumes: [:])
    var m = addr(kAudioDevicePropertyMute, kAudioObjectPropertyElementMain)
    if settable(d, &m) { var v: UInt32 = 0; var sz = UInt32(4); if AudioObjectGetPropertyData(d, &m, 0, nil, &sz, &v) == noErr { s.mute = v } }
    for el in UInt32(0)...8 {
        var a = addr(kAudioDevicePropertyVolumeScalar, el)
        if settable(d, &a) { var v: Float32 = 0; var sz = UInt32(4); if AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &v) == noErr { s.volumes[el] = v } }
    }
    return s
}
func apply(_ d: AudioDeviceID, mute: UInt32?, volumes: [UInt32: Float32]) {
    if dryRun || !deviceMute { return }
    if let mv = mute { var m = addr(kAudioDevicePropertyMute, kAudioObjectPropertyElementMain); var v = mv; AudioObjectSetPropertyData(d, &m, 0, nil, 4, &v) }
    for (el, vol) in volumes { var a = addr(kAudioDevicePropertyVolumeScalar, el); var v = vol; AudioObjectSetPropertyData(d, &a, 0, nil, 4, &v) }
}

var fileTest: String?
var fileAtten: Float = Float(ProcessInfo.processInfo.environment["MG_ATTEN"] ?? "1") ?? 1
var saved: Saved?            // non-nil while WE hold the input muted
var muteDeadline = Date.distantPast
var mutedAt = Date.distantPast
var muteAgent = ""
var mutedPeak: Float = 0

// MARK: - openWakeWord sidecar (low-latency mute; same models as ~/GrokVoice)
// MicGuard does not forward audio to Grok Bot — both read the system mic. The only way to keep the
// wake phrase out of Grok Bot's transcription is to mute the default input BEFORE SpeechAnalyzer
// emits a partial. oww_watch.py scores every 80 ms on the int16 16 kHz buffers we already produce
// for SpeechAnalyzer and prints one JSON line per hit; we mute on that line immediately.

var owwProc: Process?
var owwIn: FileHandle?
var owwLineBuf = Data()
var owwReady = false
let owwPython = home + "/GrokVoice/.venv/bin/python"
let owwScript = dir + "/oww_watch.py"

func stopOWW() {
    owwIn = nil
    owwReady = false
    guard let p = owwProc else { return }
    owwProc = nil
    if p.isRunning { p.terminate(); p.waitUntilExit() }
}

/// Block up to `seconds` until oww_watch has loaded its onnx models (so --file tests aren't cold).
func waitOWWReady(seconds: Double = 15) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if owwReady { return true }
        Thread.sleep(forTimeInterval: 0.05)
    }
    return owwReady
}

// 20261026-falsewake: every OWW hit still holds instantly; oww_watch then transcribes ~2.5 s around the hit
// (whisper-base, local) and sends a verdict. A hold whose hits were ALL unconfirmed (no agent name, or
// "bot"/"hey bot") is cancelled ~0.6 s after the hit, before any claim/send. VoiceGate's own OWW scrub is unchanged.
var fwHoldByOWW = false          // the current hold was started by an OWW hit
var fwConfirmed = false          // a verdict or a SpeechAnalyzer transcript confirmed a real wake in this hold
var fwPending = Set<Int>()       // OWW hit ids of this hold still waiting for a verdict
var fwScore: [Int: String] = [:]
func fwReset() { fwHoldByOWW = false; fwConfirmed = false; fwPending = []; fwScore = [:] }

func handleVerdict(_ o: [String: Any]) {
    let id = (o["id"] as? NSNumber)?.intValue ?? -1
    let agent = o["agent"] as? String ?? "?"
    let ok = (o["confirmed"] as? Bool) ?? true
    let text = o["text"] as? String ?? ""
    let why = o["why"] as? String ?? ""
    let ms = (o["ms"] as? NSNumber)?.intValue ?? -1
    let sc = fwScore[id] ?? "?"
    fwPending.remove(id)
    if ok {
        fwConfirmed = true
        log("WAKE confirmed: \(agent) (oww score=\(sc)) transcript \"\(text)\" [\(why), \(ms) ms]")
        return
    }
    let since = f1(Date().timeIntervalSince(mutedAt))
    if saved != nil, fwHoldByOWW, !fwConfirmed, fwPending.isEmpty, rPhase == .awaiting, !ttsHold, !silentWakeHold, !remoteTTSPlaying {
        log("FALSE WAKE cancelled: \(agent) (oww score=\(sc)) transcript \"\(text)\" [\(why), \(ms) ms]; hold released \(since)s after mute")
        restoreInput("FALSE WAKE cancelled: \(agent) transcript \"\(text.prefix(40))\"")
    } else {
        let keep = saved == nil ? "no hold active" : !fwHoldByOWW ? "hold not started by OWW" : fwConfirmed ? "hold already confirmed" :
            !fwPending.isEmpty ? "other hits pending" : rPhase != .awaiting ? "reply \(rPhase.rawValue)" : "reply audio playing"
        log("FALSE WAKE (unconfirmed \(agent), oww score=\(sc), transcript \"\(text)\" [\(why)]); hold kept: \(keep)")
    }
}

// 20261027-callpath: a SpeechAnalyzer text match is only a CANDIDATE. It used to call wakeHeard() directly and hold
// the mic with no greeting+name confirm (07:28:14 'Okay, Clyde, are you Richard Harding?' -> 10.2 s hold, VoiceGate
// 'MicGuard hold -> forward killed'). Now it hands the candidate to oww_watch, which runs the same whisper
// greeting+name confirm as an OWW hit and emits the hold line only when confirmed. Fallback (oww not running): old hold.
let saReqFile = dir + "/sa_candidate.json"
func saCandidate(agent: String, text: String, provisional: Bool) {
    guard owwIn != nil, owwReady else {
        log("SA hit \(agent) (\"\(text)\") but oww_watch not running -> direct hold (fallback)")
        wakeHeard(agent: agent, reason: "heard \"\(text)\"", provisional: provisional); return
    }
    let o: [String: Any] = ["agent": agent, "text": text, "provisional": provisional, "wall": Date().timeIntervalSince1970]
    if let d = try? JSONSerialization.data(withJSONObject: o) {
        let tmp = saReqFile + ".tmp"
        if FileManager.default.createFile(atPath: tmp, contents: d) { _ = rename(tmp, saReqFile) }
    }
    log("SA candidate \(agent)\(provisional ? " (prefix)" : "") heard \"\(text)\" -> whisper greeting+name confirm; no hold unless confirmed")
}

func handleOWWLine(_ line: String) {
    let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty, let data = s.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    if o["type"] as? String == "verdict" { handleVerdict(o); return }
    guard let agent = o["agent"] as? String, !agent.isEmpty else { return }
    let score = (o["score"] as? Double).map { String(format: "%.3f", $0) } ?? "?"
    let model = o["model"] as? String ?? "oww"
    let id = (o["id"] as? NSNumber)?.intValue ?? 0
    let wasHeld = saved != nil
    // Full agent identity from OWW. Held while that agent's reply is in flight (replyTick), not a fixed window.
    wakeHeard(agent: agent, reason: "oww \(model) score=\(score)", provisional: false)
    if !wasHeld, saved != nil { fwReset(); fwHoldByOWW = true }
    if id > 0, fwHoldByOWW, saved != nil { fwPending.insert(id); fwScore[id] = score }
}

func startOWW() {
    if let p = owwProc, p.isRunning, owwIn != nil {
        return   // already warm — do not reload onnx mid-session
    }
    stopOWW()
    guard FileManager.default.isExecutableFile(atPath: owwPython),
          FileManager.default.fileExists(atPath: owwScript) else {
        log("oww: missing \(owwPython) or \(owwScript); SpeechAnalyzer-only (late mute)")
        return
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: owwPython)
    p.arguments = [owwScript]
    p.currentDirectoryURL = URL(fileURLWithPath: dir)
    let inp = Pipe()
    let outp = Pipe()
    let errp = Pipe()
    p.standardInput = inp
    p.standardOutput = outp
    p.standardError = errp
    errp.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { return }
        if let s = String(data: d, encoding: .utf8) {
            for line in s.split(whereSeparator: \.isNewline) where !line.isEmpty {
                let ls = String(line)
                if ls.contains("oww_watch: models") { q.async { owwReady = true } }
                log(ls)
            }
        }
    }
    outp.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { return }
        q.async {
            owwLineBuf.append(d)
            while let nl = owwLineBuf.firstIndex(of: 0x0A) {
                let chunk = owwLineBuf.subdata(in: owwLineBuf.startIndex..<nl)
                owwLineBuf.removeSubrange(owwLineBuf.startIndex...nl)
                if let line = String(data: chunk, encoding: .utf8) { handleOWWLine(line) }
            }
        }
    }
    p.terminationHandler = { proc in
        q.async {
            if owwProc == nil { return }   // intentional stop
            log("oww: exited status=\(proc.terminationStatus); restarting in 2s")
            owwProc = nil; owwIn = nil
            q.asyncAfter(deadline: .now() + 2) { startOWW() }
        }
    }
    do {
        try p.run()
        owwProc = p
        owwIn = inp.fileHandleForWriting
        owwLineBuf = Data()
        log("oww: started pid \(p.processIdentifier) (mute-on-hit before SpeechAnalyzer)")
    } catch {
        log("oww: failed to start: \(error); SpeechAnalyzer-only (late mute)")
        owwProc = nil; owwIn = nil
    }
}

func persist() {
    if dryRun { return }
    if let s = saved, let data = try? JSONEncoder().encode(s) { try? data.write(to: URL(fileURLWithPath: stateFile), options: .atomic) }
    else { try? FileManager.default.removeItem(atPath: stateFile) }
}
/// Mute the default input (mute flag where supported, and input volume 0). Returns false if the device can't be muted.
let provisionalTimeout: Double = 6
@discardableResult func muteInput(agent: String, reason: String, provisional: Bool = false) -> Bool {
    let t = provisional ? provisionalTimeout : safetyTimeout
    muteDeadline = max(saved == nil ? .distantPast : muteDeadline, Date().addingTimeInterval(t))
    if saved != nil { if rPhase == .none { log("extend mute (\(reason)) to \(Int(muteDeadline.timeIntervalSinceNow))s") }; return true }
    guard let d = micDevice() else { log("mute FAILED: no input device"); return false }
    let s = readState(d)
    if s.mute == nil && s.volumes.isEmpty { log("mute FAILED: input \(s.uid) has no settable mute/volume"); return false }
    saved = s; persist()      // save BEFORE muting so a crash can always restore
    var zero: [UInt32: Float32] = [:]; for k in s.volumes.keys { zero[k] = 0 }
    apply(d, mute: s.mute == nil ? nil : 1, volumes: zero)
    mutedAt = Date(); muteAgent = agent; mutedPeak = 0
    log("\(dryRun ? "[dry-run] " : (deviceMute ? "" : "[hold-only, no device mute] "))MUTED\(provisional ? " (provisional, \(Int(provisionalTimeout))s unless the iPhone claims it)" : "") input \(s.uid) (agent=\(agent), \(reason)); saved mute=\(s.mute.map(String.init) ?? "n/a") vol=\(s.volumes.sorted { $0.key < $1.key }.map { "\($0.key):\(String(format: "%.2f", $0.value))" }.joined(separator: ","))")
    return true
}
func restoreInput(_ why: String) {
    guard let s = saved else { return }
    let d = device(forUID: s.uid) ?? s.device
    apply(d, mute: s.mute, volumes: s.volumes)
    saved = nil; persist()
    rReset(); fwReset()
    if dryRun { q.asyncAfter(deadline: .now() + 0.3) { log("[sim] restored; exiting"); exit(0) } }
    if Date().timeIntervalSince(mutedAt) > 1.5 { log(String(format: "check: peak capture level 0.15-1.5 s after mute = %.6f (silence < 0.0002)", mutedPeak)) }
    log("RESTORED input \(s.uid) (\(why)) after \(String(format: "%.1f", Date().timeIntervalSince(mutedAt)))s")
}
/// Crash path: async-signal-unsafe but best effort; launchd restarts us and state.json restores anyway.
func emergencyRestore() {
    guard !dryRun, let s = saved else { return }
    apply(device(forUID: s.uid) ?? s.device, mute: s.mute, volumes: s.volumes)
    try? FileManager.default.removeItem(atPath: stateFile)
}

// MARK: - Reply tracking (20261026-replyunmute)

func rSet(_ p: RPhase, _ why: String) {
    if p != rPhase { log("reply: \(rPhase.rawValue) -> \(p.rawValue) [\(rAgent)] (\(why))") }
    rPhase = p
}
func rReset() { rPhase = .none; ttsPendingUntil = .distantPast; remoteTTSPlaying = false; rFinalHash = 0; rLastThinkingHash = 0 }

/// A wake phrase for an agent: mute now (as before) and start tracking that agent's reply.
func wakeHeard(agent: String, reason: String, provisional: Bool) {
    if !provisional && reason.hasPrefix("heard") { fwConfirmed = true }   // 20261026-falsewake: transcript named the agent
    let wasMuted = saved != nil
    guard muteInput(agent: agent, reason: reason, provisional: provisional) else { return }
    let now = Date()
    let win = provisional ? min(provisionalTimeout, cfg.noClaim) : cfg.noClaim
    switch rPhase {
    case .none, .done:
        if wasMuted { log("wake \(agent) (\(reason)) during \(rPhase == .done ? "post-reply idle of \(rAgent)" : "\(muteAgent) mute"); tracking \(agent)") }
        muteAgent = agent; rAgent = agent; rWakeAt = now; rAwaitUntil = now.addingTimeInterval(win); rFinalHash = 0; rLastThinkingHash = 0
        rSet(.awaiting, "wake: \(reason); release in \(f1(win))s unless the iPhone claims it or a message is sent")
    case .awaiting:
        rAwaitUntil = max(rAwaitUntil, now.addingTimeInterval(win))
        if !provisional, agent != rAgent { rAgent = agent; muteAgent = agent }
        log("wake again (\(reason)); waiting for claim/send until +\(f1(rAwaitUntil.timeIntervalSince(rWakeAt)))s")
    default:
        log("wake \(agent) (\(reason)) while \(rPhase.rawValue) for \(rAgent); keeping")
    }
}

/// Every 250 ms: decide whether a wake mute can be released. Release reasons are logged as
/// reply_done+idle / no_reply_start / safety_cap.
func replyTick() {
    guard saved != nil else { if rPhase != .none { rReset() }; return }
    let now = Date()
    if rPhase == .none { if now > muteDeadline { restoreInput("timeout") }; return }   // TTS / silent-wake only mute
    if remoteTTSPlaying, now.timeIntervalSince(remoteTTSSince) > cfg.safetyCap { remoteTTSPlaying = false; log("reply: device TTS never reported end; ignoring it") }
    if now.timeIntervalSince(rWakeAt) >= cfg.maxHold { restoreInput("safety_cap: max hold \(Int(cfg.maxHold))s for \(rAgent)"); return }
    if ttsHold || silentWakeHold || remoteTTSPlaying { rLastActivity = now; return }   // reply audio playing / Mac Agents wake: hold
    switch rPhase {
    case .none: break
    case .awaiting:
        if now >= rAwaitUntil { restoreInput("no_reply_start: no iPhone claim or send \(f1(now.timeIntervalSince(rWakeAt)))s after wake for \(rAgent)") }
    case .dictating:
        if now.timeIntervalSince(rClaimAt) >= cfg.dictation { restoreInput("no_reply_start: iPhone claimed \(rAgent) but nothing sent in \(Int(cfg.dictation))s") }
    case .sent:
        if now.timeIntervalSince(rSentAt) >= cfg.replyStart { restoreInput("no_reply_start: \(rAgent) showed no reply activity \(Int(cfg.replyStart))s after send") }
    case .streaming:
        if now.timeIntervalSince(rLastActivity) >= cfg.safetyCap { restoreInput("safety_cap: no \(rAgent) activity for \(Int(cfg.safetyCap))s") }
    case .done:
        if now < ttsPendingUntil { return }
        let quiet = now.timeIntervalSince(max(rDoneAt, rLastActivity))
        if quiet >= cfg.idle { restoreInput("reply_done+idle: \(rAgent) reply finished, \(f1(quiet))s quiet, \(f1(now.timeIntervalSince(rWakeAt)))s after wake") }
    }
}

/// Status phase from the publisher's typed-blocks trailer (working / running / synthesizing / done).
func blocksStatus(_ text: String) -> String? {
    guard let r = text.range(of: "[//]: #agents-blocks-v1:") else { return nil }
    var b64 = String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let d = Data(base64Encoded: b64), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let blocks = o["blocks"] as? [[String: Any]] else { return nil }
    return blocks.last(where: { $0["type"] as? String == "status" })?["phase"] as? String
}

// MARK: - Wake-word matching (tolerant)

func lev(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b); if a.isEmpty { return b.count }; if b.isEmpty { return a.count }
    var p = Array(0...b.count)
    for i in 1...a.count { var c = [i] + Array(repeating: 0, count: b.count)
        for j in 1...b.count { c[j] = min(p[j] + 1, c[j-1] + 1, p[j-1] + (a[i-1] == b[j-1] ? 0 : 1)) }; p = c }
    return p[b.count]
}
let strong: Set<String> = ["hey", "hay", "hei", "hi", "heya", "hiya", "okay", "ok", "yo", "hello"]
let weak: Set<String> = ["bay", "a", "eh", "ay", "aye", "he", "hate", "pay", "say"]
let grokExact: Set<String> = ["rock", "rok", "brock", "grok", "grock", "groke", "grohka", "groka", "grokka", "groq", "grog", "groc", "grokk", "grook", "growk", "groak", "grokker", "groch", "grawk", "grogg", "groks"]
let claudeExact: Set<String> = ["claude", "claud", "claudes", "clod", "klaud", "klod", "clode", "clade", "klode", "claudy", "cloud", "clawed", "clowed", "claw", "clyde"]
let codexExact: Set<String> = ["codex", "codecs", "codec", "kodex", "kodecs", "codecks", "codax", "codix", "codeks", "kodax", "cortex", "codexs", "codeck"]
let commonWords: Set<String> = ["rock", "brock", "cloud", "clawed", "claw", "clyde", "cortex", "codec", "grog", "clod"]   // need a strong greeting
func agentFor(_ t: String, _ next: String?) -> String? {
    if grokExact.contains(t) || t.hasPrefix("grok") || t.hasPrefix("groh") || (t.count >= 4 && t.first == "g" && lev(t, "grok") <= 1) { return "grok" }
    if claudeExact.contains(t) || t.hasPrefix("claude") || (t.count >= 5 && (t.first == "c" || t.first == "k") && lev(t, "claude") <= 1) { return "claude" }
    if codexExact.contains(t) || t.hasPrefix("codex") || (t.count >= 5 && (t.first == "c" || t.first == "k") && lev(t, "codex") <= 1) { return "codex" }
    if (t == "code" || t == "coat" || t == "co"), let n = next, ["x", "ex", "decks", "dex", "next", "x's"].contains(n) { return "codex" }
    return nil
}
/// A wake word still being spoken: "hey G" / "hey Gg" / "hey Cl" as the LAST token of a partial. Returns agent?.
let prefixes: [String: String] = ["g": "grok", "gg": "grok", "gr": "grok", "gro": "grok", "grr": "grok", "gru": "grok", "groo": "grok",
    "cl": "claude", "cla": "claude", "clau": "claude", "kl": "claude", "co": "codex", "cod": "codex", "code": "codex", "kod": "codex"]
func detectPrefix(_ text: String) -> String? {
    let toks: [String] = text.lowercased().map { (c: Character) -> Character in c.isLetter ? c : " " }.split(separator: " ").map { String($0) }
    guard toks.count >= 2, strong.contains(toks[toks.count - 2]) else { return nil }
    return prefixes[toks[toks.count - 1]]
}
func detect(_ text: String) -> String? {
    let toks = text.lowercased().map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " }
        .split(separator: " ").map { String($0).replacingOccurrences(of: "'s", with: "").replacingOccurrences(of: "'", with: "") }
    for i in toks.indices {
        let g = toks[i]
        // greeting fused with the name ("heygrok") or split greeting
        if g.hasPrefix("hey"), g.count > 4, let a = agentFor(String(g.dropFirst(3)), nil) { return a }
        guard strong.contains(g) || weak.contains(g), i + 1 < toks.count else { continue }
        let t = toks[i + 1]
        guard let a = agentFor(t, i + 2 < toks.count ? toks[i + 2] : nil) else { continue }
        if commonWords.contains(t) && !strong.contains(g) { continue }
        if weak.contains(g) && i != 0 { continue }          // weak greeting only at utterance start
        return a
    }
    return nil
}

// MARK: - Listener: continuous on-device SpeechAnalyzer/SpeechTranscriber (works with Siri & Dictation off;
// SFSpeechRecognizer refuses with "Siri and Dictation are disabled"). Volatile results are checked as they arrive.

final class Listener {
    // 20261026-devchange: fresh AVAudioEngine on every rebuild (never reuse one across device/format changes).
    var engine = AVAudioEngine()
    var tapStartedAt = Date.distantPast
    var engineObs: NSObjectProtocol?
    var gen = 0                  // bumps on each rebuild; a stale run() never schedules its own restart
    var pendingRebuild = 0       // debounce token
    var failures = 0             // consecutive start failures -> backoff
    var cont: AsyncStream<AnalyzerInput>.Continuation?
    var conv: AVAudioConverter?
    var outFmt: AVAudioFormat?
    var lastLevelLog = Date.distantPast
    var peak: Float = 0
    var peakSince = Date()   // 20261026-teefix: peak is a running max since this time, not an instantaneous level
    let hmsFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    var fired = Set<String>()
    var gain: Float = 1
    var frames = 0
    var yielded = 0
    var monoFmt: AVAudioFormat?
    var outPeak: Float = 0
    var owwRem = Data()          // leftover int16 bytes waiting for a 1280-sample OWW frame
    let debug = FileManager.default.fileExists(atPath: dir + "/debug")

    func start() { q.async { self.observeEngine(); let g = self.gen; Task { await self.run(g) } } }
    /// Watch config changes on the CURRENT engine only (re-registered for each fresh engine).
    func observeEngine() {
        if let o = engineObs { NotificationCenter.default.removeObserver(o) }
        let eng = engine
        engineObs = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            // 20261026-blackhole: pinning the input AU to the built-in mic makes a fresh engine post one
            // config change right after start. Don't rebuild for that (it loops); just make sure it runs.
            let since = Date().timeIntervalSince(self.tapStartedAt)   // benign racy read; never q.sync here
            if micUID != nil && since < 2.0 {
                q.asyncAfter(deadline: .now() + 0.5) {
                    guard eng === self.engine else { return }
                    if eng.isRunning { log("config change \(String(format: "%.2f", since))s after start (device pin); engine running, no rebuild") }
                    else {
                        var err: Error?
                        let exc = MGTryObjC { do { try eng.start() } catch { err = error } }
                        if exc != nil || err != nil || !eng.isRunning { log("config change after start; restart failed (\(exc ?? err.map { "\($0)" } ?? "not running")); rebuilding"); self.scheduleRebuild("engine not running after device pin", delay: 2.0) }
                        else { log("config change \(String(format: "%.2f", since))s after start (device pin); engine restarted in place") }
                    }
                }
                return
            }
            self.scheduleRebuild("AVAudioEngineConfigurationChange")
        }
    }
    /// Debounced (coalesces bursts): rebuild once things have been quiet for `delay`.
    func scheduleRebuild(_ why: String, delay: Double = 0.7) {
        q.async {
            self.pendingRebuild += 1
            let tok = self.pendingRebuild
            log("rebuild requested (\(why)); debounce \(String(format: "%.1f", delay))s")
            q.asyncAfter(deadline: .now() + delay) {
                guard tok == self.pendingRebuild else { return }   // a newer request superseded this one
                self.rebuild(why)
            }
        }
    }
    /// Full teardown + fresh engine. Runs on q. Mute/reply state is untouched.
    func rebuild(_ why: String) {
        gen += 1
        stopOWW()
        let old = engine
        _ = MGTryObjC { old.inputNode.removeTap(onBus: 0); old.stop(); old.reset() }
        if let o = engineObs { NotificationCenter.default.removeObserver(o); engineObs = nil }
        cont?.finish(); cont = nil
        engine = AVAudioEngine()
        owwRem = Data()
        let d = defaultInput()
        log("rebuild #\(gen) (\(why)): fresh engine; default input \(d.map { "\(deviceName($0)) [\(deviceUID($0))]" } ?? "none")")
        start()
    }
    /// Old name kept for any caller: same debounced rebuild.
    func restart() { scheduleRebuild("restart()") }

    func run(_ myGen: Int = 0) async {
        do {
            let tr = SpeechTranscriber(locale: Locale(identifier: "en-US"), transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
            if let r = try await AssetInventory.assetInstallationRequest(supporting: [tr]) { log("downloading speech model"); try await r.downloadAndInstall() }
            let an = SpeechAnalyzer(modules: [tr])
            let ctx = AnalysisContext(); ctx.contextualStrings[.general] = ["hey Grok", "hey Claude", "hey Codex", "Grok", "Claude", "Codex"]
            try await an.setContext(ctx)
            guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [tr]) else { throw NSError(domain: "mg", code: 1) }
            let (stream, c) = AsyncStream<AnalyzerInput>.makeStream()
            try await an.start(inputSequence: stream)
            if let path = fileTest {
                let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                let pf = f.processingFormat
                let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: pf.sampleRate, channels: 1, interleaved: false)!
                q.sync { self.cont = c; self.outFmt = fmt; self.monoFmt = mono; self.conv = AVAudioConverter(from: mono, to: fmt) }
                startOWW()
                if !waitOWWReady() { log("oww: not ready before file feed; continuing anyway") }
                let t0 = Date()
                Task.detached {
                    while true {
                        guard let b = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: 1024) else { break }
                        try? f.read(into: b, frameCount: 1024); if b.frameLength == 0 { break }
                        if let ch = b.floatChannelData { for i in 0..<Int(b.frameLength) { ch[0][i] *= fileAtten } }
                        q.async { self.process(b) }
                        try? await Task.sleep(for: .seconds(Double(b.frameLength) / pf.sampleRate))
                    }
                    log(String(format: "file fed (%.2fs)", Date().timeIntervalSince(t0)))
                    for _ in 0..<40 { let b = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: 1024)!; b.frameLength = 1024; q.async { self.process(b) }; try? await Task.sleep(for: .milliseconds(46)) }
                    try? await Task.sleep(for: .seconds(1)); exit(0)
                }
                log("file test \(path)")
                for try await r in tr.results { let t = String(r.text.characters); log(String(format: "+%.2fs %@ \"%@\" -> %@", Date().timeIntervalSince(t0), r.isFinal ? "final" : "partial", t, detect(t) ?? (r.isFinal ? nil : detectPrefix(t).map { "~" + $0 }) ?? "-")) }
                return
            }
            let eng = q.sync { self.engine }
            let input = eng.inputNode
            // 20261026-blackhole: capture the built-in mic by UID, not the system default (BlackHole).
            if let uid = micUID {
                guard let dev = device(forUID: uid), let au = input.audioUnit else {
                    throw NSError(domain: "mg", code: 4, userInfo: [NSLocalizedDescriptionKey: "mic \(uid) not found / no AU"])
                }
                var dv = dev
                let st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dv, UInt32(MemoryLayout<AudioDeviceID>.size))
                if st != noErr { throw NSError(domain: "mg", code: 5, userInfo: [NSLocalizedDescriptionKey: "set input device \(uid) failed \(st)"]) }
            }
            // 20261026-devchange: hardware-side format; require a real device before tapping.
            let hwFmt = input.inputFormat(forBus: 0)
            guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0 else {
                throw NSError(domain: "mg", code: 2, userInfo: [NSLocalizedDescriptionKey: "input format not ready: \(hwFmt)"])
            }
            let inFmt = hwFmt
            let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFmt.sampleRate, channels: 1, interleaved: false)!
            q.sync { self.cont = c; self.outFmt = fmt; self.monoFmt = mono; self.conv = AVAudioConverter(from: mono, to: fmt) }
            // nil format = the node's own current output format, so no "format mismatch" is possible;
            // process() re-derives mono/converter if the delivered buffer rate differs.
            var startErr: Error?
            let exc = MGTryObjC {
                input.removeTap(onBus: 0)
                input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buf, _ in
                    guard let copy = buf.copy() as? AVAudioPCMBuffer else { return }
                    q.async { self.process(copy) }
                }
                eng.prepare()
                do { try eng.start() } catch { startErr = error }
            }
            if let exc { throw NSError(domain: "mg", code: 3, userInfo: [NSLocalizedDescriptionKey: "ObjC exception: \(exc)"]) }
            if let startErr { throw startErr }
            q.sync { self.failures = 0; self.tapStartedAt = Date() }
            if let d = micDevice() { log("tap on \(deviceName(d)) [\(deviceUID(d))] (default input \(defaultInput().map { deviceName($0) } ?? "none")) hw fmt \(hwFmt) node out fmt \(input.outputFormat(forBus: 0))") }
            log("in fmt \(inFmt) out fmt \(fmt)"); log("listening (\(Int(inFmt.sampleRate)) Hz -> \(Int(fmt.sampleRate)) Hz, OWW+SpeechAnalyzer)")
            startOWW()
            for try await r in tr.results {
                let text = String(r.text.characters)
                let start = r.range.start.seconds
                q.async {
                    if self.debug { log("\(r.isFinal ? "final" : "partial"): \"\(text.suffix(80))\"") }

                    let full = detect(text)
                    if let a = full ?? (r.isFinal ? nil : detectPrefix(text)) {
                        let key = "\(a)@\(Int(start))"
                        if !self.fired.contains(key) { self.fired.insert(key); if self.fired.count > 200 { self.fired.removeAll() }
                            saCandidate(agent: a, text: String(text.prefix(60)), provisional: full == nil) }
                    }
                }
            }
            let stale = q.sync { myGen != self.gen }
            if stale { return }   // a rebuild finished our stream on purpose; the new run() owns the engine
            log("transcriber results ended; restarting")
            scheduleRebuild("transcriber results ended", delay: 1)
        } catch {
            let (stale, n) = q.sync { () -> (Bool, Int) in self.failures += 1; return (myGen != self.gen, self.failures) }
            if stale { log("listener error in superseded run: \(error)"); return }
            let backoff = min(30.0, pow(2.0, Double(min(n, 5))))   // 2,4,8,16,30 s
            log("listener error: \(error); retry #\(n) in \(Int(backoff))s")
            scheduleRebuild("retry after error", delay: backoff)
        }
    }

    func rms(_ b: AVAudioPCMBuffer) -> Float {
        guard let ch = b.floatChannelData, b.frameLength > 0 else { return 0 }
        var s: Float = 0; let n = Int(b.frameLength); let p = ch[0]
        for i in 0..<n { s += p[i] * p[i] }
        return (s / Float(n)).squareRoot()
    }
    var zeroSince: Date? = nil       // 20261027-callpath: digital-silence watchdog
    var zeroRebuilds = 0
    func process(_ b: AVAudioPCMBuffer) {
        micTee(b)
        let r = rms(b), now = Date()
        // 20261027-callpath: 09:12:27 rebuild (AirPods arrival) left the built-in tap delivering exact zeros for 28 min
        // (VoiceGate hb rms=0.0000 peak=0.000; 'bot' could not open). A real mic is never exactly 0 for 4 s.
        if r == 0 {
            if zeroSince == nil { zeroSince = now }
            else if now.timeIntervalSince(zeroSince!) > 4 {
                zeroSince = nil; zeroRebuilds += 1
                if zeroRebuilds > 2 { log("zero-signal watchdog: tap still exact zeros after 2 rebuilds -> exit for launchd relaunch"); exit(75) }
                log("zero-signal watchdog: built-in mic tap exact zeros for 4 s -> rebuild #\(zeroRebuilds)")
                scheduleRebuild("zero-signal watchdog", delay: 0.1)
            }
        } else { zeroSince = nil; if zeroRebuilds > 0, r > 0.0001 { log("zero-signal watchdog: signal back (rms \(String(format: "%.4f", r)))"); zeroRebuilds = 0 } }
        peak = max(peak, r)
        if saved != nil, now.timeIntervalSince(mutedAt) < 1.5, now.timeIntervalSince(mutedAt) > 0.15 { mutedPeak = max(mutedPeak, r) }
        if (saved != nil || debug), now.timeIntervalSince(lastLevelLog) > 5 {
            lastLevelLog = now; log(String(format: "%@max rms since %@ =%.5f gain=%.1f frames=%d out=%d outpeak=%.3f", saved != nil ? "while muted: " : "", hmsFmt.string(from: peakSince), peak, gain, frames, yielded, outPeak)); peak = 0; outPeak = 0; peakSince = now }
        // Built-in mic is raw and quiet (no AGC): boost toward speech level for the transcriber.
        if r > 0.0012 { let want = min(25, max(1, 0.06 / r)); gain = want < gain ? want : gain * 0.95 + want * 0.05 }
        if gain > 1.05, let ch = b.floatChannelData { for c in 0..<Int(b.format.channelCount) { let p = ch[c]; for i in 0..<Int(b.frameLength) { p[i] = max(-1, min(1, p[i] * gain)) } } }
        frames += Int(b.frameLength)
        if let mf = monoFmt, let of = outFmt, mf.sampleRate != b.format.sampleRate, b.format.sampleRate > 0,
           let nm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: b.format.sampleRate, channels: 1, interleaved: false) {
            log("tap buffer rate \(Int(b.format.sampleRate)) Hz != \(Int(mf.sampleRate)) Hz; new converter")
            monoFmt = nm; conv = AVAudioConverter(from: nm, to: of)
        }
        guard let conv, let outFmt, let cont, let monoFmt, let src = b.floatChannelData,
              let m = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: b.frameLength), let dst = m.floatChannelData else { return }
        m.frameLength = b.frameLength
        memcpy(dst[0], src[0], Int(b.frameLength) * 4)       // channel 0 of the built-in array mic
        let cap = AVAudioFrameCount(Double(b.frameLength) * outFmt.sampleRate / b.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
        var given = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, st in
            if given { st.pointee = .noDataNow; return nil }
            given = true; st.pointee = .haveData; return m
        }
        if let err, debug, yielded == 0 { log("convert error: \(err)") }
        yielded += Int(out.frameLength)
        if let i16 = out.int16ChannelData, out.frameLength > 0 {
            var mx: Int16 = 0; for i in 0..<Int(out.frameLength) { mx = max(mx, abs(i16[0][i] == Int16.min ? Int16.max : i16[0][i])) }; outPeak = max(outPeak, Float(mx) / 32768)
            // Feed the same 16 kHz int16 frames to openWakeWord (stdin) for mid-phrase mute.
            if owwIn != nil {
                let n = Int(out.frameLength)
                owwRem.append(Data(bytes: i16[0], count: n * MemoryLayout<Int16>.size))
                let frameBytes = 1280 * MemoryLayout<Int16>.size
                while owwRem.count >= frameBytes {
                    let chunk = owwRem.prefix(frameBytes)
                    owwRem.removeSubrange(..<frameBytes)
                    if let fh = owwIn {
                        do { try fh.write(contentsOf: chunk) }
                        catch { log("oww: stdin write failed: \(error)"); owwIn = nil; break }
                    } else { break }
                }
            }
        }
        if out.frameLength > 0 { cont.yield(AnalyzerInput(buffer: out)) }
    }
}

// MARK: - Agents TTS playback gate (Mac speakers → don't feed Grok Bot)

/// Agents app (Speak.swift) writes tts_speaking while read-aloud plays; remove when done (+400 ms tail).
let suppressGrokFile = dir + "/suppress_grok_audio"
var silentWakeHold = false

func syncTTSSpeaking() {
    var on = FileManager.default.fileExists(atPath: ttsSpeakingFile)
    // Stale file (Agents crashed mid-TTS): ignore and remove after 3 minutes.
    if on, let attrs = try? FileManager.default.attributesOfItem(atPath: ttsSpeakingFile),
       let m = attrs[.modificationDate] as? Date, Date().timeIntervalSince(m) > 180 {
        try? FileManager.default.removeItem(atPath: ttsSpeakingFile)
        log("tts_speaking stale (>3 min); removed")
        on = false
    }
    if on, !ttsHold {
        ttsHold = true
        if saved == nil {
            _ = muteInput(agent: "tts-playback", reason: "Agents TTS playing (tts_speaking)")
        } else {
            _ = muteInput(agent: muteAgent, reason: "Agents TTS playing (extend)")
        }
    } else if !on, ttsHold {
        ttsHold = false
        if muteAgent == "tts-playback" {
            restoreInput("Agents TTS ended")
        } else {
            log("Agents TTS ended; keeping wake mute for \(muteAgent)")
        }
    }
}

// MARK: - ntfy: the iPhone Agents app's claims/sends unmute us

func ntfyToken() -> String? {
    guard let s = try? String(contentsOfFile: home + "/AgentsApp/Shared/Secret.swift", encoding: .utf8),
          let r = s.range(of: #"ntfyToken\s*=\s*"[^"]+""#, options: .regularExpression) else { return nil }
    return s[r].split(separator: "\"").dropFirst().first.map(String.init)
}
var ntfyBase = "https://cowboy-meanwhile-sequences-scales.trycloudflare.com"
func discover() {
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: URL(string: "https://ntfy.sh/example-config-TOPIC/json?poll=1&since=12h")!) { d, _, _ in
        defer { sem.signal() }
        guard let d else { return }
        for line in String(decoding: d, as: UTF8.self).split(separator: "\n").reversed() {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let m = o["message"] as? String,
                  let c = try? JSONSerialization.jsonObject(with: Data(m.utf8)) as? [String: Any], c["type"] as? String == "ntfy-server",
                  let u = c["url"] as? String, u.hasPrefix("http") else { continue }
            ntfyBase = u.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")); return
        }
    }.resume()
    _ = sem.wait(timeout: .now() + 10)
}
func handleNtfy(_ o: [String: Any]) {
    guard o["event"] as? String == "message", let topic = o["topic"] as? String else { return }
    let tags = (o["tags"] as? [String]) ?? []
    let msg = o["message"] as? String ?? ""
    q.async {
        guard saved != nil else { return }
        let now = Date()
        if topic == "example-group" {
            let c = ((try? JSONSerialization.jsonObject(with: Data(msg.utf8))) as? [String: Any]) ?? [:]
            if tags.contains("claim") {
                let dev = c["device"] as? String ?? "", phase = c["phase"] as? String ?? "", ag = c["agent"] as? String ?? ""
                if ag.hasPrefix("tts-") {
                    // Mac read-aloud is gated by the tts_speaking file. iPhone playback holds a wake mute while it plays.
                    guard !dev.hasPrefix("mac") else { return }
                    switch phase {
                    case "ttsplay": if !remoteTTSPlaying { log("reply: \(dev) TTS playing (hold)") }; remoteTTSPlaying = true; remoteTTSSince = now
                    case "ttsend", "stop": if remoteTTSPlaying { log("reply: \(dev) TTS \(phase)") }; remoteTTSPlaying = false; rLastActivity = now
                    default: if rPhase != .none { ttsPendingUntil = max(ttsPendingUntil, now.addingTimeInterval(cfg.ttsStartWait)) }
                    }
                    return
                }
                guard !dev.hasPrefix("mac"), replyAgents.contains(ag) else { return }
                switch phase {
                case "sent", "holdend":
                    if rPhase == .none { return }
                    if rPhase == .streaming && ag == rAgent { return }
                    rAgent = ag; muteAgent = ag; rSentAt = now; rSet(.sent, "iPhone \(phase) \(ag); waiting up to \(Int(cfg.replyStart))s for reply activity")
                case "stop": break
                default:   // claim / hold: the user is dictating to `ag` on the iPhone
                    if rPhase == .none { rWakeAt = now }
                    muteAgent = ag; rAgent = ag; rClaimAt = now
                    if rPhase == .dictating { log("reply: iPhone \(phase) \(ag) (still dictating)") } else { rSet(.dictating, "iPhone \(phase) \(ag)") }
                }
            } else if tags.contains("tts"), (c["agent"] as? String) == rAgent, rPhase == .sent || rPhase == .streaming || rPhase == .done {
                ttsPendingUntil = max(ttsPendingUntil, now.addingTimeInterval(cfg.ttsStartWait)); rLastActivity = now
                log("reply: \(rAgent) TTS clip published (part \(c["part"] ?? "?")/\(c["parts"] ?? "?")); holding up to \(f1(cfg.ttsStartWait))s for playback")
            } else if tags.contains("ack"), (c["agent"] as? String) == rAgent, rPhase == .sent {
                let st = c["state"] as? String ?? ""
                if st == "queued", c["busy"] as? Bool == true { restoreInput("no_reply_start: \(rAgent) is busy; message queued") }
                else { log("reply: ack \(st) for \(rAgent)") }
            }
            return
        }
        guard topic.hasPrefix("example-") else { return }
        let ag = String(topic.dropFirst("example-".count))
        guard replyAgents.contains(ag) else { return }
        let isUser = !tags.contains("robot") || tags.contains("operator") || tags.contains("from-you")
        if isUser {
            switch rPhase {
            case .awaiting, .dictating, .done:
                rAgent = ag; muteAgent = ag; rSentAt = now; rSet(.sent, "message arrived on \(topic); waiting up to \(Int(cfg.replyStart))s for reply activity")
            case .sent where ag != rAgent:
                rAgent = ag; muteAgent = ag; rSentAt = now; log("reply: message arrived on \(topic); now waiting on \(ag)")
            default: break
            }
            return
        }
        guard ag == rAgent, rPhase == .sent || rPhase == .streaming || rPhase == .done else { return }
        if tags.contains(where: { ["mailgate", "tts", "ack", "compact", "usage"].contains($0) }) { return }
        if tags.contains("thinking") {
            let h = msg.hashValue
            if h == rLastThinkingHash { return }          // duplicate publisher copy
            rLastThinkingHash = h; rLastActivity = now
            let st = blocksStatus(msg)
            if st == "done" {
                if rPhase != .done { rDoneAt = now; rSet(.done, "\(ag) status done; release after \(f1(cfg.idle))s quiet") }
            } else if rPhase != .streaming {
                rSet(.streaming, "\(ag) activity\(st.map { " (\($0))" } ?? "")")
            }
        } else if tags.contains("interim") {
            if rPhase == .done && msg.hashValue == rFinalHash { return }
            rLastActivity = now
            if rPhase != .streaming { rSet(.streaming, "\(ag) interim reply") }
        } else {
            rLastActivity = now; rFinalHash = msg.hashValue; rDoneAt = now
            if rPhase == .done { log("reply: another \(ag) final; idle restarts") }
            rSet(.done, "\(ag) final reply (\(msg.count) chars); release after \(f1(cfg.idle))s quiet")
        }
    }
}
func ntfyLoop() {
    guard let tok = ntfyToken() else { log("ntfy: token not found; timeout-only unmute"); return }
    Thread.detachNewThread {
        var fails = 0
        while true {
            if fails > 0 { discover() }
            let ws = ntfyBase.replacingOccurrences(of: "https://", with: "wss://").replacingOccurrences(of: "http://", with: "ws://")
            var req = URLRequest(url: URL(string: "\(ws)/example-claude,example-codex,example-grok,example-group/ws")!)
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            let t = URLSession.shared.webSocketTask(with: req); t.resume()
            let done = DispatchSemaphore(value: 0)
            var opened = false
            func next() {
                t.receive { r in
                    switch r {
                    case .success(let m):
                        var s = ""; if case .string(let x) = m { s = x } else if case .data(let d) = m { s = String(decoding: d, as: UTF8.self) }
                        if let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] {
                            if o["event"] as? String == "open", !opened { opened = true; fails = 0; log("ntfy: connected") }
                            handleNtfy(o)
                        }
                        next()
                    case .failure(let e): log("ntfy: closed (\(e.localizedDescription))"); done.signal()
                    }
                }
            }
            next(); done.wait(); t.cancel()
            fails += 1; Thread.sleep(forTimeInterval: min(30, 2 * Double(fails)))
        }
    }
}

// MARK: - --sim harness (dry run: same wake/ntfy/release code, CoreAudio and state.json untouched)

func simEv(_ topic: String, _ tags: [String], _ message: String) -> [String: Any] {
    ["event": "message", "topic": topic, "tags": tags, "message": message, "time": Date().timeIntervalSince1970]
}
func simJSON(_ o: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self) }
func simClaim(_ agent: String, _ phase: String, device: String = "iphone-sim") -> [String: Any] {
    let t = Date().timeIntervalSince1970
    return simEv("example-group", ["robot", "claim"], simJSON(["id": "sim", "device": device, "agent": agent, "wake_at": t, "hash": "", "at": t, "phase": phase]))
}
func simThinking(_ agent: String, _ n: Int, _ phase: String) -> [String: Any] {
    let j = try! JSONSerialization.data(withJSONObject: ["v": 1, "blocks": [["type": "thinking", "text": "step \(n)", "chars": 6], ["type": "status", "elapsed": n * 4, "running_tasks": 0, "phase": phase]]])
    let b = j.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return simEv("example-\(agent)", ["robot", "thinking"], "Working… step \(n)\n\n[//]: #agents-blocks-v1:\(b)")
}
func runSim(_ sc: String) {
    let t0 = Date()
    func at(_ sec: Double, _ label: String, _ f: @escaping () -> Void) {
        q.asyncAfter(deadline: .now() + sec) { log("[sim \(sc)] +\(f1(Date().timeIntervalSince(t0)))s \(label)"); f() }
    }
    func wake(_ a: String) { handleOWWLine(simJSON(["agent": a, "model": "hey_\(a)", "score": 0.99])) }
    func user(_ a: String) { handleNtfy(simEv("example-\(a)", ["project:sim", "agent:\(a)"], "sim question for \(a)")) }
    switch sc {
    case "short":      // (a) short exchange: reply finishes ~3 s after the wake
        at(0, "wake hey_claude") { wake("claude") }
        at(0.6, "iPhone claim claude") { handleNtfy(simClaim("claude", "claim")) }
        at(1.2, "iPhone sent claude") { handleNtfy(simClaim("claude", "sent")) }
        at(1.4, "user message on example-claude") { user("claude") }
        at(1.9, "claude thinking (working)") { handleNtfy(simThinking("claude", 1, "working")) }
        at(3.0, "claude final reply") { handleNtfy(simEv("example-claude", ["robot", "final"], "Done — short answer.")) }
    case "noreply":    // (b) wake, nothing follows
        at(0, "wake hey_codex (nothing follows)") { wake("codex") }
    case "long":       // (c) long streaming reply, then iPhone TTS
        at(0, "wake hey_grok") { wake("grok") }
        at(0.5, "iPhone claim grok") { handleNtfy(simClaim("grok", "claim")) }
        at(2.0, "iPhone sent grok") { handleNtfy(simClaim("grok", "sent")) }
        for k in 0..<10 { let ph = ["working", "running", "synthesizing"][k % 3]; at(3.0 + Double(k) * 4, "grok thinking #\(k + 1) (\(ph))") { handleNtfy(simThinking("grok", k + 1, ph)) } }
        at(20.0, "grok interim reply") { handleNtfy(simEv("example-grok", ["robot", "interim"], "Halfway there…")) }
        at(42.0, "grok final reply") { handleNtfy(simEv("example-grok", ["robot", "final"], String(repeating: "Long answer. ", count: 80))) }
        at(43.0, "PC publishes grok TTS clip") { handleNtfy(simEv("example-group", ["robot", "tts"], simJSON(["type": "tts", "agent": "grok", "msg_id": "m1", "hash": "h", "part": 1, "parts": 1, "seconds": 6.0, "at": Date().timeIntervalSince1970]))) }
        at(44.0, "iPhone TTS ttsplay") { handleNtfy(simClaim("tts-playback", "ttsplay")) }
        at(50.0, "iPhone TTS ttsend") { handleNtfy(simClaim("tts-playback", "ttsend")) }
    case "falsewake":  // 20261026-falsewake: OWW hey_claude on "hey bot", verdict unconfirmed -> cancel ~0.6 s
        at(0, "OWW hit hey_claude id=1") { handleOWWLine(simJSON(["agent": "claude", "model": "hey_claude", "score": 1.0, "id": 1])) }
        at(0.6, "verdict id=1 unconfirmed") { handleOWWLine(simJSON(["type": "verdict", "id": 1, "agent": "claude", "confirmed": false, "why": "starts with bot", "text": "Hey bot.", "ms": 45])) }
    case "realwake":   // real wake: verdict confirmed -> hold kept until the normal no_reply_start release
        at(0, "OWW hit hey_codex id=1") { handleOWWLine(simJSON(["agent": "codex", "model": "hey_codex", "score": 0.99, "id": 1])) }
        at(0.6, "verdict id=1 confirmed") { handleOWWLine(simJSON(["type": "verdict", "id": 1, "agent": "codex", "confirmed": true, "why": "name 'codex'", "text": "Hey codex fix the", "ms": 50])) }
        at(1.5, "late false hit id=2 (other speech)") { handleOWWLine(simJSON(["agent": "claude", "model": "hey_claude", "score": 0.95, "id": 2])) }
        at(2.1, "verdict id=2 unconfirmed") { handleOWWLine(simJSON(["type": "verdict", "id": 2, "agent": "claude", "confirmed": false, "why": "no agent name", "text": "yeah", "ms": 40])) }
    case "busy":       // agent busy: PC acks the message as queued
        at(0, "wake hey_claude") { wake("claude") }
        at(0.5, "iPhone claim claude") { handleNtfy(simClaim("claude", "claim")) }
        at(2.0, "iPhone sent claude") { handleNtfy(simClaim("claude", "sent")) }
        at(2.5, "ack queued busy") { handleNtfy(simEv("example-group", ["robot", "ack"], simJSON(["agent": "claude", "state": "queued", "hash": "x", "at": Date().timeIntervalSince1970, "busy": true]))) }
    case "stuck":      // reply starts then goes silent (run with MG_CONFIG safety_cap_s small)
        at(0, "wake hey_codex") { wake("codex") }
        at(0.5, "iPhone claim codex") { handleNtfy(simClaim("codex", "claim")) }
        at(1.5, "user message on example-codex") { user("codex") }
        at(3.0, "codex thinking (working), then silence") { handleNtfy(simThinking("codex", 1, "working")) }
    default: log("[sim] unknown scenario \(sc)"); exit(2)
    }
    q.asyncAfter(deadline: .now() + 240) { log("[sim \(sc)] still muted after 240s; giving up"); exit(1) }
}

// MARK: - main

setvbuf(stderr, nil, _IONBF, 0)
let args = CommandLine.arguments
if args.count > 1, args[1] == "--detect" { for s in args.dropFirst(2) { print("\(s) -> \(detect(s) ?? "-")") }; exit(0) }
if args.count > 1, args[1] == "--reftest" { refTest(args) }

var simScenario: String? = nil
if args.count > 2, args[1] == "--sim" { simScenario = args[2]; dryRun = true }
cfg = loadReplyCfg()

// Leftover state from a crash/kill -9: restore first (never in --sim: that file belongs to the live MicGuard).
if !dryRun, let d = try? Data(contentsOf: URL(fileURLWithPath: stateFile)), let s = try? JSONDecoder().decode(Saved.self, from: d) {
    saved = s; restoreInput("leftover state from previous run")
}
for sig in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP] {
    signal(sig) { s in emergencyRestore(); signal(s, SIG_DFL); raise(s) }
}
var sources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
    src.setEventHandler { restoreInput("signal \(sig)"); stopOWW(); log("exit on signal \(sig)"); exit(0) }
    src.resume(); sources.append(src)
}
atexit { emergencyRestore() }

if args.count > 2, args[1] == "--file" { fileTest = args[2] }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
log("micguard start pid \(getpid())\(dryRun ? " [sim \(simScenario ?? "")]" : "") reply-tracked wake mute: idle=\(f1(cfg.idle))s noClaim=\(f1(cfg.noClaim))s dictation=\(f1(cfg.dictation))s replyStart=\(f1(cfg.replyStart))s safetyCap=\(f1(cfg.safetyCap))s maxHold=\(f1(cfg.maxHold))s")
micTeeSetup()
if !dryRun && fileTest == nil { refTapLiveStart() }   // 20261027-aec: before the mic engine starts
let listener = Listener()
// 20261026-devchange: engine config changes are observed per-engine inside Listener (debounced rebuild).
// Also rebuild when the system default input device changes.
var defInAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
if !dryRun && fileTest == nil {
    let st = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defInAddr, q) { _, _ in
        let d = defaultInput()
        listener.scheduleRebuild("default input -> \(d.map { deviceName($0) } ?? "none")")
    }
    log("default-input listener \(st == noErr ? "installed" : "FAILED \(st)")")
}

// Warm openWakeWord immediately so the first spoken phrase isn't racing model load.
if fileTest == nil && !dryRun { startOWW() }

if !dryRun {
    AVCaptureDevice.requestAccess(for: .audio) { mic in
        log("microphone permission: \(mic ? "granted" : "DENIED")")
        guard mic else { log("waiting for microphone permission; retry in 30s"); q.asyncAfter(deadline: .now() + 30) { exit(3) }; return }
        listener.start()
    }
    discover(); log("ntfy base set"); ntfyLoop()
}
// release decisions (reply tracking) + TTS / silent-wake file gates
let timer = DispatchSource.makeTimerSource(queue: q)
timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
timer.setEventHandler {
  if !dryRun {
    // Silent-wake suppress file from Mac Agents: mute so Grok Bot hears nothing during Hey */take.
    let sw = FileManager.default.fileExists(atPath: suppressGrokFile)
    if sw {
        if !silentWakeHold {
            silentWakeHold = true
            if saved == nil { _ = muteInput(agent: "silent-wake", reason: "suppress_grok_audio") }
            else { _ = muteInput(agent: muteAgent, reason: "suppress_grok_audio extend") }
        } else {
            muteDeadline = max(muteDeadline, Date().addingTimeInterval(5))
        }
    } else if silentWakeHold {
        silentWakeHold = false
        if muteAgent == "silent-wake" { restoreInput("silent-wake ended") }
        else { log("silent-wake ended; keeping mute for \(muteAgent)") }
    }
    syncTTSSpeaking()
    // Don't time out a pure TTS mute while the file is still present.
    if ttsHold, FileManager.default.fileExists(atPath: ttsSpeakingFile) {
        muteDeadline = max(muteDeadline, Date().addingTimeInterval(5))
    }
  }
    replyTick()
}
timer.resume()
if let sc = simScenario { runSim(sc); dispatchMain() }
log("TTS gate: watching \(ttsSpeakingFile)")
app.run()
