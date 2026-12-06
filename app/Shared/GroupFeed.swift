import SwiftUI
import MarkdownUI
import AVFoundation
#if os(iOS)
import UIKit
#endif

// MARK: - Typed blocks (feed schema v1, additive)
// The PC publisher (thinking_publish.py) appends one last BLOCK_SEP segment to each activity message:
//   [//]: #agents-blocks-v1:<base64url JSON {"v":1,"blocks":[...]}>
// A CommonMark link reference definition, so Markdown renders it as nothing. Old messages have no trailer and map
// through `FeedBlocks.legacy`. Replies (robot,interim / robot,final) are text blocks as they are.

let blocksTrailerPrefix = "[//]: #agents-blocks-v1:"

/// codexstatus: Codex memory citations. Port of openai/codex codex-rs/utils/stream-parser/src/citation.rs
/// (`strip_citations`, Apache-2.0): literal, non-nested `<oai-mem-citation>…</oai-mem-citation>` spans are hidden; an
/// unterminated open tag hides the rest of the text (auto-closed at end of input). The Codex TUI never shows them.
let codexCitationOpen = "<oai-mem-citation>", codexCitationClose = "</oai-mem-citation>"
func stripCodexCitations(_ s: String) -> String {
    guard s.contains(codexCitationOpen) else { return s }
    var out = "", rest = s[...]
    while let o = rest.range(of: codexCitationOpen) {
        out += rest[..<o.lowerBound]
        let after = rest[o.upperBound...]
        guard let c = after.range(of: codexCitationClose) else { rest = ""; break }
        rest = after[c.upperBound...]
    }
    out += rest
    while let last = out.last, last.isWhitespace { out.removeLast() }   // the block trails the answer on its own lines
    return out
}

/// The flattened (old) body of a message, without the typed-blocks trailer.
func stripBlocksTrailer(_ s: String) -> String {
    guard let r = s.range(of: blocksTrailerPrefix) else { return s }
    var head = String(s[..<r.lowerBound])
    while let last = head.last, last.isWhitespace || last == "\u{2063}" { head.removeLast() }
    return head
}

/// One tool/command row inside a tool group. Legacy trailers send bare strings; typed trailers may send structured objects.
struct ToolItem: Equatable {
    enum State: String, Equatable {
        case queued, running, ok, failed
    }
    var label: String
    var kind: String? = nil          // shell / read / edit / search / tool
    var state: State = .ok
    var detail: String? = nil        // optional stdout/stderr / result preview
    /// qa3: the tool call's own `description` (Claude Code Bash/Shell input.description, e.g. "Read TIMED_GATE result").
    /// Claude iOS titles a single command row "Ran <description>". Sent by the publisher as item.desc when available.
    var desc: String? = nil

    init(label: String, kind: String? = nil, state: State = .ok, detail: String? = nil, desc: String? = nil) {
        self.label = label; self.kind = kind; self.state = state; self.detail = detail; self.desc = desc
    }
}

struct ToolGroup: Equatable {
    var kinds: [String: Int] = [:]       // shell / read / edit / search / tool -> count
    var count = 0
    var failed = 0
    var running = false
    var items: [ToolItem] = []
    /// qa3: background task ids launched by this group ("Command running in background with ID: …", "Monitor started (task …").
    var bgIds: [String] = []
    /// Set by TurnBlocks from the chat's live background-task set: the row reads "Running" like Claude iOS.
    var bgRunning = false
    /// Publisher / legacy wording when present ("Ran 4 commands, used a tool"). Preferred over recomputed.
    var rawLabel: String? = nil
    /// Message time of this tool group (the tool_use event's `time` / `at:` tag). Used to time the regression banner.
    var startedAt: Date? = nil
    var label: String {
        if let raw = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw.prefix(1).uppercased() + raw.dropFirst()
        }
        let words: [(String, String, String)] = [("shell", "ran a command", "ran %d commands"), ("tool", "used a tool", "used %d tools"),
            ("read", "read a file", "read %d files"), ("edit", "edited a file", "edited %d files"), ("search", "searched once", "searched %d times")]
        let parts = words.compactMap { k, one, many -> String? in
            guard let n = kinds[k], n > 0 else { return nil }
            return n == 1 ? one : String(format: many, n)
        }
        let t = parts.isEmpty ? (count == 1 ? "ran a command" : "ran \(count) commands") : parts.joined(separator: ", ")
        return t.prefix(1).uppercased() + t.dropFirst()
    }
    /// Kinds back from the publisher's label ("Ran 2 commands, read a file").
    static func kinds(fromLabel l: String) -> [String: Int] {
        var out: [String: Int] = [:]
        let map = [("ran", "shell"), ("read", "read"), ("edited", "edit"), ("searched", "search"), ("used", "tool")]
        for part in l.lowercased().split(separator: ",") {
            let w = part.split(separator: " ").map(String.init)
            guard let verb = w.first, let k = map.first(where: { $0.0 == verb })?.1 else { continue }
            let n = w.count > 1 ? (Int(w[1]) ?? 1) : 1
            out[k, default: 0] += n
        }
        return out
    }

    /// Accept legacy `[String]` or structured `[{label, kind?, state?, detail?/output?}]`.
    static func parseItems(_ raw: Any?) -> [ToolItem] {
        guard let arr = raw as? [Any] else { return [] }
        return arr.compactMap { el -> ToolItem? in
            if let s = el as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : ToolItem(label: t, state: .ok)
            }
            guard let d = el as? [String: Any] else { return nil }
            let label = (d["label"] as? String) ?? (d["name"] as? String) ?? ""
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let kind = d["kind"] as? String
            let stateRaw = ((d["state"] as? String) ?? "ok").lowercased()
            let state = ToolItem.State(rawValue: stateRaw) ?? .ok
            let detail = (d["detail"] as? String) ?? (d["output"] as? String)
            let detailTrim = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = ((d["desc"] as? String) ?? (d["description"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ToolItem(label: trimmed, kind: kind, state: state, detail: (detailTrim?.isEmpty == false) ? detailTrim : nil,
                            desc: (desc?.isEmpty == false) ? desc : nil)
        }
    }
}

struct FeedStatus: Equatable { var elapsed: Int; var runningTasks: Int; var phase: String }

enum FeedBlock: Equatable {
    case text(String)
    case thinking(String, chars: Int)
    case toolGroup(ToolGroup)
    case running(String)
    case status(FeedStatus)
}

enum FeedBlocks {
    /// Blocks of one stored message (activity or reply).
    static func of(_ m: Msg, agent: Agent) -> [FeedBlock] {
        let blocks: [FeedBlock]
        switch m.kind {
        case .thinking:
            var b = typed(m.text) ?? legacy(m.text, agent: agent)
            let ids = BgTasks.launched(in: m.text)
            if !ids.isEmpty, let gi = b.lastIndex(where: { if case .toolGroup = $0 { return true }; return false }),
               case .toolGroup(var g) = b[gi] { g.bgIds = ids; b[gi] = .toolGroup(g) }
            blocks = agent == .claude ? narrationAsText(b, body: m.text) : b
        default:
            blocks = [.text(stripBlocksTrailer(m.text))]
        }
        return stampTimes(blocks, startedAt: m.time)
    }

    /// Timestamps already flow through on every Msg (`ntfy time` and optional `at:` tag). Copy them onto tool groups.
    static func stampTimes(_ blocks: [FeedBlock], startedAt: Date) -> [FeedBlock] {
        blocks.map { b in
            guard case .toolGroup(var g) = b else { return b }
            if g.startedAt == nil { g.startedAt = startedAt }
            return .toolGroup(g)
        }
    }

    /// 2026-10-26 textsync: Claude Code's transcript redacts real thinking (empty `thinking`, signature kind "thinking"),
    /// so every non-empty Claude thinking block is NARRATION (signature kind "narration") — the prose the Claude app shows
    /// as normal assistant paragraphs between "Ran N commands" rows ("Lever (1) is now logged…", "I found that the stop
    /// check's call…"). The publisher ships it as ✻ thinking, so it was a collapsed Thought row, hidden with Show thinking
    /// off, and cut to 280 chars in the trailer. Render it as a text block, verbatim from the flattened body (the full
    /// ✻ segment); fall back to the trailer preview when the body was shrunk to "✻ …" under the 4 KB cap.
    static func narrationAsText(_ blocks: [FeedBlock], body: String) -> [FeedBlock] {
        guard blocks.contains(where: { if case .thinking = $0 { return true }; return false }) else { return blocks }
        var runs: [String] = [], cur: [String] = []
        for seg in Blocks.split(stripBlocksTrailer(body)) {
            let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || s.hasPrefix("⎿") || s.hasPrefix("└") { continue }          // results don't break a thinking run
            if s.hasPrefix("✻") {
                cur.append(s.replacingOccurrences(of: #"^✻\s*"#, with: "", options: .regularExpression))
            } else if !cur.isEmpty { runs.append(cur.joined(separator: "\n\n")); cur = [] }
        }
        if !cur.isEmpty { runs.append(cur.joined(separator: "\n\n")) }
        var i = 0
        var out: [FeedBlock] = []
        for b in blocks {
            guard case .thinking(let preview, _) = b else { out.append(b); continue }
            let full = i < runs.count ? runs[i] : ""
            i += 1
            let usable = full.trimmingCharacters(in: CharacterSet(charactersIn: " …\n")).count >= preview.trimmingCharacters(in: .whitespacesAndNewlines).count
            let t = (usable ? full : preview).trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("Thought for") { out.append(b); continue }
            out.append(.text(t))
        }
        return out
    }

    static func typed(_ text: String) -> [FeedBlock]? {
        guard let r = text.range(of: blocksTrailerPrefix) else { return nil }
        var b64 = String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = j["blocks"] as? [[String: Any]] else { return nil }
        var out: [FeedBlock] = []
        for b in list {
            switch b["type"] as? String {
            case "text": if let t = b["text"] as? String { out.append(.text(t)) }
            case "thinking": out.append(.thinking(b["text"] as? String ?? "", chars: b["chars"] as? Int ?? 0))
            case "tool_group":
                var g = ToolGroup()
                g.count = b["count"] as? Int ?? 0
                g.failed = b["failed"] as? Int ?? 0
                g.running = b["running"] as? Bool ?? false
                g.items = ToolGroup.parseItems(b["items"])
                if let lab = b["label"] as? String, !lab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    g.rawLabel = lab
                    g.kinds = ToolGroup.kinds(fromLabel: lab)
                }
                // Fill kinds from items when label absent; never collapse mixed kinds to all-shell.
                if g.kinds.isEmpty {
                    for it in g.items {
                        let k = (it.kind?.isEmpty == false) ? it.kind! : "shell"
                        g.kinds[k, default: 0] += 1
                    }
                    if g.kinds.isEmpty { g.kinds = ["shell": max(g.count, 1)] }
                }
                if g.count == 0 { g.count = max(g.items.count, g.kinds.values.reduce(0, +)) }
                // Infer failed/running from structured items when publisher omitted counts.
                if g.failed == 0 { g.failed = g.items.filter { $0.state == .failed }.count }
                if !g.running { g.running = g.items.contains { $0.state == .running || $0.state == .queued } }
                out.append(.toolGroup(g))
            case "running":
                let step = (b["step"] as? String) ?? (b["text"] as? String) ?? (b["label"] as? String) ?? "command"
                out.append(.running(step))
            case "status":
                out.append(.status(FeedStatus(elapsed: b["elapsed"] as? Int ?? 0, runningTasks: b["running_tasks"] as? Int ?? 0, phase: b["phase"] as? String ?? "working")))
            default: break
            }
        }
        return out
    }

    /// Old flattened activity (glyph-prefixed BLOCK_SEP segments) -> the same block types.
    static func legacy(_ text: String, agent: Agent) -> [FeedBlock] {
        var out: [FeedBlock] = []
        var g: ToolGroup?
        func close() { if let x = g { out.append(.toolGroup(x)); g = nil } }
        for seg in Blocks.split(stripBlocksTrailer(text)) {
            let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || s.hasPrefix("⏱") { continue }
            let k = Blocks.kind(s)
            switch k {
            case .thinking:
                close()
                let t = s.replacingOccurrences(of: #"^[✻◆•]\s*"#, with: "", options: .regularExpression)
                if case .thinking(let p, let c)? = out.last { out[out.count - 1] = .thinking(p, chars: c + t.count) }
                else { out.append(.thinking(String(t.prefix(280)), chars: t.count)) }
            case .result:
                if s.contains("Failed (exit") { if g == nil { g = ToolGroup() }; g!.failed += 1 }
            case .tool, .monitor:
                if g == nil { g = ToolGroup() }
                let (kind, n) = legacyKind(s)
                g!.kinds[kind, default: 0] += n; g!.count += n
                if s.contains("Failed (exit") { g!.failed += 1 }
                let isBg = s.range(of: #"Background (task|command|shell)"#, options: [.regularExpression, .caseInsensitive]) != nil
                if isBg { g!.running = true }
                if g!.items.count < 8 {
                    let failed = s.contains("Failed (exit")
                    var label = stepLabel(s)
                    if isBg && !label.lowercased().hasPrefix("background") {
                        label = "Background shell stopped " + label
                    }
                    g!.items.append(ToolItem(label: label, kind: kind, state: failed ? .failed : (isBg ? .running : .ok)))
                }
            case .prose:
                close()
                if s.hasPrefix("• Failed") { if g == nil { g = ToolGroup() }; g!.failed += 1; continue }
                let t = s.replacingOccurrences(of: #"^[●⏺•]\s*"#, with: "", options: .regularExpression)
                out.append(.text(t))
            }
        }
        close()
        return out
    }

    static func legacyKind(_ s: String) -> (String, Int) {
        let first = s.split(separator: "\n").first.map(String.init) ?? s
        let n = (try? Regex(#"(?:Ran|Read|Explored|Searched|Edited)\s+(\d+)"#).firstMatch(in: first))
            .flatMap { $0.output.count > 1 ? $0.output[1].substring.flatMap { Int($0) } : nil } ?? 1
        if first.contains("Update(") || first.contains("Write(") || first.contains("Edit") { return ("edit", n) }
        // Grok / Codex "Explored N files" = files read (Grok's own trailer labels the same steps "Read N files").
        if first.contains("Read") || first.contains("Explored") { return ("read", n) }
        if first.contains("Search") || first.contains("Grep") || first.contains("Glob") { return ("search", n) }
        if first.hasPrefix("$") || first.contains("Ran") || first.contains("Bash") || first.contains("Shell") { return ("shell", n) }
        return ("tool", n)
    }

    static func stepLabel(_ s: String) -> String {
        var t = (s.split(separator: "\n").first.map(String.init) ?? s)
            .replacingOccurrences(of: #"^[⏺●•$⟐◆]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        if t.count > 90 { t = String(t.prefix(89)) + "…" }
        return t
    }

    /// One turn's blocks from several activity messages: adjacent thinking / tool groups merge; one status, the latest.
    static func merge(_ lists: [[FeedBlock]]) -> [FeedBlock] {
        var out: [FeedBlock] = []
        var status: FeedStatus?
        for b in lists.joined() {
            switch (b, out.last) {
            case (.status(let s), _): status = s
            case (.thinking(let t, let c), .thinking(let p, let pc)?): out[out.count - 1] = .thinking(p.isEmpty ? t : p, chars: pc + c)
            case (.toolGroup(let g), .toolGroup(let p)?):
                // 2026-10-26 textsync: Claude iOS folds every tool call between two text blocks into ONE row ("Ran 5
                // commands"); the publisher sends one group per ~2 s batch. Merge adjacent groups; background/monitor
                // rows stay separate (Claude shows "Background shell…" on its own row).
                let bg = { (x: ToolGroup) in x.items.contains { $0.label.lowercased().hasPrefix("background") } }
                if bg(g) || bg(p) { out.append(b); break }
                var m = p
                m.count = p.count + g.count; m.failed = p.failed + g.failed; m.running = g.running
                m.items = p.items + g.items
                m.bgIds = p.bgIds + g.bgIds
                m.startedAt = [p.startedAt, g.startedAt].compactMap { $0 }.min()
                for (k, n) in g.kinds { m.kinds[k, default: 0] += n }
                m.rawLabel = nil
                out[out.count - 1] = .toolGroup(m)
            default:
                if case .toolGroup(var p)? = out.last, p.running { p.running = false; out[out.count - 1] = .toolGroup(p) }
                out.append(b)
            }
        }
        if let status { out.append(.status(status)) }
        return out
    }
}

// MARK: - Message renderer: one component per block type

/// The Claude-style group feed row. Switches on the feed item, then on block type.
struct GroupMessageView: View {
    let item: Item
    var showOriginal = false
    var continues = false
    var endsRun = true
    var reply: (Agent) -> Void = { _ in }
    var openActivity: (ActivityTarget) -> Void = { _ in }
    @ObservedObject var store = Store.shared
    @ObservedObject var filters = Filters.shared
    @AppStorage("showThinking") private var showThinking = false
    @AppStorage("messageTextSize") private var messageTextSize = "M"  // re-render bodies when Settings size changes
    @State private var selectingText: String?                         // long-press -> Select Text sheet (iOS)

    var body: some View {
        switch item {
        case .msg(let m, let a) where m.kind == .user:
            UserBubbleBlock(msg: m, targets: [a], showOriginal: showOriginal)
        case .multi(let m, let list):
            UserBubbleBlock(msg: m, targets: list, showOriginal: showOriginal)
        case .msg(let m, let a):
            agentReply(m, a)
        case .thought(let lines, let s, let a):
            TurnBlocks(lines: lines, agent: a, live: false, seconds: s, showLabel: !continues)
        case .live(let lines, let a):
            // Step rows (tools/commands) always show — Show thinking only hides thinking text (Claude app behavior).
            TurnBlocks(lines: lines, agent: a, live: true, seconds: 0, showLabel: !continues)
        case .mail(let m): MailCard(mail: m)
        case .compact(let c): CompactRow(info: c)
        case .enforcer(let x): EnforcerCard(s: x)
        }
    }

    static func lastStatus(_ lines: [Msg], _ a: Agent) -> FeedStatus? {
        for m in lines.reversed() {
            if let s = FeedBlocks.of(m, agent: a).reversed().compactMap({ b -> FeedStatus? in if case .status(let s) = b { return s }; return nil }).first { return s }
        }
        return nil
    }

    @ViewBuilder func agentReply(_ m: Msg, _ a: Agent) -> some View {
        let base = stripProject(stripBlocksTrailer(m.text))
        let shown = showOriginal ? m.text : filters.apply(base, project: m.project)
        if !showOriginal, let n = MailNotice.parse(shown, agent: a) {
            if n.files.contains(where: { store.mails[$0] != nil }) { EmptyView() } else { MailCard(mail: n.info(at: m.time)) }
        } else if !showOriginal, shown != base, let from = Filters.mailOnly(shown, original: m.text) {
            CompactMailRow(msg: m, agent: a, from: from)
        } else {
            VStack(alignment: .leading, spacing: CT.blockGap) {
                if !continues { AgentLabel(agent: a) }
                TextBlock(text: shown, ownMenu: false)
                    .overlay(alignment: .topTrailing) {
                        if let r = store.reactions[m.id] { ReactionBadge(r: r, failed: store.tapbackFailed.contains(m.id)) { store.react(m, a, r) } }
                    }
                    .contextMenu {
                        ControlGroup {
                            ForEach(["👍", "❤️", "‼️", "❓"], id: \.self) { r in
                                Button { store.react(m, a, r) } label: { Text(store.reactions[m.id] == r ? "\(r)✓" : r) }
                            }
                        }.controlGroupStyle(.compactMenu)
                        Button { TextCopy.copy(base) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        #if os(iOS)
                        Button { selectingText = base } label: { Label("Select Text", systemImage: "selection.pin.in.out") }
                        #endif
                        ShareLink(item: base) { Label("Share", systemImage: "square.and.arrow.up") }
                        Button { reply(a) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                        EnforcerMsgMenuItems(text: base, agent: a)
                    }
                if !m.interim { ReplyActions(text: base, time: m.time) }     // qa3: Claude shows copy/replay at the end of every turn
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #if os(iOS)
            .selectTextSheet($selectingText)
            #endif
        }
    }
}

/// A turn's work: thinking, tool groups, running step, progress text, status.
/// "Show thinking" hides THINKING text only — tool/command step rows always render (Claude iOS behavior).
struct TurnBlocks: View {
    let lines: [Msg]
    let agent: Agent
    let live: Bool
    let seconds: Int
    var showLabel = true
    @AppStorage("showThinking") private var showThinking = false
    @Environment(\.bgTasks) private var bgTasks
    var body: some View {
        // toolmerge (2026-11-13): hidden thinking is dropped BEFORE the merge, so the tool steps it separated become adjacent and
        // fold into one "Ran N commands, read M files" row like the Claude app (it was pages of "Read 4 files ›" rows).
        let isThinking = { (b: FeedBlock) -> Bool in if case .thinking = b { return true }; return false }
        let raw = FeedBlocks.merge(lines.map { FeedBlocks.of($0, agent: agent) }.map { showThinking ? $0 : $0.filter { !isThinking($0) } }).map { b -> FeedBlock in
            guard case .toolGroup(var g) = b, !g.bgIds.isEmpty, !bgTasks.isDisjoint(with: g.bgIds) else { return b }
            g.bgRunning = true; return .toolGroup(g)
        }
        // Drop thinking blocks when hidden; keep text / toolGroup / running / status.
        let blocks: [FeedBlock] = showThinking ? raw : raw.filter {
            if case .thinking = $0 { return false }
            return true
        }
        VStack(alignment: .leading, spacing: CT.blockGap) {
            // Agent name sits on the first row of each agent's turn (Item.showSender); later step rows match Claude (no name above every tool group).
            if showLabel { AgentLabel(agent: agent) }
            ForEach(Array(blocks.enumerated()), id: \.offset) { i, b in
                switch b {
                case .text(let t): TextBlock(text: t)
                case .thinking(let t, let c): ThinkingBlock(text: t, chars: c, live: live && i == blocks.count - 2)
                case .toolGroup(let g):
                    // ToolGroupBlock owns collapsed/single/>_ running presentation.
                    ToolGroupBlock(group: g, agent: agent)
                case .running(let s): RunningBlock(step: s)
                case .status(let s) where live:
                    // Live status only in-feed (Claude: orange phase at bottom of turn). Past "Worked for" omitted between paragraphs.
                    StatusBlock(agent: agent, start: lines.first?.time ?? Date(), status: s, live: true, showName: false)
                case .status: EmptyView()
                }
            }
            if live && !blocks.contains(where: { if case .status = $0 { return true }; return false }) {
                StatusBlock(agent: agent, start: lines.first?.time ?? Date(), status: nil, live: true, showName: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AgentLabel: View {
    let agent: Agent
    var body: some View {
        // Multi-agent affordance kept, quieter than Claude iOS (no label): smaller type + muted tint.
        HStack(spacing: 5) {
            Circle().fill(agent.chatColor.opacity(0.55)).frame(width: 4.5, height: 4.5)
            Text(agent.name).font(CT.agentLabel).foregroundStyle(agent.chatColor.opacity(0.40))
        }
        .accessibilityIdentifier("agentLabel")
    }
}

/// Text block: full-width Markdown. Simple paragraphs with `inline code` use bordered chips (Claude iOS);
/// lists/headings/fences keep MarkdownUI (TextStyle chip fallback).
struct TextBlock: View {
    let text: String
    var ownMenu = true       // false when the caller (agent reply) already has a long-press menu and adds Copy / Select Text itself
    var body: some View {
        let normalized = RichText.normalize(text, activity: false)
        Group {
            if Self.needsMarkdownUI(normalized) {
                Markdown(FileRefs.linkify(normalized))          // files agents mention open in FileViewer (2026-11-19)
                    .markdownTheme(.claudeStyle)
                    .markdownSoftBreakMode(.lineBreak)
            } else {
                ChipFlowText(text: normalized)
            }
        }
        #if os(macOS)
        .textSelection(.enabled)
        #else
        .modifier(TextCopyMenu(text: text, own: ownMenu))    // iOS: .textSelection only gives word-at-a-time; long-press -> Copy / Select Text
        #endif
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    static func needsMarkdownUI(_ s: String) -> Bool {
        if s.contains("```") { return true }
        for line in s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#") || t.hasPrefix(">") || t.hasPrefix("- ") || t.hasPrefix("* ") { return true }
            if let c = t.first, c.isNumber, t.dropFirst().first == "." { return true }
            if t.hasPrefix("|") { return true }
        }
        return false
    }
}

/// Prose paragraphs with bordered inline-code chips (Claude iOS / claude.ai CSS look).
struct ChipFlowText: View {
    let text: String
    var body: some View {
        let paras = text.components(separatedBy: "\n\n")
        VStack(alignment: .leading, spacing: CT.paragraphGap) {
            ForEach(Array(paras.enumerated()), id: \.offset) { _, para in
                let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    ChipWrap(text: trimmed.replacingOccurrences(of: "\n", with: " "))
                }
            }
        }
    }
}

struct CodeChip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: CT.bodySize * CT.codeEm, design: .monospaced))
            .foregroundStyle(CT.codeChipFg)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(CT.codeChipBg, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(CT.codeChipBorder, lineWidth: 0.6))
    }
}

struct ChipWrap: View {
    let text: String
    enum Run: Equatable { case text(String), code(String), bold(String), italic(String), file(String), codeFile(String, String) }
    var body: some View {
        WrapHStack(spacing: 0, lineSpacing: CT.bodySize * CT.lineSpacingEm) {
            ForEach(Array(Self.words(Self.runs(text)).enumerated()), id: \.offset) { _, run in
                switch run {
                case .text(let s): Text(s).font(CT.body).foregroundStyle(CT.fg)
                case .code(let s): CodeChip(text: s)
                case .bold(let s): Text(s).font(CT.body.weight(.semibold)).foregroundStyle(CT.fg)
                case .italic(let s): Text(s).font(CT.body.italic()).foregroundStyle(CT.fg)
                case .file(let s): FileRefWord(text: s, ref: s)
                case .codeFile(let s, let ref): FileRefWord(text: s, ref: ref, code: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    /// 2026-10-26 textsync: one subview per WORD (with its trailing space). WrapHStack measures subviews unwrapped, so a
    /// whole sentence as one Text ran off the right edge ("Logging lever (1) as deferred, to activate once abou…").
    static func words(_ runs: [Run]) -> [Run] {
        func split(_ s: String) -> [String] {
            var out: [String] = [], cur = ""
            for ch in s {
                if ch.isWhitespace { cur.append(ch) }
                else { if let l = cur.last, l.isWhitespace { out.append(cur); cur = "" }; cur.append(ch) }
            }
            if !cur.isEmpty { out.append(cur) }
            return out
        }
        return runs.flatMap { r -> [Run] in
            switch r {
            case .text(let s): return split(s).map { .text($0) }
            case .bold(let s): return split(s).map { .bold($0) }
            case .italic(let s): return split(s).map { .italic($0) }
            case .code, .file, .codeFile: return [r]
            }
        }
    }
    /// Plain prose -> text / file-reference runs (one shared detector: FileRefs).
    static func fileSplit(_ t: String) -> [Run] {
        let ms = FileRefs.find(t)
        guard !ms.isEmpty else { return [.text(t)] }
        var out: [Run] = [], last = t.startIndex
        for m in ms {
            if last < m.range.lowerBound { out.append(.text(String(t[last..<m.range.lowerBound]))) }
            out.append(.file(m.text)); last = m.range.upperBound
        }
        if last < t.endIndex { out.append(.text(String(t[last...]))) }
        return out
    }
    static func runs(_ s: String) -> [Run] {
        var out: [Run] = []
        var i = s.startIndex
        while i < s.endIndex {
            if s[i...].hasPrefix("**"), let end = s[s.index(i, offsetBy: 2)...].range(of: "**") {
                out.append(.bold(String(s[s.index(i, offsetBy: 2)..<end.lowerBound]))); i = end.upperBound
            } else if s[i] == "`", let end = s[s.index(after: i)...].range(of: "`") {
                let c = String(s[s.index(after: i)..<end.lowerBound])
                if let ref = FileRefs.whole(c) { out.append(.codeFile(c, ref)) } else { out.append(.code(c)) }
                i = end.upperBound
            } else if s[i] == "*", !s[i...].hasPrefix("**"), let end = s[s.index(after: i)...].range(of: "*") {
                out.append(.italic(String(s[s.index(after: i)..<end.lowerBound]))); i = end.upperBound
            } else {
                var j = s.index(after: i)
                while j < s.endIndex && s[j] != "`" && s[j] != "*" { j = s.index(after: j) }
                out.append(contentsOf: fileSplit(String(s[i..<j]))); i = j
            }
        }
        return out
    }
}

/// Greedy wrap layout for text + code chips on one paragraph.
struct WrapHStack: Layout {
    var spacing: CGFloat = 0
    var lineSpacing: CGFloat = 4
    /// A subview wider than the line (a long `code_identifier`) gets the line width and wraps inside (Claude iOS breaks it).
    static func fit(_ s: LayoutSubview, _ maxW: CGFloat) -> CGSize {
        let u = s.sizeThatFits(.unspecified)
        return u.width > maxW && maxW.isFinite ? s.sizeThatFits(ProposedViewSize(width: maxW, height: nil)) : u
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let sz = Self.fit(s, maxW)
            if x > 0, x + sz.width > maxW { x = 0; y += rowH + lineSpacing; rowH = 0 }
            rowH = max(rowH, sz.height); x += sz.width + spacing; maxX = max(maxX, x)
        }
        return CGSize(width: maxW.isFinite ? maxW : maxX, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = Self.fit(s, bounds.width)
            if x > bounds.minX, x + sz.width > bounds.maxX { x = bounds.minX; y += rowH + lineSpacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y + (rowH > 0 ? (rowH - sz.height) / 2 : 0)), proposal: ProposedViewSize(sz))
            // baseline-ish: place on row then update rowH
            rowH = max(rowH, sz.height); x += sz.width + spacing
        }
    }
}

/// Thinking: collapsed to one muted row; tap to read Markdown body (hidden by default).
struct ThinkingBlock: View {
    let text: String
    let chars: Int
    var live = false
    @State private var open = (GroupFixtures.state == "thinking")
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                StepRow(icon: .system("sparkle"), title: live ? "Thinking…" : "Thought", trailing: nil, open: open)
            }.buttonStyle(.plain)
            if open && !text.isEmpty {
                let body = text + (chars > text.count ? "…" : "")
                Markdown(FileRefs.linkify(RichText.normalize(body, activity: false)))
                    .markdownTheme(.claudeStyle)
                    .markdownSoftBreakMode(.lineBreak)
                    .markdownTextStyle(\.text) { ForegroundColor(CT.muted); FontSize(CT.bodySize - 2) }
                    .opacity(0.92)
                    .padding(.leading, 26)
                    .textSelection(.enabled)
            }
        }
    }
}

/// Tool group: multi → "☰ Ran N commands ›"; single → ">_ <label> ›" (Claude iOS). Tap expands per-tool rows.

// MARK: - Regression gate banner
// The project project's official runner is `scripts/regression_gate.py` (usually
// `python.exe scripts/regression_gate.py run`, sometimes `--only <case>`). It prints
// `[regression-gate] case <name>: PASS|FAIL` and writes proofs under `.agents/proofs/regression_gate/`.
// Only that script is special-cased. Other tool rows are unchanged. Commands that merely
// read, grep, or list the script or its proof dir do not match. Publisher previews often
// truncate long command lines with an ellipsis after `scripts/regression`.

enum RegressionGate {
    static let staleAfter: TimeInterval = 2 * 3600
    static let marker = "[regression-gate]"

    enum Outcome: Equatable {
        case passed
        case failed(fail: Int, total: Int)
        var passed: Bool { if case .passed = self { return true }; return false }
        var word: String {
            switch self {
            case .passed: return "passed"
            case .failed(let f, let t) where t > 0: return "failed (\(f) of \(t))"
            case .failed: return "failed"
            }
        }
    }
    enum ViewState: Equatable {
        case running(elapsed: Int)
        case finished(took: Int, outcome: Outcome?)
    }

    /// True when `text` is a shell/exec invocation of scripts/regression_gate.py (including a truncated preview).
    static func isLaunch(_ text: String) -> Bool {
        let t = text
        let lower = t.lowercased()
        if lower.contains("proofs/regression_gate") || lower.contains("proofs\\regression_gate")
            || lower.contains("data/regression_gate") || lower.contains("data\\regression_gate") {
            return false
        }
        if lower.range(of: #"^(?:read|update|write|edit|glob|grep)\("#, options: .regularExpression) != nil { return false }
        guard let script = lower.range(of: "scripts/regression") ?? lower.range(of: "scripts\\regression") else { return false }
        // python / python3 / python.exe appears before the script path: that's the runner.
        let prefix = lower[..<script.lowerBound]
        guard let py = prefix.range(of: "python", options: .backwards) else {
            // `scripts/regression_gate.py run` as a direct command, not an inspect of the file.
            let inspect = lower.range(of: #"(?:rg|grep|egrep|fgrep|sed|cat|head|tail|less|more|awk|nl|cut|wc|type|findstr|get-content|select-string|select-object|get-childitem|\bls\b|\bdir\b)"#, options: .regularExpression)
            return inspect == nil && (lower.contains("scripts/regression_gate.py") || lower.contains("scripts\\regression_gate.py"))
        }
        let before = prefix[..<py.lowerBound]
        if before.last == "'" || before.last == "\"" { return false }   // e.g. rg -n 'python.exe' scripts/regression_gate.py
        let after = prefix[py.upperBound...]
        return after.hasPrefix(".exe") || after.hasPrefix("3") || after.first?.isWhitespace == true || after.isEmpty
    }

    static func isLaunch(group: ToolGroup) -> Bool {

        group.items.contains { isLaunch($0.label) }
    }

    static func isResult(_ text: String) -> Bool {
        text.contains(marker) && text.range(of: #"\[regression-gate\] case \S+:\s*(PASS|FAIL)"#, options: .regularExpression) != nil
    }

    static func outcome(in text: String) -> Outcome? {
        guard isResult(text) else { return nil }
        var pass = 0, fail = 0
        if let r = try? Regex(#"\[regression-gate\] case \S+:\s*(PASS|FAIL)"#) {
            for m in text.matches(of: r) {
                if m.output[1].substring.map(String.init) == "PASS" { pass += 1 } else { fail += 1 }
            }
        }
        let total = pass + fail
        if total == 0 { return nil }
        return fail == 0 ? .passed : .failed(fail: fail, total: total)
    }

    /// Background ids published in the 30s after the launch (the usual split "Bash" then "Command running in background with ID").
    static func launchBgIds(start: Date, msgs: [Msg]) -> [String] {
        msgs.filter { $0.time >= start && $0.time <= start.addingTimeInterval(30) }
            .flatMap { BgTasks.launched(in: $0.text) }
    }

    static func stopped(_ ids: [String], after start: Date, msgs: [Msg]) -> Bool {
        guard !ids.isEmpty else { return false }
        return msgs.contains { m in
            m.time >= start && ids.contains { id in m.text.contains("stopped task: \(id)") || m.text.contains("Successfully stopped task: \(id)") }
        }
    }

    static func firstResult(after start: Date, msgs: [Msg], itemDetails: [String]) -> (text: String, at: Date?)? {
        var best: (String, Date)? = nil
        for m in msgs where m.time >= start.addingTimeInterval(-1) && isResult(m.text) {
            if best == nil || m.time < best!.1 { best = (m.text, m.time) }
        }
        if let best { return (best.0, best.1) }
        for d in itemDetails where isResult(d) { return (d, nil) }
        return nil
    }

    static func state(group: ToolGroup, agent: Agent?, msgs: [Msg], now: Date, bgLive: Set<String>) -> ViewState? { _ = agent
        guard isLaunch(group: group) else { return nil }
        let start = group.startedAt ?? now
        let ids = Array(Set(group.bgIds + launchBgIds(start: start, msgs: msgs)))
        let details = group.items.compactMap(\.detail)
        let result = firstResult(after: start, msgs: msgs, itemDetails: details)
        let itemRunning = group.items.contains { $0.state == .running || $0.state == .queued }
        let bgStill = !bgLive.isDisjoint(with: Set(ids))
        // A later launch of the same script from this agent means this one is stale.
        let newerLaunch = msgs.contains { m in
            m.time > start.addingTimeInterval(2) && isLaunch(m.text)
        }
        let stale = now.timeIntervalSince(start) > staleAfter || stopped(ids, after: start, msgs: msgs) || newerLaunch
        let stillGoing = (group.running || group.bgRunning || itemRunning || bgStill) && result == nil
        if stillGoing && !stale {
            return .running(elapsed: max(0, Int(now.timeIntervalSince(start))))
        }
        if let r = result, !stillGoing {
            let took: Int
            if let at = r.at { took = max(0, Int(at.timeIntervalSince(start))) }
            else { took = max(0, Int(now.timeIntervalSince(start))) }
            return .finished(took: took, outcome: outcome(in: r.text))
        }
        // Finished tool with no parseable result: stay out of the way (normal row).
        return nil
    }

    static func label(_ s: ViewState) -> String {
        switch s {
        case .running(let e):
            return "Regression test running · " + CT.durationClock(e)
        case .finished(let t, let o):
            var x = "Regression test · took " + CT.durationClock(t)
            if let o { x += " · " + o.word }
            return x
        }
    }

    /// Matcher + clock checks used by `--qa-runtimer`.
    static func selfTest() -> [(String, Bool)] {
        let launch = "Bash(cd \"/path/to/project\"; C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression_gate.py run)"
        let launchOnly = "python.exe scripts/regression_gate.py run --only case_a"
        let truncated = "Bash(cd \"/path/to/project\"; C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression\u{2026})"
        let truncGate = "C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression_gate\u{2026}"
        let inspectSed = "Bash(cd \"/path/to/project\"; sed -n 350,380p scripts/reflib_regression.py)"
        let inspectGrep = "Bash(cd \"/path/to/project\"; grep -n \"def passing_receipt\" -A25 scripts/regression_gate.py | cut)"
        let inspectRg = "rg -n 'python.exe' scripts/regression_gate.py scripts/run_supervised.py"
        let proofs = "Bash(cd \"/path/to/project\"; R=.agents/proofs/regression_gate/20261124T100212Z_a8705d7d1aed; ls $R)"
        let readTool = "Read(regression_gate.py)"
        let ps = "Shell(Get-CimInstance Win32_Process -Filter \"Name='python.exe'\" | Where-Object { $_.CommandLine -match 're\u{2026}"
        let other = "python train.py --resume"
        let pytest = "pytest tests/test_parse.py"
        var rows: [(String, Bool)] = []
        func ok(_ name: String, _ cond: Bool) { rows.append((name, cond)) }
        ok("launch full run", isLaunch(launch))
        ok("launch --only", isLaunch(launchOnly))
        ok("launch truncated scripts/regression…", isLaunch(truncated))
        ok("launch truncated scripts/regression_gate…", isLaunch(truncGate))
        ok("not sed reflib_regression", !isLaunch(inspectSed))
        ok("not grep script", !isLaunch(inspectGrep))
        ok("not rg script", !isLaunch(inspectRg))
        ok("not proofs dir", !isLaunch(proofs))
        ok("not Read tool", !isLaunch(readTool))
        ok("not process listing", !isLaunch(ps))
        ok("not train.py", !isLaunch(other))
        ok("not pytest", !isLaunch(pytest))
        let mixed = """
        rc=1
        [regression-gate] case case_b: FAIL wall X s > Y s
        [regression-gate] case case_a: PASS
        [regression-gate] case contracts: FAIL scripts/reflib_regression.py rc=1
        [regression-gate] case preset_append: PASS
        """
        ok("result detected", isResult(mixed))
        ok("outcome failed 2 of 4", outcome(in: mixed) == .failed(fail: 2, total: 4))
        ok("outcome passed", outcome(in: "[regression-gate] case case_a: PASS \n[regression-gate] case case_b: PASS") == .passed)
        ok("clock 12s", CT.durationClock(12) == "12s")
        ok("clock 3m 12s", CT.durationClock(192) == "3m 12s")
        ok("clock 4m 05s", CT.durationClock(245) == "4m 05s")
        let start = Date().addingTimeInterval(-192)
        let body = "⏺ **Bash**(`python.exe scripts/regression_gate.py run`)" + GroupFixtures.trailer([
            ["type": "tool_group", "count": 1, "failed": 0, "running": true, "label": "Ran a command",
             "items": [["label": launch, "kind": "shell", "state": "running"]]],
            ["type": "status", "elapsed": 192, "running_tasks": 1, "phase": "running"]
        ])
        let msg = Msg(id: "qa-gate-run", time: start, text: body, kind: .thinking)
        let blocks = FeedBlocks.of(msg, agent: .claude)
        let group: ToolGroup? = blocks.compactMap { if case .toolGroup(let g) = $0 { return g }; return nil }.first
        ok("fixture of() has tool group", group != nil)
        ok("fixture of() stamps startedAt", group?.startedAt != nil)
        let info = "n=\(group?.items.count ?? -1) labels=\(group?.items.map(\.label) ?? []) raw=\(group?.rawLabel ?? "nil") run=\(group?.running ?? false)"
        print("FIXTURE_DEBUG " + info)
        let lab = group?.items.first?.label ?? ""
        print("FIXTURE_EQ equal=\(lab == launch) labCount=\(lab.count) launchCount=\(launch.count)")
        if lab != launch {
            let a = Array(lab.unicodeScalars), b = Array(launch.unicodeScalars)
            let n = min(a.count, b.count)
            for i in 0..<n where a[i] != b[i] {
                print("FIXTURE_DIFF at \(i) lab=\(a[i].value) launch=\(b[i].value)")
                break
            }
        }
        ok("fixture label equals launch", lab == launch)
        ok("fixture isLaunch(lab)", isLaunch(lab))
        ok("fixture of() is launch", group.map { isLaunch(group: $0) } ?? false)
        let st = group.flatMap { state(group: $0, agent: .claude, msgs: [msg], now: Date(), bgLive: []) }
        ok("fixture state is running", { if case .running = st { return true }; return false }())
        return rows
    }
}

struct RegressionBanner: View {
    let state: RegressionGate.ViewState
    var open: Bool? = nil
    var body: some View {
        HStack(spacing: CT.stepIconGap) {
            if case .running = state {
                ProgressView()
                    .controlSize(.small)
                    .tint(CT.accent)
                    .frame(width: CT.stepIconSlot, height: 16)
            } else {
                Image(systemName: finishIcon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(finishColor)
                    .frame(width: CT.stepIconSlot, alignment: .center)
            }
            Text(RegressionGate.label(state))
                .font(CT.step)
                .foregroundStyle(titleColor)
                .lineLimit(1)
            if let open {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(CT.chevron).foregroundStyle(CT.dim)
            }
            Spacer(minLength: 0)
        }
        .accessibilityIdentifier("regressionBanner")
        .accessibilityLabel(Text(RegressionGate.label(state)))
    }
    private var titleColor: Color {
        if case .running = state { return CT.regressionRunning }
        return CT.regressionMeta
    }
    private var finishIcon: String {
        if case .finished(_, let o) = state { return (o?.passed ?? false) ? "checkmark.circle.fill" : "xmark.circle.fill" }
        return "checkmark.circle"
    }
    private var finishColor: Color {
        if case .finished(_, let o) = state { return (o?.passed ?? false) ? CT.toolOk : CT.toolFail }
        return CT.muted
    }
}

struct ToolGroupBlock: View {
    let group: ToolGroup
    var agent: Agent? = nil
    @ObservedObject private var store = Store.shared
    @Environment(\.bgTasks) private var bgTasks
    @State private var open = ["toolok","toolfail","filerefs","gaterun","gatedone"].contains(GroupFixtures.state ?? "")
    private var runningItem: ToolItem? { group.items.last(where: { $0.state == .running || $0.state == .queued }) }
    private var single: ToolItem? { group.count == 1 && group.items.count == 1 ? group.items[0] : nil }
    /// Claude iOS: a group with a call still in flight (or a background task it launched still running) is ">_ Running ›".
    private var isRunning: Bool { group.running || group.bgRunning || runningItem != nil }
    private var gateState: RegressionGate.ViewState? {
        let msgs = agent.map { store.msgs[$0] ?? [] } ?? []
        return RegressionGate.state(group: group, agent: agent, msgs: msgs, now: Date(), bgLive: bgTasks)
    }
    private var isSingleRegression: Bool { group.items.count == 1 && RegressionGate.isLaunch(group: group) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let gate = gateState, !isSingleRegression {
                // Mixed group: keep every other row as it is, and add one banner above.
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let live = RegressionGate.state(group: group, agent: agent, msgs: agent.map { store.msgs[$0] ?? [] } ?? [], now: ctx.date, bgLive: bgTasks) ?? gate
                    RegressionBanner(state: live)
                }
            }
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                if let gate = gateState, isSingleRegression {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let live = RegressionGate.state(group: group, agent: agent, msgs: agent.map { store.msgs[$0] ?? [] } ?? [], now: ctx.date, bgLive: bgTasks) ?? gate
                        RegressionBanner(state: live, open: open)
                    }
                    .contentShape(Rectangle())
                } else if isRunning {
                    HStack(spacing: CT.stepIconGap) {
                        ShellGlyph()
                        Text("Running").font(CT.step).foregroundStyle(CT.muted).lineLimit(1)
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(CT.chevron).foregroundStyle(CT.muted)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                } else if let one = single {
                    // Claude: ">_ Ran Read lease heartbeat code ›" / ">_ Background shell stopped … ›"
                    HStack(spacing: CT.stepIconGap) {
                        ShellGlyph()
                        Text(Self.singleTitle(one)).font(CT.step).foregroundStyle(CT.muted).lineLimit(1)
                        if group.failed > 0 {
                            Text("(\(group.failed) failed)").font(CT.step).foregroundStyle(CT.warn)
                            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(CT.warn)
                        }
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(CT.chevron).foregroundStyle(CT.muted)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                } else {
                    // Claude iOS: ☰-like list glyph for grouped "Ran N…"; >_ reserved for single/running shell.
                    StepRow(icon: .listMenu, title: group.label,
                            trailing: group.failed > 0 ? "(\(group.failed) failed)" : nil,
                            open: open, warn: group.failed > 0)
                }
            }.buttonStyle(.plain).disabled(group.items.isEmpty)
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(group.items.enumerated()), id: \.offset) { _, item in
                        ToolRowView(item: item)
                    }
                }.padding(.leading, 26)
            }
        }
        .padding(.top, CT.stepPadTop).padding(.bottom, CT.stepPadBottom).padding(.leading, CT.stepIndent)
        .accessibilityIdentifier("toolGroup")
    }
    /// Prefer a human "Ran <desc>" / keep Background shell wording; strip CLI glyph wrappers.
    static func singleTitle(_ item: ToolItem) -> String {
        var t = item.label
            .replacingOccurrences(of: #"^\*\*|\*\*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^\w+\((.*?)\)?(…)?$"#, with: "$1$2", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("background") { return t }
        if item.state == .running || item.state == .queued || t.lowercased().hasPrefix("running ") { return "Running" }
        if let d = item.desc { return "Ran " + d }
        if t.lowercased().hasPrefix("ran ") || t.lowercased().hasPrefix("read ") { return t.prefix(1).uppercased() + t.dropFirst() }
        if t.count > 72 { t = String(t.prefix(71)) + "…" }
        return "Ran " + t
    }
}

/// Per-tool row inspired by Claude Code AssistantToolUseMessage / ToolUseLoader (reimplemented in SwiftUI).
/// States: dim queued ●, blinking running, solid ok, warn/failed — optional muted result preview (≤5 lines).
struct ToolRowView: View {
    let item: ToolItem
    private static let previewLines = 5
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ToolStateDot(state: item.state)
                FileRefText(text: item.label)
                    .font(CT.stepDetail)
                    .foregroundStyle(labelColor)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let preview = Self.cappedDetail(item.detail) {
                FileRefText(text: preview)
                    .font(CT.meta)
                    .foregroundStyle(CT.dim)
                    .lineLimit(Self.previewLines)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 18)
                    .textSelection(.enabled)
            }
        }
        .accessibilityIdentifier("toolRow")
    }
    private var labelColor: Color {
        switch item.state {
        case .queued: return CT.dim
        case .running: return CT.muted
        case .ok: return CT.muted
        case .failed: return CT.toolFail
        }
    }
    /// Head/tail truncate like Codex TOOL_CALL_MAX_LINES (=5): keep first lines, ellipsis if longer.
    static func cappedDetail(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        let lines = t.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.count <= previewLines { return t }
        let head = lines.prefix(previewLines - 1)
        let omitted = lines.count - (previewLines - 1)
        return head.joined(separator: "\n") + "\n… (\(omitted) more lines)"
    }
}

/// Loader dot: queued = dim static; running = blink; ok = success tint; failed = warn/error tint.
struct ToolStateDot: View {
    let state: ToolItem.State
    var body: some View {
        Group {
            switch state {
            case .queued:
                Circle().fill(CT.dim).frame(width: 7, height: 7).opacity(0.55)
            case .running:
                TimelineView(.animation(minimumInterval: 1 / 8)) { ctx in
                    let on = Int(ctx.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                    Circle().fill(CT.accent).frame(width: 7, height: 7).opacity(on ? 1 : 0.2)
                }
            case .ok:
                Circle().fill(CT.toolOk).frame(width: 7, height: 7)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(CT.toolFail)
                    .frame(width: 10, height: 10)
            }
        }
        .frame(width: 10, alignment: .center)
        .accessibilityLabel(Text(state.rawValue))
    }
}

/// Running step: ">_ Running <step> ›".
struct RunningBlock: View {
    let step: String
    var body: some View {
        HStack(spacing: CT.stepIconGap) {
            ShellGlyph()
            Text("Running").font(CT.step).foregroundStyle(CT.muted).lineLimit(1)
            Image(systemName: "chevron.right").font(CT.chevron).foregroundStyle(CT.muted)
            Spacer(minLength: 0)
        }
        .padding(.top, CT.stepPadTop).padding(.bottom, CT.stepPadBottom).padding(.leading, CT.stepIndent)
    }
}

enum StepIcon {
    case system(String)
    case listMenu   // Claude ☰-like grouped commands glyph
}

struct ListMenuIcon: View {
    /// Three short rules with leading dots — closer to Claude iOS step-row list mark than SF `list.bullet.indent`.
    var body: some View {
        VStack(alignment: .leading, spacing: 2.2) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.2, height: 2.2)
                    Capsule().frame(width: 11, height: 1.4)
                }
            }
        }
        .foregroundStyle(CT.muted)
        .frame(width: 18, height: 14, alignment: .center)
    }
}

struct StepRow: View {
    let icon: StepIcon
    let title: String
    let trailing: String?
    var open = false
    var warn = false
    var body: some View {
        HStack(spacing: CT.stepIconGap) {
            Group {
                switch icon {
                case .system(let name):
                    Image(systemName: name).font(.system(size: 13, weight: .medium)).foregroundStyle(CT.muted)
                case .listMenu:
                    ListMenuIcon()
                }
            }
            .frame(width: 18, alignment: .center)
            Text(title).font(CT.step).foregroundStyle(CT.muted).lineLimit(1)
            if let trailing { Text(trailing).font(CT.step).foregroundStyle(warn ? CT.warn : CT.muted) }
            if warn { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(CT.warn) }
            Image(systemName: open ? "chevron.down" : "chevron.right").font(CT.chevron).foregroundStyle(CT.muted)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// Claude iOS shell mark: ">_" drawn as a chevron + underscore, muted, fixed slot so titles align.
struct ShellGlyph: View {
    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 1) {
            Image(systemName: "chevron.right").font(.system(size: CT.bodySize * 0.62, weight: .medium))
            Text("_").font(.system(size: CT.bodySize * 0.82, weight: .medium))
        }
        .foregroundStyle(CT.muted)
        .frame(width: CT.stepIconSlot, alignment: .leading)
    }
}

/// Status: orange animated dots + phase, elapsed, running tasks. Done turns: one muted line.
struct StatusBlock: View {
    let agent: Agent
    let start: Date
    let status: FeedStatus?
    let live: Bool
    var showName = false
    var body: some View {
        if live {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let secs = max(status?.elapsed ?? 0, Int(ctx.date.timeIntervalSince(start)))
                let phase = (status?.phase ?? "working").lowercased()
                // Claude iOS primary: orange dots + phase word only. Elapsed / running-task count stay muted secondary.
                let showLoudMeta = !(phase == "synthesizing" || phase == "synthesis" || phase == "working")
                HStack(spacing: 6) {
                    PulsingDots()
                    if showName { Text(agent.name).font(CT.agentLabel).foregroundStyle(agent.chatColor.opacity(0.55)) }
                    Text(Self.word(status?.phase)).font(CT.step).foregroundStyle(CT.accent)
                    if showLoudMeta {
                        Text("· " + Self.clock(secs)).font(CT.meta).foregroundStyle(CT.dim)
                        if let n = status?.runningTasks, n > 0 {
                            Text("· \(n) running task" + (n == 1 ? "" : "s")).font(CT.meta).foregroundStyle(CT.dim)
                        }
                    }
                    // Synthesizing/working: Claude iOS shows only orange dots + phase (no elapsed / running-task).
                    Spacer(minLength: 0)
                }
            }
            .accessibilityIdentifier("statusLine")
        } else {
            Text("Worked for " + Self.clock(status?.elapsed ?? 0)).font(CT.meta).foregroundStyle(CT.dim)
        }
    }
    static func word(_ phase: String?) -> String {
        switch (phase ?? "working").lowercased() {
        case "thinking", "thought": return "Thinking…"
        case "contemplating": return "Contemplating…"
        case "synthesizing", "synthesis": return "Synthesizing…"
        case "running": return "Running…"
        case "almost", "almost_done", "almost-done": return "almost done thinking…"
        case "done", "finished": return "Done"
        default: return "Synthesizing…"   // Claude app default mid-reply phase word
        }
    }
    static func clock(_ s: Int) -> String { s >= 60 ? "\(s / 60)m \(s % 60)s" : "\(max(1, s))s" }
}

struct PulsingDots: View {
    /// Claude iOS uses a small triangular cluster of three orange dots (not a flat HStack).
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 15)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let o: (Int) -> Double = { i in
                let p = (sin((t * 4) - Double(i) * 0.9) + 1) / 2
                return 0.35 + 0.65 * p
            }
            ZStack {
                Circle().fill(CT.accent).frame(width: 4.5, height: 4.5).opacity(o(0)).offset(x: 0, y: -4)
                Circle().fill(CT.accent).frame(width: 4.5, height: 4.5).opacity(o(1)).offset(x: -4, y: 3)
                Circle().fill(CT.accent).frame(width: 4.5, height: 4.5).opacity(o(2)).offset(x: 4, y: 3)
            }
            .frame(width: 16, height: 14)
        }
    }
}

/// Under the final reply: copy + share, and the time.
struct ReplyActions: View {
    let text: String
    let time: Date
    @ObservedObject private var replay = ReplayTTS.shared
    var body: some View {
        // Claude iOS: copy (two squares) + replay (play triangle), muted, no share / time.
        HStack(spacing: CT.replyIconGap) {
            Button { copyToClipboard(text) } label: {
                Image(systemName: "square.on.square").foregroundStyle(CT.muted)
            }.buttonStyle(.plain).help("Copy").tint(CT.muted)
                .accessibilityLabel("Copy")
            Button { ReplayTTS.shared.toggle(text) } label: {
                Image(systemName: replay.speaking == text ? "stop" : "play").foregroundStyle(CT.muted)
            }.buttonStyle(.plain).help("Read aloud").accessibilityLabel("Read aloud").tint(CT.muted)
            Spacer(minLength: 0)
        }
        .font(CT.icon)
        .padding(.top, CT.replyIconsTop).padding(.bottom, CT.replyIconsBottom)
    }
}

/// The text inside your bubble. Bubble squashed, text clipped at the edges (2026-11-02): the bubble used to be a MarkdownUI view whose
/// last paragraph margin (12 pt) was cancelled with a NEGATIVE bottom padding (-2). MarkdownUI does not add a bottom margin after the
/// last block, so the bubble came out ~12 pt too short and the last line sat on / past its bottom edge. Now the bubble height is
/// the text's own height plus equal padding on all sides, by construction: plain messages are one SwiftUI Text (inline markdown only,
/// line breaks kept) that can never be laid out shorter than its lines; messages with real block markdown (code fence, list,
/// heading, quote, table) still go through MarkdownUI, with the trailing margin switched off in the theme.
struct UserBubbleText: View {
    let text: String
    private var hasBlocks: Bool {
        text.contains("```") || text.contains("\n|") || text.range(of: #"(?m)^\s{0,3}(#{1,6}\s|[-*+]\s|\d+[.)]\s|>\s)"#, options: .regularExpression) != nil
    }
    var body: some View {
        if hasBlocks {
            Markdown(FileRefs.linkify(text))
                .markdownTheme(.claudeBubble)
                .markdownSoftBreakMode(.lineBreak)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let attr = (try? AttributedString(markdown: text, options: .init(allowsExtendedAttributes: true, interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(text)
            Text(attr)
                .font(CT.body).foregroundStyle(CT.fg)
                .lineSpacing(CT.bodySize * CT.lineSpacingEm)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }
}

/// Your message: gray rounded bubble on the right, same text size; delivery as a small muted line under it.
struct UserBubbleBlock: View {
    let msg: Msg
    let targets: [Agent]
    var showOriginal = false
    @ObservedObject var store = Store.shared
    @State private var selectingText: String?
    var body: some View {
        let shown = msg.thumb ? "👍" : (showOriginal ? msg.text : stripProject(msg.text))
        HStack(spacing: 0) {
            Spacer(minLength: CT.userLead)
            VStack(alignment: .trailing, spacing: 4) {
                if msg.hasImage { BubbleImage(msg: msg) }
                if !msg.isImageOnly {
                    UserBubbleText(text: shown)
                        .padding(.horizontal, CT.bubblePadH).padding(.vertical, CT.bubblePadV)
                        .background(CT.userBubble, in: RoundedRectangle(cornerRadius: CT.userBubbleRadius, style: .continuous))
                        .overlay(alignment: .bottomLeading) { TooEarlyMark(msg: msg) }
                        #if os(iOS)
                        .selectTextSheet($selectingText)
                        #endif
                        .contextMenu {
                            if msg.fromApp {
                                let cancellable = targets.compactMap { a -> (Msg, Agent)? in
                                    let mm = targets.count > 1 ? ((store.msgs(a, msg.project).last { $0.kind == .user && $0.fromApp && $0.text == msg.text && abs($0.time.timeIntervalSince(msg.time)) < 10 }) ?? msg) : msg
                                    return store.canCancel(mm, a) ? (mm, a) : nil
                                }
                                if !cancellable.isEmpty {
                                    Button(role: .destructive) {
                                        for (mm, a) in cancellable { store.cancelQueued(mm, a) }
                                    } label: { Label(cancellable.count == 1 ? "Cancel" : "Cancel queued", systemImage: "xmark.circle") }
                                }
                            }
                            Button { TextCopy.copy(shown) } label: { Label("Copy", systemImage: "doc.on.doc") }
                            #if os(iOS)
                            Button { selectingText = shown } label: { Label("Select Text", systemImage: "selection.pin.in.out") }
                            #endif
                            ShareLink(item: shown) { Label("Share", systemImage: "square.and.arrow.up") }
                            TooEarlyMenuItems(msg: msg, agents: targets.map(\.rawValue))
                            EnforcerMsgMenuItems(text: msg.text, agent: targets.count == 1 ? targets.first : nil)
                        }
                }
                HStack(spacing: 6) {
                    Text((msg.sender.map { "\($0) " } ?? "") + "→ " + targets.map(\.name).joined(separator: ", ")).foregroundStyle(CT.dim)
                    if msg.fromApp {
                        ForEach(targets) { a in
                            let mm = targets.count > 1 ? ((store.msgs(a, msg.project).last { $0.kind == .user && $0.fromApp && $0.text == msg.text && abs($0.time.timeIntervalSince(msg.time)) < 10 }) ?? msg) : msg
                            DeliveryLine(msg: mm, agent: a, claude: true)
                        }
                    } else {
                        Text(msg.time, style: .time).foregroundStyle(CT.dim)
                    }
                }
                .font(CT.meta)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// MARK: - Fixtures (simulator screenshots): --demo-group <state>
// Loads canned messages into the store instead of connecting to ntfy (no network, nothing published).

enum GroupFixtures {
    static var state: String? {
        guard let i = CommandLine.arguments.firstIndex(of: "--demo-group") else {
            return CommandLine.arguments.contains("--demo-files") ? "filerefs" : nil      // --demo-files: browser over the filerefs chat
        }
        return CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "all"
    }
    static let states = ["long", "bullets", "thinking", "toolok", "toolfail", "running", "status", "user", "real", "textsync", "all", "replytop", "replytop-done", "neverjump", "openjump", "sandwich", "mailcards", "filerefs", "gaterun", "gatedone", "voicecancel", "copytext"]
    /// Existing `--demo-group` fixtures force night colors off. Pass `--night` as well to snapshot the night palette.
    static var night: Bool { CommandLine.arguments.contains("--night") }

    /// textsync QA: real ntfy events (one JSON per line, as /json?poll=1 returns them), times shifted so the last is ~now.
    @MainActor static func loadNtfy(_ path: String) {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let evs = raw.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let last = evs.compactMap { $0["time"] as? Double }.max() ?? 0
        let shift = Date().timeIntervalSince1970 - 60 - last
        var out: [Agent: [Msg]] = [:]
        for (n, e) in evs.enumerated() {
            let tags = e["tags"] as? [String] ?? []
            let a: Agent = tags.contains("agent:codex") ? .codex : tags.contains("agent:grok") ? .grok : .claude
            let text = a == .codex ? stripCodexCitations(e["message"] as? String ?? "") : e["message"] as? String ?? ""
            let kind: Msg.Kind = tags.contains("from-you") || tags.contains("operator") ? .user : tags.contains("thinking") ? .thinking : .agent
            var m = Msg(id: "ts-\(n)", time: Date(timeIntervalSince1970: (e["time"] as? Double ?? last) + shift), text: text, kind: kind)
            m.interim = kind == .agent && tags.contains("interim")
            if kind == .agent && !m.interim { out[a, default: []].removeAll { $0.kind == .agent && $0.interim && $0.text == text } }
            out[a, default: []].append(m)
        }
        Store.shared.msgs = out
        #if DEBUG
        // order QA: ORDER_DUMP=<path> writes the built feed order (one row per item) so a full feed can be diffed, not just the visible screen.
        if let dump = ProcessInfo.processInfo.environment["ORDER_DUMP"] {
            let items = Item.build(Store.shared, agents: Store.shared.project(defaultProjectId).agentList, mail: true)
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            func line(_ m: Msg) -> String { f.string(from: m.time.addingTimeInterval(-shift)) + " " + String(stripBlocksTrailer(m.text).prefix(48)).replacingOccurrences(of: "\n", with: " ") }
            let rows = items.map { it -> String in
                switch it {
                case .msg(let m, let a): return "msg     \(a.rawValue) \(m.kind == .user ? "you" : m.interim ? "interim" : "final") " + line(m)
                case .thought(let l, _, let a): return "thought \(a.rawValue) n=\(l.count) " + line(l[0])
                case .live(let l, let a): return "live    \(a.rawValue) n=\(l.count) " + line(l[0])
                case .multi(let m, let a): return "multi   \(a.map(\.rawValue)) " + line(m)
                default: return "other   \(it.id)"
                }
            }
            try? rows.joined(separator: "\n").write(toFile: dump, atomically: true, encoding: .utf8)
        }
        #endif
    }

    static func trailer(_ blocks: [[String: Any]]) -> String {
        let d = try! JSONSerialization.data(withJSONObject: ["v": 1, "blocks": blocks], options: [.sortedKeys])
        let b = d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "\n\n\u{2063}\n\n" + blocksTrailerPrefix + b
    }

    @MainActor static func load(_ state: String) {
        if state == "textsync" {
            UserDefaults.standard.set(false, forKey: "showThinking")      // Satoshi's default: Show thinking OFF
            UserDefaults.standard.set("claude", forKey: "groupStyle")
            loadNtfy(ProcessInfo.processInfo.environment["TEXTSYNC_FEED"] ?? "/Users/USER/AgentsApp/tmp/textsync/feed.jsonl"); return
        }
        // 00:05 17 Nov: Grok's live Running row sat between his prompt to Claude and Claude's
        // already-published interim, so the chat looked like Claude was still only "Running".
        if state == "sandwich" {
            UserDefaults.standard.set(false, forKey: "showThinking")
            UserDefaults.standard.set("claude", forKey: "groupStyle")
            let now = Date()
            var out: [Agent: [Msg]] = [:]
            func put(_ a: Agent, _ kind: Msg.Kind, _ text: String, id: String, ago: TimeInterval, interim: Bool = false, fromApp: Bool = false) {
                var m = Msg(id: id, time: now.addingTimeInterval(-ago), text: text, kind: kind)
                m.interim = interim; m.fromApp = fromApp; m.project = defaultProjectId
                out[a, default: []].append(m)
            }
            put(.grok, .agent, "The mailed TIMED_GATE numbers match the result file.", id: "qa-sw-grok-interim", ago: 60, interim: true)
            put(.claude, .user, "Why you sitting idle when the preset planned from today isn't finished?", id: "qa-sw-user", ago: 50, fromApp: true)
            put(.grok, .thinking, "◆ Explored 1 file\n\n>_ Running" + trailer([
                ["type": "tool_group", "kind": "shell", "count": 1, "running": true, "label": "Running"],
                ["type": "status", "elapsed": 53, "running_tasks": 2, "phase": "running"]
            ]), id: "qa-sw-grok-live", ago: 40)
            put(.claude, .agent, "Presets aren't guaranteed against breaking yet. Three pieces of today's plan are still open, so I'm working on them now.", id: "qa-sw-claude-interim", ago: 30, interim: true)
            put(.claude, .thinking, "⏺ **Bash**(`grep CONFIG_OPTIONS`)" + trailer([
                ["type": "tool_group", "kind": "shell", "count": 1, "running": true, "label": "Running"],
                ["type": "status", "elapsed": 17, "running_tasks": 1, "phase": "running"]
            ]), id: "qa-sw-claude-live", ago: 20)
            Store.shared.msgs = out
            #if DEBUG
            if let dump = ProcessInfo.processInfo.environment["ORDER_DUMP"] {
                let items = Item.build(Store.shared, agents: Store.shared.project(defaultProjectId).agentList, mail: true)
                func tag(_ it: Item) -> String {
                    switch it {
                    case .msg(let m, let a): return "msg \(a.rawValue) \(m.kind == .user ? "you" : m.interim ? "interim" : "final") \(m.id)"
                    case .thought(let l, _, let a): return "thought \(a.rawValue) \(l[0].id)"
                    case .live(let l, let a): return "live \(a.rawValue) \(l[0].id)"
                    default: return "other \(it.id)"
                    }
                }
                try? items.map(tag).joined(separator: "\n").write(toFile: dump, atomically: true, encoding: .utf8)
            }
            #endif
            return
        }
        let now = Date()
        var n = 0
        func t(_ ago: TimeInterval) -> Date { now.addingTimeInterval(-ago) }
        var out: [Agent: [Msg]] = [:]
        func add(_ a: Agent, _ kind: Msg.Kind, _ text: String, ago: TimeInterval, interim: Bool = false, fromApp: Bool = false) {
            n += 1
            var m = Msg(id: "demo-\(n)", time: t(ago), text: text, kind: kind)
            m.interim = interim; m.fromApp = fromApp
            out[a, default: []].append(m)
        }
        let thinking = state == "thinking" || state == "toolok" || state == "toolfail" || state == "running" || state == "all"
        UserDefaults.standard.set(thinking, forKey: "showThinking")
        UserDefaults.standard.set("claude", forKey: "groupStyle")

        let longReply = """
        ## What changed

        The publisher now keeps the structure it used to throw away. Each activity message still carries the old flattened text, so older builds keep working, and a typed trailer is appended at the end.

        **Why it matters.** The app no longer guesses from glyphs. A failed tool result is marked where the transcript says `is_error: true`, and a step stays *running* until its result arrives.

        ```python
        def strip_blocks_trailer(text):
            i = text.find(BLOCK_SEP + BLOCKS_PREFIX)
            return text[:i] if i >= 0 else text
        ```

        Nothing restarts by itself. The publisher picks this up on its next start.
        """
        let bullets = """
        Found it. Three things were off:

        - **Throttle.** Grok republished the whole turn every `8s`, so the app saw growing copies.
        - **Failures.** `tool_call_update` with `status: "failed"` was dropped, so nothing showed as failed.
        - **Running.** No pending-call tracking, so a long `pytest` looked idle.

        Fixed all three in `thinking_publish.py`; the old fields are unchanged.
        """
        func activity(_ flat: String, _ blocks: [[String: Any]]) -> String { flat + trailer(blocks) }

        switch state {
        case "long":
            add(.claude, .user, "What did you change in the publisher?", ago: 200, fromApp: false)
            add(.claude, .agent, longReply, ago: 120)
        case "bullets":
            add(.grok, .user, "Why were Grok steps tripled?", ago: 200)
            add(.grok, .agent, bullets, ago: 100)
        case "thinking":
            add(.claude, .user, "Is the 4 KB limit a problem?", ago: 300)
            add(.claude, .thinking, activity("✻ The trailer is base64 JSON, roughly a third larger than raw…", [
                ["type": "thinking", "text": "The trailer is base64 JSON, roughly a third larger than raw. Worst case is a long tool group; drop items first, then shorten thinking.", "chars": 412],
                ["type": "status", "elapsed": 14, "running_tasks": 0, "phase": "done"]]), ago: 240)
            add(.claude, .agent, "No. The trailer is trimmed to fit: step lists go first, then the thinking preview. If it still doesn't fit, it's left off and the app falls back to the old text.", ago: 230)
        case "toolok":
            add(.codex, .user, "Run the parser tests.", ago: 300)
            add(.codex, .thinking, activity("$ pytest tests/test_parse.py\n\n\u{2063}\n\n└ 12 passed", [
                ["type": "tool_group", "count": 6, "failed": 0, "running": false, "label": "Ran 4 commands, read 2 files",
                 "items": [
                    ["label": "pytest tests/test_parse.py", "kind": "shell", "state": "ok", "detail": "12 passed in 0.41s"],
                    ["label": "pytest tests/test_assemble.py", "kind": "shell", "state": "ok", "detail": "12 passed in 0.38s"],
                    ["label": "Read thinking_publish.py", "kind": "read", "state": "ok"],
                    ["label": "Read Store.swift", "kind": "read", "state": "ok"],
                    ["label": "python -m py_compile thinking_publish.py", "kind": "shell", "state": "ok"],
                    ["label": "git diff --stat", "kind": "shell", "state": "ok", "detail": " thinking_publish.py | 24 ++++++++++++++----------\n 1 file changed, 14 insertions(+), 10 deletions(-)"]
                 ]],
                ["type": "status", "elapsed": 102, "running_tasks": 0, "phase": "done"]]), ago: 200)
            add(.codex, .agent, "All **24** tests pass. The old body is byte-identical with and without the trailer on the last 400 lines of each transcript.", ago: 190)
        case "toolfail":
            add(.claude, .user, "Build the iOS target.", ago: 300)
            add(.claude, .thinking, activity("⏺ Ran 6 shell commands", [
                ["type": "thinking", "text": "Build first, then fix whatever fails.", "chars": 38],
                ["type": "tool_group", "count": 6, "failed": 2, "running": false, "label": "Ran 6 commands",
                 "items": [
                    ["label": "xcodegen generate", "kind": "shell", "state": "ok"],
                    ["label": "xcodebuild -scheme AgentsiOS build", "kind": "shell", "state": "failed",
                     "detail": "error: 'ToolbarSpacer' is only available in iOS 26 or newer\n** BUILD FAILED **"],
                    ["label": "xcodebuild -scheme AgentsMac build", "kind": "shell", "state": "failed",
                     "detail": "error: 'ToolbarSpacer' is only available in macOS 26 or newer\n** BUILD FAILED **"],
                    ["label": "grep -n ToolbarSpacer Views.swift", "kind": "shell", "state": "ok", "detail": "412: ToolbarSpacer(.fixed)"],
                    ["label": "xcodebuild -scheme AgentsiOS build", "kind": "shell", "state": "ok", "detail": "** BUILD SUCCEEDED **"],
                    ["label": "xcrun simctl boot 'iPhone 17 Pro'", "kind": "shell", "state": "ok"]
                 ]],
                ["type": "status", "elapsed": 181, "running_tasks": 0, "phase": "done"]]), ago: 200)
            add(.claude, .agent, "Two builds failed on a missing availability check for `ToolbarSpacer`. Added `if #available(iOS 26, *)` and both targets build.", ago: 190)
        case "running":
            add(.claude, .user, "Watch the training run and tell me when it finishes.", ago: 240)
            add(.claude, .agent, "Starting the run now; I'll keep an eye on the log.", ago: 200, interim: true)
            add(.claude, .thinking, activity("⏺ Ran 3 shell commands", [
                ["type": "thinking", "text": "Tail the log in the background and poll it.", "chars": 44],
                ["type": "tool_group", "count": 3, "failed": 0, "running": true, "label": "Ran 3 commands",
                 "items": [
                    ["label": "nvidia-smi", "kind": "shell", "state": "ok", "detail": "GPU 0: 78% | 22140 MiB"],
                    ["label": "python train.py --resume &", "kind": "shell", "state": "ok"],
                    ["label": "tail -f logs/train.log", "kind": "shell", "state": "running",
                     "detail": "epoch 12 loss=0.42\nepoch 13 loss=0.39\n…"]
                 ]],
                ["type": "running", "step": "tail -f logs/train.log"],
                ["type": "status", "elapsed": 181, "running_tasks": 1, "phase": "running"]]), ago: 20)
        case "gaterun":
            // Running regression-gate.py, started ~3m 12s ago so the live timer is obvious in screenshots.
            add(.claude, .user, "Let me know when the regression test finishes.", ago: 240)
            add(.claude, .thinking, activity("⏺ **Bash**(`cd \"/path/to/project\"; C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression_gate.py run`)", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": true, "label": "Ran a command",
                 "items": [[
                    "label": "Bash(cd \"/path/to/project\"; C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression_gate.py run)",
                    "kind": "shell", "state": "running"
                 ]]],
                ["type": "status", "elapsed": 192, "running_tasks": 1, "phase": "running"]]), ago: 192)
        case "gatedone":
            // Finished run: launch 4m 05s before the result, mixed pass/fail.
            add(.claude, .user, "Let me know when the regression test finishes.", ago: 400)
            add(.claude, .thinking, activity("⏺ **Bash**(`cd \"/path/to/project\"; C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression_gate.py run`)", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": false, "label": "Ran a command",
                 "items": [[
                    "label": "Bash(cd \"/path/to/project\"; C:/Users/USER/miniconda3/envs/agents/python.exe scripts/regression_gate.py run)",
                    "kind": "shell", "state": "ok",
                    "detail": "rc=1\n[regression-gate] case case_b: FAIL wall X s > Y s\n[regression-gate] case case_a: PASS \n[regression-gate] case contracts: FAIL scripts/reflib_regression.py rc=1\n[regression-gate] case preset_append: PASS \n[regression-gate] case late_start_track: PASS \n[regression-gate] case old_generation_forecast: PASS \n[regression-gate] case small_pool: PASS \n[regression-gate] case stop_check_prefix: PASS \n[regression-gate] case stream_pending_split: PASS "
                 ]]],
                ["type": "status", "elapsed": 245, "running_tasks": 0, "phase": "done"]]), ago: 305)
            add(.claude, .thinking, activity("⎿ output\n```\nrc=1\n[regression-gate] case case_b: FAIL wall X s > Y s\n[regression-gate] case case_a: PASS \n[regression-gate] case contracts: FAIL scripts/reflib_regression.py rc=1\n[regression-gate] case preset_append: PASS \n[regression-gate] case late_start_track: PASS \n[regression-gate] case old_generation_forecast: PASS \n[regression-gate] case small_pool: PASS \n[regression-gate] case stop_check_prefix: PASS \n[regression-gate] case stream_pending_split: PASS \n.agents/proofs/regression_gate/20261124T100212Z_a8705d7d1aed/\n\n[exited with code 0]\n```", [
                ["type": "status", "elapsed": 2, "running_tasks": 0, "phase": "working"]]), ago: 60)
            add(.claude, .agent, "The full gate finished. TIMED_GATE and contracts failed; the other seven cases passed.", ago: 50)
        case "status":
            add(.grok, .user, "Check the mail queue.", ago: 150)
            add(.grok, .thinking, activity("◆ Thought for 4s", [
                ["type": "thinking", "text": "Read the pending file first.", "chars": 28],
                ["type": "status", "elapsed": 102, "running_tasks": 1, "phase": "running"]]), ago: 10)
        case "real":
            // Real Project Session shape for QA vs claude_1028.png.
            // Typed trailers (publisher live). Show thinking OFF must still show step rows.
            add(.claude, .user, "yeah, measure the lease heartbeat and cold gate.", ago: 600, fromApp: false)
            add(.claude, .thinking, activity("⏺ **Bash**(`py-spy` wall sample)", [
                ["type": "tool_group", "count": 2, "failed": 0, "running": false, "label": "Ran 2 commands",
                 "items": [["label": "py-spy wall sample", "kind": "shell", "state": "ok"],
                           ["label": "identity check", "kind": "shell", "state": "ok"]]],
                ["type": "status", "elapsed": 40, "running_tasks": 0, "phase": "working"],
            ]), ago: 520)
            add(.claude, .agent, "Running the TIMED_GATE-5 cold gate now: the stopped-preset fix needs its identity check anyway, and this run will give us the per-job host timeline with the new core counters.", ago: 500, interim: true)
            add(.claude, .thinking, activity("⏺ **Bash**(`cold TIMED_GATE-5`)", [
                ["type": "tool_group", "count": 4, "failed": 0, "running": false, "label": "Ran 4 commands, used a tool",
                 "items": [["label": "cold TIMED_GATE-5", "kind": "shell", "state": "ok"],
                           ["label": "py-spy record 150s", "kind": "shell", "state": "ok"],
                           ["label": "log identity PASS", "kind": "shell", "state": "ok"],
                           ["label": "core counters", "kind": "tool", "state": "ok"]]],
                ["type": "status", "elapsed": 90, "running_tasks": 0, "phase": "working"],
            ]), ago: 450)
            add(.claude, .agent, "Identity PASS. The cold TIMED_GATE-5 wall was 90.1 s, inside the usual run-to-run noise. Logging it, then running the profiling run: py-spy wall sampling across all workers.", ago: 430, interim: true)
            add(.claude, .thinking, activity("● Monitor event: Background shell stopped Lease folder content…", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": false, "label": "Ran a command",
                 "items": [["label": "Background shell stopped Lease folder content…", "kind": "shell", "state": "ok"]]],
                ["type": "status", "elapsed": 120, "running_tasks": 0, "phase": "working"],
            ]), ago: 380)
            add(.claude, .thinking, activity("⏺ **Bash**(`checkout_period_card`)", [
                ["type": "tool_group", "count": 3, "failed": 0, "running": false, "label": "Ran 3 commands",
                 "items": [["label": "sed checkout_period_card", "kind": "shell", "state": "ok"],
                           ["label": "ls leases", "kind": "shell", "state": "ok"],
                           ["label": "grep lease heartbeat", "kind": "shell", "state": "ok"]]],
            ]), ago: 360)
            add(.claude, .agent, "28 thread-seconds go to `checkout_period_card` alone. Reading it:", ago: 340, interim: true)
            add(.claude, .thinking, activity("⏺ **Read**(`lease heartbeat code`)", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": false, "label": "Read a file",
                 "items": [["label": "Ran Read lease heartbeat code", "kind": "read", "state": "ok"]]],
                ["type": "status", "elapsed": 180, "running_tasks": 0, "phase": "working"],
            ]), ago: 300)
            add(.claude, .agent, "Lease heartbeat threads show up a lot (`_run`, `_gpu_occupancy_metadata`, `heartbeat`). Reading them:", ago: 280, interim: true)
            add(.claude, .thinking, activity("⏺ **Bash**(`cold TIMED_GATE-5 gate`)", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": true, "label": "Ran a command",
                 "items": [["label": "cold TIMED_GATE-5 gate", "kind": "shell", "state": "running"]]],
                ["type": "status", "elapsed": 39, "running_tasks": 1, "phase": "synthesizing"],
            ]), ago: 5)
            // No interim after this — leaves a .live turn so status + "Queue for after this turn…" render.
        case "filerefs":
            // 2026-11-19: every way an agent mentions a file. Each one is a link (CT.link) that opens FileViewer.
            UserDefaults.standard.set(false, forKey: "showThinking")
            add(.claude, .user, "Where did you write up the idle GPUs? Send me the open items too.", ago: 900)
            add(.claude, .thinking, activity("⏺ Read 3 files", [
                ["type": "tool_group", "count": 3, "failed": 0, "running": false, "label": "Read 3 files",
                 "items": [
                    ["label": "Read docs/GPUsRIdle.md", "kind": "read", "state": "ok"],
                    ["label": "Read docs/OPEN_ITEMS.md", "kind": "read", "state": "ok", "detail": "116 lines"],
                    ["label": "rg -n idle scripts/agents/thinking_publish.py", "kind": "shell", "state": "ok", "detail": "scripts/agents/thinking_publish.py:1024: def post_ack(agent, text, state, via, busy=None):"]
                 ]],
                ["type": "status", "elapsed": 12, "running_tasks": 0, "phase": "done"]]), ago: 860)
            add(.claude, .agent, "It's in GPUsRIdle.md. The open items are in `docs/OPEN_ITEMS.md`; item 4 is at OPEN_ITEMS.md:17. The mail to Codex is /path/to/project\\agent_mail\\20261119T060000Z_claude_codex.md, and known_issues #358 is still open.", ago: 840)
            add(.codex, .agent, """
            Patched two files:

            - `scripts/agents/thinking_publish.py` (the 4 KB trailer cap)
            - D:\\gate_bench\\feedwatch\\config.json for the new lag limit

            ```
            python -m py_compile scripts/agents/thinking_publish.py
            type D:\\gate_bench\\dashboard\\feed_health.json
            ```

            Shot: `tmp/files-preview/day.png`. Version 3.12 of ntfy.sh is unaffected.
            """, ago: 600)
            add(.grok, .agent, "Compared results.csv with AGENTS.md. Docs: https://example.com/guide/README.md", ago: 300)
        case "user":
            add(.claude, .user, "Short one.", ago: 600)
            add(.claude, .agent, "Got it.", ago: 590)
            add(.claude, .user, "A longer message that wraps over several lines, so the bubble reaches its maximum width and the text keeps the same size as the replies.", ago: 300)
            add(.grok, .user, "Queued while Grok is busy.", ago: 20, fromApp: true)
            add(.codex, .user, "is threre a reaons you sotpped workign", ago: 15, fromApp: true)
            add(.claude, .user, "Two paragraphs.\n\nSecond one with `inline code` and **bold**.", ago: 12)
            add(.claude, .user, "Please try:\n- first thing\n- second thing\n\n```\nrun --all\n```", ago: 10)
            add(.claude, .user, "ok", ago: 8)
        case "replytop", "replytop-done":
            // replytop (2026-11-16): history ending on his message so a live long reply can arrive while he is following.
            // replytop-done already includes the long reply (opens at the bottom — the old follow behaviour).
            add(.claude, .user, "What did you change in the publisher?", ago: 400, fromApp: false)
            add(.claude, .agent, longReply, ago: 320)
            add(.claude, .user, "Can you walk me through how Project Session's lease heartbeat and cold gate work, in detail?", ago: 20, fromApp: true)
            if state == "replytop-done" { add(.claude, .agent, Self.replyTopLong, ago: 5) }
        case "openjump":
            // Open from home onto a Grok reply with a Running row just below, slightly above the bottom (the 1:52 PM video).
            UserDefaults.standard.set(true, forKey: "showThinking")
            add(.claude, .user, "What's the migration plan and does the batch search use the worker lane?", ago: 400, fromApp: true)
            add(.claude, .agent, "Alerts: any failure, or the drive dying.\n\nI'm still waiting on Grok's plan reply and on your call about the track-record screen.", ago: 240)
            add(.grok, .agent, "QA-OPEN-GROK: The migration is already in the worker lane. I'll send Claude that plan, including the addendum, as one reply.\n\nSent mail_openjump to Claude: the exact migration is the existing per-batch worker lane, and the batch search does not use it.\n\n" + Self.replyTopLong, ago: 30)
            add(.grok, .thinking, activity("QA-OPEN-RUN\n\n>_ Running", [
                ["type": "tool_group", "count": 2, "failed": 0, "running": true, "label": "Ran a command",
                 "items": [
                    ["label": "cd project; awk plan", "kind": "shell", "state": "ok"],
                    ["label": "score overlap", "kind": "shell", "state": "running"]
                 ]],
                ["type": "status", "elapsed": 18, "running_tasks": 1, "phase": "running"]
            ]), ago: 8)
        case "neverjump":
            // neverjump (2026-11-16): >144 short rows so the window can slide, plus known rows to rest on / mutate
            // while he is reading (not at the exact bottom).
            UserDefaults.standard.set(true, forKey: "showThinking")
            for i in 0..<160 {
                let a: Agent = [.claude, .codex, .grok][i % 3]
                let kind: Msg.Kind = i % 7 == 0 ? .user : .agent
                let text = i == 80 ? "QA-READ-MID: a mid-feed Claude reply he can rest on." : "History \(i + 1). Short row so the window can slide past 144."
                add(a, kind, text, ago: TimeInterval(4000 - i * 20), fromApp: kind == .user)
            }
            add(.grok, .agent, "QA-GROK-SNAP: initial Grok snapshot body. A later replace must not move the row he is reading.", ago: 40)
            add(.claude, .thinking, activity("QA-TOOL-ROW\n\n⏺ Ran a command", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": false, "label": "Ran a command",
                 "items": [["label": "ls -la", "kind": "shell", "state": "ok", "detail": "ok"]]],
                ["type": "status", "elapsed": 4, "running_tasks": 0, "phase": "done"]
            ]), ago: 30)
            add(.claude, .agent, "QA-NEAR-TAIL: a short reply just above the last message.", ago: 16)
            add(.claude, .user, "QA-USER: his last question.", ago: 12, fromApp: true)
            add(.claude, .agent, "QA-TALL-LAST:\n\n" + Self.replyTopLong, ago: 5)
        case "mailcards":
            // Night QA: every agent pair × delivered / not-picked-up / queued, so mail-card tokens can be scanned.
            UserDefaults.standard.set(false, forKey: "showThinking")
            add(.claude, .user, "Show the agent-to-agent mail queue.", ago: 2400, fromApp: true)
            let pairs: [(String, String)] = [
                ("claude", "codex"), ("claude", "grok"),
                ("codex", "claude"), ("codex", "grok"),
                ("grok", "claude"), ("grok", "codex"),
            ]
            func mailBody(_ from: String, _ to: String, _ req: String, _ preview: String) -> String {
                "To: \(to)\nFrom: \(from)\nRequest: \(req)\n\n\(preview)"
            }
            var bag: [String: MailInfo] = [:]
            for (i, pair) in pairs.enumerated() {
                let (from, to) = pair
                let created = t(36 * 60 - TimeInterval(i) * 40)
                let file = "20261118T120000Z_\(from)_\(to)_delivered.md"
                bag[file] = MailInfo(file: file, from: from, to: to, created: created,
                                     picked: created.addingTimeInterval(60), via: "transcript",
                                     body: mailBody(from, to, "status_update",
                                                    "The TIMED_GATE numbers match the result file. The migration stays in the worker lane and the batch search does not use it."))
            }
            for (i, pair) in pairs.enumerated() {
                let (from, to) = pair
                let created = t(20 * 60 - TimeInterval(i) * 30)
                let file = "20261118T121000Z_\(from)_\(to)_failed.md"
                bag[file] = MailInfo(file: file, from: from, to: to, created: created,
                                     picked: nil, via: "ntfy",
                                     body: mailBody(from, to, "blocked_on_review",
                                                    "Still waiting on a review of the lease heartbeat numbers. The cold gate is ready but I have not sent it."))
            }
            let queuedAges: [TimeInterval] = [240, 180, 120, 80, 45, 27]
            for (i, pair) in pairs.enumerated() {
                let (from, to) = pair
                let created = t(queuedAges[i])
                let file = "20261118T122000Z_\(from)_\(to)_queued.md"
                bag[file] = MailInfo(file: file, from: from, to: to, created: created,
                                     picked: nil, via: "ntfy",
                                     body: mailBody(from, to, "follow_up",
                                                    "Please take the next step on the worker lane plan when you are free. I will stay on the heartbeat watch."))
            }
            Store.shared.mails = bag
        case "copytext":
            // Long-press / Select Text: a turn with a tool row and a text block (no ReplyActions, TextBlock's own menu), then a final reply, and your bubble.
            add(.claude, .user, "What did you change in the publisher?", ago: 300, fromApp: false)
            add(.claude, .thinking, activity("⏺ Ran 1 shell command", [
                ["type": "tool_group", "count": 1, "failed": 0, "running": false, "label": "Ran 1 command",
                 "items": [["label": "git diff --stat", "kind": "shell", "state": "ok", "detail": "publisher.py | 14 +++++---"]]],
                ["type": "text", "text": "The publisher now keeps the structure it used to throw away. **Why it matters:** the app no longer guesses from glyphs, so a failed tool result is marked where the transcript says `is_error: true`. Hold this paragraph and pick Select Text to choose any range, or Copy for all of it."],
                ["type": "status", "elapsed": 22, "running_tasks": 0, "phase": "done"]]), ago: 280)
            add(.claude, .agent, longReply, ago: 120)
        case "voicecancel":
            // Composer is in a fake recording state (no mic). Used for cancel/send button screenshots.
            add(.claude, .user, "Checking the gate results.", ago: 90, fromApp: true)
            add(.claude, .agent, "The latest run is on the Results page.", ago: 40)
        default: // all three agents interleaved
            add(.claude, .user, "Status of everyone, please.", ago: 900)
            add(.claude, .thinking, activity("⏺ Ran 2 shell commands", [
                ["type": "tool_group", "count": 2, "failed": 0, "running": false, "label": "Ran 2 commands",
                 "items": [
                    "git status",
                    ["label": "tail -n 50 logs/host.log", "kind": "shell", "state": "ok", "detail": "host ok; inject delivered 12/12"]
                 ]],
                ["type": "status", "elapsed": 31, "running_tasks": 0, "phase": "done"]]), ago: 860)
            add(.claude, .agent, "Host is healthy. **TTY inject** delivered every prompt in the last hour; nothing queued.", ago: 850)
            // Legacy Codex activity (no trailer): mapped through the same renderer.
            add(.codex, .thinking, "$ rg -n \"BLOCK_SEP\" scripts/agents\n\n\u{2063}\n\n└ 6 matches\n\n\u{2063}\n\n• Failed (exit 1) pytest -q", ago: 700)
            add(.codex, .agent, "Codex here: one flaky test (`test_quota_guard`), rerun passes. Nothing else to report.", ago: 690)
            add(.grok, .agent, bullets, ago: 400)
            add(.grok, .user, "Thanks. Grok, keep going on the dedupe.", ago: 120, fromApp: false)
            add(.grok, .thinking, activity("◆ Thought for 3s", [
                ["type": "thinking", "text": "Compare bodies without the trailer.", "chars": 35],
                ["type": "tool_group", "count": 1, "failed": 0, "running": true, "label": "Edited a file",
                 "items": [["label": "Update(thinking_publish.py) +6 −2", "kind": "edit", "state": "running"]]],
                ["type": "status", "elapsed": 61, "running_tasks": 1, "phase": "running"]]), ago: 15)
        }
        Store.shared.msgs = out
        if state == "voicecancel" {
            Voice.shared.qaShowRecording(agent: .claude, from: .group(defaultProjectId), all: Agent.allCases, text: "This is a test voice message")
        }
    }

    /// A long Claude-style reply that does not fit on an iPhone screen (for live follow-to-top QA).
    static let replyTopLong = """
    ## Lease heartbeat

    Project Session holds a lease on the run so a second worker cannot start the same preset mid-job. The heartbeat is a short write to the lease file every few seconds: if it stops, the lease expires and a cold worker may take over.

    The interval is 8 seconds. A beat that lands more than 24 seconds late is treated as a missed heartbeat, not a shutdown. Two missed beats in a row mark the lease stale. That is the same rule the host uses in `lease.py`, and it has been stable across the last three train releases.

    Why not a tighter window? The filesystem on the training box can stall for a short burst when many workers flush checkpoints at once. A 24-second grace absorbs that without letting a truly dead worker keep the lock.

    ## Cold gate

    The cold gate is the check a new worker runs before it claims a stale lease. It is deliberately boring:

    1. Read the lease file and the last heartbeat timestamp.
    2. Confirm no process still holds the PID in the lease (or that the PID is gone).
    3. Identity check: the worker's preset hash and the host's core counters must match the run that owned the lease.
    4. Only then rewrite the lease with the new PID and start the preset.

    If step 3 fails, the worker does not steal the lease. It logs `identity FAIL` and exits. That is what kept the TIMED_GATE-5 incident from restarting under the wrong build.

    ## Heartbeat vs gate

    The heartbeat is a liveness signal from a running worker. The cold gate is a safety check for a worker that wants to start. They share the lease file, but they are not the same path, and a bug in one should not silently change the other.

    A missed heartbeat only makes the lease *eligible* for takeover. The cold gate still has to pass. That two-step design is why a flaky disk stall does not immediately relaunch the preset.

    ## What I measured

    On the last TIMED_GATE-5 cold run the gate itself was 90.1 s of wall time, which is inside the usual noise. The identity check passed. The py-spy sample across workers did not show the heartbeat thread blocked; the stall we saw earlier was in checkpoint flush, not in the lease writer.

    I would not tighten the 24-second grace based on that run. If anything, I would add a metric for "beats late but not stale" so we can see filesystem hiccups without changing the takeover rule.

    ## Practical rule of thumb

    If you are watching a live run and the heartbeat line goes quiet, wait for two missed beats and an `identity PASS` in the next worker's log before you assume a takeover happened. A single late beat is almost always a flush stall, and the original worker will keep going.

    ```python
    def lease_is_stale(beat_at, now, grace=24, misses=2):
        late = now - beat_at
        return late > grace * misses
    ```

    That is the whole policy: grace for a stall, a second miss to be sure, then the cold gate decides whether a new worker may start.
    """

    /// QA: append (or grow) a live reply while he is following, used by --qa-replytop.
    @MainActor static func injectReplyTop(mode: String) {
        func put(_ a: Agent, _ text: String, id: String, interim: Bool = false) {
            var m = Msg(id: id, time: Date(), text: text, kind: .agent)
            m.interim = interim
            var arr = Store.shared.msgs[a] ?? []
            if let i = arr.firstIndex(where: { $0.id == id }) { arr[i] = m } else { arr.append(m) }
            Store.shared.msgs[a] = arr
        }
        switch mode {
        case "short":
            put(.claude, "Lease grace is 24 seconds; two missed beats mark it stale.", id: "qa-replytop-short")
        case "multi":
            put(.claude, replyTopLong, id: "qa-replytop-claude")
        case "multi-2":
            put(.codex, "Codex here — I agree on the 24s grace. I would also log late-but-not-stale beats so a flush stall is visible without changing takeover.\n\n" + replyTopLong, id: "qa-replytop-codex")
        case "stream", "stream-start":
            put(.claude, "## Lease heartbeat\n\nProject Session holds a lease on the run so a second worker cannot start the same preset mid-job.", id: "qa-replytop-stream", interim: true)
        default:
            put(.claude, replyTopLong, id: "qa-replytop-long")
        }
        NSLog("[ReplyTop] injected mode=%@", mode)
    }

    @MainActor static func growReplyTop(step: Int) {
        let parts = replyTopLong.split(separator: "\n\n", omittingEmptySubsequences: false).map(String.init)
        let n = min(parts.count, max(2, step))
        let text = parts.prefix(n).joined(separator: "\n\n")
        var arr = Store.shared.msgs[.claude] ?? []
        if let i = arr.firstIndex(where: { $0.id == "qa-replytop-stream" }) {
            let old = arr[i]
            var m = Msg(id: old.id, time: old.time, text: text, kind: old.kind)
            m.project = old.project; m.interim = n < parts.count
            arr[i] = m
            Store.shared.msgs[.claude] = arr
            NSLog("[ReplyTop] stream step=%d chars=%d", step, text.count)
        }
    }
    /// nojump (2026-12-01): hammer the feed the way a live group chat does — new rows from every
    /// agent, streaming growth, status flips, expanding tool rows, top-of-feed inserts, 12 h trimming,
    /// and a fake image-size settle — while he is parked mid-history. Used by --qa-hammer.
    #if os(iOS)
    @MainActor private static let hammerImage = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 90)).pngData { context in
        UIColor.systemTeal.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 90))
    }
    #endif

    @MainActor static func injectHammer(tick: Int, readId: String? = nil) {
        func put(_ a: Agent, _ text: String, id: String, kind: Msg.Kind = .agent, interim: Bool = false, failed: Bool = false, time: Date? = nil) {
            var arr = Store.shared.msgs[a] ?? []
            let index = arr.firstIndex(where: { $0.id == id })
            var m = Msg(id: id, time: time ?? index.map { arr[$0].time } ?? Date(), text: text, kind: kind)
            m.interim = interim
            m.failed = failed
            if let index { arr[index] = m } else { arr.append(m) }
            arr.sort { $0.time < $1.time }
            Store.shared.msgs[a] = arr
        }
        func rewrite(id: String? = nil, contains: String? = nil, text: String? = nil, interim: Bool? = nil, failed: Bool? = nil) {
            for a in Agent.allCases {
                var arr = Store.shared.msgs[a] ?? []
                let i: Int? = {
                    if let id, let j = arr.firstIndex(where: { $0.id == id }) { return j }
                    if let contains, let j = arr.firstIndex(where: { $0.text.contains(contains) }) { return j }
                    return nil
                }()
                guard let i else { continue }
                let old = arr[i]
                var m = Msg(id: old.id, time: old.time, text: text ?? old.text, kind: old.kind)
                m.project = old.project
                m.interim = interim ?? old.interim
                m.failed = failed ?? old.failed
                m.fromApp = old.fromApp
                m.imageURL = old.imageURL
                arr[i] = m
                Store.shared.msgs[a] = arr
                return
            }
        }
        let agents: [Agent] = [.claude, .codex, .grok]
        let a = agents[tick % agents.count]
        switch tick % 9 {
        case 0, 1:
            put(a, "QA-HAMMER-NEW #\(tick): \(a.name) replied while you were reading. This row must land below and not move the one on screen.\n\nA short body so the list actually inserts a cell.", id: "qa-hammer-new-\(tick)")
        case 2:
            let sid = "qa-hammer-stream-\(a.rawValue)"
            if let arr = Store.shared.msgs[a], arr.contains(where: { $0.id == sid }) {
                rewrite(id: sid, text: "QA-HAMMER-STREAM continues (tick \(tick)).\n\n" + String(repeating: "More streaming prose that grows the cell below the reading row.\n", count: (tick % 12) + 2), interim: true)
            } else {
                put(a, "QA-HAMMER-STREAM start.\n\nA live reply growing under the fold.", id: sid, interim: true)
            }
        case 3:
            // Flip a hammer-sent (or any fromApp) user bubble between failed and delivered.
            var flipped = false
            for ag in Agent.allCases {
                var arr = Store.shared.msgs[ag] ?? []
                if let i = arr.firstIndex(where: { $0.kind == .user && $0.fromApp }) {
                    var m = arr[i]
                    m.failed = !m.failed
                    arr[i] = m
                    Store.shared.msgs[ag] = arr
                    flipped = true
                    break
                }
            }
            if !flipped {
                var m = Msg(id: "qa-hammer-user", time: Date().addingTimeInterval(-30), text: "QA-HAMMER-USER: a send whose delivery status flips.", kind: .user)
                m.fromApp = true
                m.failed = true
                var arr = Store.shared.msgs[.claude] ?? []
                if let i = arr.firstIndex(where: { $0.id == m.id }) { arr[i] = m } else { arr.append(m) }
                Store.shared.msgs[.claude] = arr
            }
        case 4:
            put(.codex, "QA-HAMMER-TOOL\n\nRan \(2 + tick % 6) commands" + trailer([
                ["type": "tool_group", "count": 2 + tick % 6, "failed": 0, "running": tick % 5 == 0, "label": "Ran \(2 + tick % 6) commands",
                 "items": [
                    ["label": "ls", "kind": "shell", "state": "ok"],
                    ["label": "git status", "kind": "shell", "state": tick % 5 == 0 ? "running" : "ok"],
                    ["label": "xcodebuild", "kind": "shell", "state": "ok", "detail": " Views.swift | \(tick) +++"]
                 ]],
                ["type": "status", "elapsed": tick, "running_tasks": tick % 3, "phase": tick % 5 == 0 ? "running" : "done"]
            ]), id: "qa-hammer-tool", interim: tick % 5 == 0)
        case 5:
            put(.grok, "QA-HAMMER-SNAP #\(tick): in-place snapshot replace, taller than last time.\n\n" + String(repeating: "Grok rewrote this turn in place.\n", count: 4 + tick % 8), id: "qa-hammer-snap")
        case 6:
            // Insert an older row above everything (history backfill / rows above the reading row).
            let oldT = Date().addingTimeInterval(-TimeInterval(3600 + tick))
            put(.claude, "QA-HAMMER-OLD #\(tick): an older message prepended above the reading row (like a late backfill). Must not move the viewport.", id: "qa-hammer-old-\(tick)", time: oldT)
        case 7:
            // 12 h trim: drop the oldest hammer-old rows (and cap hammer-new rows) from the top of the feed.
            for ag in Agent.allCases {
                var arr = Store.shared.msgs[ag] ?? []
                let before = arr.count
                if arr.count > 40 {
                    arr.removeAll { $0.id.hasPrefix("qa-hammer-old-") }
                }
                if arr.count == before, arr.count > 80 {
                    if let i = arr.firstIndex(where: { $0.id.hasPrefix("qa-hammer-new-") || $0.id.hasPrefix("qa-hammer-old-") }) {
                        arr.remove(at: i)
                    }
                }
                if arr.count != before { Store.shared.msgs[ag] = arr }
            }
        default:
            #if os(iOS)
            if tick == 8, let readId,
               let reading = Store.shared.msgs.values.lazy.flatMap({ $0 }).first(where: { $0.id == readId }) {
                var image = Msg(id: "qa-hammer-image", time: reading.time.addingTimeInterval(0.001), text: "(image)", kind: .user)
                image.localImage = hammerImage
                var messages = Store.shared.msgs[.claude] ?? []
                messages.append(image)
                Store.shared.msgs[.claude] = messages.sorted { $0.time < $1.time }
            }
            #endif
        }
        NSLog("[Hammer] tick=%d read=%@", tick, readId ?? "-")
    }

    /// neverjump (2026-11-16): mutate the feed the way a live reply / tool row / Grok snapshot / resize would, used by --qa-neverjump.
    @MainActor static func injectNeverJump(_ mode: String, readId: String? = nil) {
        func put(_ a: Agent, _ text: String, id: String, interim: Bool = false) {
            var m = Msg(id: id, time: Date(), text: text, kind: .agent)
            m.interim = interim
            var arr = Store.shared.msgs[a] ?? []
            if let i = arr.firstIndex(where: { $0.id == id }) { arr[i] = m } else { arr.append(m) }
            Store.shared.msgs[a] = arr
        }
        func find(_ id: String?, contains: String?) -> (Agent, Int, Msg)? {
            let raw: String? = id.map { id in
                if let f = id.first, "tlxme".contains(f), id.count > 1 { return String(id.dropFirst()) }
                return id
            }
            for a in Agent.allCases {
                let arr = Store.shared.msgs[a] ?? []
                if let raw, let i = arr.firstIndex(where: { $0.id == raw }) { return (a, i, arr[i]) }
                if let c = contains, let i = arr.firstIndex(where: { $0.text.contains(c) }) { return (a, i, arr[i]) }
            }
            return nil
        }
        func rewrite(id: String? = nil, contains: String? = nil, text: String, interim: Bool? = nil) {
            guard let (a, i, old) = find(id, contains: contains) else { return }
            var arr = Store.shared.msgs[a] ?? []
            var m = Msg(id: old.id, time: old.time, text: text, kind: old.kind)
            m.project = old.project
            m.interim = interim ?? old.interim
            arr[i] = m
            Store.shared.msgs[a] = arr
        }
        let grown = "\n\nThis paragraph arrived while you were reading and must not move the row on screen.\n\n" + replyTopLong
        switch mode {
        case "reply", "reply-open":
            put(.codex, "QA-NEW-REPLY: Codex just answered while you were reading. This must not move the row on screen.", id: "qa-nj-reply")
        case "grow-start":
            if let hit = find(readId, contains: "QA-READ-MID") ?? find(nil, contains: "QA-NEAR-TAIL") {
                rewrite(id: hit.2.id, text: hit.2.text + "\n\nQA-GROW: start.", interim: true)
            } else {
                put(.codex, "QA-GROW: start of a streaming reply.", id: "qa-nj-grow", interim: true)
            }
        case "grow-0.1":
            if let hit = find(readId, contains: "QA-GROW") ?? find(nil, contains: "QA-GROW") {
                rewrite(id: hit.2.id, text: hit.2.text + "\n\nQA-GROW continues (0.1s).", interim: true)
            }
        case "grow-0.5":
            if let hit = find(readId, contains: "QA-GROW") ?? find(nil, contains: "QA-GROW") {
                rewrite(id: hit.2.id, text: hit.2.text + "\n\nAnd another paragraph at 0.5s.\n\n" + String(replyTopLong.prefix(400)), interim: true)
            }
        case "grow-1":
            if let hit = find(readId, contains: "QA-GROW") ?? find(nil, contains: "QA-GROW") {
                rewrite(id: hit.2.id, text: hit.2.text + "\n\n" + String(replyTopLong.prefix(900)), interim: true)
            }
        case "grow-3", "grow-6":
            if let hit = find(readId, contains: "QA-GROW") ?? find(nil, contains: "QA-GROW") {
                rewrite(id: hit.2.id, text: hit.2.text + grown, interim: mode == "grow-3")
            }
        case "tool":
            rewrite(contains: "QA-TOOL-ROW", text: "QA-TOOL-ROW\n\n⏺ Ran 6 commands" + trailer([
                ["type": "tool_group", "count": 6, "failed": 0, "running": false, "label": "Ran 6 commands",
                 "items": [
                    ["label": "ls -la", "kind": "shell", "state": "ok", "detail": "ok"],
                    ["label": "git status", "kind": "shell", "state": "ok"],
                    ["label": "git diff --stat", "kind": "shell", "state": "ok", "detail": " Views.swift | 80 +++++++\n 1 file changed"],
                    ["label": "xcodebuild -scheme AgentsiOS", "kind": "shell", "state": "ok"],
                    ["label": "Read Views.swift", "kind": "read", "state": "ok"],
                    ["label": "Read GroupFeed.swift", "kind": "read", "state": "ok"]
                 ]],
                ["type": "status", "elapsed": 44, "running_tasks": 0, "phase": "done"]
            ]))
        case "grok":
            rewrite(contains: "QA-GROK-SNAP", text: "QA-GROK-SNAP: replaced Grok snapshot.\n\nThe whole turn was rewritten in place, the way a Grok snapshot replace lands. This body is much taller than the original and must not move the row he is reading.\n\n" + replyTopLong)
        case "resize":
            if let hit = find(readId, contains: nil) ?? find(nil, contains: "QA-TALL-LAST") {
                rewrite(id: hit.2.id, text: hit.2.text + grown)
            }
        default:
            break
        }
        NSLog("[NeverJump] injected mode=%@ read=%@", mode, readId ?? "-")
    }

    @MainActor static func injectOpenJump(_ mode: String) {
        func put(_ a: Agent, _ kind: Msg.Kind, _ text: String, id: String, interim: Bool = false) {
            var m = Msg(id: id, time: Date(), text: text, kind: kind)
            m.interim = interim
            var arr = Store.shared.msgs[a] ?? []
            if let i = arr.firstIndex(where: { $0.id == id }) { arr[i] = m } else { arr.append(m) }
            Store.shared.msgs[a] = arr
        }
        switch mode {
        case "wave1":
            put(.claude, .agent, "QA-OPEN-CLAUDE: the per-task cache is already shared, the worker walk is per batch, and the lane resume stays parked.\n\nConverged. Grok agrees on all points.", id: "qa-oj-claude")
            put(.claude, .thinking, "QA-OPEN-CLAUDE-RUN\n\n>_ Running" + trailer([
                ["type": "tool_group", "count": 1, "failed": 0, "running": true, "label": "Ran a command",
                 "items": [["label": "record carry-forward", "kind": "shell", "state": "running"]]],
                ["type": "status", "elapsed": 6, "running_tasks": 1, "phase": "synthesizing"]
            ]), id: "qa-oj-claude-run")
        case "wave2":
            put(.grok, .agent, "QA-OPEN-GROK2: Claude's overlap numbers change the migration plan. I'll check whether the search already shares per-task work, then reply.", id: "qa-oj-grok2")
            put(.claude, .agent, "QA-OPEN-STREAM: The carry-forward idea is real but small here.", id: "qa-oj-stream", interim: true)
        default:
            if mode.hasPrefix("grow-") {
                let n = Int(mode.dropFirst(5)) ?? 2
                let extra = Array(repeating: "Another paragraph of the streaming Claude reply that must not drag the reading row.\n", count: n).joined()
                put(.claude, .agent, "QA-OPEN-STREAM: The carry-forward idea is real but small here.\n\nWhere Grok and I agree:\n- Keep the exact results.\n\n" + extra, id: "qa-oj-stream", interim: n < 8)
            }
        }
        NSLog("[OpenJump] injected mode=%@", mode)
    }


}


// MARK: - qa3: background tasks ("1 running task" after the turn ends, Claude iOS)
// The publisher's status.running_tasks counts in-flight tool calls only (0 at turn end), so the app derives Claude Code's
// background tasks from the flattened activity: Bash/Shell run_in_background ("Command running in background with ID: X")
// and Monitor ("Monitor started (task X, expires in N…"). Claude Code wakes the agent when a background task finishes
// (task-notification), so a new turn that starts WITHOUT a message from you ends the tasks launched before it.
// Heuristic until the publisher sends a real background-task list (see tmp/qa3/PUBLISHER_NEEDS.md).
enum BgTasks {
    static func launched(in text: String) -> [String] {
        let body = stripBlocksTrailer(text)
        guard body.contains("in background with ID") || body.contains("Monitor started") else { return [] }
        var out: [String] = []
        for re in [#"running in background with ID: ?([A-Za-z0-9_-]{5,})"#, #"Monitor started \(task ([A-Za-z0-9_-]{5,})"#] {
            if let r = try? Regex(re) {
                for m in body.matches(of: r) { if let x = m.output[1].substring.map(String.init), !out.contains(x) { out.append(x) } }
            }
        }
        return out
    }
    static func monitorExpiry(_ text: String, from t: Date) -> Date? {
        guard text.contains("Monitor started"), let r = try? Regex(#"Monitor started \(task [^,]+, expires in (\d+)\s*(ms|s|m|min|h)"#),
              let m = stripBlocksTrailer(text).firstMatch(of: r),
              let n = m.output[1].substring.flatMap({ Double($0) }), let u = m.output[2].substring else { return nil }
        let mult: Double = u == "h" ? 3600 : (u == "m" || u == "min") ? 60 : u == "ms" ? 0.001 : 1
        return t.addingTimeInterval(n * mult)
    }
    /// live (2026-10-27): ChatView's body ran stripBlocksTrailer + FeedBlocks.typed + two Regex compiles for each of the
    /// last 400 messages of every agent on EVERY render (~60% of main-thread time while the feed updated: the ~2 s stall
    /// after launch and the steady-state freeze). The per-message facts never change for a given id+text, so memoize.
    struct Facts { let endLine: Bool; let launched: [(String, Date?)]; let statusDone: Bool }
    private static var memo: [String: Facts] = [:]
    static func facts(_ m: Msg) -> Facts {
        let key = "\(m.id)|\(m.text.utf8.count)"
        if let f = memo[key] { return f }
        let flat = stripBlocksTrailer(m.text).trimmingCharacters(in: .whitespacesAndNewlines)
        var l: [(String, Date?)] = [], done = false
        if m.kind == .thinking {
            let exp = monitorExpiry(m.text, from: m.time)
            for id in launched(in: m.text) { l.append((id, m.text.contains("Monitor started (task \(id)") ? exp : nil)) }
            if let st = FeedBlocks.typed(m.text)?.compactMap({ b -> FeedStatus? in if case .status(let s) = b { return s }; return nil }).last,
               st.phase == "done" { done = true }
        }
        let f = Facts(endLine: flat.isEmpty || flat.hasPrefix("⏱"), launched: l, statusDone: done)
        if memo.count > 20000 { memo.removeAll(keepingCapacity: true) }
        memo[key] = f
        return f
    }
    /// Background task ids still running for one agent's messages (oldest first), newest turn logic above.
    static func running(_ msgs: [Msg], now: Date = Date()) -> [String] {
        var live: [(String, Date?)] = []     // id, expiry
        var turnOpen = false, userSinceDone = false
        for m in msgs.suffix(400) {
            switch m.kind {
            case .user: userSinceDone = true
            case .thinking, .agent:
                let f = facts(m)                                   // live (2026-10-27): parsed once per message, not per render
                if m.kind == .thinking && f.endLine { turnOpen = false; continue }   // turn-end status line
                if !turnOpen {
                    turnOpen = true
                    if !userSinceDone { live.removeAll() }          // woken by a task notification
                    userSinceDone = false
                }
                if m.kind == .thinking {
                    for (id, exp) in f.launched where !live.contains(where: { $0.0 == id }) { live.append((id, exp)) }
                    if f.statusDone { turnOpen = false }
                } else if !m.interim { turnOpen = false }
            default: break
            }
        }
        guard let last = msgs.last(where: { $0.kind != .user }), now.timeIntervalSince(last.time) < 3 * 3600 else { return [] }
        return live.filter { $0.1.map { $0 > now } ?? true }.map(\.0)
    }
}

private struct BgTasksKey: EnvironmentKey { static let defaultValue: Set<String> = [] }
extension EnvironmentValues {
    var bgTasks: Set<String> { get { self[BgTasksKey.self] } set { self[BgTasksKey.self] = newValue } }
}

/// Claude iOS after the turn ends: "1 running task" in blue under the last reply (header keeps its spinner).
struct RunningTasksLine: View {
    let count: Int
    var body: some View {
        Text("\(count) running task" + (count == 1 ? "" : "s"))
            .font(CT.step).foregroundStyle(CT.runningTask)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, CT.runningTaskTop)
            .accessibilityIdentifier("runningTasks")
    }
}

/// Replay button under a reply: on-device speech of the reply text. Pauses the wake word while speaking
/// (Voice.speaking, same gate the TTS player uses), so the app never hears itself.
@MainActor final class ReplayTTS: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = ReplayTTS()
    @Published var speaking: String?
    private let synth = AVSpeechSynthesizer()
    override init() { super.init(); synth.delegate = self }
    func toggle(_ text: String) {
        if speaking != nil { synth.stopSpeaking(at: .immediate); done(); if speaking == text { return } }
        guard !Voice.shared.recording else { return }
        Speaker.shared.stop()
        let u = AVSpeechUtterance(string: RichText.normalize(text, activity: false).replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: ""))
        u.rate = AVSpeechUtteranceDefaultSpeechRate * Float(min(1.4, max(0.8, Speaker.shared.speed)))
        #if os(iOS)
        // If the mic engine already holds the session (hands-free wake is on), leave it alone.
        if !Voice.shared.audio.running {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers, .duckOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
            sessionHeld = true
        }
        #endif
        speaking = text; Voice.shared.speaking = true
        synth.speak(u)
    }
    private var sessionHeld = false
    private func done() {
        #if os(iOS)
        if sessionHeld {
            sessionHeld = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
        speaking = nil; Voice.shared.speaking = false
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { Task { @MainActor in self.done() } }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { Task { @MainActor in self.done() } }
}


/// Claude iOS header menu mark: three left-aligned rules (16.7 / 16.7 / 8.3 pt, 1.5 pt thick, 6.7 pt apart; measured @3x).
struct ClaudeMenuGlyph: View {
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 5.2) {
            Capsule().frame(width: 16.7, height: 1.5)
            Capsule().frame(width: 16.7, height: 1.5)
            Capsule().frame(width: 8.3, height: 1.5)
        }
        .foregroundStyle(CT.fg.opacity(0.85))
        .frame(width: 16.7, alignment: .leading)
        .frame(width: CT.roundButton, height: CT.roundButton)
        .background(night.isActive ? CT.chipFill : Color.clear, in: Circle())
    }
}

struct ClaudeEllipsisGlyph: View {
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(CT.fg)
            .frame(width: CT.roundButton, height: CT.roundButton)
            .background(night.isActive ? CT.chipFill : Color.clear, in: Circle())
    }
}

/// Header activity ring (Claude iOS yellow arc), shown while an agent works or a background task runs.
struct RingSpinner: View {
    @ObservedObject private var night = NightMode.shared
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
            let a = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1 * 360
            Circle().trim(from: 0, to: 0.78)
                .stroke(CT.spinner, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: 18, height: 18)
                .rotationEffect(.degrees(a))
        }
        .frame(width: CT.roundButton, height: CT.roundButton)
        .background(night.isActive ? CT.chipFill : Color.clear, in: Circle())
        .accessibilityLabel("Working")
    }
}


// MARK: - Copy / Select Text (iOS long-press, like the Claude and ChatGPT apps)
// SwiftUI .textSelection(.enabled) on iOS selects one word under the finger and shows a Copy / Share / Look Up callout, with no way to
// pick a range, and it swallows the long-press so a context menu never appears. On iOS the text block now has a long-press menu:
// Copy (the whole block / message) and Select Text (a sheet with a read-only UITextView: real drag handles over any range).
// macOS keeps .textSelection(.enabled) (drag selection works there).
enum TextCopy {
    /// What the menu's Copy puts on the pasteboard: the full text, untouched (never truncated).
    static func copyString(_ text: String) -> String { text }
    static func copy(_ text: String) { copyToClipboard(copyString(text)) }
    /// What the Select Text sheet shows: the same text with inline markdown markers (`code`, **bold**, links) resolved; block syntax stays as typed.
    static func displayText(_ text: String) -> String {
        if let a = try? AttributedString(markdown: text, options: .init(allowsExtendedAttributes: true, interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return String(a.characters)
        }
        return text
    }
}

#if os(iOS)
/// Read-only, selectable UITextView: range selection with drag handles, system Copy / Share / Look Up on the selection.
struct SelectableTextView: UIViewRepresentable {
    let text: String
    var preselect: NSRange? = nil        // fixtures / QA only
    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.isEditable = false; v.isSelectable = true; v.isScrollEnabled = true
        v.backgroundColor = .clear
        v.textContainerInset = UIEdgeInsets(top: 8, left: 16, bottom: 24, right: 16)
        v.textContainer.lineFragmentPadding = 0
        v.font = UIFont.systemFont(ofSize: CT.bodySize)
        v.textColor = .label
        v.alwaysBounceVertical = true
        v.accessibilityIdentifier = "selectTextView"
        let p = NSMutableParagraphStyle(); p.lineSpacing = CT.bodySize * CT.lineSpacingEm
        v.attributedText = NSAttributedString(string: TextCopy.displayText(text), attributes: [
            .font: UIFont.systemFont(ofSize: CT.bodySize), .foregroundColor: UIColor.label, .paragraphStyle: p])
        if let r = preselect {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { _ = v.becomeFirstResponder(); v.selectedRange = r }
        }
        return v
    }
    func updateUIView(_ v: UITextView, context: Context) {}
}

struct SelectTextSheet: View {
    let text: String
    var preselect: NSRange? = nil
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            SelectableTextView(text: text, preselect: preselect)
                .navigationTitle("Select Text").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Copy all") { TextCopy.copy(text) } }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

extension View {
    /// Presents the Select Text sheet while `text` is non-nil.
    func selectTextSheet(_ text: Binding<String?>) -> some View {
        sheet(isPresented: Binding(get: { text.wrappedValue != nil }, set: { if !$0 { text.wrappedValue = nil } })) {
            SelectTextSheet(text: text.wrappedValue ?? "", preselect: GroupFixtures.sheetPreselect)
        }
    }
}

/// TextBlock's own long-press menu (turn text blocks that have no other menu).
struct TextCopyMenu: ViewModifier {
    let text: String
    let own: Bool
    @State private var selecting: String?
    func body(content: Content) -> some View {
        if own {
            content
                .contextMenu {
                    Button { TextCopy.copy(text) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    Button { selecting = text } label: { Label("Select Text", systemImage: "selection.pin.in.out") }
                }
                .selectTextSheet($selecting)
                .onAppear { if GroupFixtures.sheetAuto && GroupFixtures.claimSheetAuto() { selecting = text } }
        } else { content }
    }
}
#endif

extension TextCopy {
    /// --qa-copytext: Copy yields the full block text; the Select Text sheet presents the full text in a selectable, read-only UITextView
    /// where a range can be selected. (macOS keeps .textSelection: nothing to test.)
    @MainActor static func selfTest() async -> [(String, Bool)] {
        var rows: [(String, Bool)] = []
        let block = (1...40).map { "Paragraph \($0): the lease heartbeat writes every `8s`, **never** truncated, see `lease.py`." }.joined(separator: "\n\n")
            + "\n\n- item one\n- item two\n\n```python\nprint('tail')\n```\n\nLAST-LINE-MARKER"
        rows.append(("block is long (\(block.count) chars)", block.count > 3000))
        rows.append(("copyString is the full block, untruncated", copyString(block) == block))
        #if os(iOS)
        UIPasteboard.general.string = ""
        copy(block)
        rows.append(("Copy puts the full block on the pasteboard", UIPasteboard.general.string == block))
        let shown = displayText(block)
        rows.append(("sheet text keeps first + last paragraph", shown.contains("Paragraph 1:") && shown.contains("Paragraph 40:") && shown.hasSuffix("LAST-LINE-MARKER")))
        rows.append(("sheet text resolves inline markers", !shown.contains("**never**") && shown.contains("never") && shown.contains("lease.py")))
        let win: UIWindow
        if let sc = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { win = UIWindow(windowScene: sc) } else { win = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852)) }
        win.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIHostingController(rootView: SelectTextSheet(text: block))
        win.rootViewController = host; win.isHidden = false
        host.view.frame = win.bounds; host.view.layoutIfNeeded()
        func find(_ v: UIView) -> UITextView? { if let t = v as? UITextView { return t }; for s in v.subviews { if let t = find(s) { return t } }; return nil }
        var tv: UITextView?
        for _ in 0..<40 { tv = find(host.view); if tv != nil { break }; try? await Task.sleep(for: .milliseconds(100)); host.view.layoutIfNeeded() }
        rows.append(("Select Text sheet hosts a UITextView", tv != nil))
        if let tv {
            rows.append(("UITextView is selectable and read-only", tv.isSelectable && !tv.isEditable))
            rows.append(("UITextView shows the full text", tv.text == shown && tv.text.hasSuffix("LAST-LINE-MARKER")))
            tv.selectedRange = NSRange(location: 13, length: 57)
            let picked = tv.selectedTextRange.flatMap { tv.text(in: $0) } ?? ""
            rows.append(("a 57-character range can be selected (not one word)", picked.count == 57 && picked.contains(" ")))
            tv.selectedRange = NSRange(location: 0, length: (tv.text as NSString).length)
            rows.append(("select-all covers the whole text", (tv.selectedTextRange.flatMap { tv.text(in: $0) } ?? "") == tv.text))
        }
        win.isHidden = true
        #endif
        return rows
    }
}

extension GroupFixtures {
    /// --sheet: the copytext fixture opens the Select Text sheet by itself with a range selected (preview shots).
    static var sheetAuto: Bool { state == "copytext" && CommandLine.arguments.contains("--sheet") }
    static var sheetPreselect: NSRange? { sheetAuto ? NSRange(location: 58, length: 120) : nil }
    private static var sheetClaimed = false
    static func claimSheetAuto() -> Bool { if sheetClaimed { return false }; sheetClaimed = true; return true }
}


extension Item {
    /// --qa-sender: the name label shows on the first agent row after you / a sender change, also on tool-only and running turns, never on a same-agent continuation.
    @MainActor static func senderSelfTest() -> [(String, Bool)] {
        var n = 0
        func m(_ kind: Msg.Kind) -> Msg { n += 1; return Msg(id: "s\(n)", time: Date(timeIntervalSince1970: Double(1000 + n)), text: "x", kind: kind) }
        let comp = CompactInfo(id: "c1", agent: .claude)
        let items: [Item] = [
            .msg(m(.user), .claude),                       // 0 you
            .thought([m(.thinking)], seconds: 4, .claude), // 1 Claude tool-only turn right after you -> label
            .msg(m(.agent), .claude),                      // 2 Claude reply, same turn -> no label
            .compact(comp),                                // 3 transparent
            .msg(m(.agent), .claude),                      // 4 Claude again -> no label
            .thought([m(.thinking)], seconds: 3, .codex),  // 5 Codex -> label
            .msg(m(.agent), .codex),                       // 6 -> none
            .live([m(.thinking)], .grok),                  // 7 Grok running turn -> label
            .msg(m(.agent), .grok),                        // 8 -> none
            .multi(m(.user), [.claude, .codex]),           // 9 you to all
            .live([m(.thinking)], .claude),                // 10 Claude running right after you -> label
            .msg(m(.agent), .grok),                        // 11 Grok after Claude -> label
            .msg(m(.user), .grok),                         // 12 you
            .msg(m(.agent), .grok),                        // 13 Grok after you -> label (same agent as before the break)
        ]
        let s = showSender(items)
        let want = [false, true, false, false, false, true, false, true, false, false, true, true, false, true]
        var rows: [(String, Bool)] = []
        rows.append(("label on first Claude turn after you (tool-only)", s[1]))
        rows.append(("no label on same-agent reply in the same turn", !s[2]))
        rows.append(("compaction row is transparent: no label on it or the next same-agent reply", !s[3] && !s[4]))
        rows.append(("label when sender changes Claude -> Codex", s[5]))
        rows.append(("no label on Codex continuation", !s[6]))
        rows.append(("label on Grok running turn after a sender change", s[7]))
        rows.append(("no label on Grok continuation", !s[8]))
        rows.append(("label on running turn right after an all-agents message", s[10]))
        rows.append(("label when Grok follows Claude", s[11]))
        rows.append(("label again for same agent after your message", s[13]))
        rows.append(("user rows never take a label", !s[0] && !s[9] && !s[12]))
        rows.append(("whole sequence matches", s == want))
        return rows
    }
}
