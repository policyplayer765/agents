import SwiftUI
import AVFoundation
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import BackgroundTasks
#endif

@main
struct AgentsApp: App {
    @Environment(\.scenePhase) private var phase
    init() {
        // Build tag (readable from the device prefs): features in this build.
        UserDefaults.standard.set("20261206 memory-live", forKey: "buildTag")
        LaunchTiming.mark("app_init")
        TooEarly.maybeSelfTest()
        #if os(macOS)
        // 20261102-macwake: one-time, the Mac app answers wake words again (own built-in-mic capture, independent of the phone);
        // supersedes the 2026-10-22 "Mac off" default. Settings can still turn it off afterwards.
        if !UserDefaults.standard.bool(forKey: "wakeMacOnApplied2") {
            UserDefaults.standard.set(true, forKey: "wakeOn"); UserDefaults.standard.set(true, forKey: "wakeMacOnApplied2")
        }
        #endif
        #if os(macOS)
        if let i = CommandLine.arguments.firstIndex(of: "--render-md"), CommandLine.arguments.count > i + 2 {
            let src = (try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8)) ?? ""
            let compact = CommandLine.arguments.contains("--activity")
            let ag = CommandLine.arguments.firstIndex(of: "--agent").flatMap { CommandLine.arguments.indices.contains($0 + 1) ? Agent(rawValue: CommandLine.arguments[$0 + 1]) : nil } ?? .claude
            let v = Blocks(text: src, color: ag.color, compact: compact, agent: ag).font(compact ? .body : bodyFont).padding(14).frame(width: 640, alignment: .leading)
                .background(Color.white).environment(\.colorScheme, .light)
            let r = ImageRenderer(content: v); r.scale = 2
            if let img = r.nsImage, let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 2]))
            }
            exit(0)
        }
        #endif
        #if os(macOS)
        if CommandLine.arguments.contains("--dictation-bench") {
            print("DICTATION\n" + DictationBurst.bench()); fflush(stdout); exit(0)
        }
        #endif
        if CommandLine.arguments.contains("--dump-feed") {      // debug: print the group feed (read-only)
            Task { @MainActor in
                let st = Store.shared
                await st.discover(); await st.fetch(since: "all", live: false)
                let since = Date().addingTimeInterval(-Double(CommandLine.arguments.last.flatMap(Double.init) ?? 3600))
                for item in Item.build(st, agents: Agent.allCases, mail: true) {
                    if case .msg(let m, let a) = item, m.time > since, m.kind == .user {
                        print(m.time.formatted(date: .omitted, time: .standard), "USER", a.name, m.fromApp ? "app" : "echo", m.text.prefix(60).replacingOccurrences(of: "\n", with: " "))
                    }
                }
                fflush(stdout); exit(0)
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--tts-bench") {   // debug: listen N s for read-aloud audio, muted
            let secs = Double(CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "60") ?? 60
            Voice.shared.bench = true
            Speaker.shared.benchForce = true; Speaker.shared.benchVolume = 0
            Speaker.shared.onPlay = { m, id, dur in
                print(String(format: "TTS played %@ agent=%@ voice=%@ part %d/%d base speed %.2f, %.1f s audio, %.1f s after publish", id, m?.agent ?? "?", m?.voice ?? "?", m?.part ?? 0, m?.parts ?? 0, m?.speed ?? 0, dur, Date().timeIntervalSince1970 - (m?.at ?? 0))); fflush(stdout)
            }
            Task { @MainActor in Store.shared.start(); print("TTS listening \(Int(secs)) s"); fflush(stdout); try? await Task.sleep(for: .seconds(secs)); print("TTS done"); fflush(stdout); exit(0) }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--stop-bench") {
            let dir = CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "Documents"
            Voice.shared.bench = true
            Task { @MainActor in let d = dir.hasPrefix("/") ? dir : NSHomeDirectory() + "/" + dir; let r = await Voice.shared.stopBench(d); print("STOP\n" + r); NSLog("STOPBENCH %@", r); fflush(stdout); exit(0) }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--speak-live") {    // real mic + speakers, read-aloud forced on (not saved), nothing sent
            let secs = Double(CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "60") ?? 60
            Voice.shared.bench = true
            Speaker.shared.benchForce = true
            Speaker.shared.onPlay = { m, id, dur in print(String(format: "LIVE playing %@ %@ voice=%@ %.1f s", id, m?.agent ?? "?", m?.voice ?? "?", dur)); fflush(stdout) }
            Speaker.shared.onEnd = { id, voice in print("LIVE \(voice ? "STOPPED BY VOICE" : "finished") \(id)"); fflush(stdout) }
            Voice.shared.stopLog = { print("LIVE " + $0); fflush(stdout) }
            Task { @MainActor in Voice.shared.warmUp(); Store.shared.start(); Voice.shared.arbiter.publish = { _ in }; print("LIVE listening \(Int(secs)) s"); fflush(stdout); try? await Task.sleep(for: .seconds(secs)); print("LIVE done"); fflush(stdout); exit(0) }
        }
        if GroupFixtures.state == nil { Notifier.setup() }
        if GroupFixtures.state == nil { BlackScreenWatch.shared.start() }      // (not in --demo-group fixtures) black/blank-screen + launch-freeze detector (robot,diag on example-group)
        // Debug: --live-bench <seconds> [snapshot.png] [--live-input '<json>'] : headless Live view measurement.
        if let i = CommandLine.arguments.firstIndex(of: "--live-bench") {
            let args = CommandLine.arguments
            let secs = Double(args.indices.contains(i + 1) ? args[i + 1] : "10") ?? 10
            let snap = args.indices.contains(i + 2) && !args[i + 2].hasPrefix("--") ? args[i + 2] : nil
            let inp = args.firstIndex(of: "--live-input").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            Task { @MainActor in
                let s = LiveSession()
                if let inp, let o = try? JSONSerialization.jsonObject(with: Data(inp.utf8)) as? [String: Any] {
                    s.start(); try? await Task.sleep(for: .seconds(3))
                    print("LIVE " + (await s.benchInput(o))); s.stop()
                }
                print("LIVE " + (await s.bench(seconds: secs, snap: snap))); fflush(stdout); exit(0)
            }
        } else
        if let i = CommandLine.arguments.firstIndex(of: "--wake-bench") {
            let files = Array(CommandLine.arguments[(i + 1)...].prefix { !$0.hasPrefix("--") })
            Voice.shared.bench = true
            Task { @MainActor in let r = await Voice.shared.wakeBench(files); print("WAKE\n" + r); NSLog("WAKEBENCH %@", r); fflush(stdout); exit(0) }
        } else
        if let i = CommandLine.arguments.firstIndex(of: "--long-bench"), CommandLine.arguments.count > i + 2 {
            let mode = CommandLine.arguments[i + 1], files = Array(CommandLine.arguments[(i + 2)...].prefix { !$0.hasPrefix("--") })
            Voice.shared.bench = true
            Task { @MainActor in let r = await Voice.shared.longBench(mode, files); try? ("LONG\n" + r + "\n").write(toFile: "/tmp/longbench_\(mode).txt", atomically: true, encoding: .utf8); NSLog("LONGBENCH %@", r); exit(0) }
        } else
        if CommandLine.arguments.contains("--qa-longtap") {
            #if os(macOS)
            Voice.shared.bench = true
            Task { @MainActor in
                let r = await Voice.shared.qaLongTap()
                print("LONGTAP\n" + r)
                fflush(stdout)
                try? r.write(toFile: "/tmp/qa-longtap.txt", atomically: true, encoding: .utf8)
                exit(r.contains("FAIL") ? 1 : 0)
            }
            #else
            print("LONGTAP SKIP (macOS only)")
            exit(0)
            #endif
        } else
        if CommandLine.arguments.contains("--qa-slashsend") {
            let rows = MainActor.assumeIsolated { Store.slashSendSelfTest() }
            let fail = rows.filter { !$0.1 }
            let lines: [String] = rows.map { r in (r.1 ? "PASS " : "FAIL ") + r.0 }
            let tail: String = fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"
            print("SLASHSEND\n" + lines.joined(separator: "\n") + "\n" + tail)
            fflush(stdout)
            exit(fail.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--qa-allagents") {
            let rows = MainActor.assumeIsolated { Store.allAgentsSelfTest() }
            let fail = rows.filter { !$0.1 }
            print("ALLAGENTS\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
            fflush(stdout)
            exit(fail.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--qa-dupsend") {
            let rows = WakeArbiter.dupsendSelfTest()
            let fail = rows.filter { !$0.1 }
            let out = rows.map { ($0.1 ? "PASS" : "FAIL") + " " + $0.0 }.joined(separator: "\n")
            print("DUPSEND\n" + out + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
            fflush(stdout)
            exit(fail.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--claim-bench") {
            Voice.shared.bench = true
            Task { @MainActor in let r = await Voice.shared.claimBench(); print("CLAIM\n" + r); NSLog("CLAIMBENCH %@", r); fflush(stdout); exit(0) }
        } else
        if CommandLine.arguments.contains("--mic-bench") {
            Task { @MainActor in try? await Task.sleep(for: .seconds(2)); let r = await Voice.shared.bench(); print("BENCH " + r); fflush(stdout); exit(0) }
        }
        if CommandLine.arguments.contains("--qa-filerefs") {
            let fail = FileRefs.selfTest()
            if fail.isEmpty { print("FILEREFS\nPASS all"); fflush(stdout); exit(0) }
            print("FILEREFS\nFAIL\n" + fail.joined(separator: "\n")); fflush(stdout); exit(1)
        }
        if CommandLine.arguments.contains("--qa-nightwindow") {
            let fail = NightMode.windowSelfTest()
            if fail.isEmpty { print("NIGHTWINDOW\nPASS all"); fflush(stdout); exit(0) }
            print("NIGHTWINDOW\nFAIL\n" + fail.joined(separator: "\n")); fflush(stdout); exit(1)
        }
        if CommandLine.arguments.contains("--qa-runtimer") {
            let rows = RegressionGate.selfTest()
            let fail = rows.filter { !$0.1 }
            print("RUNTIMER\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
            fflush(stdout)
            exit(fail.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--qa-sendnow") {
            let rows = MainActor.assumeIsolated { Store.sendNowSelfTest() }
            let fail = rows.filter { !$0.1 }
            print("SENDNOW\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
            fflush(stdout)
            exit(fail.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--qa-voicecancel") {
            Task { @MainActor in
                let rows = await Voice.cancelSelfTest()
                let fail = rows.filter { !$0.1 }
                print("VOICECANCEL\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
                fflush(stdout)
                exit(fail.isEmpty ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--qa-audio") {
            // Before onAppear/refreshStandby: default-off so launch is the music-safe path.
            UserDefaults.standard.set(false, forKey: "wakeOn")
            Task { @MainActor in
                func snapshot() -> (Int, Int, Bool) {
                    #if os(iOS)
                    (Voice.shared.audio.sessionTouches, Voice.shared.audio.engineStarts, Voice.shared.audio.running)
                    #else
                    (0, Voice.shared.audio.engineStarts, Voice.shared.audio.running)
                    #endif
                }
                // Launch + scene-active + the 300 ms standby delay + the 1 s engine health check.
                try? await Task.sleep(for: .seconds(2))
                let (t0, s0, r0) = snapshot()
                Voice.shared.foreground = false
                Voice.shared.refreshStandby()
                try? await Task.sleep(for: .milliseconds(400))
                let (t1, s1, r1) = snapshot()
                Voice.shared.foreground = true
                Voice.shared.refreshStandby()
                try? await Task.sleep(for: .seconds(2))
                let (t2, s2, r2) = snapshot()
                let offOK = t0 == 0 && s0 == 0 && !r0 && t1 == 0 && s1 == 0 && !r1 && t2 == 0 && s2 == 0 && !r2
                UserDefaults.standard.set(true, forKey: "wakeOn")
                Voice.shared.foreground = true
                Voice.shared.refreshStandby()
                try? await Task.sleep(for: .seconds(2))
                let (t3, s3, r3) = snapshot()
                let granted = AVAudioApplication.shared.recordPermission == .granted
                #if targetEnvironment(simulator)
                let onOK = granted ? (t3 > t2) : true     // the Simulator has no real mic input, so the engine itself may not start: the session being taken is the signal
                #else
                let onOK = granted ? (t3 > t2 && s3 > s2 && r3) : true
                #endif
                let onNote = granted ? String(format: "started touches=%d starts=%d running=%@", t3, s3, r3 ? "yes" : "no")
                                      : "skipped (no mic permission)"
                let ok = offOK && onOK
                let line = String(format: "QA-AUDIO %@ off launch %d/%d/%@; background %d/%d/%@; foreground %d/%d/%@; on %@",
                                  ok ? "PASS" : "FAIL", t0, s0, r0 ? "yes" : "no", t1, s1, r1 ? "yes" : "no", t2, s2, r2 ? "yes" : "no", onNote)
                print(line); NSLog("%@", line); fflush(stdout)
                exit(ok ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--qa-sender") {
            let rows = MainActor.assumeIsolated { Item.senderSelfTest() }
            let fail = rows.filter { !$0.1 }
            print("SENDER\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
            fflush(stdout)
            exit(fail.isEmpty ? 0 : 1)
        }
        if CommandLine.arguments.contains("--qa-manualsend") {
            Task { @MainActor in
                let rows = await Voice.manualSendSelfTest()
                let fail = rows.filter { !$0.1 }
                print("MANUALSEND\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
                fflush(stdout)
                exit(fail.isEmpty ? 0 : 1)
            }
        }
        if CommandLine.arguments.contains("--qa-copytext") {
            Task { @MainActor in
                let rows = await TextCopy.selfTest()
                let fail = rows.filter { !$0.1 }
                print("COPYTEXT\n" + rows.map { ($0.1 ? "PASS " : "FAIL ") + $0.0 }.joined(separator: "\n") + "\n" + (fail.isEmpty ? "PASS all \(rows.count)" : "FAIL \(fail.count)/\(rows.count)"))
                fflush(stdout)
                exit(fail.isEmpty ? 0 : 1)
            }
        }
        if GroupFixtures.state == nil { Task { @MainActor in Voice.shared.warmUp() } }   // load + prewarm Whisper in the background at launch
        #if os(iOS)
        BG.register()
        #endif
    }
    var body: some Scene {
        WindowGroup("") {
            RootWithNight()
        }
        .onChange(of: phase) {
            NightMode.shared.recompute()
            guard GroupFixtures.state == nil else { return }
            LaunchTiming.mark("phase_" + "\(phase)", once: false)
            if phase == .active {
                LaunchTiming.lastActiveAt = Date()
                Voice.shared.warmUp(); Task { await Updates.shared.catchUp() }; Store.shared.querySubagents(); Store.shared.reconnectLive("foreground"); Store.shared.resumeOutbox("foreground"); Voice.shared.recoverTakes()
            }   // re-warm if iOS evicted it (no-op when loaded); catch up the Updates feed
            Store.shared.active = phase == .active
            if phase == .active { Store.shared.markReadIfViewing() } else { Store.shared.updateBadge() }
            #if os(iOS)
            Voice.shared.foreground = phase == .active
            #else
            Voice.shared.foreground = phase != .background          // Mac: keeps listening while the app is open, even behind other windows
            #endif
            if !Voice.shared.foreground && Voice.shared.recording { Voice.shared.cancel() }   // never keep the mic open in the background
            Voice.shared.refreshStandby()     // standby only while active with a chat on screen
            #if os(iOS)
            if phase == .background { BG.schedule(); Store.shared.saveSnapshotNow() }
            #endif
        }
    }
}

#if os(iOS)
/// Background refresh: iOS wakes the app now and then to poll ntfy and post local notifications.
enum BG {
    static let id = "com.example.agents.refresh"
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
            schedule()
            let t = Task { @MainActor in
                await Store.shared.poll()
                Store.shared.updateBadge()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { t.cancel() }
        }
    }
    static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: id)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }
}
#endif


struct RootWithNight: View {
    @ObservedObject var night = NightMode.shared
    var body: some View {
        RootTabs()
            .fileRefHost()                                   // agentsfile:// links anywhere -> FileViewer (2026-11-19)
            .filesHost()                                     // read-only project file browser (chat "…" menu -> Project files)
            .background(BlackScreenProbe("root"))
            .preferredColorScheme(night.isActive ? .dark : nil)
            #if os(iOS)
            .sheet(isPresented: .constant(CommandLine.arguments.contains("--demo-settings"))) { NavigationStack { FiltersView() } }     // preview shots only
            #endif
            .onAppear {
                night.start()
                if let s = GroupFixtures.state { GroupFixtures.load(s); return }   // fixtures: no network, nothing published
                Store.shared.start(); Voice.shared.refreshStandby(); Store.shared.mailgateSelfTestIfRequested(); Task { await Enforcer.shared.catchUp() }
            }
    }
}
