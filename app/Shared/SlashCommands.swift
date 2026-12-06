import SwiftUI

// "/" commands: every slash command each agent's CLI ships (Claude Code, Codex, Grok CLI), measured on the PC from the
// installed CLIs by scripts/agents/slash_commands.py and published on example-group as a robot,slashmanifest attachment
// whenever a CLI (or its skills) changes. The app keeps the newest manifest per agent on disk, shows a picker when the
// draft starts with "/" ("$" for Codex skills), and sends a picked command raw (Store.sendSlash): no autocorrect, no
// wake prefix, no [Project:] prefix, routed by the thread's tags plus "slash". The PC types it into that agent's live
// CLI exactly like typing it there. Project threads run headless on the PC, so commands that need the interactive
// CLI are greyed out there with the reason.

struct SlashCmd: Codable, Hashable, Identifiable {
    let name: String
    var aliases: [String]? = nil
    var args: String? = nil
    var description: String? = nil
    var source: String = "builtin"
    var headless: Bool = false
    var ui: Bool = false
    var hidden: Bool = false
    var prefix: String? = "/"
    var during_task: Bool? = nil
    var shadowed: Bool? = nil
    init(name: String) { self.name = name }
    /// Tolerant: a null or missing field takes its default instead of dropping the whole manifest.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        aliases = try? c.decodeIfPresent([String].self, forKey: .aliases)
        args = try? c.decodeIfPresent(String.self, forKey: .args)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        source = ((try? c.decodeIfPresent(String.self, forKey: .source)) ?? nil) ?? "builtin"
        headless = ((try? c.decodeIfPresent(Bool.self, forKey: .headless)) ?? nil) ?? false
        ui = ((try? c.decodeIfPresent(Bool.self, forKey: .ui)) ?? nil) ?? false
        hidden = ((try? c.decodeIfPresent(Bool.self, forKey: .hidden)) ?? nil) ?? false
        prefix = ((try? c.decodeIfPresent(String.self, forKey: .prefix)) ?? nil) ?? "/"
        during_task = (try? c.decodeIfPresent(Bool.self, forKey: .during_task)) ?? nil
        shadowed = (try? c.decodeIfPresent(Bool.self, forKey: .shadowed)) ?? nil
    }
    var id: String { token }
    var token: String { (prefix ?? "/") + name }
    var visible: Bool { !hidden && shadowed != true }
    var sourceLabel: String {
        switch source {
        case "builtin", "shell-builtin", "pager-builtin": return ""
        case "bundled-skill": return "bundled skill"
        case "synced-skill": return "synced skill"
        case "user-skill", "skill": return "skill"
        case "system-skill": return "system skill"
        case "plugin": return "plugin"
        case "workflow": return "workflow"
        default: return source.replacingOccurrences(of: "-", with: " ")
        }
    }
}

struct SlashManifest: Codable {
    var schema: Int = 1
    let agent: String
    var cli: String? = nil
    var cli_version: String? = nil
    var generated_at: Double = 0
    var generated_at_sast: String? = nil
    var count: Int? = nil
    let hash: String
    var notes: [String]? = nil
    var commands: [SlashCmd]
}

@MainActor final class SlashCommands: ObservableObject {
    static let shared = SlashCommands()
    @Published private(set) var manifests: [Agent: SlashManifest] = [:]
    /// Key bar for a picker a command opened on the PC (↑ ↓ ⏎ Esc ...): which agent, until when.
    @Published var keyBar: (agent: Agent, until: Date)? = nil
    private var lastQuery = Date.distantPast
    private var fetching: Set<String> = []
    static let staleAfter: TimeInterval = 6 * 3600

    private static var dir: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("slash", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private init() {
        for a in Agent.allCases {
            if let d = try? Data(contentsOf: Self.dir.appendingPathComponent("slash_\(a.rawValue).json")),
               let m = try? JSONDecoder().decode(SlashManifest.self, from: d) { manifests[a] = m }
        }
    }

    /// robot,slashmanifest on example-group: message = {agent, hash, cli_version, count, ...}, attachment = the manifest.
    func ingest(summary: String, url: String) {
        guard let j = try? JSONSerialization.jsonObject(with: Data(summary.utf8)) as? [String: Any],
              let a = Agent(rawValue: j["agent"] as? String ?? ""), let h = j["hash"] as? String else { return }
        if manifests[a]?.hash == h || fetching.contains(h) { return }
        let at = j["generated_at"] as? Double ?? 0
        if let cur = manifests[a], cur.generated_at > at { return }          // an older replay never replaces a newer list
        fetching.insert(h)
        Task { @MainActor in
            defer { fetching.remove(h) }
            guard let d = await Store.shared.fetchFile(url),                  // attachments expire; a slashquery re-publishes
                  let m = try? JSONDecoder().decode(SlashManifest.self, from: d), m.agent == a.rawValue else { return }
            if let cur = manifests[a], cur.generated_at > m.generated_at { return }
            manifests[a] = m
            try? d.write(to: Self.dir.appendingPathComponent("slash_\(a.rawValue).json"), options: .atomic)
            NSLog("[Slash] %@ %@: %d commands (hash %@)", a.rawValue, m.cli_version ?? "?", m.commands.filter(\.visible).count, m.hash)
        }
    }

    /// Missing or old lists: ask the PC to re-extract and re-publish (robot,slashquery on example-to-pc; rate-limited).
    func requestIfStale(force: Bool = false) {
        let now = Date()
        let stale = Agent.allCases.contains { a in
            guard let m = manifests[a] else { return true }
            return now.timeIntervalSince1970 - m.generated_at > Self.staleAfter
        }
        guard force || stale, now.timeIntervalSince(lastQuery) > (force ? 20 : 600) else { return }
        lastQuery = now
        Store.shared.slashQuery()
    }

    func commands(_ a: Agent) -> [SlashCmd] { manifests[a]?.commands.filter(\.visible) ?? [] }

    /// The command the text starts with ("/goal ship it" -> goal), by name then alias, for that agent's prefix.
    func lookup(_ text: String, agent a: Agent) -> SlashCmd? {
        guard let (p, n) = Self.head(text) else { return nil }
        let cmds = (manifests[a]?.commands ?? []).filter { ($0.prefix ?? "/") == p && $0.shadowed != true }
        let low = n.lowercased()
        return cmds.first { $0.name.lowercased() == low } ?? cmds.first { ($0.aliases ?? []).contains { $0.lowercased() == low } }
    }

    /// The PC types a "/" command into the agent's CLI as ONE line (slash_route.parse refuses a newline: in the TUI the
    /// first newline would submit early) and caps it at 4,000 chars (also Claude Code's /goal condition limit).
    static let maxCommandLength = 4000
    /// A multi-line draft whose first line starts with a "/" command ("/goal **Goal for tonight**\n\n1. ...") -> the same
    /// text on one line: line breaks become spaces, blank lines and indentation collapse, every word and markdown mark is
    /// kept in order. nil if it is not a "/" command, already one line, or too long once joined.
    static func oneLine(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.first == "/", t.contains(where: { $0.isNewline }) else { return nil }
        let joined = t.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard head(joined) != nil, joined.count <= maxCommandLength else { return nil }
        return joined
    }

    /// "/goal ship it" -> ("/", "goal"); nil unless the whole draft is one line starting with "/" or "$" + a name.
    static func head(_ text: String) -> (String, String)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let f = t.first, f == "/" || f == "$", !t.contains("\n") else { return nil }
        let name = t.dropFirst().prefix { !$0.isWhitespace }
        guard let c = name.first, c.isLetter || c.isNumber,
              name.allSatisfy({ $0.isLetter || $0.isNumber || ":_.-".contains($0) }) else { return nil }
        return (String(f), String(name))
    }

    /// Draft looks like a command being typed (picker / no autocorrect): "/" or "/na", or "$" for Codex.
    static func isSlashDraft(_ text: String, agent: Agent? = nil) -> Bool {
        guard let f = text.first else { return false }
        return f == "/" || (f == "$" && (agent == nil || agent == .codex))
    }

    /// Why a command can't run in this thread (nil = it can). Project threads run headless on the PC.
    func blockReason(_ c: SlashCmd, agent a: Agent, project: String) -> String? {
        if project == defaultProjectId { return nil }
        return c.headless ? nil : "needs the live \(a.name) CLI (project threads run headless)"
    }

    /// Fuzzy filter: name prefix, alias prefix, name contains, in-order letters, then description words.
    func matches(_ query: String, agent a: Agent, prefix p: String) -> [SlashCmd] {
        let q = query.lowercased()
        let cmds = commands(a).filter { ($0.prefix ?? "/") == p }
        if q.isEmpty { return cmds.sorted { $0.name < $1.name } }
        func subseq(_ s: String) -> Bool {
            var i = q.startIndex
            for ch in s where i < q.endIndex && ch == q[i] { i = q.index(after: i) }
            return i == q.endIndex
        }
        var scored: [(Int, SlashCmd)] = []
        for c in cmds {
            let n = c.name.lowercased(), al = (c.aliases ?? []).map { $0.lowercased() }
            let s: Int
            if n == q { s = 0 }
            else if n.hasPrefix(q) { s = 1 }
            else if al.contains(where: { $0.hasPrefix(q) }) { s = 2 }
            else if n.contains(q) { s = 3 }
            else if subseq(n) { s = 4 }
            else if q.count >= 3, (c.description ?? "").lowercased().contains(q) { s = 5 }
            else { continue }
            scored.append((s, c))
        }
        return scored.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : ($0.1.name.count != $1.1.name.count ? $0.1.name.count < $1.1.name.count : $0.1.name < $1.1.name) }.map(\.1)
    }

    func showKeys(_ a: Agent) { keyBar = (a, Date().addingTimeInterval(90)) }
    func press(_ key: String, _ a: Agent) {
        Store.shared.slashKey(key, to: a)
        keyBar = (a, Date().addingTimeInterval(90))
    }
}

/// Picker above the composer while the draft is "/name" (no space yet). Tap (or Tab on the Mac for the top row) inserts it.
struct SlashPicker: View {
    let agent: Agent
    let project: String
    let draft: String
    var claude = false
    let insert: (SlashCmd) -> Void
    @ObservedObject var slash = SlashCommands.shared
    @ObservedObject private var night = NightMode.shared
    private var prefix: String { String(draft.prefix(1)) }
    private var query: String { String(draft.dropFirst().prefix { !$0.isWhitespace }) }
    var body: some View {
        let warm = claude && night.isActive
        let list = slash.matches(query, agent: agent, prefix: prefix)
        let m = slash.manifests[agent]
        let quiet: Color = warm ? CT.dim : Color.secondary
        let tint: Color = warm ? agent.chatColor : agent.color
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Dot(color: tint)
                if let m {
                    Text("\(m.cli ?? agent.name) \(m.cli_version ?? "") · \(list.count) of \(slash.commands(agent).filter { ($0.prefix ?? "/") == prefix }.count)")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if project != defaultProjectId { Text("project thread: headless only").font(.caption2).foregroundStyle(quiet) }
                } else {
                    Text("Loading \(agent.name)'s commands from the PC…").font(.caption.weight(.semibold))
                    Spacer()
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            if warm { CT.border.frame(height: 0.5) } else { Divider() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(list) { c in
                        let why = slash.blockReason(c, agent: agent, project: project)
                        Button { if why == nil { insert(c) } } label: { row(c, why) }
                            .buttonStyle(.plain).disabled(why != nil)
                        if warm { CT.border.frame(height: 0.5).opacity(0.8) } else { Divider().opacity(0.4) }
                    }
                    if m != nil && list.isEmpty {
                        Text("No \(agent.name) command matches “\(prefix)\(query)”; sending types it into the CLI as is.")
                            .font(.caption).foregroundStyle(quiet).padding(12)
                    }
                }
            }
            .frame(maxHeight: 260)
        }
        .background(warm ? AnyShapeStyle(CT.composerFill) : AnyShapeStyle(.regularMaterial), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(warm ? CT.border : Color.gray.opacity(0.25), lineWidth: 0.5))
        .onAppear { slash.requestIfStale(force: m == nil) }
    }
    @ViewBuilder private func row(_ c: SlashCmd, _ why: String?) -> some View {
        let warm = claude && night.isActive
        let quiet: Color = warm ? CT.dim : Color.secondary
        let tint: Color = warm ? agent.chatColor : agent.color
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(c.token).font(.system(.callout, design: .monospaced).weight(.semibold)).foregroundStyle(tint)
                if let a = c.args, !a.isEmpty { Text(a).font(.system(.caption, design: .monospaced)).foregroundStyle(quiet).lineLimit(1) }
                Spacer(minLength: 4)
                if !c.sourceLabel.isEmpty { Text(c.sourceLabel).font(.caption2).foregroundStyle(quiet) }
            }
            if let al = c.aliases, !al.isEmpty { Text("alias " + al.map { (c.prefix ?? "/") + $0 }.joined(separator: ", ")).font(.caption2).foregroundStyle(quiet) }
            if let d = c.description, !d.isEmpty { Text(d).font(.caption).foregroundStyle((warm ? CT.fg : Color.primary).opacity(0.8)).lineLimit(2) }
            if let why { Text(why).font(.caption2).foregroundStyle(warm ? CT.warn : Color.orange) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .opacity(why == nil ? 1 : 0.45)
    }
}

/// Keys for a picker/menu a command opened in the PC CLI (/model, /resume, ...). Shown ~90 s after such a command.
struct SlashKeyBar: View {
    let agent: Agent
    var claude = false
    @ObservedObject var slash = SlashCommands.shared
    @ObservedObject private var night = NightMode.shared
    private let keys: [(String, String)] = [("up", "↑"), ("down", "↓"), ("enter", "⏎"), ("esc", "Esc"), ("tab", "⇥"),
                                            ("1", "1"), ("2", "2"), ("3", "3"), ("y", "y"), ("n", "n")]
    var body: some View {
        let warm = claude && night.isActive
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("\(agent.name) CLI").font(.caption2.weight(.semibold)).foregroundStyle(warm ? CT.dim : Color.secondary)
                ForEach(keys, id: \.0) { k in
                    Button { slash.press(k.0, agent) } label: {
                        Text(k.1).font(.system(.callout, design: .monospaced).weight(.semibold))
                            .foregroundStyle(warm ? CT.fg : Color.primary)
                            .frame(minWidth: 30).padding(.horizontal, 6).padding(.vertical, 5)
                            .background((warm ? agent.chatColor : agent.color).opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                }
                Button { slash.keyBar = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(warm ? CT.dim : Color.secondary) }.buttonStyle(.plain)
            }
        }
        .task(id: slash.keyBar?.until) {
            guard let u = slash.keyBar?.until else { return }
            try? await Task.sleep(for: .seconds(max(0, u.timeIntervalSinceNow)))
            if let k = slash.keyBar, k.until <= Date() { slash.keyBar = nil }
        }
    }
}
