import SwiftUI

/// "Grok Bot jobs" dashboard: ONLY Grok Bot's own jobs (work the Grok Bot assistant is doing for the user).
/// Source: PC collector D:\gate_bench\dashboard\collector.py, which reads D:\gate_bench\dashboard\grokbot_jobs.json and
/// publishes a compact JSON snapshot on ntfy topic example-dashboard on every change plus a 60 s heartbeat
/// ({"type":"dashboard","v":1,"counts":{...},"jobs":[{id,title,status,target,target_detail,started,updated,finished,note,result,pid,pid_alive,stale}],"gen"}).
/// The app polls the cached latest (since=latest) on open and polls it every 4 s while the screen is open.
/// The topic is not in Store's topic list, so it never creates chat rows or notifications.
let dashboardTopic = "example-dashboard"

struct GBJob: Identifiable, Equatable {
    let id: String
    var title: String, status: String, target: String, targetDetail: String?
    var started: Date?, updated: Date?, finished: Date?
    var note: String?, result: String?, pid: Int?, pidAlive: Bool?, stale: Bool
    var active: Bool { status == "running" || status == "queued" }
    var color: Color {
        if stale { return .orange }
        switch status { case "running": return .green; case "queued": return .gray; case "failed": return .red; default: return .blue }
    }
}

struct GBSnapshot: Equatable {
    var jobs: [GBJob], gen: Date?, host: String, error: String?, received: Date
    var running: Int { jobs.filter { $0.status == "running" }.count }
}

@MainActor final class DashboardStore: ObservableObject {
    static let shared = DashboardStore()
    @Published var snap: GBSnapshot?
    @Published var connected = false
    @Published var lastError: String?
    /// 2026-11-30: true after one successful poll, so an empty topic reads "No jobs reported" instead of "loading…" forever.
    @Published var loaded = false
    private var stream: Task<Void, Never>?
    private var lastId = "latest"
    private static let iso: ISO8601DateFormatter = ISO8601DateFormatter()

    static func parse(_ text: String) -> GBSnapshot? {
        guard let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], j["type"] as? String == "dashboard" else { return nil }
        func d(_ o: [String: Any], _ k: String) -> Date? { (o[k] as? String).flatMap { iso.date(from: $0) } }
        let jobs: [GBJob] = (j["jobs"] as? [[String: Any]] ?? []).compactMap { o in
            guard let id = o["id"] as? String else { return nil }
            return GBJob(id: id, title: o["title"] as? String ?? id, status: o["status"] as? String ?? "running",
                         target: o["target"] as? String ?? "", targetDetail: o["target_detail"] as? String,
                         started: d(o, "started"), updated: d(o, "updated"), finished: d(o, "finished"),
                         note: o["note"] as? String, result: o["result"] as? String,
                         pid: (o["pid"] as? NSNumber)?.intValue, pidAlive: o["pid_alive"] as? Bool, stale: o["stale"] as? Bool ?? false)
        }
        return GBSnapshot(jobs: jobs, gen: d(j, "gen"), host: j["host"] as? String ?? "PC", error: j["error"] as? String, received: Date())
    }

    /// Message body, or its attachment when the snapshot was over ntfy's 4 KB limit.
    private func body(_ e: NtfyEvent) async -> String? {
        if let a = e.attachment { return await Store.shared.fetchFile(a.url).map { String(decoding: $0, as: UTF8.self) } }
        return e.message
    }
    private func absorb(_ e: NtfyEvent) async {
        guard e.event == "message", let t = await body(e), let s = Self.parse(t) else { return }
        lastId = e.id
        if let old = snap?.gen, let new = s.gen, new < old { return }
        snap = s
    }

    /// One-shot: the cached latest snapshot (Home row count and screen open).
    func refresh() async {
        guard let req = Store.shared.request("/\(dashboardTopic)/json?poll=1&since=latest"),
              let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else {
            lastError = "can't reach the PC"; return
        }
        lastError = nil; loaded = true
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)) { await absorb(e) }
        }
    }

    /// Live while the screen is open: poll the cached latest snapshot every 4 s (the HTTP JSON stream was held
    /// back by the path to the PC; a 1 KB poll is cheap and the collector publishes within ~2 s of a jobs-file change).
    func start() {
        guard stream == nil else { return }
        stream = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                self.connected = self.lastError == nil
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }
    func stop() { stream?.cancel(); stream = nil; connected = false }
}

func dashAge(_ d: Date?, now: Date = Date()) -> String {
    guard let d else { return "—" }
    let s = max(0, now.timeIntervalSince(d))
    if s < 60 { return "\(Int(s))s" }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86400 { return String(format: "%.1fh", s / 3600) }
    return "\(Int(s / 86400))d"
}

/// Home screen entry: "Grok Bot jobs · N running".
struct DashboardRow: View {
    @ObservedObject var dash = DashboardStore.shared
    var body: some View {
        HStack(spacing: 12) {
            HomeIcon(systemName: "list.bullet.rectangle.portrait")
            VStack(alignment: .leading, spacing: 2) {
                Text("Grok Bot jobs").font(.body.weight(.semibold))
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let n = dash.snap?.running, n > 0 {
                HStack(spacing: 4) { Circle().fill(Color.green).frame(width: 6, height: 6); Text("\(n)").font(.caption.weight(.semibold)).monospacedDigit() }
            }
        }
        .padding(.vertical, 2)
        .task { await dash.refresh() }
    }
    private var summary: String {
        guard let s = dash.snap else { return dash.lastError.map { _ in "PC unreachable" } ?? (dash.loaded ? "No jobs reported" : "Checking…") }
        let r = s.running, q = s.jobs.filter { $0.status == "queued" }.count
        return r + q == 0 ? "Nothing running" : "\(r) running" + (q > 0 ? " · \(q) queued" : "")
    }
}

struct DashboardView: View {
    @ObservedObject var dash = DashboardStore.shared
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            List {
                Section {
                    HStack(spacing: 6) {
                        Circle().fill(dash.lastError != nil ? Color.orange : (dash.loaded ? Color.green : Color.secondary)).frame(width: 7, height: 7)
                        Text(status(ctx.date)).font(.caption).foregroundStyle(.secondary)
                    }
                    if let e = dash.snap?.error { Text(e).font(.caption).foregroundStyle(.red) }
                }
                let jobs = dash.snap?.jobs ?? []
                Section {
                    let act = jobs.filter(\.active)
                    if act.isEmpty { Text("Nothing running").foregroundStyle(.secondary) }
                    ForEach(act) { JobRow(job: $0, now: ctx.date) }
                } header: { Text("Running").font(.caption).textCase(nil) }
                Section {
                    let fin = jobs.filter { !$0.active }
                    if fin.isEmpty { Text("None in the last 12 h").foregroundStyle(.secondary) }
                    ForEach(fin) { JobRow(job: $0, now: ctx.date) }
                } header: { Text("Finished (last 12 h)").font(.caption).textCase(nil) }
            }
        }
        .navigationTitle("Grok Bot jobs")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await dash.refresh() }
        .onAppear { dash.start() }
        .onDisappear { dash.stop() }
    }
    private func status(_ now: Date) -> String {
        guard let s = dash.snap else { return dash.lastError.map { "PC unreachable: \($0)" } ?? (dash.loaded ? "Connected · no jobs reported yet" : "Connecting to the PC…") }
        let live = dash.connected ? "Live" : (dash.lastError ?? "Offline")
        return "\(live) · \(s.host) · updated \(dashAge(s.gen ?? s.received, now: now)) ago"
    }
}

struct JobRow: View {
    let job: GBJob
    let now: Date
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(job.color).frame(width: 9, height: 9)
                Text(job.title).font(.subheadline.weight(.semibold)).lineLimit(2)
            }
            Text(meta).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if let n = job.note, !n.isEmpty { Text(n).font(.caption).foregroundStyle(.primary.opacity(0.8)).lineLimit(3) }
            if let r = job.result, !r.isEmpty { Text("Result: " + r).font(.caption).foregroundStyle(.primary.opacity(0.8)).lineLimit(3) }
            if job.stale { Text("Stale: no update in 2 h").font(.caption2).foregroundStyle(.orange) }
        }
        .padding(.vertical, 2)
    }
    private var meta: String {
        var where_ = job.target.isEmpty ? "—" : job.target
        if let d = job.targetDetail, !d.isEmpty { where_ += " · " + d }
        var s = "→ " + where_ + " · "
        if job.active { s += "\(job.status) \(dashAge(job.started, now: now)) · updated \(dashAge(job.updated, now: now)) ago" }
        else { s += "\(job.status) \(dashAge(job.finished ?? job.updated, now: now)) ago" }
        if let p = job.pid { s += " · PID \(p) " + ((job.pidAlive ?? false) ? "alive" : "exited") }
        return s
    }
}
