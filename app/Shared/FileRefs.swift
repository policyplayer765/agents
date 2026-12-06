import SwiftUI
import MarkdownUI
import PDFKit
import QuickLook
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - File references (2026-11-19 "any file they reference I should be able to open")
// One shared detector for every surface (Markdown prose, inline code, code blocks, tool rows, mail detail). A match
// becomes an agentsfile:// link with the existing link token (CT.link). FileRefHost turns a tap into FileViewer, which
// asks the PC's read-only file reader (D:\gate_bench\filereader\agents_file_reader.py) over the same self-hosted
// ntfy + tunnel + bearer token as every other example-* topic: request on example-files, reply on example-files-r-<id>.

struct FileTarget: Identifiable, Hashable {
    let id = UUID()
    let ref: String
    var line: Int?
    var path: String?
}

enum FileRefs {
    static let scheme = "agentsfile"
    static let requestTopic = "/example-files"
    /// Extensions a path or a bare file name may end with (bare names exclude one-letter extensions such as .c/.h/.r).
    static let extAll = "md|markdown|txt|py|pyi|ipynb|ps1|psm1|cmd|bat|sh|zsh|json|jsonl|ndjson|yml|yaml|toml|ini|cfg|conf|env\\.example|csv|tsv|log|out|err|swift|js|mjs|ts|tsx|jsx|html|htm|css|c|h|cc|cpp|hpp|cu|cuh|rs|go|java|kt|ml|mli|reflib|sql|xml|rst|tex|r|jl|lua|diff|patch|plist|png|jpe?g|gif|webp|bmp|heic|tiff?|svg|pdf|parquet|feather|pkl|pickle|npz|npy|zip|tgz|gz|7z|tar|db|sqlite3?|duckdb|mp3|wav|m4a|mp4|mov|onnx|pt|pth|safetensors|ckpt|xlsx?|docx?|pptx?|lock|cfg|bak"
    static let extBare = "md|markdown|txt|py|pyi|ipynb|ps1|psm1|cmd|bat|sh|zsh|json|jsonl|ndjson|yml|yaml|toml|ini|cfg|conf|csv|tsv|log|swift|js|mjs|ts|tsx|jsx|html|css|cpp|hpp|cu|cuh|rs|go|java|kt|ml|mli|reflib|sql|xml|rst|tex|jl|lua|diff|patch|plist|png|jpe?g|gif|webp|bmp|heic|svg|pdf|parquet|feather|pkl|npz|npy|zip|tgz|db|sqlite3?|duckdb|mp3|wav|mp4|mov|onnx|pt|safetensors|ckpt|xlsx|docx|pptx"
    /// Word-like names that look like files but are not (frameworks, hosts).
    static let notFiles: Set<String> = ["node.js", "next.js", "vue.js", "three.js", "d3.js", "chart.js", "ntfy.sh", "express.js", "react.js", "nuxt.js", "deno.js", "socket.io"]

    static let regex: NSRegularExpression = {
        let ch = #"[^\\/\s:*?"<>|`'()\[\]{}]"#                               // a path character (no separators/space)
        let seg = "\(ch)+(?: \(ch)+)*"                                       // a folder: words joined by single spaces
        let file = "\(ch)+?(?: \(ch)+?){0,3}"                                 // file name: up to 4 space-joined words
        let tail = #"(?::\d+(?::\d+)?(?:-\d+)?|#L\d+(?:-L?\d+)?)?"#
        let end = #"(?![\w\\/])"#
        let win = #"[A-Za-z]:[\\/](?:"# + seg + #"[\\/])*"# + file + "\\.(?:\(extAll))"
        let rel = #"(?:~|\.{1,2})?[\\/]?(?:[\w.@+\-]+[\\/])+[\w.@+\-]*[\w@+\-]\.(?:"# + extAll + ")"
        let bare = #"(?<![\w.@/\\:\-])[\w+\-]*[A-Za-z][\w+\-]*(?:\.[\w+\-]+)*\.(?:"# + extBare + ")"
        return try! NSRegularExpression(pattern: "(?:\(win)|\(rel)|\(bare))\(tail)\(end)", options: [.caseInsensitive])
    }()
    static let urlRE = try! NSRegularExpression(pattern: #"(?:https?|ftp|file|agentsfile)://[^\s)>\]]+|www\.[^\s)>\]]+"#, options: [.caseInsensitive])

    struct Match { let range: Range<String.Index>; let text: String }

    /// Every file reference in `s`, skipping URLs and e-mail-ish / framework names.
    static func find(_ s: String) -> [Match] {
        guard s.contains(".") else { return [] }
        let ns = s as NSString
        let full = NSRange(location: 0, length: ns.length)
        let urls = urlRE.matches(in: s, range: full).map(\.range)
        return regex.matches(in: s, range: full).compactMap { m in
            let r = m.range
            if urls.contains(where: { NSIntersectionRange($0, r).length > 0 }) { return nil }
            let t = ns.substring(with: r)
            if notFiles.contains(t.lowercased()) { return nil }
            if r.location > 0, ns.substring(with: NSRange(location: r.location - 1, length: 1)) == "@" { return nil }
            guard let rr = Range(r, in: s) else { return nil }
            return Match(range: rr, text: t)
        }
    }
    /// The whole string (an inline code span, a tool label argument) is one file reference.
    static func whole(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'“”‘’"))
        guard t.count >= 3, t.count < 400, let m = find(t).first, m.text == t else { return nil }
        return t
    }
    /// "OPEN_ITEMS.md:17" -> ("OPEN_ITEMS.md", 17); "a.py#L20" -> ("a.py", 20)
    static func split(_ raw: String) -> (String, Int?) {
        let s = raw
        if let r = s.range(of: #"#L(\d+)(?:-L?\d+)?$"#, options: .regularExpression) {
            return (String(s[..<r.lowerBound]), Int(s[r].dropFirst(2).prefix { $0.isNumber }))
        }
        if let r = s.range(of: #"(?<=\.[A-Za-z0-9_]{1,12}):\d+(?::\d+)?(?:-\d+)?$"#, options: .regularExpression) {
            return (String(s[..<r.lowerBound]), Int(s[r].dropFirst().prefix { $0.isNumber }))
        }
        return (s, nil)
    }
    static let urlSafe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
    static func url(_ ref: String, path: String? = nil) -> URL {
        let e = ref.addingPercentEncoding(withAllowedCharacters: urlSafe) ?? ""
        guard let path else { return URL(string: "\(scheme)://open?ref=\(e)")! }
        return URL(string: "\(scheme)://open?ref=\(e)&path=\(path.addingPercentEncoding(withAllowedCharacters: urlSafe) ?? "")")!
    }
    static func target(from url: URL) -> FileTarget? {
        guard url.scheme == scheme, let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let ref = c.queryItems?.first(where: { $0.name == "ref" })?.value, !ref.isEmpty else { return nil }
        let (name, line) = split(ref)
        return FileTarget(ref: name, line: line, path: c.queryItems?.first(where: { $0.name == "path" })?.value)
    }

    // MARK: Markdown source -> file refs as links (prose + whole inline code spans). Fences, links, URLs untouched.
    static func linkify(_ md: String) -> String {
        guard md.contains(".") else { return md }
        var out: [String] = []
        var fence: String? = nil
        for line in md.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let f = fence {
                out.append(line); if t.hasPrefix(f) { fence = nil }; continue
            }
            if t.hasPrefix("```") || t.hasPrefix("~~~") { fence = String(t.prefix(3)); out.append(line); continue }
            if line.hasPrefix("    ") || line.hasPrefix("\t"), out.last?.trimmingCharacters(in: .whitespaces).isEmpty ?? true { out.append(line); continue }
            out.append(linkifyLine(line))
        }
        return out.joined(separator: "\n")
    }
    static func escText(_ s: String) -> String { s.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]") }
    static func linkifyLine(_ s: String) -> String {
        guard s.contains(".") else { return s }
        var res = ""
        var i = s.startIndex
        var plain = ""
        func flush() {
            guard !plain.isEmpty else { return }
            var p = "", last = plain.startIndex
            for m in find(plain) {
                p += plain[last..<m.range.lowerBound]
                p += "[\(escText(m.text))](\(url(m.text).absoluteString))"
                last = m.range.upperBound
            }
            p += plain[last...]; res += p; plain = ""
        }
        while i < s.endIndex {
            let c = s[i]
            if c == "`" {
                var j = i; while j < s.endIndex, s[j] == "`" { j = s.index(after: j) }
                let ticks = String(s[i..<j])
                if let close = s[j...].range(of: ticks) {
                    flush()
                    let inner = String(s[j..<close.lowerBound])
                    let span = String(s[i..<close.upperBound])
                    if let ref = whole(inner) { res += "[\(span)](\(url(ref).absoluteString))" } else { res += span }
                    i = close.upperBound; continue
                }
                plain += ticks; i = j; continue
            }
            if c == "[" || c == "!" , let r = s[i...].range(of: #"^!?\[[^\]]*\]\([^)]*\)"#, options: .regularExpression) {
                flush(); res += s[r]; i = r.upperBound; continue
            }
            if c == "<", let r = s[i...].range(of: #"^<[a-zA-Z][a-zA-Z0-9+.-]*:[^>\s]*>"#, options: .regularExpression) {
                flush(); res += s[r]; i = r.upperBound; continue
            }
            plain.append(c); i = s.index(after: i)
        }
        flush()
        return res
    }

    /// Plain text -> AttributedString with file refs as links (tool rows, code blocks, mail subject). Color via .tint(CT.link).
    static func attributed(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        for m in find(s) {
            guard let lo = AttributedString.Index(m.range.lowerBound, within: a), let hi = AttributedString.Index(m.range.upperBound, within: a) else { continue }
            a[lo..<hi].link = url(m.text)
        }
        return a
    }
    static func has(_ s: String) -> Bool { !find(s).isEmpty }

    /// --qa-filerefs: detector unit cases (prints PASS/FAIL like --qa-nightwindow).
    static func selfTest() -> [String] {
        let cases: [(String, [String])] = [
            ("Wrote it to GPUsRIdle.md and docs/OPEN_ITEMS.md:17.", ["GPUsRIdle.md", "docs/OPEN_ITEMS.md:17"]),
            ("see OPEN_ITEMS.md:17", ["OPEN_ITEMS.md:17"]),
            (#"Saved /path/to/project\agent_mail\20261119T010000Z_claude_codex.md for Codex"#, [#"/path/to/project\agent_mail\20261119T010000Z_claude_codex.md"#]),
            (#"/path/to/project is the root, open README.md"#, ["README.md"]),
            ("relative scripts/agents/thinking_publish.py and ./tools/x.sh", ["scripts/agents/thinking_publish.py", "./tools/x.sh"]),
            ("known_issues #358 is not a file", []),
            ("version 3.12 and e.g. this", []),
            ("ntfy.sh and Node.js are not files", []),
            ("link https://example.com/a/b.md stays a URL", []),
            ("mail me at a@b.md", []),
            ("a.py#L20 and b.swift:10:3", ["a.py#L20", "b.swift:10:3"]),
            ("/d/gate_bench/feedwatch/config.json", ["/d/gate_bench/feedwatch/config.json"]),
            (#"D:\gate_bench\dashboard\feed_health.json, then stop"#, [#"D:\gate_bench\dashboard\feed_health.json"#]),
            ("thinking_publish.py; Store.swift.", ["thinking_publish.py", "Store.swift"]),
        ]
        var fail: [String] = []
        for (s, want) in cases {
            let got = find(s).map(\.text)
            if got != want { fail.append("FAIL find \(s.debugDescription): got \(got) want \(want)") }
        }
        let md = "Read `docs/OPEN_ITEMS.md` and GPUsRIdle.md, not [x](https://a.b/c.md).\n```\ncat a.md\n```"
        let l = linkify(md)
        if !l.contains("[`docs/OPEN_ITEMS.md`](agentsfile://open?ref=docs%2FOPEN_ITEMS.md)") { fail.append("FAIL linkify code span: \(l)") }
        if !l.contains("[GPUsRIdle.md](agentsfile://open?ref=GPUsRIdle.md)") { fail.append("FAIL linkify prose: \(l)") }
        if !l.contains("[x](https://a.b/c.md)") || !l.contains("```\ncat a.md\n```") { fail.append("FAIL linkify left links/fences: \(l)") }
        if let t = target(from: url("OPEN_ITEMS.md:17")), t.ref == "OPEN_ITEMS.md", t.line == 17 {} else { fail.append("FAIL target line") }
        if let t = target(from: url(#"/path/to/project\docs\a (1).md"#)), t.ref == #"/path/to/project\docs\a (1).md"# {} else { fail.append("FAIL target spaces") }
        // explorer (2026-11-19): browser rows open by exact path; sort orders; Windows path leaf/detail
        let bp = #"/path/to/project\docs\a & b (1).md"#
        if let t = target(from: url("a & b (1).md", path: bp)), t.path == bp, t.ref == "a & b (1).md", t.line == nil {} else { fail.append("FAIL browser url path") }
        let es = [FileEntry(name: "b.md", path: "D:\\x\\b.md", dir: false, size: 10, mtime: 5), FileEntry(name: "a.md", path: "D:\\x\\a.md", dir: false, size: 30, mtime: 1),
                  FileEntry(name: "z", path: "D:\\x\\z", dir: true, size: nil, mtime: 9), FileEntry(name: "File10.txt", path: "D:\\x\\File10.txt", dir: false, size: 1, mtime: 2),
                  FileEntry(name: "File9.txt", path: "D:\\x\\File9.txt", dir: false, size: 2, mtime: 3)]
        if FileRows.sorted(es, .name, foldersFirst: true).map(\.name) != ["z", "a.md", "b.md", "File9.txt", "File10.txt"] { fail.append("FAIL browser sort name: \(FileRows.sorted(es, .name, foldersFirst: true).map(\.name))") }
        if FileRows.sorted(es, .newest, foldersFirst: true).map(\.name) != ["z", "b.md", "File9.txt", "File10.txt", "a.md"] { fail.append("FAIL browser sort newest") }
        if FileRows.sorted(es, .size, foldersFirst: true).first?.name != "a.md" { fail.append("FAIL browser sort size") }
        if FileBrowser.leaf(#"/path/to/project\docs"#) != "docs" { fail.append("FAIL browser leaf") }
        let d = FileRows.detail(FileEntry(name: "x.md", path: #"/path/to/project\docs\x.md"#, dir: false, size: 2048, mtime: nil), showPath: true)
        if !d.hasPrefix("project\\docs · ") { fail.append("FAIL browser detail: \(d)") }
        if FileRows.icon(FileEntry(name: "a.py", path: "a.py", dir: false)) != "chevron.left.forwardslash.chevron.right" { fail.append("FAIL browser icon") }
        return fail
    }
}

// MARK: - Tap -> viewer

/// Put on every presentation root (app root, mail sheets, activity sheet, the viewer itself): handles agentsfile://
/// links inside it and presents the viewer from the closest presenter. Other links keep the system action.
struct FileRefHost: ViewModifier {
    @State private var target: FileTarget?
    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard let t = FileRefs.target(from: url) else { return .systemAction }
                target = t; return .handled
            })
            #if os(iOS)
            // Full screen on iPhone: a document reader, and no system sheet scrim (night pixel rule: no blue anywhere).
            .fullScreenCover(item: $target) { t in FileViewer(target: t, close: { target = nil }) }
            #else
            .sheet(item: $target) { t in FileViewer(target: t, close: { target = nil }) }
            #endif
            .onAppear {
                // QA: --qa-open-file "OPEN_ITEMS.md:17" opens the viewer once, 1.5 s after launch (fixtures + Mac e2e).
                let a = CommandLine.arguments
                guard !FileRefHost.qaOpened, let i = a.firstIndex(of: "--qa-open-file"), a.indices.contains(i + 1) else { return }
                FileRefHost.qaOpened = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { target = FileRefs.target(from: FileRefs.url(a[i + 1])) }
            }
    }
    static var qaOpened = false
}

extension View {
    func fileRefHost() -> some View { modifier(FileRefHost()) }
}

/// A file reference rendered outside MarkdownUI (ChipWrap words, code chips): same link look, tap opens the viewer.
struct FileRefWord: View {
    let text: String
    let ref: String
    var code = false
    @Environment(\.openURL) private var openURL
    var body: some View {
        Group {
            if code { CodeChip(text: text) } else { Text(text).font(CT.body).foregroundStyle(CT.link) }
        }
        .contentShape(Rectangle())
        .onTapGesture { openURL(FileRefs.url(ref)) }
        .accessibilityAddTraits(.isLink)
        .accessibilityIdentifier("fileRef")
    }
}

/// Plain text with file refs as tappable links (tool rows, code blocks, mail subject). Unchanged Text when it has none.
struct FileRefText: View {
    let text: String
    var body: some View {
        if FileRefs.has(text) { Text(FileRefs.attributed(text)).tint(CT.link) } else { Text(text) }
    }
}

// MARK: - Fetch (ntfy request/reply, read-only)

struct FileMeta: Decodable {
    var ok: Bool
    var path: String?
    var name: String?
    var size: Int?
    var mtime: Double?
    var kind: String?
    var first_line: Int?
    var last_line: Int?
    var total_lines: Int?
    var paged: Bool?
    var line: Int?
    var candidates: [String]?
    var similar: [String]?
    var error: String?
    var detail: String?
}

@MainActor final class FileFetch: ObservableObject {
    enum Phase { case loading, loaded, notFound, failed(String) }
    @Published var phase: Phase = .loading
    @Published var meta: FileMeta?
    @Published var data = Data()
    @Published var text: String?
    private static var cache: [String: (FileMeta, Data)] = [:]

    func load(_ t: FileTarget, start: Int? = nil) async {
        let key = "\(t.path ?? t.ref)|\(start ?? 0)|\(t.line ?? 0)"
        if let (m, d) = Self.cache[key] { apply(m, d); return }
        phase = .loading
        for attempt in 0..<2 {
            do {
                let (m, d) = try await fetch(t, start: start)
                if m.ok { Self.cache[key] = (m, d) }
                apply(m, d); return
            } catch {
                if attempt == 0 { _ = await Store.shared.discover(); continue }
                phase = .failed("Can't reach the PC right now. The file couldn't be loaded; check that the PC is on and try again.")
            }
        }
    }
    private func apply(_ m: FileMeta, _ d: Data) {
        meta = m; data = d
        if m.ok {
            if m.kind == "text" || m.kind == "markdown" { text = String(decoding: d, as: UTF8.self) } else { text = nil }
            phase = .loaded
        } else if m.error == "not_found" { phase = .notFound }
        else { phase = .failed(m.error == "read_error" ? "The PC couldn't read this file. \(m.detail ?? "")" : (m.error ?? "Unknown error")) }
    }
    struct Timeout: Error {}
    private func fetch(_ t: FileTarget, start: Int?) async throws -> (FileMeta, Data) {
        var body: [String: Any] = ["id": UUID().uuidString.lowercased(), "ref": t.ref]
        if let l = t.line { body["line"] = l }
        if let p = t.path { body["path"] = p }
        if let s = start { body["start"] = s }
        return try await Self.roundTrip(body)
    }
    /// One request/reply with the PC file reader: file reads and the browser's list/search ops (FileBrowser.swift).
    static func roundTrip(_ body: [String: Any]) async throws -> (FileMeta, Data) {
        guard let id = body["id"] as? String else { throw Timeout() }
        guard var req = Store.shared.request(FileRefs.requestTopic) else { throw Timeout() }
        req.httpMethod = "POST"; req.timeoutInterval = 15
        req.setValue("robot,fileread", forHTTPHeaderField: "Tags")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Timeout() }
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(350))
            guard var poll = Store.shared.request("/example-files-r-\(id)/json?poll=1&since=all") else { throw Timeout() }
            poll.timeoutInterval = 10
            guard let (d, _) = try? await URLSession.shared.data(for: poll), !d.isEmpty else { continue }
            for line in String(decoding: d, as: UTF8.self).split(separator: "\n") {
                guard let e = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], e["event"] as? String == "message" else { continue }
                let msg = e["message"] as? String ?? ""
                let metaJSON: Data
                if msg.hasPrefix("fr1:") {
                    var b = String(msg.dropFirst(4)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    while b.count % 4 != 0 { b += "=" }
                    metaJSON = Data(base64Encoded: b) ?? Data()
                } else { metaJSON = Data(msg.utf8) }
                let m = try JSONDecoder().decode(FileMeta.self, from: metaJSON)
                guard let att = e["attachment"] as? [String: Any], let u = att["url"] as? String, let r = u.range(of: "/file/") else { return (m, Data()) }
                guard var dl = Store.shared.request(String(u[r.lowerBound...])) else { throw Timeout() }
                dl.timeoutInterval = 60
                let (bytes, dresp) = try await URLSession.shared.data(for: dl)
                guard (dresp as? HTTPURLResponse)?.statusCode == 200 else { throw Timeout() }
                return (m, bytes)
            }
        }
        throw Timeout()
    }
}

// MARK: - Viewer

struct FileViewer: View {
    @State var target: FileTarget
    var close: () -> Void
    @StateObject private var f = FileFetch()
    @ObservedObject private var night = NightMode.shared
    @State private var source = false
    @State private var start: Int? = nil
    @State private var preview: URL? = nil
    var body: some View {
        let _ = night.isActive
        // Own title bar (no system toolbar): every color is a CT token, so night mode stays amber-on-black.
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                actions
                Spacer(minLength: 0)
                Text(f.meta?.name ?? displayName).font(CT.body.weight(.semibold)).foregroundStyle(CT.fg).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button(action: close) { Text("Done").font(CT.body.weight(.semibold)).foregroundStyle(CT.link) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
            header
            Divider().overlay(CT.border)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(CT.bg.ignoresSafeArea())
        .tint(CT.link)
        .fileRefHost()                                        // a file mentioned inside a file opens on top
        .task(id: "\(target.path ?? target.ref)|\(start ?? 0)") { await f.load(target, start: start) }
        .onAppear { source = target.line != nil }
        .quickLookPreview($preview)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
        .accessibilityIdentifier("fileViewer")
    }
    private var displayName: String {
        let n = target.ref.replacingOccurrences(of: "\\", with: "/")
        return n.split(separator: "/").last.map(String.init) ?? target.ref
    }
    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(f.meta?.path ?? target.ref).font(CT.meta).foregroundStyle(CT.muted).lineLimit(2).textSelection(.enabled)
            HStack(spacing: 8) {
                if let m = f.meta, m.ok {
                    Text(Self.size(m.size ?? 0)).font(CT.meta).foregroundStyle(CT.dim)
                    if let t = m.mtime { Text("modified \(Date(timeIntervalSince1970: t).formatted(date: .abbreviated, time: .shortened))").font(CT.meta).foregroundStyle(CT.dim) }
                    if let tl = m.total_lines, m.kind == "text" || m.kind == "markdown" { Text("\(tl) lines").font(CT.meta).foregroundStyle(CT.dim) }
                }
                Spacer(minLength: 0)
                if f.meta?.kind == "markdown" {
                    HStack(spacing: 10) {
                        Button { source = false } label: { Text("Formatted").font(CT.meta.weight(source ? .regular : .semibold)).foregroundStyle(source ? CT.muted : CT.link) }
                        Button { source = true } label: { Text("Lines").font(CT.meta.weight(source ? .semibold : .regular)).foregroundStyle(source ? CT.link : CT.muted) }
                    }.buttonStyle(.plain)
                }
            }
            if let c = f.meta?.candidates, c.count > 1 {
                Menu {
                    ForEach(c, id: \.self) { p in Button(p) { target = FileTarget(ref: target.ref, line: target.line, path: p); start = nil } }
                } label: {
                    Text("\(c.count) files have this name · showing the newest ›").font(CT.meta).foregroundStyle(CT.link)
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
    @ViewBuilder private var actions: some View {
        Menu {
            Button { copyToClipboard(f.meta?.path ?? target.ref) } label: { Label("Copy path", systemImage: "doc.on.doc") }
            if let t = f.text { Button { copyToClipboard(t) } label: { Label("Copy contents", systemImage: "doc.on.clipboard") } }
            if let u = tempFile() { ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") } }
            if let u = tempFile() { Button { preview = u } label: { Label("Quick Look", systemImage: "eye") } }
        } label: { Image(systemName: "ellipsis.circle").font(CT.body).foregroundStyle(CT.link) }
        .menuStyle(.borderlessButton).fixedSize()
    }
    private func tempFile() -> URL? {
        guard let m = f.meta, m.ok, !f.data.isEmpty else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentsfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(m.name ?? "file")
        if (try? Data(contentsOf: u)) != f.data { try? f.data.write(to: u) }
        return u
    }
    static func size(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    @ViewBuilder private var content: some View {
        switch f.phase {
        case .loading:
            VStack(spacing: 10) { ProgressView().tint(CT.muted); Text("Opening from the PC…").font(CT.meta).foregroundStyle(CT.muted) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let msg):
            message(icon: "wifi.exclamationmark", msg) { Button("Try again") { Task { await f.load(target, start: start) } }.foregroundStyle(CT.link) }
        case .notFound:
            message(icon: "questionmark.folder", "Couldn't find \(displayName) on the PC.") {
                if let s = f.meta?.similar, !s.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Did you mean").font(CT.meta).foregroundStyle(CT.muted)
                        ForEach(s, id: \.self) { p in
                            Button { target = FileTarget(ref: p, line: target.line, path: p); start = nil } label: {
                                Text(p).font(CT.meta).foregroundStyle(CT.link).multilineTextAlignment(.leading)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        case .loaded:
            loaded
        }
    }
    private func message<A: View>(icon: String, _ s: String, @ViewBuilder _ extra: () -> A) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: icon).font(.title2).foregroundStyle(CT.muted)
            Text(s).font(CT.body).foregroundStyle(CT.fg)
            extra()
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder private var loaded: some View {
        let m = f.meta!
        switch m.kind {
        case "markdown" where !source:
            ScrollView {
                Markdown(f.text ?? "").markdownTheme(.claudeStyle).markdownSoftBreakMode(.lineBreak)
                    .textSelection(.enabled).padding(16).frame(maxWidth: 760, alignment: .leading)
            }
        case "markdown", "text":
            LinesView(text: f.text ?? "", first: m.first_line ?? 1, highlight: target.line, meta: m,
                      page: { s in start = s })
        case "image":
            ScrollView([.vertical, .horizontal]) { platformImage(f.data).padding(8) }
        case "pdf":
            PDFKitView(data: f.data)
        default:
            message(icon: "doc", "\(m.name ?? "This file") can't be shown here (\(Self.size(m.size ?? 0))).") {
                if let u = tempFile() {
                    HStack(spacing: 16) {
                        Button("Quick Look") { preview = u }.foregroundStyle(CT.link)
                        ShareLink(item: u) { Text("Share").foregroundStyle(CT.link) }
                    }
                }
            }
        }
    }
    @ViewBuilder private func platformImage(_ d: Data) -> some View {
        #if os(iOS)
        if let i = UIImage(data: d) { Image(uiImage: i).resizable().scaledToFit() } else { Text("Couldn't decode the image.").foregroundStyle(CT.muted) }
        #else
        if let i = NSImage(data: d) { Image(nsImage: i).resizable().scaledToFit() } else { Text("Couldn't decode the image.").foregroundStyle(CT.muted) }
        #endif
    }
}

/// Monospaced lines with numbers, jump to :line (highlighted), paging for big files.
struct LinesView: View {
    let text: String
    let first: Int
    let highlight: Int?
    let meta: FileMeta
    var page: (Int) -> Void
    var body: some View {
        let lines = text.components(separatedBy: "\n")
        let width = String(first + lines.count).count
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if meta.paged == true, first > 1 {
                        Button("Earlier lines") { page(max(1, first - 4000)) }.font(CT.meta).foregroundStyle(CT.link).padding(10)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                        let n = first + i
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(String(n).leftPad(width)).foregroundStyle(CT.dim)
                            Text(l.isEmpty ? " " : l).foregroundStyle(CT.fg).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.system(size: CT.bodySize * 0.78, design: .monospaced))
                        .padding(.horizontal, 12).padding(.vertical, 1)
                        .background(n == highlight ? CT.accent.opacity(0.18) : Color.clear)
                        .id(n)
                    }
                    if meta.paged == true, let last = meta.last_line, let total = meta.total_lines, last < total {
                        Button("Later lines (\(last + 1)–\(min(total, last + 4000)) of \(total))") { page(last + 1) }.font(CT.meta).foregroundStyle(CT.link).padding(10)
                    }
                }
                .padding(.vertical, 8)
                .textSelection(.enabled)
            }
            .onAppear {
                guard let h = highlight else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { proxy.scrollTo(h, anchor: .center) }
            }
        }
    }
}

extension String {
    func leftPad(_ n: Int) -> String { count >= n ? self : String(repeating: " ", count: n - count) + self }
}

#if os(iOS)
struct PDFKitView: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> PDFView { let v = PDFView(); v.autoScales = true; v.document = PDFDocument(data: data); return v }
    func updateUIView(_ v: PDFView, context: Context) {}
}
#else
struct PDFKitView: NSViewRepresentable {
    let data: Data
    func makeNSView(context: Context) -> PDFView { let v = PDFView(); v.autoScales = true; v.document = PDFDocument(data: data); return v }
    func updateNSView(_ v: PDFView, context: Context) {}
}
#endif
