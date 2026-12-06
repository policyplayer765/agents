import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Command Center tab: what every bot is doing, what finished, and what needs Satoshi's call (mirrors the Grok Bot
/// "Command Center" Page). Source: Grok Bot (cloud routine) publishes one JSON snapshot to the PUBLIC ntfy.sh topic
/// `commandCenterTopic` (unguessable name; no token, so a cloud box can publish). Snapshots over 4 KB arrive as an
/// ntfy attachment. The app polls since=latest on open and every 15 s while the tab is visible, and caches the last
/// good snapshot on disk so the tab is never empty.
/// Schema: {"type":"command-center","v":1,"as_of":"11:20 ICT, Tue Oct 27","gen":"<ISO8601>",
///   "waiting":[{"id","bot","text","when","pill"}], "timeline":[{"day","items":[{"id","bot","text","when"}]}],
///   "in_progress":[{"id","bot","text","when"}], "finished":[{"id","bot","text","when"}]}   ("id" optional everywhere)
/// Replies: a reply on a Waiting item is published to "<topic>-reply" ({"type":"cc-reply",...}) with an Email header,
/// so ntfy.sh also forwards it to Grok Bot's inbox. Not in Store's topic list: never creates chat rows or notifications.
let commandCenterBase = "https://ntfy.sh"
let commandCenterTopic = "example-cc-TOPIC"
let commandCenterReplyEmail = "agent@example.com"

struct CCItem: Identifiable, Equatable {
    var id: String
    var bot: String, text: String, when: String
    var pill: String?
}
struct CCDay: Identifiable, Equatable { var day: String; var items: [CCItem]; var id: String { day } }
struct CCPayload: Equatable {
    var asOf: String, gen: Date?
    var waiting: [CCItem], timeline: [CCDay], inProgress: [CCItem], finished: [CCItem]
    var header: String { "As of \(asOf): \(waiting.count) waiting, \(inProgress.count) in progress, \(finished.count) finished" }
}

@MainActor final class CommandCenterStore: ObservableObject {
    static let shared = CommandCenterStore()
    @Published var payload: CCPayload?
    @Published var received: Date?
    @Published var lastError: String?
    @Published var connected = false
    private var loop: Task<Void, Never>?
    private static let iso = ISO8601DateFormatter()
    private static var cacheURL: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CommandCenter", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("last_payload.json")
    }

    init() {
        if let d = try? Data(contentsOf: Self.cacheURL), let p = Self.parse(d) {
            payload = p
            received = (try? FileManager.default.attributesOfItem(atPath: Self.cacheURL.path))?[.modificationDate] as? Date
        }
    }

    static func parse(_ data: Data) -> CCPayload? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], j["type"] as? String == "command-center" else { return nil }
        func items(_ v: Any?, _ pfx: String) -> [CCItem] {
            ((v as? [[String: Any]]) ?? []).enumerated().compactMap { i, o in
                guard let text = o["text"] as? String else { return nil }
                return CCItem(id: o["id"] as? String ?? "\(pfx)-\(i)", bot: o["bot"] as? String ?? "", text: text,
                              when: o["when"] as? String ?? "", pill: (o["pill"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        let days: [CCDay] = ((j["timeline"] as? [[String: Any]]) ?? []).enumerated().map { i, d in
            CCDay(day: d["day"] as? String ?? "Day \(i + 1)", items: items(d["items"], "t\(i)"))
        }
        return CCPayload(asOf: j["as_of"] as? String ?? "?", gen: (j["gen"] as? String).flatMap { iso.date(from: $0) },
                         waiting: items(j["waiting"], "w"), timeline: days, inProgress: items(j["in_progress"], "p"), finished: items(j["finished"], "f"))
    }

    private func accept(_ data: Data) {
        guard let p = Self.parse(data) else { return }
        if let old = payload?.gen, let new = p.gen, new < old { return }      // never step back to an older snapshot
        payload = p; received = Date()
        try? data.write(to: Self.cacheURL, options: .atomic)
    }

    /// One-shot: the latest snapshot on the topic (body, or its attachment when over ntfy's 4 KB message limit).
    func refresh() async {
        guard let url = URL(string: "\(commandCenterBase)/\(commandCenterTopic)/json?poll=1&since=latest") else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 15; req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else {
            lastError = "can't reach ntfy.sh"; connected = false; return
        }
        lastError = nil; connected = true
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)), e.event == "message" else { continue }
            if let a = e.attachment, let u = URL(string: a.url) {
                if let (d, r) = try? await URLSession.shared.data(from: u), (r as? HTTPURLResponse)?.statusCode == 200 { accept(d) }
            } else if let m = e.message { accept(Data(m.utf8)) }
        }
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }
    func stop() { loop?.cancel(); loop = nil }

    /// Reply to a Waiting item: ntfy.sh "<topic>-reply" + Email forward to Grok Bot's inbox. Retries without the
    /// Email header if ntfy.sh refuses it (anonymous email quota), so the reply still lands on the topic.
    func reply(to item: CCItem, text: String) async -> Bool {
        guard let url = URL(string: "\(commandCenterBase)/\(commandCenterTopic)-reply") else { return false }
        let obj: [String: Any] = ["type": "cc-reply", "v": 1, "item_id": item.id, "bot": item.bot, "item": item.text,
                                  "reply": text, "at": Self.iso.string(from: Date())]
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        for withEmail in [true, false] {
            var r = URLRequest(url: url); r.httpMethod = "POST"; r.httpBody = body; r.timeoutInterval = 15
            r.setValue("Command Center reply", forHTTPHeaderField: "Title")
            r.setValue("cc-reply", forHTTPHeaderField: "Tags")
            if withEmail { r.setValue(commandCenterReplyEmail, forHTTPHeaderField: "Email") }
            if let (_, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 { return true }
        }
        return false
    }
}

// MARK: - Views (shared text look: CT tokens from ClaudeTheme.swift)

struct CCPill: View {
    let label: String
    private var color: Color {
        let s = label.lowercased()
        if s.contains("approv") { return CT.accent }
        if s.contains("restart") { return CT.warn }
        if s.contains("block") || s.contains("fail") { return CT.toolFail }
        return CT.runningTask
    }
    var body: some View {
        Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }
}

struct CCRow: View {
    let lead: String, title: String, meta: String
    var pill: String? = nil
    var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Text(lead).font(CT.meta.weight(.semibold)).foregroundStyle(CT.muted).lineLimit(1)
                Spacer(minLength: 4)
                if let pill { CCPill(label: pill) }
            }
            Text(title).font(CT.body).foregroundStyle(CT.fg).lineLimit(expanded ? nil : 3).fixedSize(horizontal: false, vertical: true)
            if !meta.isEmpty { Text(meta).font(CT.meta).foregroundStyle(CT.dim) }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CCCard<Accessory: View, Content: View>: View {
    let title: String
    let accessory: Accessory
    let content: Content
    init(_ title: String, @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title; self.accessory = accessory(); self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text(title).font(CT.title).foregroundStyle(CT.fg)
                Spacer(minLength: 8)
                accessory
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14).fill(CT.composerFill))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CT.border, lineWidth: 1))
    }
}

/// In progress / Finished switch (plain buttons so it also renders in ImageRenderer snapshots).
struct CCSwitch: View {
    @Binding var finished: Bool
    let progressCount: Int, finishedCount: Int
    var body: some View {
        HStack(spacing: 2) {
            seg("In progress", progressCount, !finished) { finished = false }
            seg("Finished", finishedCount, finished) { finished = true }
        }
        .padding(2)
        .background(Capsule().fill(CT.chipFill))
    }
    private func seg(_ label: String, _ n: Int, _ on: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 4) {
                Text(label).font(.system(size: 12, weight: on ? .semibold : .regular))
                Text("\(n)").font(.system(size: 11, weight: .semibold)).foregroundStyle(CT.muted)
            }
            .foregroundStyle(on ? CT.fg : CT.muted)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(on ? CT.composerFill : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The three sections + header. Plain stacks (no List) so the same view renders on device and in snapshots.
struct CCContent: View {
    let payload: CCPayload
    let status: String
    let wide: Bool
    @Binding var showFinished: Bool
    var onReply: (CCItem) -> Void = { _ in }
    @State private var allWaiting = false
    @State private var allProgress = false
    /// Snapshot older than 24 h: say so instead of looking live.
    private var stale: Bool { (payload.gen.map { Date().timeIntervalSince($0) > 86400 }) ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(payload.header).font(CT.body.weight(.semibold)).foregroundStyle(CT.fg).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Circle().fill(stale ? Color.orange : Color.green).frame(width: 6, height: 6)
                    Text(stale ? "Stale snapshot from \(payload.asOf) · Grok Bot hasn't published since" : status).font(CT.meta).foregroundStyle(stale ? .orange : CT.muted)
                }
            }
            if wide {
                HStack(alignment: .top, spacing: 16) { waiting; timeline; progress }
            } else {
                waiting; progress; timeline
            }
        }
    }

    // 2026-11-30: long lists show 4 rows (3 lines each) with "Show all N"; nothing floods the screen.
    private var waiting: some View {
        let list = allWaiting ? payload.waiting : Array(payload.waiting.prefix(4))
        return CCCard("Waiting on you", accessory: { count(payload.waiting.count) }) {
            if payload.waiting.isEmpty { empty("Nothing needs you right now") }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, w in
                if i > 0 { Divider() }
                Button { onReply(w) } label: { CCRow(lead: w.bot, title: w.text, meta: w.when, pill: w.pill).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
            }
            if payload.waiting.count > 4 { more($allWaiting, payload.waiting.count) }
        }
    }
    private func more(_ b: Binding<Bool>, _ n: Int) -> some View {
        Button { withAnimation(.snappy) { b.wrappedValue.toggle() } } label: {
            Label(b.wrappedValue ? "Show fewer" : "Show all \(n)", systemImage: b.wrappedValue ? "chevron.up" : "chevron.down")
                .font(CT.meta.weight(.semibold)).foregroundStyle(CT.accent).padding(.top, 6)
        }.buttonStyle(.plain)
    }
    private var timeline: some View {
        CCCard("Timeline", accessory: { EmptyView() }) {
            if payload.timeline.isEmpty { empty("No activity yet") }
            ForEach(payload.timeline) { d in
                Text(d.day).font(CT.meta.weight(.semibold)).foregroundStyle(CT.accent).padding(.top, 8)
                ForEach(Array(d.items.enumerated()), id: \.element.id) { i, it in
                    if i > 0 { Divider() }
                    CCRow(lead: it.when, title: it.text, meta: it.bot)
                }
            }
        }
    }
    private var progress: some View {
        let full = showFinished ? payload.finished : payload.inProgress
        let list = allProgress ? full : Array(full.prefix(5))
        return CCCard(showFinished ? "Finished" : "In progress", accessory: {
            CCSwitch(finished: $showFinished, progressCount: payload.inProgress.count, finishedCount: payload.finished.count)
        }) {
            if list.isEmpty { empty(showFinished ? "Nothing finished yet" : "Nothing in progress") }
            ForEach(Array(list.enumerated()), id: \.element.id) { i, it in
                if i > 0 { Divider() }
                CCRow(lead: it.bot, title: it.text, meta: it.when)
            }
            if full.count > 5 { more($allProgress, full.count) }
        }
    }
    private func count(_ n: Int) -> some View { Text("\(n)").font(CT.meta.weight(.semibold)).foregroundStyle(CT.muted) }
    private func empty(_ s: String) -> some View { Text(s).font(CT.meta).foregroundStyle(CT.muted).padding(.vertical, 6) }
}

struct CommandCenterView: View {
    @ObservedObject var cc = CommandCenterStore.shared
    @State private var showFinished = false
    @State private var replying: CCItem?

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                TimelineView(.periodic(from: .now, by: 5)) { ctx in
                    ScrollView {
                        if let p = cc.payload {
                            CCContent(payload: p, status: status(ctx.date), wide: geo.size.width > 900, showFinished: $showFinished, onReply: { replying = $0 })
                                .padding(CT.pagePadding)
                        } else {
                            Text(cc.lastError ?? "Loading…").font(CT.body).foregroundStyle(CT.muted).padding(CT.pagePadding)
                        }
                    }
                    .refreshable { await cc.refresh() }
                }
            }
            .background(CT.bg)
            .navigationTitle("Command Center")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .sheet(item: $replying) { CCReplySheet(item: $0) }
        }
        .onAppear { cc.start() }
        .onDisappear { cc.stop() }
        .task { await CCSnapshot.renderIfRequested() }
    }
    private func status(_ now: Date) -> String {
        let live = cc.connected ? "live" : (cc.lastError ?? "connecting")
        guard let r = cc.received else { return live }
        return "received \(dashAge(r, now: now)) ago · \(live)"
    }
}

struct CCReplySheet: View {
    let item: CCItem
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Reply to \(item.bot)").font(CT.title).foregroundStyle(CT.fg)
                Spacer()
                if let p = item.pill { CCPill(label: p) }
            }
            Text(item.text).font(CT.meta).foregroundStyle(CT.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                ForEach(["OK, go ahead", "No", "Wait"], id: \.self) { q in
                    Button(q) { text = q }.buttonStyle(.bordered)
                }
            }
            TextField("Your answer", text: $text, axis: .vertical).lineLimit(3...8).textFieldStyle(.roundedBorder)
            if let error { Text(error).font(CT.meta).foregroundStyle(CT.toolFail) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button(sending ? "Sending…" : "Send") {
                    sending = true; error = nil
                    Task {
                        let ok = await CommandCenterStore.shared.reply(to: item, text: text.trimmingCharacters(in: .whitespacesAndNewlines))
                        sending = false
                        if ok { dismiss() } else { error = "Couldn't send. Check the connection and try again." }
                    }
                }
                .buttonStyle(.borderedProminent).tint(CT.accent)
                .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 360)
        .presentationDetents([.medium, .large])
    }
}

/// Test hook (Mac): --cc-render <dir> renders the latest snapshot to <dir>/cc_wide.png and <dir>/cc_phone.png, then exits.
enum CCSnapshot {
    @MainActor static func renderIfRequested() async {
        #if os(macOS)
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--cc-render"), a.indices.contains(i + 1) else { return }
        let dir = a[i + 1]
        await CommandCenterStore.shared.refresh()
        guard let p = CommandCenterStore.shared.payload else { print("CCRENDER no payload"); fflush(stdout); exit(2) }
        for (name, w, wide) in [("cc_wide", 1280.0, true), ("cc_phone", 430.0, false)] {
            for (scheme, tag) in [(ColorScheme.light, "light"), (ColorScheme.dark, "dark")] {
                let v = CCContent(payload: p, status: "received just now · live", wide: wide, showFinished: .constant(false))
                    .padding(CT.pagePadding).frame(width: w, alignment: .topLeading).background(CT.bg).environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: v); r.scale = 2
                if let img = r.nsImage, let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t), let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name)_\(tag).png"))
                }
            }
        }
        print("CCRENDER ok \(p.header)"); fflush(stdout); exit(0)
        #endif
    }
}
