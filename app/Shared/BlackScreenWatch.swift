import SwiftUI
import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
import SystemConfiguration
#endif

/// Event-based black/blank-screen detector (iPhone + Mac). No screenshots are saved or sent.
///
/// v3 (2026-10-22 21:05), after v1 false-flagged every app open (v2 still flagged a slow history load):
/// - Grace: launch, every activation and every probed screen opening (mail, live) get 2.5 s in which frames are NOT judged
///   (the launch screen / app-switcher snapshot / pre-render frames look flat or black). Flat samples taken inside the
///   grace period are ignored entirely.
/// - Blank = combined view state + pixels, after the grace period:
///     A) the window is one flat colour AND no message content is loaded (Store has 0 messages), on 2 samples in a row; or
///     B) the window stays one flat colour for over 2.5 s (confirm samples at +1.3 s / +2.6 s), whatever the state; or
///     C) the root view's onAppear still hasn't fired 2.5 s after launch; or
///   The "Loading messages…" spinner alone is never blank (it isn't a flat frame); a slow history load is only logged.
/// - Main-thread stalls are no longer "black screen": a stall over 3 s is a "freeze" episode; shorter ones are only logged
///   locally. Watchdog gaps (system sleep, App Nap, iOS suspension) reset the clock, and on the Mac stalls only count
///   while the app is frontmost.
/// - Pixel check: the key window rendered to ~32 px (iOS drawHierarchy afterScreenUpdates:false, Mac cacheDisplay), main
///   thread, then analysed off-main. Periodic every 4 s on iPhone and 10 s on Mac (the Mac render costs 10-20 ms on a big chat).
/// - Payloads carry "v": 3. Receivers ignore diag events below it, so earlier false alerts in ntfy history are hidden.
///   On first launch of a new version, delivered "bsw-" notifications, the v1 local log and any open v1 episode are cleared.
///
/// v4 (2026-10-24 13:30), false "Freeze" alerts during app updates / relaunches:
/// - Freeze limit is no longer a flat 3 s from the first moment of a launch. It depends on when the stall began:
///     update window  (first 120 s after the first launch of a new build / reinstall): 25 s
///     cold-launch window (first 60 s after any cold launch):                         25 s
///     activation window  (first 15 s after becoming active / un-hidden):            10 s
///     known heavy main-thread work (beginBusy/endBusy, e.g. mic engine start):       15 s
///     otherwise (steady state):                                                       5 s  (was 3 s)
///   Shorter stalls are logged locally only. A real hang still alerts, in a window too, once it passes that limit.
/// - An episode left open when the app was killed is only reported as "killed or crashed" if the same build relaunches
///   without a clean quit. After an update/reinstall (build identity changed) or a clean quit it is closed as benign:
///   the other device removes its alert instead of showing one.
/// - Simulator builds never publish to ntfy (test runs used to alert the real devices).
/// - Mac: a background launch (`open -g`) is not "frontmost" until the app is actually activated.
final class BlackScreenWatch: @unchecked Sendable {
    static let shared = BlackScreenWatch()
    static let version = 4

    // ---- tunables ----
    private let grace: TimeInterval = 2.5
    private let flatPersist: TimeInterval = 2.5
    private let loadingLimit: TimeInterval = 5          // slow-history note (log only)
    private let freezeThreshold: TimeInterval = 5            // steady state (v3: 3 s, tripped by every launch/activation)
    private let activateFreezeThreshold: TimeInterval = 10   // stall that began < activateWindow after activation
    private let activateWindow: TimeInterval = 15
    private let launchFreezeThreshold: TimeInterval = 25     // stall that began inside the cold-launch / update window
    private let coldLaunchWindow: TimeInterval = 60
    private let updateWindow: TimeInterval = 120             // first launch of a new build (update / reinstall)
    private let busyFreezeThreshold: TimeInterval = 15       // while known heavy main-thread work is running
    private let stallLogThreshold: TimeInterval = 1
    private let tolerance = 10
    private let sampleWidth = 32
    #if os(iOS)
    private let periodic: TimeInterval = 4
    #else
    private let periodic: TimeInterval = 10
    #endif

    // ---- state (only touched on q) ----
    private let q = DispatchQueue(label: "agents.blackscreen", qos: .utility)
    private var started = false
    private var foreground = true
    private var frontmost = true                 // Mac: NSApp.isActive; iOS: same as foreground
    private var phase = "launch"
    private let launchAt = Date()
    private var windowUntil = Date()             // end of the cold-launch / update exclusion window
    private var windowName = "cold launch"
    private var activatedAt = Date.distantPast
    private let busyLock = NSLock()
    private var busy: [String: Date] = [:]       // known heavy main-thread work (busyLock)
    private var build = "?"
    private var anchor = Date()                  // start of the current grace period (launch / activation / open)
    private var lastPong = Date()
    private var lastTick = Date()
    private var pingInFlight = false
    private var maxStall: TimeInterval = 0
    private var rootAppeared = false
    private var transitionTag = ""
    private var visible = Set<String>()
    private var viewing = "-"
    private var msgCount = 0
    private var flatSince: Date?                 // first post-grace flat sample of the current run
    private var flatRun = 0
    private var emptySince: Date?                // first post-grace sample with a chat on screen and 0 messages (log only)
    private var loadNoted = false
    private var lastStats = "-"
    private var episode: Episode?
    private var cachedRequest: URLRequest?
    private var watchdog: DispatchSourceTimer?
    private var timer: Timer?

    // ---- identity (set once on main in start) ----
    private let deviceId: String = {
        if let s = UserDefaults.standard.string(forKey: "bsw.deviceId") { return s }
        let s = UUID().uuidString; UserDefaults.standard.set(s, forKey: "bsw.deviceId"); return s
    }()
    private var deviceShort = "device"
    private var deviceLabel = "device"

    struct Episode: Codable {
        var id: String
        var kind: String          // black-screen | freeze
        var start: Double
        var lastSeen: Double
        var phase: String
        var reason: String
        var visible: String
        var stats: String
        var build: String? = nil  // build identity (buildTag + executable mtime) that opened it
    }

    // MARK: - lifecycle (call from main)

    /// One call, from App.init (main thread). Idempotent.
    func start() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.start() }; return }
        MainActor.assumeIsolated { self.startOnMain() }
    }

    @MainActor private func startOnMain() {
        if started { return }
        started = true
        identify()
        refreshRequest()
        cleanupV1()
        // Update / reinstall / cold-launch exclusion window.
        build = Self.buildIdentity()
        let prevBuild = UserDefaults.standard.string(forKey: "bsw.build")
        let updated = prevBuild != build
        UserDefaults.standard.set(build, forKey: "bsw.build")
        windowName = updated ? "update window (\(prevBuild ?? "first run") -> \(build))" : "cold-launch window"
        windowUntil = launchAt.addingTimeInterval(updated ? updateWindow : coldLaunchWindow)
        let cleanQuit = UserDefaults.standard.bool(forKey: "bsw.cleanQuit")
        UserDefaults.standard.removeObject(forKey: "bsw.cleanQuit")
        if let d = UserDefaults.standard.data(forKey: "bsw.open"), let e = try? JSONDecoder().decode(Episode.self, from: d) {
            UserDefaults.standard.removeObject(forKey: "bsw.open")
            let benign = updated || cleanQuit || e.build != build
            let why = updated || e.build != build ? "app updated/reinstalled while \(e.kind) episode was open - not a freeze"
                    : cleanQuit ? "app quit while \(e.kind) episode was open" : "app relaunched (killed or crashed while \(e.kind))"
            q.async { self.publish(e, state: "ended", recovered: false, ended: why, duration: e.lastSeen - e.start, benign: benign) }
            if benign { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["bsw-\(e.id)"]) }
        }
        #if os(macOS)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            UserDefaults.standard.set(true, forKey: "bsw.cleanQuit")      // installer `quit` / Cmd-Q: not a crash
        }
        #endif
        Self.testHangFromArgs()
        let nc = NotificationCenter.default
        #if os(iOS)
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { self.activated("activate") } }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in self.setForeground(false) }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in self.setForeground(false) }
        #else
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { self.activated("activate") } }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in self.q.async { self.frontmost = false; self.pingInFlight = false } }
        nc.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { self.activated("activate") } }
        nc.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { _ in self.setForeground(false) }
        #endif
        activated("launch")
        let t = Timer(timeInterval: periodic, repeats: true) { _ in MainActor.assumeIsolated { self.sample("periodic") } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let w = DispatchSource.makeTimerSource(queue: q)
        w.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
        w.setEventHandler { [weak self] in self?.tick() }
        w.resume()
        watchdog = w
        log("v\(Self.version) started on \(deviceLabel) build \(build); \(windowName) until +\(Int(windowUntil.timeIntervalSince(launchAt)))s")
    }

    /// v1 false alerts: clear delivered/pending "bsw-" notifications, the v1 log and any open v1 episode, once.
    @MainActor private func cleanupV1() {
        guard UserDefaults.standard.integer(forKey: "bsw.cleaned") < Self.version else { return }
        UserDefaults.standard.set(Self.version, forKey: "bsw.cleaned")
        UserDefaults.standard.removeObject(forKey: "bsw.open")
        let c = UNUserNotificationCenter.current()
        c.getDeliveredNotifications { ns in
            let ids = ns.map(\.request.identifier).filter { $0.hasPrefix("bsw-") }
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
        }
        c.getPendingNotificationRequests { rs in
            let ids = rs.map(\.identifier).filter { $0.hasPrefix("bsw-") }
            if !ids.isEmpty { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids) }
        }
        q.async { if let u = Self.logURL() { try? FileManager.default.removeItem(at: u) } }
    }

    /// Root / LiveView / mail probes.
    func appeared(_ tag: String) {
        q.async {
            self.visible.insert(tag)
            if tag == "root" { self.rootAppeared = true } else { self.startGrace("open:" + tag, Date()); self.transitionTag = tag }
            self.evaluate(Date())
        }
        guard tag != "root" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + grace + 0.1) { MainActor.assumeIsolated { self.sample("open:" + tag) } }
    }
    func disappeared(_ tag: String) { q.async { self.visible.remove(tag) } }

    /// q only: a new grace period; anything judged before it is forgotten.
    private func startGrace(_ p: String, _ now: Date) {
        phase = p; anchor = now
        flatSince = nil; flatRun = 0; emptySince = nil; loadNoted = false
    }

    @MainActor private func activated(_ p: String) {
        let now = Date()
        #if os(macOS)
        let front = p == "launch" ? NSApplication.shared.isActive : true   // `open -g` background launch
        #else
        let front = true
        #endif
        q.async {
            self.foreground = true; self.frontmost = front
            if p != "launch" { self.activatedAt = now }
            self.lastPong = now; self.lastTick = now; self.pingInFlight = false; self.maxStall = 0
            self.startGrace(p, now)
        }
        refreshRequest()
        // first judged sample right after the grace period, then the B/D confirmation window
        for d in [grace + 0.1, grace + 1.4, grace + 2.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { MainActor.assumeIsolated { self.sample(p) } }
        }
    }

    private func setForeground(_ fg: Bool) { q.async { self.foreground = fg; if !fg { self.pingInFlight = false; self.evaluate(Date()) } } }

    // MARK: - watchdog (q)

    private func tick() {
        let now = Date()
        // Timer gap (system sleep, App Nap, iOS suspension): not a hang. Restart the stall clock.
        if now.timeIntervalSince(lastTick) > 1.5 { lastPong = now; pingInFlight = false }
        lastTick = now
        if foreground && frontmost && !pingInFlight {
            pingInFlight = true
            let sent = now
            DispatchQueue.main.async { let t = Date(); self.q.async { self.pong(sent: sent, at: t) } }
        }
        evaluate(now)
    }

    private func pong(sent: Date, at t: Date) {
        let stall = t.timeIntervalSince(sent)
        let (limit, why) = freezeLimit(stalledSince: sent)
        if stall > stallLogThreshold && stall <= limit && foreground {
            log(String(format: "main-thread stall %.1fs (%@, %.1fs after %@; limit %.0fs: %@) - logged only", stall, phase, sent.timeIntervalSince(anchor), phase, limit, why))
        }
        lastPong = t; pingInFlight = false
    }

    /// q: freeze limit for a stall that began at `start` (see v4 notes). Only these known windows raise it.
    private func freezeLimit(stalledSince start: Date) -> (TimeInterval, String) {
        var t = freezeThreshold, why = "steady state"
        if start < windowUntil { t = launchFreezeThreshold; why = windowName }
        else if start.timeIntervalSince(activatedAt) < activateWindow { t = activateFreezeThreshold; why = "activation window" }
        busyLock.lock(); let b = busy.keys.sorted().joined(separator: ","); busyLock.unlock()
        if !b.isEmpty && t < busyFreezeThreshold { t = busyFreezeThreshold; why = "known busy: " + b }
        return (t, why)
    }

    /// Mark known heavy main-thread work (any thread). The freeze limit is busyFreezeThreshold until endBusy.
    func beginBusy(_ reason: String) { busyLock.lock(); busy[reason] = Date(); busyLock.unlock() }
    func endBusy(_ reason: String) { busyLock.lock(); busy[reason] = nil; busyLock.unlock() }

    static func buildIdentity() -> String {
        let tag = UserDefaults.standard.string(forKey: "buildTag") ?? (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")
        var m = 0
        if let u = Bundle.main.executableURL, let d = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date { m = Int(d.timeIntervalSince1970) }
        return "\(tag)@\(m)"
    }

    /// Test hook: `--bsw-test-hang <delay s> <duration s>` blocks the main thread once (real-hang detection check).
    private static func testHangFromArgs() {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--bsw-test-hang"), i + 2 < a.count, let d = Double(a[i + 1]), let h = Double(a[i + 2]) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { NSLog("[BlackScreen] test hang %.0fs", h); Thread.sleep(forTimeInterval: h) }
    }

    // MARK: - sampling (main: view state + ~32 px render; q: analyse)

    @MainActor private func sample(_ p: String) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let fg = isForeground()
        let st = Store.shared
        let v = st.viewing.map { "\($0)" } ?? "home"
        let chatOnScreen = st.viewing != nil
        let n = st.msgs.values.reduce(0) { $0 + $1.count }
        if !fg { q.async { self.foreground = false; self.viewing = v; self.evaluate(Date()) }; return }
        refreshRequest()
        let shot = capture()
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let at = Date()
        q.async {
            self.foreground = true
            self.viewing = v; self.msgCount = n
            let inGrace = at.timeIntervalSince(self.anchor) < self.grace
            // D: chat on screen, still no messages after the grace period
            if !inGrace && chatOnScreen && n == 0 { if self.emptySince == nil { self.emptySince = at } } else { self.emptySince = nil }
            guard let (img, bg) = shot, let s = Self.analyze(img, background: bg, tolerance: self.tolerance) else { self.evaluate(at); return }
            self.lastStats = s.desc + String(format: " %.1fms, %d msgs", ms, n)
            if inGrace || !s.uniform || self.visible.contains("live") {
                self.flatSince = nil; self.flatRun = 0
            } else {
                if self.flatSince == nil {
                    self.flatSince = at
                    // confirm quickly instead of waiting for the next periodic sample
                    for d in [1.3, 2.6] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { MainActor.assumeIsolated { self.sample("confirm") } } }
                }
                self.flatRun += 1
            }
            self.evaluate(at)
        }
    }

    @MainActor private func isForeground() -> Bool {
        #if os(iOS)
        return UIApplication.shared.applicationState == .active
        #else
        return !NSApp.isHidden && targetWindow() != nil
        #endif
    }

    #if os(iOS)
    @MainActor private func capture() -> (CGImage, CGColor)? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.activationState == .foregroundActive }
        guard let w = scenes.flatMap(\.windows).first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first,
              w.bounds.width > 10, w.bounds.height > 10 else { return nil }
        let size = CGSize(width: CGFloat(sampleWidth), height: (CGFloat(sampleWidth) * w.bounds.height / w.bounds.width).rounded())
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
        var ok = false
        let img = UIGraphicsImageRenderer(size: size, format: f).image { _ in
            ok = w.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: false)
        }
        guard ok, let cg = img.cgImage else { return nil }
        return (cg, UIColor.black.cgColor)
    }
    #else
    @MainActor private func targetWindow() -> NSWindow? {
        let ok: (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && $0.contentView != nil && $0.frame.width > 200 }
        if let k = NSApp.keyWindow, ok(k) { return k }
        if let m = NSApp.mainWindow, ok(m) { return m }
        return NSApp.windows.first(where: ok)
    }
    @MainActor private func capture() -> (CGImage, CGColor)? {
        guard let w = targetWindow(), let v = w.contentView else { return nil }
        let b = v.bounds
        guard b.width > 10, b.height > 10 else { return nil }
        let pw = sampleWidth, ph = max(8, Int((CGFloat(sampleWidth) * b.height / b.width).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = b.size                         // points -> 32 px: cacheDisplay renders scaled down, cheap
        v.cacheDisplay(in: b, to: rep)
        guard let cg = rep.cgImage else { return nil }
        var bg = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        w.effectiveAppearance.performAsCurrentDrawingAppearance {
            bg = (w.backgroundColor.usingColorSpace(.deviceRGB) ?? .black).cgColor
        }
        return (cg, bg)
    }
    #endif

    struct Stats { let uniform: Bool; let fraction: Double; let nearBlack: Double; let dominant: String; var desc: String {
        String(format: "%@ %.1f%% flat, %.1f%% near-black", dominant, fraction * 100, nearBlack * 100) } }

    /// Pure function, any thread. ~1-2k pixels: well under 1 ms.
    static func analyze(_ img: CGImage, background: CGColor, tolerance: Int) -> Stats? {
        let w = img.width, h = img.height
        guard w > 0, h > 0, w * h <= 64 * 256 else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = buf.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            let r = CGRect(x: 0, y: 0, width: w, height: h)
            ctx.setFillColor(background); ctx.fill(r)      // transparent = what the window shows behind the content
            ctx.draw(img, in: r)
            return true
        }
        guard drawn else { return nil }
        let n = w * h
        var hist = [Int](repeating: 0, count: 4096)
        var dark = 0
        for i in 0..<n {
            let r = Int(buf[i * 4]), g = Int(buf[i * 4 + 1]), b = Int(buf[i * 4 + 2])
            hist[(r >> 4) << 8 | (g >> 4) << 4 | (b >> 4)] += 1
            if (r * 299 + g * 587 + b * 114) / 1000 < 16 { dark += 1 }
        }
        let key = hist.indices.max { hist[$0] < hist[$1] } ?? 0
        var sr = 0, sg = 0, sb = 0, c = 0
        for i in 0..<n {
            let r = Int(buf[i * 4]), g = Int(buf[i * 4 + 1]), b = Int(buf[i * 4 + 2])
            if (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4) == key { sr += r; sg += g; sb += b; c += 1 }
        }
        guard c > 0 else { return nil }
        let mr = sr / c, mg = sg / c, mb = sb / c
        var near = 0
        for i in 0..<n where abs(Int(buf[i * 4]) - mr) <= tolerance && abs(Int(buf[i * 4 + 1]) - mg) <= tolerance && abs(Int(buf[i * 4 + 2]) - mb) <= tolerance { near += 1 }
        let frac = Double(near) / Double(n)
        return Stats(uniform: frac >= 0.985, fraction: frac, nearBlack: Double(dark) / Double(n), dominant: String(format: "#%02x%02x%02x", mr, mg, mb))
    }

    // MARK: - episodes (q)

    private func evaluate(_ now: Date) {
        guard foreground else {
            if let e = episode { close(e, now, recovered: false, ended: "app left the foreground") }
            flatSince = nil; flatRun = 0; emptySince = nil
            return
        }
        var reasons: [String] = []
        var blank = false
        if let f = flatSince {
            if flatRun >= 2 && msgCount == 0 { reasons.append("flat frame and no messages " + lastStats); blank = true }          // A
            else if flatRun >= 2 && now.timeIntervalSince(f) >= flatPersist { reasons.append(String(format: "flat frame for %.1fs ", now.timeIntervalSince(f)) + lastStats); blank = true }   // B
        }
        if !rootAppeared && now.timeIntervalSince(launchAt) > grace { reasons.append("root onAppear not fired"); blank = true }   // C
        if emptySince != nil, !loadNoted, now.timeIntervalSince(anchor) >= loadingLimit {
            loadNoted = true
            log(String(format: "history still loading %.1fs after %@ (spinner showing) - logged only", now.timeIntervalSince(anchor), phase))
        }
        let (limit, why) = freezeLimit(stalledSince: lastPong)
        let blocked = frontmost && pingInFlight && now.timeIntervalSince(lastPong) > limit
        if blocked { reasons.append(String(format: "main thread blocked %.1fs (limit %.0fs: %@)", now.timeIntervalSince(lastPong), limit, why)) }
        let vis = "\(viewing) [\(visible.sorted().joined(separator: ","))]"
        if reasons.isEmpty {
            if let e = episode { close(e, now, recovered: true, ended: nil) }
            return
        }
        if var e = episode {
            e.lastSeen = now.timeIntervalSince1970
            if !e.reason.contains(reasons[0].prefix(12)) && e.reason.count < 300 { e.reason += "; " + reasons.joined(separator: "; ") }
            episode = e
            return
        }
        let kind = blank ? "black-screen" : "freeze"
        let start = blank ? (flatSince ?? emptySince ?? now) : lastPong
        let e = Episode(id: String(UUID().uuidString.prefix(8)).lowercased(), kind: kind, start: start.timeIntervalSince1970,
                        lastSeen: now.timeIntervalSince1970, phase: phase, reason: reasons.joined(separator: "; "), visible: vis, stats: lastStats, build: build)
        episode = e
        if let d = try? JSONEncoder().encode(e) { UserDefaults.standard.set(d, forKey: "bsw.open") }
        publish(e, state: "start", recovered: nil, ended: nil, duration: now.timeIntervalSince(start))
    }

    private func close(_ e: Episode, _ now: Date, recovered: Bool, ended: String?) {
        episode = nil
        UserDefaults.standard.removeObject(forKey: "bsw.open")
        let dur = now.timeIntervalSince1970 - e.start
        publish(e, state: recovered ? "recovered" : "ended", recovered: recovered, ended: ended, duration: dur)
        let what = e.kind == "freeze" ? "Freeze" : "Black screen"
        Self.notify(id: "bsw-\(e.id)", title: "\(what) on this \(deviceShort)",
                    body: "\(what) at \(Self.clock(e.start)) " + (recovered ? String(format: "(recovered after %.1fs)", dur) : String(format: "(ended after %.1fs: %@)", dur, ended ?? "")))
    }

    // MARK: - publish / log (q)

    private func publish(_ e: Episode, state: String, recovered: Bool?, ended: String?, duration: Double, benign: Bool = false) {
        var o: [String: Any] = [
            "v": Self.version, "type": e.kind, "state": state, "episode": e.id,
            "device": deviceLabel, "device_short": deviceShort, "device_id": deviceId,
            "at": Self.iso(e.start), "now": Self.iso(Date().timeIntervalSince1970),
            "phase": e.phase, "reason": e.reason, "visible": e.visible, "sample": e.stats,
            "mem_mb": Self.footprintMB(),
        ]
        if state == "start" { o["durationSoFar"] = (duration * 10).rounded() / 10 } else { o["duration"] = (duration * 10).rounded() / 10 }
        if let recovered { o["recovered"] = recovered }
        if let ended { o["ended"] = ended }
        if benign { o["benign"] = true }
        guard let body = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        log("\(state) " + String(decoding: body, as: UTF8.self))
        send(body, attempt: 0)
    }

    private func send(_ body: Data, attempt: Int) {
        #if targetEnvironment(simulator)
        if attempt == 0 { log("simulator: not published to ntfy") }
        return
        #endif
        guard var req = cachedRequest else {
            if attempt < 3 { q.asyncAfter(deadline: .now() + 3) { self.send(body, attempt: attempt + 1) } }
            return
        }
        req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
        req.setValue("black-screen", forHTTPHeaderField: "Title"); req.setValue("robot,diag", forHTTPHeaderField: "Tags")
        URLSession.shared.dataTask(with: req) { _, resp, err in
            let ok = err == nil && (resp as? HTTPURLResponse)?.statusCode == 200
            if !ok && attempt < 3 { self.q.asyncAfter(deadline: .now() + 3) { self.send(body, attempt: attempt + 1) } }
        }.resume()
    }

    /// Same request Store.request builds (current tunnel base from sweep + bearer token). Store.request is private and
    /// main-actor, so it is mirrored here and cached, which also lets a publish go out while the main thread is stuck.
    private func refreshRequest() {
        let base = UserDefaults.standard.string(forKey: "ntfyBase") ?? defaultBase
        guard let u = URL(string: base + "/\(groupTopic)") else { return }
        var r = URLRequest(url: u)
        r.setValue("Bearer \(ntfyToken)", forHTTPHeaderField: "Authorization")
        q.async { self.cachedRequest = r }
    }

    private func log(_ s: String) {
        NSLog("[BlackScreen] %@", s)
        let line = "\(Self.iso(Date().timeIntervalSince1970)) \(s)\n"
        q.async {
            guard let url = Self.logURL() else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
            else { try? Data(line.utf8).write(to: url) }
        }
    }

    private static func logURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("blackscreen.log")
    }

    // MARK: - other device's events (call from Store.ingest for robot,diag on example-group)

    func ingestRemote(_ text: String, live: Bool) {
        guard let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = o["type"] as? String, type == "black-screen" || type == "freeze",
              let id = o["episode"] as? String, (o["device_id"] as? String) != deviceId,
              (o["v"] as? Int ?? 1) >= Self.version else { return }                 // v1 alerts were false positives: hidden
        let at = (o["at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
        guard live || Date().timeIntervalSince(at) < 600 else { return }          // don't replay old history at launch
        if o["benign"] as? Bool == true {                                          // update/quit, not a freeze: withdraw the alert
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["bsw-\(id)"]); return
        }
        let dev = o["device_short"] as? String ?? "other device"
        let what = type == "freeze" ? "Freeze" : "Black screen"
        let state = o["state"] as? String ?? "start"
        let tail: String
        if state == "start" { tail = String(format: "(still %@, %.1fs so far)", type == "freeze" ? "frozen" : "black", o["durationSoFar"] as? Double ?? 0) }
        else if state == "recovered" { tail = String(format: "(recovered after %.1fs)", o["duration"] as? Double ?? 0) }
        else { tail = String(format: "(ended after %.1fs: %@)", o["duration"] as? Double ?? 0, o["ended"] as? String ?? "") }
        Self.notify(id: "bsw-\(id)", title: "\(what) on \(dev)", body: "\(what) on \(dev) at \(Self.clock(at.timeIntervalSince1970)) \(tail)")
    }

    // MARK: - helpers

    private static func notify(id: String, title: String, body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.threadIdentifier = "diag"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))   // same id: recovery replaces start
    }
    private static func iso(_ t: Double) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; f.timeZone = .current
        return f.string(from: Date(timeIntervalSince1970: t))
    }
    private static func clock(_ t: Double) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: Date(timeIntervalSince1970: t))
    }
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10 : -1
    }
    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var b = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &b, &size, nil, 0) == 0 else { return "?" }
        return String(cString: b)
    }

    @MainActor private func identify() {
        #if os(iOS)
        var u = utsname(); uname(&u)
        let model = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        deviceShort = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        deviceLabel = "\(deviceShort) \(model) \"\(UIDevice.current.name)\" iOS \(UIDevice.current.systemVersion)"
        #else
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        deviceShort = "Mac"
        deviceLabel = "Mac \(Self.sysctlString("hw.model")) \"\(name)\" macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
    }
}

/// Invisible probe: `.background(BlackScreenProbe("root"))` on the root view, `BlackScreenProbe("live")` on LiveView.
struct BlackScreenProbe: View {
    let tag: String
    init(_ tag: String) { self.tag = tag }
    var body: some View {
        Color.clear.frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            .onAppear { BlackScreenWatch.shared.appeared(tag) }
            .onDisappear { BlackScreenWatch.shared.disappeared(tag) }
    }
}
