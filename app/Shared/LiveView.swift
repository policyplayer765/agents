import SwiftUI
import ImageIO
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Empire · Live: the PC's Empire window streamed by scripts\agents\screen_view.py through a cloudflared tunnel.
/// View: WS {url}/ws?k=&win=3, binary [4-byte BE header len][JSON header][JPEG], "ack" after each drawn frame.
/// Control: WS {url}/input?k=&c=, JSON events with x,y in 0-1 of the image. Pinch/pan are local only (never sent).
let screenSweepURL = "https://ntfy.sh/example-config-TOPIC/json?poll=1&since=all"

struct FrameHeader: Decodable {
    let state: String?
    let title: String?
    let cw: Double?
    let ch: Double?
    let pid: Int?
    let w: Double?
    let h: Double?
    let seq: Int?
    let t: Double?
}

@MainActor final class LiveSession: ObservableObject {
    @Published var image: CGImage?
    @Published var header: FrameHeader?
    @Published var status = "Connecting…"
    @Published var fps: Double = 0
    @Published var latencyMs: Double?
    @Published var inputNote: String?
    @Published var inputMode: String?
    @Published var control = false { didSet { if control != oldValue { control ? openInput() : closeInput() } } }
    @Published private(set) var base: String? = UserDefaults.standard.string(forKey: "screenURL")

    private var viewWS: URLSessionWebSocketTask?
    private var inputWS: URLSessionWebSocketTask?
    private var loop: Task<Void, Never>?
    private var offsetMs: Double = 0              // server clock - local clock
    private var frameTimes: [Date] = []
    private var latencies: [Double] = []
    private(set) var frames = 0
    private var running = false

    var safariURL: URL? { base.flatMap { URL(string: "\($0)/?k=\(screenViewToken)") } }

    func start() {
        guard !running else { return }
        running = true
        loop = Task { await self.run() }
    }
    func stop() {
        running = false
        loop?.cancel(); loop = nil
        viewWS?.cancel(with: .goingAway, reason: nil); viewWS = nil
        closeInput()
        control = false
        status = "Paused"
    }

    /// Newest {"type":"screen-view","screen_url":…} on the public config topic.
    @discardableResult func discover() async -> Bool {
        guard let u = URL(string: screenSweepURL), let (data, _) = try? await URLSession.shared.data(from: u) else { return false }
        struct Cfg: Decodable { let type: String?; let screen_url: String?; let at: Double? }
        var best: (Double, String)?
        for l in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(l.utf8)), let m = e.message,
                  let c = try? JSONDecoder().decode(Cfg.self, from: Data(m.utf8)), c.type == "screen-view", let s = c.screen_url else { continue }
            let at = c.at ?? e.time
            if best == nil || at >= best!.0 { best = (at, s) }
        }
        guard let url = best?.1.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), url.hasPrefix("http") else { return false }
        base = url; UserDefaults.standard.set(url, forKey: "screenURL")
        return true
    }

    private func syncClock() async {
        guard let b = base, let u = URL(string: "\(b)/time") else { return }
        var best: (rtt: Double, off: Double)?
        for _ in 0..<3 {
            let t0 = Date().timeIntervalSince1970 * 1000
            guard let (d, _) = try? await URLSession.shared.data(from: u),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let st = (j["t"] as? NSNumber)?.doubleValue else { continue }
            let t1 = Date().timeIntervalSince1970 * 1000
            let rtt = t1 - t0, off = st - (t0 + t1) / 2
            if best == nil || rtt < best!.rtt { best = (rtt, off) }
        }
        if let best { offsetMs = best.off }
    }

    private func run() async {
        var failures = 0
        if base == nil { status = "Finding the PC…"; await discover() }
        while running && !Task.isCancelled {
            guard let b = base else {
                status = "No screen URL published yet"
                try? await Task.sleep(for: .seconds(3)); await discover(); continue
            }
            await syncClock()
            let ws = b.replacingOccurrences(of: "https://", with: "wss://").replacingOccurrences(of: "http://", with: "ws://")
            guard let u = URL(string: "\(ws)/ws?k=\(screenViewToken)&win=3") else { return }
            let task = URLSession.shared.webSocketTask(with: u)
            task.maximumMessageSize = 32 << 20
            viewWS = task
            task.resume()
            status = "Connecting…"
            do {
                while running && !Task.isCancelled {
                    let msg = try await task.receive()
                    guard case .data(let d) = msg else { continue }
                    await handle(d, task)
                    failures = 0
                }
            } catch {
                task.cancel(with: .goingAway, reason: nil)
                guard running else { return }
                failures += 1
                status = "Reconnecting…"
                if failures >= 2 { await discover() }      // the tunnel URL changes when the PC restarts it
                if control { closeInput(); openInput() }
            }
            try? await Task.sleep(for: .seconds(failures > 3 ? 4 : 1.5))
        }
    }

    private func handle(_ d: Data, _ task: URLSessionWebSocketTask) async {
        guard d.count > 4 else { return }
        let n = d.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard n > 0, d.count >= 4 + n else { return }
        let hdr = try? JSONDecoder().decode(FrameHeader.self, from: d.subdata(in: 4..<(4 + n)))
        let jpeg = d.subdata(in: (4 + n)..<d.count)
        let img: CGImage? = jpeg.isEmpty ? nil : await Task.detached(priority: .userInitiated) {
            guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
        if let img { image = img }
        header = hdr
        status = ""
        task.send(.string("ack")) { _ in }
        frames += 1
        let now = Date()
        frameTimes.append(now); frameTimes.removeAll { now.timeIntervalSince($0) > 2 }
        fps = Double(frameTimes.count) / 2
        if let t = hdr?.t {
            let lat = now.timeIntervalSince1970 * 1000 + offsetMs - t
            latencies.append(lat); if latencies.count > 20 { latencies.removeFirst() }
            latencyMs = latencies.sorted()[latencies.count / 2]
        }
    }

    // ---- control ----
    private func openInput() {
        guard let b = base else { inputNote = "no URL"; return }
        let ws = b.replacingOccurrences(of: "https://", with: "wss://").replacingOccurrences(of: "http://", with: "ws://")
        guard let u = URL(string: "\(ws)/input?k=\(screenViewToken)&c=\(screenControlToken)") else { return }
        let t = URLSession.shared.webSocketTask(with: u)
        inputWS = t
        t.resume()
        Task { [weak self] in
            while let self, self.inputWS === t {
                guard let m = try? await t.receive() else {
                    if self.inputWS === t { self.inputNote = "control link dropped"; self.inputWS = nil; if self.control { self.openInput() } }
                    return
                }
                if case .string(let s) = m, let j = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] {
                    if (j["ok"] as? Bool) == false { self.inputNote = (j["err"] as? String) ?? "input refused" }
                    else { self.inputNote = nil; self.inputMode = j["mode"] as? String }
                }
            }
        }
    }
    private func closeInput() { inputWS?.cancel(with: .goingAway, reason: nil); inputWS = nil }

    /// Sends one input event (only while Control is on).
    func send(_ obj: [String: Any]) {
        guard control, let t = inputWS, let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        t.send(.string(String(decoding: d, as: UTF8.self))) { [weak self] e in
            if let e { Task { @MainActor in self?.inputNote = "send failed: \(e.localizedDescription)" } }
        }
    }
    func pointer(_ t: String, _ p: CGPoint, _ extra: [String: Any] = [:]) {
        var o: [String: Any] = ["t": t, "x": Double(min(1, max(0, p.x))), "y": Double(min(1, max(0, p.y)))]
        for (k, v) in extra { o[k] = v }
        send(o)
    }

    /// Debug: headless measurement for `--live-bench <seconds> [png]`.
    func bench(seconds: Double, snap: String?) async -> String {
        start()
        try? await Task.sleep(for: .seconds(seconds))
        let n = frames
        let r = String(format: "frames %d in %.0fs (%.1f fps avg, %.1f fps last 2s), latency median %@ ms, offset %.0f ms, state %@, title %@, %@x%@",
                       n, seconds, Double(n) / seconds, fps, latencyMs.map { String(format: "%.0f", $0) } ?? "n/a", offsetMs,
                       header?.state ?? "-", header?.title ?? "-", header?.w.map { "\(Int($0))" } ?? "-", header?.h.map { "\(Int($0))" } ?? "-")
        if let snap, let img = image, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: snap) as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
        }
        stop()
        return r
    }
    /// Debug: send one control event (navigation only) and report the reply.
    func benchInput(_ obj: [String: Any]) async -> String {
        control = true
        try? await Task.sleep(for: .seconds(1.5))
        send(obj)
        try? await Task.sleep(for: .seconds(1.5))
        let r = "input \(obj) -> mode \(inputMode ?? "-") note \(inputNote ?? "ok")"
        control = false
        return r
    }
}

/// Home entry.
struct LiveRow: View {
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let _ = night.isActive
        HStack(spacing: 12) {
            HomeIcon(systemName: "dot.radiowaves.left.and.right", tint: night.isActive ? CT.toolOk : .green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Empire Live").font(.body.weight(.semibold)).foregroundStyle(CT.ink)
                Text("Watch the PC's Empire window").font(.caption).foregroundStyle(CT.quiet)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}


/// zoom-persist (2026-11-16): last scale + pan, per stream URL, survives close and relaunch.
/// Pan is stored as the normalized image point under the view center so a new remote size can be clamped.
enum LiveZoomStore {
    struct State: Codable {
        var zoom: Double
        var panX: Double
        var panY: Double
        var focusX: Double?
        var focusY: Double?
        var imgW: Double
        var imgH: Double
        var viewW: Double
        var viewH: Double
    }

    static func key(_ url: String?) -> String {
        let u = url?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) ?? ""
        return "liveZoom." + (u.isEmpty ? "default" : u)
    }

    static func load(_ url: String?) -> State? {
        let d = UserDefaults.standard
        let k = key(url)
        if let data = d.data(forKey: k) { return try? JSONDecoder().decode(State.self, from: data) }
        if let s = d.string(forKey: k), let data = s.data(using: .utf8) { return try? JSONDecoder().decode(State.self, from: data) }
        return nil
    }

    static func save(_ url: String?, zoom: CGFloat, pan: CGSize, img: CGSize, view: CGSize) {
        let f = focus(zoom: zoom, pan: pan, img: img, view: view)
        let s = State(zoom: Double(zoom), panX: Double(pan.width), panY: Double(pan.height),
                      focusX: f.map { Double($0.x) }, focusY: f.map { Double($0.y) },
                      imgW: Double(img.width), imgH: Double(img.height),
                      viewW: Double(view.width), viewH: Double(view.height))
        if let data = try? JSONEncoder().encode(s), let str = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(str, forKey: key(url))
        }
    }

    static func restore(url: String?, img: CGSize, view: CGSize) -> (CGFloat, CGSize) {
        guard let s = load(url), img.width > 0, img.height > 0, view.width > 0, view.height > 0 else { return (1, .zero) }
        let zoom = min(8, max(1, CGFloat(s.zoom)))
        var pan = CGSize(width: CGFloat(s.panX), height: CGFloat(s.panY))
        if zoom <= 1 { return (1, .zero) }
        if let fx = s.focusX, let fy = s.focusY {
            pan = panForFocus(CGPoint(x: CGFloat(fx), y: CGFloat(fy)), zoom: zoom, img: img, view: view)
        } else if s.viewW > 1, s.viewH > 1 {
            pan = CGSize(width: pan.width * view.width / CGFloat(s.viewW), height: pan.height * view.height / CGFloat(s.viewH))
        }
        return (zoom, clamp(zoom: zoom, pan: pan, img: img, view: view))
    }

    static func fitRect(img: CGSize, view: CGSize) -> CGRect {
        let k = min(view.width / max(img.width, 1), view.height / max(img.height, 1))
        return CGRect(x: (view.width - img.width * k) / 2, y: (view.height - img.height * k) / 2,
                      width: img.width * k, height: img.height * k)
    }

    /// Image-normalized point (0-1) currently at the view center.
    static func focus(zoom: CGFloat, pan: CGSize, img: CGSize, view: CGSize) -> CGPoint? {
        guard img.width > 0, img.height > 0, view.width > 0, view.height > 0, zoom > 0 else { return nil }
        let rect = fitRect(img: img, view: view)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let c = CGPoint(x: view.width / 2, y: view.height / 2)
        let q = CGPoint(x: c.x - pan.width / zoom, y: c.y - pan.height / zoom)
        return CGPoint(x: (q.x - rect.minX) / rect.width, y: (q.y - rect.minY) / rect.height)
    }

    static func panForFocus(_ f: CGPoint, zoom: CGFloat, img: CGSize, view: CGSize) -> CGSize {
        let rect = fitRect(img: img, view: view)
        let c = CGPoint(x: view.width / 2, y: view.height / 2)
        let q = CGPoint(x: rect.minX + f.x * rect.width, y: rect.minY + f.y * rect.height)
        return CGSize(width: (c.x - q.x) * zoom, height: (c.y - q.y) * zoom)
    }

    /// Keep some of the image on screen (no extra letterbox beyond the scaled fit).
    static func clamp(zoom: CGFloat, pan: CGSize, img: CGSize, view: CGSize) -> CGSize {
        if zoom <= 1 { return .zero }
        let rect = fitRect(img: img, view: view)
        let maxX = max(0, (rect.width * zoom - view.width) / 2)
        let maxY = max(0, (rect.height * zoom - view.height) / 2)
        return CGSize(width: min(maxX, max(-maxX, pan.width)), height: min(maxY, max(-maxY, pan.height)))
    }
}

struct LiveView: View {
    var close: () -> Void
    @StateObject private var s = LiveSession()
    @ObservedObject private var night = NightMode.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var viewSize: CGSize = .zero
    @State private var lastImgSize: CGSize = .zero
    @State private var restoredZoom = false
    @State private var dragMode = false
    @State private var keyboard = false
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    if let img = s.image {
                        Image(decorative: img, scale: 1)
                            .resizable().interpolation(.medium)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: size.width, height: size.height)
                            .scaleEffect(zoom).offset(pan)
                    }
                    TouchSurface(control: s.control, dragMode: dragMode,
                                 zoom: $zoom, pan: $pan,
                                 map: { p in map(p, size) },
                                 session: s)
                }
                .clipped()
                .onAppear { rememberView(size); restoreOrClamp(size) }
                .onChange(of: size) { _, new in restoreOrClamp(new); rememberView(new) }
            }
            .ignoresSafeArea(edges: .bottom)
            stateOverlay
            VStack { topBar; Spacer(); bottomBar }
        }
        .overlay { if s.control { Rectangle().stroke(night.isActive ? CT.micRecord : Color.red, lineWidth: 4).ignoresSafeArea().allowsHitTesting(false) } }
        .preferredColorScheme(.dark)
        .background(BlackScreenProbe("live"))                 // black-screen detector: the stream is a legit dark view
        .onAppear { s.control = false; s.start(); restoreOrClamp(viewSize) }           // view-only on every open
        .onDisappear { saveZoom(); s.stop() }
        .onChange(of: phase) { if phase == .active { s.start() } else { saveZoom(); s.stop() } }
        .onChange(of: imageKey) { restoreOrClamp(viewSize) }
        .onChange(of: zoom) { saveZoom() }
        .onChange(of: pan) { saveZoom() }
        #if os(macOS)
        .frame(minWidth: 960, minHeight: 640)
        .onExitCommand { if !s.control { close() } }
        #endif
        #if os(iOS)
        // liveswipe (2026-11-16): hide the system nav chrome so Live looks the same when pushed from the
        // group chat; InteractivePopEnabler restores the left-edge pop back to the chat. When Live is the
        // home fullScreenCover (no stack to pop), LiveCoverEdgeDismiss closes it the same way.
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .background(InteractivePopEnabler())
        .background(LiveCoverEdgeDismiss(action: close))
        .accessibilityIdentifier("empireLive")
        #endif
    }

    private var imageKey: String {
        guard let img = s.image else { return "0x0" }
        return "\(img.width)x\(img.height)"
    }
    private var currentImgSize: CGSize? {
        guard let img = s.image else { return nil }
        return CGSize(width: img.width, height: img.height)
    }

    private func rememberView(_ size: CGSize) {
        if size.width > 0, size.height > 0 { viewSize = size }
    }

    /// First frame: restore the last zoom/pan. Later size changes: keep the same image point centered, then clamp.
    private func restoreOrClamp(_ size: CGSize) {
        let view = size.width > 0 ? size : viewSize
        guard let img = currentImgSize, view.width > 0, view.height > 0 else { return }
        if !restoredZoom {
            let r = LiveZoomStore.restore(url: s.base, img: img, view: view)
            zoom = r.0; pan = r.1
            lastImgSize = img
            restoredZoom = true
            return
        }
        let changedView = abs(viewSize.width - view.width) > 1 || abs(viewSize.height - view.height) > 1
        let changedImg = lastImgSize != .zero && (abs(lastImgSize.width - img.width) > 1 || abs(lastImgSize.height - img.height) > 1)
        if (changedView || changedImg), zoom > 1 {
            let fromView = changedView && viewSize.width > 0 ? viewSize : view
            let fromImg = changedImg && lastImgSize.width > 0 ? lastImgSize : img
            if let f = LiveZoomStore.focus(zoom: zoom, pan: pan, img: fromImg, view: fromView) {
                pan = LiveZoomStore.clamp(zoom: zoom, pan: LiveZoomStore.panForFocus(f, zoom: zoom, img: img, view: view), img: img, view: view)
            } else {
                pan = LiveZoomStore.clamp(zoom: zoom, pan: pan, img: img, view: view)
            }
        }
        lastImgSize = img
        rememberView(view)
    }

    private func saveZoom() {
        guard let img = currentImgSize, viewSize.width > 0, viewSize.height > 0 else { return }
        LiveZoomStore.save(s.base, zoom: zoom, pan: pan, img: img, view: viewSize)
    }

    /// Container point -> 0-1 image coordinates (undoing the local zoom/pan and the aspect fit).
    func map(_ p: CGPoint, _ size: CGSize) -> CGPoint? {
        guard let img = s.image, size.width > 0, size.height > 0 else { return nil }
        let iw = CGFloat(img.width), ih = CGFloat(img.height)
        let k = min(size.width / iw, size.height / ih)
        let rect = CGRect(x: (size.width - iw * k) / 2, y: (size.height - ih * k) / 2, width: iw * k, height: ih * k)
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let q = CGPoint(x: c.x + (p.x - c.x - pan.width) / zoom, y: c.y + (p.y - c.y - pan.height) / zoom)
        guard rect.contains(q) else { return nil }
        return CGPoint(x: (q.x - rect.minX) / rect.width, y: (q.y - rect.minY) / rect.height)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Toggle(isOn: $s.control) { Label("Control", systemImage: s.control ? "hand.tap.fill" : "eye") }
                .toggleStyle(.button).tint(night.isActive ? CT.micRecord : Color.red)
            if s.control {
                Picker("", selection: $dragMode) { Text("Scroll").tag(false); Text("Drag").tag(true) }
                    .pickerStyle(.segmented).frame(width: 140)
                Button { keyboard.toggle(); typing = keyboard } label: { Image(systemName: "keyboard") }
            }
            Spacer()
            Menu {
                if let u = s.safariURL { Button("Open in Safari") { openURL(u) } }
                Button("Reset zoom") { withAnimation { zoom = 1; pan = .zero } }
                Button("Reconnect") { s.stop(); Task { await s.discover(); s.start() } }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.button).fixedSize()
            Button("Done", action: close).buttonStyle(.borderedProminent)
                .keyboardShortcut(s.control ? nil : .cancelAction)      // with Control on, Esc goes to the PC
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.55))
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            if keyboard && s.control {
                HStack(spacing: 6) {
                    TextField("Type to the PC", text: $typed).textFieldStyle(.roundedBorder).focused($typing)
                        .onSubmit { sendTyped(); s.send(["t": "key", "k": "enter"]) }
                        #if os(iOS)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        #endif
                    Button("Send") { sendTyped() }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(["esc", "tab", "enter", "backspace", "delete", "left", "right", "up", "down", "home", "end", "pageup", "pagedown", "space", "f5"], id: \.self) { k in
                            Button(keyLabel(k)) { s.send(["t": "key", "k": k]) }.buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Text(String(format: "%.0f fps", s.fps))
                Text(s.latencyMs.map { "\(Int($0)) ms" } ?? "– ms")
                if let t = s.header?.title, !t.isEmpty { Text(t).lineLimit(1) }
                if let n = s.inputNote { Text(n).foregroundStyle(night.isActive ? CT.warn : Color.orange).lineLimit(1) }
                Spacer()
            }
            .font(.caption2.monospacedDigit()).foregroundStyle((night.isActive ? CT.fg : Color.white).opacity(0.75))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.black.opacity(0.45))
    }
    func sendTyped() { if !typed.isEmpty { s.send(["t": "text", "s": typed]); typed = "" } }
    func keyLabel(_ k: String) -> String {
        ["esc": "Esc", "tab": "Tab", "enter": "⏎", "backspace": "⌫", "delete": "Del", "left": "←", "right": "→", "up": "↑", "down": "↓",
         "home": "Home", "end": "End", "pageup": "PgUp", "pagedown": "PgDn", "space": "Space", "f5": "F5"][k] ?? k
    }

    @ViewBuilder private var stateOverlay: some View {
        let st = s.header?.state ?? "ok"
        if s.image == nil || st != "ok" || !s.status.isEmpty {
            VStack(spacing: 8) {
                if s.image == nil || !s.status.isEmpty { ProgressView().tint(night.isActive ? CT.spinner : Color.white) }
                Text(st == "not_found" ? "Empire window not found on the PC" : st == "minimized" ? "Empire window is minimized" : (s.status.isEmpty ? "Waiting for frames…" : s.status))
                    .font(.callout).foregroundStyle(night.isActive ? CT.fg : Color.white)
            }
            .padding(14).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
            .allowsHitTesting(false)
        }
    }
}

// ---------------- input surfaces ----------------
#if os(iOS)
/// UIKit gestures: pinch = local zoom; two-finger pan = local pan (one-finger pan too in view-only).
/// Control on: tap = click, 550 ms long-press = right-click, one-finger drag = scroll (or drag in Drag mode).
struct TouchSurface: UIViewRepresentable {
    let control: Bool
    let dragMode: Bool
    @Binding var zoom: CGFloat
    @Binding var pan: CGSize
    let map: (CGPoint) -> CGPoint?
    let session: LiveSession

    func makeCoordinator() -> C { C() }
    func makeUIView(context: Context) -> UIView {
        let v = UIView(); v.backgroundColor = .clear; v.isMultipleTouchEnabled = true
        let c = context.coordinator
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(C.pinch(_:)))
        let pan2 = UIPanGestureRecognizer(target: c, action: #selector(C.pan2(_:))); pan2.minimumNumberOfTouches = 2
        let pan1 = UIPanGestureRecognizer(target: c, action: #selector(C.pan1(_:))); pan1.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: c, action: #selector(C.tap(_:)))
        let dtap = UITapGestureRecognizer(target: c, action: #selector(C.dtap(_:))); dtap.numberOfTapsRequired = 2
        let long = UILongPressGestureRecognizer(target: c, action: #selector(C.long(_:))); long.minimumPressDuration = 0.55
        for g in [pinch, pan2, pan1, tap, dtap, long] as [UIGestureRecognizer] { g.delegate = c; v.addGestureRecognizer(g) }
        c.dtapGR = dtap
        return v
    }
    func updateUIView(_ v: UIView, context: Context) { context.coordinator.parent = self }

    final class C: NSObject, UIGestureRecognizerDelegate {
        var parent: TouchSurface?
        weak var dtapGR: UITapGestureRecognizer?
        var startZoom: CGFloat = 1, startPan: CGSize = .zero
        var scrollAcc: CGFloat = 0, lastDrag = Date.distantPast, dragStart: CGPoint?
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
            (g is UIPinchGestureRecognizer && o is UIPanGestureRecognizer) || (o is UIPinchGestureRecognizer && g is UIPanGestureRecognizer)
        }
        // liveswipe: leave the left ~28 pt for the system interactive pop (and cover dismiss). Pinch,
        // two-finger pan, and taps still work to the edge so zoom is unchanged.
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer, pan.maximumNumberOfTouches <= 1, let v = g.view else { return true }
            return g.location(in: v).x >= 28
        }
        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            guard let p = parent else { return }
            if g.state == .began { startZoom = p.zoom }
            p.zoom = min(8, max(1, startZoom * g.scale))
            if p.zoom == 1 { p.pan = .zero }
        }
        @objc func pan2(_ g: UIPanGestureRecognizer) { localPan(g) }
        private func localPan(_ g: UIPanGestureRecognizer) {
            guard let p = parent, let v = g.view else { return }
            if g.state == .began { startPan = p.pan }
            let t = g.translation(in: v)
            p.pan = CGSize(width: startPan.width + t.x, height: startPan.height + t.y)
        }
        @objc func pan1(_ g: UIPanGestureRecognizer) {
            guard let p = parent, let v = g.view else { return }
            guard p.control else { localPan(g); return }
            let loc = g.location(in: v)
            if p.dragMode {
                switch g.state {
                case .began: if let q = p.map(loc) { dragStart = q; p.session.pointer("down", q) }
                case .changed:
                    if Date().timeIntervalSince(lastDrag) > 0.03, let q = p.map(loc) { lastDrag = Date(); p.session.pointer("drag", q) }
                default: if let q = p.map(loc) ?? dragStart { p.session.pointer("up", q) }; dragStart = nil
                }
            } else {
                if g.state == .began { scrollAcc = 0 }
                let dy = g.translation(in: v).y; g.setTranslation(.zero, in: v)
                scrollAcc += dy
                let notch: CGFloat = 36
                while abs(scrollAcc) >= notch, let q = p.map(loc) {
                    let n = scrollAcc > 0 ? 1 : -1          // finger down = wheel up (+)
                    p.session.pointer("scroll", q, ["dy": n, "dx": 0]); scrollAcc -= CGFloat(n) * notch
                }
            }
        }
        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let p = parent, p.control, let v = g.view, let q = p.map(g.location(in: v)) else { return }
            p.session.pointer("tap", q)
        }
        @objc func dtap(_ g: UITapGestureRecognizer) {
            guard let p = parent else { return }
            if p.control { if let v = g.view, let q = p.map(g.location(in: v)) { p.session.pointer("dtap", q) } }
            else { withAnimation { p.zoom = p.zoom > 1 ? 1 : 2.5; if p.zoom == 1 { p.pan = .zero } } }
        }
        @objc func long(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let p = parent, p.control, let v = g.view, let q = p.map(g.location(in: v)) else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            p.session.pointer("rclick", q)
        }
    }
}
#else
/// Mac: Control on = mouse click / double-click / right-click / drag / wheel / keys go straight to the PC.
/// Control off = drag pans, trackpad pinch zooms, wheel pans.
struct TouchSurface: NSViewRepresentable {
    let control: Bool
    let dragMode: Bool
    @Binding var zoom: CGFloat
    @Binding var pan: CGSize
    let map: (CGPoint) -> CGPoint?
    let session: LiveSession
    func makeNSView(context: Context) -> V { let v = V(); v.parent = self; return v }
    func updateNSView(_ v: V, context: Context) { v.parent = self; if control { DispatchQueue.main.async { v.window?.makeFirstResponder(v) } } }

    final class V: NSView {
        var parent: TouchSurface?
        var downAt: NSPoint?, moved = false, lastSend = Date.distantPast, wheelAcc: CGFloat = 0, startPan: CGSize = .zero
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func updateTrackingAreas() {
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        }
        func loc(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }
        func q(_ e: NSEvent) -> CGPoint? { parent?.map(loc(e)) }
        override func mouseDown(with e: NSEvent) {
            downAt = loc(e); moved = false; startPan = parent?.pan ?? .zero
            window?.makeFirstResponder(self)
        }
        override func mouseDragged(with e: NSEvent) {
            guard let p = parent, let d = downAt else { return }
            let l = loc(e)
            if !p.control { p.pan = CGSize(width: startPan.width + l.x - d.x, height: startPan.height + l.y - d.y); return }
            if !moved, hypot(l.x - d.x, l.y - d.y) > 4 { moved = true; if let s = p.map(d) { p.session.pointer("down", s) } }
            if moved, Date().timeIntervalSince(lastSend) > 0.03, let s = q(e) { lastSend = Date(); p.session.pointer("drag", s) }
        }
        override func mouseUp(with e: NSEvent) {
            defer { downAt = nil }
            guard let p = parent, p.control, let s = q(e) ?? downAt.flatMap({ p.map($0) }) else { return }
            if moved { p.session.pointer("up", s) }
            else if e.clickCount == 2 { p.session.pointer("dtap", s) }
            else if e.clickCount == 1 { p.session.pointer("tap", s) }
        }
        override func rightMouseDown(with e: NSEvent) { guard let p = parent, p.control, let s = q(e) else { return }; p.session.pointer("rclick", s) }
        override func mouseMoved(with e: NSEvent) {
            guard let p = parent, p.control, Date().timeIntervalSince(lastSend) > 0.08, let s = q(e) else { return }
            lastSend = Date(); p.session.pointer("move", s)
        }
        override func scrollWheel(with e: NSEvent) {
            guard let p = parent else { return }
            if !p.control { p.pan = CGSize(width: p.pan.width + e.scrollingDeltaX, height: p.pan.height + e.scrollingDeltaY); return }
            wheelAcc += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 30 : e.scrollingDeltaY
            let n = Int(wheelAcc.rounded(.towardZero))
            if n != 0, let s = q(e) { p.session.pointer("scroll", s, ["dy": n, "dx": 0]); wheelAcc -= CGFloat(n) }
        }
        override func magnify(with e: NSEvent) {
            guard let p = parent else { return }
            p.zoom = min(8, max(1, p.zoom * (1 + e.magnification))); if p.zoom == 1 { p.pan = .zero }
        }
        override func keyDown(with e: NSEvent) {
            guard let p = parent, p.control else { super.keyDown(with: e); return }
            let map: [UInt16: String] = [36: "enter", 76: "enter", 48: "tab", 53: "esc", 51: "backspace", 117: "delete", 49: "space",
                                         123: "left", 124: "right", 125: "down", 126: "up", 115: "home", 119: "end", 116: "pageup", 121: "pagedown", 96: "f5"]
            if e.modifierFlags.contains(.command) { super.keyDown(with: e); return }   // Cmd-W etc. stay local
            if let k = map[e.keyCode] { p.session.send(["t": "key", "k": k]) }
            else if let c = e.characters, !c.isEmpty { p.session.send(["t": "text", "s": c]) }
        }
    }
}
#endif
