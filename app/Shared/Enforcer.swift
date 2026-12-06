import SwiftUI
import UserNotifications

/// AGENTS.md enforcer suggestions. A PC watcher posts suggestions; the user decides. NOTHING is ever auto-accepted:
/// the only path that publishes a decision is a button tap (EnforcerCard / EnforcerListView).
///   PC  -> example-enforcer       {"type":"enforcer_suggestion","id","agent","project","rule_line","rule","evidence",
///                                   "evidence_msg_id","issue","suggestion","severity":"low|med|high","time",
///                                   "source","source_id","checker_input","flagged_text","model_rationale","confidence"}
///   PC  -> example-enforcer       {"type":"enforcer_status","id","status":"sent|failed|dismissed"}
///   app -> example-enforcer-resp  {"type":"enforcer_decision","id","decision":"accept"|"reject"}
/// Store subscribes to the topic with the agent feeds (Store.topics) and hands its events here (Store.ingest).
/// Test hook: `--enforcer-topic example-test-…` swaps both topics (resp = <topic>-resp); only example-test* names are accepted.
enum EnforcerTopics {
    static let topic: String = {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--enforcer-topic"), a.indices.contains(i + 1), a[i + 1].hasPrefix("example-test") { return a[i + 1] }
        return "example-enforcer"
    }()
    static var resp: String { topic + "-resp" }
}

struct EnforcerSuggestion: Identifiable, Equatable {
    let id: String
    var agent: Agent
    var project: String
    var ruleLine: String
    var rule: String
    var evidence: String
    var evidenceMsgId: String?
    var issue: String
    var suggestion: String
    var severity: String
    var time: Date
    /// Which enforcer produced this card (e.g. "AGENTS.md enforcer").
    var source: String
    var sourceId: String
    /// Exact chat lines the checker model received for this batch.
    var checkerInput: String
    /// The flagged agent line text (clipped).
    var flaggedText: String
    /// How the model arrived at the decision.
    var modelRationale: String
    var confidence: String
    var sevColor: Color { severity == "high" ? .red : severity == "med" ? .orange : .yellow }
    var sourceLabel: String { source.isEmpty ? "AGENTS.md enforcer" : source }
}

@MainActor final class Enforcer: ObservableObject {
    static let shared = Enforcer()
    @Published private(set) var items: [String: EnforcerSuggestion] = [:]
    @Published private(set) var status: [String: String] = [:]          // id -> sent|failed|dismissed (from the PC)
    @Published private(set) var decisions: [String: String] = Enforcer.loadDecisions()   // id -> accept|reject (local, persisted)
    @Published var sending = Set<String>()
    @Published var sendError: [String: String] = [:]
    @Published private(set) var power: [EnforcerPower] = []   // last enforcer_power snapshot from the PC
    @Published var powerKnown = false
    @Published var toggling = Set<String>()
    @Published private(set) var idleNudgePending: Agent?
    @Published private(set) var idleNudgeError: String?
    @Published var statusDetail: [String: String] = [:]   // id -> PC reason ("Answered by you at 12:37", "Sent to Claude", …)
    /// One human outcome for a card that is no longer pending (PC status wins over the local tap).
    func outcome(_ id: String) -> String? {
        let st = status[id], d = decisions[id], det = statusDetail[id]
        switch st {
        case "expired"?: return det ?? "Expired"
        case "accepted"?, "sent"?: return (det?.hasPrefix("Sent") == true) ? det! : "Sent"      // raw receiver detail stays in Details
        case "failed"?: return "Failed" + (det.map { ": " + $0 } ?? "")
        case "dismissed"?: return d == "reject" ? "Rejected" : (det ?? "Dismissed")
        case nil, "pending"?: break
        case let x?: return det ?? x.capitalized
        }
        if sending.contains(id) { return d == "accept" ? "Sending…" : d == "reply" ? "Sending…" : "Rejecting…" }
        if d == "accept" { return "Accepted · waiting for the PC" }
        if d == "reject" { return "Rejected" }
        if d == "reply" { return "Replied · waiting for the PC" }
        return nil
    }

    struct EnforcerPower: Identifiable, Equatable {
        let id: String
        let name: String
        var enabled: Bool
        var detail: String
        var settings: [String: Double] = [:]   // 2026-11-30: operator-editable numbers (idle agents: nudge gap etc.)
        var pendingExceptions: Int = 0          // AGENTS.md only: REFLIB exceptions waiting on Satoshi
        var pendingReviewsTotal: Int = 0        // review-queue items waiting (time-waste / auto-answer rows)
        var blurb: String = ""                  // 2026-12-06: one plain line saying what it does
        var group: String = "enforcer"          // "enforcer" (judges agents) | "system" (plumbing, under System health)
        var statusOnly: Bool = false            // no on/off switch (status rows such as the learning loop)
    }

    // MARK: 2026-11-30 enforcer detail feed (enforcer_power.py -> enforcer_details.py)
    // PC -> example-enforcer {"type":"enforcer_detail_part","key","sha","part","parts","data"}; join data of 1..N.
    struct InfoKV: Hashable { let label: String; let value: String }
    struct InfoSection: Hashable { let title: String; let source: String; let kind: String; let text: String }
    struct EnforcerInfo: Equatable { var id: String; var name: String; var summary: String; var settings: [InfoKV]; var sections: [InfoSection] }
    struct ReflibException: Identifiable, Hashable {
        let id: String; var reflib: String; var aliases: [String]; var module: String; var agent: String
        var reason: String; var evidence: String; var date: String; var status: String; var approvedBy: String; var approvedAt: String
    }
    @Published private(set) var infos: [String: EnforcerInfo] = [:]
    @Published private(set) var exceptions: [ReflibException] = []
    @Published private(set) var exceptionsKnown = false
    @Published var exceptionBusy = Set<String>()
    @Published var exceptionError: [String: String] = [:]
    private var partBuf: [String: [Int: String]] = [:]
    // 2026-12-06: per-enforcer page (recent actions, lessons), training/test data ("data:<id>") and Graphiti memory ("memory").
    @Published private(set) var pages: [String: EnfPage] = [:]
    @Published private(set) var dataSets: [String: [EnfDataSet]] = [:]
    @Published private(set) var memory: EnfMemory?
    var enforcerRows: [EnforcerPower] { power.filter { $0.group != "system" } }
    var systemRows: [EnforcerPower] { power.filter { $0.group == "system" } }

    // MARK: 2026-11-30 review queue + exceptions straight from a card
    // PC -> example-enforcer enforcer_detail_part key "review-queue" (review_queue.payload(): items[id,kind,agent,title,question,
    //        answer,reason,status,created,decided,correction,delivery,decision,confidence,wasted_s]).
    // app -> example-enforcer-resp {"type":"auto_answer_review","id","verdict":"approve"|"disapprove","correction"}
    // app -> example-enforcer-resp {"type":"reflib_exception","action":"add","reflib","reason","agent","warning_id","card_id","evidence","source","module"}
    //        (the PC only reports success by re-publishing reflib-exceptions with the new row; the app never assumes it.)
    struct ReviewItem: Identifiable, Hashable {
        let id: String; var kind: String; var agent: String; var title: String; var question: String; var answer: String
        var reason: String; var status: String; var time: Date; var decision: String; var confidence: String; var wastedS: Double?
        var kindLabel: String { kind == "time_waste" ? "Time Waste" : kind == "auto_answer" ? "Auto-answer" : "Suggested answer" }
    }
    @Published private(set) var reviews: [ReviewItem] = []
    @Published private(set) var reviewsKnown = false
    @Published var reviewBusy = Set<String>()
    @Published var reviewError: [String: String] = [:]
    @Published var reviewSent: [String: String] = [:]          // id -> verdict, hidden at once; rolled back if the POST fails
    var pendingReviews: [ReviewItem] { reviews.filter { $0.status == "pending" && reviewSent[$0.id] == nil } }   // withdrawn/superseded/decided hidden
    var pendingReviewCount: Int { reviewsKnown ? pendingReviews.count : (power.map(\.pendingReviewsTotal).max() ?? 0) }

    func review(_ r: ReviewItem, _ verdict: String, correction: String = "") {
        guard !reviewBusy.contains(r.id) else { return }
        reviewBusy.insert(r.id); reviewError[r.id] = nil; reviewSent[r.id] = verdict
        Task { @MainActor in
            let obj: [String: Any] = ["type": "auto_answer_review", "id": r.id, "verdict": verdict,
                                      "correction": verdict == "disapprove" ? correction.trimmingCharacters(in: .whitespacesAndNewlines) : ""]
            let ok = await postResp(obj)
            reviewBusy.remove(r.id)
            if !ok { reviewSent[r.id] = nil; reviewError[r.id] = "Couldn't reach the PC; try again." }
        }
    }

    struct ExceptionDraft: Identifiable { let id = UUID(); var cardId: String; var agent: String; var source: String; var text: String; var reflib: String }
    @Published var exceptionDraft: ExceptionDraft?            // group chat long-press -> sheet on RootTabs
    @Published var addState: [String: String] = [:]           // draft key -> sending | added | notadded | failed

    static func isEnforcerText(_ t: String) -> Bool {
        t.range(of: #"^\s*\[[^\]\n]*(enforcer|time waste|auto-answer)[^\]\n]*\]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    /// "REFLIB has no regression gate timing analysis; why do we?" -> "regression gate timing analysis"
    static func reflibTopic(_ t: String) -> String {
        if let r = t.range(of: #"REFLIB has no ([^;?.\n]+)"#, options: [.regularExpression, .caseInsensitive]) {
            return String(t[r]).replacingOccurrences(of: #"(?i)^REFLIB has no "#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        return ""
    }
    private static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: #"^\s*\[[^\]]*\]\s*"#, with: "", options: .regularExpression)
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// The card a delivered chat line came from (same agent if known, newest first).
    func matchCard(text: String, agent: Agent?) -> EnforcerSuggestion? {
        let t = Self.norm(text); guard t.count >= 12 else { return nil }
        return sorted.first { s in
            if let agent, s.agent != agent { return false }
            for f in [s.issue, s.suggestion, s.flaggedText] {
                let n = Self.norm(f); if n.count < 12 { continue }
                let head = String(n.prefix(60))
                if t.contains(head) || n.contains(String(t.prefix(60))) { return true }
            }
            return false
        }
    }
    func draft(for s: EnforcerSuggestion) -> ExceptionDraft {
        let text = [s.issue, Self.human(s.suggestion)].filter { !$0.isEmpty }.joined(separator: "\n")
        let reflib = Self.reflibTopic(text)
        return ExceptionDraft(cardId: s.id, agent: s.agent.rawValue, source: s.sourceLabel, text: text, reflib: reflib.isEmpty ? s.rule : reflib)
    }
    func draft(forText text: String, agent: Agent?) -> ExceptionDraft {
        if let c = matchCard(text: text, agent: agent) { var d = draft(for: c); d.text = text; return d }
        let src = text.range(of: #"^\s*\[([^\]]*)\]"#, options: .regularExpression).map { String(text[$0]).trimmingCharacters(in: CharacterSet(charactersIn: "[] ")) } ?? "Enforcer"
        return ExceptionDraft(cardId: "", agent: agent?.rawValue ?? "", source: src, text: text, reflib: Self.reflibTopic(text))
    }
    func draft(for r: ReviewItem) -> ExceptionDraft {
        let text = [r.title, Self.human(r.question), r.answer].filter { !$0.isEmpty }.joined(separator: "\n")
        return ExceptionDraft(cardId: r.id, agent: r.agent, source: r.kindLabel, text: text, reflib: Self.reflibTopic(text).isEmpty ? r.title : Self.reflibTopic(text))
    }
    /// Feed text that is a raw JSON blob (Time Waste keys) is not for humans.
    static func human(_ t: String) -> String { t.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") ? "" : t }
    /// A Time Waste / auto-answer card that also sits in the review queue shows once (as the review item); a withdrawn
    /// or decided review hides its card too.
    func coveredByReview(_ s: EnforcerSuggestion) -> Bool {
        let issue = Self.norm(s.issue); guard issue.count >= 12 else { return false }
        let head = String(issue.prefix(30))
        return reviews.contains { r in r.agent.lowercased() == s.agent.rawValue && Self.norm(r.title).hasPrefix(head) }
    }
    static func draftKey(_ d: ExceptionDraft) -> String { d.cardId.isEmpty ? d.id.uuidString : d.cardId }

    /// Send the exception to the PC. Success = the row shows up in the re-published reflib-exceptions list (checked for 25 s).
    func addException(_ d: ExceptionDraft, reflib: String, reason: String) {
        let key = Self.draftKey(d), why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !why.isEmpty, addState[key] != "sending" else { return }
        addState[key] = "sending"
        let before = Set(exceptions.map(\.id))
        Task { @MainActor in
            let obj: [String: Any] = ["type": "reflib_exception", "action": "add", "reflib": reflib.trimmingCharacters(in: .whitespacesAndNewlines),
                                      "reason": why, "agent": d.agent, "warning_id": d.cardId, "card_id": d.cardId,
                                      "evidence": String(d.text.prefix(1500)), "source": d.source, "module": ""]
            guard await postResp(obj) else { addState[key] = "failed"; return }
            for _ in 0..<25 {
                try? await Task.sleep(for: .seconds(1))
                if exceptions.contains(where: { !before.contains($0.id) && $0.reason.trimmingCharacters(in: .whitespacesAndNewlines) == why }) {
                    addState[key] = "added"
                    if let c = items[d.cardId], isPending(c.id) { decide(c, accept: false) }
                    if let r = reviews.first(where: { $0.id == d.cardId }), r.status == "pending" { review(r, "disapprove", correction: "Exception: " + why) }
                    return
                }
            }
            addState[key] = "notadded"
        }
    }
    var pendingExceptions: Int {
        exceptionsKnown ? exceptions.filter { $0.status == "pending" }.count
                        : (power.first(where: { $0.id == "agents-md-enforcer" })?.pendingExceptions ?? 0)
    }

    func powerOn(_ id: String) -> Bool? {
        guard powerKnown, let row = power.first(where: { $0.id == id }) else { return nil }
        return row.enabled
    }

    var sorted: [EnforcerSuggestion] { items.values.sorted { $0.time > $1.time } }
    func isPending(_ id: String) -> Bool { decisions[id] == nil && (status[id] == nil || status[id] == "pending") }
    var pendingCount: Int { items.keys.filter(isPending).count }

    private static func loadDecisions() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: "enforcerDecisions") as? [String: String] ?? [:]
    }
    private func saveDecisions() { UserDefaults.standard.set(decisions, forKey: "enforcerDecisions") }

    private static func date(_ v: Any?, fallback: Double) -> Date {
        if let n = v as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue > 1e12 ? n.doubleValue / 1000 : n.doubleValue) }
        if let s = v as? String {
            if let d = Double(s) { return Date(timeIntervalSince1970: d) }
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) ?? ISO8601DateFormatter().date(from: s) { return d }
        }
        return Date(timeIntervalSince1970: fallback)
    }
    /// rule_line 0 / negative / non-numeric junk = no line (no "AGENTS.md L0").
    private static func ruleLineText(_ v: Any?) -> String {
        let t = str(v).trimmingCharacters(in: .whitespaces)
        if let n = Int(t) { return n > 0 ? String(n) : "" }
        return t
    }
    private static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    /// ntfy inlines only small payloads. A suggestion with checker_input arrives as
    /// "You received a file: attachment.json" plus e.attachment; fetch that body.
    private func payloadText(_ e: NtfyEvent) async -> String? {
        if let t = e.message, (try? JSONSerialization.jsonObject(with: Data(t.utf8))) is [String: Any] {
            return t
        }
        guard let url = e.attachment?.url, let d = await Store.shared.fetchFile(url) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// One ntfy event from the enforcer topic (called by Store.ingest; `seen` there already dedupes by event id).
    func ingest(_ e: NtfyEvent, live: Bool) {
        if let text = e.message, let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            ingestJSON(j, fallbackTime: e.time, live: live)
            return
        }
        guard e.attachment?.url != nil else { return }
        Task { @MainActor in await ingestResolving(e, live: live) }
    }

    func ingestResolving(_ e: NtfyEvent, live: Bool) async {
        guard let text = await payloadText(e),
              let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        ingestJSON(j, fallbackTime: e.time, live: live)
    }

    private static func powerRow(_ v: Any) -> EnforcerPower? {
        guard let d = v as? [String: Any] else { return nil }
        let id = str(d["id"]); if id.isEmpty { return nil }
        return EnforcerPower(id: id, name: str(d["name"]).isEmpty ? id : str(d["name"]),
                             enabled: (d["enabled"] as? Bool) ?? (str(d["enabled"]).lowercased() == "true"),
                             detail: str(d["detail"]),
                             settings: ((d["settings"] as? [String: Any]) ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue },
                             pendingExceptions: (d["pending_exceptions"] as? NSNumber)?.intValue ?? 0,
                             pendingReviewsTotal: (d["pending_reviews_total"] as? NSNumber)?.intValue ?? 0,
                             blurb: str(d["blurb"]), group: str(d["group"]).isEmpty ? "enforcer" : str(d["group"]),
                             statusOnly: (d["status_only"] as? Bool) ?? false)
    }

    private func ingestJSON(_ j: [String: Any], fallbackTime: Double, live: Bool) {
        // Power snapshots have no top-level "id" — handle them before the id guard.
        if (j["type"] as? String) == "enforcer_power" {
            let rows = (j["enforcers"] as? [Any] ?? []).compactMap(Self.powerRow)
            if !rows.isEmpty { power = rows; powerKnown = true; Store.shared.objectWillChange.send() }
            return
        }
        if (j["type"] as? String) == "enforcer_detail_part" { ingestPart(j); return }
        guard let id = j["id"].map(Self.str), !id.isEmpty else { return }
        switch j["type"] as? String {
        case "enforcer_suggestion":
            guard let a = Agent(rawValue: Self.str(j["agent"]).lowercased()) else { return }
            let isNew = items[id] == nil
            let p = Self.str(j["project"])
            let src = Self.str(j["source"]); let srcId = Self.str(j["source_id"])
            items[id] = EnforcerSuggestion(id: id, agent: a, project: p.isEmpty ? defaultProjectId : p, ruleLine: Self.ruleLineText(j["rule_line"]),
                                           rule: Self.str(j["rule"]), evidence: Self.str(j["evidence"]),
                                           evidenceMsgId: j["evidence_msg_id"].map(Self.str), issue: Self.str(j["issue"]),
                                           suggestion: Self.str(j["suggestion"]), severity: Self.str(j["severity"]).lowercased(),
                                           time: Self.date(j["time"], fallback: fallbackTime),
                                           source: src.isEmpty ? "AGENTS.md enforcer" : src,
                                           sourceId: srcId.isEmpty ? "agents-md-enforcer" : srcId,
                                           checkerInput: Self.str(j["checker_input"]),
                                           flaggedText: Self.str(j["flagged_text"]),
                                           modelRationale: Self.str(j["model_rationale"]),
                                           confidence: Self.str(j["confidence"]))
            Store.shared.objectWillChange.send()          // the feeds are built from Store; redraw them with the card
            if isNew && live && isPending(id) { banner(items[id]!) }
        case "enforcer_status":
            status[id] = Self.str(j["status"]).lowercased()
            let det = [Self.str(j["detail"]), Self.str(j["expire_reason"])].first { !$0.isEmpty } ?? ""
            statusDetail[id] = det.isEmpty ? nil : det
            Store.shared.objectWillChange.send()
        default: return
        }
    }

    private func ingestPart(_ j: [String: Any]) {
        let key = Self.str(j["key"]), sha = Self.str(j["sha"])
        guard !key.isEmpty, let part = (j["part"] as? NSNumber)?.intValue, let parts = (j["parts"] as? NSNumber)?.intValue, parts > 0 else { return }
        let bk = key + "|" + sha
        var buf = partBuf[bk] ?? [:]; buf[part] = Self.str(j["data"]); partBuf[bk] = buf
        guard buf.count == parts else { return }
        partBuf[bk] = nil
        let blob = (1...parts).compactMap { buf[$0] }.joined()
        guard let o = try? JSONSerialization.jsonObject(with: Data(blob.utf8)) as? [String: Any] else { return }
        if key == "reflib-exceptions" {
            exceptions = ((o["exceptions"] as? [[String: Any]]) ?? []).compactMap { e in
                let id = Self.str(e["id"]); if id.isEmpty { return nil }
                return ReflibException(id: id, reflib: Self.str(e["reflib"]), aliases: (e["aliases"] as? [String]) ?? [], module: Self.str(e["module"]),
                                     agent: Self.str(e["agent"]), reason: Self.str(e["reason"]), evidence: Self.str(e["evidence"]),
                                     date: Self.str(e["date"]), status: Self.str(e["status"]).lowercased(),
                                     approvedBy: Self.str(e["approved_by"]), approvedAt: Self.str(e["approved_at"]))
            }
            exceptionsKnown = true; exceptionBusy.removeAll()
        } else if key == "review-queue" {
            reviews = ((o["items"] as? [[String: Any]]) ?? []).compactMap { e in
                let id = Self.str(e["id"]); if id.isEmpty { return nil }
                return ReviewItem(id: id, kind: Self.str(e["kind"]), agent: Self.str(e["agent"]), title: Self.str(e["title"]),
                                  question: Self.str(e["question"]), answer: Self.str(e["answer"]), reason: Self.str(e["reason"]),
                                  status: Self.str(e["status"]).lowercased(), time: Self.date(e["created"], fallback: Date().timeIntervalSince1970),
                                  decision: Self.str(e["decision"]), confidence: Self.str(e["confidence"]), wastedS: (e["wasted_s"] as? NSNumber)?.doubleValue)
            }
            for (id, _) in reviewSent where reviews.first(where: { $0.id == id })?.status != "pending" { reviewSent[id] = nil }
            reviewsKnown = true
        } else if key.hasPrefix("data:") {
            dataSets[String(key.dropFirst(5))] = ((o["sets"] as? [[String: Any]]) ?? []).map(EnfDataSet.init)
        } else if key == "memory" {
            memory = EnfMemory(o)
        } else {
            pages[key] = EnfPage(o)
            let kv = ((o["settings"] as? [[String: Any]]) ?? []).map { InfoKV(label: Self.str($0["label"]), value: Self.str($0["value"])) }
            let secs = ((o["sections"] as? [[String: Any]]) ?? []).map {
                InfoSection(title: Self.str($0["title"]), source: Self.str($0["source"]), kind: Self.str($0["kind"]), text: Self.str($0["text"]))
            }
            infos[key] = EnforcerInfo(id: key, name: Self.str(o["name"]), summary: Self.str(o["summary"]), settings: kv, sections: secs)
        }
        Store.shared.objectWillChange.send()
    }

    private func postResp(_ obj: [String: Any], tags: String = "robot,enforcer") async -> Bool {
        guard var req = Store.shared.request("/" + EnforcerTopics.resp), let body = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
        req.setValue("enforcer", forHTTPHeaderField: "Title"); req.setValue(tags, forHTTPHeaderField: "Tags")
        for attempt in 0..<2 {
            if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 { return true }
            if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
        }
        return false
    }

    /// Ask the PC to re-send every enforcer's detail + the REFLIB exceptions now.
    func requestDetails() { Task { @MainActor in _ = await postResp(["type": "enforcer_detail_request"]) } }

    /// Approve forever / Reject / Revoke one REFLIB exception (a tap = Satoshi's own OK; the PC records approved_by=Satoshi).
    func exceptionAction(_ x: ReflibException, _ action: String) {
        guard !exceptionBusy.contains(x.id) else { return }
        exceptionBusy.insert(x.id); exceptionError[x.id] = nil
        Task { @MainActor in
            let ok = await postResp(["type": "reflib_exception", "id": x.id, "action": action])
            if !ok { exceptionBusy.remove(x.id); exceptionError[x.id] = "Couldn't reach the PC; try again." }
            // success: the PC re-publishes the list; busy clears when it lands (fallback 20 s)
            try? await Task.sleep(for: .seconds(20)); exceptionBusy.remove(x.id)
        }
    }

    /// Local banner for a new suggestion (always shown, even with that chat open; tap opens that agent's chat).
    private func banner(_ s: EnforcerSuggestion) {
        let c = UNMutableNotificationContent()
        c.title = "\(s.sourceLabel): \(s.agent.name)" + (s.severity.isEmpty ? "" : " · \(s.severity)")
        let proofBit = s.modelRationale.isEmpty ? "" : " · " + String(s.modelRationale.prefix(80))
        c.body = String(((s.issue.isEmpty ? s.suggestion : s.issue) + proofBit).prefix(300))
        c.sound = .default
        c.threadIdentifier = "enforcer"
        c.userInfo = ["route": "chat", "agent": s.agent.rawValue, "project": s.project, "kind": "agent", "alert": "enforcer"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "enf-" + s.id, content: c, trigger: nil))
    }

    /// Launch catch-up: the last 48 h of the topic (no banners), so cards survive relaunches.
    func catchUp() async {
        guard let req = Store.shared.request("/\(EnforcerTopics.topic)/json?poll=1&since=48h"),
              let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return }
        for line in String(decoding: d, as: UTF8.self).split(separator: "\n") {
            if let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)), e.event == "message" { await ingestResolving(e, live: false) }
        }
        NSLog("[Enforcer] catchUp items=%d pending=%d", items.count, pendingCount)
        for s in sorted.prefix(8) {
            NSLog("[Enforcer] card %@ L%@ status=%@ decision=%@", s.id, s.ruleLine, status[s.id] ?? "-", decisions[s.id] ?? "-")
        }
    }

    /// --qa-enfpage-fixture <dir>: load suggestion/status JSON files (no network). For Enforcers-page screenshots.
    func loadFixture(_ dir: String) {
        let url = URL(fileURLWithPath: dir)
        let files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for f in files {
            guard let d = try? Data(contentsOf: f),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            ingestJSON(j, fallbackTime: Date().timeIntervalSince1970, live: false)
        }
        NSLog("[Enforcer] fixture %d files, items=%d", files.count, items.count)
    }

    /// Button tap only. Publishes the decision; the PC watcher does the sending and reports enforcer_status.
    func decide(_ s: EnforcerSuggestion, accept: Bool, correction: String = "") {
        guard decisions[s.id] == nil, !sending.contains(s.id) else { return }
        let d = accept ? "accept" : "reject"
        // Optimistic: fold the card immediately (Group feed + Enforcers tab share this path). Roll back only if POST fails.
        decisions[s.id] = d; saveDecisions(); sendError[s.id] = nil
        sending.insert(s.id)
        Store.shared.objectWillChange.send()
        var obj: [String: Any] = ["type": "enforcer_decision", "id": s.id, "decision": d]
        let corr = correction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !accept && !corr.isEmpty { obj["correction"] = corr }
        Task { @MainActor in
            defer { sending.remove(s.id) }
            guard var req = Store.shared.request("/" + EnforcerTopics.resp), let body = try? JSONSerialization.data(withJSONObject: obj) else {
                decisions[s.id] = nil; saveDecisions(); sendError[s.id] = "Couldn't reach the PC; try again."
                Store.shared.objectWillChange.send(); return
            }
            req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
            req.setValue("enforcer", forHTTPHeaderField: "Title"); req.setValue("robot,enforcer", forHTTPHeaderField: "Tags")
            for attempt in 0..<2 {
                if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 {
                    return
                }
                if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
            }
            decisions[s.id] = nil; saveDecisions()
            sendError[s.id] = "Couldn't reach the PC; try again."
            Store.shared.objectWillChange.send()
        }
    }

    /// Reply: Satoshi types his own answer on the card. It is sent to the agent and saved as a lesson.
    func reply(_ s: EnforcerSuggestion, text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, decisions[s.id] == nil, !sending.contains(s.id) else { return }
        decisions[s.id] = "reply"; saveDecisions(); sendError[s.id] = nil
        sending.insert(s.id)
        Store.shared.objectWillChange.send()
        var obj: [String: Any] = ["type": "enforcer_decision", "id": s.id, "decision": "reply", "reply": t]
        Task { @MainActor in
            defer { sending.remove(s.id) }
            guard var req = Store.shared.request("/" + EnforcerTopics.resp), let body = try? JSONSerialization.data(withJSONObject: obj) else {
                decisions[s.id] = nil; saveDecisions(); sendError[s.id] = "Couldn't reach the PC; try again."
                Store.shared.objectWillChange.send(); return
            }
            req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
            req.setValue("enforcer", forHTTPHeaderField: "Title"); req.setValue("robot,enforcer", forHTTPHeaderField: "Tags")
            for attempt in 0..<2 {
                if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 {
                    return
                }
                if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
            }
            decisions[s.id] = nil; saveDecisions()
            sendError[s.id] = "Couldn't reach the PC; try again."
            Store.shared.objectWillChange.send()
        }
    }

    /// App -> example-enforcer-resp: {"type":"enforcer_setting"}. enforcer_power.py clamps it, writes gate config.json
    /// (the watcher re-reads it every tick) and posts enforcer_power back with the real value.
    func setSetting(_ id: String, _ key: String, _ value: Double) {
        if let i = power.firstIndex(where: { $0.id == id }) { power[i].settings[key] = value; Store.shared.objectWillChange.send() }
        let obj: [String: Any] = ["type": "enforcer_setting", "id": id, "key": key, "value": value]
        Task { @MainActor in
            guard var req = Store.shared.request("/" + EnforcerTopics.resp),
                  let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
            req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
            req.setValue("enforcer", forHTTPHeaderField: "Title")
            req.setValue("robot,enforcer,power", forHTTPHeaderField: "Tags")
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    static let idleWatcherID = "idle-agents"

    private static func idleNudgeKey(_ agent: Agent) -> String {
        "nudge_\(agent.rawValue)_enabled"
    }

    func idleNudgesEnabled(for agent: Agent) -> Bool? {
        let row = power.first { $0.id == Self.idleWatcherID }
        guard let value = row?.settings[Self.idleNudgeKey(agent)], value == 0 || value == 1 else { return nil }
        return value == 1
    }

    /// The watcher reports each supported 0/1 setting in its power snapshot.
    /// Keep the switch on the last state confirmed by the PC.
    func setIdleNudges(for agent: Agent, enabled: Bool) {
        guard idleNudgePending == nil,
              let current = idleNudgesEnabled(for: agent), current != enabled else { return }
        idleNudgePending = agent
        idleNudgeError = nil
        Task { @MainActor in
            defer { idleNudgePending = nil }
            let request: [String: Any] = [
                "type": "enforcer_setting", "id": Self.idleWatcherID,
                "key": Self.idleNudgeKey(agent), "value": enabled ? 1 : 0,
            ]
            if await postResp(request, tags: "robot,enforcer,power") {
                for _ in 0..<48 {
                    if idleNudgesEnabled(for: agent) == enabled { return }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            if idleNudgesEnabled(for: agent) != enabled {
                idleNudgeError = "The PC didn’t confirm the change for \(agent.name). Try again."
            }
        }
    }

    /// App -> example-enforcer-resp. The PC helper flips the STOP file and posts enforcer_power back.
    /// The switch stays on the last reported state until that snapshot arrives.
    func setEnabled(_ id: String, _ on: Bool) {
        guard !toggling.contains(id) else { return }
        toggling.insert(id)
        let obj: [String: Any] = ["type": "enforcer_enable", "id": id, "enabled": on]
        Task { @MainActor in
            defer { toggling.remove(id) }
            guard var req = Store.shared.request("/" + EnforcerTopics.resp),
                  let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
            req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
            req.setValue("enforcer", forHTTPHeaderField: "Title")
            req.setValue("robot,enforcer,power", forHTTPHeaderField: "Tags")
            _ = try? await URLSession.shared.data(for: req)
        }
    }
}

/// Inline card (group feed + Enforcers list). Pending = the proposed message plus small Accept / Reject / Reply pills.
/// Reasons and metadata stay behind a tap on the message. Once decided, collapses to one compact line; buttons gone.
struct EnforcerCard: View {
    let s: EnforcerSuggestion
    @ObservedObject var enf = Enforcer.shared
    @State private var showDetail = false
    var body: some View {
        let decision = enf.decisions[s.id], st = enf.status[s.id]
        // Collapse the moment a decision (or PC dismiss/sent/fail) exists — Group and tab share `decide`, so both fold together.
        // Buttons live only on EnforcerPendingCard; they never linger under a Rejected label.
        let decided = decision != nil || (st != nil && st != "pending")
        Group {
            if decided {
                Button { showDetail = true } label: {
                    EnforcerCompactLine(s: s, decision: decision, status: st)
                }
                .buttonStyle(.plain)
            } else {
                EnforcerPendingCard(s: s, onOpen: { showDetail = true })
            }
        }
        .contextMenu {
            Button { enf.exceptionDraft = enf.draft(for: s) } label: { Label("Add exception…", systemImage: "checkmark.shield") }
            if enf.isPending(s.id) {
                Button { enf.decide(s, accept: true) } label: { Label("Agree", systemImage: "checkmark") }
                Button(role: .destructive) { enf.decide(s, accept: false) } label: { Label("Reject card", systemImage: "xmark.circle") }
            }
        }
        .sheet(isPresented: $showDetail) {
            NavigationStack {
                EnforcerDetailView(s: s)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showDetail = false }
                        }
                    }
            }
        }
    }
}

/// One-line decided summary: rule · enforcer · Accepted/Rejected. No buttons.
struct EnforcerCompactLine: View {
    let s: EnforcerSuggestion
    let decision: String?
    let status: String?
    var body: some View {
        let statusWord: String = Enforcer.shared.outcome(s.id) ?? "Decided"
        let ruleBit = s.ruleLine.isEmpty ? (s.rule.isEmpty ? "AGENTS.md" : String(s.rule.prefix(48))) : "L\(s.ruleLine)"
        HStack(spacing: 8) {
            Image(systemName: status == "expired" ? "person.crop.circle.badge.checkmark" : status == "failed" ? "exclamationmark.triangle.fill"
                  : decision == "reject" || status == "dismissed" ? "xmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(status == "failed" ? Color.orange : decision == "reject" || status == "dismissed" || status == "expired" ? Color.secondary : Color.green)
            Text(s.ruleLine.isEmpty ? "\(statusWord) · \(s.sourceLabel)" : "\(statusWord) · \(s.sourceLabel) · \(ruleBit)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(s.time, style: .time).font(.caption2).foregroundStyle(CT.dim)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(CT.dim)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 680, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .accessibilityLabel("\(s.sourceLabel), \(ruleBit), \(statusWord)")
    }
}

/// Full pending card with Accept/Reject (buttons disappear the moment a decision lands).
/// 2026-11-30: a pending suggestion is ONE line until tapped (it used to flood the group feed and the Enforcers page).
struct EnforcerCollapsedLine: View {
    let s: EnforcerSuggestion
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(s.sevColor).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(s.sourceLabel) · \(s.agent.name)").font(.caption2.weight(.semibold)).foregroundStyle(CT.muted).lineLimit(1)
                Text(s.issue.isEmpty ? s.suggestion : s.issue).font(.subheadline).foregroundStyle(CT.fg).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text("Review").font(.caption2.weight(.semibold)).foregroundStyle(CT.accent)
                .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(CT.accent.opacity(0.14)))
            Text(s.time, style: .time).font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(CT.dim)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: 680, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        .contentShape(Rectangle())
        .accessibilityLabel("\(s.sourceLabel) suggestion for \(s.agent.name): \(s.issue). Tap to review.")
    }
}

/// 2026-11-30 shared look for the Enforcers screens: one spacing scale, one radius, small status dots.
enum EnfUI {
    static let radius: CGFloat = 12
    static let s1: CGFloat = 4, s2: CGFloat = 8, s3: CGFloat = 12, s4: CGFloat = 16
    static func dot(_ c: Color, _ size: CGFloat = 7) -> some View { Circle().fill(c).frame(width: size, height: size) }
    static func badge(_ n: Int, _ c: Color = .red) -> some View {
        Text("\(n)").font(.caption2.weight(.bold)).foregroundStyle(.white).monospacedDigit()
            .padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(c))
    }
    static func header(_ t: String, count: Int? = nil) -> some View {
        HStack(spacing: 6) {
            Text(t).font(.footnote.weight(.semibold)).foregroundStyle(CT.muted)
            if let count, count > 0 { Text("\(count)").font(.caption2.weight(.semibold)).foregroundStyle(CT.dim).monospacedDigit() }
        }.textCase(nil)
    }
}

struct EnforcerPendingCard: View {
    let s: EnforcerSuggestion
    var onOpen: (() -> Void)? = nil
    @ObservedObject var enf = Enforcer.shared
    @State private var showReply = false
    @State private var replyText = ""
    /// The text the card would send; reasons and metadata stay in Details.
    private var proposed: String {
        var t = s.suggestion.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("sent:") { t = String(t.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let r = t.range(of: " Reason:", options: .caseInsensitive) {
            t = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return t.isEmpty ? s.issue : t
    }
    var body: some View {
        let locked = enf.decisions[s.id] != nil || enf.status[s.id] != nil || enf.sending.contains(s.id)
        VStack(alignment: .leading, spacing: 10) {
            Text(proposed)
                .font(.body)
                .foregroundStyle(CT.fg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
                .onTapGesture { onOpen?() }
                .accessibilityLabel("Proposed message: \(proposed)")
            if showReply && !locked {
                TextField("Your answer", text: $replyText, axis: .vertical)
                    .font(.body)
                    .lineLimit(2...8)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
            }
            HStack(spacing: 8) {
                pill("Accept", .green, locked) { enf.decide(s, accept: true) }
                pill("Reject", .red, locked) { enf.decide(s, accept: false) }
                pill("Reply", CT.accent, locked) {
                    if showReply {
                        enf.reply(s, text: replyText)
                    } else {
                        showReply = true
                    }
                }
                if enf.sending.contains(s.id) { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
            }
            if let err = enf.sendError[s.id] { Text(err).font(.caption).foregroundStyle(.red) }
            else if locked, let why = enf.outcome(s.id) { Text(why).font(.caption).foregroundStyle(CT.muted) }
        }
        .padding(EnfUI.s3)
        .frame(maxWidth: 680, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(s.sevColor.opacity(0.35), lineWidth: 0.5))
    }
    private func pill(_ title: String, _ color: Color, _ locked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12).padding(.vertical, 5)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(Capsule().fill(color.opacity(locked ? 0.45 : 1)))
        .disabled(locked || (title == "Reply" && showReply && replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
        .accessibilityLabel(title)
    }
}

/// Home row: "Enforcers" with a pending-count badge.
struct EnforcerRow: View {
    @ObservedObject var enf = Enforcer.shared
    var body: some View {
        let waiting = enf.sorted.filter { enf.isPending($0.id) && !enf.coveredByReview($0) }.count + enf.pendingExceptions + enf.pendingReviewCount
        let on = enf.enforcerRows.filter(\.enabled).count
        HStack(spacing: 12) {
            HomeIcon(systemName: "checklist")
            VStack(alignment: .leading, spacing: 2) {
                Text("Enforcers").font(.body.weight(.semibold))
                Text(enf.powerKnown ? (waiting > 0 ? "\(waiting) waiting on you · \(on) of \(enf.enforcerRows.count) on" : "All clear · \(on) of \(enf.enforcerRows.count) on")
                                    : "Connecting to the PC…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if waiting > 0 { EnfUI.badge(waiting) }
        }
        .padding(.vertical, 2)
    }
}

/// Roster entry for the pinned Enforcers header (no invented heartbeats).
struct EnforcerRosterItem: Identifiable {
    let id: String
    let name: String
    let detail: String   // e.g. "Last suggestion · 5:20" / "Configured" / "Draft — not live"
    let tone: Color
}

@MainActor enum EnforcerRoster {
    /// Fixed catalog used until the first enforcer_power snapshot arrives from the PC.
    /// After that, the list and On/Off state come from the helper (includes Comm Breaker).
    static func items(from enf: Enforcer) -> [EnforcerRosterItem] {
        if enf.powerKnown {
            return enf.enforcerRows.map { row in
                EnforcerRosterItem(id: row.id, name: row.name, detail: powerDetail(row, enf: enf),
                                   tone: tone(id: row.id, on: row.enabled))
            }
        }
        let agentsMdLast = enf.sorted.filter { $0.sourceId == "agents-md-enforcer" || $0.sourceLabel.hasPrefix("AGENTS.md") }.first?.time
        let agentsDetail: String = {
            if let t = agentsMdLast {
                let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
                return "Last suggestion · \(f.string(from: t))"
            }
            return "Configured"
        }()
        return [
            EnforcerRosterItem(id: "agents-md-enforcer", name: "Rulebook check", detail: agentsDetail, tone: .accentColor),
            EnforcerRosterItem(id: "idle-agents", name: "Idle check", detail: "Live", tone: .green),
            EnforcerRosterItem(id: "auto-answer", name: "Auto-answer", detail: "Configured", tone: .secondary),
            EnforcerRosterItem(id: "comm-breaker", name: "Mail filter", detail: "Configured", tone: .secondary),
        ]
    }

    static func tone(id: String, on: Bool) -> Color {
        // 2026-11-30: status dot only (green = on, gray = off); no per-enforcer colors.
        return on ? .green : Color.secondary.opacity(0.6)
    }

    static func lastTime(_ id: String, enf: Enforcer) -> String? {
        guard let t = enf.sorted.first(where: { $0.sourceId == id })?.time else { return nil }
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f.string(from: t)
    }

    static func powerDetail(_ row: Enforcer.EnforcerPower, enf: Enforcer) -> String {
        let state = row.enabled ? "On" : "Off"
        if let t = enf.sorted.first(where: { $0.sourceId == row.id })?.time {
            let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
            return "\(state) · Last suggestion \(f.string(from: t))"
        }
        return row.detail.isEmpty ? state : "\(state)"
    }
}

struct EnforcerRosterHeader: View {
    @ObservedObject var enf = Enforcer.shared
    struct Open: Identifiable { let id: String }
    @State private var open: Open?
    var body: some View {
        let items = EnforcerRoster.items(from: enf)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, row in
                if i > 0 { Divider().opacity(0.3).padding(.leading, 17) }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: EnfUI.s2) {
                        Button { open = Open(id: row.id) } label: {
                            HStack(spacing: 10) {
                                EnfUI.dot(row.tone, 6)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(row.name).font(.subheadline.weight(.medium)).foregroundStyle(CT.fg).lineLimit(1)
                                    if let b = enf.power.first(where: { $0.id == row.id })?.blurb, !b.isEmpty {
                                        Text(b).font(.caption2).foregroundStyle(CT.muted).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: EnfUI.s2)
                                if row.id == "agents-md-enforcer", enf.pendingExceptions > 0 { EnfUI.badge(enf.pendingExceptions, .orange) }
                                if let t = EnforcerRoster.lastTime(row.id, enf: enf) {
                                    Text(t).font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                                }
                                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(CT.dim)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(row.name) details")
                        EnfSwitch(isOn: enf.powerOn(row.id) ?? false, disabled: enf.powerOn(row.id) == nil, busy: enf.toggling.contains(row.id),
                                  label: row.name) { enf.setEnabled(row.id, $0) }
                    }
                    .padding(.vertical, 6)
                    if row.id == "idle-agents" { IdleTimingDisclosure() }
                }
            }
            if !enf.systemRows.isEmpty {
                Divider().opacity(0.3).padding(.leading, 17)
                SystemHealthDisclosure { open = Open(id: $0) }
            }
        }
        .sheet(item: $open) { o in
            NavigationStack {
                EnforcerInfoView(id: o.id)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { open = nil } } }
            }
            #if os(macOS)
            .frame(minWidth: 620, minHeight: 640)
            #endif
        }
    }
}

/// 2026-11-30: small on/off pill instead of the system switch (which ignores controlSize on iOS).
struct EnfSwitch: View {
    let isOn: Bool
    var disabled = false
    var busy = false
    var label = ""
    let set: (Bool) -> Void
    var body: some View {
        Button { set(!isOn) } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Color.green.opacity(0.9) : Color.white.opacity(0.16)).frame(width: 28, height: 16)
                Circle().fill(Color.white).frame(width: 12, height: 12).padding(2)
                    .shadow(color: .black.opacity(0.25), radius: 0.5, y: 0.5)
            }
            .opacity(disabled || busy ? 0.45 : 1)
            .animation(.snappy(duration: 0.18), value: isOn)
            .frame(minWidth: 40, minHeight: 30, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled || busy)
        .accessibilityLabel(label.isEmpty ? "Enabled" : label)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// Idle Agents timing: one collapsed line ("Timing  5m · 2m · 30s ⌄"); tap opens one dropdown per value.
struct IdleTimingDisclosure: View {
    @ObservedObject var enf = Enforcer.shared
    @State private var open = CommandLine.arguments.contains("--qa-open-timing")
    var body: some View {
        if let row = enf.power.first(where: { $0.id == "idle-agents" }), !row.settings.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Text("Timing").font(.caption)
                        Spacer(minLength: EnfUI.s2)
                        if !open {
                            Text(IdleAgentsSettingsView.specs.filter { row.settings[$0.key] != nil }
                                    .map { IdleAgentsSettingsView.fmt(row.settings[$0.key] ?? $0.lo, $0.unit) }.joined(separator: " · "))
                                .font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                        }
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(open ? 180 : 0)).foregroundStyle(CT.dim)
                    }
                    .foregroundStyle(CT.muted)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 16).padding(.bottom, open ? 2 : 8)
                .accessibilityLabel(open ? "Hide timing" : "Show timing")
                if open { IdleAgentsSettingsView().padding(.leading, 16).padding(.bottom, 6) }
            }
        }
    }
}

/// 2026-11-30: tap an enforcer -> what it does, its settings, the exact prompt(s) it runs (live from
/// the PC files via the enforcer_detail_part feed) and, for AGENTS.md, the REFLIB exceptions with Approve/Reject/Revoke.
struct EnforcerInfoViewLegacy: View {
    let id: String
    @ObservedObject var enf = Enforcer.shared
    @State private var waited = false
    var body: some View {
        let info = enf.infos[id]
        let row = enf.power.first(where: { $0.id == id })
        ScrollView {
            VStack(alignment: .leading, spacing: EnfUI.s4) {
                HStack(spacing: EnfUI.s2) {
                    EnfUI.dot(row?.enabled == true ? .green : Color.secondary.opacity(0.6), 8)
                    Text(row?.enabled == true ? "On" : (row == nil ? "Unknown" : "Off")).font(.caption.weight(.semibold)).foregroundStyle(CT.muted)
                    if id == Enforcer.idleWatcherID, let row {
                        Spacer()
                        EnfSwitch(isOn: row.enabled, busy: enf.toggling.contains(id), label: "Idle watcher") {
                            enf.setEnabled(id, $0)
                        }
                    }
                }
                if id == Enforcer.idleWatcherID {
                    card("Nudges by agent") { IdleNudgeSettingsView() }
                }
                if let info {
                    if !info.summary.isEmpty { Text(info.summary).font(.callout).foregroundStyle(CT.fg).fixedSize(horizontal: false, vertical: true) }
                    if !info.settings.isEmpty {
                        card("Settings") {
                            ForEach(Array(info.settings.enumerated()), id: \.offset) { i, kv in
                                if i > 0 { Divider().opacity(0.4) }
                                HStack(alignment: .firstTextBaseline, spacing: EnfUI.s3) {
                                    Text(kv.label).font(.caption).foregroundStyle(CT.muted)
                                    Spacer(minLength: EnfUI.s2)
                                    Text(kv.value).font(.caption.monospacedDigit()).foregroundStyle(CT.fg).multilineTextAlignment(.trailing).lineLimit(2)
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }
                    if id == "idle-agents" { card("Timing") { IdleAgentsSettingsView() } }
                    if id == "agents-md-enforcer" { ReflibExceptionsList() }
                    ForEach(Array(info.sections.enumerated()), id: \.offset) { i, sec in
                        PromptBlock(section: sec, startOpen: i == 0)
                    }
                } else {
                    HStack(spacing: EnfUI.s2) {
                        if !waited { ProgressView().controlSize(.small) }
                        Text(waited ? "The PC hasn't sent this enforcer's details yet." : "Loading from the PC…").font(.callout).foregroundStyle(CT.muted)
                    }
                    if id == "agents-md-enforcer" { ReflibExceptionsList() }
                }
            }
            .frame(maxWidth: CT.maxWidth, alignment: .leading)
            .padding(CT.pagePadding)
        }
        .background(CT.bg.ignoresSafeArea())
        .navigationTitle(info?.name ?? row?.name ?? "Enforcer")
        .task {
            if enf.infos[id] == nil || (id == "agents-md-enforcer" && !enf.exceptionsKnown) { enf.requestDetails() }
            try? await Task.sleep(for: .seconds(12)); waited = true
        }
    }
    @ViewBuilder private func card<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            EnfUI.header(title)
            VStack(alignment: .leading, spacing: 0) { c() }
                .padding(.horizontal, EnfUI.s3).padding(.vertical, EnfUI.s1)
                .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        }
    }
}

/// One prompt / template / rules block: collapsible, monospaced, scrollable and selectable.
struct PromptBlock: View {
    let section: Enforcer.InfoSection
    @State private var open: Bool
    init(section: Enforcer.InfoSection, startOpen: Bool) { self.section = section; _open = State(initialValue: startOpen) }
    var body: some View {
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                HStack(spacing: EnfUI.s2) {
                    Image(systemName: section.kind == "rules" ? "list.bullet.rectangle" : "text.alignleft").font(.caption).foregroundStyle(CT.accent)
                    Text(section.title).font(.subheadline.weight(.semibold)).foregroundStyle(CT.fg).multilineTextAlignment(.leading)
                    Spacer(minLength: EnfUI.s2)
                    Text("\(section.text.count) chars").font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(CT.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ScrollView {
                    Text(section.text.isEmpty ? "(empty)" : section.text)
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(CT.fg.opacity(0.92))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(EnfUI.s3)
                }
                .frame(maxHeight: 420)
                .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.black.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
                if !section.source.isEmpty {
                    Text(section.source).font(.caption2.monospaced()).foregroundStyle(CT.dim).textSelection(.enabled).lineLimit(2)
                }
            }
        }
    }
}

/// REFLIB exceptions (D:\\gate_bench\\enforcer\\reflib_exceptions.json): one line each, tap to expand; Approve forever / Reject / Revoke.
struct ReflibExceptionsList: View {
    @ObservedObject var enf = Enforcer.shared
    @State private var openId: String?
    var body: some View {
        let list = enf.exceptions.sorted { (rank($0.status), $0.reflib) < (rank($1.status), $1.reflib) }
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            HStack(spacing: 6) {
                EnfUI.header("REFLIB exceptions", count: list.count)
                if enf.pendingExceptions > 0 { EnfUI.badge(enf.pendingExceptions, .orange) }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 0) {
                if !enf.exceptionsKnown {
                    Text("Loading from the PC…").font(.caption).foregroundStyle(CT.muted).padding(.vertical, 10)
                } else if list.isEmpty {
                    Text("No exceptions").font(.caption).foregroundStyle(CT.muted).padding(.vertical, 10)
                }
                ForEach(Array(list.enumerated()), id: \.element.id) { i, x in
                    if i > 0 { Divider().opacity(0.4) }
                    ReflibExceptionRow(x: x, open: Binding(get: { openId == x.id }, set: { openId = $0 ? x.id : nil }))
                }
            }
            .padding(.horizontal, EnfUI.s3)
            .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        }
    }
    private func rank(_ s: String) -> Int { s == "pending" ? 0 : s == "approved" ? 1 : 2 }
}

struct ReflibExceptionRow: View {
    let x: Enforcer.ReflibException
    @Binding var open: Bool
    @ObservedObject var enf = Enforcer.shared
    static func color(_ s: String) -> Color { s == "approved" ? .green : s == "pending" ? .orange : Color.secondary.opacity(0.6) }
    var body: some View {
        let busy = enf.exceptionBusy.contains(x.id)
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                HStack(spacing: EnfUI.s3) {
                    EnfUI.dot(Self.color(x.status))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(x.reflib).font(.subheadline.weight(.semibold).monospaced()).foregroundStyle(CT.fg).lineLimit(1)
                        Text([x.agent.isEmpty ? nil : x.agent.capitalized, x.module.isEmpty ? nil : x.module, x.date.isEmpty ? nil : x.date]
                                .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(CT.muted).lineLimit(1)
                    }
                    Spacer(minLength: EnfUI.s2)
                    Text(x.status.capitalized).font(.caption2.weight(.semibold)).foregroundStyle(Self.color(x.status))
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(CT.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: EnfUI.s2) {
                    field("Reason", x.reason)
                    if !x.evidence.isEmpty { field("Proof", x.evidence) }
                    if !x.aliases.isEmpty { field("Also matches", x.aliases.joined(separator: ", ")) }
                    if !x.approvedBy.isEmpty { field("Approved by", x.approvedBy + (x.approvedAt.isEmpty ? "" : " · " + x.approvedAt)) }
                    HStack(spacing: EnfUI.s2) {
                        Button { enf.exceptionAction(x, "approve") } label: { Label("Approve forever", systemImage: "checkmark.seal.fill") }
                            .buttonStyle(.borderedProminent).tint(.green).disabled(busy || x.status == "approved")
                        Button { enf.exceptionAction(x, "reject") } label: { Text("Reject") }
                            .buttonStyle(.bordered).disabled(busy || x.status == "rejected")
                        Button(role: .destructive) { enf.exceptionAction(x, "revoke") } label: { Text("Revoke") }
                            .buttonStyle(.bordered).disabled(busy || !(x.status == "approved" || x.status == "pending"))
                        if busy { ProgressView().controlSize(.small) }
                    }
                    .controlSize(.small)
                    if let e = enf.exceptionError[x.id] { Text(e).font(.caption).foregroundStyle(.red) }
                }
                .padding(.leading, 19)
            }
        }
        .padding(.vertical, 10)
    }
    private func field(_ l: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(l).font(.caption2).foregroundStyle(CT.dim)
            Text(v).font(.caption).foregroundStyle(CT.fg).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Full enforcement: rule, agent, project, suggestion, status, time. Opened from a card tap.
struct EnforcerDetailView: View {
    let s: EnforcerSuggestion
    @ObservedObject var enf = Enforcer.shared

    private var statusWord: String {
        let decision = enf.decisions[s.id], st = enf.status[s.id]
        if let o = enf.outcome(s.id) { return o }
        if decision == "accept" { return "Accepted" }
        if decision == "reject" { return "Rejected" }
        if st == "dismissed" { return "Dismissed" }
        if st == "accepted" { return "Accepted (auto-delivered)" }
        if st == "sent" { return "Sent" }
        if st == "failed" { return "Failed" }
        if decision == nil && st == nil { return "Pending" }
        return "Decided"
    }

    private var timeText: String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: s.time)
    }

    private var ruleLineText: String {
        if s.ruleLine.isEmpty { return s.rule.isEmpty ? "—" : "AGENTS.md" }
        return "AGENTS.md line \(s.ruleLine)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CT.blockGap + 6) {
                field("Status", statusWord)
                field("Time", timeText)
                field("Agent", s.agent.name)
                if !s.project.isEmpty { field("Project", s.project) }
                field("Enforcer", s.sourceLabel)
                field("Rule", ruleLineText)
                if !s.rule.isEmpty { field("Rule text", s.rule) }
                if !s.issue.isEmpty { field("Issue", s.issue) }
                if !s.suggestion.isEmpty { field("Suggestion", s.suggestion) }
                if !s.evidence.isEmpty { field("Evidence", s.evidence) }
                if !s.flaggedText.isEmpty { field("Flagged message", s.flaggedText) }
                if !s.modelRationale.isEmpty {
                    field("Checker reasoning" + (s.confidence.isEmpty ? "" : " · \(s.confidence)"), s.modelRationale)
                }
            }
            .frame(maxWidth: CT.maxWidth, alignment: .leading)
            .padding(CT.pagePadding)
        }
        .background(CT.bg.ignoresSafeArea())
        .navigationTitle("Enforcement")
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(CT.meta).foregroundStyle(CT.muted)
            Text(value).font(CT.body).foregroundStyle(CT.fg)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One entry in the Pending inbox: an enforcer card (AGENTS.md, Time Waste, …) or a review-queue item (Auto-answer / Time Waste).
enum InboxEntry: Identifiable {
    case card(EnforcerSuggestion), review(Enforcer.ReviewItem)
    var id: String { switch self { case .card(let s): return "c-" + s.id; case .review(let r): return "r-" + r.id } }
    var time: Date { switch self { case .card(let s): return s.time; case .review(let r): return r.time } }
}

struct EnforcerListView: View {
    @ObservedObject var enf = Enforcer.shared
    @State private var showAllPending = false
    @State private var showDecided = false
    @State private var showExceptions = false
    @State private var openExc: String?
    @State private var openExceptions = false
    @State private var draft: Enforcer.ExceptionDraft?
    @State private var detail: EnforcerSuggestion?
    var body: some View {
        let cards = enf.sorted.filter { enf.isPending($0.id) && !enf.coveredByReview($0) }
        let decided = enf.sorted.filter { !enf.isPending($0.id) }
        let inbox = (cards.map(InboxEntry.card) + enf.pendingReviews.map(InboxEntry.review)).sorted { $0.time > $1.time }
        let approved = enf.exceptions.filter { $0.status == "approved" }
        let fixtureShot = CommandLine.arguments.contains("--qa-enfpage-fixture")
        let shown = showAllPending ? inbox : Array(inbox.prefix(8))
        let waiting = inbox.count + enf.pendingExceptions
        ScrollViewReader { proxy in
        List {
            // 1. Pending first: everything waiting on him, newest first; swipe or expand for actions.
            Section {
                if enf.pendingExceptions > 0 {
                    Button { openExceptions = true } label: {
                        HStack(spacing: 10) {
                            EnfUI.dot(.orange, 6)
                            Text("REFLIB exceptions waiting for your OK").font(.footnote).foregroundStyle(CT.fg)
                            Spacer(minLength: 6)
                            EnfUI.badge(enf.pendingExceptions, .orange)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(CT.dim)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if waiting == 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle").font(.footnote).foregroundStyle(.green.opacity(0.8))
                        Text("Nothing waiting on you").font(.footnote).foregroundStyle(CT.muted)
                    }
                }
                ForEach(shown) { e in
                    InboxRow(entry: e, onException: { draft = $0 }, onDetail: { detail = $0 })
                        .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 12))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button { agree(e) } label: { Label("Agree", systemImage: "checkmark") }.tint(.green)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button { dismiss(e) } label: { Label("Dismiss", systemImage: "xmark") }.tint(.gray)
                            Button { draft = exceptionDraft(e) } label: { Label("Exception", systemImage: "checkmark.shield") }.tint(.orange)
                        }
                }
                if inbox.count > 8 {
                    Button { withAnimation(.snappy) { showAllPending.toggle() } } label: {
                        Label(showAllPending ? "Show fewer" : "Show all \(inbox.count)", systemImage: showAllPending ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold)).foregroundStyle(CT.accent)
                    }.buttonStyle(.plain)
                }
            } header: {
                HStack {
                    EnfUI.header("Pending", count: waiting)
                    Spacer()
                    if inbox.count > 1 {
                        Menu {
                            Button { inbox.forEach(agree) } label: { Label("Agree to all \(inbox.count)", systemImage: "checkmark") }
                            Button(role: .destructive) { inbox.forEach(dismiss) } label: { Label("Dismiss all \(inbox.count)", systemImage: "xmark") }
                        } label: {
                            Image(systemName: "ellipsis.circle").font(.footnote).foregroundStyle(CT.muted)
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("Pending actions")
                    }
                }
            }
            Section {
                IdleLivePanel()
                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
            } header: { EnfUI.header("Live status") }
            Section {
                EnforcerRosterHeader()
                    .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 10))
            } header: { EnfUI.header("Enforcers") }
            if !approved.isEmpty {
                Section {
                    disclosure(showExceptions ? "Hide exceptions" : "Show \(approved.count) approved", open: $showExceptions)
                    if showExceptions {
                        ForEach(approved) { x in
                            ReflibExceptionRow(x: x, open: Binding(get: { openExc == x.id }, set: { openExc = $0 ? x.id : nil })).listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 2, trailing: 12))
                        }
                    }
                } header: { EnfUI.header("Exceptions", count: approved.count) }
            }
            if !decided.isEmpty {
                Section {
                    disclosure(showDecided ? "Hide decided" : "Show \(decided.count) decided", open: $showDecided)
                    if showDecided || fixtureShot {
                        ForEach(decided) { EnforcerCard(s: $0).id($0.id).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12)) }
                    }
                } header: { EnfUI.header("Decided", count: decided.count) }
            }
        }
        #if os(iOS)
        .contentMargins(.bottom, 32, for: .scrollContent)      // never under the floating tab bar
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle("Enforcers")
        .sheet(isPresented: $openExceptions) {
            NavigationStack {
                EnforcerInfoView(id: "agents-md-enforcer", startTab: .setup)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { openExceptions = false } } }
            }
            #if os(macOS)
            .frame(minWidth: 620, minHeight: 640)
            #endif
        }
        .sheet(item: $draft) { d in ExceptionSheet(draft: d) }
        .sheet(item: $detail) { s in
            NavigationStack {
                EnforcerDetailView(s: s)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { detail = nil } } }
            }
        }
        .task {
            if enf.infos.isEmpty || !enf.exceptionsKnown || !enf.reviewsKnown { enf.requestDetails() }
            let a = CommandLine.arguments
            if let i = a.firstIndex(of: "--open-enforcer"), a.indices.contains(i + 1) {
                try? await Task.sleep(for: .milliseconds(800)); openShot = a[i + 1]
            }
            if a.contains("--qa-exception-sheet") {      // QA: the Add exception sheet for the newest pending entry
                try? await Task.sleep(for: .seconds(10))
                let e = (enf.sorted.filter { enf.isPending($0.id) && !enf.coveredByReview($0) }.map(InboxEntry.card) + enf.pendingReviews.map(InboxEntry.review)).sorted { $0.time > $1.time }.first
                if let e { draft = exceptionDraft(e) }
            }
            guard fixtureShot, let id = decided.first?.id else { return }
            try? await Task.sleep(for: .milliseconds(400))
            proxy.scrollTo(id, anchor: .top)
        }
        .sheet(item: Binding(get: { openShot.map { EnforcerRosterHeader.Open(id: $0) } }, set: { openShot = $0?.id })) { o in
            NavigationStack {
                EnforcerInfoView(id: o.id)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { openShot = nil } } }
            }
            #if os(macOS)
            .frame(minWidth: 620, minHeight: 640)
            #endif
        }
        }
    }
    @State private var openShot: String?
    private func disclosure(_ title: String, open: Binding<Bool>) -> some View {
        Button { withAnimation(.snappy) { open.wrappedValue.toggle() } } label: {
            HStack {
                Text(title).font(.caption.weight(.medium)).foregroundStyle(CT.muted)
                Spacer()
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(CT.dim)
                    .rotationEffect(.degrees(open.wrappedValue ? 180 : 0))
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func agree(_ e: InboxEntry) {
        switch e { case .card(let s): enf.decide(s, accept: true); case .review(let r): enf.review(r, "approve") }
    }
    private func dismiss(_ e: InboxEntry) {
        switch e { case .card(let s): enf.decide(s, accept: false); case .review(let r): enf.review(r, "disapprove") }
    }
    private func exceptionDraft(_ e: InboxEntry) -> Enforcer.ExceptionDraft {
        switch e { case .card(let s): return enf.draft(for: s); case .review(let r): return enf.draft(for: r) }
    }
}

/// Compact inbox row: source · agent · time, one or two lines of text; tap to expand for the full text and quick actions.
struct InboxRow: View {
    let entry: InboxEntry
    var onException: (Enforcer.ExceptionDraft) -> Void
    var onDetail: (EnforcerSuggestion) -> Void
    @ObservedObject var enf = Enforcer.shared
    @State private var open = CommandLine.arguments.contains("--qa-open-inbox")
    @State private var correction = ""
    private static let tf: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f }()
    var body: some View {
        let (src, agent, color, head, body2, extra) = parts
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        EnfUI.dot(color, 6)
                        Text(src).font(.caption2.weight(.semibold)).foregroundStyle(color)
                        if !agent.isEmpty { Text("· " + agent).font(.caption2).foregroundStyle(CT.muted) }
                        Spacer(minLength: 4)
                        Text(Self.tf.string(from: entry.time)).font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                    }
                    Text(head).font(.footnote).foregroundStyle(CT.fg).lineLimit(open ? 8 : 2).multilineTextAlignment(.leading)
                        .padding(.leading, 12)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    if !body2.isEmpty { Text(body2).font(.caption).foregroundStyle(CT.muted).lineLimit(10) }
                    if !extra.isEmpty { Text(extra).font(.caption2).foregroundStyle(CT.dim).lineLimit(4) }
                    if case .review = entry {
                        TextField("Correction (optional): what you'd have said", text: $correction, axis: .vertical)
                            .font(.caption).lineLimit(1...4).textFieldStyle(.plain)
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                    }
                    HStack(spacing: 6) {
                        actions
                        Spacer(minLength: 0)
                        if case .card(let s) = entry {
                            Button("Details") { onDetail(s) }.font(.caption2).foregroundStyle(CT.accent).buttonStyle(.plain)
                        }
                    }
                    if let err = errorText { Text(err).font(.caption2).foregroundStyle(.red) }
                }
                .padding(.leading, 12)
                .transition(.opacity)
            }
        }
    }
    @ViewBuilder private var actions: some View {
        switch entry {
        case .card(let s):
            pill("Agree", "checkmark", .green) { enf.decide(s, accept: true) }
            pill("Exception", "checkmark.shield", .orange) { onException(enf.draft(for: s)) }
            pill("Dismiss", "xmark", .gray) { enf.decide(s, accept: false) }
        case .review(let r):
            pill("Approve", "checkmark", .green) { enf.review(r, "approve") }
            pill("Disapprove", "xmark", .red) { enf.review(r, "disapprove", correction: correction) }
            pill("Exception", "checkmark.shield", .orange) { onException(enf.draft(for: r)) }
        }
    }
    private func pill(_ t: String, _ icon: String, _ c: Color, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Label(t, systemImage: icon).labelStyle(.titleAndIcon).font(.caption2.weight(.semibold))
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Capsule().fill(c.opacity(0.16)))
                .overlay(Capsule().stroke(c.opacity(0.35), lineWidth: 0.5))
                .foregroundStyle(c == .gray ? CT.muted : c)
        }.buttonStyle(.plain)
    }
    private var errorText: String? {
        switch entry { case .card(let s): return enf.sendError[s.id]; case .review(let r): return enf.reviewError[r.id] }
    }
    private var parts: (String, String, Color, String, String, String) {
        switch entry {
        case .card(let s):
            let label = s.sourceLabel.replacingOccurrences(of: " enforcer", with: "")
            let sug = Enforcer.human(s.suggestion)
            return (label, s.agent.name, s.sevColor, s.issue.isEmpty ? sug : s.issue,
                    s.issue.isEmpty ? "" : sug, s.ruleLine.isEmpty ? "" : "AGENTS.md L\(s.ruleLine)")
        case .review(let r):
            let c: Color = r.kind == "time_waste" ? .pink : .teal
            let q = Enforcer.human(r.question).isEmpty ? r.title : r.question
            var b = r.answer.isEmpty ? "" : "Answer: " + r.answer
            if r.kind == "time_waste", let w = r.wastedS, w > 0 { b = (b.isEmpty ? "" : b + "\n") + "Wasted \(Int(w))s" }
            return (r.kindLabel, r.agent.capitalized, c, r.title.isEmpty ? q : r.title, r.title.isEmpty ? b : (q == r.title ? b : q + (b.isEmpty ? "" : "\n" + b)), r.reason)
        }
    }
}

/// "Add exception…": the card text, what it covers, and why we need it. Success only when the PC re-publishes the row.
struct ExceptionSheet: View {
    let draft: Enforcer.ExceptionDraft
    @ObservedObject var enf = Enforcer.shared
    @Environment(\.dismiss) private var dismiss
    @State private var reflib = ""
    @State private var reason = ""
    var body: some View {
        let state = enf.addState[Enforcer.draftKey(draft)]
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(draft.source)\(draft.agent.isEmpty ? "" : " · " + draft.agent.capitalized)").font(.caption2.weight(.semibold)).foregroundStyle(CT.muted)
                        Text(draft.text).font(.footnote).foregroundStyle(CT.fg).lineLimit(10).textSelection(.enabled)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
                    field("Covers", TextField("e.g. regression gate timing", text: $reflib))
                    field("Why we need it", TextField("e.g. the reference library has no long-running GPU jobs, so it needs no wall-time gate; we do.", text: $reason, axis: .vertical).lineLimit(3...8))
                    switch state {
                    case "sending"?: HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Sending to the PC…").font(.caption).foregroundStyle(CT.muted) }
                    case "added"?: Label("Added. The enforcers will skip this from now on.", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                    case "notadded"?: Label("Not saved: the PC didn't add it (its exception add path isn't live yet). Your text is kept here; try again later.", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    case "failed"?: Label("Couldn't reach the PC; try again.", systemImage: "wifi.exclamationmark").font(.caption).foregroundStyle(.red)
                    default: EmptyView()
                    }
                }
                .padding(16)
            }
            .background(CT.bg.ignoresSafeArea())
            .navigationTitle("Add exception")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(state == "added" ? "Done" : "Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { enf.addException(draft, reflib: reflib, reason: reason) }
                        .disabled(reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || state == "sending" || state == "added")
                }
            }
        }
        .onAppear { if reflib.isEmpty { reflib = draft.reflib } }
        .onChange(of: state) { if state == "added" { Task { try? await Task.sleep(for: .seconds(1.2)); dismiss() } } }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }
    private func field<V: View>(_ title: String, _ v: V) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(CT.muted)
            v.font(.footnote).textFieldStyle(.plain)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
        }
    }
}

/// Long-press items on any enforcer message in the chats: Add exception… / Agree / Reject card.
struct EnforcerMsgMenuItems: View {
    let text: String
    let agent: Agent?
    @ObservedObject var enf = Enforcer.shared
    var body: some View {
        if Enforcer.isEnforcerText(text) {
            Divider()
            Button { enf.exceptionDraft = enf.draft(forText: text, agent: agent) } label: { Label("Add exception…", systemImage: "checkmark.shield") }
            if let c = enf.matchCard(text: text, agent: agent), enf.isPending(c.id) {
                Button { enf.decide(c, accept: true) } label: { Label("Agree", systemImage: "checkmark") }
                Button(role: .destructive) { enf.decide(c, accept: false) } label: { Label("Reject card", systemImage: "xmark.circle") }
            }
        }
    }
}


// MARK: - Idle enforcer live panel
/// The PC idle-agents watcher publishes its per-tick verdict to example-idle-status (D:\\gate_bench\\dashboard\\idle_status.json).
/// This panel shows exactly what the watcher believes about each agent, so a wrong "working" is visible at once.
struct IdleAgentRow: Decodable, Identifiable {
    let agent: String; let state: String; let detail: String?
    let last_spoke_at: String?; let quiet_for_s: Int?; let excerpt: String?
    var id: String { agent }
}
struct IdleStatusMsg: Decodable {
    let type: String; let updated_epoch: Double; let updated_at: String?
    let decision: String?; let next: String?; let agents: [IdleAgentRow]
    let last_card_at: String?; let last_card_to: String?
}

@MainActor final class IdleStatusModel: ObservableObject {
    static let shared = IdleStatusModel()
    @Published var status: IdleStatusMsg?
    @Published var error: String?
    private var task: Task<Void, Never>?
    func start() {
        guard task == nil else { return }
        task = Task { @MainActor in
            while !Task.isCancelled {
                await fetch()
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }
    func stop() { task?.cancel(); task = nil }
    func fetch() async {
        guard let req = Store.shared.request("/example-idle-status/json?poll=1&since=latest") else { return }
        do {
            let (d, _) = try await URLSession.shared.data(for: req)
            let lines = String(decoding: d, as: UTF8.self).split(separator: "\n")
            for l in lines.reversed() {
                struct Env: Decodable { let event: String?; let message: String? }
                if let e = try? JSONDecoder().decode(Env.self, from: Data(l.utf8)), e.event == "message", let m = e.message,
                   let st = try? JSONDecoder().decode(IdleStatusMsg.self, from: Data(m.utf8)) {
                    status = st; error = nil; return
                }
            }
            error = "no status yet"
        } catch { self.error = error.localizedDescription }
    }
}

struct IdleLivePanel: View {
    @ObservedObject var m = IdleStatusModel.shared
    static func color(_ s: String) -> Color {
        switch s {
        case "working": return .green
        case "active_job": return .teal
        case "waiting_on_user": return .orange
        case "idle": return .red
        default: return .gray
        }
    }
    static func label(_ s: String) -> String {
        switch s { case "working": return "Working"; case "active_job": return "Busy"; case "waiting_on_user": return "Needs you"
        case "idle": return "Idle"; case "fired": return "Fired"; default: return s }
    }
    /// Watcher detail without internal keys ("turn_open: transcript write 6s ago" -> "Transcript write 6s ago").
    static func human(_ d: String?) -> String {
        guard var t = d, !t.isEmpty else { return "" }
        for k in ["turn_open: ", "active_job: ", "asked you: "] where t.hasPrefix(k) { t = String(t.dropFirst(k.count)) }
        return t.prefix(1).uppercased() + t.dropFirst()
    }
    static func dur(_ s: Int) -> String { s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m \(s % 60)s" : "\(s / 3600)h \((s % 3600) / 60)m" }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            VStack(alignment: .leading, spacing: 5) {
                if let st = m.status {
                    let age = max(0, Int(ctx.date.timeIntervalSince1970 - st.updated_epoch))
                    ForEach(st.agents) { r in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Circle().fill(Self.color(r.state)).frame(width: 8, height: 8)
                            Text(r.agent.capitalized).font(.caption.weight(.semibold)).frame(width: 44, alignment: .leading)
                            Text(Self.label(r.state)).font(.caption.weight(.medium)).foregroundStyle(Self.color(r.state)).frame(width: 84, alignment: .leading)
                            Text(Self.human(r.detail)).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 2)
                            if let q = r.quiet_for_s, r.state != "fired" {
                                Text(Self.dur(q + age)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 4) {
                        Spacer(minLength: 2)
                        Text("Updated \(Self.dur(age)) ago").font(.caption2.monospacedDigit()).foregroundStyle(age > 90 ? .orange : CT.dim)
                    }.padding(.top, 2)
                } else {
                    Text(m.error.map { $0 == "no status yet" ? "Waiting for the first status from the PC…" : "PC unreachable: \($0)" } ?? "Connecting to the PC…")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { m.start() }
    }
}


struct IdleNudgeSettingsView: View {
    @ObservedObject var enf = Enforcer.shared

    var body: some View {
        let agents = Agent.allCases.sorted { $0.name < $1.name }
        let masterOn = enf.powerOn(Enforcer.idleWatcherID) == true
        let known = agents.filter { enf.idleNudgesEnabled(for: $0) != nil }
        if known.isEmpty {
            Text("Waiting for the PC to report per-agent nudge settings…")
                .font(.caption).foregroundStyle(CT.muted).padding(.vertical, 8)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(known) { agent in
                    HStack {
                        Text(agent.name).font(.subheadline).foregroundStyle(CT.fg)
                        Spacer()
                        EnfSwitch(
                            isOn: enf.idleNudgesEnabled(for: agent) == true,
                            disabled: enf.idleNudgePending != nil && enf.idleNudgePending != agent,
                            busy: enf.idleNudgePending == agent,
                            label: "\(agent.name) idle nudges"
                        ) { enf.setIdleNudges(for: agent, enabled: $0) }
                    }
                    .frame(minHeight: 44)
                }
                if !masterOn {
                    Text("Choices apply when the idle watcher is on.")
                        .font(.caption).foregroundStyle(CT.muted).padding(.bottom, 8)
                }
                if let error = enf.idleNudgeError {
                    Text(error)
                        .font(.caption).foregroundStyle(.orange).padding(.bottom, 8)
                }
            }
        }
    }
}

/// 2026-11-30: idle-agents numbers as compact dropdowns (no steppers). Values come from the PC's
/// enforcer_power snapshot; a pick sends enforcer_setting. No hourly cap (removed at the owner's request).
struct IdleAgentsSettingsView: View {
    struct Spec { let key: String; let label: String; let lo: Double; let hi: Double; let options: [Double]; let unit: String }
    static let specs = [
        Spec(key: "nudge_min_gap_min", label: "Gap between nudges", lo: 1, hi: 120, options: [1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120], unit: "min"),
        Spec(key: "quiet_min", label: "Idle before nudge", lo: 1, hi: 60, options: [1, 2, 3, 5, 10, 15, 20, 30, 45, 60], unit: "min"),
        Spec(key: "promise_idle_sec", label: "Nudge after a promise", lo: 10, hi: 600, options: [10, 15, 20, 30, 45, 60, 90, 120, 180, 300, 600], unit: "s"),
    ]
    static func fmt(_ v: Double, _ unit: String) -> String {
        let n = Int(v.rounded())
        if unit == "s" { return n >= 60 && n % 60 == 0 ? "\(n / 60)m" : "\(n)s" }
        return n >= 60 && n % 60 == 0 ? "\(n / 60)h" : "\(n)m"
    }
    @ObservedObject var enf = Enforcer.shared
    var body: some View {
        if let row = enf.power.first(where: { $0.id == "idle-agents" }), !row.settings.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Self.specs.filter { row.settings[$0.key] != nil }, id: \.key) { s in
                    let v = (row.settings[s.key] ?? s.lo).rounded()
                    let opts = Array(Set(s.options + [v])).sorted()
                    HStack(spacing: EnfUI.s3) {
                        Text(s.label).font(.caption).foregroundStyle(CT.muted).lineLimit(1)
                        Spacer(minLength: EnfUI.s2)
                        Menu {
                            Picker(s.label, selection: Binding(get: { v }, set: { enf.setSetting("idle-agents", s.key, $0) })) {
                                ForEach(opts, id: \.self) { o in Text(Self.fmt(o, s.unit)).tag(o) }
                            }
                            .pickerStyle(.inline)
                        } label: {
                            HStack(spacing: 3) {
                                Text(Self.fmt(v, s.unit)).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(CT.fg)
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(CT.dim)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.07)))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                    .frame(minHeight: 28)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(s.label) \(Self.fmt(v, s.unit))")
                }
            }
        }
    }
}

// MARK: - 2026-12-06 Enforcers page v2: what each enforcer does and has learned, with activity, lessons and training data.
// Data: enforcer_page.py on the PC.

private func enfS(_ v: Any?) -> String { if let s = v as? String { return s }; if let n = v as? NSNumber { return n.stringValue }; return "" }
private func enfD(_ v: Any?) -> Date? { guard let n = (v as? NSNumber)?.doubleValue, n > 0 else { return nil }; return Date(timeIntervalSince1970: n) }

struct EnfAction: Identifiable, Hashable {
    let id: Int; let time: Date?; let kind: String; let to: String; let text: String; let why: String; let outcome: String; let tone: String
}
struct EnfLesson: Identifiable, Hashable {
    let id: String; let time: Date?; let kind: String; let text: String; let when: String; let about: String; let source: String
    let fromYou: Bool; let who: String; let used: Int; let store: String; let status: String; let statusWhy: String
    var active: Bool { status.isEmpty || status == "active" }
}
struct EnfDataItem: Identifiable, Hashable { let id: Int; let time: Date?; let label: String; let who: String; let text: String; let note: String }
struct EnfDataSet: Identifiable, Hashable {
    var id: String { title }
    let title: String; let about: String; let file: String; let count: Int; let items: [EnfDataItem]
    init(_ o: [String: Any]) {
        title = enfS(o["title"]); about = enfS(o["about"]); file = enfS(o["file"]); count = (o["count"] as? NSNumber)?.intValue ?? 0
        items = ((o["items"] as? [[String: Any]]) ?? []).enumerated().map { i, r in
            EnfDataItem(id: i, time: enfD(r["time"]), label: enfS(r["label"]), who: enfS(r["who"]), text: enfS(r["text"]), note: enfS(r["note"]))
        }
    }
}
struct EnfPage: Hashable {
    let blurb: String; let stats: String; let recent: [EnfAction]; let lessons: [EnfLesson]
    init(_ o: [String: Any]) {
        blurb = enfS(o["blurb"]); stats = enfS(o["stats"])
        recent = ((o["recent"] as? [[String: Any]]) ?? []).enumerated().map { i, r in
            EnfAction(id: i, time: enfD(r["time"]), kind: enfS(r["kind"]), to: enfS(r["to"]), text: enfS(r["text"]), why: enfS(r["why"]),
                      outcome: enfS(r["outcome"]), tone: enfS(r["tone"]))
        }
        lessons = ((o["lessons"] as? [[String: Any]]) ?? []).enumerated().map { i, r in
            EnfLesson(id: enfS(r["id"]).isEmpty ? "l\(i)" : enfS(r["id"]) + "-\(i)", time: enfD(r["time"]), kind: enfS(r["kind"]), text: enfS(r["text"]),
                      when: enfS(r["when"]), about: enfS(r["about"]), source: enfS(r["source"]), fromYou: (r["from_you"] as? Bool) ?? false,
                      who: enfS(r["who"]), used: (r["used"] as? NSNumber)?.intValue ?? 0, store: enfS(r["store"]),
                      status: enfS(r["status"]), statusWhy: enfS(r["status_why"]))
        }
    }
}
struct EnfMemory: Hashable {
    struct Fact: Identifiable, Hashable { let id: Int; let time: Date?; let until: Date?; let text: String }
    let reachable: Bool; let episodes: Int; let lastFed: Date?; let factCount: Int; let supersededCount: Int; let note: String; let blurb: String
    let superseded: [Fact]; let facts: [Fact]
    // 2026-12-06: live status (feeder running, waiting to be read, enforcer reads in the last 24 h)
    let feeding: Bool; let pending: Int; let reads24h: Int; let factsUsed24h: Int; let lastUsed: Date?
    init(_ o: [String: Any]) {
        feeding = (o["feeding"] as? Bool) ?? false; pending = (o["pending"] as? NSNumber)?.intValue ?? 0
        reads24h = (o["reads_24h"] as? NSNumber)?.intValue ?? 0; factsUsed24h = (o["facts_used_24h"] as? NSNumber)?.intValue ?? 0
        lastUsed = enfD(o["last_used"])
        reachable = (o["reachable"] as? Bool) ?? false; episodes = (o["episodes"] as? NSNumber)?.intValue ?? 0; lastFed = enfD(o["last_fed"])
        factCount = (o["fact_count"] as? NSNumber)?.intValue ?? 0; supersededCount = (o["superseded_count"] as? NSNumber)?.intValue ?? 0
        note = enfS(o["note"]); blurb = enfS(o["blurb"])
        func facts(_ k: String) -> [Fact] {
            ((o[k] as? [[String: Any]]) ?? []).enumerated().map { i, r in Fact(id: i, time: enfD(r["time"]), until: enfD(r["until"]), text: enfS(r["text"])) }
        }
        superseded = facts("superseded"); self.facts = facts("facts")
    }
}

enum EnfFmt {
    static func when(_ d: Date?) -> String {
        guard let d else { return "" }
        let f = DateFormatter()
        if Calendar.current.isDateInToday(d) { f.dateFormat = "'Today' HH:mm" }
        else if Calendar.current.isDateInYesterday(d) { f.dateFormat = "'Yesterday' HH:mm" }
        else { f.dateFormat = "MMM d, HH:mm" }
        return f.string(from: d)
    }
    static func tone(_ t: String) -> Color {
        switch t { case "good": return .green; case "bad": return .red; case "waiting": return .orange; default: return Color.secondary }
    }
    static func chip(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2.weight(.semibold)).foregroundStyle(c)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(c.opacity(0.14)))
            .lineLimit(1)
    }
    static func matches(_ q: String, _ fields: String...) -> Bool {
        let q = q.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return true }
        return fields.contains { $0.lowercased().contains(q) }
    }
}

/// Collapsed "System health" row under the enforcers: plumbing and memory engines, with status dots.
struct SystemHealthDisclosure: View {
    @ObservedObject var enf = Enforcer.shared
    @State private var open = CommandLine.arguments.contains("--qa-open-system")
    let onOpen: (String) -> Void
    var body: some View {
        let rows = enf.systemRows
        let up = rows.filter(\.enabled).count
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 10) {
                    EnfUI.dot(up == rows.count ? .green : .orange, 6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("System health").font(.subheadline.weight(.medium)).foregroundStyle(CT.fg)
                        Text("\(up) of \(rows.count) running · mail plumbing, learning loop, model, memory").font(.caption2).foregroundStyle(CT.muted).lineLimit(1)
                    }
                    Spacer(minLength: EnfUI.s2)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(CT.dim)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .padding(.vertical, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(rows) { r in
                    HStack(spacing: 10) {
                        Button { onOpen(r.id) } label: {
                            HStack(spacing: 10) {
                                EnfUI.dot(r.enabled ? .green : Color.secondary.opacity(0.6), 5)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(r.name).font(.footnote.weight(.medium)).foregroundStyle(CT.fg)
                                    if !r.blurb.isEmpty { Text(r.blurb).font(.caption2).foregroundStyle(CT.muted).lineLimit(2) }
                                }
                                Spacer(minLength: 6)
                                Text(r.detail).font(.caption2).foregroundStyle(CT.dim).lineLimit(1)
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(CT.dim)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if !r.statusOnly {
                            EnfSwitch(isOn: r.enabled, busy: enf.toggling.contains(r.id), label: r.name) { enf.setEnabled(r.id, $0) }
                        }
                    }
                    .padding(.leading, 16).padding(.vertical, 5)
                }
            }
        }
    }
}

/// Tap an enforcer: what it did (with outcome), what it learned (with source and date), the data it is built and tested on, and its setup.
struct EnforcerInfoView: View {
    let id: String
    var startTab: Tab = .activity
    var startStore: String = ""
    enum Tab: String, CaseIterable, Identifiable { case activity = "Activity", lessons = "Lessons", data = "Data", setup = "Setup"; var id: String { rawValue } }
    @ObservedObject var enf = Enforcer.shared
    @State private var tab: Tab = .activity
    @State private var query = ""
    @State private var lessonFilter = "All"
    @State private var openRow: String?
    @State private var showAll = Set<String>()
    @State private var waited = false
    @State private var started = false

    var body: some View {
        if id == "memory" { MemoryInfoView() }
        else if id == "mem0-lessons" { EnforcerInfoView(id: "agents-md-enforcer", startTab: .lessons, startStore: "Mem0") }
        else { main }
    }

    private var main: some View {
        let row = enf.power.first(where: { $0.id == id })
        let page = enf.pages[id]
        return ScrollView {
            VStack(alignment: .leading, spacing: EnfUI.s4) {
                header(row, page)
                Picker("", selection: $tab) { ForEach(Tab.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden()
                if tab != .setup { search }
                switch tab {
                case .activity: activity(page)
                case .lessons: lessons(page)
                case .data: data
                case .setup: setup
                }
            }
            .frame(maxWidth: CT.maxWidth, alignment: .leading)
            .padding(CT.pagePadding)
        }
        .background(CT.bg.ignoresSafeArea())
        .navigationTitle(row?.name ?? enf.infos[id]?.name ?? "Enforcer")
        .task {
            if !started {
                started = true; tab = startTab
                if !startStore.isEmpty { lessonFilter = startStore }
                let a = CommandLine.arguments
                if let i = a.firstIndex(of: "--qa-enf-tab"), a.indices.contains(i + 1), let t = Tab(rawValue: a[i + 1]) { tab = t }
            }
            if enf.pages[id] == nil || enf.dataSets[id] == nil { enf.requestDetails() }
            try? await Task.sleep(for: .seconds(12)); waited = true
        }
    }

    @ViewBuilder private func header(_ row: Enforcer.EnforcerPower?, _ page: EnfPage?) -> some View {
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            HStack(spacing: EnfUI.s2) {
                EnfUI.dot(row?.enabled == true ? .green : Color.secondary.opacity(0.6), 8)
                Text(row?.enabled == true ? "On" : (row == nil ? "Unknown" : "Off")).font(.caption.weight(.semibold)).foregroundStyle(CT.muted)
                Spacer()
                if let row, !row.statusOnly {
                    EnfSwitch(isOn: row.enabled, busy: enf.toggling.contains(id), label: row.name) { enf.setEnabled(id, $0) }
                }
            }
            let blurb = page?.blurb.isEmpty == false ? page!.blurb : (row?.blurb ?? "")
            if !blurb.isEmpty { Text(blurb).font(.callout).foregroundStyle(CT.fg).fixedSize(horizontal: false, vertical: true) }
            if let s = page?.stats, !s.isEmpty { Text(s).font(.caption.monospacedDigit()).foregroundStyle(CT.muted) }
        }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(CT.dim)
            TextField("Search", text: $query).textFieldStyle(.plain).font(.callout)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(CT.dim) }.buttonStyle(.plain) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.06)))
    }

    private func loading(_ what: String) -> some View {
        HStack(spacing: EnfUI.s2) {
            if !waited { ProgressView().controlSize(.small) }
            Text(waited ? "The PC hasn't sent \(what) yet." : "Loading from the PC…").font(.callout).foregroundStyle(CT.muted)
        }
    }

    private func empty(_ t: String) -> some View { Text(t).font(.callout).foregroundStyle(CT.muted).padding(.vertical, 6) }

    private func box<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { c() }
            .padding(.horizontal, EnfUI.s3)
            .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
    }

    private func more(_ key: String, _ total: Int, _ shown: Int) -> some View {
        Group {
            if total > shown || showAll.contains(key) {
                Button { withAnimation(.snappy) { if showAll.contains(key) { showAll.remove(key) } else { showAll.insert(key) } } } label: {
                    Text(showAll.contains(key) ? "Show fewer" : "Show all \(total)").font(.caption.weight(.semibold)).foregroundStyle(CT.accent)
                }.buttonStyle(.plain).padding(.vertical, 8)
            }
        }
    }

    // Activity: every recent action with its outcome.
    @ViewBuilder private func activity(_ page: EnfPage?) -> some View {
        if let page {
            let list = page.recent.filter { EnfFmt.matches(query, $0.text, $0.why, $0.outcome, $0.to, $0.kind) }
            let shown = showAll.contains("act") ? list : Array(list.prefix(12))
            if list.isEmpty { empty(query.isEmpty ? "No actions in the last 7 days." : "Nothing matches.") }
            else {
                box {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { i, a in
                        if i > 0 { Divider().opacity(0.4) }
                        let key = "a\(a.id)"; let isOpen = openRow == key
                        Button { withAnimation(.snappy(duration: 0.2)) { openRow = isOpen ? nil : key } } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text([a.kind, a.to.isEmpty ? nil : "to \(a.to)"].compactMap { $0 }.joined(separator: " ")).font(.caption.weight(.semibold)).foregroundStyle(CT.fg)
                                    Text(EnfFmt.when(a.time)).font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                                    Spacer(minLength: 6)
                                    EnfFmt.chip(a.outcome, EnfFmt.tone(a.tone))
                                }
                                Text(a.text).font(.footnote).foregroundStyle(CT.fg.opacity(0.92)).lineLimit(isOpen ? nil : 3)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                if isOpen, !a.why.isEmpty {
                                    Text("Why: " + a.why).font(.caption).foregroundStyle(CT.muted).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    more("act", list.count, shown.count)
                }
            }
        } else { loading("this enforcer's activity") }
    }

    // Lessons: everything it learned, where from, when, and the ones that were dropped and why.
    @ViewBuilder private func lessons(_ page: EnfPage?) -> some View {
        if let page {
            let stores = Array(Set(page.lessons.map(\.store).filter { !$0.isEmpty })).sorted()
            let filters = ["All", "From you"] + (stores.count > 1 ? stores : []) + (page.lessons.contains { !$0.active } ? ["Dropped"] : [])
            let list = page.lessons.filter { l in
                let f: Bool
                switch lessonFilter {
                case "All": f = l.active
                case "From you": f = l.active && l.fromYou
                case "Dropped": f = !l.active
                default: f = l.active && l.store == lessonFilter
                }
                return f && EnfFmt.matches(query, l.text, l.when, l.about, l.source, l.who, l.statusWhy)
            }
            let shown = showAll.contains("les") ? list : Array(list.prefix(15))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(filters, id: \.self) { f in
                        let n = page.lessons.filter { l in
                            switch f { case "All": return l.active; case "From you": return l.active && l.fromYou; case "Dropped": return !l.active; default: return l.active && l.store == f }
                        }.count
                        Button { lessonFilter = f } label: {
                            Text("\(f) \(n)").font(.caption.weight(.medium))
                                .foregroundStyle(lessonFilter == f ? Color.black : CT.fg)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Capsule().fill(lessonFilter == f ? CT.fg : Color.white.opacity(0.07)))
                        }.buttonStyle(.plain)
                    }
                }
            }
            if list.isEmpty { empty(query.isEmpty ? "No lessons here." : "Nothing matches.") }
            else {
                box {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { i, l in
                        if i > 0 { Divider().opacity(0.4) }
                        let isOpen = openRow == l.id
                        Button { withAnimation(.snappy(duration: 0.2)) { openRow = isOpen ? nil : l.id } } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    EnfFmt.chip(l.kind, l.kind == "Do this" ? .green : l.kind == "Fact" ? .blue : .red)
                                    if !l.active { EnfFmt.chip(l.status.capitalized, .orange) }
                                    Spacer(minLength: 6)
                                    Text(EnfFmt.when(l.time)).font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                                }
                                Text(l.text).font(.footnote).foregroundStyle(CT.fg.opacity(0.94)).lineLimit(isOpen ? nil : 4)
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                if isOpen {
                                    if !l.when.isEmpty { Text("Applies when: " + l.when).font(.caption).foregroundStyle(CT.muted).fixedSize(horizontal: false, vertical: true) }
                                    if !l.about.isEmpty { Text("Learned from: " + l.about).font(.caption).foregroundStyle(CT.muted).fixedSize(horizontal: false, vertical: true) }
                                    if !l.statusWhy.isEmpty { Text("Dropped because: " + l.statusWhy).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                                    Text("ID " + l.id.split(separator: "-").dropLast().joined(separator: "-")).font(.caption2.monospaced()).foregroundStyle(CT.dim).textSelection(.enabled)
                                }
                                HStack(spacing: 4) {
                                    Image(systemName: l.fromYou ? "person.fill" : "cpu").font(.system(size: 9))
                                    Text([l.source, l.who.isEmpty ? nil : l.who, l.store, l.used > 0 ? "used \(l.used)×" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption2).lineLimit(1)
                                }.foregroundStyle(l.fromYou ? CT.accent : CT.dim)
                            }
                            .padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    more("les", list.count, shown.count)
                }
            }
        } else { loading("this enforcer's lessons") }
    }

    // Data: the examples its judgments are built from or re-tested on.
    @ViewBuilder private var data: some View {
        if let sets = enf.dataSets[id] {
            if sets.isEmpty { empty("This one has no training or test data. It runs fixed checks.") }
            ForEach(sets) { set in
                let list = set.items.filter { EnfFmt.matches(query, $0.text, $0.note, $0.label, $0.who) }
                let shown = showAll.contains(set.title) ? list : Array(list.prefix(10))
                VStack(alignment: .leading, spacing: EnfUI.s2) {
                    EnfUI.header(set.title, count: set.count)
                    if !set.about.isEmpty { Text(set.about).font(.caption).foregroundStyle(CT.muted).fixedSize(horizontal: false, vertical: true) }
                    if list.isEmpty { empty(query.isEmpty ? "Empty." : "Nothing matches.") }
                    else {
                        box {
                            ForEach(Array(shown.enumerated()), id: \.element.id) { i, d in
                                if i > 0 { Divider().opacity(0.4) }
                                let key = set.title + "\(d.id)"; let isOpen = openRow == key
                                Button { withAnimation(.snappy(duration: 0.2)) { openRow = isOpen ? nil : key } } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            if !d.label.isEmpty { EnfFmt.chip(d.label, d.label == "Right" || d.label == "Must fire" ? .green : d.label == "Wrong" ? .red : CT.accent) }
                                            if !d.who.isEmpty { Text(d.who).font(.caption2.weight(.medium)).foregroundStyle(CT.muted) }
                                            Spacer(minLength: 6)
                                            Text(EnfFmt.when(d.time)).font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                                        }
                                        Text(d.text).font(.footnote).foregroundStyle(CT.fg.opacity(0.92)).lineLimit(isOpen ? nil : 3)
                                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                        if !d.note.isEmpty {
                                            Text(d.note).font(.caption).foregroundStyle(CT.muted).lineLimit(isOpen ? nil : 2)
                                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                            more(set.title, list.count, shown.count)
                        }
                    }
                    if !set.file.isEmpty { Text(set.file).font(.caption2.monospaced()).foregroundStyle(CT.dim).textSelection(.enabled).lineLimit(1) }
                }
            }
        } else { loading("this enforcer's data") }
    }

    // Setup: settings, the exact prompts, and (Rulebook check) the REFLIB exceptions.
    @ViewBuilder private var setup: some View {
        if id == Enforcer.idleWatcherID {
            setupCard("Nudges by agent") { IdleNudgeSettingsView() }
            setupCard("Timing") { IdleAgentsSettingsView() }
        }
        if let info = enf.infos[id] {
            if !info.settings.isEmpty {
                setupCard("Settings") {
                    ForEach(Array(info.settings.enumerated()), id: \.offset) { i, kv in
                        if i > 0 { Divider().opacity(0.4) }
                        HStack(alignment: .firstTextBaseline, spacing: EnfUI.s3) {
                            Text(kv.label).font(.caption).foregroundStyle(CT.muted)
                            Spacer(minLength: EnfUI.s2)
                            Text(kv.value).font(.caption.monospacedDigit()).foregroundStyle(CT.fg).multilineTextAlignment(.trailing).lineLimit(2)
                        }.padding(.vertical, 6)
                    }
                }
            }
            if id == "agents-md-enforcer" { ReflibExceptionsList() }
            if !info.summary.isEmpty {
                VStack(alignment: .leading, spacing: EnfUI.s2) {
                    EnfUI.header("How it works")
                    Text(info.summary).font(.footnote).foregroundStyle(CT.fg.opacity(0.9)).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(Array(info.sections.enumerated()), id: \.offset) { _, sec in PromptBlock(section: sec, startOpen: false) }
        } else {
            loading("this enforcer's setup")
            if id == "agents-md-enforcer" { ReflibExceptionsList() }
        }
    }

    private func setupCard<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            EnfUI.header(title)
            VStack(alignment: .leading, spacing: 0) { c() }
                .padding(.horizontal, EnfUI.s3).padding(.vertical, EnfUI.s1)
                .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: EnfUI.radius).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        }
    }
}

/// Graphiti conversation memory: its facts, and the ones a newer fact contradicted.
struct MemoryInfoView: View {
    @ObservedObject var enf = Enforcer.shared
    @State private var query = ""
    @State private var showAll = false
    private func memStat(_ v: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(v).font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(CT.fg)
            Text(label).font(.caption2).foregroundStyle(CT.dim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.05)))
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: EnfUI.s4) {
                if let m = enf.memory {
                    HStack(spacing: EnfUI.s2) {
                        EnfUI.dot(!m.reachable ? .red : (m.feeding ? .green : .orange), 8)
                        Text(!m.reachable ? "Not reachable" : (m.feeding ? "Live · fed \(EnfFmt.when(m.lastFed))" : "Not being fed"))
                            .font(.caption.weight(.semibold)).foregroundStyle(CT.muted)
                    }
                    Text(m.blurb).font(.callout).foregroundStyle(CT.fg).fixedSize(horizontal: false, vertical: true)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: EnfUI.s2)], alignment: .leading, spacing: EnfUI.s2) {
                        memStat("\(max(0, m.factCount - m.supersededCount))", "current facts")
                        memStat("\(m.supersededCount)", "replaced")
                        memStat("\(m.episodes)", m.pending > 0 ? "read · \(m.pending) waiting" : "messages read")
                        memStat("\(m.factsUsed24h)", "facts used in 24 h")
                    }
                    Text("Enforcers searched it \(m.reads24h) times in 24 h · last used \(EnfFmt.when(m.lastUsed))")
                        .font(.caption.monospacedDigit()).foregroundStyle(CT.muted)
                    if !m.note.isEmpty {
                        Label(m.note, systemImage: m.feeding ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle").font(.caption)
                            .foregroundStyle(m.feeding ? CT.muted : .orange).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(CT.dim)
                        TextField("Search facts", text: $query).textFieldStyle(.plain).font(.callout)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.06)))
                    section("Contradictions: replaced facts", m.superseded.filter { EnfFmt.matches(query, $0.text) }, replaced: true)
                    let facts = m.facts.filter { EnfFmt.matches(query, $0.text) }
                    section("Current facts", showAll ? facts : Array(facts.prefix(20)), replaced: false)
                    if facts.count > 20 {
                        Button(showAll ? "Show fewer" : "Show all \(facts.count)") { showAll.toggle() }.font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(CT.accent)
                    }
                } else {
                    HStack(spacing: EnfUI.s2) { ProgressView().controlSize(.small); Text("Loading from the PC…").font(.callout).foregroundStyle(CT.muted) }
                }
            }
            .frame(maxWidth: CT.maxWidth, alignment: .leading)
            .padding(CT.pagePadding)
        }
        .background(CT.bg.ignoresSafeArea())
        .navigationTitle("Conversation memory")
        .task { if enf.memory == nil { enf.requestDetails() } }
    }
    @ViewBuilder private func section(_ title: String, _ list: [EnfMemory.Fact], replaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: EnfUI.s2) {
            EnfUI.header(title, count: list.count)
            VStack(alignment: .leading, spacing: 0) {
                if list.isEmpty { Text("None").font(.caption).foregroundStyle(CT.muted).padding(.vertical, 8) }
                ForEach(Array(list.enumerated()), id: \.element.id) { i, f in
                    if i > 0 { Divider().opacity(0.4) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(f.text).font(.footnote).foregroundStyle(replaced ? CT.muted : CT.fg).strikethrough(replaced, color: CT.dim)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(replaced ? "True from \(EnfFmt.when(f.time)) until \(EnfFmt.when(f.until))" : "Since \(EnfFmt.when(f.time))")
                            .font(.caption2.monospacedDigit()).foregroundStyle(CT.dim)
                    }.padding(.vertical, 9)
                }
            }
            .padding(.horizontal, EnfUI.s3)
            .background(RoundedRectangle(cornerRadius: EnfUI.radius).fill(Color.white.opacity(0.05)))
        }
    }
}
