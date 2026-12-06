import SwiftUI
import Foundation

/// Updates feed: robot,update messages on the private self-hosted topic example-updates (published by
/// tools/post_update.py and build_install.sh). JSON body: id, ts, type (fix|build|alert|research), title, summary, text.
/// Bodies over ntfy's 4 KB message limit arrive as an attachment and are downloaded. Saved on the device
/// (Application Support/Agents/updates.json); on open it catches up with since=<last ntfy id>, so nothing is missed.
let updatesTopic = "example-updates"

struct UpdateItem: Codable, Identifiable, Hashable {
    let id: String
    var ts: Double
    var type: String
    var title: String
    var summary: String
    var text: String
    var read = false
    var agent: String? = nil        // set for agent-reply entries: tapping opens that chat (NavRouter), not the text
    var project: String? = nil
    var chatTarget: [AnyHashable: Any]? {
        guard let a = agent, Agent(rawValue: a) != nil else { return nil }
        return ["route": "chat", "agent": a, "project": project ?? defaultProjectId]
    }
    /// Older entries without an agent field: only when clear (one agent named + reply/responded wording).
    static func inferAgent(title: String, summary: String) -> String? {
        let t = title + " " + summary
        guard t.range(of: #"\b(repl(y|ied|ies)|respond(ed|s)?|answer(ed|s)?)\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let named = Agent.allCases.filter { t.range(of: "\\b\($0.name)\\b", options: [.regularExpression, .caseInsensitive]) != nil }
        return named.count == 1 ? named[0].rawValue : nil
    }
    var icon: String {
        switch type { case "fix": return "wrench.fill"; case "build": return "hammer.fill"; case "alert": return "exclamationmark.triangle.fill"
                      case "research": return "magnifyingglass"; default: return "bell.fill" }
    }
    var color: Color {
        switch type { case "fix": return .blue; case "build": return .green; case "alert": return .orange; case "research": return .purple; default: return .gray }
    }
}

@MainActor final class Updates: ObservableObject {
    static let shared = Updates()
    @Published private(set) var items: [UpdateItem] = []
    var unread: Int { items.filter { !$0.read }.count }
    private var lastId: String? { get { UserDefaults.standard.string(forKey: "updatesLastId") } set { UserDefaults.standard.set(newValue, forKey: "updatesLastId") } }
    private var lastTime: Double { get { UserDefaults.standard.double(forKey: "updatesLastTime") } set { UserDefaults.standard.set(newValue, forKey: "updatesLastTime") } }
    private let file: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Agents")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("updates.json")
    }()
    private var catching = false

    init() {
        if let d = try? Data(contentsOf: file), let v = try? JSONDecoder().decode([UpdateItem].self, from: d) {
            items = v.map { var u = $0; if u.agent == nil { u.agent = UpdateItem.inferAgent(title: u.title, summary: u.summary) }; return u }
        }
    }
    /// Project deleted: its entries keep their text but no longer open that (gone) chat.
    func dropProject(_ id: String) -> [String] {
        var n = 0
        for i in items.indices where items[i].project == id { items[i].project = nil; items[i].agent = nil; n += 1 }
        if n > 0 { save() }
        return n > 0 ? ["\(n) Updates links"] : []
    }
    private func save() { if let d = try? JSONEncoder().encode(items) { try? d.write(to: file, options: .atomic) } }

    /// Catch-up poll: everything after the last update this device saw (first run: the server's whole cache).
    func catchUp() async {
        guard !catching else { return }
        catching = true; defer { catching = false }
        let since = lastId ?? "all"
        for attempt in 0..<2 {
            if let req = Store.shared.request("/\(updatesTopic)/json?poll=1&since=\(since)"),
               let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 {
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    if let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)) { await ingest(e) }
                }
                return
            }
            if attempt == 0 { await Store.shared.discover() }
        }
    }

    var visible = false                 // Updates tab on screen (no notification for what you're looking at)
    func ingest(_ e: NtfyEvent, live: Bool = false) async {
        guard e.event == "message", e.topic == updatesTopic, (e.tags ?? []).contains("update") else { return }
        var body = e.message.flatMap { $0.data(using: .utf8) }
        if let att = e.attachment, (body.flatMap { try? JSONSerialization.jsonObject(with: $0) }) == nil {   // > 4 KB: body is a file
            body = await Store.shared.fetchFile(att.url)
        }
        if e.time >= lastTime { lastTime = e.time; lastId = e.id }
        guard let body, let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { NSLog("[Updates] undecodable %@", e.id); return }
        let id = (o["id"] as? String) ?? e.id
        var it = UpdateItem(id: id, ts: (o["ts"] as? NSNumber)?.doubleValue ?? e.time, type: (o["type"] as? String) ?? "fix",
                            title: (o["title"] as? String) ?? "Update", summary: (o["summary"] as? String) ?? "", text: (o["text"] as? String) ?? "")
        it.agent = (o["agent"] as? String)?.lowercased() ?? UpdateItem.inferAgent(title: it.title, summary: it.summary)
        it.project = o["project"] as? String
        if let i = items.firstIndex(where: { $0.id == id }) { it.read = items[i].read; items[i] = it }
        else {
            items.append(it)
            if live && Date().timeIntervalSince1970 - e.time < 600 && !(visible && Store.shared.active) { Notifier.postUpdate(it) }
        }
        items.sort { $0.ts > $1.ts }
        save()
    }
    func markRead(_ id: String) { if let i = items.firstIndex(where: { $0.id == id }), !items[i].read { items[i].read = true; save() } }
    func markAllRead() { guard unread > 0 else { return }; for i in items.indices { items[i].read = true }; save() }
}

/// Root: Agents (the existing home) + Updates, with the unread count on the Updates tab.
struct RootTabs: View {
    enum Tab: Hashable { case agents, updates, command, results }
    @ObservedObject var updates = Updates.shared
    @ObservedObject var router = NavRouter.shared
    @ObservedObject var cc = CommandCenterStore.shared
    @State private var tab: Tab = .agents
    @ObservedObject var enf = Enforcer.shared
    var body: some View {
        TabView(selection: $tab) {
            HomeView()
                .tabItem { Label("Agents", systemImage: "bubble.left.and.bubble.right") }
                .tag(Tab.agents)
            UpdatesView()
                .tag(Tab.updates)
                .tabItem {
                    #if os(macOS)
                    Label(updates.unread > 0 ? "Updates (\(updates.unread))" : "Updates", systemImage: "bell")
                    #else
                    Label("Updates", systemImage: "bell")
                    #endif
                }
                .badge(updates.unread)
            CommandCenterView()      // CommandCenter.swift: Grok Bot's Command Center snapshot (public ntfy.sh topic)
                .tag(Tab.command)
                .tabItem { Label("Command", systemImage: "square.grid.3x1.below.line.grid.1x2") }
                .badge(cc.payload?.waiting.count ?? 0)
            EmptyView()   // private results viewer omitted from the public copy
                .tag(Tab.results)
                .tabItem { Label("Results", systemImage: "chart.line.uptrend.xyaxis") }
        }
        .sheet(item: $enf.exceptionDraft) { d in ExceptionSheet(draft: d) }      // long-press "Add exception…" on an enforcer message
        .task { await updates.catchUp() }
        .task { await cc.refresh() }
        .onAppear { select(router.pending); router.maybeSelfTest(); if CommandLine.arguments.contains("--open-command-center") { tab = .command }; if CommandLine.arguments.contains("--open-updates") { tab = .updates }; if CommandLine.arguments.contains("--open-results") { tab = .results }; ResultsStore.shared.maybeSelfTest() }
        .onChange(of: router.tick) { select(router.last) }
    }
    private func select(_ r: NavRouter.Route?) {
        switch r {
        case .chat?:
            // An open Updates entry would cover the chat: UpdatesView closes it on the same tick; switch right after.
            if router.updateDetailOpen { Task { try? await Task.sleep(for: .milliseconds(350)); tab = .agents } } else { tab = .agents }
        case .update?: tab = .updates
        case .results?: tab = .results
        case nil: break
        }
    }
}

struct UpdatesView: View {
    @ObservedObject var updates = Updates.shared
    @ObservedObject var router = NavRouter.shared
    @State private var open: UpdateItem?
    var body: some View {
        NavigationStack {
            List {
                if updates.items.isEmpty {
                    Text("No updates yet").foregroundStyle(.secondary)
                }
                ForEach(updates.items) { u in
                    HStack(spacing: 6) {
                        Button { tap(u) } label: { UpdateRow(item: u) }.buttonStyle(.plain)
                        if u.chatTarget != nil {       // entries that open a chat keep their full text one tap away
                            Button { open = u; updates.markRead(u.id) } label: { Image(systemName: "info.circle") }
                                .buttonStyle(.borderless).help("Details")
                        }
                    }
                    .contextMenu { Button("Details") { open = u; updates.markRead(u.id) } }
                }
            }
            .refreshable { await updates.catchUp() }
            .navigationTitle("Updates")
            .toolbar {
                ToolbarItem { Button("Mark all read") { updates.markAllRead() }.disabled(updates.unread == 0) }
            }
            .sheet(item: $open) { u in UpdateDetail(item: u) { open = nil } }
        }
        .background(BlackScreenProbe("updates"))
        .onAppear { updates.visible = true; consume() }
        .onDisappear { updates.visible = false }
        .onChange(of: router.pending) { consume() }
        .onChange(of: open?.id) { router.updateDetailOpen = open != nil }
        .onChange(of: router.tick) { if case .chat? = router.last { open = nil; router.updateDetailOpen = false } }   // a chat route closes the entry
        .onChange(of: updates.items) { consume() }      // cold launch: the entry may arrive after the tap
    }
    /// Agent-reply entries open that agent's chat through the same router as a notification tap; others open the text.
    private func tap(_ u: UpdateItem) {
        updates.markRead(u.id)
        if let t = u.chatTarget { NavRouter.shared.open(t, via: "update \(u.id)") } else { open = u }
    }
    private func consume() {
        guard case .update(let id)? = NavRouter.shared.pending else { return }
        Task { await updates.catchUp() }
        guard let u = updates.items.first(where: { $0.id == id }) else { return }
        NavRouter.shared.pending = nil
        open = u; updates.markRead(id)
        NSLog("[Route] opened update %@", id)
    }
}

struct UpdateRow: View {
    let item: UpdateItem
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.icon).foregroundStyle(item.color).frame(width: 22).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.title).font(.subheadline.weight(item.read ? .regular : .semibold)).lineLimit(2)
                    Spacer(minLength: 4)
                    Text(Date(timeIntervalSince1970: item.ts).formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                }
                if !item.summary.isEmpty { Text(item.summary).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
            }
            Circle().fill(item.read ? Color.clear : Color.blue).frame(width: 8, height: 8).padding(.top, 6)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }
}

/// Full text, same chunked markdown rendering as MailDetail (big texts never block the first frame).
struct UpdateDetail: View {
    let item: UpdateItem
    var close: () -> Void
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon).foregroundStyle(item.color)
                        Text(item.type.capitalized).font(.caption.weight(.semibold)).foregroundStyle(item.color)
                        Spacer()
                        Text(Date(timeIntervalSince1970: item.ts).formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(item.title).font(.headline)
                    if !item.summary.isEmpty { Text(item.summary).font(.subheadline).foregroundStyle(.secondary) }
                    Divider()
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(MailText.chunks(item.text).enumerated()), id: \.offset) { _, c in RichText(text: c) }
                    }
                }
                .padding()
                .frame(maxWidth: 720, alignment: .leading)
            }
            .navigationTitle("Update")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
        }
        .background(BlackScreenProbe("update"))
        #if os(macOS)
        .frame(minWidth: 600, minHeight: 520)
        #endif
    }
}
