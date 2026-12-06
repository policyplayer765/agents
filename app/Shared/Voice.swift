import Foundation
import WhisperKit
import AVFoundation
#if os(iOS)
import UIKit
#endif
#if os(macOS)
import CoreAudio
import AppKit
#endif

/// Voice input, two ways in:
///  - Tap / swipe to talk: the mic captures inside a tapped recording (red state). Auto-stops after a word-aware pause (0.7 s finished / 1.5 s neutral / 3.0 s unfinished, same as wake) and sends. Tap the live composer text to send now.
///  - "Hey Claude / Codex / Grok" (wake word, on by default, Settings): while the app is open the mic engine runs
///    continuously into a rolling 12 s buffer (echo-cancelled). Speech onsets are checked on-device with the same
///    Whisper model; when an utterance starts with "Hey <agent>", the take begins FROM THE BUFFER at the utterance
///    start, so nothing said after the wake word is lost (the engine is never stopped or restarted at the wake word).
///    The take ends after ~1 s of silence, is transcribed in full, the prefix stripped, and sent to that agent.
///    Single sender: a robot,claim on example-group; if the Mac and iPhone both hear it, the earliest wake time wins.
@MainActor final class Voice: ObservableObject {
    static let shared = Voice()
    @Published var recording = false
    @Published var transcript = ""
    @Published var status = ""
    @Published var agent: Agent?
    @Published var context: Chat?      // which screen started the recording
    @Published var ready = false
    @Published var wakeListening = false    // engine running, waiting for "Hey <agent>" (the mic is on: shown in the UI)
    @Published var wakeTake = false          // the current recording was started by the wake word
    /// Take ended, transcribing/sending: the live preview stays up until the sent bubble replaces it.
    @Published var finalizing = false
    /// Mic stopped delivering audio during a take: shown as "Not capturing, tap to restart" (red) until audio flows again.
    @Published var captureProblem: String?
    /// "Hold" drafts per agent (VoiceHold.swift): not sent yet; the mic keeps listening without the wake word.
    struct HoldDraft: Equatable { var agent: Agent; var context: Chat?; var text: String; var since: Date; var lastSpeech: Date; var micOff = false; var all: [Agent]? = nil }
    /// allagents (2026-11-24): the group composer's target was "All agents" when this take was started by a tap: the
    /// take goes to every one of these agents (header on each copy), not just to `agent`. nil = one agent (wake word,
    /// "Hey Codex …" prefix, per-agent chat). The 13:47 bug: a tap take in an All-agents group went only to Grok.
    @Published private(set) var fanout: [Agent]? = nil
    @Published var holds: [Agent: HoldDraft] = [:]
    @Published var holdListening = false     // waiting for the next utterance of a hold (no wake word needed)
    private var holdAgent: Agent?
    private var holdTake = false             // current take is a hold continuation
    private var holdLoop: Task<Void, Never>?
    private var partialTask: Task<Void, Never>?
    private var groupMode = false
    private var starting = false
    private var wk: WhisperKit?
    private var loading: Task<WhisperKit?, Never>?
    let audio = Recorder()
    let arbiter = WakeArbiter()
    private var loop: Task<Void, Never>?
    private let threshold: Float = 0.02          // RMS of echo-cancelled 16 kHz input that counts as speech
    private let maxSeconds: Double = 15 * 60     // safety cap only: a take ends on a pause, a tap or "send" (was 60 s and cut long dictations)
    private let launch = Date()
    private var standbyWanted = 0           // chat screens on screen (iOS standby only)
    private var standbyTask: Task<Void, Never>?
    /// App in the foreground (iOS: active; Mac: not hidden/backgrounded). Set from scenePhase.
    var foreground = true { didSet { if oldValue != foreground { if foreground { foregroundAt = Date() }; WakeLog.line("APP foreground -> \(foreground)") } } }
    private var foregroundAt = Date()
    var wakeOn: Bool { UserDefaults.standard.object(forKey: "wakeOn") as? Bool ?? wakeDefault }
    /// Bench mode: audio comes from a file, nothing is published or sent.
    var bench = false
    var benchLog: [String] = []
    /// Wake detection is paused while the app itself is reading a reply aloud (never transcribe our own speech).
    /// Also publishes TTS-playing state so Mac MicGuard can mute the default input (Grok Bot's always-on
    /// channel must not hear speaker playback), and on iOS takes an exclusive playAndRecord session so a
    /// concurrent Grok Bot voice call can't keep capturing the speaker into its wake/respond path.
    var speaking = false {
        didSet {
            guard speaking != oldValue else { return }
            NSLog("[Wake] %@", speaking ? "paused while reading aloud" : "resumed")
            publishTTSSpeaking(speaking)
            refreshStandby()      // wake off: tear the mic engine (and the audio session) down when read-aloud ends
        }
    }

    /// Mac: ~/AgentsApp/micguard/tts_speaking (MicGuard polls). Both platforms: robot,claim phase ttsplay/ttsend.
    /// iOS: exclusive audio session while true so other apps' capture is interrupted for the TTS window.
    private func publishTTSSpeaking(_ on: Bool) {
        #if os(macOS)
        let path = NSHomeDirectory() + "/AgentsApp/micguard/tts_speaking"
        if on {
            let body = "agent=tts\nats=\(Date().timeIntervalSince1970)\n"
            try? body.write(toFile: path, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(atPath: path)
        }
        #endif
        #if os(iOS)
        // Exclusive while TTS plays OR silent-wake is armed (never let Grok Bot reclaim the session early).
        let wantMix = !on && !suppressGrokAudio
        audio.mixWithOthers = wantMix
        do {
            try audio.setMixable(wantMix)
        } catch {
            NSLog("[Wake] TTS session mixable=%@: %@", wantMix ? "mixable" : "exclusive", "\(error)")
        }
        #endif
        if !bench {
            arbiter.announce(key: "tts-playback", phase: on ? "ttsplay" : "ttsend")
        }
    }

    /// Call after ensureEngine/standby while speaking: standby configures mixable, which would let a
    /// concurrent Grok Bot call keep capturing; reclaim exclusive for the TTS window.
    func reassertTTSSession() {
        guard speaking || suppressGrokAudio else { return }
        #if os(iOS)
        audio.mixWithOthers = false
        do { try audio.setMixable(false) } catch { NSLog("[Wake] reassert TTS exclusive: %@", "\(error)") }
        #endif
    }

    // MARK: - Silent wake (hard audio gate)
    // When "Hey Claude / Codex / Grok" fires, Grok Bot must produce ZERO audible output (no "that's not for me",
    // no acknowledgment). This is NOT a prompt: we take an exclusive audio session (iOS) and raise a flag that
    // local playback checks before synthesizing/playing. Cleared after the take ends (+ short tail).
    /// True while a wake take owns the mic: block Grok Bot / Grok-agent filler audio at the player.
    private(set) var suppressGrokAudio = false
    /// Wall-clock: keep suppress active until this time (covers the post-take tail).
    private(set) var muteOutputUntil = Date.distantPast
    private var suppressClearTask: Task<Void, Never>?

    /// Arm the hard gate the instant a wake phrase is accepted. Deterministic; no model involved.
    func armSilentWake(reason: String) {
        suppressClearTask?.cancel()
        suppressGrokAudio = true
        muteOutputUntil = Date.distantFuture
        #if os(iOS)
        mixablePending = false
        audio.mixWithOthers = false
        do { try audio.setMixable(false) } catch { NSLog("[Wake] silent-wake exclusive: %@", "\(error)") }
        #endif
        #if os(macOS)
        // Signal MicGuard / local helpers: wake owns the floor; Grok Bot must stay silent.
        let path = NSHomeDirectory() + "/AgentsApp/micguard/suppress_grok_audio"
        try? "on\nreason=\(reason)\nats=\(Date().timeIntervalSince1970)\n".write(toFile: path, atomically: true, encoding: .utf8)
        #endif
        // Drop any in-flight Grok-agent read-aloud so it can't talk over the routed agent.
        if Speaker.shared.playing == .grok { Speaker.shared.stop() }
        NSLog("[Wake] silent-wake ARMED (%@): Grok audio suppressed", reason)
    }

    /// Clear after the take is done. `tailMs` lets room echo / a late Grok Bot barge-in die out.
    func clearSilentWake(tailMs: Int = 800, reason: String) {
        suppressClearTask?.cancel()
        let until = Date().addingTimeInterval(Double(tailMs) / 1000)
        muteOutputUntil = until
        suppressClearTask = Task { @MainActor in
            let delay = until.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .milliseconds(Int(delay * 1000))) }
            guard !Task.isCancelled else { return }
            // Still in a wake take or reading aloud: stay armed / let speaking own exclusivity.
            if self.recording && self.wakeTake { return }
            self.suppressGrokAudio = false
            self.muteOutputUntil = Date.distantPast
            #if os(macOS)
            try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/AgentsApp/micguard/suppress_grok_audio")
            #endif
            #if os(iOS)
            if !self.speaking {
                self.audio.mixWithOthers = true
                // wordaware: while the take is still being finished/sent, do the blocking session reconfigure AFTER the POST (finishWake's defer)
                if self.finalizing { self.mixablePending = true }
                else { do { try self.audio.setMixable(true) } catch { NSLog("[Wake] silent-wake restore mixable: %@", "\(error)") } }
            }
            #endif
            NSLog("[Wake] silent-wake CLEARED (%@)", reason)
        }
    }

    /// Synchronous check for any local player: true => do not synthesize or play Grok audio.
    var grokAudioBlocked: Bool {
        if suppressGrokAudio { return true }
        if Date() < muteOutputUntil { return true }
        return false
    }

    /// iOS: keep the mic engine pre-warmed (pre-roll only) while a chat is on screen.
    func chatVisible(_ on: Bool) {
        #if os(iOS)
        standbyWanted = max(0, standbyWanted + (on ? 1 : -1))
        refreshStandby()
        #endif
    }
    /// Engine wanted = wake word on and app in the foreground (both platforms), or (iOS) a chat on screen for tap pre-roll.
    private var healthTask: Task<Void, Never>?
    private var standbyFailures = 0
    private var downTicks = 0
    private var standbyInFlight = false
    private var retryTask: Task<Void, Never>?
    /// One-shot dry-run self-test: `defaults write <domain> wakeSelfTest /path/16k.wav` before launch. The file is fed into
    /// the live wake buffer in place of the mic for a few seconds; a detection is logged, never claimed or sent.
    private(set) var dryRun = false
    private var selfTestDone = false
    /// iPhone: dropping Documents/wake_selftest.wav at any time (devicectl copy to) runs it as a dry-run utterance; results land in wakelog/wake.log.
    private var injectingTest = false
    func pollSelfTest() {
        guard !dryRun, wk != nil, !recording, !injectingTest else { return }
        let docFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("wake_selftest.wav").path
        if FileManager.default.fileExists(atPath: docFile) { selfTestDone = false; maybeSelfTest() }
    }
    private func maybeSelfTest() {
        guard !selfTestDone else { return }
        let docFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("wake_selftest.wav").path
        var path = UserDefaults.standard.string(forKey: "wakeSelfTest")
        if path == nil, FileManager.default.fileExists(atPath: docFile) {     // iPhone: drop this file into the app's Documents
            let tmp = NSTemporaryDirectory() + "wake_selftest.wav"
            try? FileManager.default.removeItem(atPath: tmp)
            try? FileManager.default.moveItem(atPath: docFile, toPath: tmp); path = tmp
        }
        guard let path else { return }
        selfTestDone = true
        UserDefaults.standard.removeObject(forKey: "wakeSelfTest")
        guard let f = Self.load16k(path) else { NSLog("[Wake] self-test: cannot read %@", path); return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            for _ in 0..<120 where self.wk == nil { try? await Task.sleep(for: .milliseconds(500)) }   // wait for Whisper (cold load after install)
            NSLog("[Wake] SELF-TEST start (%.1f s file, mic paused, dry run)", Double(f.count) / 16000)
            WakeLog.line(String(format: "SELFTEST start %.1fs file (dry run, mic paused) | %@", Double(f.count) / 16000, self.wakeState()))
            self.dryRun = true; self.audio.injectOnly = true; self.injectingTest = true
            let all = [Float](repeating: 0, count: 16000) + f + [Float](repeating: 0, count: 40000)
            var i = 0
            while i < all.count { self.audio.feed(Array(all[i..<min(all.count, i + 800)])); i += 800; try? await Task.sleep(for: .milliseconds(50)) }
            self.audio.injectOnly = false; self.injectingTest = false
            try? await Task.sleep(for: .seconds(8))
            if self.dryRun { self.dryRun = false; NSLog("[Wake] SELF-TEST: no wake word detected"); WakeLog.line("SELFTEST end: no wake word detected") }
        }
    }
    /// Restarts the mic engine if it died (config change, mic taken by another process, IO start failure). Checks every 2 s.
    private func startHealthWatch() {
        audio.onConfigChange = { [weak self] in Task { @MainActor in self?.restartEngine("configuration change") } }
        guard healthTask == nil else { return }
        #if os(macOS)
        startMacRebuildTriggers()
        #endif
        healthTask = Task { @MainActor in
            var beat = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if self.audio.stalled && !self.recording { self.restartEngine(String(format: "no mic audio for %.1f s", self.audio.feedAge)) }
                // 20261102-selfheal: the listener must never stay dead. Wanted but not running, and no start/retry in flight -> start it again.
                if self.wakeOn && self.foreground && !self.recording && !self.audio.running {
                    self.downTicks += 1
                    if self.downTicks >= 5 && !self.standbyInFlight && self.retryTask == nil {
                        self.downTicks = 0
                        WakeLog.line("SELFHEAL watchdog: listener down, starting it again (standby failures so far \(self.standbyFailures)) | " + self.wakeState())
                        self.refreshStandby()
                    }
                    if beat % 15 == 0 { WakeLog.line("DOWN | listener not running, standby failures \(self.standbyFailures) | " + self.wakeState()) }
                } else { self.downTicks = 0 }
                if let n = UserDefaults.standard.object(forKey: "wakeSimBeginFails") as? Int, n > 0, self.audio.running, !self.recording {
                    self.restartEngine("simulated stall (test, \(n) failing starts queued)")      // test hook: defaults write <domain> wakeSimBeginFails N
                }
                beat += 1
                self.pollSelfTest()
                if beat % 15 == 1, self.audio.running { WakeLog.line("ALIVE | " + self.wakeState()) }
                if beat % 30 == 1, self.audio.running {
                    NSLog("[Wake] alive: listener %@, voice processing %@, last mic audio %.2f s ago, engine starts %d", self.wakeLoop != nil ? "running" : "off",
                          self.audio.voiceProcessingOn ? "on" : "off", self.audio.feedAge, self.audio.engineStarts)
                }
            }
        }
    }
    private var lastRestart = Date.distantPast
    /// 20261102-selfheal: tear the capture down and build it again from scratch (new AVAudioEngine, mic re-resolved), now.
    func rebuildCapture(_ why: String) {
        guard !bench, !recording else { return }
        WakeLog.line("SELFHEAL rebuild capture: \(why) | " + wakeState())
        standbyFailures = 0; downTicks = 0; retryTask?.cancel(); retryTask = nil; lastRestart = .distantPast
        restartEngine("rebuild: \(why)")
    }
    #if os(macOS)
    private var rebuildGen = 0
    private var macTriggersOn = false
    /// Sleep/wake, lid open and display wake, and CoreAudio device-list changes (the built-in mic coming back or going away).
    private func startMacRebuildTriggers() {
        guard !macTriggersOn else { return }
        macTriggersOn = true
        let later: @Sendable (String, Bool) -> Void = { [weak self] why, onlyIfNeeded in
            Task { @MainActor in
                guard let self else { return }
                self.rebuildGen += 1; let g = self.rebuildGen
                try? await Task.sleep(for: .seconds(1.5))                // let the devices settle, collapse bursts of events
                guard g == self.rebuildGen else { return }
                if onlyIfNeeded && self.audio.running && !self.audio.stalled && self.audio.micDeviceID == MacMic.deviceID() { return }
                self.rebuildCapture(why)
            }
        }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in later("system woke from sleep", false) }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in later("screens woke (lid open / display on)", false) }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main) { _, _ in later("audio device list changed", true) }
    }
    #endif
    func restartEngine(_ why: String) {
        guard !bench, !recording, Date().timeIntervalSince(lastRestart) > 1.5 else { return }
        lastRestart = Date()
        NSLog("[Voice] restarting mic engine: %@", why)
        WakeLog.line("ENGINE restart: \(why) | " + wakeState())
        if audio.playerInEngine { audio.skipInEnginePlayer = true; NSLog("[Voice] next start: echo-cancelled mic with read-aloud on the fallback player") }
        stopWake(); audio.stop()
        refreshStandby()
    }

    /// QA: tear the mic down and start it again without waiting, like a plain app reopen. The start itself is off the main thread.
    func qaKickStandby() {
        audio.stop()
        Task { try? await self.audio.standby() }
    }

    func refreshStandby() {
        guard !bench else { return }
        startHealthWatch()
        standbyTask?.cancel()
        let wantWake = wakeOn && foreground
        #if os(iOS)
        // Foreground-only listening: if the screen auto-locks the app backgrounds and the mic stops, and the first phrase after the
        // phone wakes is lost while the engine restarts. Keep the screen on while the wake word is listening in the foreground.
        let keepAwake = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true
        if UIApplication.shared.isIdleTimerDisabled != (wantWake && keepAwake) { UIApplication.shared.isIdleTimerDisabled = wantWake && keepAwake; WakeLog.line("SCREEN keep-awake -> \(wantWake && keepAwake)") }
        // audio: with hands-free "Hey" listening OFF (default), a visible chat / launch / foreground never starts the mic session, so Apple Music
        // is left alone. Only a take, a hold or read-aloud touches audio. ON: unchanged (listens while the app is open).
        let want = wantWake || (wakeOn && standbyWanted > 0 && foreground) || speaking || holdListening
        #else
        let want = wantWake || speaking || holdListening
        #endif
        if want && !recording && AVAudioApplication.shared.recordPermission == .undetermined {
            Task { if await AudioProcessor.requestRecordPermission() { self.refreshStandby() } }
            return
        }
        if want && !recording {
            let engineIsDown = !audio.running
            standbyTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(engineIsDown ? 40 : 300))
                guard !Task.isCancelled, !self.recording, AVAudioApplication.shared.recordPermission == .granted else { return }
                self.audio.ringSeconds = (wantWake || self.holdListening || self.speaking) ? 12 : 0.7
                self.standbyInFlight = true; self.retryTask?.cancel(); self.retryTask = nil
                defer { self.standbyInFlight = false }
                // Engine start + the audio-flowing poll run off the main thread so opening the app does not freeze scrolling.
                let tS = Date()
                if engineIsDown { WakeLog.line("STANDBY queued off the main thread") }
                do { try await self.audio.standby(); self.standbyFailures = 0
                    if engineIsDown { WakeLog.line(String(format: "STANDBY ready: engine start took %.0f ms, %.0f ms after the app became active (main thread was not blocked)", Date().timeIntervalSince(tS) * 1000, Date().timeIntervalSince(self.foregroundAt) * 1000)) }
                } catch {
                    self.standbyFailures += 1
                    NSLog("[Voice] standby failed (%d): %@", self.standbyFailures, "\(error)")
                    // 20261102-selfheal: never give up (it used to stop after 5 retries and the Mac listener stayed dead for 5 h after a lid
                    // close). Retry with backoff 2,4,8,16,30,30... s; every attempt builds a brand-new engine and re-resolves the mic.
                    let wait = min(30, 2 << min(self.standbyFailures - 1, 4))
                    WakeLog.line("SELFHEAL standby failed #\(self.standbyFailures): \(error) -> retry in \(wait) s")
                    self.retryTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(wait))
                        guard !Task.isCancelled else { return }
                        self.retryTask = nil
                        WakeLog.line("SELFHEAL retry #\(self.standbyFailures)")
                        self.refreshStandby()
                    }
                    return
                }
                if wantWake { self.startWake(); self.maybeSelfTest() }
                else if self.speaking { self.startWake() }          // stop detector during read-aloud
                else { self.stopWake() }
            }
        } else if !recording {
            audio.stop()
            stopWake()
        }
    }

    /// Debug benchmark (launch arg --mic-bench): cold start vs standby start, tap -> first captured sample.
    func bench() async -> String {
        var out: [String] = []
        for mode in ["cold", "standby"] {
            audio.stop()
            try? await Task.sleep(for: .milliseconds(800))
            if mode == "standby" { try? await audio.standby(); try? await Task.sleep(for: .milliseconds(1500)) }
            let pre = audio.prerollSeconds
            let t = Date()
            do { try await audio.start() } catch { out.append("\(mode): error \(error)"); continue }
            let startCall = Date().timeIntervalSince(t)
            while audio.firstSampleAfterArm == nil && Date().timeIntervalSince(t) < 5 { try? await Task.sleep(for: .milliseconds(2)) }
            let first = audio.firstSampleAfterArm.map { String(format: "%.0f ms", $0 * 1000) } ?? "none"
            out.append(String(format: "%@: start() %.0f ms, tap->first new sample %@, pre-roll %.2f s", mode, startCall * 1000, first, pre))
            audio.stop()
        }
        let r = out.joined(separator: " | ")
        NSLog("[Voice] BENCH %@", r)
        return r
    }

    /// Called at app launch and on return to foreground: load + prewarm once, keep it alive app-wide.
    func warmUp() {
        guard wk == nil, loading == nil else { return }
        if correctors[defaultProjectId] == nil, correctorLoad == nil { correctorLoad = Task.detached(priority: .utility) { Self.makeCorrector(defaultProjectId) } }
        loading = Task.detached(priority: .userInitiated) { () -> WhisperKit? in
            let t0 = Date()
            guard let folder = Bundle.main.url(forResource: "openai_whisper-base.en", withExtension: nil) else {
                NSLog("[Voice] model missing from bundle"); return nil
            }
            do {
                let k = try await WhisperKit(WhisperKitConfig(modelFolder: folder.path, verbose: false, logLevel: .error,
                                                              prewarm: true, load: true, download: false))
                let t1 = Date()
                var o = DecodingOptions(); o.withoutTimestamps = true
                _ = try? await k.transcribe(audioArray: [Float](repeating: 0, count: 16000), decodeOptions: o)   // warm the decode path
                let t2 = Date()
                NSLog("%@", String(format: "[Voice] model load+prewarm %.2fs, first silent transcribe %.2fs, ready %.2fs after start",
                             t1.timeIntervalSince(t0), t2.timeIntervalSince(t1), t2.timeIntervalSince(t0)))
                return k
            } catch {
                NSLog("[Voice] load error: %@", "\(error)"); return nil
            }
        }
        Task {
            let k = await loading?.value
            wk = k; ready = k != nil; loading = nil
            if k != nil { _ = await whisper([Float](repeating: 0, count: 24000), short: true) }   // warm the short "stop" decode path
            if let c = await correctorLoad?.value, correctors[defaultProjectId] == nil { correctors[defaultProjectId] = c }
            correctorLoad = nil
            if k != nil { _ = promptedOptions() }        // glossary context + prompt tokens ready before the first take
            NSLog("%@", String(format: "[Voice] launch-to-ready %.2fs", Date().timeIntervalSince(launch)))
        }
    }

    struct ComposerDraft {
        let text: String
        let consume: () -> Void

        func adding(_ transcript: String) -> String { text + "\n\n" + transcript }
    }

    private var composerDraft: ComposerDraft?
    var composerDraftText: String { composerDraft?.text ?? "" }

    /// Tap = start; recording auto-stops after a word-aware pause (0.7 / 1.5 / 3.0 s, see WordAware) and sends.
    /// The composer send button (not the cancel/xmark) stops and sends now. Toggle while recording still sends, as a fallback.
    /// all: the composer's "All agents" list (group chat only); nil sends the take to `a` alone.
    func toggle(_ a: Agent, from chat: Chat? = nil, all: [Agent]? = nil, draft: ComposerDraft? = nil) {
        if recording { Task { await stopAndSend() } ; return }
        guard !starting else { return }
        arm(a, from: chat, all: all, draft: draft)
        Task { await start(a) }
    }
    /// The routing half of a tap take (also the QA entry): which screen, group or not, and the All-agents list.
    func arm(_ a: Agent, from chat: Chat?, all: [Agent]?, draft: ComposerDraft? = nil) {
        composerDraft = draft
        context = chat ?? .agent(a, defaultProjectId)
        groupMode = context?.isGroup ?? false
        fanout = groupMode && (all?.count ?? 0) > 1 ? all : nil
        cancelledTake = false
        takeEpoch += 1
    }
    /// Composer send, or a tap on the live composer text: stop capture and send (the old red-stop behavior).
    func sendTake() {
        guard recording else { return }
        qaSendTakeCount += 1
        // Self-test / fixture with no mic loop: deliver the preview once, no session, no publish (qa sink).
        if qaCaptureDeliveries && loop == nil {
            guard let a = agent else { return }
            let text = transcript, all = fanout, epoch = takeEpoch
            recording = false; wakeTake = false; holdTake = false; status = "Sent"
            Task { await deliverVoice(text, to: a, all: all, fromTakeEpoch: epoch) }
            return
        }
        Task { await stopAndSend() }
    }
    private(set) var qaSendTakeCount = 0
    /// A hold continuation is on the mic (not a tap-to-talk take). Tap-to-send on the live composer text stays off during a hold.
    var isHoldTake: Bool { holdTake }

    /// Auto-send after a pause. New key, off by default (Satoshi, 2026-11-28). When off, a tap take stays open until he sends (tap the live composer text or the send arrow) or cancels. The 15-minute safety cap still ends a take. When on, today's silence / no-speech rules apply.
    var autoSendOnSilence: Bool { UserDefaults.standard.object(forKey: "autoSendOnSilence") as? Bool ?? false }

    enum SilenceAction { case keep, send, cancelEmpty }
    /// Decision used by the tap-take loop (and --qa-manualsend). `endWait` is the WordAware / 1.5 s pause.
    func silenceAction(speech: Bool, quiet: Double, elapsed: Double, endWait: Double, cap: Double = 15 * 60) -> SilenceAction {
        if elapsed > cap { return .send }
        guard autoSendOnSilence else { return .keep }
        if speech && quiet >= endWait { return .send }
        if !speech && elapsed > 8 { return .cancelEmpty }
        return .keep
    }
    private func stopAndSend() async {
        if finishing { commitNow = true; return }   // already folding in a tail: just stop waiting and send what we have
        guard recording else { return }
        loop?.cancel(); loop = nil
        takeEnded(wakeTake ? "wake: tapped stop" : "tap: tapped stop")
        await finish()
    }

    static var aliases: [(Agent, String)] { WakeWords.aliases }
    /// Group view: a spoken "Hey Codex/Claude/Grok" prefix picks the target and is stripped (WakeWords.swift).
    static func heyPrefix(_ t: String) -> (Agent, String)? { WakeWords.heyPrefix(t) }
    static func wakeMatch(_ t: String) -> (Agent, String)? { WakeWords.wakeMatch(t) }

    private func start(_ a: Agent) async {
        let tap = Date()
        agent = a; transcript = ""
        if wk == nil { warmUp() }
        starting = true; defer { starting = false }
        guard await AudioProcessor.requestRecordPermission() else {
            composerDraft = nil
            status = "Microphone permission denied"
            return
        }
        Speaker.shared.stop()                // you're talking: stop reading aloud
        do {
            try await audio.start()
            recording = true; wakeTake = false; takeBegan = Date()
            standbyTask?.cancel()
            status = "Listening…"
            NSLog("%@", String(format: "[Voice] tap-to-recording %.3fs (model %@)", Date().timeIntervalSince(tap), wk == nil ? "still warming" : "ready"))
            loop = Task { await self.run() }
        } catch {
            composerDraft = nil
            status = "Mic error: \(error.localizedDescription)"
        }
    }

    private var options: DecodingOptions {
        var o = DecodingOptions()
        o.skipSpecialTokens = true
        o.withoutTimestamps = true
        return o
    }

    /// Wake-phrase check on a short onset slice ("Hey Codex" is ~0.7-1.2 s). ROOT CAUSE of the 5-20 tries (2026-10-28): WhisperKit
    /// decodes only `while seek < clipEnd - windowClipTime` (default 1.0 s), so every slice <= 1.0 s came back EMPTY in ~3 ms and a short
    /// "Hey Claude" was never heard. windowClipTime 0 lets short slices decode; the no-speech/log-prob gates are off as for "Stop.".
    private func wakeOptions(primed: Bool) -> DecodingOptions {
        var o = options
        o.windowClipTime = 0
        o.noSpeechThreshold = nil; o.logProbThreshold = nil; o.firstTokenLogProbThreshold = nil
        o.temperatureFallbackCount = 0
        // Second pass only (see check()): Whisper heard a greeting but not a known name ("Hey Cortex", "Hey Kodak", "Hey Clyde").
        // Prime the decoder with the three phrases so near-miss sounds resolve to them.
        if primed, let tk = wk?.tokenizer { o.promptTokens = tk.encode(text: " Hey Claude. Hey Codex. Hey Grok.").filter { $0 < tk.specialTokens.specialTokenBegin } }
        return o
    }

    /// Short-word decoding: no "no speech" / log-prob gates (they blank a lone 0.4 s "stop"), prompt primed with "Stop.".
    private var stopOptions: DecodingOptions {
        var o = options
        o.noSpeechThreshold = nil; o.logProbThreshold = nil; o.compressionRatioThreshold = nil
        o.temperatureFallbackCount = 0
        if let tk = wk?.tokenizer { o.promptTokens = tk.encode(text: " Stop.").filter { $0 < tk.specialTokens.specialTokenBegin } }
        return o
    }
    // ---- context-aware autocorrect (Autocorrect.swift): glossary prompt for Whisper + post-transcription fixes ----
    /// One corrector per project: glossary_base (agent/tool words) + glossary_<projectId> if that project has one
    /// (a project without one gets the base only, never another project's terms) + that project's own recent chat.
    /// The default project's is loaded off the main actor in parallel with the Whisper model (warmUp); others on first use.
    private var correctors: [String: Autocorrect] = [:]
    private var correctorLoad: Task<Autocorrect, Never>?
    /// Active project: the chat the take was started from / sent to (wake takes: the chat in front at detection).
    private var activeProject: String { context?.project ?? Store.shared.viewing?.project ?? defaultProjectId }
    private func corrector(_ p: String) -> Autocorrect {
        if let c = correctors[p] { return c }
        let c = Self.makeCorrector(p); correctors[p] = c; return c
    }
    nonisolated static func makeCorrector(_ project: String) -> Autocorrect {
        let t0 = Date()
        func load(_ n: String) -> Data? { Bundle.main.url(forResource: n, withExtension: "json").flatMap { try? Data(contentsOf: $0) } }
        let own = load("glossary_" + project)
        // Reworked corrector (2026-10-22 21:40, /tmp/apple_bench/rework): one glossary = shared base + this project's own
        // file merged here; English blocklist for all; the domain homophone rules (catch->cache, idol->idle, ...) only
        // for projects with their own glossary, so a project without one never gets project rules.
        let a = Autocorrect(glossary: mergeGlossaries([load("glossary_base"), own].compactMap { $0 }), vocab: load("vocab") ?? load("vocab_fallback"),
                            blocklist: load("english_blocklist"), domainRules: own == nil ? nil : load("domain_rules"))
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Agents")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        a.logURL = dir.appendingPathComponent("autocorrect.log")
        // Autocorrect v2 (2026-10-23, ~/autocorrect_lab): stray-prefix, typo layers (SymSpell+Damerau-Levenshtein on the
        // zxcvbn wiki/tv frequency lists, MIT), resegmenting and the personal table from your own messages, behind the c5
        // precision gates. Voice text gets the voice layers only; typed text (send()) gets the typo layers as well.
        a.v2 = AutocorrectV2.load(project: project, glossary: load)
        NSLog("%@", String(format: "[Autocorrect] project %@: %@ (%@) loaded in %.0f ms, log %@", project, own == nil ? "base glossary only" : "own glossary + base",
                           a.version, Date().timeIntervalSince(t0) * 1000, a.logURL?.path ?? "-"))
        return a
    }
    /// Base + project glossary -> one glossary JSON (words/identifiers/phrases concatenated, common from any).
    nonisolated static func mergeGlossaries(_ parts: [Data]) -> Data? {
        var out: [String: Any] = ["words": [Any](), "identifiers": [Any](), "phrases": [Any](), "common": [Any]()]
        var built: [String] = []
        for d in parts {
            guard let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            for k in ["words", "identifiers", "phrases", "common"] { out[k] = (out[k] as? [Any] ?? []) + (r[k] as? [Any] ?? []) }
            built.append("\(r["project"] ?? "?")@\(r["built_at"] ?? "")")
        }
        out["built_at"] = built.joined(separator: " + ")
        return try? JSONSerialization.data(withJSONObject: out)
    }
    private var correctorBuiltFor: [String: Int] = [:]
    private var promptOn: Bool { UserDefaults.standard.object(forKey: "voicePrompt") as? Bool ?? true }
    /// ON by default with the reworked rules (held-out: 9/28 mishears fixed, 0 wrong changes). Installs that got the
    /// interim forced-off build are switched back on once; `defaults write <domain> voiceAutocorrect -bool false` turns it off.
    private var autocorrectOn: Bool {
        let d = UserDefaults.standard
        if d.integer(forKey: "voiceAutocorrectReset") < 2 { d.set(true, forKey: "voiceAutocorrect"); d.set(2, forKey: "voiceAutocorrectReset") }
        return d.object(forKey: "voiceAutocorrect") as? Bool ?? true
    }
    /// Recent context = last 50 agent-authored messages per agent IN THIS PROJECT (never Satoshi's own text: it may hold
    /// the mishearings). Returns the context key (project + message count) for the prompt cache.
    @discardableResult private func refreshCorrectorContext(_ p: String) -> String {
        let per = Agent.allCases.map { Store.shared.msgs($0, p) }
        let total = per.reduce(0) { $0 + $1.count }
        let key = "\(p)#\(total)"
        guard total != correctorBuiltFor[p] else { return key }
        correctorBuiltFor[p] = total
        var texts: [(Date, String)] = []
        for list in per { for m in list.filter({ $0.kind != .user }).suffix(50) { texts.append((m.time, String(m.text.prefix(4000)))) } }
        corrector(p).setRecent(texts.sorted { $0.0 < $1.0 }.map(\.1))
        return key
    }
    func autocorrect(_ t: String) -> String {
        guard autocorrectOn, !t.isEmpty else { return t }
        let t0 = Date(), p = activeProject
        refreshCorrectorContext(p)
        let (s, f) = corrector(p).correct(t)
        if !f.isEmpty { NSLog("%@", String(format: "[Autocorrect] %@: %d fix(es) in %.1f ms", p, f.count, Date().timeIntervalSince(t0) * 1000)) }
        return s
    }
    /// Typed composer text (and Superwhisper/keyboard dictation) at send: the same per-project corrector, which also runs
    /// the v2 typo layers on typed text. UserDefaults "typedAutocorrect" (default OFF since 23 Oct 2026: held-out test showed ~10% of messages harmed; Satoshi must approve turning it on).
    var typedAutocorrectOn: Bool { UserDefaults.standard.object(forKey: "typedAutocorrect") as? Bool ?? false }
    func autocorrectTyped(_ t: String, project p: String) -> (String, [Autocorrect.Fix]) {
        guard typedAutocorrectOn, !t.isEmpty else { return (t, []) }
        let t0 = Date()
        refreshCorrectorContext(p)
        let (s, f) = corrector(p).correct(t)
        if !f.isEmpty { NSLog("%@", String(format: "[Autocorrect] typed %@: %d fix(es) in %.1f ms", p, f.count, Date().timeIntervalSince(t0) * 1000)) }
        return (s, f)
    }
    /// Prompt = agent names + the most relevant recent-chat terms of the active project, within ~32 tokens (each prompt
    /// token is a decoder prefill step). Rebuilt only when the project or its chat changes.
    private var promptCache: (key: String, tokens: [Int], words: Set<String>)?
    private func promptedOptions() -> (DecodingOptions, Set<String>)? {
        guard promptOn, let tk = wk?.tokenizer else { return nil }
        let p = activeProject
        let key = refreshCorrectorContext(p)
        if promptCache?.key != key {
            let budget = (UserDefaults.standard.object(forKey: "voicePromptTokens") as? Int) ?? 32
            var picked: [String] = [], toks: [Int] = []
            for t in corrector(p).promptTerms() {
                let cand = tk.encode(text: " " + (picked + [t]).joined(separator: ", ") + ".").filter { $0 < tk.specialTokens.specialTokenBegin }
                if cand.count > budget { continue }
                picked.append(t); toks = cand
            }
            let words = Set(picked.joined(separator: " ").lowercased().components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted).filter { !$0.isEmpty })
            promptCache = (key, toks, words)
            NSLog("[Autocorrect] %@ Whisper prompt %d tokens: %@", p, toks.count, picked.joined(separator: ", "))
        }
        guard let pc = promptCache, !pc.tokens.isEmpty else { return nil }
        var o = options
        o.promptTokens = pc.tokens
        return (o, pc.words)
    }
    /// Whisper sometimes echoes the conditioning prompt on quiet/short audio: 4+ prompt words in a row = echo.
    nonisolated static func echoesPrompt(_ t: String, _ words: Set<String>) -> Bool {
        var run = 0
        for w in t.lowercased().components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted) where !w.isEmpty {
            run = words.contains(w) ? run + 1 : 0
            if run >= 4 { return true }
        }
        return false
    }

    private func whisper(_ samples: [Float], waitForModel: Bool = false, short: Bool = false, prompted: Bool = false, timestamps: Bool = false, wake: Bool = false, wakePrimed: Bool = false) async -> String {
        var k = wk
        if k == nil, waitForModel { k = await loading?.value; if let k { wk = k; ready = true } }
        guard let k, samples.count > 8000 else { return "" }
        while whisperBusy { try? await Task.sleep(for: .milliseconds(5)) }   // one transcription at a time
        whisperBusy = true; defer { whisperBusy = false }
        let po = prompted && !short ? promptedOptions() : nil
        var opt = po?.0 ?? (wake ? wakeOptions(primed: wakePrimed) : short ? stopOptions : options)
        if timestamps { opt.withoutTimestamps = false }
        // dictation (2026-11-16): Whisper invents "Thank you." / "Thanks for watching!" on trailing silence.
        // Cut the silent tail first (keep 0.4 s after the last voiced frame) so there is no silence to fill.
        let dictation = !wake && !short
        let samples = dictation ? Self.trimTrailingSilence(samples) : samples
        guard samples.count > 8000 else { return "" }
        var r = (try? await k.transcribe(audioArray: samples, decodeOptions: opt)) ?? []
        if let po, Self.echoesPrompt(r.map(\.text).joined(separator: " "), po.1) {
            NSLog("[Autocorrect] prompt echo, re-transcribing without the glossary prompt")
            var plain = options; if timestamps { plain.withoutTimestamps = false }
            r = (try? await k.transcribe(audioArray: samples, decodeOptions: plain)) ?? []
        }
        let raw = r.map(\.text).joined(separator: " ")
        let cleaned = raw.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|<\|[^|]*\|>"#, with: "", options: .regularExpression)
        var text = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // A known phantom ending is only kept if he really said it: decode just the last 2.5 s on its own;
        // a real "thank you" is heard there, a hallucination over silence/breath is not.
        if dictation, let (kept, phrase) = Self.splitPhantomTail(text) {
            let tailN = min(samples.count, 16000 * 5 / 2)
            var to = options; to.windowClipTime = 0
            let tail = ((try? await k.transcribe(audioArray: Array(samples[(samples.count - tailN)...]), decodeOptions: to)) ?? []).map(\.text).joined(separator: " ")
            if !Self.containsPhrase(tail, phrase) || Self.voicedSeconds(Array(samples[(samples.count - tailN)...])) < 0.3 {
                NSLog("[Voice] dropped phantom ending \"%@\" (tail heard: \"%@\")", phrase, tail)
                text = kept
            }
        }
        return text
    }
    /// Known Whisper silence hallucinations (only ever dropped from the very END of a take, and only when the tail check fails).
    nonisolated static let phantomPhrases = ["thank you", "thanks for watching", "thank you for watching", "thank you so much for watching",
                                             "thanks for watching and see you next time", "please subscribe", "subscribe to my channel",
                                             "see you next time", "bye", "you", "thank you very much", "thanks"]
    nonisolated static func normWords(_ t: String) -> [String] {
        t.lowercased().components(separatedBy: CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: "'")).inverted).filter { !$0.isEmpty }
    }
    /// If `text` ends with a phantom phrase as its own sentence, return (text without it, phrase).
    nonisolated static func splitPhantomTail(_ text: String) -> (String, String)? {
        let t = text.trimmingCharacters(in: .whitespaces)
        // last sentence
        let body = t.trimmingCharacters(in: CharacterSet(charactersIn: " .!?…"))
        var cut = body.startIndex
        if let r = body.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?…"), options: .backwards) { cut = r.upperBound }
        let last = String(body[cut...]).trimmingCharacters(in: .whitespaces)
        let lw = normWords(last).joined(separator: " ")
        guard !lw.isEmpty, let ph = phantomPhrases.first(where: { lw == $0 }) else { return nil }
        let kept = String(body[..<cut]).trimmingCharacters(in: .whitespaces)
        return (kept.isEmpty ? "" : (kept.last.map { ".!?…".contains($0) } == true ? kept : kept + "."), ph)
    }
    nonisolated static func containsPhrase(_ heard: String, _ phrase: String) -> Bool {
        let h = " " + normWords(heard).joined(separator: " ") + " "
        let core = phrase.hasPrefix("thank") ? "thank" : phrase
        return h.contains(" " + core) || h.contains(" " + phrase + " ")
    }
    /// End of the take at the last voiced 100 ms frame + 0.4 s (voiced = above max(0.012, 3x the quietest 10%)).
    nonisolated static func trimTrailingSilence(_ p: [Float]) -> [Float] {
        var lv: [Float] = []; var i = 0
        while i + 1600 <= p.count { lv.append(rms(Array(p[i..<(i + 1600)]))); i += 1600 }
        guard lv.count > 5 else { return p }
        let floor = lv.sorted()[lv.count / 10]
        let thr = max(0.012, floor * 3)
        guard let last = lv.lastIndex(where: { $0 > thr }) else { return p }
        let end = min(p.count, (last + 1) * 1600 + 6400)
        return end < p.count - 3200 ? Array(p[0..<end]) : p
    }
    /// Transcribes everything recorded so far; waits for the model if it's still warming up.
    private func transcribe(waitForModel: Bool = false) async -> String { await whisper(audio.samples, waitForModel: waitForModel) }

    private static func keywordStripped(_ t: String) -> String? {
        var words = t.split(separator: " ").map(String.init)
        guard let last = words.last?.lowercased().trimmingCharacters(in: .punctuationCharacters),
              last == "send" || last == "over" else { return nil }
        words.removeLast()
        return words.joined(separator: " ").trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }

    /// Speech threshold = max(absolute floor, 3x the measured noise floor), so steady background audio
    /// (e.g. Mac speaker playback after echo cancellation) doesn't count as speech forever.
    private func speechThreshold(_ levels: [Float]) -> Float {
        // Noise floor = the quietest moments of the take (10th percentile of the 100 ms levels), not the first 0.5 s:
        // talking right at the tap used to raise the floor above the speech and give a false "No speech detected".
        guard !levels.isEmpty else { return threshold }
        let sorted = levels.sorted()
        let floor = sorted[min(sorted.count - 1, sorted.count / 10)]
        return max(threshold, floor * 3)
    }

    private func run() async {
        let began = Date()
        var speech = false
        resetChunks(); captureProblem = nil
        tailProbe = nil; tailTask = nil; tailLV = -1; endLV = -1; epWA = nil
        // Same absolute-index quiet tracking as runWake, so the WordAware tail probe can run on a tap take.
        var cur = max(0, audio.absNow - audio.sampleCount)
        var lastVoiced = cur
        while !Task.isCancelled && recording {
            try? await Task.sleep(for: .milliseconds(50))
            let levels = audio.levels
            let thr = speechThreshold(levels)
            if levels.dropFirst(3).contains(where: { $0 > thr }) { speech = true }
            let now = audio.absNow
            while cur + 1600 <= now {
                if Self.rms(audio.slice(cur, cur + 1600)) > thr { lastVoiced = cur + 1600 }
                cur += 1600
            }
            let quiet = Double(now - lastVoiced) / 16000
            // 20261117-halfvoice: tap used a hard 1.5 s pause and sent mid-sentence (trailing comma / unfinished
            // clause). Use the same WordAware waits as wake. Kill switch: wordAwareEndpoint = NO keeps the old 1.5 s.
            var endWait = 1.5, probeReady = false
            if wordAwareOn {
                if speech && quiet >= WordAware.probeQuiet { tailStep(lastVoiced) }
                if let p = tailProbe, p.lv == lastVoiced {
                    endWait = p.cls.wait; probeReady = true
                } else {
                    // Probe not back yet: if the live preview already looks unfinished, wait the full 3 s
                    // (do not fall back to 1.5 s — that is what cut the 17:49 Claude take).
                    let live = WordAware.classify(transcript, isKnown: { self.wordKnown($0) })
                    endWait = live.cls == .extend ? WordAware.extendWait : WordAware.neutralWait
                }
            }
            let elapsed = Date().timeIntervalSince(began)
            switch silenceAction(speech: speech, quiet: quiet, elapsed: elapsed, endWait: endWait, cap: maxSeconds) {
            case .keep:
                break
            case .send:
                epQuiet = quiet; endLV = lastVoiced
                if elapsed > maxSeconds {
                    takeEnded("tap: 15-minute safety cap", began)
                } else if wordAwareOn {
                    let p = probeReady ? tailProbe : nil
                    let live = WordAware.classify(transcript, isKnown: { self.wordKnown($0) })
                    epWA = (p?.cls.rawValue ?? live.cls.rawValue, p?.reason ?? "live preview: \(live.reason)", endWait, probeReady, String((p?.text ?? transcript).suffix(80)), p?.ms)
                    WakeLog.line(String(format: "ENDPOINT %@ class=%@ reason=%@ endWait=%.1f s quiet=%.2f s probeReady=%@", WordAware.version, epWA!.0, epWA!.1, endWait, quiet, probeReady ? "y" : "n"))
                    takeEnded(String(format: "tap: %.1f s pause after speech (%@ %@, wait %.1f s)", quiet, WordAware.version, epWA!.0, endWait), began)
                } else {
                    takeEnded("tap: 1.5 s pause after speech", began)
                }
                await finish(); return
            case .cancelEmpty:
                takeEnded("tap: no speech in 8 s", began); cancel(); status = "No speech detected — not sent"; return
            }
            healthStep()
            chunkStep()          // long takes: transcribe finished <= 28 s chunks while you talk
            if !(wordAwareOn && speech && quiet >= WordAware.probeQuiet) { livePartial() }     // once the quiet has started the tail probe owns Whisper
        }
    }

    private var keepEngine: Bool { (wakeOn && foreground) || bench || (!wakeOn && holdListening) }

    /// voicesend: a take that ends right as the app is backgrounded/locked still gets its transcribe + send (iOS grants ~30 s).
    private var finishing = false
    private var commitNow = false
    private var cancelledTake = false
    /// Bumped when a take is armed or cancelled, so a late transcription from a cancelled take cannot send.
    private var takeEpoch = 0
    /// QA only: when true, deliverVoice records into qaDeliveries and never publishes.
    var qaCaptureDeliveries = false
    private(set) var qaDeliveries: [(text: String, agent: Agent, all: [Agent]?)] = []
    private func finish() async { await BackgroundGrace.run("voice-finish") { await self.finishInner() } }

    nonisolated static func tailIsSpeech(_ samples: [Float], from: Int) -> Bool {
        guard samples.count - from >= 6400 else { return false }
        return voicedSeconds(Array(samples[from...])) >= 0.25
    }

    /// Still armed: transcribe what we have, then fold in any speech that arrived during that pass. Repeats until
    /// he stops talking, we hit 40 passes, or the user taps send/cancel. `already` resumes after a later densify pass
    /// so we only transcribe the new tail. Never drops audio captured while red.
    private func transcribeIncludingTail(startingText: String = "", already: Int = 0) async -> (text: String, samples: [Float]) {
        var text = startingText
        var snapN = already
        var passes = 0
        while recording && !cancelledTake && passes < 40 {
            passes += 1
            let samples = audio.samples
            let n = samples.count
            if n > snapN {
                if snapN == 0 {
                    text = await finalText(samples)
                    WakeLog.line(String(format: "FINAL pass %d: %.1f s audio, %d chars", passes, Double(n) / 16000, text.count))
                } else {
                    let tail = Array(samples[snapN...])
                    let voiced = Self.voicedSeconds(tail)
                    WakeLog.line(String(format: "TAIL keep %.1f s (voiced %.1f s) after pass %d, now %.1f s audio", Double(tail.count) / 16000, voiced, passes - 1, Double(n) / 16000))
                    if voiced >= 0.25 || tail.count >= 16000 {
                        let more = tail.count > 16000 * 29 ? await finalText(tail) : await chunkText(tail, waitForModel: true)
                        text = Self.joinChunks([text, more])
                    }
                }
                snapN = n
            }
            if commitNow || cancelledTake { break }
            // Audio that arrived during the pass is folded on the next loop — don't wait to notice it.
            if Self.tailIsSpeech(audio.samples, from: snapN) { continue }
            // Brief wait: if he starts talking again right after the pass, keep going instead of sending.
            let deadline = Date().addingTimeInterval(0.5)
            var moreSpeech = false
            while Date() < deadline && recording && !commitNow && !cancelledTake {
                try? await Task.sleep(for: .milliseconds(50))
                if Self.tailIsSpeech(audio.samples, from: snapN) { moreSpeech = true; break }
            }
            if !moreSpeech { break }
        }
        return (text, audio.samples)
    }

    /// If a long take came back with too few words for the voiced audio, re-transcribe in 12 s chunks and keep the fuller text.
    private func densifyIfSparse(_ text: String, _ samples: [Float]) async -> String {
        let voiced = Self.voicedSeconds(samples)
        func wc(_ t: String) -> Int { t.split(whereSeparator: \.isWhitespace).count }
        let words = wc(text)
        // Always re-chunk long takes: a 28 s window can look dense overall while dropping the opening
        // (tap70: 253 words / 69 s voiced, but "Marker 1-4" came back as "Markar 1" and the later names were gone).
        guard voiced >= 8, (Double(words) < voiced * 1.0 || voiced >= 16) else { return text }
        WakeLog.line(String(format: "SPARSE %d words for %.1f s voiced — re-transcribing in 12 s chunks", words, voiced))
        var parts: [String] = [], s0 = 0
        let win = 16000 * 12
        while s0 < samples.count {
            let hi = min(samples.count, s0 + 16000 * 16)
            let cut = (s0 + win < samples.count) ? Self.quietCut(Array(samples[s0..<hi]), lo: min(win - 16000, hi - s0 - 1), hi: hi - s0) : (hi - s0)
            let end = s0 + max(cut, 16000)
            let e = min(samples.count, end)
            parts.append(await chunkText(Array(samples[s0..<e]), waitForModel: true))
            if e >= samples.count { break }
            s0 = e - 16000
        }
        let alt = Self.joinChunks(parts)
        WakeLog.line(String(format: "SPARSE retry %d words -> %d words, kept %@", words, wc(alt), wc(alt) > words ? "retry" : "original"))
        return wc(alt) > words ? alt : text
    }

    private func finishInner() async {
        guard recording else { return }
        if wakeTake { await finishWake(); return }
        if finishing { return }
        if cancelledTake { return }
        finishing = true; commitNow = false
        let epoch = takeEpoch
        defer {
            finishing = false
            if epoch == takeEpoch { composerDraft = nil }
        }
        var takeAll = fanout          // allagents: this take's recipients, fixed now (a new tap can't change them mid-transcribe)
        let tEnd = Date()
        let epPartial = transcript
        let epQuietNow = epQuiet, epReason = lastTakeEnd?.reason ?? ""
        let wa = epWA
        epWA = nil
        // 20261117-redmic: stay armed and recording (red) until any speech that arrived during transcribe is folded in.
        // disarm used to wipe the take immediately, while the UI stayed red for finalizing + wake standby, and that speech was lost.
        finalizing = true
        partialTask?.cancel(); lastPartialCount = 0
        var (text, samples) = await transcribeIncludingTail()
        let levels = audio.levels
        if cancelledTake || epoch != takeEpoch {
            finalizing = false
            return
        }
        // Fold any tail that arrived during the first pass, then snapshot and disarm so a later
        // densify (which can take minutes) cannot pick up a new take's samples or keep the mic red.
        if recording && !cancelledTake && audio.sampleCount > samples.count {
            (text, samples) = await transcribeIncludingTail(startingText: text, already: samples.count)
        }
        lastFinishSamples = samples.count
        recording = false; captureProblem = nil
        audio.disarm(keepRunning: keepEngine)
        // Capture is done. Red is off. Transcribe-quality retry must not re-arm or keep recording.
        text = await densifyIfSparse(text, samples)
        defer { finalizing = false }
        refreshStandby()
        let takeId = (bench || dryRun) ? nil : TakeJournal.open(agent: agent ?? .claude, project: context?.project ?? defaultProjectId, samples: samples, all: takeAll)
        if let id = takeId { inflightTakes.insert(id) }
        func closeTake(_ why: String) { if let id = takeId { TakeJournal.close(id, why); inflightTakes.remove(id) } }
        let thr = speechThreshold(levels)
        let speechBuffers = levels.dropFirst(3).filter { $0 > thr }.count
        guard speechBuffers >= 5 else { resetChunks(); transcript = ""; status = "No speech detected — not sent"; NSLog("[Voice] dropped: %d speech buffers", speechBuffers); closeTake("no speech"); return }
        lastFinalLatency = Date().timeIntervalSince(tEnd)
        if takeId != nil { WakeLog.line(String(format: "TAKE text after %.0f ms: \"%@\"", lastFinalLatency! * 1000, String(text.prefix(140)))) }
        NSLog("%@", String(format: "[Voice] tap take %.1f s: final text %.0f ms after the take ended (%d chars, %.1f s voiced)", Double(samples.count) / 16000, lastFinalLatency! * 1000, text.count, Self.voicedSeconds(samples)))
        if text.isEmpty { text = transcript }
        text = Self.keywordStripped(text) ?? text
        if groupMode, let (a, rest) = Self.heyPrefix(text) { agent = a; text = rest; takeAll = nil }
        transcript = text
        guard let a = agent else { status = "Nothing to send"; closeTake("no agent"); return }
        if let id = takeId {
            var ep = TooEarly.Endpoint(); ep.quietS = epQuietNow; ep.lastPartial = String(epPartial.prefix(500)); ep.takeAudioS = Double(samples.count) / 16000
            ep.endReason = epReason
            if let w = wa {
                ep.rule = WordAware.version; ep.version = "wordaware-v1 tap + redmic tail fold-in"; ep.endpointWaitS = w.wait
                ep.tailClass = w.cls; ep.tailReason = w.reason; ep.endWaitS = w.wait; ep.tailText = w.text; ep.tailProbeMs = w.ms; ep.probeReady = w.ready
            }
            curTake = (id, "take_" + id + ".wav", ep, tEnd)
        }
        if cancelledTake || epoch != takeEpoch {
            transcript = ""; status = "Cancelled"; closeTake("cancelled")
            return
        }
        await deliverVoice(text, to: a, all: takeAll, fromTakeEpoch: epoch)
        curTake = nil
        closeTake("delivered or held (see SEND lines)")
    }

    // ---- "hold" (VoiceHold.swift) ----
    /// Hold / send-now is decided on the RAW transcript (before autocorrect). A hold keeps the text in the agent's
    /// buffer and keeps the mic listening; anything else sends buffer + text as ONE message, autocorrected once.
    /// QA / tests: the same end-of-speech auto-send path (pending composer attachments included).
    func deliverLikeDictation(_ text: String, to a: Agent, all: [Agent]? = nil) async { await deliverVoice(text, to: a, all: all) }

    /// all: the take's "All agents" list (nil = `a` alone). A hold keeps its own list until it is sent.
    /// fromTakeEpoch: when set (finish of a take), a later cancel of that take drops the result and publishes nothing.
    private func deliverVoice(_ raw: String, to a: Agent, all takeAll: [Agent]? = nil, fromTakeEpoch: Int? = nil) async {
        if let e = fromTakeEpoch, e != takeEpoch {
            status = "Cancelled"; transcript = ""
            WakeLog.line("SEND exit: take cancelled, late transcription dropped, nothing published")
            return
        }
        if qaCaptureDeliveries {
            qaDeliveries.append((raw, a, takeAll))
            transcript = ""; status = "QA captured (not published)"
            WakeLog.line("SEND exit: QA capture, not published -> \(a.name), \(raw.count) chars")
            return
        }
        if bench { benchDelivered = raw; return }     // bench: never sent
        WakeLog.line("SEND deliver -> \(a.name), \(raw.count) chars, thread \((context?.project ?? Store.shared.viewing?.project ?? defaultProjectId)), hold buffer \(holds[a]?.text.count ?? 0) chars")
        // Addressed to Grok Bot (not the Grok agent): ignored entirely, nothing sent, no bubble, hold untouched.
        if WakeWords.isGrokBot(raw) { status = "For Grok Bot: not sent"; transcript = ""; NSLog("[Voice] utterance addressed to Grok Bot ignored"); WakeLog.line("SEND exit: addressed to Grok Bot, ignored"); return }
        let r = VoiceHold.step(buffer: holds[a]?.text, raw: raw)
        let all = takeAll ?? holds[a]?.all            // allagents: captured before the hold buffer is cleared
        if let buf = r.buffer {
            WakeLog.line("SEND exit: HELD for \(a.name) (\(buf.count) chars; said hold / hold on at the end). Not sent until \"send it\" or the Send button")
            var h = holds[a] ?? HoldDraft(agent: a, context: context, text: "", since: Date(), lastSpeech: Date())
            h.text = buf; h.lastSpeech = Date(); h.micOff = false; h.all = all
            holds[a] = h
            transcript = ""; status = "Holding for \(a.name)"
            NSLog("[Hold] %@ holding (%d chars), listening without the wake word", a.name, buf.count)
            arbiter.announce(key: a.rawValue, phase: "hold")
            startHoldListen(a)
            return
        }
        let ctx = holds[a]?.context ?? context
        let wasHolding = holds[a] != nil
        if wasHolding { holds[a] = nil; if holdAgent == a { stopHoldListen() }; arbiter.announce(key: a.rawValue, phase: "holdend"); refreshStandby() }
        context = ctx
        guard let raw = r.send else { status = "Nothing to send"; transcript = ""; WakeLog.line("SEND exit: nothing to send after hold step"); return }
        let dictated = autocorrect(raw)
        transcript = dictated
        guard !dictated.isEmpty else { status = "Nothing to send"; WakeLog.line("SEND exit: empty after autocorrect"); return }
        let savedDraft = composerDraft
        let text = savedDraft?.adding(dictated) ?? dictated
        // 15 s was too short: a long take can take half a minute to transcribe on the other device
        // (the 18:07 Grok double-send: iPhone posted at 18:07:56, Mac transcribed for 31 s and posted at 18:08:24).
        if let id = curTake?.id, deliveredTakeIds.contains(id) {
            status = "Already sent"; transcript = ""
            WakeLog.line("SEND exit: take \(id) already delivered, ignoring a later transcription callback"); return
        }
        let pid0 = ctx?.project ?? Store.shared.viewing?.project ?? defaultProjectId
        let inThread = Store.shared.project(pid0).agentList
        let fan = (all ?? []).filter { inThread.contains($0) }
        let recipients: [Agent] = fan.count > 1 ? fan : inThread.filter { $0 == a }
        guard !recipients.isEmpty else { status = "Agent is outside this chat"; return }
        let toAll = recipients.count > 1
        let attachmentChat = ctx ?? Store.shared.viewing
        let hasAttachments = attachmentChat.map { !PendingAttach.shared.attachments(for: $0).isEmpty } ?? false
        if !hasAttachments, recipients.allSatisfy({ Store.shared.recentlySent(text, to: $0, within: 180) }) {
            status = "Already sent from your other device"; transcript = ""
            NSLog("[Voice] not sent: a near-identical message to %@ went out < 180 s ago", a.name)
            WakeLog.line("SEND exit: near-identical message to \(a.name) went out < 180 s ago, not sent"); return
        }
        status = "Sending…"
        let pid = pid0
        let names = toAll ? "all agents (" + recipients.map(\.name).joined(separator: ", ") + ")" : a.name
        WakeLog.line("SEND start -> \(names), \(text.count) chars, thread \(pid)")
        let tk = curTake
        if let t = tk { TooEarlyStore.shared.registerSend(takeId: t.id, text: text, agent: a.rawValue, project: pid, wav: t.wav, ep: t.ep) }     // tooearly: local record only, never affects the send
        let images = PendingAttach.shared.take(for: attachmentChat)
        composerDraft = nil
        savedDraft?.consume()
        var ok = true
        for to in recipients {      // "All agents": one copy per agent, each with the header and its own delivery status
            let one = await Store.shared.send(text, to: to, project: pid, images: images, toAll: toAll)
            if toAll { WakeLog.line("SEND result -> \(to.name): \(one ? "posted" : "NOT posted (outbox retries)")") }
            ok = ok && one
        }
        if ok, let id = curTake?.id {
            if !deliveredTakeIds.contains(id) { deliveredTakeIds.append(id) }
            if deliveredTakeIds.count > 40 { deliveredTakeIds.removeFirst(deliveredTakeIds.count - 20) }
        }
        if ok, let t = tk { TooEarlyStore.shared.noteSendDone(takeId: t.id, takeEndToPostS: Date().timeIntervalSince(t.tEnd)) }
        transcript = ""
        status = ok ? "Sent to \(toAll ? "all agents" : a.name)" : "Not delivered yet, kept in the outbox, retrying"
        WakeLog.line("SEND result -> \(names): \(ok ? "posted" : "NOT posted (outbox keeps it and retries; if no bubble appeared the thread/agent was refused)")")
        if wasHolding { NSLog("[Hold] %@ sent the held buffer as one message (%d chars)", a.name, text.count) }
    }
    /// Cancel button on the holding banner: drop the draft, stop the hold mic.
    func cancelHold(_ a: Agent) {
        holds[a] = nil
        if holdAgent == a { stopHoldListen() }
        if recording && holdTake && agent == a { cancel() }
        arbiter.announce(key: a.rawValue, phase: "holdend")
        status = "Hold cancelled"; refreshStandby()
    }
    /// Send button on the holding banner: send the buffer now (same as saying "send it").
    func sendHold(_ a: Agent) {
        if recording && holdTake && agent == a { takeEnded("hold: send button"); loop?.cancel(); loop = nil; audio.disarm(keepRunning: keepEngine); recording = false; wakeTake = false; holdTake = false; resetChunks(); captureProblem = nil }
        Task { await deliverVoice("send it", to: a, all: holds[a]?.all) }
    }
    /// Resume listening for a hold whose mic went off after 10 min of quiet.
    func resumeHold(_ a: Agent) { guard holds[a] != nil else { return }; holds[a]?.lastSpeech = Date(); holds[a]?.micOff = false; startHoldListen(a) }
    private func startHoldListen(_ a: Agent) {
        holdAgent = a; holdListening = true
        if !audio.running {
            guard AVAudioApplication.shared.recordPermission == .granted else { holdListening = false; holds[a]?.micOff = true; return }
            audio.ringSeconds = 12
            Task { @MainActor in
                do { try await self.audio.standby() } catch { self.holdListening = false; self.holds[a]?.micOff = true; self.status = "Holding (mic unavailable)"; return }
                guard self.holdListening, self.holdAgent == a else { return }
                self.holdLoop?.cancel()
                self.holdLoop = Task { await self.holdRun(a) }
            }
            return
        }
        holdLoop?.cancel()
        holdLoop = Task { await self.holdRun(a) }
    }
    /// Project deleted: drop its hold drafts, stop a take started from it, forget its corrector.
    func dropProject(_ id: String) -> [String] {
        var out: [String] = []
        for (a, h) in holds where h.context?.project == id {
            holds[a] = nil; if holdAgent == a { stopHoldListen() }; out.append("hold draft (\(a.name))")
        }
        if context?.project == id { if recording { cancel(); out.append("voice take") }; context = nil }
        PendingAttach.shared.dropProject(id)
        if correctors.removeValue(forKey: id) != nil { out.append("autocorrect corrector") }
        return out
    }
    private func stopHoldListen() { holdLoop?.cancel(); holdLoop = nil; holdListening = false; holdAgent = nil }
    /// Waits for the next utterance while holding; its onset starts a take (same end-point as a wake take).
    private func holdRun(_ a: Agent) async {
        var cur = audio.absNow, voiced = 0
        while !Task.isCancelled && holdListening {
            try? await Task.sleep(for: .milliseconds(50))
            guard let h = holds[a] else { stopHoldListen(); return }
            if Date().timeIntervalSince(h.lastSpeech) > VoiceHold.idleStop {
                holds[a]?.micOff = true; stopHoldListen()
                status = "Holding for \(a.name) · mic off after 10 min quiet"
                NSLog("[Hold] %@ mic off after 10 min quiet (draft kept, not sent)", a.name)
                refreshStandby(); return
            }
            if recording || speaking || whisperBusy && finalizing { cur = audio.absNow; voiced = 0; continue }
            let now = audio.absNow
            if cur < audio.ringStart { cur = audio.ringStart }
            while cur + 1600 <= now {
                let r = Self.rms(audio.slice(cur, cur + 1600))
                if r > max(0.012, noise * 3) { voiced += 1 } else { voiced = 0; noise = noise * 0.95 + r * 0.05 }
                cur += 1600
                if voiced >= 2 { holdLoop = nil; beginHoldTake(a, from: max(audio.ringStart, cur - 3200 - 4800)); return }
            }
        }
    }
    private func beginHoldTake(_ a: Agent, from: Int) {
        armSilentWake(reason: "hold \(a.name)")
        composerDraft = nil
        agent = a; groupMode = true; wakeTake = true; holdTake = true
        context = holds[a]?.context ?? context
        transcript = ""
        takeFrom = from; takeDetectAbs = from; takeNeedsSpeech = true
        takeClaim = nil                       // the other device stood down at the first "hold" (it lost the claim)
        audio.arm(from: from)
        recording = true; wakeListening = false; takeBegan = Date()
        status = "Holding · listening…"
        loop = Task { await self.runWake() }
    }

    func cancel() {
        takeEpoch += 1
        composerDraft = nil
        cancelledTake = true
        if recording { takeEnded("cancelled") }
        loop?.cancel(); loop = nil
        resetChunks(); captureProblem = nil
        audio.disarm(keepRunning: keepEngine && foreground)
        recording = false; wakeTake = false; holdTake = false; finishing = false; finalizing = false
        transcript = ""
        status = "Cancelled"
        clearSilentWake(tailMs: 400, reason: "cancel")
        refreshStandby()
    }

    // ---- wake word ("Hey Claude / Codex / Grok") ----
    private var wakeLoop: Task<Void, Never>?
    private var whisperBusy = false
    /// Lowest speech-energy gate for the wake listener (was 0.012: soft or distant speech peaking at ~0.01 never started an utterance).
    private static let wakeFloor: Float = 0.007
    private var wakeThr: Float = 0.007
    private var noise: Float = 0.003
    private var takeFrom = 0
    private var takeDetectAbs = 0
    private var takeNeedsSpeech = false
    private var takeClaim: WakeClaim?
    private var deliveredTakeIds: [String] = []
    struct BenchTake { var from = 0, detectAbs = 0, endAbs = 0, samples = 0; var detectText = "", text = ""; var agent: Agent?
        var checkMs = 0.0; var endWall = Date(), textWall = Date(), decideWall = Date(); var won = true; var done = false }
    private var benchTake: BenchTake?

    func startWake() {
        if !recording { wakeListening = true }
        guard wakeLoop == nil else { return }
        if wk == nil { warmUp() }
        NSLog("[Wake] listening: engine continuous, %.0f s rolling buffer, engine starts so far %d", audio.ringSeconds, audio.engineStarts)
        wakeLoop = Task { await self.wakeRun() }
    }
    func stopWake() {
        if wakeLoop != nil { NSLog("[Wake] stopped") }
        wakeLoop?.cancel(); wakeLoop = nil; wakeListening = false
    }

    nonisolated static func rms(_ f: [Float]) -> Float { f.isEmpty ? 0 : (f.reduce(Float(0)) { $0 + $1 * $1 } / Float(f.count)).squareRoot() }

    /// Watches the rolling buffer in 100 ms frames. An utterance (energy onset) is checked with Whisper once it has
    /// ~0.7 s of speech (again at ~1.6 s, or once when it ends if shorter). Nothing is stored or sent unless it starts with "Hey <agent>".
    /// One-line engine/app state for the wake log.
    func wakeState() -> String {
        String(format: "eng=%@ feedAge=%.2f vp=%@ starts=%d fg=%@ wakeOn=%@ speaking=%@ rec=%@ hold=%@ wBusy=%@ model=%@ ring=%.1fs thr=%.4f noise=%.4f", audio.engineRunning ? "run" : "STOP", audio.feedAge,
               audio.voiceProcessingOn ? "on" : "off", audio.engineStarts, foreground ? "y" : "N", wakeOn ? "y" : "N", speaking ? "Y" : "n", recording ? "Y" : "n", holdListening ? "Y" : "n",
               whisperBusy ? "Y" : "n", wk != nil ? "ready" : "NOT-LOADED", Double(audio.absNow - audio.ringStart) / 16000, wakeThr, noise)
    }
    private var uttName = "x"                  // wav name of the utterance being checked
    private var uttWall = Date()
    private func wakeRun() async {
        var cur = audio.absNow
        var onset: Int?
        var lastVoiced = 0, voicedFrames = 0, checks = 0
        var checkedTo = 0                                      // end (abs sample) of the audio the last check covered
        var rejected = false
        var uttPeak: Float = 0, subRun = 0, subPeak: Float = 0, subStart = 0
        var lastEndWall: Date?
        var uttN = 0, blockedLogged = false
        WakeLog.line("RUN wakeRun started | " + wakeState())
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(speaking ? 15 : 40))
            let now = audio.absNow
            let listening = !recording && (wakeOn || bench)
            if wakeListening != listening { wakeListening = listening }
            if speaking && !recording { stopStep(now); cur = now; onset = nil; continue }
            sOnset = nil; sActive = false
            if recording || holdListening || !(wakeOn || bench) { cur = now; onset = nil; continue }
            if cur < audio.ringStart { cur = audio.ringStart }
            while cur + 1600 <= now {
                let r = Self.rms(audio.slice(cur, cur + 1600))
                wakeThr = max(Self.wakeFloor, noise * 3)
                if onset != nil { uttPeak = max(uttPeak, r) }
                if r > wakeThr {
                    if onset == nil {
                        onset = max(audio.ringStart, cur - 4800); voicedFrames = 0; checks = 0; checkedTo = 0; rejected = false
                        uttN += 1; uttPeak = r; uttWall = Date(); uttName = "u_" + WakeLog.fileStamp(uttWall) + "_" + String(uttN)
                        WakeLog.line(String(format: "ONSET #%d rms=%.4f thr=%.4f margin=%.2fs sinceLastUtt=%@ | %@", uttN, r, wakeThr, Double(cur - onset!) / 16000,
                                            lastEndWall.map { String(format: "%.1fs", Date().timeIntervalSince($0)) } ?? "first", wakeState()))
                        if subRun >= 3 { subRun = 0; subPeak = 0 }
                    }
                    lastVoiced = cur + 1600; voicedFrames += 1
                } else if onset == nil {
                    noise = noise * 0.95 + r * 0.05
                    // Speech-like energy that stayed under the threshold: the "never started" case. Log it and keep the audio.
                    if r > wakeThr * 0.35 { if subRun == 0 { subStart = cur }; subRun += 1; subPeak = max(subPeak, r) }
                    else {
                        if subRun >= 4 {
                            WakeLog.line(String(format: "SUBTHRESH %d frames (%.1fs) peak rms=%.4f thr=%.4f (no onset) | %@", subRun, Double(subRun) / 10, subPeak, wakeThr, wakeState()))
                            WakeLog.saveWav(audio.slice(subStart - 4800, cur + 1600), name: "s_" + WakeLog.fileStamp(), prefix: "s_", keep: 10)
                        }
                        subRun = 0; subPeak = 0
                    }
                }
                cur += 1600
            }
            if onset != nil, whisperBusy || wk == nil, !blockedLogged { blockedLogged = true; WakeLog.line("BLOCKED utterance waiting for Whisper | " + wakeState()) }
        if onset == nil { blockedLogged = false }
        guard let on = onset, !whisperBusy, wk != nil else { continue }
            if now - lastVoiced > 9600 {                       // 0.6 s quiet: the utterance is over
                // Final check unless a check already covered the whole utterance (was `checks == 0`: a short "Hey Codex" that got
                // only a truncated 0.7 s check at its end was never re-checked as a whole).
                var hit = false
                if !rejected && checkedTo < lastVoiced && voicedFrames >= 3 { hit = await check(on, lastVoiced + 3200) }
                WakeLog.line(String(format: "END #%d voiced=%.1fs frames=%d peak=%.4f checks=%d final=%@ rejected=%@ result=%@", uttN, Double(lastVoiced - on) / 16000, voicedFrames, uttPeak, checks,
                                    (!rejected && voicedFrames >= 3) ? "yes" : "no", rejected ? "y" : "n", hit ? "WAKE" : "no-wake"))
                lastEndWall = Date()
                onset = nil; continue
            }
            if rejected { continue }
            let due = checks == 0 ? 16000 : 30400              // onset margin 0.3 s + ~0.7 s / ~1.6 s of speech
            if lastVoiced - on >= due {
                checks += 1; checkedTo = now
                if await check(on, now, final: false) { lastEndWall = Date(); onset = nil } else if wakeDeferred { checkedTo = 0 } else if checks >= 2 { rejected = true }   // deferred: the quiet-end check must still run
            }
        }
    }

    /// Engine on for read-aloud (echo-cancelled playback + the stop detector), even if the wake word is off.
    func ensureEngine() {
        guard !audio.running || wakeLoop == nil else { return }
        if !audio.running {
            guard AVAudioApplication.shared.recordPermission == .granted else { return }
            audio.ringSeconds = 12
            Task { @MainActor in
                do { try await self.audio.standby() } catch { NSLog("[Stop] engine unavailable: %@", "\(error)"); return }
                self.startWake()
            }
            return
        }
        startWake()
    }

    // ---- voice "stop" while reading aloud ----
    // Runs only while the app is reading. 50 ms frames on the echo-cancelled mic. A lone short utterance (<= 1.2 s of
    // speech, then 200 ms quiet) is transcribed on device (Whisper, started speculatively after 100 ms of quiet) and must
    // be exactly "stop" / "stop it" / "stop stop" / "okay stop". If the reading itself says "stop" within ±1.5 s AND
    // the mic envelope follows the output envelope (echo), it is rejected. Nothing is ever sent.
    private var sActive = false
    private var sCur = 0, sFirst = 0, sLast = 0, sVoiced = 0
    private var sOnset: Int?
    private var sRejected = false
    private var sNoise: Float = 0.004
    private var sCheck: (onset: Int, last: Int, task: Task<String, Never>)?
    var stopLog: ((String) -> Void)?
    var lastStopLatencyMs: Double?
    static let stopPhrases: Set<String> = ["stop", "stop it", "stop stop", "okay stop", "ok stop"]
    static func normStop(_ t: String) -> String {
        t.lowercased().replacingOccurrences(of: "[^a-z ]", with: " ", options: .regularExpression).split(separator: " ").joined(separator: " ")
    }
    private func wall(_ abs: Int) -> Date { Date().addingTimeInterval(-Double(audio.absNow - abs) / 16000) }

    private func stopStep(_ now: Int) {
        if !sActive { sActive = true; sCur = now; sOnset = nil; sCheck = nil }
        if sCur < audio.ringStart { sCur = audio.ringStart }
        while sCur + 800 <= now {
            let r = Self.rms(audio.slice(sCur, sCur + 800))
            let thr = max(0.02, sNoise * 3)
            if r > thr {
                if sOnset == nil { sOnset = sCur; sFirst = sCur; sVoiced = 0; sRejected = false; sCheck = nil }
                sLast = sCur + 800; sVoiced += 1
            } else if sOnset == nil { sNoise = sNoise * 0.95 + r * 0.05 }
            sCur += 800
        }
        guard let on = sOnset else { return }
        if sLast - sFirst > 19200 { sRejected = true }                 // > 1.2 s of speech: not a lone "stop"
        let quiet = now - sLast
        if sRejected { if quiet >= 3200 { sOnset = nil; sCheck = nil }; return }
        if let c = sCheck, c.last != sLast { c.task.cancel(); sCheck = nil }   // speech resumed: the guess is stale
        if quiet >= 1600 && sCheck == nil && sVoiced >= 2 {             // 100 ms quiet: transcribe speculatively
            let seg = [Float](repeating: 0, count: 4000) + audio.slice(on - 1600, sLast + 1600)
            let t0 = Date()
            sCheck = (on, sLast, Task { let r = await self.whisper(seg + [Float](repeating: 0, count: max(4000, 24000 - seg.count)), short: true); if self.bench { self.report(String(format: "[Stop] whisper %.0f ms", Date().timeIntervalSince(t0) * 1000)) }; return r })
        }
        if quiet >= 3200, let c = sCheck {                              // 200 ms quiet: the utterance is over
            sOnset = nil; sCheck = nil
            let end = wall(c.last)
            Task { await self.decideStop(c.task, onset: c.onset, last: c.last, end: end) }
        }
    }

    private func decideStop(_ t: Task<String, Never>, onset: Int, last: Int, end: Date) async {
        let text = await t.value
        let norm = Self.normStop(text)
        if bench { report("[Stop] bench transcript: \"\(text)\" (\(String(format: "%.2f", Double(last - onset) / 16000)) s)") }
        guard Self.stopPhrases.contains(norm) else {
            if !norm.isEmpty { report(String(format: "[Stop] ignored a %.1f s utterance (not a lone stop)", Double(last - onset) / 16000)) }
            return
        }
        guard Speaker.shared.isPlaying else { return }
        let a = wall(onset), b = end
        if Speaker.shared.textSaysStop(near: a.addingTimeInterval(b.timeIntervalSince(a) / 2)) {
            let c = echoCorrelation(onset: onset, last: last)
            if c > 0.5 { report(String(format: "[Stop] rejected: the reading says stop here and the mic follows the speaker (r=%.2f)", c)); return }
            report(String(format: "[Stop] reading says stop nearby but the mic does not follow it (r=%.2f): your voice", c))
        }
        Speaker.shared.stopByVoice()
        let ms = Date().timeIntervalSince(end) * 1000
        lastStopLatencyMs = ms
        report(String(format: "[Stop] heard \"%@\" -> reading stopped %.0f ms after the end of the word", text, ms))
    }
    private func report(_ s: String) { NSLog("%@", s); stopLog?(s) }

    /// Pearson r between the mic envelope (100 ms bins) and the output envelope, best lag 0-300 ms.
    private func echoCorrelation(onset: Int, last: Int) -> Double {
        var mic: [Float] = []
        var i = onset - 3200
        while i + 1600 <= last + 3200 { mic.append(Self.rms(audio.slice(i, i + 1600))); i += 1600 }
        let a = wall(onset - 3200)
        var best = -1.0
        for lag in 0...3 {
            let shift = Double(lag) * 0.1
            let out = Speaker.shared.outputEnvelope(from: a.addingTimeInterval(-shift), to: a.addingTimeInterval(-shift + Double(mic.count) * 0.1))
            best = max(best, Self.pearson(mic, out))
        }
        return best
    }
    nonisolated static func pearson(_ x: [Float], _ y: [Float]) -> Double {
        let n = min(x.count, y.count)
        guard n >= 3 else { return 0 }
        let xs = x.prefix(n).map(Double.init), ys = y.prefix(n).map(Double.init)
        let mx = xs.reduce(0, +) / Double(n), my = ys.reduce(0, +) / Double(n)
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for k in 0..<n { let dx = xs[k] - mx, dy = ys[k] - my; sxy += dx * dy; sxx += dx * dx; syy += dy * dy }
        return sxx > 0 && syy > 0 ? sxy / (sxx * syy).squareRoot() : 0
    }

    /// --stop-bench: read-aloud through the real engine (muted) while test audio is injected into the mic path
    /// (the real mic is ignored). Nothing is published or sent.
    func stopBench(_ dir: String) async -> String {
        bench = true
        arbiter.publish = { _ in }
        audio.injectOnly = true
        Speaker.shared.benchForce = true
        Speaker.shared.benchVolume = 0
        warmUp()
        let w0 = Date()
        while wk == nil && Date().timeIntervalSince(w0) < 90 { try? await Task.sleep(for: .milliseconds(100)) }
        audio.ringSeconds = 12
        do { try await audio.standby() } catch { return "engine error \(error)" }
        startWake()
        var notes: [String] = []
        stopLog = { notes.append($0) }
        var ended: [String: Bool] = [:]
        Speaker.shared.onEnd = { id, voice in ended[id] = voice }
        func load(_ n: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: dir + "/" + n)) }
        struct Case { let name, reply, replyText, inject: String; let at: Double; let expectStop: Bool }
        let cases = [
            Case(name: "1 you say \"stop\" during a reply", reply: "reply.wav", replyText: "The series finished and the ledger is updated. Nothing else is running right now and the next step is waiting for you.", inject: "stop.wav", at: 1.5, expectStop: true),
            Case(name: "2 the reply's own audio says \"Stop.\" (echo leaking into the mic)", reply: "echo.wav", replyText: "The run finished. Stop. Everything else is fine and the drive is healthy.", inject: "echo16.wav", at: 0.05, expectStop: false),
            Case(name: "3 you say \"stop the run now and stop the drive\"", reply: "reply.wav", replyText: "The series finished and the ledger is updated. Nothing else is running right now and the next step is waiting for you.", inject: "long.wav", at: 1.5, expectStop: false),
        ]
        var out: [String] = []
        let clock = ContinuousClock()
        for (k, c) in cases.enumerated() {
            guard let r = load(c.reply), let inj = Self.load16k(dir + "/" + c.inject) else { out.append("\(c.name): missing files"); continue }
            notes = []; lastStopLatencyMs = nil
            let msg = "bench\(k)"
            Speaker.shared.playLocal(r, text: c.replyText, msg: msg)
            let t0 = clock.now
            var fed = 0
            let lead = Int(c.at * 16000)
            let all = [Float](repeating: 0, count: lead) + inj + [Float](repeating: 0, count: 16000 * 2)
            while fed < all.count && Speaker.shared.isPlaying {
                let n = min(800, all.count - fed)
                audio.feed(Array(all[fed..<(fed + n)])); fed += n
                try? await clock.sleep(until: t0 + .milliseconds(fed / 16))
            }
            while Speaker.shared.isPlaying && clock.now - t0 < .seconds(15) {
                audio.feed([Float](repeating: 0, count: 800)); try? await Task.sleep(for: .milliseconds(50))
            }
            let stopped = ended[msg + "|1"] == nil && ended[msg] == true
            let ok = stopped == c.expectStop
            out.append("\(c.name): \(stopped ? "STOPPED" : "played through") \(ok ? "(correct)" : "(WRONG)")" + (lastStopLatencyMs.map { String(format: ", %.0f ms after the end of \"stop\"", $0) } ?? "") + (notes.isEmpty ? "" : " | " + notes.joined(separator: " | ")))
            try? await Task.sleep(for: .milliseconds(600))
        }
        stopWake(); audio.stop()
        return out.joined(separator: "\n")
    }

    /// A bare "Hey Grok" heard in a still-running utterance is not accepted yet: "bot" may follow ("Hey Grok Bot" is for Grok Bot, not the agent).
    private var wakeDeferred = false
    private func check(_ from: Int, _ to: Int, final: Bool = true) async -> Bool {
        wakeDeferred = false
        let t0 = Date()
        let s = audio.slice(from, min(to, from + 16000 * 4))
        let lagMs = Double(audio.absNow - to) / 16
        let tStart = Date().timeIntervalSince(uttWall)
        var text = await whisper(s, wake: true)
        var primedText: String?
        WakeLog.saveWav(audio.slice(from, min(to + 8000, from + 16000 * 6)), name: uttName, prefix: "u_", keep: 20)
        if bench { NSLog("[Wake] bench check %.1f s: \"%@\"", Double(s.count) / 16000, text) }   // bench only: text is never logged on the phone
        // Greeting heard, name not recognised: decode once more primed with the wake phrases. A bare name (no greeting) never gets
        // here, so priming can't turn "Claude, ..." into a wake.
        if Self.wakeMatch(text) == nil, WakeWords.startsWithGreeting(text) {
            let t2 = await whisper(s, wake: true, wakePrimed: true)
            primedText = t2
            if bench { NSLog("[Wake] bench primed check: \"%@\"", t2) }
            if Self.wakeMatch(t2) != nil { text = t2 }
        }
        let ms = Date().timeIntervalSince(t0) * 1000
        let verdict = Self.wakeMatch(text).map { "MATCH \($0.0.name) rest=\"\($0.1.prefix(30))\"" } ?? "no-match"
        WakeLog.line(String(format: "CHECK #%@ %@ slice=%.2fs (starts %.2fs before speech-gate) at +%.2fs into utterance, ran %.0f ms, queue-lag %.0f ms: \"%@\"%@ -> %@ | %@", uttName, final ? "final" : "early", Double(s.count) / 16000,
                           0.3, tStart, ms, lagMs, text, primedText.map { " primed=\"\($0)\"" } ?? "", verdict, wakeState()))
        // Refuse while we are (or just were) reading aloud — never wake on our own TTS, even if a Whisper
        // check started before speaking flipped true.
        guard !recording, !speaking, !Speaker.shared.isPlaying, let (a, rest) = Self.wakeMatch(text) else {
            NSLog("%@", String(format: "[Wake] no wake word in a %.1f s utterance (check %.0f ms)", Double(s.count) / 16000, ms))   // its text is not logged
            return false
        }
        if a == .grok, rest.isEmpty, !final {
            wakeDeferred = true
            NSLog("%@", String(format: "[Wake] Hey Grok heard while the utterance is still running: waiting for the next check (could be Grok Bot) (check %.0f ms)", ms))
            return false
        }
        NSLog("%@", String(format: "[Wake] Hey %@ detected (check %.0f ms on %.1f s)", a.name, ms, Double(s.count) / 16000))
        beginWakeTake(a, from: from, detectText: text, rest: rest, checkMs: ms)
        return true
    }

    private func beginWakeTake(_ a: Agent, from: Int, detectText: String, rest: String, checkMs: Double) {
        if speaking || Speaker.shared.isPlaying {
            NSLog("[Wake] drop Hey %@ take: reading aloud (TTS echo gate)", a.name)
            WakeLog.line("DROP Hey \(a.name): reading aloud (TTS echo gate)")
            return
        }
        // Hard gate: from this instant Grok Bot must make no sound (exclusive session + playback flag).
        armSilentWake(reason: "Hey \(a.name)")
        let nowAbs = audio.absNow
        WakeLog.line(String(format: "TAKE begin Hey %@ (detected %.2fs after utterance start, check %.0f ms, bare=%@)%@", a.name, Double(nowAbs - from) / 16000, checkMs, rest.isEmpty ? "y" : "n", dryRun ? " [dry-run]" : ""))
        composerDraft = nil
        agent = a; groupMode = true; wakeTake = true; fanout = nil
        transcript = rest
        context = bench ? .group(defaultProjectId) : (Store.shared.viewing ?? .group(defaultProjectId))
        takeFrom = from; takeDetectAbs = nowAbs; takeNeedsSpeech = rest.isEmpty
        let wakeAt = Date().timeIntervalSince1970 - Double(nowAbs - from) / 16000     // wall time of the utterance start
        takeClaim = dryRun ? nil : arbiter.claim(agent: a, wakeAt: wakeAt, text: detectText)
        audio.arm(from: from)                // the take starts from the buffer: no engine restart, nothing lost
        recording = true; wakeListening = false; takeBegan = Date()
        status = "Listening…"
        if bench { benchTake = BenchTake(from: from, detectAbs: nowAbs, detectText: detectText, agent: a, checkMs: checkMs) }
        loop = Task { await self.runWake() }
    }

    /// Ends the take after a word-aware quiet (0.7 / 1.5 / 3.0 s, see WordAware; old rule: 1.0 s) or 5 s with no message after a bare "Hey Claude".
    private func runWake() async {
        let began = Date()
        var cur = takeFrom, lastVoiced = takeFrom, voicedAfter = false
        resetChunks(); captureProblem = nil
        tailProbe = nil; tailTask = nil; tailLV = -1; endLV = -1; epWA = nil
        while !Task.isCancelled && recording {
            try? await Task.sleep(for: .milliseconds(50))
            let now = audio.absNow
            while cur + 1600 <= now {
                if Self.rms(audio.slice(cur, cur + 1600)) > wakeThr { lastVoiced = cur + 1600; if cur >= takeDetectAbs { voicedAfter = true } }
                cur += 1600
            }
            let quiet = Double(now - lastVoiced) / 16000
            // 20261102-wordaware (wordaware-v1): at 0.3 s of quiet a tail probe transcribes the take so far; its LAST WORDS pick the wait:
            // 0.7 s finished sentence, 3.0 s unfinished/filler/odd tail, 1.5 s neutral. If the probe is not back yet but the live preview
            // already looks unfinished, wait 3.0 s (not 1.5 s). Kill switch:

            // `defaults write <domain> wordAwareEndpoint -bool NO` = the old fixed 1.0 s.
            let canEnd = !takeNeedsSpeech || voicedAfter
            var endWait = 1.0, probeReady = false
            if wordAwareOn {
                if canEnd && quiet >= WordAware.probeQuiet { tailStep(lastVoiced) }
                if let p = tailProbe, p.lv == lastVoiced { endWait = p.cls.wait; probeReady = true } else {
                    // Probe not back yet: if the live preview already looks unfinished, wait 3 s, not 1.5 s.
                    let live = WordAware.classify(transcript, isKnown: { self.wordKnown($0) })
                    endWait = live.cls == .extend ? WordAware.extendWait : WordAware.neutralWait
                }
            }
            if autoSendOnSilence && !holdTake && canEnd && quiet >= endWait {
                epQuiet = quiet; endLV = lastVoiced
                if wordAwareOn {
                    let p = probeReady ? tailProbe : nil
                    let live = WordAware.classify(transcript, isKnown: { self.wordKnown($0) })
                    epWA = (p?.cls.rawValue ?? live.cls.rawValue, p?.reason ?? "live preview: \(live.reason)", endWait, probeReady, String((p?.text ?? transcript).suffix(80)), p?.ms)
                    WakeLog.line(String(format: "ENDPOINT %@ class=%@ reason=%@ endWait=%.1f s quiet=%.2f s probeReady=%@", WordAware.version, epWA!.0, epWA!.1, endWait, quiet, probeReady ? "y" : "n"))
                    takeEnded(String(format: "wake: %.1f s quiet (%@ %@, wait %.1f s)", quiet, WordAware.version, epWA!.0, endWait), began)
                } else { takeEnded("wake: 1.0 s quiet", began) }
                break
            }
            healthStep()
            chunkStep()
            if !(wordAwareOn && canEnd && quiet >= WordAware.probeQuiet) { livePartial() }     // once the quiet has started the tail probe owns Whisper
            if autoSendOnSilence && !holdTake && takeNeedsSpeech && !voicedAfter && Date().timeIntervalSince(began) > 5 { takeEnded("wake: no speech 5 s after bare wake word", began); break }
            if Date().timeIntervalSince(began) > maxSeconds { takeEnded("wake: 15-minute safety cap", began); break }
        }
        guard recording, !Task.isCancelled else { return }
        loop = nil
        await finish()
    }

    /// Live preview (tap, wake and hold takes): every ~0.8 s, one at a time, never blocking the end-point loop. Shows the
    /// finished chunks + a fresh transcription of the CURRENT chunk only (<= 28 s), never the whole take again.
    private var lastPartialAt = Date.distantPast, lastPartialCount = 0
    private func livePartial() {
        guard !bench || benchLive, partialTask == nil, chunkTask == nil, !whisperBusy, Date().timeIntervalSince(lastPartialAt) > 0.8 else { return }
        let n = audio.sampleCount
        guard n > 12000, n - lastPartialCount >= 8000 else { return }
        let tail = audio.takeSlice(chunkStart, n), done = chunkTexts, gen = chunkGen
        lastPartialAt = Date(); lastPartialCount = n
        partialTask = Task { @MainActor in
            defer { self.partialTask = nil }
            let cur = await self.whisper(tail)
            guard self.recording, gen == self.chunkGen else { return }
            var t = Self.joinChunks(done + [cur])
            if self.wakeTake, let (_, rest) = Self.wakeMatch(t) { t = rest }
            if !t.isEmpty { self.transcript = t }
        }
    }

    // ---- long takes: chunked transcription (2026-10-23) ----
    // Whisper reads 30 s windows; with withoutTimestamps it dropped most text after the first window (3-min bench: 5-21 of
    // 31 sentences kept). Long takes are transcribed in <= 28 s chunks DURING the take, each cut at the quietest 100 ms of
    // its last 4 s, with 1 s overlap (words repeated at the join are removed). At the end only the last chunk is left.
    nonisolated static let chunkMax = 16000 * 28, chunkMin = 16000 * 24, chunkOverlap = 16000
    private var chunkTexts: [String] = []
    private var chunkDone = 0                 // take-sample index where the next chunk's new audio starts
    private var chunkTask: Task<Void, Never>?
    private var chunkGen = 0
    private var takeBegan = Date()
    private(set) var lastFinalLatency: Double?
    /// Chunk + final transcription with Whisper timestamps (bench: `defaults write <domain> voiceChunkTimestamps -bool NO` to compare).
    private var chunkTS: Bool { UserDefaults.standard.object(forKey: "voiceChunkTimestamps") as? Bool ?? true }
    private func resetChunks() { chunkGen += 1; chunkTask = nil; chunkTexts = []; chunkDone = 0 }
    private var chunkStart: Int { chunkDone > 0 ? max(0, chunkDone - Self.chunkOverlap) : 0 }
    /// Centre of the quietest 100 ms frame in seg[lo..<hi] (25 ms steps).
    nonisolated static func quietCut(_ seg: [Float], lo: Int, hi: Int) -> Int {
        var best = min(hi, seg.count), bestR = Float.greatestFiniteMagnitude
        var i = max(0, lo)
        while i + 1600 <= min(hi, seg.count) {
            let r = rms(Array(seg[i..<(i + 1600)]))
            if r < bestR { bestR = r; best = i + 800 }
            i += 400
        }
        return best
    }
    /// During a take: once 28 s of untranscribed audio exist, cut a chunk and transcribe it in the background.
    private func chunkStep() {
        guard chunkTask == nil, recording, wk != nil else { return }
        let s0 = chunkStart
        guard audio.sampleCount - s0 >= Self.chunkMax else { return }
        let seg = audio.takeSlice(s0, s0 + Self.chunkMax)
        guard seg.count == Self.chunkMax else { return }
        let cut = Self.quietCut(seg, lo: Self.chunkMin, hi: Self.chunkMax)
        let gen = chunkGen, piece = Array(seg[0..<cut]), t0 = Date()
        chunkDone = s0 + cut
        chunkTask = Task { @MainActor in
            let t = await self.chunkText(piece)
            guard gen == self.chunkGen else { return }
            if self.bench { NSLog("[Voice] BENCH chunk text: %@", t) }
            self.chunkTexts.append(t); self.chunkTask = nil
            NSLog("%@", String(format: "[Voice] chunk %d: %.1f-%.1f s of the take, %d words, transcribed in %.0f ms", self.chunkTexts.count,
                               Double(s0) / 16000, Double(s0 + cut) / 16000, t.split(separator: " ").count, Date().timeIntervalSince(t0) * 1000))
        }
    }
    /// End of take: wait for a chunk in flight, transcribe only what is left (normally the last <= 29 s), join in order.
    private func finalText(_ samples: [Float]) async -> String {
        let gen = chunkGen
        if let t = chunkTask { await t.value }
        var parts: [String] = [], s0 = 0
        if gen == chunkGen { parts = chunkTexts; s0 = min(chunkStart, samples.count) }
        let during = parts.count, t0 = Date()
        while samples.count - s0 > 16000 * 29 {                  // the model was still loading, or a chunk fell behind
            let seg = Array(samples[s0..<(s0 + Self.chunkMax)])
            let cut = Self.quietCut(seg, lo: Self.chunkMin, hi: Self.chunkMax)
            parts.append(await chunkText(Array(seg[0..<cut]), waitForModel: true))
            if bench { NSLog("[Voice] BENCH end chunk text: %@", parts.last!) }
            s0 += cut - Self.chunkOverlap
        }
        let tailSec = Double(samples.count - s0) / 16000
        parts.append(await chunkText(Array(samples[s0...]), waitForModel: true, timestamps: chunkTS && samples.count > 16000 * 29))
        if bench { NSLog("[Voice] BENCH last chunk text: %@", parts.last!) }
        if gen == chunkGen { resetChunks() }
        let joined = Self.joinChunks(parts)
        let voiced = Self.voicedSeconds(samples)
        let words = joined.split(whereSeparator: \.isWhitespace).count
        WakeLog.line(String(format: "FINAL %.1f s audio, %d part(s) (%d during the take, last %.1f s in %.0f ms), voiced=%.1f s, %d words, %d chars",
                            Double(samples.count) / 16000, parts.count, during, tailSec, Date().timeIntervalSince(t0) * 1000, voiced, words, joined.count))
        if parts.count > 1 {
            NSLog("%@", String(format: "[Voice] long take %.1f s: %d chunk(s) done during the take, %d at the end (last %.1f s transcribed in %.0f ms)",
                               Double(samples.count) / 16000, during, parts.count - during, tailSec, Date().timeIntervalSince(t0) * 1000))
        }
        return joined
    }
    /// Seconds of speech in a piece (100 ms frames above max(0.012, 3x its quietest 10%)).
    nonisolated static func voicedSeconds(_ p: [Float]) -> Double {
        var lv: [Float] = []; var i = 0
        while i + 1600 <= p.count { lv.append(rms(Array(p[i..<(i + 1600)]))); i += 1600 }
        guard !lv.isEmpty else { return 0 }
        let floor = lv.sorted()[lv.count / 10]
        let thr = max(0.012, floor * 3)
        return Double(lv.filter { $0 > thr }.count) / 10
    }
    /// One chunk with a sanity check: Whisper sometimes returns a few words (or nothing) for 25 s of clear speech
    /// (bench: "Market #3." for four whole sentences). If a piece with >= 4 s of speech yields < 0.7 words per second
    /// of speech, it is re-transcribed (other decode mode, no prompt; then as two halves) and the fullest plausible text is kept.
    private func chunkText(_ piece: [Float], waitForModel: Bool = false, timestamps: Bool? = nil) async -> String {
        let ts = timestamps ?? chunkTS
        let first = await whisper(piece, waitForModel: waitForModel, prompted: true, timestamps: ts)
        let voiced = Self.voicedSeconds(piece)
        func words(_ t: String) -> Int { t.split(separator: " ").count }
        guard voiced >= 4, Double(words(first)) < voiced * 0.7 else { return first }
        NSLog("%@", String(format: "[Voice] chunk looks cut short (%d words for %.1f s of speech): re-transcribing", words(first), voiced))
        var cands = [first]
        let alt = await whisper(piece, waitForModel: waitForModel, timestamps: !ts)
        cands.append(alt)
        if Double(words(alt)) < voiced * 0.7 {
            let h = piece.count / 2
            let mid = Self.quietCut(piece, lo: max(0, h - 16000 * 3), hi: min(piece.count, h + 16000 * 3))
            let a = await whisper(Array(piece[0..<mid]), waitForModel: waitForModel, prompted: true, timestamps: ts)
            let b = await whisper(Array(piece[max(0, mid - Self.chunkOverlap)...]), waitForModel: waitForModel, prompted: true, timestamps: ts)
            cands.append(Self.joinChunks([a, b]))
        }
        let ok = cands.filter { Double(words($0)) <= voiced * 5 + 5 }        // never a repetition loop
        let best = (ok.isEmpty ? cands : ok).max { words($0) < words($1) } ?? first
        NSLog("%@", String(format: "[Voice] chunk retry: %@ words -> kept %d", cands.map { String(words($0)) }.joined(separator: "/"), words(best)))
        return best
    }
    /// Joins chunk texts; words repeated across a join (the 1 s overlap) are dropped from the later chunk. The later
    /// chunk may start with up to 2 clipped words before the repeat (then the repeat must be >= 2 words).
    nonisolated static func joinChunks(_ parts: [String]) -> String {
        func norm(_ w: String) -> String { w.lowercased().filter { $0.isLetter || $0.isNumber } }
        var out: [String] = []
        for p in parts {
            var w = p.split(whereSeparator: \.isWhitespace).map(String.init)
            if !out.isEmpty && !w.isEmpty {
                let tail = out.suffix(8).map(norm)
                var drop = 0
                outer: for skip in 0...min(2, w.count - 1) {
                    let maxK = min(6, tail.count, w.count - skip)
                    guard maxK >= 1 else { continue }
                    for k in stride(from: maxK, through: skip > 0 ? 2 : 1, by: -1) {
                        if Array(tail.suffix(k)) == w[skip..<(skip + k)].map(norm), !tail.suffix(k).allSatisfy(\.isEmpty) { drop = skip + k; break outer }
                    }
                }
                w.removeFirst(drop)
            }
            out += w
        }
        return out.joined(separator: " ")
    }
    /// Take health: no mic audio for > 1.5 s (or the engine stopped) while recording -> red "Not capturing, tap to
    /// restart" + haptic (iPhone) + log. Cleared as soon as audio flows again.
    private func healthStep() {
        let stalled = audio.feedAge > 1.5 || (!audio.injectOnly && !audio.engineRunning)
        if stalled && captureProblem == nil {
            captureProblem = "Not capturing, tap to restart"
            NSLog("%@", String(format: "[Voice] NOT CAPTURING: no mic audio for %.1f s during the take (engine %@)", audio.feedAge, audio.engineRunning ? "running" : "stopped"))
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
        } else if !stalled && captureProblem != nil {
            captureProblem = nil
            NSLog("[Voice] capture resumed")
        }
    }
    /// Tap on "Not capturing": restart the mic engine and keep the take (everything captured so far is kept).
    func restartCapture() {
        guard recording else { captureProblem = nil; refreshStandby(); return }
        NSLog("[Voice] restarting capture during the take (tapped)")
        Task { @MainActor in
            do { try await self.audio.restartKeepingTake(); self.captureProblem = nil; self.status = "Listening…" }
            catch { self.captureProblem = "Mic error, tap to retry"; NSLog("[Voice] capture restart failed: %@", "\(error)") }
        }
    }

    // ---- 20261102-wordaware: tail probe + speculative final ----
    private struct TailProbe { var lv: Int; var endIdx: Int; var s0: Int; var gen: Int; var parts: [String]; var text: String; var cls: WordAware.Cls; var reason: String; var ms: Double }
    private var tailProbe: TailProbe?
    private var tailTask: Task<Void, Never>?
    private var tailLV = -1                    // absolute index of the last voiced sample the running/finished probe belongs to
    private var endLV = -1                     // same, at the moment runWake ended the take
    private var epWA: (cls: String, reason: String, wait: Double, ready: Bool, text: String, ms: Double?)?
    private var mixablePending = false         // iOS: mixWithOthers restore deferred until after the POST
    private var wordAwareOn: Bool { UserDefaults.standard.object(forKey: "wordAwareEndpoint") as? Bool ?? true }
    private static let devTerms: Set<String> = Set("api apis app apps repo repos github config configs async json xcode ios macos iphone ipad whisper kyutai tailscale ssh cli ui ux url urls backend frontend localhost regex bool kubernetes docker webhook webhooks oauth linux python swift swiftui openai anthropic gpt llm llms vpn wifi bluetooth devicectl xcodegen tooearly ntfy cloudflare cloudflared tunnel plist pbxproj refactor refactoring dev devs login logout signup username readme todo todos stdout stderr sudo cron http https html css npm pip venv pytest unittest eslint webpack typescript javascript metadata timestamp timestamps codebase endpoint endpoints runtime onboarding autocorrect".split(separator: " ").map(String.init))
    #if os(iOS)
    private static let spell = UITextChecker()
    #endif
    /// Is this lowercase word a real word? Platform spell checker + agent names + the active project's terms (the Whisper prompt words).
    private func wordKnown(_ w0: String) -> Bool {
        var w = w0.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        if w.count <= 2 || w.contains(where: \.isNumber) { return true }
        if w == "claude" || w == "codex" || w == "grok" || Self.devTerms.contains(w) || promptCache?.words.contains(w) == true { return true }
        if w.hasSuffix("'s") { w = String(w.dropLast(2)) }
        #if os(iOS)
        return Self.spell.rangeOfMisspelledWord(in: w, range: NSRange(location: 0, length: w.utf16.count), startingAt: 0, wrap: false, language: "en_US").location == NSNotFound
        #else
        return NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        #endif
    }
    /// Quiet has reached 0.3 s after the last voiced sample `lv`: transcribe the current chunk up to lv + 0.3 s with the SAME call the final
    /// pass makes (chunkText, prompted), classify its last words (the text is NOT reused as the final text, see finishWake).
    private func tailStep(_ lv: Int) {
        guard tailLV != lv else { return }
        tailLV = lv
        guard chunkTask == nil else { return }       // a long-take chunk is in flight: no probe (neutral wait), the chunk path owns Whisper
        let n = audio.sampleCount, nowA = audio.absNow
        let endIdx = min(n, n - (nowA - lv) + 4800)  // take index of lastVoiced + 0.3 s
        guard endIdx > 8000 else { return }
        let s0 = min(chunkStart, endIdx), gen = chunkGen, parts = chunkTexts, piece = audio.takeSlice(s0, endIdx), t0 = Date()
        tailTask = Task { @MainActor in
            let text = await self.chunkText(piece, waitForModel: true, timestamps: false)
            guard gen == self.chunkGen, self.tailLV == lv else { return }
            let (cls, why) = WordAware.classify(text, isKnown: { self.wordKnown($0) })
            let ms = Date().timeIntervalSince(t0) * 1000
            self.tailProbe = TailProbe(lv: lv, endIdx: endIdx, s0: s0, gen: gen, parts: parts, text: text, cls: cls, reason: why, ms: ms)
            WakeLog.line(String(format: "TAIL probe %@ wait=%.1f s (%.0f ms, %.1f s of audio): %@ | ...\"%@\"", cls.rawValue, cls.wait, ms, Double(endIdx - s0) / 16000, why, String(text.suffix(60))))
            if self.recording {
                var t = Self.joinChunks(parts + [text])
                if self.wakeTake, let (_, rest) = Self.wakeMatch(t) { t = rest }
                if !t.isEmpty { self.transcript = t }
            }
        }
    }
    /// iOS: the session reconfigure that clearSilentWake deferred while the take was being sent (never mid-take, never while reading aloud).
    private func restoreMixableAfterTake() {
        #if os(iOS)
        guard mixablePending else { return }
        mixablePending = false
        guard !speaking, !suppressGrokAudio, !(recording && wakeTake) else { return }
        let t0 = Date()
        audio.mixWithOthers = true
        do { try audio.setMixable(true) } catch { NSLog("[Wake] restore mixable after take: %@", "\(error)") }
        WakeLog.line(String(format: "SESSION mixable restored after the take was sent (%.0f ms, off the TAKE ended -> send path)", Date().timeIntervalSince(t0) * 1000))
        #endif
    }

    /// 20261102-tooearly: endpoint facts of the take being finished, for the "Sent too early / Took too long" tags.
    private var epQuiet = 1.0
    private var curTake: (id: String, wav: String, ep: TooEarly.Endpoint, tEnd: Date)?
    private func finishWake() async {
        if finishing { return }
        finishing = true; commitNow = false
        // cancelledTake may already be set if cancel() raced; don't clear it
        let epoch = takeEpoch
        defer { finishing = false }
        let endAbs = audio.absNow
        let tEnd = Date()
        let epPartial = transcript
        let epQuietNow = epQuiet, epReason = lastTakeEnd?.reason ?? ""
        let wa = epWA
        epWA = nil
        let wasHold = holdTake
        // 20261117-redmic: stay armed through transcribe so speech after the auto-end is folded in, then disarm.
        finalizing = true
        lastPartialCount = 0; partialTask?.cancel()
        var (text, samples) = await transcribeIncludingTail()
        if cancelledTake || epoch != takeEpoch {
            finalizing = false
            restoreMixableAfterTake()
            return
        }
        if recording && !cancelledTake && audio.sampleCount > samples.count {
            (text, samples) = await transcribeIncludingTail(startingText: text, already: samples.count)
        }
        lastFinishSamples = samples.count
        recording = false; wakeTake = false; holdTake = false; captureProblem = nil
        audio.disarm(keepRunning: keepEngine, restoreMixable: false)
        text = await densifyIfSparse(text, samples)
        defer { finalizing = false }
        defer { restoreMixableAfterTake() }
        recording = false; wakeTake = false; holdTake = false; captureProblem = nil
        // Keep Grok silent through claim/send; 800 ms tail after we leave the take.
        clearSilentWake(tailMs: 800, reason: "finishWake")
        refreshStandby()
        let takeId = (bench || dryRun) ? nil : TakeJournal.open(agent: agent ?? .claude, project: context?.project ?? defaultProjectId, samples: samples)
        if let id = takeId { inflightTakes.insert(id) }
        func closeTake(_ why: String) { if let id = takeId { TakeJournal.close(id, why); inflightTakes.remove(id) } }
        let finalReused = false
        let tText = Date()
        if takeId != nil { WakeLog.line(String(format: "TAKE text after %.0f ms%@: \"%@\"", tText.timeIntervalSince(tEnd) * 1000, "", String(text.prefix(140)))) }
        lastFinalLatency = tText.timeIntervalSince(tEnd)
        var a = agent ?? .claude
        // The whole take addressed to Grok Bot ("Hey Grok Bot, ..."): not for the Grok agent, drop it (same rule as the tap path).
        if !wasHold, WakeWords.isGrokBot(text) {
            NSLog("[Wake] take addressed to Grok Bot ignored (not sent)")
            status = "For Grok Bot: not sent"; transcript = ""
            if bench { benchTake = nil }
            closeTake("addressed to Grok Bot, ignored")
            arbiter.markCancel(takeClaim)
            return
        }
        if let (b, rest) = Self.wakeMatch(text) { if !wasHold { a = b }; text = rest }
        text = (Self.keywordStripped(text) ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        agent = a; transcript = text
        var won = true, winner: WakeClaim?
        if !text.isEmpty, let c = takeClaim { (won, winner) = await arbiter.decide(c, text: text) }
        let tDecide = Date()
        NSLog("%@", String(format: "[Wake] take %.1f s, transcribe %.0f ms, claim decided %.0f ms later: %@", Double(samples.count) / 16000,
                         tText.timeIntervalSince(tEnd) * 1000, tDecide.timeIntervalSince(tText) * 1000, won ? "this device sends" : "other device owns it"))
        if bench {
            benchTake?.endAbs = endAbs; benchTake?.samples = samples.count; benchTake?.text = text
            benchTake?.endWall = tEnd; benchTake?.textWall = tText; benchTake?.decideWall = tDecide; benchTake?.won = won; benchTake?.done = true
            closeTake("bench")
            return
        }
        let rawText = text
        if dryRun {
            text = autocorrect(text); transcript = text
            dryRun = false
            if rawText != text { NSLog("[Wake] SELF-TEST autocorrect: \"%@\" -> \"%@\"", rawText, text) }
            NSLog("[Wake] SELF-TEST detected Hey %@ -> \"%@\" (dry run: no claim, nothing sent)", a.name, text)
            status = "Wake self-test OK (not sent)"; transcript = ""
            WakeLog.line("SELFTEST dry run: Hey \(a.name) -> \"\(String(text.prefix(140)))\" (nothing sent)")
            return
        }
        guard !text.isEmpty else {
            WakeLog.line("TAKE exit: Hey \(a.name) with nothing after it, nothing to send")
            closeTake("nothing after the wake word")
            arbiter.markCancel(takeClaim)
            if wasHold, holds[a] != nil { transcript = ""; status = "Holding for \(a.name)"; startHoldListen(a) }    // a blip: keep waiting
            else { status = "Heard Hey \(a.name), nothing to send" }
            return
        }
        guard won else {
            status = "Sent from your other device"; transcript = ""; NSLog("[Wake] not sent: %@ heard it first", winner?.device ?? "?")
            WakeLog.line("TAKE exit: not sent, \(winner?.device ?? "?") owns it (phase \(winner?.phase ?? "?")); duplicate of what it sent: \"\(String((winner?.sent ?? "").prefix(80)))\" (audio kept in the take journal)")
            closeTake("duplicate of what \(winner?.device ?? "?") sent (phase \(winner?.phase ?? "?"))")
            return
        }
        arbiter.markSent(takeClaim, text: rawText)
        transcript = rawText
        WakeLog.line("TAKE won the claim -> deliver to \(a.name)")
        if let id = takeId {
            var ep = TooEarly.Endpoint(); ep.quietS = epQuietNow; ep.lastPartial = String(epPartial.prefix(500)); ep.takeAudioS = Double(samples.count) / 16000
            ep.endReason = epReason; ep.takeEndToTextS = tText.timeIntervalSince(tEnd)
            if let w = wa {
                ep.rule = WordAware.version; ep.version = "wordaware-v1 runWake: tail probe at 0.3 s quiet, wait 0.7 fast / 3.0 extend / 1.5 neutral (cap 3 s)"; ep.endpointWaitS = w.wait
                ep.tailClass = w.cls; ep.tailReason = w.reason; ep.endWaitS = w.wait; ep.tailText = w.text; ep.tailProbeMs = w.ms; ep.probeReady = w.ready; ep.finalReused = finalReused
            }
            curTake = (id, "take_" + id + ".wav", ep, tEnd)
        }
        if cancelledTake || epoch != takeEpoch {
            transcript = ""; status = "Cancelled"; closeTake("cancelled")
            return
        }
        await deliverVoice(rawText, to: a, fromTakeEpoch: epoch)
        curTake = nil       // hold / send-now on the RAW text; autocorrect once at send
        closeTake("delivered or held (see SEND lines)")
    }

    // ---- voicesend: take recovery ----
    /// Takes that began finishWake in an earlier process and never closed (app killed mid-transcribe): transcribe the saved
    /// audio and deliver. Takes still running in this process are left alone (a suspended Task resumes by itself).
    private var inflightTakes: Set<String> = []
    private var recovering = false
    func recoverTakes() {
        guard !bench, !recording, !finalizing, !recovering else { return }
        guard let e = TakeJournal.openEntries(maxAge: 1800).first(where: { !inflightTakes.contains($0.id) }) else { return }
        recovering = true
        Task { @MainActor in
            defer { self.recovering = false }
            await BackgroundGrace.run("voice-recover") { await self.recoverTake(e) }
        }
    }
    private func recoverTake(_ e: TakeJournal.Entry) async {
        guard var a = Agent(rawValue: e.agent), let samples = Self.load16k(WakeLog.dir.appendingPathComponent("wavs/" + e.wav).path) else { TakeJournal.close(e.id, "recover: audio missing"); return }
        inflightTakes.insert(e.id); defer { inflightTakes.remove(e.id) }
        WakeLog.line(String(format: "TAKE %@ RECOVER: it never finished in the last run, transcribing %.1f s of saved audio", e.id, Double(samples.count) / 16000))
        finalizing = true; defer { finalizing = false }
        var text = await finalText(samples)
        var named = false
        if let (b, rest) = Self.wakeMatch(text) { a = b; text = rest; named = true }
        text = (Self.keywordStripped(text) ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { TakeJournal.close(e.id, "recover: empty text"); return }
        if WakeWords.isGrokBot(text) { TakeJournal.close(e.id, "recover: for Grok Bot"); return }
        let all = named ? [] : (e.all ?? []).compactMap(Agent.init(rawValue:))
        if (all.count > 1 ? all : [a]).allSatisfy({ Store.shared.recentlySent(text, to: $0, within: 1800) }) { TakeJournal.close(e.id, "recover: already on the server"); return }
        agent = a; context = .agent(a, e.project)
        if all.count > 1 { context = .group(e.project) }
        await deliverVoice(text, to: a, all: all.count > 1 ? all : nil)
        TakeJournal.close(e.id, "recovered and delivered")
    }

    // ---- benches (launch args; nothing is published or sent) ----
    static func load16k(_ path: String) -> [Float]? {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(path)
        guard let f = try? AVAudioFile(forReading: url), f.processingFormat.sampleRate == 16000,
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
        try? f.read(into: buf)
        guard let ch = buf.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
    }

    /// --wake-bench f1.wav f2.wav ...: each 16 kHz file is fed in real time (50 ms chunks, 1 s lead silence) through the
    /// same buffer, wake detector, take and Whisper path as the mic. Dry run: no claim published, nothing sent.
    // ---- --long-bench (diagnostic): reproduce long-dictation cut-offs, nothing sent ----
    private(set) var lastTakeEnd: (reason: String, seconds: Double, samples: Int)?
    private(set) var lastFinishSamples = 0
    private var benchLive = false
    private var benchDelivered: String?
    private func takeEnded(_ reason: String, _ began: Date? = nil) {
        let n = audio.sampleCount, b = began ?? takeBegan
        lastTakeEnd = (reason, Date().timeIntervalSince(b), n)
        WakeLog.line(String(format: "TAKE ended: %@ after %.1f s wall, %.1f s audio", reason, Date().timeIntervalSince(b), Double(n) / 16000))
        NSLog("%@", String(format: "[Voice] take ended: %@ after %.1f s wall, %.1f s of audio captured", reason, Date().timeIntervalSince(b), Double(n) / 16000))
    }
    /// --long-bench tap|wake|whisper f1.wav ...: each 16 kHz file is fed in real time (50 ms chunks) into the real take
    /// path (tap: Recorder.start + run/finish; wake: wake detector + runWake/finishWake; whisper: the final whisper() call
    /// on the whole file). The real mic is ignored; nothing is played, published or sent.
    func longBench(_ mode: String, _ paths: [String]) async -> String {
        bench = true; benchLive = true
        arbiter.publish = { _ in }
        audio.stop(); audio.injectOnly = true
        warmUp()
        let w0 = Date()
        while wk == nil && Date().timeIntervalSince(w0) < 90 { try? await Task.sleep(for: .milliseconds(100)) }
        func words(_ t: String) -> Int { t.split(whereSeparator: \.isWhitespace).count }
        func markerSet(_ t: String) -> Set<Int> {
            let ns = t as NSString
            let nums = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
            let r = try! NSRegularExpression(pattern: #"\b[Mm]ark(?:e?r)?,? #?(\d+|[A-Za-z]+)\b"#)
            return Set(r.matches(in: t, range: NSRange(location: 0, length: ns.length)).compactMap { m -> Int? in
                let w = ns.substring(with: m.range(at: 1)); return Int(w) ?? nums[w.lowercased()] })
        }
        func lastMarker(_ t: String) -> Int {
            let ns = t as NSString
            let r = try! NSRegularExpression(pattern: #"[Mm]arker,? (\d+)"#)
            return r.matches(in: t, range: NSRange(location: 0, length: ns.length)).compactMap { Int(ns.substring(with: $0.range(at: 1))) }.max() ?? 0
        }
        var out: [String] = []
        let clock = ContinuousClock()
        for p in paths {
            let name = (p as NSString).lastPathComponent
            guard let s = Self.load16k(p) else { out.append("\(name): unreadable"); continue }
            let dur = Double(s.count) / 16000
            if mode == "whisper-ts" || mode == "whisper-chunk" || mode == "whisper-plain", let k = wk {
                // diagnostic variants of the same model on the same audio
                let t0 = Date()
                var t = ""
                if mode == "whisper-ts" {
                    var o = options; o.withoutTimestamps = false
                    t = ((try? await k.transcribe(audioArray: s, decodeOptions: o)) ?? []).map(\.text).joined(separator: " ")
                } else if mode == "whisper-plain" {
                    t = ((try? await k.transcribe(audioArray: s, decodeOptions: options)) ?? []).map(\.text).joined(separator: " ")
                } else {
                    var i = 0; var parts: [String] = []
                    while i < s.count { let e = min(s.count, i + 16000 * 25); parts.append(await whisper(Array(s[i..<e]), prompted: true)); i = e }
                    t = parts.joined(separator: " ")
                }
                t = t.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
                out.append(String(format: "%@ (%.0f s audio) %@: %d words, last marker %d, %.1f s", name, dur, mode, words(t), lastMarker(t), Date().timeIntervalSince(t0)) + "\n   FULL: " + t)
                continue
            }
            if mode == "whisper" {
                let t0 = Date()
                resetChunks()
                let t = await finalText(s)
                out.append(String(format: "%@ (%.0f s audio) WHISPER-ONLY: %d words, last marker %d, %.1f s to transcribe | tail: ...%@", name, dur, words(t), lastMarker(t), Date().timeIntervalSince(t0), String(t.suffix(100))) + "\n   FULL: " + t)
                continue
            }
            lastTakeEnd = nil; lastFinishSamples = 0; benchDelivered = nil; benchTake = nil; transcript = ""; lastFinalLatency = nil
            audio.ringSeconds = 12
            if mode == "wake" { do { try await audio.standby() } catch { return "engine error \(error)" }; startWake() }
            else { context = .agent(.claude, defaultProjectId); groupMode = false; await start(.claude) }
            let all = (mode == "wake" ? [Float](repeating: 0, count: 16000) : []) + s + [Float](repeating: 0, count: 16000 * 3)
            var log: [String] = []
            var endAt: Double?, lastPrev = "", prevMax = 0
            var stallSeen = false, stallCleared = false
            // Feed on a real thread, like the mic's audio I/O thread. Task.detached uses the cooperative
            // pool, which Whisper saturates during finish(), so the bench would starve feed() and lose the tail.
            let rec = audio
            let stall = mode.hasSuffix("stall")
            var nextMark = 10
            let poll = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    if stall && self.captureProblem != nil { stallSeen = true }
                    if stallSeen && !stallCleared && self.captureProblem == nil { stallCleared = true }
                    if !self.transcript.isEmpty { lastPrev = self.transcript; prevMax = max(prevMax, words(self.transcript)) }
                    if endAt == nil, self.lastTakeEnd != nil {
                        endAt = Double(self.lastTakeEnd!.samples) / 16000
                    }
                    let sec = Int(Double(self.audio.sampleCount) / 16000)
                    if sec >= nextMark {
                        log.append(String(format: "t=%ds rec=%@ preview=%dw samples=%.1fs", nextMark, self.recording ? "on" : "OFF", words(self.transcript), Double(self.audio.sampleCount) / 16000))
                        nextMark += 10
                    }
                }
            }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInteractive).async {
                    let t0 = Date()
                    var i = 0
                    var stallAt = stall ? 16000 * 20 : Int.max
                    var stallExtra: TimeInterval = 0
                    while i < all.count {
                        if i >= stallAt {
                            stallAt = Int.max
                            Thread.sleep(forTimeInterval: 3)
                            stallExtra += 3
                        }
                        let n = min(800, all.count - i)
                        rec.feed(Array(all[i..<(i + n)])); i += n
                        let target = t0.addingTimeInterval(Double(i) / 16000.0 + stallExtra)
                        let delay = target.timeIntervalSinceNow
                        if delay > 0.001 { Thread.sleep(forTimeInterval: delay) }
                    }
                    cont.resume()
                }
            }
            poll.cancel()
            // Long takes can take several minutes to transcribe (77 s took ~2 min). Do not start the next
            // file until this finish has delivered, or a late finish will steal the next take's samples.
            let d0 = Date()
            while recording || finalizing || finishing, Date().timeIntervalSince(d0) < 600 { try? await Task.sleep(for: .milliseconds(50)) }
            if recording || finalizing || finishing {
                log.append(String(format: "TIMEOUT waiting for finish after %.0f s (rec=%@ finishing=%@)", Date().timeIntervalSince(d0), recording ? "y" : "n", (finishing || finalizing) ? "y" : "n"))
            }
            try? await Task.sleep(for: .milliseconds(300))
            let final = mode == "wake" ? (benchTake?.text ?? "") : (benchDelivered ?? "")
            let e = lastTakeEnd
            let txt = ((p as NSString).deletingPathExtension as NSString).deletingLastPathComponent + "/" + ((p as NSString).lastPathComponent as NSString).deletingPathExtension.replacingOccurrences(of: "tapq_", with: "tap_") + ".txt"
            let want = markerSet((try? String(contentsOfFile: txt, encoding: .utf8)) ?? "")
            let got = markerSet(final)
            let missing = want.subtracting(got).sorted()
            let script = ((try? String(contentsOfFile: txt, encoding: .utf8)) ?? "").replacingOccurrences(of: #"\[\[[^\]]*\]\]|Hey Claude,"#, with: " ", options: .regularExpression)
            let finalNoWake = final
            out.append(String(format: "RESULT %@ mode %@: words %d of %d in the script | markers %d/%d%@ | final text %@ after the take ended%@", name, mode, words(finalNoWake), words(script), want.intersection(got).count, want.count,
                              missing.isEmpty ? " ALL PRESENT" : " MISSING \(missing)", lastFinalLatency.map { String(format: "%.2f s", $0) } ?? "?",
                              mode.hasSuffix("stall") ? " | stall: banner \(stallSeen ? "shown" : "NOT shown"), \(stallCleared ? "cleared when audio resumed" : "not cleared")" : ""))
            out.append(String(format: "%@ (%.0f s audio, mode %@): endpoint at %@ of fed audio by [%@] (%.1f s wall, %.1f s at endpoint) | finished take %.1f s | FINAL: %d words, last marker %d | live preview max %d words, last marker %d | final tail: ...%@\n   timeline: %@",
                              name, dur, mode, endAt.map { String(format: "%.1f s", $0) } ?? "never", e?.reason ?? "none", e?.seconds ?? 0, Double(e?.samples ?? 0) / 16000, Double(lastFinishSamples) / 16000,
                              words(final), lastMarker(final), prevMax, lastMarker(lastPrev), String(final.suffix(100)), log.joined(separator: "; ")))
            if mode == "wake" { stopWake() }
            audio.stop()
            try? await Task.sleep(for: .seconds(1))
        }
        return out.joined(separator: "\n")
    }


    /// --qa-longtap: synthesize a 70 s marked file (and a mid-silence file) and run them through the real tap path.
    /// Passes only if every marker is in the delivered text and the captured audio covers the whole file (no ~40 s cap).
    #if os(macOS)
    func qaLongTap() async -> String {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("redmic-qa", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        func add(_ ok: Bool, _ name: String, _ detail: String) { lines.append((ok ? "PASS " : "FAIL ") + name + ": " + detail) }

        let words = ["one","two","three","four","five","six","seven","eight","nine","ten","eleven","twelve"]
        func phrase(_ n: Int) -> String { "Marker \(words[n - 1]). The ladders and the out of sample results are still being checked. Keep going through every rung of the ladder." }
        func writeScript(_ name: String, _ items: [(String, Int)]) -> (wav: String, txt: String, expect: Set<Int>, seconds: Double)? {
            let txtURL = dir.appendingPathComponent(name + ".txt")
            let aiff = dir.appendingPathComponent(name + ".aiff")
            let wav = dir.appendingPathComponent(name + ".wav")
            var script = "", expect = Set<Int>(), total = 0.0
            var parts: [URL] = []
            for (kind, n) in items {
                if kind == "gap" {
                    // n = milliseconds of silence
                    let sil = dir.appendingPathComponent("sil-\(n)-\(parts.count).aiff")
                    let d = max(1, n)
                    guard Self.runTool("/usr/bin/say", ["-o", sil.path, "-r", "180", "[[slnc \(d)]]"]) else { return nil }
                    parts.append(sil); total += Double(d) / 1000; continue
                }
                let sent = phrase(n)
                script += sent + " "
                expect.insert(n)
                let p = dir.appendingPathComponent("p-\(name)-\(n).aiff")
                guard Self.runTool("/usr/bin/say", ["-o", p.path, "-r", "170", sent]) else { return nil }
                parts.append(p)
                // ~4 s speech + 1.8 s pause, except we measure after convert
            }
            try? script.trimmingCharacters(in: .whitespaces).write(to: txtURL, atomically: true, encoding: .utf8)
            // Concatenate aiffs with afconvert after a sox-less join: use say for the whole script if one file, else cat via afconvert per part into raw and wrap.
            guard let wavPath = Self.concatAiffTo16k(parts, wav: wav, aiff: aiff, trimEnds: true) else { return nil }
            let dur = Double((Self.load16k(wavPath)?.count ?? 0)) / 16000
            return (wavPath, txtURL.path, expect, dur)
        }

        // 12 markers, tight joins (say padding trimmed): one continuous ~70 s take, no auto-end in the gaps.
        var longItems: [(String, Int)] = []
        for n in 1...12 { longItems.append(("s", n)) }
        // Mid-pause file: markers 1-5, a 3 s silence (auto-end), then 6-10 — those must be folded into the same message.
        var pauseItems: [(String, Int)] = []
        for n in 1...5 { pauseItems.append(("s", n)) }
        pauseItems.append(("gap", 3000))
        for n in 6...10 { pauseItems.append(("s", n)) }

        guard let a = writeScript("tap70", longItems), let b = writeScript("tap_midpause", pauseItems) else {
            return "FAIL could not synthesize speech with /usr/bin/say"
        }
        add(a.seconds >= 60, "70s length", String(format: "synthesized %.1f s (want >= 60)", a.seconds))
        let result = await longBench("tap", [a.wav, b.wav])
        lines.append(result)
        let lower = result.lowercased()
        // longBench prints "markers X/Y ALL PRESENT" or "MISSING ..."
        let aPass = result.contains("tap70.wav") && lower.contains("all present") && !result.split(separator: "\n").filter { $0.contains("tap70.wav") && $0.contains("MISSING") }.contains(where: { _ in true })
        // More reliable: parse markers N/N ALL PRESENT for each file
        func filePass(_ name: String) -> (Bool, String) {
            let block = result.split(separator: "\n").filter { $0.contains(name) }
            let joined = block.joined(separator: " | ")
            let all = joined.contains("ALL PRESENT")
            let cap = block.compactMap { line -> Double? in
                // "X.Xs captured" or "X.1 s captured"
                let s = String(line)
                if let r = s.range(of: #"([0-9]+(?:\.[0-9]+)?) s captured"#, options: .regularExpression) {
                    return Double(s[r].replacingOccurrences(of: " s captured", with: ""))
                }
                return nil
            }.first
            return (all, joined)
        }
        let (p70, d70) = filePass("tap70")
        let (pp, dp) = filePass("tap_midpause")
        func finishedTake(_ block: String) -> Double? {
            if let r = block.range(of: #"finished take ([0-9]+(?:\.[0-9]+)?) s"#, options: .regularExpression) {
                let s = String(block[r]).replacingOccurrences(of: "finished take ", with: "").replacingOccurrences(of: " s", with: "")
                return Double(s)
            }
            return nil
        }
        let cap70 = finishedTake(d70)
        add(p70 && (cap70 ?? 0) >= 60, "70s markers", d70.isEmpty ? "no RESULT line" : d70 + String(format: " | finished %.1f s (want >= 60)", cap70 ?? 0))
        add(pp, "mid-pause markers 1-10", dp.isEmpty ? "no RESULT line" : dp)
        return lines.joined(separator: "\n")
    }

    @discardableResult nonisolated private static func runTool(_ path: String, _ args: [String]) -> Bool {
        let t = Process(); t.executableURL = URL(fileURLWithPath: path); t.arguments = args
        t.standardOutput = FileHandle.nullDevice; t.standardError = FileHandle.nullDevice
        do { try t.run(); t.waitUntilExit(); return t.terminationStatus == 0 } catch { return false }
    }
    nonisolated private static func concatAiffTo16k(_ parts: [URL], wav: URL, aiff: URL, trimEnds: Bool = false) -> String? {
        // Build a single AIFF via /usr/bin/afconvert on a caf list is messy; join by writing raw PCM then wrapping with afconvert from a concatenating say is easier:
        // Use sox if present, else a python3 wave join after converting each part to wav.
        let tmp = wav.deletingLastPathComponent()
        var wavs: [URL] = []
        for (i, p) in parts.enumerated() {
            let w = tmp.appendingPathComponent("part-\(i).wav")
            guard runTool("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", p.path, w.path]) else { return nil }
            wavs.append(w)
        }
        let py = tmp.appendingPathComponent("join.py")
        let script = """
import wave, sys, struct
out = sys.argv[1]
args = sys.argv[2:]
trim = False
if args and args[0] == '--trim':
    trim = True
    args = args[1:]
def trim_pcm(raw, sr=16000, pad=0.08):
    n = len(raw)//2
    samples = struct.unpack('<'+'h'*n, raw)
    hop = int(sr*0.02)
    if hop <= 0 or n < hop:
        return raw
    rms = []
    for i in range(0, n-hop+1, hop):
        ch = samples[i:i+hop]
        rms.append((sum(x*x for x in ch)/float(len(ch)))**0.5)
    srt = sorted(rms)
    p95 = srt[int(len(srt)*0.95)] if srt else 0
    thr = max(300.0, p95*0.08)
    voiced = [r > thr for r in rms]
    if not any(voiced):
        return raw
    first = voiced.index(True)
    last = len(voiced)-1-voiced[::-1].index(True)
    padn = int(sr*pad)
    a = max(0, first*hop - padn)
    b = min(n, (last+1)*hop + padn)
    return struct.pack('<'+'h'*(b-a), *samples[a:b])
ws = [wave.open(p,'rb') for p in args]
o = wave.open(out,'wb')
o.setparams(ws[0].getparams())
for w in ws:
    raw = w.readframes(w.getnframes())
    if trim:
        raw = trim_pcm(raw, w.getframerate())
    o.writeframes(raw)
    w.close()
o.close()
"""
        try? script.write(to: py, atomically: true, encoding: .utf8)
        let args = ["python3", py.path, wav.path] + (trimEnds ? ["--trim"] : []) + wavs.map(\.path)
        let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/env"); t.arguments = args
        t.standardOutput = FileHandle.nullDevice; t.standardError = FileHandle.nullDevice
        do { try t.run(); t.waitUntilExit() } catch { return nil }
        return t.terminationStatus == 0 ? wav.path : nil
    }
    #endif

    func wakeBench(_ paths: [String]) async -> String {

        bench = true
        arbiter.publish = { _ in }
        audio.stop(); audio.ringSeconds = 12
        warmUp()
        let w0 = Date()
        while wk == nil && Date().timeIntervalSince(w0) < 90 { try? await Task.sleep(for: .milliseconds(100)) }
        startWake()
        var out: [String] = []
        let clock = ContinuousClock()
        for p in paths {
            guard let s = Self.load16k(p) else { out.append("\((p as NSString).lastPathComponent): unreadable"); continue }
            benchTake = nil
            let all = [Float](repeating: 0, count: 16000) + s + [Float](repeating: 0, count: 16000 * 3)
            let base = audio.absNow
            let first = s.firstIndex { abs($0) > 0.02 } ?? 0, last = s.lastIndex { abs($0) > 0.02 } ?? s.count
            let onsetAbs = base + 16000 + first, endAbs = base + 16000 + last
            var speechEndWall: Date?
            let t0 = clock.now
            var i = 0
            while i < all.count {
                let n = min(800, all.count - i)
                audio.feed(Array(all[i..<(i + n)])); i += n
                if speechEndWall == nil && base + i >= endAbs { speechEndWall = Date() }
                try? await clock.sleep(until: t0 + .milliseconds(i / 16))
            }
            let d0 = Date()
            while !(benchTake?.done ?? false) && Date().timeIntervalSince(d0) < 8 && (recording || benchTake != nil || Date().timeIntervalSince(d0) < 1.5) {
                try? await Task.sleep(for: .milliseconds(20))
            }
            let name = (p as NSString).lastPathComponent
            guard let b = benchTake, b.done, let se = speechEndWall else { out.append("\(name): no wake word detected (nothing captured, nothing sent)"); continue }
            let lead = Double(onsetAbs - b.from) / 16
            let detAfterOnset = Double(b.detectAbs - onsetAbs) / 16
            let contiguous = b.samples == b.endAbs - b.from
            let covers = b.from <= onsetAbs && b.endAbs >= endAbs
            out.append(String(format: "%@: Hey %@ | take starts %.0f ms BEFORE the first word (gap 0 ms, engine restarts 0) | covers all speech: %@ | samples contiguous: %@ | wake detected %.0f ms of audio after the first word (Whisper check %.0f ms) | speech end -> take end %.0f ms (1.0 s quiet rule) -> full text %.0f ms -> claim decided %.0f ms | total speech end -> ready to send %.0f ms | text: \"%@\"",
                              name, b.agent?.name ?? "?", lead, covers ? "yes" : "NO", contiguous ? "yes" : "NO", detAfterOnset, b.checkMs,
                              b.endWall.timeIntervalSince(se) * 1000, b.textWall.timeIntervalSince(b.endWall) * 1000, b.decideWall.timeIntervalSince(b.textWall) * 1000,
                              b.decideWall.timeIntervalSince(se) * 1000, b.text))
        }
        stopWake()
        return out.joined(separator: "\n")
    }

    /// --claim-bench: two simulated devices (separate arbiters, wired with network latency) hear the same "Hey Claude".
    func claimBench() async -> String {
        struct Dev { let name: String; let wake: Double?; let detect: Double; let end: Double }
        func run(_ title: String, _ a: Dev, _ b: Dev, latency: Double, bLatency: Double? = nil) async -> String {
            let A = WakeArbiter(device: a.name), B = WakeArbiter(device: b.name)
            A.publish = { c in Task { @MainActor in try? await Task.sleep(for: .seconds(latency)); B.ingest(c) } }
            B.publish = { c in Task { @MainActor in try? await Task.sleep(for: .seconds(bLatency ?? latency)); A.ingest(c) } }
            let t = Date().timeIntervalSince1970 + 0.05
            func dev(_ d: Dev, _ arb: WakeArbiter) -> Task<Bool?, Never> {
                Task { @MainActor in
                    guard let w = d.wake else { return nil }
                    try? await Task.sleep(for: .seconds(d.detect))
                    let c = arb.claim(agent: .claude, wakeAt: t + w, text: "hey claude testing")
                    try? await Task.sleep(for: .seconds(max(0, d.end - d.detect)))
                    let (won, _) = await arb.decide(c)
                    if won { arb.markSent(c) }
                    return won
                }
            }
            let ta = dev(a, A), tb = dev(b, B)          // both devices run at the same time
            let ra = await ta.value, rb = await tb.value
            let sends = [ra, rb].compactMap { $0 }.filter { $0 }.count
            func s(_ r: Bool?) -> String { r == nil ? "didn't hear it" : r! ? "SENDS" : "stays silent" }
            return "\(title): \(a.name) \(s(ra)), \(b.name) \(s(rb)) -> \(sends) send\(sends == 1 ? "" : "s")"
        }
        var out: [String] = []
        out.append(await run("1 both hear, Mac 50 ms earlier", Dev(name: "mac", wake: 0, detect: 1.1, end: 2.6), Dev(name: "iphone", wake: 0.05, detect: 1.4, end: 2.9), latency: 0.3))
        out.append(await run("2 both hear, iPhone 30 ms earlier", Dev(name: "mac", wake: 0.03, detect: 1.1, end: 2.6), Dev(name: "iphone", wake: 0, detect: 1.4, end: 2.9), latency: 0.3))
        out.append(await run("3 exact tie (device-id tiebreak)", Dev(name: "mac", wake: 0, detect: 1.2, end: 2.6), Dev(name: "iphone", wake: 0, detect: 1.2, end: 2.6), latency: 0.25))
        out.append(await run("4 iPhone earlier but its claim is 1.2 s late", Dev(name: "mac", wake: 0.02, detect: 1.0, end: 1.4), Dev(name: "iphone", wake: 0, detect: 1.3, end: 2.8), latency: 0.3, bLatency: 1.2))
        out.append(await run("5 only the Mac hears it", Dev(name: "mac", wake: 0, detect: 1.1, end: 2.6), Dev(name: "iphone", wake: nil, detect: 0, end: 0), latency: 0.3))
        // nolose: takes carry their text; a take is dropped only as a proven duplicate of what the rival delivered.
        func runText(_ title: String, _ a: (n: String, wake: Double, end: Double, text: String, cancel: Bool), _ b: (n: String, wake: Double, end: Double, text: String, cancel: Bool), latency: Double) async -> String {
            let A = WakeArbiter(device: a.n), B = WakeArbiter(device: b.n)
            A.publish = { c in Task { @MainActor in try? await Task.sleep(for: .seconds(latency)); B.ingest(c) } }
            B.publish = { c in Task { @MainActor in try? await Task.sleep(for: .seconds(latency)); A.ingest(c) } }
            let t = Date().timeIntervalSince1970 + 0.05
            func dev(_ d: (n: String, wake: Double, end: Double, text: String, cancel: Bool), _ arb: WakeArbiter) -> Task<Bool, Never> {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(d.wake + 1.0))
                    let c = arb.claim(agent: .claude, wakeAt: t + d.wake, text: "hey claude")
                    try? await Task.sleep(for: .seconds(max(0, d.end - d.wake - 1.0)))
                    if d.cancel { arb.markCancel(c); return false }
                    let (won, _) = await arb.decide(c, text: d.text)
                    if won { arb.markSent(c, text: d.text) }
                    return won
                }
            }
            let ta = dev(a, A), tb = dev(b, B)
            let ra = await ta.value, rb = await tb.value
            return "\(title): \(a.n) \(ra ? "SENDS" : "silent"), \(b.n) \(rb ? "SENDS" : "silent")"
        }
        let long = "yeah so look we are going to have to do this asset and see how much slower a tournament is now but after that we need a baseline speed"
        out.append(await runText("6 nolose: Mac sent only 'Hey Claude.' at 6 s, iPhone's 46 s take is different (today 14:46)", ("mac", 0, 6.3, "Hey Claude.", false), ("iphone", 6.6, 52, long, false), latency: 0.3))
        out.append(await runText("7 nolose: same utterance, texts nearly equal -> one send", ("mac", 0, 2.6, "look at the results", false), ("iphone", 0.05, 2.9, "look at the result", false), latency: 0.3))
        out.append(await runText("8 nolose: earlier rival cancelled (nothing after wake word) -> other sends", ("mac", 0, 2.0, "", true), ("iphone", 0.05, 3.0, "do the thing now please", false), latency: 0.3))
        out.append(await runText("9 nolose: earlier rival never answers -> other sends after 3 s", ("mac", 0, 30, "late", false), ("iphone", 0.05, 3.0, "do the thing now please", false), latency: 0.3))
        return out.joined(separator: "\n")
    }

    // ---- QA: --qa-voicecancel and --demo-group voicecancel (nothing published) ----
    /// Fake a recording in the composer without opening the mic. Used by the self-test and screenshot fixture.
    func qaShowRecording(agent a: Agent, from chat: Chat, all: [Agent]?, text: String, draft: ComposerDraft? = nil) {
        arm(a, from: chat, all: all, draft: draft)
        agent = a
        transcript = text
        recording = true
        wakeTake = false
        holdTake = false
        finishing = false
        finalizing = false
        captureProblem = nil
        status = "Listening…"
    }
    var qaTakeEpoch: Int { takeEpoch }
    func qaDeliverInflight(_ text: String, to a: Agent, all: [Agent]?, epoch: Int) async {
        await deliverVoice(text, to: a, all: all, fromTakeEpoch: epoch)
    }
    /// Cancel must not send or publish; send (and a non-cancelled deliver) still delivers. No mic, no network.
    static func cancelSelfTest() async -> [(String, Bool)] {
        let v = Voice.shared
        let priorRec = v.recording, priorTx = v.transcript, priorStatus = v.status
        let priorAgent = v.agent, priorCtx = v.context, priorFan = v.fanout
        let priorFin = v.finalizing, priorCapture = v.qaCaptureDeliveries, priorDel = v.qaDeliveries
        v.qaCaptureDeliveries = true
        v.qaDeliveries = []
        defer {
            v.cancel()
            v.qaCaptureDeliveries = priorCapture
            v.qaDeliveries = priorDel
            v.recording = priorRec; v.transcript = priorTx; v.status = priorStatus
            v.agent = priorAgent; v.context = priorCtx; v.fanout = priorFan
            v.finalizing = priorFin
        }
        var rows: [(String, Bool)] = []
        func ok(_ name: String, _ cond: Bool) { rows.append((name, cond)) }
        let chat = Chat.group(defaultProjectId)
        let all = Agent.allCases

        v.qaDeliveries = []
        v.qaShowRecording(agent: .claude, from: chat, all: nil, text: "hello claude")
        ok("single-agent recording is on", v.recording)
        ok("single-agent preview text is held", v.transcript == "hello claude")
        v.cancel()
        ok("single-agent cancel stops recording", !v.recording)
        ok("single-agent cancel clears transcript", v.transcript.isEmpty)
        ok("single-agent cancel not finalizing", !v.finalizing)
        ok("single-agent cancel sent nothing", v.qaDeliveries.isEmpty)
        ok("single-agent cancel status is Cancelled", v.status == "Cancelled")

        v.qaDeliveries = []
        v.qaShowRecording(agent: .claude, from: chat, all: nil, text: "will be dropped")
        let droppedEpoch = v.qaTakeEpoch
        ok("inflight epoch captured while recording", droppedEpoch > 0)
        v.cancel()
        await v.qaDeliverInflight("late transcription", to: .claude, all: nil, epoch: droppedEpoch)
        ok("inflight transcription after cancel is not published", v.qaDeliveries.isEmpty)
        ok("composer idle after dropped inflight", !v.recording && v.transcript.isEmpty && !v.finalizing)

        v.qaDeliveries = []
        v.qaShowRecording(agent: .claude, from: chat, all: nil, text: "ignore preview")
        v.cancel()
        // Send path after cancel: a fresh deliver (no cancelled epoch) still goes through, but is not published (qa sink).
        await v.deliverLikeDictation("send this to claude", to: .claude)
        ok("send after cancel still delivers", v.qaDeliveries.count == 1)
        ok("send after cancel is to Claude only", v.qaDeliveries.first?.agent == .claude && v.qaDeliveries.first?.all == nil)
        ok("send after cancel keeps the body", v.qaDeliveries.first?.text == "send this to claude")

        v.qaDeliveries = []
        v.qaShowRecording(agent: .claude, from: chat, all: all, text: "hey everyone")
        ok("all-agents recording is on", v.recording && (v.fanout?.count ?? 0) > 1)
        v.cancel()
        ok("all-agents cancel stops recording", !v.recording)
        ok("all-agents cancel sent nothing", v.qaDeliveries.isEmpty)
        await v.deliverLikeDictation("all body", to: .claude, all: all)
        ok("all-agents send still delivers", v.qaDeliveries.count == 1)
        ok("all-agents send keeps the list", (v.qaDeliveries.first?.all?.count ?? 0) == all.count)
        ok("all-agents send keeps the body", v.qaDeliveries.first?.text == "all body")

        // First-voice-message chooser: after the user picks one agent (or all), same cancel/send path.
        v.qaDeliveries = []
        v.qaShowRecording(agent: .grok, from: chat, all: nil, text: "chooser single")
        v.cancel()
        ok("chooser single-agent cancel sent nothing", v.qaDeliveries.isEmpty)
        await v.deliverLikeDictation("chooser send grok", to: .grok)
        ok("chooser single-agent send still delivers", v.qaDeliveries.count == 1 && v.qaDeliveries.first?.agent == .grok)

        v.qaDeliveries = []
        v.qaShowRecording(agent: .claude, from: chat, all: all, text: "chooser all")
        let chooserEpoch = v.qaTakeEpoch
        v.cancel()
        await v.qaDeliverInflight("chooser late", to: .claude, all: all, epoch: chooserEpoch)
        ok("chooser all-agents late result dropped", v.qaDeliveries.isEmpty)
        await v.deliverLikeDictation("chooser all body", to: .claude, all: all)
        ok("chooser all-agents send still delivers", v.qaDeliveries.count == 1 && (v.qaDeliveries.first?.all?.count ?? 0) == all.count)

        v.sendTake()
        ok("sendTake is a no-op when idle", !v.recording && v.qaDeliveries.count == 1)

        return rows
    }

    /// --qa-manualsend: auto-send-on-silence off by default; 10 s of silence does not send; overlay/send once, no duplicate; cancel still works; on restores auto-send.
    @MainActor static func manualSendSelfTest() async -> [(String, Bool)] {
        let v = Voice.shared
        let prior = UserDefaults.standard.object(forKey: "autoSendOnSilence")
        let priorRec = v.recording, priorTx = v.transcript, priorStatus = v.status
        let priorAgent = v.agent, priorCtx = v.context, priorFan = v.fanout
        let priorFin = v.finalizing, priorCapture = v.qaCaptureDeliveries, priorDel = v.qaDeliveries
        let priorCount = v.qaSendTakeCount
        v.qaCaptureDeliveries = true
        defer {
            v.cancel()
            v.qaCaptureDeliveries = priorCapture
            v.qaDeliveries = priorDel
            v.qaSendTakeCount = priorCount
            v.recording = priorRec; v.transcript = priorTx; v.status = priorStatus
            v.agent = priorAgent; v.context = priorCtx; v.fanout = priorFan
            v.finalizing = priorFin
            if let prior = prior as? Bool { UserDefaults.standard.set(prior, forKey: "autoSendOnSilence") }
            else { UserDefaults.standard.removeObject(forKey: "autoSendOnSilence") }
        }
        var rows: [(String, Bool)] = []
        func ok(_ name: String, _ cond: Bool) { rows.append((name, cond)) }
        let chat = Chat.group(defaultProjectId)

        UserDefaults.standard.removeObject(forKey: "autoSendOnSilence")
        ok("default (unset) is off", v.autoSendOnSilence == false)
        ok("off + 10 s quiet after speech does not send", v.silenceAction(speech: true, quiet: 10, elapsed: 10, endWait: 1.5) == .keep)
        ok("off + 12 s with no speech does not cancel or send", v.silenceAction(speech: false, quiet: 12, elapsed: 12, endWait: 1.5) == .keep)
        ok("off still ends at the 15-minute cap", v.silenceAction(speech: true, quiet: 1, elapsed: 15 * 60 + 1, endWait: 1.5) == .send)

        UserDefaults.standard.set(true, forKey: "autoSendOnSilence")
        ok("on + 10 s quiet after speech auto-sends", v.silenceAction(speech: true, quiet: 10, elapsed: 10, endWait: 1.5) == .send)
        ok("on + 1.5 s quiet at the old wait auto-sends", v.silenceAction(speech: true, quiet: 1.5, elapsed: 3, endWait: 1.5) == .send)
        ok("on + 1.4 s quiet stays open", v.silenceAction(speech: true, quiet: 1.4, elapsed: 3, endWait: 1.5) == .keep)
        ok("on + 9 s with no speech cancels empty", v.silenceAction(speech: false, quiet: 9, elapsed: 9, endWait: 1.5) == .cancelEmpty)

        UserDefaults.standard.set(false, forKey: "autoSendOnSilence")
        v.qaDeliveries = []
        v.qaSendTakeCount = 0
        v.qaShowRecording(agent: .claude, from: chat, all: nil, text: "keep talking")
        ok("cancel still stops a take when auto-send is off", { v.cancel(); return !v.recording && v.transcript.isEmpty && v.qaDeliveries.isEmpty && v.status == "Cancelled" }())

        v.qaDeliveries = []
        v.qaSendTakeCount = 0
        v.qaShowRecording(agent: .claude, from: chat, all: nil, text: "tap anywhere to send")
        v.sendTake()
        // deliverVoice is async off sendTake; give it a moment
        for _ in 0..<20 where v.qaDeliveries.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        ok("tap/send delivers once", v.qaDeliveries.count == 1 && v.qaDeliveries.first?.text == "tap anywhere to send" && !v.recording)
        ok("tap/send counted once", v.qaSendTakeCount == 1)
        v.sendTake()
        try? await Task.sleep(for: .milliseconds(50))
        ok("a second sendTake is a no-op (no duplicate)", v.qaDeliveries.count == 1 && v.qaSendTakeCount == 1)

        return rows
    }
}

/// Single sender between the Mac and the iPhone: a small robot,claim on example-group (never an agent topic).
/// Wake words ("Hey Claude/Codex/Grok"): OFF by default on iPhone so opening the app does not interrupt other audio (Apple Music)
/// (Satoshi, 2026-11-27). If "wakeOn" was never written it stays off; an explicit on/off he set is kept. Turn it on in Settings
/// for hands-free listening while the app is open (that pauses Apple Music). Tap-to-talk and hold work either way.
#if os(iOS)
let wakeDefault = false
#else
let wakeDefault = true     // Mac: unchanged (no AVAudioSession; the app listens while it is open)
#endif
struct WakeClaim: Codable, Hashable {
    var type = "claim"
    let id: String
    let device: String
    let agent: String
    let wake_at: Double      // device wall time of the utterance start
    let hash: String         // content hash of the wake-check text
    var at: Double           // when the claim was made; refreshed on markSent so a long take's "sent" is not expired
    var phase = "claim"      // "claim" at the wake word, "sent" once this device has sent it; "hold"/"holdend" for a hold draft
    var text: String? = nil  // first words of the wake-check text (same-utterance match across devices up to 15 s apart)
    var sent: String? = nil  // phase "sent": text that was actually delivered (a long prefix). A rival drops its take only when it is a duplicate of this utterance, including when `sent` is a truncated prefix of a long take.
    var sentLen: Int? = nil  // full character count of what was sent (sent may be truncated)
}

/// Earliest wake time wins, except within +-1 s where the Mac wins (device id breaks a tie). A device sends only after >= 0.6 s from its own claim (in practice
/// the 1 s end-of-speech rule already covers it) and only if no rival claim for the same agent within 2.5 s beats it
/// or has already been sent. The loser drops its take silently. The PC receiver also drops a near-identical send within 8 s.
@MainActor final class WakeArbiter {
    let device: String
    var publish: (WakeClaim) -> Void
    private(set) var rivals: [WakeClaim] = []
    static let window = 2.5, minWait = 0.6, sameUtterance = 15.0
    /// >= 60% of the shorter text's words (first 12) appear in the other.
    nonisolated static func sameWords(_ x: String?, _ y: String?) -> Bool {
        func w(_ s: String?) -> [String] { (s ?? "").lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.prefix(12).map { $0 } }
        let a = w(x), b = w(y)
        guard a.count >= 2, b.count >= 2 else { return false }
        let (s, l) = a.count <= b.count ? (a, Set(b)) : (b, Set(a))
        return Double(s.filter { l.contains($0) }.count) / Double(s.count) >= 0.6
    }
    static let localDevice: String = {
        if let d = UserDefaults.standard.string(forKey: "wakeDevice") { return d }
        #if os(iOS)
        let p = "iphone"
        #else
        let p = "mac"
        #endif
        let d = p + "-" + UUID().uuidString.prefix(8).lowercased()
        UserDefaults.standard.set(d, forKey: "wakeDevice")
        return d
    }()
    init(device: String = WakeArbiter.localDevice, publish: ((WakeClaim) -> Void)? = nil) {
        self.device = device
        self.publish = publish ?? { c in Task { await Store.shared.publishClaim(c) } }
    }
    func claim(agent: Agent, wakeAt: Double, text: String) -> WakeClaim { claim(key: agent.rawValue, wakeAt: wakeAt, text: text) }
    /// key: the agent for a wake word, "tts-<msg id>" for read-aloud.
    func claim(key: String, wakeAt: Double, text: String) -> WakeClaim {
        let c = WakeClaim(id: UUID().uuidString.prefix(8).lowercased(), device: device, agent: key, wake_at: wakeAt, hash: textHash(text.lowercased()), at: Date().timeIntervalSince1970, text: String(text.prefix(160)))
        publish(c)
        return c
    }
    func announce(key: String, phase: String) {
        let now = Date().timeIntervalSince1970
        publish(WakeClaim(id: UUID().uuidString.prefix(8).lowercased(), device: device, agent: key, wake_at: now, hash: "", at: now, phase: phase))
    }
    func markSent(_ c: WakeClaim?, text: String? = nil) {
        guard var c else { return }
        c.phase = "sent"
        c.at = Date().timeIntervalSince1970
        if let text {
            c.sent = String(text.prefix(2000))
            c.sentLen = text.count
        }
        publish(c)
    }
    /// nolose: this take ended without sending (empty after the wake word, addressed to Grok Bot...): rivals must not wait on or lose to it.
    func markCancel(_ c: WakeClaim?) { guard var c else { return }; c.phase = "cancel"; publish(c) }
    static let confirmWait = 3.0
    nonisolated static func words(_ s: String?) -> [String] { (s ?? "").lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty } }
    /// Is `mine` a duplicate of what the rival delivered? Different content is not a duplicate. A long take
    /// used to fail this: markSent only published the first 300 characters, so the full transcript looked
    /// "much longer" than the prefix and both devices sent (18:07 Grok voice, 827 vs 836 chars).
    nonisolated static func sameContent(_ sent: String, _ mine: String, sentLen: Int? = nil) -> Bool {
        let aHead = String(sent.prefix(1500)), bHead = String(mine.prefix(1500))
        if Store.nearSame(aHead, bHead) { return true }
        let a = words(sent), b = words(mine)
        guard !a.isEmpty, !b.isEmpty else { return false }
        // Same utterance, truncated "sent" prefix: if the first words match, it is a duplicate even when
        // mine is longer than the published prefix.
        let n = min(a.count, b.count, 40)
        if n >= 8 {
            let pa = a.prefix(n), pb = b.prefix(n)
            let (sh, lg) = pa.count <= pb.count ? (Array(pa), Set(pb)) : (Array(pb), Set(pa))
            if Double(sh.filter { lg.contains($0) }.count) / Double(sh.count) >= 0.7 { return true }
        }
        let fullSentWords = sentLen.map { max(a.count, $0 / 5) }   // rough floor; prefer prefix match above
        let truncated = (sentLen ?? 0) > sent.count + 20
        if !truncated, (sentLen == nil || abs((sentLen ?? mine.count) - mine.count) > max(40, mine.count / 5)),
           b.count > a.count * 3 / 2 + 3 { return false }
        _ = fullSentWords
        let (sh, lg) = a.count <= b.count ? (a, Set(b)) : (b, Set(a))
        return Double(sh.filter { lg.contains($0) }.count) / Double(sh.count) >= 0.6
    }
    /// Agent -> (device, time) of the other device's open hold draft: this device stays out of that agent's sends.
    private(set) var remoteHolds: [String: (device: String, at: Double)] = [:]
    func ingest(_ c: WakeClaim) {
        guard c.device != device else { return }
        let now = Date().timeIntervalSince1970
        if c.phase == "hold" { remoteHolds[c.agent] = (c.device, c.at); return }
        if c.phase == "holdend" { if remoteHolds[c.agent]?.device == c.device { remoteHolds[c.agent] = nil }; return }
        // Sent claims must outlive a long take (a 53 s recording + 31 s Mac transcribe overflowed the old 60 s drop).
        rivals.removeAll { now - $0.at > ($0.phase == "sent" ? 600 : 180) }
        rivals.append(c)
    }
    /// 20261102-wordaware: when the two wake times are within +-1 s the Mac wins (the Mac's mic/engine is the better capture and its POST is
    /// direct); otherwise the earlier wake time wins, device id breaks a tie. The nolose duplicate-proof logic in decide() is unchanged:
    /// the loser still waits (<= confirmWait) for the winner's "sent"/"cancel" and sends anyway if the winner never delivers.
    static let macPreferWindow = 1.0
    static func isMac(_ c: WakeClaim) -> Bool { c.device.hasPrefix("mac") }
    static func beats(_ a: WakeClaim, _ b: WakeClaim) -> Bool {
        if abs(a.wake_at - b.wake_at) <= macPreferWindow, isMac(a) != isMac(b) { return isMac(a) }
        return a.wake_at != b.wake_at ? a.wake_at < b.wake_at : a.device < b.device
    }
    /// nolose: `text` = this take's text. With it, a rival's "sent" only blocks when that text is a duplicate of ours, a "cancel"
    /// never blocks, and an earlier rival that has neither sent nor cancelled is waited for (<= confirmWait) instead of
    /// being obeyed forever. Without it (read-aloud claims) the old rule applies. A take is dropped only as a proven duplicate.
    func decide(_ mine: WakeClaim, text myText: String? = nil) async -> (Bool, WakeClaim?) {
        let waited = Date().timeIntervalSince1970 - mine.at
        if waited < Self.minWait { try? await Task.sleep(for: .milliseconds(Int((Self.minWait - waited) * 1000))) }
        if let h = remoteHolds[mine.agent], Date().timeIntervalSince1970 - h.at < VoiceHold.idleStop {
            return (false, WakeClaim(id: "hold", device: h.device, agent: mine.agent, wake_at: h.at, hash: "", at: h.at, phase: "hold"))
        }
        let deadline = Date().addingTimeInterval(myText == nil ? 0 : Self.confirmWait)
        while true {
            var latest: [String: WakeClaim] = [:]
            for r in rivals { latest[r.id] = r }              // newest phase per claim id
            // Same utterance: wake times within 2.5 s, or within 15 s with near-identical first words.
            let near = latest.values.filter { $0.agent == mine.agent && $0.phase != "cancel" && (myText == nil || $0.phase == "claim" || $0.phase == "sent") &&
                (abs($0.wake_at - mine.wake_at) < Self.window || (abs($0.wake_at - mine.wake_at) < Self.sameUtterance && Self.sameWords($0.text, mine.text))) }
            var pending = false
            for r in near.sorted(by: { $0.wake_at < $1.wake_at }) {
                if r.phase == "sent" {
                    if let t = myText, let s = r.sent, !Self.sameContent(s, t, sentLen: r.sentLen) { continue }   // different content: not a duplicate
                    return (false, r)
                }
                if !Self.beats(mine, r) {
                    if myText == nil { return (false, r) }
                    pending = true
                }
            }
            if !pending || Date() >= deadline { return (true, nil) }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Regression for the 16 Nov 18:07 Grok double-send: a long take's published "sent" prefix
    /// must still match the other device's full transcript.
    static func dupsendSelfTest() -> [(String, Bool)] {
        // Same shape as the 16 Nov 18:07 long Grok take: first-300-char prefix vs a slightly edited full transcript.
        let first = "You speak English. The message said disregard that last note. Okay, let me just fill you in. Claude is running it because he's finishing. There was a migration on this preset issue because adding a preset would break five components of the system. So whatever. He's doing what he's doing. So you can run any test you need to. Um, I don't know, dude. No. Wait. he's trying to do some timing work. I don't really know, dude. Just if you need to use a GPU, use GPU5 since it's not part of train. And dude, yeah, figure out what we need to do to start making money. I already built the hard system. All you need to do is use this expensive hardware to figure out what works and what doesn't. That's it."
        let second = "You speak English, right? The message said disregard that last note. Okay, let me just fill you in. Claude is running it because he's finishing, there was a migration on this preset issue because adding a preset would break five components of the system, so whatever. He's doing what he's doing. So you can run any test you need to. Um, I don't know, dude. No. Wait. He's trying to do some timing work. I don't really know, dude. If you need to use a GPU, use GPU 5 since it's not part of train. And dude, yeah, figure out what we need to do to start making money. I already built the hard system! All you need to do is use this expensive hardware to figure out what works and what doesn't. That's it. Rise."
        let prefix300 = String(first.prefix(300))
        let long60 = first + String(repeating: " And keep going.", count: 20)
        let cases: [(String, Bool, Bool)] = [
            ("prefix300 vs full (old bug)", sameContent(prefix300, second, sentLen: first.count), true),
            ("near-identical long variants", sameContent(first, second), true),
            ("Store.nearSame long variants", Store.nearSame(first, second), true),
            ("short vs different short", sameContent("What's the weather?", "Send the report now."), false),
            ("short sent vs much longer different", sameContent("Okay.", long60), false),
        ]
        return cases.map { ($0.0, $0.1 == $0.2) }
    }
}

/// Mic recorder: echo-cancelled input (voice processing), 16 kHz mono samples + per-buffer RMS.
///  - standby: session configured (iOS: playAndRecord + voiceChat, mixable) and the engine running into a rolling
///    buffer (0.7 s pre-roll for tap-to-talk; 12 s while the wake word is on). Nothing is stored or sent from it.
///  - armed (a take): from a tap the last 0.7 s become the start of the take; from the wake word the take starts at
///    the utterance start inside the buffer. The engine is NOT restarted for a take.
///  - disarm(keepRunning:) ends a take and keeps the engine for the wake word; stop() tears everything down.
final class Recorder: @unchecked Sendable {
    /// Serial queue for AVAudioEngine start/stop. begin() polls with usleep for up to 1.5 s per attempt
    /// (and ~2.8 s when the first graph fails). That used to run on the main actor and froze scrolling
    /// for 0.8–2.8 s on every app open (9 s when self-heal retried after a session error).
    private static let audioKey = DispatchSpecificKey<UInt8>()
    private static let audioQ: DispatchQueue = {
        let q = DispatchQueue(label: "agents.recorder.audio")
        q.setSpecific(key: audioKey, value: 1)
        return q
    }()
    private func hop<T>(_ work: @escaping () throws -> T) async throws -> T {
        if DispatchQueue.getSpecific(key: Self.audioKey) != nil { return try work() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            Self.audioQ.async {
                do { cont.resume(returning: try work()) } catch { cont.resume(throwing: error) }
            }
        }
    }
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var _samples: [Float] = []
    private var _levels: [Float] = []
    private var _ring: [Float] = []
    private var ringBase = 0                 // absolute sample index of _ring[0]
    private var armed = false
    private var armedAt: Date?
    private(set) var firstSampleAfterArm: TimeInterval?
    private(set) var engineStarts = 0
    private var _lastFeed = Date()
    private var configObserver: NSObjectProtocol?
    /// Seconds since the mic last delivered audio (huge if never).
    var feedAge: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(_lastFeed) }
    /// The engine exists but has stopped running or stopped delivering mic audio (another app/process took the mic, device change...).
    var stalled: Bool { guard let e = engine, !injectOnly else { return false }; return !e.isRunning || feedAge > 3 }
    var onConfigChange: (() -> Void)?
    #if os(macOS)
    private(set) var micDeviceID: AudioDeviceID?     // the built-in mic this engine is pinned to (nil = system default input)
    #endif
    private(set) var voiceProcessingOn = false
    /// When false, playAndRecord is exclusive so other apps (Grok Bot voice call) can't capture our TTS.
    var mixWithOthers = true
    var playerInEngine: Bool { lock.lock(); defer { lock.unlock() }; return playerNode != nil }
    private var startedAt = Date()
    var injectOnly = false                    // bench: ignore the real mic, audio comes from feed()
    private var playerNode: AVAudioPlayerNode?
    private var pitchNode: AVAudioUnitTimePitch?
    private let playFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    var ringSeconds: Double = 0.7
    private let prerollMax = 11200            // 0.7 s at 16 kHz (tap-to-talk pre-roll)
    var samples: [Float] { lock.lock(); defer { lock.unlock() }; return _samples }
    var sampleCount: Int { lock.lock(); defer { lock.unlock() }; return _samples.count }
    /// Part of the current take (sample indices), without copying the whole take.
    func takeSlice(_ from: Int, _ to: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let a = max(0, from), b = min(_samples.count, to)
        return a < b ? Array(_samples[a..<b]) : []
    }
    var engineRunning: Bool { lock.lock(); defer { lock.unlock() }; return engine?.isRunning ?? false }
    var levels: [Float] { lock.lock(); defer { lock.unlock() }; return _levels }
    var inStandby: Bool { lock.lock(); defer { lock.unlock() }; return engine != nil && !armed }
    var running: Bool { lock.lock(); defer { lock.unlock() }; return engine != nil }
    var prerollSeconds: Double { lock.lock(); defer { lock.unlock() }; return Double(min(_ring.count, prerollMax)) / 16000 }
    var absNow: Int { lock.lock(); defer { lock.unlock() }; return ringBase + _ring.count }
    var ringStart: Int { lock.lock(); defer { lock.unlock() }; return ringBase }
    func slice(_ from: Int, _ to: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let a = max(0, from - ringBase), b = min(_ring.count, to - ringBase)
        return a < b ? Array(_ring[a..<b]) : []
    }

    #if os(iOS)
    /// Times this process called setCategory/setActive. --qa-audio asserts 0 when wake is off, and a start when it is on.
    private(set) var sessionTouches = 0
    private var sessionHeld = false
    private func configure(mixable: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        var opts: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        if mixable { opts.insert(.mixWithOthers) }
        sessionTouches += 1
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: opts)
        try session.setActive(true)
        sessionHeld = true
    }
    /// Flip mixWithOthers while the engine is already running (TTS echo gate): exclusive = other apps'
    /// capture (e.g. a concurrent Grok Bot voice call) is interrupted for the duration of read-aloud.
    func setMixable(_ mixable: Bool) throws { try configure(mixable: mixable) }
    #endif

    /// Engine running into the rolling buffer. Safe to call repeatedly.
    /// While Voice is reading aloud, start exclusive (no mixWithOthers) so other apps can't capture TTS.
    /// Start and the audio-flowing poll run on audioQ, never on the main thread.
    func standby() async throws {
        if running { return }
        try await hop { try self.standbyBody() }
    }
    private func standbyBody() throws {
        if injectOnly { return }
        if engine != nil { return }
        lock.lock(); _samples = []; _levels = []; _ring = []; armed = false; lock.unlock()
        #if os(iOS)
        let tC = Date()
        try configure(mixable: mixWithOthers)
        WakeLog.line(String(format: "SESSION configure+activate took %.0f ms", Date().timeIntervalSince(tC) * 1000))
        #endif
        try beginBest()
    }

    /// Start a tap take. Uses the running engine (pre-roll included) if there is one, else starts cold.
    func start() async throws {
        try await hop { try self.startBody() }
    }
    private func startBody() throws {
        let t0 = Date()
        if injectOnly {
            lock.lock(); _samples = Array(_ring.suffix(prerollMax)); _levels = []; armed = true; armedAt = t0; firstSampleAfterArm = nil; lock.unlock()
            return
        }
        if engine == nil {
            lock.lock(); _samples = []; _levels = []; _ring = []; lock.unlock()
            #if os(iOS)
            try configure(mixable: false)
            #endif
            try beginBest()
        } else {
            #if os(iOS)
            try? configure(mixable: false)    // now non-mixable: other apps' audio is interrupted for the take
            #endif
        }
        lock.lock(); _samples = Array(_ring.suffix(prerollMax)); _levels = []; armed = true; armedAt = t0; firstSampleAfterArm = nil; lock.unlock()
    }

    /// Start a wake-word take at an absolute sample index inside the rolling buffer (engine untouched).
    func arm(from abs: Int) {
        lock.lock()
        let i = min(_ring.count, max(0, abs - ringBase))
        _samples = Array(_ring[i...]); _levels = []; armed = true; armedAt = Date(); firstSampleAfterArm = nil
        lock.unlock()
    }

    /// End a take. keepRunning: the engine stays on (wake word); otherwise full teardown.
    /// restoreMixable: false = skip the (blocking, 100-300 ms on iPhone) mixWithOthers reconfigure; the caller restores it later
    /// (wordaware: Voice.finishWake does it AFTER the POST via clearSilentWake / restoreMixableAfterTake).
    func disarm(keepRunning: Bool, restoreMixable: Bool = true) {
        guard keepRunning else { stop(); return }
        lock.lock(); armed = false; _samples = []; _levels = []; lock.unlock()
        #if os(iOS)
        if restoreMixable, engine != nil { try? configure(mixable: true) }
        #endif
    }

    /// One chunk of 16 kHz mono input (from the mic tap, or a file in bench mode).
    func feed(_ arr: [Float]) {
        lock.lock()
        _lastFeed = Date()
        _ring += arr
        let maxRing = Int(ringSeconds * 16000)
        if _ring.count > maxRing + 16000 { let d = _ring.count - maxRing; _ring.removeFirst(d); ringBase += d }
        if armed {
            if firstSampleAfterArm == nil, let a = armedAt { firstSampleAfterArm = Date().timeIntervalSince(a) }
            _samples += arr
            let n = _samples.count
            if n / 1600 > _levels.count {
                let chunk = _samples[(n - 1600)...]
                _levels.append((chunk.reduce(Float(0)) { $0 + $1 * $1 } / 1600).squareRoot())
            }
        }
        lock.unlock()
    }

    /// Echo-cancelled engine with read-aloud on it; if macOS refuses that graph (-10875 on output init), echo-cancelled mic
    /// alone (macOS voice processing still cancels system output via the speaker tap; read-aloud uses the fallback player);
    /// plain mic only as the last resort.
    #if os(macOS)
    var skipInEnginePlayer = true      // macOS refuses voice processing with in-engine playback (-10875); its VP cancels system output via the speaker tap anyway
    #else
    var skipInEnginePlayer = false     // set after the in-engine-playback setup started but then died
    #endif
    private func beginBest() throws {
        #if os(macOS)
        // 20261102-macwake: the Mac app reads the BUILT-IN mic directly and un-processed. The system default input is BlackHole 2ch
        // (fed only by VoiceGate after 'bot'), which is silence for the wake word; and no voice-processing stage on top.
        if UserDefaults.standard.object(forKey: "wakeMacOwnMic") as? Bool ?? true { try begin(voiceProcessing: false, player: false); return }
        #endif
        if !skipInEnginePlayer { do { try begin(voiceProcessing: true, player: true); return } catch {
            NSLog("[Voice] voice processing with in-engine playback failed (%@)", "\(error)"); WakeLog.line("ENGINE begin(vp, in-engine player) FAILED: \(error)")
        } }
        do { try begin(voiceProcessing: true, player: false); return } catch {
            NSLog("[Voice] voice processing failed (%@), mic without echo cancellation", "\(error)"); WakeLog.line("ENGINE begin(vp, no player) FAILED: \(error)")
        }
        try begin(voiceProcessing: false, player: true)
    }

    private func begin(voiceProcessing: Bool, player: Bool) throws {
        if let n = UserDefaults.standard.object(forKey: "wakeSimBeginFails") as? Int, n > 0 {      // test hook (selfheal): fail the next N starts
            UserDefaults.standard.set(n - 1, forKey: "wakeSimBeginFails")
            WakeLog.line("SIMULATED begin failure (\(n - 1) more queued)")
            throw NSError(domain: "Recorder", code: 99, userInfo: [NSLocalizedDescriptionKey: "simulated begin failure"])
        }
        let tB = Date(); var marks: [String] = []
        func mark(_ n: String) { marks.append(String(format: "%@ %.0f", n, Date().timeIntervalSince(tB) * 1000)) }
        let e = AVAudioEngine()
        let input = e.inputNode
        #if os(macOS)
        var micDesc = "system default input"
        var pinned: AudioDeviceID?
        if !voiceProcessing, let d = MacMic.deviceID() {
            do { try input.auAudioUnit.setDeviceID(d); micDesc = "\(MacMic.name(d)) (id \(d))"; pinned = d }
            catch { WakeLog.line("MIC could not select \(MacMic.name(d)): \(error); using the system default input") }
        } else if !voiceProcessing { WakeLog.line("MIC built-in microphone not found; using the system default input") }
        WakeLog.line("MIC capture device: \(micDesc)")
        #endif
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)   // echo cancellation: ignores the device's own playback (incl. read-aloud)
            // Don't duck other apps' audio while the mic is on for the wake word.
            input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        mark("vpEnabled")
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0,
              let want = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: fmt, to: want) else { throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad input format \(fmt)"]) }
        conv.downmix = true
        // Read-aloud plays through this same engine (voice-processed output), so echo cancellation has it as reference.
        let pn = AVAudioPlayerNode(), tp = AVAudioUnitTimePitch()
        if player {
            e.attach(pn); e.attach(tp)
            e.connect(pn, to: tp, format: playFormat)
            e.connect(tp, to: e.mainMixerNode, format: playFormat)
        }
        // 50 ms buffers: lower latency to the first captured sample.
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(fmt.sampleRate / 20), format: fmt) { [weak self] buf, _ in
            guard let self, let out = AVAudioPCMBuffer(pcmFormat: want, frameCapacity: AVAudioFrameCount(Double(buf.frameLength) * 16000 / fmt.sampleRate) + 64) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buf
            }
            guard err == nil, let ch = out.floatChannelData?[0], out.frameLength > 0, !self.injectOnly else { return }
            self.feed(Array(UnsafeBufferPointer(start: ch, count: Int(out.frameLength))))
        }
        mark("graph")
        e.prepare()
        mark("prepare")
        do { try e.start() } catch { input.removeTap(onBus: 0); if voiceProcessing { try? input.setVoiceProcessingEnabled(false) }; throw error }
        // Health check before accepting this setup: the engine must still be running and delivering mic audio after ~1 s
        // (iOS: the echo-cancelled graph with in-engine playback started, then stopped delivering within ~1 s).
        if !injectOnly {
            lock.lock(); _lastFeed = .distantPast; lock.unlock()
            // Poll instead of a fixed 1 s sleep: accept as soon as 0.35 s of mic audio has flowed. This runs on audioQ, not the
            // main actor, so the wait no longer freezes scrolling. A late verify below still catches an engine that dies shortly after.
            mark("started")
            var flowing: Date?, restarted = false
            for _ in 0..<75 {
                usleep(20_000)
                if !e.isRunning {                 // enabling voice processing rebuilds the audio unit and stops the engine once: restart at once
                    if !restarted { restarted = true; mark("stopped->restart"); NSLog("[Voice] engine stopped during voice-processing setup, starting it again"); try? e.start(); flowing = nil }
                    continue
                }
                if feedAge < 0.15 { if flowing == nil { flowing = Date() }; if Date().timeIntervalSince(flowing!) >= 0.35 { break } }
            }
            mark("audioFlowing")
            if !e.isRunning || feedAge > 0.4 {
                let age = feedAge
                input.removeTap(onBus: 0); e.stop(); if voiceProcessing { try? input.setVoiceProcessingEnabled(false) }
                throw NSError(domain: "Recorder", code: 2, userInfo: [NSLocalizedDescriptionKey: String(format: "engine %@, last mic audio %@", e.isRunning ? "running" : "stopped", age > 100 ? "never" : String(format: "%.2f s ago", age))])
            }
        }
        lock.lock()
        engine = e
        playerNode = player ? pn : nil; pitchNode = player ? tp : nil
        _lastFeed = Date()
        lock.unlock()
        #if os(macOS)
        micDeviceID = pinned
        #endif
        startedAt = Date(); voiceProcessingOn = voiceProcessing
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in
            guard let self, Date().timeIntervalSince(self.startedAt) > 1.5 else { return }
            NSLog("[Voice] audio configuration changed (device or another app took the mic)")
            self.onConfigChange?()
        }
        engineStarts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak e] in       // late verify (the start check above no longer waits a full second)
            guard let self, let e, self.engine === e, !self.injectOnly, self.startedAt.timeIntervalSinceNow < -1.0 else { return }
            if !e.isRunning || self.feedAge > 0.6 { NSLog("[Voice] engine died shortly after start"); self.onConfigChange?() }
        }
        NSLog("[Voice] mic engine started (#%d, voice processing %@, read-aloud %@)", engineStarts, voiceProcessing ? "on" : "off", player ? "in engine" : "fallback player")
        WakeLog.line("ENGINE started #\(engineStarts) voiceProcessing=\(voiceProcessing) player=\(player) ms-since-begin: " + marks.joined(separator: ", "))
    }

    /// Plays one read-aloud part on the engine. Returns (seconds at 1x, 100 ms output envelope), or nil if no engine.
    func play(_ data: Data, rate: Float, volume: Float, done: @escaping @Sendable () -> Void) -> (Double, [Float])? {
        lock.lock(); let e0 = engine, pn = playerNode, tp = pitchNode; lock.unlock()
        guard let e = e0, e.isRunning, let pn, let tp else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tts-\(UUID().uuidString).wav")
        guard (try? data.write(to: url)) != nil, let f = try? AVAudioFile(forReading: url),
              let inBuf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: inBuf)) != nil else { try? FileManager.default.removeItem(at: url); return nil }
        try? FileManager.default.removeItem(at: url)
        var buf = inBuf
        if f.processingFormat != playFormat {
            guard let cv = AVAudioConverter(from: f.processingFormat, to: playFormat),
                  let ob = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(Double(inBuf.frameLength) * 24000 / f.processingFormat.sampleRate) + 1024) else { return nil }
            cv.downmix = true
            var fed = false; var err: NSError?
            cv.convert(to: ob, error: &err) { _, st in if fed { st.pointee = .endOfStream; return nil }; fed = true; st.pointee = .haveData; return inBuf }
            guard err == nil else { return nil }
            buf = ob
        }
        guard let ch = buf.floatChannelData?[0] else { return nil }
        var env: [Float] = []
        let n = Int(buf.frameLength), bin = 2400
        var i = 0
        while i < n { let m = min(bin, n - i); var s: Float = 0; for k in i..<(i + m) { s += ch[k] * ch[k] }; env.append((s / Float(m)).squareRoot()); i += bin }
        tp.rate = rate; pn.volume = volume
        pn.scheduleBuffer(buf, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in done() }
        if !pn.isPlaying { pn.play() }
        return (Double(n) / 24000, env)
    }
    func stopPlayback() { playerNode?.stop() }
    func setPlaybackRate(_ r: Float) { pitchNode?.rate = r }

    /// Mic stalled mid-take: tear the engine down and start it again, keeping the take armed and everything captured.
    func restartKeepingTake() async throws {
        try await hop { try self.restartKeepingTakeBody() }
    }
    private func restartKeepingTakeBody() throws {
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        lock.lock(); let e0 = engine; engine = nil; playerNode = nil; pitchNode = nil; lock.unlock()
        if let e = e0 {
            e.inputNode.removeTap(onBus: 0); e.stop(); try? e.inputNode.setVoiceProcessingEnabled(false)
        }
        #if os(iOS)
        try configure(mixable: false)
        #endif
        try beginBest()
        NSLog("[Voice] capture restarted mid-take (%d samples kept)", sampleCount)
    }

    func stop() {
        if DispatchQueue.getSpecific(key: Self.audioKey) != nil { stopBody(); return }
        // Never sync from the main thread: stop can take a beat (session deactivate) and would hitch the UI.
        if Thread.isMainThread { Self.audioQ.async { self.stopBody() }; return }
        Self.audioQ.sync { self.stopBody() }
    }
    private func stopBody() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        lock.lock(); let e0 = engine; engine = nil; playerNode = nil; pitchNode = nil; armed = false; _ring = []; lock.unlock()
        if let e = e0 {
            e.inputNode.removeTap(onBus: 0)
            e.stop()
            try? e.inputNode.setVoiceProcessingEnabled(false)
            NSLog("[Voice] mic engine stopped")
        }
        #if os(iOS)
        if sessionHeld {
            sessionTouches += 1
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionHeld = false
        }
        #endif
    }
}

/// On-device wake diagnostics (2026-10-29). iPhone: Documents/wakelog/wake.log (+ wavs/ ring of the last 20 checked utterances and 10
/// sub-threshold bursts, 16 kHz mono 16-bit). Read from the Mac:
///   xcrun devicectl device copy from --device <id> --domain-type appDataContainer --domain-identifier com.example.agents.YOUR_TEAM_ID --source Documents/wakelog --destination <dir>
/// Mac (bench): $TMPDIR/wakelog. No transcripts leave the device; the log is local only.
enum WakeLog {
    static let q = DispatchQueue(label: "wakelog", qos: .utility)
    static let dir: URL = {
        #if os(iOS)
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
        #endif
        let d = base.appendingPathComponent("wakelog", isDirectory: true)
        try? FileManager.default.createDirectory(at: d.appendingPathComponent("wavs"), withIntermediateDirectories: true)
        return d
    }()
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; return f }()
    private static let fmtFile: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss-SSS"; return f }()
    static func stamp(_ d: Date = Date()) -> String { fmt.string(from: d) }
    static func fileStamp(_ d: Date = Date()) -> String { fmtFile.string(from: d) }
    static func line(_ s: String) {
        let l = stamp() + " " + s + "\n"
        q.async {
            let f = dir.appendingPathComponent("wake.log")
            if let h = try? FileHandle(forWritingTo: f) {
                h.seekToEndOfFile(); h.write(Data(l.utf8))
                if h.offsetInFile > 600_000 { try? h.close(); try? FileManager.default.removeItem(at: dir.appendingPathComponent("wake.log.1")); try? FileManager.default.moveItem(at: f, to: dir.appendingPathComponent("wake.log.1")) } else { try? h.close() }
            } else { try? Data(l.utf8).write(to: f) }
        }
    }
    /// Writes (or overwrites) wavs/<name>.wav, then keeps only the newest `keep` files with that prefix.
    static func saveWav(_ x: [Float], name: String, prefix: String, keep: Int) {
        guard !x.isEmpty else { return }
        q.async {
            var d = Data()
            func u32(_ v: UInt32) { var v = v.littleEndian; d.append(Data(bytes: &v, count: 4)) }
            func u16(_ v: UInt16) { var v = v.littleEndian; d.append(Data(bytes: &v, count: 2)) }
            let n = UInt32(x.count * 2)
            d.append("RIFF".data(using: .ascii)!); u32(36 + n); d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
            d.append("data".data(using: .ascii)!); u32(n)
            var pcm = [Int16](); pcm.reserveCapacity(x.count)
            for v in x { pcm.append(Int16(max(-1, min(1, v)) * 32767)) }
            pcm.withUnsafeBytes { d.append(contentsOf: $0) }
            let wd = dir.appendingPathComponent("wavs")
            try? d.write(to: wd.appendingPathComponent(name + ".wav"))
            let all = ((try? FileManager.default.contentsOfDirectory(atPath: wd.path)) ?? []).filter { $0.hasPrefix(prefix) }.sorted()
            if all.count > keep { for f in all.prefix(all.count - keep) { try? FileManager.default.removeItem(at: wd.appendingPathComponent(f)) } }
        }
    }
}


/// voicesend: iOS keeps a backgrounded app alive ~30 s only if it holds a background task. Wraps the transcribe+send of a
/// take and every network post, so a take finished right as the phone locks is still sent.
enum BackgroundGrace {
    #if os(iOS)
    final class Token { var id = UIBackgroundTaskIdentifier.invalid }
    @MainActor static func begin(_ name: String) -> Token {
        let t = Token()
        t.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            WakeLog.line("BGTASK \(name) EXPIRED: iOS ended the extra time")
            if t.id != .invalid { UIApplication.shared.endBackgroundTask(t.id); t.id = .invalid }
        }
        let rem = UIApplication.shared.backgroundTimeRemaining
        WakeLog.line("BGTASK \(name) begin ok=\(t.id != .invalid) state=\(UIApplication.shared.applicationState.rawValue) remaining=\(rem > 9999 ? "inf" : String(format: "%.0f s", rem))")
        return t
    }
    @MainActor static func end(_ t: Token) { if t.id != .invalid { UIApplication.shared.endBackgroundTask(t.id); t.id = .invalid } }
    #endif
    @MainActor static func run<T>(_ name: String, _ body: () async -> T) async -> T {
        #if os(iOS)
        let t = begin(name); defer { end(t) }
        #endif
        return await body()
    }
}

/// voicesend: one JSON entry per wake take, written (with the take's 16 kHz audio) before transcription and closed once the
/// take was delivered / held / dropped on purpose. An entry still open at the next launch is a take that was lost mid-way.
enum TakeJournal {
    struct Entry: Codable { let id: String; let agent: String; let project: String; let wav: String; let at: Double; var state: String; var note: String; var all: [String]? = nil }
    private static let file = WakeLog.dir.appendingPathComponent("takes.json")
    private static func load() -> [Entry] { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] }
    private static func save(_ a: [Entry]) { if let d = try? JSONEncoder().encode(Array(a.suffix(200))) { try? d.write(to: file, options: .atomic) } }
    static func open(agent: Agent, project: String, samples: [Float], all: [Agent]? = nil) -> String {
        let id = WakeLog.fileStamp(), name = "take_" + id
        WakeLog.saveWav(samples, name: name, prefix: "take_", keep: 60)
        WakeLog.q.sync { }                    // the audio file is on disk before we return
        var a = load(); a.append(Entry(id: id, agent: agent.rawValue, project: project, wav: name + ".wav", at: Date().timeIntervalSince1970, state: "open", note: "", all: all?.map(\.rawValue)))
        save(a)
        WakeLog.line(String(format: "TAKE %@ journal open: %.1f s of audio saved (%@), agent %@, thread %@", id, Double(samples.count) / 16000, name + ".wav", agent.name, project))
        return id
    }
    static func close(_ id: String, _ why: String) {
        var a = load()
        if let i = a.firstIndex(where: { $0.id == id }) { a[i].state = "closed"; a[i].note = why; save(a) }
        WakeLog.line("TAKE \(id) journal closed: \(why)")
    }
    static func openEntries(maxAge: TimeInterval) -> [Entry] {
        let now = Date().timeIntervalSince1970
        return load().filter { $0.state == "open" && now - $0.at < maxAge }
    }
}

#if os(macOS)
/// 20261102-macwake: the built-in microphone, found by UID (MicGuard's config.json mic_uid, else BuiltInMicrophoneDevice), else the first
/// built-in-transport input. Never BlackHole / the default input (those carry nothing until VoiceGate opens).
enum MacMic {
    static func deviceID() -> AudioDeviceID? {
        var uids: [String] = []
        if let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/AgentsApp/micguard/config.json"),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let u = o["mic_uid"] as? String { uids.append(u) }
        uids.append("BuiltInMicrophoneDevice")
        for u in uids { if let id = device(forUID: u), hasInput(id) { return id } }
        return allDevices().first { hasInput($0) && transport($0) == kAudioDeviceTransportTypeBuiltIn }
    }
    static func device(forUID uid: String) -> AudioDeviceID? {
        var id = AudioDeviceID(0); var cf = uid as CFString
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let st = withUnsafePointer(to: &cf) { p in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), p, &size, &id) }
        return st == noErr && id != 0 ? id : nil
    }
    static func allDevices() -> [AudioDeviceID] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }
    static func hasInput(_ d: AudioDeviceID) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        return AudioObjectGetPropertyDataSize(d, &a, 0, nil, &size) == noErr && size > 0
    }
    static func transport(_ d: AudioDeviceID) -> UInt32 {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var t = UInt32(0); var size = UInt32(4)
        _ = AudioObjectGetPropertyData(d, &a, 0, nil, &size, &t); return t
    }
    static func name(_ d: AudioDeviceID) -> String {
        var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(d, &a, 0, nil, &size, &cf) == noErr, let s = cf?.takeRetainedValue() else { return "device \(d)" }
        return s as String
    }
}
#endif
