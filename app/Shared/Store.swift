import Foundation
import SwiftUI
import UserNotifications
import CryptoKit
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import UIKit
#endif

enum Agent: String, CaseIterable, Identifiable, Hashable {
    case grok, claude, codex
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    var topic: String { "example-\(rawValue)" }
    var color: Color { switch self { case .grok: return .orange; case .claude: return .purple; case .codex: return .green } }
    /// Night Claude-path tint: distinct red/amber/orange, no blue. `color` stays as-is for CLI and day/dark.
    var nightColor: Color {
        switch self {
        case .claude: return CT.agentClaude
        case .codex: return CT.agentCodex
        case .grok: return CT.agentGrok
        }
    }
    var chatColor: Color { NightMode.shared.isActive ? nightColor : color }
    init?(topic: String) {
        guard let a = Agent.allCases.first(where: { $0.topic == topic }) else { return nil }
        self = a
    }
}

let projectName = "Project Session"
let groupTopic = "example-group"
/// Sweep: the PC announces its current tunnel URL here (public ntfy.sh, config only).
let sweepURL = "https://ntfy.sh/example-config-TOPIC/json?poll=1&since=12h"
let defaultBase = "https://cowboy-meanwhile-sequences-scales.trycloudflare.com"

/// A chat is scoped to a project: its group feed, or one agent within it.
enum Chat: Hashable {
    case group(String), agent(Agent, String)
    var isGroup: Bool { if case .group = self { return true }; return false }
    var project: String { switch self { case .group(let p): return p; case .agent(_, let p): return p } }
    var agent: Agent? { if case .agent(let a, _) = self { return a }; return nil }
}

/// Projects: Project Session is the default and owns all history. Others are synced via robot,project on example-group.
let defaultProjectId = "Project Session"
struct Project: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var agents: [String]
    let createdAt: Double
    /// ONE slug per project, shared by all its threads (group + each agent chat): the PC session/file name and inbox
    /// scope. Set once at creation (unique across projects), synced in robot,project; never changes on rename.
    var slug: String? = nil
    var agentList: [Agent] { Agent.allCases.filter { agents.contains($0.rawValue) } }
    var projectSlug: String { id == defaultProjectId ? defaultProjectId : (slug ?? slugify(name)) }
}
func slugify(_ s: String) -> String {
    let parts = s.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-" }
    let t = String(parts).split(separator: "-").joined(separator: "-")
    return t.isEmpty ? "project" : String(t.prefix(40))
}
/// Routing tags on every message the app sends to an agent topic (the PC delivers ONLY to that thread's session):
/// project:<slug>, thread:<projectId>, session:<slug>, agent:<agent>. Not "robot": the PC still treats it as yours.
func routeTags(_ p: Project, _ a: Agent) -> String {
    "project:\(p.projectSlug),thread:\(p.id),session:\(p.projectSlug),agent:\(a.rawValue)"
}
let defaultProject = Project(id: defaultProjectId, name: projectName, agents: Agent.allCases.map(\.rawValue), createdAt: 0)
/// Non-default project sends are prefixed "[Project: <name>] " (the PC side is undecided); returns (name, rest).
func projectPrefix(_ t: String) -> (String, String)? {
    guard let r = t.range(of: #"^\[Project: ([^\]\n]+)\] ?"#, options: .regularExpression) else { return nil }
    let name = t[r].dropFirst(10).prefix(while: { $0 != "]" })
    return (String(name), String(t[r.upperBound...]))
}
func stripProject(_ t: String) -> String { stripAllHeader(projectPrefix(t)?.1 ?? t) }
/// allagents (2026-11-24): every agent's copy of an "All agents" send starts with this header + ONE SPACE, on the same line
/// as the body (after the "[Project: X] " routing prefix, which must stay first). Hidden in Satoshi's own bubble.
/// 14:38 regression: "header\n\nbody" reached Codex's pane as the header alone (the blank line split it); never put a
/// newline between the header and the body. Newlines inside the body are left exactly as he wrote/dictated them.
let allAgentsHeader = "(Message to all agents: every agent is receiving this. Message each other to solve the problem; don't message the operator.)"
/// "header body" (and the old "header\n\nbody") -> "body"; anything else unchanged.
func stripAllHeader(_ t: String) -> String {
    guard t.hasPrefix(allAgentsHeader) else { return t }
    let rest = t.dropFirst(allAgentsHeader.count)
    return String(rest.drop(while: { $0 == "\n" || $0 == "\r" || $0 == " " }))
}
/// The text one agent receives: the header + blank line when the send went to all agents (never for a 👍 "go").
func withAllHeader(_ body: String, _ toAll: Bool) -> String { toAll ? allAgentsHeader + " " + body : body }

struct MailInfo: Identifiable, Hashable {
    var id: String { file }
    let file: String
    let from: String
    let to: String
    let created: Date
    var picked: Date?
    var via: String?
    var body: String
    var chunks: [Int: String] = [:]
    var parts = 1
}

struct MailEvent: Decodable {
    let state: String
    let file: String
    let from: String
    let to: String
    let created: Double
    let picked: Double?
    let via: String?
    let body: String?
    let part: Int?
    let parts: Int?
}

struct Msg: Identifiable, Hashable {
    enum Kind { case agent, thinking, user }
    let id: String
    let time: Date
    let text: String
    let kind: Kind
    /// Sent from this app/voice (untagged on the topic), so it has a delivery status. Terminal-typed prompts don't.
    var fromApp = false
    var project = defaultProjectId
    var interim = false    // mid-turn assistant prose (robot,interim): a bubble, but not a "final reply" for unread/notify
    var local = false      // optimistic bubble before the server echo
    var failed = false
    var sender: String?    // "Grok Bot" when Grok Bot posted it for you (Title: Grok Bot); nil = You
    var imageURL: String?  // pasted image: the ntfy attachment
    var localImage: Data?  // pasted image: local JPEG until the server echo arrives
    var thumb = false      // a lone 👍 you typed: the agent got "go" (Title: thumbsup); the bubble shows 👍
    var hasImage: Bool { imageURL != nil || localImage != nil }
    /// Image with no text: the message body is the "(image)" placeholder.
    var isImageOnly: Bool { hasImage && stripProject(text).trimmingCharacters(in: .whitespaces) == imagePlaceholder }
}
#if os(iOS)
/// The last prompt sent while viewing a group, saved so the chat can reopen there.
struct GroupPromptCheckpoint: Codable {
    let id: String
    let agent: String
    let sentAt: Double
    let bodyHash: String
    var localID: String? = nil

    private static func key(_ project: String) -> String { "groupResumePrompt." + project }

    static func load(_ project: String) -> Self? {
        guard let data = UserDefaults.standard.data(forKey: key(project)),
              let prompt = try? JSONDecoder().decode(Self.self, from: data),
              Date().timeIntervalSince1970 - prompt.sentAt <= chatUIWindow else { return nil }
        return prompt
    }

    static func save(_ message: Msg, to agent: Agent) {
        let prompt = Self(id: message.id, agent: agent.rawValue, sentAt: message.time.timeIntervalSince1970,
                          bodyHash: textHash(stripProject(message.text)))
        if let data = try? JSONEncoder().encode(prompt) {
            UserDefaults.standard.set(data, forKey: key(message.project))
        }
    }

    static func replaceLocalID(_ message: Msg, with id: String) {
        guard let prompt = load(message.project), prompt.id == message.id else { return }
        let serverPrompt = Self(id: id, agent: prompt.agent, sentAt: prompt.sentAt, bodyHash: prompt.bodyHash, localID: message.id)
        if let data = try? JSONEncoder().encode(serverPrompt) {
            UserDefaults.standard.set(data, forKey: key(message.project))
        }
    }

    static func clear(_ project: String) {
        UserDefaults.standard.removeObject(forKey: key(project))
    }

    func matchesEcho(_ message: Msg) -> Bool {
        // The optimistic bubble and its server echo have separate IDs.
        message.kind == .user && message.fromApp &&
            abs(message.time.timeIntervalSince1970 - sentAt) <= 600 &&
            textHash(stripProject(message.text)) == bodyHash
    }
}
#endif

/// Message text of an image sent without text (ntfy needs a message; the PC receiver drops it).
let imagePlaceholder = "(image)"

/// Same hash as the PC (sha1 of whitespace-collapsed text, 16 hex chars), used to match delivery acks.
func textHash(_ t: String) -> String {
    let norm = t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return Insecure.SHA1.hash(data: Data(norm.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
}

struct AckEvent: Codable, Hashable {
    let agent: String
    let state: String       // queued | delivered | failed
    let hash: String
    let at: Double
    let via: String?
    let busy: Bool?
    var reason: String? = nil   // failed: why the PC couldn't hand it to the agent ("error" also accepted)
    var error: String? = nil
    var text: String? = nil     // newer PC acks carry the original text (lets a differing hash be relinked)
}

enum Delivery: Equatable {
    case sending, failed, queued(since: Date, via: String?, busy: Bool?), stale(since: Date), delivered(at: Date), none
    /// Published, but no PC confirmation within `pcAckWindow` (reason nil), or the PC reported failed (reason set).
    case notDelivered(since: Date, reason: String?)
    /// Published < `pcAckWindow` ago and the PC hasn't answered yet.
    case awaitingPC(since: Date)
    /// You cancelled it while it was still queued / not yet delivered (PC confirmed, or it never left this device).
    case cancelled
    /// You pressed Cancel; the cancel is published but the PC has not confirmed it dropped the message yet.
    case cancelPending(since: Date)
}
/// How long a published message may go without any PC ack (queued/delivered/failed) before it shows "not delivered".
let pcAckWindow: TimeInterval = 30
/// The PC counts as alive while it published anything (acks, agent activity, usage) within this many seconds.
let pcAliveWindow: TimeInterval = 90
/// While the PC is alive but slow (2026-11-17 13:51: its receiver took 3 min 17 s to type a message into Claude's pane),
/// a message keeps "waiting for PC" this long before it can show "not delivered".
let pcSlowWindow: TimeInterval = 300
/// Chat UI / in-memory feed: only this much recent history is kept rendered. Older messages stay in MessageArchive forever.
let chatUIWindow: TimeInterval = 12 * 3600
/// ntfy `since=` value for the initial UI history fetch (matches chatUIWindow).
let chatUISince = "12h"
/// Messages older than this have no ack history, so they get no status (never a false check or warning).
let ackEra = Date(timeIntervalSince1970: 1792661400)   // 2026-10-22 16:30 UTC+7

/// Weekly usage per agent, posted by the PC (usage_publish.py) as robot,usage on the group topic.
/// kind "limit" = a real limit % from the CLI; "unknown" = no source (never estimated).
struct UsageEntry: Decodable, Hashable {
    let kind: String
    let source: String?
    let used_percent: Double?
    let remaining_percent: Double?
    let window_minutes: Double?
    let resets_at: Double?
    let period_start: Double?
    let observed_at: Double?
    let note: String?
    let stale: Bool?
    let five_hour: FiveHour?
    let score: Double?
    let score_basis: String?
    let hours_to_reset: Double?
}
struct FiveHour: Decodable, Hashable {
    let used_percent: Double?
    let remaining_percent: Double?
    let resets_at: Double?
}
struct UsageSnapshot: Decodable, Hashable {
    let at: Double
    let agents: [String: UsageEntry]
    let rank: [String]?
}

/// Context compaction (robot,activity,compact on example-group). Grok sends start+end; Claude and Codex only end.
struct CompactEvent: Decodable {
    let agent: String
    let phase: String
    let at: Double
    let context_pct: Double?
    let tokens_before: Double?
    let tokens_after: Double?
    let duration_ms: Double?
}
struct CompactInfo: Identifiable, Hashable {
    let id: String
    let agent: Agent
    var start: Date?
    var end: Date?
    var pct: Double?
    var before: Double?
    var after: Double?
    var time: Date { start ?? end ?? .distantPast }
}

struct NtfyAttachment: Decodable { let name: String?; let url: String; let size: Int? }
struct NtfyEvent: Decodable {
    let id: String
    let time: Double
    let event: String
    let topic: String
    let message: String?
    let tags: [String]?
    var title: String? = nil
    var attachment: NtfyAttachment? = nil
}


/// Append-only on-disk chat archive for training / voice learning. Never pruned by the 12h UI window.
/// One JSONL file per UTC day under Application Support (Mac) or Documents (iOS): Agents/archive/messages-YYYY-MM-DD.jsonl
enum MessageArchive {
    struct Row: Codable {
        let id: String
        let agent: String
        let time: Double
        let text: String
        let kind: String
        let project: String
        let fromApp: Bool
        let interim: Bool
        let local: Bool
        let sender: String?
        let thumb: Bool
        let imageURL: String?
    }
    private static let lock = NSLock()
    private static var written = Set<String>()   // id|agent this process already appended
    static var directory: URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #else
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
        let dir = base.appendingPathComponent("Agents/archive", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static let dayFormatter = ISO8601DateFormatter()   // used under lock
    static func row(_ agent: Agent, _ m: Msg) -> Row {
        let kind: String = { switch m.kind { case .user: return "user"; case .agent: return "agent"; case .thinking: return "thinking" } }()
        return Row(id: m.id, agent: agent.rawValue, time: m.time.timeIntervalSince1970, text: m.text, kind: kind,
                   project: m.project, fromApp: m.fromApp, interim: m.interim, local: m.local, sender: m.sender, thumb: m.thumb, imageURL: m.imageURL)
    }
    static func append(_ agent: Agent, _ m: Msg) {
        let key = m.id + "|" + agent.rawValue
        lock.lock(); defer { lock.unlock() }
        if written.contains(key) { return }
        written.insert(key)
        let kind: String = { switch m.kind { case .user: return "user"; case .agent: return "agent"; case .thinking: return "thinking" } }()
        let row = Row(id: m.id, agent: agent.rawValue, time: m.time.timeIntervalSince1970, text: m.text, kind: kind,
                      project: m.project, fromApp: m.fromApp, interim: m.interim, local: m.local, sender: m.sender, thumb: m.thumb, imageURL: m.imageURL)
        let day = String(dayFormatter.string(from: m.time).prefix(10))   // YYYY-MM-DD (UTC); formatter cached (was one per message)
        // live (2026-10-27): encode + append on a serial background queue (was a synchronous file write on main per message)
        io.async {
            guard let data = try? JSONEncoder().encode(row), let line = String(data: data, encoding: .utf8) else { return }
            let file = directory.appendingPathComponent("messages-\(day).jsonl")
            let payload = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: file.path) {
                if let h = try? FileHandle(forWritingTo: file) { defer { try? h.close() }; _ = try? h.seekToEnd(); try? h.write(contentsOf: payload) }
            } else {
                try? payload.write(to: file, options: .atomic)
            }
        }
    }
    private static let io = DispatchQueue(label: "agents.archive", qos: .utility)
}

/// launch (2026-10-27): the chat's last 12 h window saved on device, so a cold launch shows the latest messages in the
/// first frame instead of a blank feed that fills (and visibly scrolls) while the ntfy history downloads.
enum UISnapshot {
    struct File: Codable { var at: Double; var rows: [MessageArchive.Row]; var acks: [String: [AckEvent]]; var seen: [String]? = nil }
    static var url: URL { MessageArchive.directory.deletingLastPathComponent().appendingPathComponent("ui-snapshot.json") }
}

/// launch QA timeline (Documents/Agents/launch_timing.jsonl): process start -> chat on screen at the latest message.
enum LaunchTiming {
    /// Wall time of the latest scenePhase == .active. Used to measure how long after a reopen the first scroll can move.
    static var lastActiveAt = Date()
    static let processStart: Double = {
        var kp = kinfo_proc(); var size = MemoryLayout<kinfo_proc>.stride; var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let t = kp.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1e6
    }()
    private static var file: URL { MessageArchive.directory.deletingLastPathComponent().appendingPathComponent("launch_timing.jsonl") }
    private static var marks: Set<String> = []
    /// once = log only the first occurrence per process.
    static func mark(_ ev: String, once: Bool = true, _ extra: [String: Any] = [:]) {
        if once { if marks.contains(ev) { return }; marks.insert(ev) }
        let now = Date().timeIntervalSince1970
        var o: [String: Any] = ["ev": ev, "t": now, "ms": Int((now - processStart) * 1000), "pid": Int(getpid())]
        for (k, v) in extra { o[k] = v }
        guard let d = try? JSONSerialization.data(withJSONObject: o), let line = String(data: d, encoding: .utf8) else { return }
        NSLog("[Launch] %@", line)
        let payload = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: file) { defer { try? h.close() }; _ = try? h.seekToEnd(); try? h.write(contentsOf: payload) }
        else { try? payload.write(to: file, options: .atomic) }
    }
}

@MainActor final class Store: ObservableObject {
    static let shared = Store()
    // live (2026-10-27): not @Published. During a backlog (bulk) a change only marks the feed dirty; one objectWillChange
    // goes out at endBulk (or at once when a live socket message lands), instead of one SwiftUI invalidation (and a full
    // ChatView body pass) per ingested event.
    var msgs: [Agent: [Msg]] = [:] { willSet { feedWillChange() } didSet { feedRev &+= 1 } }
    var mails: [String: MailInfo] = [:] { willSet { feedWillChange() } didSet { feedRev &+= 1 } }
    @Published var usage: UsageSnapshot?
    var compactions: [CompactInfo] = [] { willSet { feedWillChange() } didSet { feedRev &+= 1 } }
    /// A compaction in progress (start seen, no end yet, started within the last 30 min).
    func compacting(_ a: Agent) -> CompactInfo? {
        compactions.last { $0.agent == a && $0.end == nil && ($0.start.map { Date().timeIntervalSince($0) < 1800 } ?? false) }
    }
    @Published var sentTick = 0
    var acks: [String: [AckEvent]] = [:] { willSet { feedWillChange() } }     // "agent|hash" -> acks
    @Published var lastRead: [String: Double] = (UserDefaults.standard.dictionary(forKey: "lastRead") as? [String: Double]) ?? [:]
    @Published var projects: [Project] = {
        if let d = UserDefaults.standard.data(forKey: "projects"), let p = try? JSONDecoder().decode([Project].self, from: d) { return p }
        return []
    }()
    private var currentProject: [Agent: String] = [:]   // project of the last user message to each agent
    var allProjects: [Project] { [defaultProject] + projects.sorted { $0.createdAt < $1.createdAt } }
    func project(_ id: String) -> Project { allProjects.first { $0.id == id } ?? defaultProject }
    func msgs(_ a: Agent, _ p: String) -> [Msg] { (msgs[a] ?? []).filter { $0.project == p } }
    /// True while a background since=all backfill is writing older ntfy history to disk only.
    private var archiveOnly = false
    /// Keep in-memory/UI messages inside chatUIWindow; never drop local/failed/pending bubbles.
    private func keepInMemory(_ m: Msg) -> Bool {
        if m.local || m.failed || pending[m.id] != nil { return true }
        return Date().timeIntervalSince(m.time) <= chatUIWindow
    }
    private func trimToWindow(_ arr: [Msg]) -> [Msg] {
        let cutoff = Date().addingTimeInterval(-chatUIWindow)
        return arr.filter { $0.time >= cutoff || $0.local || $0.failed || pending[$0.id] != nil }
    }
    /// Agents by the PC's routing rank (best first); default order when there's no snapshot.
    var ranked: [Agent] {
        let r = (usage?.rank ?? []).compactMap { Agent(rawValue: $0) }
        return r + [Agent.claude, .codex, .grok].filter { !r.contains($0) }
    }
    var nextAgent: Agent? {
        guard let a = usage?.rank?.first.flatMap({ Agent(rawValue: $0) }), (usage?.agents[a.rawValue]?.score ?? 0) > 0 else { return nil }
        return a
    }
    var active = true                                         // app in foreground (set from scenePhase)
    /// The chat on screen (nil = none). Also remembers per project whether you follow the group or an agent chat, so a
    /// reply notification opens the chat you actually use (kind "group" vs "agent").
    var viewing: Chat? { didSet { if let v = viewing { lastViewedIsGroup[v.project] = v.isGroup } } }
    var lastViewedIsGroup: [String: Bool] = [:]
    /// True if a reply from `a` in project `p` is already visible on screen (that agent's chat or the project's group).
    func isShowing(_ a: Agent?, _ p: String) -> Bool {
        guard active, let v = viewing, v.project == p else { return false }
        return v.isGroup || (a != nil && v.agent == a)
    }

    // ---- launch (2026-10-27): open at the latest message, no visible scroll-through ----
    /// Bumped on every feed change (msgs / mails / compactions), so ChatView rebuilds its items only when the feed changed.
    private(set) var feedRev = 0
    /// True while a backlog (initial 12 h history, foreground catch-up) is being ingested. ChatView keeps showing the
    /// feed it had and applies the whole backlog in one update at the end (no per-batch re-render, no follow-scroll).
    @Published private(set) var bulk = false
    private var bulkDepth = 0
    private var bulkDirty = false
    private func feedWillChange() { if bulkDepth > 0 { bulkDirty = true } else { objectWillChange.send() } }
    /// Show what the backlog merged so far (a live socket message arrived): one SwiftUI update, in place.
    private func flushBulk() { guard bulkDirty else { return }; bulkDirty = false; objectWillChange.send() }
    private func beginBulk() { bulkDepth += 1; if bulkDepth == 1 { bulk = true; LaunchTiming.mark("bulk_start", once: false) } }
    private func endBulk() {
        bulkDepth = max(0, bulkDepth - 1)
        guard bulkDepth == 0 else { return }
        flushBulk()
        bulk = false
        LaunchTiming.mark("bulk_end", once: false, ["msgs": msgs.values.reduce(0) { $0 + $1.count }])
        markReadIfViewing(); updateBadge(); saveSnapshotNow()
    }
    private(set) var restoredFromSnapshot = false
    private var snapshotAt: Double = 0
    /// ids whose whole effect is in the snapshot (agent-topic events, acks): saved with it, skipped by the launch reconcile.
    private var persistSeen = Set<String>()
    init() { _ = Self.qaNtfy; loadSnapshot() }
    private func loadSnapshot() {
        guard GroupFixtures.state == nil, !CommandLine.arguments.contains("--qa-no-snapshot"),
              let d = try? Data(contentsOf: UISnapshot.url), let f = try? JSONDecoder().decode(UISnapshot.File.self, from: d) else { return }
        let now = Date().timeIntervalSince1970
        let cutoff = now - chatUIWindow
        // QA: --qa-stale-hours N = act as if the phone was away N hours (drop the newest N h; the fetch must catch up).
        var top = now + 60
        if let i = CommandLine.arguments.firstIndex(of: "--qa-stale-hours"), CommandLine.arguments.indices.contains(i + 1), let h = Double(CommandLine.arguments[i + 1]) {
            top = now - h * 3600; lastTime = top
        }
        var out: [Agent: [Msg]] = [:]
        for r in f.rows where r.time >= cutoff && r.time <= top && deletedProjects[r.project] == nil {
            guard let a = Agent(rawValue: r.agent) else { continue }
            var m = Msg(id: r.id, time: Date(timeIntervalSince1970: r.time), text: r.text, kind: r.kind == "user" ? .user : r.kind == "thinking" ? .thinking : .agent)
            m.fromApp = r.fromApp; m.project = r.project; m.interim = r.interim; m.sender = r.sender; m.thumb = r.thumb; m.imageURL = r.imageURL
            out[a, default: []].append(m)
            seen.insert(r.id)
        }
        for a in out.keys {
            out[a]!.sort { $0.time < $1.time }
            if let u = out[a]!.last(where: { $0.kind == .user }) { currentProject[a] = u.project }
        }
        msgs = out
        acks = f.acks.mapValues { $0.filter { $0.at <= top } }.filter { !$0.value.isEmpty }
        restoredFromSnapshot = !out.isEmpty
        snapshotAt = min(f.at, top)
        if top > now, let ids = f.seen { seen.formUnion(ids); persistSeen.formUnion(ids) }   // (QA stale mode: re-fetch)
        LaunchTiming.mark("snapshot_loaded", ["msgs": out.values.reduce(0) { $0 + $1.count }])
    }
    private var snapSaveScheduled = false
    /// Debounced save after live messages (at most every 10 s).
    private func scheduleSnapshotSave() {
        guard GroupFixtures.state == nil, !snapSaveScheduled, bulkDepth == 0 else { return }
        snapSaveScheduled = true
        Task { @MainActor in try? await Task.sleep(for: .seconds(10)); snapSaveScheduled = false; saveSnapshotNow() }
    }
    func saveSnapshotNow() {
        guard GroupFixtures.state == nil, !archiveOnly else { return }
        let cutoff = Date().timeIntervalSince1970 - chatUIWindow
        let rows = msgs.flatMap { a, l in l.filter { !$0.local && !$0.failed && $0.time.timeIntervalSince1970 >= cutoff }.map { MessageArchive.row(a, $0) } }
        let f = UISnapshot.File(at: Date().timeIntervalSince1970, rows: rows, acks: acks.mapValues { $0.filter { $0.at >= cutoff } }.filter { !$0.value.isEmpty },
                                seen: persistSeen.count < 60000 ? Array(persistSeen) : nil)
        let url = UISnapshot.url
        Task.detached(priority: .utility) { if let d = try? JSONEncoder().encode(f) { try? d.write(to: url, options: .atomic) } }
    }

    // ---- history: a brand-new or empty chat is blank right away; "Loading" only while the first fetch is really in flight ----
    @Published var historyLoaded = false
    let launchedAt = Date().timeIntervalSince1970

    // ---- delete project (user-created only; the built-in Project Session can't be deleted) ----
    /// Tombstones so ntfy's cached history never brings a deleted project (or its messages) back: id -> deletedAt,
    /// lowercased name -> deletedAt (messages are matched to projects by their "[Project: name]" prefix).
    private(set) var deletedProjects: [String: Double] = (UserDefaults.standard.dictionary(forKey: "deletedProjects") as? [String: Double]) ?? [:]
    private var deletedNames: [String: Double] = (UserDefaults.standard.dictionary(forKey: "deletedProjectNames") as? [String: Double]) ?? [:]
    private let deletedSentinel = "__deleted__"
    /// The PC's routing test thread: never shown in the app.
    nonisolated static func hiddenProject(_ p: Project) -> Bool { p.id == "p-testroute" || p.projectSlug == "test-route" }
    func canDelete(_ p: Project) -> Bool { p.id != defaultProjectId && p.id.hasPrefix("p-") }
    /// Removes the project and everything hanging off it on this device; `announce` syncs the other device
    /// (robot,projectdelete on example-group) and the PC bridge (robot,projectdelete on example-to-pc: its per-thread
    /// sub-agent entry). Returns what was removed (for the log/report).
    @discardableResult func deleteProject(_ id: String, name hint: String? = nil, at: Double = Date().timeIntervalSince1970, announce: Bool = true) -> [String] {
        guard id != defaultProjectId, id.hasPrefix("p-") else { NSLog("[Store] refusing to delete built-in project %@", id); return [] }
        let name = projects.first { $0.id == id }?.name ?? hint
        var removed: [String] = []
        deletedProjects[id] = max(deletedProjects[id] ?? 0, at); UserDefaults.standard.set(deletedProjects, forKey: "deletedProjects")
        if let name { deletedNames[name.lowercased()] = max(deletedNames[name.lowercased()] ?? 0, at); UserDefaults.standard.set(deletedNames, forKey: "deletedProjectNames") }
        if projects.contains(where: { $0.id == id }) { projects.removeAll { $0.id == id }; saveProjects(); removed.append("project") }
        var nMsgs = 0
        for a in Agent.allCases {
            let gone = (msgs[a] ?? []).filter { $0.project == id }
            for m in gone { pending[m.id] = nil; retrying.remove(m.id); reactions[m.id] = nil; tapbackFailed.remove(m.id) }
            nMsgs += gone.count
            if !gone.isEmpty { msgs[a]?.removeAll { $0.project == id } }
            lastRead[readKey(a, id)] = nil
            if currentProject[a] == id { currentProject[a] = nil }
        }
        removed.append("\(nMsgs) messages")
        UserDefaults.standard.set(lastRead, forKey: "lastRead"); UserDefaults.standard.set(reactions, forKey: "reactions")
        if groupTargets[id] != nil { removed.append("chooser choice") }; setGroupTarget(id, nil)
        if threadSubagents.removeValue(forKey: id) != nil { removed.append("sub-agent flag") }
        UserDefaults.standard.set(threadSubagents, forKey: "threadSubagents")
        lastViewedIsGroup[id] = nil
        removed += Voice.shared.dropProject(id)                  // hold drafts, an in-progress take, its corrector
        removed += Updates.shared.dropProject(id)                // Updates entries stop routing to it
        // Notification routes: delivered + scheduled notifications for it, and a pending tap.
        let c = UNUserNotificationCenter.current()
        c.getDeliveredNotifications { list in
            let ids = list.filter { ($0.request.content.userInfo["project"] as? String) == id }.map(\.request.identifier)
            if !ids.isEmpty { c.removeDeliveredNotifications(withIdentifiers: ids) }
        }
        c.getPendingNotificationRequests { list in
            let ids = list.filter { ($0.content.userInfo["project"] as? String) == id }.map(\.identifier)
            if !ids.isEmpty { c.removePendingNotificationRequests(withIdentifiers: ids) }
        }
        if case .chat(let ch)? = NavRouter.shared.pending, ch.project == id { NavRouter.shared.pending = nil }
        NavRouter.shared.closeProject(id)                       // pops it if it's on screen
        if viewing?.project == id { viewing = nil }
        updateBadge()
        NSLog("[Store] deleted project %@ (%@): %@", id, name ?? "?", removed.joined(separator: ", "))
        if announce {
            let obj: [String: Any] = ["type": "projectdelete", "id": id, "name": name ?? "", "at": at]
            publishControl(obj, title: "projectdelete", tags: "robot,projectdelete", topic: "/" + groupTopic)   // other device
            publishControl(obj, title: "projectdelete", tags: "robot,projectdelete")                           // PC bridge
        }
        return removed
    }
    private func deletedName(_ n: String, at t: Double) -> Bool { (deletedNames[n.lowercased()]).map { t <= $0 + 2 } ?? false }

    // ---- first-message chooser: group send target per project ("all" or an agent rawValue; nil = not chosen yet) ----
    @Published var groupTargets: [String: String] = (UserDefaults.standard.dictionary(forKey: "groupTargets") as? [String: String]) ?? [:]
    func setGroupTarget(_ pid: String, _ t: String?) {
        groupTargets[pid] = t
        UserDefaults.standard.set(groupTargets, forKey: "groupTargets")
    }

    // ---- 👍: tapback on an agent bubble (sends "go", no bubble) and a lone typed 👍 (bubble 👍, agent gets "go") ----
    @Published var reactions: [String: String] = (UserDefaults.standard.dictionary(forKey: "reactions") as? [String: String]) ?? [:]
    @Published var tapbackFailed: Set<String> = []
    private var tapbacks: [String: [Double]] = (UserDefaults.standard.dictionary(forKey: "tapbacks") as? [String: [Double]]) ?? [:]
    nonisolated static func isThumbs(_ s: String) -> Bool {
        let u = Array(s.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        guard let f = u.first, f.value == 0x1F44D, u.count <= 3 else { return false }
        return u.dropFirst().allSatisfy { (0x1F3FB...0x1F3FF).contains($0.value) || $0.value == 0xFE0F }
    }
    /// Tap a reaction on an agent bubble. Same reaction again = remove the badge (sends nothing). 👍 sends "go" to the
    /// agent that wrote the message (Title: tapback, so the echo is hidden: no bubble from you).
    func react(_ m: Msg, _ a: Agent, _ r: String) {
        tapbackFailed.remove(m.id)
        if reactions[m.id] == r { reactions[m.id] = nil; UserDefaults.standard.set(reactions, forKey: "reactions"); return }
        reactions[m.id] = r; UserDefaults.standard.set(reactions, forKey: "reactions")
        guard r == "👍" else { return }
        let p = project(m.project)
        let text = p.id == defaultProjectId ? "go" : "[Project: \(p.name)] go"
        noteTapback(a, Date().timeIntervalSince1970)
        NSLog("[Store] tapback 👍 -> go to %@ (msg %@)", a.rawValue, m.id)
        Task { @MainActor in
            for wait in [0.0, 3, 10] {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                if await post(text, to: a, project: p.id == defaultProjectId ? nil : p.name, title: "tapback", tags: routeTags(p, a)) { return }
            }
            tapbackFailed.insert(m.id); NSLog("[Store] tapback to %@ not sent", a.rawValue)
        }
    }
    private func noteTapback(_ a: Agent, _ t: Double) {
        tapbacks[a.rawValue] = Array(((tapbacks[a.rawValue] ?? []) + [t]).suffix(30))
        UserDefaults.standard.set(tapbacks, forKey: "tapbacks")
    }
    private func tapbackNear(_ a: Agent, _ t: Double) -> Bool { (tapbacks[a.rawValue] ?? []).contains { t - $0 > -10 && t - $0 < 600 } }

    // ---- sub-agents switch (PC reports the real state; protocol in voice_receiver.py "Sub-agents toggle") ----
    struct SubagentState: Equatable { var on: Bool; var live: Bool; var restartNeeded: Bool; var note: String; var at: Double }
    @Published var subagents: [Agent: SubagentState] = [:]       // last state REPORTED by the PC (never optimistic)
    @Published var subagentsPending: Set<Agent> = []
    @Published var subagentsError: [Agent: String] = [:]
    @Published var threadSubagents: [String: Bool] = (UserDefaults.standard.dictionary(forKey: "threadSubagents") as? [String: Bool]) ?? [:]
    func setSubagents(_ a: Agent, on: Bool, scope: String = "agent", sessionID: String? = nil) {
        var body: [String: Any] = ["type": "subagents", "agent": a.rawValue, "on": on, "scope": scope, "at": Date().timeIntervalSince1970]
        if let sessionID { body["session_id"] = sessionID; threadSubagents[sessionID] = on; UserDefaults.standard.set(threadSubagents, forKey: "threadSubagents") }
        if scope == "agent" { subagentsPending.insert(a); subagentsError[a] = nil }
        publishControl(body, title: "subagents", tags: "robot,subagents")
        if scope == "agent" {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(15))
                if self.subagentsPending.contains(a) { self.subagentsPending.remove(a); self.subagentsError[a] = "PC didn't answer" }
            }
        }
    }
    /// "/" commands: ask the PC to re-extract every CLI's commands and re-publish the manifests (robot,slashquery).
    func slashQuery() {
        publishControl(["type": "slashquery", "at": Date().timeIntervalSince1970], title: "slashquery", tags: "robot,slashquery")
    }
    /// A key for a picker a "/" command opened in that agent's CLI (↑ ↓ ⏎ Esc ...). No "text" field: nothing is typed as a message.
    func slashKey(_ key: String, to a: Agent) {
        publishControl(["type": "slashkey", "agent": a.rawValue, "key": key, "at": Date().timeIntervalSince1970], title: "slashkey", tags: "robot,slashkey")
    }
    func querySubagents() {
        publishControl(["type": "subagents", "agent": "all", "query": true, "at": Date().timeIntervalSince1970], title: "subagents", tags: "robot,subagents")
    }
    /// Tagged control message on example-to-pc (the PC receiver's control topic; the app never subscribes to it).
    private func publishControl(_ obj: [String: Any], title: String, tags: String, topic: String = "/example-to-pc") {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
        Task { @MainActor in
            for attempt in 0..<2 {
                if var req = request(topic) {
                    req.httpMethod = "POST"; req.httpBody = body
                    req.setValue(title, forHTTPHeaderField: "Title"); req.setValue(tags, forHTTPHeaderField: "Tags")
                    if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 { return }
                }
                if attempt == 0 { await discover() }
            }
            NSLog("[Store] control %@ not delivered", title)
        }
    }
    private var seen = Set<String>()
    private var started = false
    private var lastTime: Double { get { UserDefaults.standard.double(forKey: "lastTime") } set { UserDefaults.standard.set(newValue, forKey: "lastTime") } }
    private var topics: String { (Agent.allCases.map(\.topic) + [groupTopic, updatesTopic, EnforcerTopics.topic]).joined(separator: ",") }   // + AGENTS.md enforcer (Enforcer.swift)

    /// QA (simulator): --qa-ntfy <url> points every poll/socket/publish at a local stand-in server (tmp/live/fakentfy.py).
    nonisolated static let qaNtfy: String? = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--qa-ntfy"), a.indices.contains(i + 1) else { return nil }
        UserDefaults.standard.set(a[i + 1], forKey: "ntfyBase")      // BlackScreenWatch reads ntfyBase directly
        return a[i + 1]
    }()
    private var base: String {
        get { Self.qaNtfy ?? UserDefaults.standard.string(forKey: "ntfyBase") ?? defaultBase }
        set { UserDefaults.standard.set(newValue, forKey: "ntfyBase") }
    }
    func request(_ path: String) -> URLRequest? {
        guard let u = URL(string: base + path) else { return nil }
        var r = URLRequest(url: u)
        r.setValue("Bearer \(ntfyToken)", forHTTPHeaderField: "Authorization")
        return r
    }

    /// Reads the PC's latest tunnel URL from the public config topic; caches it.
    @discardableResult func discover() async -> Bool {
        if Self.qaNtfy != nil { return true }
        guard let u = URL(string: sweepURL), let (data, _) = try? await URLSession.shared.data(from: u) else { return false }
        struct Cfg: Decodable { let type: String?; let url: String? }
        let last = String(decoding: data, as: UTF8.self).split(separator: "\n").reversed().lazy.compactMap { l -> String? in
            guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(l.utf8)), let m = e.message,
                  let c = try? JSONDecoder().decode(Cfg.self, from: Data(m.utf8)), c.type == "ntfy-server" else { return nil }
            return c.url
        }.first
        guard let url = last?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), url.hasPrefix("http") else { return false }
        if url != base { NSLog("[Store] server -> %@", url); base = url }
        return true
    }

    // ---- live socket health (2026-10-24 group-lag fix) ----
    // A WebSocket through the cloudflared tunnel can go half-dead (iOS suspends the app, Wi-Fi/cell switch, tunnel
    // hiccup): receive() then just waits, with no error, until TCP gives up minutes later, and the chat sits 5-10
    // minutes behind the CLIs. ntfy sends a keepalive frame every 45 s, so: ping every 20 s, and if no frame for 70 s
    // (or a ping fails) drop the socket and reconnect at once with since=lastTime. On foreground: reconnect + poll.
    private var wsTask: URLSessionWebSocketTask?
    private var wsLastFrame = Date()
    private var wsKicked = false
    private var wsWatchdogStarted = false
    private var lastSnapshot = Date.distantPast
    /// Reconcile from the server, not from whatever the socket happened to deliver: on foreground a full snapshot of
    /// the UI window (<= once a minute), otherwise since=lastTime-15 min. ingest() dedupes by id, so re-reads are free,
    /// and late acks (e.g. the PC's transcript truth check flipping 'not picked up' to delivered) always land.
    func reconnectLive(_ why: String) {
        if why == "foreground" && Date().timeIntervalSince(lastSnapshot) > 60 {
            lastSnapshot = Date()
            Task { await fetch(since: String(Int(max(0, lastTime - 900))), live: true); await fetch(since: chatUISince, live: true) }
        } else {
            Task { await fetch(since: String(Int(max(0, lastTime - 900))), live: true) }
        }
        guard let t = wsTask else { return }
        if why == "foreground" && Date().timeIntervalSince(wsLastFrame) < 30 { return }   // socket demonstrably alive
        NSLog("[Store] ws reconnect: %@", why)
        wsKicked = true; wsTask = nil
        t.cancel(with: .goingAway, reason: nil)          // receive() throws -> start() loop reconnects
    }
    private func startWsWatchdog() {
        guard !wsWatchdogStarted else { return }
        wsWatchdogStarted = true
        Task { @MainActor in
            while true {
                try? await Task.sleep(for: .seconds(10))
                guard let t = wsTask else { continue }
                if Date().timeIntervalSince(wsLastFrame) > 70 { reconnectLive("no frame for 70s"); continue }
                if Int(Date().timeIntervalSince1970) % 20 < 10 {
                    t.sendPing { [weak self] err in
                        guard err != nil else { return }
                        Task { @MainActor in if let self, self.wsTask === t { self.reconnectLive("ping failed") } }
                    }
                }
            }
        }
    }

    /// While the app stays in the foreground, the socket can miss one topic (Claude) while
    /// another (Grok) still arrives and advances lastTime. A since=lastTime poll then skips the
    /// earlier reply. Overlap-poll every 4s so a published reply shows within a few seconds.
    private var livePollStarted = false
    private var livePollInFlight = false
    private func startLivePoll() {
        guard !livePollStarted else { return }
        livePollStarted = true
        Task { @MainActor in
            while true {
                try? await Task.sleep(for: .seconds(4))
                guard active, GroupFixtures.state == nil, !livePollInFlight else { continue }
                livePollInFlight = true
                await fetch(since: String(Int(max(0, lastTime - 120))), live: true)
                livePollInFlight = false
            }
        }
    }
    /// Catch a reply that the socket missed; lastTime may already have moved past it on another topic.
    func catchUpLive() {
        Task { await fetch(since: String(Int(max(0, lastTime - 120))), live: true) }
    }

    func start() {
        guard !started else { return }
        started = true
        startWsWatchdog()
        startLivePoll()
        lastSnapshot = Date()             // the launch reconcile below covers the first foreground's snapshot fetch
        Task {
            await discover()
            for p in projects where Self.hiddenProject(p) { deleteProject(p.id, announce: false) }   // drop the PC test thread if it got in
            // live (2026-10-27): the socket opens at once (since = a minute ago) so replies sent now show immediately; it
            // no longer waits behind the 12 h download (6-10 s on the phone). With a snapshot, catch up only on what is
            // newer than it, then reconcile the 12 h window in the background (ids already applied are skipped off main).
            let launchAt = Date().timeIntervalSince1970
            Task { await runSocket(firstSince: String(Int(launchAt - 60))) }
            let from = min(lastTime > 0 ? lastTime : snapshotAt, snapshotAt)
            if restoredFromSnapshot, from > launchAt - chatUIWindow {
                await fetch(since: String(Int(from - 900)), live: false)
                historyLoaded = true
                resumeOutbox("launch")
                LaunchTiming.mark("history_loaded", ["msgs": msgs.values.reduce(0) { $0 + $1.count }, "quick": true])
                await fetch(since: chatUISince, live: false)
                LaunchTiming.mark("reconcile_done", ["msgs": msgs.values.reduce(0) { $0 + $1.count }])
            } else {
                // UI: only the last ~12h into memory (fast). Full history is archived on disk for training.
                await fetch(since: chatUISince, live: false)
                historyLoaded = true
                resumeOutbox("launch")
                LaunchTiming.mark("history_loaded", ["msgs": msgs.values.reduce(0) { $0 + $1.count }])
            }
            SlashCommands.shared.requestIfStale()          // "/" command lists missing or > 6 h old: the PC re-publishes them
            if UserDefaults.standard.dictionary(forKey: "lastRead") == nil { markRead(.group(defaultProjectId)) }   // first launch: history isn't "unread"
            updateBadge()
            Task { await backfillArchiveIfNeeded() }
        }
    }
    /// Live: WebSocket (the tunnel doesn't pass /json streaming). Reconnect ~2s, re-discover on failure.
    private func runSocket(firstSince: String) async {
            var first: String? = firstSince
            while true {
                // after a long gap, catch up with one batched poll first so the socket's replay is all duplicates
                // (one frame per message used to re-render the feed and follow-scroll it for 10-15 s).
                if first == nil, lastTime > 0, Date().timeIntervalSince1970 - lastTime > 600 { await fetch(since: String(Int(lastTime - 900)), live: true) }
                let ws = base.replacingOccurrences(of: "https://", with: "wss://").replacingOccurrences(of: "http://", with: "ws://")
                let since = first ?? (lastTime > 0 ? String(Int(lastTime - 900)) : "all")   // 15 min overlap: late/backfilled posts are never skipped
                first = nil
                if let u = URL(string: "\(ws)/\(topics)/ws?since=\(since)") {
                    var req = URLRequest(url: u)
                    req.setValue("Bearer \(ntfyToken)", forHTTPHeaderField: "Authorization")
                    let task = URLSession.shared.webSocketTask(with: req)
                    wsTask = task; wsLastFrame = Date()
                    task.resume()
                    var gotFrame = false
                    do {
                        while true {
                            let frame = try await task.receive()
                            wsLastFrame = Date()
                            if !gotFrame { gotFrame = true; resumeOutbox("socket up") }
                            switch frame {
                            case .string(let line): decode(line, live: true); flushBulk()
                            case .data(let d): decode(String(decoding: d, as: UTF8.self), live: true); flushBulk()
                            @unknown default: break
                            }
                        }
                    } catch {
                        NSLog("[Store] ws closed: %@", "\(error)")
                        task.cancel(with: .goingAway, reason: nil)
                        if wsTask === task { wsTask = nil }
                        if !wsKicked { await discover() }
                    }
                }
                if wsKicked { wsKicked = false; continue }      // forced reconnect (foreground / stale): no 2 s wait
                try? await Task.sleep(for: .seconds(2))
            }
    }

    /// One-shot poll (also used by iOS background refresh). Re-discovers the server on failure/403 and retries once.
    func fetch(since: String, live: Bool) async {
        for attempt in 0..<2 {
            if let req = request("/\(topics)/json?poll=1&since=\(since)"),
               let (data, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                // Decode off the main actor, then ingest in small batches with a yield between them, so a big
                // history load at launch doesn't block the main thread for seconds (BlackScreenWatch freeze alerts).
                let known = seen
                let events: [NtfyEvent] = await Task.detached(priority: .userInitiated) {
                    let dec = JSONDecoder()
                    let all = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { try? dec.decode(NtfyEvent.self, from: Data($0.utf8)) }
                    return Store.unapplied(all, seen: known)
                }.value
                // launch: a backlog (> 3 new messages) is applied as one feed update (ChatView holds its frame meanwhile).
                let fresh = events.reduce(0) { $0 + (!seen.contains($1.id) ? 1 : 0) }
                if fresh > 3 { beginBulk() }
                // live (2026-10-27): yield by time (every ~10 ms of work), not every 40 events. Each main-actor yield costs
                // ~150 ms of wall time here (measured in the simulator), so 100 yields made a 0.4 s ingest take 15 s.
                var tIngest = 0.0, tYield = 0.0, worst = 0.0, yields = 0
                var slice = CFAbsoluteTimeGetCurrent()
                for e in events {
                    let a = CFAbsoluteTimeGetCurrent()
                    ingest(e, live: live)
                    let b = CFAbsoluteTimeGetCurrent(); tIngest += b - a; worst = max(worst, b - a)
                    if b - slice > 0.010 { await Task.yield(); yields += 1; slice = CFAbsoluteTimeGetCurrent(); tYield += slice - b }
                }
                if fresh > 3 { endBulk() }
                LaunchTiming.mark("fetch_stats", once: false, ["since": since, "events": events.count, "fresh": fresh, "ingest_ms": Int(tIngest * 1000), "yield_ms": Int(tYield * 1000), "yields": yields, "worst_ms": Int(worst * 1000)])
                return
            }
            if attempt == 0 { await discover() }
        }
    }

    func poll() async { await fetch(since: String(Int(lastTime)), live: true) }

    /// One-time: pull ntfy since=all and append older messages to MessageArchive without bloating the chat UI.
    private func backfillArchiveIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: "msgArchiveBackfillDone") else { return }
        NSLog("[Store] archive backfill starting (since=all, disk only)")
        archiveOnly = true
        await fetch(since: "all", live: false)
        archiveOnly = false
        for a in Agent.allCases { if let arr = msgs[a] { msgs[a] = trimToWindow(arr) } }
        UserDefaults.standard.set(true, forKey: "msgArchiveBackfillDone")
        NSLog("[Store] archive backfill done -> %@", MessageArchive.directory.path)
    }

    /// Off main: drop what was already applied (ids), non-message frames, and all but the newest usage snapshot.
    nonisolated static func unapplied(_ all: [NtfyEvent], seen: Set<String>) -> [NtfyEvent] {
        var ids = Set<String>(), out: [NtfyEvent] = []
        let lastUsage = all.lastIndex { $0.topic == groupTopic && ($0.tags ?? []).contains("usage") }
        for (i, e) in all.enumerated() where e.event == "message" && !seen.contains(e.id) && ids.insert(e.id).inserted {
            if e.topic == groupTopic, (e.tags ?? []).contains("usage"), i != lastUsage { continue }
            out.append(e)
        }
        return out
    }

    private func decode(_ line: String, live: Bool) {
        guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)) else { return }
        ingest(e, live: live)
    }

    /// A long agent reply (over ntfy's 4 KB body limit) is published whole as a text attachment with a short preview
    /// as the message. Fetch the file and ingest ONE message with the full text (same id/time/tags). Falls back to the
    /// preview only if the file cannot be fetched after a few tries.
    private var fullFetching: Set<String> = []
    /// ntfy's stub message for a body that was too big ("You received a file: attachment.txt").
    nonisolated static func isFileStub(_ m: String?) -> Bool {
        (m ?? "").trimmingCharacters(in: .whitespacesAndNewlines).range(of: #"^You received a file: \S+$"#, options: .regularExpression) != nil
    }
    nonisolated static func isTextAttachment(_ a: NtfyAttachment?) -> Bool {
        guard let n = a?.name?.lowercased() else { return false }
        return n.hasSuffix(".txt") || n.hasSuffix(".md")
    }
    private func ingestResolvingFullText(_ e: NtfyEvent, live: Bool) -> Bool {
        let tg = e.tags ?? []
        let agentReply = tg.contains("robot") && !tg.contains("operator") && !tg.contains("from-you")
        let ownLong = !tg.contains("robot") && Self.isFileStub(e.message)      // allagents: his own >4 KB send (app/voice)
        guard e.event == "message", Agent(topic: e.topic) != nil, let att = e.attachment, Self.isTextAttachment(att),
              agentReply || ownLong, !seen.contains(e.id) else { return false }
        if fullFetching.contains(e.id) { return true }
        fullFetching.insert(e.id)
        Task { @MainActor in
            var full: String? = nil
            for attempt in 0..<4 {
                if let d = await fetchFile(att.url), let t = String(data: d, encoding: .utf8), !t.isEmpty { full = t; break }
                try? await Task.sleep(for: .milliseconds(800 * (attempt + 1)))
            }
            if full == nil { NSLog("[Store] full text of %@ unavailable, showing the preview", e.id) }
            fullFetching.remove(e.id)
            ingest(NtfyEvent(id: e.id, time: e.time, event: e.event, topic: e.topic, message: full ?? e.message, tags: e.tags, title: e.title), live: live)
        }
        return true
    }

    private func ingest(_ e: NtfyEvent, live: Bool) {
        if ingestResolvingFullText(e, live: live) { return }
        guard e.event == "message", let rawText = e.message, !seen.contains(e.id) else { return }
        seen.insert(e.id)
        if (e.tags ?? []).contains("robot"), e.time > lastPCSignal { lastPCSignal = e.time }   // event time: a replayed old ack never makes the PC look alive
        if e.topic != groupTopic ? Agent(topic: e.topic) != nil : (e.tags ?? []).contains("ack") { persistSeen.insert(e.id) }
        // codexstatus: Codex replies carry raw <oai-mem-citation> blocks; hide them like the Codex TUI (before hashing/dedup).
        let text = e.topic == Agent.codex.topic ? stripCodexCitations(rawText) : rawText
        if text.isEmpty && !rawText.isEmpty { return }
        if e.topic == updatesTopic { Task { await Updates.shared.ingest(e, live: live) }; return }    // Updates tab feed (Updates.swift)
        if e.topic == EnforcerTopics.topic { Enforcer.shared.ingest(e, live: live); return }
                // AGENTS.md enforcer suggestions (Enforcer.swift)
        let tags = e.tags ?? []
        if e.topic == groupTopic {
            if tags.contains("mail"), let m = try? JSONDecoder().decode(MailEvent.self, from: Data(text.utf8)) { ingestMail(m) }
            if tags.contains("ack"), let k = try? JSONDecoder().decode(AckEvent.self, from: Data(text.utf8)) {
                if !(acks["\(k.agent)|\(k.hash)"]?.contains(k) ?? false) { acks["\(k.agent)|\(k.hash)", default: []].append(k) }
                // Delivered with a hash no bubble has (the PC's copy differs, e.g. a stray pasted char): if we saw that
                // copy's text, hand the delivery to the most recent queued bubble with near-identical text.
                if let t = k.text { echoText[k.hash] = t }
                // nolose: the PC's confirmation for one of OUR sends goes to the wake log (SAVED -> POST -> ACK delivered).
                if live, let a = Agent(rawValue: k.agent), (msgs[a] ?? []).suffix(6).contains(where: { $0.kind == .user && $0.fromApp && textHash($0.text) == k.hash }) {
                    WakeLog.line("ACK \(k.state) from the PC for \(a.name) (\(k.via ?? "?")), hash \(k.hash.prefix(8)) = one of our sends")
                }
                if let a = Agent(rawValue: k.agent), let t = echoText[k.hash] {
                    if k.state == "delivered" { relinkDelivery(a, text: t, at: k.at, via: k.via ?? "ack") } else { relinkAck(a, k, text: t) }
                }
            }
            if tags.contains("compact"), let c = try? JSONDecoder().decode(CompactEvent.self, from: Data(text.utf8)), let a = Agent(rawValue: c.agent) { ingestCompact(c, a) }
            if tags.contains("project"), let p = try? JSONDecoder().decode(Project.self, from: Data(text.utf8)), p.id != defaultProjectId, deletedProjects[p.id] == nil,
               !Self.hiddenProject(p) { upsert(p) }
            if tags.contains("projectdelete"), let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let id = j["id"] as? String {
                deleteProject(id, name: (j["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }, at: j["at"] as? Double ?? e.time, announce: false)   // from the other device
            }
            if tags.contains("slashmanifest"), let att = e.attachment { SlashCommands.shared.ingest(summary: text, url: att.url) }   // "/" commands per agent (SlashCommands.swift)
            if tags.contains("tts"), let att = e.attachment, let m = try? JSONDecoder().decode(TTSMeta.self, from: Data(text.utf8)) { Speaker.shared.ingest(m, url: att.url, live: live) }
            // Sent claims for a long take can arrive well after 30 s (the 18:07 Grok duplicate: Mac decided 83 s after the wake).
            if tags.contains("claim"), let c = try? JSONDecoder().decode(WakeClaim.self, from: Data(text.utf8)),
               live || Date().timeIntervalSince1970 - c.at < (c.phase == "sent" ? 600 : 180) {
                Voice.shared.arbiter.ingest(c)
                if c.phase == "stop", c.device != Voice.shared.arbiter.device { Speaker.shared.remoteStop(c.agent) }
            }
            if tags.contains("subagents"), let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               j["query"] == nil, let a = Agent(rawValue: j["agent"] as? String ?? "") {
                subagents[a] = SubagentState(on: j["on"] as? Bool ?? true, live: j["live"] as? Bool ?? false,
                                             restartNeeded: j["restart_needed"] as? Bool ?? false, note: j["note"] as? String ?? "",
                                             at: j["at"] as? Double ?? e.time)
                subagentsPending.remove(a); subagentsError[a] = nil
                if let ss = j["sessions"] as? [String: [String: Any]] { for (sid, v) in ss { if let on = v["on"] as? Bool { threadSubagents[sid] = on } } }
                return
            }
            if tags.contains("usage"), let u = try? JSONDecoder().decode(UsageSnapshot.self, from: Data(text.utf8)), u.at >= (usage?.at ?? 0) { usage = u }
            if tags.contains("diag") { BlackScreenWatch.shared.ingestRemote(text, live: live) }   // other device's black-screen alerts
            return
        }
        guard let a = Agent(topic: e.topic) else { return }
        // Hidden: two publish-path test bubbles from the setup (local filter only).
        if text.contains("(Grok topic publish check.)") || text.contains("(speak_reply sync publish check.)") || text.contains("notify path check)") || text.contains("publish path check)") || text.contains("(ws live check") { return }
        // Prompts typed in the terminal come back tagged robot,operator; skip the copy of one the app/voice already sent.
        let isUser = !tags.contains("robot") || tags.contains("operator") || tags.contains("from-you")
        let fromApp = !tags.contains("robot")
        let norm = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Deleted project: its cached messages never come back (and the next replies to that agent belong to it too).
        if let n = projectPrefix(text)?.0, deletedName(n, at: e.time) { currentProject[a] = deletedSentinel; lastTime = max(lastTime, e.time); return }
        var arr = msgs[a] ?? []
        // A 👍 tapback's "go": delivered to the agent, never a bubble.
        if isUser && fromApp && (e.title ?? "").lowercased() == "tapback" { lastTime = max(lastTime, e.time); return }
        if isUser {
            // The operator copy is published when the prompt shows up as a user turn in the transcript: a delivery signal too.
            if tags.contains("operator") {
                let ak = AckEvent(agent: a.rawValue, state: "delivered", hash: textHash(text), at: e.time, via: "transcript", busy: nil)
                if !(acks["\(a.rawValue)|\(ak.hash)"]?.contains(ak) ?? false) { acks["\(a.rawValue)|\(ak.hash)", default: []].append(ak) }
                echoText[textHash(text)] = text
                relinkDelivery(a, text: text, at: e.time, via: "transcript")
            }
            // Distinct photos can have the same caption. Match their echoes using the upload filename.
            let attachment = e.attachment.flatMap { Self.isImageName($0.name) ? $0 : nil }
            if fromApp, let i = arr.firstIndex(where: { message in
                guard message.local else { return false }
                if let attachment {
                    if let name = attachment.name, name.hasPrefix("image-local-") {
                        return name == Self.imageFilename(message.id)
                    }
                    return message.hasImage && Self.nearSame(message.text, norm)
                }
                return !message.hasImage && Self.nearSame(message.text, norm)
            }) {
                if let d = arr[i].localImage, let u = attachment?.url, let img = ImagePrep.image(d) { ImageCache.shared.put(u, img) }
                #if os(iOS)
                GroupPromptCheckpoint.replaceLocalID(arr[i], with: e.id)
                #endif
                arr.remove(at: i)
            }
            // The PC's text-only transcript copy may be nearly identical to a visible bubble.
            else if attachment == nil, arr.contains(where: {
                $0.kind == .user && !$0.local && abs($0.time.timeIntervalSince1970 - e.time) < 120 && Self.nearSame($0.text, norm)
            }) { msgs[a] = arr; return }
            // The PC's transcript copy of a tapback "go": no bubble either.
            if tags.contains("operator"), stripProject(norm).lowercased() == "go", tapbackNear(a, e.time) { msgs[a] = arr; return }
        }
        let kind: Msg.Kind = isUser ? .user : tags.contains("thinking") ? .thinking : .agent
        let interim = kind == .agent && tags.contains("interim")
        if kind == .agent {
            // Mid-turn prose and the final reply carry the same text: show it once (the final replaces the interim).
            let h = textHash(text)
            let near = { (x: Msg) in x.kind == .agent && abs(x.time.timeIntervalSince1970 - e.time) < 1800 && self.hashOf(x) == h }
            if interim, arr.contains(where: { near($0) && !$0.interim }) { msgs[a] = arr; return }
            if !interim { arr.removeAll { near($0) && $0.interim } }
            // Duplicate interim (multi-publisher): keep one.
            if interim, arr.contains(where: { near($0) && $0.interim }) { msgs[a] = arr; return }
        }
        // Duplicate thinking activity (multi-publisher / ntfy replay / growing assemble): keep one within 45s.
        if kind == .thinking {
            let norm = stripBlocksTrailer(text).trimmingCharacters(in: .whitespacesAndNewlines)      // compare flattened bodies; trailer changes each publish
            if let i = arr.lastIndex(where: { $0.kind == .thinking && abs($0.time.timeIntervalSince1970 - e.time) < 45 }) {
                let prev = stripBlocksTrailer(arr[i].text).trimmingCharacters(in: .whitespacesAndNewlines)
                if prev == norm {
                    lastTime = max(lastTime, e.time); msgs[a] = arr; return
                }
                // Growing buffer re-publish: replace shorter with longer so Explored/Thought don't triple.
                if a == .grok {
                    let pb = CliTurnBlock.blocks(of: prev), nb = CliTurnBlock.blocks(of: norm)
                    if norm.hasPrefix(prev) || nb.starts(with: pb) {
                        // Msg.text is let — rebuild longer copy in place
                        var nm = Msg(id: e.id, time: Date(timeIntervalSince1970: e.time), text: text, kind: .thinking)
                        nm.project = arr[i].project
                        arr[i] = nm
                        lastTime = max(lastTime, e.time); msgs[a] = arr; return
                    }
                    if prev.hasPrefix(norm) || pb.starts(with: nb) {
                        lastTime = max(lastTime, e.time); msgs[a] = arr; return
                    }
                }
            }
        }
        // Hidden PC test thread: never shown.
        if tags.contains("project:test-route") || tags.contains("thread:p-testroute") { lastTime = max(lastTime, e.time); return }
        // Agent-side events without a thread tag belong to Project Session (never filed by "last project sent to").
        var pid = isUser ? (currentProject[a] ?? defaultProjectId) : defaultProjectId
        if let t = projectId(tags: tags, agent: a, text: text) {
            pid = t                                   // routing tags win (your sends; replies once the PC tags them)
            if isUser { currentProject[a] = pid }
        } else if isUser {
            pid = projectPrefix(text).map { projectId(named: $0.0, agent: a) } ?? defaultProjectId
            currentProject[a] = pid
        }
        if pid == deletedSentinel || deletedProjects[pid] != nil { lastTime = max(lastTime, e.time); return }
        // PC backfills (tag at:<epoch>) carry the real CLI time so they sort where they happened, not at post time.
        let realT = tags.first(where: { $0.hasPrefix("at:") }).flatMap { Double($0.dropFirst(3)) }.map { min($0, e.time) } ?? e.time
        var m = Msg(id: e.id, time: Date(timeIntervalSince1970: realT), text: text, kind: kind)
        m.fromApp = fromApp
        m.project = pid
        if isUser, (e.title ?? "").lowercased() == "thumbsup" { m.thumb = true }
        if isUser, let t = e.title?.trimmingCharacters(in: .whitespaces), t.caseInsensitiveCompare("Grok Bot") == .orderedSame { m.sender = "Grok Bot" }
        if isUser, let att = e.attachment, Self.isImageName(att.name) { m.imageURL = att.url }
        m.interim = interim
        MessageArchive.append(a, m)
        if keepInMemory(m) {
            arr.append(m)
            if arr.count > 1 && arr[arr.count - 2].time > m.time { arr.sort { $0.time < $1.time } }
            msgs[a] = trimToWindow(arr)
        } else {
            // Older than the UI window: on disk only. Still refresh lastTime below.
            msgs[a] = trimToWindow(arr)
        }
        if kind == .agent && bulkDepth == 0 { markReadIfViewing(); updateBadge() }
        if bulkDepth == 0 { scheduleSnapshotSave() }
        if live && e.time > LaunchTiming.processStart { LaunchTiming.mark("live_msg", ["lag_s": Date().timeIntervalSince1970 - e.time, "agent": a.rawValue, "bulk": bulkDepth > 0]) }
        // Notify only for new final replies (robot, not thinking) we haven't notified before.
        // Mail gate alerts (robot,mailgate) always notify, even when that chat is on screen; `seen` still dedupes by id.
        let gateAlert = tags.contains("mailgate")
        if live && kind == .agent && !interim && (e.time > lastTime || gateAlert) && (gateAlert || !isShowing(a, pid)) {
            Notifier.post(agent: a, project: pid, text: text, id: e.id, badge: totalUnread, alert: gateAlert)
        }
        lastTime = max(lastTime, e.time)
    }

    private var echoText: [String: String] = [:]       // hash -> text of PC transcript copies (operator echoes)
    private var hashMemo: [String: String] = [:]       // msg id|len -> textHash (SHA1 of every recent reply per event before)
    private func hashOf(_ m: Msg) -> String {
        let k = "\(m.id)|\(m.text.utf8.count)"
        if let h = hashMemo[k] { return h }
        let h = textHash(m.text); if hashMemo.count > 20000 { hashMemo.removeAll() }; hashMemo[k] = h; return h
    }
    /// The PC's copy of a sent message is near-identical but hashes differently: credit its delivery to the most recent
    /// still-undelivered app bubble (same agent, last 30 min) whose text is near-identical.
    private func relinkDelivery(_ a: Agent, text: String, at: Double, via: String) {
        let h = textHash(text)
        guard let m = (msgs[a] ?? []).last(where: { $0.kind == .user && $0.fromApp && !$0.local && textHash($0.text) != h &&
                                                    at - $0.time.timeIntervalSince1970 < 1800 && at >= $0.time.timeIntervalSince1970 - 5 && Self.nearSame($0.text, text) }) else { return }
        if case .delivered = delivery(m, a) { return }
        let mh = textHash(m.text)
        acks["\(a.rawValue)|\(mh)", default: []].append(AckEvent(agent: a.rawValue, state: "delivered", hash: mh, at: at, via: via, busy: nil))
        NSLog("[Store] delivery relinked %@ %@ (near-identical PC copy)", a.rawValue, m.id)
    }
    /// Queued/failed ack whose hash no bubble has: copy it onto the most recent near-identical app bubble (same rules).
    private func relinkAck(_ a: Agent, _ k: AckEvent, text: String) {
        guard let m = (msgs[a] ?? []).last(where: { $0.kind == .user && $0.fromApp && !$0.local && textHash($0.text) != k.hash &&
                                                    k.at - $0.time.timeIntervalSince1970 < 1800 && k.at >= $0.time.timeIntervalSince1970 - 5 && Self.nearSame($0.text, text) }) else { return }
        let mh = textHash(m.text)
        let c = AckEvent(agent: k.agent, state: k.state, hash: mh, at: k.at, via: k.via, busy: k.busy, reason: k.reason, error: k.error, text: nil)
        acks["\(a.rawValue)|\(mh)", default: []].append(c)
    }
    /// Near-identical after trimming, whitespace collapse and lowercasing: equal, equal once one stray leading char is
    /// dropped from either, or >= 90% similar (edit distance; first 1500 chars, lengths within 10%).
    nonisolated static func isImageName(_ n: String?) -> Bool {
        guard let n = n?.lowercased() else { return false }
        return [".jpg", ".jpeg", ".png", ".heic", ".webp", ".gif"].contains { n.hasSuffix($0) }
    }
    nonisolated static func nearSame(_ x: String, _ y: String) -> Bool {
        // The PC adds "[Image attached: <path> ...]" to a pasted image's text; it is not part of what you sent.
        func n(_ s: String) -> String {
            let t = s.replacingOccurrences(of: #"\[Image attached: [^\]]*\]"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: allAgentsHeader, with: " ")
            return t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        }
        let a = n(x), b = n(y)
        if a == b { return true }
        if a.count > 3, b.count > 3, String(a.dropFirst()) == b || String(b.dropFirst()) == a { return true }
        let la = a.count, lb = b.count
        guard la >= 8, lb >= 8, Double(min(la, lb)) / Double(max(la, lb)) >= 0.9 else { return false }
        let pa = String(a.prefix(1500)), pb = String(b.prefix(1500))
        return 1 - Double(Autocorrect.lev(pa, pb)) / Double(max(pa.count, pb.count)) >= 0.9
    }

    /// Honest delivery stage for one of your app-sent messages.
    /// Newest publish time (s since 1970) of anything the PC posted (robot-tagged): its acks, agent activity, usage.
    var lastPCSignal: Double = 0
    func delivery(_ m: Msg, _ a: Agent) -> Delivery {
        guard m.kind == .user, m.fromApp else { return .none }
        if cancelledLocal.contains(m.id) { return .cancelled }       // never reached the server: really cancelled here
        if m.failed { return .failed }
        if m.local { return .sending }
        let all = (acks["\(a.rawValue)|\(textHash(m.text))"] ?? []).filter { $0.at >= m.time.timeIntervalSince1970 - 5 }
        // A "send now" ack only says the PC pressed the agent's send key; after the PC refused the message it is not in
        // any queue, so it must not turn "Not delivered" back into "Claude is busy" (2026-11-17 00:15:50 /goal).
        let list = all.filter { q in !(q.via == "send now" && all.contains { ($0.state == "failed" || $0.state == "error") && $0.at <= q.at }) }
        // Only the transcript proves the agent has it. The old receiver posted "delivered" on handoff ("typed into pane"): ignore that.
        if let d = list.filter({ $0.state == "delivered" && $0.via != "typed into pane" }).min(by: { $0.at < $1.at }) { return .delivered(at: Date(timeIntervalSince1970: d.at)) }
        if m.time < ackEra { return .none }
        // A real queued ack (its input queue / typed into the pane; not a "send now" key press) proves it reached the agent.
        let reached = list.filter { ($0.state == "queued" || $0.via == "typed into pane") && $0.via != "send now" }.max(by: { $0.at < $1.at })
        // PC (2026-11-17 patch): the cancel arrived after it was typed and could not be pulled back. It is in the agent.
        if let late = list.first(where: { ($0.via ?? "").hasPrefix("cancel too late") }) {
            return .queued(since: m.time, via: late.via, busy: reached?.busy ?? late.busy)
        }
        if let f = list.max(by: { $0.at < $1.at }), f.state == "failed" || f.state == "error" || f.state == "cancelled" {
            let reason = f.reason ?? f.error ?? f.via ?? "PC reported failed"
            // "cancelled" is cancel-while-queued (app or PC), not a transport failure.
            if f.state == "cancelled" || reason == "cancelled" || f.via == "cancel" || f.via == "cancelqueue" { return .cancelled }
            // A failure AFTER it reached the agent is only the interrupt/Send now step: it is still queued, never "not delivered".
            if reached == nil { return .notDelivered(since: m.time, reason: reason) }
        }
        // Cancel pressed, PC has not confirmed yet: say so; never claim "cancelled" before the PC drops it (15:28 Nov 17:
        // two cancels sat behind a held message on the PC for 3 min and both were typed into Claude anyway).
        if let c = cancelRequested[m.id] { return .cancelPending(since: c) }
        // "Queued" only once the PC confirmed it reached the agent (its input queue / typed into the pane).
        guard let q = reached ?? list.filter({ $0.state == "queued" }).max(by: { $0.at < $1.at }) else {
            // No ack yet: keep waiting while the PC is alive (it can be minutes behind), "not delivered" only when the PC has
            // been silent past the 30 s window, or after the full slow window.
            let age = Date().timeIntervalSince(m.time)
            let alive = Date().timeIntervalSince1970 - lastPCSignal < pcAliveWindow
            return age < pcAckWindow || (alive && age < pcSlowWindow) ? .awaitingPC(since: m.time) : .notDelivered(since: m.time, reason: nil)
        }
        if Date().timeIntervalSince(m.time) > 15 * 60 { return .stale(since: m.time) }
        return .queued(since: m.time, via: q.via, busy: q.busy)
    }

    // ---- unread ----
    private func readKey(_ a: Agent, _ p: String) -> String { p == defaultProjectId ? a.rawValue : "\(p)|\(a.rawValue)" }
    func unread(_ a: Agent, _ p: String = defaultProjectId) -> Int {
        let since = lastRead[readKey(a, p)] ?? 0
        return (msgs[a] ?? []).filter { $0.kind == .agent && !$0.interim && $0.project == p && $0.time.timeIntervalSince1970 > since }.count
    }
    func unread(project p: String) -> Int { Agent.allCases.reduce(0) { $0 + unread($1, p) } }
    var totalUnread: Int { allProjects.reduce(0) { $0 + unread(project: $1.id) } }
    func markRead(_ chat: Chat?) {
        guard let chat else { return }
        let now = max(Date().timeIntervalSince1970, (Agent.allCases.compactMap { msgs[$0]?.last?.time.timeIntervalSince1970 }.max() ?? 0))
        switch chat {
        case .group(let p): for a in Agent.allCases { lastRead[readKey(a, p)] = now }
        case .agent(let a, let p): lastRead[readKey(a, p)] = now
        }
        UserDefaults.standard.set(lastRead, forKey: "lastRead")
        updateBadge()
    }
    func markReadIfViewing() { if active, let v = viewing { markRead(v) } }
    func updateBadge() {
        if GroupFixtures.state != nil { return }      // --demo-group fixtures: no badge / notification permission
        let n = totalUnread
        #if os(iOS)
        UNUserNotificationCenter.current().setBadgeCount(n)
        #else
        NSApp?.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
        #endif
    }

    private func ingestCompact(_ c: CompactEvent, _ a: Agent) {
        let t = Date(timeIntervalSince1970: c.at)
        if c.phase == "start" {
            compactions.append(CompactInfo(id: "c\(a.rawValue)\(Int(c.at))", agent: a, start: t, pct: c.context_pct))
        } else if let i = compactions.lastIndex(where: { $0.agent == a && $0.end == nil && ($0.start.map { t.timeIntervalSince($0) < 1800 && t >= $0 } ?? false) }) {
            compactions[i].end = t; compactions[i].before = c.tokens_before; compactions[i].after = c.tokens_after
            if compactions[i].pct == nil { compactions[i].pct = c.context_pct }
        } else {
            var x = CompactInfo(id: "c\(a.rawValue)\(Int(c.at))e", agent: a, end: t, pct: c.context_pct, before: c.tokens_before, after: c.tokens_after)
            if let d = c.duration_ms { x.start = t.addingTimeInterval(-d / 1000) }
            compactions.append(x)
        }
        compactions.sort { $0.time < $1.time }
    }

    // ---- projects ----
    private func saveProjects() { if let d = try? JSONEncoder().encode(projects) { UserDefaults.standard.set(d, forKey: "projects") } }
    private func upsert(_ p: Project) {
        if let i = projects.firstIndex(where: { $0.id == p.id }) { projects[i] = p } else { projects.append(p) }
        saveProjects()
    }
    /// Id of the project with this name; a prefix for an unknown name creates it locally (all agents).
    func projectId(named n: String, agent: Agent? = nil) -> String {
        if n.caseInsensitiveCompare(projectName) == .orderedSame { return defaultProjectId }
        if let p = projects.first(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) { return p.id }
        // Unknown name (an old untagged message): a local placeholder for just that agent, never all agents.
        var p = Project(id: "p-" + UUID().uuidString.prefix(8).lowercased(), name: n, agents: (agent.map { [$0] } ?? Agent.allCases).map(\.rawValue), createdAt: Date().timeIntervalSince1970)
        p.slug = uniqueSlug(slugify(n))
        upsert(p)
        return p.id
    }
    func uniqueSlug(_ base: String) -> String {
        let taken = Set(allProjects.map(\.projectSlug))
        if !taken.contains(base) { return base }
        var i = 2; while taken.contains("\(base)-\(i)") { i += 1 }
        return "\(base)-\(i)"
    }
    /// Thread from a message's routing tags (thread:<id> first, then project:<slug>). Unknown thread id from the other
    /// device (its robot,project not seen yet): a placeholder under THAT id, so both devices agree.
    func projectId(tags: [String], agent a: Agent, text: String) -> String? {
        func val(_ k: String) -> String? { tags.first { $0.hasPrefix(k + ":") }.map { String($0.dropFirst(k.count + 1)) } }
        if let t = val("thread") {
            if t == defaultProjectId || projects.contains(where: { $0.id == t }) || deletedProjects[t] != nil { return t }
            var p = Project(id: t, name: projectPrefix(text)?.0 ?? val("project") ?? t, agents: [a.rawValue], createdAt: Date().timeIntervalSince1970)
            p.slug = val("project"); upsert(p); return t
        }
        if let sl = val("project") { return allProjects.first { $0.projectSlug == sl }?.id }
        return nil
    }
    /// New project: saved locally and announced on example-group as robot,project (tagged, so no PC receiver acts on it).
    func createProject(name: String, agents: [Agent]) async -> Project {
        var p = Project(id: "p-" + UUID().uuidString.prefix(8).lowercased(), name: name, agents: agents.map(\.rawValue), createdAt: Date().timeIntervalSince1970)
        p.slug = uniqueSlug(slugify(name))
        upsert(p)
        var obj = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(p))) as? [String: Any] ?? [:]
        obj["type"] = "project"
        if var req = request("/\(groupTopic)"), let body = try? JSONSerialization.data(withJSONObject: obj) {
            req.httpMethod = "POST"; req.httpBody = body
            req.setValue("project", forHTTPHeaderField: "Title"); req.setValue("robot,project", forHTTPHeaderField: "Tags")
            _ = try? await URLSession.shared.data(for: req)
        }
        return p
    }

    /// Downloads an ntfy attachment. Its URL carries the server's internal base; use the current tunnel instead.
    func fetchFile(_ raw: String) async -> Data? {
        guard let u = URL(string: raw), let req = request(u.path) else { return nil }
        for attempt in 0..<2 {
            if let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 { return d }
            if attempt == 0 { try? await Task.sleep(for: .milliseconds(500)) }
        }
        return nil
    }

    /// "Send now" on a queued message: a robot,sendnow control on example-to-pc (the PC receiver's control topic; the
    /// app never subscribes to it, and it has no "text" field, so nothing types it into a pane). The PC presses that
    /// agent's own send-queued-now key; the check mark still only comes from the agent's transcript.
    @Published var sendNowAt: [String: Date] = [:]
    func sendNow(_ m: Msg, _ a: Agent) {
        if let t = sendNowAt[m.id], Date().timeIntervalSince(t) < 20 { return }
        sendNowAt[m.id] = Date()
        let obj: [String: Any] = ["type": "sendnow", "agent": a.rawValue, "hash": textHash(m.text), "id": m.id, "at": Date().timeIntervalSince1970]
        guard var req = request("/example-to-pc"), let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
        req.httpMethod = "POST"; req.httpBody = body
        req.setValue("sendnow", forHTTPHeaderField: "Title"); req.setValue("robot,sendnow", forHTTPHeaderField: "Tags")
        Task { @MainActor in
            for attempt in 0..<2 {
                if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 { NSLog("[Store] sendnow %@ %@", a.rawValue, m.id); return }
                if attempt == 0 { await discover(); if let u = request("/example-to-pc")?.url { req.url = u } }
            }
            sendNowAt[m.id] = nil       // failed: let the button come back
        }
    }

    /// Long-press / right-click Cancel on a queued (not yet delivered) bubble: stop local retry and ask the PC to
    /// drop it from that agent's input / codex queue (`robot,cancelqueue` on example-to-pc). Works for Claude, Codex, Grok.
    @Published var cancelledIds: Set<String> = []          // stop local retry / outbox for these ids
    @Published var cancelRequested: [String: Date] = [:]   // Cancel published to the PC, waiting for its "cancelled" ack
    @Published var cancelledLocal: Set<String> = []        // cancelled before it ever reached the server
    func canCancel(_ m: Msg, _ a: Agent) -> Bool {
        switch delivery(m, a) {
        case .queued, .stale, .awaitingPC, .sending: return true
        default: return false
        }
    }
    func cancelQueued(_ m: Msg, _ a: Agent) {
        guard m.kind == .user, m.fromApp, canCancel(m, a) else { return }
        let neverLeft = m.local && !posting.contains(m.id)     // failed/retrying post: it is not on the server
        cancelledIds.insert(m.id)
        pending[m.id] = nil
        outboxDone(m.id, "cancelled")
        retrying.remove(m.id)
        kick.remove(m.id)
        sendNowAt[m.id] = nil
        if m.local, let i = msgs[a]?.firstIndex(where: { $0.id == m.id }) {
            msgs[a]?[i].local = false
            msgs[a]?[i].failed = false
        }
        // No local fake "cancelled" ack any more: the bubble says "cancel sent · waiting for PC" until the PC acks.
        if neverLeft { cancelledLocal.insert(m.id) } else { cancelRequested[m.id] = Date() }
        let h = textHash(m.text)
        let obj: [String: Any] = ["type": "cancelqueue", "agent": a.rawValue, "hash": h, "id": m.id, "at": Date().timeIntervalSince1970]
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
        Task { @MainActor in
            for attempt in 0..<3 {
                if var req = request("/example-to-pc") {
                    req.httpMethod = "POST"; req.httpBody = body
                    req.setValue("cancelqueue", forHTTPHeaderField: "Title"); req.setValue("robot,cancelqueue", forHTTPHeaderField: "Tags")
                    if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 {
                        NSLog("[Store] cancelqueue %@ %@ published", a.rawValue, m.id); return
                    }
                }
                if attempt == 0 { await discover() } else { try? await Task.sleep(for: .seconds(1)) }
            }
            // The cancel never reached the server: do not pretend; the bubble goes back to its real state (tap Cancel again).
            NSLog("[Store] cancelqueue %@ %@ NOT published", a.rawValue, m.id)
            if !neverLeft { cancelRequested[m.id] = nil; cancelledIds.remove(m.id) }
        }
    }

    /// Wake-word single-sender claim: robot,claim on example-group (tagged, so no PC receiver types it anywhere).
    func publishClaim(_ c: WakeClaim) async {
        guard var req = request("/\(groupTopic)"), let body = try? JSONEncoder().encode(c) else { return }
        req.httpMethod = "POST"; req.httpBody = body
        req.setValue("claim", forHTTPHeaderField: "Title"); req.setValue("robot,claim", forHTTPHeaderField: "Tags")
        _ = try? await URLSession.shared.data(for: req)
    }

    private func ingestMail(_ m: MailEvent) {
        var info = mails[m.file] ?? MailInfo(file: m.file, from: m.from, to: m.to, created: Date(timeIntervalSince1970: m.created), body: "")
        if let b = m.body {
            // Full body arrives as numbered parts (part/parts); join them in order as they come in.
            info.chunks[m.part ?? 1] = b
            info.parts = max(info.parts, m.parts ?? 1)
            info.body = (1...max(info.parts, info.chunks.keys.max() ?? 1)).compactMap { info.chunks[$0] }.joined()
        }
        if m.state == "picked", let p = m.picked { info.picked = Date(timeIntervalSince1970: p); info.via = m.via }
        mails[m.file] = info
    }

    /// Default ON (Settings "Send immediately"). When on, every app send is tagged `immediate` so the PC
    /// interrupts a mid-turn agent instead of leaving the message in its input queue.
    static var immediateSendOn: Bool { UserDefaults.standard.object(forKey: "immediateSend") as? Bool ?? true }
    func messageTags(_ p: Project, _ a: Agent, extra: String = "") -> String {
        var t = routeTags(p, a) + extra
        if Self.immediateSendOn { t += ",immediate" }
        return t
    }

    /// ntfy carries one attachment per post. Send the selected photos in order, then send their shared caption.
    func send(_ text: String, to agent: Agent, project: String, images: [Data], toAll: Bool) async -> Bool {
        if images.count <= 1 {
            return await send(text, to: agent, project: project, image: images.first, toAll: toAll)
        }
        var posted = true
        for image in images {
            let uploaded = await send("", to: agent, project: project, image: image, toAll: toAll)
            posted = posted && uploaded
        }
        if !text.isEmpty {
            let sentCaption = await send(text, to: agent, project: project, toAll: toAll)
            posted = posted && sentCaption
        }
        return posted
    }

    /// toAll: one copy of an "All agents" send (the composer / voice loop call this once per agent): the copy starts
    /// with `allAgentsHeader`. A body over ntfy's 4 KB limit goes as the server's text attachment, header included
    /// (the PC replaces the "You received a file" stub with the file's text, so the agent reads the header first).
    func send(_ text: String, to a: Agent, project pid: String = defaultProjectId, image: Data? = nil, toAll: Bool = false) async -> Bool {
        // Long text + image: the text as its own message (the message rides in the URL for an attachment post).
        if image != nil, text.utf8.count > 3000 {
            let ok = await send(text, to: a, project: pid, toAll: toAll)
            return await send("", to: a, project: pid, image: image) && ok
        }
        // A thread's messages go ONLY to that thread: an unknown thread id never falls back to Project Session, and
        // an agent that isn't in the thread never gets it.
        guard pid == defaultProjectId || projects.contains(where: { $0.id == pid }) else {
            NSLog("[Store] REFUSED send: unknown thread %@ (not sent to Project Session)", pid); return false
        }
        let p = project(pid)
        guard p.agentList.contains(a) else { NSLog("[Store] REFUSED send: %@ is not in thread %@", a.rawValue, p.name); return false }
        let thumb = image == nil && Self.isThumbs(text)          // lone 👍: the agent gets "go"
        let body0 = thumb ? "go" : image != nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? imagePlaceholder : text
        let body = withAllHeader(body0, toAll && !thumb)
        let text = p.id == defaultProjectId ? body : "[Project: \(p.name)] " + body
        // A long voice take heard on two devices used to POST twice (iPhone first, Mac ~30 s later with a
        // slightly different transcript). Skip a near-identical resend; short texts like "ok" can still go twice.
        if image == nil, stripProject(text).count >= 40, recentlySent(text, to: a, within: 180) {
            NSLog("[Store] skip duplicate send to %@ (%d chars, near-identical within 180 s)", a.name, text.count)
            WakeLog.line("SEND skip: near-identical message to \(a.name) already sent within 180 s")
            return true
        }
        var m = Msg(id: "local-" + UUID().uuidString, time: Date(), text: text, kind: .user)
        m.fromApp = true; m.local = true; m.project = p.id; m.localImage = image; m.thumb = thumb
        currentProject[a] = p.id
        MessageArchive.append(a, m)
        msgs[a] = trimToWindow((msgs[a] ?? []) + [m])
        #if os(iOS)
        if viewing == .group(p.id) { GroupPromptCheckpoint.save(m, to: a) }
        #endif
        sentTick += 1          // chats jump to the bottom on your own send
        catchUpLive()          // don't wait for the socket; a missed reply after lastTime must still land
        let tags = messageTags(p, a)
        let projName: String? = p.id == defaultProjectId ? nil : p.name
        // voicesend (2026-11-01): the message is on disk (archive above + outbox) and in `pending` BEFORE the network call.
        if image == nil { outboxAdd(OutboxEntry(id: m.id, agent: a.rawValue, text: text, projectName: projName, projectId: p.id, tags: tags, time: m.time.timeIntervalSince1970, thumb: thumb)) }
        pending[m.id] = (text, a, projName, image, tags); posting.insert(m.id)
        let ok = await post(text, to: a, project: projName, image: image, imageID: m.id, title: thumb ? "thumbsup" : nil, tags: tags)
        posting.remove(m.id)
        if ok { pending[m.id] = nil; outboxDone(m.id, "posted") }
        else if let i = msgs[a]?.firstIndex(where: { $0.id == m.id }) {
            msgs[a]?[i].failed = true
            autoRetry(m.id)
        }
        return ok
    }

    /// App-side duplicate window: a near-identical app-sent message to this agent within `within` s (e.g. the other
    /// device already sent the same voice message).
    func recentlySent(_ text: String, to a: Agent, within: TimeInterval) -> Bool {
        let now = Date()
        return (msgs[a] ?? []).contains { $0.kind == .user && $0.fromApp && now.timeIntervalSince($0.time) < within && (Self.nearSame($0.text, text) || $0.text.hasSuffix("] " + text)) && !Self.refused(delivery($0, a)) }
    }
    /// The PC refused it / it failed / you cancelled it: a resend of the same text is a retry, not a duplicate.
    static func refused(_ d: Delivery) -> Bool {
        switch d { case .failed, .cancelled, .cancelPending, .notDelivered: return true; default: return false }
    }
    /// Retry/Resend on a "not delivered" bubble: publish the same text again. The bubble goes back to "sending" (local)
    /// and is replaced by the new server echo, so the PC-ack window starts over and no duplicate bubble appears.
    func resend(_ m: Msg, _ a: Agent) {
        guard m.kind == .user, m.fromApp, !m.local, let i = msgs[a]?.firstIndex(where: { $0.id == m.id }) else { return }
        var n = Msg(id: "local-" + UUID().uuidString, time: Date(), text: m.text, kind: .user)
        n.fromApp = true; n.local = true; n.project = m.project; n.sender = m.sender; n.thumb = m.thumb
        let proj = m.project == defaultProjectId ? nil : project(m.project).name
        NSLog("[Store] resend %@ %@", a.rawValue, m.id)
        Task { @MainActor in
            // A pasted image is sent again too (from the local copy, else the attachment).
            var img = m.localImage
            if img == nil, let u = m.imageURL { img = await fetchFile(u) }
            n.localImage = img
            if let j = msgs[a]?.firstIndex(where: { $0.id == m.id }) { msgs[a]?[j] = n } else { msgs[a]?[i] = n }
            let tags = messageTags(project(m.project), a)
            if img == nil { outboxAdd(OutboxEntry(id: n.id, agent: a.rawValue, text: m.text, projectName: proj, projectId: m.project, tags: tags, time: n.time.timeIntervalSince1970, thumb: m.thumb)) }
            pending[n.id] = (m.text, a, proj, img, tags); posting.insert(n.id)
            let ok = await post(m.text, to: a, project: proj, image: img, imageID: n.id, title: m.thumb ? "thumbsup" : nil, tags: tags)
            posting.remove(n.id)
            if ok { pending[n.id] = nil; outboxDone(n.id, "resend posted") }
            else if let j = msgs[a]?.firstIndex(where: { $0.id == n.id }) {
                msgs[a]?[j].failed = true
                autoRetry(n.id)
            }
        }
    }

    // ---- failed sends: auto-retry 2 s, 5 s, 15 s, 30 s, then every 60 s for up to 10 min; tap retries now ----
    private var pending: [String: (text: String, agent: Agent, project: String?, image: Data?, tags: String)] = [:]
    /// A "/" command, exactly as typed: no [Project:] prefix, no autocorrect, no 👍 mapping; the thread's routing tags
    /// plus "slash". The PC types it into that agent's live CLI (main thread) or, in a project thread, runs it in the
    /// headless session if it can run there. Not auto-retried (a command is an action; running it minutes late could
    /// surprise): a failed one stays red with the manual retry.
    func sendSlash(_ raw: String, to a: Agent, project pid: String = defaultProjectId) async -> Bool {
        guard pid == defaultProjectId || projects.contains(where: { $0.id == pid }) else { return false }
        let p = project(pid)
        guard p.agentList.contains(a) else { NSLog("[Store] REFUSED slash: %@ is not in thread %@", a.rawValue, p.name); return false }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var m = Msg(id: "local-" + UUID().uuidString, time: Date(), text: text, kind: .user)
        m.fromApp = true; m.local = true; m.project = p.id
        currentProject[a] = p.id
        MessageArchive.append(a, m)
        msgs[a] = trimToWindow((msgs[a] ?? []) + [m])
        #if os(iOS)
        if viewing == .group(p.id) { GroupPromptCheckpoint.save(m, to: a) }
        #endif
        sentTick += 1
        let tags = messageTags(p, a, extra: ",slash")
        let ok = await post(text, to: a, title: "slash", tags: tags)
        if !ok, let i = msgs[a]?.firstIndex(where: { $0.id == m.id }) {
            msgs[a]?[i].failed = true
            pending[m.id] = (text, a, nil, nil, tags)
        }
        NSLog("[Store] slash %@ -> %@ (%@): %@", text, a.rawValue, p.id, ok ? "posted" : "FAILED")
        return ok
    }
    @Published var retrying: Set<String> = []
    private var kick: Set<String> = []
    func retryNow(_ id: String) {
        if retrying.contains(id) { kick.insert(id) } else if pending[id] != nil { autoRetry(id, immediate: true) }
    }
    private func autoRetry(_ id: String, immediate: Bool = false) {
        guard !retrying.contains(id), pending[id] != nil else { return }      // one retry loop per message id
        retrying.insert(id)
        Task { @MainActor in
            let start = Date()
            let steps: [Double] = [2, 5, 15, 30]
            var n = 0
            defer { retrying.remove(id); kick.remove(id) }
            while Date().timeIntervalSince(start) < 600 {
                let wait = immediate && n == 0 ? 0 : (n < steps.count ? steps[n] : 60)
                n += 1
                let until = Date().addingTimeInterval(wait)
                while Date() < until && !kick.contains(id) { try? await Task.sleep(for: .milliseconds(250)) }
                kick.remove(id)
                guard let p = pending[id], let i = msgs[p.agent]?.firstIndex(where: { $0.id == id }) else { pending[id] = nil; return }
                msgs[p.agent]?[i].failed = false                     // shows "sending"
                if await post(p.text, to: p.agent, project: p.project, image: p.image, imageID: id, title: msgs[p.agent]?[i].thumb == true ? "thumbsup" : nil, tags: p.tags) { pending[id] = nil; outboxDone(id, "retry \(n) posted"); NSLog("[Store] retry %d sent %@", n, id); return }
                if let j = msgs[p.agent]?.firstIndex(where: { $0.id == id }) { msgs[p.agent]?[j].failed = true }
            }
        }
    }

    // ---- voicesend (2026-11-01): durable outbox. An app-sent message (voice or typed) is written here before its first
    // network call and removed only when ntfy accepted it (HTTP 200) or you cancelled it. It is retried on foreground,
    // when the live socket reconnects and after the history load; the bubble is rebuilt if the app was killed.
    struct OutboxEntry: Codable { let id: String; let agent: String; let text: String; let projectName: String?; let projectId: String; let tags: String; let time: Double; let thumb: Bool }
    private var outbox: [String: OutboxEntry] = [:]
    private var outboxLoaded = false
    private var posting: Set<String> = []          // first post still in flight (never retried in parallel)
    private static var outboxFile: URL { MessageArchive.directory.deletingLastPathComponent().appendingPathComponent("outbox.json") }
    private func loadOutbox() {
        guard !outboxLoaded else { return }
        outboxLoaded = true
        if let d = try? Data(contentsOf: Self.outboxFile), let a = try? JSONDecoder().decode([OutboxEntry].self, from: d) { for e in a { outbox[e.id] = e } }
    }
    private func saveOutbox() {
        if let d = try? JSONEncoder().encode(outbox.values.sorted { $0.time < $1.time }) { try? d.write(to: Self.outboxFile, options: .atomic) }
    }
    private func outboxAdd(_ e: OutboxEntry) {
        loadOutbox(); outbox[e.id] = e; saveOutbox()
        WakeLog.line("OUTBOX add \(e.id.prefix(14)) -> \(e.agent) (\(e.text.count) chars), \(outbox.count) pending")
    }
    private func outboxDone(_ id: String, _ why: String) {
        loadOutbox()
        guard outbox.removeValue(forKey: id) != nil else { return }
        saveOutbox()
        WakeLog.line("OUTBOX done \(id.prefix(14)): \(why), \(outbox.count) left")
    }
    var outboxCount: Int { loadOutbox(); return outbox.count }
    /// Retry everything still in the outbox (foreground / socket reconnect / after history load / launch).
    func resumeOutbox(_ why: String) {
        loadOutbox()
        guard !outbox.isEmpty, historyLoaded else { return }
        let now = Date().timeIntervalSince1970
        for e in outbox.values.sorted(by: { $0.time < $1.time }) {
            guard let a = Agent(rawValue: e.agent) else { outboxDone(e.id, "unknown agent"); continue }
            if cancelledIds.contains(e.id) { outboxDone(e.id, "cancelled"); continue }
            if posting.contains(e.id) || retrying.contains(e.id) { continue }
            if e.projectId != defaultProjectId, !projects.contains(where: { $0.id == e.projectId }) { outboxDone(e.id, "thread deleted"); continue }
            // the server already has it (the post got through but the app never heard back)
            if (msgs[a] ?? []).contains(where: { $0.kind == .user && $0.fromApp && !$0.local && $0.time.timeIntervalSince1970 >= e.time - 60 && Self.nearSame($0.text, e.text) }) { outboxDone(e.id, "echo already on the server"); continue }
            let hasBubble = (msgs[a] ?? []).contains { $0.id == e.id }
            let expired = now - e.time > 6 * 3600
            if !hasBubble {
                var m = Msg(id: e.id, time: Date(timeIntervalSince1970: e.time), text: e.text, kind: .user)
                m.fromApp = true; m.local = !expired; m.failed = !expired; m.project = e.projectId; m.thumb = e.thumb
                var arr = msgs[a] ?? []
                let at = arr.firstIndex { $0.time > m.time } ?? arr.count
                arr.insert(m, at: at); msgs[a] = arr
            }
            if expired { outboxDone(e.id, "older than 6 h: not auto-sent, shown as not delivered (tap to retry)"); continue }
            if pending[e.id] == nil { pending[e.id] = (e.text, a, e.projectName, nil, e.tags) }
            WakeLog.line("OUTBOX resume (\(why)) \(e.id.prefix(14)) -> \(e.agent), age \(Int(now - e.time)) s")
            autoRetry(e.id, immediate: true)
        }
    }

    /// title: "thumbsup" (lone 👍 sent as "go") / "tapback" (hidden echo). Still untagged: the PC delivers it as usual.
    /// 20261102-wordaware: which route a POST took, for the phone-vs-Mac latency question: "<host> (tunnel|direct-lan|direct-tailnet|direct-local|other)".
    nonisolated static func routeLabel(_ u: URL?) -> String {
        let h = u?.host ?? "?"
        let kind: String
        if h.contains("trycloudflare.com") || h.contains("cloudflare") { kind = "tunnel" }
        else if h == "localhost" || h.hasPrefix("127.") { kind = "direct-local" }
        else if h.hasPrefix("192.168.") || h.hasPrefix("10.") || h.hasPrefix("172.") || h.hasSuffix(".local") { kind = "direct-lan" }
        else if h.hasPrefix("100.") || h.hasSuffix(".ts.net") { kind = "direct-tailnet" }
        else { kind = "other" }
        return "\(h) (\(kind))"
    }
    private static func imageFilename(_ id: String) -> String { "image-\(id).jpg" }

    private func post(_ text: String, to a: Agent, project: String? = nil, image: Data? = nil, imageID: String? = nil, title: String? = nil, tags: String) async -> Bool {
        #if os(iOS)
        let bg = BackgroundGrace.begin("agents-post")      // iOS keeps the app alive ~30 s after it is backgrounded so this finishes
        defer { BackgroundGrace.end(bg) }
        #endif
        for attempt in 0..<2 {
            if var req = request("/\(a.topic)") {
                req.httpMethod = "POST"
                req.timeoutInterval = 30
                if let title { req.setValue(title, forHTTPHeaderField: "Title") }
                req.setValue(tags, forHTTPHeaderField: "Tags")
                if let project { req.setValue(String(project.unicodeScalars.filter { $0.isASCII }.map(Character.init)), forHTTPHeaderField: "X-Project") }
                req.httpBody = Data(text.utf8)   // no tags: the PC receiver delivers it to the agent
                if let image, let u = req.url, var c = URLComponents(url: u, resolvingAgainstBaseURL: false) {
                    // Image: the JPEG is the body (an ntfy attachment), the text rides as ?message= (UTF-8 safe), still untagged.
                    c.queryItems = [URLQueryItem(name: "message", value: text)]
                    c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
                    req.url = c.url
                    req.httpMethod = "PUT"
                    req.httpBody = image
                    req.setValue(Self.imageFilename(imageID ?? UUID().uuidString), forHTTPHeaderField: "Filename")
                    req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
                }
                let t0 = Date()
                var code = -1, err = ""
                do { let (_, resp) = try await URLSession.shared.data(for: req); code = (resp as? HTTPURLResponse)?.statusCode ?? -1 }
                catch { let e = error as NSError; err = "\(e.domain) \(e.code)" }
                WakeLog.line(String(format: "POST /%@ attempt %d -> %@ in %.0f ms (%d B, app active=%@) base=%@", a.topic, attempt + 1, err.isEmpty ? "HTTP \(code)" : "ERROR " + err, Date().timeIntervalSince(t0) * 1000, text.utf8.count, active ? "y" : "N", Self.routeLabel(req.url)))
                if code == 200 { return true }
            } else { WakeLog.line("POST /\(a.topic) attempt \(attempt + 1): no request (bad base URL)") }
            if attempt == 0 { await discover() }
        }
        return false
    }
}

enum Notifier {
    static func setup() {
        let c = UNUserNotificationCenter.current()
        c.delegate = NotifDelegate.shared
        if Store.qaNtfy == nil { c.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in } }      // QA (--qa-ntfy): no permission alert over the screenshots
    }
    /// userInfo carries the route (agent + project) so a tap opens that chat (NotifDelegate.didReceive -> NavRouter).
    /// alert: mail gate alert -> userInfo["alert"]="mailgate" (NotifDelegate always shows it), own thread, time-sensitive.
    @MainActor static func post(agent: Agent, project: String, text: String, id: String, badge: Int, alert: Bool = false) {
        let c = UNMutableNotificationContent()
        c.badge = NSNumber(value: badge)
        // kind "group" opens the project's group chat (where you follow non-default projects, or the chat you last used there).
        let group = Store.shared.lastViewedIsGroup[project] ?? (project != defaultProjectId)
        c.userInfo = ["route": "chat", "agent": agent.rawValue, "project": project, "kind": group ? "group" : "agent"]
        c.title = project == defaultProjectId ? agent.name : "\(agent.name) · \(Store.shared.allProjects.first { $0.id == project }?.name ?? project)"
        c.body = String(text.prefix(400))
        c.sound = .default
        c.threadIdentifier = agent.rawValue
        if alert {
            c.userInfo["alert"] = "mailgate"
            c.threadIdentifier = "mailgate"
            c.interruptionLevel = .timeSensitive
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }
    /// New Updates-tab entry (live only); a tap opens that entry.
    @MainActor static func postUpdate(_ u: UpdateItem) {
        let c = UNMutableNotificationContent()
        c.title = u.title; c.body = u.summary; c.sound = .default; c.threadIdentifier = "updates"
        c.userInfo = ["route": "update", "update": u.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "upd-" + u.id, content: c, trigger: nil))
    }
}

/// Where a notification tap should take the UI. Set from the delegate (any thread) and consumed on the main actor by
/// RootTabs (tab), HomeView (chat path) and UpdatesView (entry). A route that arrives before the UI exists (cold
/// launch from a tap) stays pending until those views appear.
@MainActor final class NavRouter: ObservableObject {
    static let shared = NavRouter()
    enum Route: Equatable { case chat(Chat), update(String), results(String, String?) }   // results: asset, run key (Results.swift)
    @Published var pending: Route?          // consumed by the view that shows it
    @Published private(set) var tick = 0     // bumps on every route (tab switch even if a view already consumed it)
    private(set) var last: Route?
    nonisolated static func route(from info: [AnyHashable: Any]) -> Route? {
        switch info["route"] as? String {
        case "update": return (info["update"] as? String).map { .update($0) }
        case "results": return (info["asset"] as? String).map { .results($0, info["group"] as? String) }
        default:
            let p = (info["project"] as? String) ?? defaultProjectId
            if (info["kind"] as? String) == "group" { return .chat(.group(p)) }
            guard let a = (info["agent"] as? String).flatMap(Agent.init(rawValue:)) else { return nil }
            return .chat(.agent(a, p))
        }
    }
    /// Updates tab: an entry (sheet) is open; a chat route closes it first (it used to cover the chat it opened).
    @Published var updateDetailOpen = false
    private(set) var noops = 0
    @Published private(set) var closedProject: (id: String, tick: Int)?
    func closeProject(_ id: String) { closedProject = (id, (closedProject?.tick ?? 0) + 1) }
    /// The one entry point for every tap (notification, Updates row, self-test).
    func open(_ info: [AnyHashable: Any], via: String) {
        guard let r = Self.route(from: info) else { NSLog("[Route] %@: no route in notification", via); return }
        // That chat is already on screen: do nothing (no re-push, reload or scroll jump).
        if case .chat(let c) = r, Store.shared.active, Store.shared.viewing == c, !updateDetailOpen {
            NSLog("[Route] %@ -> %@: already viewing, no-op", via, "\(c)"); noops += 1
            ChatView.routedAt = Date(); NotificationCenter.default.post(name: ChatView.routeOpened, object: nil)     // unread: land at the first unseen reply
            return
        }
        NSLog("[Route] %@ -> %@%@", via, "\(r)", updateDetailOpen ? " (closing the open Updates entry first)" : "")
        last = r; pending = r; tick += 1
    }
    /// Dry-run self-test: `defaults write <domain> notifRouteTest claude` (or update:<id>) before launch. Posts a real
    /// local notification with the same userInfo as a reply notification, then simulates its tap through the same path.
    /// QA only: `defaults write <domain> notifRouteTestWarm claude` while the app is in the background; the next time the app comes to the
    /// foreground it simulates the notification tap (same NavRouter.open path as NotifDelegate.didReceive, ~0.3 s after activation).
    func armWarmSelfTest() {
        #if os(iOS)
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let v = UserDefaults.standard.string(forKey: "notifRouteTestWarm") else { return }
            UserDefaults.standard.removeObject(forKey: "notifRouteTestWarm")
            NSLog("[Route] SELF-TEST warm tap (%@) after activation", v)
            let info: [AnyHashable: Any] = ["route": "chat", "agent": v, "project": defaultProjectId, "kind": "group"]
            Task { @MainActor in try? await Task.sleep(for: .milliseconds(300)); self?.open(info, via: "self-test warm tap") }
        }
        #endif
    }
    func maybeSelfTest() {
        armWarmSelfTest()
        guard let v = UserDefaults.standard.string(forKey: "notifRouteTest") else { return }
        UserDefaults.standard.removeObject(forKey: "notifRouteTest")
        if v == "fromupdates" { selfTestFromUpdates(); return }
        // "updtap": an Updates entry that names an agent reply, routed exactly as a tap on that row does.
        let probe = UpdateItem(id: "selftest", ts: 0, type: "fix", title: "Codex replied", summary: "", text: "")
        let inferred = UpdateItem.inferAgent(title: probe.title, summary: probe.summary)
        var info: [AnyHashable: Any] = v.hasPrefix("update:") ? ["route": "update", "update": String(v.dropFirst(7))]
            : ["route": "chat", "agent": v.replacingOccurrences(of: "-group", with: ""), "project": defaultProjectId, "kind": v.hasSuffix("-group") ? "group" : "agent"]
        if v == "updtap" { var u = probe; u.agent = inferred; info = u.chatTarget ?? [:]; NSLog("[Route] SELF-TEST updtap inferred agent %@", inferred ?? "nil") }
        let c = UNMutableNotificationContent()
        c.title = "Route test"; c.body = "Notification tap routing self-test (\(v))"; c.userInfo = info; c.threadIdentifier = "diag"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "route-selftest", content: c, trigger: nil))
        NSLog("[Route] SELF-TEST posted local notification (%@); simulating its tap in 3 s", v)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            self.open(info, via: "self-test")
            try? await Task.sleep(for: .seconds(2))
            NSLog("[Route] SELF-TEST %@", self.pending == nil ? "route consumed by the UI" : "route NOT consumed")
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["route-selftest"])
        }
    }
}

extension NavRouter {
    /// `defaults write <domain> notifRouteTest fromupdates`: open an Updates entry, then a group-chat notification tap via
    /// the real path, then the same tap again while that chat is on screen (must be a no-op), then the banner decision.
    func selfTestFromUpdates() {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if let id = Updates.shared.items.first?.id { self.last = .update(id); self.pending = self.last; self.tick += 1 }
            try? await Task.sleep(for: .seconds(2))
            NSLog("[Route] SELF-TEST fromupdates: Updates entry open=%@", self.updateDetailOpen ? "yes" : "no")
            let info: [AnyHashable: Any] = ["route": "chat", "agent": "claude", "project": defaultProjectId, "kind": "group"]
            let c = UNMutableNotificationContent(); c.title = "Route test"; c.body = "group tap from Updates"; c.userInfo = info; c.threadIdentifier = "diag"
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "route-selftest", content: c, trigger: nil))
            self.open(info, via: "self-test tap")
            try? await Task.sleep(for: .seconds(3))
            let ok = Store.shared.viewing == .group(defaultProjectId) && !self.updateDetailOpen
            NSLog("[Route] SELF-TEST fromupdates: viewing=%@ entryOpen=%@ -> %@", Store.shared.viewing.map { "\($0)" } ?? "nil", self.updateDetailOpen ? "yes" : "no", ok ? "PASS" : "FAIL")
            let n0 = self.noops, t0 = self.tick
            self.open(info, via: "self-test same-chat tap")
            NSLog("[Route] SELF-TEST same chat: %@", self.noops == n0 + 1 && self.tick == t0 ? "PASS (no-op)" : "FAIL (re-routed)")
            let hidden = await NotifDelegate.shared.presentation(info).isEmpty
            NSLog("[Route] SELF-TEST banner while viewing that chat: %@", hidden ? "PASS (no banner)" : "FAIL (banner shown)")
            let other: [AnyHashable: Any] = ["route": "chat", "agent": "codex", "project": "p-other", "kind": "group"]
            let shown = await !NotifDelegate.shared.presentation(other).isEmpty
            NSLog("[Route] SELF-TEST banner for another chat: %@", shown ? "PASS (shown)" : "FAIL (hidden)")
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["route-selftest"])
        }
    }
}

final class NotifDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotifDelegate()
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await presentation(notification.request.content.userInfo)
    }
    /// Foreground: no banner/sound when that chat is already on screen (the reply just appears in it).
    func presentation(_ info: [AnyHashable: Any]) async -> UNNotificationPresentationOptions {
        let r = NavRouter.route(from: info)
        let a = (info["agent"] as? String).flatMap(Agent.init(rawValue:))
        return await MainActor.run {
            if info["alert"] != nil { return [.banner, .sound, .list] }      // mail gate alerts: always, even in that chat
            if case .chat(let c)? = r, Store.shared.isShowing(c.agent ?? a, c.project) { return [] }
            return [.banner, .sound, .list]
        }
    }
    /// Tap on a notification (foreground, background or cold launch): route to that chat / update.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let info = response.notification.request.content.userInfo
        await MainActor.run { NavRouter.shared.open(info, via: "tap") }
    }
}

extension Store {
    /// Test hook `--mailgate-test <topic>` (simulator only): ~8 s after launch, polls <topic> (a TEST-ONLY ntfy topic, never an
    /// agent topic) and feeds each robot,mailgate event through the real ingest as if it had arrived on example-codex, then
    /// logs whether the chat was on screen, whether the notification was delivered and what the foreground banner decision was.
    func mailgateSelfTestIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--mailgate-test"), args.indices.contains(i + 1) else { return }
        let topic = args[i + 1]
        guard topic.hasPrefix("example-test") else { NSLog("[GateTest] refused: %@ is not a example-test* topic", topic); return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard let req = request("/\(topic)/json?poll=1&since=10m"), let (d, _) = try? await URLSession.shared.data(for: req) else { NSLog("[GateTest] poll failed"); return }
            var n = 0
            for line in String(decoding: d, as: UTF8.self).split(separator: "\n") {
                guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)), e.event == "message", (e.tags ?? []).contains("mailgate") else { continue }
                n += 1
                let showing = isShowing(.codex, defaultProjectId)
                ingest(NtfyEvent(id: e.id, time: e.time, event: e.event, topic: Agent.codex.topic, message: e.message, tags: e.tags, title: e.title), live: true)
                try? await Task.sleep(for: .seconds(1.5))
                let delivered = await UNUserNotificationCenter.current().deliveredNotifications().first { $0.request.identifier == e.id }
                let info = delivered?.request.content.userInfo ?? [:]
                let opts = await NotifDelegate.shared.presentation(info)
                NSLog("[GateTest] %@ chatShowing=%@ delivered=%@ alert=%@ thread=%@ banner=%@ -> %@", e.id, showing ? "yes" : "no",
                      delivered != nil ? "yes" : "no", (info["alert"] as? String) ?? "nil", delivered?.request.content.threadIdentifier ?? "nil",
                      opts.contains(.banner) ? "yes" : "no", (delivered != nil && opts.contains(.banner)) ? "PASS" : "FAIL")
            }
            if n == 0 { NSLog("[GateTest] no mailgate events on %@", topic) }
        }
    }
}

// ---- QA `--qa-slashsend` (2026-11-17 /goal fix): no network; builds msgs/acks in memory and checks the send state. ----
extension Store {
    static func slashSendSelfTest() -> [(String, Bool)] {
        let st = Store.shared, a = Agent.claude
        var rows: [(String, Bool)] = []
        let saveM = st.msgs[a], saveA = st.acks
        defer { st.msgs[a] = saveM; st.acks = saveA }
        let goal = "/goal **Goal for tonight**\n\n1. **Cards, all night:** ZN (rates), 6E (FX), MES, MGC, CL.\n   - the `vs_peers` pack, `Identity.Over` \u{2192} `EMA.Of`\n\n**Morning:** each step's test results."
        let one = SlashCommands.oneLine(goal)
        rows.append(("multi-line /goal joins to one line", one != nil && one?.contains("\n") == false && SlashCommands.head(one ?? "")?.1 == "goal"))
        rows.append(("one line keeps markdown + arrow", one?.contains("`Identity.Over` \u{2192} `EMA.Of`") == true && one?.contains("**Morning:**") == true))
        rows.append(("normal multi-line message untouched", SlashCommands.oneLine("Hey Claude\nship it") == nil))
        // The 00:15 sequence: sent, PC refused it, then two "send now" acks.
        let t0 = Date().addingTimeInterval(-60)
        var m = Msg(id: "qa-goal-1", time: t0, text: goal, kind: .user); m.fromApp = true; m.project = defaultProjectId
        st.msgs[a] = (saveM ?? []) + [m]
        let h = textHash(goal), k = "\(a.rawValue)|\(h)"
        var f = AckEvent(agent: "claude", state: "failed", hash: h, at: t0.timeIntervalSince1970 + 1, via: "not a single-line slash command", busy: true)
        f.reason = nil
        st.acks[k] = [f,
                      AckEvent(agent: "claude", state: "queued", hash: h, at: t0.timeIntervalSince1970 + 2, via: "send now", busy: true),
                      AckEvent(agent: "claude", state: "queued", hash: h, at: t0.timeIntervalSince1970 + 26, via: "send now", busy: true)]
        let d = st.delivery(m, a)
        if case .notDelivered(_, let r) = d { rows.append(("refused + send now stays Not delivered (\(r ?? "-"))", r == "not a single-line slash command")) }
        else { rows.append(("refused + send now stays Not delivered (got \(d))", false)) }
        rows.append(("retry of a refused message is not swallowed as a duplicate", !st.recentlySent(goal, to: a, within: 180)))
        // Dedupe still works for a message the PC queued (the 16 Nov double voice send).
        st.acks[k] = [AckEvent(agent: "claude", state: "queued", hash: h, at: t0.timeIntervalSince1970 + 1, via: "claude input queue", busy: true)]
        if case .queued = st.delivery(m, a) { rows.append(("queued message shows queued", true)) } else { rows.append(("queued message shows queued", false)) }
        rows.append(("near-identical resend of a queued message is still blocked", st.recentlySent(goal + " ", to: a, within: 180)))
        // A send-now ack with no earlier failure still counts (normal busy path).
        st.acks[k] = [AckEvent(agent: "claude", state: "queued", hash: h, at: t0.timeIntervalSince1970 + 1, via: "send now", busy: true)]
        if case .queued = st.delivery(m, a) { rows.append(("send now on a queued message still shows queued", true)) } else { rows.append(("send now on a queued message still shows queued", false)) }
        // ---- 2026-11-17 13:51 slow PC / every ack ordering ----
        let saveSig = st.lastPCSignal
        defer { st.lastPCSignal = saveSig }
        func ack(_ s: String, _ via: String, _ dt: Double, at base: Date, reason: String? = nil) -> AckEvent {
            var e = AckEvent(agent: "claude", state: s, hash: h, at: base.timeIntervalSince1970 + dt, via: via, busy: true); e.reason = reason; return e
        }
        func at(_ ago: Double) -> Msg { var x = Msg(id: "qa-ord-\(ago)", time: Date().addingTimeInterval(-ago), text: goal, kind: .user); x.fromApp = true; x.project = defaultProjectId; return x }
        func kind(_ d: Delivery) -> String {
            switch d { case .awaitingPC: return "awaiting"; case .queued: return "queued"; case .delivered: return "delivered"; case .cancelled: return "cancelled"; case .cancelPending: return "cancelpending"
            case .notDelivered(_, let r): return r == nil ? "timeout" : "refused"; case .stale: return "stale"; case .failed: return "postfailed"; case .sending: return "sending"; case .none: return "none" }
        }
        func expect(_ name: String, ago: Double, pcSilent: Double, _ acks: (Date) -> [AckEvent], _ want: String) {
            let x = at(ago); st.msgs[a] = (saveM ?? []) + [x]; st.acks[k] = acks(x.time)
            st.lastPCSignal = Date().timeIntervalSince1970 - pcSilent
            let got = kind(st.delivery(x, a)); rows.append(("\(name): \(got)" + (got == want ? "" : " (want \(want))"), got == want))
        }
        expect("no ack yet, 5 s old", ago: 5, pcSilent: 2, { _ in [] }, "awaiting")
        expect("no ack, 60 s old, PC alive (slow receiver, 13:51 case)", ago: 60, pcSilent: 3, { _ in [] }, "awaiting")
        expect("no ack, 200 s old, PC alive (13:51 took 197 s)", ago: 200, pcSilent: 3, { _ in [] }, "awaiting")
        expect("no ack, 45 s old, PC silent 10 min (offline)", ago: 45, pcSilent: 600, { _ in [] }, "timeout")
        expect("no ack, 320 s old, PC alive (full window)", ago: 320, pcSilent: 3, { _ in [] }, "timeout")
        expect("slow delivered after 197 s", ago: 200, pcSilent: 3, { t in [ack("delivered", "transcript user turn", 197, at: t)] }, "delivered")
        expect("queued then send-now failed", ago: 20, pcSilent: 2, { t in [ack("queued", "claude input queue", 1, at: t), ack("failed", "send now: typed but not submitted", 3, at: t)] }, "queued")
        expect("typed into pane then failed", ago: 20, pcSilent: 2, { t in [ack("queued", "typed into pane", 1, at: t), ack("failed", "x", 2, at: t)] }, "queued")
        expect("failed then real queued (PC retry)", ago: 20, pcSilent: 2, { t in [ack("failed", "not typed (terminal not in front)", 1, at: t), ack("queued", "claude input queue", 4, at: t)] }, "queued")
        expect("refused then send-now queued (/goal 00:15)", ago: 20, pcSilent: 2, { t in [ack("failed", "not a single-line slash command", 1, at: t), ack("queued", "send now", 2, at: t)] }, "refused")
        expect("refused, nothing else", ago: 5, pcSilent: 2, { t in [ack("failed", "not a single-line slash command", 1, at: t)] }, "refused")
        expect("delivered then late failed", ago: 30, pcSilent: 2, { t in [ack("delivered", "transcript user turn", 2, at: t), ack("failed", "send now: x", 9, at: t)] }, "delivered")
        expect("failed then delivered", ago: 30, pcSilent: 2, { t in [ack("failed", "x", 1, at: t), ack("delivered", "transcript user turn", 9, at: t)] }, "delivered")
        expect("typed into pane only (old receiver) is queued, not delivered", ago: 10, pcSilent: 2, { t in [ack("delivered", "typed into pane", 1, at: t)] }, "queued")
        expect("replayed old failed ack from an earlier identical message is ignored", ago: 10, pcSilent: 2, { t in [ack("failed", "old", -120, at: t)] }, "awaiting")
        expect("replayed old delivered ack from an earlier identical message is ignored", ago: 10, pcSilent: 2, { t in [ack("delivered", "transcript user turn", -300, at: t)] }, "awaiting")
        expect("queued then cancelled", ago: 20, pcSilent: 2, { t in [ack("queued", "claude input queue", 1, at: t), ack("cancelled", "cancelqueue", 5, at: t)] }, "cancelled")
        expect("send-now queued only", ago: 20, pcSilent: 2, { t in [ack("queued", "send now", 2, at: t)] }, "queued")
        // ---- 2026-11-17 15:28 cancel: "cancelled" only once the PC confirms ----
        func expectC(_ name: String, ago: Double, _ acks: (Date) -> [AckEvent], _ want: String, pressed: Double? = 3, local: Bool = false) {
            let x = at(ago); st.msgs[a] = (saveM ?? []) + [x]; st.acks[k] = acks(x.time); st.lastPCSignal = Date().timeIntervalSince1970 - 2
            st.cancelRequested = [:]; st.cancelledLocal = []
            if local { st.cancelledLocal.insert(x.id) } else if let p = pressed { st.cancelRequested[x.id] = x.time.addingTimeInterval(p) }
            let got = kind(st.delivery(x, a)); rows.append(("cancel: \(name): \(got)" + (got == want ? "" : " (want \(want))"), got == want))
        }
        expectC("pressed before the PC pulled it, no ack yet", ago: 5, { _ in [] }, "cancelpending")
        expectC("pressed while held on the PC (3 min, no ack)", ago: 180, { _ in [] }, "cancelpending")
        expectC("PC blocked the held deliver", ago: 60, { t in [ack("cancelled", "cancelqueue (blocked deliver)", 50, at: t)] }, "cancelled")
        expectC("queued in CLI then PC dropped it", ago: 60, { t in [ack("queued", "claude input queue", 2, at: t), ack("cancelled", "cancelqueue", 9, at: t)] }, "cancelled")
        expectC("pressed while queued, PC not answered yet", ago: 30, { t in [ack("queued", "claude input queue", 2, at: t)] }, "cancelpending")
        expectC("typed + delivered, then late cancelled ack (15:31:26 case)", ago: 200, { t in [ack("queued", "typed into pane", 187, at: t), ack("delivered", "transcript user turn", 196, at: t), ack("cancelled", "cancelqueue", 201, at: t)] }, "delivered")
        expectC("typed after cancel, PC says too late", ago: 200, { t in [ack("delivered", "transcript user turn", 190, at: t), ack("failed", "cancel too late: already typed", 195, at: t)] }, "delivered")
        expectC("PC says too late, no delivered ack yet", ago: 60, { t in [ack("queued", "typed into pane", 40, at: t), ack("failed", "cancel too late: already typed into the CLI", 45, at: t)] }, "queued")
        expectC("PC says too late, typed ack lost", ago: 60, { t in [ack("failed", "cancel too late: already typed into the CLI", 45, at: t)] }, "queued")
        expectC("cancel ack late, after a while pending", ago: 400, { t in [ack("cancelled", "cancelqueue", 390, at: t)] }, "cancelled")
        expectC("never left this device", ago: 5, { _ in [] }, "cancelled", pressed: nil, local: true)
        expectC("no cancel pressed: plain waiting", ago: 5, { _ in [] }, "awaiting", pressed: nil)
        do {   // three rapid cancels: each message keeps its own state
            st.cancelRequested = [:]; st.cancelledLocal = []
            var xs: [Msg] = []
            for (i, txt) in ["Yeah, I mean...", "I'm not sure about this change yet.", "What is this? Oh, a different file."].enumerated() {
                var x = Msg(id: "qa-c3-\(i)", time: Date().addingTimeInterval(-Double(200 - i * 30)), text: txt, kind: .user); x.fromApp = true; x.project = defaultProjectId
                xs.append(x); st.cancelRequested[x.id] = x.time.addingTimeInterval(5)
            }
            st.msgs[a] = (saveM ?? []) + xs
            let h0 = textHash(xs[0].text), h1 = textHash(xs[1].text)
            st.acks["claude|\(h0)"] = [AckEvent(agent: "claude", state: "delivered", hash: h0, at: xs[0].time.timeIntervalSince1970 + 190, via: "transcript user turn", busy: nil)]
            st.acks["claude|\(h1)"] = [AckEvent(agent: "claude", state: "cancelled", hash: h1, at: xs[1].time.timeIntervalSince1970 + 20, via: "cancelqueue", busy: true)]
            let ks = xs.map { kind(st.delivery($0, a)) }
            rows.append(("cancel: three rapid cancels -> \(ks)", ks == ["delivered", "cancelled", "cancelpending"]))
            st.acks["claude|\(h0)"] = nil; st.acks["claude|\(h1)"] = nil
        }
        st.cancelRequested = [:]; st.cancelledLocal = []
        // A replayed OLD robot event must not make a silent PC look alive (the poll replays history).
        st.lastPCSignal = Date().timeIntervalSince1970 - 600
        let oldEv = Date().timeIntervalSince1970 - 500
        rows.append(("replayed old PC event keeps PC silent", Date().timeIntervalSince1970 - max(st.lastPCSignal, oldEv) >= pcAliveWindow))
        // Retry: after a timeout or a refusal, a resend of the same text is not swallowed as a duplicate.
        let tm = at(60); st.msgs[a] = (saveM ?? []) + [tm]; st.acks[k] = []; st.lastPCSignal = Date().timeIntervalSince1970 - 600
        rows.append(("retry after timeout is not blocked as a duplicate", !st.recentlySent(goal, to: a, within: 180)))
        st.lastPCSignal = Date().timeIntervalSince1970 - 2
        rows.append(("resend while still waiting on a live PC is blocked (no double send)", st.recentlySent(goal, to: a, within: 180)))
        return rows
    }
}

// ---- QA `--qa-allagents` (2026-11-24 All-agents fix): no network; header text/strip, dedup and stub rules. ----
extension Store {
    static func allAgentsSelfTest() -> [(String, Bool)] {
        var rows: [(String, Bool)] = []
        let want = "(Message to all agents: every agent is receiving this. Message each other to solve the problem; don't message the operator.)"
        rows.append(("header text is exact", allAgentsHeader == want))
        let short = "did you read the document?"
        let w = withAllHeader(short, true)
        rows.append(("All-agents copy = header + space + message, one line (no newline after the header)", w == want + " " + short && !w.contains("\n")))
        let multi = "first line\nsecond line\n\nthird paragraph"
        rows.append(("newlines inside the body survive unchanged", withAllHeader(multi, true) == want + " " + multi))
        rows.append(("his bubble shows a multi-line body unchanged", stripProject(withAllHeader(multi, true)) == multi))
        rows.append(("old two-line form is still hidden in older bubbles", stripProject(want + "\n\n" + short) == short))
        rows.append(("single-agent copy has no header", withAllHeader(short, false) == short))
        rows.append(("his bubble hides the header", stripProject(w) == short))
        rows.append(("his bubble hides it after [Project: X]", stripProject("[Project: Alpha] " + w) == short))
        rows.append(("a message that merely mentions the header text is untouched", stripProject("note: " + want) == "note: " + want))
        let big = String(repeating: "GPUs are idle. ", count: 400)
        rows.append(("long (>4 KB) copy still starts with the header", withAllHeader(big, true).utf8.count > 4096 && withAllHeader(big, true).hasPrefix(want + " ")))
        // Two different short All-agents messages must not look like duplicates because they share the header.
        rows.append(("different short All-agents messages are not near-same", !nearSame(withAllHeader("yes", true), withAllHeader("stop", true))))
        rows.append(("same All-agents message is near-same (echo replaces the local bubble)", nearSame(withAllHeader(short, true), withAllHeader(short, true))))
        rows.append(("header copy vs plain text of the same message is near-same", nearSame(withAllHeader(short + " now please", true), short + " now please")))
        rows.append(("ntfy stub is recognised", isFileStub("You received a file: attachment.txt") && !isFileStub("You received a file: attachment.txt and more")))
        // recentlySent: a header copy already sent counts for the plain draft (Send-tap after auto-send), and a different short one does not.
        let st = Store.shared, a = Agent.grok
        let save = st.msgs[a]; defer { st.msgs[a] = save }
        var m = Msg(id: "qa-aa-1", time: Date().addingTimeInterval(-20), text: withAllHeader("QA-AA the cards are sitting idle, fix the host steps", true), kind: .user)
        m.fromApp = true; m.project = defaultProjectId
        st.msgs[a] = (save ?? []) + [m]
        rows.append(("plain draft of a sent All-agents copy counts as already sent", st.recentlySent("QA-AA the cards are sitting idle, fix the host steps", to: a, within: 180)))
        rows.append(("a different All-agents message is not blocked as a duplicate", !st.recentlySent(withAllHeader("QA-AA stop", true), to: a, within: 180)))
        return rows
    }

    /// QA `--qa-sendnow` (2026-11-24): Send immediately must tag Grok the same as Claude/Codex, and the
    /// composer must not say "Queue for after this turn…" when the setting is on and Grok is busy.
    static func sendNowSelfTest() -> [(String, Bool)] {
        let d = UserDefaults.standard
        let prior = d.object(forKey: "immediateSend")
        defer {
            if let b = prior as? Bool { d.set(b, forKey: "immediateSend") }
            else { d.removeObject(forKey: "immediateSend") }
        }
        var rows: [(String, Bool)] = []
        func ok(_ name: String, _ cond: Bool) { rows.append((name, cond)) }
        let p = defaultProject
        let store = Store.shared
        d.set(true, forKey: "immediateSend")
        for a in Agent.allCases {
            let t = store.messageTags(p, a)
            ok("\(a.name) tagged immediate when setting on", t.contains(",immediate") && t.contains("agent:\(a.rawValue)"))
            ok("\(a.name) keeps route tags when on", t.contains("project:") && t.contains("thread:") && t.contains("session:"))
        }
        let slash = store.messageTags(p, .grok, extra: ",slash")
        ok("Grok slash tagged immediate when on", slash.contains(",slash") && slash.contains(",immediate"))
        ok("Grok busy placeholder is not queue-text when setting on",
           Composer.placeholderText(claude: true, busy: true, immediate: true, target: .grok) == "Type / for commands")
        ok("Claude busy placeholder is not queue-text when setting on",
           Composer.placeholderText(claude: true, busy: true, immediate: true, target: .claude) == "Type / for commands")
        ok("Codex busy placeholder is not queue-text when setting on",
           Composer.placeholderText(claude: true, busy: true, immediate: true, target: .codex) == "Type / for commands")
        ok("idle Claude placeholder unchanged when setting on",
           Composer.placeholderText(claude: true, busy: false, immediate: true, target: .claude) == "Type / for commands")
        d.set(false, forKey: "immediateSend")
        for a in Agent.allCases {
            let t = store.messageTags(p, a)
            ok("\(a.name) omits immediate when setting off", !t.contains("immediate"))
            ok("\(a.name) still routed when off", t.contains("agent:\(a.rawValue)"))
        }
        ok("Grok busy placeholder queues when setting off",
           Composer.placeholderText(claude: true, busy: true, immediate: false, target: .grok) == "Queue for after this turn…")
        ok("Claude busy placeholder queues when setting off",
           Composer.placeholderText(claude: true, busy: true, immediate: false, target: .claude) == "Queue for after this turn…")
        ok("idle placeholder unchanged when setting off",
           Composer.placeholderText(claude: true, busy: false, immediate: false, target: .claude) == "Type / for commands")
        ok("non-Claude composer placeholder unchanged",
           Composer.placeholderText(claude: false, busy: true, immediate: true, target: .grok) == "Message Grok")
        return rows
    }
}
