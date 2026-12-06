import SwiftUI
import MarkdownUI
import PhotosUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

let youColor = Color.blue
/// Sender label on your own bubbles and previews (instead of "You").
var meName: String { UserDefaults.standard.string(forKey: "senderName") ?? "Satoshi" }
#if os(macOS)
let bodyFont = Font.title3
#else
let bodyFont = Font.body
#endif


/// Chat chrome: "cli" (default) = terminal transcript identical to each agent CLI; "bubbles" = Messages-style.
enum ChatDisplay {
    static var mode: String {
        let v = UserDefaults.standard.string(forKey: "chatDisplay")
        return (v == "bubbles") ? "bubbles" : "cli"
    }
    static var isCLI: Bool { mode == "cli" }
    static let bg = Color(white: 0.045)
    static let fg = Color(white: 0.90)
    static let muted = Color(white: 0.55)
    static let dim = Color(white: 0.38)
    static let rule = Color(white: 0.18)
}

func cliDuration(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds)s" }
    let m = seconds / 60, s = seconds % 60
    return s == 0 ? "\(m)m" : "\(m)m \(s)s"
}

/// Per-agent CLI turn verbs from the real panes (Cooked/Crunched · Thought · worked).
func cliTurnTitle(_ agent: Agent, seconds: Int, live: Bool, grouped: Bool) -> String {
    let who = grouped ? "\(agent.name) " : ""
    if live {
        switch agent {
        case .claude: return "\(who)working…"
        case .grok: return "◆ Thought…"
        case .codex: return "\(who)working…"
        }
    }
    switch agent {
    case .claude:
        let verb = seconds >= 60 ? "Crunched" : "Cooked"
        return "✻ \(who)\(verb) for \(cliDuration(seconds))"
    case .grok:
        return "◆ Thought for \(cliDuration(seconds))"
    case .codex:
        return "\(who)worked for \(cliDuration(seconds))"
    }
}

/// Prefer publisher `⏱ … · turn_duration_ms=N` (Claude system turn_duration) over wall-clock fold time.
func cliSecondsFromLines(_ lines: [Msg], fallback: Int) -> Int {
    for m in lines.reversed() {
        for line in m.text.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            if let r = s.range(of: "turn_duration_ms=") {
                let n = s[r.upperBound...].prefix(while: { $0.isNumber })
                if let ms = Int(n), ms > 0 { return max(1, Int((Double(ms) / 1000.0).rounded())) }
            }
            if s.hasPrefix("⏱ ") {
                // "⏱ Crunched for 2m 8s" / "⏱ Cooked for 43s"
                let body = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if let sec = cliParseDuration(body) { return sec }
            }
        }
    }
    return max(1, fallback)
}

func cliParseDuration(_ s: String) -> Int? {
    // Pull the "for Xm Ys" / "for Ns" segment.
    guard let r = s.range(of: #"for\s+((?:\d+m(?:\s+\d+s)?)|(?:\d+s))"#, options: .regularExpression) else { return nil }
    let frag = String(s[r]).replacingOccurrences(of: "for", with: "").trimmingCharacters(in: .whitespaces)
    var total = 0
    if let mr = frag.range(of: #"(\d+)m"#, options: .regularExpression) {
        let n = frag[mr].prefix(while: { $0.isNumber })
        total += (Int(n) ?? 0) * 60
    }
    if let sr = frag.range(of: #"(\d+)s"#, options: .regularExpression) {
        let n = frag[sr].prefix(while: { $0.isNumber })
        total += Int(n) ?? 0
    }
    return total > 0 ? total : nil
}


func copyToClipboard(_ s: String) {
    #if os(iOS)
    UIPasteboard.general.string = s
    #else
    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
    #endif
}

struct HomeView: View {
    @ObservedObject var store = Store.shared
    @ObservedObject var router = NavRouter.shared
    @State private var path: [Chat] = CommandLine.arguments.contains("--home") ? [] : [.group(defaultProjectId)]      // Group chat is the landing view (--home: test hook)
    /// Home pushes outside the chat path: one isPresented destination for all of them (several isPresented
    /// destinations on one view made SwiftUI pop/blank each other). Test hooks: --open-gemma / --open-dashboard / --open-suggestions.
    enum HomePane { case gemma, jobs, suggestions }
    @State private var pane: HomePane?
    private var paneShown: Binding<Bool> { Binding(get: { pane != nil }, set: { if !$0 { pane = nil } }) }
    @State private var creating = false
    @State private var live = false
    @State private var deleting: Project?
    var body: some View {
        NavigationStack(path: $path) {
            List {
                // Order (2026-10-24): Live, agent chips, Local Gemma, Project Session, Usage (Claude/Codex/Grok),
                // Projects.
                // 2026-11-30 polish: one header style, neutral icons, live agent status (idle_status.json) instead of brand colors.
                Section {
                    // Agent chips: live state from the PC idle watcher (same source as Enforcers > Live status).
                    HStack(spacing: 8) {
                        ForEach(store.ranked) { a in
                            Button { path.append(.agent(a, defaultProjectId)) } label: { AgentChip(agent: a, msgs: store.msgs(a, defaultProjectId), next: store.nextAgent == a) }
                                .buttonStyle(.plain)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                } header: {
                    homeHeader("Agents")
                }
                Section {
                    Button { live = true } label: { LiveRow() }.buttonStyle(.plain)
                    // Direct chat with the local model on the PC (GemmaChat.swift) — separate from the agent group chats.
                    Button { pane = .gemma } label: { GemmaRow().contentShape(Rectangle()) }.buttonStyle(.plain)
                } header: {
                    homeHeader("PC")
                }
                Section {
                    // Grok Bot's own jobs (Dashboard.swift; PC collector D:\gate_bench\dashboard, ntfy example-dashboard).
                    Button { pane = .suggestions } label: { EnforcerRow().contentShape(Rectangle()) }.buttonStyle(.plain)
                    Button { pane = .jobs } label: { DashboardRow().contentShape(Rectangle()) }.buttonStyle(.plain)
                } header: {
                    homeHeader("Oversight")
                }
                Section {
                    NavigationLink(value: Chat.group(defaultProjectId)) { GroupRow(project: defaultProject) }     // primary entry
                } header: {
                    homeHeader(projectName)
                }
                Section {
                    UsageBar()
                        .listRowInsets(EdgeInsets())
                } header: {
                    homeHeader("Usage")
                }
                if !store.projects.isEmpty {
                    Section {
                        ForEach(store.allProjects.dropFirst()) { p in
                            NavigationLink(value: Chat.group(p.id)) { ProjectRow(project: p) }
                                .contextMenu {
                                    if store.canDelete(p) {
                                        Button(role: .destructive) { deleting = p } label: { Label("Delete Project", systemImage: "trash") }
                                    }
                                }
                        }
                    } header: {
                        homeHeader("Projects")
                    }
                }
            }
            .onAppear { IdleStatusModel.shared.start() }      // live agent states for the chips
            .task {     // test hooks (pushing at init time is ignored by NavigationStack)
                try? await Task.sleep(for: .seconds(1))
                let a = CommandLine.arguments
                if let i = a.firstIndex(of: "--qa-enfpage-fixture"), a.indices.contains(i + 1) {
                    Enforcer.shared.loadFixture(a[i + 1])
                }
                if a.contains("--open-dashboard") { pane = .jobs }
                else if a.contains("--open-suggestions") { pane = .suggestions }
                else if a.contains("--open-gemma") { pane = .gemma }
                if let i = a.firstIndex(of: "--open-chat"), a.indices.contains(i + 1), let ag = Agent(rawValue: a[i + 1]) {
                    path = [.group(defaultProjectId), .agent(ag, defaultProjectId)]
                }
            }
            .navigationDestination(isPresented: paneShown) {
                switch pane {
                case .jobs: DashboardView()
                case .suggestions: EnforcerListView()
                case .gemma, nil:
                    GemmaChatView(autoSend: GemmaChat.takeAutoSend())
                    #if os(iOS)
                        .toolbar(.hidden, for: .tabBar)
                    #endif
                }
            }
            .navigationTitle("")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem { Button { creating = true } label: { Image(systemName: "plus") }.help("New project") }
                ToolbarItem {
                    Button { FilesPresenter.shared.startDir = nil; FilesPresenter.shared.startQuery = ""; FilesPresenter.shared.open = true } label: { Image(systemName: "folder") }
                        .help("Project files").accessibilityLabel("Project files")
                }
                ToolbarItem { NavigationLink { FiltersView() } label: { Image(systemName: "gearshape") } }
            }
            .sheet(isPresented: $creating) {
                NewProjectSheet { p in
                    creating = false
                    withAnimation(.spring(duration: 0.45, bounce: 0.2)) { path = [.group(p.id)] }
                }
            }
            .onAppear {
                consumeRoute()
                #if os(iOS)
                _ = KeyboardInset.shared          // start listening to keyboard frames from the first screen
                if CommandLine.arguments.contains("--qa-stale-kb") { KeyboardInset.shared.h = 330 }      // QA: a keyboard inset left over with no keyboard; must self-clear
                #endif
            }
            .onChange(of: router.pending) { consumeRoute() }
            .onChange(of: router.closedProject?.tick) {
                if let id = router.closedProject?.id, path.contains(where: { $0.project == id }) { path = [] }
            }
            .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete", role: .destructive) { if let p = deleting { store.deleteProject(p.id) }; deleting = nil }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("Removes the project and all its conversations, messages, drafts and settings on this iPhone and Mac. The agents' own sessions and files on the PC aren't touched.")
            }
            .navigationDestination(for: Chat.self) { chat in
                ChatView(chat: chat)
                #if os(iOS)
                    .toolbar(.hidden, for: .tabBar)          // chats keep the full height for the composer
                #endif
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $live) { LiveView(close: { live = false }) }
            #else
            .sheet(isPresented: $live) { LiveView(close: { live = false }) }
            #endif
        }
    }
    /// Notification tap -> that chat, from any screen: close covers/sheets, then group (back target) + the agent chat.
    private func consumeRoute() {
        guard case .chat(let c)? = router.pending else { return }
        router.pending = nil
        live = false; creating = false; pane = nil
        let want: [Chat] = c.isGroup ? [c] : [.group(c.project), c]
        #if os(iOS)
        KeyboardInset.shared.settle()          // a notification tap always ends with no stale keyboard space, whether or not the chat changes
        #endif
        ChatView.routedAt = Date()             // a notification tap still records the route; the chat lands at the first unseen reply
        NotificationCenter.default.post(name: ChatView.routeOpened, object: nil)
        if path == want { NSLog("[Route] chat %@ already open, no-op", "\(c)"); return }      // no re-push / reload
        path = want
        NSLog("[Route] opened chat %@", "\(c)")
    }
}

/// A non-default project on home: name, its agents' dots, last message, unread count.
struct ProjectRow: View {
    let project: Project
    @ObservedObject var store = Store.shared
    var body: some View {
        let last = project.agentList.flatMap { a in store.msgs(a, project.id).filter { $0.kind != .thinking }.map { (a, $0) } }.max { $0.1.time < $1.1.time }
        HStack(spacing: 10) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(project.name).font(.headline)
                    HStack(spacing: 3) { ForEach(project.agentList) { Dot(color: $0.color, size: 6) } }
                    Spacer()
                    let n = store.unread(project: project.id)
                    if n > 0 { Text("\(n)").font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 1).background(Color.red, in: Capsule()) }
                    if let last { Text(last.1.time, format: .relative(presentation: .named)).font(.caption2).foregroundStyle(.secondary) }
                }
                Text(last.map { ($0.1.kind == .user ? "\($0.1.sender ?? meName) → \($0.0.name): " : "\($0.0.name): ") + ($0.1.thumb ? "👍" : stripProject($0.1.text)) } ?? "No messages yet")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// New project: name (autofocus), agents (default all), optional first message sent to one or more of them.
struct NewProjectSheet: View {
    var created: (Project) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var agents: Set<Agent> = Set(Agent.allCases)
    @State private var first = ""
    @State private var sendTo: Set<Agent> = Set(Agent.allCases)
    @State private var busy = false
    @State private var claudeSubagents = false       // per-project (thread) sub-agents for Claude: default OFF
    @FocusState private var nameFocused: Bool
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var targets: [Agent] { Agent.allCases.filter { agents.contains($0) && sendTo.contains($0) } }
    private var canCreate: Bool {
        !trimmed.isEmpty && !agents.isEmpty && !busy && (first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !targets.isEmpty)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Project name", text: $name).focused($nameFocused).font(.title3)
                        .onSubmit { if canCreate { create() } }
                }
                Section {
                    chips(Agent.allCases, selection: $agents)
                } header: { Text("Agents") } footer: { Text("Agents are shared across projects for now.") }
                Section {
                    TextField("First message (optional)", text: $first, axis: .vertical).lineLimit(1...5)
                    if !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack { Text("Send to").font(.caption).foregroundStyle(.secondary); chips(Agent.allCases.filter { agents.contains($0) }, selection: $sendTo) }
                    }
                } header: { Text("First message") }
                if agents.contains(.claude) {
                    Section {
                        Toggle("Claude sub-agents in this project", isOn: $claudeSubagents)
                    } footer: { Text("Recorded on the PC and applied when Claude's session for this project is (re)started; the running session doesn't change. The switch in Claude's chat changes the live session.") }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New project")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Create", action: create).disabled(!canCreate) }
            }
            .onAppear { Task { try? await Task.sleep(for: .milliseconds(350)); nameFocused = true } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
    func chips(_ list: [Agent], selection: Binding<Set<Agent>>) -> some View {
        HStack(spacing: 8) {
            ForEach(list) { a in
                let on = selection.wrappedValue.contains(a)
                Button {
                    if on { selection.wrappedValue.remove(a) } else { selection.wrappedValue.insert(a) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.caption)
                        Text(a.name).font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(on ? a.color : .secondary)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(on ? a.color.opacity(0.15) : Color.gray.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
    func create() {
        guard canCreate else { return }
        busy = true
        let msg = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let order = Agent.allCases.filter { agents.contains($0) }
        let to = targets
        Task {
            let p = await Store.shared.createProject(name: trimmed, agents: order)
            if order.contains(.claude) { Store.shared.setSubagents(.claude, on: claudeSubagents, scope: "session", sessionID: p.id) }
            if !msg.isEmpty { for a in to { Task { _ = await Store.shared.send(msg, to: a, project: p.id) } } }
            created(p)
        }
    }
}

/// Small tapback badge on an agent bubble (red ring if the 👍 "go" couldn't be sent). Tap removes it.
struct ReactionBadge: View {
    let r: String
    var failed = false
    var remove: () -> Void
    var body: some View {
        Button(action: remove) {
            Text(r).font(.system(size: 13)).padding(4)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(failed ? Color.red : Color.gray.opacity(0.3), lineWidth: failed ? 1.5 : 0.5))
        }
        .buttonStyle(.plain).offset(x: 8, y: -12)
        .help(failed ? "Couldn't send \"go\": tap to remove, react again to retry" : "Tap to remove")
    }
}

/// Sub-agents switch for one agent: shows only what the PC reported (never optimistic).
struct SubagentsMenu: View {
    let agent: Agent
    @ObservedObject var store = Store.shared
    var body: some View {
        let st = store.subagents[agent]
        Menu {
            Toggle(isOn: Binding(get: { st?.on ?? false }, set: { store.setSubagents(agent, on: $0) })) {
                Label("Sub-agents", systemImage: "person.2.badge.gearshape")
            }
            .disabled(store.subagentsPending.contains(agent) || st == nil)
            Text(SubagentsMenu.status(agent, st, pending: store.subagentsPending.contains(agent), error: store.subagentsError[agent]))
        } label: {
            Image(systemName: st?.on == false ? "person.2.slash" : "person.2")
        }
        .help("Sub-agents for \(agent.name)")
        .onAppear { if st == nil { store.querySubagents() } }
    }
    static func status(_ a: Agent, _ st: Store.SubagentState?, pending: Bool, error: String?) -> String {
        if pending { return "Applying…" }
        if let error { return error }
        guard let st else { return "Sub-agents: checking…" }
        if st.restartNeeded { return "\(st.on ? "On" : "Off") · restart \(a.name) to apply" }
        return "\(st.on ? "On" : "Off")" + (st.note.isEmpty ? "" : " · \(st.note)")
    }
}

/// "Loading messages…" that appears only if loading takes longer than ~1 s.
struct DelayedLoading: View {
    @State private var show = false
    var body: some View {
        VStack(spacing: 8) { ProgressView(); Text("Loading messages…").font(.callout).foregroundStyle(.secondary) }
            .opacity(show ? 1 : 0)
            .allowsHitTesting(false)
            .task { try? await Task.sleep(for: .seconds(1)); show = true }
    }
}

struct Dot: View {
    let color: Color
    var size: CGFloat = 9
    var body: some View { Circle().fill(color).frame(width: size, height: size) }
}

/// Agent / You label with its colored dot.
struct NameTag: View {
    let name: String
    let color: Color
    var body: some View {
        HStack(spacing: 5) { Dot(color: color); Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(color) }
    }
}

struct GroupRow: View {
    var project = defaultProject
    @ObservedObject var store = Store.shared
    var body: some View {
        let last = store.msgs.flatMap { a, ms in ms.filter { $0.kind != .thinking && $0.project == project.id }.map { (a, $0) } }.max { $0.1.time < $1.1.time }
        let unread = store.unread(project: project.id)
        HStack(alignment: .top, spacing: 12) {
            HomeIcon(systemName: "person.3.fill", tint: .primary)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Group chat").font(.headline)
                    Spacer()
                    if unread > 0 { Text("\(unread)").font(.caption.bold()).foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 2).background(Color.red, in: Capsule()) }
                    if let last { Text(last.1.time, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary) }
                }
                Text(last.map { ($0.1.kind == .user ? "\($0.1.sender ?? meName) → \($0.0.name): " : "\($0.0.name): ") + ($0.1.thumb ? "👍" : stripProject($0.1.text)) } ?? "No messages yet")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Compact weekly-usage bar: per agent, used vs limit + how far into the weekly cycle. "unknown" when there's no source.
/// sending (spinner) -> queued (clock, how long) -> delivered (check + time, only on a real transcript pickup).
/// No ack after 15 min -> amber "not picked up". Never a check without the agent's own transcript showing it.
/// Live voice preview: buffered (held) text dimmed + the live part; wraps and grows, scrolls (pinned to the bottom)
/// once it is taller than ~40% of the screen.
struct VoicePreviewText: View {
    let held: String, live: String, placeholder: String
    var claude = false
    var onTap: (() -> Void)? = nil
    @State private var h: CGFloat = 20
    private var maxH: CGFloat {
        #if os(iOS)
        return UIScreen.main.bounds.height * 0.4
        #else
        return (NSScreen.main?.visibleFrame.height ?? 900) * 0.4
        #endif
    }
    private var text: Text {
        let night = claude && NightMode.shared.isActive
        let quiet = night ? CT.placeholder : Color.secondary
        let ink = night ? CT.fg : Color.primary
        if held.isEmpty && live.isEmpty { return Text(placeholder).foregroundColor(quiet) }
        if held.isEmpty { return Text(live).foregroundColor(ink) }
        return Text(held).foregroundColor(quiet) + Text(live.isEmpty ? " …" : " " + live).foregroundColor(ink)
    }
    var body: some View {
        ScrollViewReader { sp in
            ScrollView(.vertical, showsIndicators: h > maxH) {
                text.font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture { onTap?() }
                    .background(GeometryReader { g in Color.clear.preference(key: PreviewHeight.self, value: g.size.height) })
                    .id("previewEnd")
            }
            .frame(height: max(18, min(h, maxH)))
            .onPreferenceChange(PreviewHeight.self) { v in h = v }
            .onChange(of: held + live) { sp.scrollTo("previewEnd", anchor: .bottom) }
        }
    }
}
struct PreviewHeight: PreferenceKey {
    static let defaultValue: CGFloat = 20
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// "Holding" state for a voice hold draft: buffered text, Send / Cancel (and Resume once the mic went off).
struct HoldBanner: View {
    let hold: Voice.HoldDraft
    let live: Bool
    var claude = false
    @ObservedObject var voice = Voice.shared
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let warm = claude && night.isActive
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "pause.circle.fill").foregroundStyle(warm ? CT.warn : Color.orange)
                Text(hold.micOff ? "Holding for \(hold.agent.name) · mic off" : live ? "Holding for \(hold.agent.name) · listening" : "Holding for \(hold.agent.name) · say more, or \"send it\"")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(warm ? CT.fg : Color.primary)
                Spacer(minLength: 4)
                if hold.micOff { Button("Resume") { voice.resumeHold(hold.agent) }.font(.caption.weight(.semibold)) }
                Button("Send") { voice.sendHold(hold.agent) }.font(.caption.weight(.semibold))
                Button { voice.cancelHold(hold.agent) } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(warm ? CT.dim : Color.secondary).help("Cancel the held message")
            }
            .buttonStyle(.plain)
            .tint(warm ? CT.accent : Color.accentColor)
            if !live && !hold.text.isEmpty {
                ScrollView { Text(hold.text).font(.caption).foregroundStyle(warm ? CT.fg : Color.primary).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 90)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background((warm ? CT.warn : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DeliveryLine: View {
    let msg: Msg
    let agent: Agent
    var claude = false
    @ObservedObject var store = Store.shared
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let warm = claude && night.isActive
        let fail = warm ? CT.toolFail : Color.red
        let wait = warm ? CT.warn : Color.orange
        let quiet = warm ? CT.dim : Color.secondary
        let tint = warm ? agent.chatColor : agent.color
        TimelineView(.periodic(from: .now, by: store.sendNowAt[msg.id] == nil ? 5 : 2)) { ctx in
            let d = store.delivery(msg, agent)
            HStack(spacing: 4) {
                switch d {
                case .sending:
                    ProgressView().controlSize(.mini).tint(warm ? CT.accent : Color.accentColor); Text("sending")
                case .failed:
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(fail)
                    Text(store.retrying.contains(msg.id) ? "not sent · retrying · tap to retry now" : "not sent · tap to retry").foregroundStyle(fail)
                case .queued(let since, let via, let busy):
                    Image(systemName: "clock")
                    Text("queued \(ago(since, ctx.date))" + (busy == true ? " · \(agent.name) busy" : "") + (via == nil ? "" : ""))
                    if (via ?? "").hasPrefix("cancel too late") {
                        Text("· cancel too late, already typed into \(agent.name)").foregroundStyle(wait)
                    } else if let t = store.sendNowAt[msg.id], ctx.date.timeIntervalSince(t) < 20 {
                        Text("· sending now…")
                    } else {
                        Button { store.sendNow(msg, agent) } label: { Text("Send now").fontWeight(.semibold) }
                            .buttonStyle(.plain).foregroundStyle(tint)
                            .help("Ask \(agent.name) to take this now instead of waiting for its turn to end")
                        Button { store.cancelQueued(msg, agent) } label: { Text("Cancel").fontWeight(.semibold) }
                            .buttonStyle(.plain).foregroundStyle(quiet)
                            .help("Remove this from \(agent.name)'s queue so it is not delivered")
                    }
                case .stale(let since):
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text("not picked up · \(ago(since, ctx.date))")
                    if store.sendNowAt[msg.id].map({ ctx.date.timeIntervalSince($0) < 20 }) != true {
                        Button { store.sendNow(msg, agent) } label: { Text("Send now").fontWeight(.semibold) }.buttonStyle(.plain).foregroundStyle(tint)
                        Button { store.cancelQueued(msg, agent) } label: { Text("Cancel").fontWeight(.semibold) }
                            .buttonStyle(.plain).foregroundStyle(quiet)
                            .help("Remove this from \(agent.name)'s queue so it is not delivered")
                    }
                case .awaitingPC:
                    ProgressView().controlSize(.mini).tint(warm ? CT.accent : Color.accentColor); Text("sent · waiting for PC")
                    Button { store.cancelQueued(msg, agent) } label: { Text("Cancel").fontWeight(.semibold) }
                        .buttonStyle(.plain).foregroundStyle(quiet)
                        .help("Cancel before the PC confirms delivery")
                case .cancelled:
                    Image(systemName: "xmark.circle").foregroundStyle(quiet)
                    Text("cancelled")
                case .cancelPending(let since):
                    ProgressView().controlSize(.mini).tint(warm ? CT.accent : Color.accentColor)
                    Text("cancel sent · waiting for PC \(ago(since, ctx.date))").foregroundStyle(wait)
                case .notDelivered(_, let reason):
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(fail)
                    Text(reason == nil ? "not delivered" : "failed · \(reason!)").foregroundStyle(fail).lineLimit(1)
                    Button { store.resend(msg, agent) } label: { Text(reason == nil ? "Retry" : "Resend").fontWeight(.semibold) }
                        .buttonStyle(.plain).foregroundStyle(fail)
                        .help("Publish this message to \(agent.name) again")
                case .delivered(let at):
                    Image(systemName: "checkmark")
                    Text("delivered \(at.formatted(date: .omitted, time: .shortened))" + (store.cancelRequested[msg.id] != nil ? " · cancel was too late" : ""))
                case .none:
                    Text(msg.time, style: .time)
                }
            }
            .font(.caption2)
            .foregroundStyle(d.isStale ? wait : quiet)
            .help(help(d))
            .contentShape(Rectangle())
            .onTapGesture { if case .failed = d { store.retryNow(msg.id) } }
        }
    }
    func ago(_ t: Date, _ now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(t)))
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \((s % 3600) / 60)m"
    }
    func help(_ d: Delivery) -> String {
        switch d {
        case .queued(_, let via, let busy): return "Published; waiting for \(agent.name) to take it as a turn" + (via.map { " (\($0)" + (busy == true ? ", agent was mid-turn)" : ")") } ?? "")
        case .delivered: return "\(agent.name)'s session took this as its user turn (seen in its transcript)"
        case .stale: return "Queued on the PC, but no pickup seen in \(agent.name)'s transcript for 15+ minutes"
        case .awaitingPC: return "Published; waiting for the PC to confirm it reached \(agent.name)"
        case .cancelled: return "Cancelled before \(agent.name) took this as a turn"
        case .cancelPending: return "Cancel sent; the PC has not confirmed it dropped this yet, so it may still reach \(agent.name)"
        case .notDelivered(_, let r): return r.map { "The PC reported it couldn't deliver this: " + $0 } ?? "No confirmation from the PC: it went quiet for 90 s, or 5 min passed with no ack. Retry publishes it again."
        default: return ""
        }
    }
}
extension Delivery { var isStale: Bool { if case .stale = self { return true }; return false } }

/// Folded thinking/activity row; tap opens the steps in a sheet ("Grok · Thinking") with a pinned Done.
struct ActivityRow: View {
    let lines: [Msg]
    let agent: Agent
    let live: Bool
    let title: String
    var open: (ActivityTarget) -> Void = { _ in }
    var body: some View {
        let cli = ChatDisplay.isCLI
        Button { open(ActivityTarget(agent: agent, startId: lines.first?.id ?? "", fallback: lines)) } label: {
            HStack(spacing: 6) {
                if live {
                    if cli { ProgressView().controlSize(.small).tint(ChatDisplay.muted) }
                    else { ProgressView().controlSize(.small) }
                }
                else if cli {
                    Text(agent == .grok ? "◆" : agent == .codex ? "•" : "●")
                        .font(.system(size: agent == .grok ? 11 : 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(live ? agent.color : ChatDisplay.muted)
                } else { Dot(color: agent.chatColor, size: 7) }
                Text(title)
                    .font(cli ? .system(size: 12, weight: live ? .semibold : .regular, design: .monospaced) : .caption)
                    .fontWeight(cli ? .regular : (live ? .bold : .regular))
                    .foregroundStyle(live ? (cli ? ChatDisplay.fg : agent.chatColor) : (cli ? ChatDisplay.muted : CT.quiet))
                if live { Text(lines.last.map { summary($0.text) } ?? "").font(cli ? .system(size: 12, design: .monospaced) : .caption).foregroundStyle(cli ? ChatDisplay.dim : CT.quiet).lineLimit(1) }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(cli ? ChatDisplay.dim : CT.quiet)
                Spacer(minLength: 0)
            }
            .padding(cli ? (live ? 4 : 1) : (live ? 8 : 2))
            .background(cli ? (live ? ChatDisplay.rule.opacity(0.55) : .clear) : (live ? agent.chatColor.opacity(0.08) : .clear), in: RoundedRectangle(cornerRadius: cli ? 4 : 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    /// One-line preview for the live working row. Prefer a tool/step title over "⎿ output" or omission notices.
    func summary(_ t: String) -> String {
        let skip: (Substring) -> Bool = { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.hasPrefix("```") { return true }
            if s == "⎿ output" || s.hasPrefix("⎿ output") { return true }
            if s.hasPrefix("_…") || s.contains("earlier steps omitted") { return true }
            return false
        }
        guard var line = t.split(separator: "\n").first(where: { !skip($0) }).map(String.init) else { return "" }
        // Drop CLI glyphs the Blocks view would re-add as markers.
        while let c = line.first, "⏺●✻◆⟐$•".contains(c) || c == " " { line = String(line.dropFirst()) }
        if line.hasPrefix("⎿") { line = String(line.drop(while: { $0 == "⎿" || $0 == " " })) }
        // "**Bash**(`…`)" / "**Shell**(`…`)" → "Bash …" for the caption.
        line = line.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "$1", options: .regularExpression)
        line = line.replacingOccurrences(of: "`", with: "")
        return line
    }
}


/// Which Codex "Worked" rows are expanded (keyed by the turn's first message id). In memory only: every row, old history
/// included, starts collapsed on launch.
@MainActor final class CodexFold: ObservableObject {
    static let shared = CodexFold()
    @Published var open = Set<String>()         // ids flipped from the default (collapsed)
    let allOpen = CommandLine.arguments.contains("--codex-expand-all")   // test hook only: default expanded (screenshots)
    func isOpen(_ id: String) -> Bool { allOpen != open.contains(id) }
    func toggle(_ id: String) { if open.contains(id) { open.remove(id) } else { open.insert(id) } }
}

/// Codex only: a turn's thinking/interim content (Ran lines, $ commands, working prose) as ONE dim row,
/// "› Worked · N steps" (live: "› Working · N steps" + spinner). Tap expands the full CliTurnBlock inline; tap again collapses.
struct CodexWorkedRow: View {
    let lines: [Msg]
    let agent: Agent
    let seconds: Int
    let live: Bool
    var grouped = true
    var open: (ActivityTarget) -> Void = { _ in }
    @ObservedObject var fold = CodexFold.shared
    private var key: String { lines.first?.id ?? "" }
    var body: some View {
        let expanded = fold.isOpen(key)
        VStack(alignment: .leading, spacing: 3) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { fold.toggle(key) } } label: {
                HStack(spacing: 6) {
                    Text(expanded ? "\u{2304}" : "\u{203A}")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ChatDisplay.dim)
                        .frame(width: 10)
                    Text(title)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(ChatDisplay.muted)
                    if live { ProgressView().controlSize(.mini).tint(ChatDisplay.muted) }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                CliTurnBlock(lines: lines, agent: agent, seconds: seconds, live: live, grouped: false, open: open)
                    .padding(.leading, 16)
            }
        }
    }
    private var steps: Int {
        CliTurnBlock.deduped(lines, agent: agent).reduce(0) { n, m in
            let t = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("\u{23F1}") || t.contains("turn_duration_ms=") { return n }
            return n + max(1, CliTurnBlock.blocks(of: t).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("\u{23F1}") }.count)
        }
    }
    private var title: String {
        let n = steps
        let who = grouped ? agent.name + " " : ""
        let verb = live ? (grouped ? "working" : "Working") : (grouped ? "worked" : "Worked")
        return "\(who)\(verb) \u{00B7} \(n) step\(n == 1 ? "" : "s")"
    }
}

/// CLI-density turn: flush mono stream of tool/thought steps (not an iMessage "worked for" chip).
struct CliTurnBlock: View {
    let lines: [Msg]
    let agent: Agent
    let seconds: Int
    let live: Bool
    var grouped = true
    var open: (ActivityTarget) -> Void = { _ in }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if grouped {
                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(agent.color)
                    if live {
                        ProgressView().controlSize(.mini).tint(ChatDisplay.muted)
                    }
                    Spacer(minLength: 0)
                }
            }
            ForEach(Self.deduped(lines, agent: agent)) { m in
                // Publisher may attach `⏱ … turn_duration_ms=` for the footer; don't render it twice.
                let t = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !(t.hasPrefix("⏱") || t.contains("turn_duration_ms=")) {
                    Blocks(text: m.text, color: agent.color, compact: true, agent: agent, cli: true)
                }
            }
            Button { open(ActivityTarget(agent: agent, startId: lines.first?.id ?? "", fallback: lines)) } label: {
                HStack(spacing: 4) {
                    Text(cliTurnTitle(agent, seconds: cliSecondsFromLines(lines, fallback: seconds), live: live, grouped: false))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(ChatDisplay.muted)
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(ChatDisplay.dim)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
    }
    /// Drop consecutive identical / prefix-superset thinking msgs (triple-publish + growing assemble)
    /// and collapse repeat ◆/⟐/◇ Thought|Explored|Ran blocks so the turn matches CLI once-each.
    static func deduped(_ lines: [Msg], agent: Agent) -> [Msg] {
        // 1) Drop empty / duration-meta; prefer later msg when earlier is a prefix of it (growing buffer republish).
        var kept: [Msg] = []
        for m in lines {
            let t = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("⏱") || t.contains("turn_duration_ms=") { continue }
            if let last = kept.last {
                let lt = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if lt == t { continue }
                // Later supersedes earlier when it re-emits the same blocks plus more (triple publisher race).
                if t.hasPrefix(lt) || Self.blocks(of: t).starts(with: Self.blocks(of: lt)) {
                    var nm = Msg(id: m.id, time: m.time, text: t, kind: m.kind)
                    nm.fromApp = m.fromApp; nm.project = m.project; nm.interim = m.interim
                    nm.local = m.local; nm.sender = m.sender; nm.thumb = m.thumb; nm.imageURL = m.imageURL
                    kept[kept.count - 1] = nm
                    continue
                }
                if lt.hasPrefix(t) || Self.blocks(of: lt).starts(with: Self.blocks(of: t)) {
                    continue  // older fuller copy already kept
                }
            }
            kept.append(m)
        }
        // 2) Flatten all CLI marker blocks across msgs, unique consecutive.
        var flat: [String] = []
        for m in kept {
            for b in Self.blocks(of: m.text) {
                let n = Self.normBlock(b)
                if n.isEmpty { continue }
                if flat.last.map(Self.normBlock) == n { continue }
                flat.append(b.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        guard !flat.isEmpty else { return [] }
        // 3) Grok CLI density: one Explored + one Ran + one Thought — not every micro-step.
        if agent == .grok { flat = Self.grokDensity(flat) }
        if agent == .claude { flat = Self.claudeDensity(flat) }
        let joined = flat.joined(separator: "\n\n\u{2063}\n\n")
        let base = kept.last ?? lines.last!
        var nm = Msg(id: base.id, time: base.time, text: joined, kind: base.kind)
        nm.fromApp = base.fromApp; nm.project = base.project; nm.interim = base.interim
        nm.local = base.local; nm.sender = base.sender; nm.thumb = base.thumb; nm.imageURL = base.imageURL
        return [nm]
    }
    /// Split a thinking/activity blob into CLI one-liners (U+2063 or leading ◆/⟐/◇/⏺ marker lines).
    static func blocks(of s: String) -> [String] {
        let s = stripBlocksTrailer(s)      // typed-blocks trailer is data, not a CLI line
        let raw: [String]
        if s.contains("\u{2063}") {
            raw = s.components(separatedBy: "\u{2063}").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        } else {
            raw = [s.trimmingCharacters(in: .whitespacesAndNewlines)].filter { !$0.isEmpty }
        }
        var out: [String] = []
        for part in raw {
            var cur: [String] = []
            for line in part.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
                let t = line.trimmingCharacters(in: .whitespaces)
                let isMark = t.hasPrefix("◆ ") || t.hasPrefix("⟐ ") || t.hasPrefix("◇ ") || t.hasPrefix("⏺ ") || t.hasPrefix("✻ ")
                    || t.hasPrefix("Thought for") || t.hasPrefix("Explored ") || t.hasPrefix("Ran ")
                if isMark, !cur.isEmpty {
                    out.append(cur.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
                    cur = [line]
                } else {
                    cur.append(line)
                }
            }
            if !cur.isEmpty {
                let j = cur.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !j.isEmpty { out.append(j) }
            }
        }
        return out
    }
    static func normBlock(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let c = t.first, "◆⟐◇⏺✻●•$ ".contains(c) { t = String(t.dropFirst()) }
        // Duration-only Thought bars: same thought → one, ignore tiny float jitter via one-decimal already in publisher.
        if t.hasPrefix("Thought for") || t.hasPrefix("Thought…") || t == "Thought…" { return "Thought" }
        return t
    }
    /// Match real Grok CLI: few summary bars, not dozens of Thought/Explored micro-steps.
    static func grokDensity(_ rows: [String]) -> [String] {
        var files = 0, searches = 0, cmds = 0
        var thoughtSecs = 0.0
        var other: [String] = []
        for r in rows {
            let t = r.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = t.drop(while: { "◆⟐◇⏺✻●•$ ".contains($0) })
            let b = String(body)
            if b.hasPrefix("Thought for") || b.hasPrefix("Thought…") || b == "Thought…" {
                // "Thought for 16.4s"
                let num = b.drop(while: { !$0.isNumber })
                let digits = num.prefix(while: { $0.isNumber || $0 == "." })
                thoughtSecs += Double(digits) ?? 1.0
                continue
            }
            if b.hasPrefix("Explored ") {
                // Prefer max (growing counters across republishes) over sum (avoids 1+2+3=6).
                var f = 0, s = 0
                if let r1 = b.range(of: #"(\d+)\s+file"#, options: .regularExpression) {
                    f = Int(b[r1].prefix(while: { $0.isNumber })) ?? 0
                }
                if let r2 = b.range(of: #"(\d+)\s+search"#, options: .regularExpression) {
                    s = Int(b[r2].prefix(while: { $0.isNumber })) ?? 0
                }
                if f == 0 && s == 0 { f = 1 }
                files = max(files, f); searches = max(searches, s)
                continue
            }
            if b.hasPrefix("Ran ") {
                let num = b.drop(while: { !$0.isNumber })
                let digits = num.prefix(while: { $0.isNumber })
                cmds += Int(digits) ?? 1
                continue
            }
            other.append(t)
        }
        var out: [String] = []
        if files > 0 || searches > 0 {
            var bits: [String] = []
            if files > 0 { bits.append("\(files) file\(files == 1 ? "" : "s")") }
            if searches > 0 { bits.append("\(searches) search\(searches == 1 ? "" : "es")") }
            out.append("◆ Explored " + bits.joined(separator: ", "))
        }
        if cmds > 0 { out.append("◆ Ran \(cmds) command\(cmds == 1 ? "" : "s")") }
        out.append(contentsOf: other)
        if thoughtSecs > 0 {
            let v = (thoughtSecs * 10).rounded() / 10
            out.append(String(format: "◆ Thought for %.1fs", v))
        }
        return out.isEmpty ? rows : out
    }
    /// Claude Code CLI after a step group finishes: one dim summary line ("Searched for 1 pattern, read 1 file, ran 5 shell
    /// commands"), never the per-call ⏺ Bash(...) rows, ⎿ done / ⎿ output or fenced tool output (those are transient on
    /// the CLI). Edits keep their ⏺ Update(path) header + first ⎿ summary line; other tools keep only their header line.
    /// Thinking rows are dropped (the CLI hides them once the turn moves on). Order is preserved: counts flush before
    /// any kept row.
    static func claudeDensity(_ rows: [String]) -> [String] {
        var searches = 0, reads = 0, lists = 0, shells = 0
        var out: [String] = []
        func flush() {
            var bits: [String] = []
            if searches > 0 { bits.append("searched for \(searches) pattern\(searches == 1 ? "" : "s")") }
            if reads > 0 { bits.append("read \(reads) file\(reads == 1 ? "" : "s")") }
            if lists > 0 { bits.append("listed \(lists) director\(lists == 1 ? "y" : "ies")") }
            if shells > 0 { bits.append("ran \(shells) shell command\(shells == 1 ? "" : "s")") }
            if var line = bits.first.map({ _ in bits.joined(separator: ", ") }) {
                line = line.prefix(1).uppercased() + line.dropFirst()
                out.append(line)
            }
            searches = 0; reads = 0; lists = 0; shells = 0
        }
        func toolName(_ b: String) -> String? {
            // "**Bash**(`…`)" / "Bash(…)" / "**mcp__x__y**(…)"
            var t = Substring(b)
            if t.hasPrefix("**") { t = t.dropFirst(2) }
            let name = t.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            guard !name.isEmpty else { return nil }
            let rest = t.dropFirst(name.count)
            if rest.hasPrefix("**(") || rest.hasPrefix("(") || rest.hasPrefix("**") { return String(name) }
            return nil
        }
        func count(_ s: Substring, _ word: String) -> Int {
            guard let r = s.range(of: #"(\d+)\s+"# + word, options: .regularExpression) else { return 0 }
            return Int(s[r].prefix(while: { $0.isNumber })) ?? 0
        }
        for r in rows {
            let t = r.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("⎿") || t.hasPrefix("└") || t.hasPrefix("```") { continue }
            if t.hasPrefix("✻") || t.hasPrefix("◆") || t.hasPrefix("⏱") || t.contains("turn_duration_ms=") { continue }
            let body = String(t.drop(while: { "⏺●•$ ".contains($0) }))
            let first = body.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? body
            // Publisher's own collapsed summaries ("Ran 3 shell commands", "Read 2 files", "Explored 2 files, 1 search").
            let low = first.lowercased()
            if low.hasPrefix("ran ") || low.hasPrefix("read ") || low.hasPrefix("explored ") || low.hasPrefix("searched ") || low.hasPrefix("listed ") {
                let f = Substring(low)
                let sh = count(f, "shell") + count(f, "command"); shells += sh > 0 ? sh : (low.hasPrefix("ran ") ? 1 : 0)
                reads += count(f, "file"); searches += count(f, "pattern") + count(f, "search"); lists += count(f, "director")
                continue
            }
            if let n = toolName(body) {
                switch n.lowercased() {
                case "bash", "shell", "powershell", "bashoutput", "killshell", "killbash": shells += 1; continue
                case "read", "notebookread": reads += 1; continue
                case "grep", "glob", "search", "toolsearch": searches += 1; continue
                case "ls": lists += 1; continue
                case "edit", "multiedit", "write", "update", "notebookedit", "create":
                    flush()
                    let lines = body.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                    var keep = ["⏺ " + lines[0].replacingOccurrences(of: "**", with: "")]
                    if let res = lines.dropFirst().first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("⎿") && !$0.contains("```") }) {
                        let rt = res.trimmingCharacters(in: .whitespaces)
                        if rt != "⎿ done" && rt != "⎿ output" { keep.append(rt) }
                    }
                    out.append(keep.joined(separator: "\n"))
                    continue
                default:
                    flush()
                    out.append("⏺ " + first.replacingOccurrences(of: "**", with: ""))
                    continue
                }
            }
            flush()
            out.append(t)
        }
        flush()
        return out
    }
    static func collapseRepeatBlocks(_ s: String) -> String {

        var out: [String] = []
        for p in blocks(of: s) {
            if out.last.map(normBlock) == normBlock(p) { continue }
            out.append(p.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out.joined(separator: "\n\n\u{2063}\n\n")
    }
}

/// Which turn's steps the chat's thinking sheet shows. The sheet lives on the chat (not the row), so it stays
/// open when the live row folds into "worked for Ns" and dismissing leaves the chat where it was.
struct ActivityTarget: Identifiable {
    let agent: Agent
    let startId: String
    let fallback: [Msg]
    var id: String { startId }
}

/// Sheet with the turn's steps; stays live (reads the store) so a working turn keeps updating.
struct ActivitySheet: View {
    let agent: Agent
    let startId: String
    let fallback: [Msg]
    var close: () -> Void
    @ObservedObject var store = Store.shared
    var lines: [Msg] {
        let all = store.msgs[agent] ?? []
        guard let i = all.firstIndex(where: { $0.id == startId }) else { return fallback }
        var out: [Msg] = []
        var finalAt: Date?
        for m in all[i...] {
            if m.kind == .thinking {
                if let f = finalAt, m.time.timeIntervalSince(f) > 20 { break }   // late steps right after the final still belong here
                out.append(m)
            } else if m.kind == .agent && !m.interim { if finalAt == nil { finalAt = m.time } } else { break }
        }
        return out
    }
    var body: some View {
        NavigationStack {
            ActivityLog(lines: lines, color: agent.color, agent: agent, cli: ChatDisplay.isCLI)
                .padding(.horizontal)
                .background(ChatDisplay.isCLI ? ChatDisplay.bg : Color.clear)
                .navigationTitle("\(agent.name) · Thinking")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 6) { Dot(color: agent.color); Text("\(agent.name) · Thinking").font(.headline) }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done", action: close).keyboardShortcut(.cancelAction) }
                }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520, idealHeight: 680)
        .background(Button("") { close() }.keyboardShortcut("w", modifiers: .command).opacity(0))
        #endif
    }
}

/// Expanded working/thinking steps: own scroll area that opens at the LATEST step and, while live,
/// follows new steps only if you're already at its bottom.
struct ActivityLog: View {
    let lines: [Msg]
    var color: Color = .gray
    var agent: Agent? = nil
    var cli = false
    @State private var atEnd = true
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: cli ? 4 : 8) {
                    ForEach(lines) { Blocks(text: $0.text, color: color, agent: agent, cli: cli).id($0.id) }
                    Color.clear.frame(height: 1).id("end")
                        .onAppear { atEnd = true }.onDisappear { atEnd = false }
                }
                .padding(.vertical, 4)
            }
            .defaultScrollAnchor(.bottom)
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: lines.last?.id) { if atEnd { withAnimation { proxy.scrollTo("end", anchor: .bottom) } } }
        }
    }
}

/// "Use it or lose it": weekly allowance that can't realistically be used before the reset.
enum UsageRisk {
    static let minRemainingPercent = 25.0      // red if more than this is left ...
    static let maxHoursToReset = 24.0          // ... with less than this many hours to the reset,
    static let maxBurnRate = 5.0               // or if it would take more than this %/hour to use it up.
    enum Level { case none, amber, red }
    static func hours(_ e: UsageEntry, now: Date) -> Double? {
        if let r = e.resets_at { return max(0, (r - now.timeIntervalSince1970) / 3600) }
        return e.hours_to_reset
    }
    static func level(_ e: UsageEntry?, now: Date) -> Level {
        guard let e, e.kind == "limit", let rem = e.remaining_percent ?? e.used_percent.map({ 100 - $0 }), let h = hours(e, now: now), h > 0 else { return .none }
        let rate = rem / max(h, 0.01)
        if (rem > minRemainingPercent && h < maxHoursToReset) || rate > maxBurnRate { return .red }
        if (rem > minRemainingPercent / 2 && h < maxHoursToReset * 2) || rate > maxBurnRate / 2 { return .amber }
        return .none
    }
    static func color(_ l: Level) -> Color? { switch l { case .red: return .red; case .amber: return .orange; case .none: return nil } }
}

/// One usage metric row — used by agent UsageBar.
struct UsageMetricRow: View {
    let title: String
    let color: Color
    let entry: UsageEntry?
    let now: Date
    var next: Bool = false
    var body: some View {
        HStack(spacing: 8) {
            label
            if let e = entry, e.kind == "limit", let used = e.used_percent { limitRow(e, used: used) }
            else { Text("unknown").font(.caption).foregroundStyle(.secondary); Spacer() }
        }
        .help(helpText)
    }
    private var helpText: String {
        let src = entry?.source ?? entry?.note ?? "no data"
        return next ? "Next for new requests · " + src : src
    }
    private var label: some View {
        HStack(spacing: 4) {
            Dot(color: color, size: 7)
            Text(title).font(.caption.weight(next ? .semibold : .regular))
            if next { Image(systemName: "arrow.right.circle.fill").font(.caption2).foregroundStyle(color) }
        }
        .frame(width: 76, alignment: .leading)
    }
    @ViewBuilder private func limitRow(_ e: UsageEntry, used: Double) -> some View {
        let c: Color = used >= 85 ? .red : used >= 60 ? .orange : color
        let risk = UsageRisk.level(e, now: now)
        VStack(alignment: .leading, spacing: 2) {
            bar(used / 100, color: c, height: 6, unused: UsageRisk.color(risk))
            if risk != .none {
                Text("\(Int((100 - used).rounded()))% unused · \(resets(e.resets_at))")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(UsageRisk.color(risk) ?? .secondary)
                    .help("Use it or lose it: more weekly allowance left than can realistically be used before the reset")
            }
            if let start = e.period_start, let end = e.resets_at, end > start {
                bar(min(1, max(0, (now.timeIntervalSince1970 - start) / (end - start))), color: .gray.opacity(0.6), height: 2)
            }
        }
        Text("\(Int(used.rounded()))%").font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
        Text(resets(e.resets_at)).font(.caption2).foregroundStyle(.secondary).frame(width: 74, alignment: .trailing)
        Text(fiveHour(e.five_hour)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 50, alignment: .trailing)
    }
    private func fiveHour(_ f: FiveHour?) -> String {
        guard let u = f?.used_percent else { return "5h n/a" }
        return "5h \(Int(u.rounded()))%"
    }
    private func bar(_ f: Double, color: Color, height: CGFloat, unused: Color? = nil) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(unused.map { $0.opacity(0.55) } ?? Color.gray.opacity(0.18))
                Capsule().fill(color).frame(width: max(0, min(1, f)) * g.size.width)
            }
        }
        .frame(height: height)
    }
    private func resets(_ t: Double?) -> String {
        guard let t else { return "" }
        let s = Int(t - now.timeIntervalSince1970)
        if s <= 0 { return "reset due" }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        return d > 0 ? "resets \(d)d \(h)h" : h > 0 ? "resets \(h)h \(m)m" : "resets \(m)m"
    }
}

struct UsageBar: View {
    @ObservedObject var store = Store.shared
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Usage").font(.caption.weight(.semibold))
                    Spacer()
                    if let n = store.nextAgent { Text("next for new requests: \(n.name)").font(.caption2).foregroundStyle(n.color) }
                    if let u = store.usage { Text("updated \(Date(timeIntervalSince1970: u.at), format: .relative(presentation: .named))").font(.caption2).foregroundStyle(.secondary) }
                }
                ForEach(store.ranked) { a in
                    UsageMetricRow(title: a.name, color: a.color, entry: store.usage?.agents[a.rawValue], now: ctx.date, next: store.nextAgent == a)
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

/// 2026-11-30: the chip's main signal is the agent's LIVE state from the PC idle watcher
/// (green Working, teal Busy, orange Needs you, red Idle) — same source as Enforcers > Live status. Brand color is
/// only a thin accent line. Equal-width cards so names never wrap on iPhone.
struct AgentChip: View {
    let agent: Agent
    let msgs: [Msg]
    var next = false
    @ObservedObject private var idle = IdleStatusModel.shared
    var body: some View {
        let row = idle.status?.agents.first(where: { $0.agent.lowercased() == agent.rawValue })
        let state = row?.state ?? ""
        let compact = Store.shared.compacting(agent)
        let label = compact != nil ? "Compacting" + (compact?.pct.map { " \(Int($0.rounded()))%" } ?? "") : (row == nil ? "—" : IdleLivePanel.label(state))
        let color: Color = compact != nil ? .teal : (row == nil ? Color.secondary.opacity(0.5) : IdleLivePanel.color(state))
        let n = Store.shared.unread(agent)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(agent.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 0)
                if next { Image(systemName: "arrow.right").font(.caption2.weight(.bold)).foregroundStyle(.secondary).help("Next for new requests") }
                if n > 0 { Text("\(n)").font(.caption2.bold()).monospacedDigit().foregroundStyle(.white).padding(.horizontal, 5).padding(.vertical, 1).background(Color.red, in: Capsule()) }
            }
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                    .shadow(color: color.opacity(state == "working" ? 0.8 : 0), radius: 3)
                Text(label).font(.caption2.weight(.medium)).foregroundStyle(color == Color.secondary.opacity(0.5) ? .secondary : color).lineLimit(1)
                Spacer(minLength: 0)
                if let rc = UsageRisk.color(UsageRisk.level(Store.shared.usage?.agents[agent.rawValue], now: Date())) {
                    Circle().fill(rc).frame(width: 5, height: 5).help("Weekly allowance at risk of going unused before the reset")
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 1).fill(agent.color.opacity(0.55)).frame(width: 2).padding(.vertical, 10) }
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        .contentShape(Rectangle())
        .accessibilityLabel("\(agent.name), \(label)\(n > 0 ? ", \(n) unread" : "")")
    }
}

/// Home section header (one style everywhere on Home).
func homeHeader(_ t: String) -> some View {
    Text(t).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(nil)
}

/// Neutral 32 pt icon tile used by every Home row (no per-row loud colors).
struct HomeIcon: View {
    let systemName: String
    var tint: Color = .secondary
    var body: some View {
        RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.07))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
            .frame(width: 34, height: 34)
            .overlay(Image(systemName: systemName).font(.system(size: 15, weight: .medium)).foregroundStyle(tint))
    }
}

struct AgentRow: View {
    let agent: Agent
    let msgs: [Msg]
    var body: some View {
        let last = msgs.last(where: { $0.kind != .thinking })
        let thinking = msgs.last?.kind == .thinking && Date().timeIntervalSince(msgs.last!.time) < 600
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(agent.color).frame(width: 40, height: 40)
                .overlay(Text(String(agent.name.prefix(1))).font(.headline).foregroundStyle(.white))
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(agent.name).font(.headline)
                    Spacer()
                    if let last { Text(last.time, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary) }
                }
                if thinking { Text("working…").font(.subheadline).italic().foregroundStyle(agent.color) }
                Text(last.map { ($0.kind == .user ? "You: " : "") + $0.text } ?? "No messages yet")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }
}

/// toolmerge: the first message of a Grok turn with its text removed (keeps the row id and the turn's start time; renders nothing).
func grokStub(_ m: Msg) -> Msg { m.text.isEmpty ? m : Msg(id: m.id, time: m.time, text: "", kind: m.kind, project: m.project) }

enum Item: Identifiable, Equatable {
    case msg(Msg, Agent)
    case thought([Msg], seconds: Int, Agent)
    case live([Msg], Agent)
    case mail(MailInfo)
    case multi(Msg, [Agent])      // one message you sent to several agents
    case compact(CompactInfo)
    case enforcer(EnforcerSuggestion)     // AGENTS.md enforcer card (Enforcer.swift)
    var id: String {
        switch self {
        case .msg(let m, _): return m.id
        case .thought(let l, _, _): return "t" + l[0].id
        case .live(let l, _): return "l" + l[0].id
        case .mail(let m): return "m" + m.file
        case .multi(let m, _): return "x" + m.id
        case .compact(let c): return c.id
        case .enforcer(let s): return "e" + s.id
        }
    }

    /// iMessage-style runs: consecutive agent bubbles from the same agent (folded activity rows in between don't
    /// break a run; another agent, You, or mail does). continues = omit the name label; ends = show the timestamp.
    /// "Show thinking" OFF (default): only agents' final replies. Drops every finished turn's thinking/tool row
    /// (Ran / $ / wait / "└ + N lines" / "Worked for" / Codex "Worked · N steps") and mid-turn interim prose (all agents;
    /// Codex interim already folds into its turn). A turn still running keeps ONE item, rendered as a dim "working…" line.
    static func visible(_ items: [Item], showThinking: Bool) -> [Item] {
        if showThinking { return items }
        // 2026-10-24: a long turn (Claude keeps taking queued prompts in the same turn) puts every answer to Satoshi
        // in interim prose, so the chat sat on "Claude working…" for an hour while the CLI showed the replies.
        // Keep substantive interim prose (>= 280 chars: answers, reports, tables) and the latest status line of a
        // turn that is still running. Short "Reading X, then Y" status lines of older turns stay hidden.
        var keepLatest = Set<String>()
        var lastInterim: [Agent: String] = [:]
        for it in items {
            switch it {
            case .msg(let m, let a) where m.kind == .agent:
                if m.interim { lastInterim[a] = m.id } else { lastInterim[a] = nil }
            case .live(_, let a):
                if let id = lastInterim[a] { keepLatest.insert(id) }
            default: break
            }
        }
        return items.filter {
            switch $0 {
            case .thought: return false
            case .msg(let m, _):
                // 21:55: every agent prose line shows, like the CLI (Claude answers mid-turn for hours). Only tool /
                // thinking rows stay folded with Show thinking off.
                guard m.kind == .agent && m.interim else { return true }
                return true || keepLatest.contains(m.id)
            default: return true
            }
        }
    }
    static func runs(_ items: [Item]) -> [(continues: Bool, ends: Bool)] {
        func key(_ it: Item) -> String? {      // nil = transparent (activity rows)
            switch it {
            case .msg(let m, let a): return m.kind == .agent ? "a:" + a.rawValue : "x:" + m.id
            case .thought, .live, .compact: return nil
            case .enforcer(let s): return "e:" + s.id
            case .mail(let m): return "m:" + m.file
            case .multi(let m, _): return "u:" + m.id
            }
        }
        var out = Array(repeating: (continues: false, ends: true), count: items.count)
        var prev: String?
        var prevIndex: Int?
        for (i, it) in items.enumerated() {
            guard let k = key(it) else { continue }
            if k.hasPrefix("a:"), k == prev, let pi = prevIndex { out[i].continues = true; out[pi].ends = false }
            prev = k; prevIndex = i
        }
        return out
    }

    /// Claude group feed only: where the agent's name label goes. The first agent item after a break (you, an all-agents message, mail,
    /// enforcer) and the first one after a different agent, whether it is text, a tool-only turn or a running turn. Later same-agent rows
    /// in the run show no label. Activity-only compaction rows are transparent. CLI / ItemView keep `runs()` untouched.
    static func showSender(_ items: [Item]) -> [Bool] {
        var out = Array(repeating: false, count: items.count)
        var prev: Agent?
        for (i, it) in items.enumerated() {
            switch it {
            case .msg(let m, let a) where m.kind == .agent: out[i] = prev != a; prev = a
            case .thought(_, _, let a), .live(_, let a): out[i] = prev != a; prev = a
            case .compact: break
            default: prev = nil
            }
        }
        return out
    }

    /// codexstatus: seconds of Codex silence after an interim reply that end its turn (see codexFinals in build).
    static let codexQuiet: TimeInterval = 90

    /// One feed: messages of the given agents (+ mail when grouped). Thinking is folded per agent.
    @MainActor static func build(_ store: Store, agents: [Agent], mail: Bool, project: String = defaultProjectId) -> [Item] {
        enum Entry { case m(Msg, Agent), mail(MailInfo), compact(CompactInfo), enf(EnforcerSuggestion) }
        var entries: [(Date, Entry)] = agents.flatMap { a in store.msgs(a, project).map { ($0.time, Entry.m($0, a)) } }
        if project != defaultProjectId { entries.removeAll { if case .m = $0.1 { return false }; return true } }
        if project == defaultProjectId { entries += store.mails.values.filter { m in mail || agents.contains { $0.rawValue == m.from || $0.rawValue == m.to } }
            .map { ($0.created, Entry.mail($0)) } }
        if project == defaultProjectId { entries += store.compactions.filter { agents.contains($0.agent) }.map { ($0.time, Entry.compact($0)) } }
        entries += Enforcer.shared.items.values.filter { agents.contains($0.agent) && $0.project == project }.map { ($0.time, Entry.enf($0)) }
        // Stable by arrival: ntfy times are whole seconds, and an interim + the activity batch right after it often share one
        // (05:27:07 "Logging lever (1)…" then its Bash). A plain sort may swap them; keep publish order on ties.
        entries = entries.enumerated().sorted { $0.element.0 != $1.element.0 ? $0.element.0 < $1.element.0 : $0.offset < $1.offset }.map { $0.element }
        // order (2026-10-26): a turn's activity row is reserved IN PLACE at its first event (nil slot) and filled when it
        // is flushed (.thought) or still running (.live). Before, the row was appended where the flush happened (the agent's
        // next reply / your next message) or, for live rows, after everything, so a Codex "Worked" / Claude in-progress
        // block sat below newer messages from other agents. First-event anchoring = the row never moves while it grows or
        // when it finalizes (same item position Claude/Codex apps keep for a turn's blocks).
        var out: [Item?] = []
        var slot: [Agent: Int] = [:]
        var think: [Agent: [Msg]] = [:]
        func open(_ a: Agent, at t: Date? = nil) {
            if think[a] != nil { return }
            // Park this agent's live row under its own last bubble, not under a newer
            // user message to someone else (00:05 17 Nov: Grok's Running sat between
            // his prompt to Claude and Claude's already-published interim).
            if let t, let i = out.lastIndex(where: {
                switch $0 {
                case .msg(let m, let aa)?: return aa == a
                case .thought(_, _, let aa)?: return aa == a
                case .live(_, let aa)?: return aa == a
                default: return false
                }
            }) {
                let lastT: Date? = {
                    switch out[i] {
                    case .msg(let m, _)?: return m.time
                    case .thought(let l, _, _)?: return l.last?.time ?? l.first?.time
                    case .live(let l, _)?: return l.last?.time ?? l.first?.time
                    default: return nil
                    }
                }()
                if let lastT, t.timeIntervalSince(lastT) < 90 {
                    let at = i + 1
                    out.insert(nil, at: at)
                    shift(after: at, a)       // rows at/after the insert move down one; shift BEFORE taking this slot
                    slot[a] = at              // (shifting after it pushed slot[a] to at+1: index out of range in flush)
                    think[a] = []
                    return
                }
            }
            slot[a] = out.count
            out.append(nil)
        }
        // codexstatus: the publisher sends every Codex reply (commentary and final_answer) as robot,interim and no turn end,
        // so a Codex turn never closed in the app ("Synthesizing…" for 10 min). Until robot,final arrives (publisher patch),
        // the last interim of a turn is its final answer when you write next, or Codex is quiet for codexQuiet seconds after
        // it (commentary → next step gap over 8 rollouts: p99 52 s, max 66 s). Late activity (< lateWindow) still folds in.
        let codexFinals: Set<String> = {
            guard agents.contains(.codex) else { return [] }
            let cx = entries.compactMap { e -> Msg? in if case .m(let m, let a) = e.1, a == .codex { return m }; return nil }
            var s: Set<String> = []
            for (i, m) in cx.enumerated() where m.kind == .agent && m.interim {
                var lastT = m.time, j = i + 1
                while j < cx.count, cx[j].kind == .thinking, cx[j].time.timeIntervalSince(m.time) < 20 { lastT = cx[j].time; j += 1 }
                if j == cx.count { if Date().timeIntervalSince(lastT) > codexQuiet { s.insert(m.id) } }
                else if cx[j].kind == .user || cx[j].time.timeIntervalSince(lastT) > codexQuiet { s.insert(m.id) }
            }
            return s
        }()
        // Where each agent's last turn closed: index of its folded row (or of its final reply) and the final's time.
        var closed: [Agent: (index: Int, time: Date, hasRow: Bool)] = [:]
        let lateWindow: TimeInterval = 20      // activity batches published right after the final reply belong to that turn
        @discardableResult func flush(_ a: Agent, until end: Date) -> Int? {
            guard let l = think[a], let first = l.first, let i = slot[a] else { return nil }
            out[i] = .thought(l, seconds: max(1, Int(end.timeIntervalSince(first.time))), a)
            think[a] = nil; slot[a] = nil
            return i
        }
        for (_, e) in entries {
            switch e {
            case .mail(let m): out.append(.mail(m))
            case .compact(let c): out.append(.compact(c))
            case .enf(let x): out.append(.enforcer(x))
            case .m(let m, let a):
                switch m.kind {
                case .thinking:
                    let norm = stripBlocksTrailer(m.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    if think[a] == nil, let c = closed[a], m.time.timeIntervalSince(c.time) < lateWindow {
                        // Late activity for a finished turn: fold it into that turn instead of opening a new live row.
                        if c.hasRow, case .thought(let l, let sec, _)? = out[c.index] {
                            if l.last.map({ stripBlocksTrailer($0.text) })?.trimmingCharacters(in: .whitespacesAndNewlines) != norm {
                                out[c.index] = .thought(a == .grok ? [grokStub(l[0]), m] : l + [m], seconds: sec, a)   // Grok: see below
                            }
                        } else { out.insert(.thought([m], seconds: 1, a), at: c.index); closed[a] = (c.index, c.time, true); shift(after: c.index, a) }
                        continue
                    }
                    // toolmerge (2026-11-13): Grok's publisher re-sends the WHOLE turn-so-far on every step ("Explored 7 files, Ran 2
                    // commands, …" then "Explored 9 files, Ran 2 commands, …"), so each snapshot replaces the previous one. Keeping them
                    // all stacked every snapshot's tool rows (pages of "Read 4 files ›") and grew the row on every step (the scroll jump).
                    // The turn's first message stays as an empty stub: it keeps the row's id (scroll anchor, identity) and start time.
                    if a == .grok, let first = think[a]?.first { think[a] = [grokStub(first), m]; continue }
                    if let last = think[a]?.last {
                        let lt = stripBlocksTrailer(last.text).trimmingCharacters(in: .whitespacesAndNewlines)
                        if lt == norm { continue }
                        // Growing assemble re-publish: keep the longer copy only (stops Explored/Thought triples).
                        if norm.hasPrefix(lt) || (a == .grok && CliTurnBlock.blocks(of: norm).starts(with: CliTurnBlock.blocks(of: lt))) {
                            think[a]![think[a]!.count - 1] = m
                            continue
                        }
                        if lt.hasPrefix(norm) || (a == .grok && CliTurnBlock.blocks(of: lt).starts(with: CliTurnBlock.blocks(of: norm))) {
                            continue
                        }
                    }
                    open(a, at: m.time)
                    think[a, default: []].append(m)
                case .agent where m.interim && a == .codex && !codexFinals.contains(m.id):
                    // Codex: mid-turn prose folds into the turn's single collapsed "Worked" row (CodexWorkedRow) with its steps.
                    open(a, at: m.time)
                    think[a, default: []].append(m)
                case .agent where m.interim && a != .codex:
                    // Mid-turn prose: its own bubble right away; reserve the rest of this turn's
                    // activity under it so a later tool burst can't open a Running row under
                    // someone else's message and hide this reply.
                    flush(a, until: m.time)
                    closed[a] = nil
                    out.append(.msg(m, a))
                    if think[a] == nil { slot[a] = out.count; out.append(nil); think[a] = [] }
                case .agent:
                    let row = flush(a, until: m.time)
                    closed[a] = (row ?? out.count, m.time, row != nil)
                    out.append(.msg(m, a))
                case .user:
                    flush(a, until: think[a]?.last?.time ?? m.time)
                    closed[a] = nil
                    // Group identical text sent to several agents. Photos can share a caption and still be different.
                    if m.fromApp, !m.hasImage, let lastItem = out.last ?? nil {
                        if case .msg(let pm, let pa) = lastItem, pm.kind == .user, pm.fromApp, !pm.hasImage, pa != a, pm.text == m.text, abs(pm.time.timeIntervalSince(m.time)) < 10 {
                            out[out.count - 1] = .multi(pm, [pa, a]); continue
                        }
                        if case .multi(let pm, let list) = lastItem, !pm.hasImage, !list.contains(a), pm.text == m.text, abs(pm.time.timeIntervalSince(m.time)) < 10 {
                            out[out.count - 1] = .multi(pm, list + [a]); continue
                        }
                    }
                    out.append(.msg(m, a))
                }
            }
        }
        /// Keep other agents' remembered indices valid after an insert.
        func shift(after i: Int, _ me: Agent) {
            for (k, v) in closed where k != me && v.index >= i { closed[k] = (v.index + 1, v.time, v.hasRow) }
            for (k, v) in slot where v >= i { slot[k] = v + 1 }
        }
        for a in agents {
            guard let l = think[a], let first = l.first, let last = l.last else { continue }
            let idle = Date().timeIntervalSince(last.time)
            // Auto-close: a working row that started right after a final reply and has had no activity for 60s.
            let afterFinal = closed[a].map { first.time.timeIntervalSince($0.time) < 90 } ?? false
            if idle < 600 && !(afterFinal && idle > 60), let i = slot[a] { out[i] = .live(l, a) } else { flush(a, until: last.time) }
        }
        return out.compactMap { $0 }
    }
}

/// CLI-style blocks: each assistant text block / tool step / monitor event gets a small leading ● with a hanging
/// indent (agent color for prose, gray for tool and monitor steps); "⎿" results sit indented under their step without a
/// dot; thinking keeps its ✻. Boundaries come from the publisher's invisible-separator line (U+2063); older messages
/// fall back to splitting before "⏺"/"✻" step lines outside code fences.
struct Blocks: View {
    let text: String
    let color: Color
    var compact = true
    var agent: Agent? = .claude
    var cli = false
    /// Settings > Chat display > "Show $ before Codex commands" (default off: a lone "$ cmd" step renders "• Ran cmd" like the Codex CLI).
    private let codexDollar = false      // the "$" form was removed: commands always render as "• Ran <cmd>"
    var body: some View {
        VStack(alignment: .leading, spacing: cli ? 2 : (compact ? 6 : 8)) {
            ForEach(Array(Self.split(text).enumerated()), id: \.offset) { _, b in
                let k = Self.kind(b)
                let shown = Self.body(b, k, agent: agent, cli: cli, dollar: codexDollar)
                if !shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let mk = marker(k, b) {
                        Text(mk.0).font(.system(size: mk.0 == "●" ? 9 : 12, weight: .bold, design: .monospaced)).foregroundStyle(mk.1).frame(width: 12)
                    } else if k == .result || agent != .grok {
                        Color.clear.frame(width: 12, height: 1)
                    }
                    RichText(text: shown, compact: compact, cli: cli)
                }
                }
            }
        }
    }
    enum Kind { case prose, tool, monitor, result, thinking }
    /// Each CLI's own block markers (from screenshots of the three panes, 2026-10-22):
    ///  Claude: ● before every text block / step (tool steps a separate color), ⎿ results indented.
    ///  Codex:  • before prose, $ before shell commands, └ results indented; failures red.
    ///  Grok:   prose has no marker; tool steps ⟐ (Explored/Ran), thoughts ◆; all steps gray.
    func marker(_ k: Kind, _ b: String) -> (String, Color)? {
        let failed = b.contains("Failed (exit") || b.contains("exit_code\":1")
        switch (agent ?? .claude, k) {
        case (_, .result): return nil
        case (.grok, .prose): return nil
        case (.grok, .thinking): return ("◆", .gray)
        case (.grok, _): return ("◆", .gray)
        case (.codex, .prose): return ("•", color)
        case (.codex, .tool):
            let isShell = b.hasPrefix("$ ") || b.contains("**Shell**") || b.contains("Shell(") || b.contains("**Bash**") || b.contains("Bash(") || b.contains("**exec") || b.contains("**shell") || b.contains(" Ran ")
            let dollarLine = b.hasPrefix("$ ")       // publisher's "$ cmd" line (thinking_publish.py); setting decides its marker
            return (isShell && (codexDollar || !dollarLine) ? "$" : "•", failed ? .red : (isShell ? .purple : .gray))
        case (.codex, .thinking): return ("•", .gray)
        case (.codex, .monitor): return ("•", .gray)
        case (_, .thinking): return ("✻", .gray)
        case (_, .prose): return ("●", color)
        case (_, _): return ("●", .gray)
        }
    }
    static func kind(_ b: String) -> Kind {
        let t = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.range(of: #"^(Searched for|Read|Listed|Ran) \d+ (pattern|file|director|shell command)[^\n]*$"#, options: .regularExpression) != nil { return .result }
        if t.hasPrefix("$ ") { return .tool }
        if t.hasPrefix("• Failed (exit") || t.hasPrefix("• Ran ") || t.hasPrefix("• Update(") { return .tool }
        if t.hasPrefix("⟐ Ran ") || t.hasPrefix("⟐ Explored") || t.hasPrefix("⟐ Read") || t.hasPrefix("⟐ Shell") || t.hasPrefix("⟐ Grep") || t.hasPrefix("⟐ Update") || t.hasPrefix("⟐ Write") || t.hasPrefix("⟐ Search") { return .tool }
        if t.contains("**run_terminal_command**") || t.contains("**read_file**") { return .tool }
        if t.hasPrefix("⏺") || t.hasPrefix("●") && t.dropFirst().trimmingCharacters(in: .whitespaces).hasPrefix("**") { return .tool }
        if t.hasPrefix("⟐") || t.hasPrefix("◆") && (t.contains("Explored") || t.contains("Edited") || t.contains("Ran ") || t.contains("(")) { return .tool }
        if t.hasPrefix("⎿") || t.hasPrefix("└") { return .result }
        if t.hasPrefix("⏱") { return .thinking }
        if t.hasPrefix("✻") || t.hasPrefix("◆") { return .thinking }
        if t.range(of: #"^(●\s*)?(Monitor event|<task-notification|Background (task|command))"#, options: [.regularExpression, .caseInsensitive]) != nil { return .monitor }
        return .prose
    }
    static func body(_ b: String, _ k: Kind, agent: Agent? = nil, cli: Bool = false, dollar: Bool = true) -> String {
        var t = b.trimmingCharacters(in: .whitespacesAndNewlines)
        // Codex "$ cmd" step with the $ setting off: real Codex CLI shows a single command as "• Ran cmd".
        let codexRan = !dollar && agent == .codex && k == .tool && t.hasPrefix("$ ")
        if k == .tool || k == .thinking || k == .prose && t.hasPrefix("●") { t = String(t.drop(while: { $0 == "⏺" || $0 == "●" || $0 == "•" || $0 == "✻" || $0 == "◆" || $0 == "⟐" || $0 == "$" || $0 == " " })) }
        if k == .monitor && t.hasPrefix("●") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if codexRan { t = "**Ran** " + t }
        // Codex CLI uses └ for results; older publisher emits ⎿.
        if cli, agent == .codex, k == .result, t.hasPrefix("⎿") {
            t = "└" + t.dropFirst()
        }
        // Codex: strip Shell(`cmd`) / **Shell**(`cmd`) wrappers — real TUI shows bare command after $.
        if cli, agent == .codex, k == .tool {
            if t.hasPrefix("**Shell**(") || t.hasPrefix("**Bash**(") || t.hasPrefix("Shell(") || t.hasPrefix("Bash(") {
                if let open = t.firstIndex(of: "("), let close = t.lastIndex(of: ")"), open < close {
                    var inner = String(t[t.index(after: open)..<close])
                    if (inner.hasPrefix("`") && inner.hasSuffix("`")) || (inner.hasPrefix("``") && inner.hasSuffix("``")) {
                        while inner.hasPrefix("`") { inner = String(inner.dropFirst()) }
                        while inner.hasSuffix("`") { inner = String(inner.dropLast()) }
                    }
                    t = inner
                }
            }
            if t.hasPrefix("Update(") || t.hasPrefix("**Update**(") {
                t = t.replacingOccurrences(of: "**Update**", with: "Update")
            }
        }
        // Codex: collapse ANY multi-line / fenced result into "+ N lines" like the real TUI
        // (historical publisher dumps and short fences both leaked full tool output into the group feed).
        if cli, agent == .codex, k == .result {
            let lines = t.split(separator: "\n", omittingEmptySubsequences: false)
            let fenceLines = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.count
            let already = t.hasPrefix("└ +") || t.hasPrefix("⎿ +") || t.hasPrefix("└ done") || t.hasPrefix("⎿ done")
            if !already && (fenceLines >= 2 || lines.count > 2 || t.count > 160 || t.contains("```")) {
                if t.contains("Failed (exit") {
                    if let head = lines.first { t = String(head) }
                } else {
                    let n = max(1, lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }.count)
                    let first = lines.first(where: {
                        let s = $0.trimmingCharacters(in: .whitespaces)
                        return !s.isEmpty && !s.hasPrefix("```") && !s.hasPrefix("└") && !s.hasPrefix("⎿")
                    }).map(String.init) ?? ""
                    let preview = first.split(separator: " ").prefix(10).joined(separator: " ")
                    t = "└ + \(n) lines" + (preview.isEmpty ? "" : " · \(preview)")
                }
            } else if t.hasPrefix("⎿") {
                t = "└" + t.dropFirst()
            }
        }
        // Drop publisher meta that the live Codex CLI never shows in the transcript stream.
        if cli, agent == .codex {
            let trim = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if trim.hasPrefix("_…") || trim.contains("earlier steps omitted") || trim.contains("4 KB message limit") { return "" }
            if trim.hasPrefix("⏱") || trim.contains("turn_duration_ms=") { return "" }
            if trim.hasPrefix("_(activity feed paused") { return "" }
        }
        // Grok CLI: ◆ Thought / ⟐ Explored|Ran — rewrite legacy Claude-style ⏺ **tool** dumps and hide fenced results.
        if cli, agent == .grok {
            let trim = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if trim.hasPrefix("_…") || trim.contains("earlier steps omitted") || trim.contains("4 KB message limit") { return "" }
            if trim.hasPrefix("_(activity feed paused") { return "" }
            if trim.hasPrefix("⏱") || trim.contains("turn_duration_ms=") { return "" }
            // Fat tool results — Grok CLI folds these into Explored/Ran bars.
            if k == .result {
                if trim.hasPrefix("⎿") || trim.hasPrefix("└") || trim.contains("```") || trim.filter({ $0.isNewline }).count > 1 || trim.count > 120 {
                    return ""
                }
            }
            if k == .tool || k == .thinking || k == .prose {
                var s = trim
                while let c = s.first, "⏺●•✻◆⟐$ ".contains(c) { s = String(s.dropFirst()) }
                // Strip markdown bold tool names from older publisher.
                let renames: [(String, String)] = [
                    ("**run_terminal_command**", "Shell"), ("run_terminal_command", "Shell"),
                    ("**read_file**", "Read"), ("read_file", "Read"), ("**Read**", "Read"),
                    ("**grep**", "Grep"), ("**Grep**", "Grep"),
                    ("**glob_file_search**", "Search"), ("**Bash**", "Shell"), ("**Shell**", "Shell"),
                    ("**Update**", "Update"), ("**Write**", "Write"),
                ]
                for (a, b) in renames {
                    if s.hasPrefix(a) { s = b + s.dropFirst(a.count); break }
                }
                // Pull arg out of Name(`arg`) / Name(arg).
                func argOf(_ s: String) -> String? {
                    guard let open = s.firstIndex(of: "("), let close = s.lastIndex(of: ")"), open < close else { return nil }
                    var inner = String(s[s.index(after: open)..<close])
                    while inner.hasPrefix("`") { inner = String(inner.dropFirst()) }
                    while inner.hasSuffix("`") { inner = String(inner.dropLast()) }
                    return inner.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                func basename(_ p: String) -> String {
                    let norm = p.replacingOccurrences(of: "\\", with: "/")
                    if norm.contains(":/") || norm.hasPrefix("/") || norm.contains("project") {
                        return norm.split(separator: "/").last.map(String.init) ?? norm
                    }
                    return p
                }
                let low = s.lowercased()
                if low.hasPrefix("read(") || low.hasPrefix("grep(") || low.hasPrefix("search(") || low.hasPrefix("glob(") {
                    let a = argOf(s).map(basename) ?? "files"
                    s = "Explored \(a)"
                } else if low.hasPrefix("shell(") || low.hasPrefix("bash(") {
                    var a = argOf(s) ?? "a command"
                    a = a.replacingOccurrences(of: "\n", with: " ")
                    if a.count > 90 { a = String(a.prefix(87)) + "…" }
                    s = a.isEmpty || a == "a command" ? "Ran a command" : "Ran `\(a)`"
                } else if s.hasPrefix("Explored ") || s.hasPrefix("Ran ") || s.hasPrefix("Thought for") || s.hasPrefix("Update(") || s.hasPrefix("Write(") {
                    // already CLI-shaped
                } else if k == .thinking && s.count > 80 && !s.hasPrefix("Thought") {
                    // Historical full thought dump — CLI only shows the duration bar.
                    s = "Thought for …"
                }
                // Truncate ONLY thinking/tool dumps. Final replies are .prose — never clip them
                // (was prefix(157)+"…" and ate long Grok finals in the group chat; archive kept full text).
                if k != .prose, s.count > 160, !s.hasPrefix("Thought for"), !s.hasPrefix("Explored"), !s.hasPrefix("Ran ") {
                    s = String(s.prefix(157)) + "…"
                }
                t = s
            }
        }
        // Historical Claude-style Shell wrappers that still land on Codex rows.
        if cli, agent == .codex, k == .tool {
            if t.contains("```") || t.contains("\n*** Begin Patch") || t.contains("*** Begin Patch") || t.contains("*** Update File") {
                // Keep only the first line (Update/Shell head); drop leaked patch/diff body.
                if let head = t.split(separator: "\n", omittingEmptySubsequences: false).first {
                    t = String(head)
                }
            }
        }
        // Mail-gate "Kept at _outgoing\_blocked\agent\file.md" — underscores italicize in Markdown and the
        // long path sat under the nav like a sticky gray banner. Collapse to a short code span; scrolls with the bubble.
        if t.contains("_outgoing") && t.contains("blocked") {
            let kept = [
                #"Kept at\s+_outgoing\\_blocked\\[\w.-]+\\([\w.-]+\.md)"#,
                #"Kept at\s+_outgoing_blocked[/\\][\w.-]+[/\\]([\w.-]+\.md)"#,
                #"Kept at\s+_outgoing/_blocked/[\w.-]+/([\w.-]+\.md)"#,
            ]
            let bare = [
                #"_outgoing\\_blocked\\[\w.-]+\\([\w.-]+\.md)"#,
                #"_outgoing_blocked[/\\][\w.-]+[/\\]([\w.-]+\.md)"#,
            ]
            for pat in kept { t = t.replacingOccurrences(of: pat, with: "Kept at `$1`", options: .regularExpression) }
            for pat in bare { t = t.replacingOccurrences(of: pat, with: "`$1`", options: .regularExpression) }
        }
        return t
    }
    static func split(_ s: String) -> [String] {
        let s = stripBlocksTrailer(s)      // typed-blocks trailer is data, not a CLI line
        if s.contains("\u{2063}") {
            return s.components(separatedBy: "\u{2063}").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        var out: [String] = [], cur: [Substring] = [], fence = false
        for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fence.toggle() }
            if !fence, (line.hasPrefix("⏺ ") || line.hasPrefix("$ ") || line.hasPrefix("• Failed") || line.hasPrefix("• Ran ") || line.hasPrefix("• Update") || line.hasPrefix("✻ ") || line.hasPrefix("● ") || line.hasPrefix("⎿ ") || line.hasPrefix("└ ") || line.hasPrefix("◆ ") || line.hasPrefix("⟐ ")), !cur.isEmpty {
                out.append(cur.joined(separator: "\n")); cur = []
            }
            cur.append(line)
        }
        if !cur.isEmpty { out.append(cur.joined(separator: "\n")) }
        return out.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

/// Full markdown (MarkdownUI): headings, nested lists, emphasis, inline code, quotes, tables, links.
/// Fenced code keeps the dark monospaced block with diff coloring. Single newlines stay line breaks, like the CLI.
struct RichText: View {
    let text: String
    var compact = false
    var cli = false
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let _ = night.isActive
        Markdown(Self.normalize(text, activity: compact))
            .markdownSoftBreakMode(.lineBreak)
            .font(cli ? .system(size: compact ? 12 : 13, design: .monospaced) : .body)
            .markdownTextStyle(\.text) {
                FontSize(cli ? (compact ? 12 : 13) : (compact ? 13 : baseSize))
                ForegroundColor(cli ? ChatDisplay.fg : CT.ink)
            }
            .markdownTextStyle(\.code) {
                FontFamilyVariant(.monospaced)
                FontSize(.em(0.9))
                BackgroundColor(cli ? Color.white.opacity(0.08) : (night.isActive ? CT.codeChipBg : Color.gray.opacity(0.18)))
                ForegroundColor(cli ? ChatDisplay.fg : (night.isActive ? CT.codeChipFg : Color.primary))
            }
            .markdownTextStyle(\.link) { ForegroundColor(cli ? Color.cyan : (night.isActive ? CT.link : Color.accentColor)) }
            .markdownBlockStyle(\.codeBlock) { conf in
                CodeBlock(code: conf.content.hasSuffix("\n") ? String(conf.content.dropLast()) : conf.content, lang: conf.language ?? "", cli: cli)
                    .markdownMargin(top: cli ? 2 : 4, bottom: cli ? 2 : 4)
            }
            .markdownBlockStyle(\.blockquote) { conf in
                conf.label
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(cli ? ChatDisplay.dim : (night.isActive ? CT.dim : Color.gray.opacity(0.5))).frame(width: 3) }
                    .markdownMargin(top: 4, bottom: 4)
            }
            .modifier(ClaudeTableStyle(enabled: !cli))
            .textSelection(.enabled)
    }
    /// Repairs older activity messages published before the publisher fix:
    /// "  ⎿ ```" (fence not at column 0) and Grok thought paragraphs glued together ("yet.New mail").
    static func normalize(_ t: String, activity: Bool) -> String {
        var t = t.replacingOccurrences(of: #"(?m)^[ \t]*⎿[ \t]*```"#, with: "⎿ output\n```", options: .regularExpression)
        // CLI-style bullet glyphs ("• ", "◦ ", "▪ ") become real (nested) markdown list items; indentation keeps the level.
        t = t.replacingOccurrences(of: #"(?m)^([ \t]*)[•◦▪‣][ \t]+"#, with: "$1- ", options: .regularExpression)
        if activity {
            // prose only: even-numbered segments are outside ``` fences
            let parts = t.components(separatedBy: "```")
            t = parts.enumerated().map { i, seg in
                i % 2 == 0 ? seg.replacingOccurrences(of: #"([a-z0-9)\]][.!?])([A-Z][a-z])"#, with: "$1\n\n$2", options: .regularExpression) : seg
            }.joined(separator: "```")
        }
        return t
    }
    private var baseSize: CGFloat { CT.bodySize }
}

func segments(_ s: String) -> [(code: Bool, lang: String, text: String)] {
    var out: [(code: Bool, lang: String, text: String)] = []
    var cur: [Substring] = [], inCode = false, lang = ""
    for line in s.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            out.append((inCode, lang, cur.joined(separator: "\n"))); cur = []
            if inCode { inCode = false; lang = "" } else {
                inCode = true; lang = line.trimmingCharacters(in: .whitespaces).dropFirst(3).trimmingCharacters(in: .whitespaces)
            }
        } else { cur.append(line) }
    }
    out.append((inCode, lang, cur.joined(separator: "\n")))
    return out.filter { $0.code || !$0.text.isEmpty }
}

struct CodeBlock: View {
    let code: String
    let lang: String
    var cli = false
    var body: some View {
        // Empty fences used to paint a fat black pill with nothing inside (CLI compare shots).
        if code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            EmptyView()
        } else {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(code.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, l in
                    Text(l.isEmpty ? " " : String(l))
                        .font(.system(size: cli ? 11 : 12, design: .monospaced))
                        .foregroundStyle(color(l))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(cli ? 4 : 8)
            .textSelection(.enabled)
        }
        .background(cli ? Color(white: 0.08) : (NightMode.shared.isActive ? CT.codeBlockBg : Color(white: 0.11)), in: RoundedRectangle(cornerRadius: cli ? 2 : 8))
        }
    }
    func color(_ l: Substring) -> Color {
        let night = !cli && NightMode.shared.isActive
        guard lang == "diff" else { return night ? CT.fg : Color(white: 0.88) }
        if l.hasPrefix("+") && !l.hasPrefix("+++") { return night ? CT.toolOk : Color(red: 0.45, green: 0.85, blue: 0.45) }
        if l.hasPrefix("-") && !l.hasPrefix("---") { return night ? CT.toolFail : Color(red: 0.95, green: 0.45, blue: 0.45) }
        return night ? CT.fg : Color(white: 0.88)
    }
}

func md(_ s: String) -> AttributedString {
    (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
}

/// Calls `onUser` the first time you drag the feed (iOS 18+ scroll phase; older: no-op, open positioning just times out).
private struct UserScrollWatch: ViewModifier {
    let onUser: () -> Void
    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onScrollPhaseChange { _, new in if new == .interacting { onUser() } }
        } else { content }
    }
}

/// blank (2026-11-02): scroll request + "at the newest message" measured from the scroll geometry (not from whether a lazy
/// sentinel row happens to be realized). The bottom edge is where the content really ends, so it cannot land on an unrealized
/// stretch of estimated rows the way scrolling to a row id can.
struct PinRequest: Equatable { var n = 0; var animated = false }
/// QA hook (simulator only): --qa-gap logs the scroll view's distance from the newest message as it settles.
enum QAScroll { static let gap = CommandLine.arguments.contains("--qa-gap"); static let read = CommandLine.arguments.contains("--qa-read") || CommandLine.arguments.contains("--qa-rows") || CommandLine.arguments.contains("--qa-neverjump") || CommandLine.arguments.contains("--qa-openjump") || CommandLine.arguments.contains("--qa-hammer") }
/// neverjump (2026-11-16): only pin the bottom on content growth when he is actually following (exact bottom).
/// `.defaultScrollAnchor(.bottom)` otherwise re-pins on every height change and yanks the row he is reading.
private struct FollowAnchor: ViewModifier {
    var following: Bool
    func body(content: Content) -> some View {
        // neverjump: do not toggle this with `following` — swapping `.bottom` for `nil` resets the
        // viewport to the top when he lifts his finger. Initial opens still land at the newest message;
        // content growth is followed only by the explicit scrollTo(.bottom) when `following` is true.
        if #available(iOS 18.0, macOS 15.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(nil, for: .sizeChanges)
        } else {
            content
        }
    }
}
/// QA hook (simulator only): --qa-read records where each rendered row sits on screen (its top in the scroll view's visible coordinates).
private struct QARowProbe: ViewModifier {
    let id: String; let feed: FeedCache
    func body(content: Content) -> some View {
        // On iPhone the collection view publishes qaY itself. Writing .scrollView
        // frames from a hosted cell overwrote those values with a 15 pt drift.
        #if os(iOS)
        if QAScroll.read, feed.chatList == nil {
            content.onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).minY } action: { feed.qaY[id] = $0 }
        } else { content }
        #else
        if QAScroll.read { content.onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).minY } action: { feed.qaY[id] = $0 } }
        else { content }
        #endif
    }
}
private struct PinnedToNewest: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var seenBottom: Bool
    @Binding var following: Bool
    let request: PinRequest
    let holdUntil: Date?
    let latest: Bool                       // the rendered window ends at the newest message
    let onEdge: (Int) -> Void              // 1 = near the top of the rendered rows, 2 = near the bottom
    let onDetach: () -> Void               // he scrolled away from the newest message by hand
    let feed: FeedCache
    var onReplyTopLock: () -> Void = {}    // replytop: a live reply no longer fits; stop following at its start
    func body(content: Content) -> some View {
        if ChatView.modernScroll, #available(iOS 18.0, macOS 15.0, *) { content.modifier(PinnedToNewestModern(atBottom: $atBottom, seenBottom: $seenBottom, following: $following, request: request, holdUntil: holdUntil, latest: latest, onEdge: onEdge, onDetach: onDetach, feed: feed, onReplyTopLock: onReplyTopLock)) }
        else { content }
    }
}
/// unread (2026-11-15): when the chat saves "seen" / looks for unseen replies (its own modifier keeps ChatView's body type-checkable).
private struct UnreadHooks: ViewModifier {
    let phase: ScenePhase
    let following: Bool
    let onPhase: (ScenePhase, ScenePhase) -> Void
    let onFollow: () -> Void
    let onLeave: () -> Void
    let onRoute: () -> Void
    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: ChatView.routeOpened)) { _ in onRoute() }
            .onChange(of: phase) { old, new in onPhase(old, new) }
            .onChange(of: following) { _, f in if f { onFollow() } }
            .onDisappear { onLeave() }
    }
}

@available(iOS 18.0, macOS 15.0, *)
private struct PinnedToNewestModern: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var seenBottom: Bool
    @Binding var following: Bool
    let request: PinRequest
    let holdUntil: Date?
    let latest: Bool
    let onEdge: (Int) -> Void
    let onDetach: () -> Void
    let feed: FeedCache
    var onReplyTopLock: () -> Void = {}
    // neverjump: do not start on the bottom edge. ScrollPosition(edge: .bottom) re-pins on every content
    // size change, even after he has left the exact bottom (the 1:52 PM open jumped 16 pt back to the end).
    @State private var position = ScrollPosition()
    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            // jump (2026-11-13): while he reads older messages, the row he is reading stays put. FeedCache.rowMoved scrolls by exactly
            // what the rows above it grew or shrank (another agent's live row, a turn folding, markdown settling), so nothing but his
            // finger or the arrow moves the view. Offsets and the reading row are tracked here; the correction lands in the same update.
            .onAppear {
                feed.follow = following
                feed.scrollToY = { y in position.scrollTo(y: y) }
                feed.scrollToBottom = { position.scrollTo(edge: .bottom) }
                if following {
                    position.scrollTo(edge: .bottom)
                    // Composer / safe-area inset can make gap flicker (~116 pt) on open. Don't let the
                    // 0.12 s settle drop following during that, or a short reply a few seconds later
                    // would not be followed (keepVisible would also snap a late pin back to the old offset).
                    feed.followHoldUntil = Date().addingTimeInterval(1.5)
                }
            }
            .onChange(of: following) { _, f in
                feed.follow = f
                if !f {
                    feed.capture()
                    // A scrollTo here at the start of a drag cancels the finger's gesture and
                    // the view sticks at the bottom. Only detach when the finger is not down.
                    if !feed.fingerDown {
                        position.scrollTo(y: feed.offY + feed.insetTop)
                    }
                }
            }
            // The reading row is picked when a scroll ends (his finger lifts / the fling or an animated scroll stops), when he leaves
            // the newest message, and after a page of older / newer rows lands -- never from a mid-layout offset.
            .onScrollGeometryChange(for: [CGFloat].self, of: { g in [g.contentOffset.y, g.contentInsets.top] }, action: { _, new in
                feed.offY = new[0]; feed.insetTop = new[1]
                if !following { feed.keepVisible() }
            })
            .onScrollGeometryChange(for: Bool.self, of: { g in
                // neverjump: "at the bottom" is exact (2 pt), measured to the last message (the read pad is ignored).
                let pad: CGFloat = following ? 0 : ChatView.readPad
                return g.contentSize.height + g.contentInsets.bottom - g.contentInsets.top - g.contentOffset.y - g.containerSize.height - pad <= 2
            }, action: { _, now in
                // A finger drag always wins: the 0.25–1.5 s followHold / pin hold must not keep
                // atBottom true, or lifting the finger re-arms following and snaps him back.
                if feed.fingerDown {
                    if now { atBottom = true; seenBottom = true } else { atBottom = false }
                    return
                }
                if now { atBottom = true; seenBottom = true }
                else if let u = holdUntil, Date() < u { return }      // a programmatic pin is landing (composer / new row)
                else if Date() < feed.followHoldUntil { return }      // a follow scroll is landing this frame
                else {
                    atBottom = false
                    if !following { onDetach() }
                    // Open / catch-up can leave him a few points above the bottom with no finger. following starts
                    // true, and a later arrival would scrollTo(.bottom). If still not at the exact bottom after a
                    // brief settle, drop following (the same-frame growth path is covered by followHoldUntil).
                    if following {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            guard following, !atBottom, Date() >= feed.followHoldUntil else { return }
                            if let u = holdUntil, Date() < u { return }
                            following = false
                            feed.follow = false
                            onDetach()
                            feed.capture()
                        }
                    }
                }
            })
            // Reached the top / bottom of the rendered rows: the chat pages older / newer rows (a plain VStack has no per-row
            // "appear", so this is measured from the scroll geometry). Re-evaluated on every content-size change while near an edge.
            .onScrollGeometryChange(for: Int.self, of: { g in
                // neverjump/nojump: the edge flag alone is the identity. Folding contentSize into it
                // re-fired paging on every height change (streaming, status flips) and, with the
                // e==0 latch reset, jumped the window by 20–30 rows.
                let top = g.contentOffset.y + g.contentInsets.top
                let pad: CGFloat = following ? 0 : ChatView.readPad
                let gap = g.contentSize.height + g.contentInsets.bottom - g.contentInsets.top - g.contentOffset.y - g.containerSize.height - pad
                return top <= 60 ? 1 : (gap <= 60 ? 2 : 0)
            }, action: { old, v in if v != old { onEdge(v) } })
            .onScrollGeometryChange(for: [Int].self, of: { g in [Int(g.contentSize.height), Int(g.contentInsets.top), Int(g.contentInsets.bottom), Int(g.contentOffset.y), Int(g.containerSize.height)] },
                                    action: { _, g in if QAScroll.gap { LaunchTiming.mark("qa_gap", once: false, ["cs": g[0], "it": g[1], "ib": g[2], "off": g[3], "cont": g[4], "gap": g[0] + g[2] - g[1] - g[3] - g[4]]) } })
            // Follow the newest message as content grows — but only until a live agent reply's start would scroll
            // off the top (ChatGPT / Claude-app behaviour). Then stop following and leave the rest to grow below.
            // When he is not following, compensate in this same geometry update so the reading row never jumps a frame.
            .onScrollGeometryChange(for: [CGFloat].self, of: { g in
                [g.contentSize.height, g.contentInsets.bottom, g.contentInsets.top, g.containerSize.height, g.contentOffset.y]
            }, action: { old, g in
                feed.offY = g[4]; feed.insetTop = g[2]; feed.contentH = g[0]; feed.insetBottom = g[1]; feed.containerH = g[3]
                let pad: CGFloat = following ? 0 : ChatView.readPad
                feed.gap = g[0] + g[1] - g[2] - g[4] - g[3] - pad
                // Only content size / inset / container changes are "growth". This used to include
                // contentOffset, so every pixel of a drag while following called scrollTo(.bottom)
                // and snapped him back — the 5–8 s "freeze" on open and again when he returned
                // to the bottom (which re-arms following).
                let sizeChanged = old[0] != g[0] || old[1] != g[1] || old[2] != g[2] || old[3] != g[3]
                if feed.fingerDown {
                    if !following { feed.keepVisible() }
                    return
                }
                if following && sizeChanged {
                    if let y = feed.replyTopLockY(contentH: g[0], insetBottom: g[1], containerH: g[3]) {
                        following = false
                        onDetach()
                        // scrollTo(y:) takes the content-Y of the viewport top (offY + insetTop), same as keepVisible / the neverjump park.
                        // Set restOff to the destination first so keepVisible cannot snap back to the pre-lock offset.
                        feed.offY = y
                        feed.restOff = y
                        if let id = feed.followLockId, let f = feed.rowFrames[id] {
                            feed.anchor = (id, f.min - y, f.min)
                        }
                        position.scrollTo(y: y + feed.insetTop)
                        onReplyTopLock()
                    } else {
                        feed.followHoldUntil = Date().addingTimeInterval(0.25)
                        position.scrollTo(edge: .bottom)
                    }
                } else if !following {
                    feed.keepVisible()
                }
            })
            .onScrollPhaseChange { old, new in
                feed.fingerDown = new == .interacting || new == .decelerating
                // neverjump: a finger drag drops following immediately (not at idle) and captures the reading row now,
                // so a reply that lands before the scroll settles cannot move the view. Only the arrow, or parking
                // exactly at the bottom (gap <= 2) when the finger lifts, turns following back on.
                if new == .interacting {
                    let wasFollow = following
                    seenBottom = true; following = false; feed.follow = false; feed.capture(); feed.restOff = nil
                    let ms = Int(Date().timeIntervalSince(LaunchTiming.lastActiveAt) * 1000)
                    LaunchTiming.mark("scroll_first_touch", once: false, ["since_active_ms": ms, "off": Double(feed.offY), "gap": Double(feed.gap), "atBottom": atBottom, "wasFollow": wasFollow])
                }
                if new == .idle && (old == .interacting || old == .decelerating) {
                    following = atBottom && latest
                    if !following { onDetach() }
                }
                if new == .idle { feed.follow = following; feed.capture() }
            }
            .onChange(of: request) { _, r in
                following = true
                if r.animated { withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) } }
                else { position.scrollTo(edge: .bottom) }
            }
    }
}

/// launch (2026-10-27): built feed items, reused until the feed actually changes; held (not rebuilt) while the store
/// ingests a backlog so the chat shows one finished update instead of re-rendering per batch.
final class FeedCache {
    struct Key: Equatable { let rev: Int; let enf: Int; let think: Bool; let style: String; let quiet: Date; let project: String; let agents: [Agent]; let bucket: Int }
    var key: Key?
    var items: [Item] = []
    var lastCount = 0
    var heights: [String: CGFloat] = [:]
    var viewportH: CGFloat = 0
    var contentH: CGFloat = 0
    var insetBottom: CGFloat = 0
    var containerH: CGFloat = 0
    // jump (2026-11-13): the row he is reading while scrolled away from the newest message, and where it sits on screen.
    static let space = "feedContent"                  // the scroll content's own coordinate space (origin = content top)
    var rowFrames: [String: (min: CGFloat, max: CGFloat)] = [:]
    var offY: CGFloat = 0, insetTop: CGFloat = 0, gap: CGFloat = 0
    var anchor: (id: String, vis: CGFloat, min: CGFloat)? = nil     // vis = row top minus scroll offset (screen position of the row's top); min = content-Y of the row's top
    var follow = true, fingerDown = false
    var restOff: CGFloat? = nil   // neverjump: where the view rests while he reads (content offset)
    var followHoldUntil = Date.distantPast    // neverjump: a follow scrollTo(.bottom) is in flight; don't drop following on the brief gap
    var scrollToY: ((CGFloat) -> Void)? = nil
    var scrollToBottom: (() -> Void)? = nil
    var scrollToId: ((String, UnitPoint) -> Void)? = nil
    #if os(iOS)
    weak var chatList: ChatFeedController?
    #endif
    /// replytop (2026-11-16): the row to keep at the top of the viewport once a live reply no longer fits (his message, or the first new reply).
    var followLockId: String? = nil
    /// The first new agent reply — used to decide WHEN to lock (not his earlier message).
    var followLockTriggerId: String? = nil
    /// If pinning to the bottom would scroll the start of the new reply off the top, return the
    /// content-Y that puts the lock row (his message, if it still fits) at the viewport top.
    @MainActor func replyTopLockY(contentH: CGFloat, insetBottom: CGFloat, containerH: CGFloat) -> CGFloat? {
        guard let tid = followLockTriggerId ?? followLockId, let start = rowFrames[tid], containerH > 1 else { return nil }
        // Viewport top when scrolled to the bottom, in content coordinates (see atBottom: cs + ib - ch).
        let bottomTop = contentH + insetBottom - containerH
        if start.min + 8 >= bottomTop { return nil }          // the new reply still fits; stay following
        if let id = followLockId, let f = rowFrames[id], f.min + 8 < bottomTop, start.min - f.min < containerH * 0.55 {
            return f.min                                      // his message still fits just above the reply
        }
        return start.min
    }
    /// Pick the row at the top of the screen as the one he is reading.
    @MainActor func capture() {
        let top = offY + insetTop
        guard let r = rowFrames.filter({ $0.value.min <= top + 0.5 && $0.value.max > top }).max(by: { $0.value.min < $1.value.min })
                ?? rowFrames.filter({ $0.value.max > top }).min(by: { $0.value.min < $1.value.min }) else { anchor = nil; return }
        anchor = (r.key, r.value.min - offY, r.value.min)
        restOff = offY
    }
    /// A rendered row was laid out at a new place in the content. If it is the row he is reading and he is not following the
    /// newest message (and not mid-swipe), scroll by the same amount so it stays exactly where it was on screen.
    @MainActor func rowMoved(_ id: String, _ f: CGRect) {
        rowFrames[id] = (f.minY, f.maxY)
        if let a = anchor, a.id == id { keepVisible() }
    }
    /// Same-frame hold: keep the reading row's screen Y fixed across content-size / row-frame changes.
    @MainActor func keepVisible() {
        guard let a = anchor, let f = rowFrames[a.id], !follow else { return }
        // Only compensate when this row moved in the content (rows above grew, shrank, or were inserted).
        // Do not "correct" a stale offset back to an old vis — that can pin a slightly-above-bottom
        // read to the exact bottom (the 1:52 PM open jump).
        // The view rests at restOff; it only shifts by exactly what the reading row moved in the content.
        // Any other offset change without his finger (a clamp, a bottom-edge re-pin, a size-change anchor) is undone.
        let dmin = f.min - a.min
        if fingerDown {
            // Stationary or moving finger: still hold the reading row against content shifts above it,
            // but never snap back to restOff (that would fight a drag).
            if abs(dmin) > 0.5 {
                if QAScroll.gap { LaunchTiming.mark("qa_hold", once: false, ["id": a.id, "from": Double(offY), "to": Double(offY + dmin), "dmin": Double(dmin), "finger": true]) }
                offY += dmin
                scrollToY?(offY + insetTop)
            }
            if let r = restOff { restOff = r + dmin }
            anchor = (a.id, a.vis, f.min)
            return
        }
        let base = restOff ?? offY
        let target = base + dmin
        if abs(target - offY) > 0.5 {
            if QAScroll.gap { LaunchTiming.mark("qa_hold", once: false, ["id": a.id, "from": Double(offY), "to": Double(target), "dmin": Double(dmin)]) }
            offY = target
            scrollToY?(target + insetTop)
        }
        anchor = (a.id, a.vis, f.min)
        restOff = target
    }
    var qaY: [String: CGFloat] = [:]
    @MainActor func items(_ k: Key, frozen: Bool, build: () -> [Item]) -> [Item] {
        if key != nil && (frozen || key == k) { return items }
        key = k; items = build(); return items
    }
}


#if os(iOS)
/// Re-enables the standard left-edge interactive pop. Hiding the system back
/// button (Claude-style hamburger) makes UINavigationController disable it.
/// A UIView in the window's responder chain finds the stack more reliably than a
/// hosted UIViewController in `.background()`, and we re-apply after SwiftUI's own layout.
struct InteractivePopEnabler: UIViewRepresentable {
    var nightChrome = false
    func makeUIView(context: Context) -> Finder { Finder() }
    func updateUIView(_ uiView: Finder, context: Context) {
        uiView.nightChrome = nightChrome
        uiView.enable()
    }

    final class Finder: UIView, UIGestureRecognizerDelegate {
        var nightChrome = false
        private var appliedNight = false
        private weak var hooked: UINavigationController?
        private var ticks: Timer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            enable()
            ticks?.invalidate()
            guard window != nil else { return }
            // SwiftUI can flip the recognizer off again after we first enable it.
            ticks = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] t in
                guard let self, self.window != nil else { t.invalidate(); return }
                self.enable()
            }
        }
        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                ticks?.invalidate(); ticks = nil
                if appliedNight, let nav = hooked { nightChrome = false; applyNightChrome(nav) }
            }
        }

        func enable() {
            guard let nav = findNav(), let pop = nav.interactivePopGestureRecognizer else {
                NSLog("[SwipePop] no nav (window=%@)", window != nil ? "yes" : "nil")
                return
            }
            hooked = nav
            if !pop.isEnabled || pop.delegate !== self {
                pop.isEnabled = true
                pop.delegate = self
                NSLog("[SwipePop] enabled count=%d", nav.viewControllers.count)
            }
            applyNightChrome(nav)
        }

        func applyNightChrome(_ nav: UINavigationController) {
            let bar = nav.navigationBar
            if nightChrome {
                let bg = UIColor(CT.bg)
                let fg = UIColor(CT.fg)
                let acc = UIColor(CT.accent)
                let a = UINavigationBarAppearance()
                a.configureWithOpaqueBackground()
                a.backgroundColor = bg
                a.shadowColor = .clear
                a.titleTextAttributes = [.foregroundColor: fg]
                a.largeTitleTextAttributes = [.foregroundColor: fg]
                bar.standardAppearance = a
                bar.scrollEdgeAppearance = a
                bar.compactAppearance = a
                bar.tintColor = acc
                bar.barTintColor = bg
                bar.isTranslucent = false
                appliedNight = true
            } else if appliedNight {
                let a = UINavigationBarAppearance()
                a.configureWithDefaultBackground()
                bar.standardAppearance = a
                bar.scrollEdgeAppearance = a
                bar.compactAppearance = a
                bar.tintColor = nil
                bar.isTranslucent = true
                appliedNight = false
            }
        }

        private func findNav() -> UINavigationController? {
            var r: UIResponder? = self
            while let cur = r {
                if let nav = cur as? UINavigationController { return nav }
                if let vc = cur as? UIViewController, let nav = vc.navigationController { return nav }
                r = cur.next
            }
            return search(window?.rootViewController)
        }

        private func search(_ vc: UIViewController?) -> UINavigationController? {
            guard let vc else { return nil }
            if let tab = vc as? UITabBarController { return search(tab.selectedViewController) ?? vc.children.compactMap { search($0) }.first }
            if let split = vc as? UISplitViewController { return split.viewControllers.compactMap { search($0) }.first }
            if let nav = vc as? UINavigationController {
                if nav.viewControllers.count > 1 { return nav }
                return search(nav.visibleViewController) ?? nav
            }
            if let nav = vc.navigationController, nav.viewControllers.count > 1 { return nav }
            for child in vc.children { if let n = search(child) { return n } }
            if let presented = vc.presentedViewController { return search(presented) }
            return vc.navigationController
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let n = (hooked ?? findNav())?.viewControllers.count ?? 0
            return n > 1
        }
    }
}

/// liveswipe (2026-11-16): right-edge pan in the group chat pushes Empire Live onto the NavigationStack.
/// Left-edge interactive pop (InteractivePopEnabler) then takes him back to the chat. Mid-finger
/// interactive *push* is not a system NavigationStack feature; a successful edge swipe starts a
/// standard push, and the pop is fully interactive.
struct RightEdgeLivePush: UIViewRepresentable {
    var enabled: Bool
    var onPush: () -> Void
    func makeUIView(context: Context) -> Host { Host() }
    func updateUIView(_ v: Host, context: Context) {
        v.enabled = enabled
        v.onPush = onPush
        v.attach()
    }

    final class Host: UIView, UIGestureRecognizerDelegate {
        var enabled = false
        var onPush: () -> Void = {}
        private weak var hookedNav: UINavigationController?
        private var edge: UIScreenEdgePanGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }
        override func willMove(toWindow w: UIWindow?) {
            super.willMove(toWindow: w)
            if w == nil { detach() }
        }

        func attach() {
            guard window != nil else { return }
            guard let nav = findNav() else { return }
            if hookedNav !== nav {
                detach()
                let g = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(pan(_:)))
                g.edges = .right
                g.delegate = self
                nav.view.addGestureRecognizer(g)
                edge = g
                hookedNav = nav
            }
            edge?.isEnabled = enabled
        }

        private func detach() {
            if let g = edge { hookedNav?.view.removeGestureRecognizer(g) }
            edge = nil
            hookedNav = nil
        }

        @objc private func pan(_ g: UIScreenEdgePanGestureRecognizer) {
            guard g.state == .ended || g.state == .cancelled else { return }
            let t = g.translation(in: g.view)
            let v = g.velocity(in: g.view)
            let w = max(g.view?.bounds.width ?? 390, 1)
            let progress = min(1, max(0, -t.x / w))
            if g.state == .ended, progress > 0.22 || v.x < -650 {
                NSLog("[LiveSwipe] push progress=%.2f v=%.0f", progress, v.x)
                DispatchQueue.main.async { self.onPush() }
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard enabled else { return false }
            if KeyboardInset.shared.h > 1 { return false }
            return true
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { false }

        private func findNav() -> UINavigationController? {
            var r: UIResponder? = self
            while let cur = r {
                if let n = cur as? UINavigationController { return n }
                if let vc = cur as? UIViewController, let n = vc.navigationController { return n }
                r = cur.next
            }
            guard let root = window?.rootViewController ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)?.rootViewController else { return nil }
            return search(root)
        }
        private func search(_ vc: UIViewController) -> UINavigationController? {
            if let n = vc as? UINavigationController { return n }
            if let t = vc as? UITabBarController, let s = t.selectedViewController { return search(s) }
            if let s = vc as? UISplitViewController {
                for c in s.viewControllers.reversed() { if let n = search(c) { return n } }
            }
            for c in vc.children { if let n = search(c) { return n } }
            if let p = vc.presentedViewController { return search(p) }
            return vc.navigationController
        }
    }
}

/// liveswipe (2026-11-16): when Empire Live is shown as a fullScreenCover from home (nav count ≤ 1),
/// a left-edge swipe closes it. When Live was pushed from the group chat, InteractivePopEnabler
/// handles the pop instead and this gesture stays off so the two do not compete.
struct LiveCoverEdgeDismiss: UIViewRepresentable {
    var action: () -> Void
    func makeUIView(context: Context) -> Host { Host() }
    func updateUIView(_ v: Host, context: Context) {
        v.action = action
        v.attach()
    }

    final class Host: UIView, UIGestureRecognizerDelegate {
        var action: () -> Void = {}
        private var edge: UIScreenEdgePanGestureRecognizer?
        private weak var hooked: UIView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }
        override func willMove(toWindow w: UIWindow?) {
            super.willMove(toWindow: w)
            if w == nil { detach() }
        }

        func attach() {
            guard window != nil else { return }
            if canSystemPop() {
                detach()
                return
            }
            guard let target = hostView() else { return }
            if hooked !== target {
                detach()
                let g = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(pan(_:)))
                g.edges = .left
                g.delegate = self
                target.addGestureRecognizer(g)
                edge = g
                hooked = target
            }
            edge?.isEnabled = true
        }

        private func canSystemPop() -> Bool {
            var r: UIResponder? = self
            while let cur = r {
                if let n = cur as? UINavigationController { return n.viewControllers.count > 1 }
                if let vc = cur as? UIViewController, let n = vc.navigationController { return n.viewControllers.count > 1 }
                r = cur.next
            }
            return false
        }

        private func hostView() -> UIView? {
            var r: UIResponder? = self
            while let cur = r {
                if let vc = cur as? UIViewController { return vc.view }
                r = cur.next
            }
            return window
        }

        private func detach() {
            if let g = edge { hooked?.removeGestureRecognizer(g) }
            edge = nil
            hooked = nil
        }

        @objc private func pan(_ g: UIScreenEdgePanGestureRecognizer) {
            guard g.state == .ended else { return }
            let t = g.translation(in: g.view)
            let v = g.velocity(in: g.view)
            let w = max(g.view?.bounds.width ?? 390, 1)
            let progress = min(1, max(0, t.x / w))
            if progress > 0.22 || v.x > 650 {
                NSLog("[LiveSwipe] cover dismiss progress=%.2f v=%.0f", progress, v.x)
                DispatchQueue.main.async { self.action() }
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            !canSystemPop()
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { false }
    }
}
#endif

struct ChatView: View {
    let chat: Chat
    @ObservedObject var store = Store.shared
    @ObservedObject var speaker = Speaker.shared
    @ObservedObject var voice = Voice.shared
    // Group composer target (chip): per device, per project, persisted. Written ONLY by his chip tap, a message's reply tap,
    // the first-message chooser or a typed "@agent" mention -- never by feed updates, replies, sends, foreground or relaunch.
    @AppStorage("composerTargets") private var composerTargets = "{}"
    private func savedPicks() -> [String: String] { (try? JSONDecoder().decode([String: String].self, from: Data(composerTargets.utf8))) ?? [:] }
    private func setPick(_ pid: String, _ v: String) {
        var d = savedPicks(); guard d[pid] != v else { return }; d[pid] = v
        if let j = try? JSONEncoder().encode(d), let t = String(data: j, encoding: .utf8) { composerTargets = t }
    }
    @State private var draft = ""
    @State private var showOriginal = false
    @State private var atBottom = true
    /// While set, ignore bottom-sentinel onDisappear (programmatic pin after voice/send).
    @State private var pinUntil: Date? = nil
    @ObservedObject var filters = Filters.shared
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var activity: ActivityTarget?
    /// liveswipe (2026-11-16): right-edge swipe from the group chat pushes Empire Live on the same NavigationStack.
    @State private var showLive = false
    @AppStorage("showThinking") private var showThinking = false      // Settings → Chat display → Show thinking (default OFF)
    @AppStorage("groupStyle") private var groupStyle = "claude"       // Settings → Group chat style: Claude (default) or CLI. 1:1 chats keep Chat display.
    @AppStorage("messageTextSize") private var messageTextSize = "M"  // Settings → Message text size; refreshes CT.bodySize consumers
    @ObservedObject private var night = NightMode.shared
    /// codexstatus: re-evaluate the feed while Codex has a live turn, so its turn closes after codexQuiet with no new events.
    @State private var quietNow = Date()
    @State private var feed = FeedCache()
    /// Rows rendered (newest N); scrolling to the top pages in older ones.
    @State private var window = 24
    /// Sliding window: when he pages up past `maxRows`, the newest rows drop out of the rendered window (this is the id of its last row;
    /// nil = the window ends at the newest message). It is also set the moment he scrolls away from the newest message, so a live
    /// message arriving while he reads older ones does not move the rows under him. Arrow / sending / scrolling back down restores it.
    @State private var endId: String? = nil
    @State private var endFallback = 0
    @State private var pagedFrom = 0
    @State private var following = true
    /// replytop: a live long reply has been parked at its start (arrow still jumps to the newest).
    @State private var replyTopLocked = false
    /// Most rows rendered at once. The rows are a plain VStack (exact heights), whose cost grows with the row count: ~0.5 s hitch per page at 100+ rows,
    /// seconds at 700. 144 keeps scrolling and live replies smooth; the window slides instead of growing past it.
    static let maxRows = 144
    /// blank (2026-11-02): the chat always opens pinned to the newest message, by construction. Root cause of the blank open:
    /// a LazyVStack only knows the height of rows it has drawn, so with tall rows its content height was a guess (about a
    /// third of the real one in the fixtures), and every "scroll to the bottom" landed on rows that were never drawn: an empty
    /// screen with the messages further down. Now the newest `window` rows sit in a plain VStack (exact heights, nothing to
    /// guess), the scroll view is bottom-anchored, and PinnedToNewest re-pins to the real bottom whenever the content size
    /// changes (rows settle, tables / markdown finish, a catch-up merges) until he scrolls by hand. No open-time timers,
    /// no hidden first pass. `seenBottom`: the viewport has really been at the newest message; older rows page in after that.
    @State private var seenBottom = false
    /// Asks the scroll view to go to its bottom edge (iOS 18 / macOS 15: ScrollPosition edge; older systems: proxy).
    @State private var pinReq = PinRequest()
    static let modernScroll: Bool = { if #available(iOS 18.0, macOS 15.0, *) { return true }; return false }()
    /// Extra space below the last row while he is reading, so a shrinking Running/status row or a composer
    /// height change cannot clamp the offset and drag the reading row down.
    static let readPad: CGFloat = 240
    /// unread (2026-11-16): coming back to the chat after agents replied — whether the app was backgrounded or killed, and
    /// whether he opens from the app icon, the app switcher, or a notification — lands at the first reply he has not seen
    /// (or at his own last message just above it, if that row still fits), at the top of the screen. The down arrow takes
    /// him to the newest. "Seen" = the newest row on screen while he was at the bottom, saved when he leaves (background /
    /// chat closed / reached the bottom). A long reply that arrived while he was away is never opened at its end.
    static var routedAt = Date.distantPast
    static let routeOpened = Notification.Name("AgentsRouteOpened")
    @State private var unreadAnchor: String? = nil        // the row it opened at
    @State private var unreadPending: Date? = nil         // unseen replies found on the way back; opening once the catch-up has landed
    @State private var unreadTick = 0
    @State private var unreadEnd: String? = nil           // the window end it set; replies still landing extend it until he scrolls
    @Environment(\.scenePhase) private var scenePhase
    @State private var returning: Date? = Date()          // the chat appeared / the app came back: a catch-up may still be landing
    @State private var unreadAt: Date? = nil              // when an open-at-first-unseen landed (bottom pins stay off briefly)
    #if os(iOS)
    @State private var resumeAfterBackground = false

    @MainActor private func groupPromptIndex(_ prompt: GroupPromptCheckpoint) -> Int? {
        let items = feed.items
        if let index = items.lastIndex(where: { $0.id == prompt.id || $0.id == "x" + prompt.id }) { return index }
        return items.indices.compactMap { index -> (index: Int, distance: Double)? in
            let message: Msg
            switch items[index] {
            case .msg(let m, let agent) where agent.rawValue == prompt.agent: message = m
            case .multi(let m, let agents) where agents.contains(where: { $0.rawValue == prompt.agent }): message = m
            default: return nil
            }
            guard prompt.matchesEcho(message) else { return nil }
            return (index, abs(message.time.timeIntervalSince1970 - prompt.sentAt))
        }.min(by: { $0.distance < $1.distance })?.index
    }

    @MainActor private func promptOnReturn() -> GroupPromptCheckpoint? {
        guard chat.isGroup, let returning, let prompt = GroupPromptCheckpoint.load(chat.project),
              prompt.sentAt <= returning.timeIntervalSince1970 else { return nil }
        return prompt
    }

    @MainActor private func cancelUnreadOpen() {
        unreadTick &+= 1
        unreadPending = nil
        returning = nil
    }

    @MainActor private func groupSceneChanged(_ phase: ScenePhase, _ proxy: ScrollViewProxy) {
        if phase == .background {
            resumeAfterBackground = following || unreadPending != nil || GroupPromptCheckpoint.load(chat.project) != nil
            cancelUnreadOpen()
        } else if phase == .active, resumeAfterBackground || returning != nil {
            resumeAfterBackground = false
            returning = Date()
            _ = openAtUnseen(proxy)
        }
    }
    #endif
    private var seenKey: String { "lastSeenRow." + (chat.isGroup ? "g:" : "a:\(chat.agent?.rawValue ?? ""):") + chat.project }
    private static func isMine(_ i: Item) -> Bool {
        switch i { case .msg(let m, _): return m.kind == .user; case .multi: return true; default: return false }
    }
    private static func itemTime(_ i: Item) -> Double? {
        switch i {
        case .msg(let m, _), .multi(let m, _): return m.time.timeIntervalSince1970
        case .thought(let l, _, _), .live(let l, _): return l.last?.time.timeIntervalSince1970
        default: return nil
        }
    }
    private static func isReply(_ i: Item) -> Bool { if case .msg(let m, _) = i { return m.kind == .agent }; return false }
    /// Length of a row's body, used to detect a same-id Grok/interim replace that grew after he left.
    private static func itemLen(_ i: Item) -> Int {
        switch i {
        case .msg(let m, _), .multi(let m, _): return m.text.count
        case .thought(let lines, _, _), .live(let lines, _): return lines.reduce(0) { $0 + $1.text.count }
        default: return 0
        }
    }
    /// He is looking at the newest row: remember it. `force` = he is leaving / just reached the bottom (no catch-up guard).
    @MainActor private func markSeen(force: Bool = false) {
        _ = Self.qaFreshSeen
        #if os(iOS)
        // A catch-up can land while locked. Only advance the seen row while the group is visible.
        if chat.isGroup, scenePhase != .active || unreadPending != nil { return }
        #endif
        let last = feed.items.last?.id
        // The window can be frozen on the newest row (endId == last) after following was dropped by an
        // open-time inset settle. Still treat that as "at the newest" so lastSeen is not stuck forever.
        let atNewest = endId == nil || endId == last
        guard atNewest, atBottom, let id = last else { return }
        if !force {
            guard following else { return }
            if let r = returning, Date().timeIntervalSince(r) < 15 { return }      // a catch-up may still be landing: not seen yet
            if scenePhase != .active { return }
        }
        let mine = feed.items.last(where: Self.isMine)?.id ?? ""
        let newest = feed.items.compactMap(Self.itemTime).max() ?? 0
        let len = feed.items.last.map(Self.itemLen) ?? 0
        UserDefaults.standard.set(id + "\n" + mine + "\n" + String(newest) + "\n" + String(len), forKey: seenKey)
        if QAScroll.gap { LaunchTiming.mark("unread_seen", once: false, ["id": id, "mine": mine, "force": force, "phase": "\(scenePhase)", "len": len]) }
    }
    /// Where the saved "seen" row sits now. A working row turns into its finished turn in place ("l…" -> "t…", same first event).
    private static func seenIndex(_ it: [Item], _ v: String) -> Int? {
        let p = v.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let id = p[0]
        if let s = it.lastIndex(where: { $0.id == id }) { return s }
        if let f = id.first, f == "l" || f == "t" {
            let alt = (f == "l" ? "t" : "l") + id.dropFirst()
            if let s = it.lastIndex(where: { $0.id == alt }) { return s }
        }
        // The row itself is gone (rebuilt / filtered): the last row no newer than what he saw.
        if p.count > 2, let t = Double(p[2]), t > 0 { return it.indices.last(where: { Self.itemTime(it[$0]).map { $0 <= t + 0.5 } ?? false }) }
        return nil
    }
    /// Open at the first unseen row if agents wrote since he last saw the bottom. Returns true when it will move the view.
    /// Does not require `following` or `endId == nil`: those were why a long reply that arrived while the app was
    /// backgrounded or killed could open at its end (initialOffset stays at the bottom and this path never ran).
    /// A finger on the screen means he is reading: never move.
    @MainActor private func openAtUnseen(_ proxy: ScrollViewProxy) -> Bool {
        if CommandLine.arguments.contains("--qa-openjump") { return false }
        #if os(iOS)
        if chat.isGroup {
            guard scenePhase == .active else { return false }
            if let prompt = promptOnReturn(), !feed.fingerDown {
                if groupPromptIndex(prompt) != nil {
                    guard unreadPending == nil else { return true }
                    unreadPending = Date()
                    following = false
                    feed.follow = false
                    unreadTick &+= 1
                    let tick = unreadTick
                    DispatchQueue.main.async { if tick == unreadTick { applyUnread(proxy) } }
                    return true
                }
                // A cold launch can show a snapshot dated before the send; let history supply the echo.
                if !store.historyLoaded || store.bulk { return true }
            }
        }
        #endif
        if unreadPending == nil {
            let recent = returning.map { Date().timeIntervalSince($0) < 15 } ?? false
            let unseen = unseenStart() != nil
            if !recent || feed.fingerDown || !unseen {
                if QAScroll.gap {
                    LaunchTiming.mark("unread_skip", once: false, [
                        "recent": recent, "finger": feed.fingerDown, "unseen": unseen,
                        "following": following, "end": endId ?? "-", "routed": Date().timeIntervalSince(Self.routedAt)
                    ])
                }
                return false
            }
            unreadPending = Date(); following = false; feed.follow = false
            clearReplyTopLock()
        }
        // Open once the catch-up has landed: 0.7 s after the last new row, at most 2.5 s after the first.
        // A complete snapshot already has every new row, so this is just a short layout settle.
        unreadTick &+= 1; let k = unreadTick
        let wait = max(0.05, min(0.7, 2.5 - Date().timeIntervalSince(unreadPending ?? Date())))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { if k == unreadTick { applyUnread(proxy) } }
        return true
    }
    /// The row to open at: the first row after the saved "seen" one, or his own last message if no agent replied to it before he left.
    /// QA (simulator): runs against the local fake server start with no saved "seen" rows unless --qa-keep-seen (a relaunch in the same test).
    private static let qaFreshSeen: Bool = {
        let a = CommandLine.arguments
        // neverjump / ntfy QA: a leftover lastSeenRow from a previous simulator run would open at that
        // "unseen" row and move the window, so the near-bottom park would never land.
        if (a.contains("--qa-ntfy") && !a.contains("--qa-keep-seen")) || a.contains("--qa-neverjump") || a.contains("--qa-openjump") {
            for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("lastSeenRow.") { UserDefaults.standard.removeObject(forKey: k) }
        }
        return true
    }()
    @MainActor private func unseenStart() -> (Int, String)? {
        _ = Self.qaFreshSeen
        guard let seen = UserDefaults.standard.string(forKey: seenKey) else { return nil }
        let it = feed.items
        guard !it.isEmpty else { return nil }
        let p = seen.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Same-id growth: he saw a short agent row (Grok interim / snapshot); while he was away it was
        // rewritten in place with a much taller final. The id is still "seen" but the body is new.
        if let s = Self.seenIndex(it, seen), s + 1 >= it.count, !Self.isMine(it[s]) {
            let grown = p.count > 3 ? (Int(p[3]).map { Self.itemLen(it[s]) > $0 + 200 } ?? false) : false
            let replaced = !it.contains(where: { $0.id == p[0] })
            if grown || replaced {
                var a = s
                if let u = it[..<s].lastIndex(where: Self.isMine) { a = u }
                return (a, seen)
            }
            return nil
        }
        guard let s = Self.seenIndex(it, seen), s + 1 < it.count,
              it[(s + 1)...].contains(where: { !Self.isMine($0) }) else { return nil }
        var a = s + 1
        if let u = it[...s].lastIndex(where: Self.isMine), !it[(u + 1)..<(s + 1)].contains(where: Self.isReply) { a = u }
        return (a, seen)
    }
    /// Put the first unseen row at the top of the screen and hold it there as markdown / tables finish laying out.
    /// Never re-enable following: a stale atBottom from the initial bottom anchor, or a first layout that is still
    /// short before a long Grok body grows, used to hand follow back and land him at the end of the reply.
    @MainActor private func landUnread(_ proxy: ScrollViewProxy, id: String) {
        guard unreadAnchor == id, !feed.fingerDown else { return }
        following = false
        feed.follow = false
        // Clear the hold first: a stale restOff from the initial bottom landing would make
        // keepVisible snap every scrollTo back to the end (the 18:26 open sat at gap=240).
        feed.anchor = nil
        feed.restOff = nil
        jumpTo(proxy, id, anchor: .top)
        #if !os(iOS)
        if let f = feed.rowFrames[id] {
            // Hold at the DESTINATION, not the pre-scroll offset.
            feed.anchor = (id, 0, f.min)
            feed.restOff = f.min - feed.insetTop
            feed.offY = f.min - feed.insetTop
        }
        #endif
    }
    @MainActor private func applyUnread(_ proxy: ScrollViewProxy) {
        unreadPending = nil
        guard !feed.fingerDown else { return }
        var selection: (Int, String)? = nil
        #if os(iOS)
        if chat.isGroup {
            guard scenePhase == .active else { return }
            if let prompt = promptOnReturn(), let index = groupPromptIndex(prompt) {
                selection = (index, "sent prompt")
            }
        }
        #endif
        guard let (a, seen) = selection ?? unseenStart() else { return }
        clearReplyTopLock()
        let it = feed.items
        let id = it[a].id, n = it.count - a
        // The window ends at the newest row (frozen like any read, so new rows never move the view); replies still landing
        // in the catch-up are appended below it (extendUnread) until he scrolls.
        if n <= Self.maxRows { window = max(window, n); endId = it.last?.id; endFallback = it.count; unreadEnd = endId }
        else { window = Self.maxRows; endId = it[a + Self.maxRows - 1].id; endFallback = a + Self.maxRows; unreadEnd = nil }
        unreadAnchor = id
        following = false; feed.follow = false; seenBottom = true; returning = nil; unreadAt = Date()
        LaunchTiming.mark("unread_open", once: false, ["id": id, "index": a, "rows": n, "seen": seen.replacingOccurrences(of: "\n", with: "|"), "window": window])
        landUnread(proxy, id: id)
        // Retry as the long body finishes laying out (the production miss: a complete tall Grok row was
        // already in the snapshot, initialOffset landed at its end, and one scrollTo lost the race).
        #if !os(iOS)
        for delay in [0.15, 0.4, 0.8, 1.4, 2.2] as [Double] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard unreadAnchor == id, unreadAt != nil, !following, !feed.fingerDown else { return }
                landUnread(proxy, id: id)
            }
        }
        #endif
        if QAScroll.read {
            Task { @MainActor in
                var t = 0.0
                for next in [1.0, 3.0, 6.0, 12.0] {
                    try? await Task.sleep(for: .seconds(next - t)); t = next
                    LaunchTiming.mark("unread_y", once: false, ["t": t, "id": id, "y": Double(feed.qaY[id] ?? -99999), "atBottom": atBottom, "following": following, "end": renderEnd(feed.items), "window": window])
                }
            }
        }
    }
    /// Replies still arriving right after an open-at-first-unseen: add them below (the view does not move) until he scrolls / pages.
    @MainActor private func extendUnread() -> Bool {
        if replyTopLocked, !following, let l = feed.items.last?.id {
            let it = feed.items
            window = max(window, min(Self.maxRows, it.count))
            endId = l; endFallback = it.count; unreadEnd = l
            return true
        }
        guard let u = unreadAt, Date().timeIntervalSince(u) < 20, let aid = unreadAnchor, let e = unreadEnd, endId == e, !following else { return false }
        let it = feed.items
        guard let a = it.lastIndex(where: { $0.id == aid }), it.count - a <= Self.maxRows, let l = it.last?.id else { return false }
        window = max(window, it.count - a); endId = l; endFallback = it.count; unreadEnd = l
        return true
    }
    private static let quietTick = Timer.publish(every: 15, on: .main, in: .common).autoconnect()
    @MainActor private func jumpTo(_ proxy: ScrollViewProxy, _ id: String, anchor: UnitPoint = .top) {
        #if os(iOS)
        if id == "bottom" { feed.chatList?.scrollToNewest(animated: false); return }
        if let fn = feed.scrollToId { fn(id, anchor); return }
        #endif
        proxy.scrollTo(id, anchor: anchor)
    }
    @ViewBuilder private func feedList(_ proxy: ScrollViewProxy, items: [Item], start: Int, end: Int, claude: Bool, projId: String, bgIdle: Int, bgByAgent: [(Agent, [String])]) -> some View {
            #if os(iOS)
            let runs = Item.runs(items)
            let senders = claude ? Item.showSender(items) : []
            let tasks = Set(bgByAgent.flatMap(\.1))
            let presentation = ChatFeedRowPresentation(showOriginal: showOriginal, claude: claude, backgroundTasks: tasks)
            let rowPresentation = items.indices.map { index in
                var row = presentation
                row.continues = runs[index].continues
                row.endsRun = runs[index].ends
                row.showSender = claude && senders[index]
                return row
            }
            ChatFeedList(
                items: items,
                spacing: claude ? CT.rowGap : (ChatDisplay.isCLI ? 4 : 12),
                contentPadding: claude ? CT.pagePadding : (ChatDisplay.isCLI ? 10 : 16),
                maxWidth: claude ? CT.maxWidth : (ChatDisplay.isCLI ? 900 : 720),
                runningTasks: (claude && bgIdle > 0) ? bgIdle : 0,
                pin: pinReq,
                background: claude ? CT.bg : (ChatDisplay.isCLI ? ChatDisplay.bg : Color.clear),
                presentation: presentation,
                rowPresentation: rowPresentation,
                following: $following,
                atBottom: $atBottom,
                seenBottom: $seenBottom,
                feed: feed,
                onDrag: {
                    cancelUnreadOpen()
                    if chat.isGroup { GroupPromptCheckpoint.clear(chat.project) }
                    clearReplyTopLock()
                },
                onReplyTopLock: { lockReplyTop() }
            ) { item, i in
                rowView(item, i: i, runs: runs, senders: senders, projId: projId, claude: claude)
                    .environment(\.bgTasks, tasks)
            }
            .background(claude ? CT.bg : (ChatDisplay.isCLI ? ChatDisplay.bg : Color.clear))
            .simultaneousGesture(TapGesture().onEnded {
                focused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            #else
            ScrollView {
                VStack(alignment: .leading, spacing: claude ? CT.rowGap : (ChatDisplay.isCLI ? 4 : 12)) {
                    let runs = Item.runs(items)
                    let senders = claude ? Item.showSender(items) : []     // name label on the first row of each agent's turn (Claude group feed)
                    // Older rows page in when the top is reached.
                    if start > 0 && !Self.modernScroll && window < Self.maxRows {      // iOS 17 / macOS 14: sentinel row
                        Color.clear.frame(height: 1).id("top-\(start)")
                            .onAppear { if seenBottom { window = min(window + 30, Self.maxRows) } }
                    }
                    ForEach(Array(items[start..<end].enumerated()), id: \.element.id) { j, item in
                        rowView(item, i: start + j, runs: runs, senders: senders, projId: projId, claude: claude)
                            .modifier(QARowProbe(id: item.id, feed: feed))
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(FeedCache.space)) } action: { feed.rowMoved(item.id, $0) }
                            .onDisappear { feed.rowFrames[item.id] = nil }
                    }
                    if claude && bgIdle > 0 && endId == nil { RunningTasksLine(count: bgIdle) }
                    // Bottom sentinel: visible = we're at the latest message.
                    // Ignore brief onDisappear during voice/send layout jumps (composer height change + new bubble),
                    // which used to flip atBottom=false and leave LazyVStack showing empty CLI-black viewport.
                    // (iOS 18 / macOS 15 measure "at the newest message" from the scroll geometry in PinnedToNewest instead.)
                    Color.clear.frame(height: 1).id("bottom")
                        .onAppear { if !Self.modernScroll { atBottom = true; seenBottom = true } }
                        .onDisappear {
                            if Self.modernScroll { return }
                            if let u = pinUntil, Date() < u { return }
                            atBottom = false
                        }
                    Color.clear.frame(height: following ? 0 : Self.readPad).id("readPad")
                }
                .environment(\.bgTasks, Set(bgByAgent.flatMap(\.1)))
                .padding(claude ? CT.pagePadding : (ChatDisplay.isCLI ? 10 : 16))
                .frame(maxWidth: claude ? CT.maxWidth : (ChatDisplay.isCLI ? 900 : 720))
                .frame(maxWidth: .infinity)
                .coordinateSpace(.named(FeedCache.space))
            }
            .modifier(FollowAnchor(following: following))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { feed.viewportH = $0 }
            .modifier(PinnedToNewest(atBottom: $atBottom, seenBottom: $seenBottom, following: $following, request: pinReq, holdUntil: pinUntil, latest: endId == nil,
                                     onEdge: { edgeHit($0, proxy) }, onDetach: { if endId == nil, let l = feed.items.last?.id { endId = l; endFallback = feed.items.count } }, feed: feed,
                                     onReplyTopLock: {
                                         if let id = feed.followLockId { jumpTo(proxy, id, anchor: .top) }
                                         lockReplyTop()
                                     }))
            .background(claude ? CT.bg : (ChatDisplay.isCLI ? ChatDisplay.bg : Color.clear))
            .scrollContentBackground(claude || ChatDisplay.isCLI ? .hidden : .automatic)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)       // drag down pulls the keyboard away, like Messages
            .simultaneousGesture(TapGesture().onEnded {
                focused = false
                #if os(iOS)
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                #endif
            })
            #endif
            #endif
    }

    var body: some View {
        let _ = quietNow
        let _ = night.isActive
        let proj = store.project(chat.project)
        let agents: [Agent] = chat.agent.map { [$0] } ?? proj.agentList
        // Claude group style: keep .thought / .live so tool step rows render. Show thinking only gates thinking text in TurnBlocks.
        let thinkOn = showThinking || (chat.isGroup && groupStyle == "claude")
        let fkey = FeedCache.Key(rev: store.feedRev, enf: Enforcer.shared.items.count, think: thinkOn, style: groupStyle, quiet: quietNow, project: proj.id,
                                 agents: agents, bucket: Int(Date().timeIntervalSince1970 / 30))
        // live (2026-10-27): no freeze while a backlog merges. Store sends no change per backlog event any more (one at
        // the end, or at once for a live socket message), so a live reply shows immediately and older ones merge in place.
        let items = feed.items(fkey, frozen: false) { Item.visible(Item.build(store, agents: agents, mail: chat.isGroup, project: proj.id), showThinking: thinkOn) }
        let end = renderEnd(items)
        let start = max(0, end - window)
        // Group target: last agent with a final reply (not You, not mail); Grok if none. Manual pick sticks until the next reply.
        let last = agents.compactMap { a in store.msgs(a, proj.id).last(where: { $0.kind == .agent }).map { (a, $0) } }.max { $0.1.time < $1.1.time }
        let lastId = last?.1.id ?? ""
        // First-message chooser: a multi-agent project's group with no reply yet and no chosen target asks "All agents or one".
        let gt = chat.isGroup ? store.groupTargets[proj.id] : nil
        let saved = chat.isGroup ? savedPicks()[proj.id] : nil                 // his persisted pick: agent rawValue | "all"
        let savedAgent = saved.flatMap(Agent.init(rawValue:)).flatMap { agents.contains($0) ? $0 : nil }
        let gtAgent = gt.flatMap(Agent.init(rawValue:)).flatMap { agents.contains($0) ? $0 : nil }
        let sendAll = chat.isGroup && agents.count > 1 && (saved == "all" || (saved == nil && gt == "all"))
        let needsChoice = chat.isGroup && agents.count > 1 && saved == nil && gt == nil && last == nil
        // Never re-derived from who spoke last once he has picked (that was the auto-switch-to-Claude bug).
        let target: Agent = chat.agent ?? savedAgent ?? gtAgent ?? last?.0 ?? (agents.contains(.grok) ? .grok : agents.first ?? .grok)
        // Claude-style group chat (GroupFeed.swift + ClaudeTheme.swift); the CLI / Bubbles looks are untouched elsewhere.
        let claude = chat.isGroup && groupStyle == "claude"
        let emptyInk: AnyShapeStyle = claude && night.isActive ? AnyShapeStyle(CT.dim) : AnyShapeStyle(.tertiary)
        let working: [Agent] = items.compactMap { if case .live(_, let a) = $0 { return a }; return nil }
        // Claude app subtitle = workspace name (never "X working").
        // qa3: Claude Code background tasks still running after the turn (Claude iOS "1 running task" + header spinner).
        let bgByAgent: [(Agent, [String])] = claude ? agents.compactMap { a in let r = BgTasks.running(store.msgs(a, proj.id)); return r.isEmpty ? nil : (a, r) } : []
        let bgIdle = bgByAgent.filter { !working.contains($0.0) }.reduce(0) { $0 + $1.1.count }
        let subtitle = claude ? "Agents" : (working.isEmpty ? agents.map(\.name).joined(separator: " · ") : working.map(\.name).joined(separator: ", ") + " working")

        // Composer docks in a bottom VStack (same pattern as GemmaChatView). safeAreaInset on
        // ScrollViewReader was floating the input mid-screen over the group feed while scrolling.
        VStack(spacing: 0) {
        ScrollViewReader { proxy in
            feedList(proxy, items: items, start: start, end: end, claude: claude, projId: proj.id, bgIdle: bgIdle, bgByAgent: bgByAgent)
            .task {     // test hook (screenshots): --scroll-bottom keeps jumping to the newest item while history loads
                guard CommandLine.arguments.contains("--scroll-bottom") else { return }
                for _ in 0..<4 { try? await Task.sleep(for: .seconds(4)); jumpTo(proxy, "bottom", anchor: .bottom) }
            }
            .task {     // QA hook (simulator only): --qa-pick <agent> acts like his chip tap, once per launch
                let args = CommandLine.arguments
                guard chat.isGroup, let i = args.firstIndex(of: "--qa-pick"), args.indices.contains(i + 1) else { return }
                try? await Task.sleep(for: .milliseconds(1500)); if args[i + 1] == "none" { composerTargets = "{}" } else { setPick(proj.id, args[i + 1]) }
            }
            .task {     // QA hook (simulator): --qa-stress scrolls up 12 pages (window grows), then idles while the harness injects live replies; MainProbe logs main-thread latency
                guard CommandLine.arguments.contains("--qa-stress") else { return }
                let probe = MainProbe.shared; probe.start()
                try? await Task.sleep(for: .seconds(5))
                do { let (mx, tot) = probe.take(); LaunchTiming.mark("qa_launch", once: false, ["max_ms": mx, "blocked_ms": tot]) }
                let nSteps = CommandLine.arguments.firstIndex(of: "--qa-stress-steps").flatMap { Int(CommandLine.arguments[$0 + 1]) } ?? 12
                following = false
                for k in 0..<nSteps {
                    let it = feed.items; let e = renderEnd(it); let st = max(0, e - window)
                    jumpTo(proxy, it[st].id, anchor: .top)
                    if k % 3 == 2 { var rq = URLRequest(url: URL(string: "http://127.0.0.1:8099/qa/inject?topic=example-claude&n=2")!); rq.httpMethod = "POST"; _ = try? await URLSession.shared.data(for: rq) }
                    try? await Task.sleep(for: .seconds(1.5))
                    let (mx, tot) = probe.take()
                    LaunchTiming.mark("qa_scroll", once: false, ["step": k, "window": window, "start": st, "end": e, "items": feed.items.count, "max_ms": mx, "blocked_ms": tot])
                }
                for k in 0..<6 {
                    var rq = URLRequest(url: URL(string: "http://127.0.0.1:8099/qa/inject?topic=example-claude&n=3")!); rq.httpMethod = "POST"; _ = try? await URLSession.shared.data(for: rq)
                    try? await Task.sleep(for: .seconds(2))
                    let (mx, tot) = probe.take()
                    LaunchTiming.mark("qa_live", once: false, ["step": k, "window": window, "end": renderEnd(feed.items), "items": feed.items.count, "max_ms": mx, "blocked_ms": tot])
                }
            }
            .task {     // QA hook (simulator): --qa-history pages up through the history (window grows, then slides), injects live replies while scrolled up, then taps "latest"
                guard CommandLine.arguments.contains("--qa-history") else { return }
                try? await Task.sleep(for: .seconds(5))
                following = false
                for k in 0..<9 {
                    let it = feed.items; let e = renderEnd(it); let st = max(0, e - window)
                    jumpTo(proxy, it[st].id, anchor: .top)
                    try? await Task.sleep(for: .seconds(1.5))
                    LaunchTiming.mark("qa_hist", once: false, ["step": k, "window": window, "start": st, "end": e, "items": it.count, "trimmed": endId != nil])
                }
                var rq = URLRequest(url: URL(string: "http://127.0.0.1:8099/qa/inject?topic=example-claude&n=3")!); rq.httpMethod = "POST"
                _ = try? await URLSession.shared.data(for: rq)
                LaunchTiming.mark("qa_hist", once: false, ["step": "injected", "items": feed.items.count, "end": renderEnd(feed.items)])
                try? await Task.sleep(for: .seconds(6))
                LaunchTiming.mark("qa_hist", once: false, ["step": "after_inject", "items": feed.items.count, "end": renderEnd(feed.items), "trimmed": endId != nil, "first": feed.items[max(0, renderEnd(feed.items) - window)].id])
                window = 24; pin(proxy, animated: false)
                try? await Task.sleep(for: .seconds(2.5))
                LaunchTiming.mark("qa_hist", once: false, ["step": "latest", "items": feed.items.count, "end": renderEnd(feed.items), "trimmed": endId != nil, "window": window])
            }
            .task {     // QA hook (simulator): --qa-read <msgId> scrolls to the middle of that message, lets go (as his finger would), then
                        // logs where the message sits on screen every 0.25 s for 70 s while the harness publishes live events. It must not move.
                let args = CommandLine.arguments
                guard let i = args.firstIndex(of: "--qa-read") else { return }
                try? await Task.sleep(for: .seconds(6))
                let want = args.indices.contains(i + 1) ? args[i + 1] : ""
                let it = feed.items
                guard let id = (it.last(where: { $0.id == want }) ?? it.last(where: { if case .msg = $0 { return true }; return false }))?.id else { return }
                following = false
                jumpTo(proxy, id, anchor: UnitPoint(x: 0.5, y: 0.45))
                try? await Task.sleep(for: .milliseconds(700))
                if endId == nil, let l = feed.items.last?.id { endId = l; endFallback = feed.items.count }      // what onDetach does when he lets go
                try? await Task.sleep(for: .milliseconds(300))
                feed.capture()                                                                                  // what the end of his scroll does
                LaunchTiming.mark("qa_read", once: false, ["k": -1, "id": id, "y": Double(feed.qaY[id] ?? -99999)])
                for k in 0..<280 {
                    try? await Task.sleep(for: .milliseconds(250))
                    // --qa-read-finger: act as if his finger is on the glass from k 4 to 20 (spans the first live event): the hold must not fight it.
                    if args.contains("--qa-read-finger") { if k == 4 { feed.fingerDown = true }; if k == 20 { feed.fingerDown = false; feed.capture() } }
                    #if os(iOS)
                    // --qa-read-kb: keyboard up at k 20, down at k 60, while scrolled up.
                    if args.contains("--qa-read-kb") {
                        func find(_ v: UIView) -> UIView? { v is PasteTextView ? v : v.subviews.lazy.compactMap(find).first }
                        if k == 20 { focused = true; if let w = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first, let t = find(w) { t.becomeFirstResponder() } }
                        if k == 60 { focused = false; UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                    }
                    #endif
                    LaunchTiming.mark("qa_read", once: false, ["k": k, "y": Double(feed.qaY[id] ?? -99999), "atBottom": atBottom, "following": following,
                                                              "items": feed.items.count, "end": renderEnd(feed.items), "window": window])
                }
            }
            .task {     // test hook (screenshots): --focus-composer raises the keyboard a few seconds after the chat opens
                guard CommandLine.arguments.contains("--focus-composer") else { return }
                try? await Task.sleep(for: .seconds(4)); focused = true
                #if os(iOS)
                func find(_ v: UIView) -> UIView? { v is PasteTextView ? v : v.subviews.lazy.compactMap(find).first }
                if let w = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first, let t = find(w) { t.becomeFirstResponder() }
                #endif
            }
            .task {     // QA: --qa-bottom-drag — start following at the bottom, drag up like a finger, wait for
                        // delayed pins / layout, and require the offset to stay up (the open-and-return-to-bottom freeze).
                guard CommandLine.arguments.contains("--qa-bottom-drag") else { return }
                for _ in 0..<300 {
                    if !feed.items.isEmpty, feed.containerH > 1 { break }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                try? await Task.sleep(for: .milliseconds(600))
                following = true; feed.follow = true; feed.fingerDown = false
                let off0 = feed.offY
                let gap0 = feed.gap
                LaunchTiming.mark("qa_bottom_drag", once: false, ["k": "base", "off": Double(off0), "gap": Double(gap0), "following": following, "atBottom": atBottom, "items": feed.items.count])
                feed.fingerDown = true
                following = false
                feed.follow = false
                feed.capture()
                feed.restOff = nil
                feed.scrollToY?(off0 + feed.insetTop - 200)
                var moved = false
                var snapped = false
                var off = off0
                for _ in 0..<200 {
                    try? await Task.sleep(for: .milliseconds(10))
                    off = feed.offY
                    if abs(off - off0) > 20 { moved = true }
                    if moved && feed.gap <= 2 { snapped = true; break }
                }
                try? await Task.sleep(for: .milliseconds(400))
                feed.fingerDown = false
                following = atBottom && feed.gap <= 2
                feed.follow = following
                try? await Task.sleep(for: .milliseconds(800))     // delayed pinBottom / size-change pins
                let offEnd = feed.offY
                let stayedUp = moved && (off0 - offEnd) > 80 && feed.gap > 20
                let pass = stayedUp && !snapped && !following
                LaunchTiming.mark("qa_bottom_drag", once: false, [
                    "k": "end", "off0": Double(off0), "off": Double(offEnd), "gap0": Double(gap0), "gap": Double(feed.gap),
                    "moved": moved, "snapped": snapped, "following": following, "atBottom": atBottom, "pass": pass
                ])
                NSLog("[BottomDrag] moved=%@ snapped=%@ off0=%.1f off=%.1f gap=%.1f following=%@ pass=%@", moved.description, snapped.description, off0, offEnd, feed.gap, following.description, pass.description)
            }
            .task {     // QA (simulator): --qa-launch-scroll — as soon as the feed has a layout, scroll a little and
                        // record how long until the offset moves (cold). Then tear the mic down and start it again
                        // (warm reopen, no new messages) and scroll at once. Pass if the offset moves within 300 ms.
                guard CommandLine.arguments.contains("--qa-launch-scroll") else { return }
                let appeared = Date()
                for _ in 0..<200 {
                    if !feed.items.isEmpty { break }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                func probe(_ label: String) async {
                    let t0 = Date()
                    let sinceActive0 = Int(t0.timeIntervalSince(LaunchTiming.lastActiveAt) * 1000)
                    let off0 = feed.offY
                    following = false; feed.follow = false; feed.fingerDown = true
                    feed.scrollToY?(off0 + feed.insetTop - 80)
                    var moved = false
                    var ms = 0
                    var sinceActive = sinceActive0
                    for _ in 0..<200 {
                        try? await Task.sleep(for: .milliseconds(10))
                        ms = Int(Date().timeIntervalSince(t0) * 1000)
                        sinceActive = Int(Date().timeIntervalSince(LaunchTiming.lastActiveAt) * 1000)
                        if abs(feed.offY - off0) > 2 { moved = true; break }
                    }
                    feed.fingerDown = false
                    let pass = moved && ms <= 300
                    LaunchTiming.mark("qa_launch_scroll", once: false, [
                        "k": label, "ms": ms, "since_active_ms": sinceActive, "since_appear_ms": Int(Date().timeIntervalSince(appeared) * 1000),
                        "moved": moved, "pass": pass, "off0": Double(off0), "off": Double(feed.offY), "items": feed.items.count
                    ])
                    NSLog("[LaunchScroll] %@ scroll %d ms since-active %d moved=%@ pass=%@", label, ms, sinceActive, moved.description, pass.description)
                }
                await probe("cold")
                let tw = Date()
                Voice.shared.qaKickStandby()
                await probe("warm")
                LaunchTiming.mark("qa_launch_scroll_done", once: false, ["kick_ms": Int(Date().timeIntervalSince(tw) * 1000)])
            }
            .task {     // QA (simulator): --qa-openjump — cold open, land slightly above the bottom (no finger),
                        // then inject Claude final + Running + composer queue, then Grok + a streaming Claude reply.
                let args = CommandLine.arguments
                guard args.contains("--qa-openjump") else { return }
                try? await Task.sleep(for: .seconds(2.0))
                following = false
                feed.follow = false
                feed.fingerDown = true
                feed.anchor = nil
                try? await Task.sleep(for: .milliseconds(300))
                for _ in 0..<3 {
                    feed.scrollToY?(feed.offY + feed.insetTop + feed.gap - 16)
                    try? await Task.sleep(for: .milliseconds(350))
                    if abs(feed.gap - 16) < 2 { break }
                }
                feed.fingerDown = false
                if endId == nil, let l = feed.items.last?.id { endId = l; endFallback = feed.items.count }
                feed.capture()
                let grokId = feed.items.first(where: {
                    if case .msg(let m, _) = $0 { return m.text.contains("QA-OPEN-GROK") }; return false
                })?.id
                let id = grokId ?? feed.anchor?.id ?? feed.items.last?.id ?? ""
                let y0 = feed.qaY[id] ?? -99999
                LaunchTiming.mark("qa_openjump", once: false, ["k": "base", "id": id, "y": Double(y0), "gap": Double(feed.gap),
                                                               "atBottom": atBottom, "following": following, "items": feed.items.count])
                NSLog("[OpenJump] base id=%@ y=%.1f gap=%.1f following=%@", id, y0, feed.gap, following.description)
                try? await Task.sleep(for: .seconds(2.0))     // ~4 s after open, matching the video
                feed.capture()
                GroupFixtures.injectOpenJump("wave1")
                let t0 = Date()
                func sample(_ k: String) {
                    let y = feed.qaY[id] ?? -99999
                    LaunchTiming.mark("qa_openjump", once: false, ["k": k, "id": id, "y": Double(y), "y0": Double(y0),
                                                                   "dy": Double(y - y0), "gap": Double(feed.gap),
                                                                   "atBottom": atBottom, "following": following, "items": feed.items.count])
                    NSLog("[OpenJump] t=%@ dy=%.2f y=%.1f following=%@", k, y - y0, y, following.description)
                }
                try? await Task.sleep(for: .milliseconds(100)); sample("0.1")
                try? await Task.sleep(for: .milliseconds(400)); sample("0.5")
                feed.capture()
                GroupFixtures.injectOpenJump("wave2")
                try? await Task.sleep(for: .milliseconds(500)); sample("1")
                for step in 2...8 {
                    try? await Task.sleep(for: .milliseconds(350))
                    GroupFixtures.injectOpenJump("grow-\(step)")
                }
                let w3 = 3.0 - Date().timeIntervalSince(t0)
                if w3 > 0 { try? await Task.sleep(for: .seconds(w3)) }
                sample("3")
                let w6 = 6.0 - Date().timeIntervalSince(t0)
                if w6 > 0 { try? await Task.sleep(for: .seconds(w6)) }
                sample("6")
            }
            .task {     // QA (simulator): --qa-neverjump <near|tall|mid> <reply|reply-open|grow|tool|grok|resize|slide>
                        // sits where he would be reading (not at the exact bottom), injects a content change, and logs the
                        // reading row's screen Y at 0.1, 0.5, 1, 3, 6 s. It must not move (±1 pt) and must not flicker.
                let args = CommandLine.arguments
                guard let i = args.firstIndex(of: "--qa-neverjump") else { return }
                let place = args.indices.contains(i + 1) && !args[i + 1].hasPrefix("--") ? args[i + 1] : "near"
                let inj = args.indices.contains(i + 2) && !args[i + 2].hasPrefix("--") ? args[i + 2] : "reply"
                // Stay following at the bottom for 5 s so the default bottom anchor can settle; then leave it.
                try? await Task.sleep(for: .seconds(5))
                following = false
                feed.follow = false
                feed.fingerDown = true          // don't let keepVisible fight the programmatic park
                feed.anchor = nil
                if place == "mid" || inj == "slide" {
                    window = min(Self.maxRows, max(window, feed.items.count))
                    try? await Task.sleep(for: .milliseconds(400))
                }
                func itemId(prefix: String) -> String? {
                    feed.items.first(where: {
                        switch $0 {
                        case .msg(let m, _): return m.text.contains(prefix)
                        case .thought(let l, _, _), .live(let l, _): return l.contains(where: { $0.text.contains(prefix) })
                        default: return false
                        }
                    })?.id
                }
                switch place {
                case "tall":
                    if let id = itemId(prefix: "QA-TALL-LAST") ?? feed.items.last?.id { jumpTo(proxy, id, anchor: .top) }
                case "mid":
                    if let id = itemId(prefix: "QA-READ-MID") { jumpTo(proxy, id, anchor: UnitPoint(x: 0.5, y: 0.45)) }
                    else if feed.items.count > 8 { jumpTo(proxy, feed.items[feed.items.count / 2].id, anchor: UnitPoint(x: 0.5, y: 0.45)) }
                default:     // near: a few points off the newest row (not following)
                    #if os(iOS)
                    if let list = feed.chatList {
                        list.scrollNearNewest(gap: 22)
                        try? await Task.sleep(for: .milliseconds(800))
                        break
                    }
                    #endif
                    if feed.gap > 4 {
                        feed.scrollToBottom?()
                        try? await Task.sleep(for: .milliseconds(700))
                    }
                    feed.scrollToY?(feed.offY + feed.insetTop - 22)
                    try? await Task.sleep(for: .milliseconds(500))
                    if feed.gap < 20 || feed.gap > 150 {
                        feed.scrollToBottom?()
                        try? await Task.sleep(for: .milliseconds(700))
                        feed.scrollToY?(feed.offY + feed.insetTop - 22)
                    }
                }
                try? await Task.sleep(for: .milliseconds(800))
                seenBottom = true
                feed.fingerDown = false
                if inj != "reply-open", endId == nil, let l = feed.items.last?.id { endId = l; endFallback = feed.items.count }
                if inj == "reply-open" { endId = nil }
                try? await Task.sleep(for: .milliseconds(350))
                feed.follow = false
                feed.capture()
                var id = feed.anchor?.id ?? itemId(prefix: place == "mid" ? "QA-READ-MID" : (place == "tall" ? "QA-TALL-LAST" : "")) ?? feed.items.last?.id ?? ""
                if inj == "slide" {
                    // Slide is triggered at the top of the rendered window: park that top row on screen, then drop 30 newest rows.
                    let it = feed.items; let e = renderEnd(it); let st = max(0, e - window)
                    if st < it.count {
                        id = it[st].id
                        feed.fingerDown = true; feed.anchor = nil
                        for _ in 0..<5 {
                            if let f = feed.rowFrames[id] { feed.scrollToY?(f.min + feed.insetTop) }
                            else { jumpTo(proxy, id, anchor: .top) }
                            try? await Task.sleep(for: .milliseconds(300))
                            let y = feed.qaY[id] ?? 9999
                            if y > -2 && y < 120 { break }
                        }
                        feed.fingerDown = false
                        feed.capture()
                        if let f = feed.rowFrames[id] { feed.anchor = (id, f.min - feed.offY, f.min) }
                    }
                }
                let y0 = feed.qaY[id] ?? -99999
                LaunchTiming.mark("qa_neverjump", once: false, ["k": "base", "place": place, "inj": inj, "id": id, "y": Double(y0),
                                                               "atBottom": atBottom, "following": following, "items": feed.items.count,
                                                               "end": renderEnd(feed.items), "window": window, "gap": Double(feed.gap)])
                NSLog("[NeverJump] base place=%@ inj=%@ id=%@ y=%.1f gap=%.1f atBottom=%@ following=%@", place, inj, id, y0, feed.gap, atBottom.description, following.description)
                if inj == "slide" {
                    let it = feed.items; let e = renderEnd(it)
                    let keep = id
                    let vis = feed.rowFrames[keep].map { $0.min - feed.offY } ?? (feed.qaY[keep] ?? 0)
                    feed.anchor = (keep, vis, feed.rowFrames[keep]?.min ?? 0)
                    let newEnd = e - 30
                    if newEnd > 0, newEnd <= it.count {
                        endId = it[newEnd - 1].id; endFallback = newEnd
                    }
                } else if inj == "resize" {
                    GroupFixtures.injectNeverJump("resize", readId: id)
                } else if inj == "grow" {
                    GroupFixtures.injectNeverJump("grow-start", readId: id)
                } else {
                    GroupFixtures.injectNeverJump(inj, readId: id)
                }
                let t0 = Date()
                for (label, sec) in [("0.1", 0.1), ("0.5", 0.5), ("1", 1.0), ("3", 3.0), ("6", 6.0)] as [(String, Double)] {
                    let wait = sec - Date().timeIntervalSince(t0)
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    if inj == "grow" { GroupFixtures.injectNeverJump("grow-\(label)", readId: id) }
                    let y = feed.qaY[id] ?? -99999
                    LaunchTiming.mark("qa_neverjump", once: false, ["k": label, "place": place, "inj": inj, "id": id, "y": Double(y),
                                                                   "y0": Double(y0), "dy": Double(y - y0), "atBottom": atBottom, "following": following,
                                                                   "items": feed.items.count, "end": renderEnd(feed.items), "window": window, "gap": Double(feed.gap)])
                    NSLog("[NeverJump] t=%@ dy=%.2f y=%.1f y0=%.1f following=%@", label, y - y0, y, y0, following.description)
                }
            }
            .task {     // Park mid-feed and assert the same top row stays within one point during two minutes of updates.
                guard CommandLine.arguments.contains("--qa-hammer") else { return }
                try? await Task.sleep(for: .seconds(5))
                guard feed.items.count > 8 else { return }
                following = false
                feed.follow = false
                returning = nil
                jumpTo(proxy, feed.items[feed.items.count / 2].id, anchor: UnitPoint(x: 0.5, y: 0.35))
                try? await Task.sleep(for: .seconds(1))
                #if os(iOS)
                feed.chatList?.publishGeometry()
                #endif
                feed.capture()
                guard let anchor = feed.anchor, let y0 = feed.qaY[anchor.id] else {
                    LaunchTiming.mark("qa_hammer", once: false, ["k": "end", "pass": false, "reason": "no visible anchor"])
                    return
                }
                let id = anchor.id
                LaunchTiming.mark("qa_hammer", once: false, ["k": "base", "id": id, "y": Double(y0), "items": feed.items.count])
                let deadline = Date().addingTimeInterval(120)
                var tick = 0
                var worst: CGFloat = 0
                var idChanged = false
                while Date() < deadline && !Task.isCancelled {
                    GroupFixtures.injectHammer(tick: tick, readId: id)
                    tick += 1
                    try? await Task.sleep(for: .milliseconds(250))
                    #if os(iOS)
                    feed.chatList?.publishGeometry()
                    #endif
                    let y = feed.qaY[id]
                    let drift = y.map { abs($0 - y0) } ?? 99999
                    worst = max(worst, drift)
                    idChanged = idChanged || feed.anchor?.id != id
                    if tick % 8 == 0 || drift > 1 {
                        LaunchTiming.mark("qa_hammer", once: false, [
                            "k": "t\(tick)", "id": id, "y": Double(y ?? -99999), "dy": Double(drift),
                            "items": feed.items.count, "anchor": feed.anchor?.id ?? "-", "gap": Double(feed.gap)
                        ])
                    }
                }
                LaunchTiming.mark("qa_hammer", once: false, [
                    "k": "end", "id": id, "worst": Double(worst), "idChanged": idChanged, "ticks": tick,
                    "items": feed.items.count, "following": following,
                    "pass": tick >= 400 && worst <= 1 && !idChanged && !following
                ])
            }
            #if targetEnvironment(simulator)
            .task {
                guard chat.isGroup, CommandLine.arguments.contains("--qa-send-before-lock"),
                      Store.qaNtfy?.hasPrefix("http://127.0.0.1:") == true else { return }
                try? await Task.sleep(for: .seconds(2))
                let sent = await store.send("QA prompt before locking the phone.", to: .claude, project: chat.project)
                LaunchTiming.mark("qa_sent_before_lock", ["sent": sent])
            }
            #endif
            .task {     // QA (simulator): --qa-replytop <long|short|stream|multi> injects a live reply after he is following at the bottom.
                let args = CommandLine.arguments
                guard chat.isGroup, let i = args.firstIndex(of: "--qa-replytop") else { return }
                let mode = args.indices.contains(i + 1) && !args[i + 1].hasPrefix("--") ? args[i + 1] : "long"
                try? await Task.sleep(for: .seconds(5))
                if mode == "stream" {
                    GroupFixtures.injectReplyTop(mode: "stream-start")
                    for step in 2...20 {
                        try? await Task.sleep(for: .milliseconds(450))
                        GroupFixtures.growReplyTop(step: step)
                    }
                } else if mode == "multi" {
                    GroupFixtures.injectReplyTop(mode: "multi")
                    try? await Task.sleep(for: .seconds(2))
                    GroupFixtures.injectReplyTop(mode: "multi-2")
                } else {
                    GroupFixtures.injectReplyTop(mode: mode)
                }
            }
            // Keep the newest message in view as the keyboard shows — only when he is following at the exact bottom.
            .onChange(of: focused) { if following && atBottom && endId == nil { Task { try? await Task.sleep(for: .milliseconds(300)); if !feed.fingerDown, following, atBottom { pin(proxy, animated: true) } } } }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                if following && atBottom && endId == nil { Task { try? await Task.sleep(for: .milliseconds(300)); if !feed.fingerDown, following, atBottom { pin(proxy, animated: true) } } }
            }
            #endif
            // Follow new messages only when already at the bottom, so reading older messages isn't yanked away.
            .onChange(of: items.last?.id) {
                if openAtUnseen(proxy) || extendUnread() { feed.lastCount = items.count; return }     // agents replied while he was away
                noteLiveReply(items, previousCount: feed.lastCount)
                defer { markSeen() }
                #if os(iOS)
                feed.lastCount = items.count
                #else
                let jump = abs(items.count - feed.lastCount) > 2      // a backlog landed: one jump, never an animated scroll-through
                feed.lastCount = items.count
                let early = Date().timeIntervalSince1970 - LaunchTiming.processStart < 60
                // Opening, catch-up and live messages: the bottom anchor keeps the newest row in view; this only re-asserts it while he is at the bottom.
                // replytop: if a live agent reply is growing past the viewport, the scroll-geometry hook stops following at its start.
                if following && atBottom && endId == nil && !feed.fingerDown { pinBottom(proxy, lastId: items.last?.id, animated: !jump); if early { LaunchTiming.mark("feed_update", once: false, ["items": items.count, "mode": jump ? "jump" : "animated"]) } }
                #endif
            }
            #if os(iOS)
            .onChange(of: store.feedRev) {
                guard chat.isGroup, scenePhase == .active, !feed.fingerDown,
                      returning != nil || unreadAnchor?.hasPrefix("local-") == true || unreadAnchor?.hasPrefix("xlocal-") == true,
                      let prompt = GroupPromptCheckpoint.load(chat.project) else { return }
                let localID = prompt.localID ?? prompt.id
                if let id = unreadAnchor, (id == localID || id == "x" + localID),
                   let index = groupPromptIndex(prompt), feed.items[index].id != id {
                    unreadAnchor = feed.items[index].id
                    landUnread(proxy, id: feed.items[index].id)
                } else if promptOnReturn() != nil {
                    _ = openAtUnseen(proxy)
                }
            }
            #endif
            .onChange(of: seenBottom) { if seenBottom { LaunchTiming.mark("content_visible", ["items": feed.items.count, "bulk": store.bulk, "snapshot": store.restoredFromSnapshot]) } }
            .onReceive(Self.quietTick) { t in if working.contains(.codex) { quietNow = t } }
            .modifier(UnreadHooks(phase: scenePhase, following: following, onPhase: { old, new in
                if CommandLine.arguments.contains("--qa-hammer") {
                    LaunchTiming.mark("qa_hammer_phase", once: false, ["phase": "\(new)"])
                }
                #if os(iOS)
                if chat.isGroup {
                    groupSceneChanged(new, proxy)
                    return
                }
                if new == .background { returning = following && atBottom ? Date() : nil }
                #else
                if old == .background { returning = Date() }
                #endif                             // on the way back: rows landing now are not "seen"
                if new != .active { if old == .active || new == .background { markSeen(force: true) } }     // leaving (not the way back: background -> inactive -> active)
                else if old != .active, let r = returning, Date().timeIntervalSince(r) < 15 {
                    returning = Date()
                    // A notification tap lands its route a moment after the app becomes active: decide after it.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { _ = openAtUnseen(proxy) }
                }
            }, onFollow: { markSeen(force: true) }, onLeave: { markSeen(force: true) }, onRoute: {
                showLive = false   // liveswipe: a notification tap should land on the chat, not stay on Empire Live
                clearReplyTopLock()
                // App icon, app switcher, and notification tap all land at the first unseen reply; the arrow goes to newest.
                if QAScroll.gap { LaunchTiming.mark("unread_route", once: false, ["pending": unreadPending != nil, "opened": unreadAt != nil]) }
                returning = Date()
                _ = openAtUnseen(proxy)
            }))     // back at the newest (arrow / scrolled down / sent); chat closed
            // Your own send always scrolls down (even if you were reading older messages) and resumes following.
            // Voice sends are the risky case: composer collapses (preview → text field) while the bubble lands,
            // and LazyVStack + CLI near-black bg can leave an empty viewport until the user scrolls.
            .onChange(of: store.sentTick) {
                #if os(iOS)
                if chat.isGroup {
                    guard store.viewing == chat else { return }
                    cancelUnreadOpen()
                }
                #endif
                clearReplyTopLock()
                pinBottom(proxy, lastId: items.last?.id, force: true)
            }
            // Same pin when the voice take finishes finalizing (preview drops even if send was a no-op).
            .onChange(of: voice.finalizing) { _, now in
                if !now, voice.context == chat { pinBottom(proxy, lastId: items.last?.id, force: true) }
            }
            .onChange(of: voice.recording) { _, now in
                if !now, !voice.finalizing, voice.context == chat { pinBottom(proxy, lastId: items.last?.id, force: true) }
            }
            .onAppear {
                feed.lastCount = items.count
                returning = Date()
                DispatchQueue.main.async { _ = openAtUnseen(proxy) }
                // neverjump: following starts true so a cold open at the newest can stick; if the first layout
                // leaves a gap above the bottom (unread land, a Running row, a safe-area settle), drop it.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    #if !os(iOS)
                    if following, unreadPending == nil, unreadAt == nil, (!atBottom || feed.gap > 2) {
                        following = false
                        feed.follow = false
                        if endId == nil, let l = feed.items.last?.id { endId = l; endFallback = feed.items.count }
                        feed.capture()
                    }
                    #endif
                    // Snapshot / lastSeen may not have been ready on the first try (cold open of a complete feed).
                    if unreadAt == nil, unreadPending == nil { _ = openAtUnseen(proxy) }
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1500))
                    if unreadAt == nil, unreadPending == nil { _ = openAtUnseen(proxy) }
                }
                LaunchTiming.mark("chat_appear", ["items": items.count, "bulk": store.bulk, "snapshot": store.restoredFromSnapshot])
            }
            .overlay {
                if items.isEmpty {
                    // New/empty chat: blank right away (iMessage style). Loading only for an older chat while the
                    // first history fetch is really in flight, and only after ~1 s.
                    if !store.historyLoaded && (proj.id == defaultProjectId || proj.createdAt < store.launchedAt - 60) { DelayedLoading() }
                    else {
                        Text(chat.isGroup && agents.count > 1 ? "New conversation" : "New conversation with \(agents.first?.name ?? "")")
                            .font(.footnote).foregroundStyle(emptyInk).allowsHitTesting(false)
                    }
                }
            }
            .overlay(alignment: claude ? .bottom : .bottomTrailing) {
                if (!atBottom || endId != nil) && !items.isEmpty {
                    Button {
                        #if os(iOS)
                        cancelUnreadOpen()
                        if chat.isGroup { GroupPromptCheckpoint.clear(chat.project) }
                        #endif
                        clearReplyTopLock()
                        window = 24
                        pin(proxy, animated: true)
                    } label: {
                        Image(systemName: "arrow.down").font(.headline).foregroundStyle(claude ? CT.fg : .white)
                            .frame(width: 36, height: 36).background(claude ? CT.composerFill : Color.gray.opacity(0.8), in: Circle())
                            .overlay(Circle().stroke(claude ? CT.border : .clear, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain).padding(16).help("Jump to latest")
                }
            }
        }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Composer(chat: chat, target: target, agents: agents, draft: $draft, focused: $focused, sendAll: sendAll, needsChoice: needsChoice,
                     choose: { store.setGroupTarget(proj.id, $0); setPick(proj.id, $0) }, claude: claude, busy: working.contains(target)) { setPick(proj.id, $0.rawValue) }
        }
        #if os(iOS)
        .keyboardOwned()          // keyboard space is OUR bottom padding (from the keyboard's own frame events), never SwiftUI's sticky keyboard inset
        #endif
        // Fill to the screen bottom, under the home indicator, so no region below the composer can ever show bare window black.
        .background { if claude { CT.bg.ignoresSafeArea() } else if ChatDisplay.isCLI { ChatDisplay.bg.ignoresSafeArea() } }
        #if os(iOS)
        .keyboardLayoutSettles()
        #endif
        .sheet(item: $activity) { t in ActivitySheet(agent: t.agent, startId: t.startId, fallback: t.fallback, close: { activity = nil }).fileRefHost() }
        .navigationTitle(chat.isGroup ? "Group · \(proj.name)" : proj.id == defaultProjectId ? target.name : "\(target.name) · \(proj.name)")
        .toolbar {
            #if os(iOS)
            if claude {
                // Claude iOS: round see-through hamburger (pops NavigationStack), not a system back chevron.
                NightGlassItem(placement: .topBarLeading, hide: night.isActive) {
                    Button { dismiss() } label: {
                        ClaudeMenuGlyph()
                    }
                    .accessibilityLabel("Back")
                }
                // Centered two-line title (bold session + gray workspace), like Claude iOS.
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(proj.name).font(CT.title).foregroundStyle(CT.fg).lineLimit(1)
                        Text(subtitle).font(CT.subtitle).foregroundStyle(CT.muted).lineLimit(1)
                    }
                }
            }
            #endif
            if claude {
                // Right: spinner while an agent is running, then a single "…" menu (mute / show-original / settings).
                if !working.isEmpty || !bgByAgent.isEmpty {
                    NightGlassItem(hide: night.isActive) {
                        RingSpinner().frame(width: CT.roundButton, height: CT.roundButton)
                    }
                    if #available(iOS 26.0, macOS 26.0, *) { ToolbarSpacer(.fixed) }   // separate glass circles, like Claude iOS
                }
                NightGlassItem(hide: night.isActive) {
                    Menu {
                        if chat.isGroup {
                            Button { speaker.on.toggle() } label: {
                                Label(speaker.on ? "Mute read-aloud" : "Read replies aloud",
                                      systemImage: speaker.on ? "speaker.slash" : "speaker.wave.2")
                            }
                            Section("Read-aloud speed") {
                                ForEach([0.8, 0.9, 1.0, 1.15, 1.3, 1.5], id: \.self) { sp in
                                    Button { speaker.speed = sp } label: {
                                        Label(String(format: "%.2g×", sp), systemImage: abs(speaker.speed - sp) < 0.01 ? "checkmark" : "speedometer")
                                    }
                                }
                            }
                        }
                        Button { showOriginal.toggle() } label: {
                            Label(showOriginal ? "Hide original" : "Show original", systemImage: showOriginal ? "eye.fill" : "eye")
                        }
                        Toggle(isOn: $showThinking) {
                            Label("Show thinking", systemImage: "brain")
                        }
                        // Keep mute / thinking-related / settings reachable; no nested Menu (SubagentsMenu is itself a Menu).
                        if let a = chat.agent {
                            let st = store.subagents[a]
                            Toggle(isOn: Binding(get: { st?.on ?? false }, set: { store.setSubagents(a, on: $0) })) {
                                Label("Sub-agents", systemImage: "person.2")
                            }
                        }
                        Button { FilesPresenter.shared.startDir = nil; FilesPresenter.shared.startQuery = ""; FilesPresenter.shared.open = true } label: {
                            Label("Project files", systemImage: "folder")
                        }
                        NavigationLink { FiltersView(project: proj.id) } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                    } label: {
                        ClaudeEllipsisGlyph()
                    }
                    .help("Chat actions")
                }
            } else {
                if chat.isGroup {
                    ToolbarItem {
                        Button { speaker.on.toggle() } label: { Image(systemName: speaker.on ? "speaker.wave.2.fill" : "speaker.slash") }
                            .help(speaker.on ? "Reading replies aloud (\(String(format: "%.2g", speaker.speed))×) · tap to stop" : "Read replies aloud")
                            .contextMenu {
                                ForEach([0.8, 0.9, 1.0, 1.15, 1.3, 1.5], id: \.self) { v in
                                    Button { speaker.speed = v } label: { Label(String(format: "%.2g× speed", v), systemImage: abs(speaker.speed - v) < 0.01 ? "checkmark" : "speedometer") }
                                }
                            }
                    }
                }
                if let a = chat.agent { ToolbarItem { SubagentsMenu(agent: a) } }
                ToolbarItem {
                    Button { showOriginal.toggle() } label: { Image(systemName: showOriginal ? "eye.fill" : "eye.slash") }
                        .help(showOriginal ? "Showing original text" : "Show original (unfiltered) text")
                }
                ToolbarItem { NavigationLink { FiltersView(project: proj.id) } label: { Image(systemName: "gearshape") } }
            }
        }
        #if os(iOS)
        .navigationBarBackButtonHidden(claude)
        // swipe-back (2026-11-16): keep the hamburger, restore the system edge-pop the hidden back button turned off.
        .background(InteractivePopEnabler(nightChrome: claude && night.isActive))
        // liveswipe (2026-11-16): right-edge swipe in the group chat pushes Empire Live; left-edge pop from Live returns here.
        .navigationDestination(isPresented: $showLive) {
            LiveView(close: { showLive = false })
                .toolbar(.hidden, for: .tabBar)
                .toolbar(.hidden, for: .navigationBar)
        }
        .background(RightEdgeLivePush(enabled: chat.isGroup && !showLive && activity == nil && !focused) { showLive = true })
        #endif
        .preferredColorScheme(ChatDisplay.isCLI && !claude ? .dark : nil)
        .onAppear {
            store.viewing = chat; store.markRead(chat); if GroupFixtures.state == nil { voice.chatVisible(true) }
            if GroupFixtures.state == "voicecancel" {
                voice.qaShowRecording(agent: .claude, from: chat, all: Agent.allCases, text: "This is a test voice message")
            }
        }
        .onDisappear {
            if store.viewing == chat { store.viewing = nil }
            if voice.recording, GroupFixtures.state != "voicecancel" { voice.cancel() }
            voice.chatVisible(false)
        }
    }

    @ViewBuilder private func rowView(_ item: Item, i: Int, runs: [(continues: Bool, ends: Bool)], senders: [Bool], projId: String, claude: Bool) -> some View {
        Group {
            if claude {
                GroupMessageView(item: item, showOriginal: showOriginal, continues: !senders[i], endsRun: runs[i].ends,
                                 reply: { a in setPick(projId, a.rawValue); focused = true }, openActivity: { activity = $0 })
            } else {
                ItemView(item: item, grouped: chat.isGroup, showOriginal: showOriginal, reply: { a in setPick(projId, a.rawValue); focused = true }, openActivity: { activity = $0 },
                         continues: runs[i].continues, endsRun: runs[i].ends)
                    .padding(.top, ChatDisplay.isCLI ? 0 : (runs[i].continues ? -9 : 0))
            }
        }
        .id(item.id)
    }

    /// Index just past the last rendered row. Anchored on an id, so rows arriving at the end do not move the window.
    private func renderEnd(_ items: [Item]) -> Int {
        guard let id = endId else { return items.count }
        if let i = items.lastIndex(where: { $0.id == id }) { return i + 1 }
        return min(max(endFallback, 1), items.count)
    }

    /// replytop (2026-11-16): a new agent row arrived while he was following at the bottom. Remember the first
    /// unread reply (or his own message just above it, if that row is not huge) as the lock target.
    @MainActor private func noteLiveReply(_ it: [Item], previousCount: Int) {
        guard following, atBottom, endId == nil, !feed.fingerDown, Date().timeIntervalSince(Self.routedAt) > 3 else { return }
        guard previousCount > 0, it.count > previousCount else { return }
        guard let firstNew = it[previousCount...].firstIndex(where: { !Self.isMine($0) }) else { return }
        if feed.followLockId != nil { return }          // already locked to the first reply of this cluster
        feed.followLockTriggerId = it[firstNew].id
        let before = firstNew > 0 ? it[firstNew - 1] : nil
        if let b = before, Self.isMine(b) {
            let h = feed.rowFrames[b.id].map { $0.max - $0.min } ?? 0
            let vh = feed.viewportH
            feed.followLockId = (vh > 80 && h > vh * 0.45) ? it[firstNew].id : b.id
        } else {
            feed.followLockId = it[firstNew].id
        }
        NSLog("[ReplyTop] followLock=%@ trigger=%@", feed.followLockId ?? "-", feed.followLockTriggerId ?? "-")
    }
    @MainActor private func lockReplyTop() {
        replyTopLocked = true
        unreadAt = Date()
        unreadAnchor = feed.followLockId
        if let l = feed.items.last?.id {
            endId = l; endFallback = feed.items.count; unreadEnd = l
        }
        NSLog("[ReplyTop] locked id=%@ end=%@", feed.followLockId ?? "-", endId ?? "-")
    }
    @MainActor private func clearReplyTopLock() {
        replyTopLocked = false
        feed.followLockId = nil
        feed.followLockTriggerId = nil
    }

    /// He reached the top (1) or bottom (2) of the rendered rows.
    @MainActor private func edgeHit(_ e: Int, _ proxy: ScrollViewProxy) {
        // One page per visit to an edge: the rows change first and the scroll follows a frame later, so the edge would still read
        // "reached" and page again and again (a cascade of slides). The next page waits until he has been away from that edge.
        if e == 0 {
            // Only clear the "already paged" latch when his finger left the edge.
            // A layout tick that briefly reports e==0 used to re-arm paging and jump 20–30 rows.
            if feed.fingerDown { pagedFrom = 0 }
            return
        }
        // neverjump QA positions the viewport itself (including the slide inject); a launch-time top-edge hit
        // must not page the window out from under the reading row.
        if CommandLine.arguments.contains("--qa-neverjump") { return }
        guard seenBottom, pagedFrom != e else { return }
        pagedFrom = e
        if QAScroll.gap { LaunchTiming.mark("qa_edge", once: false, ["e": e, "window": window, "off": Double(feed.offY), "anchor": feed.anchor?.id ?? "-"]) }
        let items = feed.items; let end = renderEnd(items); let start = max(0, end - window)
        // neverjump: keep the `keep` row as the hold target before rows are added or dropped, so the same-frame
        // compensation can run (do not clear the anchor and wait 0.35 s — a live reply could move the view in that gap).
        if e == 1, start > 0 {
            let keep = items[start].id
            let vis = feed.rowFrames[keep].map { $0.min - feed.offY } ?? 0
            feed.anchor = (keep, vis, feed.rowFrames[keep]?.min ?? 0)
            if window < Self.maxRows {                                                  // grow: older rows in at the top
                window = min(window + 30, Self.maxRows)
                DispatchQueue.main.async { jumpTo(proxy, keep, anchor: .top) }   // stay on the row he was reading
            }
            else if !following, end - 30 > 0 {                                          // slide: older rows in, newest rows out
                let newEnd = end - 30
                endId = items[newEnd - 1].id; endFallback = newEnd
                DispatchQueue.main.async { jumpTo(proxy, keep, anchor: .top) }
            }
        } else if e == 2, endId != nil {                                                // page newer rows back in
            let keep = items[end - 1].id, newEnd = min(items.count, end + 20)
            let vis = feed.rowFrames[keep].map { $0.min - feed.offY } ?? 0
            feed.anchor = (keep, vis, feed.rowFrames[keep]?.min ?? 0)
            if newEnd >= items.count { endId = nil } else { endId = items[newEnd - 1].id; endFallback = newEnd }
            DispatchQueue.main.async { jumpTo(proxy, keep, anchor: .bottom) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { feed.capture() }       // the page has landed: hold the row now on top
    }

    /// One way to go to the newest message: the scroll view's bottom edge (iOS 18 / macOS 15, no row ids or height estimates), or
    /// the bottom sentinel through the proxy on older systems.
    @MainActor private func pin(_ proxy: ScrollViewProxy, animated: Bool) {
        if endId != nil { endId = nil }                       // back to the newest rows
        #if os(iOS)
        pinReq = PinRequest(n: pinReq.n &+ 1, animated: animated)
        #else
        if Self.modernScroll { pinReq = PinRequest(n: pinReq.n &+ 1, animated: animated) }
        else if animated { withAnimation(.easeOut(duration: 0.15)) { jumpTo(proxy, "bottom", anchor: .bottom) } }
        else { jumpTo(proxy, "bottom", anchor: .bottom) }
        #endif
    }

    /// Pin the chat viewport to the newest row. Multi-pass + no/light animation avoids the
    /// LazyVStack blank (near-black) frame after the voice composer collapses.
    @MainActor private func pinBottom(_ proxy: ScrollViewProxy, lastId: String?, force: Bool = false, animated: Bool = false) {
        #if os(iOS)
        if force || (following && atBottom && !feed.fingerDown && !replyTopLocked) {
            pin(proxy, animated: animated)
        }
        #else
        // replytop: once a live reply no longer fits, don't chase the bottom (an in-flight
        // animated pin was stopping mid-reply). Short replies still pin to the bottom.
        if !force, replyTopLocked { return }
        if !force, feed.replyTopLockY(contentH: feed.contentH, insetBottom: feed.insetBottom, containerH: feed.containerH) != nil { return }
        if force { atBottom = true; pinUntil = Date().addingTimeInterval(0.8) }
        let go = {
            if !force, replyTopLocked { return }
            if !force, feed.replyTopLockY(contentH: feed.contentH, insetBottom: feed.insetBottom, containerH: feed.containerH) != nil { return }
            if !Self.modernScroll, let lastId { jumpTo(proxy, lastId, anchor: .bottom) }
            pin(proxy, animated: false)
        }
        // A follow-lock live reply: no animated pin (it would travel through the long body).
        if animated && feed.followLockId == nil { pin(proxy, animated: true) } else { go() }
        Task { @MainActor in
            for ms in [50, 180, 400] as [UInt64] {
                try? await Task.sleep(for: .milliseconds(ms))
                if feed.fingerDown { return }   // his drag always wins over a delayed pin
                if !force, let u = unreadAt, Date().timeIntervalSince(u) < 3 { return }     // an unread open just placed the view
                if !force, replyTopLocked { return }
                if !force, feed.replyTopLockY(contentH: feed.contentH, insetBottom: feed.insetBottom, containerH: feed.containerH) != nil { return }
                go()
                atBottom = true
            }
            pinUntil = Date().addingTimeInterval(0.2)
        }
        #endif
    }
}

struct ItemView: View {
    @ObservedObject var store = Store.shared
    let item: Item
    let grouped: Bool
    var showOriginal = false
    var reply: (Agent) -> Void = { _ in }
    var openActivity: (ActivityTarget) -> Void = { _ in }
    var continues = false
    var endsRun = true
    @ObservedObject var filters = Filters.shared
    @AppStorage("agentWidth") private var agentWidth = "full"
    @AppStorage("chatDisplay") private var chatDisplay = "cli"
    @AppStorage("messageTextSize") private var messageTextSize = "M"
    @AppStorage("showThinking") private var showThinking = false
    private var cli: Bool { chatDisplay != "bubbles" }
    var body: some View {
        switch item {
        case .live(_, let a) where !showThinking:
            // Show thinking OFF: a live turn is one dim line, nothing else (gone when the turn ends).
            HStack(spacing: 6) {
                Text(grouped ? "\(a.name) working\u{2026}" : "working\u{2026}")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(cli ? ChatDisplay.dim : .secondary)
                ProgressView().controlSize(.mini)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .accessibilityIdentifier("workingLine")
        case .msg(let m, let a):
            let mine = m.kind == .user
            let base = m.thumb ? "👍" : stripProject(m.text)
            let shown = showOriginal ? m.text : filters.apply(base, project: m.project)
            let wide = !mine && (agentWidth == "full" || (agentWidth == "long" && (m.text.count > 280 || m.text.filter { $0 == "\n" }.count >= 4 || m.text.contains("```"))))
            if !showOriginal, let n = MailNotice.parse(shown, agent: a) {
                // A mail notice/path-only message: the handoff card already shows it (tracked), else show one card.
                if n.files.contains(where: { store.mails[$0] != nil }) { EmptyView() }
                else { MailCard(mail: n.info(at: m.time)) }
            } else if !showOriginal, shown != base, let from = Filters.mailOnly(shown, original: m.text) {
                // Boilerplate-only delivery notice: keep the event visible as a compact row.
                CompactMailRow(msg: m, agent: a, from: from)
            } else {
            HStack {
                if mine && !cli { Spacer(minLength: 40) }
                VStack(alignment: mine ? .trailing : .leading, spacing: cli ? 2 : 3) {
                    if (grouped || !mine) && !(continues && !mine) {
                        if cli && !mine {
                            Text(a.name)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(a.color)
                        } else {
                            NameTag(name: mine ? (grouped ? "\(m.sender ?? meName) → \(a.name)" : (m.sender ?? meName)) : a.name, color: mine ? youColor : a.color)
                        }
                    }
                    if mine && m.hasImage { BubbleImage(msg: m) }
                    if !(mine && m.isImageOnly) {
                    Group {
                        if mine { RichText(text: shown, cli: false) } else { Blocks(text: shown, color: a.color, compact: cli, agent: a, cli: cli) }
                    }
                        .font(cli && !mine ? .system(size: 13, design: .monospaced) : bodyFont)
                        .frame(maxWidth: (cli && !mine) || wide ? .infinity : nil, alignment: .leading)
                        .padding(cli && !mine ? 0 : 10)
                        .background(
                            mine ? youColor : (cli ? Color.clear : a.color.opacity(0.14)),
                            in: RoundedRectangle(cornerRadius: cli && !mine ? 0 : 14)
                        )
                        .foregroundStyle(mine ? .white : (cli ? ChatDisplay.fg : .primary))
                        .overlay(alignment: .topTrailing) {
                            if !mine, let r = store.reactions[m.id] { ReactionBadge(r: r, failed: store.tapbackFailed.contains(m.id)) { store.react(m, a, r) } }
                        }
                        .overlay(alignment: .bottomLeading) { if mine { TooEarlyMark(msg: m) } }
                        .contextMenu {
                            if !mine {
                                // Tapback bar: 👍 sends "go" to the agent that wrote this; the same reaction again removes it.
                                ControlGroup {
                                    ForEach(["👍", "❤️", "‼️", "❓"], id: \.self) { r in
                                        Button { store.react(m, a, r) } label: { Text(store.reactions[m.id] == r ? "\(r)✓" : r) }
                                    }
                                }
                                .controlGroupStyle(.compactMenu)
                            }
                            if mine && m.fromApp && store.canCancel(m, a) {
                                Button(role: .destructive) { store.cancelQueued(m, a) } label: { Label("Cancel", systemImage: "xmark.circle") }
                            }
                            Button { copyToClipboard(stripProject(m.text)) } label: { Label("Copy", systemImage: "doc.on.doc") }
                            ShareLink(item: m.text) { Label("Share", systemImage: "square.and.arrow.up") }
                            if mine { TooEarlyMenuItems(msg: m, agents: [a.rawValue]) }
                            if !mine { Button { reply(a) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") } }
                        }
                    }
                    if mine && m.fromApp { DeliveryLine(msg: m, agent: a) }
                    else if mine || endsRun { Text(m.time, style: .time).font(.caption2).foregroundStyle(cli ? ChatDisplay.dim : CT.quiet) }
                }
                .frame(maxWidth: (cli && !mine) || wide ? .infinity : 680, alignment: mine ? .trailing : .leading)
                if !mine && !cli { Spacer(minLength: wide ? 8 : 40) }
            }
            }
        case .thought(let lines, let s, let a) where a == .codex:
            CodexWorkedRow(lines: lines, agent: a, seconds: s, live: false, grouped: grouped, open: openActivity)
        case .live(let lines, let a) where a == .codex:
            CodexWorkedRow(lines: lines, agent: a, seconds: max(1, Int(Date().timeIntervalSince(lines.first?.time ?? Date()))), live: true, grouped: grouped, open: openActivity)
        case .thought(let lines, let s, let a):
            if cli {
                CliTurnBlock(lines: lines, agent: a, seconds: s, live: false, grouped: grouped, open: openActivity)
            } else {
                ActivityRow(lines: lines, agent: a, live: false, title: grouped ? "\(a.name) worked for \(s)s" : "Worked for \(s)s", open: openActivity)
            }
        case .live(let lines, let a):
            if cli {
                let secs = max(1, Int(Date().timeIntervalSince(lines.first?.time ?? Date())))
                CliTurnBlock(lines: lines, agent: a, seconds: secs, live: true, grouped: grouped, open: openActivity)
            } else {
                ActivityRow(lines: lines, agent: a, live: true, title: grouped ? "\(a.name) is working…" : "Working…", open: openActivity)
            }
        case .mail(let m):
            MailCard(mail: m)
        case .compact(let c):
            CompactRow(info: c)
        case .enforcer(let x):
            EnforcerCard(s: x)
        case .multi(let m, let list):
            let shown = showOriginal ? m.text : stripProject(m.text)
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 3) {
                    NameTag(name: "\(m.sender ?? meName) → " + list.map(\.name).joined(separator: ", "), color: youColor)
                    RichText(text: shown)
                        .font(bodyFont).padding(10)
                        .background(youColor, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                        .overlay(alignment: .bottomLeading) { TooEarlyMark(msg: m) }
                        .contextMenu {
                            let cancellable = list.compactMap { a -> (Msg, Agent)? in
                                let mm = (store.msgs(a, m.project).last { $0.kind == .user && $0.fromApp && $0.text == m.text && abs($0.time.timeIntervalSince(m.time)) < 10 }) ?? m
                                return store.canCancel(mm, a) ? (mm, a) : nil
                            }
                            if !cancellable.isEmpty {
                                Button(role: .destructive) {
                                    for (mm, a) in cancellable { store.cancelQueued(mm, a) }
                                } label: { Label(cancellable.count == 1 ? "Cancel" : "Cancel queued", systemImage: "xmark.circle") }
                            }
                            Button { copyToClipboard(shown) } label: { Label("Copy", systemImage: "doc.on.doc") }
                            ShareLink(item: shown) { Label("Share", systemImage: "square.and.arrow.up") }
                            TooEarlyMenuItems(msg: m, agents: list.map(\.rawValue))
                        }
                    ForEach(list) { a in
                        let mm = (store.msgs(a, m.project).last { $0.kind == .user && $0.fromApp && $0.text == m.text && abs($0.time.timeIntervalSince(m.time)) < 10 }) ?? m
                        HStack(spacing: 4) { Dot(color: a.color, size: 6); DeliveryLine(msg: mm, agent: a) }
                    }
                }
                .frame(maxWidth: 680, alignment: .trailing)
            }
        }
    }
    func summary(_ t: String) -> String {
        t.split(separator: "\n").first(where: { !$0.hasPrefix("```") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }).map(String.init) ?? ""
    }
}

/// System row for context compaction: spinner while running, then "X compacted context".
struct CompactRow: View {
    let info: CompactInfo
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let _ = night.isActive
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            if info.end == nil && (info.start.map { Date().timeIntervalSince($0) < 1800 } ?? false) {
                ProgressView().controlSize(.small)
                Text("\(info.agent.name) is compacting" + (info.pct.map { " · context \(Int($0.rounded()))%" } ?? ""))
            } else {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(info.agent.chatColor)
                Text("\(info.agent.name) compacted context" + detail)
            }
            Text((info.end ?? info.time), style: .time).foregroundStyle(CT.quiet)
            Spacer(minLength: 0)
        }
        .font(.caption).foregroundStyle(CT.quiet)
        .padding(.vertical, 2)
    }
    var detail: String {
        var parts: [String] = []
        if let p = info.pct { parts.append("was \(Int(p.rounded()))%") }
        if let b = info.before, let a = info.after { parts.append("\(k(b)) → \(k(a)) tokens") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }
    func k(_ v: Double) -> String { v >= 1000 ? "\(Int((v / 1000).rounded()))k" : "\(Int(v))" }
}

/// "X received mail" row; tap opens the full mail in the same detail view as the expanded mail card.
struct CompactMailRow: View {
    let msg: Msg
    let agent: Agent
    let from: String
    @ObservedObject var store = Store.shared
    @ObservedObject private var night = NightMode.shared
    @State private var open = false
    var body: some View {
        let _ = night.isActive
        Button { open = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "envelope").font(.caption)
                Dot(color: agent.chatColor, size: 7)
                Text("\(agent.name) received mail" + (from.isEmpty ? "" : " from \(from)")).font(.caption)
                Text(msg.time, style: .time).font(.caption2)
                Image(systemName: "chevron.right").font(.caption2)
            }
            .foregroundStyle(CT.quiet)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $open) {
            NavigationStack {
                ScrollView { MailCard(mail: mail).padding() }
                    .fileRefHost()
                    .navigationTitle("Mail")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { open = false } } }
            }
            .modifier(NightChatChrome(on: night.isActive))
            #if os(macOS)
            .frame(minWidth: 560, minHeight: 480)
            #endif
        }
    }
    /// The tracked mail (full body, joined parts) if the file name is known; otherwise the delivery notice itself.
    private var mail: MailInfo {
        if let r = msg.text.range(of: #"\d{8}T\d{6}Z_[A-Za-z0-9_.-]+?\.md"#, options: .regularExpression),
           let m = store.mails[String(msg.text[r])] { return m }
        return MailInfo(file: "", from: from.isEmpty ? "?" : from.lowercased(), to: agent.rawValue, created: msg.time, picked: msg.time, via: "notice", body: msg.text)
    }
}

/// One card per inter-agent handoff: envelope + From → To, a status badge in the You-bubble language, subject +
/// preview; tap opens the full body. Never shows paths or file names.
struct MailCard: View {
    let mail: MailInfo
    @State private var open = false
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let _ = night.isActive
        let from = agentNamed(mail.from), to = agentNamed(mail.to)
        let fromTint = from?.chatColor ?? CT.quiet
        let toTint = to?.chatColor ?? CT.quiet
        Button { open = true } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "envelope.fill").font(.caption).foregroundStyle(fromTint)
                    AgentTag(name: from?.name ?? mail.from.capitalized, color: fromTint)
                    Text("→").font(.caption).foregroundStyle(CT.quiet)
                    AgentTag(name: to?.name ?? mail.to.capitalized, color: toTint)
                    Spacer()
                    MailStatus(mail: mail)
                }
                if let subj = MailText.subject(mail.body) { Text(subj).font(.subheadline.weight(.semibold)).foregroundStyle(CT.ink).lineLimit(1) }
                let prev = MailText.preview(mail.body)
                if !prev.isEmpty { Text(prev).font(.callout).foregroundStyle(CT.quiet).lineLimit(3).multilineTextAlignment(.leading) }
            }
            .padding(10)
            .frame(maxWidth: 680, alignment: .leading)
            .background(CT.softFill, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(fromTint.opacity(0.4)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button { copyToClipboard(MailText.clean(mail.body)) } label: { Label("Copy", systemImage: "doc.on.doc") } }
        .sheet(isPresented: $open) { MailDetail(mail: mail, close: { open = false }) }
    }
}

struct MailDetail: View {
    let mail: MailInfo
    var close: () -> Void
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        let _ = night.isActive
        let from = agentNamed(mail.from), to = agentNamed(mail.to)
        let fromTint = from?.chatColor ?? CT.quiet
        let toTint = to?.chatColor ?? CT.quiet
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 5) {
                        Image(systemName: "envelope.fill").foregroundStyle(fromTint)
                        AgentTag(name: from?.name ?? mail.from.capitalized, color: fromTint)
                        Text("→").foregroundStyle(CT.quiet)
                        AgentTag(name: to?.name ?? mail.to.capitalized, color: toTint)
                        Spacer()
                        MailStatus(mail: mail)
                    }
                    Text(mail.created.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(CT.quiet)
                    if let subj = MailText.subject(mail.body) { FileRefText(text: subj).font(.headline).foregroundStyle(CT.ink) }
                    Divider()
                    // Long mails: render in chunks inside a LazyVStack so opening a big .md never blocks the first frame.
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(MailText.chunks(MailText.clean(mail.body)).enumerated()), id: \.offset) { _, c in RichText(text: FileRefs.linkify(c)) }
                    }
                }
                .padding()
                .frame(maxWidth: 720, alignment: .leading)
            }
            .navigationTitle("Mail")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
            .background(night.isActive ? CT.bg : Color.clear)
            .fileRefHost()
        }
        .modifier(NightChatChrome(on: night.isActive))
        .background(BlackScreenProbe("mail"))                     // black-screen detector: watch mail/markdown opens
        #if os(macOS)
        .frame(minWidth: 600, minHeight: 520)
        #endif
    }
}

/// Same visual language as the You-bubble delivery line.
struct MailStatus: View {
    let mail: MailInfo
    var body: some View {
        TimelineView(.periodic(from: .now, by: 20)) { ctx in
            let age = ctx.date.timeIntervalSince(mail.created)
            HStack(spacing: 4) {
                if let p = mail.picked, mail.via != "notice" {
                    Image(systemName: "checkmark"); Text("delivered \(p.formatted(date: .omitted, time: .shortened))")
                } else if mail.via == "notice" {
                    Text(mail.created, style: .time)
                } else if age > 15 * 60 {
                    Image(systemName: "exclamationmark.triangle.fill"); Text("not picked up · \(MailText.ago(age))")
                } else {
                    Image(systemName: "clock"); Text("queued \(MailText.ago(age))")
                }
            }
            .font(.caption2)
            .foregroundStyle(mail.picked == nil && mail.via != "notice" && age > 15 * 60 ? CT.caution : CT.quiet)
        }
    }
}

enum MailText {
    static let pathRE = #"`?agent_mail[/\\][^\s`]*`?|`?\d{8}T\d{6}Z_[\w.-]+\.md`?"#
    /// Body without the routing header line (To/From/Request/Reply-to) and without any mail paths or file names.
    static func clean(_ body: String) -> String {
        var lines = body.components(separatedBy: "\n")
        while let f = lines.first, f.trimmingCharacters(in: .whitespaces).isEmpty || f.range(of: #"^\s*(To|From):\s"#, options: .regularExpression) != nil { lines.removeFirst() }
        return lines.joined(separator: "\n").replacingOccurrences(of: pathRE, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func subject(_ body: String) -> String? {
        if let r = body.range(of: #"Request:\s*(\S+)"#, options: .regularExpression) {
            let v = body[r].replacingOccurrences(of: #"Request:\s*"#, with: "", options: .regularExpression).replacingOccurrences(of: "_", with: " ")
            if !v.isEmpty { return v.prefix(1).uppercased() + v.dropFirst() }
        }
        guard let first = clean(body).components(separatedBy: "\n").first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let t = first.trimmingCharacters(in: CharacterSet(charactersIn: "#*> ").union(.whitespaces))
        return t.isEmpty ? nil : String(t.prefix(80))
    }
    static func preview(_ body: String) -> String {
        let c = clean(body)
        let hasRequest = body.range(of: #"Request:\s*\S+"#, options: .regularExpression) != nil
        let lines = c.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return (hasRequest ? lines : Array(lines.dropFirst())).prefix(3).joined(separator: " ")
    }
    /// Splits markdown at blank lines outside ``` fences into ~60-line / ~6 KB pieces (whole paragraphs, lists and
    /// code blocks stay together) so MarkdownUI lays out one piece at a time.
    static func chunks(_ md: String) -> [String] {
        var out: [String] = [], cur: [Substring] = [], size = 0, fence = false
        for line in md.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fence.toggle() }
            if !fence, line.trimmingCharacters(in: .whitespaces).isEmpty, cur.count >= 60 || size >= 6000 {
                out.append(cur.joined(separator: "\n")); cur = []; size = 0; continue
            }
            cur.append(line); size += line.utf8.count + 1
        }
        if !cur.isEmpty { out.append(cur.joined(separator: "\n")) }
        return out.isEmpty ? [md] : out
    }
    static func ago(_ s: TimeInterval) -> String {
        let s = max(0, Int(s)); return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m" : "\(s / 3600)h \((s % 3600) / 60)m"
    }
}

/// An agent message that is only a mail notice (paths, "New agent mail in …", "MAIL x.md ::"), after filters.
struct MailNotice {
    let files: [String]
    let from: String
    let to: String
    func info(at t: Date) -> MailInfo {
        MailInfo(file: files.first ?? "", from: from, to: to, created: t, picked: t, via: "notice", body: "")
    }
    static func parse(_ text: String, agent: Agent) -> MailNotice? {
        guard text.contains("agent_mail") || text.range(of: #"\d{8}T\d{6}Z_\w+"#, options: .regularExpression) != nil else { return nil }
        var rest = text.replacingOccurrences(of: MailText.pathRE, with: "", options: .regularExpression)
        for p in [#"(?i)(new|unread) agent mail in:?"#, #"(?i)read each file\.?"#, #"(?i)\bAGENT_MAIL:?"#, #"(?i)\bMAIL\b"#, "::", #"(?i)\binbox:?"#] {
            rest = rest.replacingOccurrences(of: p, with: "", options: .regularExpression)
        }
        guard rest.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)).isEmpty else { return nil }
        let files = matches(#"\d{8}T\d{6}Z_[\w.-]+\.md"#, text).map { String($0.split(separator: "/").last ?? Substring($0)) }
        // agent_mail/<to>/inbox in the text: if it's another agent's inbox, this agent sent it; else this agent received it.
        let box = matches(#"agent_mail[/\\](\w+)[/\\]inbox"#, text).first.map { $0.components(separatedBy: CharacterSet(charactersIn: "/\\"))[1] }
        let sender = files.first.flatMap { f -> String? in let p = f.split(separator: "_"); return p.count >= 2 ? String(p[1]) : nil }
        if let box, box != agent.rawValue { return MailNotice(files: files, from: agent.rawValue, to: box) }
        return MailNotice(files: files, from: sender ?? "?", to: agent.rawValue)
    }
    static func matches(_ re: String, _ s: String) -> [String] {
        guard let r = try? NSRegularExpression(pattern: re) else { return [] }
        return r.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range, in: s).map { String(s[$0]) } }
    }
}

/// The old (CLI / Bubbles) text field chrome; the Claude card draws its own.
/// iOS 26 liquid-glass on toolbar items is a cool gray. Hide it in night mode only; day keeps the system glass.
struct NightGlassItem<Content: View>: ToolbarContent {
    var placement: ToolbarItemPlacement = .automatic
    var hide: Bool
    @ViewBuilder var content: Content
    var body: some ToolbarContent {
        if #available(iOS 26.0, macOS 26.0, *) {
            ToolbarItem(placement: placement) { content }
                .sharedBackgroundVisibility(hide ? .hidden : .automatic)
        } else {
            ToolbarItem(placement: placement) { content }
        }
    }
}

/// Night-only chrome for the Claude group chat: accent tint, solid black nav bar. Day/dark modifiers are left untouched.
struct NightChatChrome: ViewModifier {
    var on: Bool
    func body(content: Content) -> some View {
        if on {
            content
                .tint(CT.accent)
                #if os(iOS)
                .toolbarBackground(CT.bg, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                #endif
        } else {
            content
        }
    }
}

struct ComposerFieldChrome: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on {
            content
                .background(RoundedRectangle(cornerRadius: 20).fill(Color.gray.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.gray.opacity(0.3), lineWidth: 0.5))
        } else { content }
    }
}

struct Composer: View {
    @ObservedObject private var night = NightMode.shared
    let chat: Chat
    let target: Agent
    var agents: [Agent] = Agent.allCases
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    var sendAll = false                         // group target "All agents"
    var needsChoice = false                     // first message in a new multi-agent project: ask before sending
    var choose: (String) -> Void = { _ in }     // "all" | agent rawValue -> the project's group target
    var claude = false                          // Claude-style group chat: floating card composer
    var busy = false                            // target agent mid-turn: placeholder says the message queues only when Send immediately is off
    var pick: (Agent) -> Void
    /// Leading "@agent" (name or raw value, case-insensitive) in a typed group message.
    static func atMention(_ t: String, agents: [Agent]) -> (Agent, String)? {
        let s = t.trimmingCharacters(in: .whitespaces); guard s.hasPrefix("@") else { return nil }
        let word = s.dropFirst().prefix { $0.isLetter || $0.isNumber }.lowercased()
        guard let a = agents.first(where: { $0.rawValue.lowercased() == word || $0.name.lowercased() == word }) else { return nil }
        let rest = s.dropFirst(1 + word.count).trimmingCharacters(in: CharacterSet(charactersIn: " ,:").union(.whitespaces))
        return (a, rest)
    }
    @State private var photos: [PhotosPickerItem] = []
    @State private var importingPhotos = false
    @State private var chooser = false
    @State private var chooserForVoice = false
    @ObservedObject var voice = Voice.shared
    @AppStorage("immediateSend") private var immediateSend = true   // Settings → Sending; default on
    @State private var sending = false
    @State private var toast: String?
    @State private var pulse = false
    @State private var suggestions: [String] = []
    @State private var lastFix: (from: String, to: String)?
    @State private var applyingFix = false
    @ObservedObject private var pending = PendingAttach.shared   // photosend: shared with voice auto-send
    private var attachments: [PendingAttach.Attachment] { pending.attachments(for: chat) }
    @ObservedObject var slash = SlashCommands.shared
    /// "/na" (or "$na" to Codex) with no space yet: the "/" command picker replaces the suggestion strip.
    private var showSlashPicker: Bool {
        attachments.isEmpty && !sendAll && !needsChoice && SlashCommands.isSlashDraft(draft, agent: target)
            && !draft.contains(where: { $0.isWhitespace }) && (draft.count == 1 || SlashCommands.head(draft) != nil)
    }
    private func insertSlash(_ c: SlashCmd) {
        applyingFix = true
        draft = c.token + " "
        suggestions = []; lastFix = nil
    }
    #if os(macOS)
    @State private var burst = DictationBurst()
    @State private var settleTask: Task<Void, Never>?
    #endif
    /// Red only while a take on this chat is still capturing audio (not while merely transcribing, and not for wake-word standby).
    private var recordingHere: Bool { voice.recording && voice.context == chat }
    /// A hold draft that belongs to this chat (its agent's chat, or the group it was started from).
    private var holdHere: Voice.HoldDraft? {
        voice.holds.values.sorted { $0.since < $1.since }.first { h in
            h.context == chat || (h.context?.project ?? defaultProjectId) == chat.project && (chat.isGroup || chat == .agent(h.agent, chat.project))
        }
    }
    private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty }
    private func attach(_ jpeg: Data) { pending.append([jpeg], for: chat) }

    private func voiceDraft() -> Voice.ComposerDraft? {
        let original = draft
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Voice.ComposerDraft(text: original) {
            if draft == original { draft = "" }
        }
    }

    private func beginVoice(to agent: Agent, all: [Agent]? = nil) {
        guard !importingPhotos, !voice.finalizing else { return }
        voice.toggle(agent, from: chat, all: all, draft: voiceDraft())
    }

    private func importPhotos(_ selection: [PhotosPickerItem]) {
        guard !selection.isEmpty else { return }
        importingPhotos = true
        photos = []
        Task { @MainActor in
            var loaded: [Data] = []
            for item in selection {
                if let data = try? await item.loadTransferable(type: Data.self), let jpeg = ImagePrep.jpeg(data) {
                    loaded.append(jpeg)
                }
            }
            pending.append(loaded, for: chat)
            importingPhotos = false
            let failed = selection.count - loaded.count
            if failed > 0 { show(failed == 1 ? "Couldn’t load one photo" : "Couldn’t load \(failed) photos") }
        }
    }
    var body: some View {
        let _ = night.isActive
        VStack(spacing: 6) {
            if recordingHere, let p = voice.captureProblem {
                // Take health: the mic stopped delivering audio mid-take. Tap restarts capture and keeps what was said.
                Button { voice.restartCapture() } label: {
                    Label(p, systemImage: "mic.slash.fill").font(.callout.weight(.semibold)).foregroundStyle(claude && night.isActive ? CT.rgb(0xFFCC00) : Color.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(claude ? CT.micRecord : Color.red, in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain)
            }
            if let h = holdHere { HoldBanner(hold: h, live: recordingHere, claude: claude) }
            if !attachments.isEmpty, !recordingHere {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { photo in
                            PendingImageThumb(data: photo.data) { pending.remove(photo.id, from: chat) }
                        }
                    }
                }
                .padding(.leading, 4)
            }
            if !recordingHere, showSlashPicker {
                SlashPicker(agent: target, project: chat.project, draft: draft, claude: claude) { insertSlash($0) }
            } else if !recordingHere && (!suggestions.isEmpty || lastFix != nil) { suggestionStrip }
            if !recordingHere, let kb = slash.keyBar, kb.agent == target, chat.project == defaultProjectId { SlashKeyBar(agent: target, claude: claude) }
        if claude { claudeCard } else {
        HStack(alignment: .bottom, spacing: 8) {
            if chat.isGroup {
                photoPicker
                agentMenu
                .padding(.bottom, 5)
            }
            inputField
            .frame(maxWidth: .infinity)
            if recordingHere {
                Button { voice.cancel() } label: {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.gray, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel voice message")
                .help("Cancel voice message")
                Button { voice.sendTake() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 38)).foregroundStyle(target.color)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send voice message")
                .help("Send")
            } else if hasText {
                Button { send() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 38)).foregroundStyle(target.color)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).disabled(sending || importingPhotos)
                .keyboardShortcut(.return, modifiers: .command)
                if chat.isGroup { micButton }
            } else {
                micButton
            }
        }
        }
        }
        .frame(maxWidth: claude ? CT.maxWidth : 720)
        .padding(.horizontal, claude ? 16 : nil).padding(.top, claude ? 6 : 8).padding(.bottom, claude ? 0 : 8)
        .frame(maxWidth: .infinity)
        .background(claude ? AnyShapeStyle(CT.bg) : AnyShapeStyle(.bar))
        .tint(claude && night.isActive ? CT.accent : Color.accentColor)
        .overlay(alignment: .top) {
            if let toast {
                Text(toast).font(.caption).foregroundStyle(claude && night.isActive ? CT.fg : Color.primary).padding(.horizontal, 12).padding(.vertical, 6)
                    .background(claude && night.isActive ? AnyShapeStyle(CT.composerFill) : AnyShapeStyle(.thinMaterial), in: Capsule())
                    .offset(y: -34)
                    .transition(.opacity)
            }
        }
        // Swipe up on the composer area = start talking (same auto-stop as a tap). Tap-to-talk stays.
        .simultaneousGesture(
            DragGesture(minimumDistance: 24).onEnded { g in
                guard !voice.recording, g.translation.height < -40, abs(g.translation.width) < abs(g.translation.height) else { return }
                haptic()
                if needsChoice { chooserForVoice = true; chooser = true; return }      // pick an agent first
                beginVoice(to: target, all: voiceAll)
            }
        )
        .onChange(of: draft) { old, new in
            typed(old, new)
            #if os(macOS)
            dictationChanged(old, new)
            #endif
        }
        #if os(macOS)
        .onAppear { OptionTap.shared.install(); MacImagePaste.shared.install { attach($0) } }
        .onDisappear { MacImagePaste.shared.remove() }
        #endif
        .onDrop(of: [.image, .fileURL], isTargeted: nil) { ImagePrep.load($0) { attach($0) } }
        .onChange(of: target) { refresh() }
        .task {     // QA hook (simulator only): --qa-send <text> sends once through the real composer path (to --qa-ntfy's fake server)
            let args = CommandLine.arguments
            guard chat.isGroup, let i = args.firstIndex(of: "--qa-send"), args.indices.contains(i + 1) else { return }
            try? await Task.sleep(for: .seconds(9)); draft = args[i + 1]; send()
            NSLog("[QA] sent via composer to %@", target.rawValue)
        }
        .task {     // QA (simulator, local fake ntfy ONLY): --qa-allagents-e2e runs typed + dictated, short + long (>4 KB), All agents + single sends
            let args = CommandLine.arguments
            guard chat.isGroup, args.contains("--qa-allagents-e2e"), let q = Store.qaNtfy, q.contains("127.0.0.1") || q.contains("localhost") else { return }
            try? await Task.sleep(for: .seconds(9))
            NSLog("[QA-AA] start sendAll=%@ target=%@ agents=%@", sendAll ? "y" : "n", target.rawValue, agents.map(\.rawValue).joined(separator: ","))
            func long(_ tag: String, _ words: [String]) -> String {
                var s = "QA-AA \(tag) begin."
                var i = 0
                let r = Int(Date().timeIntervalSince1970) % 977          // run-unique words, so a rerun within 180 s is not a duplicate
                while s.utf8.count < 5200 { s += " " + words[i % words.count] + "\(i * 1000 + r)"; i += 1 }
                return s + " QA-AA \(tag) end."
            }
            func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
            let run = " run " + UUID().uuidString      // unique per run (the 180 s near-duplicate guard would hold a rerun)
            draft = "QA-AA typed-short: please check the kernels on every card" + run; send(); await wait(3)
            draft = "QA-AA typed-multiline: line one" + run + "\nline two\n\nparagraph three"; send(); await wait(3)
            draft = long("typed-long" + run, ["alpha", "bravo", "charlie", "delta"]); send(); await wait(4)
            voice.arm(target, from: chat, all: voiceAll)
            await voice.deliverLikeDictation("QA-AA dictated-short: did you read the document about idle GPUs" + run, to: target, all: voice.fanout); await wait(3)
            voice.arm(target, from: chat, all: voiceAll)
            await voice.deliverLikeDictation(long("dictated-long" + run, ["kilo", "lima", "mike", "november", "oscar"]), to: target, all: voice.fanout); await wait(4)
            draft = "QA-AA typed-single: only codex should get this one" + run; send(choice: Agent.codex.rawValue); await wait(3)
            voice.arm(.codex, from: .agent(.codex, chat.project), all: nil)
            await voice.deliverLikeDictation("QA-AA dictated-single: only codex hears this take" + run, to: .codex, all: voice.fanout); await wait(3)
            draft = "Hey Claude QA-AA hey-prefix: only claude by name" + run; send(); await wait(3)
            NSLog("[QA-AA] done")
        }
        #if targetEnvironment(simulator)
        .task {
            guard chat.isGroup, CommandLine.arguments.contains("--qa-composer-draft"),
                  Store.qaNtfy?.hasPrefix("http://127.0.0.1:") == true else { return }
            try? await Task.sleep(for: .seconds(3))
            draft = "Pasted line one.\nPasted line two."
            voice.qaShowRecording(agent: .claude, from: chat, all: nil, text: "Discard this.",
                                  draft: voiceDraft())
            voice.cancel()
            LaunchTiming.mark("qa_composer_cancel", ["preserved": draft == "Pasted line one.\nPasted line two."])
            pending.append(["First", "Second", "Third"].compactMap(ImagePrep.qaSwatch), for: chat)
            let count = attachments.count
            voice.arm(.claude, from: chat, all: nil, draft: voiceDraft())
            await voice.deliverLikeDictation("My dictated addition.", to: .claude)
            LaunchTiming.mark("qa_composer_delivered", ["cleared": draft.isEmpty && attachments.isEmpty, "photos": count])
        }
        #endif
        .task {     // QA (simulator): --qa-photosend <text> attaches a fixture photo, then runs the voice auto-send path.
            let args = CommandLine.arguments
            guard chat.isGroup, let i = args.firstIndex(of: "--qa-photosend"), args.indices.contains(i + 1) else { return }
            try? await Task.sleep(for: .seconds(4))
            if let j = ImagePrep.qaSwatch() { attach(j) }
            try? await Task.sleep(for: .milliseconds(800))
            voice.context = chat
            await voice.deliverLikeDictation(args[i + 1], to: target)
            NSLog("[QA] photosend via voice auto-send to %@, pending now=%@", target.rawValue, attachments.isEmpty ? "nil" : "still set")
        }
        .task {     // QA (simulator): --qa-photosend-before <text> reproduces the old bug (text-only send, photo stays).
            let args = CommandLine.arguments
            guard chat.isGroup, let i = args.firstIndex(of: "--qa-photosend-before"), args.indices.contains(i + 1) else { return }
            try? await Task.sleep(for: .seconds(4))
            if let j = ImagePrep.qaSwatch() { attach(j) }
            try? await Task.sleep(for: .milliseconds(800))
            let text = args[i + 1]
            _ = await Store.shared.send(text, to: target, project: chat.project)   // old voice path: no image
            NSLog("[QA] photosend-before (legacy text-only) to %@", target.rawValue)
        }
        .task {     // QA (simulator): --qa-photo-only sends the pending fixture image with no caption, via the Send button path.
            let args = CommandLine.arguments
            guard chat.isGroup, args.contains("--qa-photo-only") else { return }
            try? await Task.sleep(for: .seconds(4))
            if let j = ImagePrep.qaSwatch() { attach(j) }
            try? await Task.sleep(for: .milliseconds(400))
            send()
            NSLog("[QA] photo-only via composer send to %@", target.rawValue)
        }
        .confirmationDialog("Send to", isPresented: $chooser, titleVisibility: .visible) {
            Button("All agents") { choose("all"); if chooserForVoice { beginVoice(to: target, all: agents) } else { send(choice: "all") } }
            ForEach(agents) { a in
                Button(a.name) {
                    choose(a.rawValue)
                    if chooserForVoice { beginVoice(to: a) } else { send(choice: a.rawValue) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text(chooserForVoice ? "First voice message in this project: which agent?" : "First message in this project: all agents, or one? Change it later from the target menu.") }
        .onChange(of: voice.status) {
            // Only failures surface (briefly); success just shows the You bubble in the feed.
            let s = voice.status
            if voice.context == chat, ["failed", "error", "denied", "No speech"].contains(where: { s.contains($0) }) { show(s) }
        }
    }

    /// allagents (2026-11-24): a mic take started here goes to every agent when the target is "All agents" (the 13:47
    /// bug: the take went only to `target`, the last agent that replied).
    private var voiceAll: [Agent]? { chat.isGroup && sendAll && agents.count > 1 ? agents : nil }

    /// Claude-style placeholder. When Send immediately is on, a mid-turn agent is interrupted, so this
    /// must not say the message will queue (Grok was still showing "Queue for after this turn…" with the setting on).
    static func placeholderText(claude: Bool, busy: Bool, immediate: Bool, target: Agent) -> String {
        if claude {
            return (busy && !immediate) ? "Queue for after this turn…" : "Type / for commands"
        }
        return "Message \(target.name)"
    }
    private var placeholder: String {
        Self.placeholderText(claude: claude, busy: busy, immediate: immediateSend, target: target)
    }
    private var agentMenu: some View {
                Menu {
                    if agents.count > 1 { Button { choose("all") } label: { Label("All agents", systemImage: sendAll ? "checkmark" : "person.3.fill") } }
                    ForEach(agents) { a in Button { if sendAll || needsChoice { choose(a.rawValue) }; pick(a) } label: { Label(a.name, systemImage: a == target && !sendAll && !needsChoice ? "checkmark" : "circle.fill") } }
                } label: {
                    HStack(spacing: 5) {
                        if sendAll { Image(systemName: "person.3.fill").font(.caption); Text("All agents").font(.subheadline.weight(.semibold)) }
                        else if needsChoice { Image(systemName: "questionmark.circle").font(.caption); Text("Pick").font(.subheadline.weight(.semibold)) }
                        else if claude {
                            // Claude iOS model pill ("Opus 5.5  Medium"): agent name + muted secondary, no color dot.
                            Text(target.name).font(CT.pill).foregroundStyle(CT.fg)
                            if agents.count > 1 { Text("\(agents.count) agents").font(CT.pill).foregroundStyle(CT.muted).padding(.leading, 2) }
                        }
                        else { Dot(color: target.color); Text(target.name).font(.subheadline.weight(.semibold)) }
                    }
                        .foregroundStyle(claude && night.isActive && (sendAll || needsChoice) ? CT.fg : Color.primary)
                        .padding(.horizontal, claude ? CT.pillPadH : 10).padding(.vertical, claude ? 0 : 7)
                        .frame(height: claude ? CT.roundButton : nil)
                        .background(claude ? AnyShapeStyle(CT.chipFill) : AnyShapeStyle((sendAll || needsChoice ? Color.gray : target.color).opacity(0.15)), in: Capsule())
                }
                .menuStyle(.button).buttonStyle(.plain).fixedSize()
    }
    @ViewBuilder private var inputField: some View {
            Group {
                if recordingHere {
                    HStack(spacing: 8) {
                        Circle().fill(voice.captureProblem == nil ? (claude ? CT.micRecord : Color.red) : (claude && night.isActive ? CT.warn : Color.orange)).frame(width: 9, height: 9)
                            .scaleEffect(pulse ? 1.35 : 0.8).opacity(pulse ? 1 : 0.55)
                            .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: pulse)
                            .onAppear { pulse = true }.onDisappear { pulse = false }
                        // Full text as it comes in (was lineLimit(2) + head truncation, and wake takes never updated it).
                        let held = [voice.composerDraftText, voice.agent.flatMap { voice.holds[$0]?.text } ?? ""]
                            .filter { !$0.isEmpty }.joined(separator: "\n\n")
                        VoicePreviewText(held: held, live: voice.transcript,
                                         placeholder: voice.finalizing ? "Transcribing…" : "Listening…", claude: claude,
                                         onTap: voice.isHoldTake ? nil : { voice.sendTake() })
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background((claude ? CT.micRecord : Color.red).opacity(0.10), in: RoundedRectangle(cornerRadius: 20))
                    // Recording (tap-to-talk, not a hold): only a tap on this live composer text bubble sends. Scrolling or tapping the chat transcript does not send or stop the take.
                    .contentShape(RoundedRectangle(cornerRadius: 20))
                    .accessibilityIdentifier("voiceSendOverlay")
                    .accessibilityLabel("Send voice message")
                    .onTapGesture { if !voice.isHoldTake { voice.sendTake() } }
                } else {
                    #if os(iOS)
                    // UITextView-based so the edit menu offers Paste for an image-only clipboard (TextField hid it).
                    ComposerTextView(text: $draft, placeholder: placeholder, focused: focused, claude: claude) { img in
                        if let j = ImagePrep.jpeg(img) { attach(j) }
                    }
                        .padding(.horizontal, claude ? 7 : 14).padding(.vertical, claude ? 4 : 9)
                        .modifier(ComposerFieldChrome(on: !claude))
                    #else
                    TextField("", text: $draft, prompt: claude && night.isActive ? Text(placeholder).foregroundStyle(CT.placeholder) : Text(placeholder), axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.plain)
                        .font(bodyFont)
                        .foregroundStyle(claude && night.isActive ? CT.fg : Color.primary)
                        .padding(.horizontal, claude ? 4 : 14).padding(.vertical, claude ? 4 : 9)
                        .modifier(ComposerFieldChrome(on: !claude))
                        .focused(focused)
                        .autocorrectionDisabled(SlashCommands.isSlashDraft(draft, agent: target))
                        .onKeyPress(.tab, phases: .down) { _ in
                            if showSlashPicker {
                                let p = String(draft.prefix(1)), q = String(draft.dropFirst())
                                if let c = slash.matches(q, agent: target, prefix: p).first(where: { slash.blockReason($0, agent: target, project: chat.project) == nil }) { insertSlash(c) }
                                return .handled
                            }
                            guard let f = suggestions.first else { return .ignored }
                            accept(f); return .handled
                        }
                        // Return sends; Shift+Return or Option+Return adds a new line.
                        .onKeyPress(.return, phases: .down) { press in
                            if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { draft += "\n"; return .handled }
                            if showSlashPicker, slash.lookup(draft, agent: target) == nil,          // "/mo" + Return: take the top match first
                               let c = slash.matches(String(draft.dropFirst()), agent: target, prefix: String(draft.prefix(1))).first(where: { slash.blockReason($0, agent: target, project: chat.project) == nil }) {
                                insertSlash(c); return .handled
                            }
                            if hasText && !sending { send() }
                            return .handled
                        }
                    #endif
                }
            }
    }
    /// Claude-style composer: one floating rounded card, text on top, + / agent pill / mic / send underneath.
    private var claudeCard: some View {
        VStack(alignment: .leading, spacing: CT.composerRowGap) {
            inputField.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                photoPicker
                if chat.isGroup { agentMenu }
                Spacer(minLength: 0)
                if recordingHere {
                    // Cancel (xmark) discards the take; send (up-arrow) stops and sends. The red stop square no longer sends.
                    Button { voice.cancel() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(CT.fg)
                            .frame(width: CT.roundButton, height: CT.roundButton)
                            .background(CT.chipFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel voice message")
                    .help("Cancel voice message")
                    Button { voice.sendTake() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: CT.roundButton))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(CT.sendIcon, CT.sendFill)
                            .frame(width: CT.roundButton, height: CT.roundButton)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Send voice message")
                    .help("Send")
                } else {
                // Claude iOS: small mic circle (not a big white mic), then stop square while a turn is running / send when idle+text.
                claudeMicButton
                if busy && !hasText {   // sendbusy: typed text always gets Send (PC queues/steers mid-turn); stop only on an empty composer
                    Button { voice.cancel() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(CT.fg)
                            .frame(width: CT.roundButton, height: CT.roundButton)
                            .background(CT.chipFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                } else {
                    // Claude iOS: the orange send circle is always there; dimmed until there is text.
                    Button { send() } label: {
                        Image(systemName: "arrow.up").font(.system(size: 16, weight: .medium))
                            .foregroundStyle(hasText ? CT.sendIcon : CT.sendIconDim)
                            .frame(width: CT.roundButton, height: CT.roundButton)
                            .background(hasText ? CT.sendFill : CT.sendFillDim, in: Circle())
                    }
                    .buttonStyle(.plain).disabled(sending || importingPhotos || !hasText)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send")
                }
                }
            }
        }
        .padding(.horizontal, CT.composerPadH).padding(.top, CT.composerPadTop).padding(.bottom, CT.composerPadBottom)
        .background(CT.composerFill, in: RoundedRectangle(cornerRadius: CT.composerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: CT.composerRadius, style: .continuous).stroke(CT.border, lineWidth: 0.5))
    }

    private var photoPicker: some View {
        PhotosPicker(selection: $photos, selectionBehavior: .ordered, matching: .images) {
            Group {
                if importingPhotos { ProgressView().controlSize(.small) }
                else { Image(systemName: "plus").font(.system(size: 18)).foregroundStyle(CT.fg) }
            }
            .frame(width: CT.roundButton, height: CT.roundButton)
            .background(CT.chipFill, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(importingPhotos || recordingHere)
        .accessibilityLabel("Add photos")
        .onChange(of: photos) { _, selection in importPhotos(selection) }
    }

    /// Claude-style small mic (chip circle). Shown only while idle; recording uses cancel + send instead.
    private var claudeMicButton: some View {
        Button {
            haptic()
            if needsChoice { chooserForVoice = true; chooser = true; return }
            beginVoice(to: target, all: voiceAll)
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(CT.fg)
                .frame(width: CT.roundButton, height: CT.roundButton)
                .background(CT.chipFill, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dictate")
    }

    /// Tap = start talking; auto-sends after a pause. While recording, cancel + send replace this button.
    private var micButton: some View {
        Button {
            haptic()
            if needsChoice { chooserForVoice = true; chooser = true; return }   // pick an agent first
            beginVoice(to: target, all: voiceAll)
        } label: {
            Image(systemName: "mic.fill")
                .font(claude ? .system(size: 16, weight: .medium) : .title3)
                .foregroundStyle(claude ? (hasText ? CT.fg : CT.sendIcon) : .white)
                .frame(width: claude ? CT.roundButton : 44, height: claude ? CT.roundButton : 44)
                .background(claude ? (hasText ? CT.chipFill : CT.sendFill) : target.color, in: Circle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            // Wake-word standby is not a take. Never use red here — red is only for an active take being captured.
            if voice.wakeListening && !voice.recording {
                Image(systemName: "ear.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(CT.fg)
                    .frame(width: 17, height: 17).background(CT.chipFill, in: Circle())
                    .overlay(Circle().stroke(CT.border, lineWidth: 0.5))
                    .offset(x: 4, y: -4)
            }
        }
        .help(voice.wakeListening ? "Tap to talk, or say “Hey Claude / Codex / Grok …”" : "Tap to talk")
    }

    // ---- typing suggestions (on-device; learns only from agent-authored text) ----
    private var suggestionStrip: some View {
        HStack(spacing: 6) {
            if let f = lastFix {
                Button { undoFix(f) } label: {
                    HStack(spacing: 3) { Image(systemName: "arrow.uturn.backward"); Text(f.from).strikethrough() }
                        .font(.callout).padding(.horizontal, 10).padding(.vertical, 5)
                        .foregroundStyle(claude && night.isActive ? CT.fg : Color.primary)
                        .background((claude && night.isActive ? CT.warn : Color.orange).opacity(0.15), in: Capsule())
                }.buttonStyle(.plain).help("Undo autocorrect")
            }
            ForEach(Array(suggestions.prefix(3).enumerated()), id: \.offset) { i, w in
                Button { accept(w) } label: {
                    Text(w).font(.callout).lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(claude && night.isActive ? CT.fg : Color.primary)
                        .background((claude && night.isActive ? CT.chipFill : Color.gray.opacity(i == 0 ? 0.20 : 0.12)), in: Capsule())
                }.buttonStyle(.plain)
            }
        }
    }
    private func refresh() {
        let sg = Suggester.shared
        let convo = agents.flatMap { a in (Store.shared.msgs[a] ?? []).filter { $0.kind != .user }.map { (agent: a, msg: $0) } }   // agent-authored only
        sg.update(conversation: convo)
        suggestions = sg.suggest(draft, agent: target)
    }
    private func typed(_ old: String, _ new: String) {
        if applyingFix { applyingFix = false; if SlashCommands.isSlashDraft(new, agent: target) { suggestions = [] } else { refresh() }; return }
        if SlashCommands.isSlashDraft(new, agent: target) { suggestions = []; lastFix = nil; return }   // "/" command: typed exactly as is
        if let f = lastFix, !new.hasSuffix(f.to + " ") { lastFix = nil }
        // Auto-fix on space, only for high-confidence domain typos.
        if new.count == old.count + 1, new.hasSuffix(" "), !old.hasSuffix(" ") {
            let word = Suggester.shared.currentWord(old)
            if let fix = Suggester.shared.autofix(word, agent: target) {
                applyingFix = true
                draft = String(old.dropLast(word.count)) + fix + " "
                lastFix = (word, fix)
                return
            }
        }
        refresh()
    }
    private func accept(_ w: String) {
        let word = Suggester.shared.currentWord(draft)
        let endsSpace = draft.last == " " || draft.last == "\n"
        applyingFix = true
        draft = (endsSpace ? draft : String(draft.dropLast(word.count))) + w + " "
        lastFix = nil
    }
    private func undoFix(_ f: (from: String, to: String)) {
        if draft.hasSuffix(f.to + " ") { applyingFix = true; draft = String(draft.dropLast(f.to.count + 1)) + f.from + " " }
        lastFix = nil
    }

    private func haptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    func show(_ s: String) {
        withAnimation { toast = s }
        Task { try? await Task.sleep(for: .seconds(3)); withAnimation { if toast == s { toast = nil } } }
    }

    #if os(macOS)
    /// Superwhisper (hold Right Option) types the transcript in as synthetic keystrokes and never presses Return:
    /// detect that burst after a lone Option tap and send it, like iPhone dictation. See Dictation.swift.
    private func dictationChanged(_ old: String, _ new: String) {
        guard !sending, burst.changed(old: old, new: new, optionRelease: OptionTap.shared.lastRelease) else { return }
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let fire = burst.isDictation(current: draft)
            burst.reset()
            guard fire else { return }
            OptionTap.shared.consume()
            NSLog("[Dictation] Superwhisper insertion (%d chars) -> auto-send", draft.count)
            send(routeHey: true)
        }
    }
    #endif

    /// The agent a "/" draft goes to as a raw command: one known command of the single target agent (in a group chat
    /// with "All agents" or no choice yet, nil: a command runs in one CLI, so it goes as a normal message / asks first).
    /// An unknown "/word" still goes raw on the main thread when it looks like a command and the list is loaded.
    private func slashTarget(_ text: String) -> Agent? {
        guard !sendAll, !needsChoice, Store.shared.project(chat.project).agentList.contains(target) else { return nil }
        if slash.lookup(text, agent: target) != nil { return target }
        return nil
    }

    /// routeHey: a "Hey Grok/Claude/Codex" prefix picks the agent (always in the group; also for dictation anywhere).
    func send(routeHey: Bool = false, choice: String? = nil) {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPhotos = !attachments.isEmpty
        guard !text.isEmpty || hasPhotos, !sending, !importingPhotos, !recordingHere, !(voice.finalizing && voice.context == chat) else { return }
        if routeHey && WakeWords.isGrokBot(text) { draft = ""; show("For Grok Bot: not sent"); return }   // dictation addressed to Grok Bot
        // A multi-line "/goal ..." (or any known "/" command with a multi-line body) for Claude/Grok: the PC only types a
        // command as one line, and refused the multi-line one ("not a single-line slash command", 2026-11-17 00:15). Send it
        // joined onto one line through the slash path, so Send now / immediate apply like any command. (Codex keeps its
        // PC-side /goal fold to a saved file.)
        if !hasPhotos, !routeHey, target != .codex, let one = SlashCommands.oneLine(text), slashTarget(one) != nil { text = one }
        if !hasPhotos, !routeHey, SlashCommands.head(text) != nil, let to = slashTarget(text) {
            // A known "/" command for this agent: raw (no autocorrect, no Hey prefix, no [Project:]), routed by the thread's tags.
            let cmd = slash.lookup(text, agent: to)
            if let c = cmd, let why = slash.blockReason(c, agent: to, project: chat.project) { show("\(c.token) \(why)"); return }
            sending = true
            draft = ""
            Task {
                if await Store.shared.sendSlash(text, to: to, project: chat.project) {
                    if chat.project == defaultProjectId, cmd?.ui == true || (cmd != nil && cmd?.args == nil && cmd?.headless == false) { slash.showKeys(to) }
                } else { show("Not sent: tap the bubble to retry") }
                sending = false
            }
            return
        }
        if !hasPhotos, !routeHey, target != .codex, text.first == "/", text.contains(where: { $0.isNewline }),
           SlashCommands.oneLine(text) == nil, slash.lookup(String(text.split(whereSeparator: { $0.isNewline }).first ?? ""), agent: target) != nil {
            show("Too long for a / command: \(text.count) of \(SlashCommands.maxCommandLength) characters"); return   // keep the draft
        }
        var recipients: [Agent] = [target]
        var toAll = false           // allagents: target is "All agents" -> each copy starts with allAgentsHeader
        if chat.isGroup, let (a, rest) = Self.atMention(text, agents: agents), !rest.isEmpty {   // "@codex fix it": his explicit pick
            recipients = [a]; text = rest; pick(a)
        } else
        if chat.isGroup || routeHey, let (a, rest) = Voice.heyPrefix(text), !rest.isEmpty { recipients = [a]; text = rest.prefix(1).uppercased() + rest.dropFirst() }
        else if let c = choice { recipients = c == "all" ? agents : [Agent(rawValue: c) ?? target]; toAll = c == "all" }
        else if needsChoice { chooserForVoice = false; chooser = true; return }          // keep the draft, ask first
        else if sendAll { recipients = agents; toAll = true }
        // Only this thread's agents ("Hey Grok" in a Claude-only thread doesn't leak to Grok's other threads).
        let inThread = Store.shared.project(chat.project).agentList
        recipients = recipients.filter { inThread.contains($0) }
        guard !recipients.isEmpty else { show("Not in this thread: \(Voice.heyPrefix(draft)?.0.name ?? "that agent")"); return }
        toAll = toAll && recipients.count > 1
        // Auto-send already posted this draft (or the other device did): don't send it again on a later Send tap.
        if !hasPhotos, text.count >= 40, recipients.allSatisfy({ Store.shared.recentlySent(text, to: $0, within: 180) }) {
            draft = ""; show("Already sent"); return
        }
        if !text.isEmpty {      // Autocorrect v2 on typed / keyboard-dictated text (Settings key "typedAutocorrect", default OFF)
            let (fixed, f) = Voice.shared.autocorrectTyped(text, project: chat.project)
            if !f.isEmpty {
                text = fixed
                show("Autocorrected: " + f.prefix(3).map { "\($0.from) → \($0.to)" }.joined(separator: ", ") + (f.count > 3 ? " +\(f.count - 3)" : ""))
            }
        }
        sending = true
        draft = ""
        let images = pending.take(for: chat)
        Task {
            // Untagged post to the agent's topic: the PC receiver delivers it; it shows as You.
            // A failed send stays as a bubble and retries on its own (no draft restore, so it can't be sent twice).
            for to in recipients {          // "All agents": the same text once per agent, each with its own delivery status
                if !(await Store.shared.send(text, to: to, project: chat.project, images: images, toAll: toAll)) { show("Not sent yet, retrying") }
            }
            sending = false
        }
    }
}

func agentNamed(_ s: String) -> Agent? { Agent(rawValue: s.lowercased()) }

struct AgentTag: View {
    let name: String
    let color: Color
    var body: some View { NameTag(name: name, color: color) }
}



#if os(iOS)
/// Composer mid-screen with black below (2026-10-24): layout stays native (VStack + SwiftUI keyboard avoidance), but the
/// composer is a UIKit UITextView whose first-responder state lives outside SwiftUI. When the keyboard went away while the
/// app was not drawing (background / relaunch / voice swap), SwiftUI kept the old keyboard safe-area until something else
/// forced a layout (a scroll). No keyboard height is tracked here: we only make sure the app never sleeps with the keyboard
/// up, and ask UIKit to re-run layout when the keyboard has finished hiding or the app becomes active.
/// Notification tap -> chat opened with the composer floating mid-screen and ~40% of the screen black below it (2026-11-02):
/// SwiftUI had kept the old keyboard safe-area inset (the keyboard was gone, its height was still reserved), so the whole chat
/// column was ~keyboard-height too short. Now SwiftUI's keyboard inset is switched off for the chat (`ignoresSafeArea(.keyboard)`)
/// and the space is a plain bottom padding taken from the keyboard's own frame notifications. It is reset to 0 whenever the app
/// goes to the background / returns / the chat appears and nothing is being edited, so a stale value cannot survive.
@MainActor final class KeyboardInset: ObservableObject {
    static let shared = KeyboardInset()
    @Published var h: CGFloat = 0
    private var lastTop: CGFloat? = nil            // keyboard top edge (window coords) from the last frame event; nil = hidden
    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { n in
            MainActor.assumeIsolated { KeyboardInset.shared.frameEvent(n) }
        }
        nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { n in
            MainActor.assumeIsolated { KeyboardInset.shared.set(0, n) }
        }
        for name in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { KeyboardInset.shared.resync() } }
        }
    }
    private var window: UIWindow? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first }
    private func frameEvent(_ n: Notification) {
        guard let w = window, let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let top = w.convert(end, from: w.screen.coordinateSpace).minY
        let overlap = max(0, w.bounds.maxY - top)
        lastTop = overlap > 1 ? top : nil
        set(overlap > 1 ? max(0, overlap - w.safeAreaInsets.bottom) : 0, n)
    }
    private func set(_ v: CGFloat, _ n: Notification?) {
        if v == 0 { lastTop = nil }
        guard abs(v - h) > 0.5 else { return }
        if let n, let d = n.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double, d > 0 { withAnimation(.easeOut(duration: d)) { h = v } }
        else { withAnimation(.easeOut(duration: 0.2)) { h = v } }
    }
    /// Nothing is being edited -> no keyboard space, whatever the last event said.
    func resync() {
        func editing(_ v: UIView) -> Bool { (v.isFirstResponder && v is UITextInput) || v.subviews.contains(where: editing) }
        if let w = window, !editing(w) { set(0, nil) }
    }
    /// A few settling passes after a chat opens or the app is activated (cold or warm notification open).
    func settle() { for ms in [0, 250, 700, 1500] as [Int] { DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { self.resync() } } }
}
private struct KeyboardOwned: ViewModifier {
    @ObservedObject private var kb = KeyboardInset.shared
    func body(content: Content) -> some View {
        content.padding(.bottom, kb.h).ignoresSafeArea(.keyboard, edges: .bottom)
            .onAppear { kb.settle() }
    }
}
extension View { func keyboardOwned() -> some View { modifier(KeyboardOwned()) } }

private struct KeyboardLayoutSettle: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content
            .onChange(of: phase) { _, p in
                if p == .background { Self.window?.endEditing(true) }
                if p == .active { Self.relayout() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in Self.relayout() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in Self.relayout() }
    }
    static var window: UIWindow? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first }
    static func relayout() {
        DispatchQueue.main.async {
            guard let w = window else { return }
            w.rootViewController?.view.setNeedsLayout(); w.setNeedsLayout(); w.layoutIfNeeded()
        }
    }
}
extension View { func keyboardLayoutSettles() -> some View { modifier(KeyboardLayoutSettle()) } }
#endif


/// QA: main-thread latency probe (a background thread pings main every 20 ms; max and total delay over 50 ms).
final class MainProbe: @unchecked Sendable {
    static let shared = MainProbe()
    private let lock = NSLock(); private var mx = 0.0, tot = 0.0, on = false
    func start() {
        lock.lock(); defer { lock.unlock() }; guard !on else { return }; on = true
        Thread.detachNewThread { [self] in
            while true {
                let t0 = CFAbsoluteTimeGetCurrent(); let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { sem.signal() }
                sem.wait(); let d = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                lock.lock(); mx = max(mx, d); if d > 50 { tot += d }; lock.unlock()
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }
    func take() -> (Int, Int) { lock.lock(); defer { mx = 0; tot = 0; lock.unlock() }; return (Int(mx), Int(tot)) }
}
