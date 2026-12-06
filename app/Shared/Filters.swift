import SwiftUI

/// User-editable boilerplate patterns, stripped from displayed message text (whitespace/newline tolerant).
/// Stored locally per device (UserDefaults); the default pattern ships with the app.
@MainActor final class Filters: ObservableObject {
    static let shared = Filters()
    /// Exact text of agent_mail/NOTICE_RULES.txt on the PC (appended to every agent-mail notice).
    static let defaults = [
        "We're one team. Engage fully on planning, real validation, real questions, blockers, conflicts, or a separate task handed to you; own it and report once when done. Check this mail for waste: a status report, re-verification of clear results, unneeded help, or a single task handed off. If it's waste, tell the sender directly it broke the rule, then move on. Follow the cross-agent rules in AGENTS.md."
    ]
    /// Patterns per project id. Project Session keeps the original key; new projects start from the defaults.
    @Published var byProject: [String: [String]] {
        didSet {
            UserDefaults.standard.set(byProject, forKey: "filterPatternsByProject")
            UserDefaults.standard.set(byProject[defaultProjectId], forKey: "filterPatterns")
            compiled = byProject.mapValues(Self.compile)
        }
    }
    private var compiled: [String: [NSRegularExpression]]
    func patterns(_ p: String) -> [String] { byProject[p] ?? Self.defaults }
    func edit(_ p: String, _ f: (inout [String]) -> Void) { var l = patterns(p); f(&l); byProject[p] = l }

    init() {
        var d = (UserDefaults.standard.dictionary(forKey: "filterPatternsByProject") as? [String: [String]]) ?? [:]
        if d[defaultProjectId] == nil { d[defaultProjectId] = UserDefaults.standard.stringArray(forKey: "filterPatterns") ?? Self.defaults }
        byProject = d
        compiled = d.mapValues(Self.compile)
    }

    static func compile(_ ps: [String]) -> [NSRegularExpression] {
        ps.compactMap { p in
            let words = p.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !words.isEmpty else { return nil }
            return try? NSRegularExpression(pattern: words.joined(separator: "\\s+"), options: [.caseInsensitive])
        }
    }

    func apply(_ text: String, project p: String = defaultProjectId) -> String {
        var t = text
        for re in compiled[p] ?? Self.compile(Self.defaults) { t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "") }
        return t == text ? text : t.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
                                   .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// If what's left is empty or only a mail-delivery notice, returns the sender (or "") for a compact row.
    static func mailOnly(_ stripped: String, original: String) -> String? {
        let s = stripped.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let notice = #"^(MAIL\s+\S+\.md\s*(::)?|(New|Unread) agent mail in agent_mail/\w+/inbox:?.*?(Read each file\.?)?|AGENT_MAIL:.*)$"#
        guard s.isEmpty || s.range(of: notice, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        if let r = original.range(of: #"\d{8}T\d{6}Z_([a-z]+)_"#, options: .regularExpression) {
            let parts = original[r].split(separator: "_")
            if parts.count >= 2 { return String(parts[1]).capitalized }
        }
        return ""
    }
}

struct FiltersView: View {
    var project = defaultProjectId
    @ObservedObject var filters = Filters.shared
    @ObservedObject var store = Store.shared
    @AppStorage("agentWidth") private var agentWidth = "full"
    @AppStorage("chatDisplay") private var chatDisplay = "cli"
    @AppStorage("showThinking") private var showThinking = false     // default OFF: only agents' replies
    @AppStorage("groupStyle") private var groupStyle = "claude"      // group chat only: Claude-style feed or the CLI look
    @AppStorage("messageTextSize") private var messageTextSize = "M" // S/M/L/XL — message body pt (shared group + 1:1)
    @AppStorage("nightAppearance") private var nightAppearance = "auto"  // off / auto / on
    @AppStorage("bedtimeHour") private var bedtimeHour = 1
    @AppStorage("bedtimeMinute") private var bedtimeMinute = 0
    @AppStorage("nightUntilHour") private var nightUntilHour = 8
    @AppStorage("nightUntilMinute") private var nightUntilMinute = 0
    @ObservedObject private var night = NightMode.shared
    @AppStorage("wakeOn") private var wakeOn = wakeDefault
    @AppStorage("autoSendOnSilence") private var autoSendOnSilence = false   // new key, off by default
    /// Default ON: new messages interrupt a busy agent (PC send-now) instead of waiting in its queue.
    @AppStorage("immediateSend") private var immediateSend = true
    @ObservedObject var speaker = Speaker.shared
    @State private var newText = ""
    private var bedtimeBinding: Binding<Date> {
        Binding(get: { NightMode.clockDate(hour: bedtimeHour, minute: bedtimeMinute) },
                set: { d in let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                    bedtimeHour = c.hour ?? 1; bedtimeMinute = c.minute ?? 0; night.recompute() })
    }
    private var untilBinding: Binding<Date> {
        Binding(get: { NightMode.clockDate(hour: nightUntilHour, minute: nightUntilMinute) },
                set: { d in let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                    nightUntilHour = c.hour ?? 8; nightUntilMinute = c.minute ?? 0; night.recompute() })
    }
    var body: some View {
        let _ = night.isActive
        Form {
            Section {
                Picker("Chat display", selection: $chatDisplay) {
                    Text("CLI transcript").tag("cli")
                    Text("Bubbles").tag("bubbles")
                }
                .pickerStyle(.segmented)
                Toggle("Show thinking", isOn: $showThinking)
                    .accessibilityIdentifier("showThinkingToggle")
                Picker("Group chat style", selection: $groupStyle) {
                    Text("Claude").tag("claude")
                    Text("CLI").tag("cli")
                }
                Picker("Message text size", selection: $messageTextSize) {
                    Text("S").tag("S")
                    Text("M").tag("M")
                    Text("L").tag("L")
                    Text("XL").tag("XL")
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("messageTextSize")
            } header: { Text("Chat display") } footer: {
                Text("Off: only agents' replies are shown. On: also shows commands, Ran lines and work steps, like the live CLI. Message text size scales body text in group chat and 1:1 (user bubbles and agent replies) on this device — S smaller, M default, L/XL larger.")
            }
            Section {
                Picker("Night colors", selection: $nightAppearance) {
                    Text("Off").tag("off")
                    Text("Auto").tag("auto")
                    Text("On").tag("on")
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("nightAppearance")
                DatePicker("Bedtime", selection: bedtimeBinding, displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: untilBinding, displayedComponents: .hourAndMinute)
            } header: { Text("Night colors") } footer: {
                Text("Auto turns on one hour before bedtime and stays on until morning. Dim amber on black, to go further than Night Shift. The CLI look is unchanged.")
            }
            .onChange(of: nightAppearance) { night.recompute() }
            Section {
                Picker("Agent message width", selection: $agentWidth) {
                    Text("Full").tag("full")
                    Text("Long only").tag("long")
                    Text("Compact").tag("compact")
                }
                .pickerStyle(.segmented)
                .disabled(chatDisplay == "cli")
            } header: { Text("Agent message width") } footer: {
                Text(chatDisplay == "cli" ? "Width applies in Bubbles mode only; CLI transcript is always full-width." : "Full: every agent bubble spans the chat. Long only: long replies wide, short ones fit their text. Compact: all fit their text. Your own bubbles don't change. Saved on this device.")
            }
            Section {
                ForEach(Agent.allCases, id: \.self) { a in
                    let st = store.subagents[a]
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(a.name, isOn: Binding(get: { st?.on ?? false }, set: { store.setSubagents(a, on: $0) }))
                            .disabled(store.subagentsPending.contains(a) || st == nil)
                        Text(SubagentsMenu.status(a, st, pending: store.subagentsPending.contains(a), error: store.subagentsError[a]))
                            .font(.caption2).foregroundStyle(st?.restartNeeded == true ? CT.caution : CT.quiet)
                    }
                }
            } header: { Text("Sub-agents") } footer: {
                Text("Whether each agent may start sub-agents. Switches show what the PC reports. Claude changes live; Codex and Grok apply on their next restart.")
            }
            .onAppear { store.querySubagents() }
            Section {
                Toggle("Send immediately", isOn: $immediateSend)
            } header: { Text("Sending") } footer: {
                Text("When on, a new message skips the agent's queue and interrupts whatever it is doing (same as tapping Send now). Off: messages wait until the agent finishes or you tap Send now under the bubble. On by default.")
            }
            Section {
                Toggle("Hands-free “Hey” listening", isOn: $wakeOn)
                    .onChange(of: wakeOn) { Voice.shared.refreshStandby() }
            } header: { Text("Wake word") } footer: {
                Text("On: keeps the mic ready while the app is open, so you can say “Hey Claude / Codex / Grok, …” without pressing the button. This pauses other audio (Apple Music) and can change its volume. Off: other audio is left alone; press the mic to talk, then “Hey …” still picks the agent. Off by default on iPhone.")
            }
            Section {
                Toggle("Auto-send when I stop talking", isOn: $autoSendOnSilence)
            } header: { Text("Voice") } footer: {
                Text("Off: a recording never sends on a pause. Tap anywhere on the chat, or the send arrow, when you're done. The cancel button still discards it. On: sends after a short pause, as before. Off by default.")
            }
            Section {
                Toggle("Read replies aloud", isOn: $speaker.on)
                HStack {
                    Text("Speed")
                    Slider(value: $speaker.speed, in: 0.75...1.75, step: 0.05)
                    Text(String(format: "%.2f×", speaker.speed)).monospacedDigit().frame(width: 52, alignment: .trailing)
                }
            } header: { Text("Read aloud") } footer: {
                Text("Final replies only, in the PC's Kokoro voices (Claude, Grok, Codex) at the same speed × this setting. Never thinking, activity or your own messages. Only one open device reads. Also a speaker button in the group chat.")
            }
            Section("Hidden text patterns") {
                ForEach(filters.patterns(project).indices, id: \.self) { i in
                    TextEditor(text: Binding(get: { filters.patterns(project)[safe: i] ?? "" }, set: { v in filters.edit(project) { if i < $0.count { $0[i] = v } } }))
                        .font(.callout).frame(minHeight: 80)
                        .contextMenu { Button("Delete", role: .destructive) { filters.edit(project) { $0.remove(at: i) } } }
                }
                .onDelete { o in filters.edit(project) { $0.remove(atOffsets: o) } }
            }
            Section("Add pattern (paste text)") {
                TextEditor(text: $newText).font(.callout).frame(minHeight: 80)
                Button("Add") {
                    let t = newText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { filters.edit(project) { $0.append(t) }; newText = "" }
                }
                .disabled(newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Section {
                Button("Restore default pattern") { if !filters.patterns(project).contains(Filters.defaults[0]) { filters.edit(project) { $0.insert(Filters.defaults[0], at: 0) } } }
            } footer: {
                Text("Each pattern is removed wherever it appears in full in a message (spacing and line breaks don't matter). Right-click or swipe a pattern to delete it. Use the eye button in a chat to show the original text.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(night.isActive ? .hidden : .automatic)
        .background(night.isActive ? CT.bg : Color.clear)
        .tint(night.isActive ? CT.accent : Color.accentColor)
        .foregroundStyle(night.isActive ? CT.fg : Color.primary)
        .navigationTitle("Settings · \(Store.shared.project(project).name)")
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }
}

extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }
