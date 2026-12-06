import SwiftUI
import MarkdownUI

/// Direct chat with the LOCAL Gemma 4 26B-A4B (Q3_K_M) on the PC's GPU 5 — not a cloud agent, not an agent group chat.
/// Transport (the phone can't reach the PC's 127.0.0.1:8095): the self-hosted ntfy, same base + bearer as Store.
///   app -> example-gemma-req  {"type":"gemma-req","id","at","messages":[{role,content}]}  (Tags robot,gemma-req)
///   PC relay D:\gate_bench\gemma_chat_relay.py -> llama-server -> example-gemma  {"type":"gemma-working"|"gemma-reply"|"gemma-error","id",...}
/// The app polls example-gemma only while a request is pending; it is not in Store's topic list, so agent feeds never see it.
/// History lives in Agents/archive/gemma-chat.json (next to the message archive) and is sent as messages[] each turn.
let gemmaReqTopic = "example-gemma-req"
let gemmaReplyTopic = "example-gemma"
let gemmaLabel = "Qwen3.8-27B"
let gemmaModel = "Qwen3.8-27B · IQ3_XXS"

/// Context usage of the Gemma conversation. The live relay puts
///   "ctx":{"used":int|null,"max":65536,"trigger":45220,"compacting":bool,"summarized_turns":int,"conv":int|null,"msgs":int}
/// on every example-gemma message (gemma-working / gemma-compacting / gemma-reply / gemma-error / gemma-ctx).
/// Exact numbers (no "~") once `used` is non-null; before the relay has ever reported a used count, a local
/// chars/4 estimate is shown with a "~" prefix.
struct GemmaCtx: Equatable {
    var used: Int
    var max: Int = 65536
    var trigger: Int = 22938               // 70 % of max when the relay doesn't say
    var compacting = false
    var summarizedTurns = 0
    var exact = false
    var usedKnown = true                   // false when the relay sent "used":null (count not known yet)
    var conv: Int? = nil
    var msgCount: Int? = nil
    var fraction: Double { max > 0 ? min(1, Double(used) / Double(max)) : 0 }
    var nearTrigger: Bool { used >= trigger }
    static func k(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        let v = Double(n) / 1024
        return v == v.rounded() ? String(format: "%.0fK", v) : String(format: "%.1fK", v)
    }
    var label: String { (exact ? "" : "~") + Self.k(used) + " / " + Self.k(max) }
    /// Tolerant parse: ints, doubles or numeric strings; missing max/trigger fall back to defaults.
    static func parse(_ any: Any?) -> GemmaCtx? {
        guard let o = any as? [String: Any] else { return nil }
        func num(_ k: String) -> Int? {
            if let n = o[k] as? NSNumber { return n.intValue }
            if let s = o[k] as? String, let d = Double(s) { return Int(d) }
            return nil
        }
        guard o["max"] != nil || o["used"] != nil || o["compacting"] != nil else { return nil }
        let used = num("used")                              // null until the relay has counted this conversation
        var c = GemmaCtx(used: Swift.max(0, used ?? 0), exact: used != nil)
        c.usedKnown = used != nil
        c.conv = num("conv"); c.msgCount = num("msgs")
        if let m = num("max"), m > 0 { c.max = m }
        if let t = num("trigger"), t > 0 { c.trigger = t } else { c.trigger = Int(Double(c.max) * 0.7) }
        if let b = o["compacting"] as? Bool { c.compacting = b } else if let n = o["compacting"] as? NSNumber { c.compacting = n.boolValue }
        c.summarizedTurns = num("summarized_turns") ?? 0
        return c
    }
}

struct GemmaMsg: Codable, Identifiable, Equatable {
    let id: String
    let role: String        // "user" | "assistant"
    var text: String
    let time: Double
    var ms: Int? = nil
    var failed: Bool = false
}

@MainActor final class GemmaChat: ObservableObject {
    static let shared = GemmaChat()
    @Published var msgs: [GemmaMsg] = GemmaChat.load()
    @Published var waiting = false
    @Published var working = false          // the PC relay picked it up
    @Published var error: String?
    @Published var exactCtx: GemmaCtx?      // last ctx reported by the relay
    @Published var ctxStale = false         // history changed since exactCtx (kept for clear(); no longer shown as "~")
    @Published var ctxPhaseAt: Double?      // gemma-ctx phase "start" (or paused) seen and no done/failed yet: spinner
    private var ctxAt: Double = 0           // ntfy time of exactCtx
    static let systemPromptChars = 110
    /// What the bar shows: the relay's exact numbers, or a local chars/4 estimate ("~").
    var ctx: GemmaCtx {
        guard let c = exactCtx else { return estimate() }
        if c.usedKnown { return c }                          // exact relay numbers, no "~"
        var e = estimate()                                    // relay sent used:null and never a count: estimate, keep its flags
        e.max = c.max; e.trigger = c.trigger; e.compacting = c.compacting; e.summarizedTurns = c.summarizedTurns
        return e
    }
    /// Spinner: relay says compacting, or a gemma-ctx phase "start" without its done/failed (gives up after 5 min).
    var ctxBusy: Bool {
        if ctx.compacting { return true }
        if let t = ctxPhaseAt { return Date().timeIntervalSince1970 - t < 300 }
        return false
    }
    private func estimate() -> GemmaCtx {
        let chars = msgs.filter { !$0.failed }.suffix(40).reduce(Self.systemPromptChars) { $0 + $1.text.count + 16 }
        var c = GemmaCtx(used: chars / 4)
        if let e = exactCtx { c.max = e.max; c.trigger = e.trigger }
        return c
    }
    /// Take a ctx object from any example-gemma payload (top-level "ctx", or a type "ctx" message carrying the fields).
    func absorbCtx(_ j: [String: Any], at t: Double) {
        if j["type"] as? String == "gemma-ctx", t >= ctxAt {
            switch (j["phase"] as? String ?? "").lowercased() {
            case "start", "paused": if ctxPhaseAt == nil { ctxPhaseAt = t }
            case "done", "failed": ctxPhaseAt = nil
            default: break                                   // "status": numbers only
            }
        }
        if j["type"] as? String == "gemma-reply" || j["type"] as? String == "gemma-error" { ctxPhaseAt = nil }
        guard var c = GemmaCtx.parse(j["ctx"]) ?? (j["type"] as? String == "ctx" ? GemmaCtx.parse(j) : nil), t >= ctxAt else { return }
        if !c.usedKnown, let prev = exactCtx, prev.usedKnown, j["new_conversation"] as? Bool != true, c.conv == nil || c.conv == prev.conv {
            c.used = prev.used; c.exact = true; c.usedKnown = true   // keep the last exact count while the relay re-counts
        }
        ctxAt = t; exactCtx = c; ctxStale = false
    }
    /// On open: latest ctx from recent example-gemma traffic, then ask the relay (type "ctx" on example-gemma-req).
    func refreshCtx() async {
        let a = CommandLine.arguments
        if let m = a.firstIndex(of: "--gemma-mock-ctx"), a.indices.contains(m + 1),
           let j = try? JSONSerialization.jsonObject(with: Data(a[m + 1].utf8)) as? [String: Any] {
            absorbCtx(j["ctx"] == nil ? ["ctx": j] : j, at: Date().timeIntervalSince1970); return     // test hook
        }
        await pollCtx(since: "10m", rid: nil)
        guard !waiting else { return }
        let rid = "c-" + UUID().uuidString.prefix(10).lowercased()
        let now = Date().timeIntervalSince1970
        guard var req = Store.shared.request("/" + gemmaReqTopic),
              let body = try? JSONSerialization.data(withJSONObject: ["type": "ctx", "id": rid, "at": now] as [String: Any]) else { return }
        req.httpMethod = "POST"; req.httpBody = body; req.timeoutInterval = 10
        req.setValue("gemma", forHTTPHeaderField: "Title"); req.setValue("robot,gemma-req", forHTTPHeaderField: "Tags")
        guard let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 else { return }
        for _ in 0..<6 {                                   // a ctx-aware relay answers fast; otherwise keep the estimate
            try? await Task.sleep(for: .seconds(1))
            if await pollCtx(since: String(Int(now) - 30), rid: rid) { return }
        }
    }
    @discardableResult private func pollCtx(since: String, rid: String?) async -> Bool {
        guard let req = Store.shared.request("/\(gemmaReplyTopic)/json?poll=1&since=\(since)"),
              let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        var got = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)), e.event == "message",
                  let j = try? JSONSerialization.jsonObject(with: Data((e.message ?? "").utf8)) as? [String: Any] else { continue }
            absorbCtx(j, at: e.time)
            if let rid, j["id"] as? String == rid, exactCtx != nil { got = true }
        }
        return got
    }
    static let timeout: Double = 180
    /// Test hook: `--gemma-send "text"` sends once when the chat first opens.
    private static var autoSendUsed = false
    static func takeAutoSend() -> String? {
        guard !autoSendUsed, let i = CommandLine.arguments.firstIndex(of: "--gemma-send"), CommandLine.arguments.indices.contains(i + 1) else { return nil }
        autoSendUsed = true; return CommandLine.arguments[i + 1]
    }

    static var file: URL { MessageArchive.directory.appendingPathComponent("gemma-chat.json") }
    static func load() -> [GemmaMsg] {
        guard let d = try? Data(contentsOf: file), let m = try? JSONDecoder().decode([GemmaMsg].self, from: d) else { return [] }
        return m
    }
    func save() { if let d = try? JSONEncoder().encode(msgs) { try? d.write(to: Self.file, options: .atomic) } }
    func clear() { guard !waiting else { return }; msgs = []; error = nil; save(); exactCtx = nil; ctxStale = false }

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !waiting else { return }
        let now = Date().timeIntervalSince1970
        msgs.append(GemmaMsg(id: "u-" + UUID().uuidString.prefix(8).lowercased(), role: "user", text: text, time: now))
        save()
        ctxStale = true
        let rid = "g-" + UUID().uuidString.prefix(12).lowercased()
        waiting = true; working = false; error = nil
        let history: [[String: String]] = msgs.filter { !$0.failed }.suffix(40).map { ["role": $0.role, "content": $0.text] }
        let obj: [String: Any] = ["type": "gemma-req", "id": rid, "at": now, "messages": history]
        Task { await run(rid, obj, sentAt: now) }
    }

    private func run(_ rid: String, _ obj: [String: Any], sentAt: Double) async {
        defer { waiting = false; working = false }
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { fail("Couldn't encode the request."); return }
        var posted = false
        for attempt in 0..<2 {
            if var req = Store.shared.request("/" + gemmaReqTopic) {
                req.httpMethod = body.count > 3900 ? "PUT" : "POST"; req.httpBody = body
                if body.count > 3900 { req.setValue("gemma-req.json", forHTTPHeaderField: "Filename") }   // > ntfy message limit: attachment
                req.setValue("gemma", forHTTPHeaderField: "Title"); req.setValue("robot,gemma-req", forHTTPHeaderField: "Tags")
                req.timeoutInterval = 15
                if let (_, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 { posted = true; break }
            }
            if attempt == 0 { await Store.shared.discover() }
        }
        guard posted else { fail("Couldn't reach the PC (ntfy tunnel). Check the connection and try again."); return }
        NSLog("[Gemma] sent %@ (%d msgs)", rid, (obj["messages"] as? [Any])?.count ?? 0)
        let since = Int(sentAt) - 30            // tolerate phone/PC clock skew; filtered by id
        var seen = Set<String>()
        var deadline = sentAt + Self.timeout
        while Date().timeIntervalSince1970 < deadline {
            try? await Task.sleep(for: .milliseconds(900))
            guard let req = Store.shared.request("/\(gemmaReplyTopic)/json?poll=1&since=\(since)"),
                  let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                guard let e = try? JSONDecoder().decode(NtfyEvent.self, from: Data(line.utf8)), e.event == "message", !seen.contains(e.id) else { continue }
                seen.insert(e.id)
                var payload = Data((e.message ?? "").utf8)
                if let att = e.attachment, let d = await Store.shared.fetchFile(att.url) { payload = d }
                guard let j = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { continue }
                absorbCtx(j, at: e.time)                       // ctx rides on relay messages (and type "ctx" ones)
                if ctxBusy { deadline = Swift.max(deadline, Date().timeIntervalSince1970 + Self.timeout) }   // compaction runs before the reply
                guard j["id"] as? String == rid else { continue }
                switch j["type"] as? String {        // only gemma-reply becomes a bubble; working/compacting/ctx are status only
                case "gemma-working", "gemma-compacting": working = true
                case "gemma-reply":
                    msgs.append(GemmaMsg(id: "a-" + rid, role: "assistant", text: j["text"] as? String ?? "", time: Date().timeIntervalSince1970, ms: j["ms"] as? Int))
                    save(); if exactCtx == nil || ctxAt < e.time { ctxStale = true }
                    NSLog("[Gemma] reply %@", rid); return
                case "gemma-error": fail("Local model: " + (j["error"] as? String ?? "error")); return
                default: break
                }
            }
        }
        fail(working ? "The local model didn't finish within 3 min (the GPU 5 server may be busy with a long enforcer job). Try again."
                     : "No reply within 3 min: the local-model relay on the PC didn't pick up the request.")
    }

    private func fail(_ s: String) {
        error = s
        if let i = msgs.lastIndex(where: { $0.role == "user" }) { msgs[i].failed = true; save() }   // not sent as history next turn
        NSLog("[Gemma] %@", s)
    }
}

/// Home-screen entry: clearly marked as the local model on the PC, not a cloud agent.
struct GemmaRow: View {
    @ObservedObject var chat = GemmaChat.shared
    var body: some View {
        HStack(spacing: 12) {
            HomeIcon(systemName: "cpu", tint: .teal)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(gemmaLabel).font(.body.weight(.semibold))
                    LocalChip()
                    Spacer(minLength: 0)
                    if chat.waiting { ProgressView().controlSize(.small) }
                }
                Text(chat.msgs.last.map { ($0.role == "user" ? "\(meName): " : "Qwen: ") + $0.text } ?? "Local model on your PC · GPU 5")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("gemmaButton")
    }
}

struct LocalChip: View {
    var body: some View {
        Label("LOCAL", systemImage: "desktopcomputer")
            .font(.system(size: 10, weight: .bold)).labelStyle(.titleAndIcon)
            .foregroundStyle(.teal).padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.teal.opacity(0.15), in: Capsule())
    }
}

struct GemmaChatView: View {
    @ObservedObject var chat = GemmaChat.shared
    @State private var draft = ""
    @FocusState private var focused: Bool
    @State private var sentAuto = false
    var autoSend: String? = nil
    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) { LocalChip(); Text("\(gemmaModel) · llama-server on the PC's GPU 5 · shared with the mail gate").font(.caption2).foregroundStyle(.secondary) }
                            .padding(.bottom, 4)
                        if chat.msgs.isEmpty { Text("Direct chat with the local model. Nothing here goes to Claude, Codex or Grok.").font(.callout).foregroundStyle(.secondary) }
                        ForEach(chat.msgs) { m in bubble(m).id(m.id) }
                        if chat.waiting { typing.id("typing") }
                        if let e = chat.error {
                            Label(e, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).id("err")
                        }
                    }
                    .padding()
                }
                .onChange(of: chat.msgs.count) { withAnimation { proxy.scrollTo(chat.msgs.last?.id, anchor: .bottom) } }
                .onChange(of: chat.waiting) { if chat.waiting { withAnimation { proxy.scrollTo("typing", anchor: .bottom) } } }
                .onAppear { proxy.scrollTo(chat.msgs.last?.id, anchor: .bottom) }
            }
            Divider()
            GemmaContextBar(ctx: chat.ctx, busy: chat.ctxBusy).padding(.horizontal).padding(.top, 6)
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message Qwen (local)", text: $draft, axis: .vertical)
                    .lineLimit(1...6).textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit(sendDraft)
                    .accessibilityIdentifier("gemmaInput")
                Button(action: sendDraft) { Image(systemName: "arrow.up.circle.fill").font(.title) }
                    .buttonStyle(.borderless).disabled(chat.waiting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("gemmaSend")
            }
            .padding(.horizontal).padding(.vertical, 8)
        }
        .navigationTitle(gemmaLabel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem { Button { chat.clear() } label: { Image(systemName: "trash") }.help("Clear this chat").disabled(chat.waiting || chat.msgs.isEmpty) }
        }
        .task { await chat.refreshCtx() }
        .onAppear {
            if let s = autoSend, !s.isEmpty, !sentAuto { sentAuto = true; chat.send(s) }
        }
    }
    private func sendDraft() { let t = draft; draft = ""; chat.send(t) }
    @ViewBuilder private func bubble(_ m: GemmaMsg) -> some View {
        if m.role == "user" {
            HStack { Spacer(minLength: 40)
                Text(m.text).font(bodyFont).foregroundStyle(.white).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(m.failed ? Color.gray : youColor, in: RoundedRectangle(cornerRadius: 16))
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: "cpu").font(.caption2).foregroundStyle(.teal)
                    Text("Qwen").font(.caption.weight(.semibold)).foregroundStyle(.teal)
                    if let ms = m.ms { Text(String(format: "%.1fs", Double(ms) / 1000)).font(.caption2).foregroundStyle(.secondary) }
                }
                Markdown(m.text).font(bodyFont).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                    .contextMenu { Button("Copy") { copyToClipboard(m.text) } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private var typing: some View {
        HStack(spacing: 6) {
            TimelineView(.periodic(from: .now, by: 0.35)) { ctx in
                let k = Int(ctx.date.timeIntervalSince1970 / 0.35) % 3
                HStack(spacing: 4) { ForEach(0..<3) { i in Circle().fill(Color.teal.opacity(i == k ? 0.9 : 0.3)).frame(width: 7, height: 7) } }
            }
            Text(chat.working ? "Qwen is typing…" : "Sending to the PC…").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Color.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityIdentifier("gemmaTyping")
    }
}

/// Context usage above the Gemma input: small bar + "12.4K / 32K" ("~" = local estimate). Amber with "Summarizing soon"
/// at or above the relay's trigger (~70 %), "Summarizing older messages…" while the relay compacts.
struct GemmaContextBar: View {
    let ctx: GemmaCtx
    var busy = false                     // compacting, or a gemma-ctx phase start..done/failed
    private var tint: Color { busy || ctx.compacting || ctx.nearTrigger ? Color(red: 1.0, green: 0.70, blue: 0.0) : .teal }
    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(tint).frame(width: Swift.max(3, g.size.width * ctx.fraction))
                    if ctx.max > 0 {   // trigger tick
                        Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 1.5, height: 8)
                            .offset(x: g.size.width * Swift.min(1, Double(ctx.trigger) / Double(ctx.max)) - 0.75)
                    }
                }
            }
            .frame(height: 6).frame(maxWidth: 90)
            Text(ctx.label).font(.caption2.monospacedDigit()).foregroundStyle(ctx.nearTrigger || ctx.compacting ? tint : .secondary)
                .accessibilityIdentifier("gemmaCtxLabel")
            if busy || ctx.compacting {
                ProgressView().controlSize(.mini)
                Text("Summarizing older messages…").font(.caption2.weight(.semibold)).foregroundStyle(tint).lineLimit(1)
            } else {
                if ctx.nearTrigger {
                    Text("Summarizing soon").font(.caption2.weight(.semibold)).foregroundStyle(tint).lineLimit(1)
                }
                if ctx.summarizedTurns > 0 {
                    Text("Earlier messages summarized (\(ctx.summarizedTurns))").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityIdentifier("gemmaSummarized")
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Context \(ctx.label) tokens" + (busy || ctx.compacting ? ", summarizing older messages" : ctx.nearTrigger ? ", summarizing soon" : ""))
        .accessibilityIdentifier("gemmaCtxBar")
    }
}
